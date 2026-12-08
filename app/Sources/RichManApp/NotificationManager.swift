import Foundation
import UIKit
import UserNotifications

/// Local notifications plus content-free APNs wakeups. Message previews respect
/// the "通知に本文を表示" setting; the relay never sees notification content.
final class NotificationManager {
    static let shared = NotificationManager()

    private let center = UNUserNotificationCenter.current()

    /// Reading the app state off the main thread is not allowed.
    private var isAppActive: Bool {
        if Thread.isMainThread {
            return UIApplication.shared.applicationState == .active
        }
        return DispatchQueue.main.sync {
            UIApplication.shared.applicationState == .active
        }
    }

    func requestAuthorization() {
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            guard granted else { return }
            DispatchQueue.main.async {
                UIApplication.shared.registerForRemoteNotifications()
            }
        }
    }

    /// Register for APNs when permission was already granted on a previous run.
    static let messageCategory = "rm.message"

    /// Inline reply / mark read on the banner, like Signal's notification
    /// actions. Registered once at launch.
    func registerCategories() {
        let reply = UNTextInputNotificationAction(
            identifier: "rm.reply",
            title: "返信",
            options: [],
            textInputButtonTitle: "送信",
            textInputPlaceholder: "メッセージ"
        )
        let read = UNNotificationAction(
            identifier: "rm.read", title: "既読にする", options: []
        )
        let category = UNNotificationCategory(
            identifier: Self.messageCategory,
            actions: [reply, read],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category])
    }

    func registerIfAuthorized() {
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized ||
                  settings.authorizationStatus == .provisional else { return }
            DispatchQueue.main.async {
                UIApplication.shared.registerForRemoteNotifications()
            }
        }
    }

    func message(from name: String, preview: String?, peerId: String? = nil) {
        let content = UNMutableNotificationContent()
        // Never expose the body on the lock screen or in the background.
        // Only the foreground app (the user is already looking at it) may
        // show a preview when the setting is on.
        let showPreview = UserDefaults.standard.bool(forKey: "rm.preview")
            && isAppActive
        content.title = showPreview ? name : "TENKI"
        content.body = showPreview ? (preview ?? "新しいメッセージ") : "新しいメッセージ"
        content.sound = notificationSound(for: peerId)
        content.categoryIdentifier = Self.messageCategory
        if let peerId { content.userInfo["peer"] = peerId }
        add(content)
    }

    func incomingCall(from name: String) {
        let content = UNMutableNotificationContent()
        let showPreview = UserDefaults.standard.bool(forKey: "rm.preview")
            && isAppActive
        content.title = "着信"
        content.body = showPreview ? "\(name) さんから着信" : "着信があります"
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        add(content)
    }

    /// Bundled tone chosen in 設定 → 通知, or the system default.
    private func notificationSound(for peerId: String?) -> UNNotificationSound? {
        guard sound(for: peerId) else { return nil }
        var name = UserDefaults.standard.string(forKey: "rm.soundName") ?? ""
        if let peerId,
           let perChat = UserDefaults.standard.string(
               forKey: "rm.soundName.\(peerId)"
           ) {
            name = perChat
        }
        if name == "none" { return nil }
        if name.isEmpty { return .default }
        return UNNotificationSound(named: UNNotificationSoundName(name))
    }

    /// Global toggle plus an optional per-chat override.
    private func sound(for peerId: String?) -> Bool {
        let defaults = UserDefaults.standard
        if let peerId,
           let per = defaults.object(forKey: "rm.sound.\(peerId)") as? Bool {
            return per
        }
        return defaults.object(forKey: "rm.sound") as? Bool ?? true
    }

    /// Muted chats can nudge the user once after an hour if the setting is on.
    func scheduleUnreadReminder(peerId: String, name: String) {
        guard UserDefaults.standard.object(
            forKey: "rm.reminder.\(peerId)"
        ) as? Bool ?? false else { return }
        let content = UNMutableNotificationContent()
        content.title = "未読のメッセージ"
        content.body = "\(name) に未読のメッセージがあります"
        content.sound = notificationSound(for: peerId)
        content.userInfo["peer"] = peerId
        let trigger = UNTimeIntervalNotificationTrigger(
            timeInterval: 3600, repeats: false
        )
        center.add(UNNotificationRequest(
            identifier: "rm.reminder.\(peerId)",
            content: content,
            trigger: trigger
        ))
    }

    func cancelUnreadReminder(peerId: String) {
        center.removePendingNotificationRequests(
            withIdentifiers: ["rm.reminder.\(peerId)"]
        )
    }

    private func add(_ content: UNMutableNotificationContent) {
        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        center.add(request)
    }
}
