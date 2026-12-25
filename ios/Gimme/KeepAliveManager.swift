import Foundation
import CoreLocation

/// Optional location-based keep-alive: while enabled, location updates keep
/// the Gimme process awake in the background so the download queue and
/// speeds stay live. Background URLSession downloads already continue
/// without this — keep-alive is purely "stay awake", at a battery cost.
///
/// Locations are discarded in the delegate callback: never stored, never
/// logged, never sent anywhere. This would not pass App Store review;
/// Gimme is sideload-only.
@MainActor
final class KeepAliveManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = KeepAliveManager()

    /// User toggle, persisted. Default off.
    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "gimmeKeepAlive")
            if enabled {
                start()
            } else {
                stop()
            }
        }
    }

    @Published private(set) var isRunning = false
    @Published private(set) var authorizationStatus: CLAuthorizationStatus

    private let locationManager = CLLocationManager()

    var statusText: String {
        if !enabled { return "Off" }
        switch authorizationStatus {
        case .authorizedAlways:
            return isRunning ? "On — Always" : "On"
        case .authorizedWhenInUse:
            return "Needs Always permission"
        case .denied, .restricted:
            return "Denied — enable in iOS Settings"
        case .notDetermined:
            return "Waiting for permission"
        @unknown default:
            return "Off"
        }
    }

    var isDenied: Bool {
        authorizationStatus == .denied || authorizationStatus == .restricted
    }

    override init() {
        enabled = UserDefaults.standard.bool(forKey: "gimmeKeepAlive")
        authorizationStatus = .notDetermined
        super.init()
        locationManager.delegate = self
        authorizationStatus = locationManager.authorizationStatus
        // Resume on launch if the toggle was left on and we're authorized.
        // Never prompt for permission just because the app launched.
        if enabled {
            start(requestPermission: false)
        }
    }

    private func start(requestPermission: Bool = true) {
        switch authorizationStatus {
        case .notDetermined:
            if requestPermission {
                // iOS requires When In Use first; Always is requested once
                // that is granted (see the delegate callback).
                locationManager.requestWhenInUseAuthorization()
            }
        case .authorizedWhenInUse:
            if requestPermission {
                locationManager.requestAlwaysAuthorization()
            }
            beginUpdates()
        case .authorizedAlways:
            beginUpdates()
        case .denied, .restricted:
            isRunning = false
        @unknown default:
            isRunning = false
        }
    }

    private func beginUpdates() {
        locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        locationManager.distanceFilter = 50
        locationManager.pausesLocationUpdatesAutomatically = false
        // Only claim background updates once Always authorization exists.
        locationManager.allowsBackgroundLocationUpdates =
            authorizationStatus == .authorizedAlways
        locationManager.showsBackgroundLocationIndicator = false
        locationManager.startUpdatingLocation()
        isRunning = true
    }

    private func stop() {
        locationManager.stopUpdatingLocation()
        isRunning = false
    }

    // MARK: - CLLocationManagerDelegate

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            self.authorizationStatus = status
            guard self.enabled else { return }
            switch status {
            case .authorizedWhenInUse:
                // Escalate to Always so updates survive backgrounding.
                self.locationManager.requestAlwaysAuthorization()
                self.beginUpdates()
            case .authorizedAlways:
                self.beginUpdates()
            case .denied, .restricted:
                self.stop()
            case .notDetermined:
                break
            @unknown default:
                break
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didUpdateLocations locations: [CLLocation]) {
        // Intentionally discarded. Keep-alive only needs the process awake;
        // coordinates are never stored, logged, or sent anywhere.
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didFailWithError error: Error) {
        // Transient location errors are fine; updates keep coming.
    }
}
