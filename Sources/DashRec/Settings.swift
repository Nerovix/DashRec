import AVFoundation
import Foundation
import SwiftUI

enum CaptureMode: String, CaseIterable, Identifiable {
    case geometryDash = "geometryDash"
    case displayNoNotch = "displayNoNotch"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .geometryDash:
            return "仅录《几何冲刺》窗口与游戏音频"
        case .displayNoNotch:
            return "全屏录制（自动去刘海黑边）"
        }
    }

    var shortName: String {
        switch self {
        case .geometryDash: return "几何冲刺窗口"
        case .displayNoNotch: return "无刘海全屏"
        }
    }
}

enum ResolutionPreset: String, CaseIterable, Identifiable {
    case native3K = "native"
    case qhd2K = "1440p"
    case fhd1080p = "1080p"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .native3K: return "原生 3K"
        case .qhd2K: return "2K (1440p)"
        case .fhd1080p: return "1080p"
        }
    }

    var maxHeight: CGFloat? {
        switch self {
        case .native3K: return nil
        case .qhd2K: return 1440
        case .fhd1080p: return 1080
        }
    }
}

enum FrameRatePreset: Int, CaseIterable, Identifiable {
    case fps30 = 30
    case fps60 = 60
    case fps120 = 120

    var id: Int { rawValue }

    var displayName: String { "\(rawValue) FPS" }
}

enum CodecPreset: String, CaseIterable, Identifiable {
    case hevc = "hevc"
    case h264 = "h264"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .hevc: return "HEVC (H.265 硬件)"
        case .h264: return "H.264 硬件"
        }
    }

    var avCodecType: AVVideoCodecType {
        switch self {
        case .hevc: return .hevc
        case .h264: return .h264
        }
    }
}

@MainActor
final class RecorderSettings: ObservableObject {
    private let defaults = UserDefaults.standard

    @Published var captureMode: CaptureMode {
        didSet { defaults.set(captureMode.rawValue, forKey: "captureMode") }
    }

    @Published var resolution: ResolutionPreset {
        didSet { defaults.set(resolution.rawValue, forKey: "resolution") }
    }

    @Published var frameRate: FrameRatePreset {
        didSet { defaults.set(frameRate.rawValue, forKey: "frameRate") }
    }

    @Published var codec: CodecPreset {
        didSet { defaults.set(codec.rawValue, forKey: "codec") }
    }

    @Published var recordMicrophone: Bool {
        didSet { defaults.set(recordMicrophone, forKey: "recordMicrophone") }
    }

    @Published var showCursor: Bool {
        didSet { defaults.set(showCursor, forKey: "showCursor") }
    }

    @Published var saveDirectoryPath: String {
        didSet { defaults.set(saveDirectoryPath, forKey: "saveDirectoryPath") }
    }

    var saveDirectoryURL: URL {
        URL(fileURLWithPath: saveDirectoryPath, isDirectory: true)
    }

    static var defaultSaveDirectoryPath: String {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies")
        return movies.appendingPathComponent("GeometryDash", isDirectory: true).path
    }

    init() {
        self.captureMode = CaptureMode(rawValue: defaults.string(forKey: "captureMode") ?? "") ?? .geometryDash
        self.resolution = ResolutionPreset(rawValue: defaults.string(forKey: "resolution") ?? "") ?? .native3K
        self.frameRate = FrameRatePreset(rawValue: defaults.integer(forKey: "frameRate")) ?? .fps60
        self.codec = CodecPreset(rawValue: defaults.string(forKey: "codec") ?? "") ?? .hevc
        self.recordMicrophone = defaults.object(forKey: "recordMicrophone") as? Bool ?? false
        self.showCursor = defaults.object(forKey: "showCursor") as? Bool ?? false
        self.saveDirectoryPath = defaults.string(forKey: "saveDirectoryPath") ?? Self.defaultSaveDirectoryPath
    }
}
