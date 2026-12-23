import ChromaSDRCore
import ChromaSDRFeatures
import ChromaSDRHardware
import SwiftUI

struct RemoteSourceSheet: View {
    @ObservedObject var workspace: ReceiverWorkspace
    @ObservedObject var session: ReceiverSession
    @StateObject private var form = RemoteSourceForm()
    let transmitter: DuplexController?
    let onTransmitter: () -> Void
    let onClose: () -> Void

    var body: some View {
        let state = form.state(for: session)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "network").font(.title2).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Connect Radio").font(.headline)
                    Text(form.remoteProtocol.title)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done", action: onClose).keyboardShortcut(.cancelAction)
            }
            .padding(20)

            Label(form.remoteProtocol == .soapy
                  ? "Choose an installed SoapySDR 0.8 driver. Add serial=… to select one of several radios."
                  : "Enter a known rtl_tcp or SpyServer host and port.", systemImage: "info.circle")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20)
                .padding(.bottom, 16)

            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    settings.disabled(state.locked || form.isInspecting)
                    if let error = form.error {
                        remoteError(error)
                    } else if state != .unconfigured, let sessionError = session.errorMessage {
                        remoteError(sessionError)
                    } else if state == .configured, transmitter == nil, form.soapyDevice?.supportsReceive != false {
                        Label("Not connected. Review the settings and choose Retry.", systemImage: "network.slash")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if state == .connected {
                        Label(session.statusMessage, systemImage: "checkmark.circle.fill")
                            .font(.caption).foregroundStyle(.secondary)
                        Text("Readback · \(session.remoteReadbackMessage)")
                            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(20)
            }

            Divider()
            HStack {
                Button("Clear Errors") { form.clearErrors(session) }
                    .disabled(form.error == nil && (state == .unconfigured || session.errorMessage == nil))
                Spacer()
                if state != .unconfigured {
                    Button("Disconnect") {
                        Task { await form.disconnect(workspace: workspace, session: session) }
                    }
                    .disabled(state == .disconnecting || form.isInspecting)
                }
                if transmitter != nil || form.soapyDevice?.supportsTransmit == true {
                    Button("Use Transmitter") {
                        form.connect(workspace: workspace, session: session, receive: false, transmitter: transmitter)
                        if form.error == nil { onTransmitter() }
                    }
                    .keyboardShortcut(transmitter != nil || form.soapyDevice?.supportsReceive == false ? .defaultAction : nil)
                    .disabled(state.locked || session.phase == .connecting || form.isInspecting ||
                              form.soapyDevice?.supportsTransmit != true)
                    .help("Open the transmitter settings. TX remains off until you start it.")
                }
                if transmitter == nil && form.soapyDevice?.supportsReceive != false {
                    Button(state.title) { form.connect(workspace: workspace, session: session) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(state.locked || session.phase == .connecting || form.isInspecting ||
                                  (form.remoteProtocol == .soapy && form.soapyDevice == nil))
                }
            }
            .padding(20)
        }
        .frame(width: 520, height: 580)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { form.restore(session, forTransmission: transmitter != nil) }
    }

    @ViewBuilder
    private var settings: some View {
        if transmitter == nil {
            Picker("Protocol", selection: $form.remoteProtocol) {
                ForEach(RemoteProtocol.allCases) { remoteProtocol in
                    Text(remoteProtocol.title).tag(remoteProtocol)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("Remote protocol")
        }
        if form.remoteProtocol == .soapy {
            LabeledContent("Device arguments") {
                TextField("driver=name, serial=…", text: $form.arguments)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("SoapySDR device arguments")
            }
            HStack {
                Text("RX")
                TextField("0", value: $form.channel, format: .number.grouping(.never))
                    .textFieldStyle(.roundedBorder).frame(width: 64)
                    .accessibilityLabel("SoapySDR RX channel, starting at zero")
                Text("TX")
                TextField("0", value: $form.txChannel, format: .number.grouping(.never))
                    .textFieldStyle(.roundedBorder).frame(width: 64)
                    .accessibilityLabel("SoapySDR TX channel, starting at zero")
                Spacer()
                if form.isInspecting { ProgressView().controlSize(.small) }
                Button("Read Capabilities") { Task { await form.inspect(workspace) } }
            }
            if let radio = form.soapyDevice {
                Text(radio.name).font(.callout)
                if radio.supportsReceive {
                    Text("RX \(radio.receiveChannel) of 0…\(radio.receiveChannelCount - 1) · \(radio.input.summary)").font(.caption).foregroundStyle(.secondary)
                }
                if let tx = radio.transmit, let output = radio.output {
                    Text("TX \(tx.channel) of 0…\(tx.channelCount - 1) · \(tx.format) · \(output.summary)")
                        .font(.caption).foregroundStyle(.secondary)
                } else if transmitter != nil {
                    Label("This driver has no usable TX channel. Choose another radio.", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                if transmitter == nil, radio.supportsReceive, let hz = FrequencyParser.parse(form.frequency, defaultUnit: .mhz),
                   let warning = radio.input.warning(at: hz) {
                    Label(warning, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                }
            }
        } else {
            LabeledContent("Host") {
                TextField("hostname or IP", text: $form.host)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Remote host")
            }
            LabeledContent("Port") {
                TextField(form.remoteProtocol == .spyServer ? "5510" : "1234", text: $form.port)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
                    .accessibilityLabel("Remote port")
            }
        }
        if transmitter == nil, form.remoteProtocol != .soapy || form.soapyDevice?.supportsReceive == true {
            Divider()
            radioSettings
        }
    }

    @ViewBuilder
    private var radioSettings: some View {
        LabeledContent("Frequency") {
            HStack {
                TextField("100.000000", text: $form.frequency)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 160)
                    .accessibilityLabel("Remote center frequency in MHz")
                Text("MHz").foregroundStyle(.secondary)
            }
        }
        LabeledContent("Sample Rate") {
            Picker("Sample rate", selection: $form.sampleRate) {
                ForEach(form.soapyDevice?.sampleRates ?? RemoteSourceForm.sampleRates, id: \.self) { rate in
                    Text(formatHz(rate)).tag(rate)
                }
            }
            .labelsHidden()
            .accessibilityLabel("Remote sample rate")
        }
        if form.remoteProtocol != .soapy || form.soapyDevice?.gainRange != nil {
            Toggle(form.soapyDevice?.supportsAGC == false ? "Driver default gain" : "Automatic Gain (AGC)", isOn: $form.automaticGain)
                .toggleStyle(.switch)
                .disabled(form.remoteProtocol == .spyServer)
        }
        if !form.automaticGain && form.remoteProtocol != .spyServer {
            LabeledContent("Gain") {
                HStack {
                    Slider(value: $form.gainDB, in: form.soapyDevice?.gainRange ?? 0...49.6, step: 0.1)
                    Text(String(format: "%.1f dB", form.gainDB))
                        .font(.caption.monospacedDigit())
                        .frame(width: 64, alignment: .trailing)
                }
            }
        }
    }

    private func remoteError(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(message).font(.caption).foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
    }

}

@MainActor
package final class RemoteSourceForm: ObservableObject {
    package enum State: String {
        case unconfigured = "Connect"
        case configured = "Retry"
        case connecting = "Connecting…"
        case connected = "Connected"
        case disconnecting = "Disconnecting…"

        var title: String { rawValue }
        package var locked: Bool { self != .unconfigured && self != .configured }
    }

    package init() {}

    @Published package var host = "localhost"
    @Published package var port = "1234"
    @Published package var arguments = "" { didSet { if oldValue != arguments { soapyDevice = nil } } }
    @Published package var channel = 0 { didSet { if oldValue != channel { soapyDevice = nil } } }
    @Published package var txChannel = 0 { didSet { if oldValue != txChannel { soapyDevice = nil } } }
    @Published package var soapyDevice: DeviceDescriptor?
    @Published package var isInspecting = false
    @Published package var remoteProtocol = RemoteProtocol.rtlTCP {
        didSet {
            guard remoteProtocol != oldValue else { return }
            soapyDevice = nil
            error = nil
            if oldValue == .soapy {
                sampleRate = 2_048_000
                gainDB = 0
                automaticGain = true
            }
            port = remoteProtocol == .spyServer ? "5510" : "1234"
            if remoteProtocol == .spyServer {
                automaticGain = true
                if let index = RemoteSourceForm.sampleRates.firstIndex(where: { $0 >= sampleRate }) {
                    sampleRate = RemoteSourceForm.sampleRates[index]
                }
            }
        }
    }
    @Published package var frequency = "100.000000"
    @Published package var sampleRate: Double = 2_048_000
    @Published package var automaticGain = true
    @Published package var gainDB: Double = 0
    @Published package var isDisconnecting = false
    @Published package var error: String?

    package func inspect(_ workspace: ReceiverWorkspace) async {
        guard !isInspecting else { return }
        isInspecting = true
        defer { isInspecting = false }
        error = nil
        soapyDevice = nil
        do {
            let source = try SoapySource(arguments: arguments, channel: channel, transmitChannel: txChannel)
            try workspace.checkAvailable(source)
            let descriptor = try await source.inspect()
            soapyDevice = descriptor
            if !descriptor.sampleRates.contains(sampleRate) {
                sampleRate = descriptor.sampleRates.min { abs($0 - 2_048_000) < abs($1 - 2_048_000) } ?? sampleRate
            }
            automaticGain = true
            if let range = descriptor.gainRange { gainDB = min(max(gainDB, range.lowerBound), range.upperBound) }
        } catch { self.error = error.localizedDescription }
    }

    // A registered endpoint survives a failed handshake or a normal Stop.
    // Only the live session can confirm that the network connection is active.
    package func state(for session: ReceiverSession) -> State {
        if isDisconnecting { return .disconnecting }
        guard session.selectedDevice?.transport.manuallyAdded == true else { return .unconfigured }
        switch session.phase {
        case .idle: return .configured
        case .connecting: return .connecting
        case .receiving: return .connected
        }
    }

    package func restore(_ session: ReceiverSession, forTransmission: Bool = false) {
        if forTransmission {
            remoteProtocol = .soapy
            guard session.selectedDevice?.transport == .soapy else { return }
        }
        guard let descriptor = session.selectedDevice, descriptor.transport.manuallyAdded else { return }
        if descriptor.transport == .soapy {
            remoteProtocol = .soapy
            arguments = descriptor.driverArguments ?? ""
            channel = descriptor.receiveChannel
            txChannel = descriptor.transmit?.channel ?? 0
            soapyDevice = descriptor
        } else if let endpoint = try? SpyServerEndpoint(id: descriptor.id) {
            remoteProtocol = .spyServer
            host = endpoint.host
            port = String(endpoint.port)
        } else if let endpoint = try? RTLTCPEndpoint(id: descriptor.id) {
            remoteProtocol = .rtlTCP
            host = endpoint.host
            port = String(endpoint.port)
        }
        frequency = String(format: "%.6f", session.configuration.centerFrequency / 1e6)
        sampleRate = session.configuration.sampleRate
        automaticGain = session.configuration.gainDB == nil || remoteProtocol == .spyServer
        gainDB = session.configuration.gainDB ?? descriptor.gainRange.map { min(max(0, $0.lowerBound), $0.upperBound) } ?? 0
    }

    package func clearErrors(_ session: ReceiverSession) {
        error = nil
        if session.selectedDevice?.transport.manuallyAdded == true { session.errorMessage = nil }
    }

    package func connect(workspace: ReceiverWorkspace, session: ReceiverSession, receive: Bool = true,
                         transmitter: DuplexController? = nil) {
        guard !state(for: session).locked, !session.isDuplexOpen, !session.isOpeningDuplex,
              transmitter?.canConnectRadio != false else {
            error = "Stop the current radio session before connecting."
            return
        }
        self.error = nil
        func networkPort() throws -> UInt16 {
            guard let number = UInt16(port), number > 0 else {
                throw SDRError.invalidConfiguration("Enter a port from 1 to 65535.")
            }
            return number
        }
        let editingRX = transmitter == nil && soapyDevice?.supportsReceive != false
        guard let frequency = editingRX ? FrequencyParser.parse(self.frequency, defaultUnit: .mhz)
                                        : session.configuration.centerFrequency else {
            self.error = "Enter a valid frequency, such as 100.000000 MHz."
            return
        }
        let descriptor: DeviceDescriptor
        do {
            switch remoteProtocol {
            case .soapy:
                guard let radio = soapyDevice else {
                    throw SDRError.invalidConfiguration("Read capabilities before connecting to this radio.")
                }
                try workspace.checkAvailable(SoapySource(arguments: arguments, channel: channel, transmitChannel: txChannel))
                descriptor = radio
            case .rtlTCP:
                descriptor = try DeviceDescriptor.rtlTCP(host: host, port: networkPort())
            case .spyServer:
                descriptor = try DeviceDescriptor.spyServer(
                    host: host, port: networkPort(), sampleRates: RemoteSourceForm.sampleRates
                )
            }
        } catch {
            self.error = error.localizedDescription
            return
        }
        do {
            guard receive || descriptor.supportsTransmit else {
                throw SDRError.unsupported("Choose a radio with a TX channel.")
            }
            try workspace.configureRemoteDevice(descriptor, for: session, centerFrequencyHz: frequency,
                                                sampleRateHz: sampleRate, gainDB: automaticGain || !receive ? nil : gainDB)
            transmitter?.selectRadio(descriptor.id)
            if receive && descriptor.supportsReceive { workspace.start(session) }
        } catch {
            self.error = error.localizedDescription
        }
    }

    package func disconnect(workspace: ReceiverWorkspace, session: ReceiverSession) async {
        guard !isDisconnecting, let device = session.selectedDevice, device.transport.manuallyAdded else { return }
        isDisconnecting = true
        await workspace.disconnectRemote(device.id)
        isDisconnecting = false
        error = nil
    }

    static let sampleRates = [225_001.0, 900_001.0, 1_024_000, 2_048_000, 2_400_000, 3_200_000]
}

package enum RemoteProtocol: String, CaseIterable, Identifiable {
    case rtlTCP, spyServer, soapy

    package var id: Self { self }
    var title: String {
        switch self {
        case .rtlTCP: "rtl_tcp"
        case .spyServer: "SpyServer"
        case .soapy: "SoapySDR"
        }
    }
}
