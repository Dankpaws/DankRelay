#!/usr/bin/env bash
# Preflight dependency checker for the DankRelay Linux host.
set -u
case "${1:-}" in
    --json|--deploy)
        if [ "$1" = --deploy ]; then shift; fi
        exec python3 "$(dirname "$0")/deploy_probe.py" "$@" ;;
esac

PREFIX="${PREFIX:-/usr}"
CUDA="${CUDA:-/usr/local/cuda}"
MISSING=0

ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$1"; }
fail() { printf '  \033[31m✗\033[0m %s\n' "$1"; MISSING=$((MISSING + 1)); }

echo "DankRelay Linux host preflight check (PREFIX=$PREFIX, CUDA=$CUDA)"
echo

echo "GPU & Hardware Encode:"
nvidia_node=""
if [ -n "${DR_RENDER_NODE:-}" ]; then
    nvidia_node="$DR_RENDER_NODE"
else
    for f in /sys/class/drm/renderD*/device/vendor; do
        if [ -r "$f" ] && grep -qi "0x10de" "$f"; then
            nvidia_node="/dev/dri/$(basename "$(dirname "$(dirname "$f")")")"
            break
        fi
    done
fi
if [ -n "$nvidia_node" ] && [ -r "$nvidia_node" ] && [ -w "$nvidia_node" ]; then
    ok "NVIDIA render node (rw): $nvidia_node"
else
    fail "No read/write NVIDIA render node (set DR_RENDER_NODE=... if needed; check video/render group membership)"
fi
ldconfig -p 2>/dev/null | grep -q "libnvidia-encode.so.1" && ok "libnvidia-encode.so.1" || fail "libnvidia-encode.so.1 (NVIDIA driver)"
[ -f "$CUDA/include/cuda.h" ] && ok "CUDA header ($CUDA/include/cuda.h)" || fail "CUDA header ($CUDA/include/cuda.h)"
if [ -f "$PREFIX/include/ffnvcodec/nvEncodeAPI.h" ] || [ -f "/usr/include/ffnvcodec/nvEncodeAPI.h" ]; then
    ok "ffnvcodec/nvEncodeAPI.h"
else
    fail "ffnvcodec/nvEncodeAPI.h (nv-codec-headers)"
fi

echo
echo "Build & Install Dependencies:"
for cmd in cc make pkg-config; do
    command -v "$cmd" >/dev/null 2>&1 && ok "$cmd" || fail "$cmd"
done
if [ -x "$PREFIX/bin/wayland-scanner" ] || command -v wayland-scanner >/dev/null 2>&1; then
    ok "wayland-scanner"
else
    warn "wayland-scanner missing (only needed for optional protocol/test targets)"
fi
if [ -f "$PREFIX/include/wlroots-0.20/wlr/types/wlr_compositor.h" ]; then
    ok "wlroots 0.20 headers ($PREFIX/include/wlroots-0.20)"
else
    fail "wlroots 0.20 headers (set PREFIX=... if installed outside /usr)"
fi
for lib in libwlroots-0.20.so libseat.so.1 libliftoff.so.0 libxcb-errors.so.0; do
    if [ -e "$PREFIX/lib64/$lib" ]; then
        ok "$PREFIX/lib64/$lib"
    else
        fail "$PREFIX/lib64/$lib (required by install-desktop.sh)"
    fi
done

echo
echo "Runtime (Session, Plasma, Audio, Clipboard):"
if [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -d "${XDG_RUNTIME_DIR:-}" ]; then
    ok "XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR"
else
    fail "XDG_RUNTIME_DIR not set or missing (check systemd/logind user session)"
fi
if command -v systemctl >/dev/null 2>&1 && systemctl --user status >/dev/null 2>&1; then
    ok "systemd --user manager active"
else
    warn "systemd --user manager not reachable (enable linger or log in via systemd-logind)"
fi
for cmd in kwin_wayland plasmashell Xwayland pipewire wireplumber pipewire-pulse parec wl-copy wl-paste dbus-run-session dbus-update-activation-environment; do
    command -v "$cmd" >/dev/null 2>&1 && ok "$cmd" || fail "$cmd"
done

echo
echo "Python 3 Packages (Opus & QUIC):"
if python3 -c "import av, numpy; av.Codec('libopus', 'w')" 2>/dev/null; then
    ok "PyAV (with libopus encoder) + NumPy"
else
    warn "PyAV (with libopus) / NumPy missing (audio will fall back to PCM)"
fi
if python3 -c "import sys; sys.path.append('$HOME/.local/share/dankrelay/plasma1/quic_lib'); import aioquic" 2>/dev/null; then
    ok "aioquic (multi-stream QUIC transport)"
else
    warn "aioquic missing (transport will fall back to SSH; install via: uv pip install --target ~/.local/share/dankrelay/plasma1/quic_lib aioquic)"
fi

echo
echo "Optional (Gamepad Passthrough):"
if [ -w /dev/uinput ]; then
    ok "/dev/uinput writable by $USER (PS5/Xbox controller passthrough ready)"
else
    warn "/dev/uinput not writable by $USER — for headless SSH sessions, add your user to a group with rw access (e.g. GROUP=\"input\", MODE=\"0660\" in /etc/udev/rules.d/70-dankrelay-uinput.rules, then reload udev and re-login)"
fi

echo
if [ "$MISSING" -eq 0 ]; then
    echo "All required dependencies present! Build with:"
    echo "  make PREFIX=$PREFIX terminal && PREFIX=$PREFIX bash ./install-desktop.sh --plasma"
else
    echo "$MISSING required item(s) missing."
    echo "  Fedora: sudo dnf install gcc make wlroots-devel wayland-devel pixman-devel libdrm-devel libxkbcommon-devel mesa-libEGL-devel mesa-libGL-devel mesa-libgbm-devel kwin pipewire pipewire-utils wl-clipboard"
    echo "  Arch:   sudo pacman -S base-devel wlroots0.20 wayland pixman libdrm libxkbcommon mesa kwin pipewire wl-clipboard ffnvcodec-headers"
    exit 1
fi
