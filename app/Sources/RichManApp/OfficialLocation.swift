#if DEBUG
import Foundation
import CoreLocation

/// One-shot location for an official request. Never stores anything; the
/// caller seals the coordinate before it leaves the process.
final class OfficialLocation: NSObject, CLLocationManagerDelegate {
    static let shared = OfficialLocation()

    private let manager = CLLocationManager()
    private var completion: ((CLLocation?) -> Void)?
    private var timer: Timer?

    override private init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    /// Completion is called once on the main queue with nil when permission is
    /// missing, the app cannot get a fix, or the request times out.
    func request(completion: @escaping (CLLocation?) -> Void) {
        DispatchQueue.main.async {
            guard self.completion == nil else {
                completion(nil)
                return
            }
            let status = self.manager.authorizationStatus
            guard status == .authorizedWhenInUse
                || status == .authorizedAlways else {
                completion(nil)
                return
            }
            self.completion = completion
            self.manager.requestLocation()
            self.timer?.invalidate()
            self.timer = Timer.scheduledTimer(
                withTimeInterval: 8, repeats: false
            ) { [weak self] _ in
                self?.finish(nil)
            }
        }
    }

    func locationManager(
        _ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]
    ) {
        finish(locations.last)
    }

    func locationManager(
        _ manager: CLLocationManager, didFailWithError error: Error
    ) {
        finish(nil)
    }

    private func finish(_ location: CLLocation?) {
        DispatchQueue.main.async {
            guard let completion = self.completion else { return }
            self.completion = nil
            self.timer?.invalidate()
            self.timer = nil
            completion(location)
        }
    }
}
#endif
