"""Exercise the real desktop input path in a disposable Xwayland session."""
import ctypes as c
import os
from pathlib import Path
import struct
import subprocess as sp
import sys
import tempfile
import threading
import time
import desktop


def target():
    lib=c.CDLL("libSDL2-2.0.so.0")
    assert not lib.SDL_Init(0x20)
    lib.SDL_CreateWindow.restype=c.c_void_p
    win=c.c_void_p(lib.SDL_CreateWindow(b"DankRelay test",0,0,3440,1440,0x1001))
    assert win
    buf=c.create_string_buffer(128)
    deadline=time.monotonic()+10
    phase=0
    seen=set()
    print("ready",flush=True)
    while time.monotonic()<deadline:
        if not lib.SDL_WaitEventTimeout(buf,100):
            continue
        t=struct.unpack_from("I",buf)[0]
        if t in (0x300,0x301):
            sym=struct.unpack_from("i",buf,20)[0]
            if sym==119:
                seen.add("press" if t==0x300 else "release")
        if t==0x400:
            x,y,dx,dy=struct.unpack_from("iiii",buf,20)
            if phase and dx>0 and dy<0:
                seen.add("relative")
            if abs(x-1200)<=2 and abs(y-500)<=2:
                seen.add("absolute")
        if t in (0x401,0x402) and buf.raw[16]==1:
            seen.add("down" if t==0x401 else "up")
        if t==0x403 and struct.unpack_from("i",buf,20)[0]:
            seen.add("wheel")
        if phase==0 and len(seen)==6:
            assert not lib.SDL_SetRelativeMouseMode(1)
            phase=1
            print("locked",flush=True)
        if "relative" in seen:
            break
    print("observed",*sorted(seen),flush=True)
    lib.SDL_Quit()
    return len(seen)==7


def exercise(tmp,ps):
    host,env=desktop.start(tmp,ps,True)
    host.stdin.write(b"S\n")
    def drain():
        while host.stdout.read(65536):
            pass
    threading.Thread(target=drain,daemon=True).start()
    proc=sp.Popen([sys.executable,__file__,"--target"],env=env,stdout=sp.PIPE,text=True)
    ps.append(proc)
    for line in proc.stdout:
        print(line.strip(),flush=True)
        if line.startswith("observed"):
            break
        if "--remote" in sys.argv:
            for msg in sys.stdin.buffer:
                if msg==b".\n":
                    break
                host.stdin.write(msg)
        elif line=="ready\n":
            time.sleep(.5)
            host.stdin.write(b"A1200 500\nB0 1\nB0 0\nK17 1\nK17 0\nW0 -1\n")
            time.sleep(.15)
            host.stdin.write(b"W0 -1\nW0 -1\n")
        elif line=="locked\n":
            time.sleep(.2)
            host.stdin.write(b"R30 -10\n")
    return proc.wait(timeout=4)


if __name__=="__main__":
    if sys.argv[1:]==["--target"]:
        sys.exit(0 if target() else 1)
    children=[]
    with tempfile.TemporaryDirectory() as tmp:
        try:
            sys.exit(exercise(tmp,children))
        finally:
            for p in reversed(children):
                if p.poll() is None:
                    p.terminate()
