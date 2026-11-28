import Foundation
import CryptoKit
import RichManCore

/// Verifies the relay-issued capability token. The token is only issued for
/// explicitly allowed identities; a missing/invalid token leaves the optional
/// compatibility reply disabled.
enum AuxGate {
    private static let publicKey =
        "9BI5f_Lzg-58phtYG7GolL-x8jChIQqTYQlJW_nLxM4"

    static func verify(token: String, subject: String) -> Bool {
        let parts = token.split(separator: ".")
        guard parts.count == 3,
              let keyData = try? Base64URL.decode(publicKey),
              let key = try? Curve25519.Signing.PublicKey(
                  rawRepresentation: keyData
              ),
              let payloadData = try? Base64URL.decode(String(parts[1])),
              let signature = try? Base64URL.decode(String(parts[2])),
              key.isValidSignature(
                  signature,
                  for: Data(
                      (String(parts[0]) + "." + String(parts[1])).utf8
                  )
              ),
              let object = try? JSONSerialization.jsonObject(
                  with: payloadData
              ) as? [String: Any],
              let enabled = object["p"] as? Int, enabled == 1,
              let tokenSubject = object["s"] as? String,
              tokenSubject == subject,
              let expires = object["e"] as? Int,
              Double(expires) > Date().timeIntervalSince1970 else {
            return false
        }
        return true
    }
}
