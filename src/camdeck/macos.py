"""macOS launcher and on-demand native builder for CamDeck."""

from __future__ import annotations

import argparse
import hashlib
import json
import plistlib
import subprocess
import sys
from pathlib import Path

from camdeck import APP_NAME, BUNDLE_ID, __version__


def _repo_root() -> Path:
    return Path(__file__).resolve().parents[2]


def _native_source_path() -> Path:
    return _repo_root() / "macos" / "src" / "main.m"


def _app_info() -> dict[str, object]:
    return {
        "CFBundleDevelopmentRegion": "zh_CN",
        "CFBundleDisplayName": APP_NAME,
        "CFBundleName": APP_NAME,
        "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleExecutable": APP_NAME,
        "CFBundleIconFile": "AppIcon",
        "CFBundlePackageType": "APPL",
        "CFBundleVersion": __version__,
        "CFBundleShortVersionString": __version__,
        "NSCameraUsageDescription": "显示本地实时预览，并按你选择的位置保存照片。",
        "NSHighResolutionCapable": True,
    }


def _find_prebuilt_app() -> tuple[Path, Path] | None:
    """Return a prebuilt CamDeck.app if present in dist/ or /Applications."""
    candidates = [
        _repo_root() / "dist" / f"{APP_NAME}.app",
        Path("/Applications") / f"{APP_NAME}.app",
    ]
    for app in candidates:
        executable = app / "Contents" / "MacOS" / APP_NAME
        if executable.is_file():
            return app, executable
    return None


def build_app() -> tuple[Path, Path]:
    """Compile macos/src/main.m into a local .app bundle if needed."""
    import fcntl

    source = _native_source_path()
    if not source.is_file():
        prebuilt = _find_prebuilt_app()
        if prebuilt is not None:
            return prebuilt
        raise FileNotFoundError(f"未找到 macOS 原生源码 {source} 或预编译的 {APP_NAME}.app。")

    build_dir = _repo_root() / ".camdeck-build"
    build_dir.mkdir(parents=True, exist_ok=True)
    source_bytes = source.read_bytes()
    plist_bytes = plistlib.dumps(_app_info())
    fingerprint = hashlib.sha256(source_bytes + plist_bytes).hexdigest()

    app = build_dir / f"{APP_NAME}.app"
    info = app / "Contents" / "Info.plist"
    executable = app / "Contents" / "MacOS" / APP_NAME
    stamp = build_dir / "build-id"

    with (build_dir / "build.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if executable.is_file() and info.is_file() and stamp.is_file() and stamp.read_text() == fingerprint:
            return app, executable

        executable.parent.mkdir(parents=True, exist_ok=True)
        resources_dir = app / "Contents" / "Resources"
        resources_dir.mkdir(parents=True, exist_ok=True)
        icon_src = _repo_root() / "macos" / "Resources" / "AppIcon.icns"
        if icon_src.is_file():
            (resources_dir / "AppIcon.icns").write_bytes(icon_src.read_bytes())
        info.write_bytes(plist_bytes)
        pending = build_dir / f"{APP_NAME}.pending"
        print(f"正在编译 macOS 原生组件 {APP_NAME}…", file=sys.stderr)
        subprocess.run(
            [
                "/usr/bin/xcrun",
                "clang",
                "-fobjc-arc",
                "-O2",
                "-Wall",
                "-Wextra",
                "-Wno-unused-parameter",
                "-Wno-deprecated-declarations",
                f"-DCAMDECK_VERSION=\"{__version__}\"",
                "-fmodules-cache-path=" + str(build_dir / "clang-cache"),
                "-Xlinker",
                "-sectcreate",
                "-Xlinker",
                "__TEXT",
                "-Xlinker",
                "__info_plist",
                "-Xlinker",
                str(info),
                str(source),
                "-framework",
                "AppKit",
                "-framework",
                "AVFoundation",
                "-framework",
                "CoreMedia",
                "-framework",
                "CoreMediaIO",
                "-framework",
                "CoreVideo",
                "-framework",
                "QuartzCore",
                "-framework",
                "IOKit",
                "-framework",
                "CoreImage",
                "-framework",
                "ImageIO",
                "-o",
                str(pending),
            ],
            check=True,
        )
        pending.replace(executable)
        subprocess.run(
            ["/usr/bin/codesign", "--force", "--sign", "-", str(app)],
            check=True,
            capture_output=True,
            text=True,
        )
        stamp.write_text(fingerprint)
    return app, executable


def print_devices(executable: Path) -> int:
    result = subprocess.run([executable, "list"], stdout=subprocess.PIPE, text=True)
    if not result.stdout.strip():
        print("当前进程未发现可用摄像头。请在 macOS 的「终端」中运行。", file=sys.stderr)
        return result.returncode or 1
    devices = json.loads(result.stdout)
    if not devices:
        print("当前进程未发现可用摄像头。请在 macOS 的「终端」中运行。", file=sys.stderr)
        return result.returncode or 1
    for device in devices:
        print(f"\n{device['name']}")
        sizes = sorted(device["modes"], key=lambda size: tuple(map(int, size.split("x"))))
        for size in sizes:
            rates = ", ".join(f"{fps:g}" for fps in device["modes"][size])
            print(f"  {size:>11}  {rates} fps")
        for control in device["controls"]:
            description = "、".join(control.get("choices", []))
            if "range" in control:
                minimum, maximum, step = control["range"]
                description = f"{minimum}–{maximum}，步进 {step}"
            access = "可调" if control["writable"] else "当前只读"
            print(f"  {control['name']} = {control['value']}（{description}，{access}）")
    return result.returncode


def check_camera(app: Path, device: str, mode: tuple[str, str]) -> int:
    import fcntl

    work = app.parent
    stdout_path = work / "capture-check.json"
    stderr_path = work / "capture-check.log"
    with (work / "capture-check.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        stdout_path.write_text("")
        stderr_path.write_text("")
        subprocess.run(
            [
                "/usr/bin/open",
                "-n",
                "-g",
                "-W",
                "--stdout",
                stdout_path,
                "--stderr",
                stderr_path,
                app,
                "--args",
                "check",
                device,
                *mode,
            ],
            check=True,
        )
        diagnostics = stderr_path.read_text().strip()
        if diagnostics:
            print(diagnostics, file=sys.stderr)
        response = stdout_path.read_text()
    if not response:
        return 1
    info = json.loads(response)
    print(
        f"{info['name']}：采集 {info['width']} × {info['height']}，"
        f"实测 {info['fps']:.1f} fps，设定 {info['requested_fps']:g} fps。"
    )
    return int(f"{info['width']}x{info['height']}" != mode[0])


def run(args: argparse.Namespace) -> int:
    try:
        app, executable = build_app()
        if args.list:
            return print_devices(executable)
        if args.check:
            return check_camera(app, args.device, args.mode)
        subprocess.run(["/usr/bin/open", str(app)], check=True)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"{APP_NAME} 启动失败：{error}", file=sys.stderr)
        if isinstance(error, subprocess.CalledProcessError) and error.stderr:
            print(error.stderr.strip(), file=sys.stderr)
        return 1
    return 0
