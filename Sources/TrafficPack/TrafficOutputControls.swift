import ChromaSDRApp
import ChromaSDRFeatures
import SwiftUI

struct TrafficOutputControls: View {
    @ObservedObject var session: ReceiverSession
    let decoder: TrafficDecoder
    @StateObject private var settings = Settings()

    private final class Settings: ObservableObject {
        @Published var host = "127.0.0.1"
        @Published var beastPort = "30005"
        @Published var aisPort = "10110"
    }

    private var beast: Bool { decoder == .adsb }
    private var title: String { beast ? "Beast TCP" : "NMEA UDP" }
    private var port: UInt16? { UInt16(beast ? settings.beastPort : settings.aisPort) }
    private var valid: Bool {
        (port ?? 0) != 0 && (beast || (!settings.host.isEmpty && !settings.host.contains(where: \.isWhitespace)))
    }

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                if let output = session.trafficOutput {
                    TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                        let status = output.snapshot
                        if let error = status.error {
                            Text(error).foregroundStyle(.orange)
                        } else if let port = status.port {
                            let endpoint = host(of: output.destination)
                            Text("\(endpoint):\(String(port))" + (beast ? " · \(status.clients) clients" : ""))
                            Text("\(status.sent) sent · \(status.dropped) dropped")
                        } else {
                            Text("Connecting…")
                        }
                    }
                    Button("Stop \(title)") { session.stopTrafficOutput() }
                } else {
                    Text(beast ? "Connect a local Beast client to 127.0.0.1. The 12 MHz clock follows received samples."
                         : "Send AIVDM sentences from both AIS channels to a chart application.")
                        .foregroundStyle(.secondary)
                    HStack {
                        if !beast {
                            TextField("Host", text: $settings.host).accessibilityLabel("NMEA UDP destination")
                        }
                        TextField("Port", text: beast ? $settings.beastPort : $settings.aisPort)
                            .frame(width: 60).accessibilityLabel("\(title) port")
                        Button("Start \(title)") {
                            guard let port else { return }
                            let destination: TrafficOutput.Destination = beast ? .beast(port: port) : .ais(host: settings.host, port: port)
                            Task { await session.startTrafficOutput(destination) }
                        }
                        .disabled(!valid || session.phase != .receiving)
                    }
                    if !valid {
                        Text(beast ? "Enter a port from 1 to 65535." : "Enter a host and port from 1 to 65535.")
                            .foregroundStyle(.orange)
                    }
                }
            }
            .monospacedDigit()
        } label: {
            Text(title + (session.trafficOutput == nil ? " output" : " · On"))
        }
    }

    private func host(of output: TrafficOutput.Destination) -> String {
        if case let .ais(host, _) = output { return host }
        return "127.0.0.1"
    }
}
