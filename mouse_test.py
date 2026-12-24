"""dbus-run-session -- python3 mouse_test.py --plasma"""
import ctypes as c
from pathlib import Path
import struct
import sys
import tempfile
import time
import desktop
from latency import RUNTIME, stop


def target():
    time.sleep(3)
    lib=c.CDLL("libSDL2-2.0.so.0")
    assert not lib.SDL_Init(0x20)
    lib.SDL_CreateWindow.restype=c.c_void_p
    win=lib.SDL_CreateWindow(b"Mouse probe",0,0,3440,1440,0x1005)
    assert win
    ev=c.create_string_buffer(128)
    time.sleep(.8)
    lib.SDL_RaiseWindow(c.c_void_p(win))
    lib.SDL_PumpEvents()
    assert not lib.SDL_SetRelativeMouseMode(1)
    with (Path.home()/"moves").open("w",buffering=1) as out:
        while True:
            if lib.SDL_WaitEventTimeout(ev,100):
                t=struct.unpack_from("I",ev)[0]
                if t==0x400:
                    print(*struct.unpack_from("ii",ev,28),file=out)


def run(root,children):
    desktop.ROOT=root
    for f in ("lib64","terminal"):
        (root/f).symlink_to(RUNTIME/f)
    script=root/"plasma-session"
    script.write_text((RUNTIME/"plasma-session").read_text().replace(
        '/usr/bin/python3 "$(dirname "$0")/plasma-probe.py" &',
        f'SDL_VIDEODRIVER=x11 python3 "{Path(__file__).resolve()}" --target &'))
    script.chmod(0o700)
    host,_=desktop.start(str(root),children,True)
    send=host.stdin.write
    import threading
    def drain():
        while host.stdout.read(65536):
            pass
    threading.Thread(target=drain,daemon=True).start()
    send(b"S\n")
    time.sleep(5)
    moves=root/"moves"
    send(b"A1720 720\nB0 1\nB0 0\n")
    time.sleep(.3)
    class Input:
        def sendall(self,data):
            send(data)
    mouse=desktop.PlasmaMouse(Input())
    for i in range(4):
        if i==2:
            mouse.send(b"U")
            time.sleep(.2)
        offset=moves.stat().st_size
        for _ in range(120):
            if i%2:
                mouse.send(b"R80 0")
            else:
                send(b"R80 0\n")
            time.sleep(.005)
        time.sleep(.2)
        dx=sum(int(x.split()[0]) for x in moves.read_bytes()[offset:].splitlines())
        print("phase",i,"received",dx,"of 9600",flush=True)
        if i%2:
            assert dx>=9200, "sustained relative motion failed"
    mouse.release()


if __name__=="__main__":
    if "--target" in sys.argv:
        target()
    else:
        assert desktop.PLASMA
        children=[]
        with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as tmp:
            try:
                run(Path(tmp),children)
            finally:
                stop(children)
