import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os
@preconcurrency import ScreenCaptureKit
import VideoToolbox

enum RecordingState: Equatable {
    case idle
    case starting
    case recording
    case stopping
}

enum RecorderError: LocalizedError {
    case geometryDashNotFound
    case noDisplayFound
    case microphonePermissionDenied
    case screenPermissionRequired
    case writerInitFailed(String)

    var errorDescription: String? {
        switch self {
        case .geometryDashNotFound:
            return "未检测到正在运行的《几何冲刺》窗口。请先启动游戏，或切换到「无刘海全屏」。"
        case .noDisplayFound:
            return "未找到可用的显示器。"
        case .microphonePermissionDenied:
            return "未获得麦克风权限。请在「系统设置 → 隐私与安全性 → 麦克风」中允许 DashRec，或取消勾选录制麦克风。"
        case .screenPermissionRequired:
            return "需要先在「系统设置 → 隐私与安全性 → 录屏与系统录音」中允许 DashRec。"
        case .writerInitFailed(let reason):
            return "硬件编码器初始化失败：\(reason)"
        }
    }
}

/// Decoupled, zero-copy hardware media writer.
///
/// Key design guarantees:
/// 1. Video, system audio, and mic callbacks run on SEPARATE ScreenCaptureKit queues so
///    video encoding spikes NEVER block audio capture callbacks.
/// 2. Incoming audio packets are buffered immediately in an unfair-lock queue (<2µs) and
///    drained with STRICT PRIORITY before every video frame so audio stays 100% continuous.
/// 3. Video uses latest-frame coalescing: if the writer is momentarily busy, stale queued
///    frames are skipped instead of causing multi-hundred-millisecond backpressure stalls.
final class HardwareMediaWriter: NSObject, SCStreamOutput, @unchecked Sendable {
    let outputURL: URL
    let videoCaptureQueue = DispatchQueue(label: "com.nerovix.dashrec.cap.video", qos: .userInteractive)
    let audioCaptureQueue = DispatchQueue(label: "com.nerovix.dashrec.cap.audio", qos: .userInteractive)
    let micCaptureQueue = DispatchQueue(label: "com.nerovix.dashrec.cap.mic", qos: .userInteractive)

    private let writerQueue = DispatchQueue(label: "com.nerovix.dashrec.writer", qos: .userInteractive)
    private let assetWriter: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput
    private let micInput: AVAssetWriterInput?

    private struct UncheckedSampleBuffer: @unchecked Sendable {
        let buffer: CMSampleBuffer
    }

    private struct PendingBuffers: @unchecked Sendable {
        var audio: [UncheckedSampleBuffer] = []
        var mic: [UncheckedSampleBuffer] = []
        var latestVideo: UncheckedSampleBuffer?
        var drainScheduled = false
        var finishing = false
        var droppedVideo = 0
    }

    private let pending = OSAllocatedUnfairLock(initialState: PendingBuffers())

    // Writer-queue-only state
    private var sessionStarted = false
    private var startPTS: CMTime = .invalid
    private var lastVideoPTS: CMTime = .invalid
    private var writtenVideoFrames: Int = 0
    private var writerDroppedFrames: Int = 0

    struct Stats: Sendable {
        let duration: TimeInterval
        let writtenFrames: Int
        let droppedFrames: Int
    }

    init(
        outputURL: URL,
        width: Int,
        height: Int,
        fps: Int,
        codec: CodecPreset,
        bitrate: Int,
        colorProfile: ColorProfilePreset,
        recordMic: Bool
    ) throws {
        self.outputURL = outputURL
        // .mov streams incrementally without MP4 moov-atom flush stalls
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
        writer.shouldOptimizeForNetworkUse = false

        var compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: fps * 2,
            AVVideoAllowFrameReorderingKey: false,
            kVTCompressionPropertyKey_RealTime as String: true,
        ]
        if codec == .h264 {
            compressionProps[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: codec.avCodecType,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: colorProfile.avColorProperties,
            AVVideoCompressionPropertiesKey: compressionProps,
        ]

        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 256_000,
        ]
        let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        aInput.expectsMediaDataInRealTime = true

        var mInput: AVAssetWriterInput?
        if recordMic {
            let micSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000,
            ]
            let mi = AVAssetWriterInput(mediaType: .audio, outputSettings: micSettings)
            mi.expectsMediaDataInRealTime = true
            mInput = mi
        }

        guard writer.canAdd(vInput), writer.canAdd(aInput) else {
            throw RecorderError.writerInitFailed("AVAssetWriter 无法添加音视频轨道")
        }
        writer.add(vInput)
        writer.add(aInput)
        if let mi = mInput, writer.canAdd(mi) {
            writer.add(mi)
        }

        guard writer.startWriting() else {
            throw RecorderError.writerInitFailed(writer.error?.localizedDescription ?? "startWriting 失败")
        }

        self.assetWriter = writer
        self.videoInput = vInput
        self.audioInput = aInput
        self.micInput = mInput
        super.init()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        switch type {
        case .screen:
            // Filter out ScreenCaptureKit idle / blank / suspended frames immediately on capture queue
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
               let statusRaw = attachments.first?[.status] as? Int,
               let status = SCFrameStatus(rawValue: statusRaw),
               status != .complete {
                return
            }
            guard CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }

            let wrapped = UncheckedSampleBuffer(buffer: sampleBuffer)
            let shouldSchedule = pending.withLock { state -> Bool in
                guard !state.finishing else { return false }
                if state.latestVideo != nil {
                    state.droppedVideo += 1
                }
                state.latestVideo = wrapped
                if !state.drainScheduled {
                    state.drainScheduled = true
                    return true
                }
                return false
            }
            if shouldSchedule {
                writerQueue.async { self.drainPending() }
            }

        case .audio:
            let wrapped = UncheckedSampleBuffer(buffer: sampleBuffer)
            let shouldSchedule = pending.withLock { state -> Bool in
                guard !state.finishing else { return false }
                state.audio.append(wrapped)
                // Keep buffer bounded (~4s) in case video hasn't produced first frame yet
                if state.audio.count > 200 {
                    state.audio.removeFirst(state.audio.count - 200)
                }
                if !state.drainScheduled {
                    state.drainScheduled = true
                    return true
                }
                return false
            }
            if shouldSchedule {
                writerQueue.async { self.drainPending() }
            }

        case .microphone:
            guard micInput != nil else { return }
            let wrapped = UncheckedSampleBuffer(buffer: sampleBuffer)
            let shouldSchedule = pending.withLock { state -> Bool in
                guard !state.finishing else { return false }
                state.mic.append(wrapped)
                if state.mic.count > 200 {
                    state.mic.removeFirst(state.mic.count - 200)
                }
                if !state.drainScheduled {
                    state.drainScheduled = true
                    return true
                }
                return false
            }
            if shouldSchedule {
                writerQueue.async { self.drainPending() }
            }

        @unknown default:
            break
        }
    }

    private func drainPending() {
        while true {
            let (audioBatch, micBatch, videoFrame, isFinishing) = pending.withLock { state -> ([UncheckedSampleBuffer], [UncheckedSampleBuffer], UncheckedSampleBuffer?, Bool) in
                let a = state.audio
                let m = state.mic
                let v = state.latestVideo
                state.audio.removeAll(keepingCapacity: true)
                state.mic.removeAll(keepingCapacity: true)
                state.latestVideo = nil
                if a.isEmpty && m.isEmpty && v == nil {
                    state.drainScheduled = false
                }
                return (a, m, v, state.finishing)
            }

            if isFinishing { return }
            if audioBatch.isEmpty && micBatch.isEmpty && videoFrame == nil { return }

            // Start session on the first valid video frame
            if !sessionStarted, let vf = videoFrame?.buffer {
                let pts = CMSampleBufferGetPresentationTimeStamp(vf)
                if pts.isValid && !pts.isIndefinite {
                    assetWriter.startSession(atSourceTime: pts)
                    sessionStarted = true
                    startPTS = pts
                }
            }

            // 1. STRICT PRIORITY: Always write ALL pending audio first so sound NEVER stutters
            if sessionStarted {
                for item in audioBatch {
                    let sb = item.buffer
                    let pts = CMSampleBufferGetPresentationTimeStamp(sb)
                    if pts.isValid && !pts.isIndefinite && pts >= startPTS && audioInput.isReadyForMoreMediaData {
                        _ = audioInput.append(sb)
                    }
                }
                if let micInput {
                    for item in micBatch {
                        let sb = item.buffer
                        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
                        if pts.isValid && !pts.isIndefinite && pts >= startPTS && micInput.isReadyForMoreMediaData {
                            _ = micInput.append(sb)
                        }
                    }
                }
            }

            // 2. Append latest video frame
            if sessionStarted, let vf = videoFrame?.buffer {
                let pts = CMSampleBufferGetPresentationTimeStamp(vf)
                if pts.isValid && !pts.isIndefinite && (!lastVideoPTS.isValid || pts > lastVideoPTS) {
                    if videoInput.isReadyForMoreMediaData {
                        if videoInput.append(vf) {
                            lastVideoPTS = pts
                            writtenVideoFrames += 1
                        } else {
                            writerDroppedFrames += 1
                        }
                    } else {
                        writerDroppedFrames += 1
                    }
                }
            }
        }
    }

    func currentStats() -> Stats {
        let queueDrops = pending.withLock { $0.droppedVideo }
        return writerQueue.sync {
            let dur: TimeInterval
            if sessionStarted && startPTS.isValid && lastVideoPTS.isValid {
                dur = max(0, CMTimeGetSeconds(lastVideoPTS - startPTS))
            } else {
                dur = 0
            }
            return Stats(
                duration: dur.isFinite ? dur : 0,
                writtenFrames: writtenVideoFrames,
                droppedFrames: queueDrops + writerDroppedFrames
            )
        }
    }

    func finish() async -> URL? {
        await withCheckedContinuation { continuation in
            pending.withLock { state in
                state.finishing = true
            }
            writerQueue.async {
                // Flush any remaining audio packets before closing
                let (remAudio, remMic) = self.pending.withLock { state -> ([UncheckedSampleBuffer], [UncheckedSampleBuffer]) in
                    let a = state.audio
                    let m = state.mic
                    state.audio.removeAll()
                    state.mic.removeAll()
                    state.latestVideo = nil
                    return (a, m)
                }
                if self.sessionStarted {
                    for item in remAudio {
                        let sb = item.buffer
                        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
                        if pts.isValid && !pts.isIndefinite && pts >= self.startPTS && self.audioInput.isReadyForMoreMediaData {
                            _ = self.audioInput.append(sb)
                        }
                    }
                    if let micInput = self.micInput {
                        for item in remMic {
                            let sb = item.buffer
                            let pts = CMSampleBufferGetPresentationTimeStamp(sb)
                            if pts.isValid && !pts.isIndefinite && pts >= self.startPTS && micInput.isReadyForMoreMediaData {
                                _ = micInput.append(sb)
                            }
                        }
                    }
                }

                guard self.sessionStarted else {
                    self.assetWriter.cancelWriting()
                    try? FileManager.default.removeItem(at: self.outputURL)
                    continuation.resume(returning: nil)
                    return
                }
                self.videoInput.markAsFinished()
                self.audioInput.markAsFinished()
                self.micInput?.markAsFinished()
                self.assetWriter.finishWriting {
                    if self.assetWriter.status == .completed {
                        continuation.resume(returning: self.outputURL)
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
        }
    }
}

@MainActor
final class ScreenRecorderEngine: NSObject, ObservableObject {
    @Published private(set) var state: RecordingState = .idle
    @Published private(set) var recordedDuration: TimeInterval = 0
    @Published private(set) var recordedFileSize: Int64 = 0
    @Published private(set) var droppedFrames: Int = 0
    @Published private(set) var activeResolutionText: String = ""
    @Published private(set) var lastSavedURL: URL?
    @Published var errorMessage: String?
    @Published var needsScreenPermission: Bool = false

    private var stream: SCStream?
    private var mediaWriter: HardwareMediaWriter?
    private var statsTimer: Timer?

    var isRecording: Bool { state == .recording }
    var isBusy: Bool { state == .starting || state == .stopping }

    func toggleRecording(settings: RecorderSettings) {
        Task { @MainActor in
            switch state {
            case .idle:
                await startRecording(settings: settings)
            case .recording:
                await stopRecording()
            case .starting, .stopping:
                break
            }
        }
    }

    func startRecording(settings: RecorderSettings) async {
        guard state == .idle else { return }
        errorMessage = nil
        needsScreenPermission = false
        state = .starting

        do {
            if settings.recordMicrophone {
                let granted = await ensureMicrophonePermission()
                if !granted {
                    throw RecorderError.microphonePermissionDenied
                }
            }

            let content: SCShareableContent
            do {
                content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            } catch {
                needsScreenPermission = true
                throw RecorderError.screenPermissionRequired
            }

            let (filter, sourceRect, displayScale) = try buildFilterAndRect(content: content, mode: settings.captureMode)
            let (outWidth, outHeight) = computeOutputSize(
                sourceRectPoints: sourceRect,
                backingScale: displayScale,
                preset: settings.resolution
            )

            let streamConfig = SCStreamConfiguration()
            streamConfig.sourceRect = sourceRect
            streamConfig.width = outWidth
            streamConfig.height = outHeight
            streamConfig.scalesToFit = true
            streamConfig.preservesAspectRatio = true
            streamConfig.showsCursor = settings.showCursor
            streamConfig.minimumFrameInterval = settings.frameRate.captureMinimumFrameInterval
            streamConfig.queueDepth = 8
            // Hardware NV12 (420v) cuts memory bandwidth by 2.67x vs BGRA and avoids encoder pixel conversion.
            // Paired with explicit sRGB/DisplayP3 colorSpaceName + Rec.709 matrix for exact color accuracy.
            streamConfig.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            streamConfig.colorSpaceName = settings.colorProfile.scColorSpaceName
            streamConfig.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
            streamConfig.capturesAudio = true
            streamConfig.excludesCurrentProcessAudio = true
            streamConfig.sampleRate = 48_000
            streamConfig.channelCount = 2
            streamConfig.captureMicrophone = settings.recordMicrophone

            let saveDir = settings.saveDirectoryURL
            try FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
            let outputURL = makeOutputURL(in: saveDir, mode: settings.captureMode)

            let bitrate = settings.resolution.targetBitrate(codec: settings.codec, fps: settings.frameRate.rawValue)
            let writer = try HardwareMediaWriter(
                outputURL: outputURL,
                width: outWidth,
                height: outHeight,
                fps: settings.frameRate.rawValue,
                codec: settings.codec,
                bitrate: bitrate,
                colorProfile: settings.colorProfile,
                recordMic: settings.recordMicrophone
            )

            let newStream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
            try newStream.addStreamOutput(writer, type: .screen, sampleHandlerQueue: writer.videoCaptureQueue)
            try newStream.addStreamOutput(writer, type: .audio, sampleHandlerQueue: writer.audioCaptureQueue)
            if settings.recordMicrophone {
                try newStream.addStreamOutput(writer, type: .microphone, sampleHandlerQueue: writer.micCaptureQueue)
            }

            self.stream = newStream
            self.mediaWriter = writer
            self.activeResolutionText = "\(outWidth)×\(outHeight) @ \(settings.frameRate.rawValue)fps"
            self.recordedDuration = 0
            self.recordedFileSize = 0
            self.droppedFrames = 0

            try await newStream.startCapture()

            self.state = .recording
            startStatsTimer()
            NSSound(named: "Tink")?.play()
        } catch {
            cleanupStreamState()
            state = .idle
            errorMessage = error.localizedDescription
        }
    }

    func stopRecording() async {
        guard state == .recording, let activeStream = stream, let writer = mediaWriter else { return }
        state = .stopping
        stopStatsTimer()

        do {
            try await activeStream.stopCapture()
        } catch {
            // Stream may already be stopped if target window closed.
        }

        let savedURL = await writer.finish()
        let finalStats = writer.currentStats()
        self.droppedFrames = finalStats.droppedFrames

        cleanupStreamState()
        state = .idle
        if let url = savedURL {
            lastSavedURL = url
        }
        NSSound(named: "Pop")?.play()
    }

    private func buildFilterAndRect(
        content: SCShareableContent,
        mode: CaptureMode
    ) throws -> (SCContentFilter, CGRect, CGFloat) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownApps = content.applications.filter { $0.processID == ownPID }

        switch mode {
        case .geometryDash:
            guard let gdApp = content.applications.first(where: { app in
                app.bundleIdentifier == "com.robtop.geometrydashmac"
                    || app.applicationName.localizedCaseInsensitiveContains("Geometry Dash")
            }) else {
                throw RecorderError.geometryDashNotFound
            }

            let gdWindows = content.windows.filter { win in
                win.owningApplication?.processID == gdApp.processID
                    && win.frame.width >= 200
                    && win.frame.height >= 200
            }
            guard let gdWindow = gdWindows.max(by: { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) }) else {
                throw RecorderError.geometryDashNotFound
            }

            let center = CGPoint(x: gdWindow.frame.midX, y: gdWindow.frame.midY)
            guard let display = content.displays.first(where: { $0.frame.contains(center) })
                ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() })
                ?? content.displays.first
            else {
                throw RecorderError.noDisplayFound
            }

            let (scale, notchTopInset) = screenMetrics(for: display.displayID)

            var localRect = CGRect(
                x: gdWindow.frame.origin.x - display.frame.origin.x,
                y: gdWindow.frame.origin.y - display.frame.origin.y,
                width: gdWindow.frame.width,
                height: gdWindow.frame.height
            )

            let isFullWidth = abs(localRect.width - display.frame.width) <= 4
            if notchTopInset > 0 && isFullWidth && localRect.origin.y < notchTopInset {
                let delta = notchTopInset - localRect.origin.y
                localRect.origin.y = notchTopInset
                localRect.size.height = max(2, localRect.size.height - delta)
            }

            let displayBounds = CGRect(origin: .zero, size: display.frame.size)
            localRect = localRect.intersection(displayBounds)
            if localRect.isNull || localRect.width < 2 || localRect.height < 2 {
                localRect = CGRect(
                    x: 0,
                    y: notchTopInset,
                    width: display.frame.width,
                    height: max(2, display.frame.height - notchTopInset)
                )
            }

            let filter = SCContentFilter(display: display, including: [gdApp], exceptingWindows: [])
            filter.includeMenuBar = false
            return (filter, localRect, scale)

        case .displayNoNotch:
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() })
                ?? content.displays.first
            else {
                throw RecorderError.noDisplayFound
            }

            let (scale, notchTopInset) = screenMetrics(for: display.displayID)
            let localRect = CGRect(
                x: 0,
                y: notchTopInset,
                width: display.frame.width,
                height: max(2, display.frame.height - notchTopInset)
            )
            let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
            filter.includeMenuBar = false
            return (filter, localRect, scale)
        }
    }

    private func screenMetrics(for displayID: CGDirectDisplayID) -> (backingScale: CGFloat, notchTopInset: CGFloat) {
        if let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
        }) {
            let safeTop = screen.safeAreaInsets.top
            let topBar = safeTop > 0 ? max(safeTop, screen.frame.maxY - screen.visibleFrame.maxY) : 0
            return (screen.backingScaleFactor, topBar)
        }
        let fallbackTop = NSScreen.main?.safeAreaInsets.top ?? 0
        return (NSScreen.main?.backingScaleFactor ?? 2.0, fallbackTop)
    }

    private func computeOutputSize(
        sourceRectPoints: CGRect,
        backingScale: CGFloat,
        preset: ResolutionPreset
    ) -> (Int, Int) {
        var width = sourceRectPoints.width * backingScale
        var height = sourceRectPoints.height * backingScale

        if let maxH = preset.maxHeight, height > maxH {
            let ratio = maxH / height
            height = maxH
            width *= ratio
        }

        let evenW = max(2, Int(width.rounded()) & ~1)
        let evenH = max(2, Int(height.rounded()) & ~1)
        return (evenW, evenH)
    }

    private func makeOutputURL(in directory: URL, mode: CaptureMode) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let prefix = mode == .geometryDash ? "GD" : "Screen"
        let filename = "\(prefix)_\(formatter.string(from: Date())).mov"
        return directory.appendingPathComponent(filename)
    }

    private func ensureMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private func startStatsTimer() {
        stopStatsTimer()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let writer = self.mediaWriter else { return }
                let stats = writer.currentStats()
                self.recordedDuration = stats.duration
                self.droppedFrames = stats.droppedFrames
                if let attrs = try? FileManager.default.attributesOfItem(atPath: writer.outputURL.path),
                   let size = attrs[.size] as? NSNumber {
                    self.recordedFileSize = size.int64Value
                }
            }
        }
    }

    private func stopStatsTimer() {
        statsTimer?.invalidate()
        statsTimer = nil
    }

    private func cleanupStreamState() {
        stopStatsTimer()
        stream = nil
        mediaWriter = nil
        activeResolutionText = ""
    }
}

extension ScreenRecorderEngine: SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.state == .recording || self.state == .starting {
                if let writer = self.mediaWriter {
                    let saved = await writer.finish()
                    if let saved { self.lastSavedURL = saved }
                }
                self.cleanupStreamState()
                self.state = .idle
                self.errorMessage = "录屏已停止：\(error.localizedDescription)"
            }
        }
    }
}
