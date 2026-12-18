import Foundation
import XCTest
@testable import ProjectStore

/// A temp project folder + Trash bookkeeping for one test. Call `cleanup()` in a `defer`.
@MainActor
final class ProjectEnv {
    let container: URL
    let root: URL
    private(set) var documents: [ProjectDocument] = []
    /// Trash URLs of documents that were dropped (crash and lock tests).
    var extraTrashed: [URL] = []
    private var extraFolders: [URL] = []

    init(name: String = "MyFilm") throws {
        container = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProjectDocumentTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        root = container.appendingPathComponent(name, isDirectory: true)
    }

    /// Opens (or creates) the project; the document is kept alive until cleanup.
    func open() throws -> ProjectDocument {
        let document = try ProjectDocument(root: root)
        documents.append(document)
        return document
    }

    /// Opens without keeping the document (it can be dropped to simulate a crash).
    func openUnretained() throws -> ProjectDocument {
        try ProjectDocument(root: root)
    }

    /// Records a document's Trash items before it is dropped.
    func absorb(_ document: ProjectDocument) {
        extraTrashed += document.allTrashed
    }

    func makeFolder(_ name: String) throws -> URL {
        let url = container.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func remember(folder: URL) { extraFolders.append(folder) }

    var trashed: [URL] { documents.flatMap(\.allTrashed) + extraTrashed }

    func cleanup() {
        for document in documents { document.close() }
        let fm = FileManager.default
        for url in Set(trashed) where fm.fileExists(atPath: url.path) {
            do {
                try fm.removeItem(at: url)
            } catch {
                XCTFail("could not remove test item from the Trash: \(url.path): \(error)")
            }
        }
        for folder in extraFolders { try? fm.removeItem(at: folder) }
        try? fm.removeItem(at: container)
    }

    // MARK: Paths

    func url(_ relative: String) -> URL { root.appendingPathComponent(relative) }

    func sceneFolder(_ document: ProjectDocument, _ index: Int) -> URL {
        document.sceneURL(document.scenes[index].folderName)
    }
}

@MainActor
extension XCTestCase {
    func location(_ document: ProjectDocument, scene: Int, take: Int = 0) -> TakeLocation {
        let s = document.scenes[scene]
        return TakeLocation(sceneID: s.id, takeID: s.takes[take].id)
    }

    /// Captures `count` frames into a take.
    func populate(_ document: ProjectDocument, _ location: TakeLocation, count: Int, seedBase: Int = 1) throws {
        let store = try document.takeStore(for: location)
        try populate(store, count: count, seedBase: seedBase)
    }

    /// Frame bytes of a take, read from its folder (via a fresh TakeStore).
    func bytes(_ document: ProjectDocument, _ location: TakeLocation, file: StaticString = #filePath, line: UInt = #line) throws -> [Data] {
        let store = try document.takeStore(for: location)
        return frameBytes(store, file: file, line: line)
    }

    /// Disk and memory agree for the whole project: folders, scene.json and project.json match the
    /// records, ids are unique, every scene has a take, and no journal or temp item is left.
    func assertProjectConsistent(_ document: ProjectDocument, file: StaticString = #filePath, line: UInt = #line) {
        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(atPath: document.journalURL.path), "journal left behind", file: file, line: line)
        func assertNoTemps(_ folder: URL) {
            let leftovers = FS.names(in: folder).filter { $0.hasPrefix(".sf-") }
            XCTAssertTrue(leftovers.isEmpty, "temp items in \(folder.lastPathComponent): \(leftovers)", file: file, line: line)
        }
        assertNoTemps(document.root)
        assertNoTemps(document.scenesURL)
        assertNoTemps(document.metaURL)

        XCTAssertFalse(document.scenes.isEmpty, "a project has a scene", file: file, line: line)
        XCTAssertEqual(Set(FS.subfolders(of: document.scenesURL)), Set(document.scenes.map(\.folderName)),
                       "scene folders", file: file, line: line)
        let sceneIDs = document.scenes.map(\.id)
        XCTAssertEqual(Set(sceneIDs).count, sceneIDs.count, "unique scene ids", file: file, line: line)
        let takeIDs = document.scenes.flatMap { $0.takes.map(\.id) }
        XCTAssertEqual(Set(takeIDs).count, takeIDs.count, "unique take ids", file: file, line: line)

        for scene in document.scenes {
            assertNoTemps(document.sceneURL(scene.folderName))
            assertNoTemps(document.takesURL(scene.folderName))
            XCTAssertFalse(scene.takes.isEmpty, "\(scene.name) has a take", file: file, line: line)
            XCTAssertEqual(Set(FS.subfolders(of: document.takesURL(scene.folderName))), Set(scene.takes.map(\.folderName)),
                           "take folders of \(scene.name)", file: file, line: line)
            guard let data = try? Data(contentsOf: document.sceneFileURL(scene.folderName)),
                  let stored = try? ProjectCoding.decoder().decode(SceneFile.self, from: data) else {
                XCTFail("scene.json of \(scene.folderName) unreadable", file: file, line: line)
                continue
            }
            XCTAssertEqual(stored, SceneFile(record: scene), "scene.json of \(scene.folderName)", file: file, line: line)
        }

        guard let data = try? Data(contentsOf: document.projectFileURL),
              let project = try? ProjectCoding.decoder().decode(ProjectFile.self, from: data) else {
            XCTFail("project.json unreadable", file: file, line: line)
            return
        }
        XCTAssertEqual(project.id, document.id, file: file, line: line)
        XCTAssertEqual(project.sceneOrder, sceneIDs, "project.json sceneOrder", file: file, line: line)
        XCTAssertTrue(ProjectDocument.isValid(document.current, in: document.scenes), "current is valid", file: file, line: line)
    }

    /// Report ignoring the session flags (crash tests keep documents alive).
    func isCleanIgnoringSession(_ report: ProjectReconciliationReport) -> Bool {
        var r = report
        r.previousSessionCrashed = false
        r.openElsewhere = false
        return r.isClean
    }
}
