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
    def test_windows_sign_in_hint_only_in_shortcut_guide(self):
        guide = (MAC / "Menus.swift").read_text().split("struct ShortcutGuide: View", 1)[1]
        sources = "\n".join(path.read_text() for path in MAC.glob("*.swift"))
        for text in ("Windows sign-in", "Option+Control+Delete", "Ctrl+Alt+Delete"):
            self.assertIn(text, guide)
            self.assertEqual(sources.count(text), 1, text)

    def test_build(self):
        subprocess.run(["bash", "-n", "build.sh"], cwd=MAC, check=True)
        command = next(line for line in (MAC / "build.sh").read_text().splitlines()
                       if line.startswith("xcrun swiftc "))
        sources = shlex.split(command)
        if sys.platform == "darwin":
            swift = [arg for arg in sources if arg.endswith(".swift")]
            subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-typecheck",
                            *swift], cwd=MAC, check=True)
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

    @unittest.skipUnless(sys.platform == "darwin", "AppKit required")
    def test_connection_ui(self):
        command = next(line for line in (MAC / "build.sh").read_text().splitlines()
                       if line.startswith("xcrun swiftc "))
        swift = [arg for arg in shlex.split(command) if arg.endswith(".swift")]
        with tempfile.TemporaryDirectory() as tmp:
            check = Path(tmp) / "ConnectionUITests"
            subprocess.run(["xcrun", "swiftc", "-swift-version", "5",
                            "-DCONNECTION_UI_TESTS", *swift, "tests/ConnectionUI.swift",
                            "-o", check], cwd=MAC, check=True)
            for desktop in ("icewm", "plasma"):
                # Each run creates its own saved-machine fixtures in the working directory.
                with self.subTest(desktop=desktop), tempfile.TemporaryDirectory() as home:
                    subprocess.run([check, "--desktop", desktop], cwd=home, check=True, timeout=45)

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
precondition(saved[0].platform == nil && saved[0].system == .linux)
precondition(HostSSH.probeCommand(saved[0]).contains("dankrelay-desktop"))
host.system = .windows
try store.save(host)
let win = load().profiles[0]
precondition(win.id == host.id && win.pinned && win.isWindows && win.linuxDesktop == nil)
precondition(win.bridge == .plasma && win.desktopEnvironment == .icewm)
precondition(HostSSH.probeCommand(win).contains("DankRelayHost"))
precondition(!HostSSH.probeCommand(win).contains("systemctl"))
var stopped: Bool?
HostSSH.stop(win) { stopped = $0 }
precondition(stopped == false)
try store.delete(host)
precondition(load().profiles.isEmpty)
let file = dir.appendingPathComponent("hosts.json")
let first = load()
let second = HostStore(environment: .icewm, defaults: defaults, directory: dir)
var linux = HostProfile(displayName: "Lab", sshTarget: "lab", desktopEnvironment: .icewm)
try first.save(win)
try second.save(linux)
linux.lastConnectedAt = Date()
try second.save(linux)
linux.pinned = true
try second.save(linux)
precondition(load().profiles.map(\.id) == [win.id, linux.id])
let stale = load()
var edited = win
edited.sshTarget = "moved"
try first.save(edited)
do { try stale.save(win); fatalError("overwrote another edit") } catch {}
do { try stale.delete(win); fatalError("deleted a changed host") } catch {}
try second.delete(linux)
precondition(load().profiles == [edited])
do { try stale.save(linux); fatalError("restored a deleted host") } catch {}
precondition(load().profiles == [edited])
var invalid = linux
invalid.sshTarget = ""
for rows in [[win, win], [win, invalid]] {
    let badData = try JSONEncoder().encode(rows)
    try badData.write(to: file)
    let invalidStore = load()
    precondition(invalidStore.loadError != nil && invalidStore.profiles.isEmpty)
    do { try invalidStore.save(host); fatalError("overwrote invalid profiles") } catch {}
    let unchanged = try Data(contentsOf: file)
    precondition(unchanged == badData)
}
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
