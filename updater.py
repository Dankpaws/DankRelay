"""DankRelay host updates. Run python3 updater.py --help for commands."""
import argparse
import ctypes
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.request

CHECK_INTERVAL_SECONDS = 12 * 3600
ROOT = Path.home() / ".local/share/dankrelay"
DEFAULT_REPO = "Dankpaws/DankRelay"
PRESERVE = ("quic_lib", "plasma-profile")


def parse_version(value):
    # Calendar releases keep both leading zeroes. Older builds still use SemVer.
    calendar = re.fullmatch(r"v?([1-9][0-9]{3})\.([0-9]{2})\.([0-9]{2})", value)
    if calendar:
        year, month, day = map(int, calendar.groups())
        datetime.date(year, month, day)
        return (year, month, day, True, ())
    match = re.fullmatch(
        r"v?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
        r"(?:-([\w-]+(?:\.[\w-]+)*))?(?:\+[\w-]+(?:\.[\w-]+)*)?",
        value, re.ASCII)
    if not match or "_" in value:
        raise ValueError(f"Invalid version: {value}")
    major, minor, patch, pre = match.groups()
    parts = pre.split(".") if pre else []
    if any(p.isdigit() and len(p) > 1 and p.startswith("0") for p in parts):
        raise ValueError(f"Invalid prerelease: {pre}")
    return (int(major), int(minor), int(patch), not pre,
            tuple((0, int(p)) if p.isdigit() else (1, p) for p in parts))


def is_newer(candidate, current):
    return parse_version(candidate) > parse_version(current)


def version(directory):
    if not directory.exists():
        directory = Path(__file__).resolve().parent
    path = directory / "VERSION"
    # Original v1.0.0 installations predate VERSION.
    value = path.read_text().strip() if path.exists() else "1.0.0"
    parse_version(value)
    return value.lstrip("v")


def fetch(url):
    if not url.startswith(("https://", "http://")):
        raise ValueError("Expected HTTP(S) update URL")
    return urllib.request.urlopen(urllib.request.Request(
        url, headers={"User-Agent": "DankRelay-updater"}), timeout=60)


def release(data):
    tag = data["tag_name"]
    parse_version(tag)
    assets = {a["name"]: a for a in data.get("assets", [])}
    archives = [n for n in assets if n.lower().endswith((".tar.gz", ".tgz"))
                and not re.search(r"mac|darwin|osx|\.app|plasma", n, re.I)]
    name = next((n for n in archives if re.search("source|src", n, re.I)), None)
    if not name:
        name = next((n for n in archives if re.search("linux|host|dankrelay", n, re.I)), "")
    asset = assets.get(name, {})
    filename = name or tag + ".tar.gz"
    checksum = next((a["browser_download_url"] for n, a in assets.items()
                     if n.lower() in (filename.lower() + ".sha256", filename.lower() + ".sha256.txt")), None)
    manifest = next((a["browser_download_url"] for n, a in assets.items()
                     if n.lower() in ("sha256sums", "sha256sums.txt", "checksums.txt", "sha256.txt")), None)
    return dict(latest_version=tag.lstrip("v"), release_url=data.get("html_url", ""),
                release_notes=data.get("body") or "", asset_name=filename,
                asset_url=asset.get("browser_download_url") or data["tarball_url"],
                sha256_url=checksum or manifest, digest=asset.get("digest"),
                manifest=bool(manifest and not checksum), generated=not name)


def check(directory, force=False):
    repo = os.getenv("DR_UPDATE_REPO", DEFAULT_REPO)
    api = os.getenv("DR_UPDATE_API_URL") or f"https://api.github.com/repos/{repo}/releases/latest"
    path = ROOT / "update-state.json"
    now = int(time.time())
    try:
        state = json.loads(path.read_text())
        cached = (state["api"] == api and 0 <= now - state["last_checked_at"] < CHECK_INTERVAL_SECONDS
                  and "latest_version" in state and "asset_url" in state)
    except (OSError, ValueError, KeyError, TypeError):
        cached = False
    if force or not cached:
        with fetch(api) as response:
            state = release(json.load(response))
        state.update(api=api, last_checked_at=now)
        ROOT.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile("w", dir=ROOT, delete=False) as tmp:
            json.dump(state, tmp)
        os.replace(tmp.name, path)
    current = version(directory)
    return dict(state, current_version=current,
                update_available=is_newer(state["latest_version"], current),
                next_check_at=state["last_checked_at"] + CHECK_INTERVAL_SECONDS)


def verify_sha256(path, expected):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    if digest.hexdigest() != expected.lower():
        raise ValueError("SHA-256 mismatch")


def download(info, path):
    with fetch(info["asset_url"]) as response, path.open("wb") as output:
        shutil.copyfileobj(response, output)
    if info["digest"]:
        verify_sha256(path, info["digest"].removeprefix("sha256:"))
    if info["sha256_url"]:
        with fetch(info["sha256_url"]) as response:
            lines = response.read().decode().splitlines()
        for line in lines:
            fields = line.split()
            if fields and (not info["manifest"] or
                           (len(fields) == 2 and Path(fields[1].lstrip("*")).name == info["asset_name"])):
                verify_sha256(path, fields[0])
                break
        else:
            if not info.get("generated") or not info["manifest"]:
                raise ValueError("Missing release checksum")


def exchange(a, b):
    # Linux RENAME_EXCHANGE keeps the install visible even during replacement.
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.renameat2(-100, os.fsencode(a), -100, os.fsencode(b), 2):
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err))


def preserve(current, staged):
    for name in PRESERVE:
        dest = staged / name
        if dest.is_symlink() or dest.is_file():
            dest.unlink()
        elif dest.exists():
            shutil.rmtree(dest)
        source = current / name
        if source.is_symlink():
            dest.symlink_to(os.readlink(source))
        elif source.exists():
            shutil.copytree(source, dest, symlinks=True)


def restart_if_idle(de):
    # Even a disconnected transient desktop can contain unsaved documents.
    # Only restart a loaded, stopped unit. Collected units start on reconnect.
    command = ["systemctl", "--user"]
    unit = "dankrelay-" + de
    try:
        state = subprocess.check_output(command + ["show", "-p", "LoadState,ActiveState", unit],
                                        text=True, timeout=10)
        if {"LoadState=loaded", "ActiveState=inactive"} <= set(state.splitlines()):
            return subprocess.run(command + ["restart", unit], timeout=30).returncode == 0
    except (OSError, subprocess.SubprocessError):
        pass
    return False


def apply(args, directory, backups):
    current = version(directory)
    with tempfile.TemporaryDirectory(dir=ROOT) as tmp:
        work = Path(tmp)
        archive = args.tarball
        if not archive:
            info = check(directory, force=True)
            if args.target_version and args.target_version != info["latest_version"]:
                raise ValueError("Release changed. Check for updates again.")
            if not info["update_available"] and (directory / "VERSION").exists():
                return dict(version=current, updated=False)
            print("Downloading release…", file=sys.stderr, flush=True)
            archive = work / "release.tar.gz"
            download(info, archive)
        elif args.expected_sha256:
            # Verify and extract the same private copy of a local archive.
            archive = work / "release.tar.gz"
            shutil.copyfile(args.tarball, archive)
        if args.expected_sha256:
            verify_sha256(archive, args.expected_sha256)
        source = work / "source"
        with tarfile.open(archive) as tar:
            for member in tar:
                if not (member.isfile() or member.isdir()):
                    raise ValueError("Unsupported archive entry")
                tar.extract(member, source, filter="data")
        if not (source / "Makefile").is_file():
            source, = source.iterdir()
        target = version(source)
        if not (source / "VERSION").is_file() or (not args.tarball and target != info["latest_version"]):
            raise ValueError("Unexpected release VERSION")
        print(f"Building terminal {target}…", file=sys.stderr, flush=True)
        prefix = os.getenv("PREFIX", "/usr")
        subprocess.run(["make", f"PREFIX={prefix}", "terminal"], cwd=source,
                       stdout=sys.stderr, check=True)
        staged = work / "install"
        command = ["bash", "install-desktop.sh"] + (["--plasma"] if args.de == "plasma" else [])
        subprocess.run(command, cwd=source, env=dict(os.environ, DEST=str(staged)),
                       stdout=sys.stderr, check=True)
        for name in ("VERSION", "terminal", "desktop.py", "updater.py"):
            if not (staged / name).is_file():
                raise ValueError(f"Incomplete install: missing {name}")
        if version(staged) != target or not os.access(staged / "terminal", os.X_OK):
            raise ValueError("Invalid staged install")
        for name in ("menu", "keys", "toolbar"):
            path = staged / "ice" / name
            if path.is_file():
                path.write_text(path.read_text().replace(str(staged), str(directory)))
        preserve(directory, staged)
        backup = backups / f"{args.de}-{current}-{time.time_ns()}"
        print("Installing host update…", file=sys.stderr, flush=True)
        staged.rename(backup)
        try:
            exchange(directory, backup)
        except Exception:
            backup.rename(staged)
            raise
    return dict(version=target, updated=True, backup=str(backup),
                restarted=args.restart_if_idle and restart_if_idle(args.de))


def run(args):
    directory = ROOT / (args.de + "1")
    if args.command == "version":
        return dict(version=version(directory))
    if args.command == "check":
        return check(directory, args.force)
    if not directory.is_dir() or directory.is_symlink():
        raise ValueError(f"Expected existing installation at {directory}")
    backups = ROOT / "backups"
    backups.mkdir(exist_ok=True)
    with (ROOT / ".update.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if args.command == "apply":
            return apply(args, directory, backups)
        candidates = [p for p in backups.glob(args.de + "-*-*")
                      if p.is_dir() and p.name.split("-")[-1].isdigit()]
        if not candidates:
            raise ValueError("No backup available")
        backup = max(candidates, key=lambda p: int(p.name.split("-")[-1]))
        previous = version(backup)
        preserve(directory, backup)
        exchange(directory, backup)
        shutil.rmtree(backup)
        return dict(version=previous, rolled_back=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("check", "apply", "rollback", "version"):
        sub = commands.add_parser(name)
        sub.add_argument("--json", action="store_true")
        sub.add_argument("--de", choices=["plasma", "desktop"],
                         default="desktop" if Path(__file__).parent.name == "desktop1" else "plasma")
        if name == "check":
            sub.add_argument("--force", action="store_true")
        if name == "apply":
            sub.add_argument("--tarball", type=Path)
            sub.add_argument("--expected-sha256")
            sub.add_argument("--target-version")
            sub.add_argument("--restart-if-idle", action="store_true")
    args = parser.parse_args()
    try:
        result = run(args)
    except Exception as error:
        if args.json:
            print(json.dumps(dict(error=str(error))))
        else:
            print(error, file=sys.stderr)
        return 1
    if args.json:
        print(json.dumps(result))
    elif args.command == "version":
        print(result["version"])
    else:
        for key, value in result.items():
            print(f"{key}: {value}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
