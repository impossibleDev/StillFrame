import Foundation

/// Identifies one decoded rendition of a frame file: the file's URL and `FrameRecord.contentVersion`.
///
/// The cache treats keys as exact: `(url, version)` must name one set of image bytes. ProjectStore
/// guarantees this (versions come from a take-wide counter that is never reused), so there is no
/// ordering between versions: a key whose frame has moved or been retaken is simply never asked for
/// again and ages out of the LRU.
public struct FrameImageKey: Hashable, Sendable {
    public var url: URL
    public var version: Int

    public init(url: URL, version: Int) {
        self.url = url
        self.version = version
    }
}

/// A frame file renamed without its bytes changing (renumbering after an insert or delete):
/// the images cached for `from` are valid for `FrameImageKey(url: to, version: from.version)`.
public struct FrameImageMove: Hashable, Sendable {
    public var from: FrameImageKey
    public var to: URL

    public init(from: FrameImageKey, to: URL) {
        self.from = from
        self.to = to
    }

    /// The key the images are filed under after the move.
    public var destination: FrameImageKey { FrameImageKey(url: to, version: from.version) }
}
