//
//  VideoClipperApp.swift
//  VideoClipper
//

import AppKit
import SwiftUI

@main
struct VideoClipperApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            MainView(model: model)
                .frame(minWidth: 720, minHeight: 520)
                .preferredColorScheme(.dark)
        }
        .commands {
            AppCommands(model: model)
        }
    }
}

struct AppCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .undoRedo) {
            // While a note field has focus, ⌘Z belongs to the text system —
            // forward to the responder chain instead of the edit history.
            Button("Undo") {
                if model.isEditingNote {
                    NSApp.sendAction(Selector(("undo:")), to: nil, from: nil)
                } else {
                    model.undo()
                }
            }
            .keyboardShortcut("z")
            .disabled(!model.isEditingNote && !model.canUndo)
            Button("Redo") {
                if model.isEditingNote {
                    NSApp.sendAction(Selector(("redo:")), to: nil, from: nil)
                } else {
                    model.redo()
                }
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(!model.isEditingNote && !model.canRedo)
        }

        CommandGroup(replacing: .newItem) {
            Button("Open Videos…") { model.openFiles() }
                .keyboardShortcut("o")
        }

        CommandGroup(replacing: .saveItem) {
            Button(model.selectedClip != nil ? "Close Clip" : "Close Window") {
                model.closeSelectedClip()
            }
            .keyboardShortcut("w")
            Button("Reopen Closed Clip") { model.reopenClosedClip() }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(!model.canReopenClosedClip)
            Divider()
            Button("Export") { model.exportSelected() }
                .keyboardShortcut("s")
                .disabled(model.selectedClip == nil)
            Button("Export As…") { model.exportSelected(chooseDestination: true) }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(model.selectedClip == nil)
            Button("Overwrite Original…") { model.requestOverwriteOriginal() }
                .disabled(model.selectedClip.map { !model.canOverwriteOriginal($0) } ?? true)
            Divider()
            Button("Save Frame as PNG") { model.saveCurrentFramePNG() }
                .keyboardShortcut("e")
                .disabled(model.selectedClip?.isLoaded != true)
            Button("Save Cropped Frame as PNG") { model.saveCurrentFramePNG(applyCrop: true) }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(model.selectedClip?.isLoaded != true)
            Button("Copy Frame PNG") { model.copyCurrentFramePNG() }
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled(model.selectedClip?.isLoaded != true)
        }

        CommandMenu("Clip") {
            Button("Rotate 90° Clockwise") { model.rotate() }
                .keyboardShortcut("r")
                .disabled(model.selectedClip == nil)
            Button("Rotate 90° (Quick Key)") { model.rotate() }
                .keyboardShortcut("r", modifiers: [])
                .disabled(model.selectedClip == nil || model.isEditingNote)
            Button("Trim Tool") { model.toggleTool(.trim) }
                .keyboardShortcut("t", modifiers: [])
                .disabled(model.selectedClip == nil || model.isEditingNote)
            Button("Crop Tool") { model.toggleTool(.crop) }
                .keyboardShortcut("c", modifiers: [])
                .disabled(model.selectedClip == nil || model.isEditingNote)
            Button("Scale Tool") { model.toggleTool(.scale) }
                .keyboardShortcut("s", modifiers: [])
                .disabled(model.selectedClip == nil || model.isEditingNote)
            Button("Timeline Tool") { model.toggleTool(.timeline) }
                .keyboardShortcut("l", modifiers: [])
                .disabled(model.selectedClip?.isLoaded != true || model.isEditingNote)
            Button("Split Segment at Playhead") { model.splitSelectedLayerAtPlayhead() }
                .keyboardShortcut("x", modifiers: [])
                .disabled(model.selectedClip?.isLoaded != true || model.activeTool != .timeline || model.isEditingNote || model.isFramingSegment)
            Button("Mark Tool") { model.toggleTool(.marker) }
                .keyboardShortcut("k", modifiers: [])
                .disabled(model.selectedClip?.isLoaded != true || !model.settings.showAdvancedTools || model.isEditingNote)
            Button(model.selectedClip?.isMuted == true ? "Unmute Preview" : "Mute Preview") { model.toggleMute() }
                .keyboardShortcut("m", modifiers: .option)
                .disabled(model.selectedClip == nil)
            if !model.settings.showAdvancedTools {
                Button(model.selectedClip?.isMuted == true ? "Unmute Preview (Quick Key)" : "Mute Preview (Quick Key)") { model.toggleMute() }
                    .keyboardShortcut("m", modifiers: [])
                    .disabled(model.selectedClip == nil || model.isEditingNote)
            }
            if model.activeTool == .crop {
                Divider()
                Button("Apply Crop") { model.applyCropAndExit() }
                    .keyboardShortcut(.return, modifiers: [])
                    .disabled(model.isEditingNote)
                Button("Cancel Crop") { model.cancelCropAndExit() }
                    .keyboardShortcut(.escape, modifiers: [])
                    .disabled(model.isEditingNote)
            } else if model.activeTool == .scale {
                Divider()
                Button("Done Scaling") { model.toggleTool(.scale) }
                    .keyboardShortcut(.return, modifiers: [])
                    .disabled(model.isEditingNote)
                Button("Close Scale") { model.toggleTool(.scale) }
                    .keyboardShortcut(.escape, modifiers: [])
                    .disabled(model.isEditingNote)
            }
            Divider()
            Button("Set Trim In") { model.setTrimIn() }
                .keyboardShortcut("i", modifiers: [])
                .disabled(model.selectedClip == nil || model.isEditingNote || model.activeTool == .timeline)
            Button("Set Trim Out") { model.setTrimOut() }
                .keyboardShortcut("o", modifiers: [])
                .disabled(model.selectedClip == nil || model.isEditingNote || model.activeTool == .timeline)
            if model.settings.showAdvancedTools {
                Divider()
                Button("Mark Frame") { model.toggleMarker() }
                    .keyboardShortcut("m", modifiers: [])
                    .disabled(model.selectedClip == nil || model.isEditingNote || model.activeTool == .timeline)
                Button("Edit Marker Note") { model.editNoteAtPlayhead() }
                    .keyboardShortcut(.return, modifiers: [])
                    .disabled(model.selectedClip == nil || model.isEditingNote || model.activeTool == .timeline)
                Button(model.activeTool == .timeline ? "Delete Layer" : "Delete Selected Stroke") {
                    if model.activeTool == .timeline {
                        model.deleteSelectedLayer()
                    } else {
                        model.deleteSelectedStroke()
                    }
                }
                .keyboardShortcut(.delete, modifiers: [])
                .disabled(model.isEditingNote || (model.activeTool == .timeline
                    ? model.selectedLayerID == nil
                    : model.selectedStrokeID == nil))
                Button("Previous Marker") { model.jumpToMarker(offset: -1) }
                    .keyboardShortcut(.leftArrow, modifiers: .option)
                    .disabled(model.selectedClip == nil || model.isEditingNote || model.activeTool == .timeline)
                Button("Next Marker") { model.jumpToMarker(offset: 1) }
                    .keyboardShortcut(.rightArrow, modifiers: .option)
                    .disabled(model.selectedClip == nil || model.isEditingNote || model.activeTool == .timeline)
            }
            Divider()
            Button("Previous Clip") { model.selectNeighbor(offset: -1) }
                .keyboardShortcut(.leftArrow, modifiers: .command)
            Button("Next Clip") { model.selectNeighbor(offset: 1) }
                .keyboardShortcut(.rightArrow, modifiers: .command)
            Divider()
            Button("Move to Trash") {
                if model.isEditingNote {
                    NSApp.sendAction(#selector(NSResponder.deleteToBeginningOfLine(_:)), to: nil, from: nil)
                } else {
                    model.trashSelectedClip()
                }
            }
            .keyboardShortcut(.delete, modifiers: .command)
            .disabled(!model.isEditingNote && model.selectedClip == nil)
            Button("Remove from Bin") { model.selectedClip.map { model.remove($0) } }
                .disabled(model.selectedClip == nil)
        }

        CommandMenu("Playback") {
            Button(model.isPlaying ? "Pause" : "Play") { model.togglePlay() }
                .keyboardShortcut(.space, modifiers: [])
                .disabled(model.selectedClip == nil || model.isEditingNote)
            Button("Step Backward") { model.stepFrame(by: -1) }
                .keyboardShortcut(.leftArrow, modifiers: [])
                .disabled(model.selectedClip == nil || model.isEditingNote)
            Button("Step Forward") { model.stepFrame(by: 1) }
                .keyboardShortcut(.rightArrow, modifiers: [])
                .disabled(model.selectedClip == nil || model.isEditingNote)
        }
    }
}
