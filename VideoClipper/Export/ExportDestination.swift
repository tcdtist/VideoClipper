//
//  ExportDestination.swift
//  VideoClipper
//
//  Export naming & safe atomic placement. Protects the original source file by
//  default; supports updating a working copy or explicit user-confirmed overwrite.
//

import Foundation

nonisolated enum ExportDestination {
    struct NamingOptions: Sendable {
        var mode: VideoNamingMode
        var customPrefix: String
        var directory: URL?
    }

    /// First free URL beside `source` (or in `options.directory`), formatted by `options.mode`.
    static func nextAvailable(
        besides source: URL,
        ext: String,
        options: NamingOptions? = nil,
        now: Date = Date(),
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> URL {
        let base = sanitize(source.deletingPathExtension().lastPathComponent)
        let folder = options?.directory ?? source.deletingLastPathComponent()
        let mode = options?.mode ?? .videoEdit
        let prefixRaw = (options?.customPrefix ?? "clip").trimmingCharacters(in: .whitespacesAndNewlines)
        let safePrefix = sanitize(prefixRaw.isEmpty ? "clip" : prefixRaw)

        let stem: String
        switch mode {
        case .videoEdit:
            stem = "\(base)-edit"
        case .timestamp:
            stem = dateStamp(now)
        case .videoTimestamp:
            stem = "\(base)_\(dateStamp(now))"
        case .customPrefix:
            for index in 1...99_999 {
                let candidate = folder.appendingPathComponent(String(format: "%@_%03d.%@", safePrefix, index, ext))
                if !fileExists(candidate) { return candidate }
            }
            return folder.appendingPathComponent("\(safePrefix)_\(UUID().uuidString).\(ext)")
        }

        for attempt in 1...10_000 {
            let name = attempt == 1 ? "\(stem).\(ext)" : "\(stem)-\(attempt).\(ext)"
            let candidate = folder.appendingPathComponent(name)
            if !fileExists(candidate) { return candidate }
        }
        return folder.appendingPathComponent("\(stem)-\(UUID().uuidString).\(ext)")
    }

    static func previewFilename(
        referenceURL: URL?,
        ext: String = "mp4",
        mode: VideoNamingMode,
        customPrefix: String,
        now: Date = Date()
    ) -> String {
        let base = sanitize(referenceURL?.deletingPathExtension().lastPathComponent ?? "video")
        let prefixRaw = customPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let safePrefix = sanitize(prefixRaw.isEmpty ? "clip" : prefixRaw)
        switch mode {
        case .videoEdit:
            return "\(base)-edit.\(ext)"
        case .timestamp:
            return "\(dateStamp(now)).\(ext)"
        case .videoTimestamp:
            return "\(base)_\(dateStamp(now)).\(ext)"
        case .customPrefix:
            return "\(safePrefix)_001.\(ext)"
        }
    }

    static func fileDates(of url: URL) -> (creation: Date?, modification: Date?) {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.creationDate] as? Date, attrs?[.modificationDate] as? Date)
    }

    static func applyFileDates(_ dates: (creation: Date?, modification: Date?), to url: URL) {
        var updates: [FileAttributeKey: Any] = [:]
        if let creation = dates.creation { updates[.creationDate] = creation }
        if let modification = dates.modification { updates[.modificationDate] = modification }
        guard !updates.isEmpty else { return }
        try? FileManager.default.setAttributes(updates, ofItemAtPath: url.path)
    }

    /// Safely writes `tempURL` to `destination` (atomically replacing an existing
    /// working copy when `allowOverwrite` is true). Refuses to overwrite `protectURL`.
    /// When `preserveDatesFrom` or `preservedDates` is supplied, restores filesystem
    /// creation & modification timestamps on `destination` after placement.
    static func place(
        _ tempURL: URL,
        at destination: URL,
        protecting protectURL: URL? = nil,
        allowOverwrite: Bool = false,
        moveReplacedToTrash: Bool = false,
        preservedDates: (creation: Date?, modification: Date?)? = nil
    ) throws {
        if let protectURL,
           destination.standardizedFileURL == protectURL.standardizedFileURL {
            throw NSError(
                domain: "VideoClipper.ExportDestination",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Refusing to overwrite the original source video."]
            )
        }
        let fm = FileManager.default
        let parentDir = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

        if fm.fileExists(atPath: destination.path) && allowOverwrite {
            if moveReplacedToTrash {
                let backupName = ".vc-orig-\(UUID().uuidString.prefix(8))-\(destination.lastPathComponent)"
                let backupURL = parentDir.appendingPathComponent(backupName)
                if (try? fm.replaceItemAt(
                    destination,
                    withItemAt: tempURL,
                    backupItemName: backupName,
                    options: [.withoutDeletingBackupItem]
                )) != nil {
                    if fm.fileExists(atPath: backupURL.path) {
                        // Rename back to a clean filename inside Trash if possible, or move directly.
                        try? fm.trashItem(at: backupURL, resultingItemURL: nil)
                    }
                    if let preservedDates { applyFileDates(preservedDates, to: destination) }
                    return
                }
            }
            if (try? fm.replaceItemAt(destination, withItemAt: tempURL)) != nil {
                if let preservedDates { applyFileDates(preservedDates, to: destination) }
                return
            }
            try? fm.removeItem(at: destination)
        }
        do {
            try fm.moveItem(at: tempURL, to: destination)
        } catch {
            try fm.copyItem(at: tempURL, to: destination)
            try? fm.removeItem(at: tempURL)
        }
        if let preservedDates { applyFileDates(preservedDates, to: destination) }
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
