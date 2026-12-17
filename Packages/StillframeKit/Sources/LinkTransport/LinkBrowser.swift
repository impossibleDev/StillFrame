#if os(macOS)
import Foundation
import Network
import LinkProtocol

/// Finds companion-app cameras from the Mac, over USB (usbmuxd) and Bonjour (Wi-Fi and
/// peer-to-peer), and opens connections to them.
///
/// The same phone can appear twice, once per transport, with ids `"usb:<serial>"` and
/// `"net:<service name>"`; USB entries are listed first. USB entries are named
/// "iPhone (USB) …<last 4 of serial>" because usbmuxd does not report the device name: the
/// `Hello` message supplies the real name after connecting.
///
/// Each read of `cameras` returns a new stream that immediately yields the current list and then
/// the full list on every change. Streams finish on `stop()` (or when the browser is released);
/// after a restart, read `cameras` again.
/// Without usbmuxd (or without access to it) only Bonjour cameras are listed.
public final class LinkBrowser: @unchecked Sendable {
    private let port: UInt16
    private let usbmuxSocketPath: String
    private let enableBonjour: Bool
    private let queue = DispatchQueue(label: "stillframe.link.browser")

    private let lock = NSLock()
    private var running = false
    private var browser: NWBrowser?
    private var monitor: USBMuxDeviceMonitor?
    private var usbDevices: [USBMuxDevice] = []
    /// Bonjour service name -> endpoint (interface-agnostic, so Network picks the best path).
    private var services: [String: NWEndpoint] = [:]
    private var subscribers: [UUID: AsyncStream<[DiscoveredCamera]>.Continuation] = [:]

    public convenience init() {
        self.init(port: linkTCPPort, usbmuxSocketPath: USBMux.defaultSocketPath, enableBonjour: true)
    }

    /// Test seam: the device port to tunnel to, the usbmuxd socket, and whether to browse Bonjour.
    init(port: UInt16, usbmuxSocketPath: String, enableBonjour: Bool) {
        self.port = port
        self.usbmuxSocketPath = usbmuxSocketPath
        self.enableBonjour = enableBonjour
    }

    deinit {
        browser?.cancel()
        monitor?.stop()
        subscribers.values.forEach { $0.finish() }
    }

    public var cameras: AsyncStream<[DiscoveredCamera]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [DiscoveredCamera].self, bufferingPolicy: .bufferingNewest(1))
        let key = UUID()
        lock.withLock {
            subscribers[key] = continuation
            continuation.yield(currentListLocked())
        }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { _ = self.subscribers.removeValue(forKey: key) }
        }
        return stream
    }

    public func start() {
        let created: (NWBrowser?, USBMuxDeviceMonitor)? = lock.withLock {
            guard !running else { return nil }
            running = true
            let m = USBMuxDeviceMonitor(socketPath: usbmuxSocketPath, queue: queue) { [weak self] devices in
                self?.usbDevicesChanged(devices)
            }
            monitor = m
            let b = enableBonjour ? makeBrowser() : nil
            browser = b
            return (b, m)
        }
        guard let (b, m) = created else { return }
        m.start()
        b?.start(queue: queue)
    }

    public func stop() {
        let (b, m, subs): (NWBrowser?, USBMuxDeviceMonitor?, [AsyncStream<[DiscoveredCamera]>.Continuation]) = lock.withLock {
            running = false
            defer {
                browser = nil
                monitor = nil
                usbDevices = []
                services = [:]
                subscribers = [:]
            }
            return (browser, monitor, Array(subscribers.values))
        }
        b?.cancel()
        m?.stop()
        // Finish outside the lock: onTermination re-enters it.
        for s in subs {
            s.yield([])
            s.finish()
        }
    }

    public func connect(to camera: DiscoveredCamera) -> any LinkConnection {
        switch camera.transport {
        case .usb:
            let serial = Self.stripPrefix(camera.id, "usb:")
            let deviceID = lock.withLock { usbDevices.first { $0.serial == serial }?.deviceID }
            return USBLinkConnection(deviceID: deviceID, port: port, remoteName: camera.name, socketPath: usbmuxSocketPath)
        case .network:
            let name = Self.stripPrefix(camera.id, "net:")
            let endpoint = lock.withLock { services[name] }
                ?? .service(name: name, type: linkBonjourServiceType, domain: "local.", interface: nil)
            return NWLinkConnection(endpoint: endpoint, remoteName: camera.name, transport: .network)
        }
    }

    // MARK: Private

    /// Must be called with `lock` held.
    private func makeBrowser() -> NWBrowser {
        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: linkBonjourServiceType, domain: nil), using: parameters)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            self?.servicesChanged(results)
        }
        b.stateUpdateHandler = { [weak self, weak b] state in
            guard let self, let b, case .failed = state else { return }
            self.restartBrowser(after: b)
        }
        return b
    }

    private func restartBrowser(after failed: NWBrowser) {
        failed.cancel()
        let shouldRestart = lock.withLock { () -> Bool in
            guard running, browser === failed else { return false }
            browser = nil
            services = [:]
            publishLocked()
            return true
        }
        guard shouldRestart else { return }
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            let b: NWBrowser? = self.lock.withLock {
                guard self.running, self.browser == nil else { return nil }
                let b = self.makeBrowser()
                self.browser = b
                return b
            }
            b?.start(queue: self.queue)
        }
    }

    private func servicesChanged(_ results: Set<NWBrowser.Result>) {
        var found: [String: NWEndpoint] = [:]
        for result in results {
            // One result per interface (Wi-Fi, AWDL...); keep one entry per service name.
            if case let .service(name, type, domain, _) = result.endpoint, found[name] == nil {
                found[name] = .service(name: name, type: type, domain: domain, interface: nil)
            }
        }
        lock.withLock {
            guard running, found != services else { return }
            services = found
            publishLocked()
        }
    }

    private func usbDevicesChanged(_ devices: [USBMuxDevice]) {
        lock.withLock {
            guard running else { return }
            // One entry per serial (the latest DeviceID wins).
            var bySerial: [String: USBMuxDevice] = [:]
            for d in devices { bySerial[d.serial] = d }
            usbDevices = bySerial.values.sorted { $0.serial < $1.serial }
            publishLocked()
        }
    }

    private func publishLocked() {
        let list = currentListLocked()
        for s in subscribers.values { s.yield(list) }
    }

    private func currentListLocked() -> [DiscoveredCamera] {
        let usb = usbDevices.map {
            DiscoveredCamera(id: "usb:\($0.serial)", name: "iPhone (USB) …\($0.serial.suffix(4))", transport: .usb)
        }
        let net = services.keys.sorted().map {
            DiscoveredCamera(id: "net:\($0)", name: $0, transport: .network)
        }
        return usb + net
    }

    private static func stripPrefix(_ s: String, _ prefix: String) -> String {
        s.hasPrefix(prefix) ? String(s.dropFirst(prefix.count)) : s
    }
}
#endif
