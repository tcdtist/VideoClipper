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

import AVFoundation
import CoreGraphics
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

    /// Removes orphaned temporary export intermediates and stale proxy caches from
    /// `$TMPDIR` so VideoClipper never quietly accumulates gigabytes of leftover files.
    static func cleanupStaleTempFiles(
        maxExportAge: TimeInterval = 600,
        maxProxyAge: TimeInterval = 24 * 3600,
        maxProxyCacheBytes: Int64 = 500 * 1024 * 1024,
        in directory: URL = FileManager.default.temporaryDirectory,
        now: Date = Date()
    ) -> Int {
        let fm = FileManager.default
        let exportPrefixes = [
            "VideoClipperEdit-",
            "VideoClipperEncode-",
            "VideoClipperFFExport-",
            "VideoClipperCopy-",
            "VideoClipperStamp-",
            "VideoClipperTimeline-",
        ]
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var removed = 0
        var remainingProxies: [(url: URL, mtime: Date, size: Int64)] = []

        for url in urls {
            let name = url.lastPathComponent
            guard name.hasPrefix("VideoClipper") else { continue }
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else { continue }
            let mtime = values.contentModificationDate ?? .distantPast
            let age = now.timeIntervalSince(mtime)
            let size = Int64(values.fileSize ?? 0)

            if exportPrefixes.contains(where: { name.hasPrefix($0) }) {
                if age >= maxExportAge {
                    try? fm.removeItem(at: url)
                    removed += 1
                }
            } else if name.hasPrefix("VideoClipperProxy-") {
                if name.hasSuffix(".log") || age >= maxProxyAge {
                    if age >= (name.hasSuffix(".log") ? maxExportAge : maxProxyAge) {
                        try? fm.removeItem(at: url)
                        removed += 1
                    }
                } else {
                    remainingProxies.append((url, mtime, size))
                }
            }
        }

        // Keep total proxy cache bounded (oldest evicted first).
        var totalProxyBytes = remainingProxies.reduce(Int64(0)) { $0 + $1.size }
        if totalProxyBytes > maxProxyCacheBytes {
            for item in remainingProxies.sorted(by: { $0.mtime < $1.mtime }) {
                guard totalProxyBytes > maxProxyCacheBytes else { break }
                try? fm.removeItem(at: item.url)
                totalProxyBytes -= item.size
                removed += 1
            }
        }

        return removed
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

        let args = [
            "-hide_banner",
            "-loglevel", "error",
            "-fflags", "+genpts",
            "-y",
            "-i", sourceURL.path,
            "-map", "0:v:0",
            "-map", "0:a:0?",
            "-map_metadata", "0",
            "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2",
            "-c:v", "libx264",
            "-preset", "fast",
            "-crf", "17",
            "-pix_fmt", "yuv420p",
            "-avoid_negative_ts", "make_zero",
            "-movflags", "+faststart",
            "-c:a", "aac",
            "-b:a", "192k",
            temp.path,
        ]
        try await runFFmpeg(ffmpeg: ffmpeg, args: args, outputURL: temp, errLog: errLog)

        try? fm.removeItem(at: output)
        try fm.moveItem(at: temp, to: output)
        return output
    }

    /// Reads container `creation_time` / QuickTime creation date from `url`.
    /// Tries AVFoundation first, falling back to `ffprobe` for containers like WebM/MKV.
    static func readCreationDate(from url: URL) async -> Date? {
        let asset = AVURLAsset(url: url)
        if let item = try? await asset.load(.creationDate),
           let date = try? await item.load(.dateValue) {
            return date
        }
        guard let ffmpeg = findFFmpeg() else { return nil }
        let ffprobe = ffmpeg.deletingLastPathComponent().appendingPathComponent("ffprobe")
        guard FileManager.default.isExecutableFile(atPath: ffprobe.path) else { return nil }
        let raw: String? = await withCheckedContinuation { continuation in
            let process = Process()
            let pipe = Pipe()
            process.executableURL = ffprobe
            process.arguments = [
                "-v", "error",
                "-show_entries", "format_tags=creation_time",
                "-of", "default=nw=1:nk=1",
                url.path,
            ]
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            process.terminationHandler = { proc in
                guard proc.terminationStatus == 0 else {
                    continuation.resume(returning: nil)
                    return
                }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let text = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                continuation.resume(returning: text?.isEmpty == false ? text : nil)
            }
            do {
                try process.run()
            } catch {
                continuation.resume(returning: nil)
            }
        }
        guard let raw else { return nil }
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = isoFrac.date(from: raw) { return d }
        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]
        return isoPlain.date(from: raw)
    }

    static func iso8601CreationTime(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    /// Stamps `creation_time` into the MP4/MOV `mvhd` header via instant stream copy
    /// (zero re-encode). AVFoundation exports always overwrite `mvhd.creation_time`
    /// with wall-clock time, so this keeps `ffprobe`, Photos, and media managers intact.
    /// Also checks duration sanity; returns `mediaURL` unchanged if stamping fails.
    static func stampCreationTime(
        on mediaURL: URL,
        date: Date,
        outputExtension: String = "mp4"
    ) async -> URL {
        guard let ffmpeg = findFFmpeg() else { return mediaURL }
        let fm = FileManager.default
        let ext = outputExtension.lowercased() == "mov" ? "mov" : "mp4"
        let token = UUID().uuidString
        let temp = fm.temporaryDirectory.appendingPathComponent("VideoClipperStamp-\(token).\(ext)")
        let errLog = fm.temporaryDirectory.appendingPathComponent("VideoClipperStamp-\(token).log")
        try? fm.removeItem(at: temp)
        try? fm.removeItem(at: errLog)
        fm.createFile(atPath: errLog.path, contents: nil)
        defer { try? fm.removeItem(at: errLog) }

        let iso = iso8601CreationTime(date)
        let args = [
            "-hide_banner", "-loglevel", "error", "-y",
            "-i", mediaURL.path,
            "-map", "0:v:0",
            "-map", "0:a:0?",
            "-map_metadata", "0",
            "-metadata", "creation_time=\(iso)",
            "-c", "copy",
            "-movflags", "+faststart",
            temp.path,
        ]
        do {
            try await runFFmpeg(ffmpeg: ffmpeg, args: args, outputURL: temp, errLog: errLog)
            let origDur = (try? await AVURLAsset(url: mediaURL).load(.duration).seconds) ?? 0
            let stampedAsset = AVURLAsset(url: temp)
            let playable = (try? await stampedAsset.load(.isPlayable)) ?? false
            let stampedDur = (try? await stampedAsset.load(.duration).seconds) ?? 0
            if playable, origDur <= 0 || abs(stampedDur - origDur) <= max(0.5, origDur * 0.02) {
                try? fm.removeItem(at: mediaURL)
                return temp
            }
            try? fm.removeItem(at: temp)
            return mediaURL
        } catch {
            try? fm.removeItem(at: temp)
            return mediaURL
        }
    }

    /// Re-encodes an exported MP4/MOV with controlled CRF bitrate via local ffmpeg so output
    /// sizes stay reasonable instead of ballooning under AVAssetExportPresetHighestQuality.
    /// Returns nil when ffmpeg is unavailable or the profile requests native max quality.
    static func compressMP4(
        inputURL: URL,
        quality: ExportQuality,
        muteAudio: Bool,
        outputExtension: String = "mp4",
        creationDate: Date? = nil
    ) async throws -> URL? {
        guard quality != .h264Highest, let ffmpeg = findFFmpeg() else { return nil }

        let fm = FileManager.default
        let ext = outputExtension.lowercased() == "mov" ? "mov" : "mp4"
        let token = UUID().uuidString
        let temp = fm.temporaryDirectory.appendingPathComponent("VideoClipperEncode-\(token).\(ext)")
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
        args.append(contentsOf: ["-map_metadata", "0"])
        if let creationDate {
            args.append(contentsOf: ["-metadata", "creation_time=\(iso8601CreationTime(creationDate))"])
        }
        appendCodecArgs(to: &args, quality: quality, muteAudio: muteAudio)
        args.append(contentsOf: ["-movflags", "+faststart", temp.path])

        try await runFFmpeg(ffmpeg: ffmpeg, args: args, outputURL: temp, errLog: errLog)
        return temp
    }

    /// Instant lossless stream-copy fallback when `AVAssetExportPresetPassthrough` fails
    /// (e.g. `Invalid sample cursor`). Deliberately omits `-avoid_negative_ts make_zero`
    /// so ffmpeg writes an MP4/MOV `elst` edit list for frame-accurate start cuts with
    /// zero re-encoding and zero CPU fan spin.
    static func exportLosslessCopyWithFFmpeg(
        sourceURL: URL,
        timeRange: CMTimeRange?,
        muteAudio: Bool,
        outputExtension: String = "mp4",
        creationDate: Date? = nil
    ) async throws -> URL {
        guard let ffmpeg = findFFmpeg() else {
            let ext = sourceURL.pathExtension.isEmpty ? "video" : sourceURL.pathExtension.lowercased()
            throw MediaProxyError.ffmpegNotFound(ext)
        }

        let fm = FileManager.default
        let ext = outputExtension.lowercased() == "mov" ? "mov" : "mp4"
        let token = UUID().uuidString
        let temp = fm.temporaryDirectory.appendingPathComponent("VideoClipperCopy-\(token).\(ext)")
        let errLog = fm.temporaryDirectory.appendingPathComponent("VideoClipperCopy-\(token).log")
        try? fm.removeItem(at: temp)
        try? fm.removeItem(at: errLog)
        fm.createFile(atPath: errLog.path, contents: nil)
        defer { try? fm.removeItem(at: errLog) }

        var args: [String] = ["-hide_banner", "-loglevel", "error", "-y"]
        if let timeRange, timeRange.start.seconds > 0.005 {
            args.append(contentsOf: ["-ss", String(format: "%.6f", max(0, timeRange.start.seconds))])
        }
        args.append(contentsOf: ["-i", sourceURL.path])
        if let timeRange {
            let assetDuration = (try? await AVURLAsset(url: sourceURL).load(.duration).seconds) ?? 0
            let coversEnd = assetDuration > 0 && timeRange.end.seconds >= assetDuration - 0.05
            if !coversEnd, timeRange.duration.seconds > 0.01 {
                args.append(contentsOf: ["-t", String(format: "%.6f", timeRange.duration.seconds)])
            }
        }
        args.append(contentsOf: ["-map", "0:v:0"])
        if muteAudio {
            args.append("-an")
        } else {
            args.append(contentsOf: ["-map", "0:a:0?"])
        }
        args.append(contentsOf: ["-map_metadata", "0"])
        if let creationDate {
            args.append(contentsOf: ["-metadata", "creation_time=\(iso8601CreationTime(creationDate))"])
        }
        args.append(contentsOf: ["-c", "copy", "-movflags", "+faststart", temp.path])

        try await runFFmpeg(ffmpeg: ffmpeg, args: args, outputURL: temp, errLog: errLog)
        return temp
    }

    /// Direct ffmpeg export fallback used when AVFoundation throws errors such as
    /// `Invalid sample cursor` on unusual MP4/MOV timestamp or edit-list layouts.
    /// Prefers hardware VideoToolbox encoding (`~50%` single-core load, quiet fan)
    /// and falls back to software libx264/libx265 if hardware encoding fails.
    static func exportWithFFmpeg(
        sourceURL: URL,
        timeRange: CMTimeRange,
        rotationQuarters: Int,
        cropRect: CGRect?,
        muteAudio: Bool,
        outputShortEdge: CGFloat?,
        lockedAspect: CGFloat?,
        quality: ExportQuality,
        outputExtension: String = "mp4",
        creationDate: Date? = nil
    ) async throws -> URL {
        guard let ffmpeg = findFFmpeg() else {
            let ext = sourceURL.pathExtension.isEmpty ? "video" : sourceURL.pathExtension.lowercased()
            throw MediaProxyError.ffmpegNotFound(ext)
        }

        let fm = FileManager.default
        let ext = outputExtension.lowercased() == "mov" ? "mov" : "mp4"
        let token = UUID().uuidString
        let temp = fm.temporaryDirectory.appendingPathComponent("VideoClipperFFExport-\(token).\(ext)")
        let errLog = fm.temporaryDirectory.appendingPathComponent("VideoClipperFFExport-\(token).log")
        try? fm.removeItem(at: temp)
        try? fm.removeItem(at: errLog)
        fm.createFile(atPath: errLog.path, contents: nil)
        defer { try? fm.removeItem(at: errLog) }

        let startSec = max(0, timeRange.start.seconds)
        let durSec = max(0, timeRange.duration.seconds)
        let assetDuration = (try? await AVURLAsset(url: sourceURL).load(.duration).seconds) ?? 0
        let coversEnd = assetDuration > 0 && timeRange.end.seconds >= assetDuration - 0.05

        var baseArgs: [String] = [
            "-hide_banner", "-loglevel", "error", "-y",
        ]
        // Fast coarse input seek + accurate output seek avoids long scans on big files.
        let coarseSeek = max(0, startSec - 2.0)
        let fineSeek = startSec - coarseSeek
        if coarseSeek > 0.05 {
            baseArgs.append(contentsOf: ["-ss", String(format: "%.6f", coarseSeek)])
        }
        baseArgs.append(contentsOf: ["-i", sourceURL.path])
        if fineSeek > 0.001 {
            baseArgs.append(contentsOf: ["-ss", String(format: "%.6f", fineSeek)])
        }
        if !coversEnd, durSec > 0.01 {
            baseArgs.append(contentsOf: ["-t", String(format: "%.6f", durSec)])
        }
        baseArgs.append(contentsOf: ["-map", "0:v:0"])
        if !muteAudio {
            baseArgs.append(contentsOf: ["-map", "0:a:0?"])
        }
        baseArgs.append(contentsOf: ["-map_metadata", "0"])
        if let creationDate {
            baseArgs.append(contentsOf: ["-metadata", "creation_time=\(iso8601CreationTime(creationDate))"])
        }

        var filters: [String] = []
        let quarters = ((rotationQuarters % 4) + 4) % 4
        switch quarters {
        case 1: filters.append("transpose=1")
        case 2: filters.append("transpose=1,transpose=1")
        case 3: filters.append("transpose=2")
        default: break
        }
        if let cropRect, !EditMath.isIdentityCrop(cropRect) {
            let x = max(0, min(1, cropRect.minX))
            let y = max(0, min(1, cropRect.minY))
            let w = max(0.01, min(1 - x, cropRect.width))
            let h = max(0.01, min(1 - y, cropRect.height))
            filters.append(String(
                format: "crop=max(2\\,trunc(iw*%.6f/2)*2):max(2\\,trunc(ih*%.6f/2)*2):trunc(iw*%.6f/2)*2:trunc(ih*%.6f/2)*2",
                w, h, x, y
            ))
        }
        if let shortEdge = outputShortEdge, shortEdge > 0 {
            if let baseSize = await probeVideoSize(sourceURL: sourceURL, ffmpeg: ffmpeg) {
                let out = EditMath.outputDimensions(
                    baseSize: baseSize,
                    rotationQuarters: quarters,
                    cropRect: cropRect ?? EditMath.identityCrop,
                    shortEdge: shortEdge,
                    lockedAspect: lockedAspect
                )
                let ow = max(2, Int(out.width.rounded()) / 2 * 2)
                let oh = max(2, Int(out.height.rounded()) / 2 * 2)
                filters.append("scale=\(ow):\(oh)")
            }
        }
        filters.append("scale=trunc(iw/2)*2:trunc(ih/2)*2")
        baseArgs.append(contentsOf: ["-vf", filters.joined(separator: ",")])

        // Try quiet Apple Silicon hardware encoding first.
        var hwArgs = baseArgs
        appendHardwareCodecArgs(to: &hwArgs, quality: quality, muteAudio: muteAudio)
        hwArgs.append(contentsOf: ["-movflags", "+faststart", temp.path])
        if (try? await runFFmpeg(ffmpeg: ffmpeg, args: hwArgs, outputURL: temp, errLog: errLog)) != nil {
            return temp
        }

        // Software fallback if VideoToolbox declines an unusual stream.
        var swArgs = baseArgs
        appendCodecArgs(to: &swArgs, quality: quality, muteAudio: muteAudio)
        swArgs.append(contentsOf: ["-movflags", "+faststart", temp.path])
        try await runFFmpeg(ffmpeg: ffmpeg, args: swArgs, outputURL: temp, errLog: errLog)
        return temp
    }

    private static func probeVideoSize(sourceURL: URL, ffmpeg: URL) async -> CGSize? {
        let asset = AVURLAsset(url: sourceURL)
        if let vTrack = try? await asset.loadTracks(withMediaType: .video).first,
           let nat = try? await vTrack.load(.naturalSize),
           let pref = try? await vTrack.load(.preferredTransform) {
            let resolved = nat.applying(pref)
            let w = abs(resolved.width), h = abs(resolved.height)
            if w > 0 && h > 0 { return CGSize(width: w, height: h) }
        }
        let ffprobe = ffmpeg.deletingLastPathComponent().appendingPathComponent("ffprobe")
        guard FileManager.default.isExecutableFile(atPath: ffprobe.path) else { return nil }
        return await withCheckedContinuation { continuation in
            let process = Process()
            let pipe = Pipe()
            process.executableURL = ffprobe
            process.arguments = [
                "-v", "error", "-select_streams", "v:0",
                "-show_entries", "stream=width,height",
                "-of", "csv=p=0:s=x", sourceURL.path,
            ]
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            process.terminationHandler = { proc in
                guard proc.terminationStatus == 0 else {
                    continuation.resume(returning: nil)
                    return
                }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let text = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let parts = text.split(separator: "x").compactMap { Double($0) }
                if parts.count == 2, parts[0] > 0, parts[1] > 0 {
                    continuation.resume(returning: CGSize(width: parts[0], height: parts[1]))
                } else {
                    continuation.resume(returning: nil)
                }
            }
            do {
                try process.run()
            } catch {
                continuation.resume(returning: nil)
            }
        }
    }

    private static func appendHardwareCodecArgs(to args: inout [String], quality: ExportQuality, muteAudio: Bool) {
        switch quality {
        case .h264Balanced:
            args.append(contentsOf: ["-c:v", "h264_videotoolbox", "-q:v", "65", "-pix_fmt", "yuv420p"])
        case .h264Compact:
            args.append(contentsOf: ["-c:v", "h264_videotoolbox", "-q:v", "55", "-pix_fmt", "yuv420p"])
        case .hevcCompact:
            args.append(contentsOf: ["-c:v", "hevc_videotoolbox", "-q:v", "60", "-pix_fmt", "yuv420p", "-tag:v", "hvc1"])
        case .h264Highest:
            args.append(contentsOf: ["-c:v", "h264_videotoolbox", "-q:v", "80", "-pix_fmt", "yuv420p"])
        }
        if muteAudio {
            args.append("-an")
        } else {
            args.append(contentsOf: ["-c:a", "aac", "-b:a", "128k"])
        }
    }

    private static func appendCodecArgs(to args: inout [String], quality: ExportQuality, muteAudio: Bool) {
        switch quality {
        case .h264Balanced:
            args.append(contentsOf: ["-c:v", "libx264", "-preset", "fast", "-crf", "21", "-pix_fmt", "yuv420p"])
        case .h264Compact:
            args.append(contentsOf: ["-c:v", "libx264", "-preset", "fast", "-crf", "23", "-pix_fmt", "yuv420p"])
        case .hevcCompact:
            args.append(contentsOf: ["-c:v", "libx265", "-preset", "fast", "-crf", "24", "-pix_fmt", "yuv420p", "-tag:v", "hvc1", "-x265-params", "log-level=error"])
        case .h264Highest:
            args.append(contentsOf: ["-c:v", "libx264", "-preset", "fast", "-crf", "17", "-pix_fmt", "yuv420p"])
        }
        if muteAudio {
            args.append("-an")
        } else {
            args.append(contentsOf: ["-c:a", "aac", "-b:a", "128k"])
        }
    }

    private static func runFFmpeg(ffmpeg: URL, args: [String], outputURL: URL, errLog: URL) async throws {
        let fm = FileManager.default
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
              let attrs = try? fm.attributesOfItem(atPath: outputURL.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value, size > 0 else {
            let errText = ((try? String(contentsOf: errLog, encoding: .utf8)) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            try? fm.removeItem(at: outputURL)
            let summary = errText.split(separator: "\n").suffix(3).joined(separator: " ")
            throw MediaProxyError.transcodeFailed(summary)
        }
    }
}
