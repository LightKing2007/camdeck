# Changelog

All notable changes to **CamDeck** will be documented in this file.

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
