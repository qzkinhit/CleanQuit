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
    let folderName: String?
    let createdAt: Date
    let fileSizeBytes: UInt64

    var id: String { videoURL.path }

    var displayName: String {
        videoURL.deletingPathExtension().lastPathComponent
    }

    var parentFolderURL: URL {
        videoURL.deletingLastPathComponent()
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
    private var pixelAdaptor: AVAssetWriterInputPixelBufferAdaptor?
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
    private var videoKeepaliveTimer: DispatchSourceTimer?
    private var audioFormatDesc: CMAudioFormatDescription?

    private var sessionStarted = false
    private var isStopping = false
    private var startPTS: CMTime = .zero
    private var lastVideoPTS: CMTime = .zero
    private var lastCopiedPixelBuffer: CVPixelBuffer?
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
        // Ample IOSurface pool headroom so DingTalk screen sharing + encoder never starve ScreenCaptureKit.
        config.queueDepth = 8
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

        startVideoKeepaliveTimer()
        if captureSysAudio || captureMic {
            startAudioMixerTimer()
        }
    }

    func stop() async {
        videoQueue.sync {
            isStopping = true
            videoKeepaliveTimer?.cancel()
            videoKeepaliveTimer = nil
            lastCopiedPixelBuffer = nil
        }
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
            AVVideoMaxKeyFrameIntervalKey: Int(preset.fps * 2),
            AVVideoExpectedSourceFrameRateKey: Int(preset.fps),
            // Critical: disable B-frame lookahead retention so frames encode immediately without holding IOSurfaces.
            AVVideoAllowFrameReorderingKey: false
        ]
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compressionProps
        ]
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vIn.expectsMediaDataInRealTime = true
        let adaptorAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vIn,
            sourcePixelBufferAttributes: adaptorAttrs
        )
        if vWriter.canAdd(vIn) { vWriter.add(vIn) }
        self.pixelAdaptor = adaptor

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

    private func startVideoKeepaliveTimer() {
        let timer = DispatchSource.makeTimerSource(queue: videoQueue)
        timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            self?.emitKeepaliveVideoFrameIfNeeded()
        }
        self.videoKeepaliveTimer = timer
        timer.resume()
    }

    private func emitKeepaliveVideoFrameIfNeeded() {
        guard !isStopping,
              sessionStarted,
              let lastBuf = lastCopiedPixelBuffer,
              let vWriter = videoWriter,
              vWriter.status == .writing,
              let vIn = videoInput,
              vIn.isReadyForMoreMediaData,
              let adaptor = pixelAdaptor else {
            return
        }
        let nowPTS = CMClockGetTime(CMClockGetHostTimeClock())
        let gap = CMTimeGetSeconds(CMTimeSubtract(nowPTS, lastVideoPTS))
        guard gap >= 0.95 else { return }
        if adaptor.append(lastBuf, withPresentationTime: nowPTS) {
            lastVideoPTS = nowPTS
        }
    }

    private func handleVideoSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard !isStopping,
              sampleBuffer.isValid,
              CMSampleBufferDataIsReady(sampleBuffer),
              let srcPixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let vWriter = videoWriter,
              let vIn = videoInput,
              let adaptor = pixelAdaptor else {
            return
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if !sessionStarted {
            vWriter.startSession(atSourceTime: pts)
            rolesAudioWriter?.startSession(atSourceTime: pts)
            startPTS = pts
            lastVideoPTS = CMTimeSubtract(pts, CMTime(value: 1, timescale: 600))
            sessionStarted = true
            audioQueue.async { [weak self] in
                self?.sysRing.clear()
                self?.micRing.clear()
            }
        }

        guard vWriter.status == .writing,
              vIn.isReadyForMoreMediaData,
              CMTimeCompare(pts, lastVideoPTS) > 0 else {
            return
        }

        // Copy out of ScreenCaptureKit's IOSurface into AVAssetWriter's pool immediately so SCStream never starves,
        // even when DingTalk screen sharing creates competing SCStream compositors.
        let bufferToAppend = Self.cloneNV12PixelBuffer(srcPixelBuffer, pool: adaptor.pixelBufferPool) ?? srcPixelBuffer
        if adaptor.append(bufferToAppend, withPresentationTime: pts) {
            lastVideoPTS = pts
            lastCopiedPixelBuffer = bufferToAppend
        }
    }

    private static func cloneNV12PixelBuffer(_ src: CVPixelBuffer, pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        var dstOpt: CVPixelBuffer?
        if let pool {
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dstOpt)
        }
        if dstOpt == nil {
            let w = CVPixelBufferGetWidth(src)
            let h = CVPixelBufferGetHeight(src)
            let fmt = CVPixelBufferGetPixelFormatType(src)
            CVPixelBufferCreate(kCFAllocatorDefault, w, h, fmt, nil, &dstOpt)
        }
        guard let dst = dstOpt else { return nil }

        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }

        let planeCount = CVPixelBufferGetPlaneCount(src)
        if planeCount > 0 {
            for plane in 0..<planeCount {
                guard let sBase = CVPixelBufferGetBaseAddressOfPlane(src, plane),
                      let dBase = CVPixelBufferGetBaseAddressOfPlane(dst, plane) else {
                    return nil
                }
                let sStride = CVPixelBufferGetBytesPerRowOfPlane(src, plane)
                let dStride = CVPixelBufferGetBytesPerRowOfPlane(dst, plane)
                let rows = CVPixelBufferGetHeightOfPlane(src, plane)
                let copyBytes = min(sStride, dStride)
                if sStride == dStride {
                    memcpy(dBase, sBase, rows * copyBytes)
                } else {
                    for r in 0..<rows {
                        memcpy(dBase.advanced(by: r * dStride), sBase.advanced(by: r * sStride), copyBytes)
                    }
                }
            }
        } else if let sBase = CVPixelBufferGetBaseAddress(src),
                  let dBase = CVPixelBufferGetBaseAddress(dst) {
            let rows = CVPixelBufferGetHeight(src)
            let sStride = CVPixelBufferGetBytesPerRow(src)
            let dStride = CVPixelBufferGetBytesPerRow(dst)
            let copyBytes = min(sStride, dStride)
            for r in 0..<rows {
                memcpy(dBase.advanced(by: r * dStride), sBase.advanced(by: r * sStride), copyBytes)
            }
        }
        return dst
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

enum QuickScreenshotMode: Equatable, Sendable {
    case interactiveArea
    case silentFullScreen

    var fileTag: String {
        switch self {
        case .interactiveArea: return "框选"
        case .silentFullScreen: return "快拍"
        }
    }

    var markdownLabel: String {
        switch self {
        case .interactiveArea: return "框选截图"
        case .silentFullScreen: return "静默快拍"
        }
    }

    func screencaptureFlags(displayIndex: Int) -> [String] {
        switch self {
        case .interactiveArea:
            return ["-i", "-x"]
        case .silentFullScreen:
            return ["-D", "\(max(1, displayIndex))", "-x"]
        }
    }
}

@MainActor
final class InterviewRecorderService: ObservableObject {
    @Published var isRecording: Bool = false
    @Published var isStartingOrStopping: Bool = false
    @Published var isTranscribing: Bool = false
    @Published var isInstallingASRModel: Bool = false
    @Published var hasSenseVoiceReady: Bool = InterviewTranscriptService.hasLocalSenseVoiceEngine
    @Published var areaHotkeyDisplay: String = "⌥⌘A"
    @Published var fullHotkeyDisplay: String = "⌥⌘S"
    @Published var latestScreenshotURL: URL?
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
    @Published var sessionFolderName: String {
        didSet { defaults.set(sessionFolderName, forKey: Keys.sessionFolderName) }
    }
    @Published var customRoundName: String {
        didSet { defaults.set(customRoundName, forKey: Keys.customRoundName) }
    }
    @Published var scheduleConfig: RecordingScheduleConfig {
        didSet {
            persistSchedule()
            updateSleepAssertion()
        }
    }

    @Published var recentRecordings: [RecordedInterviewItem] = []
    @Published var latestTestRecording: RecordedInterviewItem?
    @Published var statusBanner: String?
    @Published var scheduleCountdownText: String?

    private let defaults: UserDefaults
    private let transcriptService = InterviewTranscriptService()
    private var activeEngine: RecordingPipelineEngine?
    private var recordingStartedAt: Date?
    private var activeAutoStopMinutes: Int = 0
    private var activeRecordingIsTest: Bool = false
    private var activeSessionDir: URL?
    private var activeSessionPrefix: String?
    private var activeSessionScreenshots: [CapturedInterviewSnapshot] = []
    private var tickTimer: Timer?
    private var sleepActivity: NSObjectProtocol?
    private let enableLiveProcessHooks: Bool
    private var didCallCGRequestOnce: Bool = false
    private var isProbingLivePermission: Bool = false
    private var permissionWatchUntil: Date = .distantPast
    private let suppressAutoRelaunch: Bool = CommandLine.arguments.contains("--activated-screen-permission")

    private enum Keys {
        static let qualityPreset = "cleanquit.recorder.qualityPreset"
        static let captureSystemAudio = "cleanquit.recorder.captureSystemAudio"
        static let captureMicrophone = "cleanquit.recorder.captureMicrophone"
        static let autoTranscribeOnStop = "cleanquit.recorder.autoTranscribeOnStop"
        static let sessionFolderName = "cleanquit.recorder.sessionFolderName"
        static let customRoundName = "cleanquit.recorder.customRoundName"
        static let scheduleConfig = "cleanquit.recorder.scheduleConfig"
    }

    nonisolated static let testSubfolderName = "测试"

    nonisolated static var outputDirectoryURL: URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Movies")
        return movies.appendingPathComponent("CleanQuit面试录像", isDirectory: true)
    }

    nonisolated static var testOutputDirectoryURL: URL {
        outputDirectoryURL.appendingPathComponent(testSubfolderName, isDirectory: true)
    }

    nonisolated static var tracksSubdirectoryURL: URL {
        outputDirectoryURL.appendingPathComponent(".tracks", isDirectory: true)
    }

    nonisolated static func sanitizeFolderName(_ raw: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:\0")
        let cleaned = raw
            .components(separatedBy: illegal)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if cleaned == testSubfolderName {
            return "\(cleaned)_正式"
        }
        return cleaned
    }

    nonisolated static func deriveBrandStem(from folderLabel: String) -> String {
        if folderLabel.hasPrefix("面试_") {
            return "面试"
        }
        if folderLabel.hasSuffix("面试") && folderLabel.count > 2 {
            return String(folderLabel.dropLast(2))
        }
        return folderLabel
    }

    nonisolated static func chineseRoundLabel(_ index: Int) -> String {
        let numerals = ["一面", "二面", "三面", "四面", "五面", "六面", "七面", "八面", "九面", "十面"]
        if index >= 1 && index <= numerals.count {
            return numerals[index - 1]
        }
        return "第\(max(1, index))面"
    }

    nonisolated static func parseRoundIndex(in fileNameStem: String) -> Int? {
        if let regex = try? NSRegularExpression(pattern: #"第(\d+)面"#) {
            let range = NSRange(fileNameStem.startIndex..<fileNameStem.endIndex, in: fileNameStem)
            if let match = regex.firstMatch(in: fileNameStem, options: [], range: range),
               let numRange = Range(match.range(at: 1), in: fileNameStem),
               let val = Int(fileNameStem[numRange]), val > 0 {
                return val
            }
        }
        let orderedTokens: [(String, Int)] = [
            ("十面", 10), ("九面", 9), ("八面", 8), ("七面", 7), ("六面", 6),
            ("五面", 5), ("四面", 4), ("三面", 3), ("二面", 2), ("一面", 1)
        ]
        for (token, idx) in orderedTokens where fileNameStem.contains(token) {
            return idx
        }
        if let regex = try? NSRegularExpression(pattern: #"(?:^|[^0-9])(\d+)面"#) {
            let range = NSRange(fileNameStem.startIndex..<fileNameStem.endIndex, in: fileNameStem)
            if let match = regex.firstMatch(in: fileNameStem, options: [], range: range),
               let numRange = Range(match.range(at: 1), in: fileNameStem),
               let val = Int(fileNameStem[numRange]), val > 0 {
                return val
            }
        }
        return nil
    }

    nonisolated static func nextRoundNumber(in folderURL: URL) -> Int {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return 1
        }
        let videoStems = urls.compactMap { url -> String? in
            let ext = url.pathExtension.lowercased()
            guard ext == "mov" || ext == "mp4" else { return nil }
            return url.deletingPathExtension().lastPathComponent
        }
        let existingCount = videoStems.count
        let highestParsed = videoStems.compactMap { parseRoundIndex(in: $0) }.max() ?? 0
        return max(existingCount, highestParsed) + 1
    }

    nonisolated static func resolveFormalSessionDirectory(
        baseDir: URL = outputDirectoryURL,
        customFolderName: String,
        customRoundName: String = "",
        now: Date = Date()
    ) -> (folderURL: URL, folderLabel: String, filePrefix: String, autoRoundLabel: String) {
        let sanitizedFolder = sanitizeFolderName(customFolderName)
        let folderLabel: String
        if !sanitizedFolder.isEmpty {
            folderLabel = sanitizedFolder
        } else {
            let df = DateFormatter()
            df.dateFormat = "yyyy-MM-dd"
            folderLabel = "面试_\(df.string(from: now))"
        }
        let folderURL = baseDir.appendingPathComponent(folderLabel, isDirectory: true)
        let brandStem = deriveBrandStem(from: folderLabel)
        let autoRound = chineseRoundLabel(nextRoundNumber(in: folderURL))

        let sanitizedRound = sanitizeFolderName(customRoundName)
        let filePrefix: String
        if !sanitizedRound.isEmpty {
            if sanitizedRound.hasPrefix(brandStem) || brandStem.isEmpty {
                filePrefix = sanitizedRound
            } else {
                filePrefix = "\(brandStem)\(sanitizedRound)"
            }
        } else {
            filePrefix = "\(brandStem)\(autoRound)"
        }
        return (folderURL, folderLabel, filePrefix, autoRound)
    }

    var nextFormalRecordingPreview: (folderLabel: String, filePrefix: String, autoRoundLabel: String) {
        let resolved = Self.resolveFormalSessionDirectory(
            customFolderName: sessionFolderName,
            customRoundName: customRoundName
        )
        return (resolved.folderLabel, resolved.filePrefix, resolved.autoRoundLabel)
    }

    init(defaults: UserDefaults = .standard, startTimers: Bool = true) {
        self.defaults = defaults
        self.enableLiveProcessHooks = startTimers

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
        self.sessionFolderName = defaults.string(forKey: Keys.sessionFolderName) ?? ""
        self.customRoundName = defaults.string(forKey: Keys.customRoundName) ?? ""

        if let data = defaults.data(forKey: Keys.scheduleConfig),
           let decoded = try? JSONDecoder().decode(RecordingScheduleConfig.self, from: data) {
            self.scheduleConfig = decoded
        } else {
            self.scheduleConfig = .defaultTomorrowThreePM()
        }

        if startTimers {
            Self.migrateLegacyTestRecordingsIfNeeded()
        }
        refreshPermissions()
        reloadRecentRecordings()
        updateSleepAssertion()

        if startTimers && CommandLine.arguments.contains("--activated-screen-permission") && screenPermissionGranted {
            statusBanner = "录屏与快捷截图权限已激活生效（固定本地证书签名，后续更新永久免重复授权）"
        }

        if startTimers && CommandLine.arguments.contains("--request-screen-once") && !screenPermissionGranted {
            didCallCGRequestOnce = true
            _ = CGRequestScreenCaptureAccess()
            permissionWatchUntil = Date().addingTimeInterval(180)
            openScreenRecordingSettings()
            statusBanner = "已清理旧权限缓存：请在弹出的系统设置「录屏与系统录音」中打开 CleanQuit 开关（开启后软件将自动重启生效）"
        }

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
        hasSenseVoiceReady = InterviewTranscriptService.hasLocalSenseVoiceEngine

        if enableLiveProcessHooks && !screenPermissionGranted && !suppressAutoRelaunch {
            checkAndAutoRelaunchIfPermissionNewlyGranted()
        }
    }

    /// Spawns a <10ms fresh child process (`--probe-screen-access`) to query live `tccd` state without SkyLight's
    /// per-process cache and without ever triggering a permission dialog.
    private nonisolated static func probeLiveScreenAccessInFreshProcess() -> Bool {
        guard let exeURL = Bundle.main.executableURL,
              exeURL.path.contains(".app/Contents/MacOS/") else {
            return CGPreflightScreenCaptureAccess()
        }
        let proc = Process()
        proc.executableURL = exeURL
        proc.arguments = ["--probe-screen-access"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func checkAndAutoRelaunchIfPermissionNewlyGranted() {
        guard enableLiveProcessHooks, !isProbingLivePermission, !screenPermissionGranted, !suppressAutoRelaunch else {
            return
        }
        isProbingLivePermission = true
        Task { [weak self] in
            let liveGranted = await Task.detached(priority: .utility) {
                Self.probeLiveScreenAccessInFreshProcess()
            }.value
            guard let self else { return }
            self.isProbingLivePermission = false
            if liveGranted && !self.isRecording {
                self.relaunchAppBundle(extraArgs: ["--activated-screen-permission"])
            }
        }
    }

    private func relaunchAppBundle(extraArgs: [String] = []) {
        let bundlePath = Bundle.main.bundleURL.path.hasSuffix(".app")
            ? Bundle.main.bundleURL.path
            : "/Applications/CleanQuit.app"
        guard FileManager.default.fileExists(atPath: bundlePath) else { return }

        let escapedArgs = extraArgs.map { "\"\($0)\"" }.joined(separator: " ")
        let argsClause = escapedArgs.isEmpty ? "" : " --args \(escapedArgs)"
        let script = "sleep 0.35; /usr/bin/open -n \"\(bundlePath)\"\(argsClause)"

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", script]
        try? proc.run()
        NSApplication.shared.terminate(nil)
    }

    private func guideUserToGrantScreenPermission(reason: String) {
        permissionWatchUntil = Date().addingTimeInterval(180)
        if !didCallCGRequestOnce {
            didCallCGRequestOnce = true
            _ = CGRequestScreenCaptureAccess()
        }
        openScreenRecordingSettings()
        statusBanner = "\(reason)：请在系统设置「录屏与系统录音」中打开 CleanQuit（开启后自动重启生效；若开关已开仍提示，请点面板「修复权限」）"
    }

    /// Clears stale ad-hoc CDHash records in macOS TCC for `io.github.cleanquit.app` and relaunches cleanly so
    /// System Settings binds directly to CleanQuit's persistent local developer certificate.
    func resetAndRepairScreenPermission() {
        guard !isRecording else { return }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        proc.arguments = ["reset", "ScreenCapture", "io.github.cleanquit.app"]
        try? proc.run()
        proc.waitUntilExit()
        relaunchAppBundle(extraArgs: ["--request-screen-once"])
    }

    private static func activeDisplayIndexForMouse() -> Int {
        let mouseLoc = NSEvent.mouseLocation
        for (idx, screen) in NSScreen.screens.enumerated() where NSMouseInRect(mouseLoc, screen.frame, false) {
            return idx + 1
        }
        return 1
    }

    func installOfflineASRModel() {
        guard !isInstallingASRModel else { return }
        if InterviewTranscriptService.hasLocalSenseVoiceEngine {
            hasSenseVoiceReady = true
            statusBanner = "SenseVoiceSmall 离线大模型已就绪（录制期 0 内存驻留，停录后自动高精度分角色转写）"
            return
        }
        isInstallingASRModel = true
        statusBanner = "正在准备自动配置 SenseVoiceSmall + Silero VAD 离线语音大模型…"
        let reportProgress: @Sendable (String) -> Void = { [weak self] msg in
            Task { @MainActor in
                self?.statusBanner = msg
            }
        }
        Task { [weak self] in
            do {
                try await Task.detached(priority: .utility) {
                    try InterviewTranscriptService.installLocalSenseVoiceEngine(onProgress: reportProgress)
                }.value
                guard let self else { return }
                self.isInstallingASRModel = false
                self.hasSenseVoiceReady = InterviewTranscriptService.hasLocalSenseVoiceEngine
                self.statusBanner = "SenseVoiceSmall 离线大模型一键配置成功！后续录屏停录后将自动输出高精度双角色 .md"
            } catch {
                guard let self else { return }
                self.isInstallingASRModel = false
                self.statusBanner = error.localizedDescription
            }
        }
    }

    nonisolated static func resolveScreenshotOutputURL(
        baseDir: URL = outputDirectoryURL,
        customFolderName: String,
        customRoundName: String = "",
        activeSessionDir: URL? = nil,
        activePrefix: String? = nil,
        elapsedSeconds: Int? = nil,
        mode: QuickScreenshotMode,
        now: Date = Date()
    ) -> (screenshotsDir: URL, fileURL: URL, folderLabel: String) {
        let targetSessionDir: URL
        let prefix: String
        let folderLabel: String

        if let activeSessionDir, let activePrefix, !activePrefix.isEmpty {
            targetSessionDir = activeSessionDir
            prefix = activePrefix
            folderLabel = activeSessionDir.lastPathComponent
        } else {
            let resolved = resolveFormalSessionDirectory(
                baseDir: baseDir,
                customFolderName: customFolderName,
                customRoundName: customRoundName,
                now: now
            )
            targetSessionDir = resolved.folderURL
            prefix = resolved.filePrefix
            folderLabel = resolved.folderLabel
        }

        let screenshotsDir = targetSessionDir.appendingPathComponent("截图", isDirectory: true)
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let stamp = df.string(from: now)

        let elapsedPart: String
        if let elapsed = elapsedSeconds, elapsed >= 0 {
            let m = elapsed / 60
            let s = elapsed % 60
            elapsedPart = String(format: "_%02dm%02ds", m, s)
        } else {
            elapsedPart = ""
        }

        let fileName = "\(prefix)\(elapsedPart)_\(mode.fileTag)_\(stamp).png"
        return (screenshotsDir, screenshotsDir.appendingPathComponent(fileName), folderLabel)
    }

    func openScreenshotsFolder() {
        let resolved = Self.resolveScreenshotOutputURL(
            customFolderName: sessionFolderName,
            customRoundName: customRoundName,
            activeSessionDir: isRecording && !activeRecordingIsTest ? activeSessionDir : nil,
            activePrefix: isRecording && !activeRecordingIsTest ? activeSessionPrefix : nil,
            mode: .silentFullScreen
        )
        try? FileManager.default.createDirectory(at: resolved.screenshotsDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(resolved.screenshotsDir)
    }

    func captureQuickScreenshot(mode: QuickScreenshotMode, dismissPopoverFirst: Bool) {
        if !CGPreflightScreenCaptureAccess() {
            Task { [weak self] in
                guard let self else { return }
                let liveGranted = await Task.detached(priority: .userInitiated) {
                    Self.probeLiveScreenAccessInFreshProcess()
                }.value
                if liveGranted && !self.suppressAutoRelaunch {
                    self.relaunchAppBundle(extraArgs: ["--activated-screen-permission"])
                } else {
                    self.guideUserToGrantScreenPermission(reason: "快捷截图需要「录屏与系统录音」权限才能截取应用窗口（否则系统仅返回桌面壁纸）")
                }
            }
            return
        }

        let currentElapsed: Int? = isRecording ? elapsedSeconds : nil
        let currentSessionDir: URL? = (isRecording && !activeRecordingIsTest) ? activeSessionDir : nil
        let currentPrefix: String? = (isRecording && !activeRecordingIsTest) ? activeSessionPrefix : nil
        let resolved = Self.resolveScreenshotOutputURL(
            customFolderName: sessionFolderName,
            customRoundName: customRoundName,
            activeSessionDir: currentSessionDir,
            activePrefix: currentPrefix,
            elapsedSeconds: currentElapsed,
            mode: mode
        )
        let displayIdx = Self.activeDisplayIndexForMouse()

        if dismissPopoverFirst {
            for window in NSApp.windows where window.isVisible {
                let cls = String(describing: type(of: window))
                if window.level != .statusBar && !cls.contains("StatusBar") {
                    window.orderOut(nil)
                }
            }
        }

        Task { [weak self] in
            if dismissPopoverFirst {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            let fileURL = resolved.fileURL
            let shotsDir = resolved.screenshotsDir
            let flags = mode.screencaptureFlags(displayIndex: displayIdx)
            let captured = await Task.detached(priority: .userInitiated) { () -> Bool in
                try? FileManager.default.createDirectory(at: shotsDir, withIntermediateDirectories: true)
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                proc.arguments = flags + [fileURL.path]
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    return proc.terminationStatus == 0 && FileManager.default.fileExists(atPath: fileURL.path)
                } catch {
                    return false
                }
            }.value

            guard let self, captured else { return }

            if let image = NSImage(contentsOf: fileURL) {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.writeObjects([image])
            }
            self.latestScreenshotURL = fileURL
            if self.isRecording && !self.activeRecordingIsTest {
                self.activeSessionScreenshots.append(
                    CapturedInterviewSnapshot(
                        elapsedSeconds: currentElapsed,
                        modeLabel: mode.markdownLabel,
                        fileURL: fileURL
                    )
                )
            }
            self.statusBanner = "已\(mode.markdownLabel)并复制剪贴板：\(resolved.folderLabel)/截图/\(fileURL.lastPathComponent)"
        }
    }

    func requestPermissionsInteractively() {
        Task { [weak self] in
            guard let self else { return }
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
            }
            if !InterviewTranscriptService.hasLocalSenseVoiceEngine &&
                InterviewTranscriptService.authorizationStatus() == .notDetermined {
                _ = await InterviewTranscriptService.requestAuthorization()
            }
            if !CGPreflightScreenCaptureAccess() {
                let liveGranted = await Task.detached(priority: .userInitiated) {
                    Self.probeLiveScreenAccessInFreshProcess()
                }.value
                if liveGranted && !self.suppressAutoRelaunch {
                    self.relaunchAppBundle(extraArgs: ["--activated-screen-permission"])
                    return
                }
                self.guideUserToGrantScreenPermission(reason: "需要开启录屏与截屏权限")
                self.refreshPermissions()
                return
            }
            self.refreshPermissions()
            self.statusBanner = "录屏、快捷截图与麦克风权限均已就绪"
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

    func openCurrentSessionFolder() {
        let resolved = Self.resolveFormalSessionDirectory(
            customFolderName: sessionFolderName,
            customRoundName: customRoundName
        )
        try? FileManager.default.createDirectory(at: resolved.folderURL, withIntermediateDirectories: true)
        NSWorkspace.shared.open(resolved.folderURL)
    }

    func openTestOutputFolder() {
        let dir = Self.testOutputDirectoryURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    func openFile(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    nonisolated static func migrateLegacyTestRecordingsIfNeeded(baseDir: URL = outputDirectoryURL) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: baseDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return
        }
        let legacyTests = entries.filter { $0.lastPathComponent.hasPrefix("权限试录_") }
        let oldNamedTestDir = baseDir.appendingPathComponent("5秒试录测试", isDirectory: true)
        let hasOldTestDir = fm.fileExists(atPath: oldNamedTestDir.path)
        guard !legacyTests.isEmpty || hasOldTestDir else { return }

        let testDir = baseDir.appendingPathComponent(testSubfolderName, isDirectory: true)
        let testTracksDir = testDir.appendingPathComponent(".tracks", isDirectory: true)
        try? fm.createDirectory(at: testTracksDir, withIntermediateDirectories: true)

        if hasOldTestDir, let oldEntries = try? fm.contentsOfDirectory(at: oldNamedTestDir, includingPropertiesForKeys: nil, options: []) {
            for item in oldEntries {
                if item.lastPathComponent == ".tracks" {
                    if let trackFiles = try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: nil, options: []) {
                        for tf in trackFiles {
                            let dest = testTracksDir.appendingPathComponent(tf.lastPathComponent)
                            if !fm.fileExists(atPath: dest.path) {
                                try? fm.moveItem(at: tf, to: dest)
                            }
                        }
                    }
                } else {
                    let dest = testDir.appendingPathComponent(item.lastPathComponent)
                    if !fm.fileExists(atPath: dest.path) {
                        try? fm.moveItem(at: item, to: dest)
                    }
                }
            }
            try? fm.removeItem(at: oldNamedTestDir)
        }

        for fileURL in legacyTests {
            let dest = testDir.appendingPathComponent(fileURL.lastPathComponent)
            if !fm.fileExists(atPath: dest.path) {
                try? fm.moveItem(at: fileURL, to: dest)
            }
            if fileURL.pathExtension.lowercased() == "mov" {
                let stem = fileURL.deletingPathExtension().lastPathComponent
                let legacyRoles = baseDir.appendingPathComponent(".tracks/\(stem).roles.m4a")
                let destRoles = testTracksDir.appendingPathComponent("\(stem).roles.m4a")
                if fm.fileExists(atPath: legacyRoles.path) && !fm.fileExists(atPath: destRoles.path) {
                    try? fm.moveItem(at: legacyRoles, to: destRoles)
                }
            }
        }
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
            let resolved = Self.resolveFormalSessionDirectory(
                customFolderName: sessionFolderName,
                customRoundName: customRoundName,
                now: target
            )
            statusBanner = "已开启定时录屏：将于 \(df.string(from: target)) 自动录为「\(resolved.folderLabel)/\(resolved.filePrefix)」"
        }
    }

    func runFiveSecondSelfTest() {
        guard !isRecording, !isStartingOrStopping else { return }
        Task {
            await startRecordingInternal(isTestRecording: true, autoStopMinutes: 0)
            guard isRecording else { return }
            statusBanner = "正在试录 5 秒（文件将单独存入「\(Self.testSubfolderName)」子目录）…"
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
                await startRecordingInternal(isTestRecording: false, autoStopMinutes: 0)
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

    private func startRecordingInternal(isTestRecording: Bool, autoStopMinutes: Int) async {
        guard !isRecording, !isStartingOrStopping else { return }
        isStartingOrStopping = true
        defer { isStartingOrStopping = false }

        if !CGPreflightScreenCaptureAccess() {
            let liveGranted = await Task.detached(priority: .userInitiated) {
                Self.probeLiveScreenAccessInFreshProcess()
            }.value
            if liveGranted && !suppressAutoRelaunch {
                relaunchAppBundle(extraArgs: ["--activated-screen-permission"])
                return
            }
            guideUserToGrantScreenPermission(reason: "尚未授予录屏权限")
            return
        }

        if captureMicrophone && AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        refreshPermissions()

        let now = Date()
        let sessionDir: URL
        let prefix: String
        let folderDisplayLabel: String

        if isTestRecording {
            sessionDir = Self.testOutputDirectoryURL
            prefix = "试录"
            folderDisplayLabel = Self.testSubfolderName
        } else {
            let resolved = Self.resolveFormalSessionDirectory(
                customFolderName: sessionFolderName,
                customRoundName: customRoundName,
                now: now
            )
            sessionDir = resolved.folderURL
            prefix = resolved.filePrefix
            folderDisplayLabel = resolved.folderLabel
        }
        let tracksDir = sessionDir.appendingPathComponent(".tracks", isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: tracksDir, withIntermediateDirectories: true)
        } catch {
            statusBanner = "创建录像目录失败：\(error.localizedDescription)"
            return
        }

        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let stamp = df.string(from: now)
        let baseName = "\(prefix)_\(stamp)"
        let videoURL = sessionDir.appendingPathComponent("\(baseName).mov")
        let rolesURL = tracksDir.appendingPathComponent("\(baseName).roles.m4a")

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
            self.recordingStartedAt = now
            self.activeAutoStopMinutes = autoStopMinutes
            self.activeRecordingIsTest = isTestRecording
            self.activeSessionDir = sessionDir
            self.activeSessionPrefix = prefix
            self.activeSessionScreenshots = []
            self.elapsedSeconds = 0
            self.liveFileSizeBytes = 0
            self.isRecording = true
            self.updateSleepAssertion()
            self.statusBanner = "正在录制至「\(folderDisplayLabel)」文件夹（每 5 秒自动安全落盘）…"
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
        let wasTest = activeRecordingIsTest
        let sessionShots = activeSessionScreenshots
        self.activeEngine = nil
        self.isRecording = false
        self.systemAudioLevel = 0
        self.micAudioLevel = 0
        self.activeAutoStopMinutes = 0
        self.activeRecordingIsTest = false
        self.activeSessionDir = nil
        self.activeSessionPrefix = nil
        self.activeSessionScreenshots = []
        self.recordingStartedAt = nil
        self.updateSleepAssertion()

        await engine.stop()
        if !wasTest && !customRoundName.isEmpty {
            // Reset one-off custom round override (e.g. "HR面") so subsequent recordings resume automatic round numbering.
            customRoundName = ""
        }
        isStartingOrStopping = false
        reloadRecentRecordings()

        let sizeStr = (try? FileManager.default.attributesOfItem(atPath: videoURL.path)[.size] as? UInt64)
            .map { MemoryFormatter.string(fromBytes: $0) } ?? ""
        let folderHint = wasTest ? "（已存入 \(Self.testSubfolderName)）" : "（位于「\(videoURL.deletingLastPathComponent().lastPathComponent)」）"
        statusBanner = "录像已保存：\(videoURL.lastPathComponent) · \(sizeStr)\(folderHint)"

        if autoTranscribeOnStop && FileManager.default.fileExists(atPath: rolesURL.path) {
            let mdURL = videoURL.deletingPathExtension().appendingPathExtension("md")
            runTranscriptionTask(rolesAudioURL: rolesURL, videoURL: videoURL, markdownURL: mdURL, snapshots: sessionShots)
        }
    }

    private func runTranscriptionTask(
        rolesAudioURL: URL,
        videoURL: URL,
        markdownURL: URL,
        snapshots: [CapturedInterviewSnapshot] = []
    ) {
        isTranscribing = true
        let service = transcriptService
        let reportProgress: @Sendable (String) -> Void = { [weak self] msg in
            Task { @MainActor in
                self?.statusBanner = msg
            }
        }
        Task { [weak self] in
            do {
                let outURL = try await Task.detached(priority: .utility) {
                    try await service.transcribeRoleSeparatedAudio(
                        rolesAudioURL: rolesAudioURL,
                        videoURL: videoURL,
                        outputMarkdownURL: markdownURL,
                        snapshots: snapshots,
                        onProgress: reportProgress
                    )
                }.value
                guard let self else { return }
                self.isTranscribing = false
                self.reloadRecentRecordings()
                self.statusBanner = "已生成逐字稿：\(outURL.deletingLastPathComponent().lastPathComponent)/\(outURL.lastPathComponent)"
            } catch {
                guard let self else { return }
                self.isTranscribing = false
                self.statusBanner = "录像已保存；语音转文字跳过：\(error.localizedDescription)"
            }
        }
    }

    func reloadRecentRecordings() {
        let rootDir = Self.outputDirectoryURL
        recentRecordings = Self.collectFormalRecordings(in: rootDir, limit: 8)
        let testItems = Self.collectRecordingsInSingleFolder(
            folderURL: Self.testOutputDirectoryURL,
            folderLabel: Self.testSubfolderName
        )
        latestTestRecording = testItems.sorted { $0.createdAt > $1.createdAt }.first
    }

    nonisolated static func collectFormalRecordings(in rootDir: URL, limit: Int = 8) -> [RecordedInterviewItem] {
        let fm = FileManager.default
        guard let topEntries = try? fm.contentsOfDirectory(
            at: rootDir,
            includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var items: [RecordedInterviewItem] = []

        for entry in topEntries {
            let name = entry.lastPathComponent
            if name == testSubfolderName { continue }

            let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir {
                items.append(contentsOf: collectRecordingsInSingleFolder(folderURL: entry, folderLabel: name))
            } else {
                let ext = entry.pathExtension.lowercased()
                guard ext == "mov" || ext == "mp4", !name.hasPrefix("权限试录_") else { continue }
                if let item = buildRecordedItem(videoURL: entry, folderURL: rootDir, folderLabel: nil) {
                    items.append(item)
                }
            }
        }

        items.sort { $0.createdAt > $1.createdAt }
        return Array(items.prefix(limit))
    }

    nonisolated private static func collectRecordingsInSingleFolder(folderURL: URL, folderLabel: String?) -> [RecordedInterviewItem] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls.compactMap { url in
            let ext = url.pathExtension.lowercased()
            guard ext == "mov" || ext == "mp4" else { return nil }
            return buildRecordedItem(videoURL: url, folderURL: folderURL, folderLabel: folderLabel)
        }
    }

    nonisolated private static func buildRecordedItem(videoURL: URL, folderURL: URL, folderLabel: String?) -> RecordedInterviewItem? {
        let vals = try? videoURL.resourceValues(forKeys: [.creationDateKey, .fileSizeKey])
        let created = vals?.creationDate ?? Date.distantPast
        let size = UInt64(max(0, vals?.fileSize ?? 0))
        let stem = videoURL.deletingPathExtension().lastPathComponent
        let localRoles = folderURL.appendingPathComponent(".tracks/\(stem).roles.m4a")
        let rootRoles = outputDirectoryURL.appendingPathComponent(".tracks/\(stem).roles.m4a")
        let resolvedRoles: URL?
        if FileManager.default.fileExists(atPath: localRoles.path) {
            resolvedRoles = localRoles
        } else if FileManager.default.fileExists(atPath: rootRoles.path) {
            resolvedRoles = rootRoles
        } else {
            resolvedRoles = nil
        }
        let mdCandidate = folderURL.appendingPathComponent("\(stem).md")

        return RecordedInterviewItem(
            videoURL: videoURL,
            rolesAudioURL: resolvedRoles,
            transcriptURL: FileManager.default.fileExists(atPath: mdCandidate.path) ? mdCandidate : nil,
            folderName: folderLabel,
            createdAt: created,
            fileSizeBytes: size
        )
    }

    private var tickCounter: Int = 0

    private func handleOneSecondTick() {
        tickCounter += 1
        if !screenPermissionGranted && Date() < permissionWatchUntil && tickCounter % 2 == 0 {
            checkAndAutoRelaunchIfPermissionNewlyGranted()
        }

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
                    await startRecordingInternal(isTestRecording: false, autoStopMinutes: stopMins)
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
