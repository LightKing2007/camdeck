"""Unit tests for sharpness evaluation, auto-trigger, dataset archiving, and presets."""

from __future__ import annotations

import csv
import tempfile
import unittest
from pathlib import Path

from camdeck.dataset import (
    AutoTriggerTracker,
    PresetStore,
    append_metadata_csv,
    build_photo_path,
    compute_motion,
    compute_sharpness_and_luma,
    count_label_photos,
    sanitize_label,
)


def _make_flat_rgb(width: int, height: int, val: int) -> bytes:
    return bytes([val, val, val]) * (width * height)


def _make_checkerboard_rgb(width: int, height: int) -> bytes:
    out = bytearray(width * height * 3)
    for y in range(height):
        for x in range(width):
            v = 240 if ((x + y) % 2 == 0) else 20
            idx = (y * width + x) * 3
            out[idx] = out[idx + 1] = out[idx + 2] = v
    return bytes(out)


class TestDatasetEngine(unittest.TestCase):
    def test_sanitize_label(self) -> None:
        self.assertEqual(sanitize_label(" 黄芪 / 切片 "), "黄芪___切片")
        self.assertEqual(sanitize_label("当归_全归"), "当归_全归")
        self.assertEqual(sanitize_label("...   ..."), "")

    def test_sharpness_distinguishes_blur_vs_sharp(self) -> None:
        flat_sharp, flat_thumb = compute_sharpness_and_luma(_make_flat_rgb(120, 90, 128), 120, 90)
        sharp_val, sharp_thumb = compute_sharpness_and_luma(_make_checkerboard_rgb(120, 90), 120, 90)
        self.assertEqual(flat_sharp, 0.0)
        self.assertGreater(sharp_val, 1000.0)
        self.assertEqual(len(flat_thumb), 24 * 18)
        self.assertGreater(compute_motion(flat_thumb, sharp_thumb), 50.0)
        self.assertEqual(compute_motion(flat_thumb, flat_thumb), 0.0)

    def test_auto_trigger_state_machine(self) -> None:
        tracker = AutoTriggerTracker(
            motion_threshold=6.0,
            stable_threshold=2.0,
            settle_seconds=0.5,
            cooldown_seconds=1.0,
        )
        # Idle while still
        self.assertFalse(tracker.update(0.5, 1.0))
        # Hand places herb -> moving
        self.assertFalse(tracker.update(12.0, 1.2))
        self.assertEqual(tracker.state, "MOVING")
        # Hand removed -> settles
        self.assertFalse(tracker.update(1.0, 1.4))
        self.assertFalse(tracker.update(0.8, 1.8))
        # Settled >= 0.5s -> fires!
        self.assertTrue(tracker.update(0.6, 1.95))
        self.assertEqual(tracker.state, "IDLE")
        # Cooldown suppresses immediate re-trigger
        self.assertFalse(tracker.update(15.0, 2.2))

    def test_build_photo_path_and_metadata_csv(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            path, idx = build_photo_path(root, "黄芪_切片", ".png")
            self.assertEqual(idx, 1)
            self.assertEqual(path.parent, root / "黄芪_切片")
            self.assertTrue(path.name.startswith("黄芪_切片_"))
            self.assertTrue(path.name.endswith("_0001.png"))
            path.write_bytes(b"fake-png")
            self.assertEqual(count_label_photos(root, "黄芪_切片"), 1)

            csv_path = append_metadata_csv(
                root,
                path,
                label="黄芪_切片",
                width=1600,
                height=1200,
                image_format="png",
                sharpness=152.34,
                motion=0.45,
                camera="DECXIN Camera",
                exposure_ms="10",
                gain="4",
                color_temp_k="5200",
            )
            with csv_path.open("r", encoding="utf-8-sig", newline="") as handle:
                rows = list(csv.reader(handle))
            self.assertEqual(len(rows), 2)
            self.assertEqual(rows[0][0], "timestamp")
            self.assertEqual(rows[1][3], "黄芪_切片")
            self.assertEqual(rows[1][6], "png")
            self.assertEqual(rows[1][7], "152.34")

    def test_preset_store_roundtrip(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = PresetStore(Path(tmp))
            store.save_config({"label": "当归", "stabilize": True})
            self.assertEqual(store.load_config()["label"], "当归")

            store.save_preset("白底环形灯", {"format_key": "png", "delay": "1"})
            self.assertIn("白底环形灯", store.load_presets())

            export_file = Path(tmp) / "exported.json"
            self.assertEqual(store.export_presets(export_file), 1)

            other_store = PresetStore(Path(tmp) / "other")
            self.assertEqual(other_store.import_presets(export_file), 1)
            self.assertEqual(other_store.load_presets()["白底环形灯"]["format_key"], "png")

            # Cross-platform import from macOS-style preset schema
            mac_export = Path(tmp) / "mac_presets.json"
            mac_export.write_text(
                '{"schema":"camdeck-presets-v1","presets":{"Mac工位":'
                '{"format":2,"overlay":3,"rotation":1,"flipH":true,"flipV":false,"delay":2,'
                '"uvc":{"exposure_mode":1,"gain":8}}}}',
                encoding="utf-8",
            )
            self.assertEqual(other_store.import_presets(mac_export), 1)
            imported = other_store.load_presets()["Mac工位"]
            self.assertEqual(imported["format_key"], "png")
            self.assertEqual(imported["overlay"], "1:1 方框")
            self.assertEqual(imported["rotation"], "90°")
            self.assertTrue(imported["flip_h"])
            self.assertEqual(imported["uvc"]["gain"], 8)

            store.delete_preset("白底环形灯")
            self.assertNotIn("白底环形灯", store.load_presets())


if __name__ == "__main__":
    unittest.main()
