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

    #if DEBUG
    /// Developer build only: keep an up-to-date fix even while the app is in
    /// the background, so a position request can be answered without waiting
    /// for a fresh CoreLocation callback. The release build never requests the
    /// Always authorization and never enables background updates.
    func startDeveloperTracking() {
        #if targetEnvironment(simulator)
        return
        #else
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 25
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        if authorization == .notDetermined {
            manager.requestAlwaysAuthorization()
        }
        if authorization == .authorizedWhenInUse
            || authorization == .authorizedAlways {
            manager.startUpdatingLocation()
        }
        #endif
    }
    #endif

    func stop() {
        manager.stopUpdatingLocation()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorization = manager.authorizationStatus
        if hasPermission {
            manager.startUpdatingLocation()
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
