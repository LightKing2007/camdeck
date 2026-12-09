"""Command-line entrypoint for CamDeck on macOS and Windows."""

from __future__ import annotations

import argparse
import sys

from camdeck import APP_NAME, __version__
from camdeck.common import DEFAULT_MODE, mode_argument


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="camdeck",
        description=f"{APP_NAME} — macOS / Windows 摄像头实时预览、硬件参数控制与拍照工具。",
    )
    parser.add_argument(
        "-V", "--version", action="version", version=f"{APP_NAME} {__version__}"
    )
    actions = parser.add_mutually_exclusive_group()
    actions.add_argument(
        "--list",
        action="store_true",
        help="列出可用摄像头及其支持的分辨率、帧率和硬件参数",
    )
    actions.add_argument(
        "--check",
        action="store_true",
        help="读取实际采集尺寸与帧率（需要摄像头权限）",
    )
    parser.add_argument(
        "--device",
        default="",
        help="--check 使用的摄像头名称片段，默认自动选择",
    )
    parser.add_argument(
        "--mode",
        type=mode_argument,
        default=DEFAULT_MODE,
        help="--check 使用的 宽x高@fps（默认 1920x1080@30）",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if not args.check and (args.device or args.mode != DEFAULT_MODE):
        parser.error("--device 和 --mode 仅用于 --check。")

    if sys.platform == "win32":
        try:
            from camdeck.windows import run
        except ModuleNotFoundError as error:
            if error.name in {"PIL", "imageio_ffmpeg"}:
                parser.exit(1, "请先运行 py -m pip install -r requirements-windows.txt。\n")
            if error.name in {"tkinter", "_tkinter"}:
                parser.exit(1, "请安装包含 Tcl/Tk 组件的 Windows Python。\n")
            raise
        return run(args)

    if sys.platform == "darwin":
        from camdeck.macos import run

        return run(args)

    parser.error(f"{APP_NAME} 目前仅支持 macOS 和 Windows。")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
