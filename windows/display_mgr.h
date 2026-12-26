#pragma once
#include "dr_win_common.h"

namespace dr {

class DisplayManager {
public:
    MonitorBounds active_monitor() const;
    bool detect_monitor();
    bool resize(int width, int height, int hz = 60);

private:
    MonitorBounds active;
};

} // namespace dr
