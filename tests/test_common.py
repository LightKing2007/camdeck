"""Unit tests for shared CLI helpers and argument parsing."""

from __future__ import annotations

import argparse
import unittest

from camdeck import APP_NAME, __version__
from camdeck.cli import build_parser
from camdeck.common import DEFAULT_MODE, mode_argument


class TestCommon(unittest.TestCase):
    def test_version_and_app_name(self) -> None:
        self.assertEqual(APP_NAME, "CamDeck")
        self.assertEqual(__version__.count("."), 2)

    def test_mode_argument_valid(self) -> None:
        cases = [
            ("1920x1080@30", ("1920x1080", "30")),
            ("1600x1200@29.97", ("1600x1200", "29.97")),
            ("640x480@1", ("640x480", "1")),
            ("3840x2160@120", ("3840x2160", "120")),
            (" 1280x720@60 ", ("1280x720", "60")),
        ]
        for raw, expected in cases:
            with self.subTest(raw=raw):
                self.assertEqual(mode_argument(raw), expected)

    def test_mode_argument_invalid(self) -> None:
        invalid_cases = [
            "",
            "1920x1080",
            "0x1080@30",
            "1920x0@30",
            "1920x1080@0",
            "1920x1080@0.5",
            "1920x1080@481",
            "1920x1080@abc",
        ]
        for raw in invalid_cases:
            with self.subTest(raw=raw):
                with self.assertRaises(argparse.ArgumentTypeError):
                    mode_argument(raw)

    def test_cli_parser_defaults(self) -> None:
        parser = build_parser()
        args = parser.parse_args([])
        self.assertFalse(args.list)
        self.assertFalse(args.check)
        self.assertEqual(args.device, "")
        self.assertEqual(args.mode, DEFAULT_MODE)

    def test_cli_parser_check_flags(self) -> None:
        parser = build_parser()
        args = parser.parse_args(["--check", "--device", "USB", "--mode", "1280x720@60"])
        self.assertTrue(args.check)
        self.assertEqual(args.device, "USB")
        self.assertEqual(args.mode, ("1280x720", "60"))


if __name__ == "__main__":
    unittest.main()
