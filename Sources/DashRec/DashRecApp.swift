import AppKit
import SwiftUI

@main
struct DashRecApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = AppController()

    var body: some Scene {
        Window("DashRec", id: "main") {
            MainRecorderView(
                engine: controller.engine,
                settings: controller.settings
            )
            .onAppear {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            for window in sender.windows {
                window.makeKeyAndOrderFront(nil)
            }
        }
        sender.activate(ignoringOtherApps: true)
        return true
    }
}

@MainActor
final class AppController: ObservableObject {
    let settings = RecorderSettings()
    let engine = ScreenRecorderEngine()
    private var hotkeyManager: GlobalHotkeyManager?

    init() {
        self.hotkeyManager = GlobalHotkeyManager { [weak self] in
            guard let self else { return }
            self.engine.toggleRecording(settings: self.settings)
        }
    }
}

struct MainRecorderView: View {
    @ObservedObject var engine: ScreenRecorderEngine
    @ObservedObject var settings: RecorderSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header & Live Status
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("DashRec")
                            .font(.title3.bold())
                        if engine.isRecording {
                            Text("REC")
                                .font(.caption2.bold())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.red, in: Capsule())
                        }
                    }

                    if engine.isRecording {
                        HStack(spacing: 6) {
                            Text("\(formatDuration(engine.recordedDuration)) · \(formatBytes(engine.recordedFileSize))")
                            if engine.droppedFrames > 0 {
                                Text("丢帧 \(engine.droppedFrames)")
                                    .foregroundStyle(.orange)
                            }
                        }
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    } else {
                        Text("VideoToolbox 硬件实时直出 · 零 B 帧卡顿")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if engine.isRecording && !engine.activeResolutionText.isEmpty {
                    Text(engine.activeResolutionText)
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.quaternary, in: Capsule())
                }
            }

            // Primary Start / Stop Button
            Button {
                engine.toggleRecording(settings: settings)
            } label: {
                HStack {
                    Image(systemName: engine.isRecording ? "stop.fill" : "record.circle.fill")
                    Text(primaryButtonTitle)
                        .fontWeight(.semibold)
                    Spacer()
                    Text("⌘⇧R")
                        .font(.caption)
                        .opacity(0.85)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .padding(.horizontal, 12)
            }
            .buttonStyle(.borderedProminent)
            .tint(engine.isRecording ? .red : .accentColor)
            .disabled(engine.isBusy)

            // Error Banner (if any)
            if let error = engine.errorMessage {
                VStack(alignment: .leading, spacing: 8) {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)

                    if engine.needsScreenPermission {
                        Button("打开系统设置 → 录屏与系统录音") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .font(.caption)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }

            Divider()

            // Settings Section (locked while recording)
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("录制模式")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $settings.captureMode) {
                        ForEach(CaptureMode.allCases) { mode in
                            Text(mode.shortName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }

                HStack {
                    Text("画质")
                        .font(.subheadline)
                        .frame(width: 48, alignment: .leading)
                    Picker("", selection: $settings.resolution) {
                        ForEach(ResolutionPreset.allCases) { preset in
                            Text(preset.displayName).tag(preset)
                        }
                    }
                    .labelsHidden()
                }

                HStack {
                    Text("帧率")
                        .font(.subheadline)
                        .frame(width: 48, alignment: .leading)
                    Picker("", selection: $settings.frameRate) {
                        ForEach(FrameRatePreset.allCases) { fps in
                            Text(fps.displayName).tag(fps)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }

                HStack {
                    Text("编码")
                        .font(.subheadline)
                        .frame(width: 48, alignment: .leading)
                    Picker("", selection: $settings.codec) {
                        ForEach(CodecPreset.allCases) { codec in
                            Text(codec.displayName).tag(codec)
                        }
                    }
                    .labelsHidden()
                }

                HStack {
                    Text("色彩")
                        .font(.subheadline)
                        .frame(width: 48, alignment: .leading)
                    Picker("", selection: $settings.colorProfile) {
                        ForEach(ColorProfilePreset.allCases) { profile in
                            Text(profile.displayName).tag(profile)
                        }
                    }
                    .labelsHidden()
                }

                Toggle("同时录制麦克风（默认仅录游戏内声音）", isOn: $settings.recordMicrophone)
                    .font(.subheadline)

                Toggle("显示鼠标指针", isOn: $settings.showCursor)
                    .font(.subheadline)
            }
            .disabled(engine.state != .idle)
            .opacity(engine.state == .idle ? 1.0 : 0.55)

            Divider()

            // Save Location & Last Recording
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: "folder")
                        .foregroundStyle(.secondary)
                    Text(abbreviatedPath(settings.saveDirectoryPath))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("更改…") {
                        chooseSaveFolder()
                    }
                    .font(.caption)
                    .buttonStyle(.link)
                    .disabled(engine.state != .idle)
                }

                HStack(spacing: 8) {
                    if let lastURL = engine.lastSavedURL {
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([lastURL])
                        } label: {
                            Label("定位刚录的视频", systemImage: "film")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                    }

                    Button {
                        try? FileManager.default.createDirectory(at: settings.saveDirectoryURL, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(settings.saveDirectoryURL)
                    } label: {
                        Label("打开保存目录", systemImage: "folder")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)

                    Spacer()
                }
            }
        }
        .padding(18)
        .frame(width: 360)
        .onChange(of: engine.isRecording) { _, recording in
            NSApp.dockTile.badgeLabel = recording ? "REC" : nil
        }
        .onChange(of: engine.recordedDuration) { _, duration in
            if engine.isRecording {
                NSApp.dockTile.badgeLabel = formatDuration(duration)
            }
        }
    }

    private var primaryButtonTitle: String {
        switch engine.state {
        case .idle: return "开始录制"
        case .starting: return "正在启动…"
        case .recording: return "停止录制"
        case .finalizing: return "正在无损合并音视频…"
        }
    }

    private func chooseSaveFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = settings.saveDirectoryURL
        panel.prompt = "选择录像保存文件夹"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            settings.saveDirectoryPath = url.path
        }
    }

    private func abbreviatedPath(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }
}

private func formatDuration(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds))
    let mins = total / 60
    let secs = total % 60
    return String(format: "%02d:%02d", mins, secs)
}

private func formatBytes(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.allowedUnits = [.useMB, .useGB]
    formatter.countStyle = .file
    return formatter.string(fromByteCount: bytes)
}
