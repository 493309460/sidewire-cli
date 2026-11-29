# sidewire-cli — Headless Mac Wired iPad Sidecar Auto-Connect

[English](#why-headless-sidecar-fails-on-macos) | [中文说明](#中文说明无头-mac-插线自动连-ipad-随航)

Use an iPad over USB-C as the **sole primary Retina display** for a headless Mac mini / Mac Studio — **no physical monitor and no HDMI dummy plug required**.

> **Want a zero-Terminal Menu Bar app instead?**
> Check out **[SideWire Pro](https://sidewire.0701.skin)** — a native macOS Menu Bar app built on this engine with **1-click Edge-to-Edge Full Screen** (hides Sidecar sidebar & Touch Bar), live connection controls, Launch at Login, and a step-by-step **Headless Cold-Boot Guide**. Free 7-day full trial.

---

## Why Headless Sidecar Fails on macOS

If you boot a Mac mini with no monitor plugged in and try to connect an iPad via Sidecar, macOS aborts the session within milliseconds (`NSCocoaErrorDomain Code=3072`).

Disassembling `/usr/libexec/SidecarDisplayAgent` reveals a hardcoded display check ~54 ms after the Sidecar display comes online:

- `SidecarDisplayAgent` queries `_CGSDisplayStatusQuery(displayID, 0x1d)` across `CGGetOnlineDisplayList`.
- If no *other* awake online display exists, it logs `"The Sidecar virtual display is the last online display"` and immediately tears down the Sidecar session.

### How `sidewire-cli` Solves It

1. **In-Memory Virtual Display Anchor (`CGVirtualDisplay`)**: When no physical monitor is awake, the daemon mounts a lightweight native HiDPI virtual display anchor in memory and declares user activity (`IOPMAssertionDeclareUserActivity`) so the WindowServer stays awake.
2. **Reverse Mirroring (`Optimize for iPad`)**: Once Sidecar attaches, the virtual anchor is mirrored **onto** the iPad (`CGConfigureDisplayMirrorOfDisplay(cfg, anchorID, sidecarID)`). The iPad becomes `CGMainDisplayID()` at full native Retina resolution — **no phantom second desktop, no lost windows, and no cursor wandering off-screen**.
3. **Zero-Polling Event Loop (`0%` Idle CPU)**: Driven purely by `IOKit` USB match/terminate notifications, `CoreGraphics` display reconfiguration callbacks, and `NSWorkspace` wake notifications.
4. **Seamless Monitor Handoff**: Plug in a desktop monitor and the virtual anchor automatically steps aside; turn off or unplug the monitor and headless iPad mode resumes automatically.

---

## CLI vs. SideWire Pro (Menu Bar App)

| Feature | `sidewire-cli` (Open Source) | [SideWire Pro](https://sidewire.0701.skin) (Menu Bar App) |
| :--- | :---: | :---: |
| Headless `CGVirtualDisplay` anchor + reverse mirror | Yes | Yes |
| Event-driven `IOKit` USB auto-connect (`0%` idle CPU) | Yes | Yes |
| Dual-display auto handoff when desktop monitor wakes | Yes | Yes |
| Installation | Xcode Command Line Tools + Terminal | Drag & drop `.dmg` / `.app` |
| **1-Click Edge-to-Edge Full Screen** (hide Sidecar sidebar & Touch Bar) | — | **Yes** |
| **Menu Bar status icon + 1-click Connect / Disconnect** | — | **Yes** |
| **Headless Cold-Boot Setup Guide** (FileVault & auto-login checklist) | — | **Yes** |
| Universal binary (`arm64` Apple Silicon + `x86_64` Intel) | Compiled locally | **Prebuilt Universal `.app`** |

Download **SideWire Pro**: **[https://sidewire.0701.skin](https://sidewire.0701.skin)**

---

## Quick Start (CLI)

### Requirements
- macOS 13 Ventura or later (Apple Silicon M1–M4 or Intel)
- Xcode Command Line Tools (`xcode-select --install`)
- Mac and iPad signed into the same Apple ID (2FA enabled), trusted once over USB

### Install & Start LaunchAgent

```zsh
git clone https://github.com/493309460/sidewire-cli.git
cd sidewire-cli

# Install & start background LaunchAgent
# (Headless: iPad becomes sole primary display; With monitor: mirrors by default)
./install.sh

# Optional: use extended desktop when a physical monitor is attached
./install.sh --extend
```

### Check Status / Logs / Uninstall

```zsh
# Inspect USB state, online displays, and Sidecar connection status
"$HOME/Library/Application Support/SidecarAutoConnect/sidecar-autoconnect" --status

# Tail daemon logs
tail -f "$HOME/Library/Logs/sidecar-autoconnect.log"

# Uninstall LaunchAgent
./uninstall.sh
```

> **Note on Cold Boot (Power-On with Zero Monitor):** macOS only starts user `LaunchAgents` (and `SidecarRelay`) after a user session logs into Aqua. For true power-button-only headless boot, enable **System Settings -> Users & Groups -> Automatically log in as [your account]** (requires FileVault off).

---

## 中文说明（无头 Mac 插线自动连 iPad 随航）

让 **Mac mini / Mac Studio** 在完全不接显示器、**不插 HDMI 显卡欺骗器（假负载）**的情况下，仅凭一根 USB-C 数据线把 iPad 作为**唯一原生视网膜主显示器**使用。

> **不想敲终端编译？想要菜单栏图形版 + 一键去黑边真全屏？**
> 直接下载 **[SideWire Pro 菜单栏正式版](https://sidewire.0701.skin)**：开箱即用，支持**菜单栏一键隐藏随航侧边栏与底部触控栏（铺满整块 iPad 屏幕）**、状态栏实时开关、开机自启与内置「无头盲开机向导」（提供 7 天全功能免费试用）。

### 为什么原生 macOS 无显示器连不上随航？

逆向分析 `/usr/libexec/SidecarDisplayAgent` 可见：macOS 在随航虚拟屏上线约 **54 毫秒**后会调用 `_CGSDisplayStatusQuery(displayID, 0x1d)` 遍历在线屏幕。只要发现没有其他亮屏的物理显示器，就会打印 `"The Sidecar virtual display is the last online display"` 并抛出 `Code=3072` 强制掐断连接。

### 本项目如何解决

1. **内存级虚拟主屏锚点 (`CGVirtualDisplay`)**：检测到无物理显示器在线时，自动在内存挂载原生 HiDPI 虚拟锚点并唤醒显示服务，无需购买任何物理 HDMI 假负载。
2. **反向主屏镜像（无隐形副屏）**：随航建立瞬间将虚拟锚点**反向镜像到 iPad**（`Optimize for iPad`），让 iPad 成为系统唯一的 `MainDisplayID`——满屏原生 Retina 清晰度，鼠标不会滑出屏幕边界，窗口不会丢在看不见的副屏里。
3. **零轮询事件驱动（待机 0% CPU）**：基于 `IOKit` USB 插拔通知、`CoreGraphics` 显示拓扑回调与系统唤醒事件触发，后台不跑死循环轮询。
4. **桌面显示器无缝切换**：接上物理大屏时自动释放虚拟锚点恢复双屏；关掉或拔下大屏时自动切回 iPad 单主屏。

### 命令行快速安装

```zsh
git clone https://github.com/493309460/sidewire-cli.git
cd sidewire-cli

# 编译并注册后台 LaunchAgent（无外接屏时 iPad 独占主屏；有外接屏时默认镜像）
./install.sh

# 若希望外接物理大屏时使用「扩展桌面」模式（无外接屏时仍自动保持 iPad 单主屏）：
./install.sh --extend

# 查看实时状态
"$HOME/Library/Application Support/SidecarAutoConnect/sidecar-autoconnect" --status

# 卸载后台服务
./uninstall.sh
```

> **完全断电冷启动提示**：macOS 必须在进入用户桌面会话（Aqua）后才会加载随航服务。如果你希望断电重开 Mac mini 时不接显示器直接盲开进 iPad 桌面，请在首次配置时前往「系统设置 -> 用户与群组」开启**自动登录**（需先在隐私与安全性中关闭文件保险箱 FileVault）。

---

## License

MIT License — see [LICENSE](LICENSE).
