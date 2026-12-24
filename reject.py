"""A malformed test plane must be refused before import and encoding."""
import os
import subprocess

run = subprocess.run(["./probe", "--dma"], capture_output=True, timeout=20,
                     env={**os.environ, "DR_TEST_BAD_STRIDE": "1"})
if (run.returncode != 1 or run.stdout or b"unsupported DMA-BUF layout" not in run.stderr
        or b"encode_ms" in run.stderr):
    raise RuntimeError(f"bad stride was not cleanly rejected: {run.stderr[-300:]!r}")
print("Verified invalid DMA-BUF stride rejected before encoding")
