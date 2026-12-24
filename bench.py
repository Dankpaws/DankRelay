"""Time the producer and host without decoder backpressure, then verify output."""
import subprocess
import sys
import tempfile
import numpy as np

shm = "--shm" in sys.argv
dma = "--dma" in sys.argv
mode = "--dma-paced" if dma else "--shm-paced" if shm else "--paced"
with tempfile.TemporaryFile() as records:
    run = subprocess.run(["./probe", mode], stdout=records, stderr=subprocess.PIPE,
                         timeout=30, text=True)
    if run.returncode:
        sys.exit(run.stderr[-500:] or "probe failed")
    records.seek(0)
    subprocess.run([sys.executable, "verify.py", "--paced"] + (["--dma"] if dma else []), stdin=records, check=True)

lines = run.stderr.splitlines()
print(lines[0])
def samples(key, count):
    values = [float(line.split()[1]) for line in lines if line.startswith(key+" ")]
    if len(values) != count:
        raise ValueError(f"{key}: expected {count}, got {len(values)}")
    return np.array(values)

if shm:
    first = ("upload", samples("upload_ms", 602)[2:])
else:
    samples("upload_ms", 0)
    if samples("tile_readback_bytes", 1)[0] != 2048:
        sys.exit("unexpected tile size")
    first = ("GL finish", samples("finish_ms", 602)[2:]) if dma else ("ready wait", samples("wait_ms", 602)[2:])
slots = samples("slot_ms", 600)
stages = [("GPU stage", samples("stage_ms", 601)[1:])] if dma else []
for key, data in [first, *stages,
                  ("NVENC", samples("encode_ms", 601)[1:]), ("slot", slots)]:
    print(key, "ms p50/p95/p99/max", np.percentile(data,[50,95,99,100]).round(4))
missed = np.count_nonzero(slots > 1000/60)
print(f"{missed}/600 missed 60 Hz deadlines")
if missed:
    sys.exit(1)
