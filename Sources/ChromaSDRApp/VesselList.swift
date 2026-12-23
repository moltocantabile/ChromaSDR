import AppKit
import ChromaSDRCore
import SwiftUI

struct VesselList: View {
    let snapshot: AISSnapshot
    var plotPresented: Binding<Bool>?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let issue = snapshot.issue {
                Text(issue).foregroundStyle(.orange)
            } else {
                HStack {
                    Text("\(snapshot.vessels.count) vessels · A \(snapshot.framesA) · B \(snapshot.framesB)")
                        .monospacedDigit()
                    Spacer()
                    TrafficPlotButton(label: "Show vessel positions", presentation: plotPresented) {
                        TrafficPlot(vessels: snapshot)
                    }
                    Button("Copy CSV") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(snapshot.csv, forType: .string)
                    }.disabled(snapshot.vessels.isEmpty)
                }
                if snapshot.vessels.isEmpty {
                    Text("Waiting for verified AIS position or vessel reports on either channel.")
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(snapshot.vessels) { ship in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("\(ship.mmsi) · \(ship.name ?? ship.callsign ?? "Unknown vessel")")
                                        .fontWeight(.semibold)
                                    if let lat = ship.latitude, let lon = ship.longitude, let seen = ship.lastPositionSeconds {
                                        Text(String(format: "%.5f°, %.5f° · %.0f s ago", lat, lon, snapshot.sampleSeconds - seen))
                                    }
                                    if let speed = ship.speedKnots {
                                        Text(String(format: "%.1f kt", speed) + (ship.courseDegrees.map { String(format: " · %.1f°", $0) } ?? ""))
                                    }
                                    Text("AIS \(ship.channel) · Type \(ship.messageType) · \(ship.messageCount) messages")
                                        .foregroundStyle(.secondary)
                                }
                                Divider()
                            }
                        }.textSelection(.enabled).monospacedDigit()
                    }.frame(minHeight: 112, maxHeight: 224)
                }
            }
        }.font(.caption)
    }
}

extension AISSnapshot {
    package var csv: String {
        func quoted(_ value: String?) -> String {
            guard var text = value else { return "" }
            if let first = text.first, "=+@-".contains(first) { text = "'" + text }
            return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        var rows = ["MMSI,Name,Callsign,Channel,Message_type,Latitude,Longitude,Position_age_s,Speed_kt,Course_deg,Messages"]
        for v in vessels {
            var fields = [v.mmsi, quoted(v.name), quoted(v.callsign), v.channel, String(v.messageType)]
            fields.append(v.latitude.map { String($0) } ?? "")
            fields.append(v.longitude.map { String($0) } ?? "")
            fields.append(v.lastPositionSeconds.map { String(sampleSeconds - $0) } ?? "")
            fields.append(v.speedKnots.map { String($0) } ?? "")
            fields.append(v.courseDegrees.map { String($0) } ?? "")
            fields.append(String(v.messageCount))
            rows.append(fields.joined(separator: ","))
        }
        return rows.joined(separator: "\n")
    }
}
