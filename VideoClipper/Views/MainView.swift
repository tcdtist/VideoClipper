//
//  MainView.swift
//  VideoClipper
//
//  Window layout: video canvas on top, transport + trim strip + tool row beneath,
//  filmstrip bin along the bottom. The whole window is a drop target for video files.
//

import SwiftUI

struct MainView: View {
    let model: AppModel
    @State private var isDropTargeted = false
    /// Inspection-zoom state for the canvas — a viewing aid, reset on clip
    /// switch, rotation, and entering Crop. Never touches the staged edits.
    @State private var zoomState = ZoomMath.State.identity
    /// True while the wheel/pinch/drag is engaging the zoom — the minimap is only up
    /// while interacting, with a short linger after release (iOS ClipShot semantics).
    @State private var minimapVisible = false
    @State private var minimapHideTask: Task<Void, Never>?
    /// Draft normalized rect when visually framing a single Timeline segment.
    @State private var segmentDraftCrop = CGRect(x: 0.125, y: 0.125, width: 0.75, height: 0.75)
    /// Pop animation for the navigator — gentle, low overshoot.
    private let minimapSpring: Animation = .spring(response: 0.3, dampingFraction: 0.85)

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                canvas
                if let clip = model.selectedClip, !clip.loadFailed {
                    ControlsView(model: model, clip: clip, segmentDraftCrop: $segmentDraftCrop)
                }
                FilmstripView(model: model)
            }
            if model.activeTool == .marker, let clip = model.selectedClip {
                MarkerPanel(model: model, clip: clip)
            }
        }
        .background(.black)
        .dropDestination(for: URL.self) { urls, _ in
            model.addClips(urls: urls)
        } isTargeted: { isDropTargeted = $0 }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .alert(
            "Something went wrong",
            isPresented: Binding(
                get: { model.errorMessage != nil },
                set: { if !$0 { model.errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
        .sheet(isPresented: Bindable(model).showFirstExportSheet) {
            FirstExportSheet(model: model, clip: model.selectedClip)
        }
    }

    private var canvas: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                if let clip = model.selectedClip, clip.isLoaded {
                    PlayerCanvasView(
                        player: model.player,
                        visibleRect: ZoomMath.visibleRect(zoomState),
                        onWheel: { deltaY, anchor in
                            if model.activeTool == .timeline,
                               !model.isFramingSegment,
                               let id = model.selectedLayerID,
                               let layer = clip.timelineLayers.first(where: { $0.id == id }) {
                                let factor = deltaY > 0 ? 1.05 : (1.0 / 1.05)
                                let next = min(max(1.0, layer.zoom * factor), 4.0)
                                model.setLayerZoom(id, zoom: next)
                                return
                            }
                            guard model.activeTool != .crop, model.activeTool != .marker else { return }
                            zoomState = ZoomMath.wheelZoom(
                                zoomState, anchor: anchor, deltaY: deltaY,
                                within: videoFrac(for: clip, in: geo.size)
                            )
                            minimapEngaged(hideAfter: 0.6)
                        },
                        onPinch: { factor, anchor in
                            if model.activeTool == .timeline,
                               !model.isFramingSegment,
                               let id = model.selectedLayerID,
                               let layer = clip.timelineLayers.first(where: { $0.id == id }) {
                                let next = min(max(1.0, layer.zoom * factor), 4.0)
                                model.setLayerZoom(id, zoom: next)
                                return
                            }
                            guard model.activeTool != .crop, model.activeTool != .marker else { return }
                            zoomState = ZoomMath.zoom(
                                zoomState, anchor: anchor, factor: factor,
                                within: videoFrac(for: clip, in: geo.size)
                            )
                            minimapEngaged(hideAfter: nil)
                        },
                        onPan: { dxFrac, dyFrac in
                            if model.activeTool == .timeline,
                               !model.isFramingSegment,
                               let id = model.selectedLayerID,
                               let layer = clip.timelineLayers.first(where: { $0.id == id }),
                               layer.zoom > 1.001 {
                                let inv = 1.0 / layer.zoom
                                let next = CGPoint(
                                    x: layer.zoomCenter.x - dxFrac * inv,
                                    y: layer.zoomCenter.y - dyFrac * inv
                                )
                                model.setLayerZoomCenter(id, center: next)
                                return
                            }
                            guard model.activeTool != .crop, model.activeTool != .marker,
                                  zoomState.zoom > 1 else { return }
                            zoomState = ZoomMath.pan(
                                zoomState, dxFrac: dxFrac, dyFrac: dyFrac,
                                within: videoFrac(for: clip, in: geo.size)
                            )
                            minimapEngaged(hideAfter: nil)
                        },
                        onInteractionEnd: { minimapScheduleHide(after: 0.2) }
                    )
                    if model.activeTool == .crop {
                        CropOverlay(
                            videoRect: EditMath.fit(aspect: clip.rotatedAspect, in: geo.size),
                            aspect: clip.cropAspect.ratio ?? clip.rotatedAspect,
                            cropRect: Bindable(clip).cropRect,
                            onEditBegan: { model.recordUndo() }
                        )
                    }
                    if model.activeTool == .timeline,
                       model.isFramingSegment,
                       let id = model.selectedLayerID,
                       clip.timelineLayers.contains(where: { $0.id == id }) {
                        let videoAspect = model.isFramingFullSource ? clip.rotatedAspect : clip.previewAspect
                        let lockedRatio = clip.cropAspect.ratio ?? clip.previewAspect
                        CropOverlay(
                            videoRect: EditMath.fit(aspect: videoAspect, in: geo.size),
                            aspect: lockedRatio,
                            cropRect: $segmentDraftCrop,
                            onEditBegan: {}
                        )
                    }
                    if model.activeTool == .marker {
                        PaintOverlay(
                            model: model,
                            videoRect: EditMath.fit(aspect: clip.previewAspect, in: geo.size)
                        )
                    }
                } else if model.clips.isEmpty {
                    dropHint
                } else if let clip = model.selectedClip, clip.loadFailed {
                    loadErrorView(for: clip)
                } else {
                    VStack(spacing: 10) {
                        ProgressView()
                        if let status = model.selectedClip?.statusMessage {
                            Text(status)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                if model.activeTool != .crop, let clip = model.selectedClip, clip.isLoaded {
                    ZoomMinimap(
                        displayedAspect: clip.previewAspect,
                        visible: ZoomMath.videoViewport(
                            canvasVisible: ZoomMath.visibleRect(zoomState),
                            video: videoFrac(for: clip, in: geo.size)
                        )
                    )
                        .scaleEffect(minimapVisible ? 1 : 0.5)
                        .opacity(minimapVisible ? 1 : 0)
                        .padding(14)
                        .allowsHitTesting(false)
                        .animation(minimapSpring, value: minimapVisible)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: model.selectedClipID) { resetZoom() }
        .onChange(of: model.selectedClip?.rotationQuarters) { resetZoom() }
        .onChange(of: model.activeTool) {
            // Crop and Mark both need the unzoomed frame (Mark: paint coordinates
            // map straight onto the fitted rect only at 1x).
            if model.activeTool == .crop || model.activeTool == .marker || model.activeTool == .timeline { resetZoom() }
        }
    }

    private var dropHint: some View {
        VStack(spacing: 10) {
            Image(systemName: "film.stack")
                .font(.system(size: 42))
                .foregroundStyle(.secondary)
            Text("Drop videos here")
                .font(.title3)
                .foregroundStyle(.secondary)
            Text("or press ⌘O to open files")
                .font(.callout)
                .foregroundStyle(.tertiary)
        }
    }

    private func loadErrorView(for clip: Clip) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 38))
                .foregroundStyle(.yellow)
            Text("Couldn't open \(clip.url.lastPathComponent)")
                .font(.headline)
            if let detail = clip.loadErrorMessage {
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
        }
        .padding()
    }

    /// Show the minimap now (if actually zoomed in); optionally schedule a hide —
    /// wheel events have no "release", so each tick re-arms a 0.6s linger.
    private func minimapEngaged(hideAfter delay: Double?) {
        minimapHideTask?.cancel()
        if zoomState.zoom > 1.05 {
            withAnimation(minimapSpring) { minimapVisible = true }
        }
        if let delay { minimapScheduleHide(after: delay) }
    }

    /// Hide with a linger; a quick re-engagement cancels the pending hide, so the
    /// pop reverses smoothly mid-dissolve instead of restarting.
    private func minimapScheduleHide(after delay: Double) {
        minimapHideTask?.cancel()
        minimapHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            withAnimation(minimapSpring) { minimapVisible = false }
        }
    }

    private func resetZoom() {
        zoomState = .identity
        minimapHideTask?.cancel()
        minimapVisible = false
    }

    /// The fitted video's rect, normalized to canvas coordinates (0…1, top-left origin) —
    /// zoom/pan clamp against this instead of the full canvas, and the minimap maps its
    /// yellow box onto it. `previewAspect` matches what's actually rendered (rotation +
    /// staged crop), same aspect the minimap's white frame already uses.
    private func videoFrac(for clip: Clip, in size: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0 else { return ZoomMath.fullCanvas }
        let r = EditMath.fit(aspect: clip.previewAspect, in: size)
        return CGRect(x: r.minX / size.width, y: r.minY / size.height, width: r.width / size.width, height: r.height / size.height)
    }
}

/// Transport, trim strip, and the tool row for the selected clip.
private struct ControlsView: View {
    let model: AppModel
    @Bindable var clip: Clip
    @State private var showSettings = false
    @State private var customWidth = "9"
    @State private var customHeight = "19"
    @FocusState private var ratioFieldFocused: Bool
    @Binding var segmentDraftCrop: CGRect

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Button(action: { model.togglePlay() }) {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .frame(width: 24)
                }
                .buttonStyle(.plain)
                .help(model.isPlaying ? "Pause (Space)" : "Play (Space)")

                Text(model.activeTool == .timeline
                    ? "\(timeString(model.currentTime)) / \(timeString(model.masterDuration))"
                    : "\(timeString(playheadDisplayTime)) / \(timeString(clip.trimmedDuration))")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)

                if model.activeTool != .crop, (clip.isCropped || model.settings.exportScale != .original) {
                    let out = model.outputDimensions(for: clip)
                    if out.width > 0 && out.height > 0 {
                        Text("\(Int(out.width))×\(Int(out.height))")
                            .font(.caption.monospacedDigit())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.22), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(.primary)
                            .help("Active crop/scale output dimensions (⌘Z to undo, ⌘S to export)")
                    }
                }

                Spacer()

                Button {
                    model.toggleMute()
                } label: {
                    HStack(spacing: 4) {
                        Label(clip.isMuted ? "Muted" : "Mute",
                              systemImage: clip.isMuted ? "speaker.slash.fill" : "speaker.wave.2")
                            .font(.caption)
                        shortcutBadge("M")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(clip.isMuted ? .orange : nil)
                .help("Toggle mute & strip audio on export (M or ⌥M)")

                Button {
                    model.saveCurrentFramePNG()
                } label: {
                    HStack(spacing: 4) {
                        if let feedback = model.lastFrameFeedback, feedback == "Saved PNG" {
                            Label("Saved", systemImage: "checkmark")
                                .font(.caption)
                        } else {
                            Label("Save PNG", systemImage: "camera")
                                .font(.caption)
                        }
                        shortcutBadge("⌘E")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(model.lastFrameFeedback == "Saved PNG" ? .green : nil)
                .disabled(!clip.isLoaded)
                .help("Save current frame as full-resolution PNG (⌘E); cropped (⇧⌘E)")

                Button {
                    model.copyCurrentFramePNG()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: model.lastFrameFeedback == "Copied PNG" ? "checkmark" : "doc.on.clipboard")
                            .font(.caption)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(model.lastFrameFeedback == "Copied PNG" ? .green : nil)
                .disabled(!clip.isLoaded)
                .help("Copy current frame PNG to clipboard (⌥⌘C)")

                Button {
                    showSettings.toggle()
                } label: {
                    Image(systemName: "gearshape")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("PNG naming, folder, and UI settings")
                .popover(isPresented: $showSettings, arrowEdge: .top) {
                    CaptureSettingsPopover(model: model, clip: clip)
                }
            }

            if model.activeTool == .crop {
                cropRatioBar
            }

            if model.activeTool == .scale {
                scaleBar
            }

            if model.activeTool == .timeline {
                if let id = model.selectedLayerID,
                   let layer = clip.timelineLayers.first(where: { $0.id == id }) {
                    segmentZoomBar(layer: layer)
                }
                TimelineTrackView(model: model, clip: clip)
            } else {
                // The lane is always up in Mark mode (mark-here button) and Trim mode
                // (set in/out buttons), and whenever there are marker pins to show.
                if !clip.markers.isEmpty || model.activeTool == .marker || model.activeTool == .trim {
                    playheadActionLane
                }

                TrimStrip(
                    thumbnails: clip.stripThumbnails,
                    duration: clip.duration,
                    minTrim: model.minTrim,
                    isTrimming: model.activeTool == .trim,
                    trimStart: $clip.trimStart,
                    trimEnd: $clip.trimEnd,
                    playhead: model.currentTime,
                    markers: clip.markers.map(\.time),
                    onScrub: { model.scrub(to: $0) },
                    onTrimEditBegan: { model.recordUndo() }
                )
                .frame(height: 44)
            }

            HStack(spacing: 8) {
                toolButton("Rotate", systemImage: "rotate.right", shortcut: "R", isActive: false, hasEdit: clip.isRotated) {
                    model.rotate()
                }
                .help("Rotate 90° clockwise (R or ⌘R)")

                toolButton("Trim", systemImage: "scissors", shortcut: "T", isActive: model.activeTool == .trim, hasEdit: clip.isTrimmed) {
                    model.toggleTool(.trim)
                }
                .help("Trim — drag handles, or I/O at the playhead (T)")

                toolButton("Crop", systemImage: "crop", shortcut: "C", isActive: model.activeTool == .crop, hasEdit: clip.isCropped) {
                    model.toggleTool(.crop)
                }
                .help("Crop — drag the frame, resize corners, lock or save ratios (C)")

                toolButton("Scale", systemImage: "arrow.up.left.and.arrow.down.right", shortcut: "S",
                           isActive: model.activeTool == .scale,
                           hasEdit: model.settings.exportScale != .original) {
                    model.toggleTool(.scale)
                }
                .help("Output resolution scale — Original / 1080p / 2K / 4K (S)")

                toolButton("Timeline", systemImage: "rectangle.stack", shortcut: "L",
                           isActive: model.activeTool == .timeline,
                           hasEdit: clip.hasActiveTimeline, dotColor: .cyan) {
                    model.toggleTool(.timeline)
                }
                .disabled(!clip.isLoaded)
                .help("Timeline — split, Crop Box zoom, speed-scale, and stack layers (L)")

                if model.settings.showAdvancedTools {
                    toolButton("Mark", systemImage: "bookmark", shortcut: "K", isActive: model.activeTool == .marker,
                               hasEdit: !clip.markers.isEmpty, dotColor: .cyan) {
                        model.toggleTool(.marker)
                    }
                    .help("Frame markers — M at the playhead; copy frames for an agent")
                }

                Spacer()

                if clip.exportState.isExporting {
                    ProgressView().controlSize(.small)
                }

                Menu {
                    Button("Export As…") { model.exportSelected(chooseDestination: true) }
                    if let exported = clip.exportState.exportedURL {
                        Button("Show Export in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([exported])
                        }
                    }
                    Divider()
                    Button("Save Frame as PNG") { model.saveCurrentFramePNG() }
                        .disabled(!clip.isLoaded)
                    Button("Save Cropped Frame as PNG") { model.saveCurrentFramePNG(applyCrop: true) }
                        .disabled(!clip.isLoaded)
                    Button("Copy Frame PNG") { model.copyCurrentFramePNG() }
                        .disabled(!clip.isLoaded)
                    if let pngURL = clip.lastSavedPngURL {
                        Button("Show Last PNG in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([pngURL])
                        }
                    }
                    if model.settings.showAdvancedTools {
                        Divider()
                        Button("Copy Frames for Agent") { model.exportMarkedFrames() }
                            .disabled(clip.markers.isEmpty)
                        if let folder = clip.frameExportState.exportedURL {
                            Button("Show Frames in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([folder])
                            }
                        }
                    }
                } label: {
                    Text(clip.workingOutputURL != nil ? "Update Copy" : "Export")
                } primaryAction: {
                    model.exportSelected()
                }
                .fixedSize()
                .disabled(!model.canExport(clip) || clip.exportState.isExporting)
                .help(
                    clip.workingOutputURL.map {
                        "Overwrite working copy \($0.lastPathComponent) (⌘S); original stays untouched. Export As… (⇧⌘S)"
                    } ?? "Export a working copy (⌘S); Export As… (⇧⌘S)"
                )
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial)
    }

    /// Playhead time relative to the (possibly trimmed) range, clamped — so the readout
    /// reads `0:00 / trimmedDuration` regardless of where the scrub seeks the player.
    private var playheadDisplayTime: Double {
        min(max(model.currentTime - clip.trimStart, 0), clip.trimmedDuration)
    }

    private func segmentZoomBar(layer: TimelineLayer) -> some View {
        let hasCustomFrame = layer.customCropRect != nil || layer.zoom > 1.001
        return HStack(spacing: 8) {
            Image(systemName: "viewfinder")
                .font(.caption)
                .foregroundStyle(hasCustomFrame || model.isFramingSegment ? Color.orange : .secondary)
            Text("Segment Frame:")
                .font(.caption)
                .foregroundStyle(.secondary)

            if model.isFramingSegment {
                Text("Drag full-source frame (keeps ratio) · Only applies to selected segment")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") {
                    model.isFramingSegment = false
                    model.isFramingFullSource = false
                    model.refreshTimelinePreview()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("Apply Frame") {
                    model.applySegmentCropRect(segmentDraftCrop, to: layer.id)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            } else {
                Button {
                    let base = layer.customCropRect ?? (clip.isCropped ? clip.cropRect : EditMath.identityCrop)
                    segmentDraftCrop = base
                    model.isFramingFullSource = true
                    model.isFramingSegment = true
                    model.refreshTimelinePreview()
                } label: {
                    Label("Reframe Segment", systemImage: "crop")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Open full uncropped source for this segment to pick a different angle/zoom (same output ratio)")

                Button {
                    if let base = model.cropFromPlayheadOnward() {
                        segmentDraftCrop = base
                    }
                } label: {
                    Label("Crop From Here →", systemImage: "scissors.badge.ellipsis")
                        .font(.caption)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("Split at playhead and crop from here onward — keeps everything before untouched!")

                Slider(
                    value: Binding(
                        get: { Double(layer.zoom) },
                        set: { model.setLayerZoom(layer.id, zoom: CGFloat($0)) }
                    ),
                    in: 1.0...4.0,
                    step: 0.05
                )
                .frame(maxWidth: 120)
                .controlSize(.small)
                Text(layer.customCropRect != nil ? "Custom" : String(format: "%.2f×", layer.zoom))
                    .font(.caption.monospacedDigit())
                    .frame(width: 48, alignment: .trailing)
                    .foregroundStyle(hasCustomFrame ? Color.orange : .secondary)

                Spacer()

                if hasCustomFrame {
                    Button("Reset") {
                        model.resetLayerZoom(layer.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var scaleBar: some View {
        @Bindable var settings = model.settings
        let outSize = model.outputDimensions(for: clip)
        return HStack(spacing: 8) {
            Text("Output Scale:")
                .font(.caption)
                .foregroundStyle(.secondary)

            ForEach(ExportScale.allCases) { scale in
                let isSelected = settings.exportScale == scale
                Button(scale.label) {
                    settings.exportScale = scale
                }
                .buttonStyle(.plain)
                .font(.caption.weight(isSelected ? .semibold : .regular))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    isSelected ? Color.accentColor : Color.primary.opacity(0.1),
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .foregroundStyle(isSelected ? Color.white : Color.primary)
            }

            if outSize.width > 0 && outSize.height > 0 {
                Text("→ \(Int(outSize.width))×\(Int(outSize.height))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Picker("Quality", selection: $settings.exportQuality) {
                ForEach(ExportQuality.allCases) { quality in
                    Text(quality.label).tag(quality)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            .help("Compression profile for MP4 export")

            Button("Reset") {
                settings.exportScale = .original
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(settings.exportScale == .original)

            Button("Done") {
                model.toggleTool(.scale)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .help("Close Scale bar (Return / Esc)")
        }
        .padding(.vertical, 4)
    }

    private var cropRatioBar: some View {
        let outSize = model.outputDimensions(for: clip)
        return VStack(spacing: 8) {
            HStack(spacing: 6) {
                ForEach(CropAspect.primaryPresets) { aspect in
                    ratioButton(aspect, removable: false)
                }
                ForEach(model.settings.savedCustomRatios) { aspect in
                    ratioButton(aspect, removable: true)
                }
                Menu {
                    ForEach(CropAspect.morePresets) { aspect in
                        Button(aspect.label) { model.setCropAspect(aspect) }
                    }
                } label: {
                    let inMore = CropAspect.morePresets.contains(clip.cropAspect)
                    Text(inMore ? clip.cropAspect.label : "More")
                        .font(.caption.weight(inMore ? .semibold : .regular))
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .fixedSize()

                Spacer()

                if outSize.width > 0 && outSize.height > 0 {
                    Text("\(Int(outSize.width))×\(Int(outSize.height))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .help("Output video dimensions after crop & scale")
                }
            }

            HStack(spacing: 6) {
                Text("Custom:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("W", text: $customWidth)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 52)
                    .focused($ratioFieldFocused)
                    .onSubmit { applyCustomRatioInput() }
                Text(":")
                    .foregroundStyle(.secondary)
                TextField("H", text: $customHeight)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 52)
                    .focused($ratioFieldFocused)
                    .onSubmit { applyCustomRatioInput() }
                Button("Save Ratio") {
                    applyCustomRatioInput()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button("Reset") {
                    model.resetCrop()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!clip.isCropped && clip.cropAspect == .original)

                Button("Cancel") {
                    model.cancelCropAndExit()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Discard changes from this crop session (Esc)")

                Button("Apply Crop") {
                    model.applyCropAndExit()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("Apply crop to the video preview (Return). Use ⌘Z anytime to undo.")
            }
            .onChange(of: ratioFieldFocused) {
                model.isEditingNote = ratioFieldFocused
            }
            .onDisappear {
                if ratioFieldFocused { model.isEditingNote = false }
            }
        }
        .padding(.vertical, 4)
    }

    private func ratioButton(_ aspect: CropAspect, removable: Bool) -> some View {
        let isSelected = clip.cropAspect == aspect
        return HStack(spacing: 3) {
            Button(aspect.label) {
                model.setCropAspect(aspect)
            }
            .buttonStyle(.plain)
            .font(.caption.weight(isSelected ? .semibold : .regular))
            if removable {
                Button {
                    model.settings.removeCustomRatio(aspect)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Remove saved ratio \(aspect.label)")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            isSelected ? Color.accentColor : Color.primary.opacity(0.1),
            in: RoundedRectangle(cornerRadius: 6)
        )
        .foregroundStyle(isSelected ? Color.white : Color.primary)
    }

    private func applyCustomRatioInput() {
        let w = Double(customWidth.trimmingCharacters(in: .whitespaces)) ?? 0
        let h = Double(customHeight.trimmingCharacters(in: .whitespaces)) ?? 0
        guard model.addAndApplyCustomRatio(width: w, height: h) else {
            model.errorMessage = "Enter positive numbers for both width and height (e.g. 9 and 19, or 946 and 2048)."
            return
        }
        ratioFieldFocused = false
    }

    private func trimQuickButton(
        _ label: String, help: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.black)
                .frame(width: 20, height: 14)
                .background(Color.yellow, in: RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func shortcutBadge(_ key: String) -> some View {
        Text(key)
            .font(.system(size: 9, weight: .semibold, design: .rounded))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(
                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                    .fill(Color.primary.opacity(0.14))
            )
    }

    private func toolButton(
        _ title: String,
        systemImage: String,
        shortcut: String? = nil,
        isActive: Bool,
        hasEdit: Bool,
        dotColor: Color = .yellow,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Label(title, systemImage: systemImage)
                if let shortcut {
                    shortcutBadge(shortcut)
                }
            }
            .overlay(alignment: .topTrailing) {
                if hasEdit {
                    Circle().fill(dotColor)
                        .frame(width: 6, height: 6)
                        .offset(x: 6, y: -4)
                }
            }
        }
        .buttonStyle(.bordered)
        .tint(isActive ? Color.accentColor : nil)
    }

    /// Thin lane above the strip: one pin per marker at its timeline position, plus
    /// tool-specific quick actions riding the playhead (mark-here in Mark mode,
    /// set in/out in Trim mode). Hovering a pin highlights the marker's row in the
    /// side panel (and vice versa); clicking one shows the frame, opens the Mark
    /// tool, and focuses the note field.
    private var playheadActionLane: some View {
        GeometryReader { geo in
            ForEach(clip.markers) { marker in
                let fraction = marker.time / max(clip.duration, 0.001)
                let x = min(max(CGFloat(fraction) * geo.size.width, 8), geo.size.width - 8)
                let isHighlighted = model.highlightedMarkerID == marker.id
                Image(systemName: "pin.fill")
                    .font(.system(size: isHighlighted ? 12 : 9))
                    .foregroundStyle(isHighlighted ? Color.white : .cyan)
                    .frame(width: 14, height: 16)
                    .contentShape(.rect)
                    .position(x: x, y: 8)
                    .onHover { hovering in
                        if hovering {
                            model.highlightedMarkerID = marker.id
                        } else if model.highlightedMarkerID == marker.id {
                            model.highlightedMarkerID = nil
                        }
                    }
                    .onTapGesture { model.requestNoteFocus(marker) }
                    .help(marker.note.isEmpty ? "Click to add a note" : marker.note)
            }

            // Quick action riding the playhead: mark this frame (or unmark, when
            // the playhead already sits on a marker). Same action as M.
            if model.activeTool == .marker {
                let x = min(max(
                    CGFloat(model.currentTime / max(clip.duration, 0.001)) * geo.size.width,
                    14), geo.size.width - 14)
                let onMarker = model.markerAtPlayhead != nil
                Button { model.toggleMarker() } label: {
                    Image(systemName: onMarker ? "xmark" : "plus")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(onMarker ? .white : .black)
                        .frame(width: 24, height: 14)
                        .background(
                            onMarker ? Color.gray.opacity(0.65) : Color.cyan,
                            in: RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .position(x: x, y: 8)
                .help(onMarker ? "Remove this marker (M)" : "Mark this frame (M)")
            }

            // Trim quick actions riding the playhead: set in (left) / out (right),
            // labeled like their keys.
            if model.activeTool == .trim {
                let x = min(max(
                    CGFloat(model.currentTime / max(clip.duration, 0.001)) * geo.size.width,
                    26), geo.size.width - 26)
                HStack(spacing: 4) {
                    trimQuickButton("[", help: "Set trim in at playhead (I)") { model.setTrimIn() }
                    trimQuickButton("]", help: "Set trim out at playhead (O)") { model.setTrimOut() }
                }
                .position(x: x, y: 8)
            }
        }
        .frame(height: 16)
        .animation(.easeOut(duration: 0.12), value: model.highlightedMarkerID)
    }

    private func timeString(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        let total = Int(clamped)
        let tenths = Int((clamped - Double(total)) * 10)
        return String(format: "%d:%02d.%d", total / 60, total % 60, tenths)
    }
}

private struct CaptureSettingsPopover: View {
    let model: AppModel
    @Bindable var clip: Clip
    @FocusState private var prefixFocused: Bool

    var body: some View {
        @Bindable var settings = model.settings
        VStack(alignment: .leading, spacing: 12) {
            Text("Frame PNG Settings")
                .font(.headline)

            Picker("File name", selection: $settings.frameNamingMode) {
                ForEach(FrameNamingMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }

            if settings.frameNamingMode == .customPrefix {
                TextField("Prefix", text: $settings.frameCustomPrefix)
                    .textFieldStyle(.roundedBorder)
                    .focused($prefixFocused)
                    .onChange(of: prefixFocused) {
                        model.isEditingNote = prefixFocused
                    }
                    .onDisappear {
                        if prefixFocused { model.isEditingNote = false }
                    }
            }

            Text("Example: \(FramePngExporter.previewFilename(referenceURL: clip.url, time: model.currentTime, mode: settings.frameNamingMode, customPrefix: settings.frameCustomPrefix))")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            VStack(alignment: .leading, spacing: 4) {
                Text("Save folder")
                    .font(.subheadline.weight(.medium))
                HStack(spacing: 6) {
                    Text(settings.frameSaveDirectoryURL?.lastPathComponent ?? "Beside original video")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Choose…") { model.chooseFrameSaveDirectory() }
                        .controlSize(.small)
                    if settings.frameSaveDirectoryURL != nil {
                        Button("Reset") { settings.frameSaveDirectoryPath = nil }
                            .controlSize(.small)
                    }
                }
            }

            Toggle("Apply staged crop when saving PNG", isOn: $settings.frameApplyCrop)
                .font(.callout)

            Picker("Default crop ratio", selection: $settings.defaultCropAspect) {
                ForEach(CropAspect.primaryPresets + CropAspect.morePresets + settings.savedCustomRatios) { aspect in
                    Text(aspect.label).tag(aspect)
                }
            }

            Divider()

            Text("Video Export Copy")
                .font(.headline)

            Picker("Quality", selection: $settings.exportQuality) {
                ForEach(ExportQuality.allCases) { quality in
                    Text(quality.label).tag(quality)
                }
            }

            Picker("File name", selection: $settings.videoNamingMode) {
                ForEach(VideoNamingMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }

            if settings.videoNamingMode == .customPrefix {
                TextField("Prefix", text: $settings.videoCustomPrefix)
                    .textFieldStyle(.roundedBorder)
                    .focused($prefixFocused)
                    .onChange(of: prefixFocused) {
                        model.isEditingNote = prefixFocused
                    }
                    .onDisappear {
                        if prefixFocused { model.isEditingNote = false }
                    }
            }

            Text("Example: \(ExportDestination.previewFilename(referenceURL: clip.url, mode: settings.videoNamingMode, customPrefix: settings.videoCustomPrefix))")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            VStack(alignment: .leading, spacing: 4) {
                Text("Save folder")
                    .font(.subheadline.weight(.medium))
                HStack(spacing: 6) {
                    Text(settings.videoSaveDirectoryURL?.lastPathComponent ?? "Beside original video")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Choose…") { model.chooseVideoSaveDirectory() }
                        .controlSize(.small)
                    if settings.videoSaveDirectoryURL != nil {
                        Button("Reset") { settings.videoSaveDirectoryPath = nil }
                            .controlSize(.small)
                    }
                }
            }

            Toggle("Remember choice (don't ask on first export)", isOn: $settings.exportSettingsConfirmed)
                .font(.callout)

            Divider()

            Toggle("Show Advanced Tools (Mark)", isOn: $settings.showAdvancedTools)
                .font(.callout)
                .onChange(of: settings.showAdvancedTools) { _, enabled in
                    if !enabled, model.activeTool == .marker {
                        model.toggleTool(.marker)
                    }
                }
        }
        .padding(14)
        .frame(width: 340)
    }
}

private struct FirstExportSheet: View {
    let model: AppModel
    let clip: Clip?
    @State private var remember = true
    @FocusState private var prefixFocused: Bool

    var body: some View {
        @Bindable var settings = model.settings
        VStack(alignment: .leading, spacing: 14) {
            Text("Save Working Copy")
                .font(.title3.weight(.semibold))

            Text("The original video is never overwritten. Future edits saved with ⌘S update this copy automatically.")
                .font(.callout)
                .foregroundStyle(.secondary)

            Picker("Quality", selection: $settings.exportQuality) {
                ForEach(ExportQuality.allCases) { quality in
                    Text(quality.label).tag(quality)
                }
            }

            Picker("File name", selection: $settings.videoNamingMode) {
                ForEach(VideoNamingMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }

            if settings.videoNamingMode == .customPrefix {
                TextField("Prefix", text: $settings.videoCustomPrefix)
                    .textFieldStyle(.roundedBorder)
                    .focused($prefixFocused)
                    .onChange(of: prefixFocused) {
                        model.isEditingNote = prefixFocused
                    }
                    .onDisappear {
                        if prefixFocused { model.isEditingNote = false }
                    }
            }

            Text("Example: \(ExportDestination.previewFilename(referenceURL: clip?.url, mode: settings.videoNamingMode, customPrefix: settings.videoCustomPrefix))")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            VStack(alignment: .leading, spacing: 4) {
                Text("Save folder")
                    .font(.subheadline.weight(.medium))
                HStack(spacing: 8) {
                    Text(settings.videoSaveDirectoryURL?.path ?? "Beside original video")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Choose…") { model.chooseVideoSaveDirectory() }
                        .controlSize(.small)
                    if settings.videoSaveDirectoryURL != nil {
                        Button("Reset") { settings.videoSaveDirectoryPath = nil }
                            .controlSize(.small)
                    }
                }
            }

            Toggle("Remember this folder & naming (don't ask again)", isOn: $remember)
                .font(.callout)

            HStack {
                Spacer()
                Button("Cancel") {
                    model.cancelFirstExport()
                }
                .keyboardShortcut(.cancelAction)
                Button("Save & Export") {
                    model.confirmFirstExportAndRun(remember: remember)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 420)
    }
}
