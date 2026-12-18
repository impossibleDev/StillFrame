import AppKit
import ProjectStore
import SwiftUI

/// Menu bar commands. Standard menus and shortcuts (⌘W, ⌘Q, ⌘Z, ⇧⌘Z, ⌘C/⌘V, ⌘,) are left as
/// macOS defines them; undo/redo is the standard Edit menu driven by the window's UndoManager.
struct StillframeCommands: Commands {
    let model: WorkspaceModel

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("New Scene") { model.newScene() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!model.hasDocument)
            Button("New Take") { model.newTake() }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(!model.hasDocument)
            Divider()
            Button("Open Project…") { model.chooseProject() }
                .keyboardShortcut("o", modifiers: .command)
            Button("Reload from Disk") { model.reloadFromDisk() }
                .disabled(!model.hasDocument)
            Divider()
            Button("Set Backup Mirror Folder…") { model.chooseMirrorFolder() }
                .disabled(!model.hasDocument)
            Button("Clear Backup Mirror") { model.clearMirrorFolder() }
                .disabled(model.mirrorFolder == nil)
        }

        CommandMenu("Capture") {
            Button("Capture Frame") { model.capture() }
                .keyboardShortcut(.return, modifiers: [])
                .disabled(!model.canCapture)
            Button("Retake Frame") { model.retake() }
                .keyboardShortcut(.return, modifiers: .option)
                .disabled(!model.canRetake)
            Divider()
            Button("Write Camera Capability Report") { model.writeCapabilityReport() }
                .disabled(model.selectedSource?.capabilityReport == nil || !model.hasProject)
        }

        CommandMenu("Frame") {
            Button("Duplicate Frame") { model.duplicateSelected() }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(!model.canDuplicate)
            Button(model.deleteTitle) { model.deleteSelected() }
                .keyboardShortcut(.delete, modifiers: [])
                .disabled(!model.canDelete)
            Divider()
            // Navigation stays enabled at the ends (as a no-op) so the keys never fall through
            // to the strip's own key handling.
            Button("Previous Frame") { model.stepBackward() }
                .keyboardShortcut(.leftArrow, modifiers: [])
                .disabled(!model.hasProject)
            Button("Next Frame") { model.stepForward() }
                .keyboardShortcut(.rightArrow, modifiers: [])
                .disabled(!model.hasProject)
            Button("First Frame") { model.goToFirst() }
                .keyboardShortcut(.home, modifiers: [])
                .disabled(!model.hasProject)
            Button("Live") { model.showLive() }
                .keyboardShortcut(.end, modifiers: [])
        }

        CommandMenu("Playback") {
            Button(model.isPlaying ? "Pause" : "Play") { model.togglePlayback() }
                .keyboardShortcut(.space, modifiers: [])
                .disabled(!model.canPlay && !model.isPlaying)
            // Enabled only while playing, so Esc keeps its usual meaning (close a popover, cancel) otherwise.
            Button("Stop") { model.stopPlayback() }
                .keyboardShortcut(.escape, modifiers: [])
                .disabled(!model.isPlaying)
            Divider()
            Toggle("Loop Playback", isOn: model.setting(\.playback.loop))
                .disabled(!model.hasProject)
            Picker("When Playback Stops", selection: model.setting(\.playback.stopBehavior)) {
                Text("Return to Start Frame").tag(PlaybackSettings.StopBehavior.returnToStart)
                Text("Stay on Current Frame").tag(PlaybackSettings.StopBehavior.stayOnCurrent)
            }
            .disabled(!model.hasProject)
            Picker("Playing from Live", selection: model.setting(\.playback.liveStart)) {
                Text("Play Last \(model.settings.playback.liveStartFrameCount) Frames")
                    .tag(PlaybackSettings.LiveStart.lastFrames)
                Text("Play from First Frame").tag(PlaybackSettings.LiveStart.fromFirstFrame)
            }
            .disabled(!model.hasProject)
        }

        CommandGroup(before: .toolbar) {
            Button("Back to Live") { model.showLive() }
                .keyboardShortcut("l", modifiers: [])
                .disabled(model.canvasMode == .live)
            Toggle("Onion Skin", isOn: model.setting(\.onionSkin.enabled))
                .keyboardShortcut("o", modifiers: [])
                .disabled(!model.hasProject)
            Divider()
            Button("Zoom Timeline In") { model.zoomTimelineIn() }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(!model.canZoomTimelineIn)
            Button("Zoom Timeline Out") { model.zoomTimelineOut() }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(!model.canZoomTimelineOut)
            Divider()
        }
    }
}

/// App-wide key routing ahead of the menu bar:
///
/// - Bare-key shortcuts (←, →, ⌫, ↩, Space, Esc, L, O, Home, End) live in menus, and AppKit offers key
///   equivalents to the menu before the first responder. While a text view is being edited, such
///   keys are delivered straight to it instead, so typing and caret movement keep working.
/// - Esc stops playback here rather than through its (displayed) menu item, so the stop never
///   depends on the menu's enabled state being current, and Esc is left alone when not playing.
///   While a Scene Explorer rename is being typed, Esc cancels the rename.
/// - ⌫ acts on the focused area: while the Scene Explorer list has keyboard focus (and no rename is
///   being typed) it moves the highlighted scene or take to the Trash (undoable, no confirmation);
///   anywhere else it is the Frame menu's "Move Frame to Trash". Return stays Capture everywhere
///   except in a text field.
/// - "Zoom Timeline In" shows ⌘+, which on most layouts needs Shift; plain ⌘= is accepted too, as
///   in other Mac apps.
@MainActor
enum KeyRouting {
    private static var monitor: Any?
    /// What ⌘= does (the workspace's Zoom Timeline In).
    static var zoomIn: (() -> Void)?
    /// Esc: stops playback if it is running (returns false otherwise, so Esc keeps its usual
    /// meaning: close a popover, cancel a dialog).
    static var stopPlayback: (() -> Bool)?
    /// Esc while a text field has focus: cancels a Scene Explorer rename (false if none is active).
    static var cancelRename: (() -> Bool)?
    /// ⌫ while the Scene Explorer has focus: trashes its highlighted item (false if nothing is highlighted).
    static var deleteInExplorer: (() -> Bool)?

    /// True while an editable text view (e.g. a text field's field editor) has focus.
    static var isTextInputActive: Bool { editingTextView(in: NSApp.keyWindow) != nil }

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let consumed = MainActor.assumeIsolated { consume(event) }
            return consumed ? nil : event
        }
    }

    /// True if the key was handled here (it then never reaches the menu bar).
    static func consume(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers == .command, event.charactersIgnoringModifiers == "=",
           !(event.window is NSPanel), editingTextView(in: event.window) == nil, let zoomIn {
            zoomIn()
            return true
        }
        if modifiers.isEmpty, event.keyCode == 53 {
            if editingTextView(in: event.window) != nil {
                if cancelRename?() == true { return true }
            } else if stopPlayback?() == true {
                return true
            }
        }
        if modifiers.isEmpty, event.keyCode == 51, editingTextView(in: event.window) == nil,
           isExplorerFocused(in: event.window), deleteInExplorer?() == true {
            return true
        }
        guard modifiers.intersection([.command, .control]).isEmpty,
              let textView = editingTextView(in: event.window) else { return false }
        textView.keyDown(with: event)
        return true
    }

    /// Gives the Scene Explorer list keyboard focus. A click on a SwiftUI row selects it without
    /// making the list first responder (the canvas would keep focus), so the explorer calls this
    /// when the user picks a row: ⌫ then acts on the sidebar, and ↑/↓ move through it.
    static func focusExplorer(in window: NSWindow?) {
        guard let window, let list = firstTableView(in: window.contentView), window.firstResponder !== list else { return }
        window.makeFirstResponder(list)
    }

    private static func firstTableView(in view: NSView?) -> NSTableView? {
        guard let view else { return nil }
        if let table = view as? NSTableView { return table }
        for subview in view.subviews {
            if let table = firstTableView(in: subview) { return table }
        }
        return nil
    }

    /// The Scene Explorer is the window's only list (SwiftUI's List is an NSTableView subclass);
    /// the strip is an NSCollectionView and the canvas a plain NSView.
    private static func isExplorerFocused(in window: NSWindow?) -> Bool {
        guard let window, !(window is NSPanel), window.attachedSheet == nil else { return false }
        return window.firstResponder is NSTableView
    }

    /// Panels and sheets (open panel, alerts) keep standard behaviour, e.g. Return for the default button.
    private static func editingTextView(in window: NSWindow?) -> NSTextView? {
        guard let window, !(window is NSPanel), window.attachedSheet == nil,
              let textView = window.firstResponder as? NSTextView, textView.isEditable else { return nil }
        return textView
    }
}
