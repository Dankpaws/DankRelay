"""Windows desktop bridge. Installed as desktop.py alongside audio_win and quic_win."""
import os
import sys

if sys.platform == "win32":
    import msvcrt
    msvcrt.setmode(0, os.O_BINARY)
    msvcrt.setmode(1, os.O_BINARY)

import argparse
from collections import deque
from pathlib import Path
import queue
import socket
import threading
import time
import zlib

if __package__:
    from . import audio_win, quic_win
else:
    import audio_win, quic_win


class Bitrate:
    """Fit the encoder to the link using timestamps the viewer echoes back.

    Each image record follows a clock line. The viewer returns that stamp once
    the record has fully arrived, so the delay covers this queue, SSH and TCP.
    Delay above the quietest recent round trip means data is piling up.
    """
    TOP=60_000_000
    MAX_CAP=100_000_000
    FLOOR=4_000_000

    def __init__(self, cap=None):
        self.top=max(self.FLOOR,min(self.MAX_CAP,cap or self.TOP))
        self.rate=self.top
        self.sent=deque()  # (stamp, record bytes) still in flight
        self.base=deque(maxlen=120)  # quietest delay of each window, about 30 s
        self.window=None
        self.low=None
        self.bytes=0
        self.hold=0
        self.good=0

    def set_cap(self, cap):
        cap=max(self.FLOOR,min(self.MAX_CAP,int(cap)))
        if cap==self.top and self.rate==cap:
            return None
        self.top=cap
        self.rate=cap
        self.good=0
        return self.rate

    def record(self,stamp,size):
        if len(self.sent)<4096:
            self.sent.append((stamp,size))

    def reset_window(self,now):
        self.window=now
        self.low=None
        self.bytes=0

    def cut(self,now,limit,delay=0):
        self.rate=int(max(self.FLOOR,min(self.rate*.85,limit)))
        # Leave time for the existing backlog to drain before judging again.
        self.hold=now+min(2_000_000_000,300_000_000+5*delay)
        self.good=0
        return self.rate

    def congested(self,now):
        """The relay's own queue overflowed, with or without any echoes."""
        self.reset_window(now)
        if now<self.hold or self.rate==self.FLOOR:
            return None
        return self.cut(now,self.rate*.7)

    def echo(self,stamp,now):
        """Return a new rate when the encoder should change."""
        size=0
        while self.sent and self.sent[0][0]<=stamp:
            mark,n=self.sent.popleft()
            size+=n
            if mark==stamp:
                break
        else:
            return None  # Unknown or repeated stamp.
        if self.window is None:
            self.reset_window(now)
        self.bytes+=size
        delay=now-stamp
        self.low=delay if self.low is None else min(self.low,delay)
        elapsed=now-self.window
        if elapsed<250_000_000:
            return None
        low,rate=self.low,self.bytes*8_000_000_000/elapsed
        self.base.append(low)
        self.reset_window(now)
        waiting=low-min(self.base)
        if now<self.hold:
            return None
        if waiting>40_000_000 and self.rate>self.FLOOR:
            return self.cut(now,rate*.85,waiting)
        # Only probe upward while the current rate is really being used.
        if waiting<15_000_000 and rate>self.rate*.5 and self.rate<self.top:
            self.good+=1
            if self.good>=6:
                self.good=0
                self.rate=int(min(self.top,self.rate*1.08))
                return self.rate
        elif waiting>=15_000_000:
            self.good=0
        return None


def pack_record(header, payload):
    fields = header.split()
    if fields[1] == b"T" and len(payload) >= 4096:
        compressed = zlib.compress(payload, 1)
        if len(compressed) < len(payload):
            fields[1] = b"Z"
            fields[-1] = str(len(compressed)).encode()
            return b" ".join(fields) + b"\n" + compressed
    return header + b"\n" + payload


def _read_host(reader, post, stop):
    try:
        while not stop.is_set():
            line = reader.readline(350001)
            if not line.endswith(b"\n"):
                break
            if line.startswith(b"clip ") or line == b"clipboard-error\n":
                post("control", line)
                continue
            fields = line.split()
            if len(line) > 129 or len(fields) != 7 or fields[1] not in (b"V", b"A", b"T", b"Z"):
                break
            size = int(fields[-1])
            if not 0 < size <= 16777216:
                break
            payload = reader.read(size)
            if len(payload) != size:
                break
            post("frame", (line[:-1], payload))
    except (OSError, ValueError):
        pass
    finally:
        post("detached")


def _read_input(fd, post, stop, watch_only=False):
    pending = bytearray()
    try:
        while not stop.is_set():
            chunk = os.read(fd, 16384)
            if not chunk:
                break
            if watch_only:
                continue
            pending.extend(chunk)
            while (end := pending.find(b"\n")) >= 0:
                if end > 350000:
                    return
                post("input", bytes(pending[:end]))
                del pending[:end+1]
            if len(pending) > 350000:
                break
    except OSError:
        pass
    finally:
        post("quit")


def _read_quic(sink, post, stop):
    while not stop.is_set():
        line = sink.recv_control(.2)
        if line == b"":
            post("quit")
            return
        if line is not None:
            post("input", line.rstrip(b"\n"))


def _write_stdio(fd, outgoing, post):
    """Only this thread writes SSH records. Report completion for drain accounting."""
    try:
        while (record := outgoing.get()) is not None:
            view = memoryview(record)
            while view:
                n = os.write(fd, view)
                if not n:
                    return
                view = view[n:]
            post("written", len(record))
    except OSError:
        pass
    finally:
        post("quit")


def relay(peer, control=0, output=1, high_water=1536*1024, *, reader=None,
          audio=False, opus=False, adapt=False, sink=None):
    events = queue.Queue(maxsize=32)
    outgoing = queue.Queue()
    stop = threading.Event()
    started = False
    state = "forward"
    pending = 0
    rate = Bitrate() if adapt else None

    def post(kind, value=None):
        while not stop.is_set():
            try:
                events.put((kind, value), timeout=.1)
                return
            except queue.Full:
                continue

    def launch(target, *args):
        thread = threading.Thread(target=target, args=args, daemon=True)
        thread.start()
        return thread

    def emit(channel, record):
        nonlocal pending
        if sink:
            getattr(sink, "send_" + channel)(record)
        else:
            pending += len(record)
            outgoing.put(record)

    def backlog():
        return sink.video_queued() if sink else pending

    def tune(bps):
        if bps:
            peer.sendall(b"Q%d\n" % bps)

    def handle(line):
        nonlocal state
        if line.startswith((b"H ", b"J")):
            return
        if line.startswith(b"E"):
            if rate and len(line) <= 21 and line[1:].isdigit():
                tune(rate.echo(int(line[1:]), time.perf_counter_ns()))
        elif line.startswith(b"M"):
            if len(line) <= 21 and line[1:].isdigit():
                cap = max(Bitrate.FLOOR, min(Bitrate.MAX_CAP, int(line[1:])))
                tune(rate.set_cap(cap) if rate else cap)
        elif line == b"F":
            state = "drain"
        elif line.startswith(b"C") or len(line) < 80:
            peer.sendall(line + b"\n")

    detached = False
    writer = None
    if sink:
        if control is not None:
            launch(_read_input, control, post, stop, True)
        launch(_read_quic, sink, post, stop)
    else:
        writer = launch(_write_stdio, output, outgoing, post)
        launch(_read_input, control, post, stop)
    sound = None
    if audio:
        def packet(data):
            post("control" if data == b"audio-off\n" else "audio", data)
        sound = launch(audio_win.stream, stop, opus, packet)
    if reader is None:
        reader = peer.makefile("rb")
    launch(_read_host, reader, post, stop)

    try:
        while True:
            try:
                kind, value = events.get(timeout=.02 if sink and state == "drain" else None)
            except queue.Empty:
                kind = "poll"
            if kind == "quit":
                return
            if kind == "detached":
                detached = True
                break
            if kind == "written":
                pending -= value
            elif kind == "input":
                handle(value)
            elif kind == "control":
                emit("control", value)
            elif kind == "audio":
                if started and (sink or (state == "forward" and pending < 262144)):
                    emit("audio", value)
            elif kind == "frame" and state != "drain":
                header, payload = value
                reset = header.startswith((b"0 V ", b"0 A "))
                if reset:
                    state = "forward"
                if state == "forward":
                    stamp = time.perf_counter_ns()
                    block = pack_record(header, payload)
                    prefix = b"reset\n" if started and reset else b""
                    emit("video", prefix + b"clock %d\n" % stamp + block)
                    started = True
                    if rate:
                        rate.record(stamp, len(block))
                    # A single large IDR must not trigger an endless IDR loop.
                    if backlog() > high_water and not reset:
                        state = "drain"
                        if rate:
                            tune(rate.congested(time.perf_counter_ns()))
            if state == "drain" and not backlog():
                peer.sendall(b"S\n")
                state = "resync"
    except OSError:
        detached = True  # The daemon may close during an input write.
    finally:
        stop.set()
        if detached:
            emit("control", b"detached\n")
            if sink:
                time.sleep(.05)
        try:
            peer.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        reader.close()
        if sound:
            sound.join(timeout=.25)
        if writer:
            outgoing.put(None)
            writer.join(timeout=1)


def bridge(argv=None):
    parser = argparse.ArgumentParser()
    for flag in ("hybrid", "plasma", "audio", "opus", "adapt", "history", "av1",
                 "quic", "verify", "panel-check"):
        parser.add_argument("--" + flag, action="store_true")
    parser.add_argument("--width", type=int)
    parser.add_argument("--height", type=int)
    parser.add_argument("--host-port", type=int, default=os.getenv("DR_WIN_PORT", "47990"))
    default_token = Path(os.getenv("ProgramData", r"C:\ProgramData")) / "DankRelay" / "host.token"
    parser.add_argument("--token-file", type=Path, default=os.getenv("DR_WIN_TOKEN_FILE", default_token))
    args = parser.parse_args(argv)
    token = args.token_file.read_bytes().strip()
    if len(token) != 64 or any(c not in b"0123456789abcdefABCDEF" for c in token):
        raise ValueError("Invalid host token file")
    with socket.create_connection(("127.0.0.1", args.host_port), timeout=5) as peer:
        peer.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        with peer.makefile("rb") as reader:
            peer.sendall(b"AUTH " + token + b"\n")
            if reader.readline(4) != b"OK\n":
                raise ConnectionError("Windows host authentication failed")
            peer.settimeout(None)
            # Use the matching UDP port for the optional, narrowly scoped firewall rule.
            sink = quic_win.start(port=args.host_port) if args.quic else None
            try:
                if args.width is not None and args.height is not None:
                    peer.sendall(f"G{args.width} {args.height}\n".encode())
                if args.av1:
                    peer.sendall(b"V1\n")
                peer.sendall(b"S\n")
                relay(peer, reader=reader, audio=args.audio, opus=args.opus,
                      adapt=args.adapt, sink=sink)
            finally:
                if sink:
                    sink.close()


if __name__ == "__main__":
    try:
        bridge()
    except (OSError, ValueError) as exc:
        sys.exit(f"DankRelay: {exc}")
