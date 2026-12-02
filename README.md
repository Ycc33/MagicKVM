<p align="center">
  <img src="assets/icon.png" width="128" height="128" alt="MagicKVM Icon" />
</p>

<h1 align="center">MagicKVM</h1>

<p align="center">
  <strong>macOS &amp; Windows 多设备局域网键鼠共享 · 边缘拖拽文件直传 · 跨系统剪贴板 · 1:1 高清截图标注与共享</strong>
</p>

---

一套原生轻量级跨平台协同软件，支持 **2 台及多台** **Mac ↔ Mac**、**Mac ↔ Windows**、**Windows ↔ Windows** 在局域网内同时互联互通：

1. **Deskflow 风格 5×3 多设备拓扑与无缝跨屏控制（v1.2.0 新增）**：
   - 采用 5 列 × 3 行直观显示器网格，支持自由拖拽排列设备上下左右拓扑关系、隔格对齐跨屏以及拖入左上角废纸篓移除设备。
   - 内置 **计算机 | 热键 | 高级** 子标签页：可自定义本机屏幕名、边缘容差、跨屏快捷撤回热键与智能修饰键映射（Mac ↔ Windows 自动互映 `⌘ Command` 与 `Ctrl`）。
   - 多设备并发加密连接，光标可按网格拓扑在多台 Mac / Windows 间连续跨屏接力控制，采用高刷鼠标移动合并与 Windows 亚像素绝对定位保证零卡顿流畅响应。
2. **屏幕边缘拖拽文件直传与可选保存路径（v1.2.0 升级）**：
   - 抓起文件或文件夹靠近任意相邻设备的跨屏边缘，松手即通过 `64 KB` 分块高速流式直传对应机器并逐文件 SHA-256 校验落盘，同时自动写入对端剪贴板（切过去直接 `⌘V` / `Ctrl+V` 粘贴）。
   - 支持在 **文件传输与存储** 标签页中自由指定文件接收目录、截图默认保存目录，以及是否按发送方设备名自动分目录归档。
3. **1:1 无唤醒原生高清截图、标注、桌面贴图与局域网共享（v1.2.2 零抖动升级）**：
   - **零抖动无唤醒**：采用 GPU 静态底图图层、禁止系统弹出动画及非激活面板与前景恢复机制，触发截图不抖动不黑闪，完成或取消时绝不会把后台 MagicKVM 主窗口唤起到前台。
   - **1:1 像素级高清画质**：macOS 使用 `32BGRA` 无色度抽样原生最佳分辨率抓屏、`sourceCGImage.colorSpace` 色彩空间继承与像素网格对齐渲染，同时向剪贴板写入高精度 `.png` + Retina DPI `.tiff`；Windows 采用 `1:1` DIB 原像素裁剪。
   - **紧凑双栏交互与工具条**：蓝色 `#2080F7` 选区框与蓝底白边八向控点、左上角 `W × H pt` 尺寸胶囊、暗色紧凑主工具条 + 二级样式条。内置 **图形（矩形/椭圆/实心矩形/实心椭圆）、箭头、画笔、荧光笔、马赛克、文字、橡皮擦** 7 类标注与编辑工具，支持 8 色板、3 档线宽、撤销/重做（`⌘Z / ⌘⇧Z` 或 `Ctrl+Z / Ctrl+Y`）、方向键 `1px` 微调及右键逐级退回或取消。
   - 支持一键复制（`Enter` / 双击选区）、保存/自动保存 PNG（`⌘S` / `Ctrl+S`）、**桌面置顶贴图**（`T`，滚轮缩放 `25%–300%`、透明度切换）及 **局域网直享对端**（`⌘Enter` / `Ctrl+Enter`）。
4. **跨系统 `⌘C / ⌘V` ↔ `Ctrl+C / Ctrl+V` 剪贴板互通与端到端加密**：
   - 剪贴板同步支持纯文本、无损截图与复制的文件/文件夹。
   - 全链路 `Curve25519 + HKDF-SHA256 + AES-256-GCM` 端到端加密，首次连接核对 6 位安全配对码，信任设备后自动免确认重连；所有功能按 **屏幕布局与设备 / 截图标注 / 文件传输与存储 / 安全与信任设备** 四大标签页清晰呈现。

---

## 快速安装与使用

### 直接下载安装包
前往本仓库的 [Releases 页面](https://github.com/kltro/MagicKVM/releases) 下载对应平台压缩包：
- **macOS (`MagicKVM-v1.2.2-macOS-universal.zip`)**：使用官方无资源派生格式打包（不含 `._*` AppleDouble 隐藏文件）与固定 Apple 开发者证书签名，解压后将 `MagicKVM.app` 拖入「应用程序」目录即可使用（支持 Apple Silicon 与 Intel）。
- **Windows (`MagicKVM-v1.2.2-Windows-x64.zip`)**：解压后直接双击 `MagicKVM-Windows-x64.exe` 运行，免安装、零外部依赖。

### 升级与权限保留说明（v1.2.1 起）
- **保留已有授权、避免反复重新勾选**：从 `v1.2.1` 起，macOS 安装包使用固定 Apple 开发者证书签名，系统 TCC 权限绑定 `Bundle ID + 证书身份`，**不再受二进制哈希变动影响**。
- 在本机或另一台 Mac 升级新版时，直接用新版 `MagicKVM.app` 覆盖 `/Applications/MagicKVM.app` 即可保留已授权限；若从浏览器下载后触发系统安全拦截，只需右键 App → 打开，或仅清除下载隔离属性：
  ```bash
  xattr -dr com.apple.quarantine /Applications/MagicKVM.app
  ```
- **切勿再执行 `codesign --force --deep --sign -` 覆盖签名**，否则会破坏固定开发者证书签名并重新退回为按 `cdhash` 校验权限。

### 首次运行权限说明
- **macOS**：
  1. 若系统提示未公证开发者，请在 **系统设置 → 隐私与安全性** 允许打开（或右键 App → 打开）。
  2. 点击界面 **「前往授权」**，在 **系统设置 → 隐私与安全性 → 辅助功能** 中勾选 `MagicKVM`，并允许本地网络访问。
  3. 使用截图标注功能时，请在 **系统设置 → 隐私与安全性 → 屏幕录制与系统录音** 中勾选 `MagicKVM`（界面内提供一键检测与系统设置跳转按钮）。
- **Windows**：
  1. 首次启动若弹出 **Windows Defender 防火墙** 安全警报，请勾选 **专用网络** 并点击 **允许访问**，以确保局域网设备能发现并连接这台 Windows 设备。
  2. 关闭主窗口会最小化到右下角系统托盘，双击托盘图标可重新打开，右键可快捷截图或退出。

### 操作快捷键
- **触发截图标注**：
  - macOS：`⌃ Control + ⌥ Option + A`（可在 **截图标注** 标签页开启 `⌘ + Shift + A` 与 `F1` 快捷截图）
  - Windows：`Ctrl + Alt + A`（可在 **截图标注与保存** 标签页开启 `F1` 快捷截图）
- **截图标注内快捷键**：
  - `C`：复制当前像素 `#RRGGBB` 色值并退出
  - 方向键 `↑ ↓ ← →`：按 `1px` 微调选区位置
  - `Enter` / 双击选区：复制 1:1 高清标注结果到剪贴板
  - `T`：将截图钉在桌面置顶贴图（贴图上可滚轮缩放、右键切换透明度/复制/保存、`Esc` 或双击关闭）
  - `⌘ + Enter`（Mac）/ `Ctrl + Enter`（Windows）：直接发送截图给当前已连接的局域网对端电脑
  - `⌘ + S` / `Ctrl + S`：按自定义默认截图目录另存为 PNG 文件
  - `⌘ + Z` / `Ctrl + Z` 撤销，`⌘ + ⇧ + Z` / `Ctrl + Y` 重做；右键先取消当前工具或退回自由选区，再次右键退出截图；`Esc` 直接退出。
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
