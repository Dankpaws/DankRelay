"""Authenticated, ephemeral-cert QUIC transport for DankRelay (SSH-bootstrapped).

Three independent QUIC streams eliminate head-of-line blocking between video,
audio, and input/control:
  - Client-initiated bidirectional stream: AUTH + input/control lines
  - Server-initiated unidirectional stream ("audio\\n"): Opus/PCM audio records
  - Server-initiated unidirectional stream ("video\\n"): clock/reset/V/A/T/Z
"""
import asyncio
import datetime as dt
import hashlib
import hmac
import os
from pathlib import Path
import secrets
import socket
import sys
import threading

ROOT = Path(__file__).resolve().parent


def _import_quic():
    extra = ROOT / "quic_lib"
    if extra.is_dir() and str(extra) not in sys.path:
        sys.path.append(str(extra))
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from aioquic.asyncio import serve
    from aioquic.asyncio.protocol import QuicConnectionProtocol
    from aioquic.quic.configuration import QuicConfiguration
    from aioquic.quic.events import ConnectionTerminated, StreamDataReceived
    return (x509, hashes, serialization, ec, serve, QuicConnectionProtocol,
            QuicConfiguration, ConnectionTerminated, StreamDataReceived)


def advertise_host():
    if env := os.environ.get("DR_QUIC_HOST"):
        return env
    parts = os.environ.get("SSH_CONNECTION", "").split()
    if len(parts) >= 3:
        return parts[2]
    return "127.0.0.1"


class QuicSink:
    """Thread-safe handle handed to desktop._relay() once a client authenticates."""
    def __init__(self, loop, ctrl_r, stop_event, thread):
        self._loop = loop
        self.control_fd = ctrl_r
        self._stop = stop_event
        self._thread = thread
        self._proto = None
        self._closed = False
        self._pending_video = 0
        self._queued_video = 0
        self._lock = threading.Lock()

    def _bind(self, proto):
        self._proto = proto

    def video_queued(self):
        p = self._proto
        if self._closed or not p or p.closed:
            return 0
        return self._queued_video

    def _publish_video_queue(self, buffered, completed=0):
        # Publish one snapshot so a reader never sees a gap or double count
        # as a callback moves its payload into aioquic's unacked buffer.
        with self._lock:
            self._pending_video -= completed
            self._queued_video = buffered + self._pending_video

    def _send_video_on_loop(self, proto, data):
        try:
            proto.send_video(data)
        finally:
            self._publish_video_queue(proto.video_buffered(), len(data))

    def send_video(self, data):
        if not self._closed and self._proto:
            payload = data if isinstance(data, bytes) else bytes(data)
            with self._lock:
                self._pending_video += len(payload)
                self._queued_video += len(payload)
            try:
                self._loop.call_soon_threadsafe(self._send_video_on_loop, self._proto, payload)
            except RuntimeError:
                with self._lock:
                    self._pending_video -= len(payload)
                    self._queued_video -= len(payload)

    def send_audio(self, data):
        if not self._closed and self._proto:
            try:
                payload = data if isinstance(data, bytes) else bytes(data)
                self._loop.call_soon_threadsafe(self._proto.send_audio, payload)
            except RuntimeError:
                pass

    def send_control(self, data):
        if not self._closed and self._proto:
            try:
                payload = data if isinstance(data, bytes) else bytes(data)
                self._loop.call_soon_threadsafe(self._proto.send_control, payload)
            except RuntimeError:
                pass

    def close(self):
        if self._closed:
            return
        self._closed = True
        try:
            self._loop.call_soon_threadsafe(self._stop.set)
        except RuntimeError:
            pass
        self._thread.join(timeout=2)
        try:
            os.close(self.control_fd)
        except OSError:
            pass


def start(output=1, ssh_in=0, timeout=2.0):
    """Bind ephemeral UDP QUIC server, advertise over SSH, wait for AUTH.

    Returns a connected QuicSink, or None (after writing 'quic-fallback\\n')
    if aioquic is unavailable or the client does not authenticate in time.
    """
    try:
        (x509, hashes, serialization, ec, serve, QuicConnectionProtocol,
         QuicConfiguration, ConnectionTerminated, StreamDataReceived) = _import_quic()
    except Exception:
        os.write(output, b"quic-fallback\n")
        return None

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

    ctrl_r, ctrl_w = os.pipe()
    os.set_blocking(ctrl_w, False)
    ready_ev = threading.Event()
    auth_ev = threading.Event()
    state = {"port": None, "error": None, "sink": None, "claimed": False}
    loop = asyncio.new_event_loop()
    stop_ev = None

    class RelayProtocol(QuicConnectionProtocol):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, **kwargs)
            self.authed = False
            self.closed = False
            self.ctrl_sid = None
            self.audio_sid = None
            self.video_sid = None
            self._auth_buf = bytearray()
            self._pipe_buf = bytearray()
            self._writer_on = False
            self._flush_handle = None

        def video_buffered(self):
            stream = self._quic._streams.get(self.video_sid)
            return len(stream.sender._buffer) if stream else 0

        def _schedule_transmit(self):
            if self._flush_handle is None:
                self._flush_handle = loop.call_soon(self._flush_transmit)

        def _flush_transmit(self):
            self._flush_handle = None
            self.transmit()

        def transmit(self):
            # An incoming packet or timer can flush pending writes first.
            if self._flush_handle is not None:
                self._flush_handle.cancel()
                self._flush_handle = None
            super().transmit()
            if self.video_sid is not None:
                state["sink"]._publish_video_queue(self.video_buffered())

        def _flush_pipe(self):
            nonlocal ctrl_w
            if ctrl_w is None or not self._pipe_buf:
                if self._writer_on and ctrl_w is not None:
                    loop.remove_writer(ctrl_w)
                    self._writer_on = False
                return
            try:
                written = os.write(ctrl_w, self._pipe_buf)
                del self._pipe_buf[:written]
            except BlockingIOError:
                pass
            except OSError:
                self._close_pipe()
                return
            if not self._pipe_buf and self._writer_on and ctrl_w is not None:
                loop.remove_writer(ctrl_w)
                self._writer_on = False

        def _queue_pipe(self, data):
            if ctrl_w is None or not data:
                return
            if len(self._pipe_buf) + len(data) > 512 * 1024:
                self._close_pipe()
                return
            self._pipe_buf.extend(data)
            self._flush_pipe()
            if self._pipe_buf and not self._writer_on and ctrl_w is not None:
                loop.add_writer(ctrl_w, self._flush_pipe)
                self._writer_on = True

        def _close_pipe(self):
            nonlocal ctrl_w
            if ctrl_w is not None:
                if self._writer_on:
                    try:
                        loop.remove_writer(ctrl_w)
                    except Exception:
                        pass
                    self._writer_on = False
                try:
                    os.close(ctrl_w)
                except OSError:
                    pass
                ctrl_w = None

        def send_video(self, data):
            if not self.closed and self.video_sid is not None:
                self._quic.send_stream_data(self.video_sid, data)
                self._schedule_transmit()

        def send_audio(self, data):
            if not self.closed and self.audio_sid is not None:
                stream = self._quic._streams.get(self.audio_sid)
                if stream and len(stream.sender._buffer) > 262144:
                    return
                self._quic.send_stream_data(self.audio_sid, data)
                self._schedule_transmit()

        def send_control(self, data):
            if not self.closed and self.ctrl_sid is not None:
                self._quic.send_stream_data(self.ctrl_sid, data)
                self._schedule_transmit()

        def quic_event_received(self, event):
            if isinstance(event, ConnectionTerminated):
                self.closed = True
                if self.authed:
                    self._close_pipe()
                return
            if not isinstance(event, StreamDataReceived):
                return
            if not self.authed:
                self._auth_buf.extend(event.data)
                if len(self._auth_buf) > 256:
                    self._quic.close(error_code=0x1, reason_phrase="bad auth")
                    self.transmit()
                    return
                nl = self._auth_buf.find(b"\n")
                if nl < 0:
                    return
                line = bytes(self._auth_buf[:nl]).strip()
                rest = bytes(self._auth_buf[nl + 1:])
                if state["claimed"] or not hmac.compare_digest(line, expected_auth):
                    self._quic.close(error_code=0x2, reason_phrase="unauthorized")
                    self.transmit()
                    return
                state["claimed"] = True
                self.authed = True
                self.ctrl_sid = event.stream_id
                self._quic.send_stream_data(self.ctrl_sid, b"OK\n")
                self.audio_sid = self._quic.get_next_available_stream_id(is_unidirectional=True)
                self._quic.send_stream_data(self.audio_sid, b"audio\n")
                self.video_sid = self._quic.get_next_available_stream_id(is_unidirectional=True)
                self._quic.send_stream_data(self.video_sid, b"video\n")
                self.transmit()
                state["sink"]._bind(self)
                auth_ev.set()
                if rest and ctrl_w is not None:
                    self._queue_pipe(rest)
                return
            if event.stream_id == self.ctrl_sid and event.data and ctrl_w is not None:
                self._queue_pipe(event.data)
            if event.end_stream and event.stream_id == self.ctrl_sid:
                self.closed = True
                self._close_pipe()

    def runner():
        nonlocal stop_ev
        asyncio.set_event_loop(loop)
        stop_ev = asyncio.Event()

        async def main():
            # These windows govern inbound streams. The peer grants video
            # send credit, and none of the streams use QUIC DATAGRAM frames.
            cfg = QuicConfiguration(
                alpn_protocols=["dankrelay-1"],
                is_client=False,
                max_data=16 * 1024 * 1024,
                max_stream_data=8 * 1024 * 1024,
                idle_timeout=30.0,
            )
            cfg.certificate = cert
            cfg.private_key = key
            srv = await serve("0.0.0.0", 0, configuration=cfg, create_protocol=RelayProtocol)
            sock = srv._transport.get_extra_info("socket")
            if sock is not None:
                for option in (socket.SO_SNDBUF, socket.SO_RCVBUF):
                    try:
                        sock.setsockopt(socket.SOL_SOCKET, option, 4 * 1024 * 1024)
                    except OSError:
                        pass  # Keep the OS default if tuning is unavailable.
            state["port"] = srv._transport.get_extra_info("sockname")[1]
            ready_ev.set()
            try:
                await stop_ev.wait()
            finally:
                srv.close()

        try:
            loop.run_until_complete(main())
        except Exception as exc:
            state["error"] = exc
            ready_ev.set()
        finally:
            loop.close()

    thread = threading.Thread(target=runner, daemon=True)
    thread.start()
    ready_ev.wait(timeout=2.0)
    if state["error"] or not state["port"]:
        os.close(ctrl_r)
        if ctrl_w is not None:
            os.close(ctrl_w)
        os.write(output, b"quic-fallback\n")
        return None

    sink = QuicSink(loop, ctrl_r, stop_ev, thread)
    state["sink"] = sink
    host = advertise_host()
    os.write(output, f"quic {host} {state['port']} {fp} {token}\n".encode())

    if auth_ev.wait(timeout=timeout):
        return sink
    sink.close()
    if ctrl_w is not None:
        try:
            os.close(ctrl_w)
        except OSError:
            pass
    os.write(output, b"quic-fallback\n")
    return None
