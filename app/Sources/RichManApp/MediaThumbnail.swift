import Foundation
import UIKit
import ImageIO
import SwiftUI

extension MediaStore {
    /// Downsampled thumbnails for lists and chat bubbles. Decoding a 1600 px
    /// JPEG to draw a 40 pt avatar blocks the main thread; this keeps a small
    /// decoded copy in memory and builds it off the main queue.
    private static let thumbCache = NSCache<NSString, UIImage>()
    private static let thumbQueue = DispatchQueue(
        label: "works.kelvins.richman.thumb",
        qos: .userInitiated,
        attributes: .concurrent
    )

    static func thumbnail(named name: String, maxPixel: Int) -> UIImage? {
        let key = "\(name)@\(maxPixel)" as NSString
        if let hit = thumbCache.object(forKey: key) { return hit }
        let url = directory.appendingPathComponent(name)
        guard let raw = try? Data(contentsOf: url) else { return nil }
        let data: Data
        if MediaCipher.isSealed(raw) {
            guard let opened = MediaCipher.open(raw) else { return nil }
            data = opened
        } else {
            data = raw
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(
                  source, 0, options as CFDictionary
              ) else { return nil }
        let image = UIImage(cgImage: cg)
        thumbCache.setObject(image, forKey: key)
        return image
    }

    static func thumbnailAsync(
        named name: String, maxPixel: Int
    ) async -> UIImage? {
        await withCheckedContinuation { continuation in
            thumbQueue.async {
                continuation.resume(
                    returning: thumbnail(named: name, maxPixel: maxPixel)
                )
            }
        }
    }

    static func clearThumbnails() {
        thumbCache.removeAllObjects()
    }
}

/// Chat bubble image that decodes off the main thread.
struct MediaImageView: View {
    let name: String
    var maxPixel: Int = 720
    var maxWidth: CGFloat = 260
    var maxHeight: CGFloat = 190
    var onOpen: ((String) -> Void)? = nil

    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: maxWidth, maxHeight: maxHeight)
                    .clipShape(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .onTapGesture { onOpen?(name) }
            } else {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(RM.surfaceVariant)
                    .frame(width: maxWidth, height: maxHeight * 0.62)
                    .overlay {
                        Image(systemName: "photo")
                            .font(.system(size: 22))
                            .foregroundStyle(RM.onSurfaceVariant)
                    }
            }
        }
        .task(id: name) {
            image = await MediaStore.thumbnailAsync(
                named: name, maxPixel: maxPixel
            )
        }
    }
}
