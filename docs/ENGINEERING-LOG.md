# DankRelay

> **Note:** This is a historical engineering log retained for context. Older sections may describe superseded defaults, thresholds, or test counts; see [README.md](../README.md) for current behavior.

Headless Linux desktop streaming for a docked MacBook Pro. Target: one
3440 × 1440 desktop at 60 fps, with a second monitor available to macOS.

## Sharp text after motion and quicker bitrate recovery · 2026-12-24

**Not yet run under Plasma or with the Mac viewer.** The host side was checked on
an RTX 5060 Ti; the link and bitrate numbers are simulations on a Mac.

- **Lossless cleanup.** Video is 4:2:0, so text stayed soft after scrolling.
  150 ms after the last video frame, the host resends the screen as lossless
  tiles, at most one every 25 ms and at about half the encoder's bitrate or
  less. A new video frame stops it; small lossless updates such as typing or
  a spinner do not. The viewer draws once per record, so when updates come
  faster than every 25 ms a cleanup tile takes one update's place and that
  update goes out merged with the next, about a frame later. Tiles are read from the staged image, never the
  app's buffer, and ordinary damage now updates that image too, so no older
  pixel can follow a newer one. It is skipped while a game holds the pointer.
  Set `DR_SETTLE=0` in the host environment before startup to disable it.
- **Busy small regions become video.** Damage tiles that need more than half
  the bitrate for longer than a short burst switch to video frames, without
  an IDR, until about half a second of quiet. The whole screen is video
  meanwhile, so text beside a small playing video is softer until it stops.
- **Cleanup yields to the link.** When its queue is not draining, the bridge
  sends `N` and the host pauses cleanup for 300 ms.
- **Bitrate climbs back quickly** to 90% of the last rate that worked, in 25%
  steps, then slowly as before. It can now also climb when pictures need less
  than half the rate, but not on an idle desktop.

Something that keeps sending video frames, such as a playing video, still
postpones the cleanup.

Before and after, simulated: the real `probe.c` logic with a scripted encoder
and synthetic pixels, the real broker and relay, and a throttled pipe in place
of SSH or QUIC. Noisy 640 × 480 video at 30 FPS for 7 seconds:

| Link | Forced resyncs before | After |
| --- | ---: | ---: |
| 100 Mb/s | 30 | 0 |
| 30 Mb/s | 13 | 0 |

After an outage that cut the rate to 4 Mb/s, the controller alone returned to
60 Mb/s in 9 s instead of 54 s. Cleanup of a full screen of random pixels
caused no resync on 3, 5, 8 and 20 Mb/s links.

`make check-encoder` now replays every record into a model viewer, including
4,000 random edits, and compares pixels. `make check-sparse` covers the staged
copy on a GPU. Both passed on the GPU host, as did `make check` and
`make check-terminal`, which does not start the cleanup timer.

On the same host, Alacritty scrolled at 3440 × 1440 in a private compositor,
then held still or ran a spinner. Three runs each of this change and 67ade1e,
reading the host's output directly:

| After scrolling | Whole screen lossless after the last video frame |
| --- | ---: |
| Still | 1.05–1.06 s |
| Spinner, 30 updates/s | 1.26–1.29 s |
| Spinner, aimed at 75 updates/s | 1.67–1.73 s |

The final pictures matched lossless references exactly; before, about 5.5% of
pixels differed. Median encode time stayed at 2.67 ms and the host process at
228 MB of GPU memory. Its CPU use over the whole test went from 1.9% to 2.1%
of one core, and did not change on a still screen.

`desktop.py` now passes `DR_RENDER_NODE` to the compositor. In a pinned
`terminal_test.py` run, the compositor, encoder and Alacritty all used that card.

## Opus audio, 10-bit AV1 video, and QUIC transport · 2026-12-24

- **Opus audio (`--opus`, on by default in the Mac viewer; pass `--pcm` for PCM):**
  `desktop.py` encodes 10 ms stereo 48 kHz s16le blocks with `libopus`
  (restricted low delay, 128 kb/s CBR, 160-byte `opus` records vs 1,920-byte
  `pcm` records — 91.7% smaller). Includes 50 ms (5-frame) trailing silence
  drain followed by 0-byte `opus <stamp> 0` silence suppression, plus automatic
  PCM fallback if `OpusEncoder` fails to initialize. `mac/Audio.swift` decodes
  via Core Audio `AVAudioConverter` and advances scheduling by actual decoded
  `frameLength`, absorbing the 120-frame (2.5 ms) pre-skip without drift.
- **Live 10-bit hardware AV1 (`--av1`, `DR_CODEC=av1`, or "Use AV1 Video" in the app menu):**
  `probe.c` / `terminal` opens NVENC with `NV_ENC_CODEC_AV1_GUID` (BT.709,
  `inputBitDepth=8`, `outputBitDepth=10`, hardware 8→10-bit conversion; set
  `DR_AV1_8BIT=1` for 8-bit) and emits `A` video records (`V` remains HEVC).
  Sending `V1` / `V0` over the control channel switches codecs live by
  reopening NVENC and issuing a `reset` + IDR without restarting the Linux
  desktop. `mac/Stream.swift` parses the Sequence Header OBU directly into an
  `av1C` box, strips Temporal Delimiter OBUs, and decodes through
  hardware-required VideoToolbox (`kCMVideoCodecType_AV1`).
- **Authenticated QUIC transport (`--quic`, on by default with automatic SSH fallback; pass `--ssh` or toggle "Use QUIC Transport" in the app menu):**
  `quic_host.py` (`aioquic`) generates an ephemeral ECDSA P-256 certificate and
  128-bit session token, binds an ephemeral UDP port, and advertises
  `quic <host> <port> <sha256_fp> <token>` over the authenticated SSH channel.
  `mac/Quic.swift` (`Network.framework` `NWConnectionGroup` + `NWMultiplexGroup`)
  pins the exact SHA-256 cert fingerprint, authenticates on the bidirectional
  control stream, and splits traffic across 3 independent QUIC streams
  (control bidi, audio uni, video uni) so video packet loss never head-of-line
  blocks audio or input. If UDP/QUIC fails to connect within ~2 s, both sides
  fall back cleanly to SSH. The `⌃⌥H` Performance Overlay displays active
  codecs and transport (e.g. `AV1 10b · Opus · QUIC`).

**Verification (RTX 5060 Ti → M5 MacBook Pro, macOS 27.2.1, isolated build):**

- `python3 -m unittest test_relay`: 18/18 passed (including Opus interleaving,
  silence suppression + PCM fallback, live `V`/`A` codec switches, and QUIC
  multi-stream routing).
- `make check-encoder`: passed encoder recovery, bitrate reconfigure (also
  verified live on NVENC AV1), and HEVC ↔ AV1 GUID switching.
- `probe --dma` 10-bit AV1 verified `yuv420p10le` via `libdav1d` and decoded in
  M5 hardware VideoToolbox (`M5_AV1_10BIT_OK`, 61/61 frames + glyph, decode+blit
  p50 3.92 ms, payload 3,623 B vs 18,398 B HEVC).
- Live UDP QUIC e2e (`quic_host.py` on `<linux-host>` → `mac/Quic.swift` +
  `mac/Stream.swift` on M5 `<mac-client>`): verified cert pinning, token auth,
  `K17 1` control input, 50/50 160-byte Opus audio packets on Stream 1, and
  61/61 10-bit AV1 (`AV1 10b`) frames + 1 tile on Stream 2 (p50 5.83 ms).
- 5 s stereo 440 Hz / 880 Hz sine wave through `desktop.OpusEncoder` → M5 Core
  Audio: 239,880 frames (exact 120-frame pre-skip), RMS 0.346 L/R, 440.0 Hz /
  880.0 Hz, decode p50/p95 35.8 / 55.9 µs.
- Both standard and `-DPLASMA` Mac binaries compiled with Swift 6.4.4 and
  passed `--hud-test`.

## Low-latency full screen · 2026-12-24

**Toggle Full Screen** (Control–Option–F) hides the connection bar while
connected, so the opaque Metal layer has the screen to itself. **Low-Latency
Full Screen** in the app menu, on by default, also turns display sync off
there. Turn it off if you see tearing. Windowed mode keeps sync on: turning
it off there gave no reliable gain.

`--latency-test` accepts `--fullscreen`, `--large` (a 1720-point window) and
`--no-sync`. The test applies only the options it is given, never the menu
setting.

**Results:** M5 MacBook Pro, macOS 27.2.1, external 60 Hz ultrawide,
isolated nested KWin over SSH, 30 transitions per run, range of run medians
in milliseconds. Times are Metal timestamps, not a camera measurement.

| Workload | Presentation | Runs | GPU end to present | Input to presented |
| --- | --- | ---: | ---: | ---: |
| Small edit | window, sync on | 2 | 25.0–27.2 | 43.6–48.6 |
| Small edit | full screen, sync on | 2 | 20.1–21.8 | 41.4–45.1 |
| Small edit | full screen, sync off | 4 | 5.2–8.1 | 27.3–32.4 |
| Motion | window, sync on | 3 | 45.2–52.5 | 82.3–88.6 |
| Motion | full screen, sync on | 2 | 22.9–30.3 | 66.1–78.4 |
| Motion | full screen, sync off | 3 | 8.8–29.0 | 41.7–73.2 |

Motion varies widely between runs. Two drawables, and drawing only the newest
state while a frame waits, gave no clear gain beyond this and were removed.
Launching through `open` instead of running the binary made no clear
difference. Tearing and refresh rates above 60 Hz have not been tested.

## Session resilience · 2026-12-24

**Not yet run against an updated GPU host.** The Mac app builds. See
verification below.

- **Newest viewer wins.** A new connection replaces the current one instead
  of being refused. An SSH session left behind by sleep or a network drop no
  longer blocks the desktop. The replaced viewer gets a `detached` record.
- **The Mac reconnects** after an unexpected drop, waiting 1 to 10 seconds
  between tries for about five minutes. **Cancel** stops it. It does not
  reconnect after Disconnect, End Linux Session, the desktop ending, or
  another viewer taking over.
- **Encoder errors keep the desktop alive.** A failed encode, GPU copy or
  buffer import skips the frame, reopens the encoder if needed and restarts
  from an IDR within 500 ms. Startup errors and the loss of the GL context
  or whole GPU still end the session.
- **Bitrate follows the link**, from 4 to 60 Mb/s. With `--adapt` every image
  record carries a `clock` line, and the viewer returns `E<stamp>` when the
  record has arrived. Delay above the recent minimum lowers the rate through
  `Q<bits per second>`; it climbs back while the link stays clear. Lossless
  patches are not rate limited.

Both hosts and viewers need this version for reconnect and adaptation. End
the Linux session before installing: a running desktop keeps its old broker.

Verification: `python3 -m unittest test_relay` covers takeover, detach,
encoder restart, echoes and the rate controller. `make check-encoder` runs the
capture path against a scripted encoder without a GPU. A local simulation
sent full-motion 60 FPS records through a throttled pipe, without SSH, TCP or
a real encoder. Added delay, median / p95:

| Link | Fixed 60 Mb/s | Adaptive |
| --- | ---: | ---: |
| 200 Mb/s | 4 / 4 ms | 4 / 4 ms |
| 50 Mb/s | 140 / 252 ms | 8 / 62 ms |
| 30 Mb/s | 238 / 423 ms | 3 / 60 ms |
| 15 Mb/s | 487 / 887 ms | 0 / 46 ms |

## Input latency at 60 Hz · 2026-12-23

Plasma sometimes reports full-screen damage for a small edit. After a gap
of at least 45 ms, the host can compare a GPU snapshot with the previous
staged source. A compute shader checks every RGB pixel, expanding changes
to 16 × 16 blocks. Only the bounds (16 bytes) return to the CPU before
the host chooses a path. Unchanged images are skipped. A bounding box of
at most 65,536 pixels travels as a lossless patch. Larger changes retain
the HEVC path. The extra snapshot uses about 19 MiB on the GPU.

The first frame, refresh, reconnect and resize always establish a video
reference. An ordinary damage patch invalidates the comparison reference
until another video frame. A locked pointer bypasses comparison and keeps
the 1 ms KWin margin. Unlocked desktop frames now wait 2.5 ms. This is
still a timing workaround; it cannot guarantee completion of the GPU
producer. Continuous streams bypass comparison on intervals below 45 ms.
Set `DR_SPARSE=0` in the Plasma **host** environment before startup
to disable comparison. `make check-sparse` tests the shader on the GPU.

Run the Plasma viewer with `--latency-test` for a 160 × 160 edit, add
`--full` for a whole-screen Qt repaint or `--motion` for a continuously
moving SDL OpenGL scene paced at 60 Hz. Add `--baseline` to disable the
comparison and restore the previous 1 ms margin inside the disposable fixture.
Keep runs serial, alternate
order and discard incomplete presentation samples. The timing window
floats during these tests so macOS can report drawable presentation.
The start is synthetic W dispatch; the endpoint is Metal's timestamp.
These timings exclude physical input, scanout and game simulation.

**Results:** Fedora 44, RTX 5060 Ti, docked MacBook Pro via SSH, isolated
nested KWin, 3440 × 1440 at 60 Hz, audio off, floating test window, 3
warm-ups plus 30 measured transitions per run. Synthetic W to Metal
presentation, milliseconds, in run order:

| Workload | Baseline median / p95 | Candidate median / p95 | Candidate median / p95 | Baseline median / p95 |
| --- | ---: | ---: | ---: | ---: |
| Small edit | 49.2 / 61.2 | 43.4 / 58.2 | 41.2 / 58.8 | 48.7 / 60.6 |
| Captured motion | 86.9 / 99.5 | 94.8 / 106.9 | 74.0 / 93.1 | 94.8 / 106.3 |

63 of 66 candidate small edits (including warm-ups) used patches vs zero
on the baseline. Median record-to-canvas time fell from 8.54–8.79 to
0.77–0.83 ms. All motion responses used HEVC. No consistent improvement
in motion; GPU completion to presentation varied from 34.5 to 50.3 ms
across run medians. A separate two-drawable test with display sync on
gave 81.8 and 83.7 ms vs 66.1 and 84.7 ms with three; keep the default.
Earlier motion trials before enabling SDL relative mode sometimes sampled
the visible pointer instead of the response marker and were excluded.

The Chromium/Dolphin regression explicitly focused Xwayland Dolphin and
verified 35 different positions. The installed 1 ms baseline showed 49
early panel losses in 616 frames under concurrent load. Two 2.5 ms desktop
runs showed zero in 605 and 597 frames. The audit covers the panel strip
only. The fullscreen composition fixture passed click, W, multiline paste,
alpha blend and Vulkan. The lock test received all 9,600 movement units
both on capture and recapture.

An unpaired check using the staged host in a disposable session gave
56.2 ms for the small edit (0.73 ms record-to-canvas, 35.2 ms GPU-end to
presentation) and 90.8 ms in motion. Presentation varies between runs.
The separate desktop1 offscreen Vulkan and silent PCM check delivered
59.73 FPS over 300 intervals, 21.94 ms p95 gap and no late audio drops
after startup. It does not measure Plasma gameplay.

## Rolling performance history · Plasma v0.5.1 · 2026-12-23

Normal Plasma connections send one numeric report per second over the
existing SSH input channel even with the overlay hidden. The bridge
consumes these reports before game input. The `dankrelay-history` user
service keeps up to 1,800 samples in memory, expires them after 30 minutes
and stops with Plasma. Viewer disconnects preserve recent history. A
service restart clears it. The owner-only Unix socket is in the private
Plasma runtime. No images, audio content, clipboard, window names or
keystrokes are stored by the collector.

On the host, `python3 ~/.local/share/dankrelay/plasma1/history.py 300`
returns the last five minutes as JSON lines. The argument is seconds.
Each interval includes Unix time in ms at host receipt, video FPS, image
Mb/s, update and presentation counts, and P50/P95/P99 in microseconds
for presentation gaps and Mac processing through presentation. Missing
timings are null. Per-interval percentiles cannot be averaged to obtain a
session percentile. Mac and bridge audio drops count 10 ms blocks. Manual
refresh requests and automatic recovery attempts are counted separately.
GPU and encoder utilization and VRAM use cover the whole rendering GPU
on the primary GPU via NVML when available. Reports are best effort;
gaps can indicate a disconnect or unavailable collector.

The private KDE profile disables BlueDevil autoloading in `kded5rc`.
On Fedora 44, unloading that module stopped repeated OBEX activation
requests (zero over a two-minute follow-up). Host Bluetooth is unchanged.
Re-enable the module in the private session's Background Services if needed.

Verification: 3440 × 1440 at a 60 FPS target, isolated Xwayland timing
fixture over SSH from the MacBook with the HUD hidden. Nine reports
contained 91 video updates, 125 presentations and nine GPU samples.
The installed app passed `--hud-test`; `python3 -m unittest test_relay`
checks expiry, numeric fields and separation from game input.

## Performance overlay · Plasma v0.5 · 2026-12-23

Use **Control–Option–H** or **Show Performance Overlay** in the Mac app
menu. The panel is off by default, passes clicks through and refreshes once
a second. It measures each active connection independently:

- **Video FPS** counts decoded HEVC records. **Patches/s** counts lossless
  updates separately. Neither measures FPS inside the game.
- **Mb/s** counts the received image payload, excluding audio, protocol
  headers and SSH overhead.
- **P95 gap** is the 95th percentile of intervals between Metal presentations
  of stream updates. An idle desktop produces few updates and large gaps.
- **Mac P50** is the median from a complete image record at the Mac parser
  through decode, upload and reported presentation. Missing timing samples
  display as a dash. This excludes upstream latency and physical scanout.

`--hud-test` checks the counters, idle reset, mouse hit testing and menu
toggle. `--hud` starts with the panel visible. `--latency-test --full` now
measures GPU completion and the interval from GPU completion to presentation
on each matched drawable. Discard incomplete runs. The timing probe uses
the midpoint of the two central samples for the median.

**Experiments:** 3440 × 1440, 60 FPS target, Fedora 44 RTX 5060 Ti to a
docked MacBook Pro over SSH, concurrent gaming session, synthetic Xwayland
full-screen changes, 30 measured transitions per run after three warm-ups.
These tests did not measure Palworld keypresses. Transaction presentation
gave 129.6 vs 124.0 ms median in the only complete pair. With the overlay
on, NV12 conversion in Metal gave 116.1 and 122.1 ms vs 117.4 and 121.7 ms
for the original decoder. The new shader shifted colors near sharp edges
on a synthetic BT.709 block pattern. Neither experiment shipped.

Final build, same conditions, overlay off/on/on/off: median synthetic
input to Metal presentation was 121.24 / 116.57 / 124.07 / 120.44 ms.
Median GPU completion to presentation was 37.02 / 36.42 / 36.31 / 35.67 ms.
No consistent overlay penalty or end-to-end improvement was established.
The separate offscreen Vulkan + silent PCM test delivered 59.33 FPS over
300 intervals (28.07 ms p95 gap, 40.51 ms max), 629 scheduled audio blocks
and no late drops after startup. This test did not draw the overlay.

## Plasma game mouse · 2026-12-23

Control–Option–G captures the Mac pointer. On the first relative movement
the Plasma bridge taps Right Ctrl to grab nested KWin, with a 5 ms grace
period for lock activation. Release, absolute motion and normal disconnect
undo the grab. KWin uses a toggle: a manual Right Ctrl (Right Command with
the default swap) or an interrupted bridge can invert the state. If needed,
release Mac capture and tap that key once to restore desktop movement.

`dbus-run-session -- python3 mouse_test.py --plasma` uses an isolated
fullscreen SDL X11 target on the installed Fedora 44 Plasma runtime.
120 horizontal movements of 80 units delivered 0 before grabbing, 9,600
after grabbing, 0 after release and 9,600 after recapture. This tests
the Linux path independently of the Mac and Palworld.

## Plasma audio and input timing · v0.4 · 2026-12-23

Connect with **DankRelay Plasma**. **Mute Desktop Audio** controls local
playback. Audio comes from the separate Plasma session. Apps already running
before audio was enabled may need reopening. Steam in IceWM is outside
this audio graph. Plasma now needs PipeWire, pipewire-pulse, WirePlumber's
policy profile and `parec`. As before, install with `install-desktop.sh
--plasma` and build with `sh mac/build.sh --plasma`.

`dankrelay-audio` is a transient user service bound to `dankrelay-plasma`.
The private runtime contains a virtual stereo sink and its monitor; hardware
and network discovery are excluded. A viewer requesting `--audio` reads only
`dankrelay.monitor` during its connection. The bridge timestamps video and
10 ms stereo PCM records on a common monotonic clock over SSH. 48 kHz,
16-bit stereo costs about 1.54 Mbit/s when active. Silence uses empty
records. AVAudioEngine schedules playback using a bounded lead based on
Metal presentation feedback. Old audio may be discarded to limit delay.
Mute stops local rendering; disconnect also stops capture.

**Verification:** Fedora 44 RTX 5060 Ti, docked MacBook Pro over SSH,
3440 × 1440, 60 Hz target. `--av-test` used the desktop1 Vulkan fixture
with full-size silent PCM records: 59.55 FPS over the middle 300 video
intervals, 22.34 ms p95, 619 scheduled blocks, no late drops after the
first second. Two installed `--window-test` connections advanced the
muted player clock and dropped 17/790 and 6/812 (dropped/scheduled)
blocks, including 4 and 2 drops after the first second. Audible quality,
physical A/V sync, and game behavior have not been measured.

**Input test:** `--latency-test` and `--latency-test --full` send synthetic
W down/up from the Mac writer to an isolated Xwayland PySide6 target via
the production broker and relay. The target changes a center square or
the full desktop. A tiny visible Metal viewport timestamps presentation.
Both workloads returned HEVC for all 33 transitions. The fixture omits
audio, physical keyboards, scanout and actual game logic. After three
warm-ups, 30 measured events per run gave:

| Change | Linux receive to packed record (median) | Mac input to canvas (median) | Mac input to presented (median / p95) |
| --- | ---: | ---: | ---: |
| Center | 7.62 ms | 30.88 ms | 66.55 / 82.78 ms |
| Full | 32.32 ms | 58.54 ms | 103.71 / 114.72 ms |

The viewer now submits texture uploads and draws in order on one Metal
queue, with at most two outstanding uploads. `--serial` restores the
per-upload CPU wait. An A/B full-screen run reduced median CPU update
time from 11.15 to 6.04 ms but did not improve median presentation time
(94.51 vs 97.88 ms). GPU completion is still required for diagnostic pixel
reads. No general input latency improvement has been established.

## Dolphin compatibility launcher · 2026-12-23

The timing margin alone did not resolve the reported Dolphin glitches.
The DankRelay Plasma profile now launches Dolphin with Qt's `-platform xcb`
through Xwayland. Use the application launcher or pinned icon. Existing
windows, direct commands and requests routed to an already running file
manager may still use Wayland. Other apps keep their own platform defaults.
The launcher opens a new window and leaves any existing profile override
untouched. The system desktop entry is unchanged. To opt out, copy the
system Dolphin desktop entry over the profile entry in
`~/.local/share/dankrelay/plasma-profile/data/applications/`.

Same Fedora, GPU and Chromium animation as below. With no capture margin,
native Dolphin showed six panel losses over 607 frames during a Meta-drag,
versus none in 598 frames with Xwayland. With the deployed 1 ms margin,
two runs through the new launcher had zero detected losses over 607 and
603 frames. `drag_test.py` now needs gtk-launch and wmctrl; it verified
35 distinct X11 positions per run. The audit measures the bottom strip,
not every pixel in Dolphin. The underlying synchronization issue remains open.

## Plasma capture timing · 2026-12-23

The paired checker saw eight panel loss events in 1,517 live records
(1,473 video, 44 patches). All began on video, lasted one or two records,
and affected both endpoints. A separate local reproduction compared
the bottom 32 rows of the staged NVENC texture against the same locked
DMA-BUF two milliseconds later. Six of 599 frames lacked the panel at
copy time but contained it at the later read. The DMA-BUF already polled
readable. Nested KWin did not supply explicit acquire fences in a test
with DRM syncobj advertised.

The Plasma host now waits 1 ms after import before reading either tiles
or video. This is a timing workaround, not a GPU completion guarantee.
The extra two-millisecond readback is exclusive to the test below.

Fedora 44, Plasma 6.8.4, RTX 5060 Ti, NVIDIA 620.85.02, 3440 × 1440,
Chromium Wayland local canvas animation beside a synthetic Dolphin drag:
zero large strip changes or missing panels across two 600-frame runs at
the new margin. This workload does not establish game latency or behavior
under GPU saturation. The drag targets the default test layout by coordinates.

From the built source directory with the Plasma runtime installed:

```sh
systemd-run --user --quiet --pipe --wait --collect --working-directory="$PWD" \
  --property=RuntimeMaxSec=23 dbus-run-session -- python3 drag_test.py --plasma
```

## Optional panel check · 2026-12-23

Launch the Plasma viewer with `--panel-check` and connect. For the first
180 seconds of each connection the bridge independently decodes outgoing
HEVC and applies raw tiles to the bottom 32 rows. The Mac reports two counts
from the matching Metal canvas before drawing. The private runtime file
`$XDG_RUNTIME_DIR/dankrelay-plasma/panel-check.json` stores aggregate
counters for the latest run. A new diagnostic connection replaces it.
Normal connections never start the checker. No images are saved.

Fewer than 300 strong horizontal pixel transitions and under 60% dark
pixels suggest the Breeze panel may have disappeared. Use with a visible
bottom panel over the default wallpaper. Fullscreen apps and auto-hide can
trigger false positives. Drag counters use the left button's state at the
bridge. A match implicates the outgoing stream or earlier stages; the
check cannot distinguish KWin from capture or encoding. An overloaded
decoder stops measuring. The extra decoding and readback can affect timing.

Fedora 44 / MacBook Pro, 3440 × 1440: 470 replay records paced at 60
records/s plus three artificial panel changes were compared with synthetic
client reports. Two live connection pairs also exercised real Metal readback.

## Ordered presentation · v0.3.2 · 2026-12-23

Restored synchronous draw submission after reports of Dolphin sidebar and
panel corruption during hover. This reverts the v0.3.1 draw coalescing
experiment. The underlying cause remains unconfirmed.

`--tile-test` accepts a hybrid recording on stdin ending with `complete`.
Include both partial-width and full-width patches. It checks every rendered
RGB channel against its source tile at native size (tolerance one level).
An isolated 3440 × 1440 Plasma session with 60 pointer moves over Dolphin's
sidebar produced a replay with 114 partial-width updates, two full-width
updates and 60 HEVC frames. The MacBook Pro passed the offscreen comparison
and two live reconnects. This does not check KWin's original damage reports
or physical display timing.

## Plasma shortcuts and refresh · v0.3.1 · 2026-12-23

In the focused Plasma viewer, Command maps to Linux Ctrl and Control to
Meta (Super). Command-Q and macOS system shortcuts remain local. Use
**Swap Command and Control** in the app menu to revert for games.
Control–Option–G still toggles mouse capture. Control–Option–R or
**Refresh Desktop** releases input and requests a fresh HEVC keyframe.
This rebuilds the viewer canvas; it cannot repair an already stale source.

Command-V sends Mac plain text (UTF-8, up to 256 KiB) on demand through
SSH to `wl-copy --sensitive` on the private KWin socket. Konsole uses
Command-Shift-V. With swapping disabled use Control instead of Command.
Command-C/X inside the viewer selects Linux-local paste until the Mac
clipboard changes. The viewer does not transfer Linux contents to macOS.
Clipboard history in remote apps may retain pasted data.

The viewer coalesces draw requests while preserving ordered texture updates.
On the MacBook Pro, `--input-test` used a private pasteboard and synthetic
events; `--window-test` verified two live reconnects with a forced refresh
per connection. `plasma_test.py` verified a multiline Unicode paste on an
isolated Plasma clipboard. No physical input latency measurement yet.

## Plasma preview · v0.3 · 2026-12-23

Open **DankRelay Plasma** in the Mac's Applications folder and click
**Connect**. The original DankRelay still opens IceWM. Each viewer's
**End Linux Session** targets only its own service. Disconnect keeps
applications running. Both desktops share your Linux user and home files.
Plasma uses separate XDG settings and data in
`~/.local/share/dankrelay/plasma-profile`. Applications may need configuring
again. Do not start Steam in both sessions. Finish downloads, exit Steam
in IceWM, then launch it in Plasma. Steam library discovery is untested.

Fedora 44's KWin Wayland and plasmashell 6.8.4 run nested with Breeze Dark,
a private session bus and Xwayland. This is a minimal Plasma session:
normal system login, power management and screen locking are omitted.
KWin uses OpenGL with overlays and direct scanout disabled. The host
captures the full-size synchronized child plane; the Mac supplies the local
pointer. Presentation feedback follows the virtual display clock.

With the build dependencies below and KDE installed, run `make terminal`
and `bash install-desktop.sh --plasma` using the same `PREFIX` for both.
On the Mac use `sh mac/build.sh --plasma` and copy `mac/DankRelay Plasma.app`
to `~/Applications`. The original app and host need no changes.

Verification on 2026-12-23 at 3440 × 1440: the installed Mac `--window-test`
connected twice to the persistent Plasma service. The isolated
`dbus-run-session -- python3 plasma_test.py --plasma` test uses PySide6,
PyAV and NumPy. It verified a click and W in a centered window, decoded
both known colors of a painted alpha blend, and ran a 90-frame Vulkan cube
via Xwayland on an RTX 5060 Ti. This does not cover all transparent windows,
the reported black rectangles, or Palworld performance.

## Stream recovery · v0.2.1 · 2026-12-23

The previous host disconnected clients at 8 MiB of queued data. The desktop
and Steam survived the reported interruption. There was no recorded queue
depth at that moment, so the cause of that particular incident is uncertain.
The disconnect was reproducible with a blocked receiver and ten synthetic
700 × 440 patches. `python3 -m unittest test_relay` covers that workload.

The Mac requests `--hybrid` over SSH. The bridge compresses lossless tiles
of at least 4 KiB with zlib level 1 when smaller. In a four-second sample
with Steam open, the same 23 records took 565,196 bytes instead of 11,306,225.
Above 1.5 MiB queued, the bridge finishes its current records, discards stale
updates while draining and requests a full IDR. A `reset` marker tells the Mac
to restart sequence numbering and HEVC decoding. Resync releases held inputs;
a held key may need pressing again after a severe stall. The next host start
also replaces the old 8 MiB disconnect with backpressure. Old clients still
receive uncompressed records.

The Mac `--replay-test` reads a known verification stream from stdin. Two
passes separated by a reset verified 36 HEVC frames, 12 compressed patches
and all six cursor positions. Two eight-second installed viewer sessions
reconnected to the original desktop with Steam open. A fresh Steam launch
was not repeated. Mac rollback: `<build-dir>/desktop-0.2.app`.

## Interactive desktop · v0.2 · 2026-12-23

Open `~/Applications/DankRelay.app` on the Mac and click **Connect**.
The IceWM desktop starts with Alacritty open. Use the lower-left menu for
Files, Steam, Terminal and the Vulkan cube. Click in the image to focus it.
Control, Option and Shift map to Linux Control, Alt and Shift on a physical
US keyboard. Command stays on macOS. **Control–Option–G** toggles relative
mouse capture for games. Switching away releases held buttons, keys and capture.

**Disconnect** leaves the desktop running on Linux Desktop. Reconnecting
starts with a new full HEVC frame. Only one viewer can connect at once.
**DankRelay → End Linux Session…** stops the desktop and all its apps after
confirmation. Save work first. The session does not survive host reboot.

### How it works

The Mac opens the existing authenticated `<linux-host>` SSH connection.
`desktop.py` starts a transient systemd user service on demand. A private
Unix socket carries ordered video/patch records and returns input to a
virtual wlroots seat. The host runs rootful Xwayland with glamor at
3440 × 1440 in a dedicated runtime directory. IceWM manages the X11 apps.
Xwayland listens locally only; its authorization data lives in anonymous
memory. No kernel input device, login screen, physical monitor, new network
port or boot service is needed. Apps run as the Linux user with access to
the real home directory. This grants the same file access as a local desktop.

The host targets 60 Hz for frame callbacks. While detached it skips encoding
and lowers callback cadence to 10 Hz. A detached test session held about
354 MiB of VRAM on the first RTX 5060 Ti. End the session to free it.

### Build and validation

Use the terminal build dependencies below plus Xwayland, systemd user services,
IceWM 4.0.0 with its data files, Imlib2, D-Bus, libxkbcommon and Alacritty.
Run `make terminal` then `bash install-desktop.sh` with the desktop stopped.
The test deployment used `PREFIX=<prefix>` for both
commands and `ICE_PREFIX=<ice-prefix>` for installation. The
installer stages private files in `~/.local/share/dankrelay/desktop1/`.
On macOS run `sh mac/build.sh` and copy `mac/DankRelay.app` to `~/Applications`.
This local build is ad-hoc signed. The original Mac app was moved to
`<build-dir>/preview-0.1.app` for rollback.

Tests below use the installed `Contents/MacOS/DankRelay` executable on
the MacBook Pro, with Fedora 44 and NVIDIA 620.85.02 on Linux Desktop.

- `--input-test`: an isolated SDL2 fullscreen target received absolute and
  locked relative motion, click down/up, scroll and W down/up over SSH.
  This uses synthetic events and control messages, not physical peripherals.
- `--motion-test`: a 360-frame Vulkan cube rendered on one RTX 5060 Ti over
  Xwayland. The middle 300 video intervals on the Mac measured 60.00 FPS,
  p95 19.37 ms, max 25.38 ms after hardware decode and offscreen Metal draw.
  Earlier buffered reads produced a 203 ms worst gap. The viewer now reads
  available pipe bytes immediately. This measures cadence, not round-trip
  input latency, scanout or performance in a particular game.
- `--window-test`: connects twice to the real desktop for eight seconds
  each. The same desktop survived both disconnects. `make check` and
  `make check-terminal` also passed. `--verify` retains the v0.1 fixture.

Current limits: X11 desktop, fixed output size, one GPU per application,
no audio or controllers, no adaptive transport. Steam is a launch option;
sign-in, Proton, individual games and hotspot performance remain untested.

## Historical native Mac preview · v0.1 · 2026-12-23

In the original preview, click **Connect**. The first three
seconds exercise scrolling, cursor motion and resizing. A live Fedora terminal
then displays time, uptime, RAM and GPU readings once per second. This is a
fixed read-only demonstration. Disconnect ends the temporary session;
reconnecting starts a new one. The preview ends automatically after 600
status updates. No desktop login, publicly listening socket or daemon is needed.

The Mac uses its existing `<linux-host>` SSH alias with batch mode and strict
host-key checking. `stream.py` creates a private Linux runtime directory,
launches the compositor and Alacritty and forwards ordered records on stdout.
The app requires hardware HEVC decode via VideoToolbox. Full frames replace
a persistent BGRA Metal texture; lossless patches update just their rectangles.
The Metal shader fits the canvas to the window. SSH uses reliable ordered
delivery, so congestion can stall display. This preview has no input channel,
audio, stream adaptation, session resume or measured end-to-end latency.

Build the host with `make terminal` as below. Stage `terminal`, `stream.py`
and the stock `alacritty` executable under `~/.local/share/dankrelay/preview1/`
on Linux. Put any non-system runtime libraries under `lib64/` there (test
setup: wlroots 0.20, libseat, libliftoff, libxcb-errors). Build the viewer
on Apple Silicon with `sh mac/build.sh` and copy `mac/DankRelay.app` to the
user Applications folder. The local signature is ad hoc, without notarization.

Verified on the MacBook Pro with Swift 6.4.4, macOS 27.2 target, and the
Fedora RTX 5060 Ti host. `DankRelay.app/Contents/MacOS/DankRelay --verify`
ran the actual network path into an offscreen Metal render target. The installed
build decoded 17 HEVC frames and 8 tiles, verified six cursor positions,
both color markers and both resize transitions. `--window-test` exercised two
eight-second connections using the view and its regular Connect action
(39 and 43 render submissions respectively). These counts are not FPS.
Linux terminal processes exited and GPU memory returned to baseline.

## First unmodified application · 2026-12-23

`make check-terminal` launches stock Alacritty inside DankRelay's single-window
wlroots host. This is a local integration test. The harness creates a private
temporary runtime directory and home, runs a fixed Bash workload, decodes
the stream with PyAV and removes the temporary files. Use only with the
trusted test client. There is no authenticated remote session or user input.

The headless output stays at 3440 × 1440 while xdg-shell configures the
window to full size, 1720 × 720 and full size again. The host advertises
EGL's non-external-only ARGB8888 and XRGB8888 modifiers for the NVIDIA
render node at 04:00.0. Advertising only the synthetic fixture's XR24
modifier caused Alacritty's first buffer swap to fail. Each application
buffer is imported into EGL at commit time. Small damage rectangles yield
lossless patches. A size change forces a new HEVC base and clears uncovered
pixels. The test checks the shell's PTY dimensions as well as the decoded
image, including cursor columns, colored batch markers and cleared padding.

In addition to the build dependencies below, use wlroots 0.20 development
headers and runtime, libdrm, pixman, libxkbcommon, Alacritty, Bash, awk and
coreutils. On the test machine: `make PREFIX=<prefix> check-terminal`
while the extracted packages remain available. The target uses the Fedora
`lib64` layout. Run through the harness, not on an existing Wayland session.

Three consecutive runs on Fedora 44, NVIDIA 620.85.02, RTX 5060 Ti,
wlroots 0.20.2 and unmodified Alacritty 0.17.0 passed. Each ran 12 batches
of 24 rows. PTY size was 382×65 → 191×32 → 382×65 columns × rows.
Each decoded 16 HEVC frames, 7–9 patches, six cursor positions and ten
distinct batches scrolling to the top. Frame counts depend on commit
coalescing. These are correctness checks, not a 60 Hz benchmark.

Limits: one normal-transform, scale-one, opaque terminal with a single-plane
DMA-BUF; implicit synchronization; no deferred transactions, decorations,
subsurface composition or physical input. The cursor is the terminal's text
cursor, moved by shell escape sequences. The shell exits after the test.

## First experiment: a hybrid framebuffer

`make check` exercises three trusted clients, each with a minimal Wayland
compositor on a private socketpair. No login, monitor, desktop capture or network
listener is involved. It accepts one opaque XRGB8888 surface and one damage
rectangle per commit. **Never expose this fixture to other clients.**

The original client uploads changed rows from `wl_shm`. The GPU client
shares a persistent CUDA allocation directly with NVENC through the compositor.
The local receiver retains its own canvas:

- No damage: preserve the canvas. The test emits a marker with zero image bytes.
- Up to 1/16 of the screen: copy a lossless rectangle from the client
  buffer (GPU readback for this rectangle only). This threshold is a starting heuristic.
- Larger damage: replace the canvas with a full HEVC frame. The encoder reads
  the CUDA allocation directly. Decoder reference frames stay separate from
  the patched canvas.

The test pipe carries an ordered sequence number, type, rectangle and payload
length followed by bytes. This is a local replay format. It assumes reliable
ordering and a first full frame. See [Issues](the issue tracker)
for input, transport and the Mac viewer.

## Reproduce

Use Linux with a supported NVIDIA GPU, CUDA driver and toolkit headers,
NVENC API 13 compatible driver, `nv-codec-headers`, `wayland-devel`, GCC,
Make, Bash, nvcc with GCC 15 and compute_120 support, Python 3, PyAV with HEVC decode, and NumPy. Run `make check`
with the chosen GPU visible as CUDA device 0. Override `CUDA` for a toolkit
outside `/usr/local/cuda`. The DMA-BUF build also needs `wayland-scanner`,
stable `linux-dmabuf-v1.xml` from `wayland-protocols-devel`, GBM, EGL and
OpenGL headers and libraries. `PREFIX` defaults to `/usr`; on the test machine
use `make PREFIX=<prefix> check` while the extracted Fedora
development packages are available. The check fails on encoder errors, missing records,
unexpected update types, incorrect glyph pixels or sampled stripe errors.

## Baseline · 2026-12-23

Single RTX 5060 Ti, Fedora, CUDA 13.3 headers, NVENC headers 13.0.19.1.
3440 × 1440, HEVC P1 ultra-low-latency, 60 Mbps CBR, nominal 60 fps,
no lookahead or B frames. Synthetic moving grayscale stripes, one idle
commit and a 16 × 32 glyph. PyAV 19 decoded 61 video frames; the glyph
used 2,048 bytes and matched exactly. Idle image payload was zero.

Map through blocking bitstream lock, 61 samples including startup:
median 3.495 ms, p95 3.796 ms, maximum 6.107 ms. Excludes client drawing,
shared-memory upload, output writes, decoding and presentation. The test
runs unpaced and serially, so it establishes neither sustained 60 fps nor
interactive latency.

## Paced CUDA IPC experiment · 2026-12-23

The GPU producer uses a private Wayland extension (`dr_cuda`) to create
a `wl_buffer` from CUDA memory and event handles. It records the event
after drawing, then commits. The server waits for that event before reading
and releases the buffer after unmapping NVENC. The client checks release
before reuse and retains the allocation until the importer closes it.
Only use this between the fixture processes on the same device.

After `make check`, run `python3 bench.py --shm` and `make bench` separately.
Each verifies the recorded stream after timing and exits nonzero on any
deadline miss. Same codec, GPU (04:00.0, PCIe Gen3 x2 slot) and stripes as
above. One video base, idle and patch precede 600 motion frames per path.
At 3440 × 1440, 60 Hz, each deadline falls 16.67 ms after its scheduled
start. Slot time includes scheduling, drawing, Wayland, encoding and the
release roundtrip. It includes accumulated lateness when the client falls
behind. No network, live decode, display or physical input is measured.

- CPU drawing + shared memory: median upload 11.431 ms, median NVENC
  3.494 ms. 600/600 late, ending about half a second behind schedule.
- GPU drawing + CUDA IPC: median event wait 0.052 ms, median NVENC
  2.386 ms. Slot median 2.586 ms, p95 2.945 ms, p99 3.012 ms, max
  3.064 ms. 0/600 late. No explicit full-frame host transfer in this path.
  The separate glyph update reads 2,048 bytes back to the CPU.

Both produced 601 decodable frames and an exact glyph. This compares two
complete producer paths, including different drawing implementations. It
does not isolate the effect of IPC on encoder speed.

## Standard Wayland DMA-BUF · 2026-12-23

`make bench-dma` tests `zwp_linux_dmabuf_v1` v3 on the 04:00.0 render node.
The test client draws with OpenGL into a GBM object and sends its file
descriptor, stride and modifier via `create_immed`. The receiver imports
the same storage with EGL. This fixture accepts just the probed layout:
one 3440 × 1440 XR24 plane, offset 0, stride 13760, NVIDIA modifier
`0x300000000e08014`. Linear allocation failed on this driver.

Direct NVENC registration of the external EGL texture returned status 23.
Video uses one GPU-local copy into an RGBA8 texture registered with NVENC.
No explicit full-frame CPU readback. The tile path reads just the 2,048-byte
glyph. The producer blocks on `glFinish` before commit and waits for
`wl_buffer.release` before reuse. This does not exercise explicit sync fences
from ordinary applications. The compositor still supports only this trusted
test client, one buffer, one surface and a single damage rectangle per commit.

Final sequential run, same GPU and codec settings as above, 600 scheduled
frames per path. DMA-BUF adds red and blue orientation markers and signals
limited-range BT.709 in HEVC. Offline decoding checks those colors, motion,
idle and exact glyph pixels. `make check` also rejects a malformed stride.

| Scheduled draw through release (ms) | Median | p95 | p99 | Max | Late |
| --- | ---: | ---: | ---: | ---: | ---: |
| DMA-BUF | 3.466 | 3.640 | 5.556 | 7.862 | 0/600 |
| CUDA IPC | 2.687 | 3.010 | 3.058 | 3.307 | 0/600 |

DMA-BUF medians: producer finish 0.090 ms, GPU staging 0.154 ms, NVENC
2.553 ms. An earlier DMA-BUF run peaked at 11.647 ms with no misses.
The timed segment excludes initialization and first use (one cold staging
call took 90.6 ms). These are short synthetic host tests. Neither app
compatibility nor input-to-display latency has been established.
