//
//  FramePngExporter.swift
//  VideoClipper
//
//  Exports the current video frame as a full-resolution lossless PNG (preserving
//  native dimensions and color space) or copies it to the macOS clipboard.
//

@preconcurrency import AVFoundation
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated enum FramePngError: LocalizedError {
    case captureFailed(Double)
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .captureFailed(let time):
            String(format: "Couldn't capture the frame at %.2fs", time)
        case .encodingFailed:
            "Couldn't encode frame as PNG"
        }
    }
}

nonisolated enum FramePngExporter {
    struct NamingOptions: Sendable {
        var mode: FrameNamingMode
        var customPrefix: String
        var directory: URL?
    }

    /// Captures a single frame at `time` without downscaling.
    /// When `cropRect` is non-nil (or rotation != 0), uses the exact same video composition
    /// as the preview and video exporter.
    static func captureCGImage(
        sourceURL: URL,
        at time: Double,
        rotationQuarters: Int,
        cropRect: CGRect?
    ) async throws -> CGImage {
        let asset = AVURLAsset(url: sourceURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let needsComposition = ((rotationQuarters % 4) + 4) % 4 != 0
            || (cropRect.map { !EditMath.isIdentityCrop($0) } ?? false)
        if needsComposition,
           let composition = await ClipEditExporter.makeVideoComposition(
               url: sourceURL, rotationQuarters: rotationQuarters, cropRect: cropRect) {
            generator.videoComposition = composition
        } else {
            generator.appliesPreferredTrackTransform = true
        }

        let cmTime = CMTime(seconds: max(0, time), preferredTimescale: 600)
        guard let image = try? await generator.image(at: cmTime).image else {
            throw FramePngError.captureFailed(time)
        }
        return image
    }

    /// Saves the captured frame as a lossless PNG using `options`.
    static func savePNG(
        sourceURL: URL,
        outputReferenceURL: URL,
        at time: Double,
        rotationQuarters: Int,
        cropRect: CGRect?,
        options: NamingOptions,
        now: Date = Date()
    ) async throws -> URL {
        let image = try await captureCGImage(
            sourceURL: sourceURL, at: time, rotationQuarters: rotationQuarters, cropRect: cropRect)
        let targetDir = options.directory ?? outputReferenceURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let destination = nextAvailableURL(
            in: targetDir,
            referenceURL: outputReferenceURL,
            time: time,
            mode: options.mode,
            customPrefix: options.customPrefix,
            now: now
        )

        guard let dest = CGImageDestinationCreateWithURL(
            destination as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw FramePngError.encodingFailed
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw FramePngError.encodingFailed
        }
        AppLog.export.info("saved PNG \(image.width)x\(image.height) → \(destination.lastPathComponent, privacy: .public)")
        return destination
    }

    /// Encodes a CGImage to PNG Data preserving native dimensions and color space.
    static func pngData(for image: CGImage) throws -> Data {
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutable as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            throw FramePngError.encodingFailed
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw FramePngError.encodingFailed
        }
        return mutable as Data
    }

    /// Formats a preview filename for the Settings UI.
    static func previewFilename(
        referenceURL: URL?,
        time: Double,
        mode: FrameNamingMode,
        customPrefix: String,
        now: Date = Date()
    ) -> String {
        let base = sanitize(referenceURL?.deletingPathExtension().lastPathComponent ?? "video")
        let prefix = sanitize(customPrefix.trimmingCharacters(in: .whitespacesAndNewlines))
        let safePrefix = prefix.isEmpty ? "frame" : prefix
        switch mode {
        case .videoAndTimestamp:
            return "\(base)_t\(String(format: "%.2f", max(0, time)))s.png"
        case .dateTime:
            return "\(dateStamp(now)).png"
        case .videoAndDateTime:
            return "\(base)_\(dateStamp(now)).png"
        case .customPrefix:
            return "\(safePrefix)_001.png"
        }
    }

    /// Returns the first non-existing URL according to `mode`, never overwriting existing files.
    static func nextAvailableURL(
        in directory: URL,
        referenceURL: URL,
        time: Double,
        mode: FrameNamingMode,
        customPrefix: String,
        now: Date = Date(),
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> URL {
        let base = sanitize(referenceURL.deletingPathExtension().lastPathComponent)
        let cleanedPrefix = sanitize(customPrefix.trimmingCharacters(in: .whitespacesAndNewlines))
        let safePrefix = cleanedPrefix.isEmpty ? "frame" : cleanedPrefix

        let stem: String
        switch mode {
        case .videoAndTimestamp:
            stem = "\(base)_t\(String(format: "%.2f", max(0, time)))s"
        case .dateTime:
            stem = dateStamp(now)
        case .videoAndDateTime:
            stem = "\(base)_\(dateStamp(now))"
        case .customPrefix:
            for index in 1...99_999 {
                let candidate = directory.appendingPathComponent(String(format: "%@_%03d.png", safePrefix, index))
                if !fileExists(candidate) { return candidate }
            }
            return directory.appendingPathComponent("\(safePrefix)_\(UUID().uuidString).png")
        }

        for attempt in 1...10_000 {
            let name = attempt == 1 ? "\(stem).png" : "\(stem)-\(attempt).png"
            let candidate = directory.appendingPathComponent(name)
            if !fileExists(candidate) { return candidate }
        }
        return directory.appendingPathComponent("\(stem)-\(UUID().uuidString).png")
    }

    private static func dateStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter.string(from: date)
    }

    private static func sanitize(_ input: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|")
        return input.components(separatedBy: forbidden).joined(separator: "_")
    }
}
