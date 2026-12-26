"""Default Windows render endpoint loopback and DankRelay audio framing."""
from contextlib import ExitStack
import ctypes as ct
import sys
import time
import uuid

BLOCK = 1920  # 480 stereo s16 frames
SILENCE = bytes(BLOCK)


class OpusEncoder:
    """Encode 10 ms stereo 48 kHz s16le PCM blocks into low-delay 128 kbps Opus."""
    def __init__(self):
        import av
        import numpy as np
        self._av = av
        self._np = np
        self.codec = av.CodecContext.create("libopus", "w")
        self.codec.sample_rate = 48000
        self.codec.layout = "stereo"
        self.codec.format = "s16"
        self.codec.bit_rate = 128000
        self.codec.options = {"frame_duration": "10", "application": "lowdelay", "vbr": "off"}
        self.codec.open()
        self.pts = 0

    def encode(self, pcm_bytes):
        samples = self._np.frombuffer(pcm_bytes, dtype=self._np.int16).reshape(1, 960)
        frame = self._av.AudioFrame.from_ndarray(samples, format="s16", layout="stereo")
        frame.sample_rate = 48000
        frame.pts = self.pts
        self.pts += 480
        packets = self.codec.encode(frame)
        return bytes(packets[0]) if packets else b""


def records(chunks, encoder=None):
    """Reblock variable WASAPI packets, timestamping the end of each block."""
    pcm = bytearray()
    opus_tail = 0
    for chunk in chunks:
        pcm.extend(chunk)
        now = time.perf_counter_ns()
        while len(pcm) >= BLOCK:
            block = bytes(pcm[:BLOCK])
            del pcm[:BLOCK]
            stamp = now - len(pcm) * 1_000_000_000 // 192000
            active = block != SILENCE
            if encoder is None:
                payload = block if active else b""
                tag = "pcm"
            else:
                tag = "opus"
                if active:
                    opus_tail = 5
                if active or opus_tail:
                    if not active:
                        opus_tail -= 1
                    payload = encoder.encode(block)
                    if not payload:
                        continue
                else:
                    payload = b""
            yield f"{tag} {stamp} {len(payload)}\n".encode() + payload


def stream(stop, opus, emit):
    """Run on the capture thread, including COM initialization and teardown."""
    encoder = None
    if opus:
        try:
            encoder = OpusEncoder()
        except Exception:
            pass  # The viewer accepts raw PCM too.
    try:
        for packet in records(capture(stop), encoder):
            if stop.is_set():
                break
            emit(packet)
    except Exception:
        if not stop.is_set():
            emit(b"audio-off\n")


class WaveFormatEx(ct.Structure):
    _pack_ = 1
    _fields_ = [
        ("tag", ct.c_uint16), ("channels", ct.c_uint16),
        ("rate", ct.c_uint32), ("bytes_per_second", ct.c_uint32),
        ("alignment", ct.c_uint16), ("bits", ct.c_uint16), ("extra", ct.c_uint16),
    ]


def _guid(value):
    return (ct.c_byte * 16).from_buffer_copy(uuid.UUID(value).bytes_le)


def _check(hr):
    if hr < 0:
        raise OSError(f"WASAPI HRESULT 0x{hr & 0xffffffff:08x}")


def _method(obj, index, *argtypes):
    """Bind a COM vtable entry retaining the interface pointer as 'this'."""
    table = ct.cast(obj, ct.POINTER(ct.POINTER(ct.c_void_p)))[0]
    func = ct.WINFUNCTYPE(ct.c_long, ct.c_void_p, *argtypes)(table[index])
    return lambda *args: func(obj, *args)


def capture(stop):
    if sys.platform != "win32":
        raise OSError("WASAPI unavailable")

    ptr, uint, ticks = ct.c_void_p, ct.c_uint32, ct.c_int64
    ole = ct.WinDLL("ole32")
    ole.CoInitializeEx.argtypes = [ptr, uint]
    ole.CoCreateInstance.argtypes = [ptr, ptr, uint, ptr, ptr]
    ole.CoUninitialize.restype = None
    clsid = _guid("BCDE0395-E52F-467C-8E3D-C4579291692E")
    iid_enum = _guid("A95664D2-9614-4F35-A746-DE8DB63617E6")
    iid_audio = _guid("1CB9AD4C-DBFA-4C32-B178-C2F568A703B2")
    iid_capture = _guid("C8ADBD64-E71E-48A0-A4DE-185C395CD317")
    loopback = 0x00020000
    autoconvert_pcm = 0x80000000
    src_default_quality = 0x08000000

    with ExitStack() as cleanup:
        _check(ole.CoInitializeEx(None, 0))  # COINIT_MULTITHREADED
        cleanup.callback(ole.CoUninitialize)

        def acquire(func, *args):
            obj = ptr()
            _check(func(*args, ct.byref(obj)))
            cleanup.callback(_method(obj, 2))  # IUnknown::Release
            return obj

        enumerator = acquire(ole.CoCreateInstance, clsid, None, 1, iid_enum)
        device = acquire(_method(enumerator, 4, uint, uint, ptr), 0, 0)  # eRender, eConsole
        audio = acquire(_method(device, 3, ptr, uint, ptr, ptr), iid_audio, 1, None)
        fmt = WaveFormatEx(1, 2, 48000, 192000, 4, 16, 0)
        initialize = _method(audio, 3, uint, uint, ticks, ticks, ptr, ptr)
        _check(initialize(0, loopback | autoconvert_pcm | src_default_quality,
                          1_000_000, 0, ct.byref(fmt), None))  # shared, 100 ms buffer
        client = acquire(_method(audio, 14, ptr, ptr), iid_capture)  # GetService
        get_buffer = _method(client, 3, ptr, ptr, ptr, ptr, ptr)
        release = _method(client, 4, uint)
        next_size = _method(client, 5, ptr)
        data, frames, flags = ptr(), uint(), uint()
        _check(_method(audio, 10)())  # Start
        cleanup.callback(_method(audio, 11))  # Stop

        while not stop.is_set():
            _check(next_size(ct.byref(frames)))
            if not frames.value:
                stop.wait(0.003)
                continue
            _check(get_buffer(ct.byref(data), ct.byref(frames), ct.byref(flags), None, None))
            if not frames.value:
                continue
            try:
                size = frames.value * 4
                # AUDCLNT_BUFFERFLAGS_SILENT permits a null data pointer.
                chunk = bytes(size) if flags.value & 2 else ct.string_at(data, size)
            finally:
                _check(release(frames.value))
            yield chunk
