import SwiftUI
import VisionKit

/// Camera QR scanner (device only; the Simulator has no camera). The parent
/// closes the sheet and feeds the payload into the normal invite validation.
struct QRScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        // `.accurate` uses the full-resolution stream: the invite QR carries a
        // long payload, and `.balanced` produced small, unreadable frames.
        let controller = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .accurate,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: true,
            isHighlightingEnabled: true
        )
        controller.delegate = context.coordinator
        context.coordinator.start(controller)
        return controller
    }

    func updateUIViewController(
        _ controller: DataScannerViewController, context: Context
    ) {
        context.coordinator.start(controller)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let parent: QRScannerView
        private var handled = false
        private var started = false
        private var retries = 0

        init(_ parent: QRScannerView) {
            self.parent = parent
        }

        @MainActor
        func start(_ controller: DataScannerViewController) {
            guard !started else { return }
            guard DataScannerViewController.isSupported,
                  DataScannerViewController.isAvailable else { return }
            started = true
            do {
                try controller.startScanning()
            } catch {
                started = false
                guard retries < 4 else { return }
                retries += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    [weak self, weak controller] in
                    guard let self, let controller else { return }
                    self.start(controller)
                }
            }
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            didAdd addedItems: [RecognizedItem],
            allItems: [RecognizedItem]
        ) {
            guard !handled else { return }
            for item in addedItems {
                if case .barcode(let barcode) = item,
                   let value = barcode.payloadStringValue {
                    handled = true
                    dataScanner.stopScanning()
                    parent.onCode(value)
                    return
                }
            }
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable
        ) {
            // Camera was interrupted (call, background). Try once more shortly.
            started = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                [weak self, weak dataScanner] in
                guard let self, let dataScanner else { return }
                self.start(dataScanner)
            }
        }
    }
}
