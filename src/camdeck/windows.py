"""Windows DirectShow capture, preview, and photo saving for CamDeck."""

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

NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)
DIRECTSHOW = ("-f", "dshow")
PREFERRED_SIZE = (1600, 1200)
PREFERRED_FPS = 30.0
FRAME_TIMEOUT = 8
PROCESS_CLOSE_TIMEOUT = 3.0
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


@dataclass(frozen=True)
class Frame:
    sequence: int
    time: float
    size: tuple[int, int]
    rgb: bytes


@dataclass
class PhotoJob:
    folder: Path
    count: int
    interval: float
    single_path: Path | None
    after_sequence: int
    next_shot: float
    saved: int = 0
    writing: Future | None = None
    stopping: bool = False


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
    # The sources command returns device identifiers and names on stdout.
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
    return formats


def size_text(size: tuple[int, int]) -> str:
    return f"{size[0]}x{size[1]}"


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
    return ffmpeg_command(
        "-loglevel",
        "error",
        *DIRECTSHOW,
        *dialog,
        "-video_size",
        size_text(fmt.size),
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


def save_jpeg(frame: Frame, path: Path) -> None:
    from PIL import Image, ImageCms

    image = Image.frombytes("RGB", frame.size, frame.rgb)
    profile = ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB")).tobytes()
    temporary_path: Path | None = None
    try:
        with NamedTemporaryFile(
            dir=path.parent, prefix=".photo-", suffix=".tmp", delete=False
        ) as temporary:
            temporary_path = Path(temporary.name)
            image.save(temporary, format="JPEG", quality=93, icc_profile=profile)
        os.replace(temporary_path, path)
    finally:
        if temporary_path is not None:
            temporary_path.unlink(missing_ok=True)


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
        root.title(APP_NAME)
        root.geometry("1000x680")
        root.minsize(710, 450)
        root.protocol("WM_DELETE_WINDOW", self.close)
        self.worker = ThreadPoolExecutor(max_workers=1)
        self.pending = None
        self.stream: VideoStream | None = None
        self.settings_dialog = False
        self.last_preview_sequence = 0
        self.rate_start: tuple[int, float] | None = None
        self.measured_fps = "正在测量"
        self.preview_image = None
        self.devices: list[Camera] = []
        self.formats: list[Format] = []
        self.job: PhotoJob | None = None
        self.single_folder: Path | None = None
        self.last_folder: Path | None = None
        self.status = tk.StringVar()
        self.photo_status = tk.StringVar()

        body = ttk.Frame(root, padding=12)
        body.pack(fill="both", expand=True)
        toolbar = ttk.Frame(body)
        toolbar.pack(fill="x")
        self.device_menu = self.menu(toolbar, "摄像头", 25, self.load_modes)
        self.size_menu = self.menu(toolbar, "采集分辨率", 12, self.update_rates)
        self.rate_menu = self.menu(toolbar, "帧率", 8, self.start_preview)
        self.refresh_button = ttk.Button(toolbar, text="刷新设备", command=self.refresh)
        self.refresh_button.pack(side="left", padx=4)

        self.preview = tk.Canvas(body, background="#161616", highlightthickness=0)
        self.preview.pack(fill="both", expand=True, pady=(8, 4))
        self.preview_item = self.preview.create_image(0, 0)
        ttk.Label(body, textvariable=self.status, wraplength=680).pack(anchor="w", pady=(0, 5))

        single_row = ttk.Frame(body)
        single_row.pack(fill="x", pady=3)
        self.single_button = ttk.Button(single_row, text="拍一张", command=self.take_single)
        self.single_button.pack(side="left", padx=(0, 5))
        self.folder_button = ttk.Button(
            single_row, text="设置单张保存位置…", command=self.choose_single_folder
        )
        self.folder_button.pack(side="left", padx=5)
        self.settings_button = ttk.Button(single_row, text="摄像头属性…", command=self.show_settings)
        self.settings_button.pack(side="left", padx=5)
        self.open_folder_button = ttk.Button(
            single_row, text="打开照片文件夹", command=self.open_folder
        )
        self.open_folder_button.pack(side="left", padx=5)

        batch_row = ttk.Frame(body)
        batch_row.pack(fill="x", pady=3)
        self.count = self.entry(batch_row, "张数", "10")
        self.interval = self.entry(batch_row, "间隔（秒）", "1")
        self.batch_button = ttk.Button(batch_row, text="批量拍照…", command=self.take_batch)
        self.batch_button.pack(side="left", padx=5)
        ttk.Button(batch_row, text="复制诊断", command=self.copy_diagnostics).pack(
            side="left", padx=5
        )
        ttk.Label(body, textvariable=self.photo_status, wraplength=680).pack(anchor="w")
        self.refresh()
        root.after(50, self.tick)

    def menu(self, parent, label, width, action):
        from tkinter import ttk

        ttk.Label(parent, text=label).pack(side="left", padx=(0, 4))
        menu = ttk.Combobox(parent, width=width, state="readonly")
        menu.pack(side="left", padx=(0, 9))
        menu.bind("<<ComboboxSelected>>", lambda _event: action())
        return menu

    def entry(self, parent, label, value):
        from tkinter import ttk

        ttk.Label(parent, text=label).pack(side="left", padx=(0, 4))
        field = ttk.Entry(parent, width=7)
        field.insert(0, value)
        field.pack(side="left", padx=(0, 9))
        return field

    def ready_frame(self) -> Frame | None:
        frame = self.stream.latest if self.stream and not self.stream.done.is_set() else None
        return frame if frame and monotonic() - frame.time < 2 else None

    def update_controls(self) -> None:
        idle = self.pending is None and self.job is None
        ready = idle and self.ready_frame() is not None
        for menu in (self.device_menu, self.size_menu, self.rate_menu):
            menu.configure(state="readonly" if idle and menu["values"] else "disabled")
        for widget in (self.refresh_button, self.folder_button, self.count, self.interval):
            widget.configure(state="normal" if idle else "disabled")
        self.single_button.configure(state="normal" if ready else "disabled")
        self.settings_button.configure(state="normal" if idle and self.rate_menu.get() else "disabled")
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
        default = next((size for size in (PREFERRED_SIZE, (1920, 1080)) if size in sizes), sizes[-1])
        self.size_menu["values"] = [size_text(size) for size in sizes]
        self.size_menu.set(size_text(default))
        self.update_rates()

    def selected_size(self) -> tuple[int, int]:
        width, height = self.size_menu.get().split("x")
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
        self.preview_image = None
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
        self.update_controls()

    def draw_preview(self, frame: Frame) -> None:
        from PIL import Image, ImageTk

        image = Image.frombytes("RGB", frame.size, frame.rgb)
        width, height = self.preview.winfo_width(), self.preview.winfo_height()
        image.thumbnail((max(1, width), max(1, height)), Image.Resampling.BILINEAR)
        self.preview_image = ImageTk.PhotoImage(image)
        self.preview.coords(self.preview_item, width / 2, height / 2)
        self.preview.itemconfigure(self.preview_item, image=self.preview_image)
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
        folder = self.choose_folder("选择单张照片的保存位置")
        if folder is not None:
            self.single_folder = self.last_folder = folder
            self.photo_status.set(f"单张保存位置：{folder}")

    def open_folder(self) -> None:
        if self.last_folder:
            try:
                os.startfile(self.last_folder)
            except OSError as error:
                self.photo_status.set(f"无法打开照片文件夹：{error}")

    def take_single(self) -> None:
        if self.job is not None:
            return
        if self.single_folder is None:
            self.choose_single_folder()
        if self.single_folder is not None:
            file = self.single_folder / f"photo_{stamp()}.jpg"
            self.start_job(self.single_folder, 1, 0, file)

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
            folder = parent / f"Photos-{stamp()}"
            try:
                folder.mkdir()
            except OSError as error:
                self.photo_status.set(f"无法创建保存目录：{error}")
                return
            self.start_job(folder, count, interval)

    def start_job(
        self, folder: Path, count: int, interval: float, file: Path | None = None
    ) -> None:
        frame = self.ready_frame()
        if frame is None:
            self.photo_status.set("请等待相机画面恢复后再拍摄。")
            return
        self.last_folder = folder
        self.job = PhotoJob(folder, count, interval, file, frame.sequence, monotonic())
        self.photo_status.set("正在等待画面…")
        self.update_controls()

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
            if job.single_path:
                self.photo_status.set(f"已保存 {job.single_path.name} · {self.size_menu.get()}")
            else:
                text = "拍摄完成" if job.saved == job.count else "正在拍摄"
                self.photo_status.set(
                    f"{text} · {job.saved} / {job.count} 张 · {self.size_menu.get()}"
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
            return
        if frame is None or frame.sequence <= job.after_sequence:
            if self.stream is None or now - job.next_shot >= FRAME_TIMEOUT:
                self.photo_status.set(f"未收到新的摄像头画面，已保存 {job.saved} 张。")
                self.job = None
            return
        path = job.single_path or job.folder / f"photo_{job.saved + 1:04d}.jpg"
        job.writing = self.worker.submit(save_jpeg, frame, path)
        job.after_sequence = frame.sequence
        job.next_shot = now + job.interval

    def tick(self) -> None:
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
            self.draw_preview(frame)
        elif self.stream is not None:
            if self.stream.done.is_set():
                error = self.stop_preview()
                self.status.set(f"摄像头停止：{error or '请检查连接和隐私权限。'}")
            elif frame is None and self.last_preview_sequence:
                self.status.set("未收到新的相机画面。")
            elif (
                not self.settings_dialog
                and monotonic() - self.stream.started >= FRAME_TIMEOUT
                and not self.last_preview_sequence
            ):
                self.stop_preview()
                self.status.set("等待相机画面超时。请刷新设备或试用其他采集档位。")
        self.update_job(frame)
        self.update_controls()
        self.root.after(50, self.tick)

    def close(self) -> None:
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
                    print(f"  {size_text(size):>11}  {rates} fps")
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
