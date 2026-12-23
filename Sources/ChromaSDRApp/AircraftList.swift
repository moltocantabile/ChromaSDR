import AppKit
import ChromaSDRCore
import ChromaSDRFeatures
import SwiftUI

struct AircraftList: View {
    let snapshot: ADSBSnapshot
    var plotPresented: Binding<Bool>?
    var referencePresented: Binding<Bool>?
    var reference: ADSBReference?
    var setReference: ((ADSBReference?) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let issue = snapshot.issue {
                Text(issue).foregroundStyle(.orange)
            } else {
                HStack {
                    Text("\(snapshot.aircraft.count) aircraft · \(snapshot.frames) frames")
                        .monospacedDigit()
                    Spacer()
                    if let setReference {
                        SurfaceReferenceButton(reference: reference, presentation: referencePresented, apply: setReference)
                    }
                    TrafficPlotButton(label: "Show aircraft positions", presentation: plotPresented) {
                        TrafficPlot(aircraft: snapshot)
                    }
                    Button("Copy CSV") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(snapshot.csv, forType: .string)
                    }.disabled(snapshot.aircraft.isEmpty)
                }
                if snapshot.aircraft.isEmpty {
                    Text(setReference == nil ? "Waiting for verified UAT aircraft downlinks."
                         : "Waiting for CRC-valid DF17 or DF18 messages. Positions need two matching reports.")
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(snapshot.aircraft) { plane in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("\(plane.address) · \(plane.callsign ?? "Unknown flight") · \(plane.messageCount) frames")
                                        .fontWeight(.semibold)
                                    if !plane.details.isEmpty { Text(plane.details) }
                                    if plane.onGround == true, setReference != nil, reference == nil {
                                        Text("Set an airport reference to locate surface traffic.").foregroundStyle(.secondary)
                                    }
                                    if let lat = plane.latitude, let lon = plane.longitude, let time = plane.lastPositionSeconds {
                                        Text(String(format: "%.5f°, %.5f° · %.0f s ago", lat, lon, snapshot.sampleSeconds - time))
                                    }
                                    Text(String(format: "%@ · %.1f dBFS · %.0f s ago", plane.reportDescription,
                                                plane.signalDBFS, snapshot.sampleSeconds - plane.lastSeenSeconds))
                                        .foregroundStyle(.secondary)
                                    Text(plane.lastMessage).font(.caption.monospaced()).foregroundStyle(.secondary)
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

private extension ADSBAircraft {
    var reportDescription: String {
        if let uatType { return "\(source) \(uatType) · \(correctedSymbols) corrected" }
        return "\(source) DF\(downlinkFormat)"
    }

    var details: String {
        let values: [String?] = [
            onGround == true ? "Surface" : nil,
            altitudeFeet.map { "\($0) ft \(geometricAltitude ? "GNSS" : "baro")" },
            speedKnots.map { String(format: onGround == true ? "%.2f kt" : "%.0f kt", $0) },
            trackDegrees.map { String(format: "%.1f°", $0) },
            verticalFeetPerMinute.map { "\($0) ft/min" }
        ]
        return values.compactMap { $0 }.joined(separator: " · ")
    }
}

extension ADSBSnapshot {
    package var csv: String {
        let header = "Address,Callsign,Altitude_ft,Altitude_source,Ground_speed_kt,Track_deg,Vertical_ft_min,Latitude,Longitude,Position_age_s,Frames,Age_s,Signal_dBFS,Last_frame,Source,DF,On_ground,UAT_type,Corrected_symbols"
        var rows = [header]
        func field<T: LosslessStringConvertible>(_ value: T?) -> String { value.map { String($0) } ?? "" }
        for a in aircraft {
            let fields: [String] = [a.address, a.callsign ?? "", field(a.altitudeFeet),
                          a.altitudeFeet == nil ? "" : (a.geometricAltitude ? "GNSS" : "barometric"),
                          field(a.speedKnots), field(a.trackDegrees), field(a.verticalFeetPerMinute),
                          field(a.latitude), field(a.longitude), field(a.lastPositionSeconds.map { sampleSeconds - $0 }),
                          String(a.messageCount),
                          String(sampleSeconds - a.lastSeenSeconds), String(a.signalDBFS), a.lastMessage,
                          a.source, a.uatType == nil ? String(a.downlinkFormat) : "", field(a.onGround),
                          field(a.uatType), a.uatType != nil ? String(a.correctedSymbols) : ""]
            rows.append(fields.joined(separator: ","))
        }
        return rows.joined(separator: "\n")
    }
}

extension ReceiverSession {
    @ViewBuilder
    package func trafficList(_ decoder: TrafficDecoder) -> some View {
        switch decoder {
        case .adsb:
            AircraftList(snapshot: aircraft, reference: adsbReference) { point in
                Task { await self.setADSBReference(point) }
            }
        case .uat: AircraftList(snapshot: aircraft)
        case .ais: VesselList(snapshot: shipping)
        }
    }
}
