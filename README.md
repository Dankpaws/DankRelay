<p align="center"><img src="docs/assets/dankrelay.png" width="96" alt=""></p>
<h1 align="center">DankRelay</h1>
<p align="center"><strong>Use your Windows PC or a private Linux desktop from your Mac.</strong></p>
<p align="center">
  <a href="https://github.com/Dankpaws/DankRelay/releases">Releases</a> ·
  <a href="docs/macos.md">Mac app</a> ·
  <a href="windows/README.md">Windows host</a> ·
  <a href="docs/linux.md">Linux host</a>
</p>

DankRelay is a native remote desktop app for Apple silicon Macs. It connects with your existing SSH key. Small changes like a line of code travel as lossless tiles to keep text sharp. Hardware video takes over for scrolling, games, and other motion.

## What to install

Start with the [release files](https://github.com/Dankpaws/DankRelay/releases). Install the viewer once on your Mac, then set up each machine you want to control.

| Machine | What you need | Installation |
| --- | --- | --- |
| [Mac](docs/macos.md) | Apple silicon, macOS 14 or later | Use the Mac ZIP if available, or build **DankRelay.app** from source. |
| [Windows](windows/README.md) | Windows 11 x64, Intel Quick Sync HEVC, OpenSSH Server | Use the Windows ZIP or build from source. Run the host installer on the PC. |
| [Linux](docs/linux.md) | NVIDIA NVENC, wlroots 0.20, systemd, Plasma or IceWM | Choose **File → Set Up Linux Host…** on your Mac. The app includes the host source. |

### Mac app

**DankRelay.app** connects to both Windows and Linux. Start with the [Mac install guide](docs/macos.md) or build from the extracted source folder with Xcode Command Line Tools.

```sh
sh mac/build.sh
open mac/DankRelay.app
```

### Windows host

Open the desktop already running on the PC. Anyone at the PC can see changes you make to that desktop. Disconnecting leaves apps open. For headless use, the host can capture a virtual display.

Follow the [Windows installation guide](windows/README.md) on the PC. Then choose **File → Add Machine…** on your Mac, enter the SSH address, and select **Windows**. For sign-in help, open **Help → Keyboard Shortcuts**.

### Linux host

Start or resume a separate KDE Plasma or IceWM session. The local display stays available. Closing the window keeps your work running. **File → End Linux Session…** closes the remote apps.

Check the [Linux requirements and installation steps](docs/linux.md) before running the setup assistant. For an existing installation, choose **File → Add Machine…** and select **Linux** and the installed desktop.

## Connect and come back

In **Machines**, pin favorites, import aliases from `~/.ssh/config`, or click a machine to connect. Press **⌘0** to return to Machines without disconnecting. One desktop can be open at a time.

- **Windows** starts with HEVC over SSH at 1080p and 15 Mb/s. Change resolution, bitrate, or transport for that PC.
- **Linux** can test your connection and choose a codec, resolution, bitrate, and transport automatically. You can override each setting.
- **Upgrading from an older build?** Recent addresses carry over as Linux machines. For an existing PC, right-click its card and choose **Edit… → Operating system → Windows**.

If the connection fails, open **Help → Diagnostics…**. It checks the Mac and the active host and can copy a report without hostnames, commands, or raw logs.

[Using DankRelay and installing updates](docs/macos.md#using-dankrelay) · [Streaming and tests](docs/streaming.md) · [Engineering log](docs/ENGINEERING-LOG.md) · [MIT license](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
