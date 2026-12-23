import ChromaSDRApp
import AppKit
import ChromaSDRCore
import ChromaSDRFeatures
import SwiftUI

struct SatelliteButton: View {
    @ObservedObject var tracker: SatelliteTracker
    let session: ReceiverSession
    let workspace: ReceiverWorkspace
    let compact: Bool
    private final class Presentation: ObservableObject { @Published var showing = false }
    @StateObject private var presentation = Presentation()

    var body: some View {
        Button {
            workspace.activate(session)
            if tracker.downlink.isEmpty {
                tracker.downlink = String(format: "%.9f", session.configuration.centerFrequency / 1e6)
            }
            presentation.showing = true
        } label: {
            if compact { Image(systemName: "globe.americas") }
            else { Label("Satellite", systemImage: "globe.americas") }
        }
        .accessibilityLabel("Satellite tracking")
        .help("Predict satellite passes from a local TLE and apply receive Doppler correction")
        .recordingControl("satellite")
        .sheet(isPresented: $presentation.showing) {
            SatellitePanel(tracker: tracker, session: session, workspace: workspace)
        }
    }
}

struct SatelliteStatus: View {
    @ObservedObject var tracker: SatelliteTracker
    var body: some View {
        if tracker.tracking {
            HStack(spacing: 8) {
                Text(tracker.status).lineLimit(1)
                Spacer(minLength: 0)
                Text(String(format: "RX %+.0f Hz", tracker.appliedHz)).monospacedDigit()
                Button("Doppler Off") { tracker.stop() }
            }.font(.caption).controlSize(.small)
        }
    }
}

private struct SatellitePanel: View {
    @ObservedObject var tracker: SatelliteTracker
    @ObservedObject var session: ReceiverSession
    let workspace: ReceiverWorkspace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Satellite Tracking", systemImage: "globe.americas").font(.headline)
                Spacer()
                Button("Open TLE…", action: openTLE).disabled(tracker.tracking)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Paste both TLE lines, optionally preceded by the satellite name.")
                    .font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $tracker.tle)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(height: 60).padding(4)
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(.separator))
                    .accessibilityLabel("Satellite two-line elements")
                HStack(spacing: 12) {
                    stationField("Latitude °N", text: $tracker.latitude)
                    stationField("Longitude °E", text: $tracker.longitude)
                    stationField("Altitude m", text: $tracker.meters)
                    Button("Predict Passes") { tracker.predict() }
                        .disabled(tracker.predicting).keyboardShortcut(.return, modifiers: .command)
                }
                Text("Use negative values for south and west. Pass times use the Mac’s local time.")
                    .font(.caption).foregroundStyle(.secondary)
            }.disabled(tracker.tracking)
            if tracker.predicting { ProgressView("Calculating passes…").controlSize(.small) }
            if let prediction = tracker.prediction {
                forecast(prediction)
            }
            Divider()
            HStack {
                TextField("Downlink MHz", text: $tracker.downlink)
                    .frame(width: 228).disabled(tracker.tracking)
                Button("Use Dial") {
                    let hz = session.selectedVFOSlice?.centerFrequencyHz ?? session.configuration.centerFrequency
                    tracker.downlink = String(format: "%.9f", hz / 1e6)
                }.disabled(tracker.tracking)
                Spacer()
                Text(session.configuration.demodulationMode.title)
                if tracker.tracking {
                    Button("Doppler Off") { tracker.stop() }
                } else {
                    Button("Doppler On") { tracker.enable(session, in: workspace) }
                        .buttonStyle(.borderedProminent)
                        .disabled(tracker.prediction == nil || tracker.issue(session) != nil)
                }
            }
            if let error = tracker.error {
                Text(error).foregroundStyle(.red).font(.callout)
            } else if !tracker.tracking, let issue = tracker.issue(session) {
                Text(issue).foregroundStyle(.secondary).font(.callout)
            }
            Text("Doppler On tunes and starts this receiver. The dial stays at the nominal frequency while the audio mixer follows the signal. Retune manually or choose Doppler Off to end correction.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(20).frame(width: 620)
        .task(id: tracker.prediction?.id) { await tracker.refreshWhileVisible() }
    }

    private func stationField(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption)
            TextField(title, text: text).labelsHidden().accessibilityLabel(title)
        }
    }

    @ViewBuilder private func forecast(_ prediction: SatellitePrediction) -> some View {
        let orbit = prediction.orbit
        let pass = prediction.passes.first { $0.id == tracker.passID }
        HStack {
            Text(orbit.name).fontWeight(.semibold).lineLimit(1)
            Spacer()
            Text("Epoch \(orbit.epoch.formatted(date: .abbreviated, time: .shortened))").foregroundStyle(.secondary)
        }
        if abs(orbit.epoch.timeIntervalSinceNow) > 7 * 86_400 {
            Text("Elements are over a week from today. Update the TLE for more accurate passes.")
                .font(.caption).foregroundStyle(.orange)
        }
        HStack(spacing: 20) {
            SkyTrack(pass: pass, current: tracker.look).frame(width: 182, height: 182)
            VStack(alignment: .leading, spacing: 8) {
                if let point = tracker.look {
                    Text(point.elevation >= 0 ? "Above horizon" : "Below horizon").fontWeight(.semibold)
                    Text(String(format: "Az %.1f°  ·  El %.1f°  ·  %.0f km", point.azimuth, point.elevation, point.distanceKM))
                    if let hz = FrequencyParser.parse(tracker.downlink), hz > 0 {
                        let shift = point.correctionHz(downlinkHz: hz)
                        Text(String(format: "RX %.6f MHz  ·  %+.0f Hz", (hz + shift) / 1e6, shift))
                            .foregroundStyle(tracker.tracking ? Color.accentColor : .secondary)
                    }
                }
                Divider()
                if let pass {
                    Picker("Next 24 h", selection: $tracker.passID) {
                        ForEach(prediction.passes) { option in
                            Text("\(option.start.time.formatted(date: .abbreviated, time: .shortened)) · \(Int(option.peak.elevation.rounded()))°")
                                .tag(Optional(option.id))
                        }
                    }
                    HStack {
                        event(pass.alreadyUp ? "In progress" : "Rise", pass.start)
                        Spacer()
                        event("Max \(Int(pass.peak.elevation.rounded()))°", pass.peak)
                        Spacer()
                        event(pass.continues ? "Still up" : "Set", pass.end)
                    }
                } else {
                    Text("No passes above the horizon in the next 24 hours.").foregroundStyle(.secondary)
                }
            }.monospacedDigit()
        }
    }

    private func event(_ caption: String, _ point: SatelliteLook) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(caption).foregroundStyle(.secondary)
            Text(point.time, format: .dateTime.hour().minute().second())
            Text(String(format: "Az %.0f°", point.azimuth)).foregroundStyle(.secondary)
        }.font(.caption)
    }

    private func openTLE() {
        let panel = NSOpenPanel()
        panel.prompt = "Load TLE"
        panel.message = "Choose a plain-text file containing one satellite."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let data = try file.read(upToCount: 1025) ?? Data()
            guard data.count <= 1024, let text = String(data: data, encoding: .utf8) else {
                throw OrbitError("Choose a text file containing one two-line element set.")
            }
            tracker.tle = text
        } catch { tracker.error = error.localizedDescription }
    }
}

private struct SkyTrack: View {
    let pass: SatellitePass?
    let current: SatelliteLook?

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(center.x, center.y) - 16
            func position(_ point: SatelliteLook) -> CGPoint {
                let theta = point.azimuth * .pi / 180
                let r = radius * (90 - point.elevation) / 90
                return CGPoint(x: center.x + r * sin(theta), y: center.y - r * cos(theta))
            }
            func disk(_ point: CGPoint, _ r: CGFloat) -> Path {
                Path(ellipseIn: CGRect(x: point.x - r, y: point.y - r, width: 2 * r, height: 2 * r))
            }
            for r in [radius, radius * 2 / 3, radius / 3] {
                context.stroke(disk(center, r), with: .color(.secondary.opacity(0.5)), lineWidth: 0.8)
            }
            for (i, direction) in ["N", "E", "S", "W"].enumerated() {
                let theta = Double(i) * .pi / 2
                context.draw(Text(direction).font(.caption), at: CGPoint(
                    x: center.x + (radius + 9) * sin(theta), y: center.y - (radius + 9) * cos(theta)))
            }
            if let pass {
                var path = Path()
                path.addLines(pass.track.map(position))
                context.stroke(path, with: .color(.accentColor), lineWidth: 2)
                context.fill(disk(position(pass.start), 3), with: .color(.accentColor))
            }
            if let current, current.elevation >= 0 {
                context.fill(disk(position(current), 5), with: .color(.orange))
            }
        }
        .accessibilityLabel("Sky track with north up and zenith at center")
        .help("North is up. Rings mark 0°, 30° and 60° elevation. The orange dot marks the current position.")
    }
}
