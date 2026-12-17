import Foundation
import LinkProtocol
import XCTest
@testable import ProjectStore

@MainActor
final class PerformanceTests: XCTestCase {
    func testOperationsOn2000FrameTakeAreFast() throws {
        let env = TestEnv()
        defer { env.cleanup() }
        let dir = try env.makeTakeDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let png = TestImages.data(seed: 1)
        for i in 1...2000 {
            // Same tiny image + a unique trailing byte pattern; ImageIO still reads the header.
            var data = png
            data.append(contentsOf: withUnsafeBytes(of: UInt32(i).bigEndian, Array.init))
            try data.write(to: dir.appendingPathComponent(FrameNaming.canonicalName(position: i, ext: "png")))
        }

        var start = Date()
        let store = try env.open(dir)
        let openTime = Date().timeIntervalSince(start)
        XCTAssertEqual(store.frames.count, 2000)
        _ = try env.open(dir)   // index now exists: the usual open path

        var timings: [(String, TimeInterval)] = [("open + rebuild index", openTime)]
        func time(_ name: String, _ body: () throws -> Void) rethrows {
            let t0 = Date()
            try body()
            timings.append((name, Date().timeIntervalSince(t0)))
        }

        try time("append capture") { try store.apply(.capture(TestImages.incoming(seed: 5000))) }
        var inverse: FrameOperation?
        try time("insert capture at 1000") { inverse = try store.apply(.capture(TestImages.incoming(seed: 5001), at: 1000)).inverse }
        try time("undo insert (to Trash)") { _ = try store.apply(inverse!) }
        try time("insert capture at 0") { try store.apply(.capture(TestImages.incoming(seed: 5002), at: 0)) }
        try time("duplicate at 500") { inverse = try store.apply(.duplicate(at: 500)).inverse }
        try time("undo duplicate") { _ = try store.apply(inverse!) }
        try time("delete 3 at 10/20/30") { inverse = try store.apply(.delete(at: IndexSet([10, 20, 30]))).inverse }
        try time("undo delete (restore)") { _ = try store.apply(inverse!) }
        try time("retake at 1500") { inverse = try store.apply(.retake(at: 1500, with: TestImages.incoming(seed: 5003))).inverse }
        try time("undo retake") { _ = try store.apply(inverse!) }
        start = Date()
        try store.reload()
        timings.append(("reload", Date().timeIntervalSince(start)))

        for (name, seconds) in timings {
            print(String(format: "[ProjectStore perf] %-26@ %7.1f ms", name as NSString, seconds * 1000))
        }
        for (name, seconds) in timings.dropFirst() {
            XCTAssertLessThan(seconds, 1.0, "\(name) took \(seconds)s")
        }
        XCTAssertEqual(store.frames.count, 2002)
        assertConsistent(store)
    }
}
