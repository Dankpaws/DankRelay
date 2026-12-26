# Streaming and troubleshooting

## What each host supports

| Feature | Windows 11 | Linux Plasma | Linux IceWM |
| --- | --- | --- | --- |
| Desktop | Active Windows console | Separate Wayland session | Separate Xwayland session |
| Hardware video | Intel Quick Sync HEVC | NVIDIA NVENC HEVC or AV1 | NVIDIA NVENC HEVC or AV1 |
| Small screen changes | Lossless tiles | Lossless tiles | Lossless tiles |
| Network | SSH by default, optional QUIC | Automatic or manual | Automatic or manual |
| Desktop audio and text clipboard | Yes | Yes | No |
| Game controller forwarding | No | With writable `/dev/uinput` | With writable `/dev/uinput` |
| Installation and updates | On the PC | From the Mac or Linux | From the Mac or Linux |

The viewer uses VideoToolbox for hardware decoding and Metal for presentation. Each host can send a small changed region on its own, so editing a line of text does not require a new video frame. For larger changes the host streams video. On Linux, lossless updates restore fine details when motion stops.

## Adjust one machine

Open the machine and use the **Desktop** menu. Changes apply to that machine. To change a saved profile before connecting, right-click its card and choose **Edit…**.

- **Windows** — Start with **Use recommended settings** for HEVC over SSH at 1920 × 1080 and 15 Mb/s. Turn it off to customize the transport, resolution, or bitrate cap. [QUIC on Windows](../windows/README.md#optional-quic) is opt-in during installation.
- **Linux** — **Tune Automatically** checks throughput, round-trip time, jitter, UDP reachability, and hardware codec support. The app can reuse the result for up to 24 hours for the same host and display scale. After changing networks, choose **Desktop → Run Connection Test…** and review the recommendation. **Use These Settings** applies it.
- **Custom Linux settings** — **Use AV1 Video** needs hardware support at both ends. HEVC is the fallback. Changing settings manually switches to custom mode. Choose **Reset to Automatic** to restore tuning.
- **Network** — SSH starts the connection. Optional QUIC needs a reachable UDP path and uses separate control, audio, and video streams. If the QUIC handshake fails, the app can fall back to SSH. Changing transport reconnects the viewer.
- **Display** — Match the Mac display, use HiDPI, or choose a fixed resolution. Linux rounds dimensions down to multiples of 16 for NVENC. The bitrate menu offers 15, 30, 60, and 100 Mb/s caps.

## Audio, clipboard, and input

Windows captures the default playback device. Plasma uses a private PipeWire session. When supported, Opus carries stereo audio at 48 kHz in 10 ms packets. PCM is the fallback. To silence the stream, choose **Desktop → Mute Desktop Audio**.

Windows and Plasma share UTF-8 clipboard text up to 256 KiB. Copying remote text updates your Mac clipboard. Pasting sends the Mac text to the remote desktop.

For games, use **Desktop → Capture Mouse** for relative input. On Linux, one supported controller paired with the Mac can be forwarded through `/dev/uinput`. See **Help → Keyboard Shortcuts** for controls available in your current session.

## Connection trouble

| Symptom | First check |
| --- | --- |
| Cannot sign in | [Test noninteractive SSH from the Mac](macos.md#check-ssh-access) with the exact saved address. |
| SSH works but there is no desktop | Open **Help → Diagnostics…**. Check the [Windows service](../windows/README.md#troubleshooting) or the [Linux host installation](linux.md#verify-and-troubleshoot). |
| QUIC does not connect | Select **Try over SSH** when offered or choose SSH in the machine settings. |
| Picture stalls | Try **View → Refresh Picture** when available. Check the performance overlay during motion. An idle desktop may send few frames. |
| Image breaks up during motion | Lower the resolution or bitrate cap. On Linux, rerun the connection test. |
| Need to report an issue | Use **Copy Redacted Support Bundle** in Diagnostics. Review it before sharing. Raw logs can contain machine names and paths. |

## Performance and development

**View → Show Performance Overlay** shows frame rate, lossless patches, bitrate, frame gaps, presentation latency, codec, and transport. **Low-Latency Full Screen** disables synchronized presentation in full screen and may cause tearing.

The [engineering log](ENGINEERING-LOG.md) records earlier Linux measurements, including a roughly 2.55 ms median encode time for synthetic 3440 × 1440 frames on an RTX 5060 Ti. That measurement covers encoding alone. End-to-end latency also includes capture, networking, decoding, and display.

Run the relevant tests from the source root. The Windows bridge suite uses a simulated host with loopback traffic. The encoder and sparse update checks require the Linux graphics stack.

```sh
python3 -m unittest windows.test_windows_relay
python3 -m unittest test_relay test_autotune test_updater
make PREFIX=/usr check-encoder
make PREFIX=/usr check-sparse
```

On a Mac after building DankRelay, run the profile and viewer checks.

```sh
python3 -m unittest test_hub_config
"mac/DankRelay.app/Contents/MacOS/DankRelay" --hud-test
```

[Windows protocol](../windows/PROTOCOL.md) · [Mac app](macos.md) · [Back to DankRelay](../README.md)
