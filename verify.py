"""Replay local records against an independent expected scene."""
import sys
import av
import numpy as np

if not __debug__:
    raise RuntimeError("Replay assertions must be enabled")
stream = sys.stdin.buffer
av1 = "--av1" in sys.argv
decoder = av.CodecContext.create("libdav1d" if av1 else "hevc", "r")
decoder.thread_count = 1
canvas = None
video_kind = "A" if av1 else "V"
sizes = dict(I=0, T=0, V=0, A=0)
for index in range(603 if "--paced" in sys.argv else 63):
    fields = stream.readline().split()
    if len(fields) != 7:
        raise ValueError(f"missing record {index}")
    seq, kind, *rect = fields
    kind = kind.decode()
    x, y, w, h, size = map(int, rect)
    assert int(seq) == index
    assert kind == {1: "I", 2: "T"}.get(index, video_kind)
    payload = stream.read(size)
    assert len(payload) == size
    sizes[kind] += size
    if kind == "I":
        assert size == 0
    elif kind == "T":
        assert (x, y, w, h) == (3424, 1408, 16, 32)
        canvas[y:y+h, x:x+w] = np.frombuffer(payload, np.uint8).reshape(h, w, 4)[:, :, :3]
        expected = np.full((32, 16, 3), 34, np.uint8)
        expected[:3] = expected[-3:] = expected[:, 6:10] = 255
        np.testing.assert_array_equal(canvas[-32:, -16:], expected)
    else:
        assert (x, y, w, h) == (0, 0, 3440, 1440)
        frame, = decoder.decode(av.Packet(payload))
        assert (frame.width, frame.height) == (w, h)
        canvas = frame.to_ndarray(format="bgr24")
        if "--dma" in sys.argv:
            assert frame.colorspace == 1 and frame.color_range == 1
            for y, color in [(32, [0, 0, 255]), (-32, [255, 0, 0])]:
                np.testing.assert_allclose(canvas[y, 64], color, atol=15)
        # Stripe centers and the former glyph must reflect the new video base.
        xs = np.arange(16, w, 32)
        expected = np.where(((xs + index * 32) // 128) % 2, 221, 34)
        assert np.max(np.abs(canvas[720, xs, 0] - expected)) < 12
        assert abs(int(canvas[-10, -8, 0]) - (221 if ((3432+32*index)//128)%2 else 34)) < 12
assert stream.read() == b"complete\n"
print(f"Verified {index-1} {'AV1' if av1 else 'HEVC'} frames, idle and exact glyph. Payload bytes:", sizes)
