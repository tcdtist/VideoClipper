//
//  AppModel.swift
//  VideoClipper
//
//  Central app state: the clip bin, the shared player, the active tool, and export
//  orchestration. One AVPlayer is reused across clips (ClipShot's model); staged
//  edits live on each Clip.
//

@preconcurrency import AVFoundation
import AppKit
import Observation
import UniformTypeIdentifiers

@Observable
final class AppModel {
    let settings = AppSettings()
    var clips: [Clip] = []
    var selectedClipID: Clip.ID?
    var activeTool: Tool?
    var isPlaying = false
    var currentTime: Double = 0
    var errorMessage: String?
    /// Transient status toast shown at the bottom of the canvas (e.g. after moving a clip to Trash).
    struct StatusToast: Identifiable, Equatable {
        let id = UUID()
        let icon: String
        let message: String
    }
    var statusToast: StatusToast?
    /// Transient confirmation label after saving or copying a PNG frame.
    var lastFrameFeedback: String?
    /// Shown once before the first video export when settings haven't been confirmed yet.
    var showFirstExportSheet = false
    /// Confirmation alert before permanently overwriting the original source file.
    var showOverwriteOriginalAlert = false
    /// True while a marker note field has focus — bare-key menu shortcuts
    /// (I/O/M/space/arrows) disable themselves so typing isn't hijacked.
    var isEditingNote = false
    /// Marker hovered in the timeline lane or the panel — the counterpart highlights.
    var highlightedMarkerID: FrameMarker.ID?
    /// One-shot request (consumed by MarkerPanel) to focus a marker's note field.
    var noteFocusRequest: FrameMarker.ID?
    /// Bumped when video interaction (scrub, play) should drop note-field focus, so
    /// M works right after scrubbing without pressing Enter first. MarkerPanel listens.
    private(set) var noteBlurSignal = 0

    /// Timeline mode: the layer selected for editing.
    var selectedLayerID: TimelineLayer.ID?
    /// Roughly one frame — the floor only guards against a degenerate
    /// zero-length layer; picking tiny segments is what the timeline zoom is for.
    let minLayerLength = 0.02
    /// Work area toggle: playback confined between the layers' first in point
    /// and last out point.
    var workAreaEnabled = false

    /// Live-derived work area (first in, last out of the layers), so layer edits
    /// auto-apply; nil when disabled, outside Timeline mode, or with no layers.
    var workAreaBounds: (start: Double, end: Double)? {
        guard workAreaEnabled, activeTool == .timeline, let clip = selectedClip else { return nil }
        return Self.layerSpan(of: clip)
    }

    /// First in / last out of the clip's layers.
    private static func layerSpan(of clip: Clip) -> (start: Double, end: Double)? {
        guard !clip.timelineLayers.isEmpty else { return nil }
        return (clip.timelineLayers.map(\.start).min() ?? 0,
                clip.timelineLayers.map(\.end).max() ?? 0)
    }

    /// Drops note-field focus if a note is being edited.
    func endNoteEditing() {
        guard isEditingNote else { return }
        noteBlurSignal += 1
    }

    @ObservationIgnored let player = AVPlayer()
    @ObservationIgnored private var timeObserver: Any?
    /// Guards async clip-selection binding (e.g. during ffmpeg proxy conversion).
    @ObservationIgnored private var selectionGeneration = 0
    /// Guards async preview-composition application against clip switches mid-await.
    @ObservationIgnored private var previewGeneration = 0
    @ObservationIgnored private var timelineGeneration = 0
    @ObservationIgnored private var timelineRebuildTask: Task<Void, Never>?
    @ObservationIgnored private var feedbackTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    /// Injectable file-trashing action (defaults to moving to the macOS Trash).
    @ObservationIgnored var trashFile: (URL) throws -> Void = { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }
    /// Snapshot captured on entering Crop mode so Cancel/Esc restores cleanly.
    @ObservationIgnored private var cropEntrySnapshot: EditSnapshot?
    @ObservationIgnored private var pendingExportClipID: Clip.ID?
    /// Visual framing-box mode inside Timeline so users can drag/resize a crop box
    /// directly on the **uncropped** full frame for the selected segment only.
    var isFramingSegment = false
    /// When true, Timeline `Crop Box` shows the full uncropped rotated frame so the user
    /// can move/resize freely across the entire original video angle.
    var isFramingFullSource = false

    enum Tool { case trim, crop, scale, marker, timeline }

    /// Minimum trim span (~1 frame at 30fps) so short cuts are never blocked.
    let minTrim: Double = 0.03

    var selectedClip: Clip? { clips.first { $0.id == selectedClipID } }

    init() {
        player.isMuted = true
        let interval = CMTime(value: 1, timescale: 30)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                self?.playbackTick(time.seconds)
            }
        }
        Task.detached(priority: .utility) {
            let removed = MediaProxy.cleanupStaleTempFiles(maxExportAge: 60)
            if removed > 0 {
                AppLog.export.info("cleanup: removed \(removed, privacy: .public) stale temp file(s)")
            }
        }
    }

    // MARK: - Bin

    static func isSupportedVideoURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if MediaProxy.extraExtensions.contains(ext) { return true }
        let type = UTType(filenameExtension: ext)
        return type?.conforms(to: .movie) == true || type?.conforms(to: .video) == true
    }

    /// Supported video files in `dir`, sorted in Finder's natural order.
    static func siblingVideos(in dir: URL) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        return files
            .filter { url in
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                return !isDir && isSupportedVideoURL(url)
            }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    func showToast(icon: String, message: String) {
        toastTask?.cancel()
        let toast = StatusToast(icon: icon, message: message)
        statusToast = toast
        toastTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.4))
            guard !Task.isCancelled, self.statusToast?.id == toast.id else { return }
            self.statusToast = nil
        }
    }

    /// Adds dropped/opened URLs that look like videos and focuses the editor on the
    /// first clip of the batch. Re-dropping a file already in the bin focuses that
    /// clip instead. Returns true when the drop did something (added or focused).
    @discardableResult
    func addClips(urls: [URL]) -> Bool {
        let accepted = urls.filter { url in
            guard !clips.contains(where: { $0.url == url }) else { return false }
            return Self.isSupportedVideoURL(url)
        }
        guard !accepted.isEmpty else {
            if let existing = urls.lazy.compactMap({ url in self.clips.first(where: { $0.url == url }) }).first {
                select(existing)
                return true
            }
            return false
        }

        for url in accepted {
            let clip = Clip(url: url)
            clips.append(clip)
            clip.startLoading()
        }
        if let first = clips.first(where: { $0.url == accepted[0] }) {
            select(first)
        }
        AppLog.app.info("added \(accepted.count) clip(s)")
        return true
    }

    func openFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        var types: [UTType] = [.movie, .video]
        for ext in MediaProxy.extraExtensions {
            if let type = UTType(filenameExtension: ext) { types.append(type) }
        }
        panel.allowedContentTypes = types
        guard panel.runModal() == .OK else { return }
        addClips(urls: panel.urls)
    }

    func select(_ clip: Clip) {
        guard clip.id != selectedClipID else { return }
        pruneTrivialTimeline()
        selectedClipID = clip.id
        activeTool = nil
        currentTime = clip.trimStart
        selectionGeneration += 1
        let generation = selectionGeneration

        if clip.isLoaded {
            bindPlayer(to: clip)
            return
        }
        player.pause()
        isPlaying = false
        player.replaceCurrentItem(with: nil)
        if clip.loadFailed {
            errorMessage = clip.loadErrorMessage
            return
        }
        Task {
            await clip.waitForLoad()
            guard generation == self.selectionGeneration, self.selectedClipID == clip.id else { return }
            if clip.loadFailed {
                self.errorMessage = clip.loadErrorMessage
                return
            }
            guard clip.isLoaded else { return }
            self.bindPlayer(to: clip)
        }
    }

    private func bindPlayer(to clip: Clip) {
        player.replaceCurrentItem(with: AVPlayerItem(asset: AVURLAsset(url: clip.mediaURL)))
        player.isMuted = clip.isMuted
        applyPreviewComposition()
        seek(to: clip.trimStart)
        if settings.autoPlayOnOpen {
            player.play()
            isPlaying = true
        } else {
            player.pause()
            isPlaying = false
        }
        Task { await clip.loadStripThumbnails() }
    }

    func selectNeighbor(offset: Int) {
        guard let current = selectedClipID,
              let index = clips.firstIndex(where: { $0.id == current }) else { return }
        let target = index + offset
        guard clips.indices.contains(target) else { return }
        select(clips[target])
    }

    /// Stack of recently closed clip URLs (most recent last) for ⇧⌘T reopen.
    private(set) var recentlyClosedURLs: [URL] = []
    private let maxRecentlyClosed = 20
    var canReopenClosedClip: Bool { !recentlyClosedURLs.isEmpty }

    func remove(_ clip: Clip) {
        guard let index = clips.firstIndex(where: { $0.id == clip.id }) else { return }
        rememberClosedURL(clip.url)
        clips.remove(at: index)
        if selectedClipID == clip.id {
            advanceAfterRemoving(at: index, nextSiblingURL: nil)
        }
    }

    /// Moves the currently selected clip to the macOS Trash (⌘⌫).
    func trashSelectedClip() {
        guard let clip = selectedClip else { return }
        moveToTrash(clip)
    }

    /// Moves `clip` to the macOS Trash and advances to the next clip in the bin
    /// (or the next/previous sibling video in the same folder if the bin becomes
    /// empty), without closing the window or quitting the app.
    @discardableResult
    func moveToTrash(_ clip: Clip) -> Bool {
        guard let index = clips.firstIndex(where: { $0.id == clip.id }) else { return false }
        let url = clip.url.standardizedFileURL
        let name = clip.url.lastPathComponent
        if clip.exportState.isExporting {
            showToast(icon: "exclamationmark.triangle.fill", message: "Can't trash while exporting \"\(name)\"")
            return false
        }

        let wasSelected = selectedClipID == clip.id
        // Capture the next (or previous) sibling before trashing when this is the last clip in the bin.
        let nextSiblingURL: URL? = {
            guard wasSelected, clips.count == 1 else { return nil }
            let siblings = Self.siblingVideos(in: url.deletingLastPathComponent())
            guard let pos = siblings.firstIndex(where: { $0.standardizedFileURL == url }) else {
                return nil
            }
            if pos + 1 < siblings.count { return siblings[pos + 1] }
            if pos > 0 { return siblings[pos - 1] }
            return nil
        }()

        if wasSelected {
            player.pause()
            isPlaying = false
        }

        do {
            try trashFile(url)
        } catch {
            errorMessage = "Couldn't move \"\(name)\" to Trash: \(error.localizedDescription)"
            return false
        }

        recentlyClosedURLs.removeAll { $0.standardizedFileURL == url }
        clips.remove(at: index)
        if wasSelected {
            advanceAfterRemoving(at: index, nextSiblingURL: nextSiblingURL)
        }

        showToast(icon: "trash.fill", message: "Moved \"\(name)\" to Trash")
        return true
    }

    private func advanceAfterRemoving(at index: Int, nextSiblingURL: URL?) {
        player.pause()
        isPlaying = false
        selectedClipID = nil
        player.replaceCurrentItem(with: nil)
        activeTool = nil
        isFramingSegment = false
        isFramingFullSource = false
        selectedLayerID = nil
        selectedStrokeID = nil
        highlightedMarkerID = nil
        workAreaEnabled = false
        currentTime = 0
        if let next = clips.indices.contains(index) ? clips[index] : clips.last {
            select(next)
        } else if let nextSiblingURL {
            addClips(urls: [nextSiblingURL])
        }
    }

    /// Closes the active clip (⌘W); if no clips remain open, closes the window.
    func closeSelectedClip() {
        if let clip = selectedClip {
            remove(clip)
        } else {
            NSApp.keyWindow?.performClose(nil)
        }
    }

    /// Reopens the most recently closed clip that still exists on disk (⇧⌘T).
    func reopenClosedClip() {
        while let url = recentlyClosedURLs.popLast() {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            addClips(urls: [url])
            return
        }
    }

    private func rememberClosedURL(_ url: URL) {
        recentlyClosedURLs.removeAll { $0.standardizedFileURL == url.standardizedFileURL }
        recentlyClosedURLs.append(url)
        if recentlyClosedURLs.count > maxRecentlyClosed {
            recentlyClosedURLs.removeFirst(recentlyClosedURLs.count - maxRecentlyClosed)
        }
    }

    // MARK: - Playback

    private func playbackTick(_ seconds: Double) {
        currentTime = seconds
        isPlaying = player.rate > 0
        // Preview honours the trim: playback pauses at the out point.
        if let clip = selectedClip, isPlaying, activeTool != .timeline, clip.isTrimmed, seconds >= clip.trimEnd {
            player.pause()
            isPlaying = false
        }
        // The work area pauses composed playback at its out bound.
        if let bounds = workAreaBounds, isPlaying, seconds >= bounds.end {
            player.pause()
            isPlaying = false
        }
    }

    /// Strip drag: like seek, but also ends note editing — the user has moved on to
    /// navigating the video, and M should mark again without an Enter first.
    func scrub(to seconds: Double) {
        endNoteEditing()
        seek(to: seconds)
    }

    func togglePlay() {
        guard let clip = selectedClip else { return }
        endNoteEditing()
        if player.rate > 0 {
            player.pause()
            isPlaying = false
            return
        }
        // Restart inside the trimmed range when the playhead sits at/past the end.
        if activeTool == .timeline {
            if let bounds = workAreaBounds,
               currentTime >= bounds.end - 0.05 || currentTime < bounds.start {
                seek(to: bounds.start)
            } else {
                let end = player.currentItem?.duration.seconds ?? 0
                if end > 0, currentTime >= end - 0.05 { seek(to: 0) }
            }
        } else if currentTime >= clip.trimEnd - 0.05 || currentTime < clip.trimStart {
            seek(to: clip.trimStart)
        }
        player.play()
        isPlaying = true
    }

    /// Scrubs the preview to a specific time (trim strip drags, arrow keys).
    func seek(to seconds: Double) {
        player.pause()
        isPlaying = false
        currentTime = seconds
        player.seek(
            to: CMTime(seconds: seconds, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    func stepFrame(by count: Int) {
        guard let clip = selectedClip, clip.isLoaded else { return }
        let step = 1.0 / max(1, clip.frameRate)
        let target = min(max(0, currentTime + Double(count) * step), clip.duration)
        seek(to: target)
    }

    func toggleMute() {
        guard let clip = selectedClip else { return }
        clip.isMuted.toggle()
        player.isMuted = clip.isMuted
    }

    func toggleRemoveAudioOnExport() {
        guard let clip = selectedClip else { return }
        recordUndo()
        clip.removeAudioOnExport.toggle()
    }

    // MARK: - Undo history

    private let undoDepthLimit = 50

    /// Pushes the clip's staged-edit state onto its undo stack — one call per
    /// discrete action, or per drag gesture (views call this when a drag first
    /// takes effect, so a whole drag undoes as one step). A new edit clears redo.
    func recordUndo() {
        guard let clip = selectedClip else { return }
        clip.undoStack.append(clip.editSnapshot())
        if clip.undoStack.count > undoDepthLimit {
            clip.undoStack.removeFirst()
        }
        clip.redoStack.removeAll()
    }

    var canUndo: Bool { selectedClip?.undoStack.isEmpty == false }
    var canRedo: Bool { selectedClip?.redoStack.isEmpty == false }

    func undo() {
        guard let clip = selectedClip, let snapshot = clip.undoStack.popLast() else { return }
        clip.redoStack.append(clip.editSnapshot())
        clip.restore(snapshot)
        settleAfterHistoryStep(clip)
    }

    func redo() {
        guard let clip = selectedClip, let snapshot = clip.redoStack.popLast() else { return }
        clip.undoStack.append(clip.editSnapshot())
        clip.restore(snapshot)
        settleAfterHistoryStep(clip)
    }

    /// Selection hygiene + preview refresh after restoring a snapshot.
    private func settleAfterHistoryStep(_ clip: Clip) {
        player.isMuted = clip.isMuted
        if let id = selectedLayerID, !clip.timelineLayers.contains(where: { $0.id == id }) {
            selectedLayerID = nil
        }
        if let id = selectedStrokeID,
           !clip.markers.contains(where: { $0.strokes.contains { $0.id == id } }) {
            selectedStrokeID = nil
        }
        if activeTool == .timeline {
            refreshTimelinePreview()
        } else {
            applyPreviewComposition()
        }
    }

    // MARK: - Frame markers

    /// Times within this window count as the same frame when toggling — well under one
    /// frame even at 60 fps, so markers on adjacent stepped frames never collide.
    private let markerEpsilon = 0.01

    /// The marker sitting under the playhead, if any.
    var markerAtPlayhead: FrameMarker? {
        selectedClip?.markers.first { abs($0.time - currentTime) < markerEpsilon }
    }

    private var markerIndexAtPlayhead: Int? {
        selectedClip?.markers.firstIndex { abs($0.time - currentTime) < markerEpsilon }
    }

    /// Adds a marker at the playhead, or removes the one already sitting there.
    /// No-op in Timeline mode: `currentTime` there is master-timeline time, not
    /// this clip's source time — acting on it would stage a marker at the wrong
    /// instant.
    func toggleMarker() {
        guard activeTool != .timeline, let clip = selectedClip else { return }
        recordUndo()
        if let index = markerIndexAtPlayhead {
            clip.markers.remove(at: index)
        } else {
            insertMarkerAtPlayhead(clip)
        }
    }

    private func insertMarkerAtPlayhead(_ clip: Clip) {
        clip.markers.append(FrameMarker(time: currentTime))
        clip.markers.sort { $0.time < $1.time }
    }

    // MARK: - Paint

    /// Swatch used for the next stroke.
    var paintColor: PaintColor = .red
    /// Brush thickness for the next stroke, normalized to the frame width.
    var paintWidth: CGFloat = PaintStroke.defaultWidth
    /// Shape drawn by the next canvas drag.
    var paintShape: PaintShapeKind = .freehand
    /// True while the paint select tool is active — canvas drags select/move/scale
    /// strokes instead of drawing.
    var isSelectingStroke = false
    /// The stroke selected for editing (must belong to the marker under the playhead).
    var selectedStrokeID: PaintStroke.ID?

    /// Adds a freehand stroke (normalized points) to the marker under the playhead,
    /// marking the frame first when it isn't marked yet — drawing implies marking.
    func addStroke(points: [CGPoint]) {
        guard let clip = selectedClip, !points.isEmpty else { return }
        recordUndo()
        if markerIndexAtPlayhead == nil {
            insertMarkerAtPlayhead(clip)   // one undo step covers mark + stroke
        }
        guard let index = markerIndexAtPlayhead else { return }
        clip.markers[index].strokes.append(
            PaintStroke(kind: paintShape, points: points, color: paintColor, width: paintWidth))
    }

    /// Removes the most recent stroke of the marker under the playhead.
    func undoStroke() {
        guard let clip = selectedClip, let index = markerIndexAtPlayhead,
              !clip.markers[index].strokes.isEmpty else { return }
        recordUndo()
        clip.markers[index].strokes.removeLast()
    }

    /// Removes every stroke of the marker under the playhead.
    func clearStrokes() {
        guard let clip = selectedClip, let index = markerIndexAtPlayhead,
              !clip.markers[index].strokes.isEmpty else { return }
        recordUndo()
        clip.markers[index].strokes.removeAll()
        selectedStrokeID = nil
    }

    /// (marker index, stroke index) of the selected stroke — nil when the selection
    /// doesn't belong to the marker under the playhead.
    private var selectedStrokeLocation: (marker: Int, stroke: Int)? {
        guard let clip = selectedClip, let markerIndex = markerIndexAtPlayhead,
              let id = selectedStrokeID,
              let strokeIndex = clip.markers[markerIndex].strokes.firstIndex(where: { $0.id == id })
        else { return nil }
        return (markerIndex, strokeIndex)
    }

    func deleteSelectedStroke() {
        guard let clip = selectedClip, let location = selectedStrokeLocation else { return }
        recordUndo()
        clip.markers[location.marker].strokes.remove(at: location.stroke)
        selectedStrokeID = nil
    }

    /// Moves the selected stroke by a normalized delta.
    func translateSelectedStroke(by delta: CGPoint) {
        guard let clip = selectedClip, let location = selectedStrokeLocation else { return }
        clip.markers[location.marker].strokes[location.stroke] =
            StrokeGeometry.translated(clip.markers[location.marker].strokes[location.stroke], by: delta)
    }

    /// Scales the selected stroke about a normalized anchor.
    func scaleSelectedStroke(by factors: CGSize, anchor: CGPoint) {
        guard let clip = selectedClip, let location = selectedStrokeLocation,
              factors.width.isFinite, factors.height.isFinite else { return }
        clip.markers[location.marker].strokes[location.stroke] =
            StrokeGeometry.scaled(
                clip.markers[location.marker].strokes[location.stroke],
                by: factors, anchor: anchor)
    }

    /// Timeline pin clicked: show that frame, open the Mark tool, and ask the panel
    /// to put the cursor into the marker's note field.
    func requestNoteFocus(_ marker: FrameMarker) {
        seek(to: marker.time)
        if activeTool != .marker {
            activeTool = .marker
            applyPreviewComposition()   // leaving Crop must restore the staged preview
        }
        noteFocusRequest = marker.id
    }

    /// Return pressed outside a text field: edit the note of the marker under the
    /// playhead (the natural follow-up to M, which leaves the playhead on it).
    /// No-op in Timeline mode — see `toggleMarker`.
    func editNoteAtPlayhead() {
        guard activeTool != .timeline, let marker = markerAtPlayhead else { return }
        requestNoteFocus(marker)
    }

    /// Seeks to the next (+1) or previous (-1) marker; stays put past the ends.
    /// No-op in Timeline mode — see `toggleMarker`.
    func jumpToMarker(offset: Int) {
        guard activeTool != .timeline, let clip = selectedClip else { return }
        let times = clip.markers.map(\.time)
        let target = offset > 0
            ? times.first(where: { $0 > currentTime + markerEpsilon })
            : times.last(where: { $0 < currentTime - markerEpsilon })
        if let target { seek(to: target) }
    }

    // MARK: - Timeline layers

    /// Ruler scale and playback ceiling for Timeline mode.
    var masterDuration: Double {
        guard let clip = selectedClip else { return 0 }
        return max(clip.timelineLayers.map(\.end).max() ?? 0, clip.duration)
    }

    /// First entry seeds a single layer from the staged trim.
    func enterTimeline() {
        guard let clip = selectedClip else { return }
        if clip.timelineLayers.isEmpty {
            clip.timelineLayers = [
                TimelineLayer(sourceIn: clip.trimStart, sourceOut: clip.trimEnd, start: 0)
            ]
        }
        selectedLayerID = clip.timelineLayers.last?.id
    }

    /// Leaving the mode with just the untouched seed layer clears the timeline,
    /// so a clip without real timeline work keeps the plain export path.
    func pruneTrivialTimeline() {
        guard let clip = selectedClip, clip.timelineLayers.count == 1,
              let layer = clip.timelineLayers.first, !layer.reversed,
              abs(layer.speed - 1.0) < 1e-4,
              abs(layer.zoom - 1.0) < 1e-3,
              layer.customCropRect == nil,
              abs(layer.start) < 1e-9,
              abs(layer.sourceIn - clip.trimStart) < 1e-9,
              abs(layer.sourceOut - clip.trimEnd) < 1e-9 else { return }
        clip.timelineLayers = []
        selectedLayerID = nil
    }

    private func layerIndex(_ id: TimelineLayer.ID) -> Int? {
        selectedClip?.timelineLayers.firstIndex { $0.id == id }
    }

    func duplicateLayer(_ id: TimelineLayer.ID) {
        guard let clip = selectedClip, let index = layerIndex(id) else { return }
        recordUndo()
        let source = clip.timelineLayers[index]
        let copy = TimelineLayer(
            sourceIn: source.sourceIn, sourceOut: source.sourceOut,
            start: source.start, reversed: source.reversed,
            speed: source.speed, zoom: source.zoom, zoomCenter: source.zoomCenter,
            customCropRect: source.customCropRect)
        clip.timelineLayers.insert(copy, at: index + 1)
        selectedLayerID = copy.id
        refreshTimelinePreview()
    }

    /// Splits the selected layer at the current playhead into two contiguous segments
    /// so only the selected segment can be reframed, zoomed, or speed-scaled.
    func splitSelectedLayerAtPlayhead() {
        guard activeTool == .timeline, let clip = selectedClip,
              let id = selectedLayerID, let index = layerIndex(id) else { return }
        let layer = clip.timelineLayers[index]
        let minSplitOffset = minLayerLength
        guard currentTime > layer.start + minSplitOffset,
              currentTime < layer.end - minSplitOffset else { return }
        recordUndo()
        let splitSource = layer.sourceIn + (currentTime - layer.start) * max(0.05, layer.speed)
        var left = layer
        left.sourceOut = splitSource
        let right = TimelineLayer(
            sourceIn: splitSource,
            sourceOut: layer.sourceOut,
            start: currentTime,
            reversed: layer.reversed,
            speed: layer.speed,
            zoom: layer.zoom,
            zoomCenter: layer.zoomCenter,
            customCropRect: layer.customCropRect
        )
        clip.timelineLayers[index] = left
        clip.timelineLayers.insert(right, at: index + 1)
        selectedLayerID = right.id
        refreshTimelinePreview()
    }

    /// Sets spatial zoom (frame scale-in) for the selected layer only.
    func setLayerZoom(_ id: TimelineLayer.ID, zoom requested: CGFloat) {
        guard let clip = selectedClip, let index = layerIndex(id) else { return }
        let clamped = min(max(1.0, requested), 4.0)
        guard abs(clip.timelineLayers[index].zoom - clamped) > 1e-3 else { return }
        clip.timelineLayers[index].customCropRect = nil
        clip.timelineLayers[index].zoom = clamped
        if clamped <= 1.001 {
            clip.timelineLayers[index].zoomCenter = CGPoint(x: 0.5, y: 0.5)
        }
        refreshTimelinePreview()
    }

    /// Sets the normalized center point (0…1) of the selected layer's zoomed frame.
    func setLayerZoomCenter(_ id: TimelineLayer.ID, center: CGPoint) {
        guard let clip = selectedClip, let index = layerIndex(id) else { return }
        let layer = clip.timelineLayers[index]
        let z = max(1.0, layer.zoom)
        let half = 0.5 / z
        let clamped = CGPoint(
            x: min(max(center.x, half), 1.0 - half),
            y: min(max(center.y, half), 1.0 - half)
        )
        guard abs(layer.zoomCenter.x - clamped.x) > 1e-4
                || abs(layer.zoomCenter.y - clamped.y) > 1e-4 else { return }
        clip.timelineLayers[index].zoomCenter = clamped
        refreshTimelinePreview()
    }

    /// Restores the selected timeline layer back to the full clip duration (`0 → clip.duration`)
    /// in a single click when earlier trimming accidentally left an empty gap at the start.
    func restoreFullTimelineClip() {
        guard activeTool == .timeline, let clip = selectedClip, clip.isLoaded else { return }
        recordUndo()
        clip.trimStart = 0
        clip.trimEnd = clip.duration
        clip.timelineLayers = [
            TimelineLayer(sourceIn: 0, sourceOut: clip.duration, start: 0)
        ]
        selectedLayerID = clip.timelineLayers.first?.id
        isFramingSegment = false
        isFramingFullSource = false
        seek(to: min(currentTime, clip.duration))
        refreshTimelinePreview()
    }

    /// Opens the visual full-source crop box for the **currently selected segment only**.
    /// Ensures the playhead sits inside that segment so the user sees the exact frame they edit.
    func beginReframeSelectedLayer() -> CGRect? {
        guard activeTool == .timeline, let clip = selectedClip,
              let id = selectedLayerID,
              let layer = clip.timelineLayers.first(where: { $0.id == id }) else { return nil }
        if currentTime < layer.start || currentTime >= layer.end {
            let inside = layer.start + min(0.1, (layer.end - layer.start) / 2)
            seek(to: inside)
        }
        isFramingFullSource = true
        isFramingSegment = true
        refreshTimelinePreview()
        return layer.customCropRect ?? (clip.isCropped ? clip.cropRect : EditMath.identityCrop)
    }

    /// Builds the preview layer list while framing: ONLY the selected segment temporarily
    /// shows its full uncropped source so other segments always preserve their own framing.
    static func previewLayersForFraming(
        layers: [TimelineLayer],
        clip: Clip,
        framingLayerID: TimelineLayer.ID?
    ) -> (layers: [TimelineLayer], globalCrop: CGRect?) {
        guard let framingID = framingLayerID,
              layers.contains(where: { $0.id == framingID }) else {
            return (layers, clip.isCropped ? clip.cropRect : nil)
        }
        let baseGlobalCrop = clip.isCropped ? clip.cropRect : EditMath.identityCrop
        let mapped = layers.map { layer in
            var copy = layer
            if layer.id == framingID {
                // Show full uncropped rotated source for THIS segment only.
                copy.customCropRect = EditMath.identityCrop
                copy.zoom = 1.0
                copy.zoomCenter = CGPoint(x: 0.5, y: 0.5)
            } else if copy.customCropRect == nil {
                // Lock every other segment to its effective crop so it never pops uncropped.
                copy.customCropRect = baseGlobalCrop
            }
            return copy
        }
        // Pass nil globalCrop so the selected segment's identity rect renders full source,
        // while keeping the render aspect locked via `globalCrop`? Wait: keep clip's output size!
        return (mapped, nil)
    }

    /// Applies a normalized crop rect (in **full uncropped rotated source** coordinates)
    /// to the selected segment ONLY. Segments before/after keep their own framing.
    func applySegmentSourceCrop(_ sourceCrop: CGRect, to id: TimelineLayer.ID) {
        guard let clip = selectedClip, let index = layerIndex(id) else { return }
        recordUndo()
        clip.timelineLayers[index].customCropRect = sourceCrop
        clip.timelineLayers[index].zoom = 1.0
        clip.timelineLayers[index].zoomCenter = CGPoint(x: 0.5, y: 0.5)
        isFramingSegment = false
        isFramingFullSource = false
        refreshTimelinePreview()
    }

    /// Applies a normalized crop rect (0…1 inside the current output frame) directly
    /// as the selected segment's zoom + pan center, preserving output aspect.
    func applySegmentCropRect(_ rect: CGRect, to id: TimelineLayer.ID) {
        if isFramingFullSource {
            applySegmentSourceCrop(rect, to: id)
            return
        }
        guard let clip = selectedClip, let index = layerIndex(id) else { return }
        let w = max(0.25, min(1.0, rect.width))
        let h = max(0.25, min(1.0, rect.height))
        let zoom = min(max(1.0, max(1.0 / w, 1.0 / h)), 4.0)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        recordUndo()
        clip.timelineLayers[index].customCropRect = nil
        clip.timelineLayers[index].zoom = zoom
        let half = 0.5 / zoom
        clip.timelineLayers[index].zoomCenter = CGPoint(
            x: min(max(center.x, half), 1.0 - half),
            y: min(max(center.y, half), 1.0 - half)
        )
        isFramingSegment = false
        refreshTimelinePreview()
    }

    func resetLayerZoom(_ id: TimelineLayer.ID) {
        guard let clip = selectedClip, let index = layerIndex(id) else { return }
        isFramingSegment = false
        isFramingFullSource = false
        let layer = clip.timelineLayers[index]
        guard layer.zoom > 1.001 || layer.customCropRect != nil else { return }
        recordUndo()
        clip.timelineLayers[index].zoom = 1.0
        clip.timelineLayers[index].zoomCenter = CGPoint(x: 0.5, y: 0.5)
        clip.timelineLayers[index].customCropRect = nil
        refreshTimelinePreview()
    }

    /// Sets speed for a single layer and ripples any following contiguous/same-chain
    /// layers so there is no awkward gap or overlap after scaling one segment.
    func setLayerSpeed(_ id: TimelineLayer.ID, speed requested: Double) {
        guard let clip = selectedClip, let index = layerIndex(id) else { return }
        let clamped = min(max(0.25, requested), 8.0)
        let oldEnd = clip.timelineLayers[index].end
        guard abs(clip.timelineLayers[index].speed - clamped) > 1e-4 else { return }
        recordUndo()
        clip.timelineLayers[index].speed = clamped
        let newEnd = clip.timelineLayers[index].end
        let delta = newEnd - oldEnd
        // Shift layers that started at or after the old end so adjacent segments stay glued.
        if abs(delta) > 1e-4 {
            for i in clip.timelineLayers.indices where i != index {
                if clip.timelineLayers[i].start >= oldEnd - 0.02 {
                    clip.timelineLayers[i].start = max(0, clip.timelineLayers[i].start + delta)
                }
            }
        }
        refreshTimelinePreview()
    }

    func deleteLayer(_ id: TimelineLayer.ID) {
        guard let clip = selectedClip, let index = layerIndex(id) else { return }
        recordUndo()
        clip.timelineLayers.remove(at: index)
        if selectedLayerID == id { selectedLayerID = nil }
        refreshTimelinePreview()
    }

    func deleteSelectedLayer() {
        if let id = selectedLayerID { deleteLayer(id) }
    }

    func moveLayer(_ id: TimelineLayer.ID, toIndex target: Int) {
        guard let clip = selectedClip, let index = layerIndex(id) else { return }
        let clamped = min(max(target, 0), clip.timelineLayers.count - 1)
        guard clamped != index else { return }
        let layer = clip.timelineLayers.remove(at: index)
        clip.timelineLayers.insert(layer, at: clamped)
        refreshTimelinePreview()
    }

    func setLayerStart(_ id: TimelineLayer.ID, seconds: Double) {
        guard let clip = selectedClip, let index = layerIndex(id) else { return }
        let newStart = max(0, seconds)
        // Zero-movement clicks fire this with the unchanged value; skip the
        // rebuild so the debounced preview refresh doesn't pause playback.
        guard abs(newStart - clip.timelineLayers[index].start) > 1e-9 else { return }
        clip.timelineLayers[index].start = newStart
        refreshTimelinePreview()
    }

    /// Move with edge snapping: within `snapTolerance` seconds, the dragged
    /// layer's start or end (whichever lands closer) sticks to another layer's
    /// edge, the timeline origin, or the playhead.
    func setLayerStart(_ id: TimelineLayer.ID, seconds: Double, snapTolerance: Double) {
        guard let clip = selectedClip, let index = layerIndex(id) else { return }
        let layer = clip.timelineLayers[index]
        let length = layer.end - layer.start
        let desired = max(0, seconds)

        var candidates: [Double] = [0, currentTime]
        for (otherIndex, other) in clip.timelineLayers.enumerated() where otherIndex != index {
            candidates.append(other.start)
            candidates.append(other.end)
        }

        var best = desired
        var bestDistance = snapTolerance
        for candidate in candidates {
            // candidate = where the START would stick; candidate − length = where
            // the START goes for the END to stick.
            for aligned in [candidate, candidate - length] where aligned >= 0 {
                let distance = abs(aligned - desired)
                if distance < bestDistance {
                    best = aligned
                    bestDistance = distance
                }
            }
        }
        setLayerStart(id, seconds: best)
    }

    /// Pass nil to leave an edge untouched. Clamped to media bounds and the
    /// minimum layer length.
    func trimLayer(_ id: TimelineLayer.ID, sourceIn: Double?, sourceOut: Double?) {
        guard let clip = selectedClip, let index = layerIndex(id) else { return }
        var layer = clip.timelineLayers[index]
        var changed = false
        if let sourceIn {
            let clamped = min(max(0, sourceIn), layer.sourceOut - minLayerLength)
            if abs(clamped - layer.sourceIn) > 1e-9 {
                layer.sourceIn = clamped
                changed = true
            }
        }
        if let sourceOut {
            let clamped = max(min(clip.duration, sourceOut), layer.sourceIn + minLayerLength)
            if abs(clamped - layer.sourceOut) > 1e-9 {
                layer.sourceOut = clamped
                changed = true
            }
        }
        // No-op edits (e.g. a zero-movement selection click) skip the rebuild so
        // the debounced preview refresh doesn't pause playback.
        guard changed else { return }
        clip.timelineLayers[index] = layer
        refreshTimelinePreview()
    }

    /// Leading-edge trim: the in-point follows the cursor while the layer's
    /// out-point stays fixed on the master timeline — start shifts by exactly
    /// the delta the clamp allows (AE-style edge trim).
    func trimLayerLeadingEdge(_ id: TimelineLayer.ID, sourceIn requested: Double) {
        guard let clip = selectedClip, let index = layerIndex(id) else { return }
        var layer = clip.timelineLayers[index]
        var clamped = min(max(0, requested), layer.sourceOut - minLayerLength)
        clamped = max(clamped, layer.sourceIn - layer.start * max(0.05, layer.speed))   // start may not go below 0
        layer.start += (clamped - layer.sourceIn) / max(0.05, layer.speed)
        layer.sourceIn = clamped
        clip.timelineLayers[index] = layer
        refreshTimelinePreview()
    }

    /// [ riding the timeline playhead: the selected layer's visible content
    /// starts at the playhead (leading-edge trim, master-time math).
    func trimSelectedLayerInToPlayhead() {
        guard activeTool == .timeline, let clip = selectedClip, let id = selectedLayerID,
              let layer = clip.timelineLayers.first(where: { $0.id == id }) else { return }
        recordUndo()
        trimLayerLeadingEdge(id, sourceIn: layer.sourceIn + (currentTime - layer.start) * max(0.05, layer.speed))
    }

    /// ] riding the timeline playhead: the selected layer ends at the playhead.
    func trimSelectedLayerOutToPlayhead() {
        guard activeTool == .timeline, let clip = selectedClip, let id = selectedLayerID,
              let layer = clip.timelineLayers.first(where: { $0.id == id }) else { return }
        recordUndo()
        trimLayer(id, sourceIn: nil, sourceOut: layer.sourceIn + (currentTime - layer.start) * max(0.05, layer.speed))
    }

    /// Flips direction and mirrors the trim window (in,out → D−out,D−in) so the
    /// same content stays selected — AE time-reverse semantics.
    func toggleReverse(_ id: TimelineLayer.ID) {
        guard let clip = selectedClip, let index = layerIndex(id) else { return }
        recordUndo()
        var layer = clip.timelineLayers[index]
        toggleMirror(&layer, duration: clip.duration)
        clip.timelineLayers[index] = layer
        if layer.reversed { ensureReversedAsset(for: clip) }
        refreshTimelinePreview()
    }

    /// Flips `layer.reversed` and mirrors its trim window against `duration`
    /// (in,out → D−out,D−in) — the shared math behind `toggleReverse` and the
    /// render-failure rollback below.
    private func toggleMirror(_ layer: inout TimelineLayer, duration: Double) {
        layer.reversed.toggle()
        let mirroredIn = duration - layer.sourceOut
        layer.sourceOut = duration - layer.sourceIn
        layer.sourceIn = mirroredIn
    }

    /// Un-reverses every reversed layer on `clip` directly (no `selectedClip`
    /// lookup) — used when a background render fails, since the clip may no
    /// longer be selected by the time the render settles.
    private func unReverse(_ clip: Clip) {
        for index in clip.timelineLayers.indices where clip.timelineLayers[index].reversed {
            var layer = clip.timelineLayers[index]
            toggleMirror(&layer, duration: clip.duration)
            clip.timelineLayers[index] = layer
        }
    }

    /// Kicks the one-per-clip reversed render if it isn't ready or running.
    private func ensureReversedAsset(for clip: Clip) {
        switch clip.reversedAsset {
        case .rendering, .ready: return
        case .idle, .failed: break
        }
        clip.reversedAsset = .rendering
        let url = clip.mediaURL
        Task {
            do {
                let output = try await ReverseRenderer.render(sourceURL: url)
                clip.reversedAsset = .ready(output)
                self.refreshTimelinePreview()
            } catch {
                clip.reversedAsset = .failed
                self.unReverse(clip)
                self.refreshTimelinePreview()
                self.errorMessage = "Couldn't reverse: \(error.localizedDescription)"
            }
        }
    }

    /// Rebuilds the composed preview item (debounced — drags emit streams of
    /// edits; the composition is reference-only so rebuilds are cheap).
    func refreshTimelinePreview() {
        guard activeTool == .timeline, let clip = selectedClip,
              !clip.timelineLayers.isEmpty else { return }
        timelineGeneration += 1
        let generation = timelineGeneration
        let layers: [TimelineLayer]
        if isFramingSegment, let activeID = selectedLayerID {
            // While framing a segment with the visual crop box, show the unzoomed
            // full frame for that segment so the user can clearly see what to frame.
            layers = clip.timelineLayers.map { layer in
                guard layer.id == activeID else { return layer }
                var copy = layer
                copy.zoom = 1.0
                copy.zoomCenter = CGPoint(x: 0.5, y: 0.5)
                return copy
            }
        } else {
            layers = clip.timelineLayers
        }
        let url = clip.mediaURL
        let reversedURL = clip.reversedAsset.readyURL
        let quarters = clip.rotationQuarters
        let framing = (isFramingSegment && isFramingFullSource)
            ? Self.previewLayersForFraming(layers: layers, clip: clip, framingLayerID: selectedLayerID)
            : (layers: layers, globalCrop: clip.isCropped ? clip.cropRect : nil)
        let previewLayers = framing.layers
        let crop = framing.globalCrop
        timelineRebuildTask?.cancel()
        timelineRebuildTask = Task {
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
            guard let (composition, videoComposition) = try? await TimelineComposer.makeComposition(
                layers: previewLayers, sourceURL: url, reversedURL: reversedURL,
                rotationQuarters: quarters, cropRect: crop) else { return }
            guard generation == self.timelineGeneration, self.activeTool == .timeline else { return }
            let resumeTime = self.currentTime
            let item = AVPlayerItem(asset: composition)
            item.videoComposition = videoComposition
            self.player.pause()
            self.player.replaceCurrentItem(with: item)
            await self.player.seek(
                to: CMTime(seconds: resumeTime, preferredTimescale: 600),
                toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    // MARK: - Tools

    func toggleTool(_ tool: Tool) {
        guard let clip = selectedClip else { return }
        // Entering Timeline before the async load finishes would seed a layer from
        // trimEnd == 0 — a zero-length layer that can never prune back out.
        if tool == .timeline, !clip.isLoaded { return }
        let previous = activeTool
        activeTool = (activeTool == tool) ? nil : tool
        if activeTool != .timeline {
            isFramingSegment = false
            isFramingFullSource = false
        }
        if activeTool == .crop {
            cropEntrySnapshot = clip.editSnapshot()
            if !clip.isCropped {
                // Pre-select the configured default ratio (9:19 by default); edge handles still resize freely.
                clip.cropAspect = settings.defaultCropAspect
                clip.cropRect = Self.fittedCrop(aspect: clip.cropAspect, in: clip)
            }
        } else if previous == .crop {
            cropEntrySnapshot = nil
        }
        if activeTool == .scale, settings.exportScale == .original {
            let current = outputDimensions(for: clip)
            let shortEdge = min(current.width, current.height)
            if shortEdge > 0 {
                if shortEdge < 1080 {
                    settings.exportScale = .hd1080
                } else if shortEdge < 1440 {
                    settings.exportScale = .qhd2k
                }
            }
        }
        if activeTool == .timeline {
            player.pause()
            isPlaying = false
            enterTimeline()
            refreshTimelinePreview()
        } else if previous == .timeline {
            pruneTrivialTimeline()
            player.replaceCurrentItem(with: AVPlayerItem(asset: AVURLAsset(url: clip.mediaURL)))
            seek(to: min(currentTime, clip.duration))
        }
        // Crop mode previews the full rotated frame (the overlay shows the crop);
        // any other mode previews the staged edit itself.
        applyPreviewComposition()
    }

    func rotate() {
        guard let clip = selectedClip else { return }
        recordUndo()
        player.pause()   // rotate against the current still frame, not mid-playback
        isPlaying = false
        clip.rotationSteps += 1
        // A staged crop tracks the content through the rotation instead of being wiped.
        if clip.isCropped {
            clip.cropRect = EditMath.rotatedCrop(clip.cropRect)
        }
        clip.cropAspect = clip.cropAspect.rotated
        applyPreviewComposition()
        refreshTimelinePreview()   // applyPreviewComposition no-ops in timeline mode; this doesn't
    }

    /// No-op in Timeline mode — see `toggleMarker`.
    func setTrimIn() {
        guard activeTool != .timeline, let clip = selectedClip else { return }
        let value = max(0, min(currentTime, clip.trimEnd - minTrim))
        guard abs(value - clip.trimStart) > 1e-9 else { return }
        recordUndo()
        clip.trimStart = value
    }

    /// No-op in Timeline mode — see `toggleMarker`.
    func setTrimOut() {
        guard activeTool != .timeline, let clip = selectedClip else { return }
        let value = min(clip.duration, max(currentTime, clip.trimStart + minTrim))
        guard abs(value - clip.trimEnd) > 1e-9 else { return }
        recordUndo()
        clip.trimEnd = value
    }

    func setCropAspect(_ aspect: CropAspect) {
        guard let clip = selectedClip else { return }
        recordUndo()
        clip.cropAspect = aspect
        // Keep the current crop box when switching to Free so users can widen/heighten
        // any existing framing without starting over.
        if aspect != .freeform {
            clip.cropRect = Self.fittedCrop(aspect: aspect, in: clip)
        }
    }

    /// Commits the staged crop to the live preview and exits Crop mode (Photo2Mac-style).
    /// Non-destructive: `⌘Z` restores the pre-crop state anytime.
    func applyCropAndExit() {
        guard activeTool == .crop else { return }
        cropEntrySnapshot = nil
        activeTool = nil
        applyPreviewComposition()
    }

    /// Reverts changes made during this Crop session and exits Crop mode.
    func cancelCropAndExit() {
        guard activeTool == .crop, let clip = selectedClip else { return }
        if let snapshot = cropEntrySnapshot {
            clip.restore(snapshot)
        }
        cropEntrySnapshot = nil
        activeTool = nil
        player.isMuted = clip.isMuted
        applyPreviewComposition()
    }

    /// Clears the staged crop back to the original full frame.
    func resetCrop() {
        guard let clip = selectedClip else { return }
        recordUndo()
        clip.cropAspect = .original
        clip.cropRect = EditMath.identityCrop
        if activeTool != .crop {
            applyPreviewComposition()
        }
    }

    /// Advances `trimStart` forward by `seconds` (e.g. drop a 3s or 5s intro)
    /// and seeks the playhead to the new in-point so the first kept frame is visible.
    func dropIntro(seconds: Double) {
        guard let clip = selectedClip, clip.isLoaded, seconds > 0 else { return }
        let next = min(clip.trimStart + seconds, max(clip.trimStart, clip.trimEnd - minTrim))
        guard next > clip.trimStart + 1e-4 else { return }
        recordUndo()
        clip.trimStart = next
        seek(to: next)
    }

    func canExport(_ clip: Clip) -> Bool {
        let ext = clip.url.pathExtension.lowercased()
        let needsMP4Conversion = (ext != "mp4") || (clip.proxyURL != nil)
        return clip.hasEdits || settings.exportScale != .original || needsMP4Conversion
    }

    /// True when export takes the instant lossless passthrough path (zero re-encode).
    func isLosslessExport(_ clip: Clip) -> Bool {
        !clip.hasActiveTimeline && !clip.isCropped && settings.exportScale == .original && clip.proxyURL == nil
    }

    /// True when the source container extension matches an exportable container (.mp4/.m4v/.mov),
    /// allowing safe atomic in-place overwrite (including proxy-backed .mp4/.mov files).
    func isInPlaceOverwriteSupported(_ clip: Clip) -> Bool {
        ["mp4", "m4v", "mov"].contains(clip.url.pathExtension.lowercased())
    }

    func canOverwriteOriginal(_ clip: Clip) -> Bool {
        clip.isLoaded && canExport(clip) && !clip.exportState.isExporting && isInPlaceOverwriteSupported(clip)
    }

    func requestOverwriteOriginal() {
        guard let clip = selectedClip, clip.isLoaded, canExport(clip), !clip.exportState.isExporting else { return }
        if !isInPlaceOverwriteSupported(clip) {
            let ext = clip.url.pathExtension.lowercased()
            let label = ext.isEmpty ? "this file" : ".\(ext)"
            errorMessage = "In-place overwrite supports .mp4, .m4v, and .mov. Use Save MP4 Copy or Export As… to convert \(label) to MP4."
            return
        }
        showOverwriteOriginalAlert = true
    }

    func confirmOverwriteOriginal(rememberForCmdS: Bool = false) {
        showOverwriteOriginalAlert = false
        if rememberForCmdS {
            settings.defaultExportMode = .overwriteOriginal
        }
        guard let clip = selectedClip, canOverwriteOriginal(clip) else { return }
        performExport(clip, chooseDestination: false, overwriteOriginal: true)
    }

    func outputDimensions(for clip: Clip) -> CGSize {
        EditMath.outputDimensions(
            baseSize: clip.videoSize,
            rotationQuarters: clip.rotationQuarters,
            cropRect: clip.cropRect,
            shortEdge: settings.exportScale.shortEdge,
            lockedAspect: clip.isCropped ? clip.cropAspect.ratio : nil
        )
    }

    func chooseVideoSaveDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let current = settings.videoSaveDirectoryURL {
            panel.directoryURL = current
        } else if let clip = selectedClip {
            panel.directoryURL = clip.url.deletingLastPathComponent()
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settings.videoSaveDirectoryPath = url.path
    }

    func confirmFirstExportAndRun(remember: Bool) {
        showFirstExportSheet = false
        if remember {
            settings.exportSettingsConfirmed = true
        }
        guard let id = pendingExportClipID,
              let clip = clips.first(where: { $0.id == id }) else {
            pendingExportClipID = nil
            return
        }
        pendingExportClipID = nil
        performExport(clip, chooseDestination: false)
    }

    func cancelFirstExport() {
        showFirstExportSheet = false
        pendingExportClipID = nil
    }

    func addAndApplyCustomRatio(width: Double, height: Double) -> Bool {
        guard let aspect = settings.addCustomRatio(width: width, height: height) else { return false }
        setCropAspect(aspect)
        return true
    }

    func chooseFrameSaveDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let current = settings.frameSaveDirectoryURL {
            panel.directoryURL = current
        } else if let clip = selectedClip {
            panel.directoryURL = clip.url.deletingLastPathComponent()
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settings.frameSaveDirectoryPath = url.path
    }

    /// Largest centered crop of the preset's aspect, normalized in the rotated frame.
    private static func fittedCrop(aspect: CropAspect, in clip: Clip) -> CGRect {
        guard let ratio = aspect.ratio else { return EditMath.identityCrop }
        // Normalized space is square; fit the ratio against the frame's real aspect.
        let frameAspect = clip.rotatedAspect
        var w: CGFloat = 1, h: CGFloat = 1
        if ratio > frameAspect { h = frameAspect / ratio } else { w = ratio / frameAspect }
        return CGRect(x: (1 - w) / 2, y: (1 - h) / 2, width: w, height: h)
    }

    /// Reapplies the preview composition for the current clip + tool state.
    /// While cropping: rotation only (the overlay owns the crop). Otherwise: the full
    /// staged edit, so the preview shows exactly what will export.
    func applyPreviewComposition() {
        guard activeTool != .timeline, let clip = selectedClip, let item = player.currentItem else { return }
        previewGeneration += 1
        let generation = previewGeneration
        let crop: CGRect? = (activeTool == .crop || !clip.isCropped) ? nil : clip.cropRect
        let quarters = clip.rotationQuarters
        let url = clip.mediaURL
        let resumeTime = currentTime
        let wasPaused = !isPlaying
        Task {
            let composition = await ClipEditExporter.makeVideoComposition(
                url: url, rotationQuarters: quarters, cropRect: crop)
            guard generation == self.previewGeneration, self.player.currentItem === item else { return }
            item.videoComposition = composition
            // Force AVPlayer to repaint the current frame immediately when paused
            // so Apply Crop / Cancel Crop visually snaps right away.
            if wasPaused {
                await self.player.seek(
                    to: CMTime(seconds: max(0, resumeTime), preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
            }
        }
    }

    // MARK: - Export

    func exportSelected(chooseDestination: Bool = false) {
        guard let clip = selectedClip else { return }
        export(clip, chooseDestination: chooseDestination)
    }

    func export(_ clip: Clip, chooseDestination: Bool = false, forceWorkingCopy: Bool = false) {
        guard clip.isLoaded, !clip.exportState.isExporting else { return }
        if !clip.hasActiveTimeline, !canExport(clip) {
            errorMessage = "No edits to export — trim, crop, rotate, mute, or pick an export scale first."
            return
        }
        if !chooseDestination, !forceWorkingCopy, settings.defaultExportMode == .overwriteOriginal {
            // Overwrite .mp4/.m4v/.mov in place (even if proxy-backed); for non-MP4/MOV
            // containers (.webm/.mkv/etc.), seamlessly convert & save as an .mp4 copy.
            if isInPlaceOverwriteSupported(clip) {
                performExport(clip, chooseDestination: false, overwriteOriginal: true)
            } else {
                performExport(clip, chooseDestination: false, overwriteOriginal: false)
            }
            return
        }
        if !chooseDestination, clip.workingOutputURL == nil, !settings.exportSettingsConfirmed {
            pendingExportClipID = clip.id
            showFirstExportSheet = true
            return
        }
        performExport(clip, chooseDestination: chooseDestination)
    }

    private func performExport(_ clip: Clip, chooseDestination: Bool, overwriteOriginal: Bool = false) {
        guard clip.isLoaded, !clip.exportState.isExporting else { return }
        if clip.hasActiveTimeline {
            exportTimeline(clip, chooseDestination: chooseDestination, overwriteOriginal: overwriteOriginal)
            return
        }
        clip.exportState = .exporting
        let range = CMTimeRange(
            start: CMTime(seconds: clip.trimStart, preferredTimescale: 600),
            end: CMTime(seconds: clip.trimEnd, preferredTimescale: 600)
        )
        let crop = clip.isCropped ? clip.cropRect : nil
        let lockedAspect = clip.isCropped ? clip.cropAspect.ratio : nil
        let quarters = clip.rotationQuarters
        let muteAudio = clip.removeAudioOnExport
        let outputShortEdge = settings.exportScale.shortEdge
        let quality = settings.exportQuality
        let srcExt = clip.url.pathExtension.lowercased()
        let preferredExt = (overwriteOriginal && srcExt == "mov") ? "mov" : "mp4"
        let originalFileDates = ExportDestination.fileDates(of: clip.url)
        Task {
            var pendingTemp: URL?
            do {
                let temp = try await ClipEditExporter.export(
                    sourceURL: clip.mediaURL, timeRange: range,
                    rotationQuarters: quarters, cropRect: crop,
                    muteAudio: muteAudio, outputShortEdge: outputShortEdge,
                    lockedAspect: lockedAspect, quality: quality,
                    preferredOutputExtension: preferredExt,
                    metadataSourceURL: clip.url)
                pendingTemp = temp
                if overwriteOriginal {
                    pendingTemp = nil
                    try await self.finishOverwriteOriginal(
                        clip, temp: temp, expectedDuration: range.duration.seconds,
                        preservedDates: originalFileDates)
                    return
                }
                guard let (destination, isOverwrite) = self.resolveDestination(
                    for: clip, produced: temp, choose: chooseDestination) else {
                    try? FileManager.default.removeItem(at: temp)
                    pendingTemp = nil
                    clip.exportState = .idle
                    return
                }
                let previousURL = clip.workingOutputURL
                try ExportDestination.place(
                    temp, at: destination,
                    protecting: clip.url,
                    allowOverwrite: isOverwrite,
                    preservedDates: originalFileDates
                )
                pendingTemp = nil
                // If container extension changed (.mov ↔ .mp4) on an update, drop old copy.
                if isOverwrite, let previousURL,
                   previousURL.standardizedFileURL != destination.standardizedFileURL,
                   previousURL.standardizedFileURL != clip.url.standardizedFileURL {
                    try? FileManager.default.removeItem(at: previousURL)
                }
                clip.workingOutputURL = destination
                clip.exportState = .done(destination)
                AppLog.export.info("exported \(clip.url.lastPathComponent, privacy: .public) → \(destination.lastPathComponent, privacy: .public) overwrite=\(isOverwrite, privacy: .public)")
            } catch {
                if let pendingTemp {
                    try? FileManager.default.removeItem(at: pendingTemp)
                }
                clip.exportState = .failed(error.localizedDescription)
                self.errorMessage = "Couldn't export: \(error.localizedDescription)"
            }
        }
    }

    /// Timeline export: same destination conventions as the single-clip path.
    /// With the work area on, only its window (first in … last out) exports —
    /// notably skipping any leading black before the first layer.
    private func exportTimeline(_ clip: Clip, chooseDestination: Bool, overwriteOriginal: Bool = false) {
        clip.exportState = .exporting
        let layers = clip.timelineLayers
        let reversedURL = clip.reversedAsset.readyURL
        let quarters = clip.rotationQuarters
        let crop = clip.isCropped ? clip.cropRect : nil
        let range = workAreaEnabled ? Self.layerSpan(of: clip) : nil
        let muteAudio = clip.removeAudioOnExport
        let quality = settings.exportQuality
        let originalFileDates = ExportDestination.fileDates(of: clip.url)
        Task {
            do {
                let temp = try await TimelineComposer.export(
                    layers: layers, sourceURL: clip.mediaURL, reversedURL: reversedURL,
                    rotationQuarters: quarters, cropRect: crop, range: range,
                    muteAudio: muteAudio, quality: quality,
                    metadataSourceURL: clip.url)
                if overwriteOriginal {
                    let expected = range.map { $0.end - $0.start }
                    try await self.finishOverwriteOriginal(
                        clip, temp: temp, expectedDuration: expected,
                        preservedDates: originalFileDates)
                    return
                }
                guard let (destination, isOverwrite) = self.resolveDestination(
                    for: clip, produced: temp, choose: chooseDestination) else {
                    try? FileManager.default.removeItem(at: temp)
                    clip.exportState = .idle
                    return
                }
                try ExportDestination.place(
                    temp, at: destination,
                    protecting: clip.url,
                    allowOverwrite: isOverwrite,
                    preservedDates: originalFileDates
                )
                clip.workingOutputURL = destination
                clip.exportState = .done(destination)
                AppLog.export.info("timeline exported → \(destination.lastPathComponent, privacy: .public)")
            } catch {
                clip.exportState = .failed(error.localizedDescription)
                self.errorMessage = "Couldn't export timeline: \(error.localizedDescription)"
            }
        }
    }

    /// Atomically replaces `clip.url` with the freshly exported file, then resets
    /// staged edits and reloads playback so edits are never double-applied.
    /// Aborts safely if the exported file is unplayable or unexpectedly truncated.
    private func finishOverwriteOriginal(
        _ clip: Clip,
        temp: URL,
        expectedDuration: Double? = nil,
        preservedDates: (creation: Date?, modification: Date?)? = nil
    ) async throws {
        let outAsset = AVURLAsset(url: temp)
        let playable = (try? await outAsset.load(.isPlayable)) ?? false
        guard playable else {
            try? FileManager.default.removeItem(at: temp)
            throw NSError(
                domain: "VideoClipper.Export",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Exported video wasn't playable — original file left untouched."]
            )
        }
        if let expectedDuration, expectedDuration > 1.0 {
            let actual = (try? await outAsset.load(.duration).seconds) ?? 0
            let tolerance = max(2.0, expectedDuration * 0.08)
            if actual < expectedDuration - tolerance {
                try? FileManager.default.removeItem(at: temp)
                throw NSError(
                    domain: "VideoClipper.Export",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: String(
                        format: "Export stopped early (%.1fs vs expected %.1fs) — original file left untouched.",
                        actual, expectedDuration
                    )]
                )
            }
        }

        let isSelected = (selectedClipID == clip.id)
        if isSelected {
            player.pause()
            isPlaying = false
            player.replaceCurrentItem(with: nil)
        }
        try ExportDestination.place(
            temp, at: clip.url,
            protecting: nil,
            allowOverwrite: true,
            moveReplacedToTrash: settings.moveOriginalToTrashOnOverwrite,
            preservedDates: preservedDates
        )
        await clip.reloadFromDisk()
        clip.exportState = .done(clip.url)
        if isSelected, selectedClipID == clip.id, clip.isLoaded {
            activeTool = nil
            isFramingSegment = false
            isFramingFullSource = false
            selectedLayerID = nil
            currentTime = 0
            bindPlayer(to: clip)
        }
        AppLog.export.info("overwrote original \(clip.url.lastPathComponent, privacy: .public)")
    }

    /// Injectable for tests, so a test run never clobbers the real clipboard.
    @ObservationIgnored var writeClipboard: (String) -> Void = { text in
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Saves the current frame as a full-resolution lossless PNG using user naming/folder settings.
    func saveCurrentFramePNG(applyCrop: Bool? = nil) {
        guard let clip = selectedClip, clip.isLoaded else { return }
        let useCrop = applyCrop ?? settings.frameApplyCrop
        let crop = (useCrop && clip.isCropped) ? clip.cropRect : nil
        let quarters = clip.rotationQuarters
        let time = currentTime
        let options = FramePngExporter.NamingOptions(
            mode: settings.frameNamingMode,
            customPrefix: settings.frameCustomPrefix,
            directory: settings.frameSaveDirectoryURL
        )
        Task {
            do {
                let saved = try await FramePngExporter.savePNG(
                    sourceURL: clip.mediaURL,
                    outputReferenceURL: clip.url,
                    at: time,
                    rotationQuarters: quarters,
                    cropRect: crop,
                    options: options
                )
                clip.lastSavedPngURL = saved
                self.showFrameFeedback("Saved PNG")
            } catch {
                self.errorMessage = "Couldn't save PNG: \(error.localizedDescription)"
            }
        }
    }

    /// Copies the current frame as lossless PNG data to the clipboard.
    func copyCurrentFramePNG(applyCrop: Bool? = nil) {
        guard let clip = selectedClip, clip.isLoaded else { return }
        let useCrop = applyCrop ?? settings.frameApplyCrop
        let crop = (useCrop && clip.isCropped) ? clip.cropRect : nil
        let quarters = clip.rotationQuarters
        let time = currentTime
        Task {
            do {
                let cg = try await FramePngExporter.captureCGImage(
                    sourceURL: clip.mediaURL, at: time, rotationQuarters: quarters, cropRect: crop)
                let data = try FramePngExporter.pngData(for: cg)
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setData(data, forType: .png)
                if let image = NSImage(data: data) {
                    pasteboard.writeObjects([image])
                }
                self.showFrameFeedback("Copied PNG")
            } catch {
                self.errorMessage = "Couldn't copy frame: \(error.localizedDescription)"
            }
        }
    }

    private func showFrameFeedback(_ message: String) {
        feedbackTask?.cancel()
        lastFrameFeedback = message
        feedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self.lastFrameFeedback = nil
        }
    }

    /// Exports the marked frames as a handoff folder and puts the absolute-path
    /// manifest on the clipboard — ready to ⌘V into a coding agent.
    func exportMarkedFrames() {
        guard let clip = selectedClip, clip.isLoaded, !clip.frameExportState.isExporting else { return }
        guard !clip.markers.isEmpty else {
            errorMessage = "No frames marked — press M at the playhead first."
            return
        }
        clip.frameExportState = .exporting
        let markers = clip.markers
        let quarters = clip.rotationQuarters
        let crop = clip.isCropped ? clip.cropRect : nil
        Task {
            do {
                let result = try await FrameHandoffExporter.export(
                    sourceURL: clip.mediaURL, outputBesideURL: clip.url,
                    markers: markers, rotationQuarters: quarters, cropRect: crop)
                self.writeClipboard(result.clipboardText)
                clip.frameExportState = .done(result.folder)
            } catch {
                clip.frameExportState = .failed(error.localizedDescription)
                self.errorMessage = "Couldn't export frames: \(error.localizedDescription)"
            }
        }
    }

    /// Returns `(destination, allowOverwrite)`. Reuses the clip's existing working copy
    /// on repeated Cmd+S so subsequent edits overwrite the copy — never the original.
    private func resolveDestination(for clip: Clip, produced temp: URL, choose: Bool) -> (URL, Bool)? {
        let ext = temp.pathExtension
        if choose {
            let options = ExportDestination.NamingOptions(
                mode: settings.videoNamingMode,
                customPrefix: settings.videoCustomPrefix,
                directory: settings.videoSaveDirectoryURL
            )
            let suggested = ExportDestination.nextAvailable(besides: clip.url, ext: ext, options: options)
            let panel = NSSavePanel()
            panel.directoryURL = clip.workingOutputURL?.deletingLastPathComponent()
                ?? suggested.deletingLastPathComponent()
            panel.nameFieldStringValue = suggested.lastPathComponent
            if let type = UTType(filenameExtension: ext) { panel.allowedContentTypes = [type] }
            guard panel.runModal() == .OK, let chosen = panel.url else { return nil }
            if chosen.standardizedFileURL == clip.url.standardizedFileURL {
                errorMessage = "Please choose a different file name — the original video won't be overwritten."
                return nil
            }
            return (chosen, true)
        }

        if let existing = clip.workingOutputURL {
            let updated = existing.deletingPathExtension().appendingPathExtension(ext)
            if updated.standardizedFileURL != clip.url.standardizedFileURL {
                return (updated, true)
            }
        }

        let options = ExportDestination.NamingOptions(
            mode: settings.videoNamingMode,
            customPrefix: settings.videoCustomPrefix,
            directory: settings.videoSaveDirectoryURL
        )
        let fresh = ExportDestination.nextAvailable(besides: clip.url, ext: ext, options: options)
        return (fresh, false)
    }
}
