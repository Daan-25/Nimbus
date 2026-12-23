import MapKit
import SwiftUI

/// The Teleport tab: a map to pick a place, and a button to go there.
struct TeleportView: View {
    @Environment(PhoneModel.self) private var model
    @State private var teleport = Teleport.shared
    @State private var camera = MapCameraPosition.automatic
    @State private var picked: CLLocationCoordinate2D?
    @State private var pickedName: String?
    @State private var search = ""
    @State private var results: [MKMapItem] = []
    @State private var favorites = Favorites.shared
    @State private var isNaming = false
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            MapReader { map in
                Map(position: $camera) {
                    if let trip = teleport.trip {
                        MapPolyline(coordinates: trip.path.rest(from: trip.travelled))
                            .stroke(.blue, lineWidth: 5)
                        Marker(trip.name ?? "Destination", coordinate: trip.destination)
                    }
                    if teleport.isActive, let place = teleport.place {
                        Marker(teleport.placeName ?? "This device", systemImage: teleport.trip?.mode.symbol ?? "location.fill", coordinate: place)
                            .tint(.blue)
                    }
                    if let newPlace {
                        Marker(pickedName ?? "Here", coordinate: newPlace)
                    }
                }
                .onTapGesture { point in
                    if let coordinate = map.convert(point, from: .local) {
                        pick(coordinate, name: nil)
                    }
                }
            }
            .overlay(alignment: .top) { searchResults }
            .safeAreaInset(edge: .bottom) { panel }
            .toolbar { ToolbarItem(placement: .topBarTrailing) { favoritesMenu } }
            .alert("Name this place", isPresented: $isNaming) {
                TextField("Name", text: $newName)
                Button("Save") {
                    if let place = savable { favorites.add(newName, at: place) }
                }
                Button("Cancel", role: .cancel) {}
            }
            .onChange(of: teleport.trip == nil) { showTrip() }
            .navigationTitle("Teleport")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, prompt: "Search for a place")
            .onSubmit(of: .search) { Task { await find() } }
            .onChange(of: search) { if search.isEmpty { results = [] } }
        }
    }

    @ViewBuilder private var searchResults: some View {
        if !results.isEmpty {
            List(results, id: \.self) { item in
                Button {
                    pick(Self.coordinate(of: item), name: item.name)
                    show(Self.coordinate(of: item))
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name ?? "Place")
                        if let address = Self.address(of: item) {
                            Text(address).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .foregroundStyle(.primary)
            }
            .listStyle(.plain)
            .frame(maxHeight: 280)
        }
    }

    /// The place that was picked, unless the device is there or on its way.
    private var newPlace: CLLocationCoordinate2D? {
        guard let picked, picked != teleport.trip?.destination else { return nil }
        return teleport.isActive && picked == teleport.place ? nil : picked
    }

    private func pick(_ coordinate: CLLocationCoordinate2D, name: String?) {
        picked = coordinate
        pickedName = name
        results = []
        teleport.routeProblem = nil
    }

    private func show(_ coordinate: CLLocationCoordinate2D) {
        withAnimation(.easeInOut(duration: 1.8)) {
            camera = .region(MKCoordinateRegion(center: coordinate, latitudinalMeters: 4000, longitudinalMeters: 4000))
        }
    }

    /// Shows the whole way when a trip starts.
    private func showTrip() {
        guard let points = teleport.trip?.path.points else { return }
        let area = MKPolyline(coordinates: points, count: points.count).boundingMapRect
        withAnimation { camera = .rect(area.insetBy(dx: -area.width * 0.2 - 500, dy: -area.height * 0.2 - 500)) }
    }

    // MARK: Favorites

    /// What the star saves: the picked place, or else where the device is.
    private var savable: CLLocationCoordinate2D? { newPlace ?? (teleport.isActive ? teleport.place : nil) }

    private var favoritesMenu: some View {
        Menu {
            ForEach(favorites.places) { place in
                Button(place.name) {
                    pick(place.coordinate, name: place.name)
                    show(place.coordinate)
                }
            }
            Divider()
            Button("Save This Place…", systemImage: "plus") {
                newName = (newPlace == nil ? teleport.placeName : pickedName) ?? ""
                isNaming = true
            }
            .disabled(savable == nil)
            if !favorites.places.isEmpty {
                Menu("Remove", systemImage: "trash") {
                    ForEach(favorites.places) { place in
                        Button(place.name, role: .destructive) { favorites.remove(place) }
                    }
                }
            }
        } label: {
            Label("Favorites", systemImage: "star")
        }
    }

    private func tripPanel(_ trip: Teleport.Trip) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("\(trip.isPaused ? "Paused on the way" : trip.mode.progress) to \(trip.name ?? "your destination")", systemImage: trip.mode.symbol)
                .font(.headline)
            ProgressView(value: trip.travelled, total: max(trip.path.length, 1))
            Text("\(Measurement(value: trip.remaining, unit: UnitLength.meters).formatted(.measurement(width: .abbreviated, usage: .road).locale(.app))) left, about \(Duration.seconds(max(trip.timeLeft, 60)).formatted(.units(allowed: [.hours, .minutes], width: .wide).locale(.app)))")
                .font(.footnote)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            HStack {
                Button(trip.isPaused ? "Continue" : "Pause", systemImage: trip.isPaused ? "play.fill" : "pause.fill") { teleport.pauseOrResume() }
                Button("Stop Here") { teleport.endTrip() }
            }
            .buttonStyle(.bordered)
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch teleport.state {
            case .active where teleport.trip != nil:
                if let trip = teleport.trip { tripPanel(trip) }
            case .active:
                Label("This device is at \(teleport.placeName ?? coordinateText(teleport.place))", systemImage: "location.fill")
                    .font(.headline)
                // Out of the way once there's something else to decide.
                if newPlace == nil && !teleport.isFindingRoute {
                    Text("Every app sees this place. Keep LocalDevVPN on and don't close Nimbus in the app switcher, or this device is back on its real location.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .onTapGesture { teleport.dismissFailure() }
            case .moving:
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Moving this device…")
                }
            case .off:
                Text(picked == nil ? "Tap the map or search for a place." : (pickedName ?? coordinateText(picked)))
                    .font(.headline)
            }
            if teleport.isFindingRoute {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Finding the way…")
                }
            }
            if let problem = teleport.routeProblem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            if (picked ?? teleport.place) == CLLocationCoordinate2D(latitude: 0, longitude: 0) {
                Text("Welcome to Null Island, where lost data ends up.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if let newPlace {
                HStack {
                    Button(teleport.isActive ? "Move Here" : "Teleport") {
                        guard case .connected(let device) = model.connection else { return }
                        teleport.go(to: newPlace, name: pickedName, udid: device.udid)
                    }
                    .buttonStyle(.borderedProminent)
                    if teleport.isActive {
                        Menu("Go There") {
                            ForEach(TravelMode.allCases, id: \.self) { mode in
                                Button(mode.title, systemImage: mode.symbol) {
                                    guard case .connected(let device) = model.connection else { return }
                                    teleport.travel(to: newPlace, name: pickedName, mode: mode, udid: device.udid)
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .disabled(!model.isConnected || teleport.state == .moving || teleport.isFindingRoute)
            }
            if teleport.isActive {
                Button("Back to Real Location", role: .destructive) { teleport.stop() }
                    .buttonStyle(.bordered)
            }
            if !model.isConnected {
                Text("Turn on LocalDevVPN to teleport.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    private static func coordinate(of item: MKMapItem) -> CLLocationCoordinate2D {
        if #available(iOS 26, *) { return item.location.coordinate }
        return item.placemark.coordinate
    }

    private static func address(of item: MKMapItem) -> String? {
        if #available(iOS 26, *) { return item.address?.shortAddress }
        return item.placemark.title
    }

    private func coordinateText(_ coordinate: CLLocationCoordinate2D?) -> String {
        guard let coordinate else { return "" }
        return String(format: "%.4f, %.4f", coordinate.latitude, coordinate.longitude)
    }

    private func find() async {
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return }
        // Null Island: 0° N, 0° E, in the Atlantic. Mapmakers' joke about the place where
        // locations end up when something sets them to zero by mistake.
        if query.lowercased().replacingOccurrences(of: " ", with: "") == "nullisland" {
            let island = CLLocationCoordinate2D(latitude: 0, longitude: 0)
            pick(island, name: "Null Island")
            camera = .region(MKCoordinateRegion(center: island, latitudinalMeters: 2_000_000, longitudinalMeters: 2_000_000))
            return
        }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        results = (try? await MKLocalSearch(request: request).start().mapItems) ?? []
    }
}

extension CLLocationCoordinate2D: @retroactive Equatable {
    public static func == (lhs: CLLocationCoordinate2D, rhs: CLLocationCoordinate2D) -> Bool {
        lhs.latitude == rhs.latitude && lhs.longitude == rhs.longitude
    }
}
