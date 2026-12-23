import ChromaSDRApp
import AppKit
import ChromaSDRCore
import ChromaSDRFeatures
import SwiftUI

struct TrafficControls: View {
    private var enabled: Bool { session.trafficDecoder == decoder }
    @ObservedObject var session: ReceiverSession
    @ObservedObject var workspace: ReceiverWorkspace

    let decoder: TrafficDecoder

    private var summary: String {
        switch decoder {
        case .adsb: "Decode Mode S extended squitters from 2–6.4 MS/s I/Q. Tune & Start uses one VFO."
        case .ais: "Receive AIS A (161.975) and B (162.025 MHz) together. Tune & Start uses one VFO at 162 MHz."
        case .uat: "Decode basic and long UAT aircraft downlinks from 2–6.4 MS/s I/Q at 978 MHz."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("Tune & Start") {
                    Task {
                        workspace.activate(session)
                        await session.tunePreset(to: decoder.frequencyHz, decoder: decoder)
                        guard session.selectedVFOSlice?.centerFrequencyHz == decoder.frequencyHz,
                              enabled else { return }
                        if session.phase == .idle { workspace.start(session) }
                    }
                }
                .accessibilityLabel("Tune \(Int(decoder.frequencyHz / 1e6)) MHz and start \(decoder.rawValue)")
                .help("Tune to \(Int(decoder.frequencyHz / 1e6)) MHz, choose raw I/Q and start receiving.")
                .disabled(!session.canTunePreset)
                Toggle("Decode \(decoder.rawValue)", isOn: Binding(
                    get: { enabled },
                    set: { on in Task { await session.setTrafficDecoder(on ? decoder : nil) } }
                ))
                .disabled(session.phase == .connecting)
                Spacer()
                Button("Clear") {
                    Task { await session.setTrafficDecoder(decoder) }
                }.disabled(!enabled || (decoder == .ais ? session.shipping.frames : session.aircraft.frames) == 0)
                .accessibilityLabel(decoder == .ais ? "Clear vessels" : "Clear aircraft")
            }
            if enabled {
                if session.phase == .idle { Text("Receiver stopped").foregroundStyle(.secondary) }
                if decoder != .uat { TrafficOutputControls(session: session, decoder: decoder) }
                session.trafficList(decoder)
            } else {
                Text(summary).foregroundStyle(.secondary)
            }
        }.font(.caption)
    }
}

struct AirbandControls: View {
    @ObservedObject var session: ReceiverSession
    @ObservedObject var workspace: ReceiverWorkspace
    @StateObject private var selection = Selection()
    private final class Selection: ObservableObject {
        @Published var spacing = AirbandSpacing.wide
        @Published var channel = "118.000"
    }
    private var spacing: AirbandSpacing { selection.spacing }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Channel spacing", selection: $selection.spacing) {
                ForEach(AirbandSpacing.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
                .onChange(of: spacing) { old, new in
                    let hz = old.index(channel: selection.channel).map(old.carrierHz) ?? session.configuration.centerFrequency
                    selection.channel = new.channel(new.nearestIndex(to: hz))
                }
            let index = spacing.index(channel: selection.channel)
            HStack {
                TextField("Channel", text: $selection.channel).monospacedDigit()
                    .accessibilityLabel("VHF airband channel")
                    .onSubmit { if let index { listen(index) } }
                Button { if let index { listen(index - 1) } } label: { Image(systemName: "chevron.left") }
                    .accessibilityLabel("Previous airband channel")
                    .disabled((index ?? 0) <= 0)
                Button { if let index { listen(index + 1) } } label: { Image(systemName: "chevron.right") }
                    .accessibilityLabel("Next airband channel")
                    .disabled((index ?? spacing.count) >= spacing.count - 1)
                Button("Listen AM") { if let index { listen(index) } }.disabled(index == nil)
            }
            if let index {
                Text(String(format: "Channel %@ · %.6f MHz AM", spacing.channel(index), spacing.carrierHz(index) / 1e6))
                    .monospacedDigit().foregroundStyle(.secondary)
            } else {
                Text(spacing == .wide ? "Enter a 25 kHz channel from 118.000 to 136.975."
                     : "Use an 8.33 kHz channel label such as 118.005, 118.010 or 118.015.")
                    .foregroundStyle(.orange)
            }
            HStack {
                Button("121.5 MHz") { listen(spacing.nearestIndex(to: 121_500_000)) }
                    .help("Listen to the VHF guard frequency in AM")
                Button("Scan airband") {
                    Task {
                        workspace.activate(session)
                        await session.tunePreset(to: spacing.carrierHz(index ?? 0), spacing: spacing)
                        if session.canTunePreset, session.selectedVFOSlice?.mode == .am { session.startScan(airband: spacing) }
                    }
                }
                .help("Sweep 118–137 MHz and group peaks by channel. Use Listen in Scan Results.")
            }
            if session.isMultiSlice { Text("Use one VFO for airband presets.").foregroundStyle(.secondary) }
        }
        .font(.caption)
        .disabled(!session.canTunePreset)
        .onAppear {
            if session.tuningStepHz == AirbandSpacing.narrow.stepHz { selection.spacing = .narrow }
            let hz = session.configuration.centerFrequency
            if (118e6..<137e6).contains(hz) { selection.channel = spacing.channel(spacing.nearestIndex(to: hz)) }
        }
    }

    private func listen(_ index: Int) {
        guard (0..<spacing.count).contains(index), session.canTunePreset else { return }
        selection.channel = spacing.channel(index)
        let hz = spacing.carrierHz(index)
        Task {
            workspace.activate(session)
            await session.tunePreset(to: hz, spacing: spacing)
            guard session.selectedVFOSlice?.centerFrequencyHz == hz, session.selectedVFOSlice?.mode == .am else { return }
            if session.phase == .idle { workspace.start(session) }
            if session.isActive && !session.audioEnabled { workspace.setAudioEnabled(true, for: session) }
        }
    }
}
