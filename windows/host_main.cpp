#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <d3d11.h>
#include <algorithm>
#include <atomic>
#include <charconv>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>
#include <vector>

#include "dr_win_common.h"
#include "capture.h"
#include "encoder.h"
#include "display_mgr.h"
#include "input.h"
#include "clipboard.h"

#ifndef CREATE_WAITABLE_TIMER_HIGH_RESOLUTION
#define CREATE_WAITABLE_TIMER_HIGH_RESOLUTION 0x00000002
#endif

namespace {
using namespace dr;
using View = std::string_view;
constexpr size_t max_line = 1 + ((256 * 1024 + 2) / 3) * 4;
constexpr int default_rate = 20'000'000;
HANDLE stopping;

BOOL WINAPI stop_handler(DWORD) {
    SetEvent(stopping);
    return TRUE;
}

void wake_display() {
    SetThreadExecutionState(ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED);
    INPUT in{};
    in.type = INPUT_MOUSE;
    in.mi.dwFlags = MOUSEEVENTF_MOVE;
    in.mi.dx = 0;
    in.mi.dy = 0;
    SendInput(1, &in, sizeof(in));
}

template<class T>
bool number(View s, T& value) {
    if (s.empty()) return false;
    auto end = s.data() + s.size();
    auto result = std::from_chars(s.data(), end, value);
    return result.ec == std::errc{} && result.ptr == end && std::isfinite(value);
}

template<class T, class U>
bool pair_args(View s, T& a, U& b) {
    auto space = s.find(' ');
    return space != View::npos && number(s.substr(0, space), a) && number(s.substr(space+1), b);
}

struct Options {
    std::string token, stop_event;
    int port = 47990;

    bool parse(int argc, char** argv) {
        const char* file = std::getenv("DR_WIN_TOKEN_FILE");
        if (!file) file = "C:\\ProgramData\\DankRelay\\host.token";
        const char* port_arg = std::getenv("DR_WIN_PORT");
        bool no_auth = false;
        for (int i = 1; i < argc; ++i) {
            View arg(argv[i]);
            if (arg == "--no-auth") no_auth = true;
            else if (arg == "--port" && i+1 < argc) port_arg = argv[++i];
            else if (arg == "--token-file" && i+1 < argc) file = argv[++i];
            else if (arg == "--stop-event" && i+1 < argc) stop_event = argv[++i];
            else {
                std::fprintf(stderr, "Usage: dankrelay-win-host.exe [--port N] "
                             "[--token-file PATH | --no-auth] [--version]\n");
                return false;
            }
        }
        if (port_arg && (!number(port_arg, port) || port < 1 || port > 65535)) {
            std::fprintf(stderr, "Invalid TCP port (expected 1..65535)\n");
            return false;
        }
        if (no_auth) {
            std::fprintf(stderr, "WARNING: authentication disabled for local clients\n");
            return true;
        }
        std::ifstream in(file, std::ios::binary);
        char buf[67];
        in.read(buf, sizeof buf);
        token.assign(buf, size_t(in.gcount()));
        if (token.ends_with("\n")) token.pop_back();
        if (token.ends_with("\r")) token.pop_back();
        if (in.bad() || token.size() != 64 ||
            token.find_first_not_of("0123456789abcdefABCDEF") != std::string::npos) {
            std::fprintf(stderr, "Missing, unreadable or invalid token file '%s' "
                         "(expected 64 hex characters)\n", file);
            return false;
        }
        return true;
    }
};

bool authenticated(View line, View token) {
    if (line.size() != 69 || !line.starts_with("AUTH ")) return false;
    volatile unsigned diff = 0;
    for (size_t i = 0; i < 64; ++i)
        diff = diff | unsigned(line[i+5] ^ token[i]);
    return diff == 0;
}

struct Client {
    SOCKET socket;
    std::mutex writer;
    std::atomic<bool> closed{false};
    std::string partial; // reader thread only

    explicit Client(SOCKET s) : socket(s) {}
    ~Client() { closesocket(socket); }
    void disconnect() {
        if (!closed.exchange(true)) shutdown(socket, SD_BOTH);
    }
    bool send_all(const char* data, size_t size) {
        while (size && !closed) {
            int n = send(socket, data, int(std::min<size_t>(size, 65536)), 0);
            if (n <= 0) {
                disconnect();
                return false;
            }
            data += n;
            size -= n;
        }
        return size == 0;
    }
    bool write(View header, const std::vector<uint8_t>& payload = {}) {
        std::lock_guard lock(writer);
        return send_all(header.data(), header.size()) &&
               send_all(reinterpret_cast<const char*>(payload.data()), payload.size());
    }
};
using Peer = std::shared_ptr<Client>;

// A replacement is published only after authentication. Commands and their
// owner move together so queued input cannot migrate to another connection.
struct Bridge {
    std::mutex mutex;
    Peer active;
    std::vector<std::string> commands;
    size_t bytes = 0;
    HANDLE wake = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    ~Bridge() { if (wake) CloseHandle(wake); }

    void replace(Peer next) {
        std::lock_guard lock(mutex);
        if (active) active->disconnect();
        active = next;
        commands.clear();
        bytes = 0;
        SetEvent(wake);
    }
    void enqueue(View line) {
        std::lock_guard lock(mutex);
        if (commands.size() >= 8192 || bytes + line.size() > 4 * max_line) {
            active->disconnect();
            return;
        }
        bytes += line.size();
        commands.emplace_back(line);
        SetEvent(wake);
    }
    Peer take(std::vector<std::string>& batch) {
        std::lock_guard lock(mutex);
        batch.swap(commands);
        bytes = 0;
        return active;
    }
    void clipboard(View b64) {
        Peer client;
        {
            std::lock_guard lock(mutex);
            client = active;
        }
        if (client && b64.size() < max_line && b64.find_first_of("\r\n") == View::npos)
            client->write("clip " + std::string(b64) + "\n");
    }

    void read_loop(SOCKET listener, const std::string& token) {
        Peer pending;
        ULONGLONG deadline = 0;
        while (WaitForSingleObject(stopping, 0) == WAIT_TIMEOUT) {
            if (active && active->closed) replace(nullptr);
            if (pending && GetTickCount64() >= deadline) pending.reset();
            fd_set reads;
            FD_ZERO(&reads);
            if (!pending) FD_SET(listener, &reads);
            if (active) FD_SET(active->socket, &reads);
            if (pending) FD_SET(pending->socket, &reads);
            timeval timeout{0, 50000};
            int ready = select(0, &reads, nullptr, nullptr, &timeout);
            if (ready == SOCKET_ERROR) {
                std::fprintf(stderr, "select failed (%d)\n", WSAGetLastError());
                SetEvent(stopping);
                break;
            }
            if (!ready) continue;
            if (FD_ISSET(listener, &reads)) {
                SOCKET s = accept(listener, nullptr, nullptr);
                if (s == INVALID_SOCKET) continue;
                DWORD ms = 1000;
                BOOL yes = TRUE;
                setsockopt(s, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<char*>(&yes), sizeof yes);
                if (setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, reinterpret_cast<char*>(&ms), sizeof ms)) {
                    closesocket(s);
                    continue;
                }
                pending = std::make_shared<Client>(s);
                deadline = GetTickCount64() + 3000;
                if (token.empty()) {
                    if (pending->write("OK\n")) replace(pending);
                    pending.reset();
                }
                if (!active || !FD_ISSET(active->socket, &reads)) continue;
            }
            Peer peer = pending && FD_ISSET(pending->socket, &reads) ? pending : active;
            char buf[16384];
            int n = recv(peer->socket, buf, sizeof buf, 0);
            if (n <= 0) peer->disconnect();
            else peer->partial.append(buf, size_t(n));
            View rest(peer->partial);
            while (!peer->closed) {
                size_t nl = rest.find('\n');
                if (std::min(nl, rest.size()) > (peer == pending ? 69 : max_line)) {
                    peer->disconnect();
                    break;
                }
                if (nl == View::npos) break;
                View line = rest.substr(0, nl);
                rest.remove_prefix(nl+1);
                if (peer == pending) {
                    if (!authenticated(line, token) || !peer->write("OK\n")) {
                        peer->disconnect();
                        break;
                    }
                    replace(peer);
                    pending.reset();
                } else if (!line.empty()) enqueue(line);
            }
            peer->partial.erase(0, peer->partial.size() - rest.size());
            if (peer == pending && peer->closed) pending.reset();
        }
        replace(nullptr);
    }
};

// Keep the frame deadline independent of command arrivals and encode time.
struct Pacer {
    HANDLE timer = CreateWaitableTimerExW(nullptr, nullptr,
        CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_MODIFY_STATE | SYNCHRONIZE);
    LONGLONG frequency, next = 0;

    Pacer() {
        LARGE_INTEGER f;
        QueryPerformanceFrequency(&f);
        frequency = f.QuadPart;
    }
    ~Pacer() { if (timer) CloseHandle(timer); }

    bool due(bool streaming) {
        if (!streaming) {
            next = 0;
            return false;
        }
        LARGE_INTEGER now;
        QueryPerformanceCounter(&now);
        if (now.QuadPart < next) return false;
        if (!next || now.QuadPart - next >= frequency / 60) next = now.QuadPart;
        next += frequency / 60;
        return true;
    }

    void wait(HANDLE wake) {
        HANDLE handles[] = {stopping, wake, timer};
        DWORD count = 2, timeout = INFINITE;
        if (next) {
            LARGE_INTEGER now, delay;
            QueryPerformanceCounter(&now);
            auto ticks = next - now.QuadPart;
            if (ticks <= 0) return;
            delay.QuadPart = -std::max<LONGLONG>(1, ticks * 10000000 / frequency);
            if (timer && SetWaitableTimer(timer, &delay, 0, nullptr, nullptr, FALSE))
                ++count;
            else timeout = DWORD((ticks * 1000 + frequency - 1) / frequency);
        }
        if (MsgWaitForMultipleObjectsEx(count, handles, timeout, QS_ALLINPUT,
                                        MWMO_INPUTAVAILABLE) == WAIT_FAILED)
            SetEvent(stopping);
    }
};

SOCKET listen_local(int port) {
    SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (s == INVALID_SOCKET) return s;
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(static_cast<u_short>(port));
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    BOOL yes = TRUE;
    if (setsockopt(s, SOL_SOCKET, SO_EXCLUSIVEADDRUSE, reinterpret_cast<char*>(&yes), sizeof yes) ||
        bind(s, reinterpret_cast<sockaddr*>(&addr), sizeof addr) || listen(s, 8)) {
        int err = WSAGetLastError();
        closesocket(s);
        WSASetLastError(err);
        return INVALID_SOCKET;
    }
    return s;
}

bool valid_tile(const CapturedFrame& frame) {
    auto r = frame.dirty;
    return r.x >= 0 && r.y >= 0 && r.w > 0 && r.h > 0 &&
           r.x <= frame.width-r.w && r.y <= frame.height-r.h &&
           int64_t(r.w)*r.h <= int64_t(frame.width)*frame.height/16 &&
           frame.bgra_tile.size() == size_t(r.w)*r.h*4;
}

bool record(Client& client, uint64_t seq, char kind, dr::FrameRect rect,
            const std::vector<uint8_t>& data) {
    char header[128];
    std::snprintf(header, sizeof header, "%llu %c %d %d %d %d %zu\n",
                  static_cast<unsigned long long>(seq), kind, rect.x, rect.y,
                  rect.w, rect.h, data.size());
    return client.write(header, data);
}

struct Host {
    DisplayManager display;
    WinInput input;
    WinClipboard clipboard;
    DxgiCapture capture;
    std::unique_ptr<HevcEncoder> encoder;
    ID3D11Device* encoded_device = nullptr;
    int width = 0, height = 0;
    int bitrate = default_rate;
    bool stream_active = false, force_idr = true;
    uint64_t seq = 0;
    ULONGLONG refresh_after = 0;
    ULONGLONG retry_after = 0;
    CapturedFrame frame;
    EncodedPacket packet;

    void resync() {
        seq = 0;
        force_idr = true;
    }
    void rate(int bps) {
        bitrate = std::clamp(bps, 4'000'000, 100'000'000);
        if (encoder && !encoder->set_bitrate(bitrate)) {
            // Some MFTs accept the rate only at type negotiation.
            encoder.reset();
            resync();
        }
    }
    void detach() {
        input.release_all();
        stream_active = false;
        rate(default_rate);
        resync();
    }
    void reopen() {
        encoder.reset();
        encoded_device = nullptr;
        retry_after = 0;
        display.detect_monitor();
        auto bounds = display.active_monitor();
        input.set_bounds(bounds);
        if (!capture.reinit(bounds.device_name) && !capture.reinit(L""))
            std::fprintf(stderr, "Desktop capture unavailable, retrying on stream start\n");
        refresh_after = GetTickCount64() + 500;
        resync();
    }
    void command(View line) {
        View args = line.substr(1);
        int a, b;
        double x, y;
        switch (line.front()) {
        case 'S':
            if (args.empty()) {
                wake_display();
                stream_active = true;
                resync();
            }
            break;
        case 'D': if (args.empty()) detach(); break;
        case 'U': if (args.empty()) input.release_all(); break;
        case 'V': if (args == "0" || args == "1") resync(); break;
        case 'Q': if (number(args, a)) rate(a); break;
        case 'G':
            if (pair_args(args, a, b)) {
                if (!display.resize(std::clamp(a, 640, 7680), std::clamp(b, 480, 4320)))
                    std::fprintf(stderr, "Display resize failed, using current mode\n");
                reopen();
            }
            break;
        case 'A': if (pair_args(args, x, y)) input.handle_abs_mouse(x, y); break;
        case 'R': if (pair_args(args, x, y)) input.handle_rel_mouse(x, y); break;
        case 'B':
            if (pair_args(args, a, b) && a >= 0 && a <= 4 && (b == 0 || b == 1))
                input.handle_button(a, b != 0);
            break;
        case 'K':
            if (pair_args(args, a, b) && a >= 0 && (b == 0 || b == 1))
                input.handle_key(a, b != 0);
            break;
        case 'W':
            if (pair_args(args, a, b) && (a == 0 || a == 1)) input.handle_wheel(a, b);
            break;
        case 'P':
            if (pair_args(args, a, y) && (a == 0 || a == 1)) input.handle_precise_scroll(a, y);
            break;
        case 'C':
            if (clipboard.set_from_mac_b64(std::string(args))) input.send_ctrl_v();
            break;
        }
    }

    void tick(Client& client) {
        if (GetTickCount64() < retry_after) return;
        if (!capture.acquire(frame, 8, force_idr || seq == 0)) {
            // AcquireNextFrame can time out indefinitely on an unchanged desktop.
            // Recreate duplication only when we owe the viewer a full snapshot.
            if (force_idr && GetTickCount64() >= refresh_after) {
                wake_display();
                reopen();
            }
            return;
        }
        if (!encoder || encoded_device != capture.device() ||
            width != frame.width || height != frame.height) {
            resync();
            width = frame.width;
            height = frame.height;
            display.detect_monitor();
            auto bounds = display.active_monitor();
            bounds.width = width;
            bounds.height = height;
            input.set_bounds(bounds);
            encoded_device = capture.device();
            encoder = std::make_unique<HevcEncoder>();
            if (!encoder->init(encoded_device, width, height, bitrate)) {
                std::fprintf(stderr, "HEVC initialization failed at %dx%d\n", width, height);
                encoder.reset();
                retry_after = GetTickCount64() + 500;
                return;
            }
        }
        if (frame.is_sparse) {
            if (force_idr || !seq || !valid_tile(frame)) {
                resync();
                return;
            }
            if (record(client, seq, 'T', frame.dirty, frame.bgra_tile)) ++seq;
            return;
        }
        auto tex = static_cast<ID3D11Texture2D*>(frame.d3d11_texture);
        bool key = force_idr || !seq;
        if (!tex || !encoder->encode(tex, key, packet) || packet.annexb.empty() ||
            (key && !packet.is_keyframe)) {
            encoder.reset();
            retry_after = GetTickCount64() + 500;
            resync();
            return;
        }
        if (record(client, seq, 'V', {0, 0, width, height}, packet.annexb)) {
            force_idr = false;
            ++seq;
        }
    }

    void run(Bridge& bridge) {
        reopen();
        if (!clipboard.start([&bridge](const std::string& text) { bridge.clipboard(text); }))
            std::fprintf(stderr, "Clipboard listener unavailable\n");
        Pacer pacer;
        Peer current;
        while (WaitForSingleObject(stopping, 0) == WAIT_TIMEOUT) {
            MSG msg;
            while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
                if (msg.message == WM_QUIT) SetEvent(stopping);
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
            std::vector<std::string> batch;
            auto next = bridge.take(batch);
            if (next != current) {
                detach();
                current = next;
            }
            for (auto& line : batch) {
                if (current->closed || WaitForSingleObject(stopping, 0) != WAIT_TIMEOUT) break;
                command(line);
            }
            if (pacer.due(current && !current->closed && stream_active)) tick(*current);
            pacer.wait(bridge.wake);
        }
        detach();
        clipboard.stop();
    }
};
} // namespace

int main(int argc, char** argv) {
    if (argc == 2 && View(argv[1]) == "--version") {
        std::puts("dankrelay-win-host 1 (HEVC)");
        return 0;
    }
    Options options;
    if (!options.parse(argc, argv)) return 2;
    if (!options.stop_event.empty()) {
        std::freopen("C:\\ProgramData\\DankRelay\\logs\\host.log", "a", stderr);
        std::setvbuf(stderr, nullptr, _IONBF, 0);
    }
    stopping = options.stop_event.empty() ? CreateEventW(nullptr, TRUE, FALSE, nullptr)
        : OpenEventA(SYNCHRONIZE | EVENT_MODIFY_STATE, FALSE, options.stop_event.c_str());
    if (!stopping) {
        std::fprintf(stderr, "Cannot open shutdown event (%lu)\n", GetLastError());
        return 1;
    }
    SetConsoleCtrlHandler(stop_handler, TRUE);
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    WSADATA data;
    if (WSAStartup(MAKEWORD(2, 2), &data)) {
        std::fprintf(stderr, "Winsock initialization failed\n");
        return 1;
    }
    SOCKET listener = listen_local(options.port);
    if (listener == INVALID_SOCKET) {
        std::fprintf(stderr, "Cannot listen on 127.0.0.1:%d (%d)\n", options.port, WSAGetLastError());
        WSACleanup();
        return 1;
    }
    std::fprintf(stderr, "Listening on 127.0.0.1:%d\n", options.port);
    {
        Bridge bridge;
        if (!bridge.wake) {
            std::fprintf(stderr, "Cannot create command event (%lu)\n", GetLastError());
            return 1;
        }
        std::thread reader([&] { bridge.read_loop(listener, options.token); });
        Host host;
        host.run(bridge);
        reader.join();
    }
    closesocket(listener);
    WSACleanup();
    SetConsoleCtrlHandler(stop_handler, FALSE);
    CloseHandle(stopping);
    return 0;
}
