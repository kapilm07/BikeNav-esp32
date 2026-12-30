import SwiftUI
import UIKit
import MapKit
import CoreLocation
import CoreBluetooth
import Combine

@main
struct BikeNavApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

struct OSM: Decodable {
    struct Point: Decodable { let lat: Double; let lon: Double }
    struct Way: Decodable { let geometry: [Point]?; let tags: [String: String]? }
    let elements: [Way]
}
struct Road { let pts: [MKMapPoint]; let major: Bool }

@MainActor
final class Nav: NSObject, ObservableObject, @preconcurrency CLLocationManagerDelegate,
                 @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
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
    }

    func search(_ text: String) {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = text
        if let here = location.location {
            request.region = MKCoordinateRegion(center: here.coordinate,
                latitudinalMeters: 30000, longitudinalMeters: 30000)
        }
        Task { results = (try? await MKLocalSearch(request: request).start())?.mapItems ?? [] }
    }

    func go(to item: MKMapItem) {
        destination = item
        steps = []
        results = []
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
        location.stopUpdatingLocation()
        status = "Stopped"
    }

    private func route(from here: CLLocation) {
        guard let dest = destination, !routing,
              Date().timeIntervalSince(lastRoute) > 15 else { return }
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
                            major: big.contains(way.tags?["highway"] ?? ""))
            }
            roadCenter = here
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations list: [CLLocation]) {
        guard let here = list.last, destination != nil,
              here.horizontalAccuracy >= 0, here.horizontalAccuracy < 50 else { return }
        fetchRoads(here)
        guard !steps.isEmpty else { route(from: here); return }

        var me = MKMapPoint(here.coordinate)
        var current = measure(me, steps[index])
        if index + 1 < steps.count {
            let next = measure(me, steps[index + 1])
            if current.left < 12 || (current.off > 25 && next.off < current.off - 10) {
                index += 1
                current = measure(me, steps[index])
            }
        }
        if current.off > 60 { route(from: here) }
        if current.off < 20 { me = current.near }   // snap the arrow to the route
        if here.speed > 1, here.course >= 0 {
            heading = here.course
        } else if heading == nil {
            heading = bearing(points(steps[index]))
        }

        var turn = 0.0
        if index + 1 < steps.count {
            turn = bearing(points(steps[index + 1]))
                 - (bearing(points(steps[index]).reversed()) + 180)
            while turn > 180 { turn -= 360 }
            while turn < -180 { turn += 360 }
        }
        let arrived = index == steps.count - 1 && current.left < 20
        let later = steps.dropFirst(index + 1).reduce(0) { $0 + $1.distance }
        if pending.isEmpty || arrived {
            let image = draw(me: me, latitude: here.coordinate.latitude, turn: turn,
                             left: current.left, remain: current.left + later, arrived: arrived)
            preview = image
            send(image)
        }
        if arrived { stop(); status = "Arrived" }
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

    // MARK: The 320x240 picture
    private func draw(me: MKMapPoint, latitude: Double, turn: Double,
                      left: Double, remain: Double, arrived: Bool) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let k = MKMetersPerMapPointAtLatitude(latitude) * 1.2   // 1.2 pixels per metre
        let h = (heading ?? 0) * .pi / 180
        func screen(_ p: MKMapPoint) -> CGPoint {
            let dx = (p.x - me.x) * k, dy = (p.y - me.y) * k
            return CGPoint(x: 160 + dx * cos(h) + dy * sin(h), y: 170 - dx * sin(h) + dy * cos(h))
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
        func text(_ s: String, _ rect: CGRect, _ size: CGFloat, _ color: UIColor) {
            (s as NSString).draw(in: rect, withAttributes:
                [.font: UIFont.boldSystemFont(ofSize: size), .foregroundColor: color])
        }
        func fill(_ rect: CGRect, _ color: UIColor) { color.setFill(); UIRectFill(rect) }

        return UIGraphicsImageRenderer(size: CGSize(width: 320, height: 240), format: format).image { _ in
            fill(CGRect(x: 0, y: 0, width: 320, height: 240), UIColor(white: 0.88, alpha: 1))
            for r in roads { line(r.pts, r.major ? 20 : 13, .gray) }
            for r in roads { line(r.pts, r.major ? 16 : 9, r.major ? UIColor(red: 1, green: 0.88, blue: 0.5, alpha: 1) : .white) }
            for s in steps.dropFirst(max(0, index - 1)) { line(points(s), 10, .systemBlue) }

            if index + 1 < steps.count {   // white arrow showing the turn
                let before = Array(head(points(steps[index]).reversed(), 22).reversed())
                let arrow = before + head(points(steps[index + 1]), 22)
                line(arrow, 5, .white)
                let tip = screen(arrow[arrow.count - 1]), prev = screen(arrow[arrow.count - 2])
                let a = atan2(tip.y - prev.y, tip.x - prev.x)
                let tri = UIBezierPath()
                tri.move(to: CGPoint(x: tip.x + 10 * cos(a), y: tip.y + 10 * sin(a)))
                tri.addLine(to: CGPoint(x: tip.x + 8 * cos(a + 2.2), y: tip.y + 8 * sin(a + 2.2)))
                tri.addLine(to: CGPoint(x: tip.x + 8 * cos(a - 2.2), y: tip.y + 8 * sin(a - 2.2)))
                UIColor.white.setFill()
                tri.fill()
            }

            // rider arrow
            let me = UIBezierPath()
            me.move(to: CGPoint(x: 160, y: 154))
            me.addLine(to: CGPoint(x: 173, y: 184))
            me.addLine(to: CGPoint(x: 160, y: 176))
            me.addLine(to: CGPoint(x: 147, y: 184))
            me.close()
            UIColor.white.setStroke(); me.lineWidth = 4; me.stroke()
            UIColor.blue.setFill(); me.fill()

            // turn banner
            fill(CGRect(x: 0, y: 0, width: 320, height: 58), UIColor(red: 0, green: 0.4, blue: 0.25, alpha: 1))
            let name = abs(turn) > 150 ? "arrow.uturn.left" : turn > 55 ? "arrow.turn.up.right"
                : turn < -55 ? "arrow.turn.up.left" : turn > 20 ? "arrow.up.right"
                : turn < -20 ? "arrow.up.left" : "arrow.up"
            UIImage(systemName: arrived ? "mappin" : name,
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 32, weight: .heavy))?
                .withTintColor(.white).draw(in: CGRect(x: 10, y: 10, width: 38, height: 38))
            let metres = Int(left / 10) * 10
            text(arrived ? "Arrived" : metres >= 1000 ? String(format: "%.1f km", left / 1000) : "\(metres) m",
                 CGRect(x: 60, y: 3, width: 255, height: 30), 25, .white)
            text(steps.isEmpty ? "" : steps[index].instructions,
                 CGRect(x: 60, y: 35, width: 255, height: 19), 15, .white)

            fill(CGRect(x: 0, y: 214, width: 320, height: 26), .white)
            text(String(format: "%.1f km left", remain / 1000), CGRect(x: 10, y: 217, width: 200, height: 22), 17, .black)
            text("© OpenStreetMap", CGRect(x: 214, y: 222, width: 106, height: 14), 10, .darkGray)
        }
    }

    // MARK: Bluetooth
    private func send(_ image: UIImage) {
        guard let device, writer != nil, let jpg = image.jpegData(compressionQuality: 0.5),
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
    }
}

struct ContentView: View {
    @StateObject private var nav = Nav()
    @State private var query = ""
    @State private var selected: MKMapItem?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(nav.linked ? "Device connected" : "Searching for device...")
                    Text(nav.status)
                }
                TextField("Where to?", text: $query)
                    .onSubmit { selected = nil; nav.search(query) }
                ForEach(nav.results, id: \.self) { item in
                    Button(item.name ?? "Unknown") { selected = item; nav.results = [] }
                }
                if let selected {
                    Text("Destination: \(selected.name ?? "")")
                    Button("GO") { nav.go(to: selected) }.font(.title.bold())
                    Button("Stop", role: .destructive) { nav.stop() }
                }
                if let image = nav.preview {
                    Image(uiImage: image).resizable().scaledToFit()
                }
            }
            .navigationTitle("BikeNav")
        }
    }
}
