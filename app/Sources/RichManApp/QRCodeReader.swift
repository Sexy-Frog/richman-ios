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
                        cgImage: cgImage, options: [:]
                    ).perform([request])
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}
