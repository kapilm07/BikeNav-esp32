import SwiftUI
import UIKit
import MapKit
import CoreLocation
import CoreBluetooth
import Combine
import AVFoundation

@main
struct BikeNavApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct OSM: Decodable {
    struct Point: Decodable { let lat: Double; let lon: Double }
    struct Way: Decodable { let geometry: [Point]?; let tags: [String: String]? }
    let elements: [Way]
}
struct Road { let pts: [MKMapPoint]; let major: Bool; let name: String? }

@MainActor
final class Nav: NSObject, ObservableObject, @preconcurrency CLLocationManagerDelegate,
                 @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate,
                 @preconcurrency MKLocalSearchCompleterDelegate {
    @Published var suggestions: [MKLocalSearchCompletion] = []
    @Published var path: [MKPolyline] = []
    @Published var voice = true
    private let completer = MKLocalSearchCompleter()
    private let speaker = AVSpeechSynthesizer()
    private var spoken: Set<String> = []
    private var lastFix: CLLocation?
    private var shown = 0.0
    private var offCount = 0
    private var zoom = 0
    private var pace = 0.25   // seconds per metre
    @Published var status = "Ready"
    @Published var linked = false
    @Published var results: [MKMapItem] = []
    @Published var preview: UIImage?

    private let serviceID = CBUUID(string: "7b1e0001-5c2a-4f6b-9a1d-2f3c4b5a6d7e")
    private let charID = CBUUID(string: "7b1e0002-5c2a-4f6b-9a1d-2f3c4b5a6d7e")
    private let location = CLLocationManager()
    private var central: CBCentralManager!
    private var device: CBPeripheral?
    private var writer: CBCharacteristic?
    private var pending: [Data] = []

    private var destination: MKMapItem?
    private var steps: [MKRoute.Step] = []
    private var index = 0
    private var routing = false
    private var lastRoute = Date.distantPast
    private var roads: [Road] = []
    private var roadCenter: CLLocation?
    private var lastFetch = Date.distantPast
    private var heading: Double?

    override init() {
        super.init()
        location.delegate = self
        location.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        location.activityType = .otherNavigation
        location.pausesLocationUpdatesAutomatically = false
        location.requestWhenInUseAuthorization()
        central = CBCentralManager(delegate: self, queue: nil)
        completer.delegate = self
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .voicePrompt, options: .mixWithOthers)
        Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.render() }
        }
    }

    func suggest(_ text: String) {
        if let here = location.location {
            completer.region = MKCoordinateRegion(center: here.coordinate, latitudinalMeters: 50000, longitudinalMeters: 50000)
        }
        if text.isEmpty { suggestions = [] } else { completer.queryFragment = text }
    }
    func completerDidUpdateResults(_ c: MKLocalSearchCompleter) { suggestions = Array(c.results.prefix(6)) }

    func find(_ completion: MKLocalSearchCompletion) async -> MKMapItem? {
        try? await MKLocalSearch(request: MKLocalSearch.Request(completion: completion)).start().mapItems.first
    }
    // "11.6643, 78.1460"
    func coordinate(_ text: String) -> MKMapItem? {
        let n = text.split { ", ".contains($0) }.compactMap { Double($0) }
        guard n.count == 2, abs(n[0]) <= 90, abs(n[1]) <= 180 else { return nil }
        let item = MKMapItem(location: CLLocation(latitude: n[0], longitude: n[1]), address: nil)
        item.name = "\(n[0]), \(n[1])"
        return item
    }
    func zoomBy(_ d: Int) { zoom = max(-2, min(2, zoom + d)) }

    func go(to item: MKMapItem) {
        destination = item
        steps = []
        path = []
        spoken = []
        heading = nil
        lastRoute = .distantPast
        location.allowsBackgroundLocationUpdates = true
        location.showsBackgroundLocationIndicator = true
        location.startUpdatingLocation()
        status = "Finding route..."
    }

    func stop() {
        destination = nil
        steps = []
        path = []
        location.stopUpdatingLocation()
        status = "Stopped"
    }

    private func route(from here: CLLocation) {
        guard let dest = destination, !routing,
              Date().timeIntervalSince(lastRoute) > 6 else { return }
        routing = true
        lastRoute = Date()
        Task {
            defer { routing = false }
            for type in [MKDirectionsTransportType.cycling, .automobile] {
                let request = MKDirections.Request()
                request.source = MKMapItem(location: here, address: nil)
                request.destination = dest
                request.transportType = type
                if let r = try? await MKDirections(request: request).calculate().routes.first {
                    guard destination == dest else { return }
                    steps = r.steps.filter { $0.polyline.pointCount > 1 && $0.distance > 0 }
                    index = 0
                    offCount = 0
                    spoken = []
                    path = [r.polyline]
                    pace = r.expectedTravelTime / max(1, r.distance)
                    status = type == .cycling ? "Navigating (cycling)" : "Navigating (road route)"
                    return
                }
            }
            status = "No route found, retrying"
        }
    }

    // Roads around the rider, from OpenStreetMap
    private func fetchRoads(_ here: CLLocation) {
        if let c = roadCenter, here.distance(from: c) < 200 { return }
        guard Date().timeIntervalSince(lastFetch) > 10 else { return }
        lastFetch = Date()
        let c = here.coordinate
        let query = "[out:json][timeout:20];way[highway](around:450,\(c.latitude),\(c.longitude));out tags geom;"
        var request = URLRequest(url: URL(string: "https://overpass-api.de/api/interpreter")!)
        request.httpMethod = "POST"
        request.setValue("BikeNav-hobby/1.0", forHTTPHeaderField: "User-Agent")
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        request.httpBody = Data("data=\(encoded)".utf8)
        Task {
            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  let osm = try? JSONDecoder().decode(OSM.self, from: data) else { return }
            let big = ["trunk", "primary", "secondary", "tertiary", "motorway"]
            roads = osm.elements.compactMap { way in
                guard let g = way.geometry else { return nil }
                return Road(pts: g.map { MKMapPoint(CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon)) },
                            major: big.contains(way.tags?["highway"] ?? ""),
                            name: way.tags?["name:en"] ?? way.tags?["name"] ?? way.tags?["ref"])
            }
            roadCenter = here
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations list: [CLLocation]) {
        guard let here = list.last, destination != nil,
              here.horizontalAccuracy >= 0, here.horizontalAccuracy < 50 else { return }
        lastFix = here
        fetchRoads(here)
        guard !steps.isEmpty else { route(from: here); return }
        let me = MKMapPoint(here.coordinate)
        var current = measure(me, steps[index])
        // look a few steps ahead in case a short one was skipped
        for i in (index + 1)..<max(index + 1, min(index + 4, steps.count)) {
            let next = measure(me, steps[i])
            if (i == index + 1 && current.left < 12) || (current.off > 20 && next.off < current.off - 10) {
                index = i
                current = measure(me, steps[i])
            }
        }
        offCount = current.off > 40 ? offCount + 1 : 0
        if offCount >= 3 { route(from: here) }
        if here.speed > 1, here.course >= 0 { heading = here.course }
        else if heading == nil { heading = bearing(points(steps[index])); shown = heading! }

        let text = steps[index].instructions
        if current.left < 40 { say("\(index)near", text) }
        else if current.left < 220 { say("\(index)far", "In \(Int(current.left / 10) * 10) metres, \(text)") }
        if index == steps.count - 1 && current.left < 20 {
            say("end", "You have arrived")
            pending = []
            render(arrived: true)
            stop()
            status = "Arrived"
        }
    }

    private func say(_ key: String, _ text: String) {
        guard voice, !text.isEmpty, spoken.insert(key).inserted else { return }
        try? AVAudioSession.sharedInstance().setActive(true)
        speaker.speak(AVSpeechUtterance(string: text))
    }

    // Runs about 3 times a second and predicts movement between GPS fixes
    private func render(arrived: Bool = false) {
        guard destination != nil, !steps.isEmpty, pending.isEmpty, let fix = lastFix else { return }
        var me = MKMapPoint(fix.coordinate)
        let m = measure(me, steps[index])
        if m.off < 20 { me = m.near }
        let speed = max(0, fix.speed)
        let dt = speed > 1 ? min(1.5, Date().timeIntervalSince(fix.timestamp) + 0.25) : 0
        let k = speed * dt * MKMapPointsPerMeterAtLatitude(fix.coordinate.latitude)
        let target = heading ?? 0
        me = MKMapPoint(x: me.x + sin(target * .pi / 180) * k, y: me.y - cos(target * .pi / 180) * k)
        shown += (target - shown).remainder(dividingBy: 360) * 0.4
        let left = max(0, m.left - speed * dt)
        let remain = left + steps.dropFirst(index + 1).reduce(0) { $0 + $1.distance }
        let image = draw(me: me, latitude: fix.coordinate.latitude, left: left,
                         remain: remain, speed: speed, arrived: arrived)
        preview = image
        send(image)
    }

    private func points(_ step: MKRoute.Step) -> [MKMapPoint] {
        Array(UnsafeBufferPointer(start: step.polyline.points(), count: step.polyline.pointCount))
    }

    private func measure(_ p: MKMapPoint, _ step: MKRoute.Step)
        -> (off: Double, left: Double, near: MKMapPoint) {
        let pts = points(step)
        var best = (off: Double.greatestFiniteMagnitude, left: 0.0, near: p)
        var after = 0.0
        for i in stride(from: pts.count - 2, through: 0, by: -1) {
            let a = pts[i], b = pts[i + 1]
            let dx = b.x - a.x, dy = b.y - a.y
            let len2 = dx * dx + dy * dy
            let t = len2 > 0 ? max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2)) : 0
            let q = MKMapPoint(x: a.x + t * dx, y: a.y + t * dy)
            let off = p.distance(to: q)
            if off < best.off { best = (off, after + q.distance(to: b), q) }
            after += a.distance(to: b)
        }
        return best
    }

    // the first few metres of a line
    private func head(_ pts: [MKMapPoint], _ metres: Double) -> [MKMapPoint] {
        var out = [pts[0]], total = 0.0
        for p in pts.dropFirst() {
            let last = out[out.count - 1], d = last.distance(to: p)
            if d > 0, total + d >= metres {
                let t = (metres - total) / d
                out.append(MKMapPoint(x: last.x + (p.x - last.x) * t, y: last.y + (p.y - last.y) * t))
                break
            }
            total += d
            out.append(p)
        }
        return out
    }

    private func bearing(_ pts: [MKMapPoint]) -> Double {
        let a = pts[0], b = head(pts, 15).last!
        return atan2(b.x - a.x, a.y - b.y) * 180 / .pi
    }

    private func turn(at i: Int) -> Double {
        guard i + 1 < steps.count else { return 0 }
        return (bearing(points(steps[i + 1])) - bearing(points(steps[i]).reversed()) - 180)
            .remainder(dividingBy: 360)
    }
    private func icon(_ t: Double) -> String {
        abs(t) > 150 ? "arrow.uturn.left" : t > 55 ? "arrow.turn.up.right" : t < -55 ? "arrow.turn.up.left"
            : t > 20 ? "arrow.up.right" : t < -20 ? "arrow.up.left" : "arrow.up"
    }
    private func gap(_ p: MKMapPoint, _ a: MKMapPoint, _ b: MKMapPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / max(1e-9, dx * dx + dy * dy)))
        return p.distance(to: MKMapPoint(x: a.x + t * dx, y: a.y + t * dy))
    }

    private func draw(me: MKMapPoint, latitude: Double, left: Double,
                      remain: Double, speed: Double, arrived: Bool) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        // auto zoom: closer near turns, wider when fast. Taps shift it.
        let auto = left < 80 ? 3 : speed > 8 ? 1 : 2
        let scale = [0.5, 0.8, 1.2, 1.8, 2.6][max(0, min(4, auto + zoom))]
        let k = MKMetersPerMapPointAtLatitude(latitude) * scale
        let h = shown * .pi / 180
        let hour = Calendar.current.component(.hour, from: Date())
        let night = hour >= 18 || hour < 6
        let land = UIColor(white: night ? 0.12 : 0.78, alpha: 1)
        let casing = UIColor(white: night ? 0.05 : 0.45, alpha: 1)
        let street = UIColor(white: night ? 0.38 : 1, alpha: 1)
        let ink: UIColor = night ? .white : .black
        func screen(_ p: MKMapPoint) -> CGPoint {
            let dx = (p.x - me.x) * k, dy = (p.y - me.y) * k
            return CGPoint(x: 160 + dx * cos(h) + dy * sin(h), y: 165 - dx * sin(h) + dy * cos(h))
        }
        func line(_ pts: [MKMapPoint], _ width: CGFloat, _ color: UIColor) {
            guard pts.count > 1 else { return }
            let path = UIBezierPath()
            path.move(to: screen(pts[0]))
            pts.dropFirst().forEach { path.addLine(to: screen($0)) }
            path.lineWidth = width
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            color.setStroke()
            path.stroke()
        }
        func text(_ s: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ size: CGFloat, _ color: UIColor) {
            let p = NSMutableParagraphStyle()
            p.lineBreakMode = .byTruncatingTail
            (s as NSString).draw(in: CGRect(x: x, y: y, width: w, height: size * 1.3), withAttributes:
                [.font: UIFont.boldSystemFont(ofSize: size), .foregroundColor: color, .paragraphStyle: p])
        }
        func fill(_ r: CGRect, _ c: UIColor) { c.setFill(); UIRectFill(r) }
        func symbol(_ name: String, _ r: CGRect) {
            UIImage(systemName: name)?.withTintColor(.white).draw(in: r)
        }

        return UIGraphicsImageRenderer(size: CGSize(width: 320, height: 240), format: format).image { _ in
            fill(CGRect(x: 0, y: 0, width: 320, height: 240), land)
            for r in roads { line(r.pts, (r.major ? 18 : 12) + 3, casing) }
            for r in roads { line(r.pts, r.major ? 18 : 12, r.major && !night ? UIColor(red: 1, green: 0.85, blue: 0.35, alpha: 1) : street) }
            for s in steps.dropFirst(max(0, index - 1)) { line(points(s), 9, .systemBlue) }
            if index + 1 < steps.count {
                let arrow = Array(head(points(steps[index]).reversed(), 22).reversed()) + head(points(steps[index + 1]), 22)
                line(arrow, 5, .white)
                let tip = screen(arrow[arrow.count - 1])
                UIColor.white.setFill()
                UIBezierPath(ovalIn: CGRect(x: tip.x - 6, y: tip.y - 6, width: 12, height: 12)).fill()
            }
            // street names, without overlaps
            var used: [CGRect] = [], names = Set<String>()
            var here = "", best = 30.0
            for r in roads {
                guard let name = r.name else { continue }
                for i in 0..<max(0, r.pts.count - 1) {
                    let d = gap(me, r.pts[i], r.pts[i + 1])
                    if d < best { best = d; here = name }
                    let a = screen(r.pts[i]), b = screen(r.pts[i + 1])
                    let box = CGRect(x: (a.x + b.x) / 2 - 45, y: (a.y + b.y) / 2 - 8, width: 90, height: 15)
                    if names.count < 5, !names.contains(name), box.minX > 0, box.maxX < 320,
                       box.minY > 60, box.maxY < 195, !used.contains(where: { $0.intersects(box) }) {
                        names.insert(name); used.append(box)
                        fill(box, land.withAlphaComponent(0.85))
                        text(name, box.minX + 2, box.minY, 86, 11, ink)
                    }
                }
            }
            let rider = UIBezierPath()
            rider.move(to: CGPoint(x: 160, y: 150))
            rider.addLine(to: CGPoint(x: 173, y: 179))
            rider.addLine(to: CGPoint(x: 160, y: 171))
            rider.addLine(to: CGPoint(x: 147, y: 179))
            rider.close()
            UIColor.white.setStroke(); rider.lineWidth = 4; rider.stroke()
            UIColor.blue.setFill(); rider.fill()

            fill(CGRect(x: 0, y: 0, width: 320, height: 56), UIColor(red: 0, green: 0.35, blue: 0.22, alpha: 1))
            symbol(arrived ? "mappin" : icon(turn(at: index)), CGRect(x: 10, y: 10, width: 36, height: 36))
            text(arrived ? "Arrived" : left >= 1000 ? String(format: "%.1f km", left / 1000) : "\(Int(left / 10) * 10) m",
                 58, 2, 250, 25, .white)
            let offRoute = offCount >= 3
            text(offRoute ? "Rerouting..." : steps[index].instructions, 58, 34, 256, 15, .white)
            if index + 2 < steps.count, steps[index + 1].distance < 150 {
                text("then", 244, 8, 36, 13, .white)
                symbol(icon(turn(at: index + 1)), CGRect(x: 284, y: 6, width: 24, height: 24))
            }
            UIColor.white.setFill()
            UIBezierPath(ovalIn: CGRect(x: 6, y: 155, width: 42, height: 42)).fill()
            text("\(Int(speed * 3.6))", speed * 3.6 < 9.5 ? 21 : 16, 159, 30, 18, .black)
            text("km/h", 15, 180, 30, 10, .black)

            fill(CGRect(x: 0, y: 202, width: 320, height: 38), night ? .black : .white)
            let secs = remain * pace
            let eta = Date().addingTimeInterval(secs).formatted(date: .omitted, time: .shortened)
            text("\(Int(secs / 60) + 1) min  \(String(format: "%.1f", remain / 1000)) km  ETA \(eta)", 8, 204, 308, 16, ink)
            text(here, 8, 224, 210, 11, ink)
            text("© OpenStreetMap", 222, 226, 98, 9, .gray)
        }
    }

    // MARK: Bluetooth
    private func send(_ image: UIImage) {
        guard let device, writer != nil, let jpg = image.jpegData(compressionQuality: 0.35),
              jpg.count < 30000 else { return }
        let size = device.maximumWriteValueLength(for: .withoutResponse) - 1
        pending = [Data([1, UInt8(jpg.count & 255), UInt8(jpg.count >> 8)])]
        for start in stride(from: 0, to: jpg.count, by: size) {
            pending.append(Data([2]) + jpg.subdata(in: start..<min(start + size, jpg.count)))
        }
        pump()
    }
    private func pump() {
        guard let device, let writer else { return }
        while !pending.isEmpty && device.canSendWriteWithoutResponse {
            device.writeValue(pending.removeFirst(), for: writer, type: .withoutResponse)
        }
    }
    func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) { pump() }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        if let b = c.value?.first { zoomBy(b == 1 ? 1 : -1) }   // tap on the device screen
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .poweredOn { c.scanForPeripherals(withServices: [serviceID]) }
    }
    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        device = p
        c.stopScan()
        c.connect(p)
    }
    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        p.delegate = self
        p.discoverServices([serviceID])
    }
    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        linked = false
        writer = nil
        pending = []
        c.connect(p)
    }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        p.services?.forEach { p.discoverCharacteristics([charID], for: $0) }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        writer = s.characteristics?.first { $0.uuid == charID }
        linked = writer != nil
        if let writer { p.setNotifyValue(true, for: writer) }
    }
}

struct ContentView: View {
    @StateObject private var nav = Nav()
    @State private var query = ""
    @State private var selected: MKMapItem?
    @State private var camera: MapCameraPosition = .userLocation(followsHeading: true, fallback: .automatic)

    private func choose(_ item: MKMapItem?) {
        selected = item
        nav.suggestions = []
    }

    var body: some View {
        NavigationStack {
            List {
                TextField("Search place or lat, lon", text: $query)
                    .autocorrectionDisabled()
                    .onChange(of: query) { nav.suggest(query) }
                    .onSubmit { if let item = nav.coordinate(query) { choose(item) } }
                if let item = nav.coordinate(query) {
                    Button("Go to these coordinates") { choose(item) }
                }
                ForEach(nav.suggestions, id: \.self) { s in
                    Button { Task { choose(await nav.find(s)) } } label: {
                        VStack(alignment: .leading) {
                            Text(s.title)
                            Text(s.subtitle).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let selected {
                    Text("To: \(selected.name ?? "")").bold()
                    HStack {
                        Button("GO") { nav.go(to: selected); camera = .userLocation(followsHeading: true, fallback: .automatic) }
                            .buttonStyle(.borderedProminent)
                        Spacer()
                        Button("Stop", role: .destructive) { nav.stop() }.buttonStyle(.bordered)
                    }
                }
                Map(position: $camera) {
                    UserAnnotation()
                    ForEach(nav.path, id: \.self) { MapPolyline($0).stroke(.blue, lineWidth: 6) }
                    if let selected { Marker(item: selected) }
                }
                .mapControls { MapUserLocationButton(); MapCompass() }
                .frame(height: 280)
                HStack {
                    Button("Zoom −") { nav.zoomBy(-1) }
                    Spacer()
                    Button("Zoom +") { nav.zoomBy(1) }
                }.buttonStyle(.bordered)
                Toggle("Voice guidance", isOn: $nav.voice)
                Text(nav.linked ? "Device connected" : "Searching for device...")
                Text(nav.status)
                if let image = nav.preview { Image(uiImage: image).resizable().scaledToFit() }
            }
            .navigationTitle("BikeNav")
        }
    }
}
