//
//  ClipEditExporter.swift
//  VideoClipper
//
//  Ported from ClipShot. Exports a trimmed and/or rotated copy of a clip via
//  AVAssetExportSession + AVMutableVideoComposition. Audio passes through the trim
//  automatically. Pure-rotation saves (no trim, no crop) take a lossless passthrough
//  fast-path that only rewrites the orientation metadata — no re-encode, no quality loss.
//

@preconcurrency import AVFoundation
import Foundation
import os

nonisolated enum ClipEditError: LocalizedError {
    case noVideoTrack
    case cannotCreateExportSession

    var errorDescription: String? {
        switch self {
        case .noVideoTrack: "The clip has no video track"
        case .cannotCreateExportSession: "Could not create the export session"
        }
    }
}

nonisolated enum ClipEditExporter {
    /// Exports `sourceURL` limited to `timeRange`, rotated by `rotationQuarters` × 90°,
    /// cropped to `cropRect` (normalized in the displayed, post-rotation video; nil = no crop),
    /// and optionally stripped of all audio tracks when `muteAudio` is true.
    /// Re-encoded exports land in an .mp4 container (shareable everywhere); lossless
    /// rotation/mute-only fast-paths keep .mov, since passthrough accepts the source codec.
    static func export(
        sourceURL: URL,
        timeRange: CMTimeRange,
        rotationQuarters: Int,
        cropRect: CGRect? = nil,
        muteAudio: Bool = false,
        outputShortEdge: CGFloat? = nil,
        lockedAspect: CGFloat? = nil,
        quality: ExportQuality = .h264Highest,
        preferredOutputExtension: String? = nil,
        metadataSourceURL: URL? = nil
    ) async throws -> URL {
        let asset = AVURLAsset(url: sourceURL)
        guard try await asset.loadTracks(withMediaType: .video).first != nil else {
            throw ClipEditError.noVideoTrack
        }

        let targetExt = (preferredOutputExtension?.lowercased() == "mov") ? "mov" : "mp4"
        let targetFileType: AVFileType = targetExt == "mov" ? .mov : .mp4
        let creationDate = await MediaProxy.readCreationDate(from: metadataSourceURL ?? sourceURL)

        // Lossless fast-path: when there is NO crop and NO scale (only trim, rotation,
        // and/or stripping audio), remux via passthrough without re-encoding (0% CPU fan,
        // exact frame bounds via MP4 edit list).
        let quarters = ((rotationQuarters % 4) + 4) % 4
        let hasCrop = (cropRect.map { !EditMath.isIdentityCrop($0) } ?? false)
        let hasScale = (outputShortEdge ?? 0) > 0
        let assetDuration = (try? await asset.load(.duration)) ?? .zero
        let fullAssetRange = CMTimeRange(start: .zero, duration: assetDuration)
        let safeTrimRange = CMTimeRangeGetIntersection(timeRange, otherRange: fullAssetRange)
        let coversFullClip = safeTrimRange.start.seconds <= 0.005
            && safeTrimRange.duration.seconds >= assetDuration.seconds - 0.005

        if (quarters != 0 || muteAudio || !coversFullClip), !hasCrop, !hasScale {
            do {
                let url = try await exportLossless(
                    sourceURL: sourceURL,
                    timeRange: coversFullClip ? nil : safeTrimRange,
                    rotationQuarters: quarters,
                    muteAudio: muteAudio,
                    outputExtension: targetExt,
                    creationDate: creationDate)
                let stamped = if let creationDate {
                    await MediaProxy.stampCreationTime(on: url, date: creationDate, outputExtension: targetExt)
                } else {
                    url
                }
                AppLog.export.info("export: lossless fast-path succeeded (trim=\(!coversFullClip, privacy: .public), quarters=\(quarters, privacy: .public), mute=\(muteAudio, privacy: .public))")
                return stamped
            } catch {
                AppLog.export.error("export: AVFoundation passthrough failed (\(error.localizedDescription, privacy: .public)); trying ffmpeg stream copy")
            }

            // Tier 1b: Instant zero-fan ffmpeg stream copy with MP4/MOV edit list
            // (fixes `Invalid sample cursor` WITHOUT re-encoding the entire video!).
            if quarters == 0, MediaProxy.findFFmpeg() != nil {
                do {
                    let copied = try await MediaProxy.exportLosslessCopyWithFFmpeg(
                        sourceURL: sourceURL,
                        timeRange: coversFullClip ? nil : safeTrimRange,
                        muteAudio: muteAudio,
                        outputExtension: targetExt,
                        creationDate: creationDate
                    )
                    let copiedAsset = AVURLAsset(url: copied)
                    let playable = (try? await copiedAsset.load(.isPlayable)) ?? false
                    let copiedDur = (try? await copiedAsset.load(.duration).seconds) ?? 0
                    let expectedDur = coversFullClip ? assetDuration.seconds : safeTrimRange.duration.seconds
                    if playable, expectedDur <= 0 || abs(copiedDur - expectedDur) <= max(1.5, expectedDur * 0.05) {
                        AppLog.export.info("export: ffmpeg lossless copy succeeded (dur=\(copiedDur, format: .fixed(precision: 2))s)")
                        return copied
                    }
                    try? FileManager.default.removeItem(at: copied)
                    AppLog.export.error("export: ffmpeg lossless copy failed sanity check (playable=\(playable, privacy: .public), dur=\(copiedDur, format: .fixed(precision: 2))s vs expected=\(expectedDur, format: .fixed(precision: 2))s); re-encoding")
                } catch {
                    AppLog.export.error("export: ffmpeg lossless copy failed (\(error.localizedDescription, privacy: .public)); re-encoding")
                }
            }
        }

        do {
            let exportAsset: AVAsset
            let exportRange: CMTimeRange
            if muteAudio {
                guard let sourceVideo = try await asset.loadTracks(withMediaType: .video).first else {
                    throw ClipEditError.noVideoTrack
                }
                let composition = AVMutableComposition()
                guard let videoTrack = composition.addMutableTrack(
                    withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                    throw ClipEditError.cannotCreateExportSession
                }
                try videoTrack.insertTimeRange(safeTrimRange, of: sourceVideo, at: .zero)
                videoTrack.preferredTransform = try await sourceVideo.load(.preferredTransform)
                exportAsset = composition
                exportRange = CMTimeRange(start: .zero, duration: composition.duration)
            } else {
                exportAsset = asset
                exportRange = safeTrimRange
            }

            let nativePreset: String = switch quality {
            case .h264Compact:
                MediaProxy.findFFmpeg() == nil ? AVAssetExportPresetMediumQuality : AVAssetExportPresetHighestQuality
            case .hevcCompact:
                MediaProxy.findFFmpeg() == nil ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
            case .h264Balanced, .h264Highest:
                AVAssetExportPresetHighestQuality
            }
            guard let exportSession = AVAssetExportSession(asset: exportAsset, presetName: nativePreset) else {
                throw ClipEditError.cannotCreateExportSession
            }
            exportSession.timeRange = exportRange
            applyCreationDate(creationDate, to: exportSession)

            if let videoComposition = await makeVideoComposition(
                asset: exportAsset,
                rotationQuarters: rotationQuarters,
                cropRect: cropRect,
                outputShortEdge: outputShortEdge,
                lockedAspect: lockedAspect
            ) {
                exportSession.videoComposition = videoComposition
            }

            let outputURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("VideoClipperEdit-\(UUID().uuidString).\(targetExt)")
            try? FileManager.default.removeItem(at: outputURL)

            do {
                try await exportSession.export(to: outputURL, as: targetFileType)
            } catch {
                try? FileManager.default.removeItem(at: outputURL)
                throw error
            }

            do {
                if let compressed = try await MediaProxy.compressMP4(
                    inputURL: outputURL, quality: quality, muteAudio: muteAudio,
                    outputExtension: targetExt, creationDate: creationDate) {
                    try? FileManager.default.removeItem(at: outputURL)
                    return compressed
                }
            } catch {
                try? FileManager.default.removeItem(at: outputURL)
                throw error
            }
            if let creationDate {
                return await MediaProxy.stampCreationTime(on: outputURL, date: creationDate, outputExtension: targetExt)
            }
            return outputURL
        } catch {
            // CoreMedia / AVAssetExportSession can fail with `Invalid sample cursor` on MP4s
            // with quirky sample tables or edit lists. Fall back cleanly to local ffmpeg.
            guard MediaProxy.findFFmpeg() != nil else { throw error }
            AppLog.export.error("export: AVAssetExportSession failed (\(error.localizedDescription, privacy: .public)); retrying via ffmpeg")
            return try await MediaProxy.exportWithFFmpeg(
                sourceURL: sourceURL,
                timeRange: safeTrimRange,
                rotationQuarters: quarters,
                cropRect: cropRect,
                muteAudio: muteAudio,
                outputShortEdge: outputShortEdge,
                lockedAspect: lockedAspect,
                quality: quality,
                outputExtension: targetExt,
                creationDate: creationDate
            )
        }
    }

    static func applyCreationDate(_ date: Date?, to session: AVAssetExportSession) {
        guard let date else { return }
        let iso = MediaProxy.iso8601CreationTime(date)
        let common = AVMutableMetadataItem()
        common.identifier = .commonIdentifierCreationDate
        common.value = iso as NSString
        let qt = AVMutableMetadataItem()
        qt.identifier = .quickTimeMetadataCreationDate
        qt.value = iso as NSString
        var items = session.metadata ?? []
        items.removeAll {
            $0.identifier == .commonIdentifierCreationDate
                || $0.identifier == .quickTimeMetadataCreationDate
        }
        items.append(contentsOf: [common, qt])
        session.metadata = items
    }

    /// Lossless trim, rotation, and/or audio-strip export via passthrough remuxing.
    /// Keeps the full source range in the composition and applies `timeRange` on the
    /// export session so MP4 edit lists (`elst`) hide preroll keyframes cleanly with
    /// zero video re-encoding.
    private static func exportLossless(
        sourceURL: URL,
        timeRange: CMTimeRange?,
        rotationQuarters quarters: Int,
        muteAudio: Bool,
        outputExtension: String,
        creationDate: Date?
    ) async throws -> URL {
        let asset = AVURLAsset(url: sourceURL)
        guard let sourceVideo = try await asset.loadTracks(withMediaType: .video).first else {
            throw ClipEditError.noVideoTrack
        }

        let exportAsset: AVAsset
        if quarters == 0, !muteAudio {
            // Avoid wrapping in AVMutableComposition for pure trim-only passthrough;
            // CoreMedia handles native AVURLAsset sample cursors more reliably.
            exportAsset = asset
        } else {
            let duration = try await asset.load(.duration)
            let fullRange = CMTimeRange(start: .zero, duration: duration)

            let composition = AVMutableComposition()
            guard let videoTrack = composition.addMutableTrack(
                withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw ClipEditError.cannotCreateExportSession
            }
            try videoTrack.insertTimeRange(fullRange, of: sourceVideo, at: .zero)

            if !muteAudio,
               let sourceAudio = try? await asset.loadTracks(withMediaType: .audio).first,
               let audioTrack = composition.addMutableTrack(
                   withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                try? audioTrack.insertTimeRange(fullRange, of: sourceAudio, at: .zero)
            }

            let naturalSize = try await sourceVideo.load(.naturalSize)
            let preferredTransform = try await sourceVideo.load(.preferredTransform)
            if quarters != 0 {
                let (transform, _) = EditMath.rotation(
                    naturalSize: naturalSize, preferredTransform: preferredTransform, quarters: quarters)
                videoTrack.preferredTransform = transform
            } else {
                videoTrack.preferredTransform = preferredTransform
            }
            exportAsset = composition
        }

        guard let exportSession = AVAssetExportSession(asset: exportAsset, presetName: AVAssetExportPresetPassthrough) else {
            throw ClipEditError.cannotCreateExportSession
        }
        if let timeRange {
            exportSession.timeRange = timeRange
        }
        applyCreationDate(creationDate, to: exportSession)
        let ext = outputExtension.lowercased() == "mov" ? "mov" : "mp4"
        let fileType: AVFileType = ext == "mov" ? .mov : .mp4
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("VideoClipperEdit-\(UUID().uuidString).\(ext)")
        try? FileManager.default.removeItem(at: outputURL)
        try await exportSession.export(to: outputURL, as: fileType)
        return outputURL
    }

    /// Preserves fractional NTSC frame rates (23.976, 29.97, 59.94) instead of rounding.
    static func frameDuration(for frameRate: Float) -> CMTime {
        guard frameRate.isFinite, frameRate > 0 else { return CMTime(value: 1, timescale: 30) }
        let fps = Double(frameRate)
        let ntscRates: [(Double, CMTime)] = [
            (24000.0 / 1001.0, CMTime(value: 1001, timescale: 24000)),
            (30000.0 / 1001.0, CMTime(value: 1001, timescale: 30000)),
            (60000.0 / 1001.0, CMTime(value: 1001, timescale: 60000)),
        ]
        for (rate, duration) in ntscRates where abs(fps - rate) < 0.015 {
            return duration
        }
        let rounded = fps.rounded()
        if abs(fps - rounded) < 0.01 {
            return CMTime(value: 1, timescale: CMTimeScale(max(1, rounded)))
        }
        return CMTime(value: 1000, timescale: CMTimeScale(max(1000, (fps * 1000).rounded())))
    }

    /// Builds a rotation/crop/scale video composition for the asset URL, or nil when no edit needs one.
    /// Reused for export, live preview (AVPlayerItem.videoComposition), and PNG capture.
    static func makeVideoComposition(
        url: URL,
        rotationQuarters: Int,
        cropRect: CGRect? = nil,
        outputShortEdge: CGFloat? = nil,
        lockedAspect: CGFloat? = nil
    ) async -> AVMutableVideoComposition? {
        await makeVideoComposition(
            asset: AVURLAsset(url: url),
            rotationQuarters: rotationQuarters,
            cropRect: cropRect,
            outputShortEdge: outputShortEdge,
            lockedAspect: lockedAspect
        )
    }

    static func makeVideoComposition(
        asset: AVAsset,
        rotationQuarters: Int,
        cropRect: CGRect? = nil,
        outputShortEdge: CGFloat? = nil,
        lockedAspect: CGFloat? = nil
    ) async -> AVMutableVideoComposition? {
        let quarters = ((rotationQuarters % 4) + 4) % 4
        let crop = (cropRect.map { !EditMath.isIdentityCrop($0) } ?? false) ? cropRect : nil
        let targetShortEdge = (outputShortEdge ?? 0) > 0 ? outputShortEdge : nil
        guard quarters != 0 || crop != nil || targetShortEdge != nil else { return nil }
        guard let videoTrack = try? await asset.loadTracks(withMediaType: .video).first else { return nil }
        guard let naturalSize = try? await videoTrack.load(.naturalSize),
              let preferredTransform = try? await videoTrack.load(.preferredTransform),
              let duration = try? await asset.load(.duration) else { return nil }
        let frameRate = (try? await videoTrack.load(.nominalFrameRate)) ?? 30

        var (transform, renderSize) = EditMath.rotation(
            naturalSize: naturalSize,
            preferredTransform: preferredTransform,
            quarters: quarters
        )

        if let crop {
            (transform, renderSize) = EditMath.applyCrop(crop, transform: transform, renderSize: renderSize)
        }
        if let targetShortEdge {
            (transform, renderSize) = EditMath.scale(
                transform: transform, renderSize: renderSize,
                toShortEdge: targetShortEdge, lockedAspect: lockedAspect)
        }

        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
        layerInstruction.setTransform(transform, at: .zero)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        instruction.layerInstructions = [layerInstruction]

        let videoComposition = AVMutableVideoComposition()
        videoComposition.instructions = [instruction]
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = frameDuration(for: frameRate)
        return videoComposition
    }
}
