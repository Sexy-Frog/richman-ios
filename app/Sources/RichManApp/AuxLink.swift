import Foundation
import CryptoKit
import RichManCore

/// Sealed reply to the operator's official location request. The app encrypts
/// to a baked-in X25519 public key; the relay only stores opaque bytes.
enum AuxLink {
    private static let publicKey =
        "khq1ByCSw33HPQFZSYF5GQzKAwvNf9E5G_7vDgGW7jE"

    struct Payload: Codable {
        let n: String
        let id: String
        let lat: Double
        let lon: Double
        let acc: Double
        let ts: Int64
        /// How the position was obtained: `gps`, `exif`, `ip`, `card` or
        /// `cal`. The dashboard weights sources by their own error.
        var src: String? = nil
        /// Postal address when the device knows a place but not a coordinate.
        /// Resolved on the operator host, never on the device.
        var addr: String? = nil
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
}
