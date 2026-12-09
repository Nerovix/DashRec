# DashRec

面向 Apple Silicon macOS (15+) 的超轻量、零拷贝硬件游戏录屏工具，专为《几何冲刺》（Geometry Dash）及高帧率全屏游戏打造。

## 核心特性

- **原生零拷贝硬件直出**：基于 macOS 15+ `ScreenCaptureKit` + `SCRecordingOutput` + 硬件原生 NV12 (`420v`)，直接调用 Apple Silicon 独立 Media Engine 进行 HEVC / H.264 硬件编码，几乎零 CPU 占用、不抢占游戏 GPU 核心，彻底避免音画漂移。
- **自动去除 MacBook 刘海黑边**：
  - **《几何冲刺》窗口模式**（默认）：精准锁定 `Geometry Dash` 窗口并自动裁去顶部刘海黑边，同时仅内录游戏自身音频（不录系统通知等无关声音）。
  - **无刘海全屏模式**：自动根据 `NSScreen.safeAreaInsets.top` 切除刘海区域，输出纯净 16:10 画面（如 14 寸 MacBook Pro 原生 `3024×1890`）。
- **内置音频 + 可选麦克风**：原生系统内录（无需 BlackHole 等虚拟声卡），菜单栏一键勾选是否同时录制麦克风。
- **灵活画质档位**：支持 **原生 3K** / **2K (1440p)** / **1080p** 与 **30 / 60 / 120 FPS**，支持 HEVC (H.265) / H.264。
- **独立窗口 + Dock 图标**：不占顶部状态栏空间，像常规 macOS 应用一样在 Dock 中显示，录制时 Dock 图标实时显示计时角标；支持 **`⌘⇧R`** 全局快捷键一键开始/停止录制（基于 Carbon HotKey，无需辅助功能权限，全屏游戏中同样生效）。

## 环境要求

- macOS 15.0+（Apple Silicon 推荐）
- Xcode 16+ / Swift 6（如需自行编译）

## 编译与打包

```bash
./scripts/build_app.sh
```

打包完成后会自动生成 `build/DashRec.app` 并安装到 `/Applications/DashRec.app`。
首次录制时请在「系统设置 → 隐私与安全性 → 录屏与系统录音」中勾选允许 **DashRec**。
