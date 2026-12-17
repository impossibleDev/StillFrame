import AppKit
import SwiftUI

/// Menu bar commands. Standard menus and shortcuts (⌘W, ⌘Q, ⌘Z, ⇧⌘Z, ⌘C/⌘V, ⌘,) are left as
/// macOS defines them; undo/redo is the standard Edit menu driven by the window's UndoManager.
struct StillframeCommands: Commands {
    let model: WorkspaceModel

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Open Project…") { model.chooseProject() }
                .keyboardShortcut("o", modifiers: .command)
            Button("Reload Take from Disk") { model.reloadTake() }
                .disabled(!model.hasProject)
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

        CommandGroup(before: .toolbar) {
            Button("Back to Live") { model.showLive() }
                .keyboardShortcut("l", modifiers: [])
                .disabled(model.canvasMode == .live)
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
/// - Bare-key shortcuts (←, →, ⌫, ↩, L, Home, End) live in menus, and AppKit offers key
///   equivalents to the menu before the first responder. While a text view is being edited, such
///   keys are delivered straight to it instead, so typing and caret movement keep working.
/// - "Zoom Timeline In" shows ⌘+, which on most layouts needs Shift; plain ⌘= is accepted too, as
///   in other Mac apps.
@MainActor
enum KeyRouting {
    private static var monitor: Any?
    /// What ⌘= does (the workspace's Zoom Timeline In).
    static var zoomIn: (() -> Void)?

    /// True while an editable text view (e.g. a text field's field editor) has focus.
    static var isTextInputActive: Bool { editingTextView(in: NSApp.keyWindow) != nil }

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let consumed = MainActor.assumeIsolated { () -> Bool in
                let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
                if modifiers == .command, event.charactersIgnoringModifiers == "=",
                   !(event.window is NSPanel), editingTextView(in: event.window) == nil, let zoomIn {
                    zoomIn()
                    return true
                }
                guard modifiers.intersection([.command, .control]).isEmpty,
                      let textView = editingTextView(in: event.window) else { return false }
                textView.keyDown(with: event)
                return true
            }
            return consumed ? nil : event
        }
    }

    /// Panels and sheets (open panel, alerts) keep standard behaviour, e.g. Return for the default button.
    private static func editingTextView(in window: NSWindow?) -> NSTextView? {
        guard let window, !(window is NSPanel), window.attachedSheet == nil,
              let textView = window.firstResponder as? NSTextView, textView.isEditable else { return nil }
        return textView
    }
}
