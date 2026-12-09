"""Cross-platform unit tests for Windows DirectShow hardware control helpers."""

from __future__ import annotations

import unittest

from camdeck.windows_uvc import (
    CONTROL_SPECS,
    DSHOW_FLAG_AUTO,
    DSHOW_FLAG_MANUAL,
    HardwareControl,
    _dshow_flag_to_mode,
    _mode_to_dshow_flag,
    format_control_value,
    snap_to_step,
)


class TestWindowsUVC(unittest.TestCase):
    def test_control_specs_cover_core_uvc_keys(self) -> None:
        keys = {spec.key for spec in CONTROL_SPECS} | {
            spec.mode_key for spec in CONTROL_SPECS if spec.mode_key
        }
        expected = {
            "exposure_mode",
            "exposure_ev",
            "gain",
            "brightness",
            "contrast",
            "saturation",
            "sharpness",
            "gamma",
            "wb_mode",
            "color_temp_k",
            "focus_mode",
            "focus_pos",
        }
        self.assertEqual(keys, expected)

    def test_mode_flag_mapping(self) -> None:
        self.assertEqual(_mode_to_dshow_flag("exposure_mode", 1), DSHOW_FLAG_MANUAL)
        self.assertEqual(_mode_to_dshow_flag("exposure_mode", 2), DSHOW_FLAG_AUTO)
        self.assertEqual(_dshow_flag_to_mode("exposure_mode", DSHOW_FLAG_MANUAL), 1)
        self.assertEqual(_dshow_flag_to_mode("exposure_mode", DSHOW_FLAG_AUTO), 2)

        self.assertEqual(_mode_to_dshow_flag("wb_mode", 0), DSHOW_FLAG_MANUAL)
        self.assertEqual(_mode_to_dshow_flag("wb_mode", 1), DSHOW_FLAG_AUTO)
        self.assertEqual(_dshow_flag_to_mode("wb_mode", DSHOW_FLAG_MANUAL), 0)
        self.assertEqual(_dshow_flag_to_mode("wb_mode", DSHOW_FLAG_AUTO), 1)

    def test_snap_and_format(self) -> None:
        ctrl = HardwareControl(
            key="color_temp_k",
            label="色温（K）",
            interface="vp",
            prop_id=7,
            is_mode=False,
            current=4500,
            minimum=2800,
            maximum=6500,
            step=100,
            default=4600,
            writable=True,
        )
        self.assertEqual(snap_to_step(ctrl, 4540), 4500)
        self.assertEqual(snap_to_step(ctrl, 4560), 4600)
        self.assertEqual(snap_to_step(ctrl, 1000), 2800)
        self.assertEqual(snap_to_step(ctrl, 9999), 6500)
        self.assertEqual(format_control_value(ctrl, 4500), "4500")

        mode_ctrl = HardwareControl(
            key="wb_mode",
            label="白平衡模式",
            interface="vp",
            prop_id=7,
            is_mode=True,
            current=0,
            minimum=0,
            maximum=1,
            step=1,
            default=1,
            writable=True,
            choices={0: "手动", 1: "自动"},
        )
        self.assertEqual(format_control_value(mode_ctrl, 0), "手动")
        self.assertEqual(format_control_value(mode_ctrl, 1), "自动")


if __name__ == "__main__":
    unittest.main()
