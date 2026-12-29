import Foundation

var failures = 0
func check(_ name: String, _ cond: Bool) {
    print("\(cond ? "PASS" : "FAIL"): \(name)")
    if !cond { failures += 1 }
}

// Haversine: Auckland CBD -> Hamilton approx 106km straight line
let akl = Coord(lat: -36.8485, lon: 174.7633)
let ham = Coord(lat: -37.7870, lon: 175.2793)
let d = Geo.haversineKm(akl, ham)
check("haversine akl-ham ~106km (got \(d))", d > 95 && d < 120)
check("haversine self = 0", Geo.haversineKm(akl, akl) == 0)

// Bearing north
let north = Coord(lat: -36.7485, lon: 174.7633)
check("bearing north ~0", Geo.bearingDeg(akl, north) < 1 || Geo.bearingDeg(akl, north) > 359)

// Bendiness: straight line low, zigzag high
var straight: [Coord] = []
var zigzag: [Coord] = []
for i in 0...20 {
    straight.append(Coord(lat: -36.85 + Double(i) * 0.01, lon: 174.76))
    zigzag.append(Coord(lat: -36.85 + Double(i) * 0.01, lon: 174.76 + (i % 2 == 0 ? 0.008 : -0.008)))
}
let bs = Geo.bendinessPerKm(straight)
let bz = Geo.bendinessPerKm(zigzag)
check("bendiness straight low (got \(bs))", bs < 2)
check("bendiness zigzag high (got \(bz))", bz > 40)
check("bendiness empty = 0", Geo.bendinessPerKm([]) == 0)
check("bendiness 2pts = 0", Geo.bendinessPerKm([akl, ham]) == 0)

// Loop waypoints: start=end, radius sane
let wps = Geo.loopWaypoints(start: akl, bearingDeg: 90, km: 60)
check("loop wp count 7", wps.count == 7)
check("loop starts/ends at start", wps.first == akl && wps.last == akl)
let maxDist = wps.map { Geo.haversineKm(akl, $0) }.max() ?? 0
check("loop max dist ~11km for 60km loop (got \(maxDist))", maxDist > 8 && maxDist < 14)

// Offset
let east10 = Geo.offset(akl, bearingDeg: 90, km: 10)
check("offset 10km east", abs(Geo.haversineKm(akl, east10) - 10) < 0.2 && east10.lon > akl.lon)

// Remaining / off-route
let line = [Coord(lat: -36.85, lon: 174.76), Coord(lat: -36.75, lon: 174.76), Coord(lat: -36.65, lon: 174.76)]
let rem = Geo.remainingKm(from: line[0], along: line)
check("remaining ~22km (got \(rem))", rem > 20 && rem < 24)
check("off-route near line small", Geo.distanceToPolylineKm(line[1], line) < 0.01)

// GPX validity basics
let gpx = Geo.gpx(name: "test", points: [akl, ham], times: [Date(), Date()])
check("gpx header", gpx.contains("<?xml") && gpx.contains("<gpx version=\"1.1\""))
check("gpx points", gpx.contains("lat=\"-36.8485\"") && gpx.contains("</gpx>"))

// Corners: straight = 0, zigzag many
check("corners straight = 0", Geo.cornerCount(straight) == 0)
check("corners zigzag > 3 (got \(Geo.cornerCount(zigzag)))", Geo.cornerCount(zigzag) > 3)
// Lean: upright phone gravity (0,-1) = 0deg; tilted right ~30deg
check("lean upright ~0", abs(Geo.leanDegrees(gravityX: 0, gravityY: -1)) < 0.1)
check("lean 30deg", abs(Geo.leanDegrees(gravityX: 0.5, gravityY: -0.866) - 30) < 0.5)
// Crash heuristics
check("crash impact triggers", Geo.isCrashImpact(gForce: 8, speedKmh: 60))
check("phone drop at standstill no trigger", !Geo.isCrashImpact(gForce: 8, speedKmh: 0))
check("normal bump no trigger", !Geo.isCrashImpact(gForce: 2, speedKmh: 60))
check("sudden stop triggers", Geo.isSuddenStop(prevKmh: 80, nowKmh: 2, dtSec: 2))
check("normal braking no trigger", !Geo.isSuddenStop(prevKmh: 50, nowKmh: 30, dtSec: 2))
check("slow stop no trigger", !Geo.isSuddenStop(prevKmh: 80, nowKmh: 2, dtSec: 10))

// U-turns: dead-end backtrack counts, normal loop doesn't
var deadEnd: [Coord] = []
for i in 0...10 { deadEnd.append(Coord(lat: -36.85 + Double(i) * 0.002, lon: 174.76)) }
for i in stride(from: 9, through: 0, by: -1) { deadEnd.append(Coord(lat: -36.85 + Double(i) * 0.002, lon: 174.7601)) }
check("u-turn dead end >= 1 (got \(Geo.uTurnCount(deadEnd)))", Geo.uTurnCount(deadEnd) >= 1)
check("u-turn straight = 0", Geo.uTurnCount(straight) == 0)
check("u-turn zigzag = 0 (got \(Geo.uTurnCount(zigzag)))", Geo.uTurnCount(zigzag) == 0)
check("backtrack dead end > 0.3km (got \(Geo.backtrackKm(deadEnd)))", Geo.backtrackKm(deadEnd) > 0.3)
check("backtrack straight = 0", Geo.backtrackKm(straight) == 0)

if failures > 0 { print("\(failures) FAILURES"); exit(1) }
print("ALL TESTS PASSED")
