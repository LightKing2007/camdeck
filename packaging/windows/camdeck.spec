# -*- mode: python ; coding: utf-8 -*-
"""PyInstaller spec for CamDeck Windows standalone distribution."""

from pathlib import Path
from PyInstaller.utils.hooks import collect_all

ROOT = Path(SPECPATH).resolve().parents[1]
ENTRYPOINT = ROOT / "src" / "camdeck" / "__main__.py"
ICON_PATH = ROOT / "packaging" / "windows" / "AppIcon.ico"

datas, binaries, hiddenimports = collect_all("imageio_ffmpeg")
if ICON_PATH.is_file():
    datas.append((str(ICON_PATH), "."))
hiddenimports += ["PIL._tkinter_finder"]

a = Analysis(
    [str(ENTRYPOINT)],
    pathex=[str(ROOT / "src")],
    binaries=binaries,
    datas=datas,
    hiddenimports=hiddenimports,
    hookspath=[],
    hooksconfig={},
    runtime_hooks=[],
    excludes=["pytest", "ruff"],
    noarchive=False,
)

pyz = PYZ(a.pure)

exe = EXE(
    pyz,
    a.scripts,
    [],
    exclude_binaries=True,
    name="CamDeck",
    debug=False,
    bootloader_ignore_signals=False,
    strip=False,
    upx=False,
    console=False,
    icon=str(ICON_PATH) if ICON_PATH.is_file() else None,
    disable_windowed_traceback=False,
)

coll = COLLECT(
    exe,
    a.binaries,
    a.datas,
    strip=False,
    upx=False,
    name="CamDeck",
)
