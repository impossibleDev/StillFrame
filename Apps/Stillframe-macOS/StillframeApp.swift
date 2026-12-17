import SwiftUI

@main
struct StillframeApp: App {
    @State private var model = CaptureModel()

    var body: some Scene {
        WindowGroup("Stillframe") {
            CaptureWindow()
                .environment(model)
                .frame(minWidth: 960, minHeight: 600)
                .preferredColorScheme(.dark)
        }
        .windowToolbarStyle(.unifiedCompact)
        .commands {
            // Standard menus (⌘W, ⌘Q, ⌘Z…) are left untouched; Stillframe adds its own menu.
            CommandMenu("Capture") {
                Button("Capture Frame") { model.capture() }
                    .keyboardShortcut(.return, modifiers: [])
                    .disabled(!model.canCapture)
                Button("Return to Live") { model.showLive() }
                    .keyboardShortcut("l", modifiers: [])
                    .disabled(model.canvasMode == .live)
                Divider()
                Button("Choose Capture Folder…") { model.chooseFolder() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                Button("Write Camera Capability Report") { model.writeCapabilityReport() }
                    .disabled(model.selectedSource?.capabilityReport == nil || model.folder == nil)
            }
        }
    }
}
