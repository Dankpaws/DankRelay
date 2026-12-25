#!/bin/bash
set -eu
dst="${DEST:-$HOME/.local/share/dankrelay/desktop1}"
prefix="${PREFIX:-/usr}"
ice="${ICE_PREFIX:-/usr}"
copy_lib() {
    local dir
    for dir in "$1/lib64" "$1/lib" "$1/lib/$(cc -print-multiarch 2>/dev/null || true)"; do
        if [[ -f "$dir/$2" ]]; then
            cp -L "$dir/$2" "$dst/lib64/"
            return
        fi
    done
    echo "Missing $2 under $1" >&2
    return 1
}
if [[ ${1:-} == --plasma ]]; then
    dst="${DEST:-$HOME/.local/share/dankrelay/plasma1}"
    mkdir -p "$dst/lib64"
    install -m755 terminal plasma-session "$dst/"
    cp VERSION updater.py desktop.py probe_link.py host_diag.py quic_host.py gamepad_host.py audio_host.py history.py latency.py plasma-probe.py panel_check.py LICENSE "$dst/"
    for lib in libwlroots-0.20.so libseat.so.1 libliftoff.so.0 libxcb-errors.so.0; do
        copy_lib "$prefix" "$lib"
    done
    exit 0
fi
mkdir -p "$dst/lib64" "$dst/ice"
cp VERSION updater.py terminal desktop.py probe_link.py host_diag.py quic_host.py gamepad_host.py input_test.py LICENSE "$prefix/bin/alacritty" "$ice/bin/icewm" "$dst/"
for lib in libwlroots-0.20.so libseat.so.1 libliftoff.so.0 libxcb-errors.so.0; do
    copy_lib "$prefix" "$lib"
done
copy_lib "$ice" libImlib2.so.1
cp -r "$ice/share/icewm/themes" "$ice/share/icewm/icons" "$dst/ice/"
echo 'Theme="default/default.theme"' > "$dst/ice/theme"
cat > "$dst/ice/menu" <<EOF
prog "Terminal" - $dst/alacritty
prog "Files" - dolphin
prog "Steam" - steam
prog "Vulkan cube" - vkcube --wsi xcb
separator
menuprog "Applications" - $dst/icewm-menu-fdo
EOF
cp "$ice/bin/icewm-menu-fdo" "$dst/"
cat > "$dst/ice/keys" <<EOF
key "Ctrl+Alt+t" $dst/alacritty
key "Ctrl+Alt+f" dolphin
EOF
cat > "$dst/ice/toolbar" <<EOF
prog "Terminal" utilities-terminal $dst/alacritty
prog "Files" system-file-manager dolphin
prog "Steam" steam steam
EOF
cat > "$dst/ice/preferences" <<EOF
ShowLogoutMenu=0
ShowLogoutSubMenu=0
TaskBarShowMailboxStatus=0
TaskBarShowNetStatus=0
TaskBarShowCPUStatus=0
EOF
