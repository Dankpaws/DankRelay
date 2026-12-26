#pragma once
#include "dr_win_common.h"

namespace dr {

class WinInput {
public:
    void set_bounds(const MonitorBounds& b);
    void handle_key(int evdev_code, bool pressed);
    void handle_abs_mouse(double x, double y);
    void handle_rel_mouse(double dx, double dy);
    void handle_button(int btn, bool pressed);
    void handle_wheel(int axis, int steps);
    void handle_precise_scroll(int axis, double delta);
    void release_all();
    void send_ctrl_v();

private:
    MonitorBounds bounds;
    bool down[256]{};
    bool buttons[5]{};
    double remainder_x{}, remainder_y{};
    double scroll[2]{};
};

} // namespace dr
