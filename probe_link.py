#!/usr/bin/env python3
"""DankRelay link test. Binary frames are big-endian monotonic ns, byte count,
then payload. A zero count ends the stream. Interactive mode adds newline JSON
control messages before and after the stream on the same SSH connection.
"""
import argparse
import json
import math
import os
from pathlib import Path
import random
import re
import secrets
import shutil
import socket
import struct
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parent
FRAME = struct.Struct("!QI")
TIERS = (15, 30, 60, 100)


def gpu_name():
    try:
        names = subprocess.check_output(
            ["nvidia-smi", "--query-gpu=name", "--format=csv,noheader"],
            stderr=subprocess.DEVNULL, text=True, timeout=0.45)
        if names.strip():
            return names.strip().splitlines()[0]
    except (OSError, subprocess.SubprocessError):
        pass
    for info in Path("/proc/driver/nvidia/gpus").glob("*/information"):
        try:
            match = re.search(r"^Model:\s*(.+)", info.read_text(), re.M)
            if match:
                return match[1].strip()
        except OSError:
            pass
    for device in Path("/sys/bus/pci/devices").glob("*"):
        try:
            if ((device / "vendor").read_text().strip() == "0x10de" and
                    (device / "class").read_text().startswith("0x03")):
                return "NVIDIA PCI " + (device / "device").read_text().strip()
        except OSError:
            pass
    return "Unknown"


def supports_av1(name):
    # Conservative 10-bit NVENC estimate. A4000/5000 are Ampere.
    return bool(re.search(r"\b(?:Ada|Blackwell)\b|\bRTX [4-9]0[5-9]\d",
                          name, re.I))


def capabilities():
    name = gpu_name()
    sys.path.append(str(ROOT / "quic_lib"))
    try:
        from aioquic.asyncio import serve
        quic = callable(serve)
    except Exception:
        quic = False
    try:
        import av
        opus = av.CodecContext.create("libopus", "w") is not None
    except Exception:
        opus = False
    kwin = bool(shutil.which("kwin_wayland"))
    shell = bool(shutil.which("plasmashell"))
    return dict(gpu_name=name, host_av1=supports_av1(name), aioquic=quic,
                libopus=opus, kwin_wayland=kwin, plasmashell=shell, plasma=kwin and shell,
                icewm=bool(shutil.which("icewm") or os.access(ROOT / "icewm", os.X_OK)),
                uinput=os.access("/dev/uinput", os.W_OK))


def recommend(rtt_ms, jitter_ms, mbps, client_av1, host_av1, quic_ok, display_w, display_h, scale):
    transport = "quic" if quic_ok else "ssh"
    codec = "av1" if client_av1 and host_av1 else "hevc"
    target = mbps * 0.7
    index = max(i for i, rate in enumerate(TIERS) if i == 0 or rate <= target)
    penalty = ""
    if jitter_ms > 12 or rtt_ms > 35:
        cause = f"jitter {jitter_ms:.1f} ms > 12 ms" if jitter_ms > 12 else f"RTT {rtt_ms:.1f} ms > 35 ms"
        penalty = (" Stepped down one tier for " if index else " Already at the minimum despite ") + cause + "."
        index = max(0, index - 1)
    bitrate = TIERS[index]
    tier = ("Low-Bandwidth", "Balanced", "High", "Ultra (LAN)")[index]
    if scale >= 2 and mbps >= 55 and jitter_ms <= 10:
        mode = "hidpi"
        why = f"HiDPI fits {scale:g}× scaling, ≥55 Mbps and ≤10 ms jitter."
    elif mbps >= 22:
        mode = "auto"
        limit = "display scale below 2×" if scale < 2 else (
            "throughput below 55 Mbps" if mbps < 55 else "jitter above 10 ms")
        why = f"Native {display_w}×{display_h} at 1× due to {limit}."
    else:
        mode = "1920x1080"
        why = "Limit resolution to 1080p below 22 Mbps."
    reasons = [
        "UDP echo succeeded with aioquic available." if quic_ok else "Use SSH because UDP or aioquic is unavailable.",
        "Both GPUs support AV1." if codec == "av1" else
        "Use HEVC because " + ("the Mac lacks hardware AV1 decode." if not client_av1 else "AV1 encoding is unconfirmed."),
        f"{bitrate} Mbps tier for a 70% target of {target:.1f} Mbps." + penalty,
        why,
    ]
    summary = f"{tier} · {transport.upper()} · {codec.upper()} · {bitrate} Mbps · {mode}"
    return dict(transport=transport, codec=codec, max_bitrate_mbps=bitrate,
                resolution_mode=mode, quality_tier=tier, summary=summary, reasons=reasons)


def bandwidth(output, duration, chunk_kb):
    rng = random.Random(42)
    size = chunk_kb * 1024
    end = time.monotonic() + duration
    while time.monotonic() < end:
        payload = rng.randbytes(size)
        output.write(FRAME.pack(time.monotonic_ns(), size))
        output.write(payload)
    output.write(FRAME.pack(time.monotonic_ns(), 0))
    output.flush()


def send(value):
    print(json.dumps(value), flush=True)


def udp_echo():
    parts = os.environ.get("SSH_CONNECTION", "").split()
    host = os.getenv("DR_QUIC_HOST") or (parts[2] if len(parts) >= 3 else "127.0.0.1")
    token = secrets.token_hex(16)
    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    except OSError:
        send({})
        return False
    with sock:
        try:
            sock.bind(("0.0.0.0", 0))
        except OSError:
            send({})
            return False
        send(dict(host=host, port=sock.getsockname()[1], token=token))
        end = time.monotonic() + 0.65
        try:
            while time.monotonic() < end:
                sock.settimeout(max(0.001, end - time.monotonic()))
                data, addr = sock.recvfrom(64)
                if data == token.encode():
                    sock.sendto(data, addr)
                    return True
        except OSError:
            pass
    return False


def interactive(duration, chunk_kb):
    caps = capabilities()
    send(caps)
    while True:
        command = input()
        if command == "download":
            break
        if command != "ping":
            raise ValueError("expected ping or download")
        print("pong", flush=True)
    bandwidth(sys.stdout.buffer, duration, chunk_kb)
    # Start the echo timeout only after queued SSH data reaches the viewer.
    if input() != "udp":
        raise ValueError("expected udp")
    if caps["aioquic"]:
        echoed = udp_echo()
    else:
        send({})
        echoed = False
    metrics = json.loads(input())
    metrics["quic_ok"] = echoed and metrics["quic_ok"]
    send(recommend(host_av1=caps["host_av1"], **metrics))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group(required=True)
    for mode in ("capabilities", "recommend", "bandwidth", "interactive"):
        modes.add_argument("--" + mode, action="store_true")
    parser.add_argument("--json", action="store_true", help="JSON is the default for reports")
    parser.add_argument("--duration", type=float, default=2.0)
    parser.add_argument("--chunk-kb", type=int, default=64)
    for key in ("client-av1", "host-av1", "quic-ok"):
        parser.add_argument("--" + key, type=int, choices=(0, 1), default=0)
    for key, default in (("rtt-ms", 0), ("jitter-ms", 0), ("mbps", 0), ("scale", 1)):
        parser.add_argument("--" + key, type=float, default=default)
    parser.add_argument("--display-w", type=int, default=1920)
    parser.add_argument("--display-h", type=int, default=1080)
    args = parser.parse_args()
    if not (0 < args.duration <= 60 and 1 <= args.chunk_kb <= 1024):
        parser.error("duration must be in (0, 60] seconds and chunk size in [1, 1024] KiB")
    if args.capabilities:
        send(capabilities())
    elif args.recommend:
        if not all(math.isfinite(x) and x >= 0 for x in (args.rtt_ms, args.jitter_ms, args.mbps, args.scale)):
            parser.error("metrics must be nonnegative finite numbers")
        send(recommend(args.rtt_ms, args.jitter_ms, args.mbps, args.client_av1, args.host_av1,
                       args.quic_ok, args.display_w, args.display_h, args.scale))
    elif args.interactive:
        interactive(args.duration, args.chunk_kb)
    else:
        bandwidth(sys.stdout.buffer, args.duration, args.chunk_kb)


if __name__ == "__main__":
    try:
        main()
    except (BrokenPipeError, EOFError):
        sys.exit(1)
