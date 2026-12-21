import CoreLocation
import Foundation

/// Turns the phone's location into a few words for Claude. Only used when the owner switches it on.
@MainActor
final class LocationHelper: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var latest: CLLocation?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    func askPermission() {
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
    }

    /// Follows along during a session, also while the phone is in a pocket.
    func start() {
        askPermission()
        manager.distanceFilter = 50
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        manager.startUpdatingLocation()
    }

    func stop() {
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        latest = nil
    }

    func describe() async -> String? {
        guard let latest else { return nil }
        let point = String(format: "%.4f, %.4f", latest.coordinate.latitude, latest.coordinate.longitude)
        guard let mark = try? await CLGeocoder().reverseGeocodeLocation(latest).first else { return point }
        let area = [mark.locality, mark.administrativeArea, mark.country].compactMap { $0 }
        let names = (mark.areasOfInterest ?? []) + area
        return names.isEmpty ? point : names.joined(separator: ", ") + " (\(point))"
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let newest = locations.last
        Task { @MainActor [weak self] in self?.latest = newest }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}
