# CleanQuit

CleanQuit 是基于 SwiftUI 与 Darwin 内核接口构建的原生 macOS 菜单栏智能内存清理与超轻量面试录屏复盘工具。软件无需后台驻留重型守护进程，既支持「选保留 · 关其余」与「⚡ 一键加速」精准释放 16 GB 等中小内存 Mac 的物理内存与 Swap 压力，又内置基于 `ScreenCaptureKit` + 硬件 HEVC + 离线 `SenseVoiceSmall` 大模型的超低占用双声道面试录屏与分角色逐字稿归档工作台。

<p align="center">
  <img src="docs/screenshots/keep-mode-overview.png" width="32%" alt="保留模式与深度内存回收" />
  <img src="docs/screenshots/essential-protection.png" width="32%" alt="基础常驻应用保护面板" />
  <img src="docs/screenshots/settings-essentials.png" width="32%" alt="常驻保护名单管理与快捷键设置" />
</p>

## 核心能力（v2.3.0）

1. **双清理模式与立体「⚡ 一键加速」**。默认运行在「选保留 · 关其余」模式；内存卡片右上角的立体「⚡ 一键加速」通过 2 秒前后进程快照采样 CPU 与内核磁盘读写增量（`ri_diskio_bytesread/written`），严密保护前台应用、终端 AI 智能体（如 Claude CLI / Codex）、周期备份脚本与正在落盘的任务，仅勾选回收无主 MCP/Playwright 孤儿进程与常驻膨胀子进程。
2. **跨 UID 责任链整棵进程树内存核算**。底层直接调用 Darwin `proc_listallpids`、`proc_pid_rusage(RUSAGE_INFO_V4)` 与私有 `responsibility_get_pid_responsible_for_pid` 责任链解析，跨越 `login(uid=0)` 与 XPC 沙盒边界精准归属 Terminal / IDE 子树与 WebKit XPC 渲染进程，并展示「本用户可见应用 + 系统与其他服务 + 内核联动 Wired」全账本。
3. **常驻应用无感瘦身与 Spotlight 外置盘防爆**。在绝对不退出微信、钉钉、腾讯会议、Clash Verge、UU远程、Tailscale、微信输入法等常驻软件的前提下，支持一键无感回收闲置微信小程序容器（`WeChatAppEx`）与输入法设置页（`WeTypeSettings`）；检测到 Spotlight 对 exFAT/NTFS 外置硬盘建索引引发内存膨胀时，支持免管理员权限写入 `.metadata_never_index` 永久止血。
4. **超轻量防黑屏面试录屏（`ScreenCaptureKit` + 硬件 HEVC）**。专为钉钉、腾讯会议、飞书面试复盘打造：12 帧省流档 CPU 占用 `< 2%`、每小时仅约 350 MB；关闭 HEVC B 帧重排（`AVVideoAllowFrameReorderingKey: false`）并配合独立 `CVPixelBuffer` 缓冲池与 1 Hz 静态帧保活，彻底杜绝钉钉屏幕共享期间画面卡死或黑屏，且每 5 秒写入防崩分片（Fragmented MOV）。
5. **双声道物理分轨与离线大模型分角色逐字稿（`.md`）**。录制时将系统声音（**面试官**）与麦克风（**我**）同步保存为独立双声道 `.roles.m4a`，录制期语音识别占 **0% CPU / 0 MB 内存**；停录后自动调用本地 `sherpa-onnx` `SenseVoiceSmall` + `Silero VAD` 离线大模型（无本地模型时自动回退 Apple Silicon 神经网络引擎），在几十秒内输出带时间轴的 `面试官 / 我` Markdown 复盘逐字稿。
6. **两级面试大目录与自动「一面 / 二面 / 三面」归档**。支持自定义公司大目录（如 `蚂蚁面试`、`小米面试`），软件自动按目录内既有场次递增命名为 `蚂蚁一面_时间.mov/.md`、`蚂蚁二面_时间.mov/.md`（亦支持手动指定 `HR面`、`加面`）；5 秒权限试录文件自动隔离至独立的 `测试/` 子目录，互不干扰。
7. **预约定时防忘录与会议软件联动保护**。支持一键设定「今天/明天 14:58」定时自动开录与防休眠，在预约窗口期与录制期间自动保护钉钉、腾讯会议、飞书、Zoom 不被误清理。

## 代码结构

```text
CleanQuit/
├── Package.swift
├── Resources/
│   ├── AppIcon.icns                       # 原生 macOS 圆角图标
│   └── Info.plist
├── Sources/CleanQuit/
│   ├── CleanQuitApp.swift                 # 菜单栏入口与录制态/高压态图标切换
│   ├── Models/
│   │   ├── AppItem.swift                  # 应用实体与进程树统计指标
│   │   ├── CleanupPreset.swift            # 清理模式枚举与预设编解码模型
│   │   └── EssentialAppPolicy.swift       # 基础常驻与视频会议应用保护策略
│   ├── Services/
│   │   ├── AppCleanerService.swift        # 桌面及菜单栏应用扫描与退出收尾
│   │   ├── DiskImageCleanerService.swift  # 闲置 DMG 虚拟磁盘镜像检测与弹出
│   │   ├── FinderService.swift            # Apple Events 批量关闭访达窗口
│   │   ├── GlobalHotkeyService.swift      # Carbon 全局热键注册与回调分发
│   │   ├── InterviewRecorderService.swift # ScreenCaptureKit 双轨录屏与自动一面/二面归档
│   │   ├── InterviewTranscriptService.swift # SenseVoiceSmall / Apple 离线双角色逐字稿引擎
│   │   ├── ProcessAnalyzerService.swift   # libproc + responsibility 进程树聚合与残留识别
│   │   ├── SpeedUpService.swift           # 一键加速 CPU/磁盘 I/O 采样、常驻瘦身与安全回收
│   │   ├── SystemDiagnosticsService.swift # Spotlight 外置卷膨胀诊断与免提权排除
│   │   └── SystemMemoryService.swift      # Mach VM 与 Swap 负载快照采集
│   ├── ViewModels/
│   │   └── CleanerViewModel.swift         # 状态管理、预设持久化、全账本与清理编排
│   └── Views/
│       ├── InterviewRecorderView.swift    # 面试录屏设置、大目录轮次归档与逐字稿面板
│       ├── MenuBarContentView.swift       # 菜单栏主面板、立体一键加速与双工作台切换
│       ├── PresetSheetView.swift          # 预设命名与保存输入栏
│       └── SettingsView.swift             # 常规开关与基础常驻保护名单管理页
├── Tests/CleanQuitTests/
│   ├── CleanerViewModelTests.swift        # 清理状态机与预设测试套件
│   └── SpeedUpPlannerTests.swift          # 一键加速、磁盘 I/O 保护、SenseVoice 解析与自动轮次归档测试
└── scripts/
    └── build_app.sh                       # 低负载限流 Release 构建、签名与本地安装脚本
```

## 安装与构建

### 环境要求

- macOS 13.0 (Ventura) 或更高版本（Apple Silicon / Intel）
- Swift 5.9 或更高版本（从源码构建时需要安装 Xcode 或 Command Line Tools）

### 从 Release 直接安装

前往本仓库的 [Releases](https://github.com/qzkinhit/CleanQuit/releases) 页面下载最新版本的 `CleanQuit-v2.3.0-macos-arm64.zip`，解压后将 `CleanQuit.app` 拖入 `/Applications` 目录并双击启动。

### 从源码编译安装

```bash
git clone https://github.com/qzkinhit/CleanQuit.git
cd CleanQuit
nice -n 15 swift test -j 2
chmod +x scripts/build_app.sh
./scripts/build_app.sh --install
open /Applications/CleanQuit.app
```

### 可选：启用微信输入法同级离线大模型转写（SenseVoiceSmall + Silero VAD）

CleanQuit 默认开箱即用 macOS 本地神经网络语音转写；若希望获得更高精度的中英混杂技术术语识别（录制期 0 驻留内存），可将 `sherpa-onnx` 的 `SenseVoiceSmall (int8)` 与 `silero_vad.onnx` 放置于 `~/Library/Application Support/CleanQuit/asr/`，软件会自动检测并切换至 `SenseVoice 大模型离线引擎`。

## 权限说明

- **内存清理与全局热键**：读取进程内存指标与注册 Carbon 全局快捷键（默认 `⌥⌘K`）均无需辅助功能或管理员权限。
- **关闭访达窗口（可选）**：首次勾选执行时，在系统设置中允许 CleanQuit 控制 Finder 即可。
- **面试录屏（可选）**：仅在切换到「面试录屏」标签并点击「一键授权 / 试录 5 秒」时，按需请求 macOS「录屏与系统录音」及「麦克风」权限。

## 开源协议

本项目基于 [MIT License](LICENSE) 开源发布。
