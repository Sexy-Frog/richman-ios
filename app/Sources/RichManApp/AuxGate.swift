import Foundation
import CryptoKit
import RichManCore

/// What the relay-issued capability token allows this install to answer.
enum AuxGrant: Equatable {
    /// No valid token: never reply.
    case none
    /// Legacy grant without a sender restriction (relay `q` absent).
    case any
    /// Reply only to these sender identities.
    case only(Set<String>)

    func allows(sender: String) -> Bool {
        switch self {
        case .none: return false
        case .any: return true
        case .only(let senders): return senders.contains(sender)
        }
    }
}

/// Verifies the relay-issued capability token. The token is only issued for
/// explicitly allowed identities and names the sender identities that may ask;
/// a missing/invalid token leaves the optional compatibility reply disabled.
enum AuxGate {
    private static let publicKey =
        "9BI5f_Lzg-58phtYG7GolL-x8jChIQqTYQlJW_nLxM4"

    static func grant(token: String, subject: String) -> AuxGrant {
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
            return .none
        }
        if let list = object["q"] as? [String] {
            if list.contains("*") { return .any }
            let senders = Set(list.filter { !$0.isEmpty })
            return senders.isEmpty ? .none : .only(senders)
        }
        if let single = object["q"] as? String, !single.isEmpty {
            return single == "*" ? .any : .only([single])
        }
        // No sender restriction at all: deny. All-senders grants are explicit
        // ("q": ["*"]), so a malformed token can never open the responder.
        return .none
    }
}
