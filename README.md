<h1 align="center">CleanQuit</h1>

<p align="center">
  <strong>超轻量原生 macOS &amp; Windows 智能内存清理 · 防黑屏面试录屏 · 0 驻留快捷截图 · 离线双角色逐字稿工作台</strong>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-13.0%2B%20(Apple%20Silicon%20%2F%20Intel)-blue" alt="macOS 13.0+" />
  <img src="https://img.shields.io/badge/Windows-10%20%2F%2011%20(x64%20Portable)-0078D4?logo=windows&logoColor=white" alt="Windows 10/11 x64" />
  <img src="https://img.shields.io/badge/Idle%20RAM-%3C%2025%20MB-success" alt="Idle RAM < 25 MB" />
  <img src="https://img.shields.io/badge/Recording%20CPU-%3C%202%25-teal" alt="Recording CPU < 2%" />
  <img src="https://img.shields.io/badge/License-MIT-green" alt="MIT License" />
</p>

<p align="center">
  <strong>简体中文</strong> · <a href="README.en.md">English</a>
</p>

---

**CleanQuit** 是一款完全基于操作系统底层原生接口（macOS 端采用 SwiftUI + Darwin `libproc` + `ScreenCaptureKit`；Windows 端采用原生 Win32/C++17 + `WASAPI` + `Media Foundation`，静态单文件免安装）构建的**跨平台超轻量桌面生产力工具**，无任何 Electron/WebView 套壳或常驻后台守护进程。它专为 **16 GB / 24 GB 等中小内存 Mac 与 Windows 笔记本开发者及求职者**解决两大高频痛点：

1. **智能内存清理与系统止血**：采用「选保留 · 关其余」与立体 **「⚡ 一键加速」** 双机制，结合跨 UID 进程责任链与内核磁盘读写采样，在不误伤前台工作、终端 AI 智能体（Claude CLI / Codex）和后台备份任务的前提下，精准回收无主孤儿进程、闲置小程序容器与交换区（Swap）压力。
2. **超轻量技术面试录屏、快捷截图与双角色复盘工作台**：针对钉钉、腾讯会议、飞书等在线技术面试深度定制——录制全程 **CPU `< 2%`、语音转写 0 内存驻留**、屏幕共享绝不黑屏卡帧；支持 **50ms 无声全屏快拍（`⌥⌘S`）与框选截图（`⌥⌘A`）**，停录后自动调用本地离线语音大模型生成区分 **「面试官 / 我」** 的时间轴 Markdown 逐字稿，并按公司大目录自动递增归档为 `一面 / 二面 / 三面`。

<p align="center">
  <img src="docs/screenshots/keep-mode-overview.png" width="48%" alt="CleanQuit 智能内存清理与一键加速主面板" />
  <img src="docs/screenshots/interview-recorder.png" width="48%" alt="CleanQuit 超轻量面试录屏、快捷截图与双角色逐字稿工作台" />
</p>

---

## 🪶 极致轻量设计：资源占用实测指标

在 16 GB 内存的 Mac 上同时开启钉钉视频会议、共享屏幕写代码、浏览器查文档与本地 IDE 时，任何沉重的录屏或实时转写软件都会拖垮系统甚至引发断连。CleanQuit 从架构底层坚持 **「按需唤醒、用完归零、硬件直出」**：

| 运行状态 / 功能模块 | CPU 占用 | 物理内存占用 | 磁盘 / 架构设计说明 |
| :--- | :---: | :---: | :--- |
| **菜单栏日常待机**（含全局热键监听） | **`< 0.1%`** | **`~22 MB`** | 原生 SwiftUI + Carbon 内核事件热键，**0 后台守护进程**，免辅助功能轮询 |
| **面试录屏进行中**（省流轻量档 · 1280p 12帧） | **`< 2.0%`** | **`~38 MB`** | `ScreenCaptureKit` + `VideoToolbox` 硬件 HEVC 直出，仅 **约 350 MB / 小时** |
| **面试录屏进行中**（清晰演示档 · 1920p 20帧） | **`< 3.5%`** | **`~45 MB`** | 适合高频手撕代码与全屏架构图共享，仅 **约 750 MB / 小时** |
| **录制期间的语音识别引擎** | **`0.0%`** | **`0 MB`** | **录制期绝不驻留大模型**；仅做双声道物理分轨落盘，彻底杜绝边面试边跑模型发热卡顿 |
| **快捷截图**（`⌥⌘A` 框选 / `⌥⌘S` 静默快拍） | **`0.0%` 常驻** | **`0 MB` 常驻** | 按需调用系统原生 `/usr/sbin/screencapture`，50ms 抓拍写盘+复制剪贴板后立即退出 |
| **停录后离线大模型转写**（`SenseVoiceSmall`） | `nice -n 12` 限流 2 核 | 峰值 `~260 MB`，**完结即 `0 MB`** | 30 分钟双声道面试约 **35 秒**转写完毕（`RTF ≈ 0.018`），子进程退出后内存 100% 释放 |

---

## 🎙️ 核心板块一：超轻量面试录屏、快捷截图与双角色复盘工作台

技术面试与普通视频录制截然不同：**既不能卡顿影响自己写代码和远程连接，又不能在钉钉开启「共享屏幕」时出现录像黑屏，会后还需要把面试官的追问和自己的回答逐句对齐复盘。** CleanQuit 的「面试录屏」标签页为此构建了完整闭环：

### 1. 钉钉 / 腾讯会议共享屏幕防黑屏 & 每 5 秒防崩存盘
- **攻克屏幕共享卡死与黑屏**：macOS 硬件 HEVC 默认开启 B 帧重排（Frame Reordering）时会扣留多帧 `CMSampleBuffer`，一旦叠加钉钉/会议软件自身的屏幕共享采集，极易耗尽 `SCStream` 默认帧缓冲池导致视频停留在前几帧黑屏。CleanQuit 显式关闭 B 帧前瞻扣留（`AVVideoAllowFrameReorderingKey: false`）、将 `SCStreamConfiguration.queueDepth` 扩容至 `8`，并通过独立 `AVAssetWriterInputPixelBufferAdaptor` 瞬时深拷贝释放 `IOSurface`，辅以 **1 Hz 静态画面保活帧**，确保全程共享屏幕、切桌面均流畅不断流。
- **5 秒防崩分片（Fragmented MOV）**：设置 `movieFragmentInterval = 5s`，录制期间每 5 秒向磁盘刷新一次可独立播放的视频分片；即便遭遇电脑没电关机或意外强退，已录制内容依然完好无损。

### 2. 物理双声道角色隔离：「面试官」与「我」零串音对齐
传统的单轨录音靠声纹聚类（Speaker Diarization）拆分说话人，极易在抢话、短促应答（「嗯」「对」）时把候选人和面试官混成同一人。CleanQuit 从采集源头实现**物理级角色隔离**：

```text
┌───────────────────────────────┐
│ ScreenCaptureKit 系统会议音频 │ ──► 左声道 (ch0: 面试官) ──┐
└───────────────────────────────┘                            ├──► 混音写入标准 .mov（直接播放双人有声）
┌───────────────────────────────┐                            ├──► 分轨写入 .tracks/*.roles.m4a（双声道独立隔离）
│ AVCaptureSession 麦克风音频   │ ──► 右声道 (ch1: 我)     ──┘
└───────────────────────────────┘
                                              │ (停录后低优先级按需启动离线引擎，录制期 0 占用)
                                              ▼
                     ┌────────────────────────────────────────────────┐
                     │ 左声道 ──► Silero VAD + SenseVoiceSmall (面试官)│
                     │ 右声道 ──► Silero VAD + SenseVoiceSmall (我)    │
                     └────────────────────────────────────────────────┘
                                              │ (双独立管道并发解码 + 毫秒级时间轴合并)
                                              ▼
                             📄 <公司><轮次>_时间戳.md 复盘逐字稿
```

### 3. 一键自动配置高精度离线大模型（`SenseVoiceSmall + Silero VAD`）
- **双引擎无缝支持，全程 100% 本地离线**：所有音视频与文字均在本地处理，绝不上传任何云端服务器，严格保护面试隐私。
- **开箱即用 + 一键升级高精度模型**：
  - 未安装扩展模型时，默认调用 macOS 原生 Apple 神经网络离线语音识别。
  - 点击「面试录屏」面板右上方的 **「一键配置高精模型」** 按钮（或在终端运行 `./scripts/setup_asr.sh`），软件会自动将 `sherpa-onnx` 离线推理器、`SenseVoiceSmall (int8)` 多语种量化模型与 `silero_vad.onnx` 下载部署至 `~/Library/Application Support/CleanQuit/asr/` 并自动移除隔离属性。对中英混杂的技术专业词汇（如 `Transformer`、`KV Cache`、`Raft`、`MVCC`、`Redis`）识别准确度极高。

### 4. 0 驻留快捷截图与 50ms 静默全屏快拍（`⌥⌘A` / `⌥⌘S`）
面试中遇到面试官屏幕共享一闪而过的架构图、业务流程图或手撕算法题面时：
- **✂️ 框选截图（默认全局热键 `⌥⌘A`，或顶部栏/面板按钮）**：自由框选区域，或按空格键一键截取单个窗口。
- **📸 静默全屏快拍（默认全局热键 `⌥⌘S`，面试神器）**：**无快门声（`-x`）、不改变鼠标指针、不弹任何遮挡框，50 毫秒内后台静默抓拍主屏幕**——即使正在开摄像头或共享屏幕也毫无察觉。
- **剪贴板 + 目录归档 + 逐字稿时间轴三合一**：
  1. 截图完成后自动写入 **系统剪贴板**（可随时 `⌘V` 粘贴到笔记或 AI 对话框）；
  2. 自动按当前面试大目录归档至 `~/Movies/CleanQuit面试录像/<大目录>/截图/`；
  3. **若当前正在录屏**，截图文件名会自动打上录像相对时间戳（如 `小米一面_08m15s_快拍_...png`），并在停录生成的 `.md` 逐字稿顶部自动生成可点击跳转的 **「面试快捷截图」时间轴索引**！

### 5. 两级公司大目录、自动「一面 / 二面 / 三面」递增命名与 `测试/` 隔离
告别杂乱无章的时间戳文件名，所有复盘资产在软件内全自动归档：
- **自动识别轮次递增**：在「归档目录」输入公司名（如 `蚂蚁面试`、`小米面试`），软件自动提取品牌词干并扫描该目录下既有录像最高轮次，自动按 **`小米一面` ➔ `小米二面` ➔ `小米三面`** 递增命名 `.mov` 与 `.md`；右侧轮次框也可临时填入 `HR面`、`加面`（该场录完后自动恢复递增）。
- **5 秒试录独立隔离**：面试前点击 **「试录 5 秒」** 验证权限与收音时，生成的试录片段永远单独存放在 `测试/` 子目录，绝不干扰正式面试列表。

```text
~/Movies/CleanQuit面试录像/
├── 测试/                                      # 5 秒权限与收音试录（与正式面试彻底隔离）
│   └── 试录_2026-12-08_14-50-00.mov
├── 蚂蚁面试/                                   # 自定义大目录 1
│   ├── 蚂蚁一面_2026-12-04_14-58-00.mov
│   ├── 蚂蚁一面_2026-12-04_14-58-00.md         # 含面试官 + 我 完整时间轴对白
│   ├── 蚂蚁二面_2026-12-08_13-58-00.mov
│   ├── 蚂蚁二面_2026-12-08_13-58-00.md
│   ├── 截图/                                  # 该公司面试期间的框选与静默快拍归档
│   │   └── 蚂蚁二面_12m40s_快拍_2026-12-08_14-10-40.png
│   └── .tracks/                               # 隐藏双声道原始分轨音轨（支持随时重跑转写）
└── 小米面试/                                   # 自定义大目录 2（首次录制自动从「小米一面」开始）
    ├── 小米一面_2026-12-09_15-00-00.mov
    └── 小米一面_2026-12-09_15-00-00.md
```

#### 生成的双角色 Markdown 复盘逐字稿示例
停录几十秒后自动生成的 `.md` 可直接投喂给 Claude / ChatGPT / Antigravity 做逐题复盘与 STAR 法则润色：

```markdown
# 面试复盘逐字稿

- **生成时间**：2026-12-08 15:45:12
- **录像时长**：45 分 00 秒
- **对应录像**：`/Users/you/Movies/CleanQuit面试录像/小米面试/小米一面_2026-12-08_15-00-00.mov`
- **识别引擎**：SenseVoiceSmall + Silero VAD 离线大模型（系统音=面试官 / 麦克风=我）

---

## 面试快捷截图 (1)

- **[04:18] 静默快拍**：[小米一面_04m18s_快拍_2026-12-08_15-04-18.png](截图/小米一面_04m18s_快拍_2026-12-08_15-04-18.png)

---

## 对话时间轴

- **[01:45] 面试官**：你好，我们先开始吧，请先结合简历挑一个你最有代表性的核心项目介绍一下。
- **[01:52] 我**：好的老师，我最近主要负责面向大规模表格数据的自动化清洗与混合专家路由优化项目……
- **[04:15] 面试官**：你看屏幕共享里这张链路图，如果高并发写入时缓存击穿，你们怎么保证延迟抖动受控？
- **[04:24] 我**：这里我们做了两层保护，第一层是基于滑动窗口的热点预热与单飞合并（SingleFlight）……
```

### 6. 预约定时防忘录与会议软件联动保护
- 支持一键点击 **「今天 14:58」「明天 14:58」** 或自定义日期时间开启自动开录，支持设定 60 / 90 / 120 分钟自动停录。
- 开启预约后自动阻止系统空闲休眠，并在面试窗口期与录制全程**自动锁定保护钉钉、腾讯会议、飞书、Zoom 等会议应用**，防止清理内存时误关会议。

---

## ⚡ 核心板块二：Darwin 内核级智能内存清理与「一键加速」

<p align="center">
  <img src="docs/screenshots/essential-protection.png" width="48%" alt="基础常驻应用保护面板" />
  <img src="docs/screenshots/settings-essentials.png" width="48%" alt="全局热键与常驻保护名单管理" />
</p>

1. **「选保留 · 关其余」与「勾选退出」双模式**：默认运行在「选保留 · 关其余」模式——勾选当前工作需要留下的软件（或一键套用「论文学习」等自定义场景预设），其余非常驻应用自动汇总预计释放容量并可通过全局热键（默认 `⌥⌘K`）一键清场。
2. **立体「⚡ 一键加速」（CPU + 磁盘 I/O 双维安全采样）**：点击内存卡片右上角的立体「⚡ 一键加速」按钮，程序用 2 秒对比前后两次内核快照，同时检测进程树的 **CPU 时间增量**与 **内核真实磁盘读写字节增量（`ri_diskio_bytesread/written`）**：
   - **严密保护绝不误杀**：前台应用、最近 10 分钟活跃应用、内置常驻软件、终端里的 AI 编程智能体（如 Claude CLI）、周期休眠备份守护脚本与正在拷贝落盘的 `rsync` 任务全部自动归入保护名单并说明原因。
   - **精准默认勾选无主垃圾**：父进程已退出的孤儿 MCP / Playwright 服务、已退出应用的残留后台服务、控制端已断开的无头浏览器自动化进程默认勾选一键回收。
3. **跨 UID 责任链整棵进程树真实 Footprint 核算**：直接调用 Darwin `proc_listallpids`、`proc_pid_rusage(RUSAGE_INFO_V4)` 与 `responsibility_get_pid_responsible_for_pid`，跨越 `login(uid=0)` 与 XPC 沙盒边界精准归属 Terminal / IDE 子树与 WebKit XPC 渲染进程，完整展示「可见应用 + 系统与其他服务 + 内核联动 Wired + 压缩内存 + Swap」全内存账本。
4. **常驻应用无感瘦身与外置盘 Spotlight 内存防爆**：
   - 在**绝对不退出微信、系统输入法、代理工具（Clash Verge / Surge）、远程连接（UU远程 / Tailscale）**等常驻软件的前提下，支持一键无感剥离回收闲置小程序容器（`WeChatAppEx`）与闲置输入法设置窗口进程。
   - 实时监测 `mds_stores` / `mdsync`：当外置 exFAT/NTFS 移动硬盘引发 Spotlight 索引内存暴涨（数 GB）时，支持免管理员密码一键写入 `.metadata_never_index` 永久止血（绝不强制弹出正在备份的硬盘）。
5. **配套桌面工作台菜单栏联动收纳（Companion App Stash）**：支持通过 `DistributedNotificationCenter` 自动接收并收纳配套工具（如 [ccauth](https://github.com/qzkinhit/ccauth) 点击关闭按钮后直接缩入 CleanQuit 图标顶部的「已收纳应用」托盘卡片，一键恢复窗口且清理内存时自动免杀保护，避免顶部菜单栏图标拥挤）。

---

## 📦 安装与快速上手（macOS & Windows）

### 方式一：下载 GitHub Releases 预编译包（推荐）

前往 [GitHub Releases](https://github.com/qzkinhit/CleanQuit/releases) 下载对应系统的最新压缩包：

#### 🍎 macOS 版（`CleanQuit-v2.5.1-macos-arm64.zip`）
- **系统要求**：macOS 13.0 (Ventura) 或更高版本
- **安装步骤**：
  1. 解压后将 `CleanQuit.app` 拖入 `/Applications`（应用程序）目录并双击启动，顶栏即出现状态图标。
  2. 默认快捷键：一键清理 `⌥⌘K` ｜ 框选截图 `⌥⌘A` ｜ 50ms 静默快拍 `⌥⌘S`。
  3. 切换到「面试录屏」标签页点击 **「一键配置高精模型」** 即可自动部署离线 `SenseVoiceSmall + Silero VAD` 引擎。

#### 🪟 Windows 免安装绿色单文件版（`CleanQuit-v2.5.1-windows-x64.zip`）
- **系统要求**：Windows 10 / Windows 11 (64 位)，**零运行时依赖**（静态 `/MT` 编译，无需安装 `.NET` 或 `VC++` 运行库，单文件 `< 1 MB`，待机内存 `< 15 MB`）
- **使用步骤**：
  1. 解压后直接双击运行 `CleanQuit.exe`（关闭主窗口后自动最小化驻留右下角系统托盘，左键单击托盘图标随时呼出）。
  2. 默认快捷键：一键清理 `Ctrl+Alt+K` ｜ 框选截图 `Ctrl+Alt+A` ｜ 50ms 静默快拍 `Ctrl+Alt+S`。
  3. 录像与逐字稿默认按两级公司大目录保存在 `%USERPROFILE%\Videos\CleanQuit面试录像\`（如 `小米面试\小米一面_...mp4 + .md`，5 秒试录隔离在 `测试\`）；点击面板内 **「一键配置高精模型」**（或运行同目录 `setup_asr.ps1`）即可一键配置本地离线双角色语音转写（基于 `WASAPI Loopback` 系统音=面试官 + 麦克风=我）。

### 方式二：从源码编译

#### macOS（Swift Package Manager，内置低负载限流）
```bash
git clone https://github.com/qzkinhit/CleanQuit.git
cd CleanQuit
nice -n 15 swift test -j 2
chmod +x scripts/build_app.sh scripts/setup_asr.sh
./scripts/build_app.sh --install
open /Applications/CleanQuit.app
```

#### Windows（CMake + Visual Studio MSVC C++17）
```powershell
git clone https://github.com/qzkinhit/CleanQuit.git
cd CleanQuit
cmake -S windows -B build-win -A x64
cmake --build build-win --config Release --parallel 2
.\build-win\Release\CleanQuitWinTests.exe
.\build-win\Release\CleanQuit.exe
```

---

## 🗂️ 工程代码结构

```text
CleanQuit/
├── Package.swift
├── Resources/
│   ├── AppIcon.icns                          # 原生 macOS 图标
│   └── Info.plist
├── Sources/CleanQuit/
│   ├── CleanQuitApp.swift                    # 菜单栏入口与录制态/高压态动态图标
│   ├── Models/
│   │   ├── AppItem.swift                     # 应用实体与整棵进程树内存指标
│   │   ├── CleanupPreset.swift               # 双清理模式枚举与场景预设编解码
│   │   └── EssentialAppPolicy.swift          # 基础常驻与视频会议应用保护策略
│   ├── Services/
│   │   ├── AppCleanerService.swift           # 应用扫描、优雅退出与退出后残留清扫
│   │   ├── DiskImageCleanerService.swift     # 闲置 DMG 虚拟磁盘镜像检测与弹出
│   │   ├── FinderService.swift               # Apple Events 批量关闭访达窗口
│   │   ├── GlobalHotkeyService.swift         # 多槽位 Carbon 全局热键（清理 / 框选截图 / 静默快拍）
│   │   ├── InterviewRecorderService.swift    # ScreenCaptureKit 防黑屏录屏、快捷截图与自动轮次归档
│   │   ├── InterviewTranscriptService.swift  # SenseVoiceSmall 一键部署与双声道离线分角色逐字稿引擎
│   │   ├── ProcessAnalyzerService.swift      # libproc + responsibility 进程树聚合与常驻瘦身识别
│   │   ├── SpeedUpService.swift              # 一键加速 CPU/磁盘 I/O 双采样与安全回收
│   │   ├── SystemDiagnosticsService.swift    # Spotlight 外置卷膨胀诊断与免提权排除
│   │   └── SystemMemoryService.swift         # Mach VM 与 Swap 负载快照采集
│   ├── ViewModels/
│   │   └── CleanerViewModel.swift            # 状态编排、热键同步、预设持久化与全内存账本
│   └── Views/
│       ├── InterviewRecorderView.swift       # 面试录屏、一键模型配置、快捷截图与大目录轮次面板
│       ├── MenuBarContentView.swift          # 菜单栏主面板、立体一键加速与双工作台切换
│       ├── PresetSheetView.swift             # 预设命名与保存面板
│       └── SettingsView.swift                # 开机自启、清理/截图全局热键与常驻名单管理页
├── Tests/CleanQuitTests/
│   ├── CleanerViewModelTests.swift           # 清理模式、白名单与预设单元测试
│   └── SpeedUpPlannerTests.swift             # 一键加速、磁盘 I/O 保护、ASR 解析、自动轮次与截图归档测试
├── scripts/
│   ├── build_app.sh                          # macOS 低负载限流 Release 构建、固定证书签名与安装脚本
│   └── setup_asr.sh                          # macOS 一键部署 SenseVoiceSmall + Silero VAD 脚本
├── windows/                                  # 原生零依赖 Windows (x64) C++17 实现
│   ├── CMakeLists.txt                        # MSVC 静态 /MT 编译配置与测试目标
│   ├── resources/                            # Windows 多尺寸图标、版本信息与 PerMonitorV2 高分屏清单
│   ├── scripts/setup_asr.ps1                 # Windows 一键部署 SenseVoiceSmall + Silero VAD 脚本
│   ├── src/
│   │   ├── core.hpp / core.cpp               # 进程树内存核算、一键加速采样、公司自动一面/二面归档与逐字稿合成
│   │   ├── media.hpp / media.cpp             # GDI+ 快捷截图、WASAPI 双路物理分轨与 Media Foundation H.264 录屏
│   │   └── app_ui.cpp                        # 原生高分屏双工作台界面、立体一键加速按钮、系统托盘与全局热键
│   └── tests/test_main.cpp                   # Windows 端全链路自动化集成与单元测试套件
└── .github/workflows/build-windows.yml       # GitHub Actions Windows 自动编译、实机测试与发布流水线
```

---

## 🔒 权限与隐私说明

CleanQuit 严格遵循**最小权限与 100% 纯本地隐私原则**，无任何联网遥测或云端上传：
- **内存监控、一键加速与全局热键（`⌥⌘K` / `⌥⌘A` / `⌥⌘S`）**：基于 Darwin `libproc` 与 Carbon `RegisterEventHotKey`，**无需辅助功能权限，亦无需管理员权限**。
- **面试录屏与快捷截图（按需授权）**：仅在首次使用录屏或截图时按需请求 macOS「录屏与系统录音」及「麦克风」权限（建议面试前点一次「试录 5 秒」完成验证）。
- **关闭访达窗口（可选）**：仅在勾选「关闭访达窗口」执行清理时请求 Finder 自动化权限。

## 📄 开源协议

本项目基于 [MIT License](LICENSE) 开源发布。
