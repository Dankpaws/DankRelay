"""Isolated Plasma input/latency fixture; run over SSH with --plasma."""
import os
from pathlib import Path
import signal
import socket
import threading
import subprocess as sp
import sys
import tempfile

import desktop


RUNTIME = Path.home() / ".local/share/dankrelay/plasma1"
DEADLINE = 45


def motion_probe():
    """Run a continuous GL swap loop, sampling input just before each draw."""
    import ctypes as c
    import struct
    import time
    os.environ["SDL_VIDEODRIVER"]="x11"
    time.sleep(3)
    sdl=c.CDLL("libSDL2-2.0.so.0")
    gl=c.CDLL("libGL.so.1")
    if sdl.SDL_Init(0x20)!=0:
        raise RuntimeError("SDL video unavailable")
    sdl.SDL_CreateWindow.restype=c.c_void_p
    sdl.SDL_GL_CreateContext.restype=c.c_void_p
    win=c.c_void_p(sdl.SDL_CreateWindow(b"DankRelay motion",0,0,3440,1440,0x1007))
    if not win or not sdl.SDL_GL_CreateContext(win):
        raise RuntimeError("GL context unavailable")
    sdl.SDL_GL_SetSwapInterval(0)
    # A visible Xwayland cursor can cover the center response marker when
    # nested KWin grabs the pointer. Use the same mode as a captured game.
    if sdl.SDL_SetRelativeMouseMode(1)!=0:
        raise RuntimeError("SDL relative mode unavailable")
    gl.glClearColor.argtypes=[c.c_float]*4
    gl.glEnable(0x0c11)  # GL_SCISSOR_TEST
    ev=c.create_string_buffer(128)
    due=time.monotonic()
    magenta=False
    tick=0
    while True:
        time.sleep(max(0,due-time.monotonic()))
        due=max(due+1/60,time.monotonic())
        if tick in (30,75,120):
            sdl.SDL_RaiseWindow(win)
        while sdl.SDL_PollEvent(ev):
            if struct.unpack_from("I",ev)[0]==0x300 and ev.raw[13]==0 and struct.unpack_from("i",ev,20)[0]==119:
                magenta=not magenta
        gl.glScissor(0,0,3440,1440)
        gl.glClearColor(.09,.12,.15,1)
        gl.glClear(0x4000)
        gl.glClearColor(.2,.38,.6,1)
        for i in range(8):
            gl.glScissor((i*430+tick*13)%3440,0,180,1440)
            gl.glClear(0x4000)
        gl.glScissor(1640,640,160,160)
        gl.glClearColor(*((.86,0,.86,1) if magenta else (0,.86,0,1)))
        gl.glClear(0x4000)
        sdl.SDL_GL_SwapWindow(win)
        tick+=1


def probe():
    from PySide6.QtCore import Qt, QTimer, QRect
    from PySide6.QtGui import QColor, QPainter
    from PySide6.QtWidgets import QApplication, QWidget

    full = "--full" in sys.argv

    class Target(QWidget):
        magenta = False

        def keyPressEvent(self, event):
            if event.key() == Qt.Key.Key_W and not event.isAutoRepeat():
                self.magenta = not self.magenta
                if full:
                    self.repaint()
                else:
                    self.repaint(QRect((self.width()-160)//2,(self.height()-160)//2,160,160))
            event.accept()

        def paintEvent(self, event):
            painter = QPainter(self)
            painter.fillRect(self.rect(), QColor(0, 220, 0))
            if full:
                if self.magenta:
                    painter.fillRect(self.rect(), QColor(220, 0, 220))
            else:
                color = QColor(220, 0, 220) if self.magenta else QColor(0, 220, 0)
                painter.fillRect(QRect((self.width() - 160) // 2,
                                       (self.height() - 160) // 2, 160, 160), color)
            painter.end()

    app = QApplication([])
    target = Target()
    target.setWindowTitle("DankRelay latency")
    target.setFocusPolicy(Qt.FocusPolicy.StrongFocus)
    target.setAttribute(Qt.WidgetAttribute.WA_OpaquePaintEvent)
    def present():
        target.showFullScreen()
        target.activateWindow()
        target.setFocus()
    QTimer.singleShot(2800, present)
    for delay in (3300, 4300):
        QTimer.singleShot(delay, target.activateWindow)
        QTimer.singleShot(delay, target.setFocus)
    app.exec()


def start_isolated(root, children):
    desktop.ROOT = root
    (root / "lib64").symlink_to(RUNTIME / "lib64")
    (root / "terminal").symlink_to(RUNTIME / "terminal")
    session = root / "plasma-session"
    probe_args = "--probe --full" if "--full" in sys.argv else "--probe"
    if "--motion" in sys.argv:
        probe_args="--probe --motion"
    session.write_text((RUNTIME / "plasma-session").read_text().replace(
        '/usr/bin/python3 "$(dirname "$0")/plasma-probe.py" &',
        f'QT_QPA_PLATFORM=xcb /usr/bin/python3 "{Path(__file__).resolve()}" {probe_args} &'))
    session.chmod(0o700)

    # KWin and its session inherit stdout; keep them off the desktop stream.
    saved = os.dup(1)
    null = os.open(os.devnull, os.O_WRONLY)
    try:
        os.dup2(null, 1)
        return desktop.start(str(root), children, True)
    finally:
        os.dup2(saved, 1)
        os.close(saved)
        os.close(null)


def stop(children):
    for process in reversed(children):
        if process.poll() is None:
            process.terminate()
    for process in reversed(children):
        try:
            process.wait(timeout=2)
        except sp.TimeoutExpired:
            process.kill()
            process.wait()


def bridge(host, children, root):
    # Exercise production framing, tile compression and the input broker.
    with socket.socket(socket.AF_UNIX) as listener, socket.socket(socket.AF_UNIX) as peer:
        address=str(root/"probe.sock")
        listener.bind(address)
        listener.listen(1)
        worker=threading.Thread(target=desktop.serve,args=(listener,host,children),daemon=True)
        worker.start()
        peer.connect(address)
        desktop.relay(peer,measure=True)


def main():
    assert desktop.PLASMA
    if "--baseline" in sys.argv:
        os.environ["DR_SPARSE"]="0"
    children = []
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as tmp:
        root = Path(tmp)
        def timeout(*_):
            raise TimeoutError("Latency fixture expired")
        signal.signal(signal.SIGALRM,timeout)
        signal.signal(signal.SIGTERM,timeout)
        signal.alarm(DEADLINE)
        try:
            host, _ = start_isolated(root, children)
            bridge(host, children, root)
        finally:
            signal.alarm(0)
            stop(children)


if __name__ == "__main__":
    if "--probe" in sys.argv:
        if "--motion" in sys.argv:
            motion_probe()
        else:
            probe()
    else:
        main()
