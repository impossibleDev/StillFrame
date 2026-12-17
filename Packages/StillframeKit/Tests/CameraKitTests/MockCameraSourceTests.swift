import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import CameraKit

@MainActor
final class MockCameraSourceTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() async throws {
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs.removeAll()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CameraKitTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func writePNG(width: Int, height: Int, to url: URL) throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(ctx.makeImage())
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }

    func testPatternCaptureIsDecodableHEICAtFullResolution() async throws {
        let source = MockCameraSource(folder: nil)
        try await source.start()
        XCTAssertEqual(source.connectionState, .connected(detail: "Mock"))

        let photo = try await source.capturePhoto(format: .heic)
        XCTAssertEqual(photo.format, .heic)
        XCTAssertEqual(photo.dimensions, PixelSize(width: 4032, height: 3024))

        let src = try XCTUnwrap(CGImageSourceCreateWithData(photo.data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(src) as String?, UTType.heic.identifier)
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        XCTAssertEqual(image.width, 4032)
        XCTAssertEqual(image.height, 3024)
        XCTAssertEqual(source.captureCount, 1)
        await source.stop()
        XCTAssertEqual(source.connectionState, .disconnected)
    }

    func testJPEGCaptureAndProRAWUnsupported() async throws {
        let source = MockCameraSource(folder: nil)
        try await source.start()
        let jpeg = try await source.capturePhoto(format: .jpeg)
        let src = try XCTUnwrap(CGImageSourceCreateWithData(jpeg.data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(src) as String?, UTType.jpeg.identifier)
        do {
            _ = try await source.capturePhoto(format: .proRAW)
            XCTFail("expected unsupported")
        } catch {
            XCTAssertEqual(error as? CameraError, .unsupported("proRAW stills"))
        }
        await source.stop()
    }

    func testCapabilitiesAndReport() async throws {
        let source = MockCameraSource()
        XCTAssertNil(source.capabilityReport)
        try await source.start()
        let caps = source.capabilities
        XCTAssertEqual(caps.maxPhotoDimensions, MockCameraSource.patternSize)
        XCTAssertNotNil(caps.isoRange)
        XCTAssertNotNil(caps.shutterRange)
        XCTAssertNotNil(caps.lensPositionRange)
        XCTAssertNotNil(caps.whiteBalanceTemperatureRange)
        XCTAssertNotNil(caps.exposureBiasRange)
        XCTAssertEqual(caps.lockableProperties, Set(CameraProperty.allCases))
        XCTAssertEqual(source.capabilityReport?.sourceKind, "mock")
        XCTAssertEqual(source.capabilityReport?.probes["mock.mode"], "testPattern")
        await source.stop()
    }

    func testPreviewLayerUpdates() async throws {
        let source = MockCameraSource()
        XCTAssertNil(source.previewLayer.contents)
        try await source.start()
        await waitUntil("preview frames") { source.previewFrameNumber >= 3 }
        XCTAssertNotNil(source.previewLayer.contents)
        await source.stop()
        let frame = source.previewFrameNumber
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertLessThanOrEqual(source.previewFrameNumber, frame + 1, "preview must stop with the source")
    }

    func testApplyEchoesRequestsAndRejectsOutOfRange() async throws {
        let source = MockCameraSource()
        try await source.start()
        let rejected = try await source.apply(CameraControlRequest(
            iso: 400, shutterSeconds: 1.0 / 100, lensPosition: 0.25, whiteBalanceTemperature: 4300,
            exposureBias: 99, lock: [.whiteBalance]))
        XCTAssertEqual(Set(rejected.keys), ["exposureBias"])
        XCTAssertEqual(source.settings.iso, 400)
        XCTAssertEqual(source.settings.shutterSeconds, 1.0 / 100)
        XCTAssertEqual(source.settings.lensPosition, 0.25)
        XCTAssertEqual(source.settings.whiteBalanceTemperature, 4300)
        XCTAssertEqual(source.settings.exposureBias, 0)
        XCTAssertEqual(source.settings.locked, [.iso, .shutter, .focus, .whiteBalance])

        try await source.apply(CameraControlRequest(unlock: [.focus]))
        XCTAssertFalse(source.settings.locked.contains(.focus))

        let photo = try await source.capturePhoto(format: .heic)
        XCTAssertEqual(photo.settings, source.settings, "captures record the settings in effect")
        await source.stop()
    }

    func testFailNextCaptureFailsOnce() async throws {
        let source = MockCameraSource()
        try await source.start()
        source.failNextCapture = true
        do {
            _ = try await source.capturePhoto(format: .heic)
            XCTFail("expected failure")
        } catch {
            guard case .captureFailed? = error as? CameraError else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(source.failNextCapture)
        _ = try await source.capturePhoto(format: .heic)
        await source.stop()
    }

    func testDisconnectDuringSimulatedDelayFailsCapture() async throws {
        let source = MockCameraSource()
        try await source.start()
        source.simulatedCaptureDelay = 0.5
        let capture = Task { try await source.capturePhoto(format: .heic) }
        try await Task.sleep(for: .milliseconds(100))
        source.simulateDisconnect()
        XCTAssertEqual(source.connectionState, .disconnected)
        do {
            _ = try await capture.value
            XCTFail("expected notConnected")
        } catch {
            XCTAssertEqual(error as? CameraError, .notConnected)
        }
        do {
            _ = try await source.capturePhoto(format: .heic)
            XCTFail("expected notConnected")
        } catch {
            XCTAssertEqual(error as? CameraError, .notConnected)
        }
    }

    func testSimulatedDelayIsHonoured() async throws {
        let source = MockCameraSource()
        try await source.start()
        source.simulatedCaptureDelay = 0.3
        let started = Date()
        _ = try await source.capturePhoto(format: .jpeg)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.3)
        await source.stop()
    }

    func testSimulatedDisconnectWithAutomaticReconnect() async throws {
        let source = MockCameraSource()
        try await source.start()
        source.simulateDisconnect(reconnectAfter: 0.2)
        XCTAssertEqual(source.connectionState, .reconnecting(attempt: 1))
        await waitUntil("reconnected") { source.connectionState.isConnected }
        _ = try await source.capturePhoto(format: .jpeg)
        await source.stop()
    }

    func testFolderCyclesThroughImagesInNameOrder() async throws {
        let dir = try makeTempDir()
        try writePNG(width: 300, height: 200, to: dir.appendingPathComponent("frame10.png"))
        try writePNG(width: 200, height: 100, to: dir.appendingPathComponent("frame2.png"))
        try writePNG(width: 100, height: 50, to: dir.appendingPathComponent("frame1.png"))
        try Data("not an image".utf8).write(to: dir.appendingPathComponent("notes.txt"))

        let source = MockCameraSource(folder: dir)
        try await source.start()
        XCTAssertEqual(source.capabilities.maxPhotoDimensions, PixelSize(width: 300, height: 200))
        XCTAssertEqual(source.capabilityReport?.probes["mock.imageCount"], "3")

        var sizes: [PixelSize] = []
        for _ in 0..<4 { sizes.append(try await source.capturePhoto(format: .heic).dimensions) }
        XCTAssertEqual(sizes, [PixelSize(width: 100, height: 50), PixelSize(width: 200, height: 100),
                               PixelSize(width: 300, height: 200), PixelSize(width: 100, height: 50)])
        await source.stop()
    }

    func testEmptyFolderFails() async throws {
        let dir = try makeTempDir()
        let source = MockCameraSource(folder: dir)
        do {
            try await source.start()
            XCTFail("expected failure")
        } catch {
            guard case .failed = source.connectionState else { return XCTFail("\(source.connectionState)") }
        }
    }

    func testTestPatternChangesBetweenFrames() throws {
        let size = PixelSize(width: 160, height: 120)
        let a = try XCTUnwrap(MockCameraSource.testPattern(size: size, frame: 1, date: Date()))
        let b = try XCTUnwrap(MockCameraSource.testPattern(size: size, frame: 40, date: Date()))
        XCTAssertEqual(a.width, 160)
        XCTAssertNotEqual(a.dataProvider?.data as Data?, b.dataProvider?.data as Data?)
    }
}
