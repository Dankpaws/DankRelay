"""Virtual Linux uinput gamepad for DankRelay (Xbox 360 / standard evdev layout).

Zero external dependencies: uses Linux uinput ioctls directly. Lazily creates
the virtual device on the first gamepad packet from the viewer, and destroys
it cleanly on disconnect. Requires user read/write access to /dev/uinput
(e.g. udev rule: KERNEL=="uinput", TAG+="uaccess").
"""
import fcntl
import os
import struct

EV_SYN = 0x00
EV_KEY = 0x01
EV_ABS = 0x03
SYN_REPORT = 0x00

BTN_SOUTH = 0x130
BTN_EAST = 0x131
BTN_NORTH = 0x133
BTN_WEST = 0x134
BTN_TL = 0x136
BTN_TR = 0x137
BTN_SELECT = 0x13A
BTN_START = 0x13B
BTN_MODE = 0x13C
BTN_THUMBL = 0x13D
BTN_THUMBR = 0x13E

ABS_X = 0x00
ABS_Y = 0x01
ABS_Z = 0x02
ABS_RX = 0x03
ABS_RY = 0x04
ABS_RZ = 0x05
ABS_HAT0X = 0x10
ABS_HAT0Y = 0x11

BUS_VIRTUAL = 0x06

# Linux x86_64/arm64 ioctl numbers for <linux/uinput.h>
UI_DEV_CREATE = 0x5501
UI_DEV_DESTROY = 0x5502
UI_DEV_SETUP = 0x405C5503
UI_ABS_SETUP = 0x401C5504
UI_SET_EVBIT = 0x40045564
UI_SET_KEYBIT = 0x40045565
UI_SET_ABSBIT = 0x40045567

BUTTON_BITS = (
    (0, BTN_SOUTH),
    (1, BTN_EAST),
    (2, BTN_WEST),
    (3, BTN_NORTH),
    (4, BTN_TL),
    (5, BTN_TR),
    (6, BTN_SELECT),
    (7, BTN_START),
    (8, BTN_MODE),
    (9, BTN_THUMBL),
    (10, BTN_THUMBR),
)

AXES = (
    (ABS_X, -32767, 32767, 16, 128),
    (ABS_Y, -32767, 32767, 16, 128),
    (ABS_RX, -32767, 32767, 16, 128),
    (ABS_RY, -32767, 32767, 16, 128),
    (ABS_Z, 0, 255, 0, 0),
    (ABS_RZ, 0, 255, 0, 0),
    (ABS_HAT0X, -1, 1, 0, 0),
    (ABS_HAT0Y, -1, 1, 0, 0),
)


_EVENT = struct.Struct("<qqHHi")
_AXIS_CODES = tuple(axis[0] for axis in AXES)
_UNSET_AXES = (None,) * len(AXES)


def _stick(value):
    value = int(value)
    return -32767 if value < -32767 else 32767 if value > 32767 else value


def _trigger(value):
    value = int(value)
    return 0 if value < 0 else 255 if value > 255 else value


def parse_line(line):
    """Parse 'J<hex_buttons> <lx> <ly> <rx> <ry> <lt> <rt>' into validated tuple."""
    parts = line[1:].split()
    if len(parts) != 7:
        return None
    try:
        buttons = int(parts[0], 16) & 0x7FFF
        return (buttons, _stick(parts[1]), _stick(parts[2]),
                _stick(parts[3]), _stick(parts[4]),
                _trigger(parts[5]), _trigger(parts[6]))
    except ValueError:
        return None


class VirtualGamepad:
    def __init__(self):
        self.fd = None
        self.unavailable = False
        self._last_buttons = 0
        self._last_axes = _UNSET_AXES
        capacity = len(BUTTON_BITS) + len(AXES) + 1  # Include SYN_REPORT.
        self._buffer = memoryview(bytearray(capacity * _EVENT.size))

    def _open(self):
        if self.fd is not None:
            return True
        if self.unavailable:
            return False
        try:
            fd = os.open("/dev/uinput", os.O_WRONLY | os.O_NONBLOCK)
        except OSError:
            self.unavailable = True
            return False
        try:
            fcntl.ioctl(fd, UI_SET_EVBIT, EV_KEY)
            fcntl.ioctl(fd, UI_SET_EVBIT, EV_ABS)
            for _, code in BUTTON_BITS:
                fcntl.ioctl(fd, UI_SET_KEYBIT, code)
            for code, lo, hi, fuzz, flat in AXES:
                fcntl.ioctl(fd, UI_SET_ABSBIT, code)
                abs_setup = struct.pack("<Hxxiiiiii", code, 0, lo, hi, fuzz, flat, 0)
                fcntl.ioctl(fd, UI_ABS_SETUP, abs_setup)
            name = b"DankRelay Virtual Gamepad".ljust(80, b"\0")
            dev_setup = struct.pack("<HHHH80sI", BUS_VIRTUAL, 0x045E, 0x028E, 0x0110, name, 0)
            fcntl.ioctl(fd, UI_DEV_SETUP, dev_setup)
            fcntl.ioctl(fd, UI_DEV_CREATE)
            self.fd = fd
            return True
        except OSError:
            os.close(fd)
            self.unavailable = True
            return False

    def _emit(self, buttons, axes):
        buf = self._buffer
        offset = 0
        changed = buttons ^ self._last_buttons
        if changed:
            for bit, code in BUTTON_BITS:
                if changed & (1 << bit):
                    _EVENT.pack_into(buf, offset, 0, 0, EV_KEY, code, (buttons >> bit) & 1)
                    offset += _EVENT.size
        for i, code in enumerate(_AXIS_CODES):
            if axes[i] != self._last_axes[i]:
                _EVENT.pack_into(buf, offset, 0, 0, EV_ABS, code, axes[i])
                offset += _EVENT.size
        if not offset:
            return
        _EVENT.pack_into(buf, offset, 0, 0, EV_SYN, SYN_REPORT, 0)
        offset += _EVENT.size
        try:
            if os.write(self.fd, buf[:offset]) == offset:
                self._last_buttons = buttons
                self._last_axes = axes
        except OSError:
            pass

    def handle(self, line):
        parsed = parse_line(line)
        if not parsed or not self._open():
            return
        buttons, lx, ly, rx, ry, lt, rt = parsed
        hat_x = ((buttons >> 14) & 1) - ((buttons >> 13) & 1)
        hat_y = ((buttons >> 12) & 1) - ((buttons >> 11) & 1)
        axes = (lx, ly, rx, ry, lt, rt, hat_x, hat_y)
        if buttons != self._last_buttons or axes != self._last_axes:
            self._emit(buttons, axes)

    def close(self):
        self._last_buttons = 0
        self._last_axes = _UNSET_AXES
        if self.fd is not None:
            try:
                fcntl.ioctl(self.fd, UI_DEV_DESTROY)
            except OSError:
                pass
            try:
                os.close(self.fd)
            except OSError:
                pass
            self.fd = None
