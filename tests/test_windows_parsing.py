"""Cross-platform unit tests for Windows DirectShow parsing and PPM pipe reading."""

from __future__ import annotations

import io
import unittest

from camdeck.windows import (
    Camera,
    Format,
    camera_rates,
    choose_camera,
    fps_text,
    parse_cameras,
    parse_formats,
    read_pixels,
    size_text,
    supports_rate,
)

SAMPLE_DSHOW_DEVICES = """\
[dshow @ 000001] "Integrated Webcam" (video)
[dshow @ 000001]   Alternative name "@device_pnp_\\\\?\\usb#vid_04f2&pid_b6d9"
[dshow @ 000001] "Microphone Array" (audio)
[dshow @ 000001] "DECXIN Camera" (none)
[dshow @ 000001]   Alternative name "@device_pnp_\\\\?\\usb#vid_1234&pid_5678"
"""

SAMPLE_DSHOW_OPTIONS = """\
[dshow @ 000001]   vcodec=mjpeg  min s=1600x1200 fps=5 max s=1600x1200 fps=30
[dshow @ 000001]   pixel_format=yuyv422  min s=640x480 fps=15 max s=640x480 fps=30
[dshow @ 000001]   vcodec=mjpeg  min s=1920x1080 fps=15 max s=1920x1080 fps=60
"""


class ChunkedStream:
    """Simulates a pipe that returns at most `chunk_size` bytes per read()."""

    def __init__(self, data: bytes, chunk_size: int = 3):
        self._buf = io.BytesIO(data)
        self._chunk_size = chunk_size

    def readline(self, size: int = -1) -> bytes:
        return self._buf.readline(size)

    def read(self, size: int = -1) -> bytes:
        if size < 0:
            return self._buf.read()
        return self._buf.read(min(size, self._chunk_size))


class TestWindowsParsing(unittest.TestCase):
    def test_parse_cameras(self) -> None:
        cams = parse_cameras(SAMPLE_DSHOW_DEVICES)
        self.assertEqual(len(cams), 2)
        self.assertEqual(
            cams[0], Camera("Integrated Webcam", r"@device_pnp_\\?\usb#vid_04f2&pid_b6d9")
        )
        self.assertEqual(
            cams[1], Camera("DECXIN Camera", r"@device_pnp_\\?\usb#vid_1234&pid_5678")
        )

    def test_parse_formats_and_rates(self) -> None:
        formats = parse_formats(SAMPLE_DSHOW_OPTIONS)
        self.assertEqual(len(formats), 3)
        self.assertEqual([fmt.size for fmt in formats], [(640, 480), (1600, 1200), (1920, 1080)])
        self.assertEqual(camera_rates(formats, (1600, 1200)), [5.0, 15, 24, 25, 30.0])
        self.assertEqual(camera_rates(formats, (1920, 1080)), [15.0, 24, 25, 30, 50, 60.0])

    def test_supports_rate_tolerance(self) -> None:
        fmt = Format((1920, 1080), 15.0, 30.0, "-c:v", "mjpeg")
        self.assertTrue(supports_rate(fmt, 30.0))
        self.assertTrue(supports_rate(fmt, 30.0005))
        self.assertFalse(supports_rate(fmt, 60.0))

    def test_choose_camera(self) -> None:
        found = [
            Camera("Built-in", "id1"),
            Camera("DECXIN USB Camera", "id2"),
        ]
        self.assertEqual(choose_camera(found), found[1])
        self.assertEqual(choose_camera(found, "built"), found[0])
        with self.assertRaises(RuntimeError):
            choose_camera(found, "nonexistent")

    def test_read_pixels_handles_short_reads(self) -> None:
        expected_pixels = bytes(range(12))  # 2x2 RGB = 12 bytes
        ppm = b"P6\n2 2\n255\n" + expected_pixels
        stream = ChunkedStream(ppm, chunk_size=5)
        self.assertEqual(read_pixels(stream, (2, 2)), expected_pixels)
        self.assertIsNone(read_pixels(stream, (2, 2)))

    def test_read_pixels_validation_errors(self) -> None:
        with self.assertRaisesRegex(ValueError, "格式无效"):
            read_pixels(io.BytesIO(b"P3\n2 2\n255\n"), (2, 2))
        with self.assertRaisesRegex(ValueError, "不一致"):
            read_pixels(io.BytesIO(b"P6\n4 4\n255\n"), (2, 2))
        with self.assertRaisesRegex(ValueError, "不完整"):
            read_pixels(io.BytesIO(b"P6\n2 2\n255\n12345"), (2, 2))

    def test_formatting_helpers(self) -> None:
        self.assertEqual(size_text((1920, 1080)), "1920x1080")
        self.assertEqual(fps_text(30.0), "30")
        self.assertEqual(fps_text(29.97), "29.97")


if __name__ == "__main__":
    unittest.main()
