"""Read-only DankRelay host checks. No third-party dependencies required."""
import argparse
import ctypes
import getpass
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys


def classify_ssh_error(stderr_text, exit_code):
    """Stable category names shared with ConnectionDiagnostic on macOS."""
    text = stderr_text.lower()
    if "host key verification failed" in text or "host identification has changed" in text:
        return "host_key"
    if any(s in text for s in ("systemd --user", "xdg_runtime_dir", "dbus_session_bus_address",
                               "failed to connect to bus", "failed to connect to user scope bus")):
        return "systemd"
    if "/dev/dri/renderd" in text or "nvenc" in text or "libnvidia-encode" in text:
        return "gpu"
    if any("no such file or directory" in line and ("desktop.py" in line or "host_diag.py" in line)
           for line in text.splitlines()):
        return "missing_host"
    if "permission denied" in text or "authentication failed" in text:
        return "auth"
    if any(s in text for s in ("could not resolve hostname", "timed out", "no route to host",
                               "network is unreachable", "connection refused")):
        return "network"
    if "quic-fallback" in text or "quic fallback" in text:
        return "quic_fallback"
    return "ssh" if exit_code == 255 else "generic"


def redact_sensitive(text):
    """Mask common identifiers in a log excerpt, including QUIC bootstrap lines."""
    mask = "[redacted]"
    patterns = [
        r"\bquic\s+\S+\s+\d+\s+\S+\s+\S+",
        r"(?:/home|/Users)/[^/\s]+",
        r"\b[\w.-]+@(?:\[[^\]]+\]|[\w.:-]+)",
        r"\b(?:authorization|bearer|(?:session|quic|auth|access|api)[_ -]?(?:token|id|key|fingerprint)|session|token|fingerprint|password|secret|sha256|md5)\b['\"]*[\s:=]+[^\r\n]+",
        r"\b(?:ssh|scp)\s+(?:-\S+\s+)*[\w.-]+",
        r"\b(?:user(?:name)?|host(?:name)?|connecting to|resolve hostname|for user)\b['\"]*[\s:=]+['\"]?[\w.-]+",
        r"\b(?:\d{1,3}\.){3}\d{1,3}\b",
        r"(?<![\w:])(?:[0-9a-f]{0,4}:){2,}[0-9a-f]{0,4}(?:%[\w.-]+)?",
        r"\b(?:[\w-]+\.)+[a-z][\w-]*\b",
        r"\b[\w+/=-]{24,}",
    ]
    for pattern in patterns:
        text = re.sub(pattern, mask, text, flags=re.I)
    for value in (getpass.getuser(), socket.gethostname(), os.environ.get("USER")):
        if value:
            text = re.sub(r"(?<!\w)" + re.escape(value) + r"(?!\w)", mask, text, flags=re.I)
    return text


def command(*args):
    try:
        result = subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, text=True, errors="replace", timeout=1)
        return result.stdout.strip() if result.returncode == 0 else None
    except (OSError, subprocess.TimeoutExpired):
        return None


def render_node():
    if os.getenv("DR_RENDER_NODE"):
        return Path(os.environ["DR_RENDER_NODE"])
    for vendor in sorted(Path("/sys/class/drm").glob("renderD*/device/vendor")):
        try:
            if vendor.read_text().strip().lower() == "0x10de":
                return Path("/dev/dri") / vendor.parents[1].name
        except OSError:
            continue
    return None


def diagnose():
    checks = []

    def check(key, label, passed, hint, severity="warn", detail=None):
        checks.append(dict(id=key, label=label, status="ok" if passed else severity,
                           detail=detail or ("Available" if passed else "Unavailable"),
                           fix_hint="" if passed else hint))

    node = render_node()
    check("render", "NVIDIA render node", node and node.is_char_device() and
          os.access(node, os.R_OK | os.W_OK),
          "Check DR_RENDER_NODE and membership in the video and render groups.", "fail")
    try:
        ctypes.CDLL("libnvidia-encode.so.1")
        driver = True
    except OSError:
        driver = False
    check("nvenc", "NVIDIA encoder", driver, "Install the NVIDIA driver with libnvidia-encode.so.1.", "fail")
    runtime = os.getenv("XDG_RUNTIME_DIR")
    check("runtime", "XDG_RUNTIME_DIR", runtime and os.path.isdir(runtime) and
          os.access(runtime, os.W_OK | os.X_OK), "Sign in through a Linux login session with pam_systemd.", "fail")
    manager = command("systemctl", "--user", "show", "--property=Version", "--value")
    check("systemd", "systemd user manager", manager, "Check the user bus and enable linger.", "fail")
    linger = command("loginctl", "show-user", str(os.getuid()), "--property=Linger", "--value")
    check("linger", "Persistent login", linger == "yes", "Run loginctl enable-linger $USER on Linux.",
          detail={"yes": "Enabled", "no": "Disabled"}.get(linger, "Unknown"))
    plasma_active = False
    for name in ("dankrelay-plasma", "dankrelay-desktop"):
        state = command("systemctl", "--user", "show", name, "--property=ActiveState", "--value")
        if state not in ("active", "inactive", "failed", "activating", "deactivating", "reloading"):
            state = "unknown"
        if name == "dankrelay-plasma":
            plasma_active = state == "active"
        check(name, name, state == "active", "Inactive is normal before connecting or when using the other desktop."
              if state == "inactive" else f"Check journalctl --user -u {name}.",
              "fail" if state == "failed" else "warn", state)
    for key, label, programs in (("pipewire", "PipeWire audio", ("pipewire", "pipewire-pulse", "wireplumber", "parec")),
                                 ("clipboard", "Wayland clipboard", ("wl-copy", "wl-paste"))):
        missing = [p for p in programs if not shutil.which(p)]
        if key == "pipewire" and not missing and plasma_active and runtime:
            # Plasma uses a private graph, independent of the Linux desktop's audio.
            root = Path(runtime) / "dankrelay-plasma"
            ready = any(sock.is_socket() and (sock.parent / "pulse/native").is_socket()
                        for sock in root.glob("*/pipewire-0"))
            check(key, label, ready, "Reconnect with audio enabled and check the Plasma journal.",
                  detail="Private audio sockets ready" if ready else "Private audio sockets missing")
        else:
            check(key, label, not missing, "Install " + ", ".join(missing) + ".",
                  detail="Tools installed" if not missing else "Missing tools")
    for key, label, code, hint in (
        ("opus", "Opus audio", "import av, numpy; av.CodecContext.create('libopus', 'w')",
         "Install numpy and PyAV with libopus encoding support."),
        ("aioquic", "QUIC transport", "import sys; sys.path.append('quic_lib'); from aioquic.asyncio import serve",
         "Install aioquic for python3 or use SSH.")):
        # Isolate native extensions and keep their output off the JSON channel.
        available = command(sys.executable, "-B", "-c", code) is not None
        check(key, label, available, hint)
    check("gamepad", "Gamepad input", os.access("/dev/uinput", os.W_OK),
          "Ask your administrator for write access to /dev/uinput.")
    journal = command("journalctl", "--user", "-u", "dankrelay-plasma", "--no-pager", "-n", "20", "-o", "cat")
    return dict(checks=checks, recent_journal=[line[:512] for line in (journal or "").splitlines()[-20:]])


def support_bundle(report):
    # Free-form logs can contain arbitrary personal data. Only export categories.
    return dict(checks=report["checks"], recent_journal=[
        classify_ssh_error(redact_sensitive(line), 0) for line in report["recent_journal"]])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--json", action="store_true")
    mode.add_argument("--support-bundle", action="store_true")
    args = parser.parse_args()
    os.chdir(Path(__file__).resolve().parent)
    report = diagnose()
    print(json.dumps(support_bundle(report) if args.support_bundle else report, indent=2))
