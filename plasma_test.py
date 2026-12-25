"""Run via dbus-run-session -- python3 plasma_test.py --plasma after installation."""
import select
import base64
from pathlib import Path
import subprocess
import tempfile
import threading
import time
import zlib

import av
import numpy as np
import desktop

assert desktop.PLASMA
desktop.ROOT=Path.home()/".local/share/dankrelay/plasma1"
children=[]
with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as root, \
     tempfile.TemporaryDirectory(dir=root,ignore_cleanup_errors=True) as tmp:
    try:
        host,_=desktop.start(tmp,children,True)
        host.stdin.write(b"S\n")
        def interact():
            time.sleep(4.7)
            host.stdin.write(b"A1720 720\nB0 1\nB0 0\nK17 1\nK17 0\n")
            payload=base64.b64encode("relay ✓\nsecond line".encode())
            if desktop.copy_text(payload,Path(root)):
                host.stdin.write(b"K29 1\nK47 1\nK47 0\nK29 0\n")
        threading.Thread(target=interact,daemon=True).start()
        decoder=av.CodecContext.create("hevc","r")
        seen=set()
        video=0
        deadline=time.monotonic()+20
        while not Path(tmp,"cube").exists():
            if time.monotonic()>deadline:
                raise TimeoutError("Plasma probe did not finish")
            if not select.select([host.stdout],[],[],.2)[0]:
                continue
            header=host.stdout.readline()
            if header==b"reset\n":
                continue
            _,kind,*fields=header.split()
            x,y,w,h,size=map(int,fields)
            data=bytearray()
            while len(data)<size:
                chunk=host.stdout.read(size-len(data))
                assert chunk
                data.extend(chunk)
            if kind==b"V":
                frame,=decoder.decode(av.Packet(bytes(data)))
                canvas=frame.to_ndarray(format="bgr24")
                video+=1
            else:
                if kind==b"Z":
                    data=zlib.decompress(data)
                canvas[y:y+h,x:x+w]=np.frombuffer(data,np.uint8).reshape(h,w,4)[:,:,:3]
            for color in [(24,112,180),(122,86,120)]:
                if np.max(np.abs(canvas[700,1580,::-1].astype(int)-color))<=5:
                    seen.add(color)
        assert len(seen)==2,seen
        for name in ("click","key","paste"):
            assert Path(tmp,name).exists(),name
        print("Verified click, W, multiline paste, alpha blend and Vulkan; HEVC frames:",video,flush=True)
    finally:
        for p in reversed(children):
            if p.poll() is None:
                p.terminate()
                try:
                    p.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    p.kill()
                    p.wait()
