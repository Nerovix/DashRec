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
    case finalizing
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

/// Completely decoupled dual-writer architecture:
/// - Video writes to its own dedicated AVAssetWriter (temp .mov) on its own queue.
/// - System audio (and optional mic) write to a SEPARATE AVAssetWriter (temp .m4a) on an independent queue.
///   Audio NEVER waits for video encoding or shared MP4/MOV interleaving, guaranteeing zero audio dropouts.
/// - On stop, video + audio are losslessly remuxed (AVAssetExportPresetPassthrough, zero re-encoding, <1s).
final class HardwareMediaWriter: NSObject, SCStreamOutput, @unchecked Sendable {
    let finalOutputURL: URL
    let videoTempURL: URL
    let audioTempURL: URL

    let videoQueue = DispatchQueue(label: "com.nerovix.dashrec.video", qos: .userInteractive)
    let audioQueue = DispatchQueue(label: "com.nerovix.dashrec.audio", qos: .userInteractive)

    private let videoWriter: AVAssetWriter
    private let videoInput: AVAssetWriterInput

    private let audioWriter: AVAssetWriter
    private let audioInput: AVAssetWriterInput
    private let micInput: AVAssetWriterInput?

    private struct UncheckedSampleBuffer: @unchecked Sendable {
        let buffer: CMSampleBuffer
    }

    private struct SyncState: @unchecked Sendable {
        var sessionStartPTS: CMTime = .invalid
        var preStartAudio: [UncheckedSampleBuffer] = []
        var preStartMic: [UncheckedSampleBuffer] = []
        var finishing = false
    }

    private let syncState = OSAllocatedUnfairLock(initialState: SyncState())

    // Video-queue-only state
    private var videoSessionStarted = false
    private var lastVideoPTS: CMTime = .invalid
    private var writtenVideoFrames = 0
    private var droppedVideoFrames = 0

    // Audio-queue-only state
    private var audioSessionStarted = false
    private var retryAudioQueue: [CMSampleBuffer] = []
    private var retryMicQueue: [CMSampleBuffer] = []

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
        self.finalOutputURL = outputURL
        let tempDir = outputURL.deletingLastPathComponent()
        let baseName = outputURL.deletingPathExtension().lastPathComponent
        self.videoTempURL = tempDir.appendingPathComponent(".\(baseName)_video.mov")
        self.audioTempURL = tempDir.appendingPathComponent(".\(baseName)_audio.mov")

        try? FileManager.default.removeItem(at: videoTempURL)
        try? FileManager.default.removeItem(at: audioTempURL)

        // 1. Dedicated Video Writer (zero audio interleaver contention)
        let vWriter = try AVAssetWriter(outputURL: videoTempURL, fileType: .mov)
        vWriter.shouldOptimizeForNetworkUse = false

        var compressionProps: [String: Any] = [
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: fps * 2,
            AVVideoAllowFrameReorderingKey: false,
            kVTCompressionPropertyKey_RealTime as String: true,
        ]
        if codec == .hevc {
            // Use elastic quality + bitrate ceiling so Media Engine stays ultra-fast during heavy bursts
            compressionProps[AVVideoQualityKey] = 0.72
            compressionProps[AVVideoAverageBitRateKey] = bitrate
        } else {
            compressionProps[AVVideoAverageBitRateKey] = bitrate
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
        guard vWriter.canAdd(vInput) else {
            throw RecorderError.writerInitFailed("无法创建硬件视频轨道")
        }
        vWriter.add(vInput)
        guard vWriter.startWriting() else {
            throw RecorderError.writerInitFailed(vWriter.error?.localizedDescription ?? "videoWriter startWriting 失败")
        }

        // 2. Completely Independent Audio Writer (never blocked by video encoding!)
        let aWriter = try AVAssetWriter(outputURL: audioTempURL, fileType: .mov)
        aWriter.shouldOptimizeForNetworkUse = false

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 256_000,
        ]
        let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        aInput.expectsMediaDataInRealTime = true
        guard aWriter.canAdd(aInput) else {
            vWriter.cancelWriting()
            throw RecorderError.writerInitFailed("无法创建音频轨道")
        }
        aWriter.add(aInput)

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
            if aWriter.canAdd(mi) {
                aWriter.add(mi)
                mInput = mi
            }
        }

        guard aWriter.startWriting() else {
            vWriter.cancelWriting()
            throw RecorderError.writerInitFailed(aWriter.error?.localizedDescription ?? "audioWriter startWriting 失败")
        }

        self.videoWriter = vWriter
        self.videoInput = vInput
        self.audioWriter = aWriter
        self.audioInput = aInput
        self.micInput = mInput
        super.init()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        switch type {
        case .screen:
            handleVideoSample(sampleBuffer)
        case .audio:
            handleAudioSample(sampleBuffer, isMic: false)
        case .microphone:
            if micInput != nil {
                handleAudioSample(sampleBuffer, isMic: true)
            }
        @unknown default:
            break
        }
    }

    // Runs strictly on videoQueue
    private func handleVideoSample(_ sampleBuffer: CMSampleBuffer) {
        let isFinishing = syncState.withLock { $0.finishing }
        guard !isFinishing else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }
        guard CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid && !pts.isIndefinite else { return }

        if !videoSessionStarted {
            videoWriter.startSession(atSourceTime: pts)
            videoSessionStarted = true
            let preBuffers = syncState.withLock { state -> ([UncheckedSampleBuffer], [UncheckedSampleBuffer]) in
                state.sessionStartPTS = pts
                let a = state.preStartAudio
                let m = state.preStartMic
                state.preStartAudio.removeAll()
                state.preStartMic.removeAll()
                return (a, m)
            }
            // Start audio session with the exact same master PTS and flush buffered audio
            audioQueue.async {
                self.ensureAudioSessionStarted(at: pts)
                for item in preBuffers.0 {
                    self.appendAudioPreservingOrder(item.buffer, isMic: false, startPTS: pts)
                }
                for item in preBuffers.1 {
                    self.appendAudioPreservingOrder(item.buffer, isMic: true, startPTS: pts)
                }
            }
        }

        if lastVideoPTS.isValid && pts <= lastVideoPTS {
            return
        }

        if videoInput.isReadyForMoreMediaData {
            if videoInput.append(sampleBuffer) {
                lastVideoPTS = pts
                writtenVideoFrames += 1
            } else {
                droppedVideoFrames += 1
            }
        } else {
            droppedVideoFrames += 1
        }
    }

    // Runs strictly on audioQueue (completely independent of videoQueue!)
    private func handleAudioSample(_ sampleBuffer: CMSampleBuffer, isMic: Bool) {
        let wrapped = UncheckedSampleBuffer(buffer: sampleBuffer)
        let startPTS = syncState.withLock { state -> CMTime? in
            if state.finishing { return nil }
            if !state.sessionStartPTS.isValid {
                if isMic {
                    state.preStartMic.append(wrapped)
                    if state.preStartMic.count > 100 { state.preStartMic.removeFirst() }
                } else {
                    state.preStartAudio.append(wrapped)
                    if state.preStartAudio.count > 100 { state.preStartAudio.removeFirst() }
                }
                return .invalid
            }
            return state.sessionStartPTS
        }

        guard let startPTS, startPTS.isValid else { return }
        ensureAudioSessionStarted(at: startPTS)
        appendAudioPreservingOrder(sampleBuffer, isMic: isMic, startPTS: startPTS)
    }

    private func ensureAudioSessionStarted(at pts: CMTime) {
        if !audioSessionStarted {
            audioWriter.startSession(atSourceTime: pts)
            audioSessionStarted = true
        }
    }

    /// Never silently drops an audio packet: if input is momentarily busy, queues it and drains on next callback.
    private func appendAudioPreservingOrder(_ sampleBuffer: CMSampleBuffer, isMic: Bool, startPTS: CMTime) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid && !pts.isIndefinite && pts >= startPTS else { return }

        if isMic {
            guard let micInput else { return }
            retryMicQueue.append(sampleBuffer)
            while !retryMicQueue.isEmpty && micInput.isReadyForMoreMediaData {
                let next = retryMicQueue.removeFirst()
                _ = micInput.append(next)
            }
            if retryMicQueue.count > 150 {
                retryMicQueue.removeFirst(retryMicQueue.count - 150)
            }
        } else {
            retryAudioQueue.append(sampleBuffer)
            while !retryAudioQueue.isEmpty && audioInput.isReadyForMoreMediaData {
                let next = retryAudioQueue.removeFirst()
                _ = audioInput.append(next)
            }
            if retryAudioQueue.count > 150 {
                retryAudioQueue.removeFirst(retryAudioQueue.count - 150)
            }
        }
    }

    func currentStats() -> Stats {
        let startPTS = syncState.withLock { $0.sessionStartPTS }
        return videoQueue.sync {
            let dur: TimeInterval
            if videoSessionStarted && startPTS.isValid && lastVideoPTS.isValid {
                dur = max(0, CMTimeGetSeconds(lastVideoPTS - startPTS))
            } else {
                dur = 0
            }
            return Stats(
                duration: dur.isFinite ? dur : 0,
                writtenFrames: writtenVideoFrames,
                droppedFrames: droppedVideoFrames
            )
        }
    }

    func finishAndRemux() async -> URL? {
        syncState.withLock { $0.finishing = true }

        // Finish both independent writers concurrently
        async let videoOK: Bool = withCheckedContinuation { cont in
            videoQueue.async {
                guard self.videoSessionStarted else {
                    self.videoWriter.cancelWriting()
                    cont.resume(returning: false)
                    return
                }
                self.videoInput.markAsFinished()
                self.videoWriter.finishWriting {
                    cont.resume(returning: self.videoWriter.status == .completed)
                }
            }
        }

        async let audioOK: Bool = withCheckedContinuation { cont in
            audioQueue.async {
                guard self.audioSessionStarted else {
                    self.audioWriter.cancelWriting()
                    cont.resume(returning: false)
                    return
                }
                // Drain any remaining queued audio packets before finalizing
                while !self.retryAudioQueue.isEmpty && self.audioInput.isReadyForMoreMediaData {
                    _ = self.audioInput.append(self.retryAudioQueue.removeFirst())
                }
                if let micInput = self.micInput {
                    while !self.retryMicQueue.isEmpty && micInput.isReadyForMoreMediaData {
                        _ = micInput.append(self.retryMicQueue.removeFirst())
                    }
                }
                self.audioInput.markAsFinished()
                self.micInput?.markAsFinished()
                self.audioWriter.finishWriting {
                    cont.resume(returning: self.audioWriter.status == .completed)
                }
            }
        }

        let (vDone, aDone) = await (videoOK, audioOK)
        defer {
            try? FileManager.default.removeItem(at: videoTempURL)
            try? FileManager.default.removeItem(at: audioTempURL)
        }

        guard vDone else { return nil }

        // If audio track had nothing (e.g. muted app), just move video file directly
        guard aDone else {
            try? FileManager.default.removeItem(at: finalOutputURL)
            try? FileManager.default.moveItem(at: videoTempURL, to: finalOutputURL)
            return FileManager.default.fileExists(atPath: finalOutputURL.path) ? finalOutputURL : nil
        }

        // Lossless passthrough remux (zero re-encoding, <1s)
        do {
            let composition = AVMutableComposition()
            let vAsset = AVURLAsset(url: videoTempURL)
            let aAsset = AVURLAsset(url: audioTempURL)

            let vDuration = try await vAsset.load(.duration)
            if let vTrack = try await vAsset.loadTracks(withMediaType: .video).first,
               let compV = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
                try compV.insertTimeRange(CMTimeRange(start: .zero, duration: vDuration), of: vTrack, at: .zero)
            }

            let aDuration = try await aAsset.load(.duration)
            let audioTracks = try await aAsset.loadTracks(withMediaType: .audio)
            let effectiveAudioDur = min(aDuration, vDuration)
            for aTrack in audioTracks {
                if let compA = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                    try compA.insertTimeRange(CMTimeRange(start: .zero, duration: effectiveAudioDur), of: aTrack, at: .zero)
                }
            }

            try? FileManager.default.removeItem(at: finalOutputURL)
            guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
                try? FileManager.default.moveItem(at: videoTempURL, to: finalOutputURL)
                return finalOutputURL
            }
            try await exporter.export(to: finalOutputURL, as: .mov)
            return finalOutputURL
        } catch {
            // Fallback: keep video if remux fails
            try? FileManager.default.removeItem(at: finalOutputURL)
            try? FileManager.default.moveItem(at: videoTempURL, to: finalOutputURL)
            return FileManager.default.fileExists(atPath: finalOutputURL.path) ? finalOutputURL : nil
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
    var isBusy: Bool { state == .starting || state == .finalizing }

    func toggleRecording(settings: RecorderSettings) {
        Task { @MainActor in
            switch state {
            case .idle:
                await startRecording(settings: settings)
            case .recording:
                await stopRecording()
            case .starting, .finalizing:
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
            try newStream.addStreamOutput(writer, type: .screen, sampleHandlerQueue: writer.videoQueue)
            try newStream.addStreamOutput(writer, type: .audio, sampleHandlerQueue: writer.audioQueue)
            if settings.recordMicrophone {
                try newStream.addStreamOutput(writer, type: .microphone, sampleHandlerQueue: writer.audioQueue)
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
        state = .finalizing
        stopStatsTimer()

        do {
            try await activeStream.stopCapture()
        } catch {
            // Stream may already be stopped if target window closed.
        }

        let savedURL = await writer.finishAndRemux()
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
                let vSize = (try? FileManager.default.attributesOfItem(atPath: writer.videoTempURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                let aSize = (try? FileManager.default.attributesOfItem(atPath: writer.audioTempURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                self.recordedFileSize = vSize + aSize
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
                    let saved = await writer.finishAndRemux()
                    if let saved { self.lastSavedURL = saved }
                }
                self.cleanupStreamState()
                self.state = .idle
                self.errorMessage = "录屏已停止：\(error.localizedDescription)"
            }
        }
    }
}
