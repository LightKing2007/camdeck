"""Sharpness evaluation, motion-based auto-trigger, dataset archiving, and presets."""

from __future__ import annotations

import csv
import json
import os
import re
import sys
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from typing import Any
from uuid import uuid4

CSV_HEADERS = [
    "timestamp",
    "filename",
    "relative_path",
    "label",
    "width",
    "height",
    "format",
    "sharpness",
    "motion",
    "camera",
    "exposure_ms",
    "gain",
    "color_temp_k",
]

VALID_IMAGE_FORMATS = {
    "jpg95": ("JPEG (95)", ".jpg", "JPEG", 95),
    "jpg98": ("JPEG (98)", ".jpg", "JPEG", 98),
    "png": ("PNG 无损", ".png", "PNG", 0),
}


def sanitize_label(label: str) -> str:
    """Sanitize a dataset class label for safe folder and file naming."""
    cleaned = re.sub(r'[<>:"/\\|?*\x00-\x1f]+', "_", label.strip())
    cleaned = re.sub(r"\s+", "_", cleaned).strip("._")
    return cleaned


def compute_sharpness_and_luma(
    rgb: bytes, width: int, height: int
) -> tuple[float, list[int]]:
    """Compute center-ROI Laplacian variance (sharpness) and a 24x18 luma thumbnail.

    Uses strided sampling over the center 60% ROI so evaluation stays fast
    (a few milliseconds in pure Python even for 1080p/4K frames).
    """
    if width < 8 or height < 8 or len(rgb) < width * height * 3:
        return 0.0, []

    view = memoryview(rgb)

    # 1. Center 60% ROI strided grid for sharpness (target ~64x48 grid)
    x0 = width // 5
    x1 = width - x0
    y0 = height // 5
    y1 = height - y0
    roi_w = max(4, x1 - x0)
    roi_h = max(4, y1 - y0)
    sx = max(1, roi_w // 64)
    sy = max(1, roi_h // 48)

    xs = range(x0, x1, sx)
    ys = range(y0, y1, sy)
    gw = len(xs)
    gh = len(ys)
    if gw < 3 or gh < 3:
        return 0.0, []

    row_stride = width * 3
    grid: list[int] = [0] * (gw * gh)
    idx = 0
    for y in ys:
        row_base = y * row_stride
        for x in xs:
            off = row_base + x * 3
            # Fast integer Rec.601 luma approximation
            grid[idx] = (view[off] * 77 + view[off + 1] * 150 + view[off + 2] * 29) >> 8
            idx += 1

    # Discrete 4-neighbor Laplacian variance
    lap_sum = 0.0
    lap_sq_sum = 0.0
    count = (gh - 2) * (gw - 2)
    for r in range(1, gh - 1):
        base = r * gw
        for c in range(1, gw - 1):
            p = base + c
            lap = (
                grid[p - gw]
                + grid[p + gw]
                + grid[p - 1]
                + grid[p + 1]
                - (grid[p] << 2)
            )
            lap_sum += lap
            lap_sq_sum += lap * lap

    mean = lap_sum / count
    sharpness = max(0.0, (lap_sq_sum / count) - mean * mean)

    # 2. Compact 24x18 thumbnail across the full frame for motion detection
    tw, th = 24, 18
    thumb: list[int] = []
    for ty in range(th):
        y = (ty * height) // th
        row_base = y * row_stride
        for tx in range(tw):
            x = (tx * width) // tw
            off = row_base + x * 3
            thumb.append((view[off] * 77 + view[off + 1] * 150 + view[off + 2] * 29) >> 8)

    return sharpness, thumb


def compute_motion(prev_thumb: list[int] | None, curr_thumb: list[int]) -> float:
    """Return mean absolute luma difference (0..255) between two thumbnails."""
    if not prev_thumb or not curr_thumb or len(prev_thumb) != len(curr_thumb):
        return 0.0
    diff = sum(abs(a - b) for a, b in zip(prev_thumb, curr_thumb, strict=True))
    return diff / len(curr_thumb)


class AutoTriggerTracker:
    """State machine that triggers capture after motion settles (hands-free mode).

    Workflow:
      IDLE -> motion >= motion_threshold -> MOVING
      MOVING -> motion <= stable_threshold for settle_seconds -> TRIGGER (back to IDLE)
    """

    def __init__(
        self,
        motion_threshold: float = 6.0,
        stable_threshold: float = 2.0,
        settle_seconds: float = 0.65,
        cooldown_seconds: float = 1.2,
    ) -> None:
        self.motion_threshold = motion_threshold
        self.stable_threshold = stable_threshold
        self.settle_seconds = settle_seconds
        self.cooldown_seconds = cooldown_seconds
        self.state = "IDLE"
        self.stable_since: float | None = None
        self.last_trigger: float = -1e9

    def reset(self) -> None:
        self.state = "IDLE"
        self.stable_since = None

    def update(self, motion: float, now: float) -> bool:
        """Feed latest motion score; returns True when capture should fire."""
        if now - self.last_trigger < self.cooldown_seconds:
            return False

        if self.state == "IDLE":
            if motion >= self.motion_threshold:
                self.state = "MOVING"
                self.stable_since = None
            return False

        # state == "MOVING"
        if motion > self.stable_threshold:
            self.stable_since = None
            return False

        if self.stable_since is None:
            self.stable_since = now
            return False

        if now - self.stable_since >= self.settle_seconds:
            self.state = "IDLE"
            self.stable_since = None
            self.last_trigger = now
            return True
        return False


@dataclass
class SavedPhotoRecord:
    path: Path
    root: Path
    label: str
    sharpness: float
    motion: float


def count_label_photos(root: Path, label: str) -> int:
    """Count existing saved photos inside the label directory (or root if empty)."""
    clean = sanitize_label(label)
    target = root / clean if clean else root
    if not target.is_dir():
        return 0
    return sum(
        1
        for entry in target.iterdir()
        if entry.is_file() and entry.suffix.lower() in {".jpg", ".jpeg", ".png"}
    )


def build_photo_path(root: Path, label: str, extension: str) -> tuple[Path, int]:
    """Build target photo path (creating class subfolder if needed) and return (path, index)."""
    clean = sanitize_label(label)
    now_str = datetime.now().strftime("%Y%m%d-%H%M%S")
    if clean:
        folder = root / clean
        folder.mkdir(parents=True, exist_ok=True)
        index = count_label_photos(root, clean) + 1
        candidate = folder / f"{clean}_{now_str}_{index:04d}{extension}"
        while candidate.exists():
            index += 1
            candidate = folder / f"{clean}_{now_str}_{index:04d}{extension}"
        return candidate, index
    root.mkdir(parents=True, exist_ok=True)
    candidate = root / f"photo_{now_str}-{uuid4().hex[:8]}{extension}"
    return candidate, count_label_photos(root, "") + 1


def append_metadata_csv(
    root: Path,
    photo_path: Path,
    *,
    label: str,
    width: int,
    height: int,
    image_format: str,
    sharpness: float,
    motion: float,
    camera: str,
    exposure_ms: str = "",
    gain: str = "",
    color_temp_k: str = "",
) -> Path:
    """Append a capture metadata row to `<root>/metadata.csv` (UTF-8 with BOM for Excel)."""
    csv_path = root / "metadata.csv"
    is_new = not csv_path.exists() or csv_path.stat().st_size == 0
    try:
        rel = photo_path.relative_to(root).as_posix()
    except ValueError:
        rel = photo_path.name

    row = [
        datetime.now().isoformat(timespec="seconds"),
        photo_path.name,
        rel,
        sanitize_label(label),
        width,
        height,
        image_format,
        f"{sharpness:.2f}",
        f"{motion:.2f}",
        camera,
        exposure_ms,
        gain,
        color_temp_k,
    ]
    encoding = "utf-8-sig" if is_new else "utf-8"
    with csv_path.open("a", newline="", encoding=encoding) as handle:
        writer = csv.writer(handle)
        if is_new:
            writer.writerow(CSV_HEADERS)
        writer.writerow(row)
    return csv_path


def default_config_dir() -> Path:
    """Return platform-appropriate application support directory for CamDeck."""
    if sys.platform == "win32":
        base = Path(os.environ.get("APPDATA", Path.home() / "AppData" / "Roaming"))
        return base / "CamDeck"
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Application Support" / "CamDeck"
    base = Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config"))
    return base / "camdeck"


class PresetStore:
    """JSON persistence for user preferences and named shooting presets."""

    def __init__(self, directory: Path | None = None) -> None:
        self.directory = directory or default_config_dir()
        self.config_path = self.directory / "config.json"
        self.presets_path = self.directory / "presets.json"

    def load_config(self) -> dict[str, Any]:
        if not self.config_path.is_file():
            return {}
        try:
            data = json.loads(self.config_path.read_text(encoding="utf-8"))
            return data if isinstance(data, dict) else {}
        except (OSError, ValueError):
            return {}

    def save_config(self, config: dict[str, Any]) -> None:
        self.directory.mkdir(parents=True, exist_ok=True)
        self.config_path.write_text(
            json.dumps(config, ensure_ascii=False, indent=2), encoding="utf-8"
        )

    def load_presets(self) -> dict[str, dict[str, Any]]:
        if not self.presets_path.is_file():
            return {}
        try:
            data = json.loads(self.presets_path.read_text(encoding="utf-8"))
            return data if isinstance(data, dict) else {}
        except (OSError, ValueError):
            return {}

    def save_preset(self, name: str, payload: dict[str, Any]) -> None:
        presets = self.load_presets()
        presets[name] = payload
        self.directory.mkdir(parents=True, exist_ok=True)
        self.presets_path.write_text(
            json.dumps(presets, ensure_ascii=False, indent=2), encoding="utf-8"
        )

    def delete_preset(self, name: str) -> None:
        presets = self.load_presets()
        if name in presets:
            del presets[name]
            self.directory.mkdir(parents=True, exist_ok=True)
            self.presets_path.write_text(
                json.dumps(presets, ensure_ascii=False, indent=2), encoding="utf-8"
            )
