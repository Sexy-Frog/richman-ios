import Foundation
import UIKit
import Vision

/// Decodes a QR from a photo library image (no camera needed).
enum QRCodeReader {
    static func decode(_ image: UIImage) async -> String? {
        guard let cgImage = image.cgImage else { return nil }
        return await withCheckedContinuation { continuation in
            let request = VNDetectBarcodesRequest { request, _ in
                let results = request.results as? [VNBarcodeObservation] ?? []
                let value = results.first {
                    $0.symbology == .qr
                }?.payloadStringValue
                continuation.resume(returning: value)
            }
            request.symbologies = [.qr]
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try VNImageRequestHandler(
                        cgImage: cgImage,
                        orientation: Self.orientation(image.imageOrientation),
                        options: [:]
                    ).perform([request])
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Photos carry their rotation in metadata, not in the pixels. Passing it
    /// to Vision is what makes a QR photographed sideways still decode.
    private static func orientation(
        _ orientation: UIImage.Orientation
    ) -> CGImagePropertyOrientation {
        switch orientation {
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        case .upMirrored: return .upMirrored
        case .downMirrored: return .downMirrored
        case .leftMirrored: return .leftMirrored
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }
}
