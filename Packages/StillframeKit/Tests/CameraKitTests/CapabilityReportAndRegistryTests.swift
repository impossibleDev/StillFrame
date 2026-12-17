import AVFoundation
import Foundation
import XCTest
@testable import CameraKit

final class CapabilityReportWriterTests: XCTestCase {
    private func sampleReport() -> CapabilityReport {
        CapabilityReport(
            sourceKind: "companion", deviceName: "Test iPhone", deviceModel: "iPhone12,1", osVersion: "iOS 27.0",
            generatedAt: Date(timeIntervalSince1970: 1_797_000_000), // whole seconds: ISO 8601 has no fraction
            capabilities: CameraCapabilities(
                maxPhotoDimensions: PixelSize(width: 4032, height: 3024),
                supportedPhotoDimensions: [PixelSize(width: 4032, height: 3024)],
                supportedStillFormats: [.heic, .jpeg], isoRange: ControlRange(min: 32, max: 3072),
                lockableProperties: [.iso, .focus]),
            probes: ["isExposureModeSupported(.custom)": "true", "a/b": "slash"])
    }

    func testWriteReadRoundTrip() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let report = sampleReport()
        try CapabilityReportWriter.write(report, toProject: root)
        let url = root.appendingPathComponent(".stillframe/camera-capabilities.json")
        XCTAssertEqual(CapabilityReportWriter.fileURL(forProject: root).standardizedFileURL, url.standardizedFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        let read = try CapabilityReportWriter.read(fromProject: root)
        XCTAssertEqual(read, report)

        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("\"generatedAt\" : \"2026-12-11T"), text)
        XCTAssertTrue(text.contains("\"a/b\""), "slashes are not escaped")
        // Sorted keys: "capabilities" comes before "deviceModel", which comes before "sourceKind".
        let c = try XCTUnwrap(text.range(of: "\"capabilities\"")), d = try XCTUnwrap(text.range(of: "\"deviceModel\"")),
            s = try XCTUnwrap(text.range(of: "\"sourceKind\""))
        XCTAssertLessThan(c.lowerBound, d.lowerBound)
        XCTAssertLessThan(d.lowerBound, s.lowerBound)

        // Overwrite is atomic and leaves nothing else behind.
        var second = report
        second.deviceName = "Second"
        try CapabilityReportWriter.write(second, toProject: root)
        XCTAssertEqual(try CapabilityReportWriter.read(fromProject: root).deviceName, "Second")
        let files = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(".stillframe").path)
        XCTAssertEqual(files, ["camera-capabilities.json"])
    }

    @MainActor
    func testMockReportWrites() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = MockCameraSource()
        try await source.start()
        let report = try XCTUnwrap(source.capabilityReport)
        try CapabilityReportWriter.write(report, toProject: root)
        XCTAssertEqual(try CapabilityReportWriter.read(fromProject: root).capabilities, report.capabilities)
        await source.stop()
    }
}

@MainActor
final class ContinuityAndRegistryTests: XCTestCase {
    func testDeviceTypes() {
        let types = ContinuityCameraSource.deviceTypes(includeBuiltIn: false)
        XCTAssertTrue(types.contains(.continuityCamera))
        XCTAssertTrue(types.contains(.external))
        // Searched even without the flag: without the Info.plist opt-in a Continuity Camera reports this type.
        XCTAssertTrue(types.contains(.builtInWideAngleCamera))
    }

    func testContinuityRequiresConnection() async throws {
        let source = ContinuityCameraSource(uniqueID: "missing-device", name: "Nobody's iPhone")
        XCTAssertEqual(source.id, "continuity:missing-device")
        XCTAssertEqual(source.kind, .continuity)
        XCTAssertTrue(source.previewLayer is AVCaptureVideoPreviewLayer)
        XCTAssertEqual((source.previewLayer as? AVCaptureVideoPreviewLayer)?.videoGravity, .resizeAspect)
        do {
            _ = try await source.capturePhoto(format: .heic)
            XCTFail("expected notConnected")
        } catch {
            XCTAssertEqual(error as? CameraError, .notConnected)
        }
        do {
            try await source.apply(CameraControlRequest(iso: 100))
            XCTFail("expected notConnected")
        } catch {
            XCTAssertEqual(error as? CameraError, .notConnected)
        }
    }

    func testRegistryAlwaysListsMock() {
        let registry = CameraSourceRegistry()
        XCTAssertEqual(registry.sources.count, 1)
        XCTAssertTrue(registry.sources.first === registry.mock)
        XCTAssertTrue(registry.source(withID: registry.mock.id) === registry.mock)
    }
}
