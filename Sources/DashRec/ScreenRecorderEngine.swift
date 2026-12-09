import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import ScreenCaptureKit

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

    var errorDescription: String? {
        switch self {
        case .geometryDashNotFound:
            return "未检测到正在运行的《几何冲刺》窗口。请先启动游戏，或切换到「全屏录制（自动去刘海）」。"
        case .noDisplayFound:
            return "未找到可用的显示器。"
        case .microphonePermissionDenied:
            return "未获得麦克风权限。请在「系统设置 → 隐私与安全性 → 麦克风」中允许 DashRec，或取消勾选录制麦克风。"
        case .screenPermissionRequired:
            return "需要先在「系统设置 → 隐私与安全性 → 录屏与系统录音」中允许 DashRec。"
        }
    }
}

@MainActor
final class ScreenRecorderEngine: NSObject, ObservableObject {
    @Published private(set) var state: RecordingState = .idle
    @Published private(set) var recordedDuration: TimeInterval = 0
    @Published private(set) var recordedFileSize: Int64 = 0
    @Published private(set) var activeResolutionText: String = ""
    @Published private(set) var lastSavedURL: URL?
    @Published var errorMessage: String?
    @Published var needsScreenPermission: Bool = false

    private var stream: SCStream?
    private var recordingOutput: SCRecordingOutput?
    private var currentOutputURL: URL?
    private var statsTimer: Timer?
    private var stopContinuation: CheckedContinuation<Void, Never>?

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
            streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(settings.frameRate.rawValue))
            streamConfig.queueDepth = 5
            // Hardware native NV12 avoids BGRA->YUV conversion overhead on Apple Silicon
            streamConfig.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            streamConfig.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
            streamConfig.capturesAudio = true
            streamConfig.excludesCurrentProcessAudio = true
            streamConfig.sampleRate = 48000
            streamConfig.channelCount = 2
            streamConfig.captureMicrophone = settings.recordMicrophone

            let saveDir = settings.saveDirectoryURL
            try FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
            let outputURL = makeOutputURL(in: saveDir, mode: settings.captureMode)

            let recConfig = SCRecordingOutputConfiguration()
            recConfig.outputURL = outputURL
            recConfig.outputFileType = recConfig.availableOutputFileTypes.contains(.mp4) ? .mp4 : .mov
            if recConfig.availableVideoCodecTypes.contains(settings.codec.avCodecType) {
                recConfig.videoCodecType = settings.codec.avCodecType
            } else {
                recConfig.videoCodecType = .h264
            }

            let recOutput = SCRecordingOutput(configuration: recConfig, delegate: self)
            let newStream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
            try newStream.addRecordingOutput(recOutput)

            self.stream = newStream
            self.recordingOutput = recOutput
            self.currentOutputURL = outputURL
            self.activeResolutionText = "\(outWidth)×\(outHeight) @ \(settings.frameRate.rawValue)fps"
            self.recordedDuration = 0
            self.recordedFileSize = 0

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
        guard state == .recording, let activeStream = stream else { return }
        state = .stopping
        stopStatsTimer()

        let finishedURL = currentOutputURL

        if let recOutput = recordingOutput {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                self.stopContinuation = continuation
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(5))
                    self?.resumeStopContinuationIfNeeded()
                }
                do {
                    try activeStream.removeRecordingOutput(recOutput)
                } catch {
                    self.resumeStopContinuationIfNeeded()
                }
            }
        }

        do {
            try await activeStream.stopCapture()
        } catch {
            // Stream may already be stopped if target window closed.
        }

        cleanupStreamState()
        state = .idle
        if let url = finishedURL, FileManager.default.fileExists(atPath: url.path) {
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

            // Convert global top-left Quartz window frame into display-local points
            var localRect = CGRect(
                x: gdWindow.frame.origin.x - display.frame.origin.x,
                y: gdWindow.frame.origin.y - display.frame.origin.y,
                width: gdWindow.frame.width,
                height: gdWindow.frame.height
            )

            // If fullscreen window frame includes the top notch black bar, crop it out cleanly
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
            return (screen.backingScaleFactor, screen.safeAreaInsets.top)
        }
        return (NSScreen.main?.backingScaleFactor ?? 2.0, NSScreen.main?.safeAreaInsets.top ?? 0)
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

        // H.264 / HEVC 4:2:0 requires even pixel dimensions
        let evenW = max(2, Int(width.rounded()) & ~1)
        let evenH = max(2, Int(height.rounded()) & ~1)
        return (evenW, evenH)
    }

    private func makeOutputURL(in directory: URL, mode: CaptureMode) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let prefix = mode == .geometryDash ? "GD" : "Screen"
        let filename = "\(prefix)_\(formatter.string(from: Date())).mp4"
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
                guard let self, let rec = self.recordingOutput else { return }
                let seconds = CMTimeGetSeconds(rec.recordedDuration)
                if seconds.isFinite && seconds >= 0 {
                    self.recordedDuration = seconds
                }
                self.recordedFileSize = Int64(rec.recordedFileSize)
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
        recordingOutput = nil
        currentOutputURL = nil
        activeResolutionText = ""
    }

    private func resumeStopContinuationIfNeeded() {
        if let cont = stopContinuation {
            stopContinuation = nil
            cont.resume()
        }
    }
}

extension ScreenRecorderEngine: SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.resumeStopContinuationIfNeeded()
            if self.state == .recording || self.state == .starting {
                self.cleanupStreamState()
                self.state = .idle
                self.errorMessage = "录屏已停止：\(error.localizedDescription)"
            }
        }
    }
}

extension ScreenRecorderEngine: SCRecordingOutputDelegate {
    nonisolated func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.state = .recording
        }
    }

    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: any Error) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.resumeStopContinuationIfNeeded()
            self.cleanupStreamState()
            self.state = .idle
            self.errorMessage = "录制写入失败：\(error.localizedDescription)"
        }
    }

    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.resumeStopContinuationIfNeeded()
        }
    }
}
