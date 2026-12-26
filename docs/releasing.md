# Prepare a DankRelay release

Start from one revision containing the Mac viewer, Linux host, and `windows/`. Set `VERSION` to the intended release date in `YYYY.MM.DD` format before building. The GitHub tag is `v` followed by that exact value. The viewer expects three numeric components.

The commands below produce local files in `dist/`. They never push, create tags, publish releases, install services, or apply firewall rules. Use Python 3.11 or later for the full test suite.

| Asset | Contents |
| --- | --- |
| `DankRelay-macOS-arm64.zip` | One `DankRelay.app` for all supported hosts, including Linux setup and update files |
| `DankRelay-Windows-x64.zip` | Three native executables, the Windows installer, Python bridge modules, version, license, and notices |
| `DankRelay-source.tar.gz` | The tagged source with Linux build files. The Linux updater selects this archive. |
| `SHA256SUMS` | Checksums for those three files |

## Build

**Source** — From a clean checkout of the release revision, run the following. By default the packager archives `HEAD`. Use `--ref` to select another revision. Uncommitted files are excluded.

```sh
python3 package_release.py source
```

**Mac** — On Apple silicon with Xcode Command Line Tools, run the native tests and build the app.

```sh
python3 -m unittest test_hub_config
sh mac/build.sh
mac/DankRelay.app/Contents/MacOS/DankRelay --hud-test
python3 package_release.py mac
```

The build script signs locally with an ad hoc signature. For a Developer ID distribution, sign and notarize the app before packaging it. Verify the extracted download on another Mac and disclose the signing status in the release. [Apple’s distribution guide](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution) describes notarization.

**Windows** — Follow the [host build steps](../windows/README.md#get-the-host-files) on x64 Windows. In PowerShell, run the tests and package the resulting files. The installer test uses mocked firewall functions. Run it without elevation.

```powershell
python -m unittest windows.test_windows_relay
.\windows\test-installer.ps1
python package_release.py windows
```

## Verify

Copy both native ZIPs to `dist/` next to the matching source archive. On the checkout used to prepare the source, run the following.

```sh
python3 package_release.py checksums
```

The packager checks the Mac bundle name, identifier, version, and embedded host files. It checks the Windows installer and bridge files and reads the architecture of the executables. It cannot establish which revision produced a native binary. Build from the same revision on every platform.

Before publishing, exercise these paths on test machines.

- **Mac** — Extract the ZIP. Check the app opens as DankRelay, existing machines appear, and the updater picks the arm64 viewer.
- **Windows** — On a clean PC, verify SSH-only installation and the optional single-client QUIC rule separately. Confirm sign-in and disconnect from the Mac. Verify a reinstall removes the old managed rule when QUIC is omitted.
- **Linux** — Use the Mac setup assistant to install a fresh host, disconnect and resume, then check the reported version. Test a host update while a desktop has work open.
- **GitHub** — Match the tag, `VERSION`, and app version. Confirm that documentation links resolve in the published revision and the release lists only the intended files. Keep local build logs, screenshots, and test data out of the assets.
