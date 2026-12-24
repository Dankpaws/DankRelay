"""Virtual stereo output scoped to one DankRelay Plasma runtime."""
import os
from pathlib import Path
import subprocess as sp
import sys
import time


def environment(runtime):
    return dict(PATH="/usr/bin:/bin",LANG="C.UTF-8",HOME=str(runtime),
                XDG_RUNTIME_DIR=str(runtime),XDG_CONFIG_HOME=str(runtime/"sound-config"),
                PIPEWIRE_RUNTIME_DIR=str(runtime),PULSE_SERVER="unix:"+str(runtime/"pulse/native"),
                DBUS_SESSION_BUS_ADDRESS=os.environ["DBUS_SESSION_BUS_ADDRESS"])


def serve(runtime):
    env=environment(runtime)
    config=Path(env["XDG_CONFIG_HOME"])/"pipewire"
    config.mkdir(mode=0o700,parents=True,exist_ok=True)
    # Only the base configuration: Fedora's optional discovery snippets can
    # otherwise add network speakers to this private graph.
    for name in ("pipewire.conf","pipewire-pulse.conf","client.conf"):
        (config/name).write_text((Path("/usr/share/pipewire")/name).read_text())
    (config/"pipewire.conf.d").mkdir(exist_ok=True)
    (config/"pipewire.conf.d/relay.conf").write_text("""
context.properties = { default.clock.rate = 48000 default.clock.quantum = 256 }
context.objects = [
    { factory = adapter args = {
        factory.name = support.null-audio-sink
        node.name = dankrelay
        node.description = "DankRelay Stereo"
        media.class = "Audio/Sink"
        audio.position = [ FL FR ]
    } }
]
""")
    children=[]
    try:
        for args in (["pipewire"],["wireplumber","--profile","policy"],["pipewire-pulse"]):
            child_env=env if args[0]=="wireplumber" else dict(env,PIPEWIRE_CONFIG_DIR=str(config))
            children.append(sp.Popen(args,env=child_env,stdin=sp.DEVNULL,stdout=sp.DEVNULL))
            if args[0]=="pipewire":
                for _ in range(100):
                    if (runtime/"pipewire-0").is_socket():
                        break
                    time.sleep(.02)
                else:
                    raise RuntimeError("Private PipeWire startup failed")
        while all(p.poll() is None for p in children) and runtime.is_dir():
            time.sleep(1)
    finally:
        for p in reversed(children):
            if p.poll() is None:
                p.terminate()
        for p in reversed(children):
            if p.poll() is None:
                try:
                    p.wait(timeout=2)
                except sp.TimeoutExpired:
                    p.kill()
                    p.wait(timeout=1)
    raise SystemExit(1)


def capture(runtime):
    # Explicit server and monitor: never fall back to the workstation or a mic.
    return sp.Popen(["parec","--raw","--format=s16le","--rate=48000","--channels=2",
                     "--device=dankrelay.monitor","--latency-msec=10","--process-time-msec=5"],
                    env=environment(runtime),stdin=sp.DEVNULL,stdout=sp.PIPE,
                    stderr=sp.DEVNULL,bufsize=0)


def ensure(runtime):
    """Tie lifetime to Plasma, independently of a viewer or bridge process."""
    if not (runtime/"pulse/native").is_socket():
        sp.run(["systemd-run","--user","--quiet","--collect","--unit=dankrelay-audio",
                "--property=BindsTo=dankrelay-plasma.service",
                "--property=After=dankrelay-plasma.service","--property=TimeoutStopSec=3",
                "dbus-run-session","--","/usr/bin/python3",str(Path(__file__).resolve()),
                str(runtime)],timeout=4,check=False)
    for _ in range(60):
        if (runtime/"pulse/native").is_socket():
            return
        time.sleep(.025)
    raise RuntimeError("Audio server not ready")


if __name__=="__main__":
    serve(Path(sys.argv[1]))
