import ChromaSDRCore
import MapKit
import SwiftUI

package struct TrafficPosition: Identifiable {
    package let id: String
    let label: String
    let latitude: Double
    let longitude: Double
    let ageSeconds: Double

    package init?(_ id: String, label: String? = nil, latitude: Double?, longitude: Double?,
                  ageSeconds: Double?, maximumAge: Double) {
        guard let latitude, let longitude, let ageSeconds,
              (-90...90).contains(latitude), (-180...180).contains(longitude),
              ageSeconds >= 0, ageSeconds < maximumAge else { return nil }
        self.id = id
        self.label = label ?? id
        self.latitude = latitude
        self.longitude = longitude
        self.ageSeconds = ageSeconds
    }
}

/// North-up, spherical azimuthal equidistant projection. Center on the mean direction
/// of the contacts so that a group straddling 180° stays together.
package struct TrafficProjection {
    package struct Mark: Identifiable {
        let position: TrafficPosition
        package var id: String { position.id }
        package let eastNM: Double
        package let northNM: Double
    }

    package let marks: [Mark]
    package let ringNM: Double
    let center: String
    package let mapRegion: MKCoordinateRegion

    // A single distant report can compress an entire local group into one point.
    // Offer a second fit, retaining the full set as the default and in the contact list.
    package var nearby: TrafficProjection? {
        guard marks.count >= 5 else { return nil }
        let distances = marks.map { hypot($0.eastNM, $0.northNM) }.sorted()
        let limit = max(100, distances[distances.count / 2] * 4)
        let group = marks.filter { hypot($0.eastNM, $0.northNM) <= limit }
        guard group.count < marks.count, group.count * 3 >= marks.count * 2 else { return nil }
        return TrafficProjection(group.map(\.position))
    }

    package init(_ positions: [TrafficPosition]) {
        let radians = Double.pi / 180
        var x = 0.0, y = 0.0, z = 0.0
        for p in positions {
            let lat = p.latitude * radians, lon = p.longitude * radians
            x += cos(lat) * cos(lon)
            y += cos(lat) * sin(lon)
            z += sin(lat)
        }
        let lon0 = atan2(y, x)
        let lat0 = atan2(z, hypot(x, y))
        center = String(format: "%.4f°, %.4f°", lat0 / radians, lon0 / radians)
        let origin = CLLocationCoordinate2D(latitude: lat0 / radians, longitude: lon0 / radians)
        let latitudeDelta = positions.reduce(0.0) { max($0, abs($1.latitude - origin.latitude)) }
        let longitudeDelta = positions.reduce(0.0) { span, place in
            let difference = abs(place.longitude - origin.longitude)
            return max(span, min(difference, 360 - difference))
        }
        mapRegion = MKCoordinateRegion(center: origin, span: MKCoordinateSpan(
            latitudeDelta: min(170, max(0.01, latitudeDelta * 2.6)),
            longitudeDelta: min(360, max(0.01, longitudeDelta * 2.6))))
        marks = positions.map { p in
            let lat = p.latitude * radians, delta = p.longitude * radians - lon0
            let east = cos(lat) * sin(delta)
            let north = cos(lat0) * sin(lat) - sin(lat0) * cos(lat) * cos(delta)
            let up = sin(lat0) * sin(lat) + cos(lat0) * cos(lat) * cos(delta)
            let arc = atan2(hypot(east, north), up)
            let nm = arc * (6371.0 / 1.852)
            let bearing = atan2(east, north)
            return Mark(position: p, eastNM: nm * sin(bearing), northNM: nm * cos(bearing))
        }
        let farthest = marks.reduce(0.0) { max($0, hypot($1.eastNM, $1.northNM)) }
        let interval = max(0.1, farthest * 1.08 / 3)
        let unit = pow(10.0, floor(log10(interval)))
        ringNM = ([1.0, 1.5, 2, 2.5, 3, 4, 5, 7.5, 10].first { $0 * unit >= interval } ?? 10) * unit
    }
}

struct TrafficPlotButton: View {
    let label: String
    var presentation: Binding<Bool>?
    let plot: () -> TrafficPlot
    @StateObject private var state = StateModel()
    private final class StateModel: ObservableObject { @Published var open = false }

    var body: some View {
        let visible = presentation ?? $state.open
        Button { visible.wrappedValue = true } label: { Image(systemName: "scope") }
            .accessibilityLabel(label)
            .help(label)
            .popover(isPresented: visible) { plot() }
    }
}

package struct TrafficPlot: View {
    @Environment(\.dismiss) private var dismiss
    private let title: String
    private let all: TrafficProjection
    private let nearby: TrafficProjection?
    private var projection: TrafficProjection { state.nearby ? nearby ?? all : all }
    private let ageHint: String
    @StateObject private var state = Selection()
    private final class Selection: ObservableObject {
        @Published var selectedID: String?
        @Published var labels = true
        @Published var map = false
        @Published var nearby = false
        @Published var recenter = UUID()
    }

    package init(aircraft: ADSBSnapshot) {
        title = "Aircraft positions"
        ageHint = "Aircraft fixes from the last 30 seconds"
        all = TrafficProjection(aircraft.aircraft.compactMap { a in
            TrafficPosition(a.address, label: a.callsign, latitude: a.latitude, longitude: a.longitude,
                            ageSeconds: a.lastPositionSeconds.map { aircraft.sampleSeconds - $0 }, maximumAge: 30)
        })
        nearby = all.nearby
    }

    package init(vessels: AISSnapshot) {
        title = "Vessel positions"
        ageHint = "AIS positions from the last 3 minutes"
        all = TrafficProjection(vessels.vessels.compactMap { v in
            TrafficPosition(v.mmsi, label: v.name ?? v.callsign, latitude: v.latitude, longitude: v.longitude,
                            ageSeconds: v.lastPositionSeconds.map { vessels.sampleSeconds - $0 }, maximumAge: 180)
        })
        nearby = all.nearby
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                if !projection.marks.isEmpty {
                    Menu("Select contact") {
                        ForEach(projection.marks) { mark in
                            Button(name(mark.position)) { state.selectedID = mark.id }
                        }
                    }.fixedSize()
                    Toggle("Labels", isOn: $state.labels)
                }
                Button { dismiss() } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("Close position plot")
                    .keyboardShortcut(.cancelAction)
            }
            if projection.marks.isEmpty {
                ContentUnavailableView("Waiting for positions", systemImage: "scope",
                                       description: Text(ageHint))
                    .frame(height: 284)
            } else {
                HStack {
                    Picker("Display", selection: $state.map) {
                        Text("Plot").tag(false)
                        Text("Map").tag(true)
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: 124)
                    if let nearby {
                        Picker("Fit positions", selection: $state.nearby) {
                            Text("All \(all.marks.count)").tag(false)
                            Text("Nearby \(nearby.marks.count)").tag(true)
                        }
                        .labelsHidden().pickerStyle(.segmented).fixedSize()
                        .help("Nearby fits the main group of contacts. All includes distant reports.")
                    } else {
                        mapNotice
                    }
                    Spacer()
                    if state.map {
                        Button("Recenter") { state.recenter = UUID() }
                    }
                }
                if nearby != nil { mapNotice }
                if state.map { geographicChart }
                else { chart }
                if let p = projection.marks.first(where: { $0.id == state.selectedID })?.position {
                    HStack {
                        Text(name(p)).fontWeight(.medium).lineLimit(1)
                        Spacer()
                        Text(String(format: "%.5f°, %.5f° · %.0f s ago", p.latitude, p.longitude, p.ageSeconds))
                            .fixedSize().textSelection(.enabled)
                    }
                } else {
                    Text("Select a marker to inspect its position.").foregroundStyle(.secondary)
                }
                Text("\(ageHint) · Center \(projection.center)").font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.callout).monospacedDigit().controlSize(.small)
        .frame(width: 392).padding(16)
    }

    private var mapNotice: some View {
        Text("Map uses Apple Maps online.").font(.caption).foregroundStyle(.secondary)
    }

    private func name(_ p: TrafficPosition) -> String {
        p.label == p.id ? p.id : "\(p.label) · \(p.id)"
    }

    @ViewBuilder
    private var geographicChart: some View {
        if projection.marks.contains(where: { abs($0.position.latitude) > 85 }) {
            ContentUnavailableView("Outside map coverage", systemImage: "globe",
                                   description: Text("Use Plot for polar positions."))
                .frame(height: 296)
        } else {
            Map(initialPosition: .region(projection.mapRegion), interactionModes: [.pan, .zoom]) {
                ForEach(projection.marks) { mark in
                    let point = mark.position
                    let selected = state.selectedID == mark.id
                    Annotation(point.label, coordinate: CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude)) {
                        Button {
                            state.selectedID = selected ? nil : mark.id
                        } label: {
                            Circle().fill(selected ? Color.orange : Color.accentColor)
                                .stroke(.white, lineWidth: 2).frame(width: 15, height: 15)
                                .shadow(radius: 2)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(name(point))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                    .annotationTitles(state.labels || selected ? .visible : .hidden)
                }
            }
            .id(state.recenter)
            .id(state.nearby && nearby != nil)
            .mapControls { MapZoomStepper(); MapScaleView() }
            .mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
            .frame(height: 296)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    private var chart: some View {
        let radius = 128.0
        let scale = radius / (3 * projection.ringNM)
        return ZStack {
            Canvas { context, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let ink = GraphicsContext.Shading.color(.secondary.opacity(0.45))
                for i in 1...3 {
                    let r = radius * Double(i) / 3
                    let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
                    context.stroke(Path(ellipseIn: rect), with: ink, lineWidth: 0.75)
                }
                var grid = Path()
                grid.move(to: CGPoint(x: center.x, y: center.y - radius))
                grid.addLine(to: CGPoint(x: center.x, y: center.y + radius))
                grid.move(to: CGPoint(x: center.x - radius, y: center.y))
                grid.addLine(to: CGPoint(x: center.x + radius, y: center.y))
                context.stroke(grid, with: ink, style: StrokeStyle(lineWidth: 0.75, dash: [3, 4]))
                context.draw(Text("N").font(.caption.bold()), at: CGPoint(x: center.x, y: 9))
                let caption = String(format: "%g NM per ring", projection.ringNM)
                context.draw(Text(caption).font(.caption), at: CGPoint(x: 8, y: size.height - 8), anchor: .bottomLeading)
                guard state.labels else { return }
                var drawn = projection.marks.map { mark in
                    CGRect(x: center.x + scale * mark.eastNM - 8, y: center.y - scale * mark.northNM - 8,
                           width: 16, height: 16)
                }
                for mark in projection.marks {
                    let label = context.resolve(Text(mark.position.label).font(.caption))
                    let textSize = label.measure(in: CGSize(width: 112, height: 28))
                    let x = center.x + scale * mark.eastNM
                    let y = center.y - scale * mark.northNM
                    for left in [x + 9, x - 9 - textSize.width] {
                        let rect = CGRect(x: left, y: y - textSize.height / 2, width: textSize.width, height: textSize.height)
                        guard rect.minX > 4, rect.maxX < size.width - 4,
                              !drawn.contains(where: { $0.intersects(rect) }) else { continue }
                        context.draw(label, in: rect)
                        drawn.append(rect.insetBy(dx: -3, dy: -2))
                        break
                    }
                }
            }
            ForEach(projection.marks) { mark in
                let selected = state.selectedID == mark.id
                Button {
                    state.selectedID = selected ? nil : mark.id
                } label: {
                    Circle().fill(selected ? Color.orange : Color.accentColor)
                        .stroke(.background, lineWidth: 1.5)
                        .frame(width: selected ? 14 : 11, height: selected ? 14 : 11)
                        .frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(name(mark.position))
                .accessibilityLabel(name(mark.position))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .offset(x: mark.eastNM * scale, y: -mark.northNM * scale)
                .zIndex(selected ? 1 : 0)
            }
        }
        .frame(height: 296)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
    }
}
