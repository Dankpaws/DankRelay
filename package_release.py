"""Prepare local release assets from one version of the source. See docs/releasing.md."""
import argparse
import datetime
import hashlib
from pathlib import Path
import plistlib
import subprocess
import tarfile
import tempfile
from zipfile import ZIP_DEFLATED, ZipFile


ROOT = Path(__file__).resolve().parent
OUT = ROOT / "dist"
MAC = "DankRelay-macOS-arm64.zip"
WINDOWS = "DankRelay-Windows-x64.zip"
SOURCE = "DankRelay-source.tar.gz"
APP = "DankRelay.app"
EXES = ("windows/dankrelay-win-host.exe", "windows/dankrelay-win-svc.exe", "windows/win_probe.exe")
WIN_FILES = ("VERSION", "LICENSE", "THIRD_PARTY_NOTICES.md", "windows/install-windows.ps1",
             "windows/desktop_win.py", "windows/quic_win.py", "windows/audio_win.py",
             "windows/README.md", "windows/PROTOCOL.md")


def require(ok, message):
    if not ok:
        raise ValueError(message)


def version():
    value = (ROOT / "VERSION").read_text().strip()
    date = datetime.datetime.strptime(value, "%Y.%m.%d")
    require(date.strftime("%Y.%m.%d") == value, "Use YYYY.MM.DD in VERSION")
    return value


def check_mac(path):
    base = APP + "/Contents/"
    with ZipFile(path) as z:
        info = plistlib.loads(z.read(base + "Info.plist"))
        require(info["CFBundleIdentifier"] == "local.dankrelay.plasma", "Unexpected Mac bundle ID")
        for key in ("CFBundleName", "CFBundleDisplayName", "CFBundleExecutable"):
            require(info[key] == "DankRelay", "Incorrect Mac app name in " + key)
        require(info["CFBundleShortVersionString"] == version(), "Rebuild the Mac app for " + version())
        exe = z.getinfo(base + "MacOS/DankRelay")
        require((exe.external_attr >> 16) & 0o111, "Mac executable lost execute permission")
        require(z.read(base + "Resources/updater.py") == (ROOT / "updater.py").read_bytes(),
                "Mac updater differs from this checkout")
        for name in (ROOT / "deploy-files.txt").read_text().splitlines():
            require(z.read(base + "Resources/Host/" + name) == (ROOT / name).read_bytes(),
                    "Mac host payload differs from this checkout: " + name)
        require(z.testzip() is None, "Damaged Mac ZIP")


def windows_file(name):
    data = (ROOT / name).read_bytes().replace(b"\r\n", b"\n")
    if name == "windows/README.md":
        # The Windows package omits the source tree and the Mac guides.
        url = f"https://github.com/Dankpaws/DankRelay/blob/v{version()}/"
        data = data.replace(b"](../", b"](" + url.encode())
    return data


def check_windows(path):
    with ZipFile(path) as z:
        expected = (*WIN_FILES, *EXES, "README.txt")
        require(sorted(z.namelist()) == sorted(expected), "Unexpected Windows ZIP contents")
        for name in WIN_FILES:
            require(z.read(name) == windows_file(name),
                    "Mismatched Windows file: " + name)
        for name in EXES:
            binary = z.read(name)
            offset = int.from_bytes(binary[60:64], "little")
            require(binary[:2] == b"MZ" and binary[offset:offset+6] == b"PE\0\0\x64\x86",
                    "Expected an x64 Windows executable: " + name)


def check_source(path):
    prefix = f"DankRelay-{version()}/"
    with tarfile.open(path, "r:gz") as archive:
        for name in {"README.md", "mac/build.sh", "windows/README.md", "docs/linux.md",
                     "docs/macos.md", "docs/first-release.md", *WIN_FILES,
                     *(ROOT / "deploy-files.txt").read_text().splitlines()}:
            require(archive.extractfile(prefix + name).read() == (ROOT / name).read_bytes(),
                    "Source archive differs from checkout: " + name)
        require(archive.getmember(prefix + "deploy.sh").mode & 0o111, "deploy.sh is not executable")


def package(kind, path, ref):
    if kind == "source":
        subprocess.run(["git", "archive", "--format=tar.gz", f"--prefix=DankRelay-{version()}/",
                        "-o", path, ref], cwd=ROOT, check=True)
        check_source(path)
    elif kind == "mac":
        app = ROOT / "mac" / APP
        subprocess.run(["codesign", "--verify", "--strict", "--deep", app], check=True)
        subprocess.run(["ditto", "-c", "-k", "--keepParent", app, path], check=True)
        check_mac(path)
    else:
        with ZipFile(path, "w", ZIP_DEFLATED) as z:
            for name in WIN_FILES:
                z.writestr(name, windows_file(name))
            for name in EXES:
                z.write(ROOT / name, name)
            z.writestr("README.txt", f"DankRelay Windows host {version()}\r\n"
                       "Open windows\\README.md for prerequisites and installation steps, or visit\r\n"
                       f"https://github.com/Dankpaws/DankRelay/blob/v{version()}/windows/README.md\r\n")
        check_windows(path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("step", choices=["source", "mac", "windows", "checksums"])
    parser.add_argument("--ref", default="HEAD", help="Git revision for the source archive")
    args = parser.parse_args()
    print("Preparing DankRelay", version())
    OUT.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=OUT) as work:
        if args.step == "checksums":
            path = Path(work) / "SHA256SUMS"
            lines = []
            for name, check in ((SOURCE, check_source), (MAC, check_mac), (WINDOWS, check_windows)):
                check(OUT / name)
                digest = hashlib.sha256((OUT / name).read_bytes()).hexdigest()
                lines.append(f"{digest}  {name}\n")
            path.write_bytes("".join(lines).encode("ascii"))
        else:
            path = Path(work) / {"source": SOURCE, "mac": MAC, "windows": WINDOWS}[args.step]
            package(args.step, path, args.ref)
        print(path.replace(OUT / path.name))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        raise SystemExit(f"Packaging failed: {error}") from error
