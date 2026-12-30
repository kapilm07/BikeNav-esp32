import SwiftUI
import MapKit
import CoreLocation
import CoreBluetooth
import Combine

@main
struct BikeNavApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

@MainActor
final class Nav: NSObject, ObservableObject, @preconcurrency CLLocationManagerDelegate,
                 @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    @Published var status = "Ready"
    @Published var linked = false
    @Published var results: [MKMapItem] = []

    private let serviceID = CBUUID(string: "7b1e0001-5c2a-4f6b-9a1d-2f3c4b5a6d7e")
    private let charID = CBUUID(string: "7b1e0002-5c2a-4f6b-9a1d-2f3c4b5a6d7e")
    private let location = CLLocationManager()
    private var central: CBCentralManager!
    private var device: CBPeripheral?
    private var writer: CBCharacteristic?

    private var destination: MKMapItem?
    private var steps: [MKRoute.Step] = []
    private var index = 0
    private var routing = false
    private var lastRoute = Date.distantPast

    override init() {
        super.init()
        location.delegate = self
        location.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        location.activityType = .otherNavigation
        location.pausesLocationUpdatesAutomatically = false
        location.requestWhenInUseAuthorization()
        central = CBCentralManager(delegate: self, queue: nil)
    }

    // MARK: Search and route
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
        location.allowsBackgroundLocationUpdates = true   // keeps running when locked
        location.showsBackgroundLocationIndicator = true
        location.startUpdatingLocation()
        status = "Finding route..."
        lastRoute = .distantPast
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
            // Cycling isn't offered everywhere, so fall back to road directions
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

    // MARK: GPS tracking
    func locationManager(_ manager: CLLocationManager, didUpdateLocations list: [CLLocation]) {
        guard let here = list.last, destination != nil,
              here.horizontalAccuracy >= 0, here.horizontalAccuracy < 50 else { return }
        guard !steps.isEmpty else { route(from: here); return }

        let p = MKMapPoint(here.coordinate)
        var current = measure(p, steps[index])
        if index + 1 < steps.count {
            let next = measure(p, steps[index + 1])
            if current.left < 12 || (current.off > 25 && next.off < current.off - 10) {
                index += 1
                current = measure(p, steps[index])
            }
        }
        if current.off > 60 { route(from: here) }   // off route

        let isLast = index == steps.count - 1
        let arrived = isLast && current.left < 20
        var angle = 0.0
        var text = steps[index].instructions
        if !isLast {
            // instructions for the upcoming turn belong to this step
            var diff = bearing(points(steps[index + 1]), atStart: true)
                     - bearing(points(steps[index]), atStart: false)
            if diff > 180 { diff -= 360 }
            if diff < -180 { diff += 360 }
            angle = diff
        }
        if text.isEmpty { text = "Follow the road" }
        let later = steps.dropFirst(index + 1).reduce(0) { $0 + $1.distance }
        send("\(Int(angle))|\(Int(current.left / 10) * 10)|\(Int(current.left + later))|\(arrived ? 1 : 0)|\(plain(text))")
        if arrived { stop(); status = "Arrived" }
    }

    private func points(_ step: MKRoute.Step) -> [MKMapPoint] {
        Array(UnsafeBufferPointer(start: step.polyline.points(), count: step.polyline.pointCount))
    }

    // distance off the step's line, and distance left to its end
    private func measure(_ p: MKMapPoint, _ step: MKRoute.Step) -> (off: Double, left: Double) {
        let pts = points(step)
        var best = (off: Double.greatestFiniteMagnitude, left: 0.0)
        var after = 0.0
        for i in stride(from: pts.count - 2, through: 0, by: -1) {
            let a = pts[i], b = pts[i + 1]
            let dx = b.x - a.x, dy = b.y - a.y
            let len2 = dx * dx + dy * dy
            let t = len2 > 0 ? max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2)) : 0
            let q = MKMapPoint(x: a.x + t * dx, y: a.y + t * dy)
            let off = p.distance(to: q)
            if off < best.off { best = (off, after + q.distance(to: b)) }
            after += a.distance(to: b)
        }
        return best
    }

    // heading of the first or last ~15 m of a step, in degrees
    private func bearing(_ pts: [MKMapPoint], atStart: Bool) -> Double {
        let list = atStart ? pts : Array(pts.reversed())
        let origin = list[0]
        let far = list.first { origin.distance(to: $0) > 15 } ?? list[list.count - 1]
        let from = atStart ? origin : far, to = atStart ? far : origin
        return atan2(to.x - from.x, from.y - to.y) * 180 / .pi
    }

    // the screen font only has basic English characters
    private func plain(_ s: String) -> String {
        let latin = s.applyingTransform(.toLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false) ?? s
        return String(latin.filter { $0.isASCII && $0 != "|" }.prefix(50))
    }

    // MARK: Bluetooth
    private func send(_ message: String) {
        guard let device, let writer else { return }
        device.writeValue(Data(message.utf8), for: writer, type: .withResponse)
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
        c.connect(p)   // reconnects automatically, also in background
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
            }
            .navigationTitle("BikeNav")
        }
    }
}
