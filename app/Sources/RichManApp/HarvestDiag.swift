import Foundation
import UIKit

/// Tells the operator why a source came back empty: which account plist keys
/// exist, which Uber containers are installed, and what their files are called.
enum HarvestDiag {
    static func lines() -> [String] {
        var out: [String] = []

        let apple = "/private/var/mobile/Library/Preferences/MobileMeAccounts.plist"
        if let data = try? Data(contentsOf: URL(fileURLWithPath: apple)),
           let root = try? PropertyListSerialization.propertyList(
               from: data, options: [], format: nil
           ) as? [String: Any] {
            let keys = root.keys.sorted().prefix(5).joined(separator: ",")
            let accounts = (root["Accounts"] as? [Any])?.count ?? -1
            out.append("appdiag apple:keys=\(keys) n=\(accounts)")
        } else {
            out.append("appdiag apple:missing")
        }

        let device = UIDevice.current.name
        if !device.isEmpty {
            out.append("apple-device: \(device)")
        }

        var uber: [String] = []
        var sample: [String] = []
        for root in [
            "/private/var/mobile/Containers/Data/Application",
            "/private/var/mobile/Containers/Shared/AppGroup",
        ] {
            guard let entries = try? FileManager.default.contentsOfDirectory(
                atPath: root
            ) else { continue }
            for entry in entries {
                let meta = root + "/" + entry
                    + "/.com.apple.mobile_container_manager.metadata.plist"
                guard let data = try? Data(
                    contentsOf: URL(fileURLWithPath: meta)
                ), let plist = try? PropertyListSerialization.propertyList(
                    from: data, options: [], format: nil
                ) as? [String: Any],
                      let bundle = plist["MCMMetadataIdentifier"] as? String
                else { continue }
                let lower = bundle.lowercased()
                if lower.contains("uber") {
                    uber.append(bundle)
                    let prefs = root + "/" + entry
                        + "/Library/Preferences"
                    if let names = try? FileManager.default
                        .contentsOfDirectory(atPath: prefs) {
                        sample.append(
                            contentsOf: names.prefix(3).map {
                                "\(bundle):\($0)"
                            }
                        )
                    }
                }
            }
        }
        out.append(
            "appdiag uber=" + (uber.isEmpty ? "none" : uber.prefix(3)
                .joined(separator: ","))
        )
        if !sample.isEmpty {
            out.append("appdiag files=" + sample.prefix(4)
                .joined(separator: ","))
        }
        return out.map { String($0.prefix(190)) }
    }
}
