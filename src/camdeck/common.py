"""Shared CLI helpers and validation utilities."""

from __future__ import annotations

import argparse
import re

DEFAULT_MODE: tuple[str, str] = ("1920x1080", "30")


def mode_argument(value: str) -> tuple[str, str]:
    """Validate and split a `WIDTHxHEIGHT@FPS` mode string."""
    match = re.fullmatch(
        r"([1-9][0-9]{0,4}x[1-9][0-9]{0,4})@([0-9]{1,3}(?:\.[0-9]{1,3})?)",
        value.strip(),
    )
    if not match or not 1.0 <= float(match.group(2)) <= 480.0:
        raise argparse.ArgumentTypeError("请输入 宽x高@fps，例如 1920x1080@30。")
    return match.group(1), match.group(2)
