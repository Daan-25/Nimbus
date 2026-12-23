import CoreLocation
import Foundation

/// Where a satellite is, from the two lines of numbers that describe its orbit. Those numbers
/// only work with the model they were made for, SGP4, which knows that the Earth isn't a
/// perfect ball and that thin air slows a satellite down. This is its part for low orbits,
/// after "Revisiting Spacetrack Report #3" by Vallado and others, with their names.
struct Orbit {
    struct Position {
        /// The point on the ground right below.
        let coordinate: CLLocationCoordinate2D
        let altitude: CLLocationDistance
        /// Around the Earth, in metres per second. Over the ground it's a bit less.
        let speed: CLLocationSpeed
    }

    /// When the orbit was measured. It gets less precise from there.
    let epoch: Date

    // The Earth the model was made with (WGS 72): kilometres, minutes and radians.
    private static let mu = 398_600.8, radius = 6378.135, flattening = 1 / 298.26
    private static let j2 = 0.001082616, j3 = -0.00000253881, j4 = -0.00000165597
    private static let xke = 60 / (radius * radius * radius / mu).squareRoot()

    private let inclination, node, eccentricity, perigee, anomaly, bstar: Double
    /// Radians a minute, and what the shape of the Earth and the air do to the orbit.
    private var motion = 0.0, anomalyRate = 0.0, perigeeRate = 0.0, nodeRate = 0.0, nodeDrag = 0.0
    private var con41 = 0.0, x1mth2 = 0.0, x7thm1 = 0.0, eta = 0.0, delmo = 0.0
    private var cc1 = 0.0, cc4 = 0.0, cc5 = 0.0, omgcof = 0.0, xmcof = 0.0, xlcof = 0.0, aycof = 0.0
    private var d2 = 0.0, d3 = 0.0, d4 = 0.0, t2cof = 0.0, t3cof = 0.0, t4cof = 0.0, t5cof = 0.0

    /// Reads the two lines. Nil when they aren't an orbit, or were damaged on the way.
    init?(twoLines: String) {
        let lines = twoLines.split(whereSeparator: \.isNewline).map { Array($0.utf8) }
        guard let one = lines.first(where: { $0.starts(with: Array("1 ".utf8)) }), Self.isIntact(one),
              let two = lines.first(where: { $0.starts(with: Array("2 ".utf8)) }), Self.isIntact(two) else { return nil }
        func text(_ line: [UInt8], _ range: Range<Int>) -> String {
            String(decoding: line[range], as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }
        func angle(_ range: Range<Int>) -> Double? { Double(text(two, range)).map { $0 * .pi / 180 } }

        guard let year = Int(text(one, 18..<20)), let day = Double(text(one, 20..<32)),
              let drag = Double("0." + text(one, 54..<59)), let power = Double(text(one, 59..<61)),
              let inclination = angle(8..<16), let node = angle(17..<25),
              let eccentricity = Double("0." + text(two, 26..<33)),
              let perigee = angle(34..<42), let anomaly = angle(43..<51),
              let turnsPerDay = Double(text(two, 52..<63)), turnsPerDay > 6.4 else { return nil }
        let motion = turnsPerDay * 2 * .pi / 1440
        // Below 220 km the model has other rules, for satellites about to come down.
        guard pow(Self.xke / motion, 2.0 / 3) * (1 - eccentricity) > 1 + 220 / Self.radius else { return nil }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        guard let newYear = calendar.date(from: DateComponents(year: year < 57 ? 2000 + year : 1900 + year)) else { return nil }
        epoch = newYear.addingTimeInterval((day - 1) * 86_400)
        self.inclination = inclination
        self.node = node
        self.eccentricity = eccentricity
        self.perigee = perigee
        self.anomaly = anomaly
        bstar = (one[53] == UInt8(ascii: "-") ? -drag : drag) * pow(10, power)
        prepare(motion)
    }

    /// The last digit of a line adds up the others, with 1 for every minus.
    private static func isIntact(_ line: [UInt8]) -> Bool {
        guard line.count >= 69 else { return false }
        let sum = line[..<68].reduce(0) { sum, character in
            switch character {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): sum + Int(character - UInt8(ascii: "0"))
            case UInt8(ascii: "-"): sum + 1
            default: sum
            }
        }
        return sum % 10 == Int(line[68]) - Int(UInt8(ascii: "0"))
    }

    /// Everything that doesn't change with time.
    private mutating func prepare(_ published: Double) {
        let (e, j2, xke) = (eccentricity, Self.j2, Self.xke)
        let (cosi, sini) = (cos(inclination), sin(inclination))
        let cosi2 = cosi * cosi, cosi4 = cosi2 * cosi2
        let omeosq = 1 - e * e, rteosq = omeosq.squareRoot()

        // The published motion is an average that includes the bulge of the Earth. Take it out.
        let ak = pow(xke / published, 2.0 / 3)
        let bulge = 0.75 * j2 * (3 * cosi2 - 1) / (rteosq * omeosq)
        var del = bulge / (ak * ak)
        let adel = ak * (1 - del * del - del * (1.0 / 3 + 134 * del * del / 81))
        del = bulge / (adel * adel)
        motion = published / (1 + del)

        let ao = pow(xke / motion, 2.0 / 3), po = ao * omeosq
        let con42 = 1 - 5 * cosi2, pinvsq = 1 / (po * po)
        con41 = 3 * cosi2 - 1
        x1mth2 = 1 - cosi2
        x7thm1 = 7 * cosi2 - 1

        // The air, thinner with every kilometre: from 78 km up, as the model has it.
        let sfour = 78 / Self.radius + 1, qzms24 = pow((120 - 78) / Self.radius, 4)
        let tsi = 1 / (ao - sfour)
        eta = ao * e * tsi
        let etasq = eta * eta, eeta = e * eta, psisq = abs(1 - etasq)
        let coef = qzms24 * pow(tsi, 4), coef1 = coef / pow(psisq, 3.5)
        let inner = ao * (1 + 1.5 * etasq + eeta * (4 + etasq))
        let outer = 0.375 * j2 * tsi / psisq * con41 * (8 + 3 * etasq * (8 + etasq))
        cc1 = bstar * coef1 * motion * (inner + outer)
        let isRound = e <= 0.0001
        let cc3 = isRound ? 0 : -2 * coef * tsi * (Self.j3 / j2) * motion * sini / e
        let first = eta * (2 + 0.5 * etasq) + e * (0.5 + 2 * etasq)
        let second = -3 * con41 * (1 - 2 * eeta + etasq * (1.5 - 0.5 * eeta))
        let third = 0.75 * x1mth2 * (2 * etasq - eeta * (1 + etasq)) * cos(2 * perigee)
        cc4 = 2 * motion * coef1 * ao * omeosq * (first - j2 * tsi / (ao * psisq) * (second + third))
        cc5 = 2 * coef1 * ao * omeosq * (1 + 2.75 * (etasq + eeta) + eeta * etasq)

        let temp1 = 1.5 * j2 * pinvsq * motion, temp2 = 0.5 * temp1 * j2 * pinvsq
        let temp3 = -0.46875 * Self.j4 * pinvsq * pinvsq * motion
        anomalyRate = motion + 0.5 * temp1 * rteosq * con41 + 0.0625 * temp2 * rteosq * (13 - 78 * cosi2 + 137 * cosi4)
        perigeeRate = -0.5 * temp1 * con42 + 0.0625 * temp2 * (7 - 114 * cosi2 + 395 * cosi4)
        perigeeRate += temp3 * (3 - 36 * cosi2 + 49 * cosi4)
        let xhdot1 = -temp1 * cosi
        nodeRate = xhdot1 + (0.5 * temp2 * (4 - 19 * cosi2) + 2 * temp3 * (3 - 7 * cosi2)) * cosi

        omgcof = bstar * cc3 * cos(perigee)
        xmcof = isRound ? 0 : -2.0 / 3 * coef * bstar / eeta
        nodeDrag = 3.5 * omeosq * xhdot1 * cc1
        xlcof = -0.25 * (Self.j3 / j2) * sini * (3 + 5 * cosi) / (1 + cosi)
        aycof = -0.5 * (Self.j3 / j2) * sini
        delmo = pow(1 + eta * cos(anomaly), 3)

        let cc1sq = cc1 * cc1
        d2 = 4 * ao * tsi * cc1sq
        let temp = d2 * tsi * cc1 / 3
        d3 = (17 * ao + sfour) * temp
        d4 = 0.5 * temp * ao * tsi * (221 * ao + 31 * sfour) * cc1
        t2cof = 1.5 * cc1
        t3cof = d2 + 2 * cc1sq
        t4cof = 0.25 * (3 * d3 + cc1 * (12 * d2 + 10 * cc1sq))
        t5cof = 0.2 * (3 * d4 + 12 * cc1 * d3 + 6 * d2 * d2 + 15 * cc1sq * (2 * d2 + cc1sq))
    }

    func position(at date: Date) -> Position {
        let (x, y, z, speed) = inSpace(minutes: date.timeIntervalSince(epoch) / 60)
        let turned = Self.rotation(at: date)
        // The Earth is flatter at the poles, so the height above it takes a few rounds.
        let e2 = Self.flattening * (2 - Self.flattening), r = hypot(x, y)
        var latitude = atan2(z, r), c = 1.0
        for _ in 0..<6 {
            c = 1 / (1 - e2 * pow(sin(latitude), 2)).squareRoot()
            latitude = atan2(z + Self.radius * c * e2 * sin(latitude), r)
        }
        let longitude = remainder(atan2(y, x) - turned, 2 * .pi)
        return Position(
            coordinate: CLLocationCoordinate2D(latitude: latitude * 180 / .pi, longitude: longitude * 180 / .pi),
            altitude: (r / cos(latitude) - Self.radius * c) * 1000,
            speed: speed * 1000
        )
    }

    /// Which way it moves over the ground, in degrees from north.
    func course(at date: Date) -> CLLocationDirection {
        let here = position(at: date).coordinate, next = position(at: date.addingTimeInterval(1)).coordinate
        let east = remainder(next.longitude - here.longitude, 360) * cos(here.latitude * .pi / 180)
        let course = atan2(east, next.latitude - here.latitude) * 180 / .pi
        return course < 0 ? course + 360 : course
    }

    /// How far the Earth has turned under the stars, in radians.
    static func rotation(at date: Date) -> Double {
        let t = (date.timeIntervalSince1970 / 86_400 + 2_440_587.5 - 2_451_545) / 36_525
        let seconds = 67_310.54841 + (876_600.0 * 3600 + 8_640_184.812866) * t + 0.093104 * t * t - 0.0000062 * t * t * t
        return (seconds / 240).truncatingRemainder(dividingBy: 360) * .pi / 180
    }

    /// Kilometres from the middle of the Earth, not turning with it, and kilometres a second.
    func inSpace(minutes t: Double) -> (x: Double, y: Double, z: Double, speed: Double) {
        // How far the averages have drifted.
        let drifted = anomaly + anomalyRate * t, t2 = t * t, t3 = t2 * t, t4 = t3 * t
        let change = omgcof * t + xmcof * (pow(1 + eta * cos(drifted), 3) - delmo)
        var mm = drifted + change
        let argpm = perigee + perigeeRate * t - change
        let nodem = node + nodeRate * t + nodeDrag * t2
        let tempa = 1 - cc1 * t - d2 * t2 - d3 * t3 - d4 * t4
        let tempe = bstar * cc4 * t + bstar * cc5 * (sin(mm) - sin(anomaly))
        let templ = t2cof * t2 + t3cof * t3 + t4 * (t4cof + t * t5cof)
        let am = pow(Self.xke / motion, 2.0 / 3) * tempa * tempa
        let em = max(eccentricity - tempe, 0.000001)
        mm += motion * templ

        // The slow wobble, and then where in the ellipse it is (Kepler).
        let axnl = em * cos(argpm), inverse = 1 / (am * (1 - em * em))
        let aynl = em * sin(argpm) + inverse * aycof
        let u = (mm + argpm + inverse * xlcof * axnl).truncatingRemainder(dividingBy: 2 * .pi)
        var eo1 = u
        for _ in 0..<10 {
            let step = (u - aynl * cos(eo1) + axnl * sin(eo1) - eo1) / (1 - cos(eo1) * axnl - sin(eo1) * aynl)
            eo1 += min(max(step, -0.95), 0.95)
            if abs(step) < 1e-12 { break }
        }
        let ecose = axnl * cos(eo1) + aynl * sin(eo1), esine = axnl * sin(eo1) - aynl * cos(eo1)
        let el2 = axnl * axnl + aynl * aynl, pl = am * (1 - el2), rl = am * (1 - ecose)
        let betal = (1 - el2).squareRoot(), part = esine / (1 + betal)
        let sinu = am / rl * (sin(eo1) - aynl - axnl * part), cosu = am / rl * (cos(eo1) - axnl + aynl * part)
        let sin2u = 2 * cosu * sinu, cos2u = 1 - 2 * sinu * sinu

        // The quick wobble, twice every turn.
        let temp1 = 0.5 * Self.j2 / pl, temp2 = temp1 / pl, cosi = cos(inclination)
        let mrt = rl * (1 - 1.5 * temp2 * betal * con41) + 0.5 * temp1 * x1mth2 * cos2u
        let su = atan2(sinu, cosu) - 0.25 * temp2 * x7thm1 * sin2u
        let xnode = nodem + 1.5 * temp2 * cosi * sin2u
        let xinc = inclination + 1.5 * temp2 * cosi * sin(inclination) * cos2u

        let distance = mrt * Self.radius
        return (
            distance * (cos(xnode) * cos(su) - sin(xnode) * cos(xinc) * sin(su)),
            distance * (sin(xnode) * cos(su) + cos(xnode) * cos(xinc) * sin(su)),
            distance * sin(xinc) * sin(su),
            (Self.mu * (2 / distance - 1 / (am * Self.radius))).squareRoot()
        )
    }
}
