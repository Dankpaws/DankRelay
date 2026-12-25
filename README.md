# DankRelay

Low-latency headless Linux desktop and gaming streaming to macOS — built for sharp desktop text and targeting 60 FPS gameplay without hijacking a physical monitor, dummy HDMI plugs, or accounts.

## Why DankRelay?

- **Hybrid lossless + hardware video pipeline**: Small desktop and UI edits (code editors, terminals, cursors) are sent as lossless raw or zlib-compressed BGRA tiles (compressed when payload is ≥ 4 KiB and smaller than raw) with conditional GPU compute-shader sparse diffing — zero 4:2:0 chroma blur on text. Full-screen motion and games automatically switch to **NVENC 10-bit AV1 or HEVC**, and the screen is refreshed with lossless tiles shortly after motion stops (host-checked on an RTX 5060 Ti; live Plasma/Mac tuning ongoing — see [docs/ENGINEERING-LOG.md](docs/ENGINEERING-LOG.md)).
- **Headless nested Linux desktop**: Runs a private nested `wlroots` + KDE Plasma (or Xwayland/IceWM) session directly on your NVIDIA GPU via DMA-BUF → OpenGL → NVENC. Your physical console stays separate, though Plasma shares your home directory with separate XDG config dirs (do not run conflicting desktop apps such as Steam in two sessions simultaneously).
- **SSH-bootstrapped QUIC (with SSH fallback)**: Authenticates over your existing SSH setup, spins up an ephemeral ECDSA P-256 cert + 128-bit session token, and upgrades to **3 independent QUIC streams** (client-initiated bidirectional control/input, server-initiated unidirectional audio, server-initiated unidirectional video) using Apple's `Network.framework` (`aioquic` on Linux). Automatically falls back to SSH if UDP cannot connect during the handshake.
- **Low-delay Opus audio**: 10 ms stereo 48 kHz `libopus` (128 kb/s CBR — 91.7% smaller audio payload than PCM) with 50 ms trailing silence drain and 0-byte silence payloads. Falls back to PCM if Opus encoder initialization fails; audio disables if capture or macOS decode fails.
- **Native macOS Metal + VideoToolbox client**: Pure Swift app with hardware VideoToolbox decoding (`AV1 10b` / `HEVC`), triple-buffered tear-free VSync Metal presentation, live codec & bitrate switching, dynamic display resolution matching, clipboard sync, smooth trackpad scrolling, single-controller gamepad passthrough, and a `⌃⌥H` performance overlay.

## Requirements

### Linux host
- NVIDIA GPU with NVENC (RTX 40/50 series for 10-bit AV1; GTX/RTX 20/30+ for HEVC) and proprietary driver
- `wlroots 0.20`, `pixman`, `libdrm`, `libxkbcommon`, `EGL`/`GL`/`gbm`, CUDA headers, `ffnvcodec` (`nvEncodeAPI.h`)
- Read/write access to your NVIDIA render node (`/dev/dri/renderD*`)
- A working `systemd --user` manager and `XDG_RUNTIME_DIR` over SSH (enable linger if headless)
- `kwin_wayland`, `plasmashell`, `Xwayland`, PipeWire (`pipewire`, `wireplumber`, `pipewire-pulse`, `parec`), `wl-copy`, `wl-paste`, `dbus-run-session`, `dbus-update-activation-environment` (`--plasma` mode)
- Python 3.11+ with `PyAV` (`libopus` encoder) + `numpy` for Opus audio, and `aioquic` (optional, for QUIC)
- Optional: `wayland-scanner` (only needed for optional protocol/test targets) and `uv` (if using the `uv pip install` command below)
- Optional: directly reachable ephemeral UDP port from Mac to Linux for QUIC (set `DR_QUIC_HOST` if SSH's connection address is not the UDP-reachable IP)

### macOS client
- Apple Silicon Mac (hardware AV1 decode requires M3/M4/M5; HEVC works on M1+; tested on macOS 27 with Xcode Command Line Tools)
- Xcode Command Line Tools (`xcrun swiftc`)
- Passwordless SSH key auth (`BatchMode=yes`) with the host key already accepted in `~/.ssh/known_hosts` (`StrictHostKeyChecking=yes`). Connect once with `ssh user@linux-host` first to verify and save the host key.

## Quick Start

From the checkout on your Mac, run `./deploy.sh user@linux-host` for Plasma or add `--de icewm`. Verify the SSH fingerprint when prompted. If prerequisites are missing, run the suggested commands on Linux and retry. The script installs the client in `~/Applications` with the host saved. In an existing app, choose **Setup New Linux Host…** to check, install and connect using verified SSH key access.

Use `./deploy.sh --local` on Linux, `--dry-run` to preview either deployment, or `./deploy.sh --probe-local --json` for diagnostics. See `./deploy.sh --help` for options. Manual steps follow.

### 1. Check dependencies, build & install the Linux host

```bash
# Verify GPU (read/write), libraries, Wayland/Plasma, Python, and /dev/uinput prerequisites
PREFIX=/usr bash ./check-deps.sh

# Build the headless Wayland compositor + NVENC host
make PREFIX=/usr terminal

# Install the Plasma host to ~/.local/share/dankrelay/plasma1
PREFIX=/usr bash ./install-desktop.sh --plasma

# Optional: install aioquic for multi-stream QUIC transport
uv pip install --python /usr/bin/python3 --target ~/.local/share/dankrelay/plasma1/quic_lib aioquic
```

By default, DankRelay auto-detects the first NVIDIA render node (`/dev/dri/renderD128`–`renderD143` with vendor `0x10de`, falling back to `renderD128`). On multi-GPU hosts, pin a card in `~/.config/systemd/user/dankrelay-plasma.service.d/gpu.conf` and run `systemctl --user daemon-reload`:

```ini
[Service]
Environment=DR_RENDER_NODE=/dev/dri/by-path/pci-0000:XX:00.0-render
```

*(Note: GPU telemetry in `history.py` independently reads NVML device 0 unless `DR_GPU_PCI` is also set.)*

### 2. Build the macOS app

```bash
cd mac
sh ./build.sh --plasma
mkdir -p "$HOME/Applications"
mv "DankRelay Plasma.app" "$HOME/Applications/"
```

### 3. Connect

1. Open **DankRelay Plasma** on your Mac.
2. In the machines window, use **+** to add a machine by SSH address, import an alias from `~/.ssh/config`, or set up a new Linux host. Click a machine to open its desktop in a second window. Right-click it to edit, duplicate, pin or remove it.
   - **Window > Machines** (`⌘0`) brings the machines window forward while the desktop stays connected. Machines are saved in `~/Library/Application Support/DankRelay/hosts.json`. The preview of a desktop stays in memory; only a tiny blurred copy is cached on disk for its colors.
   - Closing the desktop window leaves your Linux apps running so you can resume. **File > End Linux Session** closes them. A newer viewer automatically takes over from a stale one.
3. Menu options (**Desktop** and **View**):
   - **Tune Automatically** starts with a roughly two-second SSH link test. The viewer reuses the profile for up to 24 hours per host at the same display scale. Skipping the test or connecting to an older host defaults to SSH, HEVC, 1080p and 15 Mb/s.
   - **Run Connection Test…** (⌃⌥T) measures throughput, round-trip time and jitter, then checks UDP reachability. Choose **Use These Settings** to update the session. Changing transport reconnects to the same desktop. Changing any of the four settings below switches to Custom until you select **Reset to Automatic**.
   - **Use AV1 Video**: switches live between HEVC and 10-bit AV1 without restarting the desktop. Both endpoints must support the selected codec (if AV1 initialization fails on the host, the encoder falls back to HEVC).
   - **Use QUIC Transport** takes effect on reconnect. Auto tries QUIC when aioquic is available and the UDP echo succeeds. A failed handshake falls back to SSH. Use `--ssh` to force SSH.
   - **Resolution**: **Match Display**, **Match Display, HiDPI**, `3440 × 1440`, `2560 × 1440`, or `1920 × 1080` — dimensions are rounded down to multiples of 16 for NVENC alignment (e.g., `1920 × 1080` becomes `1920 × 1072`).
   - **Maximum Bitrate**: `15`, `30`, `60`, or `100 Mb/s` (live reconfigure; adaptive controller runs 4–60 Mb/s by default).
   - **Natural Scrolling**: smooth trackpad/mouse finger scrolling and discrete wheel scrolling.
   - **Clipboard**: Linux copies automatically update the Mac pasteboard; Mac UTF-8 text (up to 256 KiB) is sent to Linux on paste.
   - **Gamepad Passthrough**: forwards one active extended controller (DualSense, Xbox, Switch Pro, MFi) to Linux `/dev/uinput` when writable.
   - **Show Performance Overlay (`⌃⌥H`)**: live FPS, lossless patches/s, bitrate, P95 frame gap, presentation latency, and active codec/transport.
   - **Low-Latency Full Screen**: off by default (tear-free triple-buffered VSync); toggle on for unsynced scanout.
   - **Capture Mouse (`⌃⌥G`)**: locks relative mouse movement for 3D games.
   - **Full Screen (`⌃⌥F`)**: hides the title bar for direct Metal presentation.

## Architecture

```
Linux Host (NVIDIA GPU)                             macOS Client (Apple Silicon)
┌────────────────────────────────────────┐          ┌──────────────────────────────────────────┐
│ Nested KWin / Plasma (or Xwayland)     │          │ DankRelay Plasma.app (Swift/Metal)       │
│   └─ DMA-BUF ─► terminal (wlroots)     │          │   ├─ Quic.swift (Network.framework)      │
│        ├─ Conditional GPU sparse diff ─┼──┐ QUIC  │   │    ├─ Control/Input (client bidi)    │
│        │   └─ raw/zlib BGRA tiles ─────┼──┼─(SSH)─┼──►│    ├─ Audio (server uni → CoreAudio) │
│        └─ NVENC (10-bit AV1 / HEVC) ───┘  │       │   │    └─ Video (server uni → VT → MTL)  │
│   └─ Private PipeWire ─► Opus (128k) ─────┘       │   └─ Triple-buffered VSync MTKView       │
└────────────────────────────────────────┘          └──────────────────────────────────────────┘
```

## Reported Benchmarks

From synthetic and simulated tests recorded in [docs/ENGINEERING-LOG.md](docs/ENGINEERING-LOG.md) (RTX 5060 Ti, Fedora Linux → Apple Silicon MacBook Pro):

- **DMA-BUF NVENC encode**: ~2.55 ms median on synthetic 3440 × 1440 frames
- **Lossless cleanup after scrolling (Alacritty, 3440 × 1440, host-side)**: 1.05–1.06 s idle · 1.26–1.29 s with 30 updates/s spinner (median encode 2.67 ms, 228 MB GPU memory)
- **Opus audio**: 128 kb/s CBR vs 1,536 kb/s PCM (91.7% payload reduction)
- **Adaptive bitrate (simulated)**: 4–60 Mb/s default range; median added queuing delay 0–8 ms (p95 46–62 ms)

## Testing

```bash
# Linux host tests
python3 -m unittest test_relay test_autotune  # Relay, Opus, silence suppression, codec switch, QUIC split
make PREFIX=/usr check-encoder           # Encoder recovery, bitrate reconfigure, HEVC <-> AV1 switch

# macOS viewer HUD test
"$HOME/Applications/DankRelay Plasma.app/Contents/MacOS/DankRelay" --hud-test
```

See [docs/ENGINEERING-LOG.md](docs/ENGINEERING-LOG.md) for historical notes, simulations, and verification limits.

## License

[MIT](LICENSE) — see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for runtime dependencies copied by the installer scripts.
