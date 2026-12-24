"""Run in a disposable systemd user unit with a private dbus-run-session."""
import os
from pathlib import Path
import subprocess as sp
import tempfile
import time
import math
import desktop

assert desktop.PLASMA
source=Path(__file__).resolve().parent
runtime=Path.home()/".local/share/dankrelay/plasma1"
with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as tmp, tempfile.TemporaryFile() as log:
    root=Path(tmp)
    desktop.ROOT=root
    (root/"lib64").symlink_to(runtime/"lib64")
    (root/"terminal").symlink_to(source/"terminal")
    (root/"motion.html").write_text("""<body style="background:#17191c">
    <canvas width="1600" height="840"></canvas><script>
    let c=document.querySelector('canvas').getContext('2d');
    function draw(t) {
        for(let i=0;i<180;i++) {
            c.fillStyle=`hsl(${i+t/12} 65% 50%)`;
            c.fillRect((t/4+i*89)%1600,i*53%840,200,120);
        }
        requestAnimationFrame(draw)
    }
    requestAnimationFrame(draw)</script>""")
    script=root/"plasma-session"
    script.write_text((source/"plasma-session").read_text().replace(
        '/usr/bin/python3 "$(dirname "$0")/plasma-probe.py" &',
        """(sleep 1; exec chromium-browser --no-first-run --disable-background-networking \
        --disable-sync --no-default-browser-check --user-data-dir="$HOME/isolated" \
        --ozone-platform=wayland --app="file://$HOME/motion.html") &
        (sleep 4; exec gtk-launch org.kde.dolphin "file://$HOME") &
        (sleep 5; wmctrl -xa dolphin.dolphin
        for i in {1..35}; do
            wmctrl -lxG | awk 'tolower($7) ~ /dolphin/ {print $3,$4}' >>"$HOME/positions"
            sleep 0.25
        done) &"""))
    script.chmod(0o700)
    children=[]
    try:
        host,_=desktop.start(tmp,children,True,audit=log)
        send=host.stdin.write
        send(b"S\n")
        time.sleep(3.05)
        send(b"K125 1\nK105 1\nK105 0\nK125 0\n")
        time.sleep(3.0)
        start=log.tell()
        send(b"A1720 720\nK125 1\nB0 1\n")
        time.sleep(.1)
        for i in range(620):
            send(f"A{1720+int(1050*math.sin(i/32)**2)} {720+i%80}\n".encode())
            time.sleep(.016)
        send(b"B0 0\nK125 0\n")
        time.sleep(.2)
        lines=os.pread(log.fileno(),log.tell()-start,start).splitlines()
        rows=[list(map(int,x.split()[1:])) for x in lines if x.startswith(b"audit ")]
        changed=sum(r[0]>500 for r in rows)
        missing=sum(r[1]<300 and r[2]<60 for r in rows)
        late=sum(r[3]<300 and r[4]<60 for r in rows)
        positions=len(set((root/"positions").read_text().splitlines()))
        print("frames",len(rows),"changed",changed,"panel missing",missing,"late",late,
              "Dolphin positions",positions,flush=True)
        assert positions>=15, "Xwayland Dolphin did not move"
        assert len(rows)>450 and not (changed or missing or late)
    finally:
        for p in reversed(children):
            if p.poll() is None:
                p.terminate()
