#ifndef NOMINMAX
#define NOMINMAX
#endif
#include "display_mgr.h"
#include <windows.h>
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cwctype>
#include <tuple>

namespace dr {
namespace {

bool virtual_device(const DISPLAY_DEVICEW& device) {
    std::wstring name = std::wstring(device.DeviceString) + L" " + device.DeviceID;
    for (auto& c : name) c = std::towlower(c);
    for (auto pattern : {L"mttvdd", L"virtual display", L"indirect", L"iddsample", L"sudovda"})
        if (name.find(pattern) != std::wstring::npos) return true;
    return false;
}

bool virtual_adapter(const DISPLAY_DEVICEW& adapter) {
    if (virtual_device(adapter)) return true;
    DISPLAY_DEVICEW monitor{};
    monitor.cb = sizeof(monitor);
    for (DWORD i = 0; EnumDisplayDevicesW(adapter.DeviceName, i, &monitor, 0); ++i)
        if ((monitor.StateFlags & DISPLAY_DEVICE_ACTIVE) && virtual_device(monitor)) return true;
    return false;
}

bool read_mode(MonitorBounds& b) {
    DEVMODEW mode{};
    mode.dmSize = sizeof(mode);
    if (!EnumDisplaySettingsW(b.device_name.c_str(), ENUM_CURRENT_SETTINGS, &mode) ||
        !mode.dmPelsWidth || !mode.dmPelsHeight) return false;
    b.left = mode.dmPosition.x;
    b.top = mode.dmPosition.y;
    b.width = static_cast<int>(mode.dmPelsWidth);
    b.height = static_cast<int>(mode.dmPelsHeight);
    return true;
}

void attach_desktop() {
    HDESK d = OpenInputDesktop(0, FALSE, GENERIC_ALL);
    if (!d) d = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS | DESKTOP_SWITCHDESKTOP);
    if (d) {
        SetThreadDesktop(d);
        CloseDesktop(d);
    }
}

bool make_primary(const MonitorBounds& target) {
    if (target.left == 0 && target.top == 0) return true;
    attach_desktop();
    LONG sdc = SetDisplayConfig(0, nullptr, 0, nullptr, SDC_TOPOLOGY_EXTERNAL | SDC_APPLY);
    std::fprintf(stderr, "DisplayManager: SDC_TOPOLOGY_EXTERNAL=%ld\n", sdc);
    if (sdc == ERROR_SUCCESS) return true;
    int offset_x = target.left;
    int offset_y = target.top;
    bool changed = false;
    DISPLAY_DEVICEW adapter{};
    adapter.cb = sizeof(adapter);
    for (DWORD i = 0; EnumDisplayDevicesW(nullptr, i, &adapter, 0); ++i) {
        if (!(adapter.StateFlags & DISPLAY_DEVICE_ATTACHED_TO_DESKTOP) ||
            (adapter.StateFlags & DISPLAY_DEVICE_MIRRORING_DRIVER)) continue;
        DEVMODEW mode{};
        mode.dmSize = sizeof(mode);
        if (!EnumDisplaySettingsW(adapter.DeviceName, ENUM_CURRENT_SETTINGS, &mode)) continue;
        mode.dmFields = DM_POSITION;
        mode.dmPosition.x -= offset_x;
        mode.dmPosition.y -= offset_y;
        DWORD flags = CDS_UPDATEREGISTRY | CDS_NORESET;
        if (_wcsicmp(adapter.DeviceName, target.device_name.c_str()) == 0) {
            mode.dmPosition.x = 0;
            mode.dmPosition.y = 0;
            flags |= CDS_SET_PRIMARY;
        }
        if (ChangeDisplaySettingsExW(adapter.DeviceName, &mode, nullptr, flags, nullptr) == DISP_CHANGE_SUCCESSFUL)
            changed = true;
    }
    if (!changed) return false;
    return ChangeDisplaySettingsExW(nullptr, nullptr, nullptr, 0, nullptr) == DISP_CHANGE_SUCCESSFUL;
}

} // namespace

MonitorBounds DisplayManager::active_monitor() const { return active; }

bool DisplayManager::detect_monitor() {
    MonitorBounds primary_mon, vdd_mon, fallback_mon;
    DISPLAY_DEVICEW adapter{};
    adapter.cb = sizeof(adapter);
    for (DWORD i = 0; EnumDisplayDevicesW(nullptr, i, &adapter, 0); ++i) {
        if (!(adapter.StateFlags & DISPLAY_DEVICE_ATTACHED_TO_DESKTOP) ||
            (adapter.StateFlags & DISPLAY_DEVICE_MIRRORING_DRIVER)) continue;
        MonitorBounds candidate;
        candidate.device_name = adapter.DeviceName;
        if (!read_mode(candidate)) continue;
        candidate.is_virtual = virtual_adapter(adapter);
        bool is_primary = (adapter.StateFlags & DISPLAY_DEVICE_PRIMARY_DEVICE) != 0 ||
                          (candidate.left == 0 && candidate.top == 0);
        if (candidate.is_virtual && vdd_mon.device_name.empty()) vdd_mon = candidate;
        if (is_primary && primary_mon.device_name.empty()) primary_mon = candidate;
        if (fallback_mon.device_name.empty()) fallback_mon = candidate;
    }
    if (!vdd_mon.device_name.empty() && (vdd_mon.left != 0 || vdd_mon.top != 0)) {
        if (make_primary(vdd_mon)) {
            read_mode(vdd_mon);
            if (vdd_mon.left == 0 && vdd_mon.top == 0) primary_mon = vdd_mon;
        }
    }
    if (!primary_mon.device_name.empty()) active = primary_mon;
    else if (!vdd_mon.device_name.empty()) active = vdd_mon;
    else active = fallback_mon;
    return !active.device_name.empty();
}

bool DisplayManager::resize(int width, int height, int hz) {
    if (active.device_name.empty() && !detect_monitor()) return false;
    width = std::clamp(width, 640, 7680);
    height = std::clamp(height, 480, 4320);
    if (hz <= 0) hz = 60;
    const auto device = active.device_name.c_str();
    auto apply = [&](DEVMODEW mode) {
        if (ChangeDisplaySettingsExW(device, &mode, nullptr, CDS_UPDATEREGISTRY, nullptr)
            != DISP_CHANGE_SUCCESSFUL) return false;
        active.width = static_cast<int>(mode.dmPelsWidth);
        active.height = static_cast<int>(mode.dmPelsHeight);
        read_mode(active); // Changing modes may also move the monitor.
        return true;
    };

    DEVMODEW best{};
    std::tuple<long long, long long, int> best_score{};
    for (DWORD i = 0; ; ++i) {
        DEVMODEW mode{};
        mode.dmSize = sizeof(mode);
        if (!EnumDisplaySettingsW(device, i, &mode)) break;
        if (mode.dmPelsWidth < 640 || mode.dmPelsWidth > 7680 ||
            mode.dmPelsHeight < 480 || mode.dmPelsHeight > 4320) continue;
        long long dx = static_cast<int>(mode.dmPelsWidth) - width;
        long long dy = static_cast<int>(mode.dmPelsHeight) - height;
        auto score = std::tuple{dx * dx + dy * dy,
            std::abs(static_cast<long long>(mode.dmDisplayFrequency) - hz),
            -static_cast<int>(mode.dmBitsPerPel)};
        if (!best.dmSize || score < best_score) {
            best = mode;
            best_score = score;
        }
    }
    // Some virtual drivers accept custom resolutions absent from the mode list.
    if (active.is_virtual && (!best.dmSize || std::get<0>(best_score) != 0 ||
                              std::get<1>(best_score) != 0)) {
        DEVMODEW exact{};
        exact.dmSize = sizeof(exact);
        exact.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY;
        exact.dmPelsWidth = width;
        exact.dmPelsHeight = height;
        exact.dmDisplayFrequency = hz;
        if (apply(exact)) return true;
    }
    if (!best.dmSize) return false;
    best.dmFields &= DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYFREQUENCY |
                     DM_BITSPERPEL | DM_DISPLAYFLAGS;
    return apply(best);
}

} // namespace dr
