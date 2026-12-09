import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import SwiftUI

enum CaptureMode: String, CaseIterable, Identifiable {
    case geometryDash = "geometryDash"
    case displayNoNotch = "displayNoNotch"

    var id: String { rawValue }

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

    /// Base target bitrate at 60 FPS (bps). Scaled automatically for 30 / 120 FPS.
    func targetBitrate(codec: CodecPreset, fps: Int) -> Int {
        let base60: Double
        switch (self, codec) {
        case (.native3K, .hevc): base60 = 24_000_000
        case (.native3K, .h264): base60 = 38_000_000
        case (.qhd2K, .hevc):    base60 = 18_000_000
        case (.qhd2K, .h264):    base60 = 28_000_000
        case (.fhd1080p, .hevc): base60 = 12_000_000
        case (.fhd1080p, .h264): base60 = 20_000_000
        }
        let fpsFactor: Double
        switch fps {
        case ..<45: fpsFactor = 0.65
        case 90...: fpsFactor = 1.45
        default: fpsFactor = 1.0
        }
        return Int(base60 * fpsFactor)
    }
}

enum FrameRatePreset: Int, CaseIterable, Identifiable {
    case fps30 = 30
    case fps60 = 60
    case fps120 = 120

    var id: Int { rawValue }

    var displayName: String { "\(rawValue) FPS" }

    /// Slightly tighter minimumFrameInterval prevents ProMotion 120Hz VSync jitter
    /// from rejecting valid frames and causing 16.7ms -> 25.0ms (40fps) judder.
    var captureMinimumFrameInterval: CMTime {
        switch self {
        case .fps120: return CMTime(value: 1, timescale: 130) // 7.69ms < 8.33ms
        case .fps60:  return CMTime(value: 1, timescale: 64)  // 15.63ms < 16.67ms
        case .fps30:  return CMTime(value: 1, timescale: 32)  // 31.25ms < 33.33ms
        }
    }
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

enum ColorProfilePreset: String, CaseIterable, Identifiable {
    case srgb709 = "srgb709"
    case displayP3 = "displayP3"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .srgb709: return "标准 sRGB / Rec.709（推荐）"
        case .displayP3: return "Display P3 广色域 (sRGB Gamma)"
        }
    }

    var scColorSpaceName: CFString {
        switch self {
        case .srgb709: return CGColorSpace.sRGB
        case .displayP3: return CGColorSpace.displayP3
        }
    }

    var avColorProperties: [String: Any] {
        switch self {
        case .srgb709:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ]
        case .displayP3:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ]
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

    @Published var colorProfile: ColorProfilePreset {
        didSet { defaults.set(colorProfile.rawValue, forKey: "colorProfile") }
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
        self.frameRate = FrameRatePreset(rawValue: defaults.integer(forKey: "frameRate")) ?? .fps120
        self.codec = CodecPreset(rawValue: defaults.string(forKey: "codec") ?? "") ?? .hevc
        self.colorProfile = ColorProfilePreset(rawValue: defaults.string(forKey: "colorProfile") ?? "") ?? .srgb709
        self.recordMicrophone = defaults.object(forKey: "recordMicrophone") as? Bool ?? false
        self.showCursor = defaults.object(forKey: "showCursor") as? Bool ?? false
        self.saveDirectoryPath = defaults.string(forKey: "saveDirectoryPath") ?? Self.defaultSaveDirectoryPath
    }
}
