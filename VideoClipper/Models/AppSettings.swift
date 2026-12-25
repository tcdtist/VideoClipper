//
//  AppSettings.swift
//  VideoClipper
//
//  Persistent user preferences stored in UserDefaults: frame PNG naming/destination,
//  custom crop ratio presets, and minimal-UI toggle for advanced tools.
//

import Foundation
import Observation

enum FrameNamingMode: String, CaseIterable, Identifiable, Codable {
    case videoAndTimestamp
    case dateTime
    case videoAndDateTime
    case customPrefix

    var id: String { rawValue }

    var label: String {
        switch self {
        case .videoAndTimestamp: "Video name + time"
        case .dateTime: "Date + time"
        case .videoAndDateTime: "Video name + date"
        case .customPrefix: "Prefix + number"
        }
    }
}

enum VideoNamingMode: String, CaseIterable, Identifiable, Codable {
    case videoTimestamp
    case timestamp
    case videoEdit
    case customPrefix

    var id: String { rawValue }

    var label: String {
        switch self {
        case .videoTimestamp: "Video name + date"
        case .timestamp: "Date + time"
        case .videoEdit: "Video name + -edit"
        case .customPrefix: "Prefix + number"
        }
    }
}

/// Target export resolution scale based on the output's short edge (keeps aspect exact,
/// never stretches). Uses AVFoundation bicubic scaling — fast & native, not AI super-res.
enum ExportScale: String, CaseIterable, Identifiable, Codable {
    case original
    case hd1080
    case qhd2k
    case uhd4k

    var id: String { rawValue }

    var label: String {
        switch self {
        case .original: "Original"
        case .hd1080: "1080p"
        case .qhd2k: "2K (1440)"
        case .uhd4k: "4K (2160)"
        }
    }

    var shortEdge: CGFloat? {
        switch self {
        case .original: nil
        case .hd1080: 1080
        case .qhd2k: 1440
        case .uhd4k: 2160
        }
    }
}

/// Output compression profile for re-encoded MP4 exports.
/// Balanced/Compact profiles use local ffmpeg CRF encoding when available to avoid
/// AVAssetExportPresetHighestQuality file-size bloat, falling back cleanly to native presets.
enum ExportQuality: String, CaseIterable, Identifiable, Codable {
    case h264Balanced
    case h264Compact
    case hevcCompact
    case h264Highest

    var id: String { rawValue }

    var label: String {
        switch self {
        case .h264Balanced: "MP4 · H.264 Balanced"
        case .h264Compact: "MP4 · H.264 Compact"
        case .hevcCompact: "MP4 · HEVC Small"
        case .h264Highest: "MP4 · H.264 Max"
        }
    }
}

enum DefaultExportMode: String, CaseIterable, Identifiable, Codable {
    case workingCopy
    case overwriteOriginal

    var id: String { rawValue }

    var label: String {
        switch self {
        case .workingCopy: "Save Working Copy"
        case .overwriteOriginal: "Overwrite Original"
        }
    }
}

@Observable
final class AppSettings {
    private enum Keys {
        static let namingMode = "vc.frameNamingMode"
        static let customPrefix = "vc.frameCustomPrefix"
        static let saveDirPath = "vc.frameSaveDirectoryPath"
        static let applyCrop = "vc.frameApplyCrop"
        static let savedCustomRatios = "vc.savedCustomRatios"
        static let defaultCropAspect = "vc.defaultCropAspect"
        static let showAdvancedTools = "vc.showAdvancedTools"
        static let autoPlayOnOpen = "vc.autoPlayOnOpen"
        static let customDropIntroSeconds = "vc.customDropIntroSeconds"
        static let exportScale = "vc.exportScale"
        static let exportQuality = "vc.exportQuality"
        static let defaultExportMode = "vc.defaultExportMode"
        static let moveOriginalToTrashOnOverwrite = "vc.moveOriginalToTrashOnOverwrite"
        static let videoNamingMode = "vc.videoNamingMode"
        static let videoCustomPrefix = "vc.videoCustomPrefix"
        static let videoSaveDirPath = "vc.videoSaveDirectoryPath"
        static let exportSettingsConfirmed = "vc.exportSettingsConfirmed"
    }

    @ObservationIgnored private let defaults: UserDefaults

    var frameNamingMode: FrameNamingMode {
        didSet { defaults.set(frameNamingMode.rawValue, forKey: Keys.namingMode) }
    }

    var frameCustomPrefix: String {
        didSet { defaults.set(frameCustomPrefix, forKey: Keys.customPrefix) }
    }

    /// nil = save beside the source video.
    var frameSaveDirectoryPath: String? {
        didSet {
            if let frameSaveDirectoryPath, !frameSaveDirectoryPath.isEmpty {
                defaults.set(frameSaveDirectoryPath, forKey: Keys.saveDirPath)
            } else {
                defaults.removeObject(forKey: Keys.saveDirPath)
            }
        }
    }

    var frameApplyCrop: Bool {
        didSet { defaults.set(frameApplyCrop, forKey: Keys.applyCrop) }
    }

    var savedCustomRatios: [CropAspect] {
        didSet {
            if let data = try? JSONEncoder().encode(savedCustomRatios) {
                defaults.set(data, forKey: Keys.savedCustomRatios)
            }
        }
    }

    /// Pre-selected ratio when opening Crop (C) on an uncropped clip.
    var defaultCropAspect: CropAspect {
        didSet {
            if let data = try? JSONEncoder().encode(defaultCropAspect) {
                defaults.set(data, forKey: Keys.defaultCropAspect)
            }
        }
    }

    /// Hidden by default for a clean, minimal editor UI.
    var showAdvancedTools: Bool {
        didSet { defaults.set(showAdvancedTools, forKey: Keys.showAdvancedTools) }
    }

    /// Off by default so opening a video loads paused on the first frame until Play / Space.
    var autoPlayOnOpen: Bool {
        didSet { defaults.set(autoPlayOnOpen, forKey: Keys.autoPlayOnOpen) }
    }

    /// Saved custom duration (seconds) for the quick Drop Intro button in Trim mode.
    var customDropIntroSeconds: Double {
        didSet {
            let clamped = min(max(0.1, customDropIntroSeconds), 60.0)
            defaults.set(clamped, forKey: Keys.customDropIntroSeconds)
        }
    }

    var defaultExportMode: DefaultExportMode {
        didSet { defaults.set(defaultExportMode.rawValue, forKey: Keys.defaultExportMode) }
    }

    /// On by default: keeps a safety copy of the replaced original in macOS Trash
    /// whenever Overwrite Original runs, so an unexpected result can always be recovered.
    var moveOriginalToTrashOnOverwrite: Bool {
        didSet { defaults.set(moveOriginalToTrashOnOverwrite, forKey: Keys.moveOriginalToTrashOnOverwrite) }
    }

    var exportScale: ExportScale {
        didSet { defaults.set(exportScale.rawValue, forKey: Keys.exportScale) }
    }

    var exportQuality: ExportQuality {
        didSet { defaults.set(exportQuality.rawValue, forKey: Keys.exportQuality) }
    }

    var videoNamingMode: VideoNamingMode {
        didSet { defaults.set(videoNamingMode.rawValue, forKey: Keys.videoNamingMode) }
    }

    var videoCustomPrefix: String {
        didSet { defaults.set(videoCustomPrefix, forKey: Keys.videoCustomPrefix) }
    }

    /// nil = save beside the source video.
    var videoSaveDirectoryPath: String? {
        didSet {
            if let videoSaveDirectoryPath, !videoSaveDirectoryPath.isEmpty {
                defaults.set(videoSaveDirectoryPath, forKey: Keys.videoSaveDirPath)
            } else {
                defaults.removeObject(forKey: Keys.videoSaveDirPath)
            }
        }
    }

    /// Once true, Cmd+S / Export uses the remembered folder & naming without prompting again.
    var exportSettingsConfirmed: Bool {
        didSet { defaults.set(exportSettingsConfirmed, forKey: Keys.exportSettingsConfirmed) }
    }

    var frameSaveDirectoryURL: URL? {
        guard let path = frameSaveDirectoryPath, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    var videoSaveDirectoryURL: URL? {
        guard let path = videoSaveDirectoryPath, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let raw = defaults.string(forKey: Keys.namingMode),
           let mode = FrameNamingMode(rawValue: raw) {
            self.frameNamingMode = mode
        } else {
            self.frameNamingMode = .videoAndTimestamp
        }
        self.frameCustomPrefix = defaults.string(forKey: Keys.customPrefix) ?? "frame"
        self.frameSaveDirectoryPath = defaults.string(forKey: Keys.saveDirPath)
        self.frameApplyCrop = defaults.bool(forKey: Keys.applyCrop)
        self.showAdvancedTools = defaults.bool(forKey: Keys.showAdvancedTools)
        self.autoPlayOnOpen = defaults.bool(forKey: Keys.autoPlayOnOpen)
        let savedDrop = defaults.double(forKey: Keys.customDropIntroSeconds)
        self.customDropIntroSeconds = (savedDrop >= 0.1 && savedDrop <= 60.0) ? savedDrop : 1.1
        if let raw = defaults.string(forKey: Keys.defaultExportMode),
           let mode = DefaultExportMode(rawValue: raw) {
            self.defaultExportMode = mode
        } else {
            self.defaultExportMode = .workingCopy
        }
        if defaults.object(forKey: Keys.moveOriginalToTrashOnOverwrite) != nil {
            self.moveOriginalToTrashOnOverwrite = defaults.bool(forKey: Keys.moveOriginalToTrashOnOverwrite)
        } else {
            self.moveOriginalToTrashOnOverwrite = true
        }
        if let raw = defaults.string(forKey: Keys.exportScale),
           let scale = ExportScale(rawValue: raw) {
            self.exportScale = scale
        } else {
            self.exportScale = .original
        }
        if let raw = defaults.string(forKey: Keys.exportQuality),
           let quality = ExportQuality(rawValue: raw) {
            self.exportQuality = quality
        } else {
            self.exportQuality = .h264Balanced
        }
        if let raw = defaults.string(forKey: Keys.videoNamingMode),
           let mode = VideoNamingMode(rawValue: raw) {
            self.videoNamingMode = mode
        } else {
            self.videoNamingMode = .videoTimestamp
        }
        self.videoCustomPrefix = defaults.string(forKey: Keys.videoCustomPrefix) ?? "clip"
        self.videoSaveDirectoryPath = defaults.string(forKey: Keys.videoSaveDirPath)
        self.exportSettingsConfirmed = defaults.bool(forKey: Keys.exportSettingsConfirmed)

        if let data = defaults.data(forKey: Keys.savedCustomRatios),
           let decoded = try? JSONDecoder().decode([CropAspect].self, from: data) {
            self.savedCustomRatios = decoded
        } else {
            self.savedCustomRatios = CropAspect.defaultCustomPresets
        }
        if let data = defaults.data(forKey: Keys.defaultCropAspect),
           let decoded = try? JSONDecoder().decode(CropAspect.self, from: data) {
            self.defaultCropAspect = decoded
        } else {
            self.defaultCropAspect = .nineNineteen
        }
    }

    func addCustomRatio(width: Double, height: Double) -> CropAspect? {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let aspect = CropAspect.custom(width: width, height: height)
        if !CropAspect.builtInPresets.contains(aspect), !savedCustomRatios.contains(aspect) {
            savedCustomRatios.append(aspect)
        }
        return aspect
    }

    func removeCustomRatio(_ aspect: CropAspect) {
        savedCustomRatios.removeAll { $0 == aspect }
    }
}
