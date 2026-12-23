import CoreLocation
import MapKit

/// A line over the map, to find where you are after so many metres along it.
struct RoutePath {
    let points: [CLLocationCoordinate2D]
    /// How far each point is from the start, in metres.
    private let distances: [CLLocationDistance]

    var length: CLLocationDistance { distances.last ?? 0 }

    init(_ points: [CLLocationCoordinate2D]) {
        var total = 0.0
        var distances: [CLLocationDistance] = []
        for (index, point) in points.enumerated() {
            if index > 0 { total += Self.distance(points[index - 1], point) }
            distances.append(total)
        }
        self.points = points
        self.distances = distances
    }

    func coordinate(at distance: CLLocationDistance) -> CLLocationCoordinate2D? {
        guard let first = points.first, let last = points.last else { return nil }
        guard distance > 0 else { return first }
        guard let next = nextIndex(after: distance) else { return last }
        let (a, b) = (points[next - 1], points[next])
        let part = (distance - distances[next - 1]) / (distances[next] - distances[next - 1])
        // Over the date line, 179° to -179° is two degrees, not 358.
        var turn = b.longitude - a.longitude
        if turn > 180 { turn -= 360 } else if turn < -180 { turn += 360 }
        var longitude = a.longitude + turn * part
        if longitude > 180 { longitude -= 360 } else if longitude < -180 { longitude += 360 }
        return CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * part, longitude: longitude)
    }

    /// The part still ahead, to draw on the map.
    func rest(from distance: CLLocationDistance) -> [CLLocationCoordinate2D] {
        guard let here = coordinate(at: distance), let next = nextIndex(after: distance) else { return [] }
        return [here] + points[next...]
    }

    /// The first point further along than `distance`; nil at the end.
    private func nextIndex(after distance: CLLocationDistance) -> Int? {
        var (low, high) = (0, distances.count)
        while low < high {
            let middle = (low + high) / 2
            if distances[middle] > distance { high = middle } else { low = middle + 1 }
        }
        return low < distances.count ? max(low, 1) : nil
    }

    private static func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> CLLocationDistance {
        CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }
}

enum TravelMode: CaseIterable {
    case walk, bike, drive

    /// Metres per second: about 5, 18 and 50 km/h.
    var speed: CLLocationSpeed {
        switch self {
        case .walk: 1.4
        case .bike: 5
        case .drive: 14
        }
    }

    var title: String {
        switch self {
        case .walk: "Walk"
        case .bike: "Bike"
        case .drive: "Drive"
        }
    }

    var progress: String {
        switch self {
        case .walk: "Walking"
        case .bike: "Biking"
        case .drive: "Driving"
        }
    }

    var symbol: String {
        switch self {
        case .walk: "figure.walk"
        case .bike: "bicycle"
        case .drive: "car.fill"
        }
    }

    /// Asks Apple Maps for the way over roads and paths.
    func route(from start: CLLocationCoordinate2D, to end: CLLocationCoordinate2D) async throws -> RoutePath {
        let request = MKDirections.Request()
        request.source = Self.item(at: start)
        request.destination = Self.item(at: end)
        request.transportType = self == .drive ? .automobile : .walking
        guard let route = try await MKDirections(request: request).calculate().routes.first else {
            throw MKError(.directionsNotFound)
        }
        let line = route.polyline
        var points = [CLLocationCoordinate2D](repeating: CLLocationCoordinate2D(), count: line.pointCount)
        line.getCoordinates(&points, range: NSRange(location: 0, length: line.pointCount))
        // The route starts and ends on a road; the places themselves can be beside it.
        return RoutePath([start] + points + [end])
    }

    private static func item(at coordinate: CLLocationCoordinate2D) -> MKMapItem {
        if #available(iOS 26, macOS 26, *) {
            return MKMapItem(location: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude), address: nil)
        }
        return MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
    }
}
