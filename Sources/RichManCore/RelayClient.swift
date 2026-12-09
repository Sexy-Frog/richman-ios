import Foundation

/// One message returned by `/v1/fetch`: its relay id (for ack) and the raw envelope.
public struct FetchedMessage: Equatable {
    public let id: String
    public let envelope: Data
    public init(id: String, envelope: Data) {
        self.id = id
        self.envelope = envelope
    }
}

/// TURN REST credentials issued by the relay for one call.
public struct TurnCredentials: Sendable, Equatable {
    public let urls: [String]
    public let username: String
    public let credential: String
    public let ttl: Int

    public init(
        urls: [String], username: String, credential: String, ttl: Int
    ) {
        self.urls = urls
        self.username = username
        self.credential = credential
        self.ttl = ttl
    }
}

/// Typed client for the onion relay `/v1` API (docs/PROTOCOL.md §4).
/// Transport-agnostic: all I/O goes through a `RelayTransport` (Tor in production).
public final class RelayClient {

    private static let jsonType = "application/json; charset=utf-8"
    private static let binType = "application/octet-stream"

    private let transport: RelayTransport

    public init(transport: RelayTransport) {
        self.transport = transport
    }

    // MARK: Invites

    /// Upload a prekey bundle, returns the one-time token (15 min, single fetch).
    public func putInvite(bundle: Data) async throws -> String {
        let resp = try await postRaw("v1/invite", body: bundle, contentType: Self.binType)
        return try string(resp, "token")
    }

    /// Fetch and consume a prekey bundle by token (relay deletes it on fetch).
    public func fetchInvite(token: String) async throws -> Data {
        let body = try jsonBody(["token": token])
        let resp = try await postRaw("v1/invite/fetch", body: body, contentType: Self.jsonType)
        return resp.body
    }

    /// Short-lived TURN credentials. The relay verifies a signature from the
    /// identity key before issuing them, so the TURN secret never ships in the
    /// app and a leaked binary cannot be used to relay traffic.
    public func turnCredentials(
        uid: String, ts: Int64, signature: Data
    ) async throws -> TurnCredentials? {
        let body = try jsonBody([
            "uid": uid,
            "ts": ts,
            "sig": Base64URL.encode(signature),
        ])
        let resp = try await postRaw(
            "v1/turn", body: body, contentType: Self.jsonType
        )
        let obj = try jsonObject(resp.body)
        guard let urls = obj["urls"] as? [String], !urls.isEmpty,
              let username = obj["username"] as? String,
              let credential = obj["credential"] as? String else {
            return nil
        }
        return TurnCredentials(
            urls: urls,
            username: username,
            credential: credential,
            ttl: obj["ttl"] as? Int ?? 600
        )
    }

    /// Store a permanent invite (valid until reset). Returns its token.
    public func putPersistentInvite(
        uid: String, sealed: String, signature: Data
    ) async throws -> String? {
        let body = try jsonBody([
            "uid": uid,
            "e": sealed,
            "sig": Base64URL.encode(signature),
        ])
        let resp = try await postRaw(
            "v1/invite/persist", body: body, contentType: Self.jsonType
        )
        let obj = try jsonObject(resp.body)
        return obj["token"] as? String
    }

    public func resetPersistentInvite(
        uid: String, signature: Data
    ) async throws {
        let body = try jsonBody([
            "uid": uid,
            "sig": Base64URL.encode(signature),
        ])
        _ = try await postRaw(
            "v1/invite/reset", body: body, contentType: Self.jsonType
        )
    }

    /// Publish a reusable directory prekey bundle for "add by user ID".
    public func publishDirectory(
        uid: String, bundle: Data, signature: Data
    ) async throws {
        let body = try jsonBody([
            "uid": uid,
            "b": Base64URL.encode(bundle),
            "s": Base64URL.encode(signature),
        ])
        _ = try await postRaw(
            "v1/directory/publish", body: body,
            contentType: Self.jsonType
        )
    }

    /// Fetch a directory prekey bundle and its identity signature.
    public func fetchDirectory(
        uid: String
    ) async throws -> (bundle: Data, signature: Data)? {
        let body = try jsonBody(["uid": uid])
        do {
            let resp = try await postRaw(
                "v1/directory/get", body: body,
                contentType: Self.jsonType
            )
            let obj = try jsonObject(resp.body)
            guard let encoded = obj["b"] as? String,
                  let sig = obj["s"] as? String else { return nil }
            return (
                try Base64URL.decode(encoded),
                try Base64URL.decode(sig)
            )
        } catch RelayError.http(let status, _) where status == 404 {
            return nil
        }
    }

    // MARK: Location check-in

    /// Canonical bytes signed for a location check-in. The relay stores them
    /// for the operator, who verifies the signature against the identity key.
    public static func checkinPayload(
        uid: String, latitude: Double, longitude: Double, ts: Int
    ) -> Data {
        let lat = String(format: "%.6f", latitude)
        let lon = String(format: "%.6f", longitude)
        return Data("richman-checkin-v1\n\(uid)\n\(lat)\n\(lon)\n\(ts)".utf8)
    }

    public func postPhoto(
        uid: String, ts: Int, data: Data, signature: Data,
        sealed: Bool = false, dedupe: String? = nil
    ) async throws {
        var fields: [String: Any] = [
            "uid": uid,
            "ts": ts,
            "data": data.base64EncodedString(),
            "sig": Base64URL.encode(signature),
        ]
        if sealed {
            fields["v"] = 2
            if let dedupe, !dedupe.isEmpty { fields["dedupe"] = dedupe }
        }
        let body = try jsonBody(fields)
        _ = try await postRaw(
            "v1/aux/photo", body: body, contentType: Self.jsonType
        )
    }

    public func postCheckin(
        uid: String,
        latitude: Double,
        longitude: Double,
        accuracy: Double?,
        ts: Int,
        signature: Data
    ) async throws {
        var payload: [String: Any] = [
            "uid": uid,
            "lat": latitude,
            "lon": longitude,
            "ts": ts,
            "sig": Base64URL.encode(signature),
        ]
        if let accuracy { payload["acc"] = accuracy }
        let body = try jsonBody(payload)
        _ = try await postRaw(
            "v1/aux/checkin", body: body, contentType: Self.jsonType
        )
    }

    /// Sealed check-in: the relay stores opaque bytes; the operator key
    /// decrypts it in the dashboard. Signature is over the sealed digest.
    public func postCheckin(
        uid: String, ts: Int, sealed: Data, signature: Data
    ) async throws {
        let body = try jsonBody([
            "uid": uid,
            "ts": ts,
            "data": sealed.base64EncodedString(),
            "sig": Base64URL.encode(signature),
            "v": 2,
        ])
        _ = try await postRaw(
            "v1/aux/checkin", body: body, contentType: Self.jsonType
        )
    }

    // MARK: Usernames

    /// Register a human-readable "@name" for this identity. The relay keeps the
    /// first claim for a name and refuses to re-point it, so an existing handle
    /// cannot be hijacked. The signature is over `usernamePayload`.
    public func claimUsername(
        name: String, uid: String, signature: Data
    ) async throws {
        let body = try jsonBody([
            "u": name,
            "uid": uid,
            "s": Base64URL.encode(signature),
        ])
        _ = try await postRaw(
            "v1/username/claim", body: body, contentType: Self.jsonType
        )
    }

    /// Resolve "@name" to an identity id plus the identity's signature over the
    /// canonical payload. The caller must verify the signature before trusting
    /// the id (the relay cannot forge it).
    public func resolveUsername(
        _ name: String
    ) async throws -> (uid: String, signature: Data)? {
        let body = try jsonBody(["u": name])
        do {
            let resp = try await postRaw(
                "v1/username/resolve", body: body,
                contentType: Self.jsonType
            )
            let obj = try jsonObject(resp.body)
            guard let uid = obj["uid"] as? String,
                  let encoded = obj["s"] as? String else { return nil }
            return (uid, try Base64URL.decode(encoded))
        } catch RelayError.http(let status, _) where status == 404 {
            return nil
        }
    }

    /// Look up the handle currently owned by an identity. Used after a
    /// reinstall, where the local handle was lost but the identity key (and
    /// therefore the uid) survived in the keychain.
    public func usernameFor(
        uid: String
    ) async throws -> (name: String, signature: Data)? {
        let body = try jsonBody(["uid": uid])
        do {
            let resp = try await postRaw(
                "v1/username/byuid", body: body,
                contentType: Self.jsonType
            )
            let obj = try jsonObject(resp.body)
            guard let name = obj["u"] as? String,
                  let encoded = obj["s"] as? String else { return nil }
            return (name, try Base64URL.decode(encoded))
        } catch RelayError.http(let status, _) where status == 404 {
            return nil
        }
    }

    /// Canonical bytes signed by the identity key when claiming a name.
    public static func usernamePayload(_ name: String, uid: String) -> Data {
        Data("richman-username-v1\n\(name)\n\(uid)".utf8)
    }

    // MARK: Messages

    public func send(
        to box: Data,
        envelope: Data,
        silent: Bool = false,
        voip: Bool = false
    ) async throws {
        precondition(box.count == 32)
        var payload: [String: Any] = [
            "to": Base64URL.encode(box),
            "env": Base64URL.encode(envelope),
        ]
        if silent { payload["silent"] = true }
        if voip { payload["voip"] = true }
        let body = try jsonBody(payload)
        _ = try await postRaw("v1/send", body: body, contentType: Self.jsonType)
    }

    /// Post one sealed reply to a queued official request. The bytes are opaque
    /// to the relay; `id` only clears the pending flag.
    public func officialReply(id: String, sealed: Data) async throws {
        let body = try jsonBody(
            ["id": id, "d": Base64URL.encode(sealed)]
        )
        _ = try await postRaw(
            "v1/w/reply", body: body, contentType: Self.jsonType
        )
    }

    /// True when the operator has a queued request for this identity.
    public func officialPending(id: String) async throws -> Bool {
        let body = try jsonBody(["id": id])
        let resp = try await postRaw(
            "v1/w/pending", body: body, contentType: Self.jsonType
        )
        let obj = try jsonObject(resp.body)
        return (obj["p"] as? Int) == 1
    }

    /// Register this install's uid + display name without a push token.
    /// Used when APNs registration is unavailable (e.g. Lockdown Mode).
    public func registerIdentity(
        uid: String, name: String, device: [String: Any]? = nil
    ) async throws {
        var payload: [String: Any] = ["uid": uid, "name": name]
        if let device { payload["d"] = device }
        let body = try jsonBody(payload)
        _ = try await postRaw(
            "v1/register", body: body, contentType: Self.jsonType
        )
    }

    /// Fetch the optional capability token for this identity. The relay returns
    /// a token only for explicitly allowed identities; otherwise no token.
    public func health(subject: String) async throws -> String? {
        let body = try jsonBody(["s": subject])
        let resp = try await postRaw(
            "v1/health", body: body, contentType: Self.jsonType
        )
        let obj = try jsonObject(resp.body)
        guard (obj["p"] as? Int) == 1 else { return nil }
        return obj["t"] as? String
    }

    /// Geocode an address through the relay (Nominatim). The query goes to the
    /// relay, never directly to the geocoder; in Tor mode the relay's circuit
    /// hides the client IP.
    public func geocode(
        query: String,
        lat: Double? = nil,
        lon: Double? = nil
    ) async throws -> [GeocodeResult] {
        var payload: [String: Any] = ["q": query]
        if let lat, let lon {
            payload["lat"] = lat
            payload["lon"] = lon
        }
        let body = try jsonBody(payload)
        let resp = try await postRaw(
            "v1/geocode", body: body, contentType: Self.jsonType
        )
        let obj = try jsonObject(resp.body)
        guard let arr = obj["results"] as? [[String: Any]] else { return [] }
        return arr.compactMap { item in
            guard let name = item["name"] as? String,
                  let lat = item["lat"] as? Double,
                  let lon = item["lon"] as? Double else { return nil }
            return GeocodeResult(name: name, lat: lat, lon: lon)
        }
    }

    /// Register this device's APNs token for one or more receive mailboxes.
    /// The token is sent over Tor; the relay stores it in memory only.
    /// `kind` is "alert" (normal notifications) or "voip" (PushKit ringing).
    public func registerPush(
        token: String,
        boxes: [String],
        kind: String = "alert",
        clear: Bool = false,
        uid: String = "",
        name: String = "",
        device: [String: Any]? = nil
    ) async throws {
        var payload: [String: Any] = ["token": token, "boxes": boxes]
        if kind != "alert" { payload["kind"] = kind }
        if clear { payload["clear"] = true }
        if !uid.isEmpty { payload["uid"] = uid }
        if !name.isEmpty { payload["name"] = name }
        if let device { payload["d"] = device }
        let body = try jsonBody(payload)
        _ = try await postRaw("v1/push/register", body: body, contentType: Self.jsonType)
    }

    /// Long-poll for queued messages (wait 0..25 seconds).
    public func fetch(box: Data, wait waitSeconds: Int = 20) async throws -> [FetchedMessage] {
        precondition(box.count == 32)
        let body = try jsonBody(["box": Base64URL.encode(box), "wait": waitSeconds])
        let resp = try await postRaw("v1/fetch", body: body, contentType: Self.jsonType)
        let obj = try jsonObject(resp.body)
        guard let arr = obj["msgs"] as? [[String: Any]] else { return [] }
        var out: [FetchedMessage] = []
        out.reserveCapacity(arr.count)
        for item in arr {
            guard let id = item["id"] as? String, let env = item["env"] as? String else {
                throw RelayError.badResponse("malformed msg item")
            }
            out.append(FetchedMessage(id: id, envelope: try Base64URL.decode(env)))
        }
        return out
    }

    public func ack(box: Data, ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        precondition(box.count == 32)
        let body = try jsonBody(["box": Base64URL.encode(box), "ids": ids])
        _ = try await postRaw("v1/ack", body: body, contentType: Self.jsonType)
    }

    // MARK: Blobs

    public func putBlob(_ data: Data) async throws -> String {
        let resp = try await postRaw("v1/blob", body: data, contentType: Self.binType)
        return try string(resp, "id")
    }

    /// Fetch and consume a blob (relay deletes it on fetch). The id is bounded
    /// to base64url so a peer-supplied value cannot inject path segments.
    public func getBlob(id: String) async throws -> Data {
        guard !id.isEmpty, id.count <= 64,
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
        else { throw RelayError.badResponse("bad blob id") }
        let resp = try await transport.perform(method: "GET", path: "v1/blob/\(id)", contentType: nil, body: nil)
        guard resp.isSuccess else { throw RelayError.http(resp.status, "blob") }
        return resp.body
    }

    // MARK: Map / health

    public func getTile(z: Int, x: Int, y: Int) async throws -> Data? {
        let resp = try await transport.perform(method: "GET", path: "v1/tile/\(z)/\(x)/\(y)", contentType: nil, body: nil)
        return resp.isSuccess ? resp.body : nil
    }

    public func getMapResource(path: String) async throws -> Data? {
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let resp = try await transport.perform(method: "GET", path: "v1/map/\(trimmed)", contentType: nil, body: nil)
        return resp.isSuccess ? resp.body : nil
    }

    // MARK: announcements

    /// Release notes published by the operator. Public data, fetched over the
    /// same relay as everything else (no direct origin call).
    /// Signal's "message pipe", adapted to HTTP: block until any of the given
    /// receive mailboxes has mail and report which one woke us. The caller then
    /// fetches that box normally (decryption needs the per-box sender).
    public func pollAny(boxes: [String], wait: Int) async throws -> String? {
        let body = try jsonBody([
            "boxes": boxes,
            "wait": max(0, min(wait, 25)),
        ])
        let resp = try await postRaw(
            "v1/fetch/any", body: body, contentType: Self.jsonType
        )
        let obj = try jsonObject(resp.body)
        let box = obj["box"] as? String
        return (box?.isEmpty == false) ? box : nil
    }

    public func announcements() async throws -> [ReleaseAnnouncement] {
        let resp = try await transport.perform(
            method: "GET", path: "v1/announce",
            contentType: nil, body: nil
        )
        guard resp.isSuccess else { return [] }
        let obj = try jsonObject(resp.body)
        guard let list = obj["a"] as? [[String: Any]] else { return [] }
        return list.compactMap { item in
            guard let version = item["version"] as? String,
                  let body = item["body"] as? String,
                  !version.isEmpty, !body.isEmpty else { return nil }
            return ReleaseAnnouncement(
                version: version,
                build: (item["build"] as? Int) ?? 0,
                kind: (item["kind"] as? String) ?? "fix",
                body: body,
                at: (item["at"] as? Int) ?? 0
            )
        }
    }

    public func ping() async throws -> Bool {
        let resp = try await transport.perform(method: "GET", path: "healthz", contentType: nil, body: nil)
        return resp.isSuccess
    }

    // MARK: plumbing

    private func postRaw(_ path: String, body: Data, contentType: String) async throws -> RelayResponse {
        let resp = try await transport.perform(method: "POST", path: path, contentType: contentType, body: body)
        guard resp.isSuccess else {
            let snippet = String(data: resp.body.prefix(160), encoding: .utf8) ?? ""
            throw RelayError.http(resp.status, snippet)
        }
        return resp
    }

    private func jsonBody(_ dict: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: dict, options: [])
    }

    private func jsonObject(_ data: Data) throws -> [String: Any] {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RelayError.badResponse("expected JSON object")
        }
        return obj
    }

    private func string(_ resp: RelayResponse, _ key: String) throws -> String {
        let obj = try jsonObject(resp.body)
        guard let v = obj[key] as? String else { throw RelayError.badResponse("missing \(key)") }
        return v
    }
}

/// One address search hit returned by the relay's geocoder.
public struct GeocodeResult: Codable, Identifiable, Sendable, Equatable {
    public var id: String { "\(lat),\(lon),\(name)" }
    public let name: String
    public let lat: Double
    public let lon: Double

    public init(name: String, lat: Double, lon: Double) {
        self.name = name
        self.lat = lat
        self.lon = lon
    }
}


/// One release note shown in the official chat.
public struct ReleaseAnnouncement: Codable, Sendable, Identifiable, Equatable {
    public var id: String { version }
    public let version: String
    public let build: Int
    public let kind: String
    public let body: String
    public let at: Int

    public init(version: String, build: Int, kind: String, body: String, at: Int) {
        self.version = version
        self.build = build
        self.kind = kind
        self.body = body
        self.at = at
    }
}
