# Install the Linux host

DankRelay starts a separate desktop under your Linux account. Choose **KDE Plasma** for audio and text clipboard sharing, or **IceWM** for a lighter Xwayland session. Your local display stays available. Both sessions can access the same home directory, so avoid running apps that require exclusive access to a profile in both sessions.

## Requirements

- **Graphics** — An NVIDIA GPU with NVENC and the proprietary driver. The SSH account needs read/write access to the NVIDIA render node. HEVC works without AV1 support.
- **Session** — SSH key access, a working `systemd --user` manager, `XDG_RUNTIME_DIR`, D-Bus, Xwayland, and Python 3.11 or later. Use `uv` or `python3 -m pip` for the default QUIC install.
- **Build** — A C compiler, Make, pkg-config, CUDA headers, `ffnvcodec/nvEncodeAPI.h`, and development files for wlroots **0.20**, Wayland, pixman, libdrm, xkbcommon, EGL, OpenGL, GBM, and zlib. The installer also copies libseat, libliftoff, and libxcb-errors from the host.
- **Plasma** — KWin Wayland, Plasma Shell, PipeWire, WirePlumber, pipewire-pulse, `parec`, and `wl-clipboard`. PyAV with libopus and NumPy enable compressed audio. PCM is the fallback.
- **IceWM** — IceWM with its menus, icons, and themes, Alacritty, and Imlib2.

The setup assistant reports missing dependencies and suggests packages for common distributions. Package names and available wlroots versions vary. Check that your distribution supplies 0.20 before installing.

## Install from the Mac app

The Mac app includes the host source. You can skip downloading a separate Linux package.

1. [Check SSH access](macos.md#check-ssh-access) from your Mac. If a Windows desktop is open, disconnect first.
2. Choose **File → Set Up Linux Host…**. Enter the SSH address or alias, choose **Plasma** or **IceWM**, and click **Check**.
3. If something is missing, open **Show Log**. Review the suggested commands, install the missing packages **on Linux**, and click **Check** again.
4. Click **Install**. The assistant copies the source over SSH, builds it on Linux, and saves the connection. When you see **Installed and saved**, click **Connect**.
5. Open an editor, close the Mac desktop window, and click **Resume** in Machines. Your editor should still be open.

## Install from Terminal

Download and extract **Source code (tar.gz)** from [Releases](https://github.com/Dankpaws/DankRelay/releases). Run the commands below from the folder containing `deploy.sh`. Pick one route.

**From your Mac**, replace `user@linux-host` with the SSH address. The first command previews the plan without connecting. The second installs the Linux host and builds the Mac app in `~/Applications` using Xcode Command Line Tools.

```sh
./deploy.sh user@linux-host --dry-run
./deploy.sh user@linux-host
```

Add `--no-mac` to keep an existing Mac app, or `--de icewm` to install IceWM. If the machine is missing in Machines, use **File → Add Machine…** and select the desktop you installed.

**On Linux**, run as the account you will use over SSH. The first command prints the dependency report. Fix any missing requirements before running the installer.

```sh
./deploy.sh --probe-local --json
./deploy.sh --local
```

Choose **File → Add Machine…** on the Mac afterward. Use `--no-quic` to skip installing aioquic for an SSH-only setup. Use `--prefix /path/to/prefix` for libraries and headers outside `/usr`. See `./deploy.sh --help` for all options.

## Verify and troubleshoot

- **Installation** — Check `~/.local/share/dankrelay/plasma1/VERSION` for Plasma or `~/.local/share/dankrelay/desktop1/VERSION` for IceWM. The host starts on demand when you connect.
- **Session disappears after logout** — Check `systemctl --user status` and `loginctl show-user "$USER" -p Linger` in the SSH session. Ask the machine administrator about user lingering if the user manager stops on logout.
- **GPU unavailable** — Check the SSH account’s render-node permissions and the NVIDIA driver. On a multi-GPU host, set `DR_RENDER_NODE` to the intended render node in the user service environment.
- **Gamepad unavailable** — Controller passthrough is optional and requires write access to `/dev/uinput`.
- **Update installed, old desktop still running** — Closing the window preserves the session. Save your work, choose **File → End Linux Session…**, and reconnect to start the updated host.

[Mac app and updates](macos.md) · [Streaming settings](streaming.md) · [Back to DankRelay](../README.md)
