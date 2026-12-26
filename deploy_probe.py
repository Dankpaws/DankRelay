"""Read-only Linux host checks. Also runs over SSH as python3 - before sync."""
import argparse
import ctypes
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys

PACKAGES = {
    "fedora": (
        "sudo dnf install gcc make pkgconf-pkg-config wlroots-devel wayland-devel zlib-ng-compat-devel "
        "pixman-devel libdrm-devel libxkbcommon-devel mesa-libEGL-devel mesa-libGL-devel "
        "mesa-libgbm-devel libseat libliftoff xcb-util-errors xorg-x11-server-Xwayland "
        "dbus-daemon python3 nv-codec-headers",
        "kwin plasma-workspace pipewire pipewire-pulseaudio wireplumber pulseaudio-utils wl-clipboard",
        "icewm alacritty imlib2", "python3-pip"),
    "arch": (
        "sudo pacman -S --needed base-devel wlroots0.20 wayland pixman libdrm libxkbcommon zlib "
        "mesa seatd libliftoff xcb-util-errors xorg-xwayland dbus python cuda ffnvcodec-headers",
        "kwin plasma-workspace pipewire pipewire-pulse wireplumber libpulse wl-clipboard",
        "icewm alacritty imlib2", "python-pip"),
    "debian": (
        "sudo apt install build-essential pkg-config libwlroots-0.20-dev libwayland-dev zlib1g-dev "
        "libpixman-1-dev libdrm-dev libxkbcommon-dev libegl-dev libgl-dev libgbm-dev "
        "libseat1 libliftoff0 libxcb-errors0 xwayland dbus-daemon dbus-user-session "
        "python3 libffmpeg-nvenc-dev nvidia-cuda-toolkit",
        "kwin-wayland plasma-workspace pipewire pipewire-pulse wireplumber pulseaudio-utils wl-clipboard",
        "icewm alacritty libimlib2", "python3-pip"),
}
PACKAGES["ubuntu"] = PACKAGES["debian"]
LINGER = 'sudo loginctl enable-linger "$USER"'
UINPUT = """sudo groupadd -f dankrelay-input && sudo usermod -aG dankrelay-input "$USER" && echo 'KERNEL=="uinput", GROUP="dankrelay-input", MODE="0660", OPTIONS+="static_node=uinput"' | sudo tee /etc/udev/rules.d/99-dankrelay-uinput.rules && sudo udevadm control --reload-rules && sudo modprobe uinput && sudo udevadm trigger --name-match=uinput"""


def command(*args):
    try:
        return subprocess.check_output(args, text=True, stderr=subprocess.DEVNULL,
                                       timeout=4).strip()
    except (OSError, subprocess.SubprocessError):
        return None


def imports(code):
    return command(sys.executable, "-B", "-c", code) is not None


def library(name):
    try:
        ctypes.CDLL(name)
        return True
    except OSError:
        return False


def render_node():
    if os.getenv("DR_RENDER_NODE"):
        return os.environ["DR_RENDER_NODE"]
    for vendor in sorted(Path("/sys/class/drm").glob("renderD*/device/vendor")):
        try:
            if vendor.read_text().strip().lower() == "0x10de":
                return "/dev/dri/" + vendor.parents[1].name
        except OSError:
            continue


def probe(args):
    prefix = Path(args.prefix)
    ice = Path(os.getenv("ICE_PREFIX", "/usr"))
    multi = command("cc", "-print-multiarch") or ""
    cuda = Path(os.getenv("CUDA", "/opt/cuda" if Path("/opt/cuda/include/cuda.h").exists()
                          else "/usr/local/cuda"))
    try:
        distro = platform.freedesktop_os_release()["ID"]
    except (OSError, AttributeError, KeyError):
        distro = "unknown"
    dst = Path.home() / ".local/share/dankrelay" / ("plasma1" if args.de == "plasma" else "desktop1")
    installed = (dst / "desktop.py").is_file() and os.access(dst / "terminal", os.X_OK)
    version = dst / "VERSION"
    node = render_node()
    gpu = bool(node and os.access(node, os.R_OK | os.W_OK))
    nvenc = library("libnvidia-encode.so.1")
    systemd = command("systemctl", "--user", "is-active", "default.target") is not None
    linger = command("loginctl", "show-user", os.getenv("USER") or str(os.getuid()),
                     "-p", "Linger") == "Linger=yes"

    def missing_commands(names):
        return [name for name in names.split() if not shutil.which(name)]

    def missing_libs(root, names):
        dirs = [root / "lib64", root / "lib", root / "lib" / multi]
        return [name for name in names.split() if not any((d / name).is_file() for d in dirs)]

    audio = missing_commands("pipewire wireplumber pipewire-pulse parec")
    common = missing_commands("Xwayland dbus-run-session")
    plasma = common + missing_commands("kwin_wayland plasmashell wl-copy wl-paste dbus-update-activation-environment")
    icewm = common + missing_libs(ice, "libImlib2.so.1")
    for path in (prefix / "bin/alacritty", ice / "bin/icewm", ice / "bin/icewm-menu-fdo",
                 ice / "share/icewm/themes", ice / "share/icewm/icons"):
        if not os.access(path, os.X_OK):
            icewm.append(str(path))

    missing = missing_commands("cc make pkg-config")
    missing += missing_libs(prefix, "libwlroots-0.20.so libseat.so.1 libliftoff.so.0 libxcb-errors.so.0")
    for header in ("wlroots-0.20/wlr/types/wlr_compositor.h", "pixman-1/pixman.h",
                   "libdrm/drm.h", "wayland-server-core.h", "xkbcommon/xkbcommon.h",
                   "EGL/egl.h", "GL/gl.h", "gbm.h", "ffnvcodec/nvEncodeAPI.h", "zlib.h"):
        if not any((root / "include" / header).is_file() for root in (prefix, Path("/usr"))):
            missing.append(header)
    if not any((root / "include/cuda.h").is_file() for root in (cuda, Path("/usr"))):
        missing.append("CUDA headers")
    if sys.version_info < (3, 11):
        missing.append("Python 3.11+")
    if not gpu:
        missing.append("read/write NVIDIA render node (check render group or DR_RENDER_NODE)")
    if not nvenc:
        missing.append("NVIDIA driver with libnvidia-encode.so.1")
    if not systemd or not Path(os.getenv("XDG_RUNTIME_DIR") or "/nonexistent").is_dir():
        missing.append("systemd user session with XDG_RUNTIME_DIR")
    missing += plasma + audio if args.de == "plasma" else icewm
    if not args.no_quic and not shutil.which("uv") and not imports("import pip"):
        missing.append("uv or python3-pip")
    install = None
    if distro in PACKAGES:
        base, kde, light, pip = PACKAGES[distro]
        install = base + " " + (kde if args.de == "plasma" else light)
        if not args.no_quic:
            install += " " + pip
    fixes = []
    if not linger:
        fixes.append("Enable linger: " + LINGER)
    if not os.access("/dev/uinput", os.W_OK):
        fixes.append("Optional gamepad access (log in again afterwards): " + UINPUT)
    if distro == "fedora" and "CUDA headers" in missing:
        fixes.append("With the NVIDIA CUDA repository: sudo dnf install cuda-toolkit")
    return dict(fixes=fixes, distro=distro, de=args.de, render_node=node, gpu=gpu, nvenc=nvenc,
                plasma=not plasma, icewm=not icewm, pipewire=not audio,
                aioquic=imports(f"import sys; sys.path.append({str(dst / 'quic_lib')!r}); from aioquic.asyncio import serve"),
                libopus=imports("import av, numpy; av.Codec('libopus', 'w')"),
                systemd_user=systemd, linger=linger, uinput=os.access("/dev/uinput", os.W_OK),
                installed=installed, path=str(dst) if installed else None,
                version=version.read_text().strip() if installed and version.is_file() else None,
                ready=not missing, missing=missing, install_command=install)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--de", choices=("plasma", "icewm"), default="plasma")
    parser.add_argument("--prefix", default=os.getenv("PREFIX", "/usr"))
    parser.add_argument("--no-quic", action="store_true")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    result = probe(args)
    if args.json:
        print(json.dumps(result))
        sys.exit()
    print("Preflight:", result["distro"], args.de, result["render_node"] or "no NVIDIA node")
    for fix in result["fixes"]:
        print(fix)
    if not result["libopus"] and args.de == "plasma":
        print("Optional PyAV/libopus or NumPy missing. Audio will use PCM.")
    if result["missing"]:
        print("Missing:", ", ".join(result["missing"]))
        if result["install_command"]:
            print(result["install_command"])
        print("Requires wlroots 0.20 and the NVIDIA driver, CUDA and nv-codec-headers. "
              "Some releases need additional repositories or a custom --prefix.")
        sys.exit(1)
