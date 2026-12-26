import hashlib
import io
import json
import os
import plistlib
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import updater

REPO = Path(__file__).resolve().parent


class UpdaterTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.root = self.home / ".local/share/dankrelay"
        self.install = self.root / "plasma1"
        self.install.mkdir(parents=True)
        (self.install / "VERSION").write_text("1.0.0\n")
        self.prefix = self.home / "prefix"
        self.env = dict(os.environ, HOME=tmp.name, PREFIX=str(self.prefix), ICE_PREFIX=str(self.prefix))
        root = patch.object(updater, "ROOT", self.root)
        root.start()
        self.addCleanup(root.stop)

    def cli(self, *args, success=True):
        p = subprocess.run([sys.executable, str(REPO / "updater.py"), *args, "--json"],
                           capture_output=True, text=True, env=self.env)
        self.assertEqual(p.returncode, 0 if success else 1, p.stderr + p.stdout)
        return json.loads(p.stdout)

    def test_versions(self):
        self.assertEqual(updater.parse_version("v1.0.0"), updater.parse_version("1.0.0+build.1"))
        ordered = ["v1.0.0", "1.0.1", "1.1.0-beta.2", "1.1.0-beta.10",
                   "1.1.0-rc1", "1.1.0", "1.10.0", "2.0.0"]
        for current, candidate in zip(ordered, ordered[1:]):
            self.assertTrue(updater.is_newer(candidate, current))
            self.assertFalse(updater.is_newer(current, candidate))
        for bad in ("", "v", "1.0", "1.0.01", "main", "1.0.0-", "1.0.0-01", "1.0.0/.."):
            with self.assertRaises(ValueError):
                updater.parse_version(bad)

    def test_calendar_releases(self):
        self.assertTrue(updater.is_newer("v2026.12.25", "1.0.0"))
        self.assertTrue(updater.is_newer("v2027.01.05", "2026.12.25"))
        self.assertTrue(updater.is_newer("v2027.10.02", "2027.09.30"))
        self.assertFalse(updater.is_newer("v2028.02.29", "2028.02.29"))
        for bad in ("2027.02.29", "2027.00.04", "2027.13.12"):
            with self.assertRaises(ValueError):
                updater.parse_version(bad)

    @patch.dict(os.environ, DR_UPDATE_API_URL="https://mirror/latest")
    @patch("updater.urllib.request.urlopen")
    def test_check(self, get):
        fixture = dict(tag_name="v1.1.0", body="New features", html_url="https://release",
                       tarball_url="https://source", assets=[
                           dict(name=name, browser_download_url="https://mirror/" + name)
                           for name in ["mac.tar.gz", "source.tar.gz", "source.tar.gz.sha256"]])
        get.side_effect = lambda *a, **kw: io.BytesIO(json.dumps(fixture).encode())
        with patch("updater.time.time", return_value=100):
            result = updater.check(self.install)
        self.assertEqual(get.call_args.args[0].full_url, "https://mirror/latest")
        self.assertTrue(result["update_available"])
        self.assertEqual(result["next_check_at"], 43300)
        self.assertEqual(result["latest_version"], "1.1.0")
        self.assertEqual(result["release_notes"], fixture["body"])
        self.assertEqual(result["asset_url"], "https://mirror/source.tar.gz")
        self.assertEqual(result["sha256_url"], result["asset_url"] + ".sha256")
        self.assertEqual(json.loads((self.root / "update-state.json").read_text())["last_checked_at"], 100)
        (self.install / "VERSION").write_text("1.1.0")
        with patch("updater.time.time", return_value=43299):
            self.assertFalse(updater.check(self.install)["update_available"])
            self.assertEqual(get.call_count, 1)
        with patch("updater.time.time", return_value=43300):
            updater.check(self.install)
            self.assertEqual(get.call_count, 2)
            with patch.object(sys, "argv", ["updater.py", "check", "--force", "--json"]), patch("sys.stdout", io.StringIO()):
                self.assertEqual(updater.main(), 0)
            self.assertEqual(get.call_count, 3)
        fixture["assets"] = []
        self.assertEqual(updater.release(fixture)["asset_url"], "https://source")

    def archive(self, fail=False):
        source = self.home / "src"
        source.mkdir()
        for name in ("install-desktop.sh", "updater.py"):
            shutil.copy(REPO / name, source)
        for name in ("desktop.py probe_link.py host_diag.py quic_host.py gamepad_host.py audio_host.py history.py latency.py "
                     "plasma-probe.py panel_check.py input_test.py LICENSE plasma-session").split():
            (source / name).touch()
        (source / "VERSION").write_text("1.1.0")
        (source / "Makefile").write_text("terminal:\n\t" + ("false" if fail else "touch terminal && chmod +x terminal") + "\n")
        for sub in ("lib64", "bin", "share/icewm/themes", "share/icewm/icons"):
            (self.prefix / sub).mkdir(parents=True)
        for lib in ("libwlroots-0.20.so", "libseat.so.1", "libliftoff.so.0", "libxcb-errors.so.0", "libImlib2.so.1"):
            (self.prefix / "lib64" / lib).touch()
        for tool in ("alacritty", "icewm", "icewm-menu-fdo"):
            (self.prefix / "bin" / tool).touch()
        archive = self.home / "update.tar.gz"
        with tarfile.open(archive, "w:gz") as tar:
            tar.add(source, arcname="DankRelay-release")
        return archive

    def test_apply_and_rollback(self):
        archive = self.archive()
        expected = hashlib.sha256(archive.read_bytes()).hexdigest()
        for de in ("plasma", "desktop"):
            directory = self.root / (de + "1")
            directory.mkdir(exist_ok=True)
            (directory / "VERSION").write_text("1.0.0")
            (directory / "old").touch()
            for name in ("quic_lib", "plasma-profile"):
                (directory / name).mkdir()
                (directory / name / "data").write_text("keep")
            args = ["apply", "--tarball", archive, "--de", de, "--expected-sha256"]
            self.assertIn("SHA-256", self.cli(*args, "0"*64, success=False)["error"])
            self.assertTrue((directory / "old").exists())
            result = self.cli(*args, expected)
            self.assertTrue((Path(result["backup"]) / "old").exists())
            self.assertFalse((directory / "old").exists())
            self.assertTrue((directory / "updater.py").exists())
            self.assertEqual(self.cli("version", "--de", de)["version"], "1.1.0")
            if de == "desktop":
                self.assertIn(str(directory / "alacritty"), (directory / "ice/menu").read_text())
            for name in ("quic_lib", "plasma-profile"):
                self.assertEqual((directory / name / "data").read_text(), "keep")
                (directory / name / "data").write_text("new")
            self.assertEqual(self.cli("rollback", "--de", de)["version"], "1.0.0")
            self.assertTrue((directory / "old").exists())
            for name in ("quic_lib", "plasma-profile"):
                self.assertEqual((directory / name / "data").read_text(), "new")
            self.assertIn("No backup", self.cli("rollback", "--de", de, success=False)["error"])

    @patch("updater.fetch")
    def test_online_apply(self, fetch):
        archive = self.archive().read_bytes()
        fixture = dict(tag_name="v1.1.0", tarball_url="https://mirror/source", assets=[])
        api = "https://api.github.com/repos/sample/mirror/releases/latest"
        responses = {api: json.dumps(fixture).encode(), fixture["tarball_url"]: archive}
        fetch.side_effect = lambda url: io.BytesIO(responses[url])
        args = ["updater.py", "apply", "--target-version", "1.1.0", "--json"]
        with patch.dict(os.environ, self.env), patch.object(sys, "argv", args), patch("sys.stdout", io.StringIO()) as out:
            os.environ.update(DR_UPDATE_REPO="sample/mirror", DR_UPDATE_API_URL="")
            self.assertEqual(updater.main(), 0)
            self.assertTrue(json.loads(out.getvalue())["updated"])
            self.assertEqual(updater.version(self.install), "1.1.0")
            args[3] = "1.2.0"
            out.seek(0)
            out.truncate()
            self.assertEqual(updater.main(), 1)
            self.assertIn("Release changed", json.loads(out.getvalue())["error"])

    def test_bundle_version(self):
        mac = self.home / "mac"
        mac.mkdir()
        shutil.copy(REPO / "mac/build.sh", mac)
        shutil.copytree(REPO / "mac/icon", mac / "icon")
        for name in ("LICENSE", "updater.py"):
            shutil.copy(REPO / name, self.home)
        for tool in ("xcrun", "codesign"):
            stub = self.home / tool
            stub.write_text("#!/bin/sh\nexit 0\n")
            stub.chmod(0o755)
        env = dict(self.env, PATH=str(self.home) + os.pathsep + self.env["PATH"])
        for version in ("1.0.0", "2.1.3", "2027.01.05"):
            if version != "1.0.0":
                (self.home / "VERSION").write_text(version + "\n")
            for flags in ([], ["--plasma"]):
                subprocess.run(["sh", mac / "build.sh", *flags],
                               check=True, env=env)
                self.assertEqual(list(mac.glob("*.app")), [mac / "DankRelay.app"])
                contents = mac / "DankRelay.app/Contents"
                plist = plistlib.loads((contents / "Info.plist").read_bytes())
                self.assertEqual(plist["CFBundleShortVersionString"], version)
                self.assertEqual(plist["CFBundleIdentifier"], "local.dankrelay.plasma")
                for key in ("CFBundleName", "CFBundleDisplayName", "CFBundleExecutable"):
                    self.assertEqual(plist[key], "DankRelay")
                self.assertTrue((contents / "Resources/updater.py").exists())

    @patch("updater.exchange", side_effect=OSError("Swap failed"))
    def test_swap_failure(self, exchange):
        args = ["updater.py", "apply", "--tarball", str(self.archive()), "--json"]
        with patch.dict(os.environ, self.env), patch.object(sys, "argv", args), patch("sys.stdout", io.StringIO()) as out:
            self.assertEqual(updater.main(), 1)
            self.assertEqual(json.loads(out.getvalue())["error"], "Swap failed")
        exchange.assert_called_once()
        self.assertEqual(self.cli("version")["version"], "1.0.0")
        self.assertFalse(list((self.root / "backups").iterdir()))

    def test_failed_build(self):
        self.cli("apply", "--tarball", self.archive(fail=True), success=False)
        self.assertEqual(self.cli("version")["version"], "1.0.0")
        self.assertFalse(list((self.root / "backups").iterdir()))

    def test_bad_archive(self):
        path = self.home / "bad.tar"
        with tarfile.open(path, "w") as tar:
            tar.addfile(tarfile.TarInfo("../../escaped"))
        self.cli("apply", "--tarball", path, success=False)
        self.assertFalse((self.root / "escaped").exists())

    @patch("updater.fetch")
    def test_manifest(self, fetch):
        info = dict(asset_url="https://mirror/source", sha256_url="https://mirror/sums",
                    asset_name="source.tar.gz", manifest=True, digest=None)
        digest = hashlib.sha256(b"good").hexdigest()
        sums = f"unrelated  mac.zip\n{digest}  source.tar.gz\n".encode()
        fetch.side_effect = [io.BytesIO(data) for data in (b"good", sums, b"bad", sums)]
        updater.download(info, self.home / "out")
        with self.assertRaises(ValueError):
            updater.download(info, self.home / "out")

    @patch("updater.subprocess.run")
    @patch("updater.subprocess.check_output")
    def test_restart(self, status, run):
        status.return_value = "LoadState=loaded\nActiveState=active\n"
        self.assertFalse(updater.restart_if_idle("plasma"))
        run.assert_not_called()
        status.return_value = "LoadState=not-found\nActiveState=inactive\n"
        self.assertFalse(updater.restart_if_idle("desktop"))
        run.assert_not_called()
        status.return_value = "LoadState=loaded\nActiveState=inactive\n"
        run.return_value.returncode = 0
        self.assertTrue(updater.restart_if_idle("desktop"))
        self.assertEqual(run.call_args.args[0][-2:], ["restart", "dankrelay-desktop"])

    def test_shell_syntax(self):
        for script in ("mac/build.sh", "install-desktop.sh"):
            subprocess.run(["bash", "-n", REPO / script], check=True)


if __name__ == "__main__":
    unittest.main()
