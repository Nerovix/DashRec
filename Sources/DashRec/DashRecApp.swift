import AppKit
import SwiftUI

@main
struct DashRecApp: App {
    @StateObject private var controller = AppController()

    var body: some Scene {
        MenuBarExtra {
            MenuContentView(
                engine: controller.engine,
                settings: controller.settings
            )
        } label: {
            MenuBarLabelView(engine: controller.engine)
        }
        .menuBarExtraStyle(.window)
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

struct MenuBarLabelView: View {
    @ObservedObject var engine: ScreenRecorderEngine

    var body: some View {
        HStack(spacing: 4) {
            if engine.isRecording {
                Image(systemName: "record.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.red, .primary)
                Text(formatDuration(engine.recordedDuration))
                    .monospacedDigit()
            } else {
                Image(systemName: "record.circle")
            }
        }
    }
}

struct MenuContentView: View {
    @ObservedObject var engine: ScreenRecorderEngine
    @ObservedObject var settings: RecorderSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header & Status
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("DashRec")
                        .font(.headline)
                    if engine.isRecording {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(.red)
                                .frame(width: 8, height: 8)
                            Text("\(formatDuration(engine.recordedDuration)) · \(formatBytes(engine.recordedFileSize))")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("ScreenCaptureKit 零拷贝硬件录屏")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if engine.isRecording && !engine.activeResolutionText.isEmpty {
                    Text(engine.activeResolutionText)
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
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
                        .opacity(0.8)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .padding(.horizontal, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(engine.isRecording ? .red : .accentColor)
            .disabled(engine.isBusy)

            // Error Banner (if any)
            if let error = engine.errorMessage {
                VStack(alignment: .leading, spacing: 6) {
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
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }

            Divider()

            // Settings Section (locked while recording)
            VStack(alignment: .leading, spacing: 8) {
                Picker("录制范围", selection: $settings.captureMode) {
                    ForEach(CaptureMode.allCases) { mode in
                        Text(mode.shortName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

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

                Toggle("同时录制麦克风（默认仅录游戏内声音）", isOn: $settings.recordMicrophone)
                    .font(.subheadline)

                Toggle("显示鼠标指针", isOn: $settings.showCursor)
                    .font(.subheadline)
            }
            .disabled(engine.state != .idle)
            .opacity(engine.state == .idle ? 1.0 : 0.55)

            Divider()

            // Save Location & Last Recording
            VStack(alignment: .leading, spacing: 6) {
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
                        Label("打开目录", systemImage: "folder")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)

                    Spacer()

                    Button("退出") {
                        NSApplication.shared.terminate(nil)
                    }
                    .font(.caption)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .frame(width: 320)
    }

    private var primaryButtonTitle: String {
        switch engine.state {
        case .idle: return "开始录制"
        case .starting: return "正在启动…"
        case .recording: return "停止录制"
        case .stopping: return "正在保存…"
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
