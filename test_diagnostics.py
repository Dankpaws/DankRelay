import json
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

import host_diag as diag

ROOT = Path(__file__).resolve().parent


class ClassificationTests(unittest.TestCase):
    def test_categories(self):
        for message, expected in [
            ("Host key verification failed.", "host_key"),
            ("WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!", "host_key"),
            ("user@box: Permission denied (publickey).", "auth"),
            ("ssh: Could not resolve hostname example", "network"),
            ("Connection timed out", "network"),
            ("No route to host", "network"),
            ("Network is unreachable", "network"),
            ("Connection refused", "network"),
            ("python3: can't open file '/home/alice/desktop.py': [Errno 2] No such file or directory", "missing_host"),
            ("host_diag.py: No such file or directory", "missing_host"),
            ("systemd --user unavailable", "systemd"),
            ("Failed to connect to bus: No such file or directory", "systemd"),
            ("XDG_RUNTIME_DIR not set", "systemd"),
            ("DBUS_SESSION_BUS_ADDRESS missing", "systemd"),
            ("Permission denied: '/dev/dri/renderD128'", "gpu"),
            ("NVENC: permission denied", "gpu"),
            ("File desktop.py, line 37\nNo such file or directory: /dev/dri/renderD128", "gpu"),
            ("libnvidia-encode.so.1 not found", "gpu"),
            ("quic-fallback", "quic_fallback"),
            ("Stream interrupted", "generic"),
            ("unrelated: No such file or directory", "generic"),
        ]:
            with self.subTest(message=message):
                self.assertEqual(diag.classify_ssh_error(message, 1), expected)
        self.assertEqual(diag.classify_ssh_error("", 255), "ssh")


class RedactionTests(unittest.TestCase):
    def test_private_fields(self):
        for message, secrets in [
            ("/home/alice/a /Users/bob/b", ["alice", "bob", "/home", "/Users"]),
            ("alice@linux-box: Permission denied", ["alice", "linux-box"]),
            ("username=alice host=workstation", ["alice", "workstation"]),
            ("ssh: Could not resolve hostname mybox", ["mybox"]),
            ("relay.internal.example.com:22", ["relay", "internal", "example"]),
            ("192.168.1.2:22 10.1.2.3", ["192.168", "10.1"]),
            ("[2001:db8::1234]:22 fe80::beef%en0 ::1 ::ffff:10.2.3.4", ["2001", "1234", "beef", "en0", "::1", "ffff", "10.2"]),
            ("quic mybox 9999 shortfp shorttoken", ["mybox", "shortfp", "shorttoken"]),
            ("quic_token=abc123\nsession_fingerprint=xyz789", ["abc123", "xyz789"]),
            ("ssh linux-box", ["linux-box"]),
            ("session_token=secret123\nfingerprint: abcdef", ["secret123", "abcdef"]),
            ('{"token": "private123"}', ["private123"]),
            ("SHA256:shortfp\nBearer private123", ["shortfp", "private123"]),
            ("deadbeef" * 8, ["deadbeef"]),
        ]:
            with self.subTest(message=message):
                result = diag.redact_sensitive(message)
                for secret in secrets:
                    self.assertNotIn(secret, result)
        self.assertEqual(diag.redact_sensitive("Permission denied"), "Permission denied")

    @patch("host_diag.socket.gethostname", return_value="workstation")
    @patch("host_diag.getpass.getuser", return_value="alice")
    def test_local_identifiers(self, *_):
        self.assertEqual(diag.redact_sensitive("alice on workstation"), "[redacted] on [redacted]")

    def test_bundle_excludes_arbitrary_journal_text(self):
        bundle = diag.support_bundle({"checks": [], "recent_journal": [
            "arbitrary personal text", "user@box: Permission denied"]})
        self.assertEqual(bundle["recent_journal"], ["generic", "auth"])


class HostTests(unittest.TestCase):
    def test_cli(self):
        for option in ("--json", "--support-bundle"):
            with self.subTest(option=option):
                raw = subprocess.check_output([sys.executable, ROOT / "host_diag.py", option], timeout=15)
                data = json.loads(raw)
                self.assertIsInstance(data["recent_journal"], list)
                self.assertLessEqual(len(data["recent_journal"]), 20)
                self.assertEqual({row["id"] for row in data["checks"]}, {
                    "render", "nvenc", "runtime", "systemd", "linger", "dankrelay-plasma",
                    "dankrelay-desktop", "pipewire", "opus", "aioquic", "clipboard", "gamepad"})
                for row in data["checks"]:
                    self.assertEqual(set(row), {"id", "label", "status", "detail", "fix_hint"})
                    self.assertIn(row["status"], ("ok", "warn", "fail"))
                    self.assertTrue(all(isinstance(v, str) for v in row.values()))
                    if row["status"] != "ok":
                        self.assertTrue(row["fix_hint"])

    def test_bounded_journal_and_unit_states(self):
        def command(*args):
            if args[0] == "journalctl":
                return "\n".join(str(i) for i in range(40))
            if "dankrelay-plasma" in args:
                return "failed"
            if "dankrelay-desktop" in args:
                return "active"
            return None

        with patch.object(diag, "command", command):
            data = diag.diagnose()
        self.assertEqual(data["recent_journal"], list(map(str, range(20, 40))))
        states = {row["id"]: row["status"] for row in data["checks"]}
        self.assertEqual(states["dankrelay-plasma"], "fail")
        self.assertEqual(states["dankrelay-desktop"], "ok")
        self.assertEqual(states["systemd"], "fail")
        self.assertEqual(states["aioquic"], "warn")

    def test_missing_program_and_timeout(self):
        for error in (FileNotFoundError(), subprocess.TimeoutExpired("test", 1)):
            with patch.object(diag.subprocess, "run", side_effect=error):
                self.assertIsNone(diag.command("test"))

    def test_shell_syntax(self):
        for script in ("mac/build.sh", "install-desktop.sh"):
            subprocess.run(["bash", "-n", ROOT / script], check=True)


if __name__ == "__main__":
    unittest.main()
