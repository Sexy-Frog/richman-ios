import Foundation
import UserNotifications

/// Anti-forensics housekeeping for a seized device: remove everything the app
/// wrote outside its sealed stores (network caches, map tiles, thumbnails,
/// exported/shared media and temporary files). Called at launch, when the app
/// leaves the foreground, and when the PIN lock engages, so a snapshot taken
/// later cannot recover visited places, shared images or invite cards.
enum PrivacyHygiene {
    static func scrub() {
        URLCache.shared.removeAllCachedResponses()
        clearTemporary()
        MapProxy.shared.clearCache()
        MediaStore.clearExports()
        MediaStore.clearThumbnails()
        MediaStore.clearImageCache()
        // Notification previews (when enabled) are persisted by the system in
        // Notification Center and survive message deletion. Drop them whenever
        // the app leaves the foreground or locks.
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()
        center.removeAllPendingNotificationRequests()
    }

    /// Temporary files: invite cards, Quick Look copies, share sheets.
    static func clearTemporary() {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
        guard let items = try? fm.contentsOfDirectory(
            at: tmp, includingPropertiesForKeys: nil
        ) else { return }
        for item in items {
            try? fm.removeItem(at: item)
        }
    }
}
