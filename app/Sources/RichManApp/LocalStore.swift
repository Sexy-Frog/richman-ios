import Foundation
import CryptoKit
import Security

/// Sealed local state (contacts, chats, groups, mailboxes). Everything except
/// the crypto key material lives here, so a stolen/backed-up file is useless
/// without the Keychain key. Format: `[1][nonce(12)][ciphertext][tag(16)]`.
///
/// This is app-local state, not libsignal state — libsignal records stay in
/// RichManCrypto's own sealed store. Demo/screenshot builds never touch it.
enum LocalStore {
    private static let service = "works.kelvins.richman.state"
    private static let account = "db-key"
    private static let version: UInt8 = 1

    struct State: Codable, @unchecked Sendable {
        var contacts: [Contact]
        var groups: [ChatGroup]
        var messages: [String: [ChatMessage]]
        var groupMessages: [String: [ChatMessage]]
        var pendingBoxes: [String]
        var blocked: [String]
        /// Reusable directory mailboxes for "add by user ID"; optional so
        /// state written by 1.2.10 and earlier still decodes.
        var directoryBoxes: [String]?
        /// Durable send queue; optional for state written before 1.2.13.
        var outbox: [OutboxItem]?
        /// Unsent composer text per chat; optional for older state.
        var drafts: [String: String]?
        /// Public "@name" claimed on the relay; optional for older state.
        var username: String?
        /// Permanent invite token and seal key (Signal-style QR).
        var inviteToken: String?
        var inviteKey: String?
        /// Free-form profile text shared with contacts.
        var bio: String?
        /// Last successful username registration (avoids re-claiming every sync).
        var usernameClaimedAt: Date?
    }

    static var fileURL: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        PrivacyStorage.excludeFromBackup(base)
        return base.appendingPathComponent("state.bin")
    }

    enum LoadOutcome {
        case loaded(State)
        /// No state file yet (fresh install).
        case empty
        /// The file exists but the key is not readable right now (device
        /// locked or keychain unavailable). Persistence must stay off so the
        /// existing state is never overwritten with an empty snapshot.
        case unavailable
    }

    static func loadState() -> State? {
        if case .loaded(let state) = load() { return state }
        return nil
    }

    static var fileExists: Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    static func load() -> LoadOutcome {
        guard fileExists else { return .empty }
        let key = loadKey()
        if let data = key.data {
            // A call wakeup may run while the device is locked; the key is
            // unlocked-only, so this path only succeeds after the user unlocks.
            applyProtection()
            // A lock can land between reading the key and reading the file.
            // Never treat that permission error as an empty store: doing so
            // would let the next save overwrite the real history.
            let sealed: Data
            do {
                sealed = try Data(contentsOf: fileURL)
            } catch {
                let ns = error as NSError
                if ns.code == NSFileReadNoPermissionError
                    || (ns.domain == NSPOSIXErrorDomain && ns.code == EPERM) {
                    return .unavailable
                }
                return .empty
            }
            guard sealed.count > 1 + 12 + 16,
                  sealed.first == version,
                  let box = try? AES.GCM.SealedBox(combined: sealed.dropFirst()),
                  let plain = try? AES.GCM.open(
                      box, using: SymmetricKey(data: data)
                  ),
                  let state = try? JSONDecoder().decode(State.self, from: plain)
            else {
                // Genuinely corrupt/foreign ciphertext: start fresh rather
                // than blocking the app forever.
                return .empty
            }
            return .loaded(state)
        }
        // Locked device: retry later, never overwrite.
        if key.status == errSecInteractionNotAllowed
            || key.status == errSecNotAvailable {
            return .unavailable
        }
        // The key is gone (restore/clone). The ciphertext can never be opened
        // again; start fresh instead of blocking the app forever.
        return .empty
    }

    private static func applyProtection() {
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.complete],
            ofItemAtPath: fileURL.path
        )
        #endif
    }

    /// Serialises encoding, sealing and the file write off the main thread;
    /// persisting a large history used to hitch the UI after every message.
    private static let saveQueue = DispatchQueue(
        label: "works.kelvins.richman.state.save", qos: .utility
    )

    static func save(_ state: State) {
        saveQueue.async { saveNow(state) }
    }

    /// Blocking variant for teardown/wipe paths.
    static func saveAndWait(_ state: State) {
        saveQueue.sync { saveNow(state) }
    }

    private static func saveNow(_ state: State) {
        guard let key = loadOrCreateKey(),
              let plain = try? JSONEncoder().encode(state),
              let box = try? AES.GCM.seal(plain, using: key),
              let combined = box.combined else { return }
        var out = Data([version])
        out.append(combined)
        #if os(iOS)
        try? out.write(
            to: fileURL,
            options: [.atomic, .completeFileProtection]
        )
        #else
        try? out.write(to: fileURL, options: [.atomic])
        #endif
        PrivacyStorage.excludeFromBackup(fileURL)
    }

    /// Emergency wipe: delete the ciphertext and destroy its key. Runs after
    /// any queued save so a late write cannot resurrect the file.
    static func wipe() {
        saveQueue.sync {
            try? FileManager.default.removeItem(at: fileURL)
            deleteKey()
        }
    }

    // MARK: keychain

    /// Only readable while the device is actually unlocked. A Cellebrite-style
    /// AFU extraction (after first unlock, device now locked) cannot read the
    /// key, so the sealed history stays ciphertext. Calls that arrive while the
    /// device is locked still ring through CallKit; chat state is reloaded on
    /// the next unlock.
    private static let accessibility =
        kSecAttrAccessibleWhenUnlockedThisDeviceOnly

    private static func loadKey() -> (data: Data?, status: OSStatus) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return (nil, status) }
        guard let data = item as? Data else { return (nil, errSecParam) }
        return (data, status)
    }

    private static func migrateKey() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecAttrAccessible as String: accessibility,
        ]
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    private static func loadOrCreateKey() -> SymmetricKey? {
        let found = loadKey()
        if let data = found.data {
            migrateKey()
            return SymmetricKey(data: data)
        }
        // Only a genuinely missing key may be replaced; a locked device must
        // never orphan the existing ciphertext.
        guard found.status == errSecItemNotFound else { return nil }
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
        attributes[kSecAttrAccessible as String] = accessibility
        guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else {
            return nil
        }
        return key
    }

    private static func deleteKey() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
