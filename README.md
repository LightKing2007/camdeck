# CamDeck

轻量级跨平台摄像头控制台，支持 **macOS（原生 AppKit / CoreMediaIO / IOKit UVC）** 与 **Windows（DirectShow / FFmpeg / Tkinter）**。

提供实时低延迟取景预览、精确分辨率与帧率切换、UVC 硬件参数调节、单张拍照与定时批量连拍功能。

## 主要特性

- **原生高性能预览**
  - **macOS**：纯 Objective-C 原生应用，基于 `AVFoundation` + `CoreMediaIO` + `AVSampleBufferDisplayLayer`，事件驱动零轮询取帧，支持 Apple Silicon 与 Intel（Universal Binary）。
  - **Windows**：基于 DirectShow + FFmpeg 管道采集，自动识别外接摄像头与可用档位，支持打开原生驱动属性窗口。
- **UVC 硬件参数控制（macOS）**
  - 直接通过 `IOKit` 读写 USB UVC 1.x 参数：曝光模式、曝光时间、增益、亮度、对比度、饱和度、锐度、伽马、白平衡模式、色温、对焦模式、焦点位置，写入后自动读回校验。
- **高画质拍照与批量连拍**
  - 按实际采集分辨率无缩放编码为 sRGB JPEG（质量 93）并原子落盘，支持单张快速拍摄与自定义张数/间隔的定时批量拍摄。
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
