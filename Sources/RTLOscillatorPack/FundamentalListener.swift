import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRHardware
import SwiftUI

@MainActor
package final class FundamentalListener: ObservableObject {
    package init() {}
    @Published package private(set) var running = false
    @Published var selectedID: String?
    @Published private(set) var stopping = false
    @Published package private(set) var status = "Choose an idle receiver."
    @Published private(set) var activeDevice: DeviceDescriptor?
    @Published var relativePPM = "2"
    @Published var gain = ""
    @Published package private(set) var messages: [String] = []
    private var task: Task<Void, Never>?

    func clear() { messages.removeAll() }

    package static func configuration(_ radio: DeviceDescriptor, channel: FundamentalChannel,
                                      gain: String = "") throws -> ReceiverConfiguration {
        guard radio.supportsReceive,
              let rate = radio.sampleRates.filter({ (65_536...Double(UInt32.max)).contains($0) })
                .min(by: { abs($0 - FundamentalText.sampleRateHz) < abs($1 - FundamentalText.sampleRateHz) }) else {
            throw SDRError.invalidConfiguration("Select a receiver offering at least 65,536 complex samples/s.")
        }
        let center = channel.centerHz
        let offset = min(315_000, floor(rate / 5))
        let choices = [center + offset, center - offset, center]
        guard let tuned = choices.first(where: { hz in
            radio.tuningLimitsHz.contains(hz) && radio.frequencyRange.contains(hz)
                && (radio.input.bandsHz?.isEmpty != false || radio.input.bandsHz?.contains { $0.contains(hz) } == true)
        }) else { throw SDRError.invalidConfiguration("Choose a center within this receiver’s tuning range.") }
        var level = radio.gainRange.map { min(max(68, $0.lowerBound), $0.upperBound) }
        if !gain.isEmpty {
            guard let db = Double(gain), db.isFinite, radio.gainRange?.contains(db) == true else {
                throw SDRError.invalidConfiguration("Enter a gain within this receiver’s range.")
            }
            level = db
        }
        return ReceiverConfiguration(centerFrequency: tuned, sampleRate: rate, gainDB: level, demodulationMode: .raw)
    }

    package static func busy(_ device: DeviceDescriptor) -> Bool {
        if ReceiverWorkspacePolicy.oscillatorUses(device) { return true }
        return WorkspaceTerminationOwner.shared.workspaces.contains { window in
            window.sessions.contains { pane in
                guard let other = pane.selectedDevice, ReceiverWorkspacePolicy.overlaps(device, other) else { return false }
                return pane.isActive || pane.isScanning || pane.isDuplexOpen || pane.isOpeningDuplex ||
                    pane.scriptTransmitter?.canStop == true
            }
        }
    }

    package func start(_ descriptor: DeviceDescriptor, seconds: Double, centerHz: Double = FundamentalText.centerHz,
                       keyReference: Bool = false, hardware: any DeviceRepository = HardwareManager()) {
        guard !running else { return }
        guard !Self.busy(descriptor) else { status = "Stop the other use of this receiver first."; return }
        let configuration: ReceiverConfiguration
        do { configuration = try Self.configuration(descriptor, channel: FundamentalChannel(centerHz: centerHz), gain: gain) }
        catch { status = error.localizedDescription; return }
        guard let ppm = Double(relativePPM), (-200...200).contains(ppm) else {
            status = "Enter a relative clock offset between −200 and +200 ppm."
            return
        }
        activeDevice = descriptor
        running = true
        status = "Opening \(descriptor.name)…"
        task = Task {
            defer { task = nil; running = false; stopping = false; activeDevice = nil }
            let reader = Task.detached(priority: .userInitiated) {
                let decoder = try FundamentalReceiver(symbolSeconds: seconds, centerHz: centerHz,
                    inputRateHz: configuration.sampleRate, inputCenterHz: configuration.centerFrequency, relativePPM: ppm,
                    keyReference: keyReference)
                try Task.checkCancellation()
                let radio = try await hardware.open(descriptor)
                do {
                    try Task.checkCancellation()
                    try await radio.start(configuration: configuration)
                    if let actual = await radio.readback() {
                        let transport = descriptor.transport
                        if let hz = actual.frequencyHz, !(abs(hz - configuration.hardwareFrequencyHz) <= transport.loToleranceHz) {
                            throw SDRError.io("Check receiver frequency readback.")
                        }
                        if let hz = actual.sampleRateHz, !(abs(hz - configuration.sampleRate) <= transport.sampleRateToleranceHz) {
                            throw SDRError.io("Check receiver sample rate readback.")
                        }
                    }
                    var nextUpdate = ContinuousClock.now
                    // Report delayed delivery separately from indexed gaps.
                    // This clock never enters the RF timing search.
                    var pace = ReceiverPacing()
                    var totalSamples = 0
                    for await input in radio.samples() {
                        try Task.checkCancellation()
                        let received = try decoder.consume(input)
                        totalSamples += input.count
                        pace.observe(totalSamples: totalSamples, rateHz: input.sampleRate,
                                     transport: descriptor.transport, at: .now)
                        guard !received.isEmpty || ContinuousClock.now >= nextUpdate else { continue }
                        nextUpdate = .now + .milliseconds(500)
                        let state: String
                        if decoder.tracksPilot && !decoder.hasReference { state = "Searching for reference" }
                        else if decoder.synchronized { state = "Sync detected · Checking frame" }
                        else { state = decoder.tracksPilot ? "Reference found · Searching for sync" : "Searching for sync" }
                        let rate = pace.reading.map { String(format: " · %.1f%% pace", 100 * $0.fractionOfNominal) } ?? ""
                        await self.update(received, status: state + rate, gaps: decoder.gaps)
                    }
                    try Task.checkCancellation()
                    throw await radio.lastError ?? SDRError.io("Receiver stream ended.")
                } catch {
                    await radio.stop()
                    throw error
                }
            }
            do {
                try await withTaskCancellationHandler { try await reader.value } onCancel: { reader.cancel() }
            } catch {
                status = Task.isCancelled ? "Listener stopped." : error.localizedDescription
            }
        }
    }

    private func update(_ received: [String], status: String, gaps: Int) {
        guard !stopping else { return }
        self.status = status + (gaps > 0 ? " · \(gaps) stream gaps" : "")
        if !received.isEmpty {
            messages.append(contentsOf: received)
            if messages.count > 100 { messages.removeFirst(messages.count - 100) }
        }
    }

    package func stop() {
        guard running else { return }
        status = "Stopping listener…"
        stopping = true
        task?.cancel()
    }

    package func waitForCompletion() async { await task?.value }
}

struct FundamentalListenerView: View {
    @ObservedObject var listener: FundamentalListener
    let devices: [DeviceDescriptor]
    let hardware: any DeviceRepository
    let seconds: Double
    let channel: FundamentalChannel?
    let keyReference: Bool

    var body: some View {
        let selected = listener.activeDevice ?? devices.first { $0.id == listener.selectedID } ?? devices.first
        let setup = Result {
            guard let selected else { throw SDRError.deviceNotFound }
            guard let channel else { throw SDRError.invalidConfiguration("Choose a valid center.") }
            return try FundamentalListener.configuration(selected, channel: channel, gain: listener.gain)
        }
        let busy = !listener.running && selected.map(FundamentalListener.busy) == true
        GroupBox("Text receiver") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    if let selected {
                        Picker("Receiver", selection: Binding(get: { selected.id }, set: { listener.selectedID = $0 })) {
                            ForEach(devices, id: \.id) { device in
                                Text(device.name).tag(device.id)
                            }
                        }.labelsHidden().disabled(listener.running).accessibilityLabel("Text receiver")
                    } else {
                        Text("Connect a separate receiver and refresh devices.").foregroundStyle(.secondary)
                    }
                    Spacer()
                    if listener.running {
                        Button("Stop Listening") { listener.stop() }.disabled(listener.stopping)
                    } else {
                        Button("Start Listening") {
                            if let selected, let channel {
                                listener.start(selected, seconds: seconds, centerHz: channel.centerHz,
                                               keyReference: keyReference, hardware: hardware)
                            }
                        }.disabled((try? setup.get()) == nil || busy)
                    }
                }
                if selected != nil {
                    HStack {
                        TextField("Clock (ppm)", text: $listener.relativePPM).frame(maxWidth: 164)
                            .help("Expected transmitter minus receiver frequency error in parts per million.")
                        if let range = selected?.gainRange {
                            TextField("Gain (dB)", text: $listener.gain, prompt: Text(min(68, range.upperBound).formatted()))
                                .help("Available gain \(range.lowerBound)–\(range.upperBound) dB")
                        }
                    }.disabled(listener.running)
                    switch setup {
                    case .success(let config):
                        Text(String(format: "%.6f MHz · %.6f MS/s", config.centerFrequency / 1e6, config.sampleRate / 1e6))
                            .monospacedDigit().foregroundStyle(.secondary)
                    case .failure(let error): Text(error.localizedDescription).foregroundStyle(.orange)
                    }
                }
                Text(busy ? "Stop the other use of this receiver first." : listener.status).font(.callout).foregroundStyle(.secondary)
                    .help("Pace compares samples processed with the selected rate over two seconds. A slowdown can shift symbol timing even with continuous sample indices.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text("Received · CRC verified").fontWeight(.medium)
                    Spacer()
                    Button("Clear") { listener.clear() }.disabled(listener.messages.isEmpty).controlSize(.small)
                }
                ScrollViewReader { scroll in
                    ScrollView {
                        Text(listener.messages.isEmpty ? "Waiting for text…" : listener.messages.joined(separator: "\n"))
                            .foregroundStyle(listener.messages.isEmpty ? .secondary : .primary)
                            .font(.body.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Color.clear.frame(height: 1).id("end")
                    }
                    .onChange(of: listener.messages) { scroll.scrollTo("end") }
                }.frame(height: 68).padding(8).background(.background, in: RoundedRectangle(cornerRadius: 6))
            }.padding(4)
        }
    }
}
