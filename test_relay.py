import os
import select
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import zlib
from collections import deque
import history
from concurrent.futures import ThreadPoolExecutor
from unittest.mock import patch
from types import SimpleNamespace

import desktop
from desktop import Bitrate, pack_record, relay


class RelayTest(unittest.TestCase):
    def test_numeric_history(self):
        row=history.parse(b"1000 60 1 7500000 60 16000 17000 20000 42000 51000 56000 1 2 3 4")
        self.assertEqual((row["video_fps"],row["image_mbps"]),(60,60))
        self.assertEqual((row["mac_audio_drops"],row["bridge_audio_drops"],
                          row["refreshes"],row["recoveries"]),(1,2,3,4))
        self.assertIsNone(history.parse(b"1000 0 0 0 0 -1 -1 -1 -1 -1 -1 0 0 0 0")["mac_p50_us"])
        self.assertIsNone(history.parse(b"K17 1"))
        self.assertIsNone(history.parse(b"0 "*15))
        rows=deque([(0,None),(1,None),(1799,None)])
        history.expire(rows,1800)
        self.assertEqual(len(rows),2)
        history.expire(rows,3599)
        self.assertFalse(rows)

    @patch("desktop.PLASMA",True)
    @patch("sys.argv",["desktop.py","--plasma","--history"])
    @patch("history.ensure")
    @patch("history.publish")
    def test_history_does_not_reach_game(self,publish,ensure):
        server,peer=socket.socketpair()
        server.settimeout(3)
        r,w=os.pipe()
        ctrl,keys=os.pipe()
        for fd in (r,w,ctrl):
            self.addCleanup(os.close,fd)
        fields=b"1000 60 0 10000 55 15000 22000 24000 30000 32000 34000 0"
        with server,peer,ThreadPoolExecutor(1) as pool:
            task=pool.submit(relay,peer,ctrl,w)
            with os.fdopen(keys,"wb") as stream:
                stream.write(b"H "+fields+b"\nK17 1\n")
            task.result(timeout=3)
            peer.shutdown(socket.SHUT_WR)
            with server.makefile("rb") as data:
                self.assertEqual(data.read(),b"K17 1\n")
        publish.assert_called_once_with(fields,[0,0,0])

    @patch("desktop.PLASMA",True)
    def test_game_disconnect(self):
        server,peer=socket.socketpair()
        server.settimeout(3)
        r,w=os.pipe()
        ctrl,keys=os.pipe()
        for fd in (r,w,ctrl):
            self.addCleanup(os.close,fd)
        with server,peer,ThreadPoolExecutor(1) as pool:
            task=pool.submit(relay,peer,ctrl,w)
            with os.fdopen(keys,"wb") as stream:
                stream.write(b"R3 1\nR4 2\nU\nA50 10\nR1 2\n")
            task.result(timeout=3)
            peer.shutdown(socket.SHUT_WR)
            toggle=b"K97 1\nK97 0\n"
            with server.makefile("rb") as data:
                self.assertEqual(data.read(),toggle+b"R3 1\nR4 2\n"+toggle+
                                 b"U\nA50 10\n"+toggle+b"R1 2\n"+toggle)

    def test_audio_interleaving(self):
        server,peer=socket.socketpair()
        server.settimeout(3)
        r,w=os.pipe()
        ctrl,keys=os.pipe()
        sound,pcm=os.pipe()
        for fd in [r,w,ctrl,keys,pcm]:
            self.addCleanup(os.close,fd)
        with server,peer,os.fdopen(sound,"rb",buffering=0) as capture,ThreadPoolExecutor(1) as pool:
            worker=pool.submit(relay,peer,ctrl,w,audio=SimpleNamespace(stdout=capture))
            try:
                with os.fdopen(os.dup(r),"rb") as stream:
                    frame=b"0 V 0 0 3440 1440 4\nbase"
                    server.sendall(frame)
                    self.assertTrue(stream.readline().startswith(b"clock "))
                    self.assertEqual(stream.read(len(frame)),frame)
                    server.sendall(b"1 T 0 0 1 1 4\nab")
                    os.write(pcm,bytes(1920))
                    tag,t,n=stream.readline().split()
                    self.assertEqual((tag,n),(b"pcm",b"0"))
                    server.sendall(b"cd")
                    self.assertTrue(stream.readline().startswith(b"clock "))
                    self.assertEqual(stream.readline(),b"1 T 0 0 1 1 4\n")
                    self.assertEqual(stream.read(4),b"abcd")
                    os.write(keys,b"K17 1\n")
                    self.assertEqual(server.recv(6),b"K17 1\n")
            finally:
                server.shutdown(socket.SHUT_RDWR)
                worker.result(timeout=3)

    @patch("desktop.PLASMA",True)
    @patch("desktop.copy_text",side_effect=[True,False])
    def test_paste(self,copy):
        server,peer=socket.socketpair()
        server.settimeout(3)
        r,w=os.pipe()
        ctrl,keys=os.pipe()
        for fd in [r,w,ctrl,keys]:
            self.addCleanup(os.close,fd)
        with server,peer,ThreadPoolExecutor(1) as pool:
            worker=pool.submit(relay,peer,ctrl,w)
            try:
                os.write(keys,b"K29 1\nC"+b"A"*4096)
                os.write(keys,b"AA==\nK29 0\nCbad\nK17 1\n")
                expected=b"K29 1\nK47 1\nK47 0\nK29 0\nK17 1\n"
                with server.makefile("rb") as stream:
                    self.assertEqual(stream.read(len(expected)),expected)
                self.assertEqual(os.read(r,64),b"clipboard-error\n")
                self.assertEqual(copy.call_count,2)
            finally:
                server.shutdown(socket.SHUT_RDWR)
                worker.result(timeout=3)

    def test_lossless(self):
        pixels = b"ABCD" * (700*440)
        header = b"1 T 0 0 700 440 1232000"
        line, encoded = pack_record(header, pixels).split(b"\n",1)
        self.assertEqual(line.split()[1], b"Z")
        self.assertEqual(int(line.split()[-1]),len(encoded))
        self.assertEqual(zlib.decompress(encoded),pixels)
        with patch("desktop.zlib.compress", side_effect=AssertionError):
            self.assertEqual(pack_record(line,encoded),line+b"\n"+encoded)
        raw = os.urandom(len(pixels))
        self.assertEqual(pack_record(header,raw),header+b"\n"+raw)

    def test_stalled_viewer(self):
        # A blocked output pipe, a partial input line, and 12 MB of tile traffic.
        server, peer = socket.socketpair()
        server.settimeout(5)
        r,w = os.pipe()
        ctrl,keys = os.pipe()
        for fd in [r,w,ctrl,keys]:
            self.addCleanup(os.close,fd)
        with server, peer, ThreadPoolExecutor(1) as pool:
            worker = pool.submit(relay,peer,ctrl,w,65536)
            try:
                os.write(keys,b"K17 ")
                frame = b"0 V 0 0 3440 1440 4\nbase"
                tile = os.urandom(1232000)
                server.sendall(frame)
                for i in range(1,11):
                    server.sendall(f"{i} T 0 0 700 440 1232000\n".encode()+tile)
                expected = frame+b"1 T 0 0 700 440 1232000\n"+tile
                with os.fdopen(os.dup(r),"rb") as reader:
                    self.assertEqual(reader.read(len(expected)),expected)
                    self.assertEqual(server.recv(2),b"Y\n")
                    os.write(keys,b"1\n")
                    self.assertEqual(server.recv(6),b"K17 1\n")
                    server.sendall(b"11 T 0 0 1 1 4\nold!"+frame+b"1 T 0 0 1 1 4\nnew!")
                    fresh = b"reset\n"+frame+b"1 T 0 0 1 1 4\nnew!"
                    self.assertEqual(reader.read(len(fresh)),fresh)
            finally:
                server.shutdown(socket.SHUT_RDWR)
                worker.result(timeout=3)

    def test_render_node_reaches_compositor(self):
        node="/dev/dri/by-path/pci-0000:00:00.0-render"
        for value,expected in ((node,node),("",None),(None,None)):
            envs={}
            with tempfile.TemporaryDirectory() as tmp, socket.socket(socket.AF_UNIX) as ready:
                def launch(args,env,**kw):
                    envs[os.path.basename(str(args[0]))]=env
                    if len(envs)==1:
                        ready.bind(tmp+"/dankrelay-test")
                    return SimpleNamespace(poll=lambda:None)
                outer={"USER":"test","DBUS_SESSION_BUS_ADDRESS":"unused"}
                if value is not None:
                    outer["DR_RENDER_NODE"]=value
                with patch.object(desktop,"PLASMA",True), patch.object(desktop.sp,"Popen",launch), \
                        patch.dict(os.environ,outer,clear=True):
                    desktop.start(tmp,[],test=True)
            self.assertEqual(list(envs),["terminal","kwin_wayland"])
            self.assertEqual(envs["terminal"].get("DR_RENDER_NODE"),expected)

    def test_backlog_pauses_cleanup(self):
        server,r,keys,task=self.run_relay()
        sent=b"0 V 0 0 3440 1440 4\nbase"
        server.sendall(sent)
        tile=os.urandom(700*100*4)
        for i in (1,2):
            record=f"{i} T 0 0 700 100 280000\n".encode()+tile
            server.sendall(record)
            sent+=record
            if i==1:
                # One record in the queue is normal; one behind another is not.
                self.assertFalse(select.select([server],[],[],.1)[0])
        self.assertEqual(server.recv(64),b"N\n")
        with os.fdopen(os.dup(r),"rb") as stream:
            self.assertEqual(stream.read(len(sent)),sent)
        server.shutdown(socket.SHUT_WR)
        task.result(timeout=3)

    def test_newest_viewer_takes_over(self):
        # The old viewer never closes, as after sleep or a network drop.
        code=("import os,sys\n"
              "for line in sys.stdin.buffer:\n"
              "    if line==b'S\\n': os.write(1,b'reset\\n0 V 0 0 3440 1440 4\\nbase')\n")
        host=subprocess.Popen([sys.executable,"-c",code],stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE,bufsize=0)
        frame=b"0 V 0 0 3440 1440 4\nbase"
        with host,tempfile.TemporaryDirectory() as tmp,socket.socket(socket.AF_UNIX) as listener,\
                ThreadPoolExecutor(1) as pool:
            path=os.path.join(tmp,"s")
            listener.bind(path)
            listener.listen(1)
            task=pool.submit(desktop.serve,listener,host,[host])
            try:
                viewers=[]
                for _ in range(3):
                    viewer=socket.socket(socket.AF_UNIX)
                    self.addCleanup(viewer.close)
                    viewer.settimeout(3)
                    viewer.connect(path)
                    self.assertEqual(viewer.recv(len(frame),socket.MSG_WAITALL),frame)
                    for old in viewers[-1:]:
                        self.assertEqual(old.recv(1),b"")
                    viewers.append(viewer)
            finally:
                host.kill()
                task.result(timeout=3)

    def test_takeover_undoes_mouse_grab(self):
        toggle=desktop.PlasmaMouse.toggle
        for sent,expected in ((toggle,toggle),(toggle*2,b"")):
            with self.subTest(sent=sent),patch("desktop.PLASMA",True),\
                    tempfile.TemporaryDirectory() as tmp,socket.socket(socket.AF_UNIX) as listener,\
                    subprocess.Popen(["cat"],stdin=subprocess.PIPE,stdout=subprocess.PIPE,bufsize=0) as idle,\
                    open(os.path.join(tmp,"log"),"w+b",buffering=0) as log,ThreadPoolExecutor(1) as pool:
                path=os.path.join(tmp,"s")
                listener.bind(path)
                listener.listen(1)
                host=SimpleNamespace(stdin=log,stdout=idle.stdout)
                task=pool.submit(desktop.serve,listener,host,[idle])
                try:
                    with socket.socket(socket.AF_UNIX) as old,socket.socket(socket.AF_UNIX) as new:
                        def wait(size):
                            limit=time.monotonic()+3
                            while os.path.getsize(log.name)<size and time.monotonic()<limit:
                                time.sleep(.005)
                        old.connect(path)
                        # Split inside a toggle to cover partial reads.
                        old.sendall(sent[:7])
                        wait(2+7)
                        old.sendall(sent[7:])
                        wait(2+len(sent))
                        new.connect(path)
                        want=b"S\n"+sent+b"\n"+expected+b"D\nS\n"
                        wait(len(want))
                        with open(log.name,"rb") as f:
                            self.assertEqual(f.read(),want)
                finally:
                    idle.kill()
                    task.result(timeout=3)

    def run_relay(self,argv=()):
        server,peer=socket.socketpair()
        server.settimeout(3)
        r,w=os.pipe()
        ctrl,keys=os.pipe()
        for fd in (r,w,ctrl,keys):
            self.addCleanup(os.close,fd)
        for s in (server,peer):
            self.addCleanup(s.close)
        patcher=patch("sys.argv",["desktop.py",*argv])
        patcher.start()
        self.addCleanup(patcher.stop)
        pool=ThreadPoolExecutor(1)
        self.addCleanup(pool.shutdown)
        return server,r,keys,pool.submit(relay,peer,ctrl,w)

    def test_mixed_records_during_partial_flush(self):
        server,r,keys,task=self.run_relay()
        video=b"0 V 0 0 640 480 524288\n"+bytes(range(256))*2048
        header=b"1 T 0 0 64 64 16384"
        pixels=b"ABCD"*4096
        last=b"2 T 0 0 1 1 4\nlast"
        server.sendall(video+header+b"\n"+pixels+last)
        server.shutdown(socket.SHUT_WR)
        expected=video+pack_record(header,memoryview(pixels))+last+b"detached\n"
        received=bytearray()
        while len(received)<len(expected) and select.select([r],[],[],3)[0]:
            received.extend(os.read(r,16384))
        task.result(timeout=3)
        self.assertEqual(received,expected)

    def test_encoder_restart_and_detach(self):
        server,r,keys,task=self.run_relay()
        frame=b"0 V 0 0 3440 1440 4\nbase"
        server.sendall(frame+b"1 V 0 0 3440 1440 4\nnext"+frame)
        server.shutdown(socket.SHUT_WR)
        task.result(timeout=3)
        self.assertEqual(os.read(r,4096),
                         frame+b"1 V 0 0 3440 1440 4\nnextreset\n"+frame+b"detached\n")

    def test_detach_while_sending_input(self):
        server,r,keys,task=self.run_relay()
        frame=b"0 V 0 0 3440 1440 4\nbase"
        server.sendall(frame)
        self.assertEqual(os.read(r,4096),frame)
        os.write(keys,b"A1 1\n"*500)
        self.assertTrue(server.recv(1))
        server.close()  # With unread input, as when serve() drops a viewer.
        os.write(keys,b"A2 2\n")
        task.result(timeout=3)
        self.assertEqual(os.read(r,4096),b"detached\n")

    def test_refresh_before_first_frame(self):
        server,r,keys,task=self.run_relay()
        os.write(keys,b"F\n")
        self.assertEqual(server.recv(2),b"Y\n")
        frame=b"0 V 0 0 3440 1440 4\nbase"
        server.sendall(frame)
        self.assertEqual(os.read(r,4096),frame)
        server.shutdown(socket.SHUT_RDWR)
        task.result(timeout=3)

    def test_echo_stays_in_the_bridge(self):
        server,r,keys,task=self.run_relay(["--adapt"])
        server.sendall(b"0 V 0 0 3440 1440 4\nbase")
        self.assertTrue(os.read(r,4096).startswith(b"clock "))
        os.write(keys,b"E12\nEbad\nK17 1\n")
        self.assertEqual(server.recv(64),b"K17 1\n")
        server.shutdown(socket.SHUT_RDWR)
        task.result(timeout=3)

    def play(self,control,mbps,seconds,start,use=1.0,fps=60):
        """Frames through a FIFO link with 5 ms base delay. `use` is the share
        of the rate the picture needs. Returns the end and (time, rate, delay)."""
        ms=1_000_000
        free,arrivals,trace=start,deque(),[]
        for i in range(seconds*fps):
            now=start+i*1_000_000_000//fps
            while arrivals and arrivals[0][1]<=now:
                control.echo(*arrivals.popleft())
            size=int(control.rate/8/fps*use)
            control.record(now,size)
            free=max(free,now)+size*8000//mbps
            arrivals.append((now,free+5*ms))
            trace.append(((now-start)/1e9,control.rate,(free-now)/ms))
        return start+seconds*1_000_000_000,trace

    def test_bitrate_follows_link(self):
        control=Bitrate()
        now,_=self.play(control,200,10,0)
        self.assertEqual(control.rate,Bitrate.TOP)
        now,trace=self.play(control,30,20,now)
        self.assertLess(control.rate,33_000_000)
        self.assertGreater(control.rate,15_000_000)
        self.assertLess(trace[-1][2],100)
        self.play(control,200,60,now)
        self.assertEqual(control.rate,Bitrate.TOP)

    def test_bitrate_recovers_quickly(self):
        control=Bitrate()
        now,_=self.play(control,200,35,0)
        now,_=self.play(control,3,8,now)
        self.assertEqual(control.rate,Bitrate.FLOOR)
        now,trace=self.play(control,200,20,now)
        self.assertLess(next(t for t,rate,_ in trace if rate>=.9*Bitrate.TOP),9)
        self.assertEqual(control.rate,Bitrate.TOP)

    def test_bitrate_is_steady_on_slow_links(self):
        for mbps in (15,30,50,200):
            with self.subTest(mbps=mbps):
                control=Bitrate()
                now,_=self.play(control,200,5,0)
                _,trace=self.play(control,mbps,60,now)
                settled=[(rate,delay) for t,rate,delay in trace if t>20]
                rates=[rate for rate,_ in settled]
                delays=sorted(delay for _,delay in settled)
                self.assertGreater(min(rates),.75*min(60,mbps)*1e6)
                self.assertLess(max(rates),1.15*mbps*1e6)
                self.assertLess(delays[len(delays)*95//100],90)

    def test_bitrate_with_little_motion(self):
        # Easy pictures use part of the rate; it must still be able to climb.
        control=Bitrate()
        control.rate=Bitrate.FLOOR
        self.play(control,200,90,0,use=.4)
        self.assertEqual(control.rate,Bitrate.TOP)
        # A blinking cursor proves nothing about the link.
        control=Bitrate()
        control.rate=20_000_000
        self.play(control,200,120,0,use=.02,fps=2)
        self.assertEqual(control.rate,20_000_000)
        # One slow moment while little is sent is not a slow link.
        control=Bitrate()
        now,_=self.play(control,200,5,0,use=.02,fps=10)
        for i in range(8):
            stamp=now+i*100_000_000
            control.record(stamp,2000)
            control.echo(stamp,stamp+70_000_000)
        self.assertGreater(control.rate,40_000_000)

    def test_opus_audio_interleaving(self):
        import math, struct, av
        server,peer=socket.socketpair()
        server.settimeout(3)
        r,w=os.pipe()
        ctrl,keys=os.pipe()
        sound,pcm=os.pipe()
        for fd in [r,w,ctrl,keys,pcm]:
            self.addCleanup(os.close,fd)
        # 100 ms (10 x 10 ms) of stereo 440 Hz / 880 Hz sine wave.
        samples=bytearray()
        for i in range(4800):
            l=int(16000*math.sin(2*math.pi*440*i/48000))
            rv=int(16000*math.sin(2*math.pi*880*i/48000))
            samples.extend(struct.pack("<hh",l,rv))
        with server,peer,os.fdopen(sound,"rb",buffering=0) as capture,ThreadPoolExecutor(1) as pool:
            worker=pool.submit(relay,peer,ctrl,w,audio=SimpleNamespace(stdout=capture),opus=True)
            try:
                with os.fdopen(os.dup(r),"rb") as stream:
                    frame=b"0 V 0 0 3440 1440 4\nbase"
                    server.sendall(frame)
                    self.assertTrue(stream.readline().startswith(b"clock "))
                    self.assertEqual(stream.read(len(frame)),frame)
                    os.write(pcm,samples)
                    dec=av.CodecContext.create("libopus","r")
                    dec.sample_rate=48000
                    dec.layout="stereo"
                    dec.open()
                    decoded=[]
                    for _ in range(10):
                        tag,t,n=stream.readline().split()
                        self.assertEqual((tag,int(n)),(b"opus",160))
                        pkt=stream.read(160)
                        for f in dec.decode(av.Packet(pkt)):
                            decoded.append(f.to_ndarray())
                    self.assertEqual(sum(a.size for a in decoded),9600)
                    # Check non-zero audio energy after Opus pre-skip settles.
                    tail=decoded[-1].astype(float)
                    self.assertGreater((tail**2).mean()**0.5,5000)
            finally:
                server.shutdown(socket.SHUT_RDWR)
                worker.result(timeout=3)

    def test_opus_silence_suppression_and_fallback(self):
        server,peer=socket.socketpair()
        server.settimeout(3)
        r,w=os.pipe()
        ctrl,keys=os.pipe()
        sound,pcm=os.pipe()
        for fd in [r,w,ctrl,keys,pcm]:
            self.addCleanup(os.close,fd)
        # 1 active block + 7 silent blocks -> 1 active + 5 tail encoded (160 B), then 2 zero-byte silence records.
        active=b"\x01\x00"*960
        silent=bytes(1920)
        with server,peer,os.fdopen(sound,"rb",buffering=0) as capture,ThreadPoolExecutor(1) as pool:
            worker=pool.submit(relay,peer,ctrl,w,audio=SimpleNamespace(stdout=capture),opus=True)
            try:
                with os.fdopen(os.dup(r),"rb") as stream:
                    frame=b"0 V 0 0 3440 1440 4\nbase"
                    server.sendall(frame)
                    self.assertTrue(stream.readline().startswith(b"clock "))
                    self.assertEqual(stream.read(len(frame)),frame)
                    os.write(pcm,active+silent*7)
                    sizes=[]
                    for _ in range(8):
                        tag,t,n=stream.readline().split()
                        self.assertEqual(tag,b"opus")
                        n=int(n)
                        sizes.append(n)
                        if n:
                            self.assertEqual(len(stream.read(n)),n)
                    self.assertEqual(sizes,[160,160,160,160,160,160,0,0])
            finally:
                server.shutdown(socket.SHUT_RDWR)
                worker.result(timeout=3)

        # Fallback to PCM if OpusEncoder fails to initialize.
        server,peer=socket.socketpair()
        server.settimeout(3)
        r,w=os.pipe()
        ctrl,keys=os.pipe()
        sound,pcm=os.pipe()
        for fd in [r,w,ctrl,keys,pcm]:
            self.addCleanup(os.close,fd)
        with patch("desktop.OpusEncoder",side_effect=ImportError("no pyav")),\
                server,peer,os.fdopen(sound,"rb",buffering=0) as capture,ThreadPoolExecutor(1) as pool:
            worker=pool.submit(relay,peer,ctrl,w,audio=SimpleNamespace(stdout=capture),opus=True)
            try:
                with os.fdopen(os.dup(r),"rb") as stream:
                    frame=b"0 V 0 0 3440 1440 4\nbase"
                    server.sendall(frame)
                    self.assertTrue(stream.readline().startswith(b"clock "))
                    self.assertEqual(stream.read(len(frame)),frame)
                    os.write(pcm,silent)
                    tag,t,n=stream.readline().split()
                    self.assertEqual((tag,int(n)),(b"pcm",0))
            finally:
                server.shutdown(socket.SHUT_RDWR)
                worker.result(timeout=3)

    def test_quic_sink_splits_streams(self):
        class FakeSink:
            def __init__(self, ctrl_r):
                self.control_fd = ctrl_r
                self.video = bytearray()
                self.audio = bytearray()
                self.ctrl = bytearray()
            def video_queued(self): return 0
            def send_video(self, data): self.video.extend(data)
            def send_audio(self, data): self.audio.extend(data)
            def send_control(self, data): self.ctrl.extend(data)

        server, peer = socket.socketpair()
        server.settimeout(3)
        ctrl_r, ctrl_w = os.pipe()
        sound_r, sound_w = os.pipe()
        for fd in (ctrl_r, ctrl_w, sound_w):
            self.addCleanup(os.close, fd)
        sink = FakeSink(ctrl_r)
        with server, peer, os.fdopen(sound_r, "rb", buffering=0) as capture, ThreadPoolExecutor(1) as pool:
            worker = pool.submit(relay, peer, control=ctrl_r, audio=SimpleNamespace(stdout=capture),
                                 opus=True, sink=sink)
            try:
                frame = b"0 A 0 0 3440 1440 4\nav1!"
                server.sendall(frame)
                os.write(ctrl_w, b"K17 1\n")
                self.assertEqual(server.recv(6), b"K17 1\n")
                os.write(sound_w, b"\x01\x00" * 960)
                time.sleep(0.05)
            finally:
                server.shutdown(socket.SHUT_RDWR)
                worker.result(timeout=3)
        self.assertIn(frame, sink.video)
        self.assertNotIn(b"opus ", sink.video)
        self.assertTrue(sink.audio.startswith(b"opus "))
        self.assertIn(b"detached\n", sink.ctrl)

    def test_two_way_clipboard_and_bitrate_cap_and_gamepad(self):
        import base64, gamepad_host
        self.assertEqual(gamepad_host.parse_line(b"J1 32767 -32767 0 0 255 0"),
                         (1, 32767, -32767, 0, 0, 255, 0))
        self.assertIsNone(gamepad_host.parse_line(b"Jbad"))

        server, peer = socket.socketpair()
        server.settimeout(3)
        r, w = os.pipe()
        ctrl, keys = os.pipe()
        clip_r, clip_w = os.pipe()
        for fd in (r, w, ctrl, keys, clip_w):
            self.addCleanup(os.close, fd)
        hello = base64.b64encode(b"hello from linux")
        echo_mac = base64.b64encode(b"from mac")
        with patch("desktop.PLASMA", True), patch("desktop.copy_text", return_value=True),\
                server, peer, os.fdopen(clip_r, "rb", buffering=0) as clip_out, ThreadPoolExecutor(1) as pool:
            worker = pool.submit(relay, peer, ctrl, w, clipboard=SimpleNamespace(stdout=clip_out))
            try:
                os.write(keys, b"M100000000\nC" + echo_mac + b"\n")
                # Should forward Q100000000 and Ctrl+V (K47)
                received = b""
                while b"K47 0\n" not in received:
                    received += server.recv(128)
                self.assertIn(b"Q100000000\n", received)
                # Echo from Mac paste should be suppressed; fresh Linux copy should pass through.
                os.write(clip_w, b"clip " + echo_mac + b"\nclip " + hello + b"\n")
                with os.fdopen(os.dup(r), "rb") as stream:
                    self.assertEqual(stream.readline(), b"clip " + hello + b"\n")
            finally:
                server.shutdown(socket.SHUT_RDWR)
                worker.result(timeout=3)

    def test_av1_codec_switch_reset(self):
        server,r,keys,task=self.run_relay()
        hevc=b"0 V 0 0 3440 1440 4\nhevc"
        av1=b"0 A 0 0 3440 1440 4\nav1!"
        os.write(keys,b"V1\nV0\n")
        self.assertEqual(server.recv(6),b"V1\nV0\n")
        server.sendall(hevc+av1+hevc)
        server.shutdown(socket.SHUT_WR)
        task.result(timeout=3)
        self.assertEqual(os.read(r,4096),hevc+b"reset\n"+av1+b"reset\n"+hevc+b"detached\n")

    def test_smooth_scroll_vs_panel_check(self):
        server,r,keys,task=self.run_relay()
        os.write(keys,b"P0 -3.50\nP1 1.25\nP123 456 7\n")
        self.assertEqual(server.recv(64),b"P0 -3.50\nP1 1.25\n")
        server.shutdown(socket.SHUT_RDWR)
        task.result(timeout=3)

if __name__=="__main__":
    unittest.main()
