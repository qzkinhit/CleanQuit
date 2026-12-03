import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit
import Speech

enum RecordingQualityPreset: String, Codable, CaseIterable, Equatable {
    case interviewEco
    case interviewHD

    var title: String {
        switch self {
        case .interviewEco:
            return "省流轻量 (推荐 · 12帧)"
        case .interviewHD:
            return "清晰演示 (20帧)"
        }
    }

    var subtitle: String {
        switch self {
        case .interviewEco:
            return "1280p · 硬件 HEVC · 约 350 MB/小时 · CPU < 2%"
        case .interviewHD:
            return "1920p · 硬件 HEVC · 约 750 MB/小时 · 适合写代码共享"
        }
    }

    var maxWidth: Int {
        switch self {
        case .interviewEco: return 1280
        case .interviewHD: return 1920
        }
    }

    var fps: Int32 {
        switch self {
        case .interviewEco: return 12
        case .interviewHD: return 20
        }
    }

    var videoBitrate: Int {
        switch self {
        case .interviewEco: return 850_000
        case .interviewHD: return 1_800_000
        }
    }
}

struct RecordingScheduleConfig: Codable, Equatable {
    var isEnabled: Bool
    var targetDate: Date
    var autoStopMinutes: Int // 0 = manual stop

    static func defaultTomorrowThreePM(now: Date = Date()) -> RecordingScheduleConfig {
        let cal = Calendar.current
        let hour = cal.component(.hour, from: now)
        // If set late at night / early morning (00:00 - 14:45), default to today 14:58; otherwise tomorrow 14:58.
        var base = cal.date(bySettingHour: 14, minute: 58, second: 0, of: now) ?? now.addingTimeInterval(3600)
        if hour >= 15 || base <= now {
            base = cal.date(byAdding: .day, value: 1, to: base) ?? base.addingTimeInterval(86_400)
        }
        return RecordingScheduleConfig(isEnabled: false, targetDate: base, autoStopMinutes: 90)
    }
}

struct RecordedInterviewItem: Identifiable, Equatable {
    let videoURL: URL
    let rolesAudioURL: URL?
    var transcriptURL: URL?
    let createdAt: Date
    let fileSizeBytes: UInt64

    var id: String { videoURL.path }

    var displayName: String {
        videoURL.deletingPathExtension().lastPathComponent
    }

    var formattedSize: String {
        MemoryFormatter.string(fromBytes: fileSizeBytes)
    }
}

/// Fixed-capacity single-queue float ring buffer (used exclusively on `audioQueue`).
private final class MonoFloatRingBuffer {
    private var storage: [Float]
    private var readIndex = 0
    private var writeIndex = 0
    private(set) var count = 0

    init(capacity: Int) {
        self.storage = [Float](repeating: 0, count: max(capacity, 1024))
    }

    func push(_ samples: UnsafeBufferPointer<Float>) {
        let cap = storage.count
        for v in samples {
            storage[writeIndex] = v
            writeIndex = (writeIndex + 1) % cap
            if count == cap {
                readIndex = (readIndex + 1) % cap
            } else {
                count += 1
            }
        }
    }

    func pop(into out: inout [Float], frameCount: Int) {
        if out.count != frameCount {
            out = [Float](repeating: 0, count: frameCount)
        }
        let available = min(count, frameCount)
        let cap = storage.count
        for i in 0..<available {
            out[i] = storage[readIndex]
            readIndex = (readIndex + 1) % cap
        }
        if available < frameCount {
            for i in available..<frameCount {
                out[i] = 0
            }
        }
        count -= available
    }

    func clear() {
        readIndex = 0
        writeIndex = 0
        count = 0
    }
}

/// Internal pipeline engine running on dedicated serial capture/writer queues off the main thread.
private final class RecordingPipelineEngine: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let videoQueue = DispatchQueue(label: "io.github.cleanquit.recorder.video", qos: .userInitiated)
    private let audioQueue = DispatchQueue(label: "io.github.cleanquit.recorder.audio", qos: .userInteractive)

    private var stream: SCStream?
    private var micSession: AVCaptureSession?
    private var videoWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var mixedAudioInput: AVAssetWriterInput?

    private var rolesAudioWriter: AVAssetWriter?
    private var rolesAudioInput: AVAssetWriterInput?

    private let stereoPCMFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true)!
    private var sysConverter: AVAudioConverter?
    private var sysConverterSourceDesc: AudioStreamBasicDescription?
    private var micConverter: AVAudioConverter?
    private var micConverterSourceDesc: AudioStreamBasicDescription?

    private let sysRing = MonoFloatRingBuffer(capacity: 48_000 * 3)
    private let micRing = MonoFloatRingBuffer(capacity: 48_000 * 3)
    private var sysPopScratch = [Float](repeating: 0, count: 960)
    private var micPopScratch = [Float](repeating: 0, count: 960)

    private var mixerTimer: DispatchSourceTimer?
    private var audioFormatDesc: CMAudioFormatDescription?

    private var sessionStarted = false
    private var isStopping = false
    private var startPTS: CMTime = .zero
    private var emittedAudioFrames: Int64 = 0
    private var meterTickCounter = 0

    let videoURL: URL
    let rolesAudioURL: URL
    private let preset: RecordingQualityPreset
    private let captureSysAudio: Bool
    private let captureMic: Bool
    private let onMeterUpdate: @Sendable (Float, Float) -> Void
    private let onStreamError: @Sendable (String) -> Void

    init(
        videoURL: URL,
        rolesAudioURL: URL,
        preset: RecordingQualityPreset,
        captureSystemAudio: Bool,
        captureMicrophone: Bool,
        onMeterUpdate: @escaping @Sendable (Float, Float) -> Void,
        onStreamError: @escaping @Sendable (String) -> Void
    ) {
        self.videoURL = videoURL
        self.rolesAudioURL = rolesAudioURL
        self.preset = preset
        self.captureSysAudio = captureSystemAudio
        self.captureMic = captureMicrophone
        self.onMeterUpdate = onMeterUpdate
        self.onStreamError = onStreamError
        super.init()
    }

    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
            throw NSError(domain: "CleanQuitRecorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "未找到可录制的显示器"])
        }

        let rawW = max(display.width, 640)
        let rawH = max(display.height, 480)
        let scale = min(1.0, Double(preset.maxWidth) / Double(rawW))
        let targetW = max(640, (Int(Double(rawW) * scale) / 2) * 2)
        let targetH = max(360, (Int(Double(rawH) * scale) / 2) * 2)

        try setupWriters(width: targetW, height: targetH)

        if captureMic {
            setupMicrophoneCapture()
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = targetW
        config.height = targetH
        config.minimumFrameInterval = CMTime(value: 1, timescale: preset.fps)
        config.queueDepth = 3
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = true
        config.capturesAudio = captureSysAudio
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2

        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if captureSysAudio {
            try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        }

        self.stream = scStream
        try await scStream.startCapture()

        if captureSysAudio || captureMic {
            startAudioMixerTimer()
        }
    }

    func stop() async {
        audioQueue.sync {
            isStopping = true
            mixerTimer?.cancel()
            mixerTimer = nil
        }

        if let micSession {
            micSession.stopRunning()
            self.micSession = nil
        }

        if let stream {
            try? await stream.stopCapture()
            self.stream = nil
        }

        await finalizeWriters()
    }

    private func setupWriters(width: Int, height: Int) throws {
        try? FileManager.default.removeItem(at: videoURL)
        try? FileManager.default.removeItem(at: rolesAudioURL)

        let vWriter = try AVAssetWriter(outputURL: videoURL, fileType: .mov)
        // Flush playable fragments every 5 seconds so power loss or force-quit never corrupts the recording.
        vWriter.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)

        let compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: preset.videoBitrate,
            AVVideoMaxKeyFrameIntervalKey: Int(preset.fps * 4),
            AVVideoExpectedSourceFrameRateKey: Int(preset.fps)
        ]
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compressionProps
        ]
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vIn.expectsMediaDataInRealTime = true
        if vWriter.canAdd(vIn) { vWriter.add(vIn) }

        if captureSysAudio || captureMic {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000
            ]
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aIn.expectsMediaDataInRealTime = true
            if vWriter.canAdd(aIn) { vWriter.add(aIn) }
            self.mixedAudioInput = aIn

            // Companion lightweight role-separated audio (`Left = 面试官`, `Right = 我`) for post-interview Neural Engine STT.
            let rWriter = try AVAssetWriter(outputURL: rolesAudioURL, fileType: .m4a)
            rWriter.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
            let roleAudioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 96_000
            ]
            let rIn = AVAssetWriterInput(mediaType: .audio, outputSettings: roleAudioSettings)
            rIn.expectsMediaDataInRealTime = true
            if rWriter.canAdd(rIn) { rWriter.add(rIn) }
            self.rolesAudioWriter = rWriter
            self.rolesAudioInput = rIn
        }

        var asbd = stereoPCMFormat.streamDescription.pointee
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &audioFormatDesc
        )

        guard vWriter.startWriting() else {
            throw vWriter.error ?? NSError(domain: "CleanQuitRecorder", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法初始化硬件视频编码器"])
        }
        _ = rolesAudioWriter?.startWriting()

        self.videoWriter = vWriter
        self.videoInput = vIn
    }

    private func setupMicrophoneCapture() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              let micDevice = AVCaptureDevice.default(for: .audio),
              let micInput = try? AVCaptureDeviceInput(device: micDevice) else {
            return
        }
        let session = AVCaptureSession()
        session.beginConfiguration()
        if session.canAddInput(micInput) {
            session.addInput(micInput)
        }
        let audioOut = AVCaptureAudioDataOutput()
        audioOut.setSampleBufferDelegate(self, queue: audioQueue)
        if session.canAddOutput(audioOut) {
            session.addOutput(audioOut)
        }
        session.commitConfiguration()
        session.startRunning()
        self.micSession = session
    }

    private func startAudioMixerTimer() {
        let timer = DispatchSource.makeTimerSource(queue: audioQueue)
        timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(4))
        timer.setEventHandler { [weak self] in
            self?.emitMixedAudioTick()
        }
        self.mixerTimer = timer
        timer.resume()
    }

    private func emitMixedAudioTick() {
        guard !isStopping, let fmtDesc = audioFormatDesc else { return }

        // Anchor session start PTS on the first video frame (or host clock if video hasn't arrived yet).
        var started = false
        var basePTS: CMTime = .zero
        videoQueue.sync {
            started = self.sessionStarted
            basePTS = self.startPTS
        }
        guard started else { return }

        let nowHost = CMClockGetTime(CMClockGetHostTimeClock())
        let elapsedSec = max(0, CMTimeGetSeconds(CMTimeSubtract(nowHost, basePTS)))
        let targetTotalFrames = Int64(elapsedSec * 48_000.0)
        var framesNeeded = Int(targetTotalFrames - emittedAudioFrames)
        if framesNeeded < 480 { return }
        framesNeeded = min(framesNeeded, 4800) // cap single burst to 100ms

        sysRing.pop(into: &sysPopScratch, frameCount: framesNeeded)
        micRing.pop(into: &micPopScratch, frameCount: framesNeeded)

        var sysSumSq: Float = 0
        var micSumSq: Float = 0
        for i in 0..<framesNeeded {
            sysSumSq += sysPopScratch[i] * sysPopScratch[i]
            micSumSq += micPopScratch[i] * micPopScratch[i]
        }
        let sysRMS = sqrt(sysSumSq / Float(framesNeeded))
        let micRMS = sqrt(micSumSq / Float(framesNeeded))

        meterTickCounter += 1
        if meterTickCounter % 5 == 0 {
            let sysNorm = min(1.0, sysRMS * 6.5)
            let micNorm = min(1.0, micRMS * 8.0)
            onMeterUpdate(sysNorm, micNorm)
        }

        // Acoustic echo suppression on transcript mic channel when using built-in speakers without headphones.
        let micTranscriptGain: Float = (sysRMS > 0.015 && micRMS < sysRMS * 0.80) ? 0.06 : 1.0

        var mixedInterleaved = [Float](repeating: 0, count: framesNeeded * 2)
        var rolesInterleaved = [Float](repeating: 0, count: framesNeeded * 2)

        for i in 0..<framesNeeded {
            let s = sysPopScratch[i]
            let m = micPopScratch[i]
            let sum = s + m * 1.15
            // Smooth soft-knee limiter prevents clipping when both people speak simultaneously.
            let clipped = sum / (1.0 + abs(sum) * 0.35)
            mixedInterleaved[i * 2] = clipped
            mixedInterleaved[i * 2 + 1] = clipped

            rolesInterleaved[i * 2] = max(-0.98, min(0.98, s))
            rolesInterleaved[i * 2 + 1] = max(-0.98, min(0.98, m * micTranscriptGain * 1.15))
        }

        let chunkPTS = CMTimeAdd(basePTS, CMTime(value: emittedAudioFrames, timescale: 48_000))
        emittedAudioFrames += Int64(framesNeeded)

        if let mixedIn = mixedAudioInput, mixedIn.isReadyForMoreMediaData,
           let sampleBuf = Self.makeStereoSampleBuffer(interleaved: mixedInterleaved, frameCount: framesNeeded, pts: chunkPTS, formatDesc: fmtDesc) {
            mixedIn.append(sampleBuf)
        }

        if let rolesIn = rolesAudioInput, rolesIn.isReadyForMoreMediaData,
           let roleSampleBuf = Self.makeStereoSampleBuffer(interleaved: rolesInterleaved, frameCount: framesNeeded, pts: chunkPTS, formatDesc: fmtDesc) {
            rolesIn.append(roleSampleBuf)
        }
    }

    private static func makeStereoSampleBuffer(
        interleaved: [Float],
        frameCount: Int,
        pts: CMTime,
        formatDesc: CMAudioFormatDescription
    ) -> CMSampleBuffer? {
        let byteLen = frameCount * 2 * MemoryLayout<Float>.size
        var blockBuf: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteLen,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteLen,
            flags: 0,
            blockBufferOut: &blockBuf
        ) == kCMBlockBufferNoErr, let blockBuf else {
            return nil
        }

        let copyStatus = interleaved.withUnsafeBytes { rawPtr -> OSStatus in
            guard let base = rawPtr.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuf,
                offsetIntoDestination: 0,
                dataLength: byteLen
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var sampleBuf: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuf,
            formatDescription: formatDesc,
            sampleCount: CMItemCount(frameCount),
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuf
        )
        return status == noErr ? sampleBuf : nil
    }

    private func pushIncomingAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer, isSystemAudio: Bool) {
        guard !isStopping, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0,
              let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc),
              let srcFormat = AVAudioFormat(streamDescription: asbdPtr) else {
            return
        }

        guard let srcPCM = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: AVAudioFrameCount(numFrames)) else {
            return
        }
        srcPCM.frameLength = AVAudioFrameCount(numFrames)
        let copyErr = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(numFrames),
            into: srcPCM.mutableAudioBufferList
        )
        guard copyErr == noErr else { return }

        let asbd = asbdPtr.pointee
        let converter: AVAudioConverter?
        if isSystemAudio {
            if sysConverter == nil || !Self.sameASBD(sysConverterSourceDesc, asbd) {
                sysConverter = AVAudioConverter(from: srcFormat, to: stereoPCMFormat)
                sysConverterSourceDesc = asbd
            }
            converter = sysConverter
        } else {
            if micConverter == nil || !Self.sameASBD(micConverterSourceDesc, asbd) {
                micConverter = AVAudioConverter(from: srcFormat, to: stereoPCMFormat)
                micConverterSourceDesc = asbd
            }
            converter = micConverter
        }
        guard let converter else { return }

        let ratio = 48_000.0 / max(srcFormat.sampleRate, 8_000.0)
        let outCap = AVAudioFrameCount(Double(numFrames) * ratio) + 128
        guard let dstPCM = AVAudioPCMBuffer(pcmFormat: stereoPCMFormat, frameCapacity: outCap) else { return }

        var fed = false
        var convErr: NSError?
        converter.convert(to: dstPCM, error: &convErr) { _, outStatus in
            if fed {
                outStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return srcPCM
        }

        let outFrames = Int(dstPCM.frameLength)
        guard outFrames > 0, let interleavedPtr = dstPCM.floatChannelData?[0] else { return }

        var mono = [Float](repeating: 0, count: outFrames)
        for i in 0..<outFrames {
            mono[i] = (interleavedPtr[i * 2] + interleavedPtr[i * 2 + 1]) * 0.5
        }
        mono.withUnsafeBufferPointer { bufPtr in
            if isSystemAudio {
                sysRing.push(bufPtr)
            } else {
                micRing.push(bufPtr)
            }
        }
    }

    private static func sameASBD(_ lhs: AudioStreamBasicDescription?, _ rhs: AudioStreamBasicDescription) -> Bool {
        guard let lhs else { return false }
        return lhs.mSampleRate == rhs.mSampleRate &&
            lhs.mFormatID == rhs.mFormatID &&
            lhs.mFormatFlags == rhs.mFormatFlags &&
            lhs.mChannelsPerFrame == rhs.mChannelsPerFrame &&
            lhs.mBitsPerChannel == rhs.mBitsPerChannel
    }

    // MARK: - SCStreamOutput & AVCaptureAudioDataOutputSampleBufferDelegate

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        switch outputType {
        case .screen:
            handleVideoSampleBuffer(sampleBuffer)
        case .audio:
            pushIncomingAudioSampleBuffer(sampleBuffer, isSystemAudio: true)
        default:
            break
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        pushIncomingAudioSampleBuffer(sampleBuffer, isSystemAudio: false)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        if !isStopping {
            onStreamError("系统录屏流意外中断：\(error.localizedDescription)")
        }
    }

    private func handleVideoSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard !isStopping,
              sampleBuffer.isValid,
              CMSampleBufferDataIsReady(sampleBuffer),
              CMSampleBufferGetImageBuffer(sampleBuffer) != nil,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let vWriter = videoWriter,
              let vIn = videoInput else {
            return
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if !sessionStarted {
            vWriter.startSession(atSourceTime: pts)
            rolesAudioWriter?.startSession(atSourceTime: pts)
            startPTS = pts
            sessionStarted = true
            audioQueue.async { [weak self] in
                self?.sysRing.clear()
                self?.micRing.clear()
            }
        }

        guard vWriter.status == .writing, vIn.isReadyForMoreMediaData else { return }
        vIn.append(sampleBuffer)
    }

    private func finalizeWriters() async {
        let vWriter: AVAssetWriter? = videoQueue.sync {
            self.videoInput?.markAsFinished()
            self.mixedAudioInput?.markAsFinished()
            let w = self.videoWriter
            self.videoWriter = nil
            return w
        }
        let rWriter: AVAssetWriter? = audioQueue.sync {
            self.rolesAudioInput?.markAsFinished()
            let w = self.rolesAudioWriter
            self.rolesAudioWriter = nil
            return w
        }

        if let vWriter, vWriter.status == .writing {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                vWriter.finishWriting { cont.resume() }
            }
        }
        if let rWriter, rWriter.status == .writing {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                rWriter.finishWriting { cont.resume() }
            }
        }
    }
}

@MainActor
final class InterviewRecorderService: ObservableObject {
    @Published var isRecording: Bool = false
    @Published var isStartingOrStopping: Bool = false
    @Published var isTranscribing: Bool = false
    @Published var elapsedSeconds: Int = 0
    @Published var liveFileSizeBytes: UInt64 = 0
    @Published var systemAudioLevel: Float = 0
    @Published var micAudioLevel: Float = 0

    @Published var screenPermissionGranted: Bool = false
    @Published var micPermissionGranted: Bool = false
    @Published var speechPermissionGranted: Bool = false

    @Published var qualityPreset: RecordingQualityPreset {
        didSet { defaults.set(qualityPreset.rawValue, forKey: Keys.qualityPreset) }
    }
    @Published var captureSystemAudio: Bool {
        didSet { defaults.set(captureSystemAudio, forKey: Keys.captureSystemAudio) }
    }
    @Published var captureMicrophone: Bool {
        didSet { defaults.set(captureMicrophone, forKey: Keys.captureMicrophone) }
    }
    @Published var autoTranscribeOnStop: Bool {
        didSet { defaults.set(autoTranscribeOnStop, forKey: Keys.autoTranscribeOnStop) }
    }
    @Published var scheduleConfig: RecordingScheduleConfig {
        didSet {
            persistSchedule()
            updateSleepAssertion()
        }
    }

    @Published var recentRecordings: [RecordedInterviewItem] = []
    @Published var statusBanner: String?
    @Published var scheduleCountdownText: String?

    private let defaults: UserDefaults
    private let transcriptService = InterviewTranscriptService()
    private var activeEngine: RecordingPipelineEngine?
    private var recordingStartedAt: Date?
    private var activeAutoStopMinutes: Int = 0
    private var tickTimer: Timer?
    private var sleepActivity: NSObjectProtocol?

    private enum Keys {
        static let qualityPreset = "cleanquit.recorder.qualityPreset"
        static let captureSystemAudio = "cleanquit.recorder.captureSystemAudio"
        static let captureMicrophone = "cleanquit.recorder.captureMicrophone"
        static let autoTranscribeOnStop = "cleanquit.recorder.autoTranscribeOnStop"
        static let scheduleConfig = "cleanquit.recorder.scheduleConfig"
    }

    static var outputDirectoryURL: URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Movies")
        return movies.appendingPathComponent("CleanQuit面试录像", isDirectory: true)
    }

    static var tracksSubdirectoryURL: URL {
        outputDirectoryURL.appendingPathComponent(".tracks", isDirectory: true)
    }

    init(defaults: UserDefaults = .standard, startTimers: Bool = true) {
        self.defaults = defaults

        if let raw = defaults.string(forKey: Keys.qualityPreset),
           let decoded = RecordingQualityPreset(rawValue: raw) {
            self.qualityPreset = decoded
        } else {
            self.qualityPreset = .interviewEco
        }

        self.captureSystemAudio = defaults.object(forKey: Keys.captureSystemAudio) == nil
            ? true
            : defaults.bool(forKey: Keys.captureSystemAudio)
        self.captureMicrophone = defaults.object(forKey: Keys.captureMicrophone) == nil
            ? true
            : defaults.bool(forKey: Keys.captureMicrophone)
        self.autoTranscribeOnStop = defaults.object(forKey: Keys.autoTranscribeOnStop) == nil
            ? true
            : defaults.bool(forKey: Keys.autoTranscribeOnStop)

        if let data = defaults.data(forKey: Keys.scheduleConfig),
           let decoded = try? JSONDecoder().decode(RecordingScheduleConfig.self, from: data) {
            self.scheduleConfig = decoded
        } else {
            self.scheduleConfig = .defaultTomorrowThreePM()
        }

        refreshPermissions()
        reloadRecentRecordings()
        updateSleepAssertion()

        if startTimers {
            tickTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.handleOneSecondTick()
                }
            }
        }
    }

    var formattedElapsed: String {
        InterviewTranscriptService.formatTimestamp(Double(elapsedSeconds))
    }

    var shouldProtectMeetingApps: Bool {
        if isRecording { return true }
        guard scheduleConfig.isEnabled else { return false }
        let delta = scheduleConfig.targetDate.timeIntervalSinceNow
        return delta > -3600 && delta < 4 * 3600
    }

    func refreshPermissions() {
        screenPermissionGranted = CGPreflightScreenCaptureAccess()
        micPermissionGranted = (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
        speechPermissionGranted = (InterviewTranscriptService.authorizationStatus() == .authorized)
    }

    func requestPermissionsInteractively() {
        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
        }
        Task {
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
            }
            if InterviewTranscriptService.authorizationStatus() == .notDetermined {
                _ = await InterviewTranscriptService.requestAuthorization()
            }
            refreshPermissions()
            if !screenPermissionGranted {
                statusBanner = "请在系统设置「录屏与系统录音」中勾选允许 CleanQuit（授权后重开一次即永久生效）"
            } else {
                statusBanner = "录屏、麦克风与离线语音转写权限均已就绪"
            }
        }
    }

    func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func openOutputFolder() {
        let dir = Self.outputDirectoryURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    func openFile(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func applyQuickSchedule(daysFromToday: Int, hour: Int = 14, minute: Int = 58) {
        let cal = Calendar.current
        let now = Date()
        let baseDay = cal.date(byAdding: .day, value: daysFromToday, to: now) ?? now
        if let target = cal.date(bySettingHour: hour, minute: minute, second: 0, of: baseDay) {
            scheduleConfig.targetDate = target
            scheduleConfig.isEnabled = true
            let df = DateFormatter()
            df.dateFormat = "MM月dd日 HH:mm"
            statusBanner = "已开启定时录屏：将于 \(df.string(from: target)) 自动开录"
        }
    }

    func runFiveSecondSelfTest() {
        guard !isRecording, !isStartingOrStopping else { return }
        Task {
            await startRecordingInternal(prefix: "权限试录", autoStopMinutes: 0)
            guard isRecording else { return }
            statusBanner = "正在试录 5 秒（请对着麦克风说句话测试音画与转写）…"
            try? await Task.sleep(nanoseconds: 5_200_000_000)
            if isRecording {
                await stopRecording()
            }
        }
    }

    func toggleRecording() {
        guard !isStartingOrStopping else { return }
        Task {
            if isRecording {
                await stopRecording()
            } else {
                await startRecordingInternal(prefix: "面试录像", autoStopMinutes: 0)
            }
        }
    }

    func transcribeExistingItem(_ item: RecordedInterviewItem) {
        guard !isTranscribing, let rolesURL = item.rolesAudioURL, FileManager.default.fileExists(atPath: rolesURL.path) else {
            statusBanner = "未找到对应的分声道音轨文件"
            return
        }
        let mdURL = item.videoURL.deletingPathExtension().appendingPathExtension("md")
        runTranscriptionTask(rolesAudioURL: rolesURL, videoURL: item.videoURL, markdownURL: mdURL)
    }

    private func startRecordingInternal(prefix: String, autoStopMinutes: Int) async {
        guard !isRecording, !isStartingOrStopping else { return }
        isStartingOrStopping = true
        defer { isStartingOrStopping = false }

        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
            refreshPermissions()
            if !screenPermissionGranted {
                statusBanner = "尚未授予录屏权限：请在弹出的系统设置中勾选 CleanQuit 后重试"
                openScreenRecordingSettings()
                return
            }
        }

        if captureMicrophone && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        refreshPermissions()

        do {
            try FileManager.default.createDirectory(at: Self.outputDirectoryURL, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: Self.tracksSubdirectoryURL, withIntermediateDirectories: true)
        } catch {
            statusBanner = "创建录像目录失败：\(error.localizedDescription)"
            return
        }

        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let stamp = df.string(from: Date())
        let baseName = "\(prefix)_\(stamp)"
        let videoURL = Self.outputDirectoryURL.appendingPathComponent("\(baseName).mov")
        let rolesURL = Self.tracksSubdirectoryURL.appendingPathComponent("\(baseName).roles.m4a")

        let engine = RecordingPipelineEngine(
            videoURL: videoURL,
            rolesAudioURL: rolesURL,
            preset: qualityPreset,
            captureSystemAudio: captureSystemAudio,
            captureMicrophone: captureMicrophone,
            onMeterUpdate: { [weak self] sysLvl, micLvl in
                Task { @MainActor in
                    self?.systemAudioLevel = sysLvl
                    self?.micAudioLevel = micLvl
                }
            },
            onStreamError: { [weak self] msg in
                Task { @MainActor in
                    self?.statusBanner = msg
                    await self?.stopRecording()
                }
            }
        )

        do {
            try await engine.start()
            self.activeEngine = engine
            self.recordingStartedAt = Date()
            self.activeAutoStopMinutes = autoStopMinutes
            self.elapsedSeconds = 0
            self.liveFileSizeBytes = 0
            self.isRecording = true
            self.updateSleepAssertion()
            self.statusBanner = "正在轻量录制中（每 5 秒自动安全落盘）…"
        } catch {
            self.statusBanner = "启动录屏失败：\(error.localizedDescription)（请确认系统设置 -> 录屏权限已开启）"
        }
    }

    func stopRecording() async {
        guard isRecording, let engine = activeEngine else { return }
        isStartingOrStopping = true
        statusBanner = "正在封装保存录像文件…"

        let videoURL = engine.videoURL
        let rolesURL = engine.rolesAudioURL
        self.activeEngine = nil
        self.isRecording = false
        self.systemAudioLevel = 0
        self.micAudioLevel = 0
        self.activeAutoStopMinutes = 0
        self.recordingStartedAt = nil
        self.updateSleepAssertion()

        await engine.stop()
        isStartingOrStopping = false
        reloadRecentRecordings()

        let sizeStr = (try? FileManager.default.attributesOfItem(atPath: videoURL.path)[.size] as? UInt64)
            .map { MemoryFormatter.string(fromBytes: $0) } ?? ""
        statusBanner = "录像已保存：\(videoURL.lastPathComponent)（\(sizeStr)）"

        if autoTranscribeOnStop && FileManager.default.fileExists(atPath: rolesURL.path) {
            let mdURL = videoURL.deletingPathExtension().appendingPathExtension("md")
            runTranscriptionTask(rolesAudioURL: rolesURL, videoURL: videoURL, markdownURL: mdURL)
        }
    }

    private func runTranscriptionTask(rolesAudioURL: URL, videoURL: URL, markdownURL: URL) {
        isTranscribing = true
        let service = transcriptService
        Task { [weak self] in
            do {
                let outURL = try await Task.detached(priority: .utility) {
                    try await service.transcribeRoleSeparatedAudio(
                        rolesAudioURL: rolesAudioURL,
                        videoURL: videoURL,
                        outputMarkdownURL: markdownURL,
                        onProgress: { msg in
                            Task { @MainActor [weak self] in
                                self?.statusBanner = msg
                            }
                        }
                    )
                }.value
                guard let self else { return }
                self.isTranscribing = false
                self.reloadRecentRecordings()
                self.statusBanner = "已生成分角色面试逐字稿：\(outURL.lastPathComponent)"
            } catch {
                guard let self else { return }
                self.isTranscribing = false
                self.statusBanner = "录像已保存；语音转文字跳过：\(error.localizedDescription)"
            }
        }
    }

    func reloadRecentRecordings() {
        let dir = Self.outputDirectoryURL
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            recentRecordings = []
            return
        }

        let movs = urls.filter { $0.pathExtension.lowercased() == "mov" || $0.pathExtension.lowercased() == "mp4" }
        var items: [RecordedInterviewItem] = []

        for url in movs {
            let vals = try? url.resourceValues(forKeys: [.creationDateKey, .fileSizeKey])
            let created = vals?.creationDate ?? Date.distantPast
            let size = UInt64(max(0, vals?.fileSize ?? 0))
            let stem = url.deletingPathExtension().lastPathComponent
            let rolesCandidate = Self.tracksSubdirectoryURL.appendingPathComponent("\(stem).roles.m4a")
            let mdCandidate = dir.appendingPathComponent("\(stem).md")

            items.append(
                RecordedInterviewItem(
                    videoURL: url,
                    rolesAudioURL: FileManager.default.fileExists(atPath: rolesCandidate.path) ? rolesCandidate : nil,
                    transcriptURL: FileManager.default.fileExists(atPath: mdCandidate.path) ? mdCandidate : nil,
                    createdAt: created,
                    fileSizeBytes: size
                )
            )
        }

        items.sort { $0.createdAt > $1.createdAt }
        recentRecordings = Array(items.prefix(6))
    }

    private func handleOneSecondTick() {
        if isRecording, let started = recordingStartedAt {
            elapsedSeconds = max(0, Int(Date().timeIntervalSince(started)))
            if elapsedSeconds % 3 == 0, let url = activeEngine?.videoURL,
               let sz = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) {
                liveFileSizeBytes = sz
            }
            if activeAutoStopMinutes > 0 && elapsedSeconds >= activeAutoStopMinutes * 60 {
                Task { await stopRecording() }
                return
            }
        }

        if scheduleConfig.isEnabled {
            let now = Date()
            let remaining = scheduleConfig.targetDate.timeIntervalSince(now)
            if remaining <= 0 && remaining > -1800 && !isRecording && !isStartingOrStopping {
                let stopMins = scheduleConfig.autoStopMinutes
                scheduleConfig.isEnabled = false
                Task {
                    await startRecordingInternal(prefix: "预约面试录像", autoStopMinutes: stopMins)
                }
            } else if remaining > 0 {
                let totalMins = Int(remaining) / 60
                let hrs = totalMins / 60
                let mins = totalMins % 60
                let secs = Int(remaining) % 60
                if hrs > 0 {
                    scheduleCountdownText = "距自动开录还有 \(hrs) 小时 \(mins) 分"
                } else if mins > 0 {
                    scheduleCountdownText = "距自动开录还有 \(mins) 分 \(secs) 秒"
                } else {
                    scheduleCountdownText = "即将自动开录（\(secs) 秒）"
                }
            } else {
                scheduleCountdownText = "预约时间已过，请重新设定时间"
            }
        } else {
            scheduleCountdownText = nil
        }
    }

    private func updateSleepAssertion() {
        if let existing = sleepActivity {
            ProcessInfo.processInfo.endActivity(existing)
            sleepActivity = nil
        }
        if isRecording {
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .idleDisplaySleepDisabled],
                reason: "CleanQuit 正在录制面试画面与音频"
            )
        } else if scheduleConfig.isEnabled && scheduleConfig.targetDate.timeIntervalSinceNow > 0 &&
                    scheduleConfig.targetDate.timeIntervalSinceNow < 36 * 3600 {
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled],
                reason: "CleanQuit 等待定时自动开启面试录制"
            )
        }
    }

    private func persistSchedule() {
        if let data = try? JSONEncoder().encode(scheduleConfig) {
            defaults.set(data, forKey: Keys.scheduleConfig)
        }
    }
}
