#ifndef NOMINMAX
#define NOMINMAX
#endif
#include "input.h"
#include <windows.h>
#include <array>
#include <algorithm>
#include <cmath>
#include <iterator>

namespace dr {
namespace {

struct Key {
    WORD scan;
    WORD vk;
    bool extended;
};

constexpr auto keys = [] {
    std::array<Key, 256> table{};
    // For evdev 1..83, the code itself is the Set 1 make code.
    constexpr WORD vk[] = {
        0, VK_ESCAPE, '1','2','3','4','5','6','7','8','9','0',
        VK_OEM_MINUS, VK_OEM_PLUS, VK_BACK, VK_TAB,
        'Q','W','E','R','T','Y','U','I','O','P', VK_OEM_4, VK_OEM_6,
        VK_RETURN, VK_LCONTROL, 'A','S','D','F','G','H','J','K','L',
        VK_OEM_1, VK_OEM_7, VK_OEM_3, VK_LSHIFT, VK_OEM_5,
        'Z','X','C','V','B','N','M', VK_OEM_COMMA, VK_OEM_PERIOD, VK_OEM_2,
        VK_RSHIFT, VK_MULTIPLY, VK_LMENU, VK_SPACE, VK_CAPITAL,
        VK_F1, VK_F2, VK_F3, VK_F4, VK_F5, VK_F6, VK_F7, VK_F8, VK_F9, VK_F10,
        VK_NUMLOCK, VK_SCROLL, VK_NUMPAD7, VK_NUMPAD8, VK_NUMPAD9, VK_SUBTRACT,
        VK_NUMPAD4, VK_NUMPAD5, VK_NUMPAD6, VK_ADD, VK_NUMPAD1, VK_NUMPAD2,
        VK_NUMPAD3, VK_NUMPAD0, VK_DECIMAL
    };
    static_assert(std::size(vk) == 84);
    for (WORD i = 1; i < std::size(vk); ++i)
        table[i] = {i, vk[i], i == 69}; // Num Lock is extended on Windows.
    table[87]  = {0x57, VK_F11, false};
    table[88]  = {0x58, VK_F12, false};
    table[96]  = {0x1c, VK_RETURN, true};
    table[97]  = {0x1d, VK_RCONTROL, true};
    table[98]  = {0x35, VK_DIVIDE, true};
    table[100] = {0x38, VK_RMENU, true};
    table[102] = {0x47, VK_HOME, true};
    table[103] = {0x48, VK_UP, true};
    table[104] = {0x49, VK_PRIOR, true};
    table[105] = {0x4b, VK_LEFT, true};
    table[106] = {0x4d, VK_RIGHT, true};
    table[107] = {0x4f, VK_END, true};
    table[108] = {0x50, VK_DOWN, true};
    table[109] = {0x51, VK_NEXT, true};
    table[110] = {0x52, VK_INSERT, true};
    table[111] = {0x53, VK_DELETE, true};
    table[125] = {0x5b, VK_LWIN, true};
    table[126] = {0x5c, VK_RWIN, true};
    return table;
}();

INPUT keyboard(int code, bool pressed) {
    const Key k = keys[code];
    INPUT event{};
    event.type = INPUT_KEYBOARD;
    event.ki.wScan = k.scan;
    event.ki.wVk = k.vk; // Ignored for KEYEVENTF_SCANCODE.
    event.ki.dwFlags = KEYEVENTF_SCANCODE | (k.extended ? KEYEVENTF_EXTENDEDKEY : 0)
                    | (pressed ? 0 : KEYEVENTF_KEYUP);
    return event;
}

bool mouse(DWORD flags, LONG x = 0, LONG y = 0, DWORD data = 0) {
    INPUT event{};
    event.type = INPUT_MOUSE;
    event.mi.dx = x;
    event.mi.dy = y;
    event.mi.dwFlags = flags;
    event.mi.mouseData = data;
    return SendInput(1, &event, sizeof(INPUT)) == 1;
}

LONG normalize(double value, int offset, int size, int origin, int span) {
    double pixel = std::clamp(std::round(value), 0.0, size - 1.0) + offset - origin;
    // Aim at the pixel center to avoid rounding into the adjacent pixel.
    return static_cast<LONG>(std::clamp((pixel + 0.5) * 65536.0 / span, 0.0, 65535.0));
}

LONG accumulate(double& remainder, double delta) {
    remainder += delta;
    LONG whole = static_cast<LONG>(remainder);
    remainder -= whole;
    return whole;
}

void wheel(int axis, LONG units) {
    if (units)
        mouse(axis ? MOUSEEVENTF_HWHEEL : MOUSEEVENTF_WHEEL, 0, 0,
              static_cast<DWORD>(axis ? -units : units));
}

void send_sas() {
    HANDLE ev = OpenEventW(EVENT_MODIFY_STATE, FALSE, L"Global\\DankRelaySAS");
    if (ev) {
        SetEvent(ev);
        CloseHandle(ev);
        return;
    }
    using SendSasFn = VOID (WINAPI*)(BOOL);
    static SendSasFn fn = []() -> SendSasFn {
        HMODULE mod = LoadLibraryW(L"sas.dll");
        return mod ? reinterpret_cast<SendSasFn>(reinterpret_cast<void*>(GetProcAddress(mod, "SendSAS"))) : nullptr;
    }();
    if (fn) fn(FALSE);
}

} // namespace

void WinInput::set_bounds(const MonitorBounds& b) { bounds = b; }

void WinInput::handle_key(int code, bool pressed) {
    if (code < 1 || code >= 256 || !keys[code].scan || down[code] == pressed) return;
    if (pressed && (code == 111 || code == 14) && (down[56] || down[100]) &&
        (down[29] || down[97] || down[125] || down[126])) {
        release_all();
        send_sas();
        return;
    }
    INPUT event = keyboard(code, pressed);
    if (SendInput(1, &event, sizeof(INPUT)) == 1) down[code] = pressed;
}

void WinInput::handle_abs_mouse(double x, double y) {
    if (!std::isfinite(x) || !std::isfinite(y) || bounds.width <= 0 || bounds.height <= 0) return;
    const int w = GetSystemMetrics(SM_CXVIRTUALSCREEN);
    const int h = GetSystemMetrics(SM_CYVIRTUALSCREEN);
    if (w <= 0 || h <= 0) return;
    mouse(MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK | MOUSEEVENTF_MOVE,
          normalize(x, bounds.left, bounds.width, GetSystemMetrics(SM_XVIRTUALSCREEN), w),
          normalize(y, bounds.top, bounds.height, GetSystemMetrics(SM_YVIRTUALSCREEN), h));
}

void WinInput::handle_rel_mouse(double dx, double dy) {
    if (!(std::abs(dx) <= 65535 && std::abs(dy) <= 65535)) return;
    LONG x = accumulate(remainder_x, dx), y = accumulate(remainder_y, dy);
    if (x || y) mouse(MOUSEEVENTF_MOVE, x, y);
}

void WinInput::handle_button(int btn, bool pressed) {
    static constexpr DWORD flags[][2] = {
        {MOUSEEVENTF_LEFTUP, MOUSEEVENTF_LEFTDOWN},
        {MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_RIGHTDOWN},
        {MOUSEEVENTF_MIDDLEUP, MOUSEEVENTF_MIDDLEDOWN},
        {MOUSEEVENTF_XUP, MOUSEEVENTF_XDOWN},
        {MOUSEEVENTF_XUP, MOUSEEVENTF_XDOWN}
    };
    if (btn < 0 || btn >= 5 || buttons[btn] == pressed) return;
    if (mouse(flags[btn][pressed], 0, 0, btn == 3 ? XBUTTON1 : btn == 4 ? XBUTTON2 : 0))
        buttons[btn] = pressed;
}

void WinInput::handle_wheel(int axis, int steps) {
    if ((axis == 0 || axis == 1) && steps >= -65535 && steps <= 65535)
        wheel(axis, steps * WHEEL_DELTA);
}

void WinInput::handle_precise_scroll(int axis, double delta) {
    if ((axis == 0 || axis == 1) && std::abs(delta) <= 65535)
        wheel(axis, accumulate(scroll[axis], delta * (WHEEL_DELTA / 15.0)));
}

void WinInput::release_all() {
    for (int i = 1; i < 256; ++i) if (down[i]) handle_key(i, false);
    for (int i = 0; i < 5; ++i) if (buttons[i]) handle_button(i, false);
    remainder_x = remainder_y = scroll[0] = scroll[1] = 0;
}

void WinInput::send_ctrl_v() {
    // Command-V normally arrives between a forwarded Ctrl press and release.
    const bool held = down[29] || down[97];
    INPUT events[] = {keyboard(29, true), keyboard(47, true),
                      keyboard(47, false), keyboard(29, false)};
    UINT sent = SendInput(held ? 2 : 4, events + (held ? 1 : 0), sizeof(INPUT));
    if (!sent) return;
    if (!held) down[29] = sent < 4;
    down[47] = sent == (held ? 1u : 2u);
    if (down[47]) handle_key(47, false);
    if (!held && down[29]) handle_key(29, false);
}

} // namespace dr
