import AppKit
import CameraKit
import FrameCache
import ProjectStore
import SwiftUI

/// The window: Scene Explorer sidebar, and the workspace (canvas, transport, strip) as detail.
///
/// Room is left for later milestones: the M5 inspector attaches to the detail column with
/// `.inspector(isPresented:)` (its toggle goes in the trailing toolbar group), and the Scene /
/// Sequence view switcher goes in the toolbar's `.principal` slot.
struct WorkspaceWindow: View {
    @Environment(WorkspaceModel.self) private var model
    @Environment(\.undoManager) private var undoManager
    @State private var columnVisibility = NavigationSplitViewVisibility.all

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SceneExplorer()
                .navigationSplitViewColumnWidth(min: 190, ideal: 230, max: 360)
        } detail: {
            WorkspaceDetail()
                .toolbar {
                    ToolbarItem(placement: .navigation) { SourcePicker() }
                    ToolbarItem(placement: .primaryAction) {
                        if let source = model.selectedSource { ConnectionChip(state: source.connectionState) }
                    }
                }
        }
        .navigationTitle(model.projectName ?? "Stillframe")
        .navigationSubtitle(model.currentTitle)
        .onAppear {
            model.undoManager = undoManager
            model.startSelected()
            #if DEBUG
            PlaybackBenchmark.startIfRequested(model: model)
            #endif
        }
        .onChange(of: undoManager) { _, newValue in model.undoManager = newValue }
    }
}

private struct WorkspaceDetail: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            CameraCanvas()
            Divider().overlay(Theme.hairline)
            TransportBar()
            Divider().overlay(Theme.hairline)
            if model.hasProject {
                FrameStrip()
            } else {
                NoProjectStrip()
            }
        }
        .background(Theme.chrome)
    }
}

enum Theme {
    static let chrome = Color(nsColor: NSColor(calibratedWhite: 0.11, alpha: 1))
    static let strip = Color(nsColor: NSColor(calibratedWhite: 0.085, alpha: 1))
    static let sidebar = Color(nsColor: NSColor(calibratedWhite: 0.095, alpha: 1))
    static let canvas = Color(nsColor: NSColor(calibratedWhite: 0.06, alpha: 1))
    static let hairline = Color.white.opacity(0.08)
    static let live = Color(nsColor: nsLive)
    static let reference = Color(nsColor: nsReference)
    static let playing = Color(nsColor: nsPlaying)
    static let secondaryText = Color.white.opacity(0.55)

    static let nsLive = NSColor(srgbRed: 0.94, green: 0.27, blue: 0.27, alpha: 1)
    static let nsReference = NSColor(srgbRed: 0.35, green: 0.62, blue: 1.0, alpha: 1)
    static let nsPlaying = NSColor(srgbRed: 0.30, green: 0.82, blue: 0.47, alpha: 1)
}

func frameNumberString(_ index: Int) -> String { String(format: "%04d", index + 1) }

// MARK: - Canvas

private struct CameraCanvas: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        ZStack {
            // The selected source's preview layer stays hosted while a frame is shown, so returning
            // to live is instant.
            CanvasRepresentable(model: model, previewLayer: model.selectedSource?.previewLayer, content: content)
            if model.canvasMode == .live, model.selectedSource?.connectionState.isConnected != true {
                DisconnectedPlaceholder()
            }
        }
        .overlay(alignment: .topLeading) { ModeBadge().padding(14) }
        .overlay(alignment: .top) { ReconciliationBanner().padding(.top, 14) }
        .overlay(alignment: .bottom) { StatusToast().padding(.bottom, 16) }
        .clipped()
    }

    private var content: CanvasContent {
        let mode: CanvasContent.Mode = switch model.canvasMode {
        case .live: .live
        case .frame(let index): model.key(at: index).map(CanvasContent.Mode.frame) ?? .live
        case .playback: .playback
        }
        return CanvasContent(mode: mode, onion: model.onionFrames, frameAspect: model.frameAspect,
                             displayGeneration: model.displayGeneration)
    }
}

private struct ModeBadge: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 7, height: 7)
            switch model.canvasMode {
            case .live: BadgeLabel(text: "LIVE")
            case .frame(let index): BadgeLabel(text: "FRAME \(frameNumberString(index))")
            case .playback: PlayingLabel()
            }
            if model.selection.frames.count > 1, model.canvasMode != .playback {
                Text("\(model.selection.frames.count) selected")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.secondaryText)
            }
            if case .frame = model.canvasMode {
                Button("Back to Live") { model.showLive() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.secondaryText)
                    .help("Return to the live preview (L)")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.black.opacity(0.55), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(0.35), lineWidth: 1))
        .foregroundStyle(.white)
    }

    private var color: Color {
        switch model.canvasMode {
        case .live: Theme.live
        case .frame: Theme.reference
        case .playback: Theme.playing
        }
    }
}

private struct BadgeLabel: View {
    let text: String

    var body: some View {
        Text(text).font(.system(size: 11, weight: .semibold).monospacedDigit()).tracking(1.2)
    }
}

/// "PLAYING 0007 / 0120 · 12 fps". The only view that reads the playing index, so each new
/// frame re-renders just this label.
private struct PlayingLabel: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        let index = model.playback.currentIndex ?? model.playback.startIndex ?? 0
        BadgeLabel(text: "PLAYING \(frameNumberString(index)) / \(String(format: "%04d", model.frameCount)) · "
                   + "\(fpsString(model.settings.playback.fps)) fps")
    }
}

func fpsString(_ fps: Double) -> String {
    fps.rounded() == fps ? String(Int(fps)) : String(format: "%.2f", fps)
}

private struct DisconnectedPlaceholder: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "camera.metering.unknown")
                .font(.system(size: 34, weight: .light))
            Text(title).font(.system(size: 15, weight: .medium))
            Text("Open Stillframe Camera on your iPhone and connect it by USB, or choose another source in the toolbar.")
                .font(.system(size: 12))
                .foregroundStyle(Theme.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
        }
        .foregroundStyle(.white.opacity(0.85))
    }

    private var title: String {
        switch model.selectedSource?.connectionState {
        case .connecting?: "Connecting…"
        case .reconnecting(let n)?: "Reconnecting (attempt \(n))…"
        case .failed(let reason)?: reason
        default: "No camera connected"
        }
    }
}

private struct StatusToast: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        if let message = model.message {
            Label(message.text, systemImage: message.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(.black.opacity(0.7), in: Capsule())
                .foregroundStyle(message.isError ? Color.orange : .white)
                .id(message.id)
                .transition(.opacity)
                .task(id: message.id) {
                    try? await Task.sleep(for: .seconds(message.isError ? 6 : 3))
                    if model.message?.id == message.id { model.message = nil }
                }
        }
    }
}

/// Non-blocking notice after opening a project or take whose folders disagreed with their
/// metadata, or whose previous session did not end normally.
private struct ReconciliationBanner: View {
    @Environment(WorkspaceModel.self) private var model
    @State private var expanded = false

    var body: some View {
        let project = model.projectNotice
        let take = model.reconciliationNotice
        if project != nil || take != nil {
            let lines = (project.map(Self.lines) ?? []) + (take.map(Self.lines) ?? [])
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: Self.icon(project: project))
                        .foregroundStyle(.yellow)
                    Text(Self.title(project: project, take: take))
                        .font(.system(size: 12, weight: .semibold))
                    Spacer(minLength: 12)
                    if !lines.isEmpty {
                        Button(expanded ? "Hide Details" : "Details") { expanded.toggle() }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Theme.secondaryText)
                    }
                    Button {
                        model.projectNotice = nil
                        model.reconciliationNotice = nil
                    } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Theme.secondaryText)
                        .help("Dismiss")
                }
                let summary = [project.map(Self.summary), take.map(Self.summary)].compactMap { $0 }.filter { !$0.isEmpty }
                Text(summary.joined(separator: " · "))
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if expanded {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(lines, id: \.self) { line in
                                Text(line).font(.system(size: 11).monospacedDigit())
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 160)
                }
            }
            .padding(12)
            .frame(width: 460)
            .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.hairline))
            .foregroundStyle(.white)
            .transition(.opacity)
        }
    }

    static func icon(project: ProjectReconciliationReport?) -> String {
        if project?.openElsewhere == true { return "exclamationmark.triangle" }
        if project?.previousSessionCrashed == true { return "exclamationmark.arrow.circlepath" }
        return "wrench.and.screwdriver"
    }

    static func title(project: ProjectReconciliationReport?, take: ReconciliationReport?) -> String {
        if project?.openElsewhere == true { return "This project is open in another Stillframe session" }
        if project?.previousSessionCrashed == true { return "Stillframe didn’t quit normally last time" }
        if project != nil { return "The project folder was repaired when it was opened" }
        return "The take folder was repaired when it was opened"
    }

    private static func count(_ n: Int, _ one: String, _ many: String) -> String { n == 1 ? "1 \(one)" : "\(n) \(many)" }

    static func summary(_ report: ProjectReconciliationReport) -> String {
        var parts: [String] = []
        if report.openElsewhere {
            parts.append("changes made in both places can conflict; close the other session before continuing")
        }
        if report.previousSessionCrashed { parts.append("the project was checked against the files on disk") }
        if !report.adoptedScenes.isEmpty, !report.builtNewIndex {
            parts.append(count(report.adoptedScenes.count, "scene folder", "scene folders") + " found with no entry (added)")
        }
        if !report.adoptedTakes.isEmpty, !report.builtNewIndex {
            parts.append(count(report.adoptedTakes.count, "take folder", "take folders") + " found with no entry (added)")
        }
        if !report.missingScenes.isEmpty {
            parts.append(count(report.missingScenes.count, "scene is", "scenes are") + " missing on disk (dropped)")
        }
        if !report.missingTakes.isEmpty {
            parts.append(count(report.missingTakes.count, "take is", "takes are") + " missing on disk (dropped)")
        }
        if !report.corruptFilesRebuilt.isEmpty {
            parts.append(count(report.corruptFilesRebuilt.count, "unreadable metadata file", "unreadable metadata files")
                         + " set aside and rebuilt")
        }
        if report.recoveredJournal { parts.append("an interrupted scene or take operation was completed or rolled back") }
        return parts.joined(separator: " · ")
    }

    static func lines(_ report: ProjectReconciliationReport) -> [String] {
        // A first-time index adopts every folder by design; listing them would be noise.
        (report.builtNewIndex ? [] : report.adoptedScenes.sorted().map { "+ \($0)  scene adopted from disk" })
            + (report.builtNewIndex ? [] : report.adoptedTakes.sorted().map { "+ \($0)  take adopted from disk" })
            + report.missingScenes.sorted().map { "− \($0)  scene missing, dropped" }
            + report.missingTakes.sorted().map { "− \($0)  take missing, dropped" }
            + report.corruptFilesRebuilt.sorted().map { "! \($0)  unreadable, set aside and rebuilt" }
            + (report.recoveredJournal ? ["Recovered an interrupted project operation from the journal"] : [])
    }

    static func summary(_ report: ReconciliationReport) -> String {
        var parts: [String] = []
        if !report.addedFromDisk.isEmpty {
            parts.append(count(report.addedFromDisk.count, "file found with no entry", "files found with no entry") + " (added)")
        }
        if !report.missingOnDisk.isEmpty {
            parts.append(count(report.missingOnDisk.count, "entry whose file is gone", "entries whose files are gone") + " (dropped)")
        }
        if !report.renamed.isEmpty {
            parts.append(count(report.renamed.count, "file renamed", "files renamed") + " to close numbering gaps")
        }
        if report.recoveredJournal { parts.append("an interrupted operation was completed or rolled back") }
        if !report.recoveredFiles.isEmpty {
            parts.append(count(report.recoveredFiles.count, "interrupted capture recovered", "interrupted captures recovered"))
        }
        if report.indexWasUnreadable { parts.append("take.json was unreadable and was rebuilt from the files") }
        return parts.joined(separator: " · ")
    }

    static func lines(_ report: ReconciliationReport) -> [String] {
        report.addedFromDisk.sorted().map { "+ \($0)  added from disk" }
            + report.missingOnDisk.sorted().map { "− \($0)  missing, dropped" }
            + report.renamed.sorted { $0.key < $1.key }.map { "\($0.key) → \($0.value)" }
            + report.recoveredFiles.sorted().map { "+ \($0)  recovered from an interrupted capture" }
            + (report.recoveredJournal ? ["Recovered an interrupted operation from the journal"] : [])
    }
}

// MARK: - Transport / info bar

private struct TransportBar: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        HStack(spacing: 14) {
            leading.frame(maxWidth: .infinity, alignment: .leading)
            PlaybackControls()
                .fixedSize()
                .disabled(!model.hasProject)
            trailing.frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .background(Theme.chrome)
    }

    private var leading: some View {
        HStack(spacing: 14) {
            Button { model.chooseProject() } label: {
                Label(model.projectRoot?.lastPathComponent ?? "Open Project…", systemImage: "folder")
                    .lineLimit(1)
            }
            .buttonStyle(.borderless)
            .help(model.projectRoot?.path ?? "Choose a project folder (⌘O)")

            if model.hasProject {
                Text("\(model.currentScene?.name ?? "") › \(model.currentTakeRecord?.name ?? "") · "
                     + "\(model.frameCount) \(model.frameCount == 1 ? "frame" : "frames")")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
                SelectionInfo()
            }
        }
    }

    private var trailing: some View {
        HStack(spacing: 14) {
            HStack(spacing: 2) {
                Button { model.zoomTimelineOut() } label: { Image(systemName: "minus.magnifyingglass") }
                    .disabled(!model.canZoomTimelineOut)
                    .help("Zoom Timeline Out (⌘−)")
                Button { model.zoomTimelineIn() } label: { Image(systemName: "plus.magnifyingglass") }
                    .disabled(!model.canZoomTimelineIn)
                    .help("Zoom Timeline In (⌘+)")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Theme.secondaryText)
            .disabled(!model.hasProject)

            Button { model.capture() } label: {
                HStack(spacing: 8) {
                    if model.isCapturing { ProgressView().controlSize(.small) }
                    else { Circle().fill(Theme.live).frame(width: 9, height: 9) }
                    Text("Capture").font(.system(size: 13, weight: .semibold))
                    Text("↩").font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                }
                .padding(.horizontal, 12).padding(.vertical, 4)
            }
            .buttonStyle(.bordered)
            .disabled(!model.canCapture)
            .help(model.hasProject ? "Capture a frame (↩)" : "Open a project first")
        }
    }
}

// MARK: - Playback controls

extension WorkspaceModel {
    /// A binding to one of the take's settings (changes are saved shortly after).
    func setting<Value>(_ keyPath: WritableKeyPath<TakeSettings, Value>) -> Binding<Value> {
        Binding(get: { self.settings[keyPath: keyPath] },
                set: { value in self.updateSettings { $0[keyPath: keyPath] = value } })
    }
}

/// Play/pause, frame rate, loop, stop behaviour, onion skin.
private struct PlaybackControls: View {
    @Environment(WorkspaceModel.self) private var model
    @State private var showsOnionPopover = false

    var body: some View {
        HStack(spacing: 12) {
            Button { model.togglePlayback() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 13))
                    .frame(width: 18, height: 18)
                    .foregroundStyle(model.isPlaying ? Theme.playing : .white.opacity(0.9))
            }
            .buttonStyle(.borderless)
            .disabled(!model.canPlay)
            .help(model.isPlaying ? "Pause (Space)" : "Play from the selected frame (Space)")

            FrameRateField()

            Button { model.updateSettings { $0.playback.loop.toggle() } } label: {
                Image(systemName: "repeat")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(model.settings.playback.loop ? Theme.playing : Theme.secondaryText)
            }
            .buttonStyle(.borderless)
            .help(model.settings.playback.loop ? "Loop is on" : "Loop is off")

            StopBehaviorMenu()

            Divider().frame(height: 16).overlay(Theme.hairline)

            HStack(spacing: 3) {
                Button { model.toggleOnionSkin() } label: {
                    Image(systemName: "square.stack.3d.down.right")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(model.settings.onionSkin.enabled ? Theme.reference : Theme.secondaryText)
                }
                .buttonStyle(.borderless)
                .help(model.settings.onionSkin.enabled ? "Onion skin is on (O)" : "Onion skin is off (O)")
                Button { showsOnionPopover.toggle() } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(Theme.secondaryText)
                        .frame(width: 10, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Onion skin options")
                .popover(isPresented: $showsOnionPopover, arrowEdge: .bottom) {
                    OnionSkinPopover().environment(model)
                }
            }
        }
    }
}

private struct FrameRateField: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        HStack(spacing: 3) {
            TextField("fps", value: model.setting(\.playback.fps), format: .number.precision(.fractionLength(0...2)))
                .textFieldStyle(.plain)
                .multilineTextAlignment(.trailing)
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .frame(width: 26)
                .onSubmit { NSApp.keyWindow?.makeFirstResponder(nil) }
            Text("fps")
                .font(.system(size: 11))
                .foregroundStyle(Theme.secondaryText)
            Stepper("Frame rate", value: model.setting(\.playback.fps), in: PlaybackSettings.fpsRange, step: 1)
                .labelsHidden()
                .controlSize(.mini)
        }
        .padding(.leading, 6).padding(.trailing, 2).padding(.vertical, 2)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
        .help("Playback frame rate (1–60 fps)")
    }
}

private struct StopBehaviorMenu: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        let playback = model.settings.playback
        Menu {
            Picker("When Playback Stops", selection: model.setting(\.playback.stopBehavior)) {
                Text("Return to Start Frame").tag(PlaybackSettings.StopBehavior.returnToStart)
                Text("Stay on Current Frame").tag(PlaybackSettings.StopBehavior.stayOnCurrent)
            }
            .pickerStyle(.inline)
            Picker("Playing from Live", selection: model.setting(\.playback.liveStart)) {
                Text("Play Last \(playback.liveStartFrameCount) Frames").tag(PlaybackSettings.LiveStart.lastFrames)
                Text("Play from First Frame").tag(PlaybackSettings.LiveStart.fromFirstFrame)
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: playback.stopBehavior == .returnToStart ? "arrow.uturn.backward" : "arrow.right.to.line")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.secondaryText)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(playback.stopBehavior == .returnToStart
              ? "When playback stops: return to the start frame" : "When playback stops: stay on the current frame")
    }
}

private struct OnionSkinPopover: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        let onion = model.settings.onionSkin
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: model.setting(\.onionSkin.enabled)) {
                Text("Onion Skin").font(.system(size: 12, weight: .semibold))
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    label("Frames before")
                    countStepper(\.onionSkin.framesBefore, value: onion.framesBefore)
                }
                GridRow {
                    label("Frames after")
                    countStepper(\.onionSkin.framesAfter, value: onion.framesAfter)
                }
                GridRow {
                    label("Opacity")
                    percentSlider(\.onionSkin.opacity, value: onion.opacity)
                }
                GridRow {
                    label("Falloff")
                    percentSlider(\.onionSkin.falloff, value: onion.falloff)
                }
            }
            .disabled(!onion.enabled)

            OpacityRamp(onion: onion)
                .opacity(onion.enabled ? 1 : 0.4)

            Text("Frames after are shown over a selected frame only. Hidden during playback.")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 260)
    }

    private func label(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(.secondary).gridColumnAlignment(.leading)
    }

    private func countStepper(_ keyPath: WritableKeyPath<TakeSettings, Int>, value: Int) -> some View {
        HStack(spacing: 6) {
            Text("\(value)").font(.system(size: 11, weight: .medium).monospacedDigit()).frame(width: 18, alignment: .trailing)
            Stepper("", value: model.setting(keyPath), in: OnionSkinSettings.frameCountRange)
                .labelsHidden()
                .controlSize(.small)
        }
    }

    private func percentSlider(_ keyPath: WritableKeyPath<TakeSettings, Double>, value: Double) -> some View {
        HStack(spacing: 6) {
            Slider(value: model.setting(keyPath), in: 0...1)
                .controlSize(.small)
                .frame(width: 120)
            Text("\(Int((value * 100).rounded()))%")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .frame(width: 34, alignment: .trailing)
        }
    }
}

/// The opacity of each onion frame, nearest in the middle: before on the left, after on the right.
private struct OpacityRamp: View {
    let onion: OnionSkinSettings

    var body: some View {
        HStack(alignment: .bottom, spacing: 3) {
            ForEach(Array(stride(from: onion.framesBefore, through: 1, by: -1)), id: \.self) { k in
                bar(onion.opacity(atDistance: k), color: Theme.reference)
            }
            RoundedRectangle(cornerRadius: 1.5).fill(.white.opacity(0.9)).frame(width: 8, height: 22)
            ForEach(Array(stride(from: 1, through: max(onion.framesAfter, 0), by: 1)), id: \.self) { k in
                bar(onion.opacity(atDistance: k), color: Theme.playing)
            }
        }
        .frame(height: 22, alignment: .bottom)
        .frame(maxWidth: .infinity)
    }

    private func bar(_ opacity: Double, color: Color) -> some View {
        RoundedRectangle(cornerRadius: 1.5)
            .fill(color.opacity(max(opacity, 0.04)))
            .frame(width: 8, height: max(2, 22 * opacity))
    }
}

/// "frame_0007.heic · 4032×3024 · 3.1 MB" for the shown frame.
private struct SelectionInfo: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        if case .frame(let index) = model.canvasMode, let record = model.record(at: index), let key = model.key(at: index) {
            Text(describe(record, url: key.url))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.white.opacity(0.8))
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func describe(_ record: FrameRecord, url: URL) -> String {
        var parts = [record.fileName]
        if let dimensions = record.dimensions { parts.append(dimensions.description) }
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
        }
        return parts.joined(separator: " · ")
    }
}

private struct NoProjectStrip: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "film.stack").font(.system(size: 18, weight: .light))
            VStack(alignment: .leading, spacing: 2) {
                Text("No project open").font(.system(size: 12, weight: .semibold))
                Text("Choose a folder for this film. Its scenes and takes are kept inside it.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondaryText)
            }
            Button("Open Project…") { model.chooseProject() }
                .controlSize(.small)
        }
        .foregroundStyle(.white.opacity(0.85))
        .frame(maxWidth: .infinity)
        .frame(height: StripMetrics.stripHeight(thumbnailHeight: model.stripThumbnailHeight))
        .background(Theme.strip)
    }
}

// MARK: - Toolbar

private struct SourcePicker: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        Menu {
            ForEach(model.sources, id: \.id) { source in
                Button { model.select(source) } label: {
                    Label(source.displayName, systemImage: icon(for: source.kind))
                }
            }
        } label: {
            Label(model.selectedSource?.displayName ?? "No Camera", systemImage: icon(for: model.selectedSource?.kind))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Camera source")
    }

    private func icon(for kind: CameraSourceKind?) -> String {
        switch kind {
        case .companion?: "iphone"
        case .continuity?: "iphone.and.arrow.forward"
        case .mock?: "photo.stack"
        case nil: "camera"
        }
    }
}

struct ConnectionChip: View {
    let state: CameraConnectionState

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.system(size: 11, weight: .medium))
        }
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(Color.white.opacity(0.06), in: Capsule())
        .help("Camera connection")
    }

    private var text: String {
        switch state {
        case .connected(let detail): "Connected · \(detail)"
        case .connecting: "Connecting…"
        case .reconnecting: "Reconnecting…"
        case .disconnected: "Disconnected"
        case .failed: "Connection failed"
        }
    }

    private var color: Color {
        switch state {
        case .connected: .green
        case .connecting, .reconnecting: .yellow
        case .disconnected: .gray
        case .failed: .red
        }
    }
}
