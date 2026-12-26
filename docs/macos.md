# Install DankRelay on your Mac

Use an **Apple silicon Mac running macOS 14 or later**. **DankRelay.app** connects to Windows 11, KDE Plasma, and IceWM.

## Get the app

Check the [GitHub release](https://github.com/Dankpaws/DankRelay/releases) for the version you want. Choose one of the following routes.

### Mac ZIP

If the release includes `DankRelay-macOS-arm64.zip`, expand it in Finder. Drag **DankRelay.app** to the Applications folder in your home directory, then open it. Use a folder you can write to so the in-app updater can replace the app.

The project’s local build uses an ad hoc signature. Unless the release explicitly says otherwise, expect an unnotarized app. If macOS cannot verify a download, see [Apple’s guidance on opening apps](https://support.apple.com/en-us/102445) or build it locally.

### Build from source

Download **Source code (tar.gz)** for the release and extract it. Install [Xcode Command Line Tools](https://developer.apple.com/documentation/xcode/installing-the-command-line-tools/) if needed. In Terminal, run these commands from the folder that contains `VERSION` and `mac/`.

```sh
sh mac/build.sh
open mac/DankRelay.app
```

To keep the app after deleting the source, quit DankRelay and move `mac/DankRelay.app` to `~/Applications`. The app includes the Linux setup files.

### Upgrading from a preview build

Quit the old viewer and install **DankRelay.app** manually once. Older updaters can look for a desktop-specific filename. Your saved machines share the same data folder. Open the new app and check your machines before removing an older copy.

## Check SSH access

Enable SSH on the machine you want to control and authorize your Mac’s public key for the remote account. For Windows, follow the [Windows account instructions](../windows/README.md#prepare-the-pc) first. Replace `user@host` with the remote username and address or an alias from `~/.ssh/config`.

1. Run `ssh user@host` in Terminal. Verify the host key fingerprint with the host administrator before accepting it. Run `exit` to return to your Mac.
2. Check that the same account works without an interactive prompt.

```sh
ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes user@host whoami
```

You should see the remote account name. If this fails, check your SSH key, agent, and saved host key before opening DankRelay. The app cannot answer SSH password or trust prompts.

## Connect

- **New Windows host** — [Install the host on the PC](../windows/README.md), then choose **File → Add Machine…**. Enter the SSH address, select **Windows**, and click **Add**.
- **New Linux host** — [Check the Linux prerequisites](linux.md), then choose **File → Set Up Linux Host…**. The assistant builds the host on Linux and saves the machine.
- **Existing host** — Choose **File → Add Machine…** or **+ → Import from SSH Config**. Select the operating system. For Linux, select the desktop you installed.

Click the machine card. To correct an older entry, disconnect, right-click the card, and choose **Edit…**. Older entries default to Linux.

## Using DankRelay

| Task | Where to go |
| --- | --- |
| See saved machines without disconnecting | **Window → Machines** (`⌘0`) |
| Find shortcuts for the current host, including Windows sign-in | **Help → Keyboard Shortcuts** |
| Adjust quality for the current machine | **Desktop** menu while connected |
| See frame rate, latency, and bitrate | **View → Show Performance Overlay** |
| Check the connection or copy a support report | **Help → Diagnostics…** |
| Leave work running | Close the desktop window. On Windows you can also use **File → Disconnect**. |
| Shut down a Linux desktop and its apps | Save your work first, then choose **File → End Linux Session…**. |

You can open one desktop at a time. Disconnect before opening a different machine. Saved machines live in `~/Library/Application Support/DankRelay/hosts.json`. Full desktop previews stay in memory. The app caches a small blurred copy on disk for the card colors.

## Updates

DankRelay checks GitHub for releases every 12 hours while running. Use **DankRelay → Check for Updates…** to check now. Toggle **Check Automatically** in the same menu to change that preference. You choose when to install.

With a Linux desktop connected, you can update the Mac app, the host, or both when updates are available. Save your work and start a new Linux session to use a newly installed host. For Windows, [update the service on the PC](../windows/README.md#updates).

[Back to DankRelay](../README.md) · [Streaming settings and troubleshooting](streaming.md)
