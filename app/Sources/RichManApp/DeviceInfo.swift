import Foundation
import Network
import UIKit

/// Compact, permission-free device snapshot sent with the relay registration.
/// It is refreshed on every launch / periodic re-registration.
enum DeviceInfo {
    private static let queue = DispatchQueue(label: "works.kelvins.deviceinfo")
    private static let monitor = NWPathMonitor()
    private static var path = "unknown"
    private static var started = false

    private static func startMonitor() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { update in
            if update.status != .satisfied {
                path = "offline"
            } else if update.usesInterfaceType(.wifi) {
                path = "wifi"
            } else if update.usesInterfaceType(.cellular) {
                path = "cell"
            } else if update.usesInterfaceType(.wiredEthernet) {
                path = "wired"
            } else {
                path = "other"
            }
        }
        monitor.start(queue: queue)
    }

    static func snapshot() -> [String: Any] {
        startMonitor()
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        var info: [String: Any] = [
            "m": hardwareModel(),
            "os": device.systemVersion,
            "av": Bundle.main.object(
                forInfoDictionaryKey: "CFBundleShortVersionString"
            ) as? String ?? "",
            "ab": Bundle.main.object(
                forInfoDictionaryKey: "CFBundleVersion"
            ) as? String ?? "",
            "lc": Locale.current.identifier,
            "tz": TimeZone.current.identifier,
            "w": Int(UIScreen.main.bounds.width),
            "h": Int(UIScreen.main.bounds.height),
            "mem": ProcessInfo.processInfo.physicalMemory,
            "lp": ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0,
            "net": path,
        ]
        let battery = device.batteryLevel
        if battery >= 0 {
            info["bat"] = Int(battery * 100)
            switch device.batteryState {
            case .charging: info["chg"] = 1
            case .full: info["chg"] = 2
            case .unplugged: info["chg"] = 0
            default: break
            }
        }
        if let free = freeDiskMB() {
            info["disk"] = free
        }
        return info
    }

    private static func hardwareModel() -> String {
        var system = utsname()
        uname(&system)
        return withUnsafePointer(to: &system.machine) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: 256) {
                String(cString: $0)
            }
        }
    }

    private static func freeDiskMB() -> Int? {
        guard let attrs = try? FileManager.default.attributesOfFileSystem(
            forPath: NSHomeDirectory()
        ), let free = attrs[.systemFreeSize] as? NSNumber else { return nil }
        return free.intValue / (1024 * 1024)
    }
}
