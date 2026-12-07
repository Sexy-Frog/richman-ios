import Photos
import UIKit

/// Asks for the photo library permission at the moment the user opens the
/// photo picker. iOS shows its own sheet; we cannot preselect "Full access",
/// but requesting `.readWrite` is the only way the full-access case can happen.
enum PhotoAccess {
    static func requestIfNeeded(completion: (() -> Void)? = nil) {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .notDetermined else {
            completion?()
            return
        }
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in
            DispatchQueue.main.async { completion?() }
        }
    }
}
