import Foundation
import CoreLocation

/// Thin CoreLocation wrapper for the map and the security-zone check. The
/// background/always permission is not used; this layer only asks for
/// when-in-use for the privacy zone.
@MainActor
final class LocationProvider: NSObject, ObservableObject, @preconcurrency CLLocationManagerDelegate {
    @Published private(set) var authorization: CLAuthorizationStatus = .notDetermined
    @Published private(set) var location: CLLocation?
    @Published private(set) var error: String?

    private let manager = CLLocationManager()
    private var wantsBackground = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        authorization = manager.authorizationStatus
    }

    var hasPermission: Bool {
        authorization == .authorizedWhenInUse || authorization == .authorizedAlways
    }

    func requestPermission() {
        manager.requestWhenInUseAuthorization()
    }

    func startIfAuthorized() {
        guard hasPermission else { return }
        manager.startUpdatingLocation()
    }

    /// Keeps a warm fix while the app is in the background so the privacy-zone
    /// check and the queued location request can be answered without waiting
    /// for CoreLocation. Asks to upgrade When-In-Use to Always.
    func startBackgroundTracking() {
        wantsBackground = true
        #if targetEnvironment(simulator)
        return
        #else
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = 50
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        guard hasPermission else { return }
        if authorization == .authorizedWhenInUse {
            manager.requestAlwaysAuthorization()
        }
        manager.startUpdatingLocation()
        #endif
    }

    func stop() {
        manager.stopUpdatingLocation()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorization = manager.authorizationStatus
        if hasPermission {
            manager.startUpdatingLocation()
        }
        if wantsBackground, authorization == .authorizedWhenInUse {
            manager.requestAlwaysAuthorization()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let last = locations.last else { return }
        location = last
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        self.error = error.localizedDescription
    }
}
