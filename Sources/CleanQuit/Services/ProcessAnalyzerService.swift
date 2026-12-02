import Darwin
import Foundation

enum ReclaimableKind: String, Codable, Equatable {
    case orphanHelper
    case essentialBloat
    case bloatedTool

    var badgeText: String {
        switch self {
        case .orphanHelper:
            return "退出残留"
        case .essentialBloat:
            return "常驻瘦身"
        case .bloatedTool:
            return "膨胀子进程"
        }
    }

    var defaultAutoSelected: Bool {
        switch self {
        case .orphanHelper, .essentialBloat:
            return true
        case .bloatedTool:
            return false
        }
    }
}

struct ReclaimableProcessGroup: Identifiable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let kind: ReclaimableKind
    let pids: [pid_t]
    let memoryBytes: UInt64

    var formattedMemory: String {
        MemoryFormatter.string(fromBytes: memoryBytes)
    }
}

struct AppProcessMetrics: Equatable {
    let totalFootprintBytes: UInt64
    let processCount: Int
    let associatedPIDs: Set<pid_t>
}

struct ProcessNode {
    let pid: pid_t
    let ppid: pid_t
    let uid: uid_t
    let name: String
    let executablePath: String
    let footprintBytes: UInt64
    let rootAppBundlePath: String?
    /// User plus system CPU time used so far, in nanoseconds.
    var cpuNanos: UInt64 = 0
    /// Cumulative disk bytes read + written reported by kernel rusage.
    var diskIOBytes: UInt64 = 0
    /// Process start time, seconds since 1970.
    var startSeconds: UInt64 = 0
    /// Darwin responsibility owner PID (bridges across setuid `login` and XPC services).
    var responsiblePID: pid_t = 0
}

struct ProcessSnapshotAnalysis {
    let metricsByAppPID: [pid_t: AppProcessMetrics]
    let childSponsoredAppPIDs: Set<pid_t>
    let reclaimableGroups: [ReclaimableProcessGroup]
    let allUserNodes: [pid_t: ProcessNode]
    /// Total footprint of user-owned background processes not inside any GUI app tree (e.g. standalone daemons, postgres, rsync).
    let unassignedUserFootprintBytes: UInt64
}

final class ProcessAnalyzerService {
    private static let pathBufferSize = 4096
    static let idleAgentMinimumAge: TimeInterval = 30 * 60
    static let recentChildActivityWindow: TimeInterval = 15 * 60

    private typealias ResponsibilityFunc = @convention(c) (pid_t) -> pid_t
    private static let responsibilityResolver: ResponsibilityFunc? = {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let sym = dlsym(rtldDefault, "responsibility_get_pid_responsible_for_pid") else {
            return nil
        }
        return unsafeBitCast(sym, to: ResponsibilityFunc.self)
    }()

    static func responsiblePID(of pid: pid_t) -> pid_t {
        guard pid > 0, let resolver = responsibilityResolver else { return 0 }
        let resolved = resolver(pid)
        return resolved > 0 ? resolved : 0
    }

    private let protectedProcessNames: Set<String> = [
        "launchd", "loginwindow", "WindowServer", "Dock", "Finder", "SystemUIServer",
        "ControlCenter", "NotificationCenter", "UserEventAgent", "cfprefsd", "distnoted",
        "ssh-agent", "ssh", "gpg-agent", "tmux", "uuyc-mux", "zsh", "bash", "fish",
        "claude", "codex", "CleanQuit", "verge-mihomo", "clash-verge", "clash-verge-service", "Tailscale"
    ]

    func analyzeProcesses(
        candidateApps: [(pid: pid_t, bundleID: String?, bundlePath: String?, isProtected: Bool)],
        frontmostPID: pid_t? = nil,
        now: Date = Date()
    ) -> ProcessSnapshotAnalysis {
        let currentUID = getuid()
        let nodes = collectUserProcessNodes(uid: currentUID)
        return analyzeCollectedNodes(
            nodes: nodes,
            candidateApps: candidateApps,
            frontmostPID: frontmostPID,
            argumentProvider: { Self.arguments(of: $0) },
            now: now
        )
    }

    func analyzeCollectedNodes(
        nodes: [pid_t: ProcessNode],
        candidateApps: [(pid: pid_t, bundleID: String?, bundlePath: String?, isProtected: Bool)],
        frontmostPID: pid_t? = nil,
        argumentProvider: (pid_t) -> String = { ProcessAnalyzerService.arguments(of: $0) },
        now: Date = Date()
    ) -> ProcessSnapshotAnalysis {
        var childrenByPPID: [pid_t: [pid_t]] = [:]
        for node in nodes.values {
            childrenByPPID[node.ppid, default: []].append(node.pid)
        }

        let candidatePIDMap = Dictionary(uniqueKeysWithValues: candidateApps.map { ($0.pid, $0) })

        var childSponsoredAppPIDs: Set<pid_t> = []
        for app in candidateApps {
            var cursor = nodes[app.pid]?.ppid ?? 0
            var visited: Set<pid_t> = [app.pid]
            while cursor > 1, !visited.contains(cursor) {
                visited.insert(cursor)
                if let ancestorApp = candidatePIDMap[cursor],
                   ancestorApp.bundleID != app.bundleID {
                    childSponsoredAppPIDs.insert(app.pid)
                    break
                }
                cursor = nodes[cursor]?.ppid ?? 0
            }
        }

        let topLevelApps = candidateApps.filter { !childSponsoredAppPIDs.contains($0.pid) }
        let independentTopLevelPIDs = Set(topLevelApps.map(\.pid))

        // Map both main app PIDs and any daemonized helpers inside the same .app bundle back to the app's main PID.
        var seedOwnerAppPID: [pid_t: pid_t] = [:]
        for app in topLevelApps {
            seedOwnerAppPID[app.pid] = app.pid
            if let bundlePath = app.bundlePath, !bundlePath.isEmpty {
                for node in nodes.values where node.rootAppBundlePath == bundlePath {
                    if !independentTopLevelPIDs.contains(node.pid) || node.pid == app.pid {
                        seedOwnerAppPID[node.pid] = app.pid
                    }
                }
            }
        }

        var assignedPIDs: Set<pid_t> = []
        var metricsByAppPID: [pid_t: AppProcessMetrics] = [:]

        for app in topLevelApps {
            var treePIDs: Set<pid_t> = [app.pid]
            var queue: [pid_t] = [app.pid]

            if let bundlePath = app.bundlePath, !bundlePath.isEmpty {
                for node in nodes.values where node.rootAppBundlePath == bundlePath {
                    if independentTopLevelPIDs.contains(node.pid) && node.pid != app.pid {
                        continue
                    }
                    if treePIDs.insert(node.pid).inserted {
                        queue.append(node.pid)
                    }
                }
            }

            // Bridge across setuid `login` (Terminal.app -> login[uid=0] -> zsh) and XPC services (WebKit, VTEncoder).
            for node in nodes.values where node.responsiblePID > 1 {
                if independentTopLevelPIDs.contains(node.pid) && node.pid != app.pid {
                    continue
                }
                if seedOwnerAppPID[node.responsiblePID] == app.pid {
                    if treePIDs.insert(node.pid).inserted {
                        queue.append(node.pid)
                    }
                }
            }

            while let current = queue.popLast() {
                if let children = childrenByPPID[current] {
                    for child in children where !treePIDs.contains(child) {
                        if independentTopLevelPIDs.contains(child) {
                            continue
                        }
                        treePIDs.insert(child)
                        queue.append(child)
                    }
                }
            }

            assignedPIDs.formUnion(treePIDs)
            let footprint = treePIDs.reduce(UInt64(0)) { partial, pid in
                partial + (nodes[pid]?.footprintBytes ?? 0)
            }
            metricsByAppPID[app.pid] = AppProcessMetrics(
                totalFootprintBytes: footprint,
                processCount: treePIDs.count,
                associatedPIDs: treePIDs
            )
        }

        let activeBundlePaths = Set(topLevelApps.compactMap(\.bundlePath))
        let frontmostBundlePath: String? = frontmostPID.flatMap { fpid in
            topLevelApps.first(where: { $0.pid == fpid })?.bundlePath ?? nodes[fpid]?.rootAppBundlePath
        }

        let reclaimable = detectReclaimableGroups(
            nodes: nodes,
            childrenByPPID: childrenByPPID,
            assignedPIDs: assignedPIDs,
            activeBundlePaths: activeBundlePaths,
            frontmostPID: frontmostPID,
            frontmostBundlePath: frontmostBundlePath,
            argumentProvider: argumentProvider,
            now: now
        )

        let unassignedBytes = nodes.values.reduce(UInt64(0)) { sum, node in
            assignedPIDs.contains(node.pid) ? sum : (sum + node.footprintBytes)
        }

        return ProcessSnapshotAnalysis(
            metricsByAppPID: metricsByAppPID,
            childSponsoredAppPIDs: childSponsoredAppPIDs,
            reclaimableGroups: reclaimable,
            allUserNodes: nodes,
            unassignedUserFootprintBytes: unassignedBytes
        )
    }

    func terminatePIDs(_ pids: [pid_t], force: Bool) -> Int {
        let selfPID = getpid()
        var terminated = 0
        let sig = force ? SIGKILL : SIGTERM

        for pid in Set(pids) where pid > 1 && pid != selfPID {
            if kill(pid, 0) != 0 {
                terminated += 1
                continue
            }
            if kill(pid, sig) == 0 {
                terminated += 1
            }
        }
        return terminated
    }

    func cleanupResidualProcesses(
        appPIDs: Set<pid_t>,
        bundlePaths: Set<String>,
        associatedPIDs: Set<pid_t>,
        force: Bool
    ) -> Int {
        let selfPID = getpid()
        let nodes = collectUserProcessNodes(uid: getuid())
        var targets: Set<pid_t> = []

        for pid in associatedPIDs where !appPIDs.contains(pid) && pid > 1 && pid != selfPID {
            guard let node = nodes[pid] else { continue }
            if protectedProcessNames.contains(node.name) || Self.isCodingAgentCandidate(node) { continue }
            if isSystemOrProtectedPath(node.executablePath) && !appPIDs.contains(node.responsiblePID) {
                continue
            }
            if node.ppid == 1 || (node.rootAppBundlePath != nil && bundlePaths.contains(node.rootAppBundlePath!)) {
                targets.insert(pid)
            }
        }

        for node in nodes.values where !appPIDs.contains(node.pid) && node.pid != selfPID {
            if protectedProcessNames.contains(node.name) || Self.isCodingAgentCandidate(node) { continue }
            if let rootBundle = node.rootAppBundlePath, bundlePaths.contains(rootBundle) {
                targets.insert(node.pid)
            }
        }

        guard !targets.isEmpty else { return 0 }
        return terminatePIDs(Array(targets), force: force)
    }

    /// Command line of a process (arguments after the executable path), or "" when unreadable.
    static func arguments(of pid: pid_t) -> String {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return "" }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return "" }
        let argc = Int(buffer.withUnsafeBytes { $0.load(as: Int32.self) })
        var index = MemoryLayout<Int32>.size
        while index < size && buffer[index] != 0 { index += 1 }   // executable path
        while index < size && buffer[index] == 0 { index += 1 }
        var args: [String] = []
        var start = index
        while index < size && args.count < argc {
            if buffer[index] == 0 {
                args.append(String(decoding: buffer[start..<index], as: UTF8.self))
                start = index + 1
            }
            index += 1
        }
        return args.joined(separator: " ")
    }

    func activeExecutablePaths() -> [String] {
        collectUserProcessNodes(uid: getuid()).values.map(\.executablePath).filter { !$0.isEmpty }
    }

    // MARK: - Smart Auxiliary Bloat & Idle Coding Agent Classifiers

    static func isDetachableWeChatMiniProgramRoot(_ node: ProcessNode, allNodes: [pid_t: ProcessNode]) -> Bool {
        guard node.executablePath.contains("/WeChatAppEx.app/Contents/MacOS/WeChatAppEx") else {
            return false
        }
        if let parent = allNodes[node.ppid], parent.executablePath.contains("/WeChatAppEx.app/") {
            return false
        }
        return true
    }

    static func isDetachableInputMethodSettingsRoot(_ node: ProcessNode, allNodes: [pid_t: ProcessNode]) -> Bool {
        let path = node.executablePath
        guard path.contains("/Input Methods/"),
              path.contains("Settings.app/Contents/MacOS/") else {
            return false
        }
        if let parent = allNodes[node.ppid], parent.executablePath.contains("Settings.app/") {
            return false
        }
        return true
    }

    static func isCodingAgentCandidate(_ node: ProcessNode) -> Bool {
        let lowerName = node.name.lowercased()
        let lowerPath = node.executablePath.lowercased()
        if lowerPath.contains("/.local/share/claude/versions/") || lowerPath.contains("/claude-code/") {
            return true
        }
        if ["claude", "codex", "aider", "opencode"].contains(lowerName) {
            return true
        }
        if lowerName == "node" && (lowerPath.contains("claude") || lowerPath.contains("codex")) {
            return true
        }
        return false
    }

    static func isInteractiveCodingAgent(node: ProcessNode, arguments: String, allNodes: [pid_t: ProcessNode]) -> Bool {
        guard isCodingAgentCandidate(node) else { return false }
        let lowerArgs = arguments.lowercased()
        let lowerPath = node.executablePath.lowercased()
        // Exclude proxy daemons and non-interactive batch invocations.
        if lowerPath.contains("wiretap") || lowerArgs.contains("wiretap") || lowerArgs.contains("app-server") {
            return false
        }
        let tokens = Set(arguments.split(separator: " ").map(String.init))
        if tokens.contains("-p") || tokens.contains("--print") || tokens.contains("--prompt-file") || tokens.contains("acp") {
            return false
        }
        if let parent = allNodes[node.ppid], isCodingAgentCandidate(parent) {
            return false
        }
        return true
    }

    static func isMCPOrAutomationHelper(node: ProcessNode, arguments: String) -> Bool {
        let haystack = (node.executablePath + " " + arguments).lowercased()
        let keywords = [
            "mcp", "open-websearch", "playwright", "puppeteer",
            "chrome-devtools", "context7", "/.npm/_npx/", "uvx ",
            "--enable-automation", "--remote-debugging-pipe", "--remote-debugging-port"
        ]
        return keywords.contains { haystack.contains($0) }
    }

    /// Returns the name of an active non-MCP child task if the agent session is doing real work, or nil if idle.
    static func activeWorkChildOfAgent(
        agentPID: pid_t,
        childrenByPPID: [pid_t: [pid_t]],
        nodes: [pid_t: ProcessNode],
        argumentProvider: (pid_t) -> String,
        now: Date
    ) -> String? {
        var mcpCoveredPIDs: Set<pid_t> = [agentPID]
        let directChildren = childrenByPPID[agentPID] ?? []

        for childPID in directChildren {
            guard let childNode = nodes[childPID] else { continue }
            let childArgs = argumentProvider(childPID)
            if isMCPOrAutomationHelper(node: childNode, arguments: childArgs) {
                var stack = [childPID]
                while let cur = stack.popLast() {
                    if mcpCoveredPIDs.insert(cur).inserted {
                        stack.append(contentsOf: childrenByPPID[cur] ?? [])
                    }
                }
            }
        }

        // Check full subtree for either recent process creation or non-MCP work commands.
        var stack = directChildren
        var visited: Set<pid_t> = [agentPID]
        let nowSec = now.timeIntervalSince1970

        while let pid = stack.popLast() {
            guard visited.insert(pid).inserted, let node = nodes[pid] else { continue }
            let age = nowSec - Double(node.startSeconds)
            if node.startSeconds > 0 && age >= 0 && age < recentChildActivityWindow && !mcpCoveredPIDs.contains(pid) {
                return node.name
            }
            if !mcpCoveredPIDs.contains(pid) {
                // Prefer reporting the leaf command (e.g. `ssh` or `devin` rather than `/bin/zsh`).
                for grand in childrenByPPID[pid] ?? [] {
                    if let grandNode = nodes[grand], !["zsh", "bash", "sh"].contains(grandNode.name.lowercased()) {
                        return grandNode.name
                    }
                }
                return node.name
            }
            stack.append(contentsOf: childrenByPPID[pid] ?? [])
        }

        return nil
    }

    static func codingAgentDisplayInfo(
        node: ProcessNode,
        arguments: String,
        allNodes: [pid_t: ProcessNode]
    ) -> (agentLabel: String, workspaceHint: String?, hostHint: String) {
        let lower = (node.executablePath + " " + arguments).lowercased()
        let agentLabel: String
        if lower.contains("claude") {
            agentLabel = "Claude CLI"
        } else if lower.contains("codex") {
            agentLabel = "Codex CLI"
        } else if lower.contains("aider") {
            agentLabel = "Aider"
        } else if lower.contains("opencode") {
            agentLabel = "OpenCode"
        } else {
            agentLabel = node.name
        }

        let parts = arguments.split(separator: " ").map(String.init)
        var workspaceHint: String?
        if let idx = parts.firstIndex(of: "--add-dir"), idx + 1 < parts.count {
            workspaceHint = URL(fileURLWithPath: parts[idx + 1]).lastPathComponent
        } else if let pathToken = parts.first(where: { $0.hasPrefix("/Users/") || $0.contains("PycharmProjects/") }) {
            workspaceHint = URL(fileURLWithPath: pathToken).lastPathComponent
        }

        var hostHint = "后台终端"
        var cursor = node.ppid
        var seen: Set<pid_t> = [node.pid]
        while cursor > 1, seen.insert(cursor).inserted {
            if let anc = allNodes[cursor] {
                let ancLower = (anc.name + " " + anc.executablePath).lowercased()
                if ancLower.contains("uuremote") || ancLower.contains("uuyc-mux") {
                    hostHint = "UU远程后台终端"
                    break
                }
                if ancLower.contains("terminal.app") {
                    hostHint = "系统终端"
                    break
                }
                if ancLower.contains("iterm") {
                    hostHint = "iTerm2"
                    break
                }
                if ancLower.contains("tmux") {
                    hostHint = "tmux 会话"
                }
                cursor = anc.ppid
            } else {
                let resp = node.responsiblePID
                if let respNode = allNodes[resp] {
                    let respLower = (respNode.name + " " + respNode.executablePath).lowercased()
                    if respLower.contains("terminal.app") {
                        hostHint = "系统终端"
                    } else if respLower.contains("uuremote") {
                        hostHint = "UU远程后台终端"
                    }
                }
                break
            }
        }

        return (agentLabel, workspaceHint, hostHint)
    }

    private func detectReclaimableGroups(
        nodes: [pid_t: ProcessNode],
        childrenByPPID: [pid_t: [pid_t]],
        assignedPIDs: Set<pid_t>,
        activeBundlePaths: Set<String>,
        frontmostPID: pid_t?,
        frontmostBundlePath: String?,
        argumentProvider: (pid_t) -> String,
        now: Date
    ) -> [ReclaimableProcessGroup] {
        var groups: [ReclaimableProcessGroup] = []
        var orphanBuckets: [String: [ProcessNode]] = [:]
        var claimedPIDs: Set<pid_t> = []

        // 1. Detachable bloat inside Essential / Input Method apps (safe to reclaim without quitting the host app).
        for node in nodes.values where !claimedPIDs.contains(node.pid) {
            if Self.isDetachableWeChatMiniProgramRoot(node, allNodes: nodes) {
                if frontmostBundlePath == "/Applications/WeChat.app" || frontmostPID == node.pid {
                    continue
                }
                var tree = collectSubtree(root: node.pid, childrenByPPID: childrenByPPID)
                for other in nodes.values where other.executablePath.contains("/WeChatAppEx.app/") {
                    tree.insert(other.pid)
                }
                let bytes = tree.reduce(UInt64(0)) { $0 + (nodes[$1]?.footprintBytes ?? 0) }
                guard bytes >= 40 * 1_048_576 else { continue }
                claimedPIDs.formUnion(tree)
                groups.append(
                    ReclaimableProcessGroup(
                        id: "essential-bloat:wechat-appex",
                        title: "微信小程序与内置网页引擎缓存",
                        subtitle: "\(tree.count) 个 Chromium 子进程，清理不退微信、不掉线",
                        kind: .essentialBloat,
                        pids: Array(tree),
                        memoryBytes: bytes
                    )
                )
            } else if Self.isDetachableInputMethodSettingsRoot(node, allNodes: nodes) {
                guard frontmostPID != node.pid else { continue }
                let tree = collectSubtree(root: node.pid, childrenByPPID: childrenByPPID)
                let bytes = tree.reduce(UInt64(0)) { $0 + (nodes[$1]?.footprintBytes ?? 0) }
                guard bytes >= 15 * 1_048_576 else { continue }
                claimedPIDs.formUnion(tree)
                let titlePrefix = node.executablePath.lowercased().contains("wetype") ? "微信输入法" : "输入法"
                groups.append(
                    ReclaimableProcessGroup(
                        id: "essential-bloat:im-settings:\(node.pid)",
                        title: "\(titlePrefix)设置面板后台残留",
                        subtitle: "关闭设置后仍驻留内存，清理不影响正常打字",
                        kind: .essentialBloat,
                        pids: Array(tree),
                        memoryBytes: bytes
                    )
                )
            }
        }

        // 2. Services left behind by apps that have already quit.
        for node in nodes.values where !assignedPIDs.contains(node.pid) && !claimedPIDs.contains(node.pid) {
            if isSystemOrProtectedPath(node.executablePath) || protectedProcessNames.contains(node.name) {
                continue
            }
            if node.executablePath.contains(".appex/") {
                continue
            }
            if let rootBundle = node.rootAppBundlePath, !activeBundlePaths.contains(rootBundle),
               Self.isResidualAppBundle(rootBundle) {
                orphanBuckets[rootBundle, default: []].append(node)
            }
        }

        for (bundlePath, bucket) in orphanBuckets {
            let totalBytes = bucket.reduce(UInt64(0)) { $0 + $1.footprintBytes }
            guard totalBytes >= 2 * 1_048_576 else { continue }
            let appName = URL(fileURLWithPath: bundlePath).deletingPathExtension().lastPathComponent
            if EssentialAppPolicy.matchesEssentialKeyword(name: appName, bundleIdentifier: nil, path: bundlePath) {
                continue
            }
            let pids = bucket.map(\.pid)
            claimedPIDs.formUnion(pids)
            groups.append(
                ReclaimableProcessGroup(
                    id: "orphan:\(bundlePath)",
                    title: "\(appName) 后台残留服务",
                    subtitle: "\(bucket.count) 个已退出应用的遗留进程",
                    kind: .orphanHelper,
                    pids: pids,
                    memoryBytes: totalBytes
                )
            )
        }

        // 3. Protect all live CLI coding agent subtrees (`claude`, `codex`, etc.) and their MCP children from being flagged as leaks.
        for node in nodes.values where Self.isCodingAgentCandidate(node) {
            let subtree = collectSubtree(root: node.pid, childrenByPPID: childrenByPPID)
            claimedPIDs.formUnion(subtree)
        }

        // 4. Bloated headless browser leaks outside claimed subtrees.
        let bloatedThreshold: UInt64 = 300 * 1_048_576
        for node in nodes.values where !claimedPIDs.contains(node.pid) {
            let lowerPath = node.executablePath.lowercased()
            let isHeadlessBrowserLeak = lowerPath.contains("playwright") || lowerPath.contains("puppeteer")
            guard isHeadlessBrowserLeak else { continue }

            let subtree = collectSubtree(root: node.pid, childrenByPPID: childrenByPPID).subtracting(claimedPIDs)
            let subtreeBytes = subtree.reduce(UInt64(0)) { $0 + (nodes[$1]?.footprintBytes ?? 0) }
            guard subtreeBytes >= bloatedThreshold else { continue }

            claimedPIDs.formUnion(subtree)
            groups.append(
                ReclaimableProcessGroup(
                    id: "bloated:\(node.pid)",
                    title: "无头浏览器自动化实例 (PID \(node.pid))",
                    subtitle: "包含 \(subtree.count) 个关联进程，闲置时可安全回收",
                    kind: .bloatedTool,
                    pids: Array(subtree),
                    memoryBytes: subtreeBytes
                )
            )
        }

        return groups.sorted {
            if $0.kind.defaultAutoSelected != $1.kind.defaultAutoSelected {
                return $0.kind.defaultAutoSelected
            }
            return $0.memoryBytes > $1.memoryBytes
        }
    }

    private func collectSubtree(root: pid_t, childrenByPPID: [pid_t: [pid_t]]) -> Set<pid_t> {
        var result: Set<pid_t> = [root]
        var stack: [pid_t] = [root]
        while let cur = stack.popLast() {
            for child in childrenByPPID[cur] ?? [] where !result.contains(child) {
                result.insert(child)
                stack.append(child)
            }
        }
        return result
    }

    private func isSystemOrProtectedPath(_ path: String) -> Bool {
        if path.isEmpty { return true }
        let prefixes = [
            "/System/",
            "/usr/",
            "/sbin/",
            "/bin/",
            "/Library/Apple/",
            "/Library/Input Methods/",
            "/Library/SystemExtensions/",
            "/Library/PrivilegedHelperTools/"
        ]
        if prefixes.contains(where: { path.hasPrefix($0) }) {
            return true
        }
        if path.contains("/Library/Input Methods/") {
            return true
        }
        return false
    }

    /// rusage CPU times are in Mach absolute time units on Apple silicon.
    private static let timebase: (numer: UInt64, denom: UInt64) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (UInt64(max(info.numer, 1)), UInt64(max(info.denom, 1)))
    }()

    func collectUserProcessNodes(uid: uid_t) -> [pid_t: ProcessNode] {
        let estimated = proc_listallpids(nil, 0)
        guard estimated > 0 else { return [:] }

        var pids = [pid_t](repeating: 0, count: Int(estimated) * 2)
        let bufferBytes = Int32(pids.count * MemoryLayout<pid_t>.size)
        let count = Int(proc_listallpids(&pids, bufferBytes))
        guard count > 0 else { return [:] }

        var nodes: [pid_t: ProcessNode] = [:]
        nodes.reserveCapacity(count)

        for idx in 0..<min(count, pids.count) {
            let pid = pids[idx]
            guard pid > 0 else { continue }

            var bsdInfo = proc_bsdinfo()
            let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, bsdSize) == bsdSize else {
                continue
            }
            guard bsdInfo.pbi_uid == uid else { continue }

            var pathBuffer = [CChar](repeating: 0, count: Self.pathBufferSize)
            let pathLen = proc_pidpath(pid, &pathBuffer, UInt32(Self.pathBufferSize))
            let execPath = pathLen > 0 ? String(cString: pathBuffer) : ""

            let procName: String = withUnsafePointer(to: bsdInfo.pbi_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN)) { cStr in
                    let name = String(cString: cStr)
                    if !name.isEmpty { return name }
                    return URL(fileURLWithPath: execPath).lastPathComponent
                }
            }

            var footprint: UInt64 = 0
            var cpuNanos: UInt64 = 0
            var diskIOBytes: UInt64 = 0
            var rusage = rusage_info_v4()
            let rusageStatus = withUnsafeMutablePointer(to: &rusage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rusagePtr in
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, rusagePtr)
                }
            }
            if rusageStatus == 0 {
                footprint = rusage.ri_phys_footprint
                let ticks = rusage.ri_user_time &+ rusage.ri_system_time
                cpuNanos = ticks.multipliedReportingOverflow(by: Self.timebase.numer).partialValue / Self.timebase.denom
                diskIOBytes = rusage.ri_diskio_bytesread &+ rusage.ri_diskio_byteswritten
            } else {
                var taskInfo = proc_taskinfo()
                let taskSize = Int32(MemoryLayout<proc_taskinfo>.size)
                if proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &taskInfo, taskSize) == taskSize {
                    footprint = taskInfo.pti_resident_size
                }
            }

            nodes[pid] = ProcessNode(
                pid: pid,
                ppid: Int32(bsdInfo.pbi_ppid),
                uid: bsdInfo.pbi_uid,
                name: procName,
                executablePath: execPath,
                footprintBytes: footprint,
                rootAppBundlePath: Self.extractRootAppBundlePath(from: execPath),
                cpuNanos: cpuNanos,
                diskIOBytes: diskIOBytes,
                startSeconds: UInt64(bsdInfo.pbi_start_tvsec),
                responsiblePID: Self.responsiblePID(of: pid)
            )
        }

        return nodes
    }

    /// Only apps installed in /Applications or ~/Applications can leave residual services.
    /// Interpreters and frameworks that ship as .app folders (Homebrew's Python.app, for example)
    /// run scripts and agents and are never treated as leftovers.
    static func isResidualAppBundle(_ bundlePath: String) -> Bool {
        AppCleanerService.isTopLevelThirdPartyAppBundle(bundlePath)
    }

    static func extractRootAppBundlePath(from executablePath: String) -> String? {
        guard let range = executablePath.range(of: ".app/") else { return nil }
        let rootPath = String(executablePath[..<range.upperBound].dropLast())
        if rootPath.hasPrefix("/System/Library/") {
            return nil
        }
        return rootPath
    }
}
