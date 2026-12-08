import Foundation
import UIKit
import AVFoundation
import CallKit
import PushKit
import UserNotifications

/// PushKit + CallKit integration.
///
/// A content-free VoIP push (the destination mailbox only) wakes the app even
/// after it was terminated, reports a native incoming call immediately, and
/// then the encrypted offer is fetched over the normal relay path. The relay
/// never sees the caller or the offer. Typing/read/call-control signals remain
/// silent; only a call offer produces this ring.
@MainActor
final class CallKitManager: NSObject {
    static let shared = CallKitManager()

    private var provider: CXProvider?
    /// True once iOS accepted a reportNewIncomingCall for callUUID, even if
    /// the app-level active flag has since been cleared.
    private var reportedCall = false
    private var registry: PKPushRegistry?
    private var callUUID = UUID()
    private var activeSystemCall = false
    private var generation = 0
    private var started = false
    private var pendingBox: String?
    private var handoffFromApp = false

    var isRinging: Bool { activeSystemCall }

    /// PushKit can invalidate a VoIP token (for example after a push that was
    /// not reported to CallKit). Ask again when the stored token is missing;
    /// re-setting `desiredPushTypes` is the documented way to get a new one.
    func refreshVoIPRegistrationIfNeeded() {
        guard started, let registry else { return }
        let token = UserDefaults.standard.string(forKey: "rm.voipToken") ?? ""
        guard token.isEmpty else { return }
        registry.desiredPushTypes = []
        registry.desiredPushTypes = [.voIP]
    }

    func start() {
        guard !started else { return }
        started = true

        let config = CXProviderConfiguration(localizedName: "TENKI")
        config.supportsVideo = false
        config.maximumCallGroups = 1
        config.maximumCallsPerCallGroup = 1
        config.supportedHandleTypes = [.generic]
        let provider = CXProvider(configuration: config)
        provider.setDelegate(self, queue: .main)
        self.provider = provider

        let registry = PKPushRegistry(queue: .main)
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
        self.registry = registry
    }

    /// Update the native call screen with the decrypted display name.
    func updateCaller(name: String) {
        guard activeSystemCall, let provider else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: trimmed)
        update.localizedCallerName = trimmed
        update.hasVideo = false
        provider.reportCall(with: callUUID, updated: update)
    }

    /// The user answered from the in-app call screen while CallKit was also
    /// ringing. Dismiss the system ringing call; the app's audio engine owns
    /// the call from here.
    func answerFromApp() {
        guard activeSystemCall else { return }
        activeSystemCall = false
        reportedCall = false
        pendingBox = nil
        handoffFromApp = true
        AppServices.shared.calls?.setUsesSystemUI(false)
        provider?.reportCall(
            with: callUUID,
            endedAt: Date(),
            reason: .answeredElsewhere
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            [weak self] in self?.handoffFromApp = false
        }
    }

    /// Report the system call as ended even if the active flag was already
    /// cleared (in-app hangup racing CallKit).
    func reportEndedIfNeeded() {
        guard reportedCall else { return }
        reportedCall = false
        activeSystemCall = false
        provider?.reportCall(
            with: callUUID, endedAt: Date(), reason: .remoteEnded
        )
    }

    /// Called by CallStore after the call is torn down.
    func callEnded() {
        generation += 1
        AppServices.shared.calls?.setUsesSystemUI(false)
        guard reportedCall else { return }
        reportedCall = false
        activeSystemCall = false
        pendingBox = nil
        provider?.reportCall(
            with: callUUID,
            endedAt: Date(),
            reason: .remoteEnded
        )
    }

    // MARK: incoming

    private func reportIncoming(box: String?) {
        // Apple requires every VoIP push to be reported to CallKit. If the
        // store is not ready, still report (and end) a call: a missing report
        // makes iOS invalidate the VoIP token and stop delivering calls.
        guard let provider else { return }
        guard let calls = AppServices.shared.calls else {
            let uuid = UUID()
            let update = CXCallUpdate()
            update.remoteHandle = CXHandle(type: .generic, value: "TENKI")
            update.localizedCallerName = "TENKI"
            provider.reportNewIncomingCall(with: uuid, update: update) { _ in
                provider.reportCall(with: uuid, endedAt: Date(), reason: .failed)
            }
            return
        }
        // If a call is already ringing, re-report the same call (and let
        // CallStore answer "busy" to the second offer) instead of silently
        // dropping it.
        if activeSystemCall {
            let update = CXCallUpdate()
            update.remoteHandle = CXHandle(type: .generic, value: "TENKI")
            update.localizedCallerName = "TENKI"
            provider.reportNewIncomingCall(with: callUUID, update: update) { _ in }
            Task { @MainActor in
                await AppServices.shared.handleVoIPCall(box: box)
            }
            return
        }

        callUUID = UUID()
        generation += 1
        let thisGeneration = generation
        pendingBox = box

        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: "TENKI")
        update.localizedCallerName = "TENKI"
        update.hasVideo = false
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false

        let alreadyHandling = AppServices.shared.calls?.phase == .incoming
            || AppServices.shared.calls?.phase == .active
        activeSystemCall = true
        calls.setUsesSystemUI(!alreadyHandling)

        provider.reportNewIncomingCall(with: callUUID, update: update) {
            [weak self] error in
            guard let self else { return }
            if error != nil {
                DispatchQueue.main.async {
                    self.activeSystemCall = false
                    self.reportedCall = false
                    calls.setUsesSystemUI(false)
                }
                return
            }
            self.reportedCall = true
            // Fetch the encrypted offer so the caller name and signalling are
            // available before the user answers.
            Task { @MainActor in
                await AppServices.shared.handleVoIPCall(box: box)
            }
        }

        // If the relay/network never delivers the offer, do not leave the
        // native call screen ringing forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self] in
            guard let self,
                  self.generation == thisGeneration,
                  self.activeSystemCall else { return }
            if calls.phase == .idle || calls.phase == .ended {
                AppServices.shared.rejectUnfetchedCall(box: self.pendingBox)
                calls.endFromSystem()
            }
        }
    }
}

// MARK: - PushKit

extension CallKitManager: PKPushRegistryDelegate {
    func pushRegistry(
        _ registry: PKPushRegistry,
        didUpdate credentials: PKPushCredentials,
        for type: PKPushType
    ) {
        let token = credentials.token
            .map { String(format: "%02x", $0) }
            .joined()
        UserDefaults.standard.set(token, forKey: "rm.voipToken")
        NotificationCenter.default.post(name: .rmVoIPToken, object: token)
    }

    func pushRegistry(
        _ registry: PKPushRegistry,
        didInvalidatePushTokenFor type: PKPushType
    ) {
        UserDefaults.standard.removeObject(forKey: "rm.voipToken")
        NotificationCenter.default.post(name: .rmVoIPToken, object: "")
        // Without a live VoIP token calls cannot ring; request a new one now.
        DispatchQueue.main.async { [weak self] in
            self?.refreshVoIPRegistrationIfNeeded()
        }
    }

    func pushRegistry(
        _ registry: PKPushRegistry,
        didReceiveIncomingPushWith payload: PKPushPayload,
        for type: PKPushType,
        completion: @escaping () -> Void
    ) {
        // Every VoIP push must be reported to CallKit immediately.
        let box = payload.dictionaryPayload["box"] as? String
        reportIncoming(box: box)
        completion()
    }
}

// MARK: - CallKit

extension CallKitManager: CXProviderDelegate {
    func providerDidReset(_ provider: CXProvider) {
        if handoffFromApp { handoffFromApp = false; return }
        activeSystemCall = false
        reportedCall = false
        AppServices.shared.calls?.setUsesSystemUI(false)
        AppServices.shared.calls?.endFromSystem()
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        action.fulfill()
        let answeredGeneration = generation
        // The encrypted offer may not be decrypted yet (the app was just
        // launched by the push). `acceptWhenOffered` connects as soon as it is.
        AppServices.shared.calls?.acceptFromSystem()
        // If the encrypted offer never arrives (offline / terminated before the
        // fetch), do not leave the caller ringing forever.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard self.generation == answeredGeneration,
                  self.activeSystemCall,
                  AppServices.shared.calls?.phase == .idle else { return }
            AppServices.shared.rejectUnfetchedCall(box: self.pendingBox)
            AppServices.shared.calls?.endFromSystem()
        }
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        action.fulfill()
        if handoffFromApp {
            handoffFromApp = false
            return
        }
        if AppServices.shared.calls?.phase == .idle {
            // The offer was never fetched. Tell the caller (retried inside a
            // background task), then end locally a moment later so the POST
            // starts before the app can be suspended.
            AppServices.shared.rejectUnfetchedCall(box: pendingBox)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                AppServices.shared.calls?.endFromSystem()
            }
            return
        }
        AppServices.shared.endCallInBackground()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        AppServices.shared.calls?.setMutedFromSystem(action.isMuted)
        action.fulfill()
    }

    func provider(
        _ provider: CXProvider,
        perform action: CXSetHeldCallAction
    ) {
        action.fulfill()
    }

    func provider(
        _ provider: CXProvider,
        didActivate audioSession: AVAudioSession
    ) {
        // CallKit owns activation; make sure the voice route is configured
        // before CallAudioEngine starts.
        try? audioSession.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.allowBluetoothHFP]
        )
        WebRTCCall.audioSessionActivated(audioSession)
        AppServices.shared.calls?.refreshAudioRoute()
    }

    func provider(
        _ provider: CXProvider, didDeactivate audioSession: AVAudioSession
    ) {
        WebRTCCall.audioSessionDeactivated(audioSession)
    }
}

extension Notification.Name {
    static let rmVoIPToken = Notification.Name("rm.voipToken")
}
