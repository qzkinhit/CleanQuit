import Darwin
import Foundation

struct ExternalMountInfo: Identifiable, Equatable, Hashable {
    let mountPoint: String
    let deviceNode: String
    let wholeDiskDevice: String
    let fsType: String
    var indexingDisabled: Bool = false

    var id: String { deviceNode }

    var displayName: String {
        URL(fileURLWithPath: mountPoint).lastPathComponent
    }

    var isUserSpaceVFS: Bool {
        let lower = fsType.lowercased()
        return lower == "exfat" || lower == "msdos" || lower == "ntfs" || lower == "ufsd_ntfs"
    }
}

struct SystemDaemonEntry: Identifiable, Equatable, Hashable {
    let pid: pid_t
    let uid: uid_t
    let state: String
    let footprintBytes: UInt64
    let compressedBytes: UInt64
    let command: String

    var id: pid_t { pid }

    var isStuck: Bool {
        state.lowercased() == "stuck"
    }
}

struct SystemDiagnosticsReport: Equatable {
    let spotlightBytes: UInt64
    let windowServerBytes: UInt64
    let nonUserSystemBytes: UInt64
    let stuckDaemons: [SystemDaemonEntry]
    let externalMounts: [ExternalMountInfo]

    static let spotlightWarningThreshold: UInt64 = 1_024 * 1_048_576 // 1 GB

    /// Only alert on real Spotlight memory bloat (>= 1 GB). Transient `stuck` (`U` disk-wait) states
    /// happen routinely during normal external HDD backups and must never raise false deadlock alarms.
    var hasSpotlightAnomaly: Bool {
        spotlightBytes >= Self.spotlightWarningThreshold
    }

    var unindexedExternalMounts: [ExternalMountInfo] {
        externalMounts.filter { !$0.indexingDisabled }
    }

    var excludedExternalMounts: [ExternalMountInfo] {
        externalMounts.filter(\.indexingDisabled)
    }

    var hasAlert: Bool {
        hasSpotlightAnomaly
    }
}

final class SystemDiagnosticsService: @unchecked Sendable {
    /// Non-blocking mount table inspection using `MNT_NOWAIT` so slow USB/exFAT volumes never stall CleanQuit.
    func collectExternalMounts() -> [ExternalMountInfo] {
        var mntBuf: UnsafeMutablePointer<statfs>?
        let count = Int(getmntinfo(&mntBuf, MNT_NOWAIT))
        guard let mntBuf, count > 0 else { return [] }

        var mounts: [ExternalMountInfo] = []
        for idx in 0..<count {
            let fs = mntBuf[idx]
            let mountOn = withUnsafePointer(to: fs.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            guard mountOn.hasPrefix("/Volumes/"), !mountOn.hasPrefix("/System/Volumes/") else {
                continue
            }
            let mountFrom = withUnsafePointer(to: fs.f_mntfromname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            let fsType = withUnsafePointer(to: fs.f_fstypename) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) }
            }
            let wholeDisk = Self.extractWholeDiskDevice(from: mountFrom)
            let disabled = Self.checkNeverIndexSentinelWithTimeout(mountPoint: mountOn, timeout: 1.0)
            mounts.append(
                ExternalMountInfo(
                    mountPoint: mountOn,
                    deviceNode: mountFrom,
                    wholeDiskDevice: wholeDisk,
                    fsType: fsType,
                    indexingDisabled: disabled
                )
            )
        }
        return mounts
    }

    private static func checkNeverIndexSentinelWithTimeout(mountPoint: String, timeout: TimeInterval) -> Bool {
        let sentinelPath = (mountPoint as NSString).appendingPathComponent(".metadata_never_index")
        let sem = DispatchSemaphore(value: 0)
        var exists = false
        DispatchQueue.global(qos: .utility).async {
            exists = access(sentinelPath, F_OK) == 0
            sem.signal()
        }
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            return false
        }
        return exists
    }

    /// Runs off the main thread; inspects root/system daemons via `/usr/bin/top` without prompting for root.
    func captureReport() -> SystemDiagnosticsReport {
        let mounts = collectExternalMounts()
        guard let output = runCommandWithTimeout(
            executable: "/usr/bin/top",
            arguments: ["-l", "1", "-s", "0", "-n", "350", "-o", "mem", "-stats", "pid,ppid,uid,state,mem,cmprs,command"],
            timeout: 4.5
        ) else {
            return SystemDiagnosticsReport(
                spotlightBytes: 0,
                windowServerBytes: 0,
                nonUserSystemBytes: 0,
                stuckDaemons: [],
                externalMounts: mounts
            )
        }
        return Self.parseTopOutput(output, currentUID: getuid(), externalMounts: mounts)
    }

    func disableSpotlightOnMount(_ mount: ExternalMountInfo) -> (success: Bool, message: String) {
        let sentinel = URL(fileURLWithPath: mount.mountPoint).appendingPathComponent(".metadata_never_index")
        try? Data().write(to: sentinel, options: .atomic)

        let escapedMount = mount.mountPoint.replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"/usr/bin/mdutil -i off \\\"\(escapedMount)\\\" 2>/dev/null; /usr/bin/killall -9 mds_stores mds mdsync 2>/dev/null || true\" with administrator privileges"
        guard let output = runCommandWithTimeout(
            executable: "/usr/bin/osascript",
            arguments: ["-e", script],
            timeout: 30.0
        ) else {
            return (false, "已写入免索引标记，但取消或超时了管理员授权")
        }
        if output.lowercased().contains("user canceled") || output.lowercased().contains("-128") {
            return (false, "已取消管理员授权")
        }
        return (true, "已禁止索引外置盘「\(mount.displayName)」（不断盘，不影响备份）并重启索引服务")
    }

    func restartSpotlightIndexing() -> (success: Bool, message: String) {
        let script = #"do shell script "/usr/bin/killall -9 mds_stores mds mdsync 2>/dev/null || true" with administrator privileges"#
        guard let output = runCommandWithTimeout(
            executable: "/usr/bin/osascript",
            arguments: ["-e", script],
            timeout: 30.0
        ) else {
            return (false, "已取消或超时，未重启 Spotlight 索引服务")
        }
        if output.lowercased().contains("user canceled") || output.lowercased().contains("-128") {
            return (false, "已取消管理员授权")
        }
        return (true, "已重启 Spotlight 索引守护进程")
    }

    static func extractWholeDiskDevice(from deviceNode: String) -> String {
        guard let range = deviceNode.range(of: #"^/dev/disk\d+"#, options: .regularExpression) else {
            return deviceNode
        }
        return String(deviceNode[range])
    }

    static func parseSizeToken(_ raw: String) -> UInt64 {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "+-*"))
        guard !trimmed.isEmpty else { return 0 }
        let last = trimmed.last!
        let multiplier: Double
        let numPart: String
        switch last {
        case "B":
            multiplier = 1
            numPart = String(trimmed.dropLast())
        case "K":
            multiplier = 1_024
            numPart = String(trimmed.dropLast())
        case "M":
            multiplier = 1_048_576
            numPart = String(trimmed.dropLast())
        case "G":
            multiplier = 1_073_741_824
            numPart = String(trimmed.dropLast())
        case "T":
            multiplier = 1_099_511_627_776
            numPart = String(trimmed.dropLast())
        default:
            multiplier = 1
            numPart = trimmed
        }
        guard let val = Double(numPart), val > 0 else { return 0 }
        return UInt64(val * multiplier)
    }

    static func parseTopOutput(
        _ text: String,
        currentUID: uid_t,
        externalMounts: [ExternalMountInfo]
    ) -> SystemDiagnosticsReport {
        var inTable = false
        var spotlightBytes: UInt64 = 0
        var windowServerBytes: UInt64 = 0
        var nonUserBytes: UInt64 = 0
        var stuckDaemons: [SystemDaemonEntry] = []

        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("PID ") {
                inTable = true
                continue
            }
            guard inTable, !trimmed.isEmpty else { continue }

            let parts = trimmed.split(maxSplits: 6, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            guard parts.count >= 7,
                  let pid = pid_t(parts[0]),
                  let uid = uid_t(parts[2]) else {
                continue
            }
            let state = String(parts[3])
            let memBytes = parseSizeToken(String(parts[4]))
            let cmprsBytes = parseSizeToken(String(parts[5]))
            let cmd = String(parts[6]).trimmingCharacters(in: .whitespaces)
            let lowerCmd = cmd.lowercased()

            let entry = SystemDaemonEntry(
                pid: pid,
                uid: uid,
                state: state,
                footprintBytes: memBytes,
                compressedBytes: cmprsBytes,
                command: cmd
            )

            if uid != currentUID {
                nonUserBytes += memBytes
            }
            if lowerCmd == "mds" || lowerCmd.hasPrefix("mds_") || lowerCmd.hasPrefix("mdsync") || lowerCmd.hasPrefix("mdworker") {
                spotlightBytes += memBytes
            } else if lowerCmd.hasPrefix("windowserver") {
                windowServerBytes += memBytes
            }

            if entry.isStuck {
                stuckDaemons.append(entry)
            }
        }

        return SystemDiagnosticsReport(
            spotlightBytes: spotlightBytes,
            windowServerBytes: windowServerBytes,
            nonUserSystemBytes: nonUserBytes,
            stuckDaemons: stuckDaemons,
            externalMounts: externalMounts
        )
    }

    private func runCommandWithTimeout(executable: String, arguments: [String], timeout: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let semaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            semaphore.signal()
        }

        do {
            try process.run()
        } catch {
            return nil
        }

        var collectedOut = Data()
        var collectedErr = Data()
        let readGroup = DispatchGroup()

        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            collectedOut = outPipe.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            collectedErr = errPipe.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }

        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            return nil
        }
        _ = readGroup.wait(timeout: .now() + 1.0)
        let combined = collectedOut + collectedErr
        return String(data: combined, encoding: .utf8)
    }
}
