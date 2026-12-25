"""Exercise stock Alacritty against only the private DankRelay compositor."""
import io
import os
from pathlib import Path
import subprocess as sp
import tempfile
import time
import zlib
import av
import numpy as np


def exercise(tmp):
    prefix = Path(os.environ.get("PREFIX", "/usr"))
    env = dict(HOME=tmp, TMPDIR=tmp, XDG_RUNTIME_DIR=tmp, WAYLAND_DISPLAY="dankrelay-test",
               LANG="C.UTF-8", PATH="/usr/bin:/bin")
    output = Path(tmp, "stream")
    log = Path(tmp, "host")
    with output.open("wb") as video, log.open("wb") as errors:
        host = sp.Popen(["./terminal"], env=dict(env, LD_LIBRARY_PATH=str(prefix/"lib64")),
                        stdout=video, stderr=errors)
        try:
            deadline = time.monotonic() + 8
            while not Path(tmp, "dankrelay-test").is_socket():
                if host.poll() is not None or time.monotonic() > deadline:
                    raise RuntimeError("host startup failed")
                time.sleep(.02)
            client = sp.run([prefix/"bin/alacritty", "-vv", "-o", 'window.decorations="None"',
                             "-e", "/usr/bin/bash", "--noprofile", "--norc", "-c", WORK],
                            env=env, timeout=15, capture_output=True, text=True)
            client.check_returncode()
            if "NVIDIA" not in client.stdout or "error calling swap_buffers" in client.stdout:
                raise RuntimeError("expected Alacritty to present with NVIDIA OpenGL")
            if host.wait(timeout=4):
                raise RuntimeError("terminal compositor failed")
        except Exception:
            print(log.read_text()[-1000:])
            raise
        finally:
            if host.poll() is None:
                host.kill()
                host.wait()
    times = [float(line.split()[1]) for line in log.read_text().splitlines()
             if line.startswith("encode_ms ")]
    sizes = [tuple(map(int,line.split())) for line in Path(tmp,"sizes").read_text().splitlines()]
    assert len(sizes)==12 and sizes[0]==sizes[-1]
    assert any(r < sizes[0][0] and c < sizes[0][1] for r,c in sizes)
    print("PTY rows/columns:", sizes[0], min(sizes), sizes[-1])
    return io.BytesIO(output.read_bytes()), times, sizes[0]


def verify(stream, times, size):
    decoder = av.CodecContext.create("hevc", "r")
    decoder.thread_count = 1
    canvas = None
    seq = videos = tiles = 0
    red = shrunk = restored = False
    cursors = set()
    scroll = []
    rows, cols = size
    # Alacritty places the cursor on row six. Infer cell height from the PTY.
    cursor_y = round(5.5 * (1440 // rows))
    while (header := stream.readline()) != b"complete\n":
        index, kind, *fields = header.split()
        assert int(index) == seq
        seq += 1
        x, y, w, h, n = map(int, fields)
        payload = stream.read(n)
        assert len(payload) == n
        if kind == b"Z":
            payload = zlib.decompress(payload)
            kind = b"T"
        if kind == b"V":
            frame, = decoder.decode(av.Packet(payload))
            assert (frame.width, frame.height, frame.colorspace) == (3440, 1440, 1)
            canvas = frame.to_ndarray(format="bgr24")
            videos += 1
        else:
            assert kind == b"T" and canvas is not None and 0 < w*h <= 3440*1440//16
            canvas[y:y+h, x:x+w] = np.frombuffer(payload, np.uint8).reshape(h,w,4)[:,:,:3]
            tiles += 1
        red |= bool(canvas[5,5,2] > 175 and canvas[5,5,1] < 65)
        if red and kind == b"T" and not shrunk:
            cw = 3440 // cols
            for col in range(6,37,6):
                cell = canvas[cursor_y,(col-1)*cw:col*cw,0]
                if cell[0]>150 and cell[-1]>150:
                    cursors.add(col)
        # The uncovered area must become black and later show the terminal again.
        if red and canvas[1000,3000].max() < 6:
            shrunk = True
        if shrunk and canvas[1000,3000].min() > 12:
            restored = True
        # Each batch prefixes every line with a colored block. Recover batch
        # numbers after they scroll to the top, tolerating HEVC rounding.
        if shrunk:
            ink = canvas[:220,:340,0] > 150
            blue, green, red_level = map(int, canvas[7,10])
            batch = round(red_level/18)
            if (ink.sum()>1000 and 1<=batch<=12 and abs(green-65)<12
                    and abs(blue-30)<12 and abs(red_level-batch*18)<8):
                if not scroll or batch>scroll[-1]:
                    scroll.append(batch)
    assert not stream.read() and videos == len(times)
    assert red and shrunk and restored, "missing start marker or stale resize padding"
    assert len(cursors)>=4, "cursor did not move in patches"
    assert len(scroll)>=4, "scrolling text failed to update"
    assert canvas[5,5,1]>150 and canvas[5,5,2]<65, "missing completion marker"
    print(f"Verified {videos} HEVC frames, {tiles} tiles, {len(cursors)} cursor positions,"
          f" {len(scroll)} scrolling updates and both resizes")


WORK = r"""
set -eu
printf '\033[2J\033[H\033[48;2;220;30;30m%32s\033[0m\r\n' 'DankRelay'
sleep .35
printf 'Hardware terminal: %s\r\n' "$(uname -s)"
for i in {1..6}; do printf '\033[6;%dH' "$((i*6))"; sleep .05; done
for i in {1..12}; do
    stty size >> "$HOME/sizes"
    seq 1 24 | awk -v n="$i" '{printf "\033[48;2;%d;65;30m    \033[0m batch %02d row %02d  %2d squared = %4d\n", 18*n, n, $1, $1, $1*$1}'
    sleep .14
done
printf '\033[2J\033[H\033[48;2;20;190;40m%32s\033[0m\r\n' 'Complete'
sleep .35
"""

if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Run with assertions enabled")
    with tempfile.TemporaryDirectory() as tmp:
        verify(*exercise(tmp))
