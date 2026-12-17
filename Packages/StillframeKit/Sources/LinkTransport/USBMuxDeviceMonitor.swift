#if os(macOS)
import Darwin
import Foundation

/// Keeps a usbmuxd "Listen" socket open and reports the attached USB devices (Wi-Fi-synced
/// "Network" devices are ignored). If usbmuxd is missing or the socket drops, the list becomes
/// empty and it retries every `retryInterval` seconds until stopped.
///
/// All state lives on `queue` (the owner's serial queue); `onChange` is called there.
final class USBMuxDeviceMonitor: @unchecked Sendable {
    private let socketPath: String
    private let queue: DispatchQueue
    private let retryInterval: TimeInterval
    private let onChange: @Sendable ([USBMuxDevice]) -> Void

    // Queue-confined state.
    private var running = false
    private var generation = 0
    private var channel: DispatchIO?
    private var decoder = USBMuxPacketDecoder()
    private var devices: [Int: USBMuxDevice] = [:]

    init(socketPath: String, queue: DispatchQueue, retryInterval: TimeInterval = 3,
         onChange: @escaping @Sendable ([USBMuxDevice]) -> Void) {
        self.socketPath = socketPath
        self.queue = queue
        self.retryInterval = retryInterval
        self.onChange = onChange
    }

    func start() {
        queue.async {
            guard !self.running else { return }
            self.running = true
            self.connect()
        }
    }

    func stop() {
        queue.async {
            self.running = false
            self.disconnect(retry: false)
        }
    }

    // MARK: Queue-confined

    private func connect() {
        guard running, channel == nil else { return }
        generation += 1
        let gen = generation
        let fd: Int32
        do {
            fd = try USBMuxSocket.connect(path: socketPath)
            do {
                try USBMuxSocket.writeAll(fd, USBMux.encodePacket(tag: 1, plist: USBMux.listenRequest()))
            } catch {
                Darwin.close(fd)
                throw error
            }
        } catch {
            scheduleRetry()
            return
        }
        let ch = DispatchIO(type: .stream, fileDescriptor: fd, queue: queue) { _ in Darwin.close(fd) }
        ch.setLimit(lowWater: 1)
        channel = ch
        decoder = USBMuxPacketDecoder()
        ch.read(offset: 0, length: Int.max, queue: queue) { [weak self] done, data, _ in
            guard let self, gen == self.generation else { return }
            if let data, !data.isEmpty {
                do {
                    for packet in try self.decoder.append(data.asData) { self.handle(packet) }
                } catch {
                    self.disconnect(retry: true)
                    return
                }
            }
            if done { self.disconnect(retry: true) }
        }
    }

    private func handle(_ packet: USBMuxPacket) {
        switch packet.message {
        case .result(let code):
            if code != 0 { disconnect(retry: true) }   // Listen refused; try again later
        case .attached(let device):
            guard device.isUSB else { return }
            devices[device.deviceID] = device
            publish()
        case .detached(let deviceID):
            if devices.removeValue(forKey: deviceID) != nil { publish() }
        case .other:
            break
        }
    }

    private func publish() {
        onChange(devices.values.sorted { $0.deviceID < $1.deviceID })
    }

    private func disconnect(retry: Bool) {
        generation += 1   // ignore any late callbacks from the old channel
        channel?.close(flags: .stop)
        channel = nil
        if !devices.isEmpty {
            devices = [:]
            publish()
        }
        if retry { scheduleRetry() }
    }

    private func scheduleRetry() {
        guard running else { return }
        queue.asyncAfter(deadline: .now() + retryInterval) { [weak self] in
            self?.connect()
        }
    }
}
#endif
