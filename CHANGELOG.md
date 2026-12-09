# Changelog

All notable changes to **CamDeck** will be documented in this file.

## [1.7.2] - 2026-12-09

### Fixed
- Automatically clean up leftover `camdeck-update-*` temporary download folders on app startup and on update error paths on both macOS and Windows.

## [1.7.1] - 2026-12-09

### Fixed
- Hardened auto-updater on both macOS and Windows: disabled local HTTP caching, checked HTTP status codes properly instead of treating GitHub API 403 rate-limit responses as "up to date", and added a rate-limit-free fallback via `github.com/.../releases/latest` redirect.

## [1.7.0] - 2026-12-09

### Added
- **Full macOS ↔ Windows Feature Parity (Native Windows DirectShow Hardware Controls)**: Added zero-dependency `ctypes` DirectShow COM hardware control (`IAMVideoProcAmp` & `IAMCameraControl`) in `src/camdeck/windows_uvc.py`. Windows now has the exact same scrollable hardware parameter sidebar, live 120ms debounced sliders, one-click Manual Mode Lock, hardware factory default reset, full `uvc` preset save/load/export/import, `metadata.csv` hardware parameter logging, and `camdeck --list` hardware control output as macOS.

## [1.6.0] - 2026-12-09

### Added
- **Cross-Platform Preset Export & Import (macOS & Windows)**: Added one-click JSON export (`camdeck-presets-v1`) and merge-import dialogs with automatic field normalization so presets transfer cleanly between macOS and Windows machines.

## [1.5.0] - 2026-12-09

### Added
- **Manual Rotation & Flip (macOS & Windows)**: Added `0°` / `90°` / `180°` / `270°` clockwise rotation (shortcut `R`), horizontal mirror flip, and vertical flip applied consistently to both live preview and saved photos (including rotated dimensions in `metadata.csv`, user preferences, and presets).

## [1.4.2] - 2026-12-09

### Fixed
- Automatically blur text inputs when clicking outside, pressing `Enter`/`Esc`, or launching the app on both macOS and Windows so keyboard shortcuts (`Space`, `Z`, `⌘Z`/`Ctrl+Z`) always remain responsive.

## [1.4.1] - 2026-12-09

### Added
- **Custom App Icon**: Added high-resolution CamDeck application icon (`assets/icon.png`, macOS multi-resolution `AppIcon.icns`, and Windows multi-resolution `AppIcon.ico`) integrated across macOS `.app`/`.dmg`, Windows `.exe`/window titlebar, and Inno Setup installer.

## [1.4.0] - 2026-12-09

### Added
- **Center Focus Loupe / Magnification (`1×` / `2×` / `4×` / `8×`, shortcut `Z`)**: Magnifies the exact center of the live preview (GPU-accelerated layer transform on macOS; true full-resolution center crop on Windows) to verify manual lens focus precision without affecting full-resolution photo captures.

### Changed
- Generalized UI copy and documentation to keep CamDeck clean and domain-agnostic for any industrial or desktop camera capture workflow.

## [1.3.0] - 2026-12-09

### Added
- **Built-In Auto-Updater (macOS & Windows)**: Automatically checks GitHub Releases on startup (and via the "检查更新" button/menu), verifies downloaded packages against `SHA256SUMS.txt`, and performs one-click in-place upgrades with automatic restart.

## [1.2.1] - 2026-12-09

### Fixed
- Eliminated UI layout jitter on both macOS and Windows by replacing intrinsic-size-coupled status rows with fixed-height, monospaced-digit status bars, pinning preview/sidebar constraints, throttling focus metric text refresh to 5 Hz, updating macOS UVC controls in place without scroll jumps, and avoiding redundant Windows overlay redraws.

## [1.2.0] - 2026-12-09

### Added
- **Software Stabilization (Best-Frame Capture)**: Samples a short burst of frames and automatically saves the sharpest, lowest-motion frame—ideal for unstabilized industrial USB cameras.
- **Real-Time Sharpness & Motion Focus Assist**: Live center-ROI Laplacian sharpness score, peak tracker with reset, and inter-frame motion indicator on both macOS and Windows.
- **Hands-Free Auto-Trigger Capture**: Automatically triggers a stabilized capture once placement motion settles, plus configurable 0–3s delayed shutter.
- **Dataset Collection Workflow**: Class/category label input with automatic subfolder archiving and live per-class counter, Spacebar shutter, `⌘Z`/`Ctrl+Z` undo last photo, capture flash + beep feedback, and automatic UTF-8 BOM `metadata.csv` logging.
- **Preview Overlays & Image Formats**: Non-destructive crosshair, rule-of-thirds grid, and 1:1 framing box overlays; selectable JPEG (95), JPEG (98), and lossless PNG output.
- **Full UVC Sidebar & Presets (macOS)** / **Capture Presets (Windows)**: Expanded scrollable UVC hardware parameter inspector with 120ms debounced live sliders, one-click Manual Mode Lock (exposure/WB/focus), UVC `GET_DEF` factory reset, and named JSON preset save/load/delete.

## [1.1.0] - 2026-12-09

### Added
- Rebranded and restructured the project as **CamDeck** (`camdeck`) with standard `src/` layout, `pyproject.toml`, `Makefile`, and `pytest` unit tests.
- Extracted macOS native Objective-C source into `macos/src/main.m` with `macos/Resources/Info.plist.in` and `macos/build.sh` supporting Universal Binaries (`arm64` + `x86_64`), `.dmg`, and `.zip` packaging.
- Added standard macOS menu bar (`CamDeck`, `编辑`, `窗口`) enabling `⌘Q`, `⌘W`, `⌘C`/`⌘V`/`⌘A` shortcuts, and Return-to-apply on parameter input fields.
- Added Windows standalone packaging via PyInstaller (`packaging/windows/camdeck.spec`) and Inno Setup (`packaging/windows/installer.iss`).
- Added GitHub Actions CI (`ci.yml`) and multi-platform Release (`release.yml`) workflows with automated SHA256 checksums.

### Changed & Fixed
- **macOS**: Replaced 5ms timer polling with event-driven CoreMediaIO buffer notifications (`DISPATCH_SOURCE_TYPE_DATA_OR`), eliminating idle polling overhead while preserving batch timeout watchdogs.
- **macOS**: Reused a single `CIContext` across photo captures and added macOS 12/13 compatibility fallback for external camera discovery.
- **Windows**: Hardened PPM pipe reads against partial/short reads (`_read_exact`), added process termination timeout + `kill()` fallback in `VideoStream.close()`, and guarded against empty/unsupported format selections.
