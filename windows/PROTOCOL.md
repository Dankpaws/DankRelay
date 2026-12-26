# DankRelay Windows Host Protocol & Module Contract

## 1. Local Daemon Socket (`dankrelay-win-host.exe` <-> `desktop_win.py`)
- Transport: TCP loopback `127.0.0.1:47990` (configurable via `DR_WIN_PORT`, default `47990`).
- Authentication: First line from `desktop_win.py` MUST be `AUTH <hex_token>\n` matching `%ProgramData%\DankRelay\host.token` (64 hex chars, 256-bit random).
  - On valid auth, `dankrelay-win-host.exe` replies `OK\n`, detaches any previous viewer cleanly, and waits for `S\n` (or immediately emits seq 0 IDR).
  - On invalid auth, closes socket immediately.
- Host -> Bridge (binary framed stream, exact DankRelay wire format):
  - Full HEVC frame: `<seq> V 0 0 <w> <h> <len>\n<Annex-B HEVC bytes>`
    - Whenever `seq == 0`, the Annex-B payload MUST contain VPS (NAL 32), SPS (NAL 33), PPS (NAL 34), and an IDR frame so VideoToolbox can initialize immediately.
  - Lossless BGRA tile: `<seq> T <x> <y> <w> <h> <len>\n<raw BGRA bytes>`
    - Only emitted when `seq > 0` and `w * h <= (width * height) / 16` and `len == w * h * 4`.
    - `desktop_win.py` compresses `T` -> `Z` via `zlib.compress(payload, 1)` when `len >= 4096` and compressed is smaller.
  - Host clipboard change: `clip <base64_utf8>\n` (UTF-8 text <= 256 KiB, no NUL bytes).
- Bridge -> Host (newline-delimited ASCII commands):
  - `S` : Start / force IDR resync (resets `seq = 0`, forces VPS/SPS/PPS + IDR).
  - `D` : Detach viewer (release all keys/buttons, reset target bitrate to default, pause encoding until next `S`).
  - `U` : Release all held keys and mouse buttons.
  - `Q<bps>` : Set hardware encoder target bitrate (clamped 4_000_000 .. 100_000_000).
  - `G<w> <h>` : Resize virtual display to `w x h` @ 60 Hz (clamped 640..7680 x 480..4320), re-init capture & encoder, emit `seq = 0` IDR at new dimensions.
  - `V0` / `V1` : Codec switch (HEVC / AV1). On HEVC-only hosts (Intel N100), stay on HEVC and force IDR (`seq = 0`) cleanly without error.
  - `A<x> <y>` : Absolute mouse move in capture coordinates `[0..w-1, 0..h-1]`.
  - `R<dx> <dy>` : Relative mouse move delta.
  - `B<n> <0|1>` : Mouse button `n` (0=left, 1=right, 2=middle, 3=X1, 4=X2).
  - `W<axis> <steps>` : Discrete scroll wheel (`axis` 0=vertical, 1=horizontal).
  - `P<axis> <delta>` : Precise smooth trackpad scroll (`axis` 0=vertical, 1=horizontal).
  - `K<evdev_code> <0|1>` : Keyboard event using Linux evdev keycodes (as sent by `mac/Input.swift`).
  - `C<base64_utf8>` : Set Windows clipboard to UTF-8 text and trigger Ctrl+V (with loop suppression so it does not echo back as `clip `).

## 2. Bridge <-> macOS Client (`DankRelay.app`)
- Launched over SSH by `mac/main.swift`:
  `ssh ... <host> python3 .local/share/dankrelay/plasma1/desktop.py --hybrid --plasma --width W --height H --audio --opus --adapt --history [--av1] [--quic]`
- When `--quic` is passed:
  - `quic_win.py` binds UDP on the configured host port (default 47990). The native TCP listener remains on loopback. The bridge generates an ephemeral ECDSA P-256 certificate and 128-bit token, then writes:
    `quic <host_ip> <port> <sha256_der_hex> <token>\n` to stdout.
  - Or `quic-fallback\n` if QUIC unavailable / client auth times out.
  - 3 QUIC streams:
    - Client-initiated bidirectional: `AUTH <token>\n` -> server sends `OK\n`, then bidirectional control/input/clipboard (`clip `, `clipboard-error`, `audio-off`, `detached`).
    - Server-initiated unidirectional: `audio\n` followed by `opus <ns> <len>\n<bytes>` or `pcm <ns> <len>\n<bytes>`.
    - Server-initiated unidirectional: `video\n` followed by `clock <ns>\n`, `reset\n`, and `<seq> V|T|Z ...` records.
- On SSH fallback, all records multiplex over stdout and control/input over stdin (binary mode on Windows: `msvcrt.setmode(fd, os.O_BINARY)`!).

## 3. Build Toolchain on N100
- MinGW-w64 UCRT (`g++ -std=c++20 -O2`) with Windows Media Foundation, DXGI 1.2, D3D11, WASAPI, WTSAPI32, zlib.
- Target binaries: `win_probe.exe`, `dankrelay-win-host.exe`, `dankrelay-win-svc.exe`.
