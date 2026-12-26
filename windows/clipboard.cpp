#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include "clipboard.h"
#include <windows.h>
#include <algorithm>
#include <future>
#include <utility>

namespace dr {
namespace {

constexpr size_t limit = 262144;
constexpr char alphabet[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

std::string encode(const std::string& text) {
    std::string result;
    result.reserve((text.size() + 2) / 3 * 4);
    unsigned bits = 0, count = 0;
    for (unsigned char c : text) {
        bits = (bits << 8) | c;
        count += 8;
        while (count >= 6) {
            count -= 6;
            result += alphabet[(bits >> count) & 63];
        }
    }
    if (count) result += alphabet[(bits << (6 - count)) & 63];
    while (result.size() % 4) result += '=';
    return result;
}

std::string decode(const std::string& b64) {
    if (b64.empty() || b64.size() % 4 || b64.size() > (limit + 2) / 3 * 4) return {};
    size_t end = b64.size();
    if (b64[end - 1] == '=') --end;
    if (b64[end - 1] == '=') --end;
    std::string result;
    result.reserve(end * 3 / 4);
    unsigned bits = 0, count = 0;
    for (size_t i = 0; i < end; ++i) {
        unsigned char c = b64[i];
        unsigned value;
        if (c >= 'A' && c <= 'Z') value = c - 'A';
        else if (c >= 'a' && c <= 'z') value = c - 'a' + 26;
        else if (c >= '0' && c <= '9') value = c - '0' + 52;
        else if (c == '+') value = 62;
        else if (c == '/') value = 63;
        else return {};
        bits = (bits << 6) | value;
        count += 6;
        if (count >= 8) {
            count -= 8;
            char byte = static_cast<char>((bits >> count) & 255);
            if (!byte || result.size() == limit) return {};
            result += byte;
        }
    }
    if (bits & ((1u << count) - 1)) return {}; // Nonzero padding bits.
    return result;
}

struct ClipboardLock {
    bool opened = false;
    explicit ClipboardLock(HWND owner) {
        for (int attempt = 0; attempt < 10; ++attempt) {
            if (OpenClipboard(owner)) {
                opened = true;
                break;
            }
            Sleep(5);
        }
    }
    ~ClipboardLock() { if (opened) CloseClipboard(); }
};

std::string read_text() {
    HANDLE data = GetClipboardData(CF_UNICODETEXT);
    if (!data) return {};
    const size_t capacity = std::min<size_t>(GlobalSize(data) / sizeof(wchar_t), limit + 1);
    auto ptr = static_cast<const wchar_t*>(GlobalLock(data));
    if (!ptr) return {};
    const auto end = std::find(ptr, ptr + capacity, L'\0');
    std::wstring wide;
    if (end != ptr + capacity) wide.assign(ptr, end);
    GlobalUnlock(data);
    if (wide.empty()) return {};
    const int len = static_cast<int>(wide.size());
    int n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, wide.data(), len,
                                nullptr, 0, nullptr, nullptr);
    if (n <= 0 || n > static_cast<int>(limit)) return {};
    std::string text(n, '\0');
    if (WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, wide.data(), len,
                            text.data(), n, nullptr, nullptr) != n) return {};
    return text;
}

} // namespace

WinClipboard::~WinClipboard() { stop(); }

bool WinClipboard::start(Callback on_local_copy) {
    if (listener.joinable() || !on_local_copy) return false;
    std::promise<bool> ready;
    auto result = ready.get_future();
    try {
        listener = std::thread([this, callback = std::move(on_local_copy),
                                ready = std::move(ready)]() mutable {
            // Clipboard updates are posted messages, so the loop can handle
            // them directly without registering a process-wide window class.
            HWND hwnd = CreateWindowExW(0, L"STATIC", L"DankRelay Clipboard", 0,
                0, 0, 0, 0, HWND_MESSAGE, nullptr, GetModuleHandleW(nullptr), nullptr);
            if (!hwnd || !AddClipboardFormatListener(hwnd)) {
                if (hwnd) DestroyWindow(hwnd);
                ready.set_value(false);
                return;
            }
            window = hwnd;
            ready.set_value(true);
            MSG msg{};
            while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
                if (msg.hwnd != hwnd || msg.message != WM_CLIPBOARDUPDATE) {
                    TranslateMessage(&msg);
                    DispatchMessageW(&msg);
                    continue;
                }
                std::string text;
                {
                    ClipboardLock lock(hwnd);
                    if (!lock.opened || !IsClipboardFormatAvailable(CF_UNICODETEXT)) continue;
                    text = read_text();
                    if (text.empty()) continue;
                    std::lock_guard guard(text_mutex);
                    if (GetClipboardOwner() == hwnd && text == last_mac_text) continue;
                }
                callback(encode(text));
            }
            RemoveClipboardFormatListener(hwnd);
            DestroyWindow(hwnd);
        });
    } catch (const std::system_error&) {
        return false;
    }
    if (result.get()) return true;
    listener.join();
    return false;
}

void WinClipboard::stop() {
    if (!listener.joinable()) return;
    DWORD id = GetWindowThreadProcessId(static_cast<HWND>(window), nullptr);
    if (id) {
        while (!PostThreadMessageW(id, WM_QUIT, 0, 0) && GetLastError() == ERROR_NOT_ENOUGH_QUOTA)
            Sleep(1);
    }
    if (listener.get_id() == std::this_thread::get_id()) return;
    listener.join();
    window = nullptr;
}

bool WinClipboard::set_from_mac_b64(const std::string& b64_utf8) {
    HWND hwnd = static_cast<HWND>(window);
    if (!hwnd) return false;
    auto text = decode(b64_utf8);
    if (text.empty()) return false;
    const int len = static_cast<int>(text.size());
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text.data(), len, nullptr, 0);
    if (n <= 0) return false;
    HGLOBAL data = GlobalAlloc(GMEM_MOVEABLE, (n + 1) * sizeof(wchar_t));
    if (!data) return false;
    auto ptr = static_cast<wchar_t*>(GlobalLock(data));
    if (!ptr) {
        GlobalFree(data);
        return false;
    }
    bool valid = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text.data(), len, ptr, n) == n;
    ptr[n] = L'\0';
    GlobalUnlock(data);
    if (valid) {
        ClipboardLock lock(hwnd);
        if (lock.opened && EmptyClipboard() && SetClipboardData(CF_UNICODETEXT, data)) {
            std::lock_guard guard(text_mutex);
            last_mac_text = std::move(text);
            return true; // Windows owns the allocation.
        }
    }
    GlobalFree(data);
    return false;
}

} // namespace dr
