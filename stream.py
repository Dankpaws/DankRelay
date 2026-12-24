"""Per-SSH-session host for the read-only Mac preview. No network listener."""
import os
from pathlib import Path
import selectors
import signal
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parent
DEMO = r"""
set -eu
printf '\033[2J\033[H\033[48;2;220;30;30m%32s\033[0m\r\n' 'DankRelay'
sleep .5
for i in {1..6}; do printf '\033[6;%dH' "$((i*6))"; sleep .07; done
for i in {1..12}; do
    seq 1 24 | awk -v n="$i" '{printf "batch %02d  row %02d    %2d squared = %4d\n", n, $1, $1, $1*$1}'
    sleep .14
done
printf '\033[2J\033[H\033[48;2;20;190;40m%32s\033[0m\r\n' 'GPU Desktop'
sleep .4
if [[ $1 == verify ]]; then exit; fi
printf '\033[2J\033[H\033[1;36mGPU Desktop\033[0m    Fedora Linux    /    Live terminal\n\n'
for i in {1..600}; do
    printf '\033[4;1H\033[K%s    %s\n' "$(date '+%H:%M:%S %Z')" "$(uptime -p)"
    printf '\033[6;1H\033[K%-12s %12s %12s %12s\n' 'Memory' 'Total' 'In use' 'Available'
    free -h | awk '/^Mem:/ {printf "%-12s %12s %12s %12s\n","RAM",$2,$3,$7}'
    printf '\033[9;1H\033[K%-30s %12s %14s %12s\n' 'Device' 'GPU load' 'VRAM (MiB)' 'Temp (C)'
    nvidia-smi --query-gpu=name,utilization.gpu,memory.used,temperature.gpu --format=csv,noheader,nounits |
        awk -F ', ' '{printf "\033[K%-30s %11s%% %14s %12s\n",$1,$2,$3,$4}'
    sleep 1
done
"""


def stop(proc):
    if proc and proc.poll() is None:
        os.killpg(proc.pid, signal.SIGTERM)
        try:
            proc.wait(timeout=2)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()


def serve(tmp, mode):
    env = dict(HOME=tmp, TMPDIR=tmp, XDG_RUNTIME_DIR=tmp, WAYLAND_DISPLAY="dankrelay-test",
               LANG="C.UTF-8", PATH="/usr/bin:/bin")
    client = None
    host = subprocess.Popen([ROOT/"terminal"], env=dict(env, LD_LIBRARY_PATH=str(ROOT/"lib64")),
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True)
    try:
        deadline = time.monotonic()+8
        while not Path(tmp, "dankrelay-test").is_socket():
            if host.poll() is not None or time.monotonic() > deadline:
                raise RuntimeError("compositor startup failed")
            time.sleep(.02)
        client = subprocess.Popen([ROOT/"alacritty", "-o", 'window.decorations="None"',
                                  "-e", "/usr/bin/bash","--noprofile","--norc","-c",
                                  DEMO, "preview", mode], env=env, start_new_session=True,
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        with selectors.DefaultSelector() as sel:
            sel.register(host.stdout, selectors.EVENT_READ)
            while sel.select(12):
                chunk = os.read(host.stdout.fileno(), 65536)
                if not chunk:
                    if host.wait() or client.wait(timeout=3):
                        raise RuntimeError("preview failed")
                    return
                sys.stdout.buffer.write(chunk)
                sys.stdout.buffer.flush()
            raise TimeoutError("preview stopped updating")
    finally:
        stop(client)
        stop(host)


if __name__ == "__main__":
    for sig in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(sig, lambda *_: sys.exit(0))
    with tempfile.TemporaryDirectory() as tmp:
        serve(tmp, "verify" if sys.argv[1:]==["--verify"] else "live")
