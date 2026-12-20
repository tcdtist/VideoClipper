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

@Observable
final class AppSettings {
    private enum Keys {
        static let namingMode = "vc.frameNamingMode"
        static let customPrefix = "vc.frameCustomPrefix"
        static let saveDirPath = "vc.frameSaveDirectoryPath"
        static let applyCrop = "vc.frameApplyCrop"
        static let savedCustomRatios = "vc.savedCustomRatios"
        static let showAdvancedTools = "vc.showAdvancedTools"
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

    /// Hidden by default for a clean, minimal editor UI.
    var showAdvancedTools: Bool {
        didSet { defaults.set(showAdvancedTools, forKey: Keys.showAdvancedTools) }
    }

    var frameSaveDirectoryURL: URL? {
        guard let path = frameSaveDirectoryPath, !path.isEmpty else { return nil }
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

        if let data = defaults.data(forKey: Keys.savedCustomRatios),
           let decoded = try? JSONDecoder().decode([CropAspect].self, from: data) {
            self.savedCustomRatios = decoded
        } else {
            self.savedCustomRatios = CropAspect.defaultCustomPresets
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
