<p align="center">
  <img src="assets/icon.png" width="128" height="128" alt="MagicKVM Icon" />
</p>

<h1 align="center">MagicKVM</h1>

<p align="center">
  <strong>macOS &amp; Windows 局域网键鼠共享 · 边缘拖拽文件直传 · 跨系统剪贴板 · 局域网截图标注共享</strong>
</p>

---

一套原生轻量级跨平台协同软件，装在两台电脑上即可在 **Mac ↔ Mac**、**Mac ↔ Windows** 或 **Windows ↔ Windows** 之间同时实现：

1. **一套键鼠无缝跨屏控制**：支持高刷鼠标移动合并、批量加密发送、Windows 亚像素绝对定位与精密触控板平滑滚轮。
2. **屏幕边缘拖拽文件直传**：抓起文件或文件夹靠近跨屏边缘即弹出半透明投送条，松手走局域网 `64 KB` 分块高速流式传输，逐文件 SHA-256 校验落盘并自动写入对端剪贴板（切过去直接 `⌘V` / `Ctrl+V` 粘贴）。
3. **Snipaste 风格截图、标注、桌面贴图与局域网直享（v1.1.0 新增）**：
   - 全屏冻结选区 + 实时像素放大镜与取色器（按 `C` 复制 `#RRGGBB` 色值），支持选区拖拽与八向调尺寸。
   - 内置 6 种标注工具（矩形、椭圆、箭头、画笔、像素马赛克、文字）、6 预设色、3 档线宽与撤销（`⌘Z` / `Ctrl+Z`）。
   - 支持一键复制（`Enter` / 双击选区）、保存 PNG（`⌘S` / `Ctrl+S`）、**桌面贴图**（`T`，支持滚轮缩放 `25%–300%`、透明度切换与多窗口置顶），以及 **局域网直享对端**（`⌘Enter` / `Ctrl+Enter`，接收端自动归档至接收目录 `Screenshots/`、写入系统剪贴板并可自动弹出桌面贴图）。
4. **跨系统 `⌘C / ⌘V` ↔ `Ctrl+C / Ctrl+V` 剪贴板互通**：支持纯文本、截图图片以及复制的文件/文件夹。
5. **跨系统智能快捷键**：默认在 Mac 与 Windows 跨屏控制时自动互映 `⌘ Command` 与 `Ctrl`（同系统保持原生键位，可在界面随时开关）。
6. **端到端加密配对**：`Curve25519 + HKDF-SHA256 + AES-256-GCM`，首次连接核对 6 位安全配对码，记住设备后自动免确认重连。

---

## 快速安装与使用

### 直接下载安装包
前往本仓库的 [Releases 页面](https://github.com/Ycc33/MagicKVM/releases) 下载对应平台压缩包：
- **macOS (`MagicKVM-v1.1.0-macOS-universal.zip`)**：解压后将 `MagicKVM.app` 拖入「应用程序」目录（支持 Apple Silicon 与 Intel）。
- **Windows (`MagicKVM-v1.1.0-Windows-x64.zip`)**：解压后直接双击 `MagicKVM-Windows-x64.exe` 运行，免安装、零外部依赖。

### 首次运行权限说明
- **macOS**：
  1. 若系统提示未公证开发者，请在 **系统设置 → 隐私与安全性** 允许打开（或右键 App → 打开）。
  2. 点击界面 **「前往授权」**，在 **系统设置 → 隐私与安全性 → 辅助功能** 中勾选 `MagicKVM`，并允许本地网络访问。
  3. 使用截图标注功能时，请在 **系统设置 → 隐私与安全性 → 屏幕录制与系统录音** 中勾选 `MagicKVM`（界面顶部提供一键检查与跳转入口）。
- **Windows**：
  1. 首次启动若弹出 **Windows Defender 防火墙** 安全警报，请勾选 **专用网络** 并点击 **允许访问**，以确保 Mac 能发现并连接这台 Windows 设备。
  2. 关闭主窗口会最小化到右下角系统托盘，双击托盘图标可重新打开，右键可快捷截图或退出。

### 操作快捷键
- **触发截图标注**：
  - macOS：`⌃ Control + ⌥ Option + A`（可在界面勾选开启 `F1` 快捷截图）
  - Windows：`Ctrl + Alt + A`（可在界面勾选开启 `F1` 快捷截图）
- **截图标注内快捷键**：
  - `C`：复制当前像素 `#RRGGBB` 色值并退出
  - `Enter` / 双击选区：复制标注结果到剪贴板
  - `T`：将截图钉在桌面置顶贴图（贴图上可滚轮缩放、右键切换透明度/复制/保存、`Esc` 或双击关闭）
  - `⌘ + Enter`（Mac）/ `Ctrl + Enter`（Windows）：直接发送截图给当前已连接的局域网对端电脑
  - `⌘ + S` / `Ctrl + S`：另存为 PNG 文件
  - `⌘ + Z` / `Ctrl + Z`：撤销上一步标注；`Esc` / 右键取消截图
- **紧急切回本机控制**：
  - Mac 控制对端时按下 `⌃ Control + ⌥ Option + Esc`
  - Windows 控制对端时按下 `Ctrl + Alt + Esc`

---

## 从源码编译与测试

```bash
# 运行 macOS 核心单元测试与回环集成测试
swift test

# 运行 Rust 核心单元测试及 Swift <-> Rust 真实 TCP 跨进程联调测试
cargo test --manifest-path windows/Cargo.toml

# 重新打包 macOS Universal Binary (.app)
bash Scripts/build_app.sh

# 交叉编译 Windows 免安装单文件 (.exe)
bash Scripts/build_windows.sh
```
