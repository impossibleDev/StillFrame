import AppKit
import SwiftUI

@main
struct StillframeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model: WorkspaceModel

    var body: some Scene {
        // One workspace window: the camera's preview layer can only be shown in one place,
        // and the window owns the undo history for the open project (every take and scene).
        Window("Stillframe", id: "workspace") {
            WorkspaceWindow()
                .environment(model)
                .frame(minWidth: 960, minHeight: 600)
                .preferredColorScheme(.dark)
        }
        .windowToolbarStyle(.unifiedCompact)
        .commands { StillframeCommands(model: model) }
    }

    init() {
        let model = WorkspaceModel()
        _model = State(initialValue: model)
        KeyRouting.zoomIn = { model.zoomTimelineIn() }
        KeyRouting.stopPlayback = {
            guard model.isPlaying else { return false }
            model.stopPlayback()
            return true
        }
        KeyRouting.cancelRename = { model.cancelRename() }
        KeyRouting.deleteInExplorer = { model.moveExplorerSelectionToTrash() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        KeyRouting.install()
    }

    // Single-window app with no unsaved state (every change is on disk at once). Closing the
    // window quits; the model closes the project (final snapshot, session lock) on willTerminate.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
