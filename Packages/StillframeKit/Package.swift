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
    ],
    targets: [
        .target(name: "StillframeCore"),
        // Platform-neutral wire protocol shared by the Mac app and the iOS companion app.
        .target(name: "LinkProtocol"),
        // usbmuxd (macOS) + Network.framework (both) transports carrying LinkProtocol messages.
        .target(name: "LinkTransport", dependencies: ["LinkProtocol"]),
        // macOS camera sources: mock, Continuity Camera, companion app.
        .target(name: "CameraKit", dependencies: ["StillframeCore", "LinkProtocol", "LinkTransport"]),

        .testTarget(name: "LinkProtocolTests", dependencies: ["LinkProtocol"]),
        .testTarget(name: "LinkTransportTests", dependencies: ["LinkTransport"]),
        .testTarget(name: "CameraKitTests", dependencies: ["CameraKit"]),
    ]
)
