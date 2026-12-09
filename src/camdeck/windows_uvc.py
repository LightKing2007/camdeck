"""Native Windows DirectShow hardware control via COM (IAMVideoProcAmp & IAMCameraControl).

Uses Python's built-in `ctypes` with zero external dependencies so Windows has
full hardware parameter parity with macOS UVC controls.
"""

from __future__ import annotations

import ctypes
import sys
from dataclasses import dataclass

# DirectShow VideoProcAmp & CameraControl flags
DSHOW_FLAG_AUTO = 0x0001
DSHOW_FLAG_MANUAL = 0x0002

# VideoProcAmpProperty enum values
VP_BRIGHTNESS = 0
VP_CONTRAST = 1
VP_SATURATION = 3
VP_SHARPNESS = 4
VP_GAMMA = 5
VP_WHITEBALANCE = 7
VP_GAIN = 9

# CameraControlProperty enum values
CC_EXPOSURE = 4
CC_FOCUS = 6


@dataclass
class HardwareControl:
    key: str
    label: str
    interface: str  # "vp" (IAMVideoProcAmp) or "cc" (IAMCameraControl)
    prop_id: int
    is_mode: bool
    current: int
    minimum: int
    maximum: int
    step: int
    default: int
    writable: bool
    choices: dict[int, str] | None = None


@dataclass(frozen=True)
class _ControlSpec:
    key: str
    label: str
    interface: str
    prop_id: int
    mode_key: str | None = None
    mode_label: str | None = None
    mode_choices: tuple[tuple[int, str], ...] | None = None


CONTROL_SPECS: tuple[_ControlSpec, ...] = (
    _ControlSpec(
        "exposure_ev",
        "曝光值（EV）",
        "cc",
        CC_EXPOSURE,
        mode_key="exposure_mode",
        mode_label="曝光模式",
        mode_choices=((1, "手动"), (2, "自动")),
    ),
    _ControlSpec("gain", "增益", "vp", VP_GAIN),
    _ControlSpec("brightness", "亮度", "vp", VP_BRIGHTNESS),
    _ControlSpec("contrast", "对比度", "vp", VP_CONTRAST),
    _ControlSpec("saturation", "饱和度", "vp", VP_SATURATION),
    _ControlSpec("sharpness", "锐度", "vp", VP_SHARPNESS),
    _ControlSpec("gamma", "伽马", "vp", VP_GAMMA),
    _ControlSpec(
        "color_temp_k",
        "色温（K）",
        "vp",
        VP_WHITEBALANCE,
        mode_key="wb_mode",
        mode_label="白平衡模式",
        mode_choices=((0, "手动"), (1, "自动")),
    ),
    _ControlSpec(
        "focus_pos",
        "焦点位置",
        "cc",
        CC_FOCUS,
        mode_key="focus_mode",
        mode_label="对焦模式",
        mode_choices=((0, "手动"), (1, "自动")),
    ),
)


def _mode_to_dshow_flag(key: str, mode_value: int) -> int:
    if key == "exposure_mode":
        return DSHOW_FLAG_AUTO if mode_value == 2 else DSHOW_FLAG_MANUAL
    return DSHOW_FLAG_AUTO if mode_value == 1 else DSHOW_FLAG_MANUAL


def _dshow_flag_to_mode(key: str, flags: int) -> int:
    is_auto = bool(flags & DSHOW_FLAG_AUTO)
    if key == "exposure_mode":
        return 2 if is_auto else 1
    return 1 if is_auto else 0


def format_control_value(control: HardwareControl, value: int) -> str:
    if control.choices:
        return control.choices.get(value, str(value))
    return str(value)


def snap_to_step(control: HardwareControl, value: int) -> int:
    step = max(1, control.step)
    clamped = max(control.minimum, min(control.maximum, value))
    return control.minimum + round((clamped - control.minimum) / step) * step


# ============================================================================
# Windows COM Implementation (only active on win32)
# ============================================================================

if sys.platform == "win32":
    from ctypes import POINTER, Structure, byref, c_long, c_ulong, c_ushort, c_void_p, c_wchar_p

    class GUID(Structure):
        _fields_ = [
            ("Data1", c_ulong),
            ("Data2", c_ushort),
            ("Data3", c_ushort),
            ("Data4", ctypes.c_ubyte * 8),
        ]

    class VARIANT(Structure):
        _fields_ = [
            ("vt", c_ushort),
            ("wReserved1", c_ushort),
            ("wReserved2", c_ushort),
            ("wReserved3", c_ushort),
            ("val1", c_void_p),
            ("val2", c_void_p),
        ]

    _ole32 = ctypes.windll.ole32
    _oleaut32 = ctypes.windll.oleaut32
    _ole32.CLSIDFromString.argtypes = [c_wchar_p, POINTER(GUID)]
    _ole32.CLSIDFromString.restype = c_long
    _ole32.CoInitializeEx.argtypes = [c_void_p, c_ulong]
    _ole32.CoInitializeEx.restype = c_long
    _ole32.CoUninitialize.argtypes = []
    _ole32.CoCreateInstance.argtypes = [
        POINTER(GUID),
        c_void_p,
        c_ulong,
        POINTER(GUID),
        POINTER(c_void_p),
    ]
    _ole32.CoCreateInstance.restype = c_long
    _oleaut32.VariantInit.argtypes = [POINTER(VARIANT)]
    _oleaut32.VariantClear.argtypes = [POINTER(VARIANT)]

    def _guid(text: str) -> GUID:
        g = GUID()
        _ole32.CLSIDFromString(text, byref(g))
        return g

    CLSID_SystemDeviceEnum = _guid("{62BE5D10-60EB-11D0-BD3B-00A0C911CE86}")
    CLSID_VideoInputDeviceCategory = _guid("{860BB310-5D01-11D0-BD3B-00A0C911CE86}")
    IID_ICreateDevEnum = _guid("{29840822-5B84-11D0-BD3B-00A0C911CE86}")
    IID_IPropertyBag = _guid("{55272A00-42CB-11CE-8135-00AA004BB851}")
    IID_IBaseFilter = _guid("{56A86895-0AD4-11CE-B03A-0020AF0BA770}")
    IID_IAMVideoProcAmp = _guid("{C6E13360-30AC-11D0-A18C-00A0C9118956}")
    IID_IAMCameraControl = _guid("{C6E13370-30AC-11D0-A18C-00A0C9118956}")

    CLSCTX_INPROC_SERVER = 1
    COINIT_APARTMENTTHREADED = 0x2
    VT_BSTR = 8

    def _vtable_fn(obj_ptr: int, index: int, restype, *argtypes):
        vtable = ctypes.cast(obj_ptr, POINTER(POINTER(c_void_p))).contents
        proto = ctypes.WINFUNCTYPE(restype, c_void_p, *argtypes)
        return proto(vtable[index])

    def _release(ptr: int | None) -> None:
        if ptr:
            _vtable_fn(ptr, 2, c_ulong)(ptr)

    def _query_interface(ptr: int, iid: GUID) -> int | None:
        out = c_void_p()
        hr = _vtable_fn(ptr, 0, c_long, POINTER(GUID), POINTER(c_void_p))(ptr, byref(iid), byref(out))
        return out.value if hr == 0 and out.value else None

    def _read_prop_string(bag_ptr: int, name: str) -> str:
        var = VARIANT()
        _oleaut32.VariantInit(byref(var))
        try:
            hr = _vtable_fn(bag_ptr, 3, c_long, c_wchar_p, POINTER(VARIANT), c_void_p)(
                bag_ptr, name, byref(var), None
            )
            if hr == 0 and var.vt == VT_BSTR and var.val1:
                return ctypes.wstring_at(var.val1)
            return ""
        finally:
            _oleaut32.VariantClear(byref(var))

    def _open_camera_filter(camera_name: str, camera_identifier: str) -> int | None:
        dev_enum = c_void_p()
        hr = _ole32.CoCreateInstance(
            byref(CLSID_SystemDeviceEnum),
            None,
            CLSCTX_INPROC_SERVER,
            byref(IID_ICreateDevEnum),
            byref(dev_enum),
        )
        if hr != 0 or not dev_enum.value:
            return None
        try:
            moniker_enum = c_void_p()
            hr = _vtable_fn(
                dev_enum.value, 3, c_long, POINTER(GUID), POINTER(c_void_p), c_ulong
            )(dev_enum.value, byref(CLSID_VideoInputDeviceCategory), byref(moniker_enum), 0)
            if hr != 0 or not moniker_enum.value:
                return None
            try:
                fallback_filter: int | None = None
                while True:
                    moniker = c_void_p()
                    fetched = c_ulong(0)
                    hr = _vtable_fn(
                        moniker_enum.value, 3, c_long, c_ulong, POINTER(c_void_p), POINTER(c_ulong)
                    )(moniker_enum.value, 1, byref(moniker), byref(fetched))
                    if hr != 0 or fetched.value == 0 or not moniker.value:
                        break
                    try:
                        bag = c_void_p()
                        friendly = ""
                        dev_path = ""
                        hr_bag = _vtable_fn(
                            moniker.value, 9, c_long, c_void_p, c_void_p, POINTER(GUID), POINTER(c_void_p)
                        )(moniker.value, None, None, byref(IID_IPropertyBag), byref(bag))
                        if hr_bag == 0 and bag.value:
                            try:
                                friendly = _read_prop_string(bag.value, "FriendlyName")
                                dev_path = _read_prop_string(bag.value, "DevicePath")
                            finally:
                                _release(bag.value)

                        exact_match = (
                            (camera_identifier and dev_path and camera_identifier.casefold() in dev_path.casefold())
                            or (camera_identifier and dev_path and dev_path.casefold() in camera_identifier.casefold())
                            or (camera_name and friendly.casefold() == camera_name.casefold())
                        )
                        loose_match = bool(camera_name and camera_name.casefold() in friendly.casefold())
                        if exact_match or (loose_match and fallback_filter is None):
                            flt = c_void_p()
                            hr_flt = _vtable_fn(
                                moniker.value, 8, c_long, c_void_p, c_void_p, POINTER(GUID), POINTER(c_void_p)
                            )(moniker.value, None, None, byref(IID_IBaseFilter), byref(flt))
                            if hr_flt == 0 and flt.value:
                                if exact_match:
                                    _release(fallback_filter)
                                    return flt.value
                                fallback_filter = flt.value
                    finally:
                        _release(moniker.value)
                return fallback_filter
            finally:
                _release(moniker_enum.value)
        finally:
            _release(dev_enum.value)

    def _get_range(iface_ptr: int, prop_id: int) -> tuple[int, int, int, int, int] | None:
        p_min, p_max, p_step, p_def, p_caps = c_long(), c_long(), c_long(), c_long(), c_long()
        hr = _vtable_fn(
            iface_ptr,
            3,
            c_long,
            c_long,
            POINTER(c_long),
            POINTER(c_long),
            POINTER(c_long),
            POINTER(c_long),
            POINTER(c_long),
        )(iface_ptr, prop_id, byref(p_min), byref(p_max), byref(p_step), byref(p_def), byref(p_caps))
        if hr != 0:
            return None
        return p_min.value, p_max.value, max(1, p_step.value), p_def.value, p_caps.value

    def _get_value(iface_ptr: int, prop_id: int) -> tuple[int, int] | None:
        val, flags = c_long(), c_long()
        hr = _vtable_fn(iface_ptr, 5, c_long, c_long, POINTER(c_long), POINTER(c_long))(
            iface_ptr, prop_id, byref(val), byref(flags)
        )
        if hr != 0:
            return None
        return val.value, flags.value

    def _set_value(iface_ptr: int, prop_id: int, value: int, flags: int) -> bool:
        hr = _vtable_fn(iface_ptr, 4, c_long, c_long, c_long, c_long)(
            iface_ptr, prop_id, value, flags
        )
        return hr == 0

    def _with_com(camera_name: str, camera_identifier: str, fn):
        hr_init = _ole32.CoInitializeEx(None, COINIT_APARTMENTTHREADED)
        need_uninit = hr_init in (0, 1)
        try:
            flt = _open_camera_filter(camera_name, camera_identifier)
            if not flt:
                return None
            vp = _query_interface(flt, IID_IAMVideoProcAmp)
            cc = _query_interface(flt, IID_IAMCameraControl)
            try:
                return fn(vp, cc)
            finally:
                _release(vp)
                _release(cc)
                _release(flt)
        finally:
            if need_uninit:
                _ole32.CoUninitialize()

    def read_controls(camera_name: str, camera_identifier: str) -> list[HardwareControl]:
        def _op(vp: int | None, cc: int | None) -> list[HardwareControl]:
            result: list[HardwareControl] = []
            for spec in CONTROL_SPECS:
                iface = vp if spec.interface == "vp" else cc
                if not iface:
                    continue
                rng = _get_range(iface, spec.prop_id)
                cur = _get_value(iface, spec.prop_id)
                if not rng or not cur:
                    continue
                lo, hi, step, default, caps = rng
                val, flags = cur
                supports_auto = bool(caps & DSHOW_FLAG_AUTO)
                supports_manual = bool(caps & DSHOW_FLAG_MANUAL)
                is_auto = bool(flags & DSHOW_FLAG_AUTO)

                if spec.mode_key and spec.mode_label and spec.mode_choices and (supports_auto or supports_manual):
                    choices = dict(spec.mode_choices)
                    mode_cur = _dshow_flag_to_mode(spec.mode_key, flags)
                    mode_def = _dshow_flag_to_mode(spec.mode_key, DSHOW_FLAG_AUTO if supports_auto else DSHOW_FLAG_MANUAL)
                    result.append(
                        HardwareControl(
                            key=spec.mode_key,
                            label=spec.mode_label,
                            interface=spec.interface,
                            prop_id=spec.prop_id,
                            is_mode=True,
                            current=mode_cur,
                            minimum=min(choices),
                            maximum=max(choices),
                            step=1,
                            default=mode_def,
                            writable=(supports_auto and supports_manual),
                            choices=choices,
                        )
                    )

                if hi >= lo:
                    result.append(
                        HardwareControl(
                            key=spec.key,
                            label=spec.label,
                            interface=spec.interface,
                            prop_id=spec.prop_id,
                            is_mode=False,
                            current=val,
                            minimum=lo,
                            maximum=hi,
                            step=step,
                            default=default,
                            writable=(supports_manual and not is_auto),
                            choices=None,
                        )
                    )
            return result

        return _with_com(camera_name, camera_identifier, _op) or []

    def write_control(
        camera_name: str, camera_identifier: str, control: HardwareControl, value: int
    ) -> str | None:
        def _op(vp: int | None, cc: int | None) -> str | None:
            iface = vp if control.interface == "vp" else cc
            if not iface:
                return "无法访问摄像头硬件控制接口。"
            cur = _get_value(iface, control.prop_id)
            if not cur:
                return "无法读取当前参数状态。"
            cur_val, _cur_flags = cur
            if control.is_mode:
                flag = _mode_to_dshow_flag(control.key, value)
                if not _set_value(iface, control.prop_id, cur_val, flag):
                    return "摄像头拒绝了模式切换。"
                return None
            snapped = snap_to_step(control, value)
            if not _set_value(iface, control.prop_id, snapped, DSHOW_FLAG_MANUAL):
                return "摄像头拒绝了数值设置（请先切换对应模式为手动）。"
            return None

        res = _with_com(camera_name, camera_identifier, _op)
        return res

    def apply_control_map(
        camera_name: str, camera_identifier: str, values: dict[str, int]
    ) -> None:
        controls = read_controls(camera_name, camera_identifier)
        if not controls:
            return

        def _op(vp: int | None, cc: int | None) -> None:
            # Pass 1: mode switches first, Pass 2: numeric values
            for pass_mode in (True, False):
                for ctrl in controls:
                    if ctrl.is_mode != pass_mode or ctrl.key not in values:
                        continue
                    iface = vp if ctrl.interface == "vp" else cc
                    if not iface:
                        continue
                    cur = _get_value(iface, ctrl.prop_id)
                    if not cur:
                        continue
                    cur_val, _ = cur
                    raw = int(values[ctrl.key])
                    if ctrl.is_mode:
                        _set_value(iface, ctrl.prop_id, cur_val, _mode_to_dshow_flag(ctrl.key, raw))
                    else:
                        _set_value(iface, ctrl.prop_id, snap_to_step(ctrl, raw), DSHOW_FLAG_MANUAL)

        _with_com(camera_name, camera_identifier, _op)

    def reset_controls_to_default(camera_name: str, camera_identifier: str) -> None:
        controls = read_controls(camera_name, camera_identifier)
        if not controls:
            return

        def _op(vp: int | None, cc: int | None) -> None:
            for pass_mode in (False, True):
                for ctrl in controls:
                    if ctrl.is_mode != pass_mode:
                        continue
                    iface = vp if ctrl.interface == "vp" else cc
                    if not iface:
                        continue
                    if ctrl.is_mode:
                        cur = _get_value(iface, ctrl.prop_id)
                        cur_val = cur[0] if cur else ctrl.default
                        _set_value(
                            iface,
                            ctrl.prop_id,
                            cur_val,
                            _mode_to_dshow_flag(ctrl.key, ctrl.default),
                        )
                    else:
                        _set_value(iface, ctrl.prop_id, ctrl.default, DSHOW_FLAG_MANUAL)

        _with_com(camera_name, camera_identifier, _op)

else:

    def read_controls(camera_name: str, camera_identifier: str) -> list[HardwareControl]:
        return []

    def write_control(
        camera_name: str, camera_identifier: str, control: HardwareControl, value: int
    ) -> str | None:
        return "仅支持 Windows DirectShow。"

    def apply_control_map(
        camera_name: str, camera_identifier: str, values: dict[str, int]
    ) -> None:
        return None

    def reset_controls_to_default(camera_name: str, camera_identifier: str) -> None:
        return None
