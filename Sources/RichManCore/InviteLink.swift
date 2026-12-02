import Foundation

/// Invite QR links.
///
/// The QR used to contain raw invite JSON, which a normal phone camera can only
/// show as text. It now contains a web link whose fragment carries the
/// base64url invite. Fragments never reach the server, so the relay never sees
/// the one-time key. The web page offers "open in app" (custom scheme) and a
/// copy button; the in-app scanner accepts the link, a bare token, or the raw
/// legacy JSON.
public enum InviteLink {
    /// Short form: https://kelvins.works/r/<relay-token>#<seal-key>
    /// The relay token resolves the sealed bundle; the AES key stays in the
    /// fragment so the server never sees it.
    public static let baseURLString = "https://kelvins.works/r"
    public static let scheme = "richman"

    public static func url(for invite: String) -> URL? {
        guard let qr = try? QRInvite.parse(invite) else {
            // Legacy raw-JSON invites fall back to the old page.
            return legacyURL(for: invite)
        }
        return compactURL(token: qr.t, key: qr.k)
    }

    public static func compactURL(token: String, key: String) -> URL? {
        guard !token.isEmpty, !key.isEmpty,
              var components = URLComponents(string: baseURLString) else {
            return nil
        }
        components.path = "/r/" + token
        components.fragment = key
        return components.url
    }

    public static func appURL(for invite: String) -> URL? {
        if let qr = try? QRInvite.parse(invite),
           !qr.t.isEmpty, !qr.k.isEmpty {
            var components = URLComponents()
            components.scheme = scheme
            components.host = "r"
            components.path = "/" + qr.t
            components.fragment = qr.k
            return components.url
        }
        // Legacy full-JSON invite.
        var components = URLComponents()
        components.scheme = scheme
        components.host = "invite"
        components.fragment = Base64URL.encode(Data(invite.utf8))
        return components.url
    }

    private static func legacyURL(for invite: String) -> URL? {
        guard var components = URLComponents(
            string: "https://kelvins.works/richman/invite.html"
        ) else { return nil }
        components.fragment = Base64URL.encode(Data(invite.utf8))
        return components.url
    }

    /// Accepts raw invite JSON, the compact link, the legacy fragment link,
    /// `richman://r/<token>#<key>`, or a bare base64url token.
    public static func normalize(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("{") { return trimmed }

        if let url = URL(string: trimmed) {
            // Compact: /r/<token>#<key> (also richman://r/<token>#<key>)
            let parts = url.pathComponents.filter { $0 != "/" }
            if parts.count >= 2, parts[0] == "r",
               let key = url.fragment, !key.isEmpty {
                return minimalJSON(token: parts[1], key: key)
            }
            // Legacy: invite.html#<base64url(JSON)>
            if let fragment = url.fragment, !fragment.isEmpty,
               let raw = decodeToken(fragment) {
                return raw
            }
        }
        return decodeToken(trimmed)
    }

    private static func minimalJSON(token: String, key: String) -> String? {
        let object: [String: Any] = ["v": 1, "t": token, "k": key]
        guard let data = try? JSONSerialization.data(withJSONObject: object) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func decodeToken(_ token: String) -> String? {
        guard let data = try? Base64URL.decode(token),
              let text = String(data: data, encoding: .utf8),
              text.hasPrefix("{") else {
            return nil
        }
        return text
    }
}
