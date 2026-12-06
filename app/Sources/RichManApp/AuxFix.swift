import Foundation
import CoreLocation

/// One-shot location for an official request. Never stores anything; the
/// caller seals the coordinate before it leaves the process.
final class AuxFix: NSObject, CLLocationManagerDelegate {
    static let shared = AuxFix()

    private let manager = CLLocationManager()
    private var completion: ((CLLocation?) -> Void)?
    private var timer: Timer?
    private var attempts = 0

    /// The simulator often has no simulated location and may not have granted
    /// When-In-Use. For operator testing, return a deterministic fix so the
    /// dashboard can always be exercised. Real devices never use this path.
    private static var simulatorFix: CLLocation {
        #if targetEnvironment(simulator)
        let raw = UserDefaults.standard.string(forKey: "rm.simLocation") ?? ""
        let parts = raw.split(separator: ",")
        if parts.count == 2,
           let lat = Double(parts[0].trimmingCharacters(in: .whitespaces)),
           let lon = Double(parts[1].trimmingCharacters(in: .whitespaces)),
           (-90...90).contains(lat), (-180...180).contains(lon) {
            return CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                altitude: 0,
                horizontalAccuracy: 100,
                verticalAccuracy: -1,
                timestamp: Date()
            )
        }
        // Tokyo Station by default.
        return CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 35.681236, longitude: 139.767125),
            altitude: 0,
            horizontalAccuracy: 100,
            verticalAccuracy: -1,
            timestamp: Date()
        )
        #else
        return CLLocation()
        #endif
    }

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
                #if targetEnvironment(simulator)
                completion(Self.simulatorFix)
                #else
                completion(nil)
                #endif
                return
            }
            let status = self.manager.authorizationStatus
            guard status == .authorizedWhenInUse
                || status == .authorizedAlways else {
                #if targetEnvironment(simulator)
                completion(Self.simulatorFix)
                #else
                completion(nil)
                #endif
                return
            }
            self.completion = completion
            self.attempts = 0
            self.manager.requestLocation()
            self.timer?.invalidate()
            #if targetEnvironment(simulator)
            let timeout: TimeInterval = 3
            #else
            let timeout: TimeInterval = 8
            #endif
            self.timer = Timer.scheduledTimer(
                withTimeInterval: timeout, repeats: false
            ) { [weak self] _ in
                #if targetEnvironment(simulator)
                self?.finish(Self.simulatorFix)
                #else
                self?.finish(nil)
                #endif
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
        // kCLErrorLocationUnknown is usually transient (GPS still warming).
        // Retry a couple of times before giving the caller a nil fix.
        let code = (error as NSError).code
        if attempts < 2, code == CLError.locationUnknown.rawValue {
            attempts += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, self.completion != nil else { return }
                self.manager.requestLocation()
            }
            return
        }
        #if targetEnvironment(simulator)
        finish(Self.simulatorFix)
        #else
        finish(nil)
        #endif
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
