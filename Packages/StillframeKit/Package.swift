// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "StillframeKit",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "StillframeCore", targets: ["StillframeCore"]),
        .library(name: "LinkProtocol", targets: ["LinkProtocol"]),
        .library(name: "LinkTransport", targets: ["LinkTransport"]),
        .library(name: "CameraKit", targets: ["CameraKit"]),
        .library(name: "ProjectStore", targets: ["ProjectStore"]),
        .library(name: "FrameCache", targets: ["FrameCache"]),
        .library(name: "Playback", targets: ["Playback"]),
    ],
    targets: [
        .target(name: "StillframeCore"),
        // Platform-neutral wire protocol shared by the Mac app and the iOS companion app.
        .target(name: "LinkProtocol"),
        // usbmuxd (macOS) + Network.framework (both) transports carrying LinkProtocol messages.
        .target(name: "LinkTransport", dependencies: ["LinkProtocol"]),
        // macOS camera sources: mock, Continuity Camera, companion app.
        .target(name: "CameraKit", dependencies: ["StillframeCore", "LinkProtocol", "LinkTransport"]),
        // Project/scene/take folders on disk, frame operations with undo inverses, journal, Trash.
        .target(name: "ProjectStore", dependencies: ["StillframeCore", "LinkProtocol"]),
        // Thumbnail and display-image decoding and caching (ImageIO).
        .target(name: "FrameCache"),
        // Frame-accurate playback clock, display-link driver and look-ahead decoding.
        .target(name: "Playback", dependencies: ["FrameCache"]),

        .testTarget(name: "LinkProtocolTests", dependencies: ["LinkProtocol"]),
        .testTarget(name: "LinkTransportTests", dependencies: ["LinkTransport"]),
        .testTarget(name: "CameraKitTests", dependencies: ["CameraKit"]),
        .testTarget(name: "ProjectStoreTests", dependencies: ["ProjectStore"]),
        .testTarget(name: "FrameCacheTests", dependencies: ["FrameCache"]),
        .testTarget(name: "PlaybackTests", dependencies: ["Playback"]),
    ]
)
