import Foundation
import LinkProtocol

// Public contract of LinkTransport. Concrete types implementing it:
//   - `LinkServer`   (iOS + macOS): NWListener on `linkTCPPort`, advertises Bonjour
//                    `linkBonjourServiceType` with peer-to-peer enabled. Yields `LinkConnection`s.
//   - `LinkBrowser`  (macOS): discovers cameras over USB (usbmuxd) AND Bonjour, merges them
//                    (USB preferred for the same device), and opens connections.
// Encoding/decoding lives in LinkProtocol (`LinkCodec`, `LinkFrameDecoder`).

public enum LinkTransportKind: String, Codable, Sendable { case usb, network }

public enum LinkConnectionState: Sendable, Equatable {
    case connecting
    case ready
    case failed(String)
    case closed
}

/// A bidirectional, message-framed connection to the other app.
public protocol LinkConnection: AnyObject, Sendable {
    var id: UUID { get }
    var transport: LinkTransportKind { get }
    /// Human-readable remote name (device name, or Bonjour service name).
    var remoteName: String { get }
    /// Decoded incoming messages, in order. Finishes when the connection closes or fails.
    var messages: AsyncStream<LinkMessage> { get }
    /// State changes. Finishes after `.closed` or `.failed`.
    var states: AsyncStream<LinkConnectionState> { get }
    func start()
    /// Completes once the bytes are handed to the OS (provides backpressure for photo/video data).
    func send(_ message: LinkMessage) async throws
    func close()
}

/// A camera reachable from the Mac.
public struct DiscoveredCamera: Sendable, Hashable, Identifiable {
    /// Stable per device+transport, e.g. "usb:<udid>" or "net:<service name>".
    public var id: String
    public var name: String
    public var transport: LinkTransportKind
    public init(id: String, name: String, transport: LinkTransportKind) {
        self.id = id; self.name = name; self.transport = transport
    }
}

public enum LinkTransportError: Error, Sendable, Equatable {
    case notConnected
    case usbmuxUnavailable(String)
    case usbmuxRefused(code: Int)
    case frameTooLarge(Int)
    case malformedFrame(String)
    case io(String)
}
