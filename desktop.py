"""SSH stdio bridge and per-user headless Xwayland desktop."""
import os
import base64
from collections import deque
from contextlib import ExitStack, closing
from pathlib import Path
import secrets
import select
import selectors
from selectors import EVENT_READ, EVENT_WRITE
import socket
import struct
import subprocess as sp
import sys
import tempfile
import time
import zlib

ROOT = Path(__file__).resolve().parent
RUNTIME = Path(os.environ["XDG_RUNTIME_DIR"]) / "dankrelay"
SOCKET = str(RUNTIME / "desktop.sock")
PLASMA = "--plasma" in sys.argv
UNIT = "dankrelay-plasma" if PLASMA else "dankrelay-desktop"
if PLASMA:
    RUNTIME = Path(os.environ["XDG_RUNTIME_DIR"]) / "dankrelay-plasma"
    SOCKET = str(RUNTIME / "desktop.sock")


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
        self.in_flight=0
        self.sent=deque()  # (stamp, record bytes) still in flight
        self.base=deque(maxlen=120)  # quietest delay of each window, about 30 s
        self.window=None
        self.low=None
        self.bytes=0
        self.records=0
        self.hold=0
        self.good=0
        self.goal=0  # climb quickly up to here, slowly above
        self.raised=True  # since the last cut
        self.sprint=None  # when the last quick step was taken

    def set_cap(self, cap):
        cap=max(self.FLOOR,min(self.MAX_CAP,int(cap)))
        if cap==self.top and self.rate==cap:
            return None
        self.top=cap
        self.rate=cap
        self.good=0
        self.goal=0
        self.raised=True
        self.sprint=None
        return self.rate

    def record(self,stamp,size):
        if len(self.sent)<4096:
            self.sent.append((stamp,size))
            self.in_flight+=size

    def reset_window(self,now):
        self.window=now
        self.low=None
        self.bytes=0
        self.records=0

    def cut(self,now,limit,delay=0):
        # Further cuts before any raise belong to the same drop.
        if self.raised:
            failed=self.sprint is not None and now-self.sprint<5_000_000_000
            # The quick climb itself ran into the limit: take the rest slowly.
            self.goal=0 if failed and self.rate>=self.goal*.8 else int(self.rate*.9)
            self.raised=False
            self.sprint=None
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
            self.in_flight-=n
            size+=n
            if mark==stamp:
                break
        else:
            return None  # Unknown or repeated stamp.
        if self.window is None:
            self.reset_window(now)
        self.bytes+=size
        self.records+=1
        delay=now-stamp
        self.low=delay if self.low is None else min(self.low,delay)
        elapsed=now-self.window
        if elapsed<250_000_000:
            return None
        low,rate=self.low,self.bytes*8_000_000_000/elapsed
        self.base.append(low)
        records=self.records
        offered=rate+self.in_flight*8_000_000_000/elapsed
        self.reset_window(now)
        waiting=low-min(self.base)
        if now<self.hold:
            return None
        if waiting>40_000_000 and self.rate>self.FLOOR:
            # What arrived shows the link's limit only if enough was sent to fill it.
            return self.cut(now,rate*.85 if offered>self.rate*.5 else self.rate*.7,waiting)
        # Only probe upward while pictures are really moving. A rate that held
        # before needs less proof than a new one.
        quick=self.rate<self.goal
        moving=records>=5 and rate>self.rate*(.1 if quick else .25)
        if waiting<15_000_000 and moving and self.rate<self.top:
            self.good+=1
            if self.good>=(2 if quick else 6):
                self.good=0
                self.raised=True
                if quick:
                    self.sprint=now
                    self.rate=int(min(self.top,self.goal,self.rate*1.25))
                else:
                    self.rate=int(min(self.top,self.rate*1.08))
                return self.rate
        elif waiting>=15_000_000:
            self.good=0
        return None


_READ_SIZE = 256 * 1024
_SILENCE_1920 = bytes(1920)


def _tune_socket(peer):
    for option in (socket.SO_SNDBUF, socket.SO_RCVBUF):
        try:
            peer.setsockopt(socket.SOL_SOCKET, option, 2 * 1024 * 1024)
        except OSError:
            pass


class _Buffer:
    """Count only unread bytes for backpressure, including during final flush."""
    def __init__(self):
        self.data = bytearray()
        self.pos = 0

    def __len__(self):
        return len(self.data) - self.pos

    def extend(self, data):
        self.data.extend(data)

    def clear(self):
        self.data.clear()
        self.pos = 0

    def consume(self, count):
        self.pos += count
        if self.pos == len(self.data):
            self.clear()
        elif self.pos >= _READ_SIZE and self.pos * 2 >= len(self.data):
            # Move at most as many bytes as we consumed since the last compaction.
            del self.data[:self.pos]
            self.pos = 0

    def lines(self):
        while (end := self.data.find(b"\n", self.pos)) >= 0:
            line = bytes(self.data[self.pos:end])
            self.consume(end + 1 - self.pos)
            yield line

    def write(self, fd):
        with memoryview(self.data)[self.pos:] as unread:
            written = os.write(fd, unread)
        self.consume(written)


def _record_parts(header, payload):
    if len(payload) >= 4096 and (fields := header.split())[1] == b"T":
        compressed = zlib.compress(payload, 1)
        if len(compressed) < len(payload):
            fields[1] = b"Z"
            fields[-1] = str(len(compressed)).encode()
            return b" ".join(fields), compressed
    return header, payload


def pack_record(header, payload):
    header, payload = _record_parts(header, payload)
    return b"".join((header, b"\n", payload))


def copy_text(encoded, runtime):
    """Publish only to the private nested Wayland display, never the host seat."""
    try:
        display, = [p for p in runtime.glob("*/dr-inner") if p.is_socket()]
        text = base64.b64decode(encoded, validate=True)
        if not text or len(text)>262144 or b"\0" in text:
            return False
        text.decode("utf-8")
        sp.run(["/usr/bin/wl-copy","--sensitive","--type","text/plain;charset=utf-8"],
               env=dict(XDG_RUNTIME_DIR=str(display.parent),WAYLAND_DISPLAY="dr-inner",
                        LANG="C.UTF-8",PATH="/usr/bin:/bin"),
               input=text,stdout=sp.DEVNULL,stderr=sp.DEVNULL,timeout=2,check=True)
        return True
    except (ValueError,OSError,sp.SubprocessError):
        return False


class OpusEncoder:
    """Encode 10 ms stereo 48 kHz s16le PCM blocks into low-delay 128 kbps Opus."""
    def __init__(self):
        import av
        self.frame = av.AudioFrame(format="s16", layout="stereo", samples=480)
        self.frame.sample_rate = 48000
        self.codec = av.CodecContext.create("libopus", "w")
        self.codec.sample_rate = 48000
        self.codec.layout = "stereo"
        self.codec.format = "s16"
        self.codec.bit_rate = 128000
        self.codec.options = {"frame_duration": "10", "application": "lowdelay", "vbr": "off"}
        self.codec.open()
        self.pts = 0

    def encode(self, pcm_bytes):
        frame = self.frame
        frame.planes[0].update(pcm_bytes)
        frame.pts = self.pts
        self.pts += 480
        packets = self.codec.encode(frame)
        return bytes(packets[0]) if packets else b""


def watch_clipboard(runtime):
    """Stream text copies from the private nested Wayland display back to the viewer."""
    try:
        display, = [p for p in runtime.glob("*/dr-inner") if p.is_socket()]
    except ValueError:
        return None
    script = (
        "import base64,sys;"
        "d=sys.stdin.buffer.read(262145);"
        "d and len(d)<=262144 and b'\\0' not in d and d.decode('utf-8') and "
        "(sys.stdout.buffer.write(b'clip '+base64.b64encode(d)+b'\\n'),sys.stdout.buffer.flush())"
    )
    try:
        return sp.Popen(
            ["/usr/bin/wl-paste", "--no-newline", "--type", "text/plain;charset=utf-8",
             "--watch", "/usr/bin/python3", "-c", script],
            env=dict(XDG_RUNTIME_DIR=str(display.parent), WAYLAND_DISPLAY="dr-inner",
                     LANG="C.UTF-8", PATH="/usr/bin:/bin"),
            stdin=sp.DEVNULL, stdout=sp.PIPE, stderr=sp.DEVNULL, bufsize=0)
    except OSError:
        return None


class _Selector:
    """Keep registrations across wakeups, including partial writes."""
    def __init__(self):
        self.selector=selectors.DefaultSelector()
        self.masks={}

    def watch(self,file,mask):
        previous=self.masks.get(file,0)
        if mask==previous:
            return
        if not mask:
            self.selector.unregister(file)
            del self.masks[file]
            return
        if previous:
            self.selector.modify(file,mask)
        else:
            try:
                self.selector.register(file,mask)
            except PermissionError:
                # Linux epoll rejects regular files (e.g. redirected stdio).
                self.selector.close()
                self.selector=selectors.PollSelector()
                for other,events in self.masks.items():
                    self.selector.register(other,events)
                self.selector.register(file,mask)
        self.masks[file]=mask

    def select(self,timeout):
        return {key.fileobj:mask for key,mask in self.selector.select(timeout)}

    def close(self):
        self.selector.close()


def relay(peer, control=0, output=1, high_water=1536*1024, check=None, audio=None, measure=False, opus=False, sink=None, ssh_watch=None, clipboard=None):
    mouse=PlasmaMouse(peer) if PLASMA else None
    queue=_Buffer()  # Whole records, except what was already written.
    pad_box=[None]
    try:
        with closing(_Selector()) as selector:
            return _relay(selector,peer,control,output,high_water,check,audio,measure,mouse,queue,opus,sink,ssh_watch,clipboard,pad_box)
    except ConnectionError:
        # The desktop ended or another viewer took over. Tell this one not to
        # reconnect. Give up quickly if its own link is dead.
        if sink:
            sink.send_control(b"detached\n")
            time.sleep(.05)
        else:
            farewell(output,queue)
    finally:
        if pad_box[0]:
            pad_box[0].close()
        if mouse:
            try:
                mouse.release()
            except OSError:
                pass


def farewell(output,queue):
    queue.extend(b"detached\n")
    deadline=time.monotonic()+1
    try:
        while queue and select.select([],[output],[],max(0,deadline-time.monotonic()))[1]:
            try:
                queue.write(output)
            except BlockingIOError:
                pass
    except OSError:
        pass


class PlasmaMouse:
    """Nested KWin forwards relative motion only while its pointer grab is on."""
    toggle=b"K97 1\nK97 0\n"

    def __init__(self,peer):
        self.peer=peer
        self.grabbed=False

    def release(self):
        if self.grabbed:
            self.peer.sendall(self.toggle)
            self.grabbed=False

    def send(self,line):
        if line.startswith(b"R") and not self.grabbed:
            self.peer.sendall(self.toggle)
            self.grabbed=True
            # KWin requests the Wayland lock asynchronously. Allow one
            # round trip on entry only, before forwarding the first delta.
            time.sleep(.005)
        elif line==b"U" or line.startswith(b"A"):
            self.release()
        self.peer.sendall(line+b"\n")


def _relay(selector,peer,control,output,high_water,check,audio,measure,mouse,queue,opus=False,sink=None,ssh_watch=None,clipboard=None,pad_box=None):
    """Keep reading the desktop when the SSH writer stalls. Never split a record."""
    if not sink:
        os.set_blocking(output, False)
    buf = _Buffer()
    state = "forward"
    inputs = _Buffer()
    pcm=_Buffer()
    clip_buf=_Buffer()
    clip_fd=clipboard.stdout if clipboard else None
    last_mac_clip=None
    last_mac_clip_at=0
    gamepad=None
    gamepad_missing=False
    sound=audio.stdout if audio else None
    audio_enc=None
    if sound and opus:
        try:
            audio_enc=OpusEncoder()
        except Exception:
            audio_enc=None
    opus_tail=0
    started=False
    key_time=None
    stats=[0,0,0]
    if PLASMA and "--history" in sys.argv:
        import history
        try:
            history.ensure()
        except (OSError,sp.SubprocessError):
            pass
    else:
        history=None
    def emit_ctrl(data):
        if sink:
            sink.send_control(data)
        else:
            queue.extend(data)
    def emit_audio(data):
        if sink:
            sink.send_audio(data)
        else:
            queue.extend(data)
    emit_video = sink.send_video if sink else queue.extend
    if audio is False:
        emit_ctrl(b"audio-off\n")
    rate=Bitrate() if "--adapt" in sys.argv else None
    settle_held=0
    def tune(bps):
        if bps:
            peer.sendall(b"Q%d\n"%bps)
    for file in (control,peer,sound,clip_fd,ssh_watch):
        if file is not None:
            selector.watch(file,EVENT_READ)
    while True:
        if not sink:
            selector.watch(output,EVENT_WRITE if queue else 0)
        events=selector.select(.05 if sink and state=="drain" else None)
        if ssh_watch is not None and ssh_watch in events:
            if not os.read(ssh_watch, 1024):
                return
        if clip_fd and clip_fd in events:
            chunk=os.read(clip_fd.fileno(), 65536)
            if not chunk:
                selector.watch(clip_fd,0)
                clip_fd=None
            else:
                clip_buf.extend(chunk)
                for cline in clip_buf.lines():
                    if cline.startswith(b"clip ") and len(cline) < 350000:
                        now_ns = time.monotonic_ns()
                        if last_mac_clip is not None and now_ns - last_mac_clip_at < 5_000_000_000 and cline[5:] == last_mac_clip:
                            last_mac_clip = None
                        else:
                            emit_ctrl(cline + b"\n")
                if len(clip_buf) > 360000:
                    clip_buf.clear()
        if control in events:
            raw = os.read(control,4096)
            if not raw:
                return
            inputs.extend(raw)
            # Do not inject a resync command in the middle of an input event.
            for line in inputs.lines():
                if line.startswith(b"H "):
                    if history:
                        history.publish(line[2:],stats)
                elif line.startswith(b"E"):
                    if rate and line[1:].isdigit():
                        tune(rate.echo(int(line[1:]),time.monotonic_ns()))
                elif line.startswith(b"M"):
                    if line[1:].isdigit():
                        cap=max(Bitrate.FLOOR,min(Bitrate.MAX_CAP,int(line[1:])))
                        tune(rate.set_cap(cap) if rate else cap)
                elif line.startswith(b"J"):
                    if gamepad is None and not gamepad_missing:
                        try:
                            import gamepad_host
                            gamepad=gamepad_host.VirtualGamepad()
                            if pad_box is not None:
                                pad_box[0]=gamepad
                        except ImportError:
                            gamepad_missing=True
                    if gamepad is not None:
                        gamepad.handle(line)
                elif line.startswith(b"P") and len(line.split()) == 3:
                    if check:
                        check.report(line)
                elif line==b"F":
                    if state=="forward":
                        stats[1]+=1
                        state="drain"
                elif line.startswith(b"C"):
                    if PLASMA and copy_text(line[1:],RUNTIME):
                        last_mac_clip=line[1:]
                        last_mac_clip_at=time.monotonic_ns()
                        peer.sendall(b"K47 1\nK47 0\n")
                    else:
                        emit_ctrl(b"clipboard-error\n")
                elif len(line)<80:
                    if measure and line==b"K17 1":
                        key_time=time.monotonic_ns()
                    if check and line in (b"B0 1",b"B0 0",b"U"):
                        check.drag=line==b"B0 1"
                    if mouse:
                        mouse.send(line)
                    else:
                        peer.sendall(line+b"\n")
            if len(inputs)>350000:
                raise ValueError("invalid input record")
        if events.get(output,0)&EVENT_WRITE:
            try:
                queue.write(output)
            except BlockingIOError:
                pass
        if sound and sound in events:
            chunk=os.read(sound.fileno(),16384)
            if not chunk:
                selector.watch(sound,0)
                sound=None
                emit_ctrl(b"audio-off\n")
            pcm.extend(chunk)
            while len(pcm)>=1920:
                stamp=time.monotonic_ns()-(len(pcm)-1920)*1_000_000_000//192000
                if started and (sink or (state=="forward" and len(queue)<262144)):
                    active=not pcm.data.startswith(_SILENCE_1920, pcm.pos)
                    if audio_enc:
                        if active:
                            opus_tail=5
                        if active or opus_tail>0:
                            if not active:
                                opus_tail-=1
                            with memoryview(pcm.data)[pcm.pos:pcm.pos+1920] as block:
                                encoded=audio_enc.encode(block)
                            if encoded:
                                emit_audio(f"opus {stamp} {len(encoded)}\n".encode()+encoded)
                        else:
                            emit_audio(f"opus {stamp} 0\n".encode())
                    elif active:
                        with memoryview(pcm.data)[pcm.pos:pcm.pos+1920] as block:
                            emit_audio(f"pcm {stamp} 1920\n".encode()+block)
                    else:
                        emit_audio(f"pcm {stamp} 0\n".encode())
                elif started:
                    stats[0]+=1
                pcm.consume(1920)
        if peer in events:
            raw = peer.recv(_READ_SIZE)
            if not raw:
                raise ConnectionAbortedError
            buf.extend(raw)
            while (end := buf.data.find(b"\n", buf.pos)) >= 0:
                header = bytes(buf.data[buf.pos:end])
                size = int(header.split()[-1])
                if not 0 < size <= 16777216:
                    raise ValueError("invalid frame length")
                length = end+1+size
                if len(buf.data)<length:
                    break
                if (header.startswith(b"0 V ") or header.startswith(b"0 A ")) and state!="drain":
                    # Also covers a host that restarted its own encoder or switched codec.
                    if started:
                        emit_video(b"reset\n")
                    state="forward"
                if state=="forward":
                    started=True
                    stamp=time.monotonic_ns()
                    prefix=f"clock {stamp}\n".encode() if audio or rate else b""
                    with memoryview(buf.data)[end+1:length] as payload:
                        if check:
                            check.frame(header,payload)
                        line,body=_record_parts(header,payload)
                        if measure and key_time:
                            prefix+=f"measure {time.monotonic_ns()-key_time}\n".encode()
                            key_time=None
                        block_size=len(line)+1+len(body)
                        if sink:
                            sink.send_video(b"".join((prefix,line,b"\n",body)))
                        else:
                            if prefix:
                                queue.extend(prefix)
                            if body is payload:
                                # The original header and payload are already contiguous.
                                queue.extend(memoryview(buf.data)[buf.pos:length])
                            else:
                                queue.extend(line+b"\n")
                                queue.extend(body)
                    if rate:
                        rate.record(stamp,block_size)
                    backlog=sink.video_queued() if sink else len(queue)
                    prior_backlog=max(0, backlog-block_size)
                    # Earlier records are still waiting: ask the host to pause
                    # its lossless cleanup. Older hosts ignore this.
                    if prior_backlog>196608 and stamp-settle_held>100_000_000:
                        settle_held=stamp
                        peer.sendall(b"N\n")
                    # Distinguish accumulated backlog from an isolated oversized
                    # keyframe so large IDRs do not cause a repeated resync loop.
                    if prior_backlog>high_water or (backlog>high_water and not header.startswith((b"0 V ",b"0 A "))):
                        stats[2]+=1
                        state="drain"
                        if rate:
                            tune(rate.congested(time.monotonic_ns()))
                buf.consume(length-buf.pos)
        if state=="drain" and ((sink and sink.video_queued()==0) or (not sink and not queue)):
            # Y forces a new IDR without releasing held keys/buttons.
            peer.sendall(b"Y\n")
            state="resync"


def _arg_int(flag, default, lo, hi):
    if flag in sys.argv:
        i = sys.argv.index(flag)
        if i + 1 < len(sys.argv):
            try:
                return max(lo, min(hi, int(sys.argv[i + 1]))) & ~15
            except ValueError:
                pass
    return default


def _stop_proc(p, timeout=2):
    if not p:
        return
    try:
        if p.poll() is None:
            p.terminate()
            p.wait(timeout=timeout)
    except sp.TimeoutExpired:
        p.kill()
        p.wait(timeout=1)
    except OSError:
        pass


def bridge():
    peer = socket.socket(socket.AF_UNIX)
    _tune_socket(peer)
    w = _arg_int("--width", 3440, 640, 7680)
    h = _arg_int("--height", 1440, 480, 4320)
    for attempt in range(150):
        try:
            peer.connect(SOCKET)
            break
        except (FileNotFoundError, ConnectionRefusedError):
            if not attempt:
                sp.run(["systemd-run", "--user", "--quiet", "--collect", "--unit", UNIT,
                        "--property=TimeoutStopSec=5", "/usr/bin/dbus-run-session", "--",
                        "/usr/bin/python3", str(ROOT/"desktop.py"), "--host",
                        "--width", str(w), "--height", str(h)] +
                       (["--plasma"] if PLASMA else []) +
                       (["--av1"] if "--av1" in sys.argv else []), check=False)
            time.sleep(.1)
    else:
        raise RuntimeError("Desktop did not start")
    if "--hybrid" in sys.argv:
        sink=None
        if "--quic" in sys.argv:
            try:
                import quic_host
                sink=quic_host.start()
            except ImportError:
                os.write(1, b"quic-fallback\n")
        try:
            ctrl=sink.control_fd if sink else 0
            watch=0 if sink else None
            clip=watch_clipboard(RUNTIME) if PLASMA else None
            try:
                if PLASMA and "--audio" in sys.argv:
                    import audio_host
                    reader=False
                    try:
                        display,=[p for p in RUNTIME.glob("*/dr-inner") if p.is_socket()]
                        audio_host.ensure(display.parent)
                        reader=audio_host.capture(display.parent)
                    except (OSError,ValueError,RuntimeError,sp.SubprocessError):
                        pass
                    try:
                        return relay(peer,control=ctrl,audio=reader,opus="--opus" in sys.argv,sink=sink,ssh_watch=watch,clipboard=clip)
                    finally:
                        _stop_proc(reader)
                if PLASMA and "--panel-check" in sys.argv:
                    from panel_check import PanelCheck
                    check=PanelCheck(RUNTIME)
                    try:
                        return relay(peer,control=ctrl,check=check,sink=sink,ssh_watch=watch,clipboard=clip)
                    finally:
                        peer.close()
                        check.close()
                return relay(peer,control=ctrl,sink=sink,ssh_watch=watch,clipboard=clip)
            finally:
                _stop_proc(clip)
        finally:
            if sink:
                sink.close()
    while True:
        for fd in select.select([0, peer], [], [])[0]:
            if fd == 0:
                data = os.read(0, 4096)
                if not data:
                    return
                peer.sendall(data)
            else:
                data = peer.recv(_READ_SIZE)
                if not data:
                    return
                sys.stdout.buffer.write(data)
                sys.stdout.buffer.flush()


def serve(listener, host, children):
    with ExitStack() as viewer, closing(_Selector()) as selector:
        return _serve(listener,host,children,viewer,selector)


def _serve(listener,host,children,viewer,selector):
    # Drain even while disconnected; each new connection starts with a fresh IDR.
    os.set_blocking(host.stdin.fileno(), False)
    peer = None
    ready = False
    pending = _Buffer()
    to_host = _Buffer()
    records = _Buffer()
    tail = b""
    grabbed = False
    def queue_host(data):
        if len(to_host) + len(data) <= 262144:
            to_host.extend(data)
    def detach():
        # A bridge that died cannot undo its KWin pointer grab, and the next
        # one would then toggle it the wrong way.
        queue_host(b"\n"+(PlasmaMouse.toggle if PLASMA and grabbed else b"")+b"D\n")
    selector.watch(listener,EVENT_READ)
    next_poll=0
    while True:
        now=time.monotonic()
        if now>=next_poll:
            if any(p.poll() is not None for p in children):
                return
            next_poll=now+.25
        selector.watch(host.stdout,EVENT_READ if len(pending)<2*1024*1024 else 0)
        selector.watch(host.stdin,EVENT_WRITE if to_host else 0)
        if peer:
            selector.watch(peer,EVENT_READ|EVENT_WRITE if pending else EVENT_READ)
        events=selector.select(next_poll-now)
        if not events:
            next_poll=0
            continue
        if host.stdin in events:
            try:
                to_host.write(host.stdin.fileno())
            except BlockingIOError:
                pass
            except OSError:
                break
        if listener in events:
            new,_ = listener.accept()
            if peer:
                selector.watch(peer,0)
            viewer.close()
            viewer.enter_context(new)
            if peer:
                # Newest wins. After sleep or a network drop the old SSH
                # session can linger for minutes with nobody watching.
                pending.clear()
                detach()
            peer = new
            _tune_socket(peer)
            tail,grabbed = b"",False
            peer.setblocking(False)
            ready = False
            queue_host(b"S\n")
        if host.stdout in events:
            chunk = os.read(host.stdout.fileno(),_READ_SIZE)
            if not chunk:
                for child in children:
                    child.poll()
                break
            records.extend(chunk)
            while (end := records.data.find(b"\n", records.pos)) >= 0:
                line = records.data[records.pos:end]
                if line == b"reset":
                    ready = True
                    records.consume(end+1-records.pos)
                    continue
                if line == b"complete":
                    return
                count = end+1+int(line.split()[-1])
                if len(records.data)<count:
                    break
                if peer and ready:
                    pending.extend(memoryview(records.data)[records.pos:count])
                records.consume(count-records.pos)
        try:
            if events.get(peer,0)&EVENT_READ:
                data = peer.recv(4096)
                if not data:
                    raise ConnectionError()
                queue_host(data)
                seen = tail+data
                grabbed ^= seen.count(PlasmaMouse.toggle)%2==1
                # Keep only bytes that could begin a toggle split across reads.
                tail = seen[seen.rfind(PlasmaMouse.toggle)+len(PlasmaMouse.toggle):] \
                    if PlasmaMouse.toggle in seen else seen
                tail = tail[1-len(PlasmaMouse.toggle):]
            if events.get(peer,0)&EVENT_WRITE:
                with memoryview(pending.data)[pending.pos:] as unread:
                    written = peer.send(unread)
                pending.consume(written)
        except BlockingIOError:
            pass
        except ConnectionError:
            selector.watch(peer,0)
            viewer.close()
            peer = None
            pending.clear()
            detach()


def dolphin_launcher(profile):
    """Keep Qt's xcb override local to Dolphin and preserve user launchers."""
    name="org.kde.dolphin.desktop"
    source=Path("/usr/share/applications")/name
    target=profile/"data/applications"/name
    if not source.is_file() or target.exists():
        return
    entry=source.read_text()
    if "\nExec=dolphin %u\n" not in entry:
        return
    entry=entry.replace("\nExec=dolphin %u\n",
                        "\nExec=dolphin -platform xcb --new-window %u\nX-DankRelay-Xwayland=true\n",1)
    target.parent.mkdir(parents=True,exist_ok=True)
    with target.open("x") as out:
        out.write(entry)


def start(tmp, children, test=False, audit=None):
    def launch(args, env, **kw):
        p = sp.Popen(args, env=env, **kw)
        children.append(p)
        return p
    w = _arg_int("--width", 3440, 640, 7680)
    h = _arg_int("--height", 1440, 480, 4320)
    env = dict(HOME=tmp, XDG_RUNTIME_DIR=tmp, WAYLAND_DISPLAY="dankrelay-test",
               LANG="C.UTF-8", PATH="/usr/bin:/bin", LD_LIBRARY_PATH=str(ROOT/"lib64"),
               DR_WIDTH=str(w), DR_HEIGHT=str(h))
    if "--av1" in sys.argv or os.environ.get("DR_CODEC")=="av1":
        env["DR_CODEC"]="av1"
    if os.environ.get("DR_AV1_8BIT"):
        env["DR_AV1_8BIT"]=os.environ["DR_AV1_8BIT"]
    if os.environ.get("DR_SETTLE")=="0" or (test and "--baseline" in sys.argv):
        env["DR_SETTLE"]="0"
    if os.environ.get("DR_TILE_ZLIB")=="0":
        env["DR_TILE_ZLIB"]="0"
    # Apps and the encoder follow the compositor's card.
    if os.environ.get("DR_RENDER_NODE"):
        env["DR_RENDER_NODE"]=os.environ["DR_RENDER_NODE"]
    if PLASMA:
        env["DR_PLASMA"]="1"
        if os.environ.get("DR_SPARSE","1")=="1":
            env["DR_SPARSE"]="1"
        if test and "--baseline" in sys.argv:
            env["DR_BASELINE"]="1"
    if audit is not None:
        assert test and PLASMA
        env["DR_FRAME_AUDIT"]="1"
    host = launch([ROOT/"terminal"], dict(env,DR_INTERACTIVE="1"), stdin=sp.PIPE,
                  stdout=sp.PIPE if audit is None else sp.DEVNULL,
                  stderr=sp.DEVNULL if audit is None else audit,bufsize=0)
    deadline = time.monotonic()+8
    while not Path(tmp,"dankrelay-test").is_socket():
        if host.poll() is not None or time.monotonic()>deadline:
            raise RuntimeError("compositor startup failed")
        time.sleep(.02)
    if PLASMA:
        home=Path(tmp) if test else Path.home()
        profile=home/".local/share/dankrelay/plasma-profile"
        config=profile/"config"
        config.mkdir(parents=True,exist_ok=True,mode=0o700)
        dolphin_launcher(profile)
        defaults={
            "kded5rc":"[Module-bluedevil]\nautoload=false\n",
            "kdeglobals":"[KDE]\nLookAndFeelPackage=org.kde.breezedark.desktop\n[KDE Action Restrictions]\nlogout=false\nlock_screen=false\nstart_new_session=false\n",
            "kscreenlockerrc":"[Daemon]\nAutolock=false\nLockOnResume=false\n",
            "user-dirs.dirs":'XDG_DESKTOP_DIR="$HOME/.local/share/dankrelay/plasma-profile/Desktop"\n',
        }
        (profile/"Desktop").mkdir(exist_ok=True)
        for name, contents in defaults.items():
            if not (config/name).exists():
                (config/name).write_text(contents)
        app=dict(HOME=str(home),USER=os.environ["USER"],LOGNAME=os.environ["USER"],
                 XDG_RUNTIME_DIR=tmp,WAYLAND_DISPLAY="dankrelay-test",LANG="C.UTF-8",
                 PATH="/usr/local/bin:/usr/bin:/bin",XDG_SESSION_TYPE="wayland",
                 XDG_CURRENT_DESKTOP="KDE",KDE_FULL_SESSION="true",KDE_SESSION_VERSION="6",
                 XDG_CONFIG_HOME=str(config),XDG_CACHE_HOME=str(profile/"cache"),
                 XDG_STATE_HOME=str(profile/"state"),XDG_DATA_HOME=str(profile/"data"),
                 DBUS_SESSION_BUS_ADDRESS=os.environ["DBUS_SESSION_BUS_ADDRESS"],
                 KWIN_USE_OVERLAYS="0",KWIN_DISABLE_VULKAN="1",KWIN_DRM_NO_DIRECT_SCANOUT="1")
        if test:
            app["DR_PLASMA_TEST"]="1"
        else:
            import audio_host
            try:
                audio_host.ensure(Path(tmp))
            except (RuntimeError,OSError,sp.SubprocessError):
                pass
        launch(["kwin_wayland","--wayland-display","dankrelay-test","--socket","dr-inner",
                "--width",str(w),"--height",str(h),"--xwayland","--exit-with-session",
                str(ROOT/"plasma-session")],app,stdout=sp.DEVNULL if not test else None)
        return host,app
    # Session-only MIT-MAGIC-COOKIE-1 in anonymous memory. Never change ~/.Xauthority.
    auth = os.memfd_create("Xauthority")
    os.write(auth,struct.pack(">HHHH",65535,0,0,18)+b"MIT-MAGIC-COOKIE-1"+
             struct.pack(">H",16)+secrets.token_bytes(16))
    authority = f"/proc/{os.getpid()}/fd/{auth}"
    read,write=os.pipe()
    launch(["Xwayland","-displayfd",str(write),"-auth",authority,"-nolisten","tcp",
            "-geometry",f"{w}x{h}","-glamor","gl","-noreset"],env,pass_fds=(write,))
    os.close(write)
    if not select.select([read],[],[],8)[0]:
        raise RuntimeError("Xwayland did not start")
    number=int(os.read(read,32))
    os.close(read)
    app = dict(HOME=tmp if test else str(Path.home()),XDG_RUNTIME_DIR=tmp,
               DISPLAY=f":{number}",XAUTHORITY=authority,PATH="/usr/local/bin:/usr/bin:/bin",
               LANG="C.UTF-8",XDG_SESSION_TYPE="x11",QT_QPA_PLATFORM="xcb",
               DBUS_SESSION_BUS_ADDRESS=os.environ["DBUS_SESSION_BUS_ADDRESS"])
    if not test:
        app["XDG_RUNTIME_DIR"]=os.environ["XDG_RUNTIME_DIR"]
    launch([ROOT/"icewm"],dict(app,ICEWM_PRIVCFG=str(ROOT/"ice"),LD_LIBRARY_PATH=str(ROOT/"lib64")))
    if not test:
        launch([ROOT/"alacritty"],app)
        children.pop()  # Closing a terminal must not end the desktop.
    return host,app


def main():
    RUNTIME.mkdir(mode=0o700,exist_ok=True)
    with tempfile.TemporaryDirectory(dir=RUNTIME) as tmp, socket.socket(socket.AF_UNIX) as listener:
        children=[]
        try:
            host,_=start(tmp,children)
            Path(SOCKET).unlink(missing_ok=True)
            listener.bind(SOCKET)
            listener.listen(1)
            serve(listener,host,children)
        finally:
            Path(SOCKET).unlink(missing_ok=True)
            for p in reversed(children):
                if p.poll() is None:
                    p.terminate()


def motion(with_audio=False):
    """Stream a bounded Vulkan workload on an isolated display."""
    import threading
    with tempfile.TemporaryDirectory() as tmp:
        children=[]
        try:
            host,env=start(tmp,children,True)
            host.stdin.write(b"S\n")
            if host.stdout.readline()!=b"reset\n":
                raise RuntimeError("missing start marker")
            def finish():
                cube=sp.Popen(["vkcube","--wsi","xcb","--width","3440","--height","1440",
                               "--c","360"],env=env,stdout=sp.DEVNULL,stderr=sp.DEVNULL)
                children.append(cube)
                try:
                    cube.wait(timeout=18)
                finally:
                    host.stdin.close()
            thread=threading.Thread(target=finish,daemon=True)
            thread.start()
            if with_audio:
                # Isolated silent PCM fixture exercises full-sized 10 ms
                # packets without playing anything from the user's desktop.
                audio_due=time.monotonic_ns()
                while line:=host.stdout.readline():
                    if line==b"complete\n":
                        sys.stdout.buffer.write(line)
                        break
                    size=int(line.split()[-1])
                    block=bytearray()
                    while len(block)<size:
                        data=host.stdout.read(size-len(block))
                        if not data:
                            raise RuntimeError("Truncated motion frame")
                        block.extend(data)
                    now=time.monotonic_ns()
                    while audio_due<=now:
                        sys.stdout.buffer.write(f"pcm {audio_due} 1920\n".encode()+bytes(1920))
                        audio_due+=10000000
                    sys.stdout.buffer.write(f"clock {now}\n".encode()+line+block)
                    sys.stdout.buffer.flush()
            else:
                while chunk:=host.stdout.read(65536):
                    sys.stdout.buffer.write(chunk)
                    sys.stdout.buffer.flush()
            thread.join(timeout=2)
            if host.wait(timeout=3) or children[-1].poll()!=0:
                raise RuntimeError("Vulkan workload failed")
        finally:
            for p in reversed(children):
                if p.poll() is None:
                    p.terminate()


if __name__=="__main__":
    if "--host" in sys.argv:
        main()
    elif sys.argv[1:]==["--motion"]:
        motion()
    elif sys.argv[1:]==["--av-test"]:
        ROOT=ROOT.parent/"desktop1"
        motion(True)
    else:
        bridge()
