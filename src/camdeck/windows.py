"""Windows DirectShow capture, preview, stabilization, and dataset collection for CamDeck."""

from __future__ import annotations

import math
import os
import re
import subprocess
import sys
from collections import deque
from concurrent.futures import Future, ThreadPoolExecutor
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from tempfile import NamedTemporaryFile, TemporaryFile
from threading import Event, Thread
from time import monotonic, sleep
from typing import BinaryIO
from uuid import uuid4

from camdeck import APP_NAME, __version__
from camdeck.dataset import (
    VALID_IMAGE_FORMATS,
    AutoTriggerTracker,
    PresetStore,
    SavedPhotoRecord,
    append_metadata_csv,
    build_photo_path,
    compute_motion,
    compute_sharpness_and_luma,
    count_label_photos,
    sanitize_label,
)
from camdeck.updater import (
    UpdateInfo,
    check_for_update,
    cleanup_update_temp_files,
    download_and_verify,
    launch_windows_installer,
)
from camdeck.windows_uvc import (
    HardwareControl,
    apply_control_map,
    format_control_value,
    read_controls,
    reset_controls_to_default,
    snap_to_step,
    write_control,
)

NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)
DIRECTSHOW = ("-f", "dshow")
PREFERRED_SIZE = (1600, 1200)
PREFERRED_FPS = 30.0
FRAME_TIMEOUT = 8
PROCESS_CLOSE_TIMEOUT = 3.0
STABILIZE_FRAMES = 6
STABILIZE_MAX_WINDOW = 0.65
OVERLAY_MODES = ("无", "中心十字", "九宫格", "1:1 方框")
ZOOM_MODES = ("1× 全景", "2× 中心", "4× 中心", "8× 中心")
ZOOM_FACTORS = {"1× 全景": 1, "2× 中心": 2, "4× 中心": 4, "8× 中心": 8}
ROTATION_MODES = ("0°", "90°", "180°", "270°")
ROTATION_DEGREES = {"0°": 0, "90°": 90, "180°": 180, "270°": 270}
probe_details: deque[str] = deque(maxlen=10)


@dataclass(frozen=True)
class Camera:
    name: str
    identifier: str


@dataclass(frozen=True)
class Format:
    size: tuple[int, int]
    min_fps: float
    max_fps: float
    option: str
    encoding: str
    source_size: tuple[int, int] | None = None


@dataclass(frozen=True)
class Frame:
    sequence: int
    time: float
    size: tuple[int, int]
    rgb: bytes


@dataclass
class PhotoJob:
    root: Path
    folder: Path
    count: int
    interval: float
    single_path: Path | None
    label: str
    format_key: str
    camera_name: str
    after_sequence: int
    next_shot: float
    stabilize: bool = True
    rotation: int = 0
    flip_h: bool = False
    flip_v: bool = False
    saved: int = 0
    writing: Future | None = None
    stopping: bool = False
    pending_path: Path | None = None
    pending_sharpness: float = 0.0
    pending_motion: float = 0.0
    best_frame: Frame | None = None
    best_score: float = -1.0
    best_sharpness: float = 0.0
    best_motion: float = 0.0
    sample_count: int = 0
    sample_started: float = 0.0
    last_sampled_seq: int = 0


def ffmpeg_command(*args: str) -> list[str]:
    from imageio_ffmpeg import get_ffmpeg_exe

    return [get_ffmpeg_exe(), "-hide_banner", "-nostdin", *args]


def probe(*args: str) -> str:
    try:
        result = subprocess.run(
            ffmpeg_command(*args),
            stdin=subprocess.DEVNULL,
            capture_output=True,
            encoding="utf-8",
            errors="replace",
            timeout=FRAME_TIMEOUT,
            creationflags=NO_WINDOW,
        )
    except (OSError, RuntimeError, subprocess.TimeoutExpired) as error:
        probe_details.append(f"{' '.join(args)}\n{error}")
        raise
    report = result.stdout + "\n" + result.stderr
    probe_details.append(f"{' '.join(args)}  [exit {result.returncode}]\n{report.strip()[:6000]}")
    return report


def parse_cameras(report: str) -> list[Camera]:
    cleaned = re.sub(r"^(?:\[[^\]\n]+\][ \t]*)+", "", report, flags=re.MULTILINE)
    devices = re.findall(
        r'^[ \t]*"([^\r\n]+)"\s+\(([^\r\n)]+)\)(?:\r?\n'
        r'[ \t]*Alternative name "([^\r\n]+)")?',
        cleaned,
        flags=re.MULTILINE,
    )
    return [
        Camera(name, identifier or name)
        for name, media_types, identifier in devices
        if "video" in media_types.split(", ") or ("decxin" in name.casefold() and media_types == "none")
    ]


def cameras() -> list[Camera]:
    probe_details.clear()
    report = probe("-sources", "dshow")
    found: list[Camera] = []
    for identifier, name, types in re.findall(
        r"^[ *\t]+(\S+)\s+\[([^\r\n]+)\]\s+\(([^)\r\n]+)\)", report, re.MULTILINE
    ):
        if "video" in types.split(", ") or ("decxin" in name.casefold() and types == "none"):
            found.append(Camera(name, identifier))
    if any("decxin" in cam.name.casefold() for cam in found):
        return found
    for camera in parse_cameras(probe(*DIRECTSHOW, "-list_devices", "true", "-i", "dummy")):
        if all(camera.identifier != existing.identifier for existing in found):
            found.append(camera)
    if not any("decxin" in cam.name.casefold() for cam in found):
        for name in ("DECXIN  Camera", "DECXIN Camera"):
            if parse_formats(probe(*DIRECTSHOW, "-list_options", "true", "-i", f"video={name}")):
                found.append(Camera(name, name))
                break
    if found:
        return found
    raise RuntimeError("采集接口没有列出可用摄像头。请点「复制诊断」查看设备探测结果。")


def parse_formats(report: str) -> list[Format]:
    formats: set[Format] = set()
    for kind, encoding, low_w, low_h, low_fps, high_w, high_h, high_fps in re.findall(
        r"(pixel_format|vcodec)=([\w]+)\s+min s=(\d+)x(\d+) fps=([\d.]+)\s+"
        r"max s=(\d+)x(\d+) fps=([\d.]+)",
        report,
    ):
        minimum, maximum = sorted((float(low_fps), float(high_fps)))
        if minimum <= 0 or maximum <= 0:
            continue
        option = "-pixel_format" if kind == "pixel_format" else "-c:v"
        for size in {(int(low_w), int(low_h)), (int(high_w), int(high_h))}:
            if min(size) > 0:
                formats.add(Format(size, minimum, maximum, option, encoding))
    return sorted(
        formats,
        key=lambda fmt: (
            fmt.size,
            fmt.encoding != "mjpeg",
            fmt.option != "-pixel_format",
            fmt.encoding,
            fmt.min_fps,
            fmt.max_fps,
        ),
    )


def camera_formats(camera: Camera) -> list[Format]:
    report = probe(*DIRECTSHOW, "-list_options", "true", "-i", f"video={camera.identifier}")
    formats = parse_formats(report)
    if not formats:
        raise RuntimeError(f"无法读取 {camera.name} 的采集档位。请检查摄像头权限和占用情况。")
    if any(fmt.size == PREFERRED_SIZE for fmt in formats):
        return formats

    width, height = PREFERRED_SIZE
    scaled = [
        Format(PREFERRED_SIZE, fmt.min_fps, fmt.max_fps, fmt.option, fmt.encoding, fmt.size)
        for fmt in formats
        if fmt.size[0] > width and fmt.size[0] * height == fmt.size[1] * width
    ]
    formats.extend(scaled)
    return formats


def size_text(size: tuple[int, int]) -> str:
    return f"{size[0]}x{size[1]}"


def output_size_text(formats: list[Format], size: tuple[int, int]) -> str:
    label = size_text(size)
    if any(fmt.size == size and fmt.source_size is not None for fmt in formats):
        label += " （缩放输出）"
    return label


def fps_text(fps: float) -> str:
    return f"{fps:g}"


def supports_rate(fmt: Format, fps: float) -> bool:
    return fmt.min_fps - 0.001 <= fps <= fmt.max_fps + 0.001


def camera_rates(formats: list[Format], size: tuple[int, int]) -> list[float]:
    rates: set[float] = set()
    for fmt in formats:
        if fmt.size != size:
            continue
        rates.update((round(fmt.min_fps, 3), round(fmt.max_fps, 3)))
        rates.update(fps for fps in (15, 24, 25, 30, 50, 60, 120) if supports_rate(fmt, fps))
    return sorted(rates)


def video_command(camera: Camera, fmt: Format, fps: float, settings: bool) -> list[str]:
    dialog = ("-show_video_device_dialog", "true") if settings else ()
    scale = ("-vf", f"scale={fmt.size[0]}:{fmt.size[1]}:flags=lanczos,setsar=1") if fmt.source_size else ()
    return ffmpeg_command(
        "-loglevel",
        "error",
        *DIRECTSHOW,
        *dialog,
        "-video_size",
        size_text(fmt.source_size or fmt.size),
        "-framerate",
        fps_text(fps),
        fmt.option,
        fmt.encoding,
        "-noautorotate",
        "-i",
        f"video={camera.identifier}",
        "-map",
        "0:v:0",
        "-an",
        *scale,
        "-noautoscale",
        "-fps_mode",
        "passthrough",
        "-c:v",
        "ppm",
        "-pix_fmt",
        "rgb24",
        "-f",
        "image2pipe",
        "pipe:1",
    )


def _read_exact(pipe: BinaryIO, count: int) -> bytes:
    """Read exactly `count` bytes from a pipe, looping across short reads."""
    chunks: list[bytes] = []
    remaining = count
    while remaining > 0:
        chunk = pipe.read(remaining)
        if not chunk:
            break
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


def read_pixels(pipe: BinaryIO, expected: tuple[int, int]) -> bytes | None:
    header = pipe.readline(64)
    if not header:
        return None
    if header != b"P6\n":
        raise ValueError("采集画面的格式无效。")
    dimensions = pipe.readline(64).split()
    if len(dimensions) != 2 or not all(part.isdigit() for part in dimensions):
        raise ValueError("采集画面的尺寸无效。")
    actual = (int(dimensions[0]), int(dimensions[1]))
    if actual != expected:
        raise ValueError(f"实际采集是 {size_text(actual)}，与所选 {size_text(expected)} 不一致。")
    if pipe.readline(64) != b"255\n":
        raise ValueError("采集画面的色深无效。")
    count = expected[0] * expected[1] * 3
    pixels = _read_exact(pipe, count)
    if len(pixels) != count:
        raise ValueError("摄像头画面不完整。")
    return pixels


class VideoStream:
    def __init__(self, command: list[str], size: tuple[int, int]):
        self.started = monotonic()
        self.latest: Frame | None = None
        self.error = ""
        self.done = Event()
        self.stopping = Event()
        self.log = TemporaryFile()
        try:
            self.process = subprocess.Popen(
                command,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=self.log,
                creationflags=NO_WINDOW,
            )
        except OSError:
            self.log.close()
            raise
        self.reader = Thread(target=self.read_frames, args=(size,), daemon=True)
        self.reader.start()

    def read_frames(self, size: tuple[int, int]) -> None:
        sequence = 0
        try:
            assert self.process.stdout is not None
            with self.process.stdout as pipe:
                while (pixels := read_pixels(pipe, size)) is not None:
                    sequence += 1
                    self.latest = Frame(sequence, monotonic(), size, pixels)
        except (OSError, ValueError) as error:
            if not self.stopping.is_set():
                self.error = str(error)
        finally:
            self.done.set()

    def close(self) -> str:
        unexpected_end = self.done.is_set() or self.process.poll() is not None
        self.stopping.set()
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=PROCESS_CLOSE_TIMEOUT)
            except subprocess.TimeoutExpired:
                self.process.kill()
                try:
                    self.process.wait(timeout=2.0)
                except subprocess.TimeoutExpired:
                    pass
        else:
            self.process.wait()
        self.reader.join(timeout=PROCESS_CLOSE_TIMEOUT)
        end = self.log.seek(0, os.SEEK_END)
        self.log.seek(max(0, end - 4096))
        lines = self.log.read().decode("utf-8", "replace").strip().splitlines()
        self.log.close()
        return self.error or (" ".join(lines[-2:]) if unexpected_end else "")


def transform_pil_image(image, rotation: int = 0, flip_h: bool = False, flip_v: bool = False):
    """Apply clockwise rotation (0/90/180/270) then horizontal/vertical flip."""
    from PIL import Image

    if rotation == 90:
        image = image.transpose(Image.Transpose.ROTATE_270)
    elif rotation == 180:
        image = image.transpose(Image.Transpose.ROTATE_180)
    elif rotation == 270:
        image = image.transpose(Image.Transpose.ROTATE_90)
    if flip_h:
        image = image.transpose(Image.Transpose.FLIP_LEFT_RIGHT)
    if flip_v:
        image = image.transpose(Image.Transpose.FLIP_TOP_BOTTOM)
    return image


def save_image(
    frame: Frame,
    path: Path,
    format_key: str = "jpg95",
    rotation: int = 0,
    flip_h: bool = False,
    flip_v: bool = False,
) -> None:
    from PIL import Image, ImageCms

    _label, _ext, pil_format, quality = VALID_IMAGE_FORMATS.get(
        format_key, VALID_IMAGE_FORMATS["jpg95"]
    )
    image = Image.frombytes("RGB", frame.size, frame.rgb)
    image = transform_pil_image(image, rotation=rotation, flip_h=flip_h, flip_v=flip_v)
    profile = ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB")).tobytes()
    temporary_path: Path | None = None
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        with NamedTemporaryFile(
            dir=path.parent, prefix=".photo-", suffix=".tmp", delete=False
        ) as temporary:
            temporary_path = Path(temporary.name)
            if pil_format == "PNG":
                image.save(temporary, format="PNG", icc_profile=profile, compress_level=4)
            else:
                image.save(
                    temporary, format="JPEG", quality=quality, subsampling=0, icc_profile=profile
                )
        os.replace(temporary_path, path)
    finally:
        if temporary_path is not None:
            temporary_path.unlink(missing_ok=True)


def save_jpeg(frame: Frame, path: Path) -> None:
    save_image(frame, path, "jpg95")


def stamp() -> str:
    return f"{datetime.now():%Y%m%d-%H%M%S}-{uuid4().hex[:12]}"


def choose_camera(found: list[Camera], name: str = "") -> Camera:
    if name:
        for camera in found:
            if name.casefold() in camera.name.casefold():
                return camera
        raise RuntimeError(f"未找到名为「{name}」的摄像头。")
    return next((camera for camera in found if "decxin" in camera.name.casefold()), found[0])


def check_stream(camera: Camera, size: tuple[int, int], fps: float) -> int:
    options = camera_formats(camera)
    fmt = next((item for item in options if item.size == size and supports_rate(item, fps)), None)
    if fmt is None:
        raise RuntimeError(f"设备未报告 {size_text(size)} @ {fps_text(fps)} fps 档位。")
    stream = VideoStream(video_command(camera, fmt, fps, False), size)
    first = latest = None
    try:
        while not stream.done.is_set() and monotonic() - stream.started < FRAME_TIMEOUT:
            latest = stream.latest
            if latest is not None:
                if first is None and latest.time - stream.started >= 1:
                    first = latest
                if first is not None and latest.time - first.time >= 2:
                    break
            sleep(0.03)
    finally:
        error = stream.close()
    if latest is None or first is None or latest.time - first.time < 2 or error:
        raise RuntimeError(error or "摄像头未返回足够的画面。")
    measured = (latest.sequence - first.sequence) / (latest.time - first.time)
    print(f"{camera.name}：采集 {size[0]} × {size[1]}，实测 {measured:.1f} fps，设定 {fps:g} fps。")
    return 0


class CameraWindow:
    def __init__(self, root):
        import tkinter as tk
        from tkinter import ttk

        self.root = root
        root.title(f"{APP_NAME} {__version__}")
        root.geometry("1220x740")
        root.minsize(920, 560)
        root.protocol("WM_DELETE_WINDOW", self.close)
        self._apply_window_icon()

        self.store = PresetStore()
        self.saved_config = self.store.load_config()
        self.worker = ThreadPoolExecutor(max_workers=1)
        self.pending = None
        self.stream: VideoStream | None = None
        self.settings_dialog = False
        self.last_preview_sequence = 0
        self.rate_start: tuple[int, float] | None = None
        self.measured_fps = "正在测量"
        self.preview_image = None
        self.preview_draw_rect: tuple[float, float, float, float] | None = None
        self.last_guide_state: tuple[str, int, tuple[float, float, float, float] | None] | None = None
        self.flash_until: float = 0.0
        self.last_focus_ui_update: float = 0.0

        self.prev_thumb: list[int] | None = None
        self.sharpness: float = 0.0
        self.peak_sharpness: float = 0.0
        self.motion: float = 0.0
        self.auto_tracker = AutoTriggerTracker()

        self.devices: list[Camera] = []
        self.formats: list[Format] = []
        self.hw_controls: list[HardwareControl] = []
        self.hw_rows: list[dict] = []
        self.hw_debounce_after: str | None = None
        self.hw_pending_write: tuple[HardwareControl, int] | None = None
        self.job: PhotoJob | None = None
        self.history: list[SavedPhotoRecord] = []

        saved_folder = self.saved_config.get("single_folder", "")
        self.single_folder: Path | None = Path(saved_folder) if saved_folder and Path(saved_folder).is_dir() else None
        self.last_folder: Path | None = self.single_folder

        self.status = tk.StringVar()
        self.focus_status = tk.StringVar(value="清晰度 --（峰值 --）· 抖动 --")
        self.photo_status = tk.StringVar()
        self.parameter_status = tk.StringVar()
        self.label_var = tk.StringVar(value=str(self.saved_config.get("label", "")))
        self.label_count_var = tk.StringVar(value="未选择保存目录")
        self.stabilize_var = tk.BooleanVar(value=bool(self.saved_config.get("stabilize", True)))
        self.auto_trigger_var = tk.BooleanVar(value=False)
        self.delay_var = tk.StringVar(value=str(self.saved_config.get("delay", "0")))
        self.format_var = tk.StringVar(value=self._format_label(self.saved_config.get("format_key", "jpg95")))
        self.overlay_var = tk.StringVar(value=str(self.saved_config.get("overlay", "中心十字")))
        self.zoom_var = tk.StringVar(value="1× 全景")
        saved_rot = str(self.saved_config.get("rotation", "0°"))
        self.rotation_var = tk.StringVar(value=saved_rot if saved_rot in ROTATION_DEGREES else "0°")
        self.flip_h_var = tk.BooleanVar(value=bool(self.saved_config.get("flip_h", False)))
        self.flip_v_var = tk.BooleanVar(value=bool(self.saved_config.get("flip_v", False)))
        self.preset_var = tk.StringVar()

        body = ttk.Frame(root, padding=10)
        body.pack(fill="both", expand=True)

        # Top toolbar
        toolbar = ttk.Frame(body)
        toolbar.pack(fill="x", pady=(0, 8))
        self.device_menu = self.menu(toolbar, "摄像头", 24, self.load_modes)
        self.size_menu = self.menu(toolbar, "分辨率", 20, self.update_rates)
        self.rate_menu = self.menu(toolbar, "帧率", 7, self.start_preview)
        self.refresh_button = ttk.Button(toolbar, text="刷新设备", command=self.refresh)
        self.refresh_button.pack(side="left", padx=(0, 10))

        ttk.Label(toolbar, text="对焦放大").pack(side="left", padx=(0, 4))
        self.zoom_menu = ttk.Combobox(
            toolbar, width=8, state="readonly", textvariable=self.zoom_var, values=ZOOM_MODES
        )
        self.zoom_menu.pack(side="left", padx=(0, 8))
        self.zoom_menu.bind("<<ComboboxSelected>>", lambda _e: self.on_zoom_changed())

        ttk.Label(toolbar, text="辅助线").pack(side="left", padx=(0, 4))
        self.overlay_menu = ttk.Combobox(
            toolbar, width=9, state="readonly", textvariable=self.overlay_var, values=OVERLAY_MODES
        )
        self.overlay_menu.pack(side="left", padx=(0, 8))
        self.overlay_menu.bind("<<ComboboxSelected>>", lambda _e: self.redraw_guides())

        ttk.Button(toolbar, text="重置峰值", command=self.reset_peak).pack(side="left", padx=2)
        ttk.Button(toolbar, text="检查更新", command=lambda: self.check_updates(silent=False)).pack(
            side="right", padx=(4, 0)
        )
        ttk.Button(toolbar, text="复制诊断", command=self.copy_diagnostics).pack(side="right")

        # Main split: left preview + right control sidebar
        main = ttk.Frame(body)
        main.pack(fill="both", expand=True)

        left = ttk.Frame(main)
        left.pack(side="left", fill="both", expand=True, padx=(0, 10))
        self.preview = tk.Canvas(left, background="#161616", highlightthickness=2, highlightbackground="#333333")
        self.preview.pack(fill="both", expand=True)
        self.preview_item = self.preview.create_image(0, 0)

        status_bar = ttk.Frame(left, height=24)
        status_bar.pack(fill="x", pady=(6, 0))
        status_bar.pack_propagate(False)
        ttk.Label(status_bar, textvariable=self.status, font="TkFixedFont").pack(side="left")
        ttk.Label(status_bar, textvariable=self.focus_status, font="TkFixedFont", foreground="#0b6bcb").pack(side="right")

        # Right sidebar (340px width matching macOS layout)
        sidebar = ttk.Frame(main, width=340)
        sidebar.pack(side="right", fill="y")
        sidebar.pack_propagate(False)

        # Capture & archive section
        ds_frame = ttk.LabelFrame(sidebar, text="图像采集与归档", padding=8)
        ds_frame.pack(fill="x", pady=(0, 8))

        folder_row = ttk.Frame(ds_frame)
        folder_row.pack(fill="x", pady=(0, 6))
        self.folder_button = ttk.Button(folder_row, text="选择保存目录…", command=self.choose_single_folder)
        self.folder_button.pack(side="left", fill="x", expand=True, padx=(0, 4))
        self.open_folder_button = ttk.Button(folder_row, text="打开目录", command=self.open_folder)
        self.open_folder_button.pack(side="right")

        label_row = ttk.Frame(ds_frame)
        label_row.pack(fill="x", pady=(0, 4))
        ttk.Label(label_row, text="分类标签").pack(side="left", padx=(0, 6))
        self.label_entry = ttk.Entry(label_row, textvariable=self.label_var)
        self.label_entry.pack(side="left", fill="x", expand=True)
        self.label_var.trace_add("write", lambda *_args: self.update_label_count())
        ttk.Label(ds_frame, textvariable=self.label_count_var, foreground="#555555").pack(anchor="w", pady=(0, 6))

        fmt_row = ttk.Frame(ds_frame)
        fmt_row.pack(fill="x", pady=(0, 6))
        ttk.Label(fmt_row, text="图像格式").pack(side="left", padx=(0, 6))
        self.format_menu = ttk.Combobox(
            fmt_row,
            width=12,
            state="readonly",
            textvariable=self.format_var,
            values=[v[0] for v in VALID_IMAGE_FORMATS.values()],
        )
        self.format_menu.pack(side="left", fill="x", expand=True)

        delay_row = ttk.Frame(ds_frame)
        delay_row.pack(fill="x", pady=(0, 6))
        ttk.Label(delay_row, text="延迟快门(秒)").pack(side="left", padx=(0, 6))
        self.delay_menu = ttk.Combobox(
            delay_row, width=6, state="readonly", textvariable=self.delay_var, values=("0", "1", "2", "3")
        )
        self.delay_menu.pack(side="left")

        orient_row = ttk.Frame(ds_frame)
        orient_row.pack(fill="x", pady=(0, 6))
        ttk.Label(orient_row, text="旋转").pack(side="left", padx=(0, 4))
        self.rotation_menu = ttk.Combobox(
            orient_row, width=5, state="readonly", textvariable=self.rotation_var, values=ROTATION_MODES
        )
        self.rotation_menu.pack(side="left", padx=(0, 6))
        self.rotation_menu.bind("<<ComboboxSelected>>", lambda _e: self.on_orientation_changed())
        ttk.Checkbutton(
            orient_row, text="水平翻转", variable=self.flip_h_var, command=self.on_orientation_changed
        ).pack(side="left", padx=(0, 4))
        ttk.Checkbutton(
            orient_row, text="垂直翻转", variable=self.flip_v_var, command=self.on_orientation_changed
        ).pack(side="left")

        self.stabilize_check = ttk.Checkbutton(
            ds_frame, text="软件防抖优选（自动挑最清晰帧）", variable=self.stabilize_var
        )
        self.stabilize_check.pack(anchor="w", pady=2)

        self.auto_trigger_check = ttk.Checkbutton(
            ds_frame,
            text="静止自动拍（放置稳定后触发）",
            variable=self.auto_trigger_var,
            command=self.on_auto_trigger_toggle,
        )
        self.auto_trigger_check.pack(anchor="w", pady=(2, 8))

        action_row = ttk.Frame(ds_frame)
        action_row.pack(fill="x")
        self.single_button = ttk.Button(action_row, text="拍一张 (空格)", command=self.take_single)
        self.single_button.pack(side="left", fill="x", expand=True, padx=(0, 4))
        self.undo_button = ttk.Button(action_row, text="撤销上一张", command=self.undo_last_photo)
        self.undo_button.pack(side="right")

        # Batch section
        batch_frame = ttk.LabelFrame(sidebar, text="定时批量连拍", padding=8)
        batch_frame.pack(fill="x", pady=(0, 8))
        batch_inputs = ttk.Frame(batch_frame)
        batch_inputs.pack(fill="x", pady=(0, 6))
        self.count = self.entry(batch_inputs, "张数", str(self.saved_config.get("count", "10")))
        self.interval = self.entry(batch_inputs, "间隔(秒)", str(self.saved_config.get("interval", "1")))
        self.batch_button = ttk.Button(batch_frame, text="批量拍照…", command=self.take_batch)
        self.batch_button.pack(fill="x")

        # Hardware & Presets section (full parity with macOS)
        hw_frame = ttk.LabelFrame(sidebar, text="硬件参数与预设", padding=8)
        hw_frame.pack(fill="both", expand=True, pady=(0, 4))

        hw_btns = ttk.Frame(hw_frame)
        hw_btns.pack(fill="x", pady=(0, 6))
        self.lock_manual_button = ttk.Button(hw_btns, text="锁定手动", command=self.lock_manual_mode)
        self.lock_manual_button.pack(side="left", expand=True, fill="x", padx=(0, 2))
        self.reset_default_button = ttk.Button(hw_btns, text="恢复默认", command=self.reset_hw_defaults)
        self.reset_default_button.pack(side="left", expand=True, fill="x", padx=2)
        self.hw_refresh_button = ttk.Button(hw_btns, text="读取", command=self.refresh_hw_controls)
        self.hw_refresh_button.pack(side="left", expand=True, fill="x", padx=2)
        self.settings_button = ttk.Button(hw_btns, text="驱动…", command=self.show_settings)
        self.settings_button.pack(side="left", expand=True, fill="x", padx=(2, 0))

        preset_row = ttk.Frame(hw_frame)
        preset_row.pack(fill="x", pady=(0, 4))
        self.preset_menu = ttk.Combobox(preset_row, state="readonly", textvariable=self.preset_var)
        self.preset_menu.pack(side="left", fill="x", expand=True, padx=(0, 4))
        ttk.Button(preset_row, text="加载", width=5, command=self.apply_preset).pack(side="left", padx=2)
        ttk.Button(preset_row, text="删除", width=5, command=self.delete_preset).pack(side="left", padx=(2, 0))

        preset_io = ttk.Frame(hw_frame)
        preset_io.pack(fill="x", pady=(0, 6))
        ttk.Button(preset_io, text="保存预设…", command=self.save_preset).pack(side="left", expand=True, fill="x", padx=(0, 3))
        ttk.Button(preset_io, text="导出…", command=self.export_presets).pack(side="left", expand=True, fill="x", padx=3)
        ttk.Button(preset_io, text="导入…", command=self.import_presets).pack(side="left", expand=True, fill="x", padx=(3, 0))

        # Scrollable DirectShow hardware controls area
        scroll_wrap = ttk.Frame(hw_frame)
        scroll_wrap.pack(fill="both", expand=True, pady=(0, 4))
        self.hw_canvas = tk.Canvas(scroll_wrap, highlightthickness=1, highlightbackground="#cccccc")
        self.hw_scrollbar = ttk.Scrollbar(scroll_wrap, orient="vertical", command=self.hw_canvas.yview)
        self.hw_inner = ttk.Frame(self.hw_canvas, padding=4)
        self.hw_inner.bind(
            "<Configure>",
            lambda _e: self.hw_canvas.configure(scrollregion=self.hw_canvas.bbox("all")),
        )
        self.hw_canvas_window = self.hw_canvas.create_window((0, 0), window=self.hw_inner, anchor="nw")
        self.hw_canvas.bind(
            "<Configure>",
            lambda e: self.hw_canvas.itemconfigure(self.hw_canvas_window, width=e.width),
        )
        self.hw_canvas.configure(yscrollcommand=self.hw_scrollbar.set)
        self.hw_canvas.pack(side="left", fill="both", expand=True)
        self.hw_scrollbar.pack(side="right", fill="y")

        param_box = ttk.Frame(hw_frame, height=18)
        param_box.pack(fill="x")
        param_box.pack_propagate(False)
        ttk.Label(param_box, textvariable=self.parameter_status, font="TkFixedFont", foreground="#555555").pack(
            anchor="w", fill="x"
        )

        status_box = ttk.Frame(sidebar, height=34)
        status_box.pack(fill="x", pady=(2, 0))
        status_box.pack_propagate(False)
        ttk.Label(status_box, textvariable=self.photo_status, wraplength=320, foreground="#222222").pack(
            anchor="nw", fill="x"
        )

        # Keyboard shortcuts & click-outside blur so shortcuts stay responsive
        root.bind("<space>", self._on_space_key)
        root.bind("<Control-z>", self._on_undo_key)
        root.bind("<Control-Z>", self._on_undo_key)
        root.bind("<KeyPress-z>", self._on_zoom_key)
        root.bind("<KeyPress-Z>", self._on_zoom_key)
        root.bind("<KeyPress-r>", self._on_rotate_key)
        root.bind("<KeyPress-R>", self._on_rotate_key)
        root.bind("<Escape>", self._blur_inputs)
        root.bind("<Button-1>", self._on_click_anywhere, add="+")
        for field_widget in (self.label_entry, self.count, self.interval):
            field_widget.bind("<Return>", self._blur_inputs)
            field_widget.bind("<KP_Enter>", self._blur_inputs)
            field_widget.bind("<Escape>", self._blur_inputs)

        self.reload_presets_menu()
        self.update_label_count()
        self.refresh()
        root.focus_set()
        root.after(40, self.tick)
        Thread(target=cleanup_update_temp_files, daemon=True).start()
        root.after(2500, lambda: self.check_updates(silent=True))

    def _apply_window_icon(self) -> None:
        candidates = []
        meipass = getattr(sys, "_MEIPASS", None)
        if meipass:
            candidates.append(Path(meipass) / "AppIcon.ico")
        candidates.append(Path(__file__).resolve().parents[2] / "packaging" / "windows" / "AppIcon.ico")
        for candidate in candidates:
            if candidate.is_file():
                try:
                    self.root.iconbitmap(default=str(candidate))
                except Exception:
                    pass
                break

    def _format_label(self, key: str) -> str:
        return VALID_IMAGE_FORMATS.get(key, VALID_IMAGE_FORMATS["jpg95"])[0]

    def _current_format_key(self) -> str:
        current = self.format_var.get()
        for key, spec in VALID_IMAGE_FORMATS.items():
            if spec[0] == current:
                return key
        return "jpg95"

    def _is_typing(self) -> bool:
        focus = self.root.focus_get()
        return focus is not None and focus.winfo_class() in {"TEntry", "Entry", "Text"}

    def _blur_inputs(self, _event=None) -> None:
        self.root.focus_set()

    def _on_click_anywhere(self, event) -> None:
        widget = getattr(event, "widget", None)
        if widget is not None and widget.winfo_class() not in {"TEntry", "Entry", "Text"}:
            self.root.focus_set()

    def _on_space_key(self, _event) -> None:
        if not self._is_typing():
            self.take_single()

    def _on_undo_key(self, _event) -> None:
        if not self._is_typing():
            self.undo_last_photo()

    def _on_zoom_key(self, event) -> None:
        if self._is_typing() or (event.state & 0x4):
            return
        idx = ZOOM_MODES.index(self.zoom_var.get()) if self.zoom_var.get() in ZOOM_MODES else 0
        self.zoom_var.set(ZOOM_MODES[(idx + 1) % len(ZOOM_MODES)])
        self.on_zoom_changed()

    def _zoom_factor(self) -> int:
        return ZOOM_FACTORS.get(self.zoom_var.get(), 1)

    def on_zoom_changed(self) -> None:
        self.redraw_guides(force=True)
        frame = self.ready_frame()
        if frame is not None:
            self.draw_preview(frame)

    def _rotation_degrees(self) -> int:
        return ROTATION_DEGREES.get(self.rotation_var.get(), 0)

    def _on_rotate_key(self, event) -> None:
        if self._is_typing() or (event.state & 0x4):
            return
        idx = ROTATION_MODES.index(self.rotation_var.get()) if self.rotation_var.get() in ROTATION_MODES else 0
        self.rotation_var.set(ROTATION_MODES[(idx + 1) % len(ROTATION_MODES)])
        self.on_orientation_changed()

    def on_orientation_changed(self) -> None:
        self.save_current_config()
        frame = self.ready_frame()
        if frame is not None:
            self.draw_preview(frame)

    def menu(self, parent, label, width, action):
        from tkinter import ttk

        ttk.Label(parent, text=label).pack(side="left", padx=(0, 4))
        menu = ttk.Combobox(parent, width=width, state="readonly")
        menu.pack(side="left", padx=(0, 8))
        menu.bind("<<ComboboxSelected>>", lambda _event: action())
        return menu

    def entry(self, parent, label, value):
        from tkinter import ttk

        ttk.Label(parent, text=label).pack(side="left", padx=(0, 4))
        field = ttk.Entry(parent, width=6)
        field.insert(0, value)
        field.pack(side="left", padx=(0, 8))
        return field

    def reset_peak(self) -> None:
        self.peak_sharpness = self.sharpness

    def on_auto_trigger_toggle(self) -> None:
        self.auto_tracker.reset()
        if self.auto_trigger_var.get():
            if self.single_folder is None:
                self.choose_single_folder()
            if self.single_folder is None:
                self.auto_trigger_var.set(False)
                return
            self.photo_status.set("静止自动拍已开启：目标放置稳定后将自动拍摄。")
        else:
            self.photo_status.set("静止自动拍已关闭。")

    def update_label_count(self) -> None:
        if self.single_folder is None:
            self.label_count_var.set("未选择保存目录")
            return
        label = sanitize_label(self.label_var.get())
        total = count_label_photos(self.single_folder, label)
        if label:
            self.label_count_var.set(f"当前分组「{label}」已拍：{total} 张")
        else:
            self.label_count_var.set(f"根目录已拍：{total} 张（填标签自动建子文件夹）")

    def ready_frame(self) -> Frame | None:
        frame = self.stream.latest if self.stream and not self.stream.done.is_set() else None
        return frame if frame and monotonic() - frame.time < 2 else None

    def update_controls(self) -> None:
        idle = self.pending is None and self.job is None
        ready = idle and self.ready_frame() is not None
        for menu in (self.device_menu, self.size_menu, self.rate_menu):
            menu.configure(state="readonly" if idle and menu["values"] else "disabled")
        for widget in (self.refresh_button, self.folder_button, self.count, self.interval, self.label_entry):
            widget.configure(state="normal" if idle else "disabled")
        self.single_button.configure(state="normal" if ready else "disabled")
        self.undo_button.configure(state="normal" if idle and bool(self.history) else "disabled")
        self.settings_button.configure(state="normal" if idle and self.rate_menu.get() else "disabled")
        has_hw = idle and bool(self.hw_controls)
        self.lock_manual_button.configure(state="normal" if has_hw else "disabled")
        self.reset_default_button.configure(state="normal" if has_hw else "disabled")
        self.hw_refresh_button.configure(state="normal" if idle and bool(self.devices) else "disabled")
        self.open_folder_button.configure(state="normal" if self.last_folder else "disabled")
        batch = self.job is not None and self.job.single_path is None
        can_stop = batch and not self.job.stopping
        self.batch_button.configure(
            text="停止拍摄" if batch else "批量拍照…",
            state="normal" if ready or can_stop else "disabled",
        )

    def run_probe(self, function, finished, message) -> None:
        self.stop_preview()
        self.status.set(message)
        self.pending = (self.worker.submit(function), finished)
        self.update_controls()

    def copy_diagnostics(self) -> None:
        report = "\n\n".join(probe_details)
        self.root.clipboard_clear()
        self.root.clipboard_append(f"{APP_NAME} Windows {__version__}\n{self.status.get()}\n{report}")
        self.photo_status.set("设备诊断信息已复制。")

    def check_updates(self, silent: bool = False) -> None:
        if not silent:
            self.photo_status.set("正在检查新版本…")

        def worker() -> None:
            try:
                info = check_for_update(current_version=__version__, platform="win32")
            except Exception as error:
                if not silent:
                    self.root.after(0, lambda err=error: self.photo_status.set(f"检查更新失败：{err}"))
                return
            self.root.after(0, lambda res=info: self._on_update_checked(res, silent))

        Thread(target=worker, daemon=True).start()

    def _on_update_checked(self, info: UpdateInfo | None, silent: bool) -> None:
        from tkinter import messagebox

        if info is None:
            if not silent:
                self.photo_status.set(f"当前已是最新版本（v{__version__}）。")
                messagebox.showinfo("检查更新", f"{APP_NAME} 当前已是最新版本（v{__version__}）。", parent=self.root)
            return

        notes = info.notes[:400] + ("…" if len(info.notes) > 400 else "")
        prompt = f"发现新版本 {APP_NAME} v{info.version}（当前 v{__version__}）。\n\n"
        if notes:
            prompt += f"更新说明：\n{notes}\n\n"
        prompt += "是否立即下载并安装更新？"
        if not messagebox.askyesno("发现新版本", prompt, parent=self.root):
            return

        self.photo_status.set(f"正在下载 v{info.version} 安装包并校验 SHA256…")

        def download_worker() -> None:
            try:
                installer = download_and_verify(info)
            except Exception as error:
                self.root.after(0, lambda err=error: self.photo_status.set(f"更新下载失败：{err}"))
                return
            self.root.after(0, lambda path=installer: self._apply_windows_update(path))

        Thread(target=download_worker, daemon=True).start()

    def _apply_windows_update(self, installer: Path) -> None:
        try:
            launch_windows_installer(installer)
        except OSError as error:
            self.photo_status.set(f"无法启动安装程序：{error}")
            return
        self.close()

    def refresh(self) -> None:
        self.run_probe(cameras, self.show_cameras, "正在查找摄像头…")

    def show_cameras(self, found: list[Camera]) -> None:
        previous = self.device_menu.current()
        old = self.devices[previous] if 0 <= previous < len(self.devices) else None
        self.devices = found
        selected = old if old in found else choose_camera(found)
        self.device_menu["values"] = [
            f"{index + 1}. {camera.name}" for index, camera in enumerate(found)
        ]
        self.device_menu.current(found.index(selected))
        self.load_modes()

    def load_modes(self) -> None:
        camera = self.devices[self.device_menu.current()]
        self.formats = []
        for menu in (self.size_menu, self.rate_menu):
            menu.set("")
            menu["values"] = ()
        self.run_probe(lambda: camera_formats(camera), self.show_modes, "正在读取相机采集档位…")

    def show_modes(self, formats: list[Format]) -> None:
        self.formats = formats
        sizes = sorted({fmt.size for fmt in formats})
        native_sizes = {fmt.size for fmt in formats if fmt.source_size is None}
        default = next((size for size in (PREFERRED_SIZE, (1920, 1080)) if size in native_sizes), max(native_sizes))
        self.size_menu["values"] = [output_size_text(formats, size) for size in sizes]
        self.size_menu.current(sizes.index(default))
        self.update_rates()

    def selected_size(self) -> tuple[int, int]:
        width, height = self.size_menu.get().partition(" ")[0].split("x")
        return int(width), int(height)

    def update_rates(self) -> None:
        rates = camera_rates(self.formats, self.selected_size())
        if not rates:
            self.rate_menu["values"] = ()
            self.rate_menu.set("")
            self.status.set("所选分辨率没有可用的帧率档位。")
            self.update_controls()
            return
        self.rate_menu["values"] = [fps_text(rate) for rate in rates]
        self.rate_menu.set(fps_text(min(rates, key=lambda rate: abs(rate - PREFERRED_FPS))))
        self.start_preview()

    def stop_preview(self) -> str:
        stream, self.stream = self.stream, None
        self.preview.itemconfigure(self.preview_item, image="")
        self.preview.delete("guide")
        self.preview_image = None
        self.prev_thumb = None
        self.peak_sharpness = 0.0
        self.auto_tracker.reset()
        return stream.close() if stream else ""

    def show_settings(self) -> None:
        self.start_preview(settings=True)

    def start_preview(self, settings: bool = False) -> None:
        self.stop_preview()
        if not self.devices or not self.size_menu.get() or not self.rate_menu.get():
            return
        camera = self.devices[self.device_menu.current()]
        size = self.selected_size()
        fps = float(self.rate_menu.get())
        fmt = next(
            (item for item in self.formats if item.size == size and supports_rate(item, fps)),
            None,
        )
        if fmt is None:
            self.status.set("设备不支持所选分辨率与帧率组合。")
            self.update_controls()
            return
        self.settings_dialog = settings
        self.last_preview_sequence = 0
        self.rate_start = None
        self.measured_fps = "正在测量"
        self.status.set("请在驱动属性窗口完成设置…" if settings else "正在启动预览…")
        try:
            self.stream = VideoStream(video_command(camera, fmt, fps, settings), size)
        except (OSError, RuntimeError) as error:
            self.status.set(f"摄像头启动失败：{error}")
        self.refresh_hw_controls()
        self.update_controls()

    def redraw_guides(self, force: bool = True) -> None:
        mode = self.overlay_var.get()
        zoom = self._zoom_factor()
        state = (mode, zoom, self.preview_draw_rect)
        if not force and state == self.last_guide_state:
            return
        self.last_guide_state = state
        self.preview.delete("guide")
        if zoom > 1:
            self.preview.create_rectangle(10, 10, 232, 34, fill="#008c46", outline="", tags="guide")
            self.preview.create_text(
                18,
                22,
                anchor="w",
                text=f"中心放大 {zoom}×（对焦预览 · 快捷键 Z）",
                fill="#ffffff",
                font=("TkDefaultFont", 9, "bold"),
                tags="guide",
            )
        if mode == "无" or self.preview_draw_rect is None:
            return
        x0, y0, x1, y1 = self.preview_draw_rect
        cx = (x0 + x1) / 2
        cy = (y0 + y1) / 2
        w = x1 - x0
        h = y1 - y0
        color = "#00e676"
        if mode == "中心十字":
            self.preview.create_line(cx - 28, cy, cx + 28, cy, fill=color, width=1.5, tags="guide")
            self.preview.create_line(cx, cy - 28, cx, cy + 28, fill=color, width=1.5, tags="guide")
            self.preview.create_oval(cx - 6, cy - 6, cx + 6, cy + 6, outline=color, width=1.5, tags="guide")
        elif mode == "九宫格":
            for frac in (1 / 3, 2 / 3):
                self.preview.create_line(x0 + w * frac, y0, x0 + w * frac, y1, fill=color, dash=(4, 4), tags="guide")
                self.preview.create_line(x0, y0 + h * frac, x1, y0 + h * frac, fill=color, dash=(4, 4), tags="guide")
        elif mode == "1:1 方框":
            side = min(w, h) * 0.82
            self.preview.create_rectangle(
                cx - side / 2, cy - side / 2, cx + side / 2, cy + side / 2,
                outline=color, width=2, dash=(6, 4), tags="guide"
            )
            self.preview.create_line(cx - 12, cy, cx + 12, cy, fill=color, tags="guide")
            self.preview.create_line(cx, cy - 12, cx, cy + 12, fill=color, tags="guide")

    def draw_preview(self, frame: Frame) -> None:
        from PIL import Image, ImageTk

        image = Image.frombytes("RGB", frame.size, frame.rgb)
        image = transform_pil_image(
            image,
            rotation=self._rotation_degrees(),
            flip_h=self.flip_h_var.get(),
            flip_v=self.flip_v_var.get(),
        )
        width, height = max(1, self.preview.winfo_width()), max(1, self.preview.winfo_height())
        zoom = self._zoom_factor()
        if zoom > 1:
            fw, fh = image.size
            cw = max(16, fw // zoom)
            ch = max(16, fh // zoom)
            left = (fw - cw) // 2
            top = (fh - ch) // 2
            image = image.crop((left, top, left + cw, top + ch))
            scale = min(width / image.width, height / image.height)
            tw, th = max(1, int(image.width * scale)), max(1, int(image.height * scale))
            resample = Image.Resampling.NEAREST if zoom >= 4 else Image.Resampling.BILINEAR
            image = image.resize((tw, th), resample)
        else:
            image.thumbnail((width, height), Image.Resampling.BILINEAR)
        dw, dh = image.size
        self.preview_draw_rect = ((width - dw) / 2, (height - dh) / 2, (width + dw) / 2, (height + dh) / 2)
        self.preview_image = ImageTk.PhotoImage(image)
        self.preview.coords(self.preview_item, width / 2, height / 2)
        self.preview.itemconfigure(self.preview_item, image=self.preview_image)
        self.redraw_guides(force=False)

        if self.rate_start is None:
            self.rate_start = frame.sequence, frame.time
        start_sequence, start_time = self.rate_start
        elapsed = frame.time - start_time
        if elapsed >= 1:
            self.measured_fps = f"实测 {(frame.sequence - start_sequence) / elapsed:.1f} fps"
            self.rate_start = frame.sequence, frame.time
        self.status.set(
            f"采集 {frame.size[0]} × {frame.size[1]} · {self.measured_fps}（设定 {self.rate_menu.get()} fps）"
        )

    def choose_folder(self, title: str) -> Path | None:
        from tkinter import filedialog

        selected = filedialog.askdirectory(parent=self.root, title=title, mustexist=True)
        return Path(selected) if selected else None

    def choose_single_folder(self) -> None:
        folder = self.choose_folder("选择照片保存根目录")
        if folder is not None:
            self.single_folder = self.last_folder = folder
            self.photo_status.set(f"保存根目录：{folder}")
            self.update_label_count()
            self.save_current_config()

    def open_folder(self) -> None:
        target = self.last_folder
        if target and self.single_folder and sanitize_label(self.label_var.get()):
            sub = self.single_folder / sanitize_label(self.label_var.get())
            if sub.is_dir():
                target = sub
        if target:
            try:
                os.startfile(target)
            except OSError as error:
                self.photo_status.set(f"无法打开照片文件夹：{error}")

    def take_single(self, auto: bool = False) -> None:
        if self.job is not None or self.pending is not None:
            return
        if self.single_folder is None:
            if auto:
                return
            self.choose_single_folder()
        if self.single_folder is None:
            return
        fmt_key = self._current_format_key()
        ext = VALID_IMAGE_FORMATS[fmt_key][1]
        label = sanitize_label(self.label_var.get())
        path, _idx = build_photo_path(self.single_folder, label, ext)
        delay = 0.0 if auto else float(self.delay_var.get() or "0")
        self.start_job(
            self.single_folder,
            path.parent,
            1,
            0.0,
            file=path,
            label=label,
            delay=delay,
        )

    def take_batch(self) -> None:
        if self.job is not None:
            if self.job.single_path is not None:
                return
            self.job.stopping = True
            self.photo_status.set("正在停止拍摄…")
            self.update_controls()
            return
        try:
            count = int(self.count.get())
            interval = float(self.interval.get())
            if count < 1 or not math.isfinite(interval) or interval < 0:
                raise ValueError
        except ValueError:
            self.photo_status.set("张数请输入正整数，间隔请输入大于或等于 0 的秒数。")
            return
        parent = self.choose_folder("选择这批照片的保存位置")
        if parent is not None:
            if self.ready_frame() is None:
                self.photo_status.set("请等待相机画面恢复后再拍摄。")
                return
            label = sanitize_label(self.label_var.get())
            prefix = f"{label}-" if label else "Photos-"
            folder = parent / f"{prefix}{stamp()}"
            try:
                folder.mkdir(parents=True, exist_ok=True)
            except OSError as error:
                self.photo_status.set(f"无法创建保存目录：{error}")
                return
            delay = float(self.delay_var.get() or "0")
            self.start_job(parent, folder, count, interval, label=label, delay=delay)

    def start_job(
        self,
        root_dir: Path,
        folder: Path,
        count: int,
        interval: float,
        file: Path | None = None,
        label: str = "",
        delay: float = 0.0,
    ) -> None:
        frame = self.ready_frame()
        if frame is None:
            self.photo_status.set("请等待相机画面恢复后再拍摄。")
            return
        self.last_folder = folder
        cam_name = self.devices[self.device_menu.current()].name if self.devices else ""
        self.job = PhotoJob(
            root=root_dir,
            folder=folder,
            count=count,
            interval=interval,
            single_path=file,
            label=label,
            format_key=self._current_format_key(),
            camera_name=cam_name,
            after_sequence=frame.sequence,
            next_shot=monotonic() + delay,
            stabilize=self.stabilize_var.get(),
            rotation=self._rotation_degrees(),
            flip_h=self.flip_h_var.get(),
            flip_v=self.flip_v_var.get(),
        )
        self.photo_status.set(f"延迟 {delay:g} 秒后拍摄…" if delay > 0 else "正在采集清晰帧…")
        self.update_controls()

    def undo_last_photo(self) -> None:
        if not self.history or self.job is not None:
            return
        record = self.history.pop()
        try:
            record.path.unlink(missing_ok=True)
            self.photo_status.set(f"已撤销并删除：{record.path.name}")
        except OSError as error:
            self.photo_status.set(f"删除失败：{error}")
        self.update_label_count()
        self.update_controls()

    def _trigger_flash(self) -> None:
        self.flash_until = monotonic() + 0.16
        self.preview.configure(highlightbackground="#00e676")
        self.root.bell()

    def update_job(self, frame: Frame | None) -> None:
        job = self.job
        if job is None:
            return
        if job.writing is not None:
            if not job.writing.done():
                return
            try:
                job.writing.result()
            except (OSError, ValueError) as error:
                self.photo_status.set(f"保存失败，已保存 {job.saved} 张：{error}")
                self.job = None
                return
            job.writing = None
            job.saved += 1
            saved_path = job.pending_path
            if saved_path is not None:
                self.history.append(
                    SavedPhotoRecord(
                        path=saved_path,
                        root=job.root,
                        label=job.label,
                        sharpness=job.pending_sharpness,
                        motion=job.pending_motion,
                    )
                )
                try:
                    w, h = self.selected_size()
                    if job.rotation in (90, 270):
                        w, h = h, w
                    hw_snap = {c.key: format_control_value(c, c.current) for c in self.hw_controls}
                    append_metadata_csv(
                        job.root,
                        saved_path,
                        label=job.label,
                        width=w,
                        height=h,
                        image_format=job.format_key,
                        sharpness=job.pending_sharpness,
                        motion=job.pending_motion,
                        camera=job.camera_name,
                        exposure_ms=hw_snap.get("exposure_ev", ""),
                        gain=hw_snap.get("gain", ""),
                        color_temp_k=hw_snap.get("color_temp_k", ""),
                    )
                except OSError:
                    pass
            self._trigger_flash()
            self.update_label_count()
            if job.single_path:
                self.photo_status.set(
                    f"已保存 {job.single_path.name} · 清晰度 {job.pending_sharpness:.0f}"
                )
            else:
                text = "拍摄完成" if job.saved == job.count else "正在拍摄"
                self.photo_status.set(
                    f"{text} · {job.saved} / {job.count} 张 · 清晰度 {job.pending_sharpness:.0f}"
                )
            if job.saved == job.count:
                self.job = None
                return
        if job.stopping:
            self.photo_status.set(f"已停止 · {job.saved} / {job.count} 张")
            self.job = None
            return
        now = monotonic()
        if now < job.next_shot:
            remaining = job.next_shot - now
            if remaining >= 0.15:
                self.photo_status.set(f"倒计时 {remaining:.1f} 秒…")
            return
        if frame is None or frame.sequence <= job.after_sequence:
            if self.stream is None or now - job.next_shot >= FRAME_TIMEOUT:
                self.photo_status.set(f"未收到新的摄像头画面，已保存 {job.saved} 张。")
                self.job = None
            return

        # Software stabilization: sample up to STABILIZE_FRAMES and pick sharpest low-motion frame
        chosen = frame
        chosen_sharpness = self.sharpness
        chosen_motion = self.motion
        if job.stabilize:
            if job.sample_count == 0:
                job.sample_started = now
                job.best_frame = None
                job.best_score = -1.0
            if frame.sequence != job.last_sampled_seq:
                job.last_sampled_seq = frame.sequence
                job.sample_count += 1
                score = self.sharpness / (1.0 + self.motion * 0.5)
                if score > job.best_score:
                    job.best_score = score
                    job.best_frame = frame
                    job.best_sharpness = self.sharpness
                    job.best_motion = self.motion
            if job.sample_count < STABILIZE_FRAMES and (now - job.sample_started) < STABILIZE_MAX_WINDOW:
                return
            if job.best_frame is not None:
                chosen = job.best_frame
                chosen_sharpness = job.best_sharpness
                chosen_motion = job.best_motion
            job.sample_count = 0
            job.best_frame = None

        ext = VALID_IMAGE_FORMATS[job.format_key][1]
        path = job.single_path or (job.folder / f"photo_{job.saved + 1:04d}{ext}")
        job.pending_path = path
        job.pending_sharpness = chosen_sharpness
        job.pending_motion = chosen_motion
        job.writing = self.worker.submit(
            save_image, chosen, path, job.format_key, job.rotation, job.flip_h, job.flip_v
        )
        job.after_sequence = frame.sequence
        job.next_shot = now + job.interval

    def reload_presets_menu(self) -> None:
        names = sorted(self.store.load_presets().keys())
        self.preset_menu["values"] = names
        if names and self.preset_var.get() not in names:
            self.preset_var.set(names[0])
        elif not names:
            self.preset_var.set("")

    def save_preset(self) -> None:
        from tkinter import simpledialog

        name = simpledialog.askstring("保存预设", "请输入预设名称（例如：白底-环形灯）：", parent=self.root)
        if not name or not name.strip():
            return
        name = name.strip()
        payload = {
            "uvc": {c.key: c.current for c in self.hw_controls},
            "size": self.size_menu.get().partition(" ")[0],
            "rate": self.rate_menu.get(),
            "format_key": self._current_format_key(),
            "stabilize": self.stabilize_var.get(),
            "delay": self.delay_var.get(),
            "overlay": self.overlay_var.get(),
            "rotation": self.rotation_var.get(),
            "flip_h": self.flip_h_var.get(),
            "flip_v": self.flip_v_var.get(),
            "label": self.label_var.get(),
            "single_folder": str(self.single_folder) if self.single_folder else "",
        }
        self.store.save_preset(name, payload)
        self.preset_var.set(name)
        self.reload_presets_menu()
        self.photo_status.set(f"已保存预设「{name}」。")

    def apply_preset(self) -> None:
        name = self.preset_var.get()
        if not name:
            return
        preset = self.store.load_presets().get(name)
        if not preset:
            return
        if "format_key" in preset:
            self.format_var.set(self._format_label(preset["format_key"]))
        if "stabilize" in preset:
            self.stabilize_var.set(bool(preset["stabilize"]))
        if "delay" in preset:
            self.delay_var.set(str(preset["delay"]))
        if "overlay" in preset and preset["overlay"] in OVERLAY_MODES:
            self.overlay_var.set(preset["overlay"])
            self.redraw_guides()
        if "rotation" in preset and preset["rotation"] in ROTATION_DEGREES:
            self.rotation_var.set(preset["rotation"])
        if "flip_h" in preset:
            self.flip_h_var.set(bool(preset["flip_h"]))
        if "flip_v" in preset:
            self.flip_v_var.set(bool(preset["flip_v"]))
        if "label" in preset:
            self.label_var.set(str(preset["label"]))
        folder = preset.get("single_folder", "")
        if folder and Path(folder).is_dir():
            self.single_folder = self.last_folder = Path(folder)
        size_label = next(
            (label for label in self.size_menu["values"] if label.partition(" ")[0] == preset.get("size")),
            None,
        )
        if size_label is not None:
            self.size_menu.set(size_label)
            self.update_rates()
            if preset.get("rate") in self.rate_menu["values"]:
                self.rate_menu.set(preset["rate"])
                self.start_preview()
        self.update_label_count()
        uvc = preset.get("uvc")
        if isinstance(uvc, dict) and uvc and self.devices:
            cam = self.devices[self.device_menu.current()]
            int_map = {str(k): int(v) for k, v in uvc.items() if isinstance(v, (int, float))}
            if int_map:
                self.parameter_status.set(f"正在应用预设「{name}」硬件参数…")

                def _apply_uvc() -> None:
                    apply_control_map(cam.name, cam.identifier, int_map)
                    updated = read_controls(cam.name, cam.identifier)
                    self.root.after(0, lambda ctrls=updated: self._finish_hw_reload(ctrls, f"已加载预设「{name}」。"))

                Thread(target=_apply_uvc, daemon=True).start()
                return
        self.photo_status.set(f"已加载预设「{name}」。")

    def delete_preset(self) -> None:
        name = self.preset_var.get()
        if not name:
            return
        self.store.delete_preset(name)
        self.reload_presets_menu()
        self.photo_status.set(f"已删除预设「{name}」。")

    # =========================================================================
    # DirectShow Hardware Controls (Sidebar Parity with macOS)
    # =========================================================================

    def _active_camera(self) -> Camera | None:
        idx = self.device_menu.current()
        return self.devices[idx] if 0 <= idx < len(self.devices) else None

    def refresh_hw_controls(self) -> None:
        cam = self._active_camera()
        if cam is None:
            self._set_hw_controls([])
            return
        self.parameter_status.set("正在读取设备硬件参数…")

        def _worker() -> None:
            ctrls = read_controls(cam.name, cam.identifier)
            self.root.after(0, lambda c=ctrls: self._finish_hw_reload(c, "参数已刷新。" if c else "未检测到可调硬件参数。"))

        Thread(target=_worker, daemon=True).start()

    def _finish_hw_reload(self, controls: list[HardwareControl], message: str) -> None:
        self._set_hw_controls(controls)
        self.parameter_status.set(message)
        self.update_controls()

    def _set_hw_controls(self, controls: list[HardwareControl]) -> None:
        import tkinter as tk
        from tkinter import ttk

        self.hw_controls = controls
        if controls and len(controls) == len(self.hw_rows) and all(
            c.key == r["control"].key for c, r in zip(controls, self.hw_rows, strict=True)
        ):
            for ctrl, row in zip(controls, self.hw_rows, strict=True):
                row["control"] = ctrl
                row["updating"] = True
                try:
                    if ctrl.choices:
                        row["combo"].configure(state="readonly" if ctrl.writable else "disabled")
                        row["combo_var"].set(format_control_value(ctrl, ctrl.current))
                    else:
                        row["scale"].configure(from_=ctrl.minimum, to=max(ctrl.minimum + 1, ctrl.maximum))
                        row["scale"].set(ctrl.current)
                        row["scale"].configure(state="normal" if ctrl.writable else "disabled")
                        row["entry_var"].set(str(ctrl.current))
                        row["entry"].configure(state="normal" if ctrl.writable else "disabled")
                finally:
                    row["updating"] = False
            return

        for child in list(self.hw_inner.winfo_children()):
            child.destroy()
        self.hw_rows.clear()

        if not controls:
            ttk.Label(
                self.hw_inner, text="此设备未提供可读取的硬件参数（可点「驱动…」）。", foreground="#666666"
            ).pack(anchor="w", pady=4)
            return

        for ctrl in controls:
            row_frame = ttk.Frame(self.hw_inner)
            row_frame.pack(fill="x", pady=2)
            ttk.Label(row_frame, text=ctrl.label, width=11, anchor="w").pack(side="left", padx=(0, 4))
            row_data: dict = {"control": ctrl, "updating": False}

            if ctrl.choices:
                combo_var = tk.StringVar(value=format_control_value(ctrl, ctrl.current))
                labels = [ctrl.choices[k] for k in sorted(ctrl.choices)]
                combo = ttk.Combobox(
                    row_frame,
                    textvariable=combo_var,
                    values=labels,
                    state="readonly" if ctrl.writable else "disabled",
                    width=12,
                )
                combo.pack(side="left", fill="x", expand=True)
                combo.bind("<<ComboboxSelected>>", lambda _e, r=row_data: self._on_hw_combo(r))
                row_data["combo"] = combo
                row_data["combo_var"] = combo_var
            else:
                entry_var = tk.StringVar(value=str(ctrl.current))
                scale = ttk.Scale(
                    row_frame,
                    from_=ctrl.minimum,
                    to=max(ctrl.minimum + 1, ctrl.maximum),
                    orient="horizontal",
                    command=lambda val, r=row_data: self._on_hw_slider(r, float(val)),
                )
                scale.set(ctrl.current)
                scale.configure(state="normal" if ctrl.writable else "disabled")
                scale.pack(side="left", fill="x", expand=True, padx=(0, 4))

                entry = ttk.Entry(
                    row_frame,
                    textvariable=entry_var,
                    width=6,
                    state="normal" if ctrl.writable else "disabled",
                )
                entry.pack(side="right")
                entry.bind("<Return>", lambda _e, r=row_data: self._on_hw_entry(r))
                entry.bind("<KP_Enter>", lambda _e, r=row_data: self._on_hw_entry(r))
                entry.bind("<Escape>", self._blur_inputs)
                row_data["scale"] = scale
                row_data["entry"] = entry
                row_data["entry_var"] = entry_var

            self.hw_rows.append(row_data)

    def _on_hw_combo(self, row: dict) -> None:
        if row["updating"]:
            return
        ctrl: HardwareControl = row["control"]
        if not ctrl.choices:
            return
        chosen_label = row["combo_var"].get()
        chosen_val = next((k for k, v in ctrl.choices.items() if v == chosen_label), None)
        if chosen_val is not None:
            self._write_hw_control(ctrl, chosen_val, reload_all=True)

    def _on_hw_slider(self, row: dict, raw_val: float) -> None:
        if row["updating"]:
            return
        ctrl: HardwareControl = row["control"]
        snapped = snap_to_step(ctrl, round(raw_val))
        row["entry_var"].set(str(snapped))
        self.hw_pending_write = (ctrl, snapped)
        if self.hw_debounce_after is not None:
            self.root.after_cancel(self.hw_debounce_after)
        self.hw_debounce_after = self.root.after(120, self._flush_hw_slider)

    def _flush_hw_slider(self) -> None:
        self.hw_debounce_after = None
        pending = self.hw_pending_write
        self.hw_pending_write = None
        if pending is not None:
            self._write_hw_control(pending[0], pending[1], reload_all=False)

    def _on_hw_entry(self, row: dict) -> None:
        ctrl: HardwareControl = row["control"]
        try:
            val = snap_to_step(ctrl, int(round(float(row["entry_var"].get()))))
        except ValueError:
            row["entry_var"].set(str(ctrl.current))
            self.parameter_status.set("请输入有效数字。")
            return
        row["updating"] = True
        try:
            row["scale"].set(val)
            row["entry_var"].set(str(val))
        finally:
            row["updating"] = False
        self._blur_inputs()
        self._write_hw_control(ctrl, val, reload_all=False)

    def _write_hw_control(self, control: HardwareControl, value: int, reload_all: bool) -> None:
        cam = self._active_camera()
        if cam is None:
            return
        self.parameter_status.set(f"正在写入 {control.label}…")

        def _worker() -> None:
            err = write_control(cam.name, cam.identifier, control, value)
            if reload_all:
                updated = read_controls(cam.name, cam.identifier)
                msg = err or f"已应用 {control.label}：{format_control_value(control, value)}"
                self.root.after(0, lambda c=updated, m=msg: self._finish_hw_reload(c, m))
            else:
                if not err:
                    control.current = value
                msg = err or f"已应用 {control.label}：{format_control_value(control, value)}"
                self.root.after(0, lambda m=msg: self.parameter_status.set(m))

        Thread(target=_worker, daemon=True).start()

    def lock_manual_mode(self) -> None:
        cam = self._active_camera()
        if cam is None:
            return
        self.parameter_status.set("正在锁定手动曝光、白平衡与对焦…")

        def _worker() -> None:
            apply_control_map(cam.name, cam.identifier, {"exposure_mode": 1, "wb_mode": 0, "focus_mode": 0})
            updated = read_controls(cam.name, cam.identifier)
            self.root.after(
                0,
                lambda c=updated: self._finish_hw_reload(c, "已锁定为手动模式（防止色温与曝光漂移）。"),
            )

        Thread(target=_worker, daemon=True).start()

    def reset_hw_defaults(self) -> None:
        cam = self._active_camera()
        if cam is None:
            return
        self.parameter_status.set("正在恢复硬件出厂默认值…")

        def _worker() -> None:
            reset_controls_to_default(cam.name, cam.identifier)
            updated = read_controls(cam.name, cam.identifier)
            self.root.after(0, lambda c=updated: self._finish_hw_reload(c, "已恢复硬件出厂默认值。"))

        Thread(target=_worker, daemon=True).start()

    def export_presets(self) -> None:
        from tkinter import filedialog

        if not self.store.load_presets():
            self.photo_status.set("当前没有可导出的预设，请先保存预设。")
            return
        selected = filedialog.asksaveasfilename(
            parent=self.root,
            title="导出预设",
            defaultextension=".json",
            initialfile="camdeck-presets.json",
            filetypes=[("CamDeck 预设文件", "*.json"), ("所有文件", "*.*")],
        )
        if not selected:
            return
        try:
            count = self.store.export_presets(Path(selected))
            self.photo_status.set(f"已导出 {count} 个预设至 {Path(selected).name}。")
        except OSError as error:
            self.photo_status.set(f"导出预设失败：{error}")

    def import_presets(self) -> None:
        from tkinter import filedialog

        selected = filedialog.askopenfilename(
            parent=self.root,
            title="导入预设",
            filetypes=[("CamDeck 预设文件", "*.json"), ("所有文件", "*.*")],
        )
        if not selected:
            return
        try:
            count = self.store.import_presets(Path(selected))
            self.reload_presets_menu()
            self.photo_status.set(f"已导入 {count} 个预设。" if count else "文件中未找到有效预设。")
        except (OSError, ValueError) as error:
            self.photo_status.set(f"导入预设失败：{error}")

    def save_current_config(self) -> None:
        try:
            self.store.save_config(
                {
                    "single_folder": str(self.single_folder) if self.single_folder else "",
                    "label": self.label_var.get(),
                    "format_key": self._current_format_key(),
                    "stabilize": self.stabilize_var.get(),
                    "delay": self.delay_var.get(),
                    "overlay": self.overlay_var.get(),
                    "rotation": self.rotation_var.get(),
                    "flip_h": self.flip_h_var.get(),
                    "flip_v": self.flip_v_var.get(),
                    "count": self.count.get(),
                    "interval": self.interval.get(),
                }
            )
        except OSError:
            pass

    def tick(self) -> None:
        now = monotonic()
        if self.flash_until and now >= self.flash_until:
            self.flash_until = 0.0
            self.preview.configure(highlightbackground="#333333")

        if self.pending:
            future, finished = self.pending
            if future.done():
                self.pending = None
                try:
                    finished(future.result())
                except (OSError, RuntimeError, subprocess.SubprocessError) as error:
                    self.status.set(f"读取摄像头失败：{error}")

        frame = self.ready_frame()
        if frame is not None and frame.sequence != self.last_preview_sequence:
            self.last_preview_sequence = frame.sequence
            self.sharpness, thumb = compute_sharpness_and_luma(frame.rgb, frame.size[0], frame.size[1])
            self.motion = compute_motion(self.prev_thumb, thumb)
            self.prev_thumb = thumb
            if self.sharpness > self.peak_sharpness:
                self.peak_sharpness = self.sharpness
            if now - self.last_focus_ui_update >= 0.20:
                self.last_focus_ui_update = now
                state_tag = ""
                if self.auto_trigger_var.get():
                    state_tag = " · 等待目标" if self.auto_tracker.state == "IDLE" else " · 检测稳定中…"
                self.focus_status.set(
                    f"清晰度 {self.sharpness:4.0f}（峰值 {self.peak_sharpness:4.0f}）· 抖动 {self.motion:4.1f}{state_tag}"
                )
            self.draw_preview(frame)
            if self.auto_trigger_var.get() and self.job is None and self.pending is None:
                if self.auto_tracker.update(self.motion, now):
                    self.take_single(auto=True)
        elif self.stream is not None:
            if self.stream.done.is_set():
                error = self.stop_preview()
                self.status.set(f"摄像头停止：{error or '请检查连接和隐私权限。'}")
            elif frame is None and self.last_preview_sequence:
                self.status.set("未收到新的相机画面。")
            elif (
                not self.settings_dialog
                and now - self.stream.started >= FRAME_TIMEOUT
                and not self.last_preview_sequence
            ):
                self.stop_preview()
                self.status.set("等待相机画面超时。请刷新设备或试用其他采集档位。")

        self.update_job(frame)
        self.update_controls()
        self.root.after(40, self.tick)

    def close(self) -> None:
        self.save_current_config()
        self.stop_preview()
        self.worker.shutdown(wait=False, cancel_futures=True)
        self.root.destroy()


def run(args) -> int:
    import tkinter as tk

    try:
        if args.list:
            success = False
            for camera in cameras():
                print(f"\n{camera.name}")
                try:
                    formats = camera_formats(camera)
                except RuntimeError as error:
                    print(f"  {error}")
                    continue
                for size in sorted({fmt.size for fmt in formats}):
                    rates = ", ".join(map(fps_text, camera_rates(formats, size)))
                    print(f"  {output_size_text(formats, size):>11}  {rates} fps")
                for control in read_controls(camera.name, camera.identifier):
                    if control.choices:
                        description = "、".join(control.choices[k] for k in sorted(control.choices))
                    else:
                        description = f"{control.minimum}–{control.maximum}，步进 {control.step}"
                    access = "可调" if control.writable else "当前只读"
                    print(
                        f"  {control.label} = {format_control_value(control, control.current)}"
                        f"（{description}，{access}）"
                    )
                success = True
            return int(not success)
        if args.check:
            camera = choose_camera(cameras(), args.device)
            width, height = map(int, args.mode[0].split("x"))
            return check_stream(camera, (width, height), float(args.mode[1]))
        root = tk.Tk()
        CameraWindow(root)
        root.mainloop()
    except (OSError, RuntimeError, subprocess.SubprocessError, tk.TclError) as error:
        print(f"{APP_NAME} 启动失败：{error}", file=sys.stderr)
        return 1
    return 0
