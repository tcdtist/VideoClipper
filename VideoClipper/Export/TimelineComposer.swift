//
//  TimelineComposer.swift
//  VideoClipper
//
//  Timeline-mode engine. The pure regions() function is the single source of
//  truth for what is visible when: it slices the master timeline at every layer
//  boundary and names the topmost covering layer per slice (nil = gap → black).
//

@preconcurrency import AVFoundation
import Foundation

/// One slice of the master timeline with a single visible layer (or none).
struct TimelineRegion: Equatable, Sendable {
    var start: Double
    var end: Double
    /// Index into the layers array; nil renders black.
    var topLayerIndex: Int?
}

nonisolated enum TimelineComposerError: LocalizedError {
    case noVideoTrack
    case cannotBuild

    var errorDescription: String? {
        switch self {
        case .noVideoTrack: "The clip has no video track"
        case .cannotBuild: "Couldn't build the timeline composition"
        }
    }
}

nonisolated enum TimelineComposer {
    static func regions(layers: [TimelineLayer]) -> [TimelineRegion] {
        guard !layers.isEmpty else { return [] }
        var bounds: Set<Double> = [0]
        for layer in layers where layer.end > layer.start {
            bounds.insert(layer.start)
            bounds.insert(layer.end)
        }
        let sorted = bounds.sorted()
        var regions: [TimelineRegion] = []
        for (sliceStart, sliceEnd) in zip(sorted, sorted.dropFirst()) where sliceEnd - sliceStart > 1e-9 {
            let mid = (sliceStart + sliceEnd) / 2
            let top = layers.lastIndex { $0.start <= mid && $0.end >= mid && $0.end > $0.start }
            if var last = regions.last, last.topLayerIndex == top {
                last.end = sliceEnd
                regions[regions.count - 1] = last
            } else {
                regions.append(TimelineRegion(start: sliceStart, end: sliceEnd, topLayerIndex: top))
            }
        }
        return regions
    }

    /// One composition video track per layer; one instruction per region with the
    /// visible track at opacity 1 and every other overlapping track at 0. Gap
    /// regions render black. Rotation/crop transforms match ClipEditExporter's.
    static func makeComposition(
        layers: [TimelineLayer],
        sourceURL: URL,
        reversedURL: URL?,
        rotationQuarters: Int,
        cropRect: CGRect?,
        includeAudio: Bool = true
    ) async throws -> (AVMutableComposition, AVMutableVideoComposition) {
        let sourceAsset = AVURLAsset(url: sourceURL)
        guard let sourceTrack = try await sourceAsset.loadTracks(withMediaType: .video).first else {
            throw TimelineComposerError.noVideoTrack
        }
        let naturalSize = try await sourceTrack.load(.naturalSize)
        let preferredTransform = try await sourceTrack.load(.preferredTransform)
        let frameRate = (try? await sourceTrack.load(.nominalFrameRate)) ?? 30

        let quarters = ((rotationQuarters % 4) + 4) % 4
        let (baseTransform, baseSize) = EditMath.rotation(
            naturalSize: naturalSize, preferredTransform: preferredTransform, quarters: quarters)
        var transform = baseTransform
        var renderSize = baseSize
        if let cropRect, !EditMath.isIdentityCrop(cropRect) {
            (transform, renderSize) = EditMath.applyCrop(
                cropRect, transform: transform, renderSize: renderSize)
        }

        // Keep the asset itself alive for the rest of the function: AVAssetTrack.asset is a
        // weak back-reference, so an unretained temporary AVURLAsset here would be deallocated
        // as soon as loadTracks returns, and the later insertTimeRange(_:of:at:) below would
        // fail (AVFoundationErrorDomain -11800 / OSStatus -12780) reading from a track whose
        // parent asset is gone. Same pattern as ClipEditExporter.exportRotationLossless's
        // retained `asset` local.
        var reversedAsset: AVURLAsset?
        var reversedTrack: AVAssetTrack?
        if let reversedURL {
            reversedAsset = AVURLAsset(url: reversedURL)
            reversedTrack = try await reversedAsset!.loadTracks(withMediaType: .video).first
        }

        let composition = AVMutableComposition()
        var compositionTracks: [AVMutableCompositionTrack] = []
        for layer in layers {
            guard let track = composition.addMutableTrack(
                withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw TimelineComposerError.cannotBuild
            }
            let mediaTrack = (layer.reversed ? reversedTrack : nil) ?? sourceTrack
            let sourceRange = CMTimeRange(
                start: CMTime(seconds: layer.sourceIn, preferredTimescale: 600),
                end: CMTime(seconds: layer.sourceOut, preferredTimescale: 600)
            )
            let insertAt = CMTime(seconds: layer.start, preferredTimescale: 600)
            try track.insertTimeRange(sourceRange, of: mediaTrack, at: insertAt)
            if abs(layer.speed - 1.0) > 1e-4 {
                let targetDuration = CMTime(
                    seconds: layer.sourceDuration / max(0.05, layer.speed),
                    preferredTimescale: 600
                )
                track.scaleTimeRange(
                    CMTimeRange(start: insertAt, duration: sourceRange.duration),
                    toDuration: targetDuration
                )
            }
            compositionTracks.append(track)
        }

        let timelineRegions = regions(layers: layers)
        if includeAudio,
           let sourceAudio = try? await sourceAsset.loadTracks(withMediaType: .audio).first,
           let audioTrack = composition.addMutableTrack(
               withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let sourceDuration = ((try? await sourceAsset.load(.duration)) ?? .zero).seconds
            for region in timelineRegions {
                guard let top = region.topLayerIndex else { continue }
                let layer = layers[top]
                guard !layer.reversed else { continue }
                let speed = max(0.05, layer.speed)
                let srcStart = max(0, layer.sourceIn + (region.start - layer.start) * speed)
                let srcEnd = min(sourceDuration, layer.sourceIn + (region.end - layer.start) * speed)
                guard srcEnd - srcStart > 0.005 else { continue }
                let srcRange = CMTimeRange(
                    start: CMTime(seconds: srcStart, preferredTimescale: 600),
                    end: CMTime(seconds: srcEnd, preferredTimescale: 600)
                )
                let insertAt = CMTime(seconds: region.start, preferredTimescale: 600)
                if (try? audioTrack.insertTimeRange(srcRange, of: sourceAudio, at: insertAt)) != nil,
                   abs(speed - 1.0) > 1e-4 {
                    let targetDuration = CMTime(
                        seconds: max(0.005, region.end - region.start),
                        preferredTimescale: 600
                    )
                    audioTrack.scaleTimeRange(
                        CMTimeRange(start: insertAt, duration: srcRange.duration),
                        toDuration: targetDuration
                    )
                }
            }
        }

        var instructions: [AVMutableVideoCompositionInstruction] = []
        for region in timelineRegions {
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(
                start: CMTime(seconds: region.start, preferredTimescale: 600),
                end: CMTime(seconds: region.end, preferredTimescale: 600))
            instruction.backgroundColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
            if let top = region.topLayerIndex {
                var layerInstructions: [AVMutableVideoCompositionLayerInstruction] = []
                let topLayer = layers[top]
                let topTransform: CGAffineTransform
                if let segCrop = topLayer.customCropRect {
                    topTransform = EditMath.applySourceCrop(
                        segCrop, to: baseTransform, sourceSize: baseSize, outputSize: renderSize
                    )
                } else {
                    topTransform = EditMath.applyZoom(
                        topLayer.zoom, center: topLayer.zoomCenter,
                        to: transform, renderSize: renderSize
                    )
                }
                let visible = AVMutableVideoCompositionLayerInstruction(
                    assetTrack: compositionTracks[top])
                visible.setTransform(topTransform, at: .zero)
                visible.setOpacity(1, at: .zero)
                layerInstructions.append(visible)
                // Every other track with media in this region must be listed —
                // hidden explicitly — or the compositor's output is undefined.
                for (index, track) in compositionTracks.enumerated()
                where index != top
                    && layers[index].start < region.end && layers[index].end > region.start {
                    let hidden = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
                    hidden.setTransform(transform, at: .zero)
                    hidden.setOpacity(0, at: .zero)
                    layerInstructions.append(hidden)
                }
                instruction.layerInstructions = layerInstructions
            }
            instructions.append(instruction)
        }

        // Instruction ranges come from double arithmetic (start + out − in) rounded
        // once; the tracks' ends come from three separately rounded CMTimes. On the
        // 600-tick grid these can disagree by a tick for drag-produced times — and
        // instructions that miss the composition's duration even slightly invalidate
        // the whole videoComposition (AVPlayer then renders black everywhere). Snap
        // the final instruction to the real duration.
        if let last = instructions.last, last.timeRange.end != composition.duration,
           composition.duration > last.timeRange.start {
            last.timeRange = CMTimeRange(start: last.timeRange.start, end: composition.duration)
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.instructions = instructions
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = ClipEditExporter.frameDuration(for: frameRate)
        return (composition, videoComposition)
    }

    /// Exports the composed timeline to a temp .mp4 (audio preserved unless `muteAudio` is true).
    /// `range` limits the export to a master-timeline window (the work area);
    /// nil exports the whole composition.
    static func export(
        layers: [TimelineLayer],
        sourceURL: URL,
        reversedURL: URL?,
        rotationQuarters: Int,
        cropRect: CGRect?,
        range: (start: Double, end: Double)? = nil,
        muteAudio: Bool = false,
        quality: ExportQuality = .h264Highest,
        metadataSourceURL: URL? = nil
    ) async throws -> URL {
        let creationDate = await MediaProxy.readCreationDate(from: metadataSourceURL ?? sourceURL)
        let (composition, videoComposition) = try await makeComposition(
            layers: layers, sourceURL: sourceURL, reversedURL: reversedURL,
            rotationQuarters: rotationQuarters, cropRect: cropRect,
            includeAudio: !muteAudio)
        let nativePreset: String = switch quality {
        case .h264Compact:
            MediaProxy.findFFmpeg() == nil ? AVAssetExportPresetMediumQuality : AVAssetExportPresetHighestQuality
        case .hevcCompact:
            MediaProxy.findFFmpeg() == nil ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
        case .h264Balanced, .h264Highest:
            AVAssetExportPresetHighestQuality
        }
        guard let session = AVAssetExportSession(
            asset: composition, presetName: nativePreset) else {
            throw TimelineComposerError.cannotBuild
        }
        session.videoComposition = videoComposition
        ClipEditExporter.applyCreationDate(creationDate, to: session)
        if let range {
            session.timeRange = CMTimeRange(
                start: CMTime(seconds: range.start, preferredTimescale: 600),
                end: CMTime(seconds: range.end, preferredTimescale: 600))
        }
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("VideoClipperTimeline-\(UUID().uuidString).mp4")
        try? FileManager.default.removeItem(at: output)
        try await session.export(to: output, as: .mp4)
        if let compressed = try await MediaProxy.compressMP4(
            inputURL: output, quality: quality, muteAudio: muteAudio, creationDate: creationDate) {
            try? FileManager.default.removeItem(at: output)
            return compressed
        }
        if let creationDate {
            return await MediaProxy.stampCreationTime(on: output, date: creationDate, outputExtension: "mp4")
        }
        return output
    }
}
