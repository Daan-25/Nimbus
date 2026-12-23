import MapKit
import SwiftUI

/// The way to the space station, as the map shows it: up from the street until the whole Earth
/// is in view, and down again to fly along with the station. And the way back.
@MainActor @Observable
final class SpaceFlight {
    enum Stage {
        /// On the ground, waiting to go.
        case ready
        case leaving, aboard, returning, landed
    }

    /// What there is to see at one moment.
    struct Frame {
        var camera: MapCamera
        /// How much of it comes from pictures instead of the map, from 0 to 1.
        var cover = 0.0
        /// Whether those are the pictures of home, or the ones of where it left the station.
        var isAboveHome = true
        /// How much of the way to the station lies behind it, from 0 to 1.
        var gone = 0.0
        /// How well the station itself can be seen.
        var station = 1.0
        /// What the map can load meanwhile, when nobody sees it. The last is where it takes over.
        var next: [MapCamera] = []
    }

    private(set) var stage = Stage.ready
    /// Whether the satellite map can be seen.
    private(set) var isLoaded = false

    let orbit: Orbit
    /// Where it leaves from: the street, when the map showed a town.
    let home: MapCamera
    /// Where it lands: straight above what the map showed, but closer.
    let ground: MapCamera
    /// How many times closer. The usual map comes back from there.
    static let zoom = 3.0

    /// Metres from the camera to the ground at the station.
    static let near = 95_000.0
    /// The most the map lets the camera lean from that height.
    private static let lean = 35.0
    /// How much faster it lands than it leaves.
    private static let hurry = 1.35
    /// The most seconds it waits for something to show.
    private static let patience = 2.5

    /// How far the camera goes from the equator, in metres. It depends on the screen.
    @ObservationIgnored var reach = 30_000_000.0
    /// Seconds into this stage. Not by the clock, because it slows down for what isn't loaded yet.
    @ObservationIgnored private var time = 0.0
    @ObservationIgnored private var pace = 1.0
    @ObservationIgnored private var waited = 0.0
    @ObservationIgnored private var isLeaving = false
    @ObservationIgnored private var isTurningBack = false
    /// When it left home or the station, and how many degrees the Earth has to turn on the way.
    @ObservationIgnored private var departure = Date.now
    @ObservationIgnored private var spin = 0.0

    init(to orbit: Orbit, from shown: MapCamera) {
        self.orbit = orbit
        let center = shown.centerCoordinate, distance = max(shown.distance / Self.zoom, 500)
        if shown.distance > 50_000 {
            // The map of a whole country has no street to leave from.
            ground = MapCamera(centerCoordinate: center, distance: distance)
            home = ground
        } else {
            ground = MapCamera(centerCoordinate: center, distance: distance, heading: shown.heading, pitch: shown.pitch)
            home = MapCamera(centerCoordinate: center, distance: 1_000, heading: shown.heading, pitch: 60)
        }
    }

    func loaded() {
        if !isLoaded { isLoaded = true }
    }

    /// Leaves as soon as there's something to see on the way.
    func leave() { isLeaving = true }

    func comeBack() {
        switch stage {
        case .ready:
            // It never left, so it stays where it is.
            isTurningBack = true
            stage = .landed
        case .leaving where time < ascent.pan:
            // Still straight above home, so down the same way.
            let left = rise(from: home) - min(time, rise(from: home))
            isTurningBack = true
            begin(.returning)
            time = descent.land + left / Self.hurry
        case .leaving:
            isTurningBack = true
        case .aboard:
            isTurningBack = false
            begin(.returning)
        case .returning, .landed:
            break
        }
    }

    /// Straight to the station, for a screen that opens when the device is there already.
    func skipAhead() { begin(.aboard) }

    /// Without the way there and back, for people who get sick of moving pictures.
    func skipWay() {
        if stage == .leaving { skipAhead() }
        if stage == .returning { stage = .landed }
    }

    private func begin(_ stage: Stage) {
        self.stage = stage
        (time, pace, waited, departure) = (0, 1, 0, .now)
        let from = home.centerCoordinate, to = orbit.position(at: departure).coordinate
        spin = max(abs(to.latitude - from.latitude), abs(remainder(to.longitude - from.longitude, 360)))
    }

    /// Goes on by a moment. `hasMap` is whether the map has loaded what comes after the pictures,
    /// and `hasApproach` whether it can load what it comes by on the way down to the station.
    func advance(by seconds: Double, hasHome: Bool, hasStation: Bool, hasMap: Bool, hasApproach: Bool) {
        let needs: [(moment: Double, isThere: Bool)]
        switch stage {
        case .ready:
            guard isLeaving, isLoaded else { return }
            waited += seconds
            if hasHome || waited > Self.patience { begin(.leaving) }
            return
        case .leaving:
            needs = [(ascent.pan, hasMap), (ascent.dive + 1.2, hasApproach)]
        case .returning:
            let (pan, length, _, end) = descent
            needs = [
                (1.4, hasStation), (pan, hasMap),
                (pan + length - 0.4, hasHome), (end - lift(from: landing) / Self.hurry, hasMap || isStraight(landing)),
            ]
        case .aboard, .landed:
            return
        }
        // It slows down for what isn't there yet and waits for it, but not forever.
        let room = needs.filter { !$0.isThere && $0.moment > time }.map { $0.moment - time }.min() ?? .infinity
        waited = room < 0.6 ? waited + seconds : 0
        pace = min(pace + seconds / 0.4, 1, waited > Self.patience ? 1 : room / 0.6)
        time += seconds * pace

        if stage == .leaving, time >= ascent.end {
            begin(.aboard)
            if isTurningBack { comeBack() }
        } else if stage == .returning, time >= descent.end {
            stage = .landed
        }
    }

    // MARK: What the camera sees

    func frame(at now: Date) -> Frame {
        switch stage {
        case .ready: Frame(camera: home, next: [globe(home.centerCoordinate)] + near(home).reversed())
        case .landed: time > 0 ? returning() : Frame(camera: landing)
        case .leaving: leaving(time, now)
        case .aboard: aboard(now)
        case .returning: returning()
        }
    }

    /// Far enough to have the whole Earth in view. The map doesn't go as far near the poles.
    private func far(above place: CLLocationCoordinate2D) -> Double {
        reach * cos(place.latitude * .pi / 180)
    }

    private func globe(_ center: CLLocationCoordinate2D) -> MapCamera {
        MapCamera(centerCoordinate: center, distance: far(above: center))
    }

    /// Where the camera lands: at home when it turned back on the way up.
    private var landing: MapCamera { isTurningBack ? home : ground }

    /// Seconds from the ground until the whole Earth is in view.
    private func rise(from start: MapCamera) -> Double {
        1.2 + 0.36 * log(max(far(above: start.centerCoordinate) / start.distance, 14))
    }

    /// Straight up from the ground. Backwards it's the landing.
    private func climb(_ time: Double, from start: MapCamera, above center: CLLocationCoordinate2D? = nil) -> MapCamera {
        let center = center ?? start.centerCoordinate, left = 1 - smooth(time, 0, 0.9)
        // A camera that leans straightens up first. So it sees nothing the map has yet to load.
        let up = glide(time, isStraight(start) ? 0 : 0.6, rise(from: start), 0.45, 0.45)
        return MapCamera(
            centerCoordinate: center, distance: start.distance * pow(far(above: center) / start.distance, up),
            heading: turned(0, to: start.heading, left), pitch: start.pitch * left
        )
    }

    /// Whether a camera looks straight down, with north on top, as the pictures of home do.
    private func isStraight(_ camera: MapCamera) -> Bool { camera.pitch == 0 && camera.heading == 0 }

    /// The moment of a climb from where it's all pictures.
    private func lift(from start: MapCamera) -> Double { isStraight(start) ? 0.2 : 1.3 }

    /// How much of the map is under them. They show buildings from another day, so it's gradual.
    private func cover(_ time: Double, from start: MapCamera) -> Double {
        smooth(time, isStraight(start) ? 0 : 0.9, lift(from: start))
    }

    /// What the map shows before that, from low to high.
    private func near(_ start: MapCamera) -> [MapCamera] {
        [0, lift(from: start)].map { climb($0, from: start) }
    }

    /// Between which heights there have to be pictures of home, and of where it leaves the station.
    var picturesOfHome: ClosedRange<Double> {
        let low = min(climb(lift(from: home), from: home).distance, climb(lift(from: ground), from: ground).distance)
        return low...climb(ascent.pan + 0.3, from: home).distance
    }
    var picturesOfStation: ClosedRange<Double> {
        ascending(1.65, above: parting)...ascending(descent.pan + 0.3, above: parting)
    }

    /// Below this height the camera has yet to turn back to north, on its way up from the station.
    var turning: Double { ascending(2.7, above: parting) }

    /// When the Earth starts turning, and for how long, when the camera dives, and the end.
    private var ascent: (pan: Double, length: Double, dive: Double, end: Double) {
        let pan = rise(from: home) - 0.65, length = 1.5 + 2.6 * (spin / 180).squareRoot(), dive = pan + length - 0.9
        return (pan, length, dive, dive + 4.2)
    }

    private func leaving(_ time: Double, _ now: Date) -> Frame {
        let (pan, length, dive, _) = ascent
        let from = home.centerCoordinate, station = orbit.position(at: now).coordinate
        let gone = glide(time, pan, pan + length, 0.4, 0.5)
        var camera = climb(time, from: home, above: between(from, station, gone))
        camera.distance *= pow(Self.near / far(above: camera.centerCoordinate), glide(time, dive, dive + 3.4, 0.35, 0.45))
        // The map only turns away from north when it's closer than some 2,000 km.
        camera.heading = turned(camera.heading, to: orbit.course(at: now), smooth(time, dive + 1.6, dive + 4.2))
        camera.pitch += Self.lean * smooth(time, dive + 1.6, dive + 3.8)
        let goal = orbit.position(at: departure).coordinate
        return Frame(
            camera: camera,
            cover: cover(time, from: home) * (1 - smooth(time, pan, pan + 0.3)),
            gone: gone,
            next: [globe(goal), globe(between(from, goal, 0.5)), globe(from), climb(pan, from: home)]
        )
    }

    /// What the camera comes by on its way down to the station, each a quarter lower than the last.
    var approach: [MapCamera] {
        let (_, _, dive, end) = ascent
        func camera(_ time: Double) -> MapCamera { leaving(time, departure.addingTimeInterval(time)).camera }
        var cameras: [MapCamera] = []
        for time in stride(from: dive, to: end, by: 0.02) {
            let next = camera(time)
            if next.distance < (cameras.last?.distance ?? 4_000_000) * 0.75 { cameras.append(next) }
        }
        return cameras + [camera(end)]
    }

    private func aboard(_ now: Date) -> Frame {
        var frame = leaving(.infinity, now)
        frame.next = [leaving(.infinity, departure).camera]
        return frame
    }

    /// The same for the way back, with the moment the landing begins.
    private var descent: (pan: Double, length: Double, land: Double, end: Double) {
        let pan = 3.5, length = 1.4 + 2.2 * (spin / 180).squareRoot(), land = pan + length - 0.8
        return (pan, length, land, land + rise(from: landing) / Self.hurry)
    }

    /// Where the camera lets go of the station. It takes a second to slow down.
    var parting: CLLocationCoordinate2D { orbit.position(at: departure.addingTimeInterval(0.5)).coordinate }

    /// How high it is on its way up from the station.
    private func ascending(_ time: Double, above center: CLLocationCoordinate2D) -> Double {
        Self.near * pow(far(above: center) / Self.near, glide(time, 1, 4, 0.4, 0.45))
    }

    private func returning() -> Frame {
        let (pan, length, land, end) = descent
        let from = home.centerCoordinate
        let gone = isTurningBack ? 0 : 1 - glide(time, pan, pan + length, 0.4, 0.5)
        if time >= land {
            let climbed = (end - time) * Self.hurry
            let isThere = isTurningBack ? 1 : smooth(time, pan + length - 0.4, pan + length - 0.1)
            return Frame(
                camera: climb(climbed, from: landing, above: between(from, parting, gone)),
                // The usual map takes over from the pictures, unless the camera has to lean first.
                cover: isThere * (isStraight(landing) ? 1 : cover(climbed, from: landing)),
                gone: gone,
                next: isStraight(landing) ? [globe(from)] : near(landing)
            )
        }
        let slowing = min(time, 1)
        let below = orbit.position(at: departure.addingTimeInterval(slowing - slowing * slowing / 2)).coordinate
        let center = between(from, below, gone)
        return Frame(
            camera: MapCamera(
                centerCoordinate: center, distance: ascending(time, above: center),
                heading: turned(orbit.course(at: departure), to: 0, smooth(time, 1.4, 2.7)),
                pitch: Self.lean * (1 - smooth(time, 0, 1.3))
            ),
            cover: smooth(time, 1.4, 1.65) * (1 - smooth(time, pan, pan + 0.3)),
            isAboveHome: false,
            gone: gone,
            station: 1 - smooth(time, 0.3, 1.3),
            next: [
                globe(between(from, parting, 0.5)), globe(parting),
                MapCamera(centerCoordinate: parting, distance: ascending(pan, above: parting)),
            ]
        )
    }
}

// MARK: Easing

/// How far something is at `time` that goes on from `start` to `end`: from 0 to 1. It speeds up
/// during the first part and slows down during the last.
private func glide(_ time: Double, _ start: Double, _ end: Double, _ speedingUp: Double, _ slowingDown: Double) -> Double {
    let x = min(max((time - start) / (end - start), 0), 1)
    let speed = 1 / (1 - (speedingUp + slowingDown) / 2)
    func ramp(_ x: Double) -> Double { x * x * x - x * x * x * x / 2 }
    if x < speedingUp { return speed * speedingUp * ramp(x / speedingUp) }
    if x > 1 - slowingDown { return 1 - speed * slowingDown * ramp((1 - x) / slowingDown) }
    return speed * (x - speedingUp / 2)
}

private func smooth(_ value: Double, _ start: Double, _ end: Double) -> Double {
    let x = min(max((value - start) / (end - start), 0), 1)
    return x * x * (3 - 2 * x)
}

/// A direction on the way from one to another, by the shortest turn.
private func turned(_ from: Double, to: Double, _ part: Double) -> Double {
    let angle = (from + remainder(to - from, 360) * part).truncatingRemainder(dividingBy: 360)
    return angle < 0 ? angle + 360 : angle
}

/// A point on the way from one to another. It moves the way a globe turns, with north on top.
private func between(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, _ part: Double) -> CLLocationCoordinate2D {
    CLLocationCoordinate2D(
        latitude: a.latitude + (b.latitude - a.latitude) * part,
        longitude: remainder(a.longitude + remainder(b.longitude - a.longitude, 360) * part, 360)
    )
}

// MARK: - The map

/// The satellite map that shows a flight.
struct SpaceFlightMap: UIViewRepresentable {
    let flight: SpaceFlight
    /// How much of the bottom is under the panel.
    let covered: Double

    func makeUIView(context: Context) -> SpaceFlightView { SpaceFlightView(flight) }
    func updateUIView(_ view: SpaceFlightView, context: Context) { view.covered = covered }
}

/// Pictures of one place from higher and higher, to zoom through. A map can't load as fast as
/// the camera rises, and shows grey squares until it has caught up.
private final class MapPictures: UIView {
    private var pictures: [(distance: Double, view: UIImageView)] = []
    private var loading: Task<Void, Never>?
    /// Whether they have been asked for, and whether they're all there.
    private(set) var isLoading = false, isComplete = false

    /// Takes them from the lowest up, each from twice as high as the one before. Where the Earth
    /// is round they have to be closer together to look alike. The ones for below `turning` are
    /// squares, so that their corners stay out of sight when they turn.
    func load(_ center: CLLocationCoordinate2D, from heights: ClosedRange<Double>, turning: Double = 0, size: CGSize, scale: Double) {
        clear()
        isLoading = true
        var left = [heights.lowerBound]
        while let last = left.last, last < heights.upperBound {
            left.append(last * (last > 18_000_000 ? 1.08 : last > 15_000_000 ? 1.12 : last > 6_000_000 ? 1.25 : 2))
        }
        left.reverse()
        let side = hypot(size.width, size.height), square = CGSize(width: side, height: side)
        loading = Task {
            await withTaskGroup(of: (Double, UIImage?).self) { group in
                func takeNext() {
                    guard let distance = left.popLast() else { return }
                    group.addTask {
                        // The scale of a map goes by its height.
                        distance < turning * 2
                            ? (distance, await Self.take(MapCamera(centerCoordinate: center, distance: distance * side / size.height), size: square, scale: scale))
                            : (distance, await Self.take(MapCamera(centerCoordinate: center, distance: distance), size: size, scale: scale))
                    }
                }
                for _ in 0..<4 { takeNext() }
                for await (distance, picture) in group {
                    guard !Task.isCancelled else { return }
                    if let picture { add(picture, from: distance) }
                    takeNext()
                }
            }
            if !Task.isCancelled { isComplete = true }
        }
    }

    func clear() {
        loading?.cancel()
        for picture in pictures { picture.view.removeFromSuperview() }
        pictures = []
        isLoading = false
        isComplete = false
    }

    @discardableResult
    static func take(_ camera: MapCamera, size: CGSize, scale: Double) async -> UIImage? {
        let options = MKMapSnapshotter.Options()
        // Every picture of buildings in 3D leaves memory behind for good. From higher up there are none to see.
        options.preferredConfiguration = MKImageryMapConfiguration(elevationStyle: camera.distance < 25_000 ? .flat : .realistic)
        options.camera = MKMapCamera(camera)
        options.size = size
        options.traitCollection = UITraitCollection(displayScale: scale)
        return try? await MKMapSnapshotter(options: options).start().image
    }

    /// The highest at the back.
    private func add(_ picture: UIImage, from distance: Double) {
        let view = UIImageView(image: picture)
        let index = pictures.firstIndex { $0.distance < distance } ?? pictures.count
        pictures.insert((distance, view), at: index)
        insertSubview(view, at: index)
        view.isHidden = true
    }

    /// Shows what a camera sees from a height: the lowest picture that's wide enough, which
    /// gives way to the next before its edges come into view. Not if there's none that wide.
    func show(from height: Double, heading: Double, opacity: Double) {
        alpha = height <= pictures.first?.distance ?? 0 ? opacity : 0
        guard alpha > 0 else { return }
        var isCovered = false
        for (index, picture) in pictures.enumerated().reversed() {
            let lower = index + 1 < pictures.count ? pictures[index + 1].distance : 0
            let opacity = index == 0 ? 1 : 1 - smooth(height, max(picture.distance * 0.7, lower), picture.distance)
            picture.view.isHidden = isCovered || opacity == 0
            guard !picture.view.isHidden else { continue }
            isCovered = opacity == 1
            picture.view.alpha = opacity
            picture.view.center = CGPoint(x: bounds.midX, y: bounds.midY)
            let size = picture.distance / height
            picture.view.transform = CGAffineTransform(rotationAngle: -heading * .pi / 180).scaledBy(x: size, y: size)
        }
    }
}

/// Moves the camera for every picture on screen, which a SwiftUI map can't do smoothly.
final class SpaceFlightView: UIView, MKMapViewDelegate {
    private let flight: SpaceFlight
    /// The same one for every flight, because a map that's gone leaves some of its memory behind.
    private let map = SpaceFlightView.satellite
    private static let satellite: MKMapView = {
        let map = MKMapView()
        map.preferredConfiguration = MKImageryMapConfiguration(elevationStyle: .realistic)
        map.insetsLayoutMarginsFromSafeArea = false
        map.showsCompass = false
        (map.isScrollEnabled, map.isZoomEnabled, map.isRotateEnabled, map.isPitchEnabled) = (false, false, false, false)
        return map
    }()
    private let aboveHome = MapPictures()
    private let aboveStation = MapPictures()
    /// Fetches the map around the station, and whether that's there.
    private var fetching: Task<Void, Never>?
    private var hasApproach = false
    private let station = UIView()
    private let picture = UIImageView()
    private let path = CALayer()

    /// The size it was made for.
    private var size = CGSize.zero
    private var link: CADisplayLink?
    /// The moment for which it drew last.
    private var drawn: CFTimeInterval?
    private var stage: SpaceFlight.Stage?
    private var last: MapCamera?
    /// Seconds since the camera of the map moved, and whether that gave it something to load.
    private var still = 0.0
    private var isRendering = false
    /// What the map is loading out of sight, how much of that is there, and whether that's all.
    private var upcoming: [MapCamera] = []
    private var loaded = 0
    private var hasMap = true
    /// Seconds since it opened.
    private var age = 0.0

    init(_ flight: SpaceFlight) {
        self.flight = flight
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true

        map.delegate = self
        map.alpha = 1
        for view in [map, aboveHome, aboveStation] { addSubview(view) }

        // Where it's going and where it came from, as a thin line under the station.
        for (y, opacity) in [(-1_450.0, Float(0.42)), (50.0, 0.2)] {
            let part = CALayer()
            part.frame = CGRect(x: -0.75, y: y, width: 1.5, height: 1_400)
            part.backgroundColor = UIColor.white.cgColor
            part.opacity = opacity
            path.addSublayer(part)
        }
        station.layer.addSublayer(path)
        picture.image = Self.drawStation(width: 127)
        picture.sizeToFit()
        picture.center = .zero
        station.addSubview(picture)
        station.isHidden = true
        addSubview(station)
        // Only the legal link can be tapped.
        for view in [aboveHome, aboveStation, station] { view.isUserInteractionEnabled = false }

        // In the background the map forgets what it drew, and it would come back grey.
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(hideMap), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(showMap), name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("Not used from a storyboard.") }

    private static func drawStation(width: Double) -> UIImage {
        let shape = CGSize(width: width, height: width * StationShape.size.height / StationShape.size.width)
        let room = 24.0
        let size = CGSize(width: shape.width + 2 * room, height: shape.height + 2 * room)
        return UIGraphicsImageRenderer(size: size).image { context in
            context.cgContext.setShadow(offset: CGSize(width: 0, height: 2), blur: 7, color: UIColor.black.withAlphaComponent(0.55).cgColor)
            UIColor.white.setFill()
            context.cgContext.addPath(StationShape().path(in: CGRect(origin: CGPoint(x: room, y: room), size: shape)).cgPath)
            context.cgContext.fillPath()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, size != bounds.size else { return }
        size = bounds.size
        for view in [map, aboveHome, aboveStation] { view.frame = bounds }
        // The map comes back from where it can't go to as far as it can.
        map.camera = MKMapCamera(lookingAtCenter: CLLocationCoordinate2D(), fromDistance: 1e9, pitch: 0, heading: 0)
        // A little higher it changes to coarser tiles, and shows grey pieces until those are there.
        flight.reach = min(map.camera.centerCoordinateDistance * 0.95, bounds.height * 35_000)
        last = nil
        // The pictures don't fit any more after the device was turned.
        aboveHome.clear()
        aboveStation.clear()
        if stage == .ready { loadHome() }
    }

    /// How much of the bottom is under the panel, which goes away during a flight.
    var covered = 0.0 {
        didSet { makeRoom() }
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        makeRoom()
    }

    /// Keeps Apple's name and the legal link in sight. As much room at the top, or the middle of
    /// the map would move.
    private func makeRoom() {
        let isFlying = stage == .leaving || stage == .returning
        let room = max(safeAreaInsets.top, isFlying ? safeAreaInsets.bottom : covered)
        guard map.layoutMargins.bottom != room else { return }
        map.layoutMargins = UIEdgeInsets(top: room, left: 16, bottom: room, right: 16)
    }

    /// Runs only while it's on screen.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        link?.invalidate()
        link = nil
        drawn = nil
        guard window != nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func mapViewWillStartRenderingMap(_ mapView: MKMapView) { isRendering = true }
    func mapViewDidFinishRenderingMap(_ mapView: MKMapView, fullyRendered: Bool) { isRendering = false }

    @objc private func step(_ link: CADisplayLink) {
        guard bounds.width > 0, map.superview == self else { return }
        let now = Date(timeIntervalSinceNow: link.targetTimestamp - CACurrentMediaTime())
        // Not everything that kept it from drawing, or the camera would jump.
        let seconds = min(link.targetTimestamp - (drawn ?? link.timestamp), 0.1)
        drawn = link.targetTimestamp
        age += seconds
        still += seconds

        flight.advance(by: seconds, hasHome: aboveHome.isComplete, hasStation: aboveStation.isComplete, hasMap: hasMap, hasApproach: hasApproach)
        if flight.stage != stage { begin(flight.stage) }
        // One place at a time, and home comes last.
        if flight.stage == .returning, aboveStation.isComplete || !aboveStation.isLoading { loadHome() }

        let frame = flight.frame(at: now)
        let (above, other) = frame.isAboveHome ? (aboveHome, aboveStation) : (aboveStation, aboveHome)
        above.show(from: frame.camera.distance, heading: frame.camera.heading, opacity: frame.cover)
        other.alpha = 0
        // They take a lot of memory, so not longer than needed.
        if flight.stage == .returning, frame.isAboveHome { aboveStation.clear() }

        if above.alpha == 1 || !flight.isLoaded, !frame.next.isEmpty {
            if upcoming != frame.next { (upcoming, loaded) = (frame.next, 0) }
            // The map says nothing when it has it all already.
            if loaded < upcoming.count, last == upcoming[loaded], !isRendering, still > 0.2 { loaded += 1 }
            hasMap = loaded == upcoming.count
            show(upcoming[min(loaded, upcoming.count - 1)])
            // Without waiting forever for what doesn't come.
            if hasMap || age > 4 { flight.loaded() }
        } else {
            upcoming = []
            hasMap = true
            show(frame.camera)
        }

        placeStation(frame, now)
    }

    /// The pictures are only seen while they move, so they don't have to be as sharp as the screen.
    private var sharpness: Double { min(traitCollection.displayScale, 2) }

    private func loadHome() {
        guard !aboveHome.isLoading else { return }
        aboveHome.load(flight.home.centerCoordinate, from: flight.picturesOfHome, size: bounds.size, scale: sharpness)
    }

    /// Fetches what the map needs on its way down to the station. The camera goes faster than the
    /// map can load, and from some height it shows nothing but grey until it has caught up.
    private func fetchApproach() {
        let cameras = flight.approach, size = bounds.size, scale = traitCollection.displayScale
        hasApproach = false
        fetching = Task {
            for camera in cameras {
                guard !Task.isCancelled else { return }
                await MapPictures.take(camera, size: size, scale: scale)
            }
            hasApproach = true
        }
    }

    private func begin(_ stage: SpaceFlight.Stage) {
        self.stage = stage
        makeRoom()
        fetching?.cancel()
        switch stage {
        case .ready:
            loadHome()
        case .leaving:
            fetchApproach()
        case .returning where !flight.frame(at: .now).isAboveHome:
            aboveStation.load(
                flight.parting, from: flight.picturesOfStation, turning: flight.turning, size: bounds.size, scale: sharpness
            )
        case .aboard:
            aboveHome.clear()
            aboveStation.clear()
        case .returning, .landed:
            break
        }
        if UIAccessibility.isReduceMotionEnabled, stage == .leaving || stage == .returning {
            flight.skipWay()
            hideMap()
            showMap()
        }
    }

    @objc private func hideMap() { map.alpha = 0 }

    /// Out of the dark, because the map has yet to load what's there.
    @objc private func showMap() {
        UIView.animate(withDuration: 0.7, delay: 0.4) { self.map.alpha = 1 }
    }

    private func show(_ camera: MapCamera) {
        guard camera != last else { return }
        last = camera
        still = 0
        map.camera = MKMapCamera(camera)
    }

    private func placeStation(_ frame: SpaceFlight.Frame, _ now: Date) {
        // 0 from 5,000 km up, 1 at the station.
        let closeness = log(5_000_000 / frame.camera.distance) / log(5_000_000 / SpaceFlight.near)
        station.isHidden = frame.gone < 0.5 || closeness <= 0 || frame.station == 0
        guard !station.isHidden else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        station.center = map.convert(flight.orbit.position(at: now).coordinate, toPointTo: self)
        station.transform = CGAffineTransform(rotationAngle: (flight.orbit.course(at: now) - frame.camera.heading) * .pi / 180)
        station.alpha = min(closeness * 4, 1) * frame.station
        let size = 0.22 + 0.78 * smooth(closeness, 0, 1)
        picture.transform = CGAffineTransform(scaleX: size, y: size)
        path.opacity = Float(smooth(closeness, 0.85, 1))
        CATransaction.commit()
    }
}

private extension MKMapCamera {
    convenience init(_ camera: MapCamera) {
        self.init(lookingAtCenter: camera.centerCoordinate, fromDistance: camera.distance, pitch: camera.pitch, heading: camera.heading)
    }
}
