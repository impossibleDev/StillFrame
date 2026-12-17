import Dispatch

public enum MemoryPressureLevel: Sendable, Equatable {
    case warning
    case critical
}

/// Owns a dispatch memory-pressure source on the main queue; cancelled when released.
final class MemoryPressureMonitor: Sendable {
    private let source: DispatchSourceMemoryPressure

    init(handler: @escaping @MainActor @Sendable (MemoryPressureLevel) -> Void) {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        self.source = source
        source.setEventHandler { [weak source] in
            guard let event = source?.data else { return }
            let level: MemoryPressureLevel
            if event.contains(.critical) {
                level = .critical
            } else if event.contains(.warning) {
                level = .warning
            } else {
                return
            }
            MainActor.assumeIsolated { handler(level) }
        }
        source.activate()
    }

    deinit {
        source.cancel()
    }
}
