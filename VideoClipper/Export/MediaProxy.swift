//
//  MediaProxy.swift
//  VideoClipper
//
//  Transparent ffmpeg proxy fallback for containers/codecs AVFoundation cannot
//  play natively (e.g. WebM, AV1 on pre-M3 Macs, VP9, MKV). Uses a local ffmpeg
//  binary if installed — no bundled binary, keeping the .app footprint small.
//  Proxies are cached in the temporary directory keyed by source path, mtime,
//  and file size so reopening a clip is instant.
//

import Foundation

nonisolated enum MediaProxyError: LocalizedError {
    case ffmpegNotFound(String)
    case transcodeFailed(String)

    var errorDescription: String? {
        switch self {
        case .ffmpegNotFound(let ext):
            "Can't play .\(ext) natively, and ffmpeg wasn't found. Install it with `brew install ffmpeg` or convert to H.264 MP4."
        case .transcodeFailed(let detail):
            detail.isEmpty ? "ffmpeg couldn't convert this video for playback." : "ffmpeg conversion failed: \(detail)"
        }
    }
}

nonisolated enum MediaProxy {
    /// Additional container extensions to accept even when UTType conformance varies.
    static let extraExtensions: Set<String> = [
        "webm", "mkv", "avi", "flv", "wmv", "ogv", "m4v", "mov", "mp4", "mpg", "mpeg", "ts", "m2ts", "mts",
    ]

    /// Locates a local ffmpeg executable without requiring a shell.
    static func findFFmpeg() -> URL? {
        var candidates = [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg",
        ]
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append(String(dir) + "/ffmpeg")
            }
        }
        let fm = FileManager.default
        for candidate in candidates where fm.isExecutableFile(atPath: candidate) {
            return URL(fileURLWithPath: candidate)
        }
        return nil
    }

    /// Deterministic cache URL keyed by (path, mtime, size).
    static func cacheURL(for sourceURL: URL) -> URL {
        let attrs = try? FileManager.default.attributesOfItem(atPath: sourceURL.path)
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
        var hash: UInt64 = 5381
        for byte in "\(sourceURL.path)|\(mtime)|\(size)".utf8 {
            hash = hash &* 33 &+ UInt64(byte)
        }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("VideoClipperProxy-\(hash).mp4")
    }

    /// Converts `sourceURL` to a cached H.264/AAC `.mp4` playable by AVFoundation.
    static func ensurePlayableProxy(for sourceURL: URL) async throws -> URL {
        let output = cacheURL(for: sourceURL)
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: output.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value, size > 0 {
            return output
        }

        guard let ffmpeg = findFFmpeg() else {
            let ext = sourceURL.pathExtension.isEmpty ? "video" : sourceURL.pathExtension.lowercased()
            throw MediaProxyError.ffmpegNotFound(ext)
        }

        let token = UUID().uuidString
        let temp = fm.temporaryDirectory.appendingPathComponent("VideoClipperProxy-\(token).mp4")
        let errLog = fm.temporaryDirectory.appendingPathComponent("VideoClipperProxy-\(token).log")
        try? fm.removeItem(at: temp)
        try? fm.removeItem(at: errLog)
        fm.createFile(atPath: errLog.path, contents: nil)
        defer { try? fm.removeItem(at: errLog) }

        let exitStatus: Int32 = try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = ffmpeg
            // Even-dimension scale filter is a no-op for standard videos and prevents libx264
            // errors on odd-sized screen recordings; yuv420p guarantees AVFoundation compatibility.
            process.arguments = [
                "-hide_banner",
                "-loglevel", "error",
                "-y",
                "-i", sourceURL.path,
                "-map", "0:v:0",
                "-map", "0:a:0?",
                "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2",
                "-c:v", "libx264",
                "-preset", "fast",
                "-crf", "17",
                "-pix_fmt", "yuv420p",
                "-movflags", "+faststart",
                "-c:a", "aac",
                "-b:a", "192k",
                temp.path,
            ]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            if let errHandle = try? FileHandle(forWritingTo: errLog) {
                process.standardError = errHandle
                process.terminationHandler = { proc in
                    try? errHandle.close()
                    continuation.resume(returning: proc.terminationStatus)
                }
            } else {
                process.standardError = FileHandle.nullDevice
                process.terminationHandler = { proc in
                    continuation.resume(returning: proc.terminationStatus)
                }
            }

            do {
                try process.run()
            } catch {
                continuation.resume(throwing: MediaProxyError.transcodeFailed(error.localizedDescription))
            }
        }

        guard exitStatus == 0,
              let attrs = try? fm.attributesOfItem(atPath: temp.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value, size > 0 else {
            let errText = ((try? String(contentsOf: errLog, encoding: .utf8)) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            try? fm.removeItem(at: temp)
            let summary = errText.split(separator: "\n").suffix(3).joined(separator: " ")
            throw MediaProxyError.transcodeFailed(summary)
        }

        try? fm.removeItem(at: output)
        try fm.moveItem(at: temp, to: output)
        return output
    }

    /// Re-encodes an exported MP4 with controlled CRF bitrate via local ffmpeg so output
    /// sizes stay reasonable instead of ballooning under AVAssetExportPresetHighestQuality.
    /// Returns nil when ffmpeg is unavailable or the profile requests native max quality.
    static func compressMP4(inputURL: URL, quality: ExportQuality, muteAudio: Bool) async throws -> URL? {
        guard quality != .h264Highest, let ffmpeg = findFFmpeg() else { return nil }

        let fm = FileManager.default
        let token = UUID().uuidString
        let temp = fm.temporaryDirectory.appendingPathComponent("VideoClipperEncode-\(token).mp4")
        let errLog = fm.temporaryDirectory.appendingPathComponent("VideoClipperEncode-\(token).log")
        try? fm.removeItem(at: temp)
        try? fm.removeItem(at: errLog)
        fm.createFile(atPath: errLog.path, contents: nil)
        defer { try? fm.removeItem(at: errLog) }

        var args: [String] = [
            "-hide_banner", "-loglevel", "error", "-y",
            "-i", inputURL.path,
            "-map", "0:v:0",
        ]
        if !muteAudio {
            args.append(contentsOf: ["-map", "0:a:0?"])
        }
        switch quality {
        case .h264Balanced:
            args.append(contentsOf: ["-c:v", "libx264", "-preset", "fast", "-crf", "21", "-pix_fmt", "yuv420p"])
        case .h264Compact:
            args.append(contentsOf: ["-c:v", "libx264", "-preset", "fast", "-crf", "23", "-pix_fmt", "yuv420p"])
        case .hevcCompact:
            args.append(contentsOf: ["-c:v", "libx265", "-preset", "fast", "-crf", "24", "-pix_fmt", "yuv420p", "-tag:v", "hvc1", "-x265-params", "log-level=error"])
        case .h264Highest:
            return nil
        }
        if muteAudio {
            args.append("-an")
        } else {
            args.append(contentsOf: ["-c:a", "aac", "-b:a", "128k"])
        }
        args.append(contentsOf: ["-movflags", "+faststart", temp.path])

        let exitStatus: Int32 = try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = ffmpeg
            process.arguments = args
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            if let errHandle = try? FileHandle(forWritingTo: errLog) {
                process.standardError = errHandle
                process.terminationHandler = { proc in
                    try? errHandle.close()
                    continuation.resume(returning: proc.terminationStatus)
                }
            } else {
                process.standardError = FileHandle.nullDevice
                process.terminationHandler = { proc in
                    continuation.resume(returning: proc.terminationStatus)
                }
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: MediaProxyError.transcodeFailed(error.localizedDescription))
            }
        }

        guard exitStatus == 0,
              let attrs = try? fm.attributesOfItem(atPath: temp.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value, size > 0 else {
            let errText = ((try? String(contentsOf: errLog, encoding: .utf8)) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            try? fm.removeItem(at: temp)
            let summary = errText.split(separator: "\n").suffix(3).joined(separator: " ")
            throw MediaProxyError.transcodeFailed(summary)
        }
        return temp
    }
}
