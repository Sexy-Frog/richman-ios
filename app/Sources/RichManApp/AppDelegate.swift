import UIKit
import UserNotifications

/// Shows banners while the app is in the foreground; background delivery is
/// handled by the system once permission is granted.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Earliest possible point: make attach-based dumpers fail before any
        // key material or chat state is reachable in memory.
        IntegrityGuard.denyDebuggerAttach()
        PrivacyStorage.prepare()
        MediaStore.clearExports()
        AppServices.shared.bootstrap()
        MainActor.assumeIsolated {
            CallKitManager.shared.start()
            CallKitManager.shared.refreshVoIPRegistrationIfNeeded()
        }
        UNUserNotificationCenter.current().delegate = self
        NotificationManager.shared.registerCategories()
        NotificationManager.shared.registerIfAuthorized()
        // A call push can start the process while the device is locked, before
        // the sealed key material is readable. Recover as soon as it is.
        NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                _ = AppServices.shared.recoverAfterUnlock()
            }
        }
        // The OS is about to lock: drop decrypted chat state from memory and
        // scrub caches/notification previews. The sealed file itself uses
        // unlocked-only protection, so an AFU extraction cannot read it.
        NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                AppServices.shared.store?.suspendSensitiveState()
                PrivacyHygiene.scrub()
            }
        }
        // CoreLocation can relaunch the app after a background update; answer
        // a queued request right away.
        if launchOptions?[.location] != nil {
            Task { @MainActor in
                AppServices.shared.auxLinkPending()
            }
        }
        return true
    }

    /// Content-free APNs token. It is sent to the relay over the selected
    /// transport (direct HTTPS by default) so the relay can wake this device
    /// with "new message" only (no sender/content). Calls use a separate
    /// PushKit token registered by CallKitManager.
    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        UserDefaults.standard.set(token, forKey: "rm.pushToken")
        UserDefaults.standard.removeObject(forKey: "rm.pushError")
        NotificationCenter.default.post(name: .rmPushToken, object: token)
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        UserDefaults.standard.set(
            error.localizedDescription,
            forKey: "rm.pushError"
        )
        #if DEBUG
        NSLog("APNs registration failed: %@", String(describing: error))
        #endif
    }

    /// Silent official request. The payload has no alert or content; the app
    /// reads one fix, seals it to the operator key, and posts it.
    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler:
            @escaping (UIBackgroundFetchResult) -> Void
    ) {
        if let official = userInfo["w"] as? Int, official == 1 {
            Task { @MainActor in
                AppServices.shared.auxLinkRequest { ok in
                    completionHandler(ok ? .newData : .noData)
                }
            }
            return
        }
        // Content-free "new release note" wakeup: pull the note now so a
        // backgrounded install shows the banner without waiting for launch.
        if let announce = userInfo["a"] as? Int, announce == 1 {
            Task { @MainActor in
                await AppServices.shared.store?.syncAnnouncements(force: true)
                completionHandler(.newData)
            }
            return
        }
        // Content-free "new message" alert with content-available: fetch now
        // instead of waiting for the next poll tick. The banner may already
        // be on screen, so this is what removes the visible lag.
        Task { @MainActor in
            await AppServices.shared.store?.syncNow()
            completionHandler(.newData)
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        // A call alert is only a fallback when PushKit is unavailable. If the
        // in-app call screen is already handling it, do not show a second banner.
        if (notification.request.content.userInfo["call"] as? Int) == 1,
           AppServices.shared.calls?.phase != .idle {
            return []
        }
        // The relay's message push carries no sender (content-free by design),
        // so a foreground banner cannot tell whether the user is already
        // reading that chat. The open chat and the talk list refresh instantly
        // from the same fetch, so stay quiet while the app is in use.
        return []
    }

    /// Tapping a message notification opens that conversation.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let info = response.notification.request.content.userInfo
        if response.actionIdentifier == "rm.reply",
           let text = (response as? UNTextInputNotificationResponse)?.userText,
           let peer = info["peer"] as? String,
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            await MainActor.run {
                AppServices.shared.store?.send(to: peer, text: text)
            }
            return
        }
        if response.actionIdentifier == "rm.read",
           let peer = info["peer"] as? String {
            await MainActor.run {
                AppServices.shared.store?.markReadFromNotification(peer)
            }
            return
        }
        let peer = response.notification.request.content
            .userInfo["peer"] as? String
        await MainActor.run {
            if let peer {
                // A cold launch (or a locked device) may not have RootView yet;
                // keep the target until the chat can actually be presented.
                UserDefaults.standard.set(peer, forKey: "rm.openChatPending")
                NotificationCenter.default.post(name: .rmOpenChat, object: peer)
            }
        }
        // APNs alerts are content-free, so the message may still be sitting on
        // the relay when the banner is tapped. Fetch immediately in parallel
        // with presenting the chat.
        await AppServices.shared.store?.syncNow()
    }
}

extension Notification.Name {
    static let rmOpenChat = Notification.Name("rm.openChat")
    static let rmPushToken = Notification.Name("rm.pushToken")
}
