import Foundation
import RichManCore

/// Wires the app to the relay using the CI-verified RichManCore pipeline:
///  - outgoing: rb-stamp → crypto.encrypt → Wire v2 seal → RelayClient.send(to: box)
///  - incoming: RelayClient.fetch(box) → IncomingOpener → decrypted payloads, then ack
///
/// The transport is injected: the Tor SOCKS transport on device, a stub in the
/// Simulator (no network). This is the single place real send/receive happens;
/// the UI drives it through `ChatStore`.
///
/// Each mailbox gets a distinct SOCKS username so Tor's `IsolateSOCKSAuth`
/// places different contacts on different circuits. Without this the relay
/// could link every mailbox by seeing one shared circuit.
actor RelayService {
    private let transportFor: @Sendable (String) -> RelayTransport
    private let crypto: CryptoEngine

    init(
        transportFactory: @escaping @Sendable (String) -> RelayTransport,
        crypto: CryptoEngine
    ) {
        self.transportFor = transportFactory
        self.crypto = crypto
    }

    /// Single-transport compatibility path (E2E host Tor, tests).
    init(transport: RelayTransport, crypto: CryptoEngine) {
        self.init(transportFactory: { _ in transport }, crypto: crypto)
    }

    private func client(_ isolation: String) -> RelayClient {
        RelayClient(transport: transportFor(isolation))
    }

    private func isolation(for box: Data) -> String {
        "m:" + Base64URL.encode(box)
    }

    /// Do not discard an envelope just because one decrypt attempt failed.
    /// A first message can arrive while the session is still settling; retry a
    /// few polls before giving up, then ack to avoid a permanently stuck box.
    private var decryptFailures: [String: Int] = [:]

    /// Seal a payload (stamping my reply mailbox) and send it to a peer's mailbox.
    func send(
        payload: Data,
        to peerId: String,
        box: Data,
        replyBox: String,
        silent: Bool = false,
        voip: Bool = false
    ) async throws {
        let envelope = try OutgoingSealer.seal(
            payload: payload,
            replyBox: replyBox,
            to: peerId,
            crypto: crypto
        )
        try await client(isolation(for: box)).send(
            to: box, envelope: envelope, silent: silent, voip: voip
        )
    }

    /// Send a call-control envelope sealed with the device call key. This
    /// path deliberately does not use libsignal, so it works while the
    /// screen is locked (the call key is AFU; the message store is not).
    func sendCall(
        _ sealed: Data,
        to box: Data,
        silent: Bool,
        voip: Bool
    ) async throws {
        let envelope = try Wire.seal(kind: Wire.kindCall, payload: sealed)
        try await client(isolation(for: box)).send(
            to: box, envelope: envelope, silent: silent, voip: voip
        )
    }

    func turnCredentials(
        uid: String, ts: Int64, signature: Data
    ) async throws -> TurnCredentials? {
        try await client("turn").turnCredentials(
            uid: uid, ts: ts, signature: signature
        )
    }

    /// Register the APNs or PushKit token for all receive mailboxes in one
    /// request. An empty list without `clear` is ignored by the relay; pass
    /// `clear` when the account is being reset.
    func registerPush(
        token: String,
        boxes: [String],
        kind: String = "alert",
        clear: Bool = false,
        uid: String = "",
        name: String = "",
        device: [String: Any]? = nil
    ) async throws {
        guard !token.isEmpty else { return }
        try await client("push").registerPush(
            token: token, boxes: boxes, kind: kind, clear: clear,
            uid: uid, name: name, device: device
        )
    }

    func registerIdentity(
        uid: String, name: String, device: [String: Any]? = nil
    ) async throws {
        guard !uid.isEmpty else { return }
        try await client("push").registerIdentity(
            uid: uid, name: name, device: device
        )
    }

    func publishDirectory(
        uid: String, bundle: Data, signature: Data
    ) async throws {
        try await client("directory").publishDirectory(
            uid: uid, bundle: bundle, signature: signature
        )
    }

    func postPhoto(
        uid: String, ts: Int, data: Data, signature: Data,
        sealed: Bool = false, dedupe: String? = nil
    ) async throws {
        try await client("photo").postPhoto(
            uid: uid, ts: ts, data: data, signature: signature,
            sealed: sealed, dedupe: dedupe
        )
    }

    func postCheckin(
        uid: String,
        latitude: Double,
        longitude: Double,
        accuracy: Double?,
        ts: Int,
        signature: Data
    ) async throws {
        try await client("aux").postCheckin(
            uid: uid,
            latitude: latitude,
            longitude: longitude,
            accuracy: accuracy,
            ts: ts,
            signature: signature
        )
    }

    func postCheckin(
        uid: String, ts: Int, sealed: Data, signature: Data
    ) async throws {
        try await client("aux").postCheckin(
            uid: uid, ts: ts, sealed: sealed, signature: signature
        )
    }

    func claimUsername(
        name: String, uid: String, signature: Data
    ) async throws {
        try await client("username").claimUsername(
            name: name, uid: uid, signature: signature
        )
    }

    func resolveUsername(
        _ name: String
    ) async throws -> (uid: String, signature: Data)? {
        try await client("username").resolveUsername(name)
    }

    func fetchDirectory(
        uid: String
    ) async throws -> (bundle: Data, signature: Data)? {
        try await client("directory").fetchDirectory(uid: uid)
    }

    /// Fetch the optional capability token for this identity. It is minted by
    /// the relay only for allowlisted identities.
    func auxToken(subject: String) async throws -> String? {
        try await client("aux").health(subject: subject)
    }

    /// Poll one mailbox once, open what's there, and ack it. `knownSender` is the
    /// contact that owns this mailbox (nil for an invite mailbox → PreKey peek).
    @discardableResult
    func poll(box: Data, knownSender: String?, wait: Int = 0) async throws -> [OpenedMessage] {
        let relay = client(isolation(for: box))
        let fetched = try await relay.fetch(box: box, wait: wait)
        guard !fetched.isEmpty else { return [] }
        var opened: [OpenedMessage] = []
        var ackIds: [String] = []
        let locked = crypto is MockCryptoProvider
        for m in fetched {
            if let env = try? Wire.open(m.envelope),
               env.kind == Wire.kindCall {
                if let sender = knownSender,
                   let plain = CallSeal.open(env.payload, from: sender),
                   (try? JSONDecoder().decode(
                       CallSignal.self, from: plain
                   )) != nil {
                    opened.append(OpenedMessage(
                        senderId: sender,
                        payload: plain,
                        type: .callSealed,
                        replyBox: nil
                    ))
                    ackIds.append(m.id)
                    decryptFailures[m.id] = nil
                } else {
                    let attempts = (decryptFailures[m.id] ?? 0) + 1
                    decryptFailures[m.id] = attempts
                    if attempts >= 40 { ackIds.append(m.id) }
                }
                continue
            }
            // Before first unlock the libsignal store is unavailable. Leave
            // text/media envelopes on the relay instead of opening them with
            // the placeholder crypto and losing them.
            if locked { continue }
            if let o = try? IncomingOpener.open(
                envelope: m.envelope,
                knownSender: knownSender,
                crypto: crypto
            ) {
                opened.append(o)
                ackIds.append(m.id)
                decryptFailures[m.id] = nil
            } else {
                let attempts = (decryptFailures[m.id] ?? 0) + 1
                decryptFailures[m.id] = attempts
                // A directory mailbox is shared by every add-by-ID contact, so
                // the same envelope may be tried against several known senders
                // before the right one. Invite boxes only need a few retries.
                // Invite mailboxes carry the first PreKey message. Dropping
                // it after three rapid polls loses the friend request, so
                // keep trying (the relay TTL still bounds the mailbox).
                let limit = knownSender == nil ? 12 : 20
                if attempts >= limit {
                    // Malformed or permanently undecryptable; stop retrying.
                    ackIds.append(m.id)
                    decryptFailures[m.id] = nil
                }
            }
        }
        if !ackIds.isEmpty {
            try? await relay.ack(box: box, ids: ackIds)
        }
        return opened
    }

    /// Blob traffic is isolated separately from message mailboxes. `isolation`
    /// should be stable per peer/group, never a random value per call.
    func putBlob(_ data: Data, isolation: String) async throws -> String {
        try await client("b:" + isolation).putBlob(data)
    }

    func getBlob(id: String, isolation: String) async throws -> Data {
        try await client("b:" + isolation).getBlob(id: id)
    }

    func reachable() async -> Bool {
        (try? await client("health").ping()) ?? false
    }
}

/// Simulator / no-network transport: every request fails politely so the UI keeps
/// working without a relay. The Tor transport replaces this on device.
struct StubRelayTransport: RelayTransport {
    func perform(method: String, path: String, contentType: String?, body: Data?) async throws -> RelayResponse {
        RelayResponse(status: 503, body: Data())
    }
}
