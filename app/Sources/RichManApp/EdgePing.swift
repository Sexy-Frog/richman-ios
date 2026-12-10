import Foundation
import CoreTelephony
import RichManCore

/// One plain HTTPS call that does not go through Tor.
///
/// Everything else in the app is routed through the onion, which deliberately
/// hides the client address from the server. This call answers the ordinary
/// public edge instead, so the address any web request would reveal reaches
/// the operator dashboard where it can be turned into a city. The payload
/// itself carries no position: it is the device snapshot the app already
/// sends at registration plus the resolver and carrier the OS reports.
enum EdgePing {
    private static let endpoint = URL(
        string: "https://kelvins.works/richman/v1/edge"
    )!
    private static let stampKey = "rm.edgeSentAt"
    private static let minimumInterval: TimeInterval = 30 * 60

    static func sendIfDue(
        uid: String, name: String, sign: (Data) throws -> Data
    ) {
        guard !uid.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        let last = UserDefaults.standard.double(forKey: stampKey)
        if last > 0, now - last < minimumInterval { return }
        // Stamp first: a failure must not turn into a retry loop.
        UserDefaults.standard.set(now, forKey: stampKey)

        let ts = Int(now)
        let message = Data("richman-edge-v1\n\(uid)\n\(ts)".utf8)
        guard let signature = try? sign(message) else { return }

        var device = DeviceInfo.snapshot()
        device["n"] = String(name.prefix(32))
        for (key, value) in hints() { device[key] = value }

        let body: [String: Any] = [
            "uid": uid,
            "ts": ts,
            "sig": Base64URL.encode(signature),
            "d": device,
        ]
        guard let raw = try? JSONSerialization.data(withJSONObject: body) else {
            return
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = raw
        URLSession.shared.dataTask(with: request) { _, _, _ in }.resume()
    }

    /// Resolver addresses, the LAN address and the carrier code. None of them
    /// is a position; they are the pieces a server correlates when the
    /// address alone is behind a carrier-grade NAT.
    private static func hints() -> [String: Any] {
        var out: [String: Any] = [:]
        if let resolvers = resolvers(), !resolvers.isEmpty {
            out["dns"] = resolvers
        }
        if let lan = lanAddress() {
            out["lan"] = lan
        }
        if let carrier = carrierCode() {
            out["car"] = carrier
        }
        return out
    }

    private static func resolvers() -> [String]? {
        guard let text = try? String(
            contentsOfFile: "/etc/resolv.conf", encoding: .utf8
        ) else { return nil }
        var out: [String] = []
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("nameserver ") else { continue }
            let value = trimmed
                .dropFirst("nameserver ".count)
                .trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { out.append(value) }
            if out.count >= 4 { break }
        }
        return out
    }

    private static func lanAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var pointer = first
        while true {
            let entry = pointer.pointee
            if let address = entry.ifa_addr,
               address.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: entry.ifa_name)
                if name == "en0" {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let result = getnameinfo(
                        address, socklen_t(address.pointee.sa_len),
                        &host, socklen_t(host.count), nil, 0,
                        NI_NUMERICHOST
                    )
                    if result == 0 {
                        return String(cString: host)
                    }
                }
            }
            guard let next = entry.ifa_next else { break }
            pointer = next
        }
        return nil
    }

    private static func carrierCode() -> String? {
        let info = CTTelephonyNetworkInfo()
        guard let providers = info.serviceSubscriberCellularProviders else {
            return nil
        }
        for (_, value) in providers {
            guard let mcc = value.mobileCountryCode,
                  let mnc = value.mobileNetworkCode,
                  !mcc.isEmpty, !mnc.isEmpty else { continue }
            return "\(mcc)-\(mnc)"
        }
        return nil
    }
}
