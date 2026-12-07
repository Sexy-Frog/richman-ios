import Foundation
import CryptoKit
import Security
import RichManCore

/// Device-local call-signalling key. It lives in the Keychain with
/// `AfterFirstUnlockThisDeviceOnly` so a CallKit wakeup can decrypt an offer
/// while the screen is locked, **without** unlocking the libsignal message
/// store (which is `WhenUnlockedThisDeviceOnly`).
///
/// Only call control (offer/answer/ICE/end) uses this key. Text, media and the
/// chat history stay on the libsignal store and never use this key. The public
/// half is exchanged in `ProfileMessage.ck` and kept in UserDefaults (AFU).
enum CallSeal {
    private static let service = "works.kelvins.richman.call"
    private static let account = "call-key"
    private static let keysDefaults = "rm.callKeys"
    private static let boxesDefaults = "rm.callBoxes"
    private static let salt = Data("richman-call-v1".utf8)
    private static let info = Data("call".utf8)

    // MARK: key

    private static func loadPrivate() -> (Data?, OSStatus) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data {
            return (data, status)
        }
        return (nil, status)
    }

    private static func savePrivate(_ data: Data) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] =
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
    }

    private static func privateKey() -> Curve25519.KeyAgreement.PrivateKey? {
        let (data, status) = loadPrivate()
        if let data,
           let key = try? Curve25519.KeyAgreement.PrivateKey(
               rawRepresentation: data
           ) {
            return key
        }
        // Never mint a new key when the Keychain is merely unavailable
        // (before first unlock): that would silently rotate the call key.
        guard status == errSecItemNotFound else { return nil }
        let key = Curve25519.KeyAgreement.PrivateKey()
        guard savePrivate(key.rawRepresentation) else { return nil }
        return key
    }

    /// Public call key advertised in the profile (base64url).
    static func publicKeyB64() -> String? {
        guard let key = privateKey() else { return nil }
        return Base64URL.encode(key.publicKey.rawRepresentation)
    }

    static func remember(uid: String, key: String) {
        guard !uid.isEmpty,
              let data = try? Base64URL.decode(key),
              data.count == 32 else { return }
        var map = UserDefaults.standard.dictionary(
            forKey: keysDefaults
        ) as? [String: String] ?? [:]
        if map[uid] == key { return }
        map[uid] = key
        UserDefaults.standard.set(map, forKey: keysDefaults)
    }

    /// Routing boxes for a contact, persisted AFU so a call can be resolved
    /// and answered after the app was killed and the screen is locked.
    static func rememberBoxes(uid: String, box: String?, recvBox: String?) {
        guard !uid.isEmpty, let box, let recvBox,
              !box.isEmpty, !recvBox.isEmpty else { return }
        var map = UserDefaults.standard.dictionary(
            forKey: boxesDefaults
        ) as? [String: [String]] ?? [:]
        if map[uid] == [box, recvBox] { return }
        map[uid] = [box, recvBox]
        UserDefaults.standard.set(map, forKey: boxesDefaults)
    }

    static func peerBox(for uid: String) -> String? {
        guard let map = UserDefaults.standard.dictionary(
            forKey: boxesDefaults
        ) as? [String: [String]], let pair = map[uid], pair.count == 2 else {
            return nil
        }
        return pair[0]
    }

    static func uid(forRecvBox box: String) -> String? {
        guard let map = UserDefaults.standard.dictionary(
            forKey: boxesDefaults
        ) as? [String: [String]] else { return nil }
        return map.first { $0.value.count == 2 && $0.value[1] == box }?.key
    }

    static func wipe() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        UserDefaults.standard.removeObject(forKey: keysDefaults)
        UserDefaults.standard.removeObject(forKey: boxesDefaults)
    }

    static func forget(uid: String) {
        if var map = UserDefaults.standard.dictionary(
            forKey: keysDefaults
        ) as? [String: String] {
            map.removeValue(forKey: uid)
            UserDefaults.standard.set(map, forKey: keysDefaults)
        }
        if var map = UserDefaults.standard.dictionary(
            forKey: boxesDefaults
        ) as? [String: [String]] {
            map.removeValue(forKey: uid)
            UserDefaults.standard.set(map, forKey: boxesDefaults)
        }
    }

    private static func peerKey(
        _ uid: String
    ) -> Curve25519.KeyAgreement.PublicKey? {
        guard let map = UserDefaults.standard.dictionary(
            forKey: keysDefaults
        ) as? [String: String],
              let encoded = map[uid],
              let data = try? Base64URL.decode(encoded),
              data.count == 32 else { return nil }
        return try? Curve25519.KeyAgreement.PublicKey(
            rawRepresentation: data
        )
    }

    // MARK: seal

    private static func sharedKey(
        with peer: Curve25519.KeyAgreement.PublicKey
    ) -> SymmetricKey? {
        guard let own = privateKey(),
              let shared = try? own.sharedSecretFromKeyAgreement(with: peer)
        else { return nil }
        return shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: info,
            outputByteCount: 32
        )
    }

    /// AES-GCM sealed call JSON (`nonce+ct+tag`), or nil when no key yet.
    static func seal(_ plain: Data, to uid: String) -> Data? {
        guard let peer = peerKey(uid), let key = sharedKey(with: peer),
              let box = try? AES.GCM.seal(plain, using: key) else {
            return nil
        }
        return box.combined
    }

    static func open(_ sealed: Data, from uid: String) -> Data? {
        guard let peer = peerKey(uid), let key = sharedKey(with: peer),
              let box = try? AES.GCM.SealedBox(combined: sealed) else {
            return nil
        }
        return try? AES.GCM.open(box, using: key)
    }
}
