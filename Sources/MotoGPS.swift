import SwiftUI
import MapKit
import CoreLocation
import UIKit
import CoreMotion
import AudioToolbox

// MARK: - Models

struct RouteInfo: Identifiable {
    let id = UUID()
    var points: [Coord]
    var distanceKm: Double
    var durationMin: Double
    var bendiness: Double { Geo.bendinessPerKm(points) }
    var curvinessLabel: String {
        let b = bendiness
        if b > 55 { return "Very twisty" }
        if b > 35 { return "Twisty" }
        if b > 18 { return "Flowing" }
        return "Mostly straight"
    }
}

struct Ride: Codable, Identifiable {
    var id = UUID()
    var date: Date
    var distanceKm: Double
    var durationSec: Double
    var maxSpeedKmh: Double
    var points: [Coord]
    var times: [Date]
    var maxLeanDeg: Double? = nil
    var corners: Int? = nil
    var avgSpeedKmh: Double { durationSec > 0 ? distanceKm / (durationSec / 3600) : 0 }
}

struct SavedRoute: Codable, Identifiable {
    var id = UUID()
    var name: String
    var date: Date
    var distanceKm: Double
    var durationMin: Double
    var points: [Coord]
}

// MARK: - OSRM

enum RoutingError: Error, LocalizedError {
    case badResponse, noRoute, network(String)
    var errorDescription: String? {
        switch self {
        case .badResponse: return "Routing server sent something weird. Try again."
        case .noRoute: return "No road route found there. Try a different spot/distance."
        case .network(let m): return "Network: \(m)"
        }
    }
}

struct OSRMResponse: Decodable {
    struct Route: Decodable {
        struct Geometry: Decodable { let coordinates: [[Double]] }
        let distance: Double
        let duration: Double
        let geometry: Geometry
    }
    let code: String
    let routes: [Route]?
}

enum Router {
    static func route(through waypoints: [Coord], alternatives: Bool = false, noUTurnAtWaypoints: Bool = false) async throws -> [RouteInfo] {
        let coords = waypoints.map { "\($0.lon),\($0.lat)" }.joined(separator: ";")
        var urlStr = "https://router.project-osrm.org/route/v1/driving/\(coords)?overview=full&geometries=geojson&steps=false"
        // Stops OSRM sending you down a dead-end street to a waypoint
        // and U-turning back out the way you came.
        if noUTurnAtWaypoints { urlStr += "&continue_straight=true" }
        if alternatives { urlStr += "&alternatives=3" }
        guard let url = URL(string: urlStr) else { throw RoutingError.badResponse }
        var req = URLRequest(url: url)
        req.timeoutInterval = 25
        req.setValue("MotoGPS/1.0 (personal app)", forHTTPHeaderField: "User-Agent")
        let data: Data
        do {
            let (d, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                throw RoutingError.network("routing server HTTP \(http.statusCode)")
            }
            data = d
        } catch let e as RoutingError { throw e }
        catch { throw RoutingError.network(error.localizedDescription) }
        guard let decoded = try? JSONDecoder().decode(OSRMResponse.self, from: data) else {
            throw RoutingError.badResponse
        }
        guard decoded.code == "Ok", let routes = decoded.routes, !routes.isEmpty else {
            throw RoutingError.noRoute
        }
        return routes.compactMap { r in
            let pts = r.geometry.coordinates.compactMap { pair -> Coord? in
                guard pair.count >= 2 else { return nil }
                return Coord(lat: pair[1], lon: pair[0])
            }
            guard pts.count > 1 else { return nil }
            return RouteInfo(points: pts, distanceKm: r.distance / 1000, durationMin: r.duration / 60)
        }
    }

    /// Generate candidate loops in several directions, score bendiness, return curviest first.
    static func curvyLoops(start: Coord, targetKm: Double, seed: Int) async throws -> [RouteInfo] {
        let baseBearings: [Double] = [0, 45, 90, 135, 180, 225, 270, 315]
        var results: [RouteInfo] = []
        var lastError: Error? = nil
        // Rotate starting direction by seed so Regenerate explores new loops first.
        let ordered = (0..<baseBearings.count).map { baseBearings[($0 + seed) % baseBearings.count] }
        for bearing in ordered {
            let wps = Geo.loopWaypoints(start: start, bearingDeg: bearing, km: targetKm)
            do {
                if let r = try await route(through: wps, noUTurnAtWaypoints: true).first { results.append(r) }
            } catch { lastError = error }
            if results.count >= 6 { break }
        }
        if results.isEmpty { throw lastError ?? RoutingError.noRoute }
        // Score: bendiness, penalised for distance far from target.
        func score(_ r: RouteInfo) -> Double {
            let ratio = r.distanceKm / max(1, targetKm)
            let penalty = ratio < 0.6 || ratio > 1.7 ? 0.45 : (ratio < 0.8 || ratio > 1.35 ? 0.75 : 1.0)
            // Heavy penalty for U-turns and revisited/backtracked road.
            let uTurnPenalty = pow(0.6, Double(Geo.uTurnCount(r.points)))
            let backtrackPenalty = exp(-Geo.backtrackKm(r.points) / 1.5)
            return r.bendiness * penalty * uTurnPenalty * backtrackPenalty
        }
        return results.sorted { score($0) > score($1) }
    }
}

// MARK: - Location + recording

final class LocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    @Published var location: CLLocation? = nil
    @Published var heading: Double = 0
    @Published var authStatus: CLAuthorizationStatus = .notDetermined
    @Published var recording = false
    @Published var recPoints: [Coord] = []
    @Published var recTimes: [Date] = []
    @Published var recDistanceKm: Double = 0
    @Published var recStart: Date? = nil
    @Published var recMaxSpeed: Double = 0
    var onCrashSuspected: (() -> Void)? = nil
    private var lastSpeedSample: (kmh: Double, at: Date)? = nil
    private var crashCooldownUntil = Date.distantPast
    func noteCrashCheck() { crashCooldownUntil = Date().addingTimeInterval(60) }

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = 5
        manager.activityType = .automotiveNavigation
        authStatus = manager.authorizationStatus
    }
    func requestAndStart() {
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
        manager.startUpdatingLocation()
        manager.startUpdatingHeading()
    }
    var speedKmh: Double {
        guard let s = location?.speed, s >= 0 else { return 0 }
        return s * 3.6
    }
    func startRecording() {
        recPoints = []; recTimes = []; recDistanceKm = 0; recMaxSpeed = 0; lastSpeedSample = nil
        recStart = Date(); recording = true
        manager.allowsBackgroundLocationUpdates = true
        manager.pausesLocationUpdatesAutomatically = false
        if let loc = location { append(loc) }
    }
    func stopRecording() -> Ride? {
        recording = false
        manager.allowsBackgroundLocationUpdates = false
        guard let start = recStart, recPoints.count > 1 else { return nil }
        return Ride(date: start, distanceKm: recDistanceKm,
                    durationSec: Date().timeIntervalSince(start),
                    maxSpeedKmh: recMaxSpeed, points: recPoints, times: recTimes)
    }
    private func append(_ loc: CLLocation) {
        let c = Coord(loc.coordinate)
        if let last = recPoints.last {
            let d = Geo.haversineKm(last, c)
            if d < 0.003 { return } // ignore <3m jitter
            if d > 0.5 { /* GPS jump: keep point, don't count distance */ }
            else { recDistanceKm += d }
        }
        recPoints.append(c)
        recTimes.append(loc.timestamp)
        recMaxSpeed = max(recMaxSpeed, speedKmh)
    }
    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        authStatus = m.authorizationStatus
        if authStatus == .authorizedWhenInUse || authStatus == .authorizedAlways {
            m.startUpdatingLocation(); m.startUpdatingHeading()
        }
    }
    func locationManager(_ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        guard let loc = locs.last, loc.horizontalAccuracy >= 0, loc.horizontalAccuracy < 100 else { return }
        location = loc
        if loc.course >= 0 { heading = loc.course }
        if recording {
            append(loc)
            let now = speedKmh
            if let prev = lastSpeedSample, Date() > crashCooldownUntil,
               Geo.isSuddenStop(prevKmh: prev.kmh, nowKmh: now, dtSec: loc.timestamp.timeIntervalSince(prev.at)) {
                noteCrashCheck()
                onCrashSuspected?()
            }
            if now > 5 || lastSpeedSample == nil { lastSpeedSample = (now, loc.timestamp) }
        }
    }
    func locationManager(_ m: CLLocationManager, didUpdateHeading h: CLHeading) {
        if h.trueHeading >= 0, (location?.speed ?? 0) < 2 { heading = h.trueHeading }
    }
}

// MARK: - Motion: lean angle + crash impact (Detecht-style)

final class MotionManager: ObservableObject {
    private let motion = CMMotionManager()
    @Published var leanDeg: Double = 0
    @Published var maxLeanDeg: Double = 0
    private var leanOffset: Double = 0
    private var lastRawLean: Double = 0
    var onCrashSuspected: (() -> Void)? = nil
    var speedProvider: () -> Double = { 0 }
    private var crashCooldownUntil = Date.distantPast

    func start() {
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 30.0
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let self = self, let d = data else { return }
            let raw = Geo.leanDegrees(gravityX: d.gravity.x, gravityY: d.gravity.y)
            self.lastRawLean = raw
            var lean = raw - self.leanOffset
            if lean > 180 { lean -= 360 }
            if lean < -180 { lean += 360 }
            // Only trust lean while actually moving; parked tilt is not cornering.
            if self.speedProvider() > 10 {
                self.leanDeg = lean
                self.maxLeanDeg = max(self.maxLeanDeg, abs(lean))
            } else {
                self.leanDeg = lean
            }
            let a = d.userAcceleration
            let g = sqrt(a.x*a.x + a.y*a.y + a.z*a.z)
            if Date() > self.crashCooldownUntil,
               Geo.isCrashImpact(gForce: g, speedKmh: self.speedProvider()) {
                self.crashCooldownUntil = Date().addingTimeInterval(60)
                self.onCrashSuspected?()
            }
        }
    }
    func calibrate() { leanOffset = lastRawLean; maxLeanDeg = 0; leanDeg = 0 }
    func stop() { motion.stopDeviceMotionUpdates() }
}

// MARK: - Storage

final class Store: ObservableObject {
    @Published var rides: [Ride] = []
    @Published var savedRoutes: [SavedRoute] = []
    private var dir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    init() { load() }
    func load() {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        if let d = try? Data(contentsOf: dir.appendingPathComponent("rides.json")),
           let v = try? dec.decode([Ride].self, from: d) { rides = v }
        if let d = try? Data(contentsOf: dir.appendingPathComponent("routes.json")),
           let v = try? dec.decode([SavedRoute].self, from: d) { savedRoutes = v }
    }
    func save() {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        if let d = try? enc.encode(rides) { try? d.write(to: dir.appendingPathComponent("rides.json")) }
        if let d = try? enc.encode(savedRoutes) { try? d.write(to: dir.appendingPathComponent("routes.json")) }
    }
    func addRide(_ r: Ride) { rides.insert(r, at: 0); save() }
    func addRoute(_ r: RouteInfo, name: String) {
        savedRoutes.insert(SavedRoute(name: name, date: Date(), distanceKm: r.distanceKm,
                                      durationMin: r.durationMin, points: r.points), at: 0)
        save()
    }
}

// MARK: - Map view

struct MapView: UIViewRepresentable {
    @ObservedObject var loc: LocationManager
    var route: RouteInfo?
    var destination: Coord?
    var headingUp: Bool
    var follow: Bool
    @Binding var zoomDistance: Double // camera distance in metres, user-adjustable
    var onTap: (Coord) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onTap: onTap) }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var onTap: (Coord) -> Void
        var onZoomChange: ((Double) -> Void)? = nil
        func mapView(_ map: MKMapView, regionDidChangeAnimated animated: Bool) {
            // Keep the stored zoom in sync with pinch/button changes so
            // follow mode never snaps back to a fixed zoom.
            onZoomChange?(map.camera.centerCoordinateDistance)
        }
        var lastRouteID: UUID? = nil
        var lastDestination: Coord? = nil
        var didCenter = false
        init(onTap: @escaping (Coord) -> Void) { self.onTap = onTap }
        @objc func tapped(_ g: UITapGestureRecognizer) {
            guard let map = g.view as? MKMapView else { return }
            let pt = g.location(in: map)
            onTap(Coord(map.convert(pt, toCoordinateFrom: map)))
        }
        func mapView(_ map: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let line = overlay as? MKPolyline {
                let r = MKPolylineRenderer(polyline: line)
                r.strokeColor = UIColor.systemOrange
                r.lineWidth = 6
                r.lineCap = .round; r.lineJoin = .round
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }
    }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsUserLocation = true
        map.showsCompass = true
        map.showsScale = true
        map.mapType = .standard
        if #available(iOS 13.0, *) { map.overrideUserInterfaceStyle = .dark }
        // Default: Auckland
        map.setRegion(MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: -36.8485, longitude: 174.7633),
                                         span: MKCoordinateSpan(latitudeDelta: 0.25, longitudeDelta: 0.25)), animated: false)
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        map.addGestureRecognizer(tap)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        context.coordinator.onTap = onTap
        let zoomBinding = $zoomDistance
        context.coordinator.onZoomChange = { d in
            if d > 80 && abs(d - zoomBinding.wrappedValue) / zoomBinding.wrappedValue > 0.08 {
                DispatchQueue.main.async { zoomBinding.wrappedValue = d }
            }
        }
        // Route overlay
        if route?.id != context.coordinator.lastRouteID {
            context.coordinator.lastRouteID = route?.id
            map.removeOverlays(map.overlays)
            if let route = route, route.points.count > 1 {
                let coords = route.points.map { $0.cl }
                map.addOverlay(MKPolyline(coordinates: coords, count: coords.count))
                if !follow {
                    map.setVisibleMapRect(MKPolyline(coordinates: coords, count: coords.count).boundingMapRect,
                                          edgePadding: UIEdgeInsets(top: 80, left: 40, bottom: 260, right: 40), animated: true)
                }
            }
        }
        if destination != context.coordinator.lastDestination {
            context.coordinator.lastDestination = destination
            map.removeAnnotations(map.annotations.filter { !($0 is MKUserLocation) })
            if let d = destination {
                let pin = MKPointAnnotation(); pin.coordinate = d.cl; pin.title = "Destination"
                map.addAnnotation(pin)
            }
        }
        // Follow camera
        if follow, let l = loc.location {
            let cam = MKMapCamera(lookingAtCenter: l.coordinate, fromDistance: max(120, zoomDistance),
                                  pitch: 0, heading: headingUp ? loc.heading : 0)
            map.setCamera(cam, animated: true)
            context.coordinator.didCenter = true
        } else if !context.coordinator.didCenter, let l = loc.location {
            context.coordinator.didCenter = true
            map.setRegion(MKCoordinateRegion(center: l.coordinate,
                                             span: MKCoordinateSpan(latitudeDelta: 0.08, longitudeDelta: 0.08)), animated: true)
        }
    }
}

// MARK: - Share sheet

struct ShareSheet: UIViewControllerRepresentable {
    var items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

// MARK: - Main UI

enum Panel: String, CaseIterable { case curvy = "Curvy", route = "Route", ride = "Ride", saved = "Saved", safety = "Safety" }

struct ContentView: View {
    @StateObject var loc = LocationManager()
    @StateObject var store = Store()
    @StateObject var motion = MotionManager()
    @AppStorage("emergencyContact") var emergencyContact: String = ""
    @AppStorage("crashDetectionOn") var crashDetectionOn: Bool = true
    @State var crashCountdown: Int? = nil
    @State var showSOS = false
    @State var panel: Panel = .curvy
    @State var route: RouteInfo? = nil
    @State var alternatives: [RouteInfo] = []
    @State var destination: Coord? = nil
    @State var headingUp = true
    @State var follow = false
    @State var zoomDistance: Double = 900
    @State var riding = false
    @State var targetKm: Double = 60
    @State var busy = false
    @State var errorText: String? = nil
    @State var seed = 0
    @State var shareItems: [Any]? = nil
    @State var tick = Date()
    let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack(alignment: .top) {
            MapView(loc: loc, route: route, destination: destination,
                    headingUp: headingUp, follow: follow || riding,
                    zoomDistance: $zoomDistance) { tapped in
                if panel == .route && !riding { destination = tapped }
            }
            .ignoresSafeArea()

            VStack(spacing: 8) {
                HStack {
                    speedPill
                    if riding {
                        VStack(spacing: 0) {
                            Text("\(Int(abs(motion.leanDeg).rounded()))°").font(.system(size: 28, weight: .bold, design: .rounded)).foregroundColor(.white)
                            Text(motion.leanDeg < -2 ? "lean L" : (motion.leanDeg > 2 ? "lean R" : "lean")).font(.caption.bold()).foregroundColor(.orange)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Color.black.opacity(0.72)).cornerRadius(16)
                    }
                    Spacer()
                    if riding, let r = route, let l = loc.location {
                        let here = Coord(l.coordinate)
                        let off = Geo.distanceToPolylineKm(here, r.points)
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(String(format: "%.1f km left", Geo.remainingKm(from: here, along: r.points)))
                                .font(.headline).foregroundColor(.white)
                            Text(off > 0.15 ? "OFF ROUTE (\(Int(off*1000))m)" : "On route")
                                .font(.caption.bold())
                                .foregroundColor(off > 0.15 ? .red : .green)
                        }
                        .padding(10).background(Color.black.opacity(0.72)).cornerRadius(14)
                    }
                }
                if loc.authStatus == .denied || loc.authStatus == .restricted {
                    Text("Location is off for Moto GPS. Settings → Privacy → Location Services → Moto GPS → While Using.")
                        .font(.footnote).foregroundColor(.white)
                        .padding(10).background(Color.red.opacity(0.85)).cornerRadius(12)
                }
                HStack {
                    Spacer()
                    VStack(spacing: 8) {
                        Button { zoomDistance = max(120, zoomDistance / 1.6) } label: {
                            Image(systemName: "plus").font(.title2.bold()).foregroundColor(.white)
                                .frame(width: 52, height: 52).background(Color.black.opacity(0.72)).cornerRadius(16)
                        }
                        Button { zoomDistance = min(20000, zoomDistance * 1.6) } label: {
                            Image(systemName: "minus").font(.title2.bold()).foregroundColor(.white)
                                .frame(width: 52, height: 52).background(Color.black.opacity(0.72)).cornerRadius(16)
                        }
                    }
                }
                Spacer()
                bottomPanel
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
        .overlay { crashOverlay }
        .preferredColorScheme(.dark)
        .onAppear { loc.requestAndStart() }
        .onReceive(timer) { t in
            tick = t
            if let c = crashCountdown {
                if c <= 1 { crashCountdown = nil; showSOS = true }
                else { crashCountdown = c - 1 }
            }
        }
        .sheet(isPresented: Binding(get: { shareItems != nil }, set: { if !$0 { shareItems = nil } })) {
            if let items = shareItems { ShareSheet(items: items) }
        }
        .alert("Hmm", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorText ?? "") }
    }

    var speedPill: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("\(Int(loc.speedKmh.rounded()))").font(.system(size: 40, weight: .bold, design: .rounded)).foregroundColor(.white)
            Text("km/h").font(.caption.bold()).foregroundColor(.orange)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Color.black.opacity(0.72)).cornerRadius(16)
    }

    var bottomPanel: some View {
        VStack(spacing: 10) {
            if !riding {
                Picker("", selection: $panel) {
                    ForEach(Panel.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            switch riding ? .ride : panel {
            case .curvy: curvyPanel
            case .route: routePanel
            case .ride: ridePanel
            case .saved: savedPanel
            case .safety: safetyPanel
            }
        }
        .padding(14)
        .background(Color.black.opacity(0.82))
        .cornerRadius(20)
        .padding(.bottom, 6)
    }

    func bigButton(_ title: String, color: Color = .orange, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.headline).foregroundColor(.black)
                .frame(maxWidth: .infinity).padding(.vertical, 16)
                .background(color).cornerRadius(16)
        }
        .disabled(busy)
        .opacity(busy ? 0.5 : 1)
    }

    var routeSummary: some View {
        Group {
            if let r = route {
                HStack(spacing: 14) {
                    Label(String(format: "%.0f km", r.distanceKm), systemImage: "map")
                    Label(String(format: "%.0f min", r.durationMin), systemImage: "clock")
                    Label(r.curvinessLabel, systemImage: "arrow.triangle.turn.up.right.circle")
                }
                .font(.subheadline.bold()).foregroundColor(.white)
            }
        }
    }

    var curvyPanel: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Loop distance").foregroundColor(.white).font(.subheadline.bold())
                Spacer()
                Text("\(Int(targetKm)) km").foregroundColor(.orange).font(.headline)
            }
            Slider(value: $targetKm, in: 20...200, step: 5).accentColor(.orange)
            routeSummary
            if busy { ProgressView("Finding the twisty way…").foregroundColor(.white) }
            HStack(spacing: 10) {
                bigButton(route == nil ? "Generate curvy loop" : "Regenerate") { generateCurvy() }
                if route != nil {
                    bigButton("Ride it", color: .green) { startRide() }
                }
            }
            if route != nil {
                Button("Save route") {
                    if let r = route { store.addRoute(r, name: "Curvy \(Int(r.distanceKm))km loop") }
                }.foregroundColor(.orange).font(.subheadline.bold())
            }
            Text("Loops start/end at your location. Routing needs data.")
                .font(.caption).foregroundColor(.gray)
        }
    }

    var routePanel: some View {
        VStack(spacing: 10) {
            Text(destination == nil ? "Tap the map to drop a destination" : "Destination set — tap map to move it")
                .foregroundColor(.white).font(.subheadline.bold())
            routeSummary
            if alternatives.count > 1 {
                HStack(spacing: 8) {
                    ForEach(Array(alternatives.enumerated()), id: \.offset) { i, alt in
                        Button("\(Int(alt.distanceKm))km · \(alt.curvinessLabel)") { route = alt }
                            .font(.caption.bold()).padding(8)
                            .background(route?.id == alt.id ? Color.orange : Color.white.opacity(0.15))
                            .foregroundColor(route?.id == alt.id ? .black : .white)
                            .cornerRadius(10)
                    }
                }
            }
            if busy { ProgressView("Routing…").foregroundColor(.white) }
            HStack(spacing: 10) {
                bigButton("Route there") { routeToDestination() }
                if route != nil { bigButton("Ride it", color: .green) { startRide() } }
            }
        }
    }

    var ridePanel: some View {
        VStack(spacing: 10) {
            if loc.recording {
                let elapsed = loc.recStart.map { tick.timeIntervalSince($0) } ?? 0
                HStack(spacing: 16) {
                    Label(String(format: "%.1f km", loc.recDistanceKm), systemImage: "map")
                    Label(formatDuration(elapsed), systemImage: "timer")
                    Label("max \(Int(loc.recMaxSpeed))", systemImage: "bolt.fill")
                }.font(.headline).foregroundColor(.white)
                HStack(spacing: 16) {
                    Label("lean max \(Int(motion.maxLeanDeg.rounded()))°", systemImage: "angle")
                    Label("\(Geo.cornerCount(loc.recPoints)) corners", systemImage: "arrow.triangle.turn.up.right.circle")
                    if crashDetectionOn { Label("crash detect ON", systemImage: "shield") }
                }.font(.subheadline.bold()).foregroundColor(.orange)
                HStack(spacing: 10) {
                    bigButton(headingUp ? "Heading-up: ON" : "Heading-up: OFF", color: .white) { headingUp.toggle() }
                    bigButton("Stop + save", color: .red) { stopRide() }
                }
            } else {
                routeSummary
                bigButton(route == nil ? "Start recording (free ride)" : "Start ride") { startRide() }
                Text("Records your track + speed. No voice guidance — follow the orange line.")
                    .font(.caption).foregroundColor(.gray)
            }
        }
    }

    var savedPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Saved routes").font(.headline).foregroundColor(.white)
                if store.savedRoutes.isEmpty { Text("None yet. Generate a curvy loop and save it.").foregroundColor(.gray).font(.footnote) }
                ForEach(store.savedRoutes) { sr in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(sr.name).foregroundColor(.white).font(.subheadline.bold())
                            Text(String(format: "%.0f km · %.0f min", sr.distanceKm, sr.durationMin))
                                .foregroundColor(.gray).font(.caption)
                        }
                        Spacer()
                        Button("Load") {
                            route = RouteInfo(points: sr.points, distanceKm: sr.distanceKm, durationMin: sr.durationMin)
                            panel = .ride
                        }.foregroundColor(.orange).font(.subheadline.bold())
                        Button("GPX") { exportGPX(name: sr.name, points: sr.points, times: []) }
                            .foregroundColor(.orange).font(.subheadline.bold())
                    }
                }
                Divider().background(Color.gray)
                Text("Past rides").font(.headline).foregroundColor(.white)
                if store.rides.isEmpty { Text("No rides recorded yet.").foregroundColor(.gray).font(.footnote) }
                ForEach(store.rides) { ride in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(ride.date.formatted(date: .abbreviated, time: .shortened))
                                .foregroundColor(.white).font(.subheadline.bold())
                            Text(String(format: "%.1f km · %@ · avg %.0f · max %.0f km/h",
                                        ride.distanceKm, formatDuration(ride.durationSec),
                                        ride.avgSpeedKmh, ride.maxSpeedKmh)
                                 + (ride.maxLeanDeg.map { String(format: " · lean %.0f°", $0) } ?? "")
                                 + (ride.corners.map { " · \($0) corners" } ?? ""))
                                .foregroundColor(.gray).font(.caption)
                        }
                        Spacer()
                        Button("GPX") { exportGPX(name: "Moto GPS ride", points: ride.points, times: ride.times) }
                            .foregroundColor(.orange).font(.subheadline.bold())
                    }
                }
            }
        }
        .frame(maxHeight: 260)
    }

    var safetyPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Crash detection", isOn: $crashDetectionOn)
                .foregroundColor(.white).font(.headline).tint(.orange)
            Text("While recording, a hard impact or violent sudden stop starts a 30s countdown. No cancel = SOS screen with your location.")
                .font(.caption).foregroundColor(.gray)
            TextField("Emergency contact number (e.g. 021…)", text: $emergencyContact)
                .keyboardType(.phonePad).foregroundColor(.white)
                .padding(12).background(Color.white.opacity(0.12)).cornerRadius(12)
            Text("Heads up: iOS won't let any app auto-send an SMS. The SOS screen gives you one-tap Text (pre-filled with your coordinates) and Call 111. Keep the phone mounted upright and tap Calibrate lean at ride start (done automatically).")
                .font(.caption).foregroundColor(.gray)
            bigButton("Test crash countdown", color: .white) { triggerCrashCountdown() }
        }
    }

    @ViewBuilder var crashOverlay: some View {
        if let c = crashCountdown {
            ZStack {
                Color.red.opacity(0.94).ignoresSafeArea()
                VStack(spacing: 18) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 56)).foregroundColor(.white)
                    Text("Crash detected?").font(.largeTitle.bold()).foregroundColor(.white)
                    Text("\(c)").font(.system(size: 90, weight: .bold, design: .rounded)).foregroundColor(.white)
                    Text("SOS screen opens when this hits zero.").foregroundColor(.white)
                    Button {
                        crashCountdown = nil
                    } label: {
                        Text("I'M OK").font(.title.bold()).foregroundColor(.black)
                            .frame(maxWidth: .infinity).padding(.vertical, 22)
                            .background(Color.white).cornerRadius(18)
                    }.padding(.horizontal, 24)
                }
            }
        } else if showSOS {
            ZStack {
                Color.black.opacity(0.96).ignoresSafeArea()
                VStack(spacing: 16) {
                    Text("SOS").font(.system(size: 64, weight: .bold)).foregroundColor(.red)
                    if let l = loc.location {
                        Text(String(format: "%.5f, %.5f", l.coordinate.latitude, l.coordinate.longitude))
                            .font(.headline).foregroundColor(.white)
                        Text("Your coordinates — read these out if you call.").font(.caption).foregroundColor(.gray)
                    } else {
                        Text("No GPS fix.").foregroundColor(.white)
                    }
                    if !emergencyContact.isEmpty, let l = loc.location {
                        let body = "SOS — I may have crashed my motorcycle. My location: \(String(format: "%.5f,%.5f", l.coordinate.latitude, l.coordinate.longitude)) https://maps.apple.com/?q=\(l.coordinate.latitude),\(l.coordinate.longitude)"
                        if let enc = body.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                           let url = URL(string: "sms:\(emergencyContact)&body=\(enc)") {
                            Link(destination: url) {
                                Text("Text emergency contact").font(.headline).foregroundColor(.black)
                                    .frame(maxWidth: .infinity).padding(.vertical, 18)
                                    .background(Color.orange).cornerRadius(16)
                            }.padding(.horizontal, 24)
                        }
                    } else if emergencyContact.isEmpty {
                        Text("No emergency contact set (Safety tab).").font(.footnote).foregroundColor(.orange)
                    }
                    if let url = URL(string: "tel://111") {
                        Link(destination: url) {
                            Text("Call 111").font(.headline).foregroundColor(.white)
                                .frame(maxWidth: .infinity).padding(.vertical, 18)
                                .background(Color.red).cornerRadius(16)
                        }.padding(.horizontal, 24)
                    }
                    Button("Close — I'm OK") { showSOS = false }
                        .foregroundColor(.white).font(.headline).padding(.top, 8)
                }
            }
        }
    }

    func triggerCrashCountdown() {
        guard crashCountdown == nil, !showSOS else { return }
        crashCountdown = 30
        AudioServicesPlaySystemSound(1005)
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }

    func formatDuration(_ sec: Double) -> String {
        let s = Int(sec)
        if s >= 3600 { return String(format: "%dh %02dm", s/3600, (s%3600)/60) }
        return String(format: "%dm %02ds", s/60, s%60)
    }

    func generateCurvy() {
        guard let l = loc.location else {
            errorText = "No GPS fix yet. Wait a few seconds outside, or check location permission."
            loc.requestAndStart(); return
        }
        busy = true; seed += 1
        let start = Coord(l.coordinate), km = targetKm, s = seed
        Task {
            do {
                let loops = try await Router.curvyLoops(start: start, targetKm: km, seed: s)
                await MainActor.run {
                    alternatives = loops
                    route = loops.first
                    destination = nil
                    busy = false
                }
            } catch {
                await MainActor.run { errorText = error.localizedDescription; busy = false }
            }
        }
    }

    func routeToDestination() {
        guard let l = loc.location else { errorText = "No GPS fix yet."; loc.requestAndStart(); return }
        guard let dest = destination else { errorText = "Tap the map first to set a destination."; return }
        busy = true
        let start = Coord(l.coordinate)
        Task {
            do {
                let alts = try await Router.route(through: [start, dest], alternatives: true)
                await MainActor.run {
                    alternatives = alts.sorted { $0.bendiness > $1.bendiness }
                    route = alternatives.first
                    busy = false
                }
            } catch {
                await MainActor.run { errorText = error.localizedDescription; busy = false }
            }
        }
    }

    func startRide() {
        riding = true; follow = true
        UIApplication.shared.isIdleTimerDisabled = true
        motion.speedProvider = { [weak loc] in loc?.speedKmh ?? 0 }
        motion.onCrashSuspected = { if crashDetectionOn { triggerCrashCountdown() } }
        loc.onCrashSuspected = { if crashDetectionOn { triggerCrashCountdown() } }
        motion.start()
        motion.calibrate()
        loc.startRecording()
    }
    func stopRide() {
        riding = false; follow = false
        UIApplication.shared.isIdleTimerDisabled = false
        motion.stop()
        if var ride = loc.stopRecording() {
            ride.maxLeanDeg = motion.maxLeanDeg
            ride.corners = Geo.cornerCount(ride.points)
            store.addRide(ride)
        }
        panel = .saved
    }
    func exportGPX(name: String, points: [Coord], times: [Date]) {
        let xml = Geo.gpx(name: name, points: points, times: times)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("motogps-\(Int(Date().timeIntervalSince1970)).gpx")
        try? xml.write(to: url, atomically: true, encoding: .utf8)
        shareItems = [url]
    }
}

@main
struct MotoGPSApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
