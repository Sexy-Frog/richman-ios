import Foundation
import UIKit
import UserNotifications

/// Local banner for a release note that arrived while the app was in the
/// background. The note itself lives in the official chat; the banner only
/// nudges the user to open it (and then the App Store).
enum AnnouncementNotifier {
    static func postIfBackground(version: String) {
        guard UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        content.title = "TENKI \(version) を公開しました"
        content.body = "タップして更新内容を確認"
        content.sound = .default
        content.threadIdentifier = "official"
        content.userInfo = ["peer": "official"]
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(
                identifier: "announce-\(version)",
                content: content,
                trigger: nil
            )
        )
    }
}
