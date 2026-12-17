import Foundation
import UIKit
import LinkProtocol

/// Identity and health of this phone, as reported to the Mac.
struct DeviceIdentity: Sendable, Hashable {
    /// `UIDevice.name`. Since iOS 16 this is the generic "iPhone" unless the app holds the
    /// user-assigned-device-name entitlement (not available to free accounts).
    var name: String
    /// Hardware identifier, e.g. "iPhone12,1".
    var model: String
    /// e.g. "iOS 17.5.1".
    var osVersion: String
    var appVersion: String

    /// Human-readable model, e.g. "iPhone 15 Pro", falling back to the hardware identifier.
    var marketingName: String { DeviceInfo.marketingName(for: model) ?? model }

    @MainActor static func current() -> DeviceIdentity {
        let device = UIDevice.current
        return DeviceIdentity(
            name: device.name,
            model: DeviceInfo.hardwareModel,
            osVersion: "\(device.systemName) \(device.systemVersion)",
            appVersion: DeviceInfo.appVersion
        )
    }
}

enum DeviceInfo {
    /// `utsname.machine`, e.g. "iPhone16,1". On the simulator, the simulated model.
    static var hardwareModel: String {
        #if targetEnvironment(simulator)
        return ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? "Simulator"
        #else
        var info = utsname()
        uname(&info)
        var machine = info.machine
        let capacity = MemoryLayout.size(ofValue: machine)
        return withUnsafePointer(to: &machine) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
        }
        #endif
    }

    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "0"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        return "\(short) (\(build))"
    }

    /// Only the models this project cares about, plus their neighbours. Unknown ids return nil.
    static func marketingName(for id: String) -> String? {
        let names: [String: String] = [
            "iPhone12,1": "iPhone 11", "iPhone12,3": "iPhone 11 Pro", "iPhone12,5": "iPhone 11 Pro Max",
            "iPhone12,8": "iPhone SE (2nd generation)",
            "iPhone13,1": "iPhone 12 mini", "iPhone13,2": "iPhone 12",
            "iPhone13,3": "iPhone 12 Pro", "iPhone13,4": "iPhone 12 Pro Max",
            "iPhone14,4": "iPhone 13 mini", "iPhone14,5": "iPhone 13",
            "iPhone14,2": "iPhone 13 Pro", "iPhone14,3": "iPhone 13 Pro Max",
            "iPhone14,6": "iPhone SE (3rd generation)",
            "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus",
            "iPhone15,2": "iPhone 14 Pro", "iPhone15,3": "iPhone 14 Pro Max",
            "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus",
            "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max",
            "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus",
            "iPhone17,1": "iPhone 16 Pro", "iPhone17,2": "iPhone 16 Pro Max",
        ]
        return names[id]
    }

    @MainActor static func status() -> DeviceStatus {
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        let level = device.batteryLevel
        let charging = device.batteryState == .charging || device.batteryState == .full
        return DeviceStatus(
            batteryLevel: level < 0 ? nil : Double(level),
            isCharging: charging,
            thermal: ThermalLevel(ProcessInfo.processInfo.thermalState)
        )
    }
}

extension ThermalLevel {
    init(_ state: ProcessInfo.ThermalState) {
        switch state {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .serious
        }
    }
}
