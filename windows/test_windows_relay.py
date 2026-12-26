"""Loopback protocol tests. No Windows desktop, SSH server or audio device required."""
import asyncio
import base64
import importlib.util
import os
from pathlib import Path
import secrets
import socket
import ssl
import sys
import tempfile
import unittest
import zlib
from unittest.mock import Mock, call

if __package__:
    from . import audio_win
else:
    import audio_win

ROOT = Path(__file__).resolve().parent
LOOPBACK = "127.0.0.1"
# One black 640x480 x265 Annex-B access unit with VPS/SPS/PPS and IDR.
IDR = base64.b64decode(
    "AAAAAUABDAH//wFgAAADAJAAAAMAAAMA/5WYCQAAAAFCAQEBYAAAAwCQAAADAAADAP+gBQIB4WWV"
    "mkkyuaAgAAADACAB6EgBAAAAAUQBwXK0IkAAAAEoAa8MYPpSB//JJorzzNfCXwlRfpwAAAMAAAMA"
    "AAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMA"
    "BFQ=")
ACTIVE = b"\x01\x00" * 960
SILENT = bytes(1920)


class MockHost:
    """Script the daemon from the test, keeping assertions on the test task."""
    def __init__(self):
        self.token = secrets.token_hex(32)
        self.connections = asyncio.Queue()

    async def start(self):
        self.server = await asyncio.start_server(
            lambda r, w: self.connections.put_nowait((r, w)), LOOPBACK, 0)
        return self.server.sockets[0].getsockname()[1]

    async def close(self):
        self.server.close()
        if hasattr(self, "writer"):
            self.writer.close()
            try:
                await self.writer.wait_closed()
            except OSError:
                pass
        while not self.connections.empty():
            _, writer = self.connections.get_nowait()
            writer.close()
            try:
                await writer.wait_closed()
            except OSError:
                pass
        await self.server.wait_closed()

    async def authenticate(self):
        self.reader, self.writer = await self.connections.get()
        if await self.reader.readline() != f"AUTH {self.token}\n".encode():
            self.writer.close()
            raise AssertionError("Incorrect loopback AUTH")
        self.writer.write(b"OK\n")

    def frame(self, seq=0, tile=None):
        kind, rect, data = ("V", "0 0 640 480", IDR) if tile is None else (
            "T", f"8 12 32 {len(tile)//128}", tile)
        header = f"{seq} {kind} {rect} {len(data)}\n".encode()
        self.writer.write(header + data)

    def clipboard(self, text):
        line = b"clip " + base64.b64encode(text.encode()) + b"\n"
        self.writer.write(line)
        return line


class RelayTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.host = MockHost()
        port = await self.host.start()
        self.addAsyncCleanup(self.host.close)
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        token = Path(temp.name, "host.token")
        token.write_text(self.host.token, encoding="ascii")
        self.env = dict(os.environ, DR_WIN_PORT=str(port), DR_WIN_TOKEN_FILE=str(token),
                        DR_QUIC_HOST=LOOPBACK)

    async def launch(self, *options):
        args = [sys.executable]
        if "--audio" in options:
            # Replace only WASAPI. Run the actual CLI, audio thread and transport.
            args += ["-c", """
import runpy, sys, audio_win
def capture(stop):
    while not stop.wait(.01):
        yield b'\\x01\\x00' * 960 + bytes(1920)
audio_win.capture = capture
sys.argv.pop(0)
runpy.run_path(sys.argv[0], run_name="__main__")
"""]
        self.proc = await asyncio.create_subprocess_exec(
            *args, str(ROOT / "desktop_win.py"), "--hybrid", "--plasma",
            "--width", "640", "--height", "480", "--adapt", "--history", *options,
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, env=self.env, cwd=ROOT)
        self.addAsyncCleanup(self.stop)
        return self.proc.stdout, self.proc.stdin

    async def stop(self):
        if self.proc.returncode is None:
            self.proc.kill()
        await self.proc.communicate()

    async def startup(self):
        commands = [await self.host.reader.readline() for _ in range(2)]
        self.assertCountEqual(commands, [b"G640 480\n", b"S\n"])

    async def image(self, stream, seq=0, tile=None, reset=False):
        lines = [await stream.readline() for _ in range(2 if reset else 1)]
        if reset:
            self.assertIn(b"reset\n", lines)
            lines.remove(b"reset\n")
        self.assertRegex(lines[0], rb"^clock [1-9][0-9]*\n$")
        stamp = int(lines[0].split()[1])
        *fields, length = (await stream.readline()).split()
        payload = await stream.readexactly(int(length))
        if tile is None:
            self.assertEqual(fields, f"{seq} V 0 0 640 480".encode().split())
            self.assertEqual(payload, IDR)
        else:
            compressed = zlib.compress(tile, 1)
            use_z = len(tile) >= 4096 and len(compressed) < len(tile)
            kind = "Z" if use_z else "T"
            self.assertEqual(fields, f"{seq} {kind} 8 12 32 {len(tile)//128}".encode().split())
            if use_z:
                self.assertEqual(payload, compressed)
                payload = zlib.decompress(payload)
            self.assertEqual(payload, tile)
        return stamp

    async def test_ssh(self):
        async with asyncio.timeout(12):
            stream, control = await self.launch()
            await self.host.authenticate()
            await self.startup()
            host = self.host
            host.frame()
            stamp = await self.image(stream)
            for seq, tile in enumerate((b"\x00\r\n\xff"*1024, bytes(3968), os.urandom(4096)), 1):
                host.frame(seq, tile)
                now = await self.image(stream, seq, tile)
                self.assertGreater(now, stamp)
                stamp = now
            paste = base64.b64encode("Mac ✓\r\n".encode())
            commands = (b"A12 15\nR-3 5\nB0 1\nB0 0\nW0 -1\nP1 1.25\nK17 1\nK17 0\nU\nC"
                        + paste + b"\nG640 480\n")
            control.write(commands)
            self.assertEqual(await host.reader.readexactly(len(commands)), commands)
            host.frame()
            await self.image(stream, reset=True)
            clip = host.clipboard("Windows ✓\n")
            self.assertEqual(await stream.readline(), clip)
            control.write(b"F\n")
            self.assertEqual(await host.reader.readline(), b"S\n")
            host.frame()
            await self.image(stream, reset=True)
            host.writer.close()
            self.assertEqual(await stream.readline(), b"detached\n")
            self.assertEqual(await self.proc.wait(), 0)

    async def test_adaptive_echo(self):
        async with asyncio.timeout(10):
            stream, control = await self.launch()
            await self.host.authenticate()
            await self.startup()
            # Complete one quiet sampling window, then delay an entire window.
            for seq, delay in enumerate((0, .30, .35)):
                self.host.frame(seq)
                stamp = await self.image(stream, seq)
                await asyncio.sleep(delay)
                control.write(f"E{stamp}\n".encode())
                await control.drain()
            line = await self.host.reader.readline()
            self.assertRegex(line, rb"^Q[0-9]+\n$")
            self.assertTrue(4_000_000 <= int(line[1:]) < 60_000_000)

    async def test_busy_quic_port_falls_back_to_ssh(self):
        async with asyncio.timeout(12):
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as busy:
                # Reserve the same wildcard bind as the bridge. On Windows a
                # loopback-only socket can coexist with a wildcard listener.
                if hasattr(socket, "SO_EXCLUSIVEADDRUSE"):
                    busy.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
                busy.bind(("0.0.0.0", int(self.env["DR_WIN_PORT"])))
                stream, _ = await self.launch("--quic")
                await self.host.authenticate()
                self.assertEqual(await stream.readline(), b"quic-fallback\n")
                await self.startup()
                self.host.frame()
                await self.image(stream)

    @unittest.skipUnless(importlib.util.find_spec("aioquic"), "aioquic is not installed")
    async def test_quic(self):
        from aioquic.asyncio import connect, QuicConnectionProtocol
        from aioquic.quic.configuration import QuicConfiguration
        from aioquic.quic.events import ConnectionTerminated, StreamDataReceived
        from cryptography.hazmat.primitives import hashes

        class Viewer(QuicConnectionProtocol):
            def __init__(self, *args, **kwargs):
                super().__init__(*args, **kwargs)
                self.streams = {}
                self.opened = asyncio.Queue()

            def quic_event_received(self, event):
                if isinstance(event, StreamDataReceived):
                    if event.stream_id not in self.streams:
                        self.streams[event.stream_id] = asyncio.StreamReader()
                        self.opened.put_nowait(event.stream_id)
                    self.streams[event.stream_id].feed_data(event.data)
                elif isinstance(event, ConnectionTerminated):
                    self.termination = event

            def send(self, data):
                self._quic.send_stream_data(0, data)
                self.transmit()

        async with asyncio.timeout(15):
            stdout, _ = await self.launch("--quic", "--audio")
            await self.host.authenticate()
            boot = await stdout.readline()
            self.assertRegex(boot, rb"^quic 127\.0\.0\.1 [0-9]+ [0-9a-f]{64} [0-9a-f]{32}\n$")
            _, addr, port, fp, token = boot.split()
            self.assertEqual(int(port), int(self.env["DR_WIN_PORT"]))
            config = QuicConfiguration(is_client=True, alpn_protocols=["dankrelay-1"],
                                       verify_mode=ssl.CERT_NONE)
            for valid in (False, True):
                async with connect(addr.decode(), int(port), configuration=config,
                                   create_protocol=Viewer) as client:
                    # Pin the SSH-advertised leaf before disclosing the one-time token.
                    cert = client._quic.tls._peer_certificate
                    self.assertEqual(cert.fingerprint(hashes.SHA256()).hex(), fp.decode())
                    wrong = (b"1" if token[:1] == b"0" else b"0") + token[1:]
                    client.send(b"AUTH " + (token if valid else wrong) + b"\n")
                    if not valid:
                        await client.wait_closed()
                        self.assertEqual(client.termination.error_code, 2)
                        self.assertFalse(client.streams)
                        continue
                    await self.startup()
                    self.host.frame()
                    media = {}
                    for _ in range(3):
                        sid = await client.opened.get()
                        reader = client.streams[sid]
                        label = await reader.readline()
                        if sid == 0:
                            self.assertEqual(label, b"OK\n")
                        else:
                            self.assertEqual(sid % 4, 3)
                            media[label] = reader
                    self.assertEqual(set(media), {b"video\n", b"audio\n"})
                    await self.image(media[b"video\n"])
                    audio = media[b"audio\n"]
                    # The relay drops audio before the first frame, which may
                    # arrive between the active and silent blocks of a pair.
                    blocks = []
                    for _ in range(3):
                        tag, stamp, n = (await audio.readline()).split()
                        self.assertEqual(tag, b"pcm")
                        self.assertGreater(int(stamp), 0)
                        blocks.append(await audio.readexactly(int(n)))
                        if blocks[-2:] == [ACTIVE, b""]:
                            break
                    self.assertIn(blocks, ([ACTIVE, b""], [b"", ACTIVE, b""]))
                    client.send(b"K17 1\n")
                    self.assertEqual(await self.host.reader.readline(), b"K17 1\n")
                    clip = self.host.clipboard("Windows")
                    self.assertEqual(await client.streams[0].readline(), clip)


class AudioTests(unittest.TestCase):
    def check_tail(self, encoder):
        blocks = SILENT + ACTIVE + SILENT*7 + ACTIVE
        packets = audio_win.records([blocks[:777], blocks[777:]], encoder)
        sizes = []
        for packet in packets:
            header, data = packet.split(b"\n", 1)
            tag, stamp, length = header.split()
            self.assertEqual(tag, b"opus")
            self.assertGreater(int(stamp), 0)
            self.assertEqual(int(length), len(data))
            sizes.append(len(data))
        self.assertEqual(sizes, [0] + [160]*6 + [0, 0, 160])

    def test_silence_and_fifty_ms_drain(self):
        encoder = Mock()
        encoder.encode.return_value = bytes(160)
        self.check_tail(encoder)
        self.assertEqual(encoder.encode.call_args_list,
                         [call(ACTIVE)] + [call(SILENT)]*5 + [call(ACTIVE)])

    @unittest.skipUnless(importlib.util.find_spec("av") and importlib.util.find_spec("numpy"),
                         "real Opus encoding needs PyAV and NumPy")
    def test_libopus(self):
        self.check_tail(audio_win.OpusEncoder())


if __name__ == "__main__":
    unittest.main()
