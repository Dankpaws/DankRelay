# Third-Party Notices

DankRelay's source code is licensed under the [MIT License](LICENSE).

The repository does not bundle third-party binaries, themes, or icon artwork. When you run `install-desktop.sh`, it copies the following system libraries (and, in non-Plasma mode, desktop binaries/assets) from your Linux host into the local installation directory:

- **wlroots** (`libwlroots-0.20.so`) — MIT License
- **seatd / libseat** (`libseat.so.1`) — MIT License
- **libliftoff** (`libliftoff.so.0`) — MIT License
- **libxcb-errors** (`libxcb-errors.so.0`) — MIT/X11-style License
- **Alacritty** (IceWM mode only) — Apache License 2.0 / MIT License
- **IceWM** (IceWM mode only) — GNU Library General Public License (LGPL)
- **Imlib2** (`libImlib2.so.1`, IceWM mode only) — BSD-style / Imlib2 License

Optional runtime dependencies installed separately:

- **aioquic** / **cryptography** — BSD-3-Clause / Apache-2.0
- **PyAV** / **FFmpeg** / **libopus** — BSD / LGPL / GPL depending on your distribution build
- **NumPy** — BSD-3-Clause

The Windows host ZIP contains native executables built with MinGW-w64. The capture probe links [zlib](https://zlib.net/). Windows supplies DXGI, D3D11, Media Foundation and WASAPI. Install Python, NSSM, OpenSSH Server and any virtual display driver separately on the PC.

If you redistribute prebuilt installation bundles rather than building locally from source, include the exact license texts and source-code offers required for the versions installed on your system.
