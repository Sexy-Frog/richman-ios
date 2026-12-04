import SwiftUI
import UIKit

/// Local profile icon. Stored as a JPEG in Application Support (which the app
/// excludes from backups) and never uploaded; contacts still see the name.
@MainActor
final class ProfileStore: ObservableObject {
    @Published private(set) var avatar: UIImage?

    private let fileURL: URL

    init() {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
        fileURL = base.appendingPathComponent("avatar.jpg", isDirectory: false)
        load()
    }

    func setAvatar(_ image: UIImage) {
        let resized = Self.resized(image, maxSide: 512)
        guard let data = resized.jpegData(compressionQuality: 0.85) else { return }
        do {
            // A profile photo is personal data: never leave it as a plain JPEG
            // in the container. MediaCipher's key is unlocked-only.
            let payload: Data
            if let sealed = MediaCipher.seal(data) {
                payload = sealed
            } else {
                #if targetEnvironment(simulator)
                payload = data
                #else
                return
                #endif
            }
            try payload.write(
                to: fileURL,
                options: [.atomic, .completeFileProtection]
            )
            PrivacyStorage.excludeFromBackup(fileURL)
            avatar = UIImage(data: data)
        } catch {
            // Keep the previous icon if the write fails.
        }
    }

    /// The Keychain key is unlocked-only, so a launch from a locked state
    /// starts with no avatar. Re-read it when the device becomes usable.
    func reload() { load() }

    func removeAvatar() {
        try? FileManager.default.removeItem(at: fileURL)
        avatar = nil
    }

    private func load() {
        guard let raw = try? Data(contentsOf: fileURL) else { return }
        let data = MediaCipher.isSealed(raw) ? MediaCipher.open(raw) : raw
        guard let data else { return }
        avatar = UIImage(data: data)
        // One-time migration for avatars written by older plaintext builds.
        if !MediaCipher.isSealed(raw), let sealed = MediaCipher.seal(data) {
            try? sealed.write(to: fileURL, options: [.atomic, .completeFileProtection])
            PrivacyStorage.excludeFromBackup(fileURL)
        }
    }

    private static func resized(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let side = max(image.size.width, image.size.height)
        guard side > maxSide else { return image }
        let scale = maxSide / side
        let target = CGSize(
            width: image.size.width * scale,
            height: image.size.height * scale
        )
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}
