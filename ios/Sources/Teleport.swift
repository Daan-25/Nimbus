import CoreLocation
import MapKit
import Observation
import SwiftUI

/// Teleport: makes this device report a place of your choosing, in every app. The engine
/// holds the location through a developer connection, which only lasts while Nimbus runs,
/// so Nimbus asks to keep running in the background, as a navigation app does.
@MainActor @Observable
final class Teleport: NSObject, CLLocationManagerDelegate {
    static let shared = Teleport()

    enum State: Equatable {
        case off
        case moving
        case active
        case failed(String)
    }

    private(set) var state = State.off
    /// The place the device is held at, or about to be.
    private(set) var place: CLLocationCoordinate2D?
    private(set) var placeName: String?

    /// A journey from one place to another, at the pace of someone walking, biking or driving.
    struct Trip {
        let path: RoutePath
        let mode: TravelMode
        let destination: CLLocationCoordinate2D
        let name: String?
        var travelled: CLLocationDistance = 0
        var isPaused = false

        var remaining: CLLocationDistance { max(path.length - travelled, 0) }
        var timeLeft: TimeInterval { remaining / mode.speed }
    }

    private(set) var trip: Trip?
    /// The orbit of the space station, while the device flies along with it.
    private(set) var station: Orbit?
    /// Where the device was held before it went aboard.
    private var ground: (place: CLLocationCoordinate2D, name: String?)?
    private(set) var isFindingRoute = false
    /// Why there's no trip to the place that was picked.
    var routeProblem: String?

    private let locations = CLLocationManager()
    private var watchdog: Task<Void, Never>?
    private var travel: Task<Void, Never>?
    /// The last request to move the device or put it back. Each waits for the one before it, so
    /// a place that was still under way can't undo a later stop.
    private var lastRequest: Task<Void, Never>?

    override init() {
        super.init()
        locations.delegate = self
        locations.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        locations.distanceFilter = CLLocationDistanceMax
        locations.pausesLocationUpdatesAutomatically = false
    }

    var isActive: Bool { state == .active }

    /// Moves the device to a place.
    func go(to coordinate: CLLocationCoordinate2D, name: String?, udid: String) {
        move(to: coordinate, name: name, aboard: nil, udid: udid)
    }

    private func move(to coordinate: CLLocationCoordinate2D, name: String?, aboard orbit: Orbit?, udid: String) {
        guard state != .moving else { return }
        let step = travel
        endTrip()
        station = orbit
        state = .moving
        place = coordinate
        placeName = name
        if locations.authorizationStatus == .notDetermined {
            locations.requestWhenInUseAuthorization()
        }
        request {
            await step?.value
            let error = await Self.teleport(udid: udid, to: coordinate)
            if let error {
                self.endTrip()
                self.state = .failed(error)
                self.stayAwake(false)
            } else {
                self.state = .active
                self.stayAwake(true)
                self.watch(udid: udid)
                if let orbit { self.travel = Task { await self.follow(orbit, udid: udid) } }
            }
        }
    }

    private func request(_ work: @escaping @MainActor () async -> Void) {
        let before = lastRequest
        lastRequest = Task {
            await before?.value
            await work()
        }
    }

    /// Puts the device back on its real location.
    func stop() {
        let busy = [watchdog, travel]
        endTrip()
        watchdog?.cancel()
        watchdog = nil
        stayAwake(false)
        state = .off
        request {
            for task in busy { await task?.value }
            await Task.detached { nimbus_teleport_stop() }.value
        }
    }

    // MARK: Travelling

    /// Travels to a place from where the device is held now, over roads and paths.
    func travel(to destination: CLLocationCoordinate2D, name: String?, mode: TravelMode, udid: String) {
        guard isActive, let start = place, !isFindingRoute else { return }
        endTrip()
        isFindingRoute = true
        routeProblem = nil
        Task {
            defer { isFindingRoute = false }
            do {
                let path = try await mode.route(from: start, to: destination)
                // Moved or stopped while Apple Maps was looking.
                guard isActive, place == start else { return }
                trip = Trip(path: path, mode: mode, destination: destination, name: name)
                travel = Task { await follow(udid: udid) }
            } catch {
                routeProblem = (error as NSError).localizedFailureReason ?? error.localizedDescription
            }
        }
    }

    func pauseOrResume() { trip?.isPaused.toggle() }

    /// Ends the trip. The device stays where it got to.
    func endTrip() {
        travel?.cancel()
        travel = nil
        if trip != nil { placeName = nil }
        trip = nil
        station = nil
        ground = nil
        routeProblem = nil
    }

    /// Moves the device along the trip, about once a second.
    private func follow(udid: String) async {
        var last = Date.now
        while !Task.isCancelled, var current = trip {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            // By the clock, as a step can take longer. But not a leap after a long wait.
            let passed = min(Date.now.timeIntervalSince(last), 3)
            last = .now
            guard let latest = trip else { return }
            current = latest
            if current.isPaused { continue }

            current.travelled = min(current.travelled + current.mode.speed * passed, current.path.length)
            guard let next = current.path.coordinate(at: current.travelled) else { return endTrip() }
            if let error = await Self.teleport(udid: udid, to: next) {
                guard !Task.isCancelled else { return }
                lose(error)
                return
            }
            guard !Task.isCancelled else { return }
            place = next
            placeName = nil
            trip?.travelled = current.travelled
            if current.remaining == 0 {
                trip = nil
                travel = nil
                placeName = current.name
                return
            }
        }
    }

    // MARK: The space station

    /// Takes the device to the space station and keeps it there, at the speed it flies.
    func board(_ orbit: Orbit, udid: String) {
        guard state != .moving else { return }
        let before = isActive ? place.map { (place: $0, name: placeName) } : nil
        move(to: orbit.position(at: .now).coordinate, name: "the ISS", aboard: orbit, udid: udid)
        ground = before
    }

    /// Back to where the device was held before, or else to its real location.
    func returnToEarth(udid: String?) {
        if let ground, let udid {
            go(to: ground.place, name: ground.name, udid: udid)
        } else {
            stop()
        }
    }

    /// Moves the device along with the station, about once a second.
    private func follow(_ orbit: Orbit, udid: String) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            let next = orbit.position(at: .now).coordinate
            if let error = await Self.teleport(udid: udid, to: next) {
                guard !Task.isCancelled else { return }
                lose(error)
                return
            }
            guard !Task.isCancelled else { return }
            place = next
        }
    }

    // MARK: The connection

    private func lose(_ error: String) {
        endTrip()
        watchdog?.cancel()
        state = .failed("Lost the connection, so this device is back on its real location. \(error)")
        stayAwake(false)
    }

    func dismissFailure() {
        if case .failed = state { state = .off }
    }

    private nonisolated static func teleport(udid: String, to coordinate: CLLocationCoordinate2D) async -> String? {
        await Task.detached {
            var error: UnsafeMutablePointer<CChar>?
            let succeeded = nimbus_teleport(udid, coordinate.latitude, coordinate.longitude, &error)
            guard !succeeded else { return nil }
            defer { nimbus_free_string(error) }
            return error.map { String(cString: $0) } ?? "Teleport didn't work."
        }.value
    }

    /// The connection can drop, when the VPN reconnects for one. Then the device is back on
    /// its real location, so Nimbus connects again and puts it back.
    private func watch(udid: String) {
        watchdog?.cancel()
        watchdog = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled, state == .active, let place else { return }
                if nimbus_teleport_active() { continue }
                // A trip sets the next place itself, and connects again for it. So does the station.
                if let trip, !trip.isPaused { continue }
                if station != nil { continue }
                if let error = await Self.teleport(udid: udid, to: place) {
                    guard !Task.isCancelled else { return }
                    lose(error)
                    return
                }
            }
        }
    }

    /// Keeps Nimbus running in the background while the device is held at a place: iOS lets
    /// an app that follows the location keep running. The arrow in the status bar shows it.
    private func stayAwake(_ awake: Bool) {
        if awake {
            locations.allowsBackgroundLocationUpdates = true
            locations.showsBackgroundLocationIndicator = true
            locations.startUpdatingLocation()
        } else {
            locations.stopUpdatingLocation()
            locations.allowsBackgroundLocationUpdates = false
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {}
    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            if self.isActive { self.stayAwake(true) }
        }
    }

    /// Whether Nimbus may keep running in the background to hold the place.
    var canStayAwake: Bool {
        switch locations.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse: true
        default: false
        }
    }
}
