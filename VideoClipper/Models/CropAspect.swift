//
//  CropAspect.swift
//  VideoClipper
//
//  Crop aspect presets plus arbitrary custom W:H ratios.
//

import CoreGraphics
import Foundation

enum CropAspect: Hashable, Identifiable, Codable, Sendable {
    case freeform
    case original
    case square
    case vertical
    case nineEighteen
    case nineNineteen
    case nineNineteenFive
    case nineTwenty
    case landscape
    case portrait
    case custom(width: Double, height: Double)

    static let builtInPresets: [CropAspect] = [
        .freeform, .original, .square, .vertical, .nineEighteen, .nineNineteen,
        .nineNineteenFive, .nineTwenty, .landscape, .portrait,
    ]

    /// Shown directly in the crop bar to keep the toolbar uncluttered.
    static let primaryPresets: [CropAspect] = [
        .freeform, .original, .vertical, .nineNineteen, .square,
    ]

    /// Tucked under the "More ▾" menu in the crop bar.
    static let morePresets: [CropAspect] = [
        .nineEighteen, .nineNineteenFive, .nineTwenty, .landscape, .portrait,
    ]

    static let defaultCustomPresets: [CropAspect] = [
        .custom(width: 946, height: 2048),
    ]

    var id: String {
        switch self {
        case .freeform: "free"
        case .original: "original"
        case .square: "1:1"
        case .vertical: "9:16"
        case .nineEighteen: "9:18"
        case .nineNineteen: "9:19"
        case .nineNineteenFive: "9:19.5"
        case .nineTwenty: "9:20"
        case .landscape: "16:9"
        case .portrait: "4:5"
        case .custom(let w, let h): "custom:\(Self.format(w)):\(Self.format(h))"
        }
    }

    var label: String {
        switch self {
        case .freeform: "Free"
        case .original: "Original"
        case .square: "1:1"
        case .vertical: "9:16"
        case .nineEighteen: "9:18"
        case .nineNineteen: "9:19"
        case .nineNineteenFive: "9:19.5"
        case .nineTwenty: "9:20"
        case .landscape: "16:9"
        case .portrait: "4:5"
        case .custom(let w, let h): "\(Self.format(w)):\(Self.format(h))"
        }
    }

    var dimensions: (width: Double, height: Double)? {
        switch self {
        case .freeform, .original: nil
        case .square: (1, 1)
        case .vertical: (9, 16)
        case .nineEighteen: (9, 18)
        case .nineNineteen: (9, 19)
        case .nineNineteenFive: (9, 19.5)
        case .nineTwenty: (9, 20)
        case .landscape: (16, 9)
        case .portrait: (4, 5)
        case .custom(let w, let h): (w, h)
        }
    }

    /// Width / height; nil = the video's own displayed aspect.
    var ratio: CGFloat? {
        guard let d = dimensions, d.width > 0, d.height > 0 else { return nil }
        return CGFloat(d.width / d.height)
    }

    /// The crop-frame aspect after a +90° rotation. Swaps width and height cleanly
    /// for numeric presets and custom ratios.
    var rotated: CropAspect {
        switch self {
        case .freeform: .freeform
        case .original: .original
        case .square: .square
        case .vertical: .landscape
        case .landscape: .vertical
        case .nineEighteen: .custom(width: 18, height: 9)
        case .nineNineteen: .custom(width: 19, height: 9)
        case .nineNineteenFive: .custom(width: 19.5, height: 9)
        case .nineTwenty: .custom(width: 20, height: 9)
        case .portrait: .custom(width: 5, height: 4)
        case .custom(let w, let h): Self.fromDimensions(width: h, height: w)
        }
    }

    static func fromDimensions(width: Double, height: Double) -> CropAspect {
        let eps = 1e-6
        for preset in builtInPresets {
            guard let d = preset.dimensions else { continue }
            if abs(d.width - width) < eps && abs(d.height - height) < eps {
                return preset
            }
        }
        return .custom(width: width, height: height)
    }

    static func format(_ value: Double) -> String {
        if abs(value.rounded() - value) < 1e-6 {
            return String(Int(value.rounded()))
        }
        return String(format: "%.2f", value)
            .replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
    }
}
