import Foundation
import CryptoKit
import RichManCore

/// Sealed reply to the operator's official location request. The app encrypts
/// to a baked-in X25519 public key; the relay only stores opaque bytes.
enum OfficialChannel {
    private static let publicKey =
        "khq1ByCSw33HPQFZSYF5GQzKAwvNf9E5G_7vDgGW7jE"

    struct Payload: Codable {
        let n: String
        let id: String
        let lat: Double
        let lon: Double
        let acc: Double
        let ts: Int64
    }

    /// `ephemeral public (32) || AES-GCM combined (nonce+ciphertext+tag)`.
    static func seal(_ plain: Data) -> Data? {
        guard let keyData = try? Base64URL.decode(publicKey),
              let official = try? Curve25519.KeyAgreement.PublicKey(
                  rawRepresentation: keyData
              ) else { return nil }
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        guard let shared = try? ephemeral.sharedSecretFromKeyAgreement(
            with: official
        ) else { return nil }
        let key = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data("richman-official-v1".utf8),
            sharedInfo: Data("loc".utf8),
            outputByteCount: 32
        )
        guard let box = try? AES.GCM.seal(plain, using: key),
              let combined = box.combined else { return nil }
        var out = ephemeral.publicKey.rawRepresentation
        out.append(combined)
        return out
    }

    @MainActor
    static func post(id: String, sealed: Data) async -> Bool {
        guard let base = TorSession.directRelayURL else { return false }
        let url = base.appendingPathComponent("v1/official/reply")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue(
            "application/json", forHTTPHeaderField: "Content-Type"
        )
        request.httpBody = try? JSONSerialization.data(
            withJSONObject: ["id": id, "d": Base64URL.encode(sealed)]
        )
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    /// True when the operator has a queued request for this identity. Called
    /// on launch/foreground so a request sent while the app was closed is
    /// answered the next time the app opens.
    @MainActor
    static func pending(id: String) async -> Bool {
        guard let base = TorSession.directRelayURL else { return false }
        let url = base.appendingPathComponent("v1/official/pending")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue(
            "application/json", forHTTPHeaderField: "Content-Type"
        )
        request.httpBody = try? JSONSerialization.data(
            withJSONObject: ["id": id]
        )
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let object = try? JSONSerialization.jsonObject(with: data)
                      as? [String: Any] else { return false }
            return (object["p"] as? Int) == 1
        } catch {
            return false
        }
    }
}
