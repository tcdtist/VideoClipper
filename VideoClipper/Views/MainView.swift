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
        .alert(
            "Overwrite Original Video?",
            isPresented: Bindable(model).showOverwriteOriginalAlert
        ) {
            Button("Overwrite Once", role: .destructive) {
                model.confirmOverwriteOriginal(rememberForCmdS: false)
            }
            Button("Overwrite & Remember for ⌘S", role: .destructive) {
                model.confirmOverwriteOriginal(rememberForCmdS: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            let name = model.selectedClip?.url.lastPathComponent ?? "this video"
            Text("This will permanently replace \"\(name)\" with the exported edits. Re-encoding cannot be undone after closing.")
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
                            aspect: clip.cropAspect == .freeform ? nil : (clip.cropAspect.ratio ?? clip.rotatedAspect),
                            cropRect: Bindable(clip).cropRect,
                            onEditBegan: { model.recordUndo() },
                            onEdgeResizeBegan: {
                                // Match Photo2Mac: dragging an edge handle unlocks a preset ratio into Free
                                // so Export/Scale follow the dragged framing without distortion.
                                clip.cropAspect = .freeform
                            }
                        )
                    }
                    if model.activeTool == .timeline,
                       model.isFramingSegment,
                       let id = model.selectedLayerID,
                       clip.timelineLayers.contains(where: { $0.id == id }) {
                        let videoAspect = model.isFramingFullSource ? clip.rotatedAspect : clip.previewAspect
                        let lockedRatio: CGFloat? = clip.cropAspect == .freeform ? nil : (clip.cropAspect.ratio ?? clip.previewAspect)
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
            .overlay(alignment: .bottom) {
                if let toast = model.statusToast {
                    HStack(spacing: 8) {
                        Image(systemName: toast.icon)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                        Text(toast.message)
                            .font(.system(size: 12.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
                    .shadow(color: .black.opacity(0.4), radius: 10, y: 4)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .allowsHitTesting(false)
                }
            }
            .animation(.easeOut(duration: 0.18), value: model.statusToast)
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
    @State private var showDropIntroEditor = false
    @State private var customDropDraft = "1.1"
    @FocusState private var dropIntroFieldFocused: Bool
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
                    Label(clip.isMuted ? "Muted" : "Mute",
                          systemImage: clip.isMuted ? "speaker.slash.fill" : "speaker.wave.2")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(clip.isMuted ? .orange : nil)
                .overlay(alignment: .topTrailing) {
                    shortcutSuperscript("M", isActive: clip.isMuted)
                        .offset(x: 4, y: -5)
                        .allowsHitTesting(false)
                }
                .help("Preview sound only (M or ⌥M). Videos open muted by default — audio is ALWAYS kept on export unless you enable Export ▾ → Remove Audio on Export.")

                Button {
                    model.saveCurrentFramePNG()
                } label: {
                    if let feedback = model.lastFrameFeedback, feedback == "Saved PNG" {
                        Label("Saved", systemImage: "checkmark")
                            .font(.caption)
                    } else {
                        Label("Frame PNG", systemImage: "camera")
                            .font(.caption)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(model.lastFrameFeedback == "Saved PNG" ? .green : nil)
                .overlay(alignment: .topTrailing) {
                    shortcutSuperscript("⌘E", isActive: false)
                        .offset(x: 5, y: -5)
                        .allowsHitTesting(false)
                }
                .disabled(!clip.isLoaded)
                .help("Capture current single frame as a PNG screenshot (⌘E); cropped (⇧⌘E). Does not convert the video.")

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

            if model.activeTool == .trim {
                trimQuickBar
            }

            if model.activeTool == .timeline {
                TimelineTrackView(model: model, clip: clip, segmentDraftCrop: $segmentDraftCrop)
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
                .help("Output scale: \(model.settings.exportScale.label) — yellow dot means active (not Original) (S)")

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
                    Button(
                        clip.workingOutputURL != nil
                            ? "Update Working Copy (.mp4)"
                            : (clip.url.pathExtension.lowercased() != "mp4" || clip.proxyURL != nil
                                ? "Convert to MP4 Copy"
                                : "Save Working Copy (.mp4)")
                    ) {
                        model.export(clip, chooseDestination: false, forceWorkingCopy: true)
                    }
                    .disabled(!model.canExport(clip))
                    Button("Export As… (⇧⌘S)") {
                        model.exportSelected(chooseDestination: true)
                    }
                    Toggle(
                        "Remove Audio on Export",
                        isOn: Binding(
                            get: { clip.removeAudioOnExport },
                            set: { _ in model.toggleRemoveAudioOnExport() }
                        )
                    )
                    Divider()
                    Picker(
                        "Default ⌘S",
                        selection: Bindable(model.settings).defaultExportMode
                    ) {
                        ForEach(DefaultExportMode.allCases) { mode in
                            Text("⌘S: \(mode.label)").tag(mode)
                        }
                    }
                    Divider()
                    Button("Overwrite Original…", role: .destructive) {
                        model.requestOverwriteOriginal()
                    }
                    .disabled(!model.canOverwriteOriginal(clip))
                    if let exported = clip.exportState.exportedURL {
                        Divider()
                        Button("Show Export in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([exported])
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
                    if model.settings.defaultExportMode == .overwriteOriginal {
                        Text(model.isInPlaceOverwriteSupported(clip) ? "Overwrite" : "Export .mp4")
                    } else {
                        Text(clip.workingOutputURL != nil ? "Update Copy" : "Export")
                    }
                } primaryAction: {
                    model.exportSelected()
                }
                .fixedSize()
                .overlay(alignment: .topLeading) {
                    if clip.removeAudioOnExport {
                        Circle().fill(Color.orange)
                            .frame(width: 6, height: 6)
                            .offset(x: -2, y: -2)
                            .allowsHitTesting(false)
                    }
                }
                .disabled(!model.canExport(clip) || clip.exportState.isExporting)
                .help(
                    (model.isLosslessExport(clip) ? "⚡ Instant lossless copy (no re-encode). " : "Re-encodes video (crop/scale/timeline active). ")
                    + (clip.removeAudioOnExport ? "Audio will be removed on export. " : "")
                    + (model.settings.defaultExportMode == .overwriteOriginal
                        ? "⌘S overwrites the original file directly (change in Export ▾ or ⚙)."
                        : (clip.workingOutputURL.map {
                            "Update working copy \($0.lastPathComponent) (⌘S). Open menu for Export As… or Overwrite Original…"
                        } ?? "Save a working copy (⌘S). Open menu for Export As… or Overwrite Original…"))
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

    private var trimQuickBar: some View {
        @Bindable var settings = model.settings
        let lossless = model.isLosslessExport(clip)
        let customSecs = min(max(0.1, settings.customDropIntroSeconds), 60.0)
        let reencodeReasons: [String] = {
            var reasons: [String] = []
            if settings.exportScale != .original { reasons.append("Scale \(settings.exportScale.label)") }
            if clip.isCropped { reasons.append("Crop") }
            if clip.hasActiveTimeline { reasons.append("Timeline") }
            if clip.proxyURL != nil { reasons.append("Proxy codec") }
            return reasons
        }()
        return HStack(spacing: 8) {
            Text("Drop Intro:")
                .font(.caption)
                .foregroundStyle(.secondary)

            Button("-\(Self.formatSeconds(customSecs))s") {
                model.dropIntro(seconds: customSecs)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(clip.trimEnd - clip.trimStart <= model.minTrim + customSecs)
            .help("Cut your saved \(Self.formatSeconds(customSecs))s intro off the start")

            Button {
                customDropDraft = Self.formatSeconds(customSecs)
                showDropIntroEditor.toggle()
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Set custom Drop Intro duration (e.g. 1.1 or 1.2s)")
            .popover(isPresented: $showDropIntroEditor, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Custom Drop Intro (seconds)")
                        .font(.headline)
                    HStack(spacing: 6) {
                        TextField("1.1", text: $customDropDraft)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                            .focused($dropIntroFieldFocused)
                            .onChange(of: dropIntroFieldFocused) {
                                model.isEditingNote = dropIntroFieldFocused
                            }
                            .onDisappear {
                                if dropIntroFieldFocused { model.isEditingNote = false }
                            }
                            .onSubmit { applyCustomDropDraft() }
                        Text("sec")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Stepper(
                            "",
                            value: Binding(
                                get: { settings.customDropIntroSeconds },
                                set: {
                                    let rounded = (($0 * 10).rounded() / 10)
                                    settings.customDropIntroSeconds = min(max(0.1, rounded), 60.0)
                                    customDropDraft = Self.formatSeconds(settings.customDropIntroSeconds)
                                }
                            ),
                            in: 0.1...60.0,
                            step: 0.1
                        )
                        .labelsHidden()
                    }
                    HStack {
                        ForEach([1.0, 1.1, 1.2, 1.5, 2.0], id: \.self) { preset in
                            Button("\(Self.formatSeconds(preset))s") {
                                settings.customDropIntroSeconds = preset
                                customDropDraft = Self.formatSeconds(preset)
                                showDropIntroEditor = false
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    HStack {
                        Spacer()
                        Button("Save") { applyCustomDropDraft() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .keyboardShortcut(.defaultAction)
                    }
                }
                .padding(12)
                .frame(width: 260)
            }

            ForEach([1.0, 3.0, 5.0], id: \.self) { secs in
                Button("-\(Int(secs))s") {
                    model.dropIntro(seconds: secs)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(clip.trimEnd - clip.trimStart <= model.minTrim + secs)
                .help("Cut \(Int(secs))s off the start of the video")
            }

            if clip.isTrimmed {
                Button("Reset") {
                    model.recordUndo()
                    clip.trimStart = 0
                    clip.trimEnd = clip.duration
                    model.seek(to: 0)
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()

            if lossless {
                Label("Lossless · No Re-encode", systemImage: "bolt.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
                    .help("Exports in <1s via stream copy without spinning the CPU fan (crop/scale are Original)")
            } else {
                HStack(spacing: 6) {
                    Label("Re-encodes: \(reencodeReasons.joined(separator: " + "))", systemImage: "flame")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                    if settings.exportScale != .original {
                        Button("Use Lossless") {
                            settings.exportScale = .original
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Reset global Scale back to Original so trims export instantly with zero re-encode")
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func applyCustomDropDraft() {
        let normalized = customDropDraft.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)
        if let value = Double(normalized), value.isFinite, value > 0 {
            model.settings.customDropIntroSeconds = min(max(0.1, value), 60.0)
        }
        showDropIntroEditor = false
    }

    private static func formatSeconds(_ value: Double) -> String {
        if abs(value.rounded() - value) < 1e-4 {
            return String(Int(value.rounded()))
        }
        return String(format: "%.2f", value)
            .replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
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

    /// Photo2Mac-style superscript shortcut badge pinned to the top-trailing corner
    /// so buttons stay compact and never stretch horizontally.
    private func shortcutSuperscript(_ key: String, isActive: Bool) -> some View {
        ShortcutSuperscript(key: key, isActive: isActive)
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
            Label(title, systemImage: systemImage)
        }
        .buttonStyle(.bordered)
        .tint(isActive ? Color.accentColor : nil)
        .overlay(alignment: .topLeading) {
            if hasEdit {
                Circle().fill(dotColor)
                    .frame(width: 6, height: 6)
                    .offset(x: -2, y: -2)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topTrailing) {
            if let shortcut {
                shortcutSuperscript(shortcut, isActive: isActive)
                    .offset(x: 4, y: -5)
                    .allowsHitTesting(false)
            }
        }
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

            Picker("Default ⌘S mode", selection: $settings.defaultExportMode) {
                ForEach(DefaultExportMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }

            Toggle("Move replaced original to Trash", isOn: $settings.moveOriginalToTrashOnOverwrite)
                .font(.callout)

            Toggle("Remember choice (don't ask on first export)", isOn: $settings.exportSettingsConfirmed)
                .font(.callout)

            Divider()

            Toggle("Auto-play video on open", isOn: $settings.autoPlayOnOpen)
                .font(.callout)

            HStack {
                Text("Custom Drop Intro")
                    .font(.callout)
                Spacer()
                Stepper(
                    "\(String(format: "%.1f", settings.customDropIntroSeconds))s",
                    value: Binding(
                        get: { settings.customDropIntroSeconds },
                        set: { settings.customDropIntroSeconds = min(max(0.1, ($0 * 10).rounded() / 10), 60.0) }
                    ),
                    in: 0.1...60.0,
                    step: 0.1
                )
                .font(.callout.monospacedDigit())
            }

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

            Text("The original video stays untouched by default (or use Export ▾ → Overwrite Original… to replace it). Future edits saved with ⌘S update this copy automatically.")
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

/// Shared superscript shortcut badge pinned to the top-trailing corner of toolbar buttons.
struct ShortcutSuperscript: View {
    let key: String
    var isActive: Bool = false

    var body: some View {
        Text(key)
            .font(.system(size: 8, weight: .bold, design: .rounded))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(isActive ? Color.white : Color.secondary)
            .padding(.horizontal, key.count > 1 ? 3 : 2.5)
            .frame(minWidth: 12, minHeight: 12)
            .frame(height: 12)
            .background(
                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                    .fill(isActive ? Color.accentColor : Color(nsColor: .controlBackgroundColor).opacity(0.92))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                    .strokeBorder(Color.white.opacity(isActive ? 0.2 : 0.14), lineWidth: 0.5)
            )
    }
}
