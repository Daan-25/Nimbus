import CoreLocation
import Observation
import Foundation

/// Places saved in Teleport, to get back to with a tap.
@MainActor @Observable
final class Favorites {
    static let shared = Favorites()

    struct Place: Codable, Identifiable {
        var id = UUID()
        let name: String
        let latitude: Double
        let longitude: Double

        var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
    }

    private static let key = "favoritePlaces"

    private(set) var places: [Place] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(places), forKey: Self.key) }
    }

    private init() {
        places = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([Place].self, from: $0) } ?? []
    }

    /// Saves a place. The same name again replaces the old one.
    func add(_ name: String, at coordinate: CLLocationCoordinate2D) {
        var name = name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { name = String(format: "%.4f, %.4f", coordinate.latitude, coordinate.longitude) }
        let place = Place(name: name, latitude: coordinate.latitude, longitude: coordinate.longitude)
        places = (places.filter { $0.name != name } + [place])
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func remove(_ place: Place) {
        places.removeAll { $0.id == place.id }
    }
}
