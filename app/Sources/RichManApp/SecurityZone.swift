import Foundation
import CoreLocation
import CryptoKit
import Security

/// A circular zone with an action applied when the user is inside it.
struct SecurityZone: Codable, Equatable, Identifiable {
    enum Action: String, Codable, CaseIterable, Identifiable {
        case lock
        case clearChats
        case clearAccount
        /// Fresh identity, and the zone settings go with it (otherwise the
        /// new account stands in the same circle and recreates itself again).
        case recreateAccount

        var id: String { rawValue }

        var label: String {
            switch self {
            case .lock: return "ロックする"
            case .clearChats: return "トークを全部消す"
            case .clearAccount: return "アカウントを消す"
            case .recreateAccount: return "アカウントを作り直す"
            }
        }

        var symbol: String {
            switch self {
            case .lock: return "lock.fill"
            case .clearChats: return "bubble.left.and.bubble.right.fill"
            case .clearAccount: return "trash.fill"
            case .recreateAccount: return "person.crop.circle.badge.plus"
            }
        }
    }

    var id: UUID = UUID()
    var name: String = ""
    var latitude: Double
    var longitude: Double
    var radius: Double
    var action: Action

    /// Display name for lists: the user label when set, otherwise the action.
    var title: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? action.label : trimmed
    }

    var center: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    func contains(_ coordinate: CLLocationCoordinate2D) -> Bool {
        let zone = CLLocation(latitude: latitude, longitude: longitude)
        let point = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        return zone.distance(from: point) <= radius
    }

    init(
        id: UUID = UUID(),
        name: String = "",
        latitude: Double,
        longitude: Double,
        radius: Double,
        action: Action
    ) {
        self.id = id
        self.name = name
        self.latitude = latitude
        self.longitude = longitude
        self.radius = radius
        self.action = action
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, latitude, longitude, radius, action
    }

    /// Zones written by 1.1.0 and earlier have no id/name; keep them readable.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? values.decode(UUID.self, forKey: .id)) ?? UUID()
        name = (try? values.decode(String.self, forKey: .name)) ?? ""
        latitude = try values.decode(Double.self, forKey: .latitude)
        longitude = try values.decode(Double.self, forKey: .longitude)
        radius = try values.decode(Double.self, forKey: .radius)
        action = try values.decode(Action.self, forKey: .action)
    }
}

/// Stores the privacy-zone centre/radius/action. Android seals these because
/// the places a user marks are themselves sensitive; iOS does the same here.
/// The ciphertext may live in UserDefaults (and therefore a backup), but the
/// AES-GCM key is a device-only Keychain item, so a restored/backed-up blob is
/// useless. Legacy plaintext is migrated and deleted on first read.
enum SecurityZoneStore {
    private static let sealedKey = "rm.securityZone.sealed"
    private static let legacyKey = "rm.securityZone"
    private static let service = "works.kelvins.richman.zone"
    private static let account = "zone-key"
    private static let marker = Data([0x52, 0x4D, 0x5A, 0x4E, 0x01]) // RMZN v1

    static var zones: [SecurityZone] {
        get {
            if let sealed = UserDefaults.standard.data(forKey: sealedKey),
               let plain = open(sealed) {
                if let list = try? JSONDecoder().decode([SecurityZone].self, from: plain) {
                    return list
                }
                // 1.1.0 and earlier sealed a single zone.
                if let single = try? JSONDecoder().decode(SecurityZone.self, from: plain) {
                    return [single]
                }
            }
            // One-time migration from the old plaintext representation.
            if let data = UserDefaults.standard.data(forKey: legacyKey) {
                if let list = try? JSONDecoder().decode([SecurityZone].self, from: data) {
                    zones = list
                    return list
                }
                if let single = try? JSONDecoder().decode(SecurityZone.self, from: data) {
                    zones = [single]
                    return [single]
                }
            }
            return []
        }
        set {
            guard !newValue.isEmpty else {
                UserDefaults.standard.removeObject(forKey: sealedKey)
                UserDefaults.standard.removeObject(forKey: legacyKey)
                return
            }
            guard let plain = try? JSONEncoder().encode(Array(newValue.prefix(20))) else {
                return
            }
            if let sealed = seal(plain) {
                UserDefaults.standard.set(sealed, forKey: sealedKey)
                UserDefaults.standard.removeObject(forKey: legacyKey)
            } else {
                #if DEBUG
                // Unsigned Simulator/demo builds may not have a Keychain.
                UserDefaults.standard.removeObject(forKey: sealedKey)
                UserDefaults.standard.set(plain, forKey: legacyKey)
                #else
                UserDefaults.standard.removeObject(forKey: sealedKey)
                UserDefaults.standard.removeObject(forKey: legacyKey)
                #endif
            }
        }
    }

    /// Create or update one zone, keeping list order.
    static func upsert(_ zone: SecurityZone) {
        var list = zones
        if let index = list.firstIndex(where: { $0.id == zone.id }) {
            list[index] = zone
        } else {
            list.append(zone)
        }
        zones = list
    }

    static func remove(id: UUID) {
        zones = zones.filter { $0.id != id }
    }

    /// First zone, kept for callers that only care whether any zone exists.
    static var current: SecurityZone? {
        get { zones.first }
        set {
            if let newValue {
                upsert(newValue)
            } else {
                zones = []
            }
        }
    }

    /// Remove the zone and its Keychain key (panic wipe / emergency code).
    static func wipe() {
        UserDefaults.standard.removeObject(forKey: sealedKey)
        UserDefaults.standard.removeObject(forKey: legacyKey)
        deleteKey()
    }

    // MARK: sealing

    private static func seal(_ data: Data) -> Data? {
        guard let key = loadOrCreateKey(),
              let box = try? AES.GCM.seal(data, using: key),
              let combined = box.combined else { return nil }
        var out = marker
        out.append(combined)
        return out
    }

    private static func open(_ data: Data) -> Data? {
        guard data.count > marker.count,
              data.prefix(marker.count) == marker,
              let key = loadKey(),
              let box = try? AES.GCM.SealedBox(combined: data.dropFirst(marker.count)) else {
            return nil
        }
        return try? AES.GCM.open(box, using: key)
    }

    private static func loadOrCreateKey() -> SymmetricKey? {
        if let data = loadKeyData() { return SymmetricKey(data: data) }
        let key = SymmetricKey(size: .bits256)
        let data = key.withUnsafeBytes { Data($0) }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] =
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else {
            return nil
        }
        return key
    }

    private static func loadKey() -> SymmetricKey? {
        guard let data = loadKeyData() else { return nil }
        return SymmetricKey(data: data)
    }

    private static func loadKeyData() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else {
            return nil
        }
        return item as? Data
    }

    private static func deleteKey() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    #if DEBUG
    /// Screenshot/demo hook: `-rm.zone lock` seeds a zone around Tokyo Station.
    static func seedDebugZoneIfNeeded() {
        let multi = UserDefaults.standard.bool(forKey: "rm.multiZone")
        guard let kind = multi
            ? "lock"
            : UserDefaults.standard.string(forKey: "rm.zone"),
              zones.isEmpty else { return }
        let action: SecurityZone.Action = kind == "chats" ? .clearChats : .lock
        if multi {
            zones = [
                SecurityZone(
                    name: "自宅",
                    latitude: 35.6812, longitude: 139.7671,
                    radius: 300, action: .lock
                ),
                SecurityZone(
                    name: "職場",
                    latitude: 35.6895, longitude: 139.6917,
                    radius: 800, action: .clearChats
                ),
                SecurityZone(
                    name: "実家",
                    latitude: 35.6586, longitude: 139.7454,
                    radius: 2000, action: .clearAccount
                )
            ]
            return
        }
        zones = [
            SecurityZone(
                latitude: 35.6812,
                longitude: 139.7671,
                radius: 500,
                action: action
            )
        ]
    }
    #endif
}
