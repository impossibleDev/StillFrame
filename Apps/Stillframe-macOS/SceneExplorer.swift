import AppKit
import ProjectStore
import SwiftUI

/// The sidebar: the open project's scenes, each with its takes nested underneath.
///
/// - Clicking (or arrowing to) a take opens it; the open take is drawn with a red film icon.
/// - Double-click or Rename in the context menu edits a name inline: Return or clicking away
///   commits, Esc cancels (see KeyRouting).
/// - ⌫ while the list has focus moves the highlighted scene or take to the Trash (undoable).
/// - Scenes reorder by drag.
struct SceneExplorer: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        Group {
            if let document = model.document {
                List(selection: selection) {
                    ForEach(document.scenes) { scene in
                        DisclosureGroup(isExpanded: expanded(scene.id)) {
                            ForEach(scene.takes) { take in
                                let location = TakeLocation(sceneID: scene.id, takeID: take.id)
                                TakeRow(location: location, take: take, sceneTakeCount: scene.takes.count)
                                    .tag(ExplorerItem.take(location))
                            }
                        } label: {
                            SceneRow(scene: scene, sceneCount: document.scenes.count)
                                .tag(ExplorerItem.scene(scene.id))
                        }
                    }
                    .onMove { source, destination in model.moveScenes(from: source, to: destination) }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .task(id: document.root) { await model.reapplyExplorerSelection() }
                .environment(\.defaultMinListRowHeight, 22)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "film.stack").font(.system(size: 20, weight: .light))
                    Text("No project open").font(.system(size: 12, weight: .medium))
                    Button("Open Project…") { model.chooseProject() }.controlSize(.small)
                }
                .foregroundStyle(Theme.secondaryText)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.sidebar)
        .safeAreaInset(edge: .top, spacing: 0) { ExplorerHeader() }
        .safeAreaInset(edge: .bottom, spacing: 0) { ExplorerFooter() }
    }

    private var selection: Binding<ExplorerItem?> {
        Binding(get: { model.explorerSelection }, set: { item in
            model.selectInExplorer(item)
            if model.rename == nil { KeyRouting.focusExplorer(in: NSApp.keyWindow) }
        })
    }

    private func expanded(_ sceneID: UUID) -> Binding<Bool> {
        Binding(get: { !model.collapsedScenes.contains(sceneID) },
                set: { isExpanded in
                    if isExpanded { model.collapsedScenes.remove(sceneID) } else { model.collapsedScenes.insert(sceneID) }
                })
    }
}

// MARK: - Header / footer

/// The open scene and take, prominently.
private struct ExplorerHeader: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text((model.projectName ?? "Stillframe").uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.8)
                .foregroundStyle(Theme.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.projectRoot?.path ?? "")
            if let scene = model.currentScene, let take = model.currentTakeRecord {
                Text(scene.name)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                HStack(spacing: 6) {
                    Circle().fill(Theme.live).frame(width: 6, height: 6)
                    Text(take.name).font(.system(size: 11, weight: .medium))
                    Text("· \(model.frameCount) \(model.frameCount == 1 ? "frame" : "frames")")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(Theme.secondaryText)
                }
                .lineLimit(1)
            } else {
                Text("No take open").font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.secondaryText)
            }
        }
        .foregroundStyle(.white.opacity(0.92))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 10)
        .background(Theme.sidebar)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }
}

private struct ExplorerFooter: View {
    @Environment(WorkspaceModel.self) private var model

    var body: some View {
        HStack(spacing: 10) {
            Button { model.newScene() } label: { Image(systemName: "plus") }
                .help("New Scene (⇧⌘N)")
            Button { model.newTake() } label: { Image(systemName: "rectangle.stack.badge.plus") }
                .help("New Take in the current scene (⌥⌘N)")
            Spacer()
            if model.mirrorFolder != nil {
                Image(systemName: "externaldrive.badge.checkmark")
                    .foregroundStyle(Theme.secondaryText)
                    .help("Backup mirror: \(model.mirrorFolder ?? "")")
            }
        }
        .buttonStyle(.borderless)
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.white.opacity(0.8))
        .disabled(!model.hasDocument)
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(Theme.sidebar)
        .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }
}

// MARK: - Rows

private struct SceneRow: View {
    @Environment(WorkspaceModel.self) private var model
    let scene: SceneRecord
    let sceneCount: Int

    var body: some View {
        let item = ExplorerItem.scene(scene.id)
        let isCurrent = model.currentTake?.sceneID == scene.id
        HStack(spacing: 6) {
            Image(systemName: "film.stack")
                .font(.system(size: 11))
                .foregroundStyle(isCurrent ? .white.opacity(0.85) : Theme.secondaryText)
                .frame(width: 16)
            if model.rename?.item == item {
                RenameField()
            } else {
                Text(scene.name)
                    .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Text("\(scene.takes.count)")
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(Theme.secondaryText)
                    .help(scene.takes.count == 1 ? "1 take" : "\(scene.takes.count) takes")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture(count: 2).onEnded { model.beginRename(item) })
        .simultaneousGesture(TapGesture().onEnded { if model.rename == nil { KeyRouting.focusExplorer(in: NSApp.keyWindow) } })
        .contextMenu {
            Button("New Take") { model.newTake(in: scene.id) }
            Button("Duplicate Scene") { model.duplicate(item) }
            Button("Rename") { model.beginRename(item) }
            Divider()
            Button("Move Scene to Trash") { model.moveToTrash(item) }
                .disabled(sceneCount <= 1)
        }
    }
}

private struct TakeRow: View {
    @Environment(WorkspaceModel.self) private var model
    let location: TakeLocation
    let take: TakeRecord
    let sceneTakeCount: Int
    /// Frame files counted on disk (takes other than the open one, which uses the live count).
    @State private var countedFrames: Int?

    var body: some View {
        let item = ExplorerItem.take(location)
        let isCurrent = model.currentTake == location
        let directory = isCurrent ? nil : model.document?.directory(of: location)
        HStack(spacing: 6) {
            Image(systemName: isCurrent ? "film.fill" : "film")
                .font(.system(size: 10))
                .foregroundStyle(isCurrent ? Theme.live : Theme.secondaryText)
                .frame(width: 16)
            if model.rename?.item == item {
                RenameField()
            } else {
                Text(take.name)
                    .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if let count = isCurrent ? model.frameCount : countedFrames {
                    Text("\(count)")
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(Theme.secondaryText)
                        .help(count == 1 ? "1 frame" : "\(count) frames")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture(count: 2).onEnded { model.beginRename(item) })
        .simultaneousGesture(TapGesture().onEnded { if model.rename == nil { KeyRouting.focusExplorer(in: NSApp.keyWindow) } })
        .task(id: CountRequest(directory: directory, revision: model.explorerRevision)) {
            guard let directory else { return }
            let count = await Task.detached(priority: .utility) { TakeRow.countFrameFiles(in: directory) }.value
            if !Task.isCancelled { countedFrames = count }
        }
        .contextMenu {
            Button("Duplicate Take") { model.duplicate(item) }
            Button("Rename") { model.beginRename(item) }
            Button("New Take") { model.newTake(in: location.sceneID) }
            Divider()
            Button("Move Take to Trash") { model.moveToTrash(item) }
                .disabled(sceneTakeCount <= 1)
        }
    }

    private struct CountRequest: Hashable {
        let directory: URL?
        let revision: Int
    }

    /// `frame_NNNN.<ext>` files in a take folder: one directory listing, no metadata decoded.
    nonisolated static func countFrameFiles(in directory: URL) -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.reduce(0) { count, name in
            guard name.hasPrefix("frame_"), let dot = name.lastIndex(of: ".") else { return count }
            let number = name[name.index(name.startIndex, offsetBy: 6)..<dot]
            return !number.isEmpty && number.allSatisfy(\.isASCII) && number.allSatisfy(\.isNumber) ? count + 1 : count
        }
    }
}

/// Inline rename. Return or losing focus commits; Esc cancels (routed by KeyRouting, since the
/// field editor would otherwise treat it as "complete").
private struct RenameField: View {
    @Environment(WorkspaceModel.self) private var model
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Name", text: Binding(get: { model.rename?.draft ?? "" },
                                        set: { model.rename?.draft = $0 }))
            .textFieldStyle(.plain)
            .font(.system(size: 12))
            .focused($focused)
            .onSubmit { model.commitRename() }
            .onChange(of: focused) { _, isFocused in
                if !isFocused { model.commitRename() }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.35)))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.reference.opacity(0.7), lineWidth: 1))
            .task {
                // Focus once the row is in the window.
                try? await Task.sleep(for: .milliseconds(30))
                focused = true
            }
    }
}
