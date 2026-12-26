**DankRelay’s first GitHub release adds a native Windows 11 host and a redesigned Mac app.** Pin a remote, headless Windows workstation next to your Linux workstation in **Machines**. Let DankRelay tune the workstation for your display and network. Each machine remembers its own settings.

## Windows joins Linux

On **Windows 11**, connect to the desktop already open on the PC. Unlock it from your Mac, hear desktop audio, and copy text in either direction. **File → Disconnect** leaves your apps running. The sign-in shortcut is in **Help → Keyboard Shortcuts**.

The new Windows service uses DXGI for capture and Intel Quick Sync for HEVC video. Small changes, like one line of text, travel as lossless tiles. A virtual display driver lets you connect without a monitor.

On **Linux**, you can still resume a private KDE Plasma or IceWM session without taking over the physical display. Menus and diagnostics now match the machine you open.

## From an SSH address bar to Machines

| Earlier builds | This release |
| --- | --- |
| SSH field and recent addresses | Import SSH aliases, pin favorites, preview desktops, and see which Linux sessions are ready to resume. |
| Connection bar above the stream | The desktop opens in its own window with a live connection indicator. Press **⌘0** to see Machines without disconnecting. |
| App-wide streaming settings | Save resolution, bitrate, and transport per machine, or let DankRelay choose them for you on Linux. |
| Manual Linux installation | **File → Set Up Linux Host…** checks requirements, installs the host, and saves the connection. You can also install from Terminal with `./deploy.sh user@linux-host`. |
| Manual rebuilds for updates | DankRelay checks for releases automatically. Update the Mac app and Linux host together or separately. Install Windows host updates on the PC. |

**Tune Automatically** measures bandwidth, latency, and jitter. It checks whether both machines support AV1 and whether the network allows QUIC, then picks a codec, transport, resolution, and bitrate limit. After switching networks, choose **Desktop → Run Connection Test…** for a fresh recommendation.

## Streaming and recovery

- The Mac renders decoded video directly in Metal and combines pending redraws so old frames don’t pile up while you scroll or drag a window.
- Linux now compresses lossless tiles in C and reuses compression buffers. The Mac batches mouse and scroll events and reuses audio buffers.
- If a connection drops, **Try Now** skips the reconnect countdown. **Help → Diagnostics…** can tell you when SSH works but the Windows service is stopped. You can copy a support report without hostnames, commands, or raw logs.

## Install or upgrade

- **Mac** — On Apple silicon with macOS 14 or later, extract `DankRelay-macOS-arm64.zip` and move **DankRelay.app** to your Applications folder. This build uses an ad hoc signature and has not been notarized by Apple.
- **Windows** — Extract `DankRelay-Windows-x64.zip` on the PC and follow the [included Windows guide](https://github.com/Dankpaws/DankRelay/blob/main/windows/README.md). The installer defaults to SSH. An optional QUIC rule allows one trusted Mac’s IPv4 address on Private networks.
- **Linux** — Check the [Linux host requirements](https://github.com/Dankpaws/DankRelay/blob/main/docs/linux.md#requirements), then choose **File → Set Up Linux Host…** on your Mac. The app includes the host source.

For an existing host, verify SSH key access and choose **File → Add Machine…**.

**Upgrading from a preview?** Install **DankRelay.app** manually once. DankRelay imports recent SSH targets as Linux machines. For a saved Windows PC, right-click its card, choose **Edit…**, and set **Operating system** to **Windows**.

### Build from source

With Xcode Command Line Tools installed, run these commands from the extracted `DankRelay-source.tar.gz` folder.

```sh
sh mac/build.sh
open mac/DankRelay.app
```
