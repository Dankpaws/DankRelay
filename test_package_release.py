"""Local release layout checks. These tests do not install software."""
from pathlib import Path
import plistlib
import tempfile
import unittest
from zipfile import ZipFile, ZipInfo

import package_release as packages
import updater


class ReleaseTests(unittest.TestCase):
    def test_asset_names_and_linux_update(self):
        assets = [packages.MAC, packages.WINDOWS, packages.SOURCE, "SHA256SUMS"]
        data = dict(tag_name="v" + packages.version(), tarball_url="https://example.invalid/archive",
                    assets=[dict(name=n, browser_download_url="https://example.invalid/" + n) for n in assets])
        info = updater.release(data)
        self.assertEqual(info["asset_name"], packages.SOURCE)
        self.assertEqual(info["sha256_url"], "https://example.invalid/SHA256SUMS")
        notes = (packages.ROOT / "docs/first-release.md").read_text()
        for name in assets[:3]:
            self.assertIn(name, notes)
        self.assertIn(packages.MAC.lower(), (packages.ROOT / "mac/Updater.swift").read_text().lower())

    def test_mac_payload(self):
        with tempfile.TemporaryDirectory() as directory:
            archive = Path(directory) / packages.MAC
            for stale in (False, True):
                with ZipFile(archive, "w") as z:
                    root = "DankRelay.app/Contents/"
                    z.writestr(root + "Info.plist", plistlib.dumps(dict(
                        CFBundleName="DankRelay", CFBundleDisplayName="DankRelay",
                        CFBundleIdentifier="local.dankrelay.plasma", CFBundleExecutable="DankRelay",
                        CFBundleShortVersionString=packages.version())))
                    exe = ZipInfo(root + "MacOS/DankRelay")
                    exe.external_attr = 0o100755 << 16
                    z.writestr(exe, b"test executable placeholder")
                    res = root + "Resources/"
                    z.write(packages.ROOT / "updater.py", res + "updater.py")
                    for name in (packages.ROOT / "deploy-files.txt").read_text().splitlines():
                        payload = (packages.ROOT / name).read_bytes()
                        if stale and name == "VERSION":
                            payload = b"1.0.0\n"
                        z.writestr(res + "Host/" + name, payload)
                if stale:
                    with self.assertRaisesRegex(ValueError, "VERSION"):
                        packages.check_mac(archive)
                else:
                    packages.check_mac(archive)

    def test_windows_package_inputs(self):
        installer = (packages.ROOT / "windows/install-windows.ps1").read_text()
        for filename in (*packages.EXES, *packages.WIN_FILES):
            if filename.endswith((".exe", ".py")):
                self.assertIn("'" + Path(filename).name + "'", installer)
        guide = packages.windows_file("windows/README.md").decode()
        self.assertIn("blob/v" + packages.version() + "/docs/macos.md", guide)
        self.assertNotIn("](../", guide)
        self.assertIn("-QuicClientAddress", guide)
        self.assertIn("windows/README.md", packages.WIN_FILES)


if __name__ == "__main__":
    unittest.main()
