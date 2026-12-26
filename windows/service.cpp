// NSSM runs this supervisor as LocalSystem. --once also works as a console user.
#include <windows.h>
#include <wtsapi32.h>
#include <cstdio>
#include <string>
#include <string_view>

namespace {
struct Handle {
    HANDLE value = nullptr;
    Handle() = default;
    Handle(const Handle&) = delete;
    Handle& operator=(const Handle&) = delete;
    ~Handle() { if (value) CloseHandle(value); }
};

HANDLE stopping;
BOOL WINAPI stop_handler(DWORD) {
    SetEvent(stopping);
    return TRUE;
}

template<class... Args>
void log_line(const char* fmt, Args... args) {
    SYSTEMTIME t;
    GetLocalTime(&t);
    std::fprintf(stderr, "%04u-%02u-%02u %02u:%02u:%02u ",
                 t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond);
    std::fprintf(stderr, fmt, args...);
    std::fputc('\n', stderr);
    std::fflush(stderr);
}

bool error(const char* operation) {
    log_line("%s failed (Windows error %lu)", operation, GetLastError());
    return false;
}

bool enable(HANDLE token, const wchar_t* name) {
    TOKEN_PRIVILEGES p{};
    p.PrivilegeCount = 1;
    p.Privileges[0].Attributes = SE_PRIVILEGE_ENABLED;
    if (!LookupPrivilegeValueW(nullptr, name, &p.Privileges[0].Luid))
        return error("LookupPrivilegeValue");
    if (!AdjustTokenPrivileges(token, FALSE, &p, 0, nullptr, nullptr) ||
        GetLastError() != ERROR_SUCCESS)
        return error("AdjustTokenPrivileges (run supervisor as LocalSystem)");
    return true;
}

bool launch(const std::wstring& path, DWORD session, bool interactive,
            const std::wstring& event_name, HANDLE job, Handle& child) {
    Handle self, primary;
    if (!interactive) {
        if (!OpenProcessToken(GetCurrentProcess(), TOKEN_ALL_ACCESS, &self.value))
            return error("OpenProcessToken");
        if (!enable(self.value, SE_TCB_NAME) ||
            !enable(self.value, SE_ASSIGNPRIMARYTOKEN_NAME) ||
            !enable(self.value, SE_INCREASE_QUOTA_NAME)) return false;
        if (!DuplicateTokenEx(self.value, MAXIMUM_ALLOWED, nullptr,
                              SecurityImpersonation, TokenPrimary, &primary.value))
            return error("DuplicateTokenEx");
        if (!SetTokenInformation(primary.value, TokenSessionId, &session, sizeof session))
            return error("SetTokenInformation");
    }

    STARTUPINFOW si{};
    si.cb = sizeof si;
    wchar_t desktop[] = L"winsta0\\default";
    si.lpDesktop = desktop;
    PROCESS_INFORMATION pi{};
    std::wstring command = L"\"" + path + L"\" --stop-event " + event_name;
    const DWORD flags = CREATE_NO_WINDOW | CREATE_SUSPENDED;
    BOOL ok = interactive
        ? CreateProcessW(path.c_str(), command.data(), nullptr, nullptr, FALSE,
                         flags, nullptr, nullptr, &si, &pi)
        : CreateProcessAsUserW(primary.value, path.c_str(), command.data(), nullptr,
                               nullptr, FALSE, flags, nullptr, nullptr, &si, &pi);
    if (!ok) return error(interactive ? "CreateProcess" : "CreateProcessAsUser");
    child.value = pi.hProcess;
    Handle thread;
    thread.value = pi.hThread;
    // Avoid leaving a stale listener if NSSM forcibly stops the supervisor.
    if (!AssignProcessToJobObject(job, child.value) || ResumeThread(thread.value) == DWORD(-1)) {
        error("AssignProcessToJobObject/ResumeThread");
        TerminateProcess(child.value, 1);
        return false;
    }
    log_line("Host PID %lu started in session %lu", pi.dwProcessId, session);
    return true;
}
void fire_sas() {
    using SendSasFn = VOID (WINAPI*)(BOOL);
    static SendSasFn fn = []() -> SendSasFn {
        HMODULE mod = LoadLibraryW(L"sas.dll");
        return mod ? reinterpret_cast<SendSasFn>(reinterpret_cast<void*>(GetProcAddress(mod, "SendSAS"))) : nullptr;
    }();
    if (fn) {
        log_line("Dispatching SendSAS(FALSE) from Session 0");
        fn(FALSE);
    } else {
        log_line("sas.dll SendSAS unavailable");
    }
}

} // namespace

int main(int argc, char** argv) {
    bool once = argc == 2 && std::string_view(argv[1]) == "--once";
    if (argc != 1 && !once) {
        std::fprintf(stderr, "Usage: dankrelay-win-svc.exe [--once]\n");
        return 2;
    }
    std::wstring path(32768, L'\0');
    DWORD n = GetModuleFileNameW(nullptr, path.data(), DWORD(path.size()));
    if (!n || n >= path.size()) return error("GetModuleFileName"), 1;
    path.resize(n);
    path.resize(path.find_last_of(L'\\') + 1);
    path += L"dankrelay-win-host.exe";
    if (GetFileAttributesW(path.c_str()) == INVALID_FILE_ATTRIBUTES)
        return error("Locate adjacent dankrelay-win-host.exe"), 1;

    DWORD own_session;
    if (!ProcessIdToSessionId(GetCurrentProcessId(), &own_session))
        return error("ProcessIdToSessionId"), 1;
    bool interactive = once && own_session != 0;
    std::wstring name = (interactive ? L"Local\\" : L"Global\\") +
        std::wstring(L"DankRelayStop-") + std::to_wstring(GetCurrentProcessId());
    Handle stop, request, sas, job;
    stop.value = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!stop.value) return error("CreateEvent"), 1;
    stopping = stop.value;
    SetConsoleCtrlHandler(stop_handler, TRUE);
    request.value = CreateEventW(nullptr, TRUE, FALSE, name.c_str());
    if (!request.value || GetLastError() == ERROR_ALREADY_EXISTS)
        return error("Create child stop event"), 1;
    sas.value = CreateEventW(nullptr, FALSE, FALSE, L"Global\\DankRelaySAS");
    job.value = CreateJobObjectW(nullptr, nullptr);
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits{};
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (!job.value || !SetInformationJobObject(job.value, JobObjectExtendedLimitInformation,
                                               &limits, sizeof limits))
        return error("Configure host job"), 1;

    do {
        DWORD session = WTSGetActiveConsoleSessionId();
        if (!session || session == 0xffffffff || (interactive && own_session != session)) {
            if (once) {
                log_line("No matching active console session");
                return 1;
            }
            continue;
        }
        Handle child;
        ResetEvent(request.value);
        if (!launch(path, session, interactive, name, job.value, child)) {
            if (once) return 1;
            continue;
        }
        HANDLE waits[3] = {child.value, stopping, sas.value};
        DWORD count = sas.value ? 3 : 2;
        DWORD result;
        do {
            result = WaitForMultipleObjects(count, waits, FALSE, 500);
            if (result == WAIT_OBJECT_0 + 2) {
                fire_sas();
                result = WAIT_TIMEOUT;
            }
        } while (result == WAIT_TIMEOUT && WTSGetActiveConsoleSessionId() == session);
        if (result != WAIT_OBJECT_0) {
            log_line("Stopping host in session %lu", session);
            SetEvent(request.value);
            if (WaitForSingleObject(child.value, 4000) != WAIT_OBJECT_0) {
                TerminateProcess(child.value, 1);
                WaitForSingleObject(child.value, 1000);
            }
        }
        DWORD code = 1;
        GetExitCodeProcess(child.value, &code);
        log_line("Host exited with code %lu", code);
        if (once) return int(code);
    } while (WaitForSingleObject(stopping, 1000) == WAIT_TIMEOUT);
    return 0;
}
