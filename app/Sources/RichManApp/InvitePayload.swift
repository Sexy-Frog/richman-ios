import Foundation
import RichManCore

public extension InviteLink {
    /// Minimal payload encoded in the QR itself (no web link):
    /// `{"v":1,"t":"<relay token>","k":"<seal key>"}`. The sealed bundle
    /// supplies identity/name/routing after the scanner fetches it.
    static func compactPayload(for invite: String) -> String? {
        guard let qr = try? QRInvite.parse(invite) else { return nil }
        let object: [String: Any] = ["v": 1, "t": qr.t, "k": qr.k]
        guard let data = try? JSONSerialization.data(withJSONObject: object) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
