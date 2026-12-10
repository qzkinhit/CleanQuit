<h1 align="center">CleanQuit</h1>

<p align="center">
  <strong>Ultra-Lightweight Native macOS &amp; Windows Memory Cleaner · Anti-Freeze Interview Recorder · Zero-RAM Quick Screenshot · Offline Dual-Role Transcript Workbench</strong>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-13.0%2B%20(Apple%20Silicon%20%2F%20Intel)-blue" alt="macOS 13.0+" />
  <img src="https://img.shields.io/badge/Windows-10%20%2F%2011%20(x64%20Portable)-0078D4?logo=windows&logoColor=white" alt="Windows 10/11 x64" />
  <img src="https://img.shields.io/badge/Idle%20RAM-%3C%2025%20MB-success" alt="Idle RAM < 25 MB" />
  <img src="https://img.shields.io/badge/Recording%20CPU-%3C%202%25-teal" alt="Recording CPU < 2%" />
  <img src="https://img.shields.io/badge/License-MIT-green" alt="MIT License" />
</p>

<p align="center">
  <a href="README.md">简体中文</a> · <strong>English</strong>
</p>

---

**CleanQuit** is an ultra-lightweight cross-platform native desktop utility—built with SwiftUI, Darwin kernel APIs, and `ScreenCaptureKit` on **macOS**, and native C++17 Win32, `WASAPI`, and `Media Foundation` (single static portable `.exe`) on **Windows 10/11**—with **zero Electron/web views and zero resident background daemons**. Designed especially for **16 GB / 24 GB laptops**, it combines two tightly integrated workspaces:

1. **Kernel-Accurate Memory Optimization & One-Click SpeedUp**: Keep your active workflow apps and batch-reclaim everything else, or click the elevated **"⚡ Speed Up" (`一键加速`)** capsule to sample 2-second CPU and kernel disk-I/O deltas—safely reclaiming orphaned MCP/Playwright servers, headless browser leaks, and idle mini-program subtrees while strictly protecting active IDEs, terminal coding agents (Claude CLI / Codex), and background backup jobs.
2. **Ultra-Lightweight Interview Recorder, Quick Screenshot & Offline Dual-Role Transcript Workbench**: Purpose-built for online technical interviews (DingTalk, Tencent Meeting, Feishu/Lark, Zoom). Records screen + system audio + microphone at **`< 2%` CPU and `~350 MB/hour`** with **zero screen-sharing freeze**, **`0 MB` resident ASR memory during recording**, **50ms silent full-screen snapshots (`⌥⌘S`) & region capture (`⌥⌘A`)**, automatic two-tier company folder + round numbering (`Round 1 / Round 2 / Round 3`), and offline `SenseVoiceSmall + Silero VAD` dual-speaker (`Interviewer` vs. `Me`) Markdown transcripts.

<p align="center">
  <img src="docs/screenshots/keep-mode-overview.png" width="48%" alt="CleanQuit Smart Memory Cleaner and One-Click SpeedUp" />
  <img src="docs/screenshots/interview-recorder.png" width="48%" alt="CleanQuit Ultra-Lightweight Interview Recorder, Quick Screenshot and Dual-Role Transcript Workbench" />
</p>

---

## 🪶 Extreme Lightweight Engineering: Measured Resource Footprint

Running a video call, screen sharing, live coding in an IDE, and browser tabs simultaneously pushes a 16 GB Mac to the edge. Heavy screen recorders or real-time ASR daemons cause thermal throttling and remote-desktop disconnects. CleanQuit follows a strict **"hardware-direct, wake-on-demand, zero-resident-bloat"** architecture:

| Operational State / Module | CPU Usage | Physical RAM | Architecture & Storage Notes |
| :--- | :---: | :---: | :--- |
| **Menu-Bar Idle** (with global Carbon hotkeys) | **`< 0.1%`** | **`~22 MB`** | Pure SwiftUI + Carbon `RegisterEventHotKey`, **0 background daemons**, no Accessibility polling |
| **Interview Recording** (Eco · 1280p @ 12 fps) | **`< 2.0%`** | **`~38 MB`** | `ScreenCaptureKit` + hardware `VideoToolbox` HEVC, only **`~350 MB / hour`** |
| **Interview Recording** (HD · 1920p @ 20 fps) | **`< 3.5%`** | **`~45 MB`** | Crisp live-coding & architecture whiteboard capture, **`~750 MB / hour`** |
| **ASR Engine During Recording** | **`0.0%`** | **`0 MB`** | **No speech model loaded while recording**; physical 2-channel audio split only |
| **Quick Screenshot** (`⌥⌘A` Area / `⌥⌘S` Silent Snap) | **`0.0%` idle** | **`0 MB` idle** | Invokes native `/usr/sbin/screencapture` on-demand (`< 50 ms`), copies to clipboard + archives, then exits |
| **Post-Stop Offline Transcription** (`SenseVoiceSmall`) | Throttled (`nice -n 12`, 2 threads) | Peak `~260 MB` ➔ **`0 MB` on exit** | Transcribes a 30-min 2-channel interview in **`~35 seconds`** (`RTF ≈ 0.018`), then frees 100% of RAM |

---

## 🎙️ Pillar 1: Ultra-Lightweight Interview Recorder, Quick Screenshot & Dual-Role Transcripts

### 1. Anti-Freeze Screen-Sharing Pipeline & 5-Second Crash-Safe Fragmented MOV
- **No Black/Frozen Video During Screen Sharing**: Standard VideoToolbox HEVC enables B-frame lookahead reordering by default, holding multiple `CMSampleBuffer`s in flight. When combined with meeting apps' own screen-sharing hooks, `SCStream`'s default buffer pool can starve and freeze video after the first few frames. CleanQuit explicitly disables frame reordering (`AVVideoAllowFrameReorderingKey: false`), expands `SCStreamConfiguration.queueDepth = 8`, deep-copies frames immediately into a dedicated `AVAssetWriterInputPixelBufferAdaptor` pool to release `IOSurface`s instantaneously, and runs a **1 Hz static-frame keepalive timer**.
- **5-Second Crash-Safe Flushing**: `movieFragmentInterval` is set to 5 seconds so playable movie fragments flush continuously—even a sudden battery drain or force-quit never corrupts your recording.

### 2. Physical Dual-Channel Speaker Isolation (`Interviewer` vs. `Me`)
Single-track recorders rely on acoustic speaker diarization, which frequently misattributes short replies or overlapping speech. CleanQuit isolates speakers **physically at capture time**:

```text
┌───────────────────────────────────┐
│ ScreenCaptureKit System Audio     │ ──► Left Channel  (ch0: Interviewer) ──┐
└───────────────────────────────────┘                                        ├──► Mixed AAC into playable .mov
┌───────────────────────────────────┐                                        ├──► Isolated 2-ch .tracks/*.roles.m4a
│ AVCaptureSession Microphone Audio │ ──► Right Channel (ch1: Me)          ──┘
└───────────────────────────────────┘
                                                   │ (Runs AFTER stop at nice -n 12; 0% CPU during interview)
                                                   ▼
                          ┌──────────────────────────────────────────────────┐
                          │ ch0 ──► Silero VAD + SenseVoiceSmall (Interviewer)│
                          │ ch1 ──► Silero VAD + SenseVoiceSmall (Me)         │
                          └──────────────────────────────────────────────────┘
                                                   │ (Concurrent dual-pipe UTF-8 decode + timestamp merge)
                                                   ▼
                                  📄 <Company><Round>_Timestamp.md Review Transcript
```

### 3. One-Click Auto-Setup for Offline `SenseVoiceSmall + Silero VAD`
- **100% Offline & Private**: Audio, video, and transcripts never leave your Mac.
- **Zero-Config Fallback + One-Click High-Accuracy Model Installer**:
  - Works out of the box using macOS's built-in Apple Neural Engine offline speech recognizer.
  - Click **"一键配置高精模型" (One-Click High-Accuracy Model Setup)** directly inside the Interview Recorder tab—or run `./scripts/setup_asr.sh`—to automatically download, extract, and unquarantine `sherpa-onnx`, `SenseVoiceSmall (int8)`, and `silero_vad.onnx` into `~/Library/Application Support/CleanQuit/asr/`, delivering superior bilingual Chinese-English technical terminology recognition (`Transformer`, `KV Cache`, `Raft`, `MVCC`, etc.) with **0 MB idle memory**.

### 4. Zero-RAM Quick Screenshot & 50ms Silent Full-Screen Snapshot (`⌥⌘A` / `⌥⌘S`)
Capture fleeting shared PPT diagrams, system-design prompts, or coding problems effortlessly:
- **✂️ Interactive Area / Window Capture (`⌥⌘A` default, or top-bar camera icon)**: Drag to select any region, or press `Space` to snap a single window.
- **📸 Silent Full-Screen Snapshot (`⌥⌘S` default)**: **Muted shutter (`-x`), zero cursor change, zero UI overlay—snaps the main screen in `< 50 ms` silently in the background** without interrupting your typing or screen share.
- **Triple Delivery (Clipboard + Company Folder Archive + Markdown Timeline)**:
  1. Automatically copies the image to the **macOS Clipboard** (`⌘V` anywhere);
  2. Saves the PNG into `~/Movies/CleanQuit面试录像/<CompanyFolder>/截图/`;
  3. **When captured during an active recording**, automatically tags the filename with the elapsed recording timestamp (e.g., `小米一面_04m18s_快拍_...png`) and embeds a clickable **Quick Screenshots Timeline** section at the top of the generated `.md` review transcript!

### 5. Two-Tier Company Folder Archiving, Auto-Incrementing Rounds & Isolated `测试/` Directory
- **Automatic Round Numbering**: Enter a company folder name (e.g., `小米面试`, `蚂蚁面试`). CleanQuit extracts the brand stem, inspects the highest existing round in that directory, and automatically names recordings **`小米一面` ➔ `小米二面` ➔ `小米三面`** (`.mov` + `.md`), with an optional one-off round override field (e.g., `HR面`) that automatically resets back to auto-incrementing afterward.
- **Isolated 5-Second Self-Test Folder**: Clicking **"试录 5 秒" (5s Self-Test)** before an interview stores test clips exclusively under `~/Movies/CleanQuit面试录像/测试/`, keeping your formal interview folders spotless.

### 6. Scheduled Auto-Recording & Meeting-App Protection
- One-click presets (`Today 14:58`, `Tomorrow 14:58`) or custom date/time scheduling with auto-stop durations (60 / 90 / 120 minutes).
- Automatically prevents idle system sleep while armed/recording and **locks protection for DingTalk, Tencent Meeting, Feishu/Lark, and Zoom** so memory cleanups never terminate an active or upcoming call.

---

## ⚡ Pillar 2: Darwin Kernel Memory Cleaner & Tactile "One-Click SpeedUp"

<p align="center">
  <img src="docs/screenshots/essential-protection.png" width="48%" alt="Essential Apps Protection Panel" />
  <img src="docs/screenshots/settings-essentials.png" width="48%" alt="Global Hotkeys and Essential List Settings" />
</p>

1. **"Keep Selected · Quit Rest" & "Select to Quit" Modes**: Tick the apps needed for your current task (or load a saved workflow preset) and batch-quit everything else via a single click or Carbon global hotkey (`⌥⌘K`).
2. **Elevated "⚡ Speed Up" (`一键加速`) with CPU + Kernel Disk-I/O Sampling**: Samples process trees across a 2-second window using both CPU time deltas and kernel disk read/write counters (`ri_diskio_bytesread/written`). Active apps, terminal AI coding agents (`claude`, `codex`), periodic backup daemons, and active `rsync` transfers are strictly protected; orphaned MCP/Playwright servers and exited-app residuals are pre-selected for safe reclamation.
3. **Cross-UID Process Responsibility Ledger**: Uses Darwin `proc_listallpids`, `proc_pid_rusage(RUSAGE_INFO_V4)`, and `responsibility_get_pid_responsible_for_pid` to accurately attribute subprocesses across `login (uid=0)` and WebKit XPC boundaries, presenting a complete physical memory, compressor, and Swap ledger.
4. **Non-Disruptive Essential Slimming & External-Drive Spotlight Guard**:
   - Reclaims bloated mini-program containers (`WeChatAppEx`) and idle input-method settings windows **without quitting** chat apps, input methods, VPN proxies (Clash Verge / Surge), or remote-desktop tools (UURemote / Tailscale).
   - Detects multi-GB `mds_stores` / `mdsync` Spotlight bloat on external exFAT/NTFS drives and excludes them non-disruptively via `.metadata_never_index` without root privileges or unmounting active backup drives.
5. **Companion App Menu-Bar Stash Hub**:
   - Companion developer tools such as [ccauth](https://github.com/qzkinhit/ccauth) automatically fold into CleanQuit's single menu-bar popover when closed (`×`), allowing one-click window restoration and automatic cleanup protection without cluttering the macOS menu bar.

---

## 📦 Installation & Quick Start (macOS & Windows)

### Option 1: Prebuilt Releases (Recommended)

Download the prebuilt archive for your platform from [GitHub Releases](https://github.com/qzkinhit/CleanQuit/releases):

#### 🍎 macOS (`CleanQuit-v2.5.1-macos-arm64.zip`)
- **Requirements**: macOS 13.0 (Ventura) or later
- **Steps**:
  1. Unzip, drag `CleanQuit.app` into `/Applications`, and launch it.
  2. Default global hotkeys: Cleanup `⌥⌘K` ｜ Area Screenshot `⌥⌘A` ｜ 50ms Silent Snapshot `⌥⌘S`.
  3. Switch to the **面试录屏 (Interview Recorder)** tab and click **"一键配置高精模型"** to auto-install the offline `SenseVoiceSmall + Silero VAD` engine.

#### 🪟 Windows Portable Single-Executable (`CleanQuit-v2.5.1-windows-x64.zip`)
- **Requirements**: Windows 10 or Windows 11 (x64) — **zero runtime dependencies** (statically linked `/MT` C++17 binary `< 1 MB`, no `.NET` or VC++ Redistributable required, `< 15 MB` idle RAM).
- **Steps**:
  1. Unzip and run `CleanQuit.exe` directly (closing the window minimizes cleanly to the Windows System Tray).
  2. Default global hotkeys: Cleanup `Ctrl+Alt+K` ｜ Area Screenshot `Ctrl+Alt+A` ｜ 50ms Silent Snapshot `Ctrl+Alt+S`.
  3. Recordings & dual-role transcripts archive automatically under `%USERPROFILE%\Videos\CleanQuit面试录像\` (`WASAPI Loopback` system audio = `Interviewer`, Microphone = `Me`). Click **"一键配置高精模型"** in-app (or run `setup_asr.ps1`) for one-click offline `SenseVoiceSmall + Silero VAD` deployment.

### Option 2: Build from Source

#### macOS (Swift Package Manager, throttled low-load build)
```bash
git clone https://github.com/qzkinhit/CleanQuit.git
cd CleanQuit
nice -n 15 swift test -j 2
chmod +x scripts/build_app.sh scripts/setup_asr.sh
./scripts/build_app.sh --install
open /Applications/CleanQuit.app
```

#### Windows (CMake + MSVC C++17)
```powershell
git clone https://github.com/qzkinhit/CleanQuit.git
cd CleanQuit
cmake -S windows -B build-win -A x64
cmake --build build-win --config Release --parallel 2
.\build-win\Release\CleanQuitWinTests.exe
.\build-win\Release\CleanQuit.exe
```

---

## 🔒 Permissions & Privacy

CleanQuit operates **100% offline** with zero telemetry or network uploads:
- **Memory Telemetry & Global Hotkeys (`⌥⌘K` / `⌥⌘A` / `⌥⌘S`)**: Uses Darwin `libproc` and Carbon `RegisterEventHotKey`—**no Accessibility or root permissions required**.
- **Interview Recording & Quick Screenshot (On-Demand)**: Requests macOS *Screen & System Audio Recording* and *Microphone* permissions only when you use recording or screenshot features.
- **Close Finder Windows (Optional)**: Requests Finder Automation permission only when enabled.

## 📄 License

Released under the [MIT License](LICENSE).
