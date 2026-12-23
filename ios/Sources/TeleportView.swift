import MapKit
import SwiftUI

/// The Teleport tab: a map to pick a place, and a button to go there.
struct TeleportView: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var teleport = Teleport.shared
    @State private var camera = MapCameraPosition.automatic
    @State private var picked: CLLocationCoordinate2D?
    @State private var pickedName: String?
    @State private var search = ""
    @State private var isSearching = false
    @State private var results: [MKMapItem] = []
    @State private var favorites = Favorites.shared
    @State private var isNaming = false
    @State private var newName = ""
    /// The space station, when that's what was searched for.
    @State private var stationFound: Orbit?
    @State private var stationProblem: String?
    @State private var flight: SpaceFlight?
    /// Whether the flight's satellite map shows, instead of the usual one. The screen is dark then,
    /// but the usual map keeps its own colors, and so do the other tabs.
    @State private var isFlightShown = false
    @State private var usualColors: ColorScheme?
    @State private var isOnScreen = true
    /// What the station flies over.
    @State private var below: String?
    /// What the usual map shows.
    @State private var shown: MapCamera?

    var body: some View {
        NavigationStack {
            MapReader { map in
                Map(position: $camera) {
                    if let trip = teleport.trip {
                        MapPolyline(coordinates: trip.path.rest(from: trip.travelled))
                            .stroke(.blue, lineWidth: 5)
                        Marker(trip.name ?? "Destination", coordinate: trip.destination)
                    }
                    if teleport.isActive, teleport.station == nil, let place = teleport.place {
                        Marker(teleport.placeName ?? "This device", systemImage: teleport.trip?.mode.symbol ?? "location.fill", coordinate: place)
                            .tint(.blue)
                    }
                    if let newPlace {
                        Marker(pickedName ?? "Here", coordinate: newPlace)
                    }
                }
                .onMapCameraChange { shown = $0.camera }
                .onTapGesture { point in
                    if let coordinate = map.convert(point, from: .local) {
                        pick(coordinate, name: nil)
                    }
                }
            }
            .environment(\.colorScheme, usualColors ?? colorScheme)
            // It comes closer, turns into the satellite map there, and later back again.
            .scaleEffect(isFlightShown && !reduceMotion ? SpaceFlight.zoom : 1)
            .opacity(isFlightShown ? 0 : 1)
            .background {
                GeometryReader { space in
                    if let flight {
                        SpaceFlightMap(flight: flight, covered: space.safeAreaInsets.bottom)
                            .id(ObjectIdentifier(flight))
                            .ignoresSafeArea()
                    }
                }
            }
            .overlay {
                // Tapping the map lets go of the station, as it does of any place.
                if flight?.stage == .ready { Color.clear.contentShape(.rect).onTapGesture { cancelFlight() } }
            }
            .overlay(alignment: .top) { searchResults }
            .safeAreaInset(edge: .bottom) { panel }
            // The map would zoom out to make room for the keyboard, and stay that way.
            .ignoresSafeArea(.keyboard)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { favoritesMenu } }
            .toolbar(isFlying || flight?.stage == .aboard ? .hidden : .automatic, for: .navigationBar)
            .toolbar(isFlying ? .hidden : .automatic, for: .tabBar)
            .toolbarColorScheme(isFlightShown ? .dark : nil, for: .navigationBar, .tabBar)
            .preferredColorScheme(isFlightShown && isOnScreen ? .dark : nil)
            .onAppear { isOnScreen = true }
            .onDisappear { isOnScreen = false }
            .onChange(of: teleport.station != nil) { _, isAboard in
                if isAboard { flight?.leave() } else { flight?.comeBack() }
            }
            .onChange(of: flight?.isLoaded) { showFlight() }
            .onChange(of: flight?.stage) { showFlight() }
            .task(id: teleport.station != nil) { await nameGround() }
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
            .searchable(text: $search, isPresented: $isSearching, prompt: "Search for a place")
            .onSubmit(of: .search) { Task { await find() } }
            .onChange(of: search) {
                if search.isEmpty { (results, stationFound) = ([], nil) }
            }
        }
    }

    @ViewBuilder private var searchResults: some View {
        if !results.isEmpty || stationFound != nil {
            List {
                if let stationFound {
                    Button { pick(stationFound) } label: {
                        HStack(spacing: 12) {
                            StationShape()
                                .frame(width: 46, height: 29)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("International Space Station")
                                Text("In orbit, \(height(of: stationFound)) up").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .foregroundStyle(.primary)
                }
                ForEach(results, id: \.self) { item in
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
        (results, stationFound, stationProblem) = ([], nil, nil)
        teleport.routeProblem = nil
        if flight != nil { cancelFlight() }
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

    // MARK: The space station

    /// Whether the map is on its way to the station or back.
    private var isFlying: Bool { flight?.stage == .leaving || flight?.stage == .returning }

    private func pick(_ station: Orbit) {
        (picked, pickedName) = (nil, nil)
        (results, stationFound, stationProblem) = ([], nil, nil)
        (search, isSearching) = ("", false)
        teleport.routeProblem = nil
        if flight?.stage != .ready { start(SpaceFlight(to: station, from: shown ?? Self.everything)) }
    }

    private func start(_ flight: SpaceFlight) {
        if !isFlightShown { usualColors = colorScheme }
        self.flight = flight
    }

    private static let everything = MapCamera(centerCoordinate: CLLocationCoordinate2D(latitude: 20, longitude: 0), distance: 30_000_000)

    private func cancelFlight() {
        let cancelled = flight
        withAnimation(.easeInOut(duration: 0.5)) {
            isFlightShown = false
        } completion: {
            if flight === cancelled { (flight, usualColors) = (nil, nil) }
        }
    }

    /// Changes from one map to the other at the right moments.
    private func showFlight() {
        guard let flight else { return }
        switch flight.stage {
        case .landed:
            cancelFlight()
        case .ready, .leaving, .aboard, .returning:
            if !isFlightShown, flight.isLoaded {
                withAnimation(.easeInOut(duration: 0.5)) { isFlightShown = true }
            }
        }
    }

    /// Keeps up with the country or the sea below the station.
    private func nameGround() async {
        guard let station = teleport.station else { return }
        below = nil
        if flight == nil {
            // Opened while the device is up there already.
            let flight = SpaceFlight(to: station, from: shown ?? Self.everything)
            flight.skipAhead()
            start(flight)
        }
        while !Task.isCancelled {
            // Nobody reads it while Nimbus is in the background.
            if UIApplication.shared.applicationState == .active {
                below = await SpaceStation.name(below: station.position(at: .now).coordinate) ?? below
            }
            try? await Task.sleep(for: .seconds(10))
        }
    }

    private func height(of station: Orbit, at date: Date = .now) -> String {
        Measurement(value: station.position(at: date).altitude, unit: UnitLength.meters)
            .formatted(.measurement(width: .abbreviated, usage: .road).locale(.app))
    }

    /// So that two texts are never on top of each other.
    private static let panelChange = AnyTransition.asymmetric(insertion: .opacity, removal: .identity)

    @ViewBuilder private func flightPanel(_ flight: SpaceFlight) -> some View {
        if flight.stage == .ready || flight.stage == .leaving {
            VStack(alignment: .leading, spacing: 12) {
                Text("International Space Station")
                    .font(.headline)
                Text("Every app will see this device fly around the Earth. The clock and alarms can follow the time zone below, until ten minutes after you land.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if teleport.station == nil {
                    Button("Teleport") {
                        guard case .connected(let device) = model.connection else { return }
                        teleport.board(flight.orbit, udid: device.udid)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.isConnected || teleport.state == .moving)
                } else {
                    movingLabel
                }
                connectionHint
            }
            .transition(Self.panelChange)
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { time in
                VStack(alignment: .leading, spacing: 10) {
                    Text(teleport.state == .moving ? "Moving this device…" : "This device is aboard the ISS")
                        .font(.headline)
                    HStack(alignment: .firstTextBaseline) {
                        Text(Measurement(value: flight.orbit.position(at: time.date).speed, unit: UnitSpeed.metersPerSecond)
                            .formatted(.measurement(width: .abbreviated, usage: .general, numberFormatStyle: .number.precision(.fractionLength(0))).locale(.app)))
                            .font(.title.weight(.medium))
                            .monospacedDigit()
                            .fixedSize()
                        Spacer()
                        Text("\(height(of: flight.orbit, at: time.date)) \(below.map { "over \($0)" } ?? "up")")
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                    Button("Back to Earth") {
                        if case .connected(let device) = model.connection {
                            teleport.returnToEarth(udid: device.udid)
                        } else {
                            teleport.returnToEarth(udid: nil)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(teleport.state == .moving)
                }
            }
            .transition(Self.panelChange)
        }
    }

    // MARK: Favorites

    /// What the star saves: the picked place, or else where the device is.
    private var savable: CLLocationCoordinate2D? {
        newPlace ?? (teleport.isActive && teleport.station == nil ? teleport.place : nil)
    }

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
            if let flight, flight.stage != .landed { flightPanel(flight) } else { placePanel.transition(Self.panelChange) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(.horizontal)
        .padding(.bottom, 8)
        .opacity(isFlying ? 0 : 1)
        .animation(.easeInOut(duration: 0.35), value: flight?.stage)
    }

    private var movingLabel: some View {
        HStack(spacing: 10) {
            ProgressView()
            Text("Moving this device…")
        }
    }

    @ViewBuilder private var connectionHint: some View {
        if !model.isConnected {
            Text("Turn on LocalDevVPN to teleport.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var placePanel: some View {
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
                movingLabel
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
            if let problem = teleport.routeProblem ?? stationProblem {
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
            connectionHint
        }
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
        stationProblem = nil
        if SpaceStation.isMeant(by: query) {
            do {
                stationFound = try await SpaceStation.orbit()
            } catch {
                stationProblem = error.localizedDescription
            }
        } else {
            stationFound = nil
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
