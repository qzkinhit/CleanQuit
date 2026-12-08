import AppKit
import Foundation
import Testing
@testable import CleanQuit

private let mb: UInt64 = 1_048_576
private let now = Date(timeIntervalSince1970: 2_000_000_000)
private let longAgo = UInt64(now.timeIntervalSince1970) - 3 * 3600

private func node(_ pid: pid_t, parent: pid_t, name: String, path: String,
                  memory: UInt64, cpu: UInt64 = 0, start: UInt64 = longAgo) -> ProcessNode {
    ProcessNode(pid: pid, ppid: parent, uid: 501, name: name, executablePath: path,
                footprintBytes: memory, rootAppBundlePath: ProcessAnalyzerService.extractRootAppBundlePath(from: path),
                cpuNanos: cpu, startSeconds: start)
}

private func app(_ pid: pid_t, _ name: String, bundle: String, tree: Set<pid_t>, memory: UInt64) -> AppItem {
    AppItem(pid: pid, name: name, bundleIdentifier: "test.\(name)", bundlePath: bundle,
            icon: NSImage(), memoryBytes: memory, processCount: tree.count, associatedPIDs: tree)
}

private func input(_ item: AppItem, frontmost: Bool = false) -> SpeedUpAppInput {
    SpeedUpAppInput(item: item, isEssential: false, isKept: false, isFrontmost: frontmost, usedRecently: false)
}

/// Builds before/after snapshots where `busy` processes gain one second of CPU time.
private func snapshots(_ nodes: [ProcessNode], busy: Set<pid_t> = []) -> ([pid_t: ProcessNode], [pid_t: ProcessNode]) {
    var before: [pid_t: ProcessNode] = [:]
    var after: [pid_t: ProcessNode] = [:]
    for n in nodes {
        before[n.pid] = n
        var later = n
        if busy.contains(n.pid) { later.cpuNanos += 1_000_000_000 }
        after[n.pid] = later
    }
    return (before, after)
}

@Test func idleLargeAppIsSuggestedButNotTicked() {
    let nodes = [
        node(100, parent: 1, name: "Reader", path: "/Applications/Reader.app/Contents/MacOS/Reader", memory: 400 * mb),
        node(101, parent: 100, name: "Reader Helper", path: "/Applications/Reader.app/Contents/Frameworks/H.app/Contents/MacOS/H", memory: 200 * mb)
    ]
    let (before, after) = snapshots(nodes)
    let reader = app(100, "Reader", bundle: "/Applications/Reader.app", tree: [100, 101], memory: 600 * mb)
    let plan = SpeedUpPlanner.makePlan(before: before, after: after, arguments: [:], seconds: 2,
                                       apps: [input(reader)], residualGroups: [], now: now)
    #expect(plan.items.count == 1)
    #expect(plan.items.first?.kind == .idleApp)
    #expect(plan.items.first?.preselected == false)
    #expect(plan.preselectedIDs.isEmpty)
}

@Test func appsWithCPUOrChildTasksAreProtected() {
    let nodes = [
        node(200, parent: 1, name: "Code", path: "/Applications/Code.app/Contents/MacOS/Code", memory: 500 * mb),
        node(201, parent: 200, name: "zsh", path: "/bin/zsh", memory: 5 * mb),
        node(300, parent: 1, name: "Busy", path: "/Applications/Busy.app/Contents/MacOS/Busy", memory: 500 * mb)
    ]
    let (before, after) = snapshots(nodes, busy: [300])
    let code = app(200, "Code", bundle: "/Applications/Code.app", tree: [200, 201], memory: 505 * mb)
    let busy = app(300, "Busy", bundle: "/Applications/Busy.app", tree: [300], memory: 500 * mb)
    let plan = SpeedUpPlanner.makePlan(before: before, after: after, arguments: [:], seconds: 2,
                                       apps: [input(code), input(busy)], residualGroups: [], now: now)
    #expect(plan.items.isEmpty)
    let reasons = Dictionary(uniqueKeysWithValues: plan.protectedApps.map { ($0.name, $0.reason) })
    #expect(reasons["Code"]?.contains("zsh") == true)
    #expect(reasons["Busy"] == "正在占用 CPU")
}

@Test func frontmostAppIsProtected() {
    let nodes = [node(400, parent: 1, name: "Writer", path: "/Applications/Writer.app/Contents/MacOS/Writer", memory: 800 * mb)]
    let (before, after) = snapshots(nodes)
    let writer = app(400, "Writer", bundle: "/Applications/Writer.app", tree: [400], memory: 800 * mb)
    let plan = SpeedUpPlanner.makePlan(before: before, after: after, arguments: [:], seconds: 2,
                                       apps: [input(writer, frontmost: true)], residualGroups: [], now: now)
    #expect(plan.items.isEmpty)
    #expect(plan.protectedApps.first?.reason == "当前前台")
}

@Test func orphanedIdleToolServerIsTickedButBusyOrYoungOnesAreLeft() {
    let npx = "/Users/u/.npm/_npx/abc/node_modules/.bin/playwright-mcp"
    let nodes = [
        node(500, parent: 1, name: "node", path: "/opt/homebrew/bin/node", memory: 80 * mb),
        node(501, parent: 500, name: "Google Chrome", path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", memory: 300 * mb),
        node(600, parent: 1, name: "node", path: "/opt/homebrew/bin/node", memory: 60 * mb),
        node(700, parent: 1, name: "node", path: "/opt/homebrew/bin/node", memory: 60 * mb,
             start: UInt64(now.timeIntervalSince1970) - 60),
        node(800, parent: 1, name: "python3", path: "/opt/homebrew/bin/python3", memory: 30 * mb)
    ]
    let (before, after) = snapshots(nodes, busy: [600])
    let args: [pid_t: String] = [500: npx, 600: npx, 700: npx, 800: "/Users/u/.local/bin/ccauth agy bridge"]
    let plan = SpeedUpPlanner.makePlan(before: before, after: after, arguments: args, seconds: 2,
                                       apps: [], residualGroups: [], now: now)
    #expect(plan.items.count == 1)
    let tool = plan.items[0]
    #expect(tool.kind == .orphanTool)
    #expect(tool.preselected)
    #expect(Set(tool.processes.keys) == [500, 501])
    #expect(tool.memoryBytes == 380 * mb)
}

@Test func automationBrowserWithLiveControllerIsNotTicked() {
    let nodes = [
        node(900, parent: 1, name: "devin", path: "/Applications/Devin.app/Contents/Resources/devin", memory: 100 * mb),
        node(901, parent: 900, name: "node", path: "/opt/homebrew/bin/node", memory: 40 * mb),
        node(902, parent: 901, name: "Google Chrome", path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", memory: 350 * mb)
    ]
    let (before, after) = snapshots(nodes)
    let args: [pid_t: String] = [902: "--enable-automation --remote-debugging-pipe", 901: "playwright-mcp"]
    let plan = SpeedUpPlanner.makePlan(before: before, after: after, arguments: args, seconds: 2,
                                       apps: [], residualGroups: [], now: now)
    #expect(plan.items.count == 1)
    #expect(plan.items[0].kind == .idleBrowser)
    #expect(plan.items[0].preselected == false)
}

@Test func interpreterBundlesAreNeverResidualApps() {
    #expect(!ProcessAnalyzerService.isResidualAppBundle(
        "/opt/homebrew/Cellar/python@3.14/3.14.4/Frameworks/Python.framework/Versions/3.14/Resources/Python.app"))
    #expect(!ProcessAnalyzerService.isResidualAppBundle(
        "/Library/Application Support/Adobe/CoreSyncExtension/Core Sync.app"))
    #expect(ProcessAnalyzerService.isResidualAppBundle("/Applications/Dropbox.app"))
}

@Test func responsibilityAndBundleSeedBridgesTerminalAndRemoteTmuxTrees() {
    let analyzer = ProcessAnalyzerService()
    let termNode = ProcessNode(
        pid: 690, ppid: 1, uid: 501, name: "Terminal",
        executablePath: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal",
        footprintBytes: 70 * mb, rootAppBundlePath: "/System/Applications/Utilities/Terminal.app"
    )
    // `login` (PID 62386, uid=0) is absent from user nodes; zsh bridges via responsiblePID = 690.
    let zshNode = ProcessNode(
        pid: 62424, ppid: 62386, uid: 501, name: "zsh",
        executablePath: "/bin/zsh", footprintBytes: 10 * mb, rootAppBundlePath: nil,
        responsiblePID: 690
    )
    let claudeNode = ProcessNode(
        pid: 62690, ppid: 62424, uid: 501, name: "2.1.332",
        executablePath: "/Users/u/.local/share/claude/versions/2.1.332",
        footprintBytes: 350 * mb, rootAppBundlePath: nil, responsiblePID: 690
    )
    let mcpNode = ProcessNode(
        pid: 63243, ppid: 62690, uid: 501, name: "node",
        executablePath: "/Users/u/.npm/_npx/abc/node_modules/.bin/playwright-mcp",
        footprintBytes: 320 * mb, rootAppBundlePath: nil, responsiblePID: 690
    )
    let clashNode = ProcessNode(
        pid: 691, ppid: 1, uid: 501, name: "clash-verge",
        executablePath: "/Applications/Clash Verge.app/Contents/MacOS/clash-verge",
        footprintBytes: 40 * mb, rootAppBundlePath: "/Applications/Clash Verge.app"
    )
    let webkitNode = ProcessNode(
        pid: 1241, ppid: 1, uid: 501, name: "com.apple.WebKit.WebContent",
        executablePath: "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent",
        footprintBytes: 380 * mb, rootAppBundlePath: nil, responsiblePID: 691
    )

    let nodes: [pid_t: ProcessNode] = [
        690: termNode, 62424: zshNode, 62690: claudeNode, 63243: mcpNode,
        691: clashNode, 1241: webkitNode
    ]
    let analysis = analyzer.analyzeCollectedNodes(
        nodes: nodes,
        candidateApps: [
            (pid: 690, bundleID: "com.apple.Terminal", bundlePath: "/System/Applications/Utilities/Terminal.app", isProtected: false),
            (pid: 691, bundleID: "io.github.clash-verge-rev.clash-verge-rev", bundlePath: "/Applications/Clash Verge.app", isProtected: true)
        ],
        argumentProvider: { _ in "" },
        now: now
    )

    #expect(analysis.metricsByAppPID[690]?.totalFootprintBytes == 750 * mb)
    #expect(analysis.metricsByAppPID[690]?.processCount == 4)
    #expect(analysis.metricsByAppPID[691]?.totalFootprintBytes == 420 * mb)
    // `playwright-mcp` owned by live `claude` must be protected, never flagged as bloated leak.
    #expect(analysis.reclaimableGroups.isEmpty)
}

@Test func essentialBloatReclaimsWeChatMiniProgramsAndInputMethodSettingsSafely() {
    let wechatMain = node(611, parent: 1, name: "WeChat", path: "/Applications/WeChat.app/Contents/MacOS/WeChat", memory: 800 * mb)
    let appEx = node(2661, parent: 611, name: "WeChatAppEx", path: "/Applications/WeChat.app/Contents/MacOS/WeChatAppEx.app/Contents/MacOS/WeChatAppEx", memory: 200 * mb)
    let appExGPU = node(2705, parent: 2661, name: "WeChatAppEx Helper (GPU)", path: "/Applications/WeChat.app/Contents/MacOS/WeChatAppEx.app/Contents/Frameworks/H.app/Contents/MacOS/H", memory: 650 * mb)
    let wetypeSettings = node(79940, parent: 1, name: "WeTypeSettings", path: "/Library/Input Methods/WeType.app/Contents/MacOS/WeTypeSettings.app/Contents/MacOS/WeTypeSettings", memory: 140 * mb)
    let claude = node(55617, parent: 50, name: "2.1.332", path: "/Users/u/.local/share/claude/versions/2.1.332", memory: 380 * mb)
    let stalledRsync = node(95784, parent: 1, name: "rsync", path: "/usr/bin/rsync", memory: 180 * mb, start: UInt64(now.timeIntervalSince1970) - 20 * 3600)

    let all = [wechatMain, appEx, appExGPU, wetypeSettings, claude, stalledRsync]
    let (before, after) = snapshots(all)
    let wechatItem = app(611, "微信", bundle: "/Applications/WeChat.app", tree: [611, 2661, 2705], memory: 1650 * mb)
    let wechatInput = SpeedUpAppInput(item: wechatItem, isEssential: true, isKept: false, isFrontmost: false, usedRecently: false)

    let plan = SpeedUpPlanner.makePlan(
        before: before,
        after: after,
        arguments: [55617: "claude --resume abc", 95784: "rsync -rt a6000:/data /Volumes/Disk"],
        seconds: 2,
        apps: [wechatInput],
        residualGroups: [],
        now: now
    )

    let bloatItems = plan.items.filter { $0.kind == .essentialBloat }
    #expect(bloatItems.count == 2)
    #expect(bloatItems.allSatisfy { $0.preselected })

    let stuckItems = plan.items.filter { $0.kind == .stuckTask }
    #expect(stuckItems.count == 1)
    #expect(stuckItems.first?.preselected == false)

    // Claude session is protected, never in items.
    #expect(!plan.items.contains(where: { $0.processes.keys.contains(55617) }))
    #expect(plan.protectedApps.contains(where: { $0.id == "agents:coding-cli" }))
}

@Test func systemDiagnosticsAlertsOnlyOnRealSpotlightBloatNotNormalBackupDiskWait() {
    let mount = ExternalMountInfo(
        mountPoint: "/Volumes/新加卷",
        deviceNode: "/dev/disk4s2",
        wholeDiskDevice: "/dev/disk4",
        fsType: "exfat",
        indexingDisabled: true
    )

    let bloatedTop = """
    Processes: 575 total, 4 running, 2 stuck, 569 sleeping, 3884 threads
    PID    PPID  UID STATE    MEM   CMPRS COMMAND
    555    1     0   sleeping 2471M 2441M mds_stores
    90828  1     0   stuck    2466M 2463M mdsync
    388    1     88  running  1387M 115M  WindowServer
    90511  1     0   stuck    62M   25M   UVFSService
    611    1     501 running  871M  393M  WeChat
    """
    let bloatedReport = SystemDiagnosticsService.parseTopOutput(bloatedTop, currentUID: 501, externalMounts: [mount])
    #expect(bloatedReport.hasSpotlightAnomaly)
    #expect(bloatedReport.hasAlert)
    #expect(bloatedReport.excludedExternalMounts == [mount])
    #expect(bloatedReport.spotlightBytes >= 4_900 * mb)
    #expect(bloatedReport.windowServerBytes >= 1_300 * mb)

    // Normal exFAT backup: UVFSService hits transient `stuck` disk-wait, Spotlight is small -> NO false alarm!
    let healthyBackupTop = """
    Processes: 520 total, 3 running, 1 stuck, 516 sleeping, 3400 threads
    PID    PPID  UID STATE    MEM   CMPRS COMMAND
    388    1     88  running  980M  80M   WindowServer
    555    1     0   sleeping 120M  40M   mds_stores
    90511  1     0   stuck    48M   10M   UVFSService
    25600  25151 501 sleeping 65M   0B    rsync
    """
    let healthyReport = SystemDiagnosticsService.parseTopOutput(healthyBackupTop, currentUID: 501, externalMounts: [mount])
    #expect(!healthyReport.hasSpotlightAnomaly)
    #expect(!healthyReport.hasAlert)
}

@Test func activeDiskIOAndPeriodicBackupLoopsAreNeverMisjudgedAsIdleOrStuck() {
    let oldStart = UInt64(now.timeIntervalSince1970) - 30 * 3600
    // 1. Periodic backup bash daemon running 30h, currently sleeping between rounds -> must NOT be flagged.
    let backupBash = node(25151, parent: 1, name: "bash", path: "/bin/bash", memory: 80 * mb, start: oldStart)
    // 2. Active rsync running 30h with 0 CPU in sample window, BUT writing bytes to disk -> must NOT be flagged.
    let activeRsyncBefore = ProcessNode(
        pid: 26000, ppid: 25151, uid: 501, name: "rsync", executablePath: "/opt/homebrew/bin/rsync",
        footprintBytes: 90 * mb, rootAppBundlePath: nil, cpuNanos: 0, diskIOBytes: 10 * mb, startSeconds: oldStart
    )
    var activeRsyncAfter = activeRsyncBefore
    activeRsyncAfter.diskIOBytes = 14 * mb // +4 MB disk I/O during 2s sample!

    // 3. GUI app doing 0 CPU but saving/syncing 1 MB to disk -> must be protected as "正在读写磁盘".
    let syncAppBefore = ProcessNode(
        pid: 7000, ppid: 1, uid: 501, name: "Archiver", executablePath: "/Applications/Archiver.app/Contents/MacOS/Archiver",
        footprintBytes: 500 * mb, rootAppBundlePath: "/Applications/Archiver.app", cpuNanos: 0, diskIOBytes: 1 * mb, startSeconds: oldStart
    )
    var syncAppAfter = syncAppBefore
    syncAppAfter.diskIOBytes = 2 * mb

    let before: [pid_t: ProcessNode] = [25151: backupBash, 26000: activeRsyncBefore, 7000: syncAppBefore]
    let after: [pid_t: ProcessNode] = [25151: backupBash, 26000: activeRsyncAfter, 7000: syncAppAfter]
    let archiver = app(7000, "Archiver", bundle: "/Applications/Archiver.app", tree: [7000], memory: 500 * mb)

    let plan = SpeedUpPlanner.makePlan(
        before: before,
        after: after,
        arguments: [25151: "bash ops/backup/incremental_backup.sh", 26000: "rsync -rt cpu:/data /Volumes/Disk"],
        seconds: 2,
        apps: [input(archiver)],
        residualGroups: [],
        now: now
    )

    #expect(plan.items.isEmpty)
    #expect(plan.protectedApps.first(where: { $0.name == "Archiver" })?.reason == "正在读写磁盘")
}

@Test func senseVoiceVADParsingRoleMergingAndMeetingProtection() {
    let rawInterviewer = """
    Creating recognizer ...
    0.742 -- 5.568: 请先简单介绍一下你在数据清洗和 Transformer 方面的项目经历。
    62.100 -- 66.800: 这里为什么选择了 KV Cache 优化？
    """
    let rawCandidate = """
    6.200 -- 10.100: 好的，我最近主要在做 TabFM 表格基础模型的数据治理。
    11.500 -- 18.400: 针对脏数据我们设计了自适应权重。
    """

    let iItems = InterviewTranscriptService.parseSherpaVADOutput(rawInterviewer, speaker: "面试官")
    let cItems = InterviewTranscriptService.parseSherpaVADOutput(rawCandidate, speaker: "我")
    #expect(iItems.count == 2)
    #expect(cItems.count == 2)

    let merged = InterviewTranscriptService.mergeAndSortUtterances(iItems + cItems)
    #expect(merged.count == 3) // two consecutive candidate segments within 6s are merged cleanly
    #expect(merged[0].speaker == "面试官")
    #expect(merged[1].speaker == "我")
    #expect(merged[1].text.contains("TabFM"))
    #expect(merged[1].text.contains("自适应权重"))
    #expect(merged[2].speaker == "面试官")

    let md = InterviewTranscriptService.formatMarkdown(
        utterances: merged,
        videoURL: URL(fileURLWithPath: "/tmp/interview.mov"),
        durationSeconds: 185,
        generatedAt: now
    )
    #expect(md.contains("**[00:00] 面试官**"))
    #expect(md.contains("**[01:02] 面试官**"))

    #expect(EssentialAppPolicy.isMeetingApp(
        name: "钉钉",
        bundleIdentifier: "com.alibaba.DingTalkMac",
        bundlePath: "/Applications/DingTalk.app"
    ))
    #expect(EssentialAppPolicy.isMeetingApp(
        name: "腾讯会议",
        bundleIdentifier: "com.tencent.meeting",
        bundlePath: "/Applications/TencentMeeting.app"
    ))
}

@Test func autoRoundArchivingAndTestFolderIsolation() throws {
    #expect(InterviewRecorderService.testSubfolderName == "测试")

    let fm = FileManager.default
    let tempRoot = fm.temporaryDirectory.appendingPathComponent("CleanQuitTest_\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: tempRoot) }
    try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)

    // 1. Fresh company folder "小米面试" -> auto-starts at "小米一面"
    let r1 = InterviewRecorderService.resolveFormalSessionDirectory(
        baseDir: tempRoot,
        customFolderName: "小米面试",
        now: now
    )
    #expect(r1.folderLabel == "小米面试")
    #expect(r1.filePrefix == "小米一面")
    #expect(r1.autoRoundLabel == "一面")

    try fm.createDirectory(at: r1.folderURL, withIntermediateDirectories: true)
    let v1 = r1.folderURL.appendingPathComponent("小米一面_2026-12-09_15-00-00.mov")
    try Data("v1".utf8).write(to: v1)

    // 2. Second interview in "小米面试" -> auto-increments to "小米二面"
    let r2 = InterviewRecorderService.resolveFormalSessionDirectory(
        baseDir: tempRoot,
        customFolderName: "小米面试",
        now: now
    )
    #expect(r2.filePrefix == "小米二面")
    #expect(r2.autoRoundLabel == "二面")

    let v2 = r1.folderURL.appendingPathComponent("小米二面_2026-12-10_15-00-00.mov")
    try Data("v2".utf8).write(to: v2)

    // 3. Even if round 1 video is deleted, highest existing round ("二面") prevents collision -> "小米三面"
    try fm.removeItem(at: v1)
    let r3 = InterviewRecorderService.resolveFormalSessionDirectory(
        baseDir: tempRoot,
        customFolderName: "小米面试",
        now: now
    )
    #expect(r3.filePrefix == "小米三面")

    // 4. Custom round override ("HR面" -> "小米HR面", "小米加面" -> "小米加面")
    let rHR = InterviewRecorderService.resolveFormalSessionDirectory(
        baseDir: tempRoot,
        customFolderName: "小米面试",
        customRoundName: "HR面",
        now: now
    )
    #expect(rHR.filePrefix == "小米HR面")

    // 5. Legacy test migration + formal list isolation from "测试" directory
    let legacyTest = tempRoot.appendingPathComponent("权限试录_2026-12-08_13-46-23.mov")
    try Data("test".utf8).write(to: legacyTest)
    InterviewRecorderService.migrateLegacyTestRecordingsIfNeeded(baseDir: tempRoot)

    #expect(!fm.fileExists(atPath: legacyTest.path))
    #expect(fm.fileExists(atPath: tempRoot.appendingPathComponent("测试/权限试录_2026-12-08_13-46-23.mov").path))

    let formalItems = InterviewRecorderService.collectFormalRecordings(in: tempRoot, limit: 10)
    #expect(formalItems.count == 1)
    #expect(formalItems.first?.displayName == "小米二面_2026-12-10_15-00-00")
    #expect(formalItems.first?.folderName == "小米面试")
}

@Test func quickScreenshotArchivingHotkeysAndMarkdownSnapshots() {
    #expect(HotkeyCombo.defaultCleanup.displayString == "⌥⌘K")
    #expect(HotkeyCombo.defaultAreaScreenshot.displayString == "⌥⌘A")
    #expect(HotkeyCombo.defaultFullScreenshot.displayString == "⌥⌘S")
    #expect(QuickScreenshotMode.interactiveArea.screencaptureFlags(displayIndex: 1) == ["-i", "-x"])
    #expect(QuickScreenshotMode.silentFullScreen.screencaptureFlags(displayIndex: 2) == ["-D", "2", "-x"])

    let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("CQShot_\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    // 1. Standalone quick screenshot -> archives under <大目录>/截图/<自动轮次>_框选_<timestamp>.png
    let standalone = InterviewRecorderService.resolveScreenshotOutputURL(
        baseDir: tempRoot,
        customFolderName: "小米面试",
        mode: .interactiveArea,
        now: now
    )
    #expect(standalone.folderLabel == "小米面试")
    #expect(standalone.screenshotsDir.path.hasSuffix("/小米面试/截图"))
    #expect(standalone.fileURL.lastPathComponent.hasPrefix("小米一面_框选_"))
    #expect(standalone.fileURL.pathExtension == "png")

    // 2. Active-recording silent snapshot -> tags exact elapsed recording timestamp (04m18s)
    let activeDir = tempRoot.appendingPathComponent("蚂蚁面试", isDirectory: true)
    let inSession = InterviewRecorderService.resolveScreenshotOutputURL(
        baseDir: tempRoot,
        customFolderName: "蚂蚁面试",
        activeSessionDir: activeDir,
        activePrefix: "蚂蚁三面",
        elapsedSeconds: 258,
        mode: .silentFullScreen,
        now: now
    )
    #expect(inSession.fileURL.lastPathComponent.hasPrefix("蚂蚁三面_04m18s_快拍_"))

    // 3. Markdown transcript embeds relative links to screenshots captured during the interview
    let videoURL = activeDir.appendingPathComponent("蚂蚁三面_2026-12-08_15-00-00.mov")
    let md = InterviewTranscriptService.formatMarkdown(
        utterances: [TranscriptUtterance(startSeconds: 260, speaker: "面试官", text: "请看这张架构图里的分布式事务链路。")],
        videoURL: videoURL,
        durationSeconds: 1800,
        snapshots: [
            CapturedInterviewSnapshot(elapsedSeconds: 258, modeLabel: "静默快拍", fileURL: inSession.fileURL)
        ],
        generatedAt: now
    )
    #expect(md.contains("## 面试快捷截图 (1)"))
    #expect(md.contains("**[04:18] 静默快拍**"))
    #expect(md.contains("(截图/蚂蚁三面_04m18s_快拍_"))
}

@MainActor
@Test func renderDocumentationScreenshotsIfRequested() throws {
    guard ProcessInfo.processInfo.environment["CLEANQUIT_RENDER_DOCS"] == "1" else { return }

    let suiteName = "io.github.cleanquit.docshots.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let recorder = InterviewRecorderService(defaults: defaults, startTimers: false)
    recorder.screenPermissionGranted = true
    recorder.micPermissionGranted = true
    recorder.speechPermissionGranted = true
    recorder.hasSenseVoiceReady = true
    recorder.qualityPreset = .interviewEco
    recorder.captureSystemAudio = true
    recorder.captureMicrophone = true
    recorder.autoTranscribeOnStop = true
    recorder.sessionFolderName = "小米面试"
    recorder.customRoundName = ""
    recorder.areaHotkeyDisplay = "⌥⌘A"
    recorder.fullHotkeyDisplay = "⌥⌘S"
    recorder.scheduleConfig = RecordingScheduleConfig(
        isEnabled: true,
        targetDate: Date().addingTimeInterval(2 * 3600 + 18 * 60),
        autoStopMinutes: 90
    )
    recorder.scheduleCountdownText = "距自动开录还有 2 小时 18 分"
    recorder.recentRecordings = [
        RecordedInterviewItem(
            videoURL: URL(fileURLWithPath: "/tmp/蚂蚁面试/蚂蚁二面_2026-12-08_14-00-00.mov"),
            rolesAudioURL: URL(fileURLWithPath: "/tmp/蚂蚁面试/.tracks/蚂蚁二面.roles.m4a"),
            transcriptURL: URL(fileURLWithPath: "/tmp/蚂蚁面试/蚂蚁二面_2026-12-08_14-00-00.md"),
            folderName: "蚂蚁面试",
            createdAt: now,
            fileSizeBytes: 242 * mb
        ),
        RecordedInterviewItem(
            videoURL: URL(fileURLWithPath: "/tmp/蚂蚁面试/蚂蚁一面_2026-12-04_15-00-00.mov"),
            rolesAudioURL: URL(fileURLWithPath: "/tmp/蚂蚁面试/.tracks/蚂蚁一面.roles.m4a"),
            transcriptURL: URL(fileURLWithPath: "/tmp/蚂蚁面试/蚂蚁一面_2026-12-04_15-00-00.md"),
            folderName: "蚂蚁面试",
            createdAt: now.addingTimeInterval(-86400),
            fileSizeBytes: 298 * mb
        ),
        RecordedInterviewItem(
            videoURL: URL(fileURLWithPath: "/tmp/字节面试/字节一面_2026-12-02_15-00-00.mov"),
            rolesAudioURL: URL(fileURLWithPath: "/tmp/字节面试/.tracks/字节一面.roles.m4a"),
            transcriptURL: URL(fileURLWithPath: "/tmp/字节面试/字节一面_2026-12-02_15-00-00.md"),
            folderName: "字节面试",
            createdAt: now.addingTimeInterval(-172800),
            fileSizeBytes: 265 * mb
        )
    ]

    let vm = CleanerViewModel(recorder: recorder, defaults: defaults)
    let gb: UInt64 = 1024 * mb
    vm.memorySnapshot = SystemMemorySnapshot(
        totalBytes: 16 * gb,
        usedBytes: UInt64(13.8 * Double(gb)),
        appMemoryBytes: UInt64(6.4 * Double(gb)),
        wiredBytes: UInt64(2.9 * Double(gb)),
        compressedBytes: UInt64(4.5 * Double(gb)),
        swapUsedBytes: UInt64(3.2 * Double(gb)),
        swapTotalBytes: 6 * gb
    )
    vm.unassignedUserFootprintBytes = UInt64(1.8 * Double(gb))

    func appIcon(_ path: String, fallbackSymbol: String) -> NSImage {
        if FileManager.default.fileExists(atPath: path) {
            return NSWorkspace.shared.icon(forFile: path)
        }
        return NSImage(systemSymbolName: fallbackSymbol, accessibilityDescription: nil) ?? NSImage()
    }

    let demoApps: [AppItem] = [
        AppItem(pid: 101, name: "Visual Studio Code", bundleIdentifier: "com.microsoft.VSCode", bundlePath: "/Applications/Visual Studio Code.app", icon: appIcon("/Applications/Visual Studio Code.app", fallbackSymbol: "chevron.left.forwardslash.chevron.right"), memoryBytes: UInt64(4.2 * Double(gb)), processCount: 15, associatedPIDs: [101]),
        AppItem(pid: 102, name: "PyCharm", bundleIdentifier: "com.jetbrains.pycharm", bundlePath: "/Applications/PyCharm.app", icon: appIcon("/Applications/PyCharm.app", fallbackSymbol: "hammer.fill"), memoryBytes: UInt64(2.9 * Double(gb)), processCount: 11, associatedPIDs: [102]),
        AppItem(pid: 103, name: "Google Chrome", bundleIdentifier: "com.google.Chrome", bundlePath: "/Applications/Google Chrome.app", icon: appIcon("/Applications/Google Chrome.app", fallbackSymbol: "globe"), memoryBytes: 1180 * mb, processCount: 14, associatedPIDs: [103]),
        AppItem(pid: 104, name: "Preview", bundleIdentifier: "com.apple.Preview", bundlePath: "/System/Applications/Preview.app", icon: appIcon("/System/Applications/Preview.app", fallbackSymbol: "doc.richtext"), memoryBytes: 640 * mb, processCount: 3, associatedPIDs: [104]),
        AppItem(pid: 105, name: "微信", bundleIdentifier: "com.tencent.xinWeChat", bundlePath: "/Applications/WeChat.app", icon: appIcon("/Applications/WeChat.app", fallbackSymbol: "message.fill"), memoryBytes: 820 * mb, processCount: 5, associatedPIDs: [105]),
        AppItem(pid: 106, name: "钉钉", bundleIdentifier: "com.alibaba.DingTalkMac", bundlePath: "/Applications/DingTalk.app", icon: appIcon("/Applications/DingTalk.app", fallbackSymbol: "video.fill"), memoryBytes: 680 * mb, processCount: 6, associatedPIDs: [106]),
        AppItem(pid: 107, name: "Clash Verge", bundleIdentifier: "io.github.clash-verge-rev.clash-verge-rev", bundlePath: "/Applications/Clash Verge.app", icon: appIcon("/Applications/Clash Verge.app", fallbackSymbol: "network"), memoryBytes: 190 * mb, processCount: 3, associatedPIDs: [107])
    ]
    vm.runningApps = demoApps
    vm.cleanupMode = .keepSelected
    vm.keptAppKeys = ["com.jetbrains.pycharm", "com.google.Chrome"]
    vm.reclaimableGroups = [
        ReclaimableProcessGroup(
            id: "demo-headless",
            title: "无头浏览器自动化实例 (PID 94470)",
            subtitle: "包含 3 个关联进程，闲置时可安全回收",
            kind: .bloatedTool,
            pids: [94470],
            memoryBytes: 1450 * mb
        ),
        ReclaimableProcessGroup(
            id: "demo-bloat",
            title: "闲置小程序容器 (WeChatAppEx)",
            subtitle: "回收后不影响主软件登录与消息收发",
            kind: .essentialBloat,
            pids: [95100],
            memoryBytes: 520 * mb
        )
    ]
    vm.selectedReclaimableIDs = ["demo-headless", "demo-bloat"]

    let docsDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("docs/screenshots", isDirectory: true)
    try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)

    try renderPopoverCardPNG(
        rootView: MenuBarContentView(
            viewModel: vm,
            autoRefreshOnAppear: false,
            initialTab: .recorder
        ),
        to: docsDir.appendingPathComponent("interview-recorder.png")
    )
    try renderPopoverCardPNG(
        rootView: MenuBarContentView(
            viewModel: vm,
            autoRefreshOnAppear: false,
            initialTab: .cleaner,
            showDeepCleanDetails: true
        ),
        to: docsDir.appendingPathComponent("keep-mode-overview.png")
    )
}

import SwiftUI

@MainActor
private func renderPopoverCardPNG<V: View>(rootView: V, to outputURL: URL) throws {
    let card = ZStack {
        LinearGradient(
            colors: [
                Color(red: 0.93, green: 0.95, blue: 0.98),
                Color(red: 0.89, green: 0.92, blue: 0.96)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        rootView
            .background(Color(nsColor: .windowBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color.black.opacity(0.10), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.14), radius: 14, x: 0, y: 6)
            .padding(22)
    }
    .environment(\.colorScheme, .light)

    let hosting = NSHostingView(rootView: card)
    hosting.appearance = NSAppearance(named: .aqua)
    let fitting = hosting.fittingSize
    let size = NSSize(width: max(460, ceil(fitting.width)), height: max(300, ceil(fitting.height)))
    hosting.frame = NSRect(origin: .zero, size: size)
    hosting.layoutSubtreeIfNeeded()

    let scale: CGFloat = 2.0
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(size.width * scale),
        pixelsHigh: Int(size.height * scale),
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw NSError(domain: "DocShot", code: 1)
    }
    rep.size = size
    hosting.cacheDisplay(in: hosting.bounds, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "DocShot", code: 2)
    }
    try png.write(to: outputURL, options: .atomic)
}
