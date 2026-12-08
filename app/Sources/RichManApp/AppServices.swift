import Foundation
import UIKit
import CoreLocation
import BackgroundTasks
import RichManCore

/// Small app-level rendezvous for the shared stores, the background refresh
/// task, and PushKit call wakeups. It is created once at launch so a VoIP push
/// can fetch/decrypt an offer even when no SwiftUI scene is on screen.
final class AppServices {
    static let shared = AppServices()

    private(set) var store: ChatStore!
    private(set) var calls: CallStore!
    private weak var tor: TorSession?
    private weak var lock: LockStore?
    /// Developer build only: the always-on provider used for an instant fix
    /// when a request arrives while the app is in the background.
    private weak var location: LocationProvider?
    private var wired = false
    private var cachedDirect: DirectTransport?
    /// Coalesces the foreground pending-request poll with push wakeups.
    private var auxPendingBusy = false

    private init() {}

    /// Must run on the main thread and before the first view is created.
    /// Safe to call again; later calls only refresh the Tor/lock references.
    func bootstrap() {
        MainActor.assumeIsolated {
            if store == nil {
                let savedName = UserDefaults.standard.string(forKey: "rm.displayName") ?? ""
                store = ChatStore(
                    displayName: savedName.isEmpty ? "自分" : savedName
                )
            }
            if calls == nil {
                calls = CallStore()
            }
            wireCallLayer()
        }
    }

    @MainActor
    func register(tor: TorSession, lock: LockStore) {
        self.tor = tor
        self.lock = lock
    }

    @MainActor
    func register(location: LocationProvider) {
        self.location = location
    }

    @MainActor
    private func wireCallLayer() {
        guard !wired else { return }
        wired = true
        let store = store!
        let calls = calls!
        calls.sendPayload = { [weak store] peer, data, silent, voip, done in
            store?.sendCallPayload(
                data, to: peer, silent: silent, voip: voip, completion: done
            )
        }
        calls.onEnsureRelay = { [weak store] in
            store?.ensureCallTransport()
        }
        calls.onFastPolling = { [weak store] on, peer in
            store?.setFastPolling(on, peerId: peer)
        }
        calls.onCallEnded = { [weak store] peer, seconds, outgoing, missed in
            store?.appendCallRecord(
                peerId: peer,
                seconds: seconds,
                outgoing: outgoing,
                missed: missed
            )
        }
        calls.nameResolver = { [weak store] peer in
            store?.contact(peer)?.name
        }
        calls.turnCredentials = { [weak store] in
            await store?.turnCredentials()
        }
        calls.myDisplayName = { [weak store] in
            store?.displayName
        }
        calls.onCallFinished = { [weak self] in
            CallKitManager.shared.callEnded()
            // The call kept the receive loop alive in the background; stop it
            // again once the call is over.
            if UIApplication.shared.applicationState != .active {
                self?.store.attachRelayFactory(nil, startPolling: false)
            }
        }
        store.onCallSignal = { [weak calls] peer, signal in
            calls?.handleSignal(from: peer, signal: signal)
        }
        store.onCallAudio = { [weak calls] peer, packet in
            calls?.handleAudio(from: peer, packet: packet)
        }
    }

    // MARK: background

    /// Ask iOS for an opportunistic background refresh. This is best-effort:
    /// iOS decides when/if it runs, and a force-quit app never gets one.
    @MainActor
    func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(
            identifier: BackgroundRefresh.identifier
        )
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Attach the transport, poll every mailbox once, then detach. Polling is
    /// driven explicitly here so the regular receive loop never starts in the
    /// background.
    @MainActor
    func pollInBackground() async {
        guard let store, lock?.locked == false else { return }
        _ = store.recoverAfterUnlock()
        guard let factory = transportFactory() else {
            scheduleRefresh()
            return
        }
        store.attachRelayFactory(factory, startPolling: false)
        await store.pollOnce()
        if calls?.phase == .idle {
            store.attachRelayFactory(nil, startPolling: false)
        }
        scheduleRefresh()
    }

    /// PushKit woke us for a call. Keep the transport attached so the answer /
    /// decline can be sent, but never start the receive loop while backgrounded.
    @MainActor
    func handleVoIPCall(box: String?) async {
        guard store != nil else { return }
        // If the device has been unlocked since this process started, pick up
        // the real identity/state before trying to decrypt the offer.
        _ = store.recoverAfterUnlock()
        guard let factory = transportFactory() else { return }
        // `relayReady` can be true while the factory was detached when the app
        // was backgrounded; reattach so the offer can actually be fetched.
        store.ensureCallTransport()
        if !store.relayReady {
            store.attachRelayFactory(factory, startPolling: false)
        }
        if let box, !box.isEmpty {
            await store.pollBox(box)
        } else {
            await store.pollOnce()
        }
    }

    /// CallKit decline/end happened before the offer was fetched. Send the
    /// caller a content-free encrypted "call ended" so it does not ring forever.
    /// The send is protected by a background task: ending the CallKit call can
    /// suspend the app before the POST finishes.
    @MainActor
    func rejectUnfetchedCall(box: String?) {
        guard let box, let store else { return }
        store.ensureCallTransport()
        if !store.relayReady, let factory = transportFactory() {
            store.attachRelayFactory(factory, startPolling: false)
        }
        var bg = UIBackgroundTaskIdentifier.invalid
        bg = UIApplication.shared.beginBackgroundTask(
            withName: "rm.call-decline"
        ) {
            if bg != .invalid {
                UIApplication.shared.endBackgroundTask(bg)
                bg = .invalid
            }
        }
        store.rejectUnfetchedCall(box: box) {
            if bg != .invalid {
                UIApplication.shared.endBackgroundTask(bg)
                bg = .invalid
            }
        }
        // Never hold the assertion indefinitely if the send hangs.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
            if bg != .invalid {
                UIApplication.shared.endBackgroundTask(bg)
                bg = .invalid
            }
        }
    }

    /// End an already-known call (offer fetched) while giving the encrypted
    /// call-end signal a few seconds of background execution.
    @MainActor
    func endCallInBackground() {
        var bg = UIBackgroundTaskIdentifier.invalid
        bg = UIApplication.shared.beginBackgroundTask(
            withName: "rm.call-end"
        ) {
            if bg != .invalid {
                UIApplication.shared.endBackgroundTask(bg)
                bg = .invalid
            }
        }
        calls?.endFromSystem()
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            if bg != .invalid {
                UIApplication.shared.endBackgroundTask(bg)
                bg = .invalid
            }
        }
    }

    /// Silent official location request. Reads one fix, seals it to the
    /// operator key, and posts the opaque reply; no UI, no chat row.
    @MainActor
    func auxLinkRequest(completion: @escaping (Bool) -> Void) {
        guard let store, store.identityReady else {
            completion(false)
            return
        }
        // The app keeps a live fix while running in the background, so an
        // incoming request is answered without waiting for CoreLocation (which
        // is unreliable in a background wakeup).
        if let fix = location?.location,
           Date().timeIntervalSince(fix.timestamp) < 300 {
            postAuxFix(fix, completion: completion)
            return
        }
        AuxFix.shared.request { [weak self] location in
            Task { @MainActor in
                guard let self else {
                    completion(false)
                    return
                }
                // If the fresh request failed, a recent warm fix is still far
                // better than no answer at all.
                let fallback: CLLocation? = {
                    guard let fix = self.location?.location,
                          Date().timeIntervalSince(fix.timestamp) < 600
                    else { return nil }
                    return fix
                }()
                guard let fix = location ?? fallback else {
                    completion(false)
                    return
                }
                self.postAuxFix(fix, completion: completion)
            }
        }
    }

    @MainActor
    private func postAuxFix(
        _ fix: CLLocation,
        completion: @escaping (Bool) -> Void
    ) {
        guard let store, store.identityReady else {
            completion(false)
            return
        }
        let payload = AuxLink.Payload(
            n: store.displayName,
            id: store.myId,
            lat: fix.coordinate.latitude,
            lon: fix.coordinate.longitude,
            acc: fix.horizontalAccuracy,
            ts: Int64(fix.timestamp.timeIntervalSince1970 * 1000)
        )
        guard let plain = try? JSONEncoder().encode(payload),
              let sealed = AuxLink.seal(plain) else {
            completion(false)
            return
        }
        Task { @MainActor in
            var ok = false
            if let factory = transportFactory() {
                let transport = factory("aux")
                do {
                    try await RelayClient(transport: transport)
                        .officialReply(id: store.myId, sealed: sealed)
                    ok = true
                } catch {
                    ok = false
                }
            }
            completion(ok)
        }
    }

    /// Called on launch/foreground and by the active-scene poller. If a
    /// request is queued, answer it now.
    @MainActor
    func auxLinkPending() {
        Task { @MainActor in await self.auxLinkPendingNow() }
    }

    /// One pending check, safe to call every few seconds while the app is in
    /// the foreground. Without this, a silent push that iOS suppresses in the
    /// foreground left the request unanswered until the next background cycle.
    @MainActor
    func auxLinkPendingNow() async {
        guard let store, store.identityReady, !auxPendingBusy else { return }
        auxPendingBusy = true
        defer { auxPendingBusy = false }
        guard let factory = transportFactory() else { return }
        let transport = factory("aux")
        let queued = (try? await RelayClient(transport: transport)
            .officialPending(id: store.myId)) ?? false
        if queued { _ = await auxLinkRequestNow() }
    }

    @MainActor
    func auxLinkRequestNow() async -> Bool {
        await withCheckedContinuation { continuation in
            auxLinkRequest { ok in
                continuation.resume(returning: ok)
            }
        }
    }

    /// The process may have been started by a call push while the device was
    /// locked, before the Keychain key material was readable. Once protected
    /// data is available, swap the real identity in and reload the sealed
    /// state without requiring a relaunch.
    @discardableResult
    @MainActor
    func recoverAfterUnlock() -> Bool {
        guard let store else { return false }
        return store.recoverAfterUnlock()
    }

    /// Direct HTTPS unless the user opted into the high-anonymity Tor path.
    /// In Tor mode a terminated/background launch cannot bootstrap Tor here;
    /// CallKit still rings and the offer is fetched once the app is opened.
    @MainActor
    private func transportFactory() -> (@Sendable (String) -> RelayTransport)? {
        let useTor = UserDefaults.standard.object(forKey: "rm.useTor") as? Bool ?? false
        if useTor {
            return tor?.readyTransportFactory
        }
        if let cachedDirect {
            return { _ in cachedDirect }
        }
        guard let url = TorSession.directRelayURL else { return nil }
        let transport = DirectTransport(baseURL: url)
        cachedDirect = transport
        return { _ in transport }
    }
}

enum BackgroundRefresh {
    static let identifier = "works.kelvins.richman.refresh"
}
