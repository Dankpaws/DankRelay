"""SSH-bootstrapped QUIC transport with line-oriented control input."""
import asyncio
import datetime as dt
import hashlib
import hmac
import os
import queue
import secrets
import socket
import sys
import threading


def advertise_host():
    if host := os.environ.get("DR_QUIC_HOST"):
        return host
    parts = os.environ.get("SSH_CONNECTION", "").split()
    if len(parts) >= 3:
        return parts[2]
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.connect(("192.168.0.1", 80))
            return sock.getsockname()[0]
    except OSError:
        return "127.0.0.1"


class QuicSink:
    def __init__(self):
        self._lines = queue.Queue()
        self._proto = None
        self._closed = threading.Event()
        self._pending = 0
        self._lock = threading.Lock()

    def recv_control(self, timeout=None) -> bytes | None:
        """Return a line including LF, None on timeout, or empty bytes at EOF."""
        if self._closed.is_set() and self._lines.empty():
            return b""
        try:
            return self._lines.get(timeout=timeout)
        except queue.Empty:
            return None

    def video_queued(self) -> int:
        if self._closed.is_set() or not self._proto:
            return 0
        with self._lock:
            stream = self._proto._quic._streams.get(self._proto.video)
            return self._pending + (len(stream.sender._buffer) if stream else 0)

    def _send(self, sid, data):
        if self._closed.is_set():
            return
        data = bytes(data)
        video = sid == self._proto.video
        if video:
            with self._lock:
                self._pending += len(data)

        def write():
            try:
                self._proto._quic.send_stream_data(sid, data)
                self._proto.transmit()
            finally:
                if video:
                    with self._lock:
                        self._pending -= len(data)

        try:
            self._loop.call_soon_threadsafe(write)
        except RuntimeError:
            self._finish()

    def send_video(self, data):
        self._send(self._proto.video, data)

    def send_audio(self, data):
        self._send(self._proto.audio, data)

    def send_control(self, data):
        self._send(self._proto.control, data)

    def _finish(self):
        if not self._closed.is_set():
            self._closed.set()
            self._lines.put(b"")

    def close(self):
        self._finish()
        if hasattr(self, "_loop"):
            try:
                self._loop.call_soon_threadsafe(self._stop.set)
            except RuntimeError:
                pass
        self._thread.join(timeout=2)


def _start(timeout, announce, listen_port):
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from aioquic.asyncio import serve
    from aioquic.asyncio.protocol import QuicConnectionProtocol
    from aioquic.quic.configuration import QuicConfiguration
    from aioquic.quic.events import ConnectionTerminated, StreamDataReceived
    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, "dankrelay")])
    now = dt.datetime.now(dt.timezone.utc)
    cert = (x509.CertificateBuilder().issuer_name(name).subject_name(name)
            .public_key(key.public_key()).serial_number(x509.random_serial_number())
            .not_valid_before(now - dt.timedelta(minutes=5))
            .not_valid_after(now + dt.timedelta(hours=24))
            .add_extension(x509.SubjectAlternativeName([x509.DNSName("dankrelay")]), False)
            .sign(key, hashes.SHA256()))
    fp = hashlib.sha256(cert.public_bytes(serialization.Encoding.DER)).hexdigest()
    token = secrets.token_hex(16)
    expected_auth = f"AUTH {token}".encode()

    sink = QuicSink()
    ports = queue.Queue()
    authenticated = threading.Event()

    class RelayProtocol(QuicConnectionProtocol):
        control = None

        def __init__(self, *args, **kwargs):
            super().__init__(*args, **kwargs)
            self.buf = bytearray()

        def open_media(self, label):
            sid = self._quic.get_next_available_stream_id(is_unidirectional=True)
            self._quic.send_stream_data(sid, label)
            return sid

        def quic_event_received(self, event):
            if isinstance(event, ConnectionTerminated):
                if sink._proto is self:
                    sink._finish()
                return
            if not isinstance(event, StreamDataReceived):
                return
            if self.control is None and event.stream_id % 4 == 0:
                self.control = event.stream_id
            if event.stream_id != self.control:
                self.close(error_code=1)
                return

            self.buf.extend(event.data)
            while (end := self.buf.find(b"\n")) >= 0:
                line = bytes(self.buf[:end+1])
                del self.buf[:end+1]
                if sink._proto is self:
                    if end > 350000:
                        self.close(error_code=1)
                        return
                    sink._lines.put(line)
                elif sink._proto or not hmac.compare_digest(line[:-1], expected_auth):
                    self.close(error_code=2, reason_phrase="unauthorized")
                    return
                else:
                    self._quic.send_stream_data(self.control, b"OK\n")
                    self.audio = self.open_media(b"audio\n")
                    self.video = self.open_media(b"video\n")
                    self.transmit()
                    sink._proto = self
                    authenticated.set()
            if len(self.buf) > (350000 if sink._proto is self else 256):
                self.close(error_code=1)
            if event.end_stream and sink._proto is self:
                sink._finish()

    async def serve_session():
        sink._loop = asyncio.get_running_loop()
        sink._stop = asyncio.Event()
        config = QuicConfiguration(
            is_client=False, alpn_protocols=["dankrelay-1"],
            max_data=16 << 20, max_stream_data=8 << 20, idle_timeout=30,
            certificate=cert, private_key=key,
        )
        server = await serve("0.0.0.0", listen_port, configuration=config, create_protocol=RelayProtocol)
        try:
            ports.put(server._transport.get_extra_info("sockname")[1])
            if not sink._closed.is_set():
                await sink._stop.wait()
        finally:
            server.close()

    def run():
        try:
            asyncio.run(serve_session())
        except Exception:
            ports.put(None)
        finally:
            sink._finish()
            authenticated.set()

    sink._thread = threading.Thread(target=run, daemon=True)
    sink._thread.start()
    try:
        port = ports.get(timeout=2)
        if port:
            announce(f"quic {advertise_host()} {port} {fp} {token}\n".encode())
            if authenticated.wait(timeout) and sink._proto:
                return sink
    except Exception:
        sink.close()
        raise
    sink.close()
    return None


def start(output=None, ssh_in=0, timeout=3.0, *, port):
    """Advertise over SSH, falling back to stdio if startup or AUTH fails."""
    def announce(data):
        if isinstance(output, int):
            os.write(output, data)
        else:
            stream = sys.stdout.buffer if output is None else output
            stream.write(data)
            stream.flush()

    try:
        sink = _start(timeout, announce, port)
    except Exception:
        sink = None
    if sink is None:
        announce(b"quic-fallback\n")
    return sink
