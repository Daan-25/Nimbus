import CoreLocation
import SwiftUI

/// The International Space Station: a place Teleport can go to that's never in the same spot.
enum SpaceStation {
    /// Both pass on the orbit the US Space Force measures a few times a day.
    private static let sources = [
        URL(string: "https://celestrak.org/NORAD/elements/gp.php?CATNR=25544&FORMAT=TLE")!,
        URL(string: "https://api.wheretheiss.at/v1/satellites/25544/tles?format=text")!,
    ]
    private static let savedKey = "stationOrbit", savedAtKey = "stationOrbitSavedAt"

    struct NotFound: LocalizedError {
        var errorDescription: String? {
            "Couldn't find out where the space station is. Check the internet connection and try again."
        }
    }

    /// Whether this is what someone means who searches for `text`.
    static func isMeant(by text: String) -> Bool {
        let text = text.lowercased()
        return text.split { !$0.isLetter }.contains("iss") || text.contains("space station") || text.contains("ruimtestation")
    }

    /// The orbit it's in now. Measured about a day ago, it's off by a second of flight or so. An
    /// older one drifts, but up to a week it will do when there's no internet.
    static func orbit() async throws -> Orbit {
        let defaults = UserDefaults.standard
        let saved = defaults.string(forKey: savedKey).flatMap(Orbit.init(twoLines:)).flatMap(recent)
        let savedAt = defaults.object(forKey: savedAtKey) as? Date ?? .distantPast
        if let saved, abs(savedAt.timeIntervalSinceNow) < 12 * 60 * 60 { return saved }

        for source in sources {
            guard let (data, _) = try? await URLSession.shared.data(for: URLRequest(url: source, timeoutInterval: 10)) else { continue }
            let text = String(decoding: data, as: UTF8.self)
            guard let orbit = Orbit(twoLines: text).flatMap(recent) else { continue }
            defaults.set(text, forKey: savedKey)
            defaults.set(Date.now, forKey: savedAtKey)
            return orbit
        }
        guard let saved else { throw NotFound() }
        return saved
    }

    private static func recent(_ orbit: Orbit) -> Orbit? {
        abs(orbit.epoch.timeIntervalSinceNow) < 7 * 24 * 60 * 60 ? orbit : nil
    }

    /// What it flies over: a country, a sea or a lake. Nil when Apple Maps doesn't say.
    static func name(below point: CLLocationCoordinate2D) async -> String? {
        let place = try? await CLGeocoder().reverseGeocodeLocation(
            CLLocation(latitude: point.latitude, longitude: point.longitude),
            preferredLocale: Locale(identifier: "en")
        ).first
        if let water = place?.inlandWater ?? place?.ocean {
            return water.hasPrefix("Lake") ? water : "the \(water)"
        }
        guard let country = place?.country else { return nil }
        let starts = ["United ", "Netherlands", "Philippines", "Bahamas", "Maldives", "Comoros", "Gambia", "Democratic "]
        let takesThe = starts.contains(where: country.hasPrefix) || country.hasSuffix("Republic") || country.hasSuffix("Islands")
        return takesThe ? "the \(country)" : country
    }
}

/// The station seen from above, flying up.
struct StationShape: Shape {
    static let size = CGSize(width: 332, height: 206)

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addRect(CGRect(x: -166, y: -4, width: 332, height: 8))
        for side in [-1.0, 1.0] {
            // Solar panels, in pairs on both sides of the beam.
            for x in [118.0, 152.0] {
                for y in [-103.0, 11.0] {
                    path.addRect(CGRect(x: side * x - 13, y: y, width: 12, height: 92))
                    path.addRect(CGRect(x: side * x + 1, y: y, width: 12, height: 92))
                }
            }
            // The radiators, and the panels of the Russian part.
            for x in [-13.0, -3.5, 6.0] { path.addRect(CGRect(x: side * 52 + x, y: 10, width: 7, height: 44)) }
            for y in [50.0, 66.0] { path.addRect(CGRect(x: side * 29 - 16, y: y, width: 32, height: 9)) }
        }
        // The modules people live in.
        path.addRoundedRect(in: CGRect(x: -9, y: -52, width: 18, height: 128), cornerSize: CGSize(width: 9, height: 9))
        path.addRoundedRect(in: CGRect(x: -40, y: -50, width: 80, height: 17), cornerSize: CGSize(width: 8, height: 8))

        let scale = min(rect.width / Self.size.width, rect.height / Self.size.height)
        return path.applying(CGAffineTransform(translationX: rect.midX, y: rect.midY).scaledBy(x: scale, y: scale))
    }
}
