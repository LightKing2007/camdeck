<p align="center">
  <img src="assets/icon.png" width="128" height="128" alt="CamDeck Icon">
</p>

<h1 align="center">CamDeck</h1>

<p align="center">
  轻量级跨平台摄像头控制台，支持 <strong>macOS（原生 AppKit / CoreMediaIO / IOKit UVC）</strong> 与 <strong>Windows（DirectShow / FFmpeg / Tkinter）</strong>。
</p>

<p align="center">
  <a href="https://github.com/LightKing2007/camdeck/releases/latest">
    <img src="https://img.shields.io/github/v/release/LightKing2007/camdeck?style=flat-square&color=00b86b&label=Release" alt="Latest Release">
  </a>
  <a href="https://github.com/LightKing2007/camdeck/actions/workflows/ci.yml">
    <img src="https://img.shields.io/github/actions/workflow/status/LightKing2007/camdeck/ci.yml?style=flat-square&label=CI" alt="CI Status">
  </a>
  <a href="https://github.com/LightKing2007/camdeck/releases">
    <img src="https://img.shields.io/github/downloads/LightKing2007/camdeck/total?style=flat-square&color=2b7fff&label=Downloads" alt="Downloads">
  </a>
  <img src="https://img.shields.io/badge/macOS-Universal-1d1d1f?style=flat-square&logo=apple&logoColor=white" alt="macOS Universal">
  <img src="https://img.shields.io/badge/Windows-x64-0078d6?style=flat-square&logo=windows&logoColor=white" alt="Windows x64">
  <a href="LICENSE">
    <img src="https://img.shields.io/github/license/LightKing2007/camdeck?style=flat-square&color=6e7781&label=License" alt="MIT License">
  </a>
</p>

提供实时低延迟取景预览、精确分辨率与帧率切换、中心局部放大对焦、UVC 硬件参数调节、软件防抖优选与单张/批量连拍功能。

## 主要特性

- **原生高性能预览与对焦辅助**
  - **macOS**：纯 Objective-C 原生应用，基于 `AVFoundation` + `CoreMediaIO` + `AVSampleBufferDisplayLayer`，事件驱动零轮询取帧，支持 Apple Silicon 与 Intel（Universal Binary）。
  - **Windows**：基于 DirectShow + FFmpeg 管道采集，自动识别外接摄像头与可用档位，支持打开原生驱动属性窗口。
  - **实时锐度、中心放大对焦与防抖优选**：实时计算画面中心 ROI 拉普拉斯清晰度与历史峰值，并支持 **`1×` / `2×` / `4×` / `8×` 中心局部放大（快捷键 `Z`）**辅助手动镜头精准对焦（仅影响预览，不影响完整分辨率保存）；拍照时自动从短连拍窗口中挑选**最清晰、最静止**的一帧保存，解决工业摄像头无防抖问题。
- **硬件参数全展开侧边栏与预设（macOS & Windows 双端一致）**
  - macOS 通过 `IOKit` USB UVC、Windows 通过原生 DirectShow COM（`IAMVideoProcAmp` / `IAMCameraControl`）在右侧展开全部硬件参数（曝光模式/曝光值、增益、亮度、对比度、饱和度、锐度、伽马、白平衡模式/色温、对焦模式/焦点位置），拖动滑块实时防抖生效；双端均支持**一键锁定手动模式**、**恢复出厂默认**及**多套预设保存、加载与跨平台 JSON 导出/导入**。
- **高效图像采集与归档工作流（双端同步）**
  - **分类标签与自动计数**：填写分类标签（如 `样本A`）后自动归档至 `<根目录>/<标签>/` 并实时统计已拍张数。
  - **双手解放采集**：支持**静止自动拍**（目标放置稳定后自动触发）、**延迟快门（0~3 秒）**、**空格键拍照**与 **`⌘Z` / `Ctrl+Z` 撤销上一张**。
  - **构图辅助、旋转翻转与质量追溯**：支持 `0°`/`90°`/`180°`/`270°` 手动旋转（快捷键 `R`）与水平/垂直镜像翻转（预览与保存所见即所得）；支持中心十字 / 九宫格 / 1:1 框辅助线、JPEG (95/98) 与 **PNG 无损**格式，自动写入 UTF-8 BOM `metadata.csv`（含分类标签、分辨率、清晰度评分、抖动值及硬件参数）。
- **内置自动更新（双端同步）**
  - 启动自动后台检查 GitHub Releases 最新版本（也可点击「检查更新」手动触发），下载后自动比对 `SHA256SUMS.txt` 校验完整性，一键原地升级并重启。
- **命令行设备探测与校验**
  - 支持 `camdeck --list` 查看设备能力、`camdeck --check` 实测采集尺寸与真实帧率。

## 安装包下载

前往 [Releases](../../releases) 页面下载对应平台的预编译安装包：

| 平台 | 产物 | 说明 |
| --- | --- | --- |
| **macOS** (Apple Silicon & Intel) | `CamDeck-<ver>-macos-universal.dmg` | 拖拽 `CamDeck.app` 到 `Applications` 即可使用 |
| **macOS** (便携版) | `CamDeck-<ver>-macos-universal.zip` | 解压即用 |
| **Windows** (64 位安装版) | `CamDeck-Setup-<ver>-win64.exe` | 图形化安装向导（内置运行环境与 FFmpeg） |
| **Windows** (64 位便携版) | `CamDeck-<ver>-windows-x64-portable.zip` | 解压运行 `CamDeck.exe` |

> **macOS 提示**：由于开源版本默认使用 ad-hoc 签名，首次打开若系统提示无法验证开发者，可在 `系统设置 → 隐私与安全性` 中点击「仍要打开」，或执行 `xattr -dr com.apple.quarantine /Applications/CamDeck.app`。

## 从源码运行与开发

### 目录结构

```text
camdeck/
├── macos/                  # macOS 原生 Objective-C 源码、Info.plist 模板与构建脚本
├── src/camdeck/            # Python CLI、macOS 启动器与 Windows 核心实现
├── packaging/windows/      # Windows PyInstaller 与 Inno Setup 打包配置
├── tests/                  # 跨平台单元测试
└── .github/workflows/      # GitHub Actions CI 与多平台自动发版
```

### 快速开始

```bash
# 安装开发依赖（Python >= 3.10）
python3 -m pip install -e ".[dev]"

# 启动图形界面
camdeck

# 列出可用摄像头及分辨率/帧率/硬件参数
camdeck --list

# 实测指定分辨率与帧率
camdeck --check --mode 1920x1080@30
```

Windows 从源码运行前请先安装运行依赖：

```powershell
py -m pip install -r requirements-windows.txt
py -m pip install -e .
camdeck
```

### 本地构建与测试

```bash
# 运行单元测试与代码检查
make test
make lint

# 本地构建 macOS 应用（当前架构）
make build-macos

# 构建 macOS Universal Binary 并生成 .dmg 与 .zip
make build-macos-universal
```

## 自动发版（GitHub Actions）

推送语义化版本标签（例如 `v1.1.0`）或手动触发 `Release` Workflow，GitHub Actions 将自动：

1. 在 `macos-latest` 编译 Universal Binary（`arm64` + `x86_64`）并打包 `.dmg` 与 `.zip`；
2. 在 `windows-latest` 使用 PyInstaller + Inno Setup 打包安装版 `.exe` 与便携版 `.zip`；
3. 生成 `SHA256SUMS.txt` 并自动创建 GitHub Release 上传全部产物。

## 开源协议

基于 [MIT License](LICENSE) 开源。
