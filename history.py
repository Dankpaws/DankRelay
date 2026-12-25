"""Owner-only, volatile Plasma performance history. No frame or input data."""
import atexit
from collections import deque
import ctypes as c
import json
import os
from pathlib import Path
import selectors
import socket
import subprocess
import sys
import time

ROOT=Path(os.environ["XDG_RUNTIME_DIR"])/"dankrelay-plasma"
FIELDS=("interval_ms","video","patches","image_bytes","presentations",
        "gap_p50_us","gap_p95_us","gap_p99_us","mac_p50_us","mac_p95_us",
        "mac_p99_us","mac_audio_drops","bridge_audio_drops","refreshes","recoveries")


def ensure():
    try:
        with socket.socket(socket.AF_UNIX,socket.SOCK_SEQPACKET) as client:
            client.settimeout(.2)
            client.connect(str(ROOT/"history.sock"))
    except OSError:
        subprocess.run(["systemd-run","--user","--quiet","--collect","--unit=dankrelay-history",
                        "--property=BindsTo=dankrelay-plasma.service",
                        "--property=After=dankrelay-plasma.service",
                        "--property=Restart=on-failure","/usr/bin/python3",
                        str(Path(__file__).resolve()),"--serve"],timeout=3,check=False)


_client=None
_client_root=None


@atexit.register
def _disconnect():
    global _client
    if _client is not None:
        _client.close()
        _client=None


def publish(line,counters,root=ROOT):
    """Counters accumulate through a missed report. Never hold up input."""
    global _client,_client_root
    if len(line)>192 or len(line.split())!=len(FIELDS)-3:
        return
    if root!=_client_root:
        _disconnect()
        _client_root=root
    packet=line+b" "+b" ".join(str(n).encode() for n in counters)
    # Retry a stale connection once, including against a one-shot server.
    for _ in range(2):
        cached=_client is not None
        try:
            if not cached:
                _client=socket.socket(socket.AF_UNIX,socket.SOCK_SEQPACKET)
                _client.setblocking(False)
                _client.connect(str(root/"history.sock"))
            _client.sendall(packet)
            counters[:]=[0,0,0]
            return
        except BlockingIOError:
            if not cached:
                _disconnect()
            return  # Keep an established socket under backpressure.
        except OSError:
            _disconnect()
            if not cached:
                return


def gpu_reader():
    try:
        lib=c.CDLL("libnvidia-ml.so.1")
        device=c.c_void_p()
        if lib.nvmlInit_v2():
            return dict
        pci=os.environ.get("DR_GPU_PCI")
        rc=(lib.nvmlDeviceGetHandleByPciBusId_v2(pci.encode(),c.byref(device)) if pci
            else lib.nvmlDeviceGetHandleByIndex_v2(0,c.byref(device)))
        if rc:
            return dict
        utilization=lib.nvmlDeviceGetUtilizationRates
        encoder=lib.nvmlDeviceGetEncoderUtilization
        memory=lib.nvmlDeviceGetMemoryInfo
    except (OSError,AttributeError):
        return dict

    util=(c.c_uint*2)()
    mem=(c.c_ulonglong*3)()
    enc,period=c.c_uint(),c.c_uint()

    def sample():
        result={}
        if not utilization(device,util):
            result["gpu_pct"]=util[0]
        if not encoder(device,c.byref(enc),c.byref(period)):
            result["encoder_pct"]=enc.value
        if not memory(device,mem):
            result["vram_mib"]=mem[2]//1048576
        return result
    return sample


def parse(packet):
    parts=packet.split()
    if len(parts)!=len(FIELDS):
        return
    try:
        values=list(map(int,parts))
    except ValueError:
        return
    if not 0<values[0]<=3600000 or any(n<(-1 if 5<=i<=10 else 0) or n>2**40
                                         for i,n in enumerate(values)):
        return
    row={k:None if n==-1 else n for k,n in zip(FIELDS,values)}
    row["video_fps"]=round(values[1]*1000/values[0],2)
    row["image_mbps"]=round(values[3]*.008/values[0],3)
    return row


def expire(rows,now):
    while rows and now-rows[0][0]>=1800:
        rows.popleft()


def serve(root=ROOT):
    rows=deque(maxlen=1800)
    gpu=gpu_reader()
    path=root/"history.sock"
    with socket.socket(socket.AF_UNIX,socket.SOCK_SEQPACKET) as listener:
        path.unlink(missing_ok=True)
        listener.bind(str(path))
        path.chmod(0o600)
        listener.listen(8)
        selector=selectors.DefaultSelector()
        selector.register(listener,selectors.EVENT_READ)
        try:
            while True:
                expire(rows,time.clock_gettime(time.CLOCK_BOOTTIME))
                for key,_ in selector.select(1):
                    conn=key.fileobj
                    if conn is listener:
                        try:
                            client,_=listener.accept()
                        except OSError:
                            continue
                        client.settimeout(.2)
                        selector.register(client,selectors.EVENT_READ)
                        continue
                    try:
                        data=conn.recv(512)
                        now=time.clock_gettime(time.CLOCK_BOOTTIME)
                        expire(rows,now)
                        if data.startswith(b"?"):
                            seconds=min(1800,max(1,int(data[1:])))
                            for stamp,row in rows:
                                if now-stamp<seconds:
                                    conn.sendall(row)
                        elif row:=parse(data):
                            row.update(gpu(),unix_ms=time.time_ns()//1000000)
                            rows.append((now,json.dumps(row,separators=(",",":")).encode()))
                            continue  # Publishers can send more reports.
                    except (OSError,ValueError):
                        pass
                    selector.unregister(conn)
                    conn.close()
        finally:
            for key in selector.get_map().values():
                if key.fileobj is not listener:
                    key.fileobj.close()
            selector.close()
            path.unlink(missing_ok=True)


def read(seconds=1800,root=ROOT):
    with socket.socket(socket.AF_UNIX,socket.SOCK_SEQPACKET) as client:
        client.settimeout(3)
        client.connect(str(root/"history.sock"))
        client.sendall(f"?{seconds}".encode())
        while packet:=client.recv(4096):
            yield json.loads(packet)


if __name__=="__main__":
    if sys.argv[1:]==["--serve"]:
        serve()
    else:
        for record in read(int(sys.argv[1]) if len(sys.argv)>1 else 1800):
            print(json.dumps(record))
