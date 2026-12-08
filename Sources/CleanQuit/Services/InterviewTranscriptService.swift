import AVFoundation
import Foundation
@preconcurrency import Speech

struct TranscriptUtterance: Equatable {
    let startSeconds: Double
    let speaker: String
    let text: String
}

struct CapturedInterviewSnapshot: Equatable {
    let elapsedSeconds: Int?
    let modeLabel: String
    let fileURL: URL
}

enum TranscriptError: LocalizedError {
    case recognizerUnavailable
    case notAuthorized
    case unreadableAudio
    case asrDownloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .recognizerUnavailable:
            return "当前系统本地中文语音识别引擎不可用"
        case .notAuthorized:
            return "尚未开启「语音识别」权限，请在系统设置 -> 隐私与安全性 -> 语音识别中允许 CleanQuit"
        case .unreadableAudio:
            return "无法读取面试音轨文件"
        case .asrDownloadFailed(let detail):
            return "自动下载离线语音模型失败：\(detail)"
        }
    }
}

final class InterviewTranscriptService: @unchecked Sendable {
    static let chunkDurationSeconds: Double = 50.0
    static let silenceRMSThreshold: Float = 0.0035

    private struct LocalSenseVoicePaths {
        let binaryPath: String
        let vadModelPath: String
        let senseVoiceModelPath: String
        let tokensPath: String
    }

    static var defaultASRDirectoryURL: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/CleanQuit/asr", isDirectory: true)
    }

    private static var senseVoicePaths: LocalSenseVoicePaths? {
        resolveSenseVoicePaths(in: defaultASRDirectoryURL)
    }

    private static func resolveSenseVoicePaths(in baseURL: URL) -> LocalSenseVoicePaths? {
        let base = baseURL.path
        let fm = FileManager.default
        let vad = (base as NSString).appendingPathComponent("silero_vad.onnx")
        guard fm.fileExists(atPath: vad),
              let entries = try? fm.contentsOfDirectory(atPath: base) else {
            return nil
        }
        guard let binDirName = entries.first(where: { $0.hasPrefix("sherpa-onnx-v") }),
              let modelDirName = entries.first(where: { $0.contains("sense-voice") }) else {
            return nil
        }
        let bin = ((base as NSString).appendingPathComponent(binDirName) as NSString)
            .appendingPathComponent("bin/sherpa-onnx-vad-with-offline-asr")
        let modelDir = (base as NSString).appendingPathComponent(modelDirName)
        let model = (modelDir as NSString).appendingPathComponent("model.int8.onnx")
        let tokens = (modelDir as NSString).appendingPathComponent("tokens.txt")
        guard fm.isExecutableFile(atPath: bin),
              fm.fileExists(atPath: model),
              fm.fileExists(atPath: tokens) else {
            return nil
        }
        return LocalSenseVoicePaths(
            binaryPath: bin,
            vadModelPath: vad,
            senseVoiceModelPath: model,
            tokensPath: tokens
        )
    }

    static var hasLocalSenseVoiceEngine: Bool {
        senseVoicePaths != nil
    }

    /// Downloads and extracts `sherpa-onnx` + `SenseVoiceSmall (int8)` + `silero_vad.onnx` into
    /// `~/Library/Application Support/CleanQuit/asr/` with atomic temp files and quarantine cleanup.
    static func installLocalSenseVoiceEngine(
        targetDir: URL = defaultASRDirectoryURL,
        onProgress: @escaping @Sendable (String) -> Void
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        #if arch(arm64)
        let sherpaArchive = "sherpa-onnx-v2.0.3-osx-arm64-shared-no-tts"
        #else
        let sherpaArchive = "sherpa-onnx-v2.0.3-osx-universal2-shared-no-tts"
        #endif
        let sherpaURL = "https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.3/\(sherpaArchive).tar.bz2"
        let modelName = "sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09"
        let modelURL = "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/\(modelName).tar.bz2"
        let vadURL = "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx"

        let vadFile = targetDir.appendingPathComponent("silero_vad.onnx")
        if !fm.fileExists(atPath: vadFile.path) {
            onProgress("正在配置离线语音大模型 (1/3)：下载 Silero VAD (~0.6 MB)…")
            let part = targetDir.appendingPathComponent("silero_vad.onnx.part")
            try? fm.removeItem(at: part)
            try runCommand("/usr/bin/curl", args: ["-fL", "--retry", "5", "--retry-all-errors", "--connect-timeout", "15", "-o", part.path, vadURL], cwd: targetDir)
            try fm.moveItem(at: part, to: vadFile)
        }

        let sherpaBin = targetDir.appendingPathComponent("\(sherpaArchive)/bin/sherpa-onnx-vad-with-offline-asr")
        if !fm.isExecutableFile(atPath: sherpaBin.path) {
            onProgress("正在配置离线语音大模型 (2/3)：下载 sherpa-onnx 推理引擎 (~22 MB)…")
            let archivePart = targetDir.appendingPathComponent("\(sherpaArchive).tar.bz2.part")
            let archiveFile = targetDir.appendingPathComponent("\(sherpaArchive).tar.bz2")
            try? fm.removeItem(at: archivePart)
            try? fm.removeItem(at: archiveFile)
            try runCommand("/usr/bin/curl", args: ["-fL", "--retry", "5", "--retry-all-errors", "--connect-timeout", "15", "-o", archivePart.path, sherpaURL], cwd: targetDir)
            try fm.moveItem(at: archivePart, to: archiveFile)
            try runCommand("/usr/bin/tar", args: ["-xjf", archiveFile.path], cwd: targetDir)
            try? fm.removeItem(at: archiveFile)
            _ = try? runCommand("/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", targetDir.appendingPathComponent(sherpaArchive).path], cwd: targetDir)
        }

        let modelFile = targetDir.appendingPathComponent("\(modelName)/model.int8.onnx")
        if !fm.fileExists(atPath: modelFile.path) {
            onProgress("正在配置离线语音大模型 (3/3)：下载 SenseVoiceSmall int8 模型 (~156 MB)…")
            let archivePart = targetDir.appendingPathComponent("\(modelName).tar.bz2.part")
            let archiveFile = targetDir.appendingPathComponent("\(modelName).tar.bz2")
            try? fm.removeItem(at: archivePart)
            try? fm.removeItem(at: archiveFile)
            try runCommand("/usr/bin/curl", args: ["-fL", "--retry", "5", "--retry-all-errors", "--connect-timeout", "15", "-o", archivePart.path, modelURL], cwd: targetDir)
            try fm.moveItem(at: archivePart, to: archiveFile)
            onProgress("正在解压校验 SenseVoiceSmall 离线模型…")
            try runCommand("/usr/bin/tar", args: ["-xjf", archiveFile.path], cwd: targetDir)
            try? fm.removeItem(at: archiveFile)
            _ = try? runCommand("/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", targetDir.appendingPathComponent(modelName).path], cwd: targetDir)
        }

        guard resolveSenseVoicePaths(in: targetDir) != nil else {
            throw TranscriptError.asrDownloadFailed("模型解压后校验未通过，请检查磁盘空间或网络后重试")
        }
    }

    @discardableResult
    private static func runCommand(_ launchPath: String, args: [String], cwd: URL) throws -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: launchPath)
        proc.arguments = args
        proc.currentDirectoryURL = cwd
        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = FileHandle.nullDevice
        try proc.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let msg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw TranscriptError.asrDownloadFailed(msg.isEmpty ? "exit \(proc.terminationStatus)" : String(msg.suffix(180)))
        }
        return proc.terminationStatus
    }

    static func authorizationStatus() -> SFSpeechRecognizerAuthorizationStatus {
        SFSpeechRecognizer.authorizationStatus()
    }

    static func requestAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    /// Transcribes a 2-channel role-separated `.m4a` file (`ch0 = 面试官`, `ch1 = 我`) AFTER recording finishes,
    /// preferring local SenseVoiceSmall + Silero VAD (high-accuracy bilingual technical speech recognition, 0 resident RAM)
    /// and falling back to Apple Silicon `SFSpeechRecognizer` when SenseVoice is absent.
    func transcribeRoleSeparatedAudio(
        rolesAudioURL: URL,
        videoURL: URL,
        outputMarkdownURL: URL,
        snapshots: [CapturedInterviewSnapshot] = [],
        onProgress: @escaping @Sendable (String) -> Void
    ) async throws -> URL {
        let (leftSamples, rightSamples, sampleRate, durationSec) = try extractStereoChannels(from: rolesAudioURL)

        var allUtterances: [TranscriptUtterance] = []
        let engineLabel: String

        if let svPaths = Self.senseVoicePaths {
            engineLabel = "SenseVoiceSmall + Silero VAD 离线大模型（系统音=面试官 / 麦克风=我）"
            if Self.computeRMS(leftSamples[...]) >= Self.silenceRMSThreshold {
                onProgress("正在用 SenseVoice 大模型转写「面试官」声道…")
                let items = runSenseVoiceChannel(samples: leftSamples, sampleRate: sampleRate, speaker: "面试官", paths: svPaths)
                allUtterances.append(contentsOf: items)
            }
            if Self.computeRMS(rightSamples[...]) >= Self.silenceRMSThreshold {
                onProgress("正在用 SenseVoice 大模型转写「我」的麦克风声道…")
                let items = runSenseVoiceChannel(samples: rightSamples, sampleRate: sampleRate, speaker: "我", paths: svPaths)
                allUtterances.append(contentsOf: items)
            }
        } else {
            engineLabel = "macOS Apple Silicon 本地神经网络引擎（系统音=面试官 / 麦克风=我）"
            let auth = Self.authorizationStatus()
            if auth == .notDetermined {
                let granted = await Self.requestAuthorization()
                guard granted == .authorized else { throw TranscriptError.notAuthorized }
            } else if auth != .authorized {
                throw TranscriptError.notAuthorized
            }
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")),
                  recognizer.isAvailable else {
                throw TranscriptError.recognizerUnavailable
            }

            if !leftSamples.isEmpty {
                let interviewerItems = await transcribeChannelSamples(
                    samples: leftSamples,
                    sampleRate: sampleRate,
                    speaker: "面试官",
                    recognizer: recognizer,
                    onProgress: onProgress
                )
                allUtterances.append(contentsOf: interviewerItems)
            }
            if !rightSamples.isEmpty {
                let candidateItems = await transcribeChannelSamples(
                    samples: rightSamples,
                    sampleRate: sampleRate,
                    speaker: "我",
                    recognizer: recognizer,
                    onProgress: onProgress
                )
                allUtterances.append(contentsOf: candidateItems)
            }
        }

        let merged = Self.mergeAndSortUtterances(allUtterances)
        let markdown = Self.formatMarkdown(
            utterances: merged,
            videoURL: videoURL,
            durationSeconds: durationSec,
            engineName: engineLabel,
            snapshots: snapshots,
            generatedAt: Date()
        )
        try markdown.write(to: outputMarkdownURL, atomically: true, encoding: .utf8)
        return outputMarkdownURL
    }

    private func runSenseVoiceChannel(
        samples: [Float],
        sampleRate: Double,
        speaker: String,
        paths: LocalSenseVoicePaths
    ) -> [TranscriptUtterance] {
        guard !samples.isEmpty else { return [] }
        let tempWav = FileManager.default.temporaryDirectory
            .appendingPathComponent("cleanquit_asr_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempWav) }

        guard Self.write16BitMonoWAV(samples: samples, sampleRate: Int(sampleRate), to: tempWav) else {
            return []
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/nice")
        proc.arguments = [
            "-n", "12",
            paths.binaryPath,
            "--silero-vad-model=\(paths.vadModelPath)",
            "--sense-voice-model=\(paths.senseVoiceModelPath)",
            "--tokens=\(paths.tokensPath)",
            "--sense-voice-use-itn=1",
            "--num-threads=2",
            tempWav.path
        ]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            return []
        }

        var outData = Data()
        var errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        proc.waitUntilExit()
        group.wait()

        // Use forgiving UTF-8 decoding on separate stdout/stderr streams so interleaved logs or rare invalid bytes never drop an entire channel.
        let combined = String(decoding: outData, as: UTF8.self) + "\n" + String(decoding: errData, as: UTF8.self)
        return Self.parseSherpaVADOutput(combined, speaker: speaker)
    }

    static func parseSherpaVADOutput(_ output: String, speaker: String) -> [TranscriptUtterance] {
        var items: [TranscriptUtterance] = []
        let pattern = try? NSRegularExpression(pattern: #"^\s*([0-9]+(?:\.[0-9]+)?)\s*--\s*([0-9]+(?:\.[0-9]+)?)\s*:\s*(.+)$"#)
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
            guard let match = pattern?.firstMatch(in: line, options: [], range: nsRange),
                  match.numberOfRanges >= 4,
                  let startRange = Range(match.range(at: 1), in: line),
                  let textRange = Range(match.range(at: 3), in: line),
                  let startSec = Double(line[startRange]) else {
                continue
            }
            let text = line[textRange].trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                items.append(TranscriptUtterance(startSeconds: startSec, speaker: speaker, text: text))
            }
        }
        return items
    }

    private static func write16BitMonoWAV(samples: [Float], sampleRate: Int, to url: URL) -> Bool {
        let numSamples = samples.count
        let dataBytes = UInt32(numSamples * 2)
        let riffChunkSize = 36 + dataBytes
        let byteRate = UInt32(sampleRate * 2)
        let blockAlign: UInt16 = 2
        let bitsPerSample: UInt16 = 16
        let channels: UInt16 = 1
        let audioFormatPCM: UInt16 = 1
        let fmtChunkSize: UInt32 = 16
        let sr = UInt32(sampleRate)

        var header = Data(capacity: 44)
        header.append(contentsOf: "RIFF".utf8)
        withUnsafeBytes(of: riffChunkSize.littleEndian) { header.append(contentsOf: $0) }
        header.append(contentsOf: "WAVEfmt ".utf8)
        withUnsafeBytes(of: fmtChunkSize.littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: audioFormatPCM.littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: channels.littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: sr.littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: byteRate.littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: blockAlign.littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: bitsPerSample.littleEndian) { header.append(contentsOf: $0) }
        header.append(contentsOf: "data".utf8)
        withUnsafeBytes(of: dataBytes.littleEndian) { header.append(contentsOf: $0) }

        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: url) else { return false }
        defer { try? handle.close() }

        do {
            try handle.write(contentsOf: header)
            let batchSize = 32_768
            var batch = [Int16](repeating: 0, count: batchSize)
            var offset = 0
            while offset < numSamples {
                let count = min(batchSize, numSamples - offset)
                for i in 0..<count {
                    let s = samples[offset + i]
                    let safe = s.isFinite ? max(-1.0, min(1.0, s)) : 0
                    batch[i] = Int16((safe * 32767.0).rounded())
                }
                let chunkData = batch.withUnsafeBufferPointer { buf in
                    Data(
                        bytes: UnsafeRawPointer(buf.baseAddress)!,
                        count: count * MemoryLayout<Int16>.size
                    )
                }
                try handle.write(contentsOf: chunkData)
                offset += count
            }
            return true
        } catch {
            return false
        }
    }

    private func extractStereoChannels(from url: URL) throws -> ([Float], [Float], Double, Double) {
        let audioFile: AVAudioFile
        do {
            audioFile = try AVAudioFile(forReading: url)
        } catch {
            throw TranscriptError.unreadableAudio
        }

        let srcFormat = audioFile.processingFormat
        let totalFrames = AVAudioFrameCount(audioFile.length)
        guard totalFrames > 0 else {
            return ([], [], 16_000, 0)
        }

        // Decode in 10-second slices and downsample to 16 kHz non-interleaved stereo to keep RAM under ~15 MB even for 90-min interviews.
        let targetRate: Double = 16_000
        guard let dstFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetRate,
            channels: min(max(srcFormat.channelCount, 1), 2),
            interleaved: false
        ), let converter = AVAudioConverter(from: srcFormat, to: dstFormat) else {
            throw TranscriptError.unreadableAudio
        }

        let approxOutFrames = Int(Double(totalFrames) * (targetRate / srcFormat.sampleRate)) + 4096
        var ch0: [Float] = []
        var ch1: [Float] = []
        ch0.reserveCapacity(approxOutFrames)
        if dstFormat.channelCount > 1 {
            ch1.reserveCapacity(approxOutFrames)
        }

        let readChunk: AVAudioFrameCount = 48_000 * 10
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: readChunk),
              let outBuf = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: AVAudioFrameCount(targetRate * 11)) else {
            throw TranscriptError.unreadableAudio
        }

        var reachedEOF = false
        while !reachedEOF {
            var error: NSError?
            var fedThisTurn = false
            let status = converter.convert(to: outBuf, error: &error) { _, outStatus in
                if fedThisTurn {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                do {
                    try audioFile.read(into: inBuf, frameCount: readChunk)
                    if inBuf.frameLength == 0 {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    fedThisTurn = true
                    outStatus.pointee = .haveData
                    return inBuf
                } catch {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
            }

            let frames = Int(outBuf.frameLength)
            if frames > 0, let floatData = outBuf.floatChannelData {
                ch0.append(contentsOf: UnsafeBufferPointer(start: floatData[0], count: frames))
                if dstFormat.channelCount > 1 {
                    ch1.append(contentsOf: UnsafeBufferPointer(start: floatData[1], count: frames))
                }
            }
            if status == .endOfStream || status == .error {
                break
            }
        }

        let durationSec = Double(totalFrames) / max(srcFormat.sampleRate, 1)
        return (ch0, ch1, targetRate, durationSec)
    }

    private func transcribeChannelSamples(
        samples: [Float],
        sampleRate: Double,
        speaker: String,
        recognizer: SFSpeechRecognizer,
        onProgress: @escaping @Sendable (String) -> Void
    ) async -> [TranscriptUtterance] {
        let chunkSamples = Int(Self.chunkDurationSeconds * sampleRate)
        guard chunkSamples > 0, !samples.isEmpty else { return [] }
        guard let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false) else {
            return []
        }

        let totalChunks = (samples.count + chunkSamples - 1) / chunkSamples
        var results: [TranscriptUtterance] = []

        for chunkIdx in 0..<totalChunks {
            let startIdx = chunkIdx * chunkSamples
            let endIdx = min(samples.count, startIdx + chunkSamples)
            let count = endIdx - startIdx
            guard count > Int(sampleRate * 0.4) else { continue }

            let slice = samples[startIdx..<endIdx]
            let rms = Self.computeRMS(slice)
            guard rms >= Self.silenceRMSThreshold else { continue }

            onProgress("正在离线转写「\(speaker)」语音 (\(chunkIdx + 1)/\(totalChunks))…")

            guard let pcmBuf = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(count)),
                  let dst = pcmBuf.floatChannelData?[0] else {
                continue
            }
            pcmBuf.frameLength = AVAudioFrameCount(count)
            slice.withUnsafeBufferPointer { ptr in
                if let base = ptr.baseAddress {
                    dst.update(from: base, count: count)
                }
            }

            let chunkOffsetSec = Double(startIdx) / sampleRate
            let chunkUtterances = await recognizeSingleChunk(
                buffer: pcmBuf,
                offsetSeconds: chunkOffsetSec,
                speaker: speaker,
                recognizer: recognizer
            )
            results.append(contentsOf: chunkUtterances)
        }

        return results
    }

    private func recognizeSingleChunk(
        buffer: AVAudioPCMBuffer,
        offsetSeconds: Double,
        speaker: String,
        recognizer: SFSpeechRecognizer
    ) async -> [TranscriptUtterance] {
        await withCheckedContinuation { continuation in
            let request = SFSpeechAudioBufferRecognitionRequest()
            if recognizer.supportsOnDeviceRecognition {
                request.requiresOnDeviceRecognition = true
            }
            request.addsPunctuation = true
            request.shouldReportPartialResults = false
            request.append(buffer)
            request.endAudio()

            final class OnceGate: @unchecked Sendable {
                private let lock = NSLock()
                private var resumed = false
                func tryResume(_ body: () -> Void) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    body()
                }
            }
            let gate = OnceGate()

            let task = recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    let parsed = Self.extractUtterances(from: result.bestTranscription, offsetSeconds: offsetSeconds, speaker: speaker)
                    gate.tryResume { continuation.resume(returning: parsed) }
                } else if error != nil {
                    let fallback: [TranscriptUtterance]
                    if let result {
                        fallback = Self.extractUtterances(from: result.bestTranscription, offsetSeconds: offsetSeconds, speaker: speaker)
                    } else {
                        fallback = []
                    }
                    gate.tryResume { continuation.resume(returning: fallback) }
                }
            }

            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 25.0) {
                task.cancel()
                gate.tryResume { continuation.resume(returning: []) }
            }
        }
    }

    private static func extractUtterances(
        from transcription: SFTranscription,
        offsetSeconds: Double,
        speaker: String
    ) -> [TranscriptUtterance] {
        let segments = transcription.segments
        guard !segments.isEmpty else {
            let whole = transcription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
            return whole.isEmpty ? [] : [TranscriptUtterance(startSeconds: offsetSeconds, speaker: speaker, text: whole)]
        }

        // Group segments into natural sentences whenever pause > 1.6s.
        var grouped: [TranscriptUtterance] = []
        var currentStart = offsetSeconds + max(0, segments[0].timestamp)
        var currentText = ""
        var prevEnd = segments[0].timestamp

        for (idx, seg) in segments.enumerated() {
            let token = seg.substring
            if idx > 0 && (seg.timestamp - prevEnd) > 1.6 && !currentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                grouped.append(
                    TranscriptUtterance(
                        startSeconds: currentStart,
                        speaker: speaker,
                        text: currentText.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                )
                currentStart = offsetSeconds + max(0, seg.timestamp)
                currentText = token
            } else {
                currentText += token
            }
            prevEnd = seg.timestamp + max(seg.duration, 0.05)
        }

        let tail = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            grouped.append(TranscriptUtterance(startSeconds: currentStart, speaker: speaker, text: tail))
        }
        return grouped
    }

    static func mergeAndSortUtterances(_ raw: [TranscriptUtterance]) -> [TranscriptUtterance] {
        let sorted = raw
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.startSeconds < $1.startSeconds }

        var merged: [TranscriptUtterance] = []
        for item in sorted {
            if let last = merged.last,
               last.speaker == item.speaker,
               item.startSeconds - last.startSeconds < 6.0 {
                let sep = last.text.last.map { "，。？！；,.?!;".contains($0) } == true ? "" : "，"
                merged[merged.count - 1] = TranscriptUtterance(
                    startSeconds: last.startSeconds,
                    speaker: last.speaker,
                    text: last.text + sep + item.text
                )
            } else {
                merged.append(item)
            }
        }
        return merged
    }

    static func formatMarkdown(
        utterances: [TranscriptUtterance],
        videoURL: URL,
        durationSeconds: Double,
        engineName: String = "SenseVoiceSmall 本地大模型（系统音=面试官 / 麦克风=我）",
        snapshots: [CapturedInterviewSnapshot] = [],
        generatedAt: Date
    ) -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let mins = Int(durationSeconds) / 60
        let secs = Int(durationSeconds) % 60

        var lines: [String] = [
            "# 面试复盘逐字稿",
            "",
            "- **生成时间**：\(df.string(from: generatedAt))",
            "- **录像时长**：\(mins) 分 \(String(format: "%02d", secs)) 秒",
            "- **对应录像**：`\(videoURL.path)`",
            "- **识别引擎**：\(engineName)",
            "",
            "> 复盘建议：可将下方对话直接发给 Claude / Antigravity，让其逐题分析面试官考察意图、指出回答薄弱点并给出STAR法则优化版。",
            ""
        ]

        if !snapshots.isEmpty {
            lines.append("---")
            lines.append("")
            lines.append("## 面试快捷截图 (\(snapshots.count))")
            lines.append("")
            let parentDir = videoURL.deletingLastPathComponent().path
            for snap in snapshots {
                let tsLabel = snap.elapsedSeconds.map { "[\(formatTimestamp(Double($0)))] " } ?? ""
                let relPath: String
                if snap.fileURL.path.hasPrefix(parentDir + "/") {
                    relPath = String(snap.fileURL.path.dropFirst(parentDir.count + 1))
                } else {
                    relPath = snap.fileURL.path
                }
                lines.append("- **\(tsLabel)\(snap.modeLabel)**：[\(snap.fileURL.lastPathComponent)](\(relPath))")
            }
            lines.append("")
        }

        lines.append(contentsOf: [
            "---",
            "",
            "## 对话时间轴",
            ""
        ])

        if utterances.isEmpty {
            lines.append("_（本次录制未检测到有效人声对白）_")
        } else {
            for item in utterances {
                let ts = formatTimestamp(item.startSeconds)
                lines.append("- **[\(ts)] \(item.speaker)**：\(item.text)")
            }
        }

        lines.append("")
        return lines.joined(separator: "\n")
    }

    static func formatTimestamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    private static func computeRMS(_ slice: ArraySlice<Float>) -> Float {
        guard !slice.isEmpty else { return 0 }
        var sumSq: Float = 0
        let strideStep = max(1, slice.count / 4096)
        var sampled = 0
        var idx = slice.startIndex
        while idx < slice.endIndex {
            let v = slice[idx]
            sumSq += v * v
            sampled += 1
            idx = slice.index(idx, offsetBy: strideStep, limitedBy: slice.endIndex) ?? slice.endIndex
        }
        return sampled > 0 ? sqrt(sumSq / Float(sampled)) : 0
    }
}
