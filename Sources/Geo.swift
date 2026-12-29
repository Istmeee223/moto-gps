import Foundation
import CoreLocation

// MARK: - Pure logic (unit tested on CI)

struct Coord: Codable, Equatable {
    var lat: Double
    var lon: Double
    var cl: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: lat, longitude: lon) }
    init(_ c: CLLocationCoordinate2D) { lat = c.latitude; lon = c.longitude }
    init(lat: Double, lon: Double) { self.lat = lat; self.lon = lon }
}

enum Geo {
    static func haversineKm(_ a: Coord, _ b: Coord) -> Double {
        let r = 6371.0
        let dLat = (b.lat - a.lat) * .pi / 180
        let dLon = (b.lon - a.lon) * .pi / 180
        let la1 = a.lat * .pi / 180, la2 = b.lat * .pi / 180
        let h = sin(dLat/2)*sin(dLat/2) + cos(la1)*cos(la2)*sin(dLon/2)*sin(dLon/2)
        return 2 * r * asin(min(1, sqrt(h)))
    }
    static func bearingDeg(_ a: Coord, _ b: Coord) -> Double {
        let la1 = a.lat * .pi / 180, la2 = b.lat * .pi / 180
        let dLon = (b.lon - a.lon) * .pi / 180
        let y = sin(dLon) * cos(la2)
        let x = cos(la1)*sin(la2) - sin(la1)*cos(la2)*cos(dLon)
        var deg = atan2(y, x) * 180 / .pi
        if deg < 0 { deg += 360 }
        return deg
    }
    /// Total absolute heading change per km. Higher = twistier.
    static func bendinessPerKm(_ pts: [Coord]) -> Double {
        guard pts.count > 2 else { return 0 }
        var dist = 0.0, turn = 0.0
        var prevBearing: Double? = nil
        // Sample every point but skip micro-segments that add GPS noise.
        var last = pts[0]
        for p in pts.dropFirst() {
            let d = haversineKm(last, p)
            if d < 0.02 { continue }
            dist += d
            let b = bearingDeg(last, p)
            if let pb = prevBearing {
                var diff = abs(b - pb)
                if diff > 180 { diff = 360 - diff }
                turn += diff
            }
            prevBearing = b
            last = p
        }
        guard dist > 0.5 else { return 0 }
        return turn / dist
    }
    static func offset(_ c: Coord, bearingDeg: Double, km: Double) -> Coord {
        let r = 6371.0
        let d = km / r
        let br = bearingDeg * .pi / 180
        let la1 = c.lat * .pi / 180, lo1 = c.lon * .pi / 180
        let la2 = asin(sin(la1)*cos(d) + cos(la1)*sin(d)*cos(br))
        let lo2 = lo1 + atan2(sin(br)*sin(d)*cos(la1), cos(d) - sin(la1)*sin(la2))
        return Coord(lat: la2 * 180 / .pi, lon: lo2 * 180 / .pi)
    }
    /// Waypoints for a circular loop of approx `km` circumference starting/ending at `start`,
    /// bulging in direction `bearingDeg`.
    static func loopWaypoints(start: Coord, bearingDeg: Double, km: Double) -> [Coord] {
        let radius = max(1.5, km / (2 * .pi))
        let center = offset(start, bearingDeg: bearingDeg, km: radius)
        var pts: [Coord] = [start]
        for i in 1...5 {
            // Angle around circle: start is at bearing+180 from center.
            let ang = bearingDeg + 180 + Double(i) * 60
            pts.append(offset(center, bearingDeg: ang, km: radius))
        }
        pts.append(start)
        return pts
    }
    static func distanceToPolylineKm(_ p: Coord, _ line: [Coord]) -> Double {
        guard let first = line.first else { return .infinity }
        var best = haversineKm(p, first)
        for q in line.dropFirst() { best = min(best, haversineKm(p, q)) }
        return best
    }
    static func remainingKm(from p: Coord, along line: [Coord]) -> Double {
        guard line.count > 1 else { return 0 }
        var bestIdx = 0, bestDist = Double.infinity
        for (i, q) in line.enumerated() {
            let d = haversineKm(p, q)
            if d < bestDist { bestDist = d; bestIdx = i }
        }
        var rem = bestDist
        for i in bestIdx..<(line.count - 1) { rem += haversineKm(line[i], line[i+1]) }
        return rem
    }
    /// Count distinct corners: heading changes >25deg, sampled on >=30m segments.
    static func cornerCount(_ pts: [Coord]) -> Int {
        guard pts.count > 2 else { return 0 }
        var corners = 0
        var prevBearing: Double? = nil
        var last = pts[0]
        var cornerSign = 0 // +1 turning right, -1 turning left, 0 not in a corner
        for p in pts.dropFirst() {
            let d = haversineKm(last, p)
            if d < 0.03 { continue }
            let b = bearingDeg(last, p)
            if let pb = prevBearing {
                var diff = b - pb
                if diff > 180 { diff -= 360 }
                if diff < -180 { diff += 360 }
                let sign = diff > 0 ? 1 : -1
                if abs(diff) > 25 {
                    // New corner if we weren't in one, or direction flipped
                    // (S-bends / switchbacks count each way). A long sweeper
                    // keeps turning the same way, so it counts once.
                    if cornerSign != sign { corners += 1; cornerSign = sign }
                } else if abs(diff) < 10 {
                    cornerSign = 0 // straightened out
                }
            }
            prevBearing = b
            last = p
        }
        return corners
    }
    /// Lean angle from gravity vector (portrait phone, x = sideways tilt).
    static func leanDegrees(gravityX: Double, gravityY: Double) -> Double {
        atan2(gravityX, -gravityY) * 180 / .pi
    }
    /// Crash heuristics (Detecht-style): hard impact while moving, or violent sudden stop.
    static func isCrashImpact(gForce: Double, speedKmh: Double) -> Bool {
        gForce > 6.0 && speedKmh > 15
    }
    static func isSuddenStop(prevKmh: Double, nowKmh: Double, dtSec: Double) -> Bool {
        dtSec > 0 && dtSec <= 3 && prevKmh > 40 && nowKmh < 8 && (prevKmh - nowKmh) > 35
    }
    static func gpx(name: String, points: [Coord], times: [Date]) -> String {
        let fmt = ISO8601DateFormatter()
        var s = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<gpx version=\"1.1\" creator=\"Moto GPS\" xmlns=\"http://www.topografix.com/GPX/1/1\">\n<trk><name>\(name)</name><trkseg>\n"
        for (i, p) in points.enumerated() {
            s += "<trkpt lat=\"\(p.lat)\" lon=\"\(p.lon)\">"
            if i < times.count { s += "<time>\(fmt.string(from: times[i]))</time>" }
            s += "</trkpt>\n"
        }
        s += "</trkseg></trk>\n</gpx>\n"
        return s
    }
}

