# Install the Windows host

DankRelay shares the **current Windows desktop** with your Mac. Local and remote users see the same session and can exchange clipboard text. Disconnecting leaves the PC and its apps running.

The tested configuration is **Windows 11 Pro x64 with Intel UHD graphics on an Intel N100**. The host uses DXGI capture and Intel Quick Sync HEVC encoding. Run the hardware checks below before installing on a different PC.

## Prepare the PC

1. Update the Intel graphics driver. Keep the PC awake with a user signed in at the console. For headless use, install a signed virtual display driver from its vendor. In **Settings → System → Display**, extend the desktop onto the virtual display and start at 1920 × 1080, 60 Hz. The host prefers a virtual output and can fall back to a physical display.
2. Enable [Windows OpenSSH Server](https://learn.microsoft.com/en-us/windows-server/administration/openssh/openssh_install_firstuse) and set `sshd` to start automatically. Set up [public key authentication](https://learn.microsoft.com/en-us/windows-server/administration/openssh/openssh_keymanagement) for the Windows account you’ll use to run the installer. Windows has separate key-file instructions for administrator accounts. [Verify SSH from the Mac](../docs/macos.md#check-ssh-access) before continuing.
3. Install [64-bit CPython 3.11 or later](https://www.python.org/downloads/windows/) with PATH enabled. Make `nssm.exe` (Non-Sucking Service Manager) available on the machine PATH. The installer also checks `C:\Program Files\Jellyfin\Server\nssm.exe`.
4. For optional QUIC transport and Opus audio, run the following in PowerShell with the Python installation used by the SSH account. The default connection uses SSH.

```powershell
python -m pip install aioquic av numpy
```

## Get the host files

Open [Releases](https://github.com/Dankpaws/DankRelay/releases). Use the same release as your Mac app.

- **Windows ZIP** — If `DankRelay-Windows-x64.zip` is attached, extract the entire archive. Keep the executables, PowerShell installer, and Python files together under `windows\`. Skip the build step.
- **Source** — Download **Source code (zip)** and extract it. Install [MSYS2](https://www.msys2.org/). In an **MSYS2 UCRT64** terminal, change to the extracted folder containing `windows/` and build all three executables.

```bash
pacman -S --needed make mingw-w64-ucrt-x86_64-gcc mingw-w64-ucrt-x86_64-zlib
make -C windows -j4 LDFLAGS=-static
```

## Check capture and encoding

From the folder containing `windows\`, run these commands in PowerShell on the PC’s desktop. Both tests need a working D3D11 device and HEVC encoder. The second captures the selected screen. Move a window during the test so it has frames to process.

```powershell
.\windows\win_probe.exe --synthetic --tile-test --frames 120
.\windows\win_probe.exe --frames 120
```

Resolve any capture or encoder errors before installing. Check that the intended display is active.

## Install the service

**Review the system changes first.** The [installer](install-windows.ps1) registers `DankRelayHost` as an automatic LocalSystem service through NSSM. It sets permissions on `C:\ProgramData\DankRelay`, installs a per-user SSH bridge, and configures the Windows software sign-in policy when needed. It can create `C:\Windows\System32\python3.cmd` if the Python installation lacks a working `python3` command.

**SSH is the default.** A standard install creates no inbound UDP rule. A reinstall removes the previous installer’s `DankRelay-QUIC` rule, including the broad rule used by preview builds. To enable QUIC, use the [optional install command](#optional-quic) instead. The native service listens on loopback TCP only.

Open **64-bit Windows PowerShell as administrator** under the same account you’ll use for SSH. Return to the folder containing `windows\`. Run the installer and verify the service.

```powershell
.\windows\install-windows.ps1
Get-Service DankRelayHost
Test-NetConnection 127.0.0.1 -Port 47990
```

Expect `Running` and `TcpTestSucceeded : True` with a console user signed in. The default service directory is `C:\ProgramData\DankRelay`. Use a dedicated folder if changing `-InstallDir` because the installer replaces its permissions.

### Optional QUIC

Use this option on a trusted **Private** Windows network with `aioquic` installed. Run the following in the same elevated PowerShell window in place of the standard installer command. Enter the individual IPv4 address of the Mac as seen by the PC.

```powershell
.\windows\install-windows.ps1 -QuicClientAddress (Read-Host "Trusted Mac IPv4 address")
```

The installer allows inbound UDP for the selected Python executable from that one address on the Private profile. The rule covers one UDP port, 47990 by default or the value of `-Port`. It accepts a single IPv4 address, so supply the new address when reinstalling if the Mac’s address changes.

On the Mac, edit the Windows card, turn off **Use recommended settings**, and choose **QUIC** under **Transport**. If the port is busy or QUIC cannot connect, DankRelay falls back to SSH. To return to SSH and remove the managed rule, restore recommended settings and rerun the installer without `-QuicClientAddress`.

## Connect from your Mac

1. Start a fresh SSH session to pick up the installer’s environment changes. From Terminal on the Mac, replace `user@pc` with the same account and address or SSH alias. The command should print the bridge’s help.

   ```sh
   ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes user@pc python3 .local/share/dankrelay/plasma1/desktop.py --help
   ```

   The folder name `plasma1` is intentional on Windows.
2. Open [DankRelay.app](../docs/macos.md). Choose **File → Add Machine…**, enter that address, and select **Windows**. Click **Test Connection**, then **Add**. For an existing card, use **Edit…** to change the operating system.
3. Click the PC in **Machines**. Start with **Use recommended settings** for HEVC over SSH at 1080p and 15 Mb/s. For sign-in help, see **Help → Keyboard Shortcuts**. **File → Disconnect** leaves the desktop running.

## Troubleshooting

- **SSH works but the PC is unavailable** — Open **Help → Diagnostics…**. Check `Get-Service DankRelayHost` and the service log at `C:\ProgramData\DankRelay\logs\stderr.log`.
- **Bridge help fails** — Check the SSH login directory, `python3 --version`, and Windows App Execution Aliases. The installer puts the bridge under the installing account’s profile.
- **No picture or wrong display** — Confirm a console user is signed in. Check Windows display settings, then repeat the capture test while moving a window.
- **No audio** — Check the PC’s default playback device and the Mac’s desktop audio control.

## Updates

Install Windows host updates on the PC. Disconnect the viewer, extract the new release, build the executables if using source, and rerun the installer with the same account and directory. Include `-QuicClientAddress` on each install if you want to keep the restricted rule. The installer preserves the existing host token and restarts the service. Recheck the service and bridge before reconnecting.

[Windows protocol](PROTOCOL.md) · [Mac app](../docs/macos.md) · [Back to DankRelay](../README.md)
