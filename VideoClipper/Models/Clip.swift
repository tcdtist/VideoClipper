//
//  Clip.swift
//  VideoClipper
//
//  One dropped video file plus its staged (unsaved) edits. Edits live on the clip —
//  not on the editor — so switching clips in the filmstrip never loses work.
//

@preconcurrency import AVFoundation
import AppKit
import Observation

enum ExportState {
    case idle
    case exporting
    case done(URL)
    case failed(String)

    var isExporting: Bool { if case .exporting = self { true } else { false } }
    var exportedURL: URL? { if case .done(let url) = self { url } else { nil } }
}

/// Swatches for painting over a marked frame. RGB kept here as the single source
/// for both the SwiftUI and CoreGraphics sides.
enum PaintColor: CaseIterable, Sendable {
    case red, yellow, green, white, black

    nonisolated var rgb: (r: CGFloat, g: CGFloat, b: CGFloat) {
        switch self {
        case .red: (1.0, 0.23, 0.19)
        case .yellow: (1.0, 0.8, 0.0)
        case .green: (0.2, 0.84, 0.29)
        case .white: (1.0, 1.0, 1.0)
        case .black: (0.0, 0.0, 0.0)
        }
    }
}

/// How a stroke's points are interpreted: a freehand path, or a rectangle/ellipse
/// spanned by two corner points.
enum PaintShapeKind: CaseIterable, Sendable {
    case freehand, rectangle, ellipse
}

/// One paint stroke over a marked frame. Points and width are normalized to the
/// displayed (preview) frame, so they bake resolution-independently. Shapes carry
/// exactly two points: the drag's start and end corners.
struct PaintStroke: Identifiable, Sendable {
    static let defaultWidth: CGFloat = 0.008

    let id = UUID()
    var kind: PaintShapeKind = .freehand
    var points: [CGPoint]
    var color: PaintColor
    var width: CGFloat = defaultWidth
}

/// A tagged frame for the handoff export: a point in time plus an optional note
/// and freehand paint strokes (baked into the exported image).
struct FrameMarker: Identifiable {
    let id = UUID()
    var time: Double
    var note: String = ""
    var strokes: [PaintStroke] = []
}

/// One undo step: the complete staged-edit state of a clip. Snapshot-based so a
/// single mechanism covers trim, rotation, crop, markers+paint, and timeline
/// layers alike.
struct EditSnapshot {
    var trimStart: Double
    var trimEnd: Double
    var rotationSteps: Int
    var removeAudioOnExport: Bool
    var cropRect: CGRect
    var cropAspect: CropAspect
    var markers: [FrameMarker]
    var timelineLayers: [TimelineLayer]
}

@Observable
final class Clip: Identifiable {
    let id = UUID()
    let url: URL
    /// Playable H.264/AAC proxy URL when `url` isn't directly playable by AVFoundation.
    var proxyURL: URL?
    /// URL used for playback, thumbnails, preview compositions, and export reads.
    var mediaURL: URL { proxyURL ?? url }

    var duration: Double = 0
    var frameRate: Double = 30
    /// Orientation-resolved pixel dimensions of the source video.
    var videoSize: CGSize = .zero
    /// Displayed aspect of the source (orientation-resolved), before any user rotation.
    var videoAspect: CGFloat = 16.0 / 9.0
    var posterImage: NSImage?
    var stripThumbnails: [NSImage] = []
    var isLoaded = false
    var isTranscoding = false
    var statusMessage: String?
    var loadFailed = false
    var loadErrorMessage: String?

    // Staged edits.
    var trimStart: Double = 0
    var trimEnd: Double = 0
    var rotationSteps = 0
    /// Preview monitoring mute only — always muted on open so videos never startle you.
    /// Does NOT strip audio from exported video.
    var isMuted = true
    /// Explicit export edit: when true, exported video strips all audio tracks.
    var removeAudioOnExport = false
    /// Normalized (0…1, top-left origin) in the displayed, post-rotation video.
    var cropRect = EditMath.identityCrop
    var cropAspect: CropAspect = .original
    /// Sorted by time (AppModel.toggleMarker maintains the order).
    var markers: [FrameMarker] = []

    /// Timeline-mode layers; array order is z-order (last = topmost). Empty =
    /// no timeline. Staged like every other edit.
    var timelineLayers: [TimelineLayer] = []
    var reversedAsset: ReversedAssetState = .idle

    var exportState: ExportState = .idle
    var frameExportState: ExportState = .idle
    var lastSavedPngURL: URL?
    /// The exported working copy for this clip. Subsequent saves overwrite this file
    /// instead of creating -2/-3 duplicates, while keeping the original `url` untouched.
    var workingOutputURL: URL?

    /// Per-clip edit history (AppModel.recordUndo/undo/redo drive these).
    var undoStack: [EditSnapshot] = []
    var redoStack: [EditSnapshot] = []

    func editSnapshot() -> EditSnapshot {
        EditSnapshot(
            trimStart: trimStart, trimEnd: trimEnd, rotationSteps: rotationSteps,
            removeAudioOnExport: removeAudioOnExport,
            cropRect: cropRect, cropAspect: cropAspect,
            markers: markers, timelineLayers: timelineLayers)
    }

    func restore(_ snapshot: EditSnapshot) {
        trimStart = snapshot.trimStart
        trimEnd = snapshot.trimEnd
        rotationSteps = snapshot.rotationSteps
        removeAudioOnExport = snapshot.removeAudioOnExport
        cropRect = snapshot.cropRect
        cropAspect = snapshot.cropAspect
        markers = snapshot.markers
        timelineLayers = snapshot.timelineLayers
    }

    @ObservationIgnored private var loadTask: Task<Void, Never>?

    init(url: URL) {
        self.url = url
    }

    /// Kicks off the async metadata/poster load once. Kept as a handle so thumbnail
    /// generation and clip selection can await it — selecting a clip right after
    /// dropping it must not race the load or bind an unplayable raw URL.
    func startLoading() {
        guard loadTask == nil else { return }
        loadTask = Task { await self.load() }
    }

    func waitForLoad() async {
        await loadTask?.value
    }

    /// Resets staged edits and reloads metadata from disk (used after in-place overwrite).
    func reloadFromDisk() async {
        loadTask = nil
        proxyURL = nil
        stripThumbnails = []
        posterImage = nil
        trimStart = 0
        trimEnd = 0
        rotationSteps = 0
        removeAudioOnExport = false
        cropRect = EditMath.identityCrop
        cropAspect = .original
        markers = []
        timelineLayers = []
        reversedAsset = .idle
        undoStack = []
        redoStack = []
        workingOutputURL = nil
        loadFailed = false
        loadErrorMessage = nil
        isLoaded = false
        let task = Task { await self.load() }
        loadTask = task
        await task.value
    }

    var rotationQuarters: Int { ((rotationSteps % 4) + 4) % 4 }
    /// Displayed aspect after user rotation, before crop.
    var rotatedAspect: CGFloat { rotationQuarters % 2 == 0 ? videoAspect : 1 / videoAspect }
    /// Displayed aspect after rotation and the staged crop — what the preview shows.
    var previewAspect: CGFloat {
        isCropped ? rotatedAspect * cropRect.width / cropRect.height : rotatedAspect
    }

    var trimmedDuration: Double { max(0, trimEnd - trimStart) }
    var isTrimmed: Bool { duration > 0 && (trimStart > 0.005 || trimEnd < duration - 0.005) }
    var isCropped: Bool { !EditMath.isIdentityCrop(cropRect) }
    var isRotated: Bool { rotationQuarters != 0 }
    var hasActiveTimeline: Bool { !timelineLayers.isEmpty }
    var hasEdits: Bool { isTrimmed || isCropped || isRotated || removeAudioOnExport || hasActiveTimeline }

    /// Loads duration, orientation-resolved aspect, and a filmstrip poster frame.
    /// Falls back to a cached local ffmpeg H.264/AAC proxy when AVFoundation cannot
    /// play the source directly (e.g. WebM, AV1 on pre-M3 Macs, VP9, MKV).
    func load() async {
        var activeURL = url
        var asset = AVURLAsset(url: activeURL)
        let directPlayable = (try? await asset.load(.isPlayable)) ?? false
        let directTrack = try? await asset.loadTracks(withMediaType: .video).first

        if !directPlayable || directTrack == nil {
            let ext = url.pathExtension.isEmpty ? "video" : url.pathExtension.uppercased()
            isTranscoding = true
            statusMessage = "Converting \(ext) for playback…"
            AppLog.editor.info("load: native playback unavailable for \(self.url.lastPathComponent, privacy: .public); trying ffmpeg proxy")
            do {
                let proxy = try await MediaProxy.ensurePlayableProxy(for: url)
                proxyURL = proxy
                activeURL = proxy
                asset = AVURLAsset(url: activeURL)
            } catch {
                isTranscoding = false
                statusMessage = nil
                loadFailed = true
                loadErrorMessage = error.localizedDescription
                AppLog.editor.error("load: proxy failed for \(self.url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return
            }
            isTranscoding = false
            statusMessage = nil
        }

        let durationTime = (try? await asset.load(.duration)) ?? .zero
        duration = max(0.1, durationTime.seconds)
        trimStart = 0
        trimEnd = duration

        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              ((try? await asset.load(.isPlayable)) ?? false) else {
            loadFailed = true
            loadErrorMessage = "No playable video track found in \(url.lastPathComponent)."
            AppLog.editor.error("load: no playable video track in \(self.url.lastPathComponent, privacy: .public)")
            return
        }
        let size = (try? await track.load(.naturalSize)) ?? .zero
        let transform = (try? await track.load(.preferredTransform)) ?? .identity
        let nominalFPS = (try? await track.load(.nominalFrameRate)) ?? 30
        if nominalFPS > 0 { frameRate = Double(nominalFPS) }
        let resolved = size.applying(transform)
        let w = abs(resolved.width), h = abs(resolved.height)
        if w > 0, h > 0 {
            videoSize = CGSize(width: w, height: h)
            videoAspect = w / h
        }

        if let data = await Self.thumbnailDatas(url: activeURL, duration: duration, count: 1).first {
            posterImage = NSImage(data: data)
        }
        isLoaded = true
        AppLog.editor.info("load done: \(self.url.lastPathComponent, privacy: .public) \(self.duration, format: .fixed(precision: 2))s proxy=\(self.proxyURL != nil, privacy: .public)")
    }

    /// Generates the trim strip's thumbnails (lazily, first time the clip is selected).
    func loadStripThumbnails() async {
        await loadTask?.value
        guard stripThumbnails.isEmpty, duration > 0, !loadFailed else { return }
        let datas = await Self.thumbnailDatas(url: mediaURL, duration: duration, count: 10)
        stripThumbnails = datas.compactMap { NSImage(data: $0) }
    }

    /// Off-main thumbnail generation (the image generator is not Sendable, so it stays here;
    /// JPEG data crosses back to the main actor).
    nonisolated private static func thumbnailDatas(url: URL, duration: Double, count: Int) async -> [Data] {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 240)
        var datas: [Data] = []
        for index in 0..<count {
            let fraction = (Double(index) + 0.5) / Double(count)
            let time = CMTime(seconds: duration * fraction, preferredTimescale: 600)
            if let cg = try? await generator.image(at: time).image {
                let rep = NSBitmapImageRep(cgImage: cg)
                if let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.5]) {
                    datas.append(data)
                }
            }
        }
        return datas
    }
}
