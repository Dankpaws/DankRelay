import json
from pathlib import Path
import socket
import struct
import subprocess
import sys
import time
import unittest
from unittest.mock import patch
import zlib

import probe_link as probe


ROOT = Path(__file__).resolve().parent
SCRIPT = [sys.executable, str(ROOT / "probe_link.py")]


def profile(**overrides):
    metrics = dict(rtt_ms=1, jitter_ms=0.25, mbps=1000, client_av1=True,
                   host_av1=True, quic_ok=True, display_w=2560, display_h=1440, scale=2)
    return probe.recommend(**(metrics | overrides))


class ProfileTests(unittest.TestCase):
    def test_gigabit_lan(self):
        result = profile(host_av1=probe.supports_av1("NVIDIA GeForce RTX 5060 Ti"))
        self.assertEqual(result["quality_tier"], "Ultra (LAN)")
        self.assertEqual(result["codec"], "av1")
        self.assertEqual(result["transport"], "quic")
        self.assertEqual(result["max_bitrate_mbps"], 100)
        self.assertEqual(result["resolution_mode"], "hidpi")
        self.assertIn("100 Mbps", result["summary"])
        self.assertEqual(len(result["reasons"]), 4)
        self.assertTrue(all(result["reasons"]))

    def test_wifi_jitter_and_wan_latency(self):
        for rtt, jitter, rate in [(35, 12, 60), (35, 12.1, 30), (36, 0, 30), (80, 30, 30)]:
            with self.subTest(rtt=rtt, jitter=jitter):
                self.assertEqual(profile(mbps=100, rtt_ms=rtt, jitter_ms=jitter)["max_bitrate_mbps"], rate)
        self.assertEqual(profile(mbps=100, jitter_ms=15)["quality_tier"], "Balanced")
        self.assertEqual(profile(mbps=100)["quality_tier"], "High")

    def test_constrained_wan(self):
        result = profile(mbps=18, rtt_ms=80, jitter_ms=20)
        self.assertEqual(result["max_bitrate_mbps"], 15)
        self.assertEqual(result["resolution_mode"], "1920x1080")
        self.assertEqual(result["quality_tier"], "Low-Bandwidth")

    def test_boundaries(self):
        for speed, rate in [(0, 15), (42, 15), (43, 30), (85, 30), (86, 60), (142, 60), (143, 100)]:
            self.assertEqual(profile(mbps=speed)["max_bitrate_mbps"], rate)
        for speed, jitter, scale, mode in [(21.9, 0, 2, "1920x1080"), (22, 0, 2, "auto"),
                                           (54.9, 0, 2, "auto"), (55, 10, 2, "hidpi"),
                                           (55, 10.1, 2, "auto"), (100, 0, 1, "auto")]:
            self.assertEqual(profile(mbps=speed, jitter_ms=jitter, scale=scale)["resolution_mode"], mode)

    def test_codec_and_transport_fallback(self):
        self.assertEqual(profile(client_av1=False)["codec"], "hevc")  # M1/M2
        for name in ("NVIDIA GeForce RTX 3080", "NVIDIA RTX A5000", "Unknown"):
            self.assertEqual(profile(host_av1=probe.supports_av1(name))["codec"], "hevc")
        for name in ("NVIDIA GeForce RTX 4090", "NVIDIA RTX 6000 Ada Generation", "RTX PRO 5000 Blackwell"):
            self.assertTrue(probe.supports_av1(name))
        self.assertEqual(profile(quic_ok=False)["transport"], "ssh")

    def test_recommend_cli(self):
        output = subprocess.check_output(SCRIPT + [
            "--recommend", "--rtt-ms", "1", "--jitter-ms", "0.25", "--mbps", "1000",
            "--client-av1", "1", "--host-av1", "1", "--quic-ok", "0",
            "--display-w", "2560", "--display-h", "1440", "--scale", "2", "--json"])
        self.assertEqual(json.loads(output), profile(quic_ok=False))


class ProbeTests(unittest.TestCase):
    def test_capabilities_schema(self):
        caps = json.loads(subprocess.check_output(SCRIPT + ["--capabilities", "--json"], timeout=4))
        self.assertIsInstance(caps["gpu_name"], str)
        for key in ("host_av1", "aioquic", "libopus", "plasma", "kwin_wayland", "plasmashell",
                    "icewm", "uinput"):
            self.assertIsInstance(caps[key], bool)
        self.assertEqual(caps["plasma"], caps["kwin_wayland"] and caps["plasmashell"])

    def read_stream(self, stream, size):
        start = time.monotonic()
        previous = total = 0
        first = None
        while True:
            stamp, count = struct.unpack("!QI", stream.read(12))
            self.assertGreaterEqual(stamp, previous)
            previous = stamp
            if not count:
                break
            self.assertEqual(count, size)
            data = stream.read(count)
            self.assertEqual(len(data), size)
            if first is None:
                first = data
            else:
                self.assertNotEqual(first, data)
            total += len(data)
        mbps = total * 8e-6 / (time.monotonic() - start)
        self.assertGreater(mbps, 0)
        self.assertGreater(len(zlib.compress(first)), size * 0.98)
        return first

    def test_bandwidth_loopback(self):
        def measure():
            with subprocess.Popen(SCRIPT + ["--bandwidth", "--duration", "0.05", "--chunk-kb", "8"],
                                  stdout=subprocess.PIPE) as proc:
                first = self.read_stream(proc.stdout, 8192)
                self.assertEqual(proc.wait(timeout=2), 0)
                self.assertEqual(proc.stdout.read(), b"")
                return first
        self.assertEqual(measure(), measure())

    @patch("probe_link.send")
    @patch("probe_link.socket.socket")
    def test_udp_challenge(self, create, send):
        sock = create.return_value
        sock.getsockname.return_value = ("0.0.0.0", 1234)
        addr = ("127.0.0.1", 4567)
        sock.recvfrom.side_effect = [(b"wrong", addr), (b"challenge", addr)]
        with patch("probe_link.secrets.token_hex", return_value="challenge"):
            self.assertTrue(probe.udp_echo())
        sock.sendto.assert_called_once_with(b"challenge", addr)
        sock.recvfrom.side_effect = socket.timeout()
        self.assertFalse(probe.udp_echo())

    def test_interactive_ssh_only(self):
        self.interactive(False)

    def test_interactive_udp_loopback(self):
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
                sock.bind(("127.0.0.1", 0))
        except PermissionError:
            self.skipTest("UDP sockets denied by sandbox")
        self.interactive(True)

    def interactive(self, enabled):
        code = f"""import probe_link as p
p.capabilities = lambda: dict(gpu_name="RTX 5060 Ti", host_av1=True, aioquic={enabled})
p.interactive(0.04, 64)
"""
        with subprocess.Popen([sys.executable, "-c", code], cwd=ROOT, env={"DR_QUIC_HOST": "127.0.0.1"},
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
            def write(line):
                proc.stdin.write(line.encode() + b"\n")
                proc.stdin.flush()

            self.assertTrue(json.loads(proc.stdout.readline())["host_av1"])
            for _ in range(21):
                write("ping")
                self.assertEqual(proc.stdout.readline(), b"pong\n")
            write("download")
            self.read_stream(proc.stdout, 65536)
            write("udp")
            offer = json.loads(proc.stdout.readline())
            if enabled:
                with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
                    sock.settimeout(1)
                    sock.connect((offer["host"], offer["port"]))
                    sock.send(b"wrong")
                    sock.send(offer["token"].encode())
                    self.assertEqual(sock.recv(64), offer["token"].encode())
            else:
                self.assertEqual(offer, {})
            write(json.dumps(dict(rtt_ms=1, jitter_ms=0.25, mbps=1000, client_av1=True,
                                  quic_ok=True, display_w=2560, display_h=1440, scale=2)))
            self.assertEqual(json.loads(proc.stdout.readline()), profile(quic_ok=enabled))
            self.assertEqual(proc.wait(timeout=2), 0)

    def test_shell_syntax(self):
        for path in ("mac/build.sh", "install-desktop.sh"):
            subprocess.run(["bash", "-n", path], cwd=ROOT, check=True)
