"""Portable build checks and executable Foundation fixtures for the macOS Hub."""
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest

MAC = Path(__file__).resolve().parent / "mac"


class HubConfigTest(unittest.TestCase):
    def test_build(self):
        subprocess.run(["bash", "-n", "build.sh"], cwd=MAC, check=True)
        command = next(line for line in (MAC / "build.sh").read_text().splitlines()
                       if line.startswith("xcrun swiftc "))
        sources = shlex.split(command)
        if sys.platform == "darwin":
            swift = [arg for arg in sources if arg.endswith(".swift")]
            for flags in ([], ["-DPLASMA"]):
                subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-typecheck",
                                *flags, *swift], cwd=MAC, check=True)
        for name in ("HostStore.swift", "Hub.swift", "main.swift"):
            self.assertEqual(sources.count(name), 1)
            self.assertTrue((MAC / name).is_file())

    def test_session_services(self):
        store = (MAC / "HostStore.swift").read_text()
        desktop = (MAC.parent / "desktop.py").read_text()
        for service in ("dankrelay-plasma", "dankrelay-desktop"):
            self.assertIn(f'"{service}"', store)
            self.assertIn(service, desktop)
        for option in ("BatchMode=yes", "ConnectTimeout=3", "StrictHostKeyChecking=yes"):
            self.assertIn(f'"{option}"', store)

    @unittest.skipUnless(shutil.which("swiftc"), "Swift compiler required")
    def test_swift_profiles_and_discovery(self):
        subprocess.run(["swiftc", "-frontend", "-parse", "HostStore.swift", "Hub.swift",
                        "main.swift"], cwd=MAC, check=True)
        with tempfile.TemporaryDirectory() as tmp:
            main = Path(tmp) / "main.swift"
            main.write_text(r'''
import Foundation
let aliases = SSHConfigDiscovery.aliases(in: """
    # Host commented
    Host lab *.example !excluded lab? "gpu" # ignored
      HostName server
    Match host lab exec "echo ignored"
      User test
    HOST=Lab build-2
    Host * -invalid
    """)
precondition(aliases == ["lab", "gpu", "build-2"])
for bad in ["", "a b", "-V", "user@-bad", "user@", "@host", "a;b"] {
    precondition(!HostProfile.validTarget(bad))
}
let suite = UUID().uuidString
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
defaults.set(" user@lab ", forKey: "RemoteHost")
defaults.set(["gpu", "user@lab", ""], forKey: "RecentHosts")
let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
func load() -> HostStore { HostStore(environment: .plasma, defaults: defaults, directory: dir) }
let store = load()
precondition(store.profiles.map(\.sshTarget) == ["user@lab", "gpu"])
var host = store.profiles[0]
host.pinned = true
host.autoMode = false
host.preferAV1 = false
host.desktopEnvironment = .icewm
try store.save(host)
try store.delete(store.profiles[1])
let saved = load().profiles
precondition(saved.count == 1 && saved[0].id == host.id && saved[0].pinned)
precondition(!saved[0].autoMode && saved[0].preferAV1 == false && saved[0].desktopEnvironment == .icewm)
try store.delete(host)
precondition(load().profiles.isEmpty)
let file = dir.appendingPathComponent("hosts.json")
try Data("broken".utf8).write(to: file)
let damaged = load()
precondition(damaged.loadError != nil)
do { try damaged.save(host); fatalError("overwrote corrupt store") } catch {}
let contents = try Data(contentsOf: file)
precondition(contents == Data("broken".utf8))
''')
            executable = Path(tmp) / "check"
            subprocess.run(["swiftc", "-swift-version", "5", MAC / "HostStore.swift",
                            main, "-o", executable], cwd=tmp, check=True)
            subprocess.run([executable], cwd=tmp, check=True)


if __name__ == "__main__":
    unittest.main()
