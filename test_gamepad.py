import struct
import unittest
from unittest.mock import patch

import gamepad_host as gp


class GamepadParserTests(unittest.TestCase):
    def test_clamping_and_mask(self):
        line = "Jffff  -40000 40000\t-32767 32767 -1 256\n"
        for packet in (line, line.encode()):
            self.assertEqual(gp.parse_line(packet),
                             (0x7fff, -32767, 32767, -32767, 32767, 0, 255))

    def test_invalid_lines(self):
        for line in ("", "Jbad", "J0 0 0 0 0 0", "J0 0 0 0 0 0 0 0",
                     "Jzz 0 0 0 0 0 0", "J1 0 0 x 0 0 0", "J1 0 0 0 0 0 1.5"):
            for packet in (line, line.encode()):
                with self.subTest(packet=packet):
                    self.assertIsNone(gp.parse_line(packet))


class VirtualGamepadTests(unittest.TestCase):
    def setUp(self):
        self.pad = gp.VirtualGamepad()
        self.writes = []
        # Decode immediately because the next packet reuses the same buffer.
        def write(fd, data):
            self.writes.append([event[2:] for event in struct.iter_unpack("<qqHHi", data)])
            return len(data)

        for target in ("os", "fcntl"):
            mock = patch.object(gp, target)
            self.addCleanup(mock.stop)
            mock.start()
        gp.os.open.return_value = 42
        gp.os.write.side_effect = write
        self.addCleanup(self.pad.close)

    def test_full_sync_then_deltas(self):
        self.pad.handle(b"J0 0 0 0 0 0 0")
        syn = (gp.EV_SYN, gp.SYN_REPORT, 0)
        codes = (gp.ABS_X, gp.ABS_Y, gp.ABS_RX, gp.ABS_RY, gp.ABS_Z, gp.ABS_RZ,
                 gp.ABS_HAT0X, gp.ABS_HAT0Y)
        self.assertEqual(self.writes.pop(), [(gp.EV_ABS, c, 0) for c in codes] + [syn])
        self.pad.handle("J0 0 0 0 0 0 0")
        self.pad.handle("Jbad")
        gp.os.write.assert_called_once()

        self.pad.handle("J1 0 0 0 0 0 0")
        self.pad.handle("J1 0 0 -12 0 0 300")
        self.pad.handle("J1 0 0 -12 0 0 255")
        self.pad.handle("J4800 0 0 -12 0 0 255")
        self.assertEqual(self.writes, [
            [(gp.EV_KEY, gp.BTN_SOUTH, 1), syn],
            [(gp.EV_ABS, gp.ABS_RX, -12), (gp.EV_ABS, gp.ABS_RZ, 255), syn],
            [(gp.EV_KEY, gp.BTN_SOUTH, 0), (gp.EV_ABS, gp.ABS_HAT0X, 1),
             (gp.EV_ABS, gp.ABS_HAT0Y, -1), syn],
        ])

    def test_close_reopen_resends_full_state(self):
        line = b"J57ff 1 2 3 4 5 6"
        self.pad.handle(line)
        self.pad.close()
        self.pad.handle(line)
        self.assertEqual(gp.os.open.call_count, 2)
        self.assertEqual(len(self.writes[0]), 11 + 8 + 1)
        self.assertEqual(self.writes[0], self.writes[1])

    def test_failed_write_retries_identical_packet(self):
        line = b"J1 10 0 0 0 0 0"
        write = gp.os.write.side_effect
        gp.os.write.side_effect = BlockingIOError()
        self.pad.handle(line)
        gp.os.write.side_effect = write
        self.pad.handle(line)
        self.assertEqual(len(self.writes[0]), 1 + 8 + 1)


if __name__ == "__main__":
    unittest.main()
