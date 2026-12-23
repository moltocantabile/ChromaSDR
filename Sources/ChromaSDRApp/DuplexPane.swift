import ChromaSDRCore
import ChromaSDRHardware
import ChromaSDRFeatures
import UniformTypeIdentifiers
import SwiftUI

package struct DuplexPane: View {
    @ObservedObject var session: ReceiverSession
    @ObservedObject var workspace: ReceiverWorkspace
    @ObservedObject var controller: DuplexController
    let connectRadio: (() -> Void)?
    let onClose: () -> Void

    package init(session: ReceiverSession, workspace: ReceiverWorkspace, controller: DuplexController,
                 connectRadio: (() -> Void)? = nil,
                 onClose: @escaping () -> Void) {
        self.session = session
        self.workspace = workspace
        self.controller = controller
        self.connectRadio = connectRadio
        self.onClose = onClose
    }

    package var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                header
                Divider()
                if let guidance = controller.selectionGuidance {
                    ScrollView {
                        VStack(spacing: 12) {
                            Image(systemName: "antenna.radiowaves.left.and.right").font(.largeTitle)
                            Text(session.hasRecordingInProgress ? "Recording in progress" : "Choose a transmitter").font(.headline)
                            Text(guidance).foregroundStyle(.secondary)
                            if !controller.isPaired && (session.isActive || session.isScanning) && !session.isDuplexOpen && !session.isMultiSlice {
                                Button(session.hasRecordingInProgress ? "Finish Recording and Stop Receiver" : "Stop Receiver") {
                                    controller.stopReceiver()
                                }
                                .disabled(controller.controlsLocked)
                            }
                            if let connectRadio, controller.canConnectRadio {
                                Button("Connect Radio…", action: connectRadio)
                                    .buttonStyle(.borderedProminent)
                                    .help("Choose a SoapySDR transmitter")
                            }
                            if !controller.controlsLocked {
                                DisclosureGroup("Save an SSTV WAV") {
                                    VStack(alignment: .leading, spacing: 8) {
                                        Picker("Format", selection: Binding(
                                            get: { controller.form.kind.sstvMode ?? .pd120 },
                                            set: { controller.form.kind = $0 == .pd120 ? .pd120 : .robot36 }
                                        )) {
                                            ForEach(SSTVMode.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
                                        }
                                        .pickerStyle(.segmented)
                                        TXFileField(controller: controller, url: $controller.form.imageURL, kind: .image)
                                        sstvImage(controller.form.kind.sstvMode ?? .pd120)
                                    }
                                    .padding(.top, 8)
                                }
                                .frame(maxWidth: 360)
                            }
                            if let report = controller.txOffReport, !report.txOffVerified {
                                Text(report.summary).foregroundStyle(.red).textSelection(.enabled)
                                Button("Close Warning", action: onClose)
                            } else {
                                Button("Return to Receiver", action: onClose)
                            }
                        }
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(24)
                    }
                } else if let oscillator = controller.oscillator, let device = controller.selectedRadio {
                    oscillator.transmitter(device, session: session, workspace: workspace, owner: controller, dismiss: onClose)
                        .id(device.id)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                if geometry.size.width >= 760 {
                                    HStack(alignment: .top, spacing: 16) {
                                        setup.disabled(controller.controlsLocked)
                                        Divider()
                                        VStack(alignment: .leading, spacing: 12) {
                                            result
                                            review
                                        }
                                    }
                                } else {
                                    result
                                    if !controller.controlsLocked && controller.previewSpectrum == nil {
                                        setup
                                        Divider()
                                    }
                                    review
                                    if !controller.controlsLocked && controller.previewSpectrum != nil {
                                        Divider()
                                        setup
                                    }
                                }
                            }
                            .padding(16)
                            .id("settings")
                        }
                        .onChange(of: controller.stage) {
                            if [.preparing, .stopped, .failed, .previewing].contains(controller.stage) {
                                proxy.scrollTo("settings", anchor: .top)
                            }
                        }
                        Divider()
                        actions
                    }
                }
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .onChange(of: session.phase) { controller.receiverChanged() }
        .onChange(of: session.selectedDevice) { controller.deviceChanged() }
        .onChange(of: session.configuration) { controller.receiverChanged() }
        .onChange(of: workspace.activeSessionID) {
            if workspace.activeSessionID != controller.pane.id { controller.releasePushToTalk() }
        }
        .onDisappear { controller.cancel() }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Picker("Radio", selection: Binding(
                get: { controller.selectedRadio?.id ?? "" }, set: { controller.selectRadio($0) }
            )) {
                if controller.selectedRadio == nil {
                    Text(controller.radios.isEmpty ? "No transmitter" : "Choose radio…").tag("")
                }
                ForEach(controller.radios) { radio in
                    Text(radio.transport == .rtlSDR ? "RTL Oscillator · \(radio.serialNumber ?? radio.name)" : radio.receiverTitle(in: workspace.devices)).tag(radio.id)
                }
            }
            .disabled(controller.isPaired || controller.controlsLocked || session.isActive || session.isScanning
                      || session.isMultiSlice || controller.radios.isEmpty)
            .frame(maxWidth: 330)
            Button { Task { await controller.refreshDevices() } } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("Refresh transmitter devices")
            .accessibilityLabel("Refresh transmitter devices")
            .disabled(controller.controlsLocked)
            Spacer(minLength: 0)
            TransmitterStatus(controller: controller)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Mode", selection: $controller.form.mode) {
                ForEach(DuplexLabForm.Mode.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
            }.pickerStyle(.segmented)
            HStack(spacing: 8) {
                Picker("Source", selection: $controller.form.kind) {
                    ForEach(TXSignalKind.allCases, id: \.self) { kind in Text(kind.rawValue).tag(kind) }
                }
                Button("Preview") { Task { await controller.preview() } }
                    .help("Preview the I/Q spectrum without opening the radio")
                    .disabled(!controller.canPreview)
            }
            sourceFields
            HStack(spacing: 16) {
                if controller.form.usesIQShift {
                    field("I/Q shift (kHz)", $controller.form.iqShiftKHz, prompt: "Auto")
                        .help("Clear for Auto. A signed I/Q shift moves the TX oscillator while keeping the signal at the entered TX frequency.")
                }
                field("Peak limit (dBFS)", $controller.form.peakDBFS)
                if controller.form.mode == .burst {
                    field("Duration (ms)", $controller.form.durationMS)
                }
            }
            Divider()
            Picker("Output", selection: $controller.form.path) {
                ForEach(DuplexLabForm.Path.allCases, id: \.self) { path in Text(path.rawValue).tag(path) }
            }.pickerStyle(.segmented)
            HStack(spacing: 16) {
                field("TX frequency (MHz)", $controller.form.txMHz)
                    .help("Carrier or channel center. For I/Q files and zero I/Q, this sets the TX oscillator directly.")
                field("TX bandwidth (MHz)", $controller.form.bandwidthMHz)
            }
            HStack(spacing: 16) {
                field("TX gain (dB)", $controller.form.gainDB)
                    .disabled(session.selectedDevice?.transmit.map { tx in
                        guard let range = tx.gainRangeDB else { return true }
                        return range.lowerBound == range.upperBound
                    } ?? false)
                field("External pad (dB)", $controller.form.externalAttenuationDB)
            }
            if let tx = session.selectedDevice?.transmit {
                HStack(spacing: 16) {
                    if !tx.antennas.isEmpty {
                        Picker("TX port", selection: $controller.form.antenna) {
                            ForEach(tx.antennas, id: \.self) { name in Text(name).tag(Optional(name)) }
                        }
                    }
                    Picker("TX rate (S/s)", selection: $controller.form.sampleRateHz) {
                        ForEach(rates, id: \.self) { rate in Text(rate, format: .number).tag(rate) }
                    }
                }
            } else if let number = controller.receiverPaneNumber {
                Label("RX pane \(number) · \(formatHz(session.configuration.centerFrequency)) · \(formatHz(session.configuration.sampleRate)) shared rate", systemImage: "link")
                    .font(.caption.monospacedDigit())
                    .help("Change RX center and sample rate in pane \(number) before transmission.")
            } else {
                HStack(spacing: 16) {
                    field("RX center (MHz)", $controller.form.rxMHz,
                          prompt: controller.plan.map { "Auto · \(formattedFrequency($0.rxHz))" } ?? "Auto")
                        .help("Clear for Auto. For a carrier, the RX monitor tunes nearby to keep the signal clear of the center notch.")
                    VStack(alignment: .leading) {
                        Text("RX + TX rate (S/s)").font(.caption)
                        Picker("RX and TX sample rate", selection: $controller.form.sampleRateHz) {
                            ForEach(rates, id: \.self) { rate in Text(rate, format: .number).tag(rate) }
                        }.labelsHidden()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Text(limits).font(.caption).foregroundStyle(.secondary)
            if session.selectedDevice?.transport == .pluto {
                Divider()
                HStack {
                    Text("Presets")
                    Button("2.4 GHz zero I/Q") { controller.form.fillPreset(tone: false) }
                    Button("1.5 GHz +100 kHz") { controller.form.fillPreset(tone: true) }
                }
                .controlSize(.small)
                .disabled(!rates.contains(2_097_152))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var sourceFields: some View {
        switch controller.form.kind {
        case .silence:
            Text("Zero I/Q keeps the RF path active. LO leakage is possible.")
                .font(.caption).foregroundStyle(.secondary)
        case .tone:
            EmptyView()
        case .twoTone:
            field("Tone spacing (kHz)", $controller.form.spacingKHz)
                .help("The two tones are spaced symmetrically around the TX frequency.")
        case .binary:
            binaryFields
        case .cw:
            field("Morse message", $controller.form.message)
            HStack {
                field("Speed (5–60 WPM)", $controller.form.wordsPerMinute)
                loop
            }
        case .rtty:
            field("RTTY message", $controller.form.message)
            HStack(spacing: 16) {
                field("Speed (baud)", $controller.form.baud)
                field("Shift (Hz)", $controller.form.shiftHz)
                loop
            }
            Text("ITA2 · 1.5 stop bits · Mark above center, space below")
                .font(.caption).foregroundStyle(.secondary)
        case .ax25:
            HStack(spacing: 16) {
                field("Source callsign", $controller.form.packetSource)
                field("Destination", $controller.form.packetDestination)
            }
            field("Packet text (256 ASCII max)", $controller.form.packetMessage)
            HStack(spacing: 16) {
                field("FM deviation (Hz)", $controller.form.deviationHz)
                loop
            }
            Text("Bell 202 · 1,200 baud · Direct UI frame · 1 s between repeats")
                .font(.caption).foregroundStyle(.secondary)
        case .robot36, .pd120:
            filePicker($controller.form.imageURL, kind: .image)
            if let format = controller.form.kind.sstvMode { sstvImage(format) }
            field("FM deviation (Hz)", $controller.form.deviationHz)
        case .iqFile:
            filePicker($controller.form.iqURL, kind: .iq)
            Text("ChromaSDR I/Q, SigMF or WAV-IQ. Raw C8, C16 and CF32 use the selected sample rate.")
                .font(.caption).foregroundStyle(.secondary)
        case .am, .nfm, .wfm, .usb, .lsb, .dsb:
            Picker("Audio input", selection: $controller.form.audioInput) {
                ForEach(DuplexLabForm.AudioInput.allCases, id: \.self) { input in Text(input.rawValue).tag(input) }
            }.pickerStyle(.segmented).labelsHidden()
            if controller.form.audioInput == .file { filePicker($controller.form.audioURL, kind: .audio) }
            HStack(spacing: 16) {
                if controller.form.audioInput == .tone {
                    field("Audio tone (Hz)", $controller.form.audioHz)
                } else {
                    field("Audio gain (dB)", $controller.form.audioGainDB)
                }
                if controller.form.kind == .am {
                    field("AM depth (%)", $controller.form.depthPercent)
                } else if controller.form.kind.isSideband {
                    Text("300–3,000 Hz · Suppressed carrier")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    field("Deviation (Hz)", $controller.form.deviationHz)
                }
            }
            if controller.form.kind == .wfm {
                Toggle("RDS station data", isOn: $controller.form.rdsEnabled)
                if controller.form.rdsEnabled {
                    HStack(spacing: 16) {
                        field("PI code (hex)", $controller.form.rdsPI)
                        field("Station name (PS, 8 max)", $controller.form.rdsPS)
                    }
                    field("RadioText (64 max)", $controller.form.radioText)
                    Text("19 kHz pilot · 57 kHz RDS · Use Continuous for a complete message.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if controller.form.audioInput == .microphone {
                Text("Start Transmitting uses the default microphone until stopped.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var binaryFields: some View {
        Picker("Modulation", selection: $controller.form.binaryModulation) {
            ForEach(TXBinarySettings.Modulation.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.pickerStyle(.segmented).labelsHidden()
        HStack(spacing: 16) {
            Picker("Input format", selection: $controller.form.binaryFormat) {
                ForEach(TXBinarySettings.Format.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            loop
        }
        field("Payload (\(controller.form.binaryFormat.rawValue))", $controller.form.binaryPayload)
        HStack(spacing: 16) {
            field("Rate (bit/s)", $controller.form.binaryRate)
            if controller.form.binaryModulation == .fsk {
                field("Shift (Hz)", $controller.form.binaryShiftHz)
                    .help("Frequency separation between mark (1, above center) and space (0, below center).")
            } else if controller.form.binaryModulation == .afsk {
                field("FM deviation (Hz)", $controller.form.binaryDeviationHz)
            }
        }
        if controller.form.binaryModulation == .afsk {
            HStack(spacing: 16) {
                field("Mark 1 (Hz)", $controller.form.binaryMarkHz)
                field("Space 0 (Hz)", $controller.form.binarySpaceHz)
            }
        }
        Text("Up to 4,096 bits · Unframed · Most significant bit first")
            .font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func sstvImage(_ mode: SSTVMode) -> some View {
        if let url = controller.form.imageURL {
            SSTVImagePreview(url: url, mode: mode)
                .id(mode)
        } else {
            Text(mode.imageSummary).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var loop: some View {
        Toggle("Loop", isOn: $controller.form.loop)
            .help(controller.form.mode == .burst
                  ? "Repeat to fill the burst. Otherwise, fill any remaining time with zero I/Q."
                  : "Repeat until stopped. Otherwise, stop automatically at the end.")
    }

    private func filePicker(_ url: Binding<URL?>, kind: TXFileKind) -> some View {
        HStack(spacing: 8) {
            TXFileField(controller: controller, url: url, kind: kind)
            loop
        }
    }

    private var rates: [Double] { session.selectedDevice?.transmitRates.sorted() ?? [] }
    private var limits: String {
        let policy = controller.form.path.policy
        let range = session.selectedDevice.map { policy.gainRangeDB(for: $0) }
            ?? policy.minimumAttenuationDB...policy.maximumAttenuationDB
        let step = session.selectedDevice?.transmit?.gainStepDB ?? policy.attenuationStepDB
        let spacing = step > 0 ? String(format: " in %g dB steps", step) : ""
        let gain = range.lowerBound == range.upperBound ? String(format: "Fixed gain %g dB", range.lowerBound)
            : String(format: "Gain %g to %g dB", range.lowerBound, range.upperBound) + spacing
        let power = gain + String(format: " · pad ≥ %g dB · peak ≤ %g dBFS",
                                  policy.minimumExternalAttenuationDB, policy.maximumPeakDBFS)
        if controller.form.mode == .continuous { return power }
        return power + String(format: "\nBurst 10–%g ms · up to 1,048,576 samples", controller.form.maximumDurationMS)
    }

    private func field(_ title: String, _ text: Binding<String>, prompt: String? = nil) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(.caption)
            TextField(title, text: text, prompt: prompt.map { Text($0) })
                .textFieldStyle(.roundedBorder).monospacedDigit().accessibilityLabel(title)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var monitor: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let preview = controller.previewSpectrum {
                let window = controller.form.kind == .cw ? "4,096 samples after key rise" :
                    (controller.form.kind == .rtty ? "initial RTTY mark" : "first 4,096 samples")
                Label("TX preview · \(window)", systemImage: "waveform").font(.headline)
                SpectrumMetalView(binsDBFS: preview.binsDBFS, sampleRate: preview.sampleRate,
                                  centerFrequency: preview.centerFrequency,
                                  tunedFrequency: controller.plan?.targetHz ?? preview.centerFrequency,
                                  isRunning: false, showsWaterfall: false, onTune: { _ in }, onRendererError: { _ in })
                    .frame(height: 144).clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityLabel("Transmit I/Q preview")
                if let bin = preview.binsDBFS.indices.max(by: { preview.binsDBFS[$0] < preview.binsDBFS[$1] }),
                   preview.binsDBFS[bin] > -140 {
                    Text(String(format: "Estimated peak %.6f MHz · %.1f dBFS",
                                preview.hannPeakFrequencyHz(atBin: bin) / 1e6, preview.binsDBFS[bin]))
                        .font(.caption.monospacedDigit())
                } else {
                    Text("The preview window is silent.").font(.caption).foregroundStyle(.secondary)
                }
            } else if session.selectedDevice?.supportsDuplexMonitor == false {
                Label("Preview the waveform here or monitor reception in another pane with a second radio.",
                      systemImage: "waveform").font(.caption).foregroundStyle(.secondary)
            } else {
                Label(session.phase == .receiving ? "Live RX spectrum" : "RX monitor · idle", systemImage: "waveform").font(.headline)
                SpectrumContent(display: session.display) { display in
                    SpectrumMetalView(
                        binsDBFS: display.slice?.binsDBFS ?? [],
                        sampleRate: display.slice?.sampleRate ?? session.configuration.sampleRate,
                        centerFrequency: display.slice?.centerFrequency ?? session.configuration.centerFrequency,
                        tunedFrequency: controller.plan?.targetHz ?? session.configuration.centerFrequency,
                        isRunning: session.phase == .receiving,
                        onTune: { if !controller.controlsLocked { controller.form.rxMHz = formattedFrequency($0) } },
                        onRendererError: { _ in }
                    )
                    .frame(height: 144)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityLabel("Transmitter monitor spectrum")
                }
            }
        }
    }

    @ViewBuilder
    private var result: some View {
        if let progress = controller.progress {
            Text(progress.summary(live: controller.stage == .transmitting)).font(.callout.monospacedDigit())
                .help("Submitted complex samples per second and a sampled peak of the digital waveform.")
            if progress.feed.isSlow {
                Label("USB feed below the selected rate. Gaps are possible. Reduce the sample rate or other USB traffic.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        if let report = controller.txOffReport {
            Label(report.txOffVerified ? controller.stoppedLabel : "TX off unverified",
                  systemImage: report.txOffVerified ? "checkmark.shield.fill" : "xmark.shield.fill")
                .font(.headline).foregroundStyle(report.txOffVerified ? Color.green : .red)
            if !report.txOffVerified { Text(report.summary).font(.caption).textSelection(.enabled) }
        }
        if controller.txOffReport?.txOffVerified == false { Button("Close Warning", action: onClose) }
        if let result = controller.observation {
            Text(result).font(.callout.monospacedDigit()).textSelection(.enabled)
            Text(controller.form.kind == .wfm
                 ? "Nearby spans 125–225 kHz on both sides. Coupling and RX gain affect these levels."
                 : "Local RX near target (±2 bins). Coupling and RX gain affect this reading.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let error = controller.error {
            Label(error, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red)
                .lineLimit(3).textSelection(.enabled)
        } else if let notice = controller.notice {
            Label(notice, systemImage: "info.circle").font(.caption)
                .lineLimit(3).textSelection(.enabled)
        }
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let plan = controller.plan {
                Text(plan.summary).font(.callout.monospacedDigit()).textSelection(.enabled)
                if let output = plan.configuration.device.output {
                    Text(output.summary).font(.caption).foregroundStyle(.secondary)
                }
                if !plan.tuningWarnings.isEmpty {
                    Label(plan.tuningWarnings.joined(separator: "\n"), systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                if plan.configuration.device.supportsDuplexMonitor, let target = plan.targetHz,
                   abs(target - plan.rxHz) >= plan.configuration.sampleRate / 2 {
                    Text("Signal outside RX span. Retune RX to monitor the signal.").font(.caption).foregroundStyle(.orange)
                } else if plan.configuration.device.supportsDuplexMonitor && plan.signal.kind == .tone && plan.monitorTargetHz == nil {
                    Text(controller.isPaired ? "Tune RX away from the center notch and band edges for level comparison."
                         : "Clear RX center for Auto to compare levels away from the center notch and band edges.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let rx = controller.readback {
                Text("Radio readback").font(.headline)
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(rx.model) · \(rx.firmware) · \(rx.serialNumber)")
                    Text("TX LO \(formattedFrequency(rx.loHz)) MHz · gain \(String(format: "%.2f", rx.attenuationDB)) dB · \(rx.rfPort) / \(rx.ensmMode)")
                    let bandwidth = rx.bandwidthHz > 0 ? String(format: " · bandwidth %.0f Hz", rx.bandwidthHz) : ""
                    Text(String(format: "Rate %.0f S/s", rx.sampleRateHz) + bandwidth)
                    if let plan = controller.plan, plan.signal.kind == .tone, let target = plan.targetHz,
                       rx.loHz != plan.configuration.loHz || rx.sampleRateHz != plan.configuration.sampleRate {
                        Text(String(format: "Adjusted I/Q shift %+.9g kHz", (target - rx.loHz) / 1e3))
                    }
                }
                .font(.caption.monospacedDigit()).textSelection(.enabled)
            }
            Divider()
            monitor
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .id("review")
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let warning = controller.planError ?? controller.transmissionWarning {
                Label(warning, systemImage: "exclamationmark.triangle").font(.callout)
            }
            if controller.usesMicrophone {
                HStack(spacing: 8) {
                    PushToTalkButton(controller: controller)
                        .frame(width: 134, height: 26)
                    Text("Release to stop the microphone and TX.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 8) {
                Button(controller.form.mode == .burst ? "Transmit Burst" : "Start Transmitting") {
                    Task { await controller.transmit() }
                }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(!controller.canTransmit)
                    .help("Transmit the selected signal with the displayed settings")
                Spacer(minLength: 0)
                Button(controller.stage == .previewing ? "Cancel Preview" : "Stop / TX Off") {
                    workspace.activate(session)
                    controller.cancel()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(!controller.canStop && controller.stage != .previewing)
                .help("Cancel startup or turn off transmission")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

private extension SSTVMode {
    var imageSummary: String {
        let duration = Double(SSTVEncoder.sampleCount(for: self)) / SSTVEncoder.sampleRateHz
        return String(format: "%d × %d · %.2f s per image", width, height, duration)
    }
}

private struct SSTVImagePreview: View {
    let url: URL
    let mode: SSTVMode
    @StateObject private var preview = Preview()

    @MainActor
    private final class Preview: ObservableObject {
        @Published var frame: SSTVFrame?
        @Published var image: CGImage?
        @Published var working = false
        @Published var result: String?
        @Published var failure: String?
    }

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            Group {
                if let image = preview.image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .accessibilityLabel("\(mode.rawValue) frame")
                } else if preview.failure != nil {
                    Image(systemName: "photo.badge.exclamationmark")
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: 96, height: 76)
            VStack(alignment: .leading, spacing: 4) {
                Text(mode.imageSummary).font(.caption).foregroundStyle(.secondary)
                Button("Save WAV…") { Task { await save() } }
                    .help("Save one image as 48 kHz mono SSTV audio without using the radio")
                    .disabled(preview.frame == nil || preview.working)
                if let failure = preview.failure {
                    Text(failure).font(.caption).foregroundStyle(.red)
                } else if let result = preview.result {
                    Text(result).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
        }
        .task(id: url) {
            preview.image = nil
            preview.frame = nil
            preview.result = nil
            preview.failure = nil
            do {
                let (decoded, thumbnail) = try await Task.detached { [url, mode] in
                    let decoded = try SSTVFrame.image(at: url, mode: mode)
                    return (decoded, try decoded.makeImage())
                }.value
                guard !Task.isCancelled else { return }
                preview.frame = decoded
                preview.image = thumbnail
            } catch {
                if !Task.isCancelled { preview.failure = error.localizedDescription }
            }
        }
    }

    private func save() async {
        guard !preview.working, let frame = preview.frame, let window = NSApp.keyWindow, window.attachedSheet == nil else { return }
        preview.working = true
        defer { preview.working = false }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        panel.nameFieldStringValue = "\(url.deletingPathExtension().lastPathComponent) – \(mode.rawValue).wav"
        panel.title = "Save SSTV Audio"
        guard await panel.beginSheetModal(for: window) == .OK, let destination = panel.url else { return }
        preview.result = "Saving…"
        preview.failure = nil
        do {
            try await Task.detached { try frame.saveAudioWAV(to: destination) }.value
            preview.result = "Saved \(destination.lastPathComponent)"
        } catch {
            preview.result = nil
            preview.failure = error.localizedDescription
        }
    }
}

extension DuplexController {
    package var holdButton: AnyView { AnyView(PushToTalkButton(controller: self)) }
}

private struct PushToTalkButton: NSViewRepresentable {
    @ObservedObject var controller: DuplexController

    func makeNSView(context: Context) -> HoldButton {
        let button = HoldButton()
        button.bezelStyle = .rounded
        button.toolTip = "Hold the mouse button or press and hold Space while focused."
        return button
    }

    func updateNSView(_ button: HoldButton, context: Context) {
        button.controller = controller
        button.title = controller.isHoldingToTalk ? "Release to Stop" : (controller.oscillator == nil ? "Hold to Talk" : "Hold to Send")
        button.isEnabled = controller.isHoldingToTalk || controller.canTransmit
        button.highlight(controller.isHoldingToTalk)
    }

    // AppKit normally sends a button's action on mouse-up. Here down and up
    // have distinct meanings, and losing focus must also end the hold.
    final class HoldButton: NSButton {
        weak var controller: DuplexController?

        override func viewWillMove(toWindow window: NSWindow?) {
            if self.window != nil { releaseHold() }
            super.viewWillMove(toWindow: window)
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
            center.removeObserver(self, name: NSApplication.willResignActiveNotification, object: nil)
            guard let window else { return }
            center.addObserver(self, selector: #selector(releaseHold), name: NSWindow.didResignKeyNotification, object: window)
            center.addObserver(self, selector: #selector(releaseHold), name: NSApplication.willResignActiveNotification, object: nil)
        }

        override func mouseDown(with event: NSEvent) {
            guard isEnabled, let window, window.isKeyWindow else { return }
            window.makeFirstResponder(self)
            controller?.beginPushToTalk()
        }

        override func mouseDragged(with event: NSEvent) {
            if !bounds.contains(convert(event.locationInWindow, from: nil)) { releaseHold() }
        }

        override func mouseUp(with event: NSEvent) { releaseHold() }

        override func keyDown(with event: NSEvent) {
            guard event.keyCode == 49 else { super.keyDown(with: event); return }
            if isEnabled && !event.isARepeat { controller?.beginPushToTalk() }
        }

        override func keyUp(with event: NSEvent) {
            if event.keyCode == 49 { releaseHold() }
            else { super.keyUp(with: event) }
        }

        override func resignFirstResponder() -> Bool {
            releaseHold()
            return super.resignFirstResponder()
        }

        @objc private func releaseHold() {
            controller?.releasePushToTalk()
        }
    }
}

struct TransmitterStatus: View {
    @ObservedObject var controller: DuplexController

    private var state: String {
        if controller.txOffReport?.txOffVerified == false { return "TX off unverified" }
        if let oscillator = controller.oscillator {
            if oscillator.isRunning { return "Oscillator active" }
            return controller.canStop ? "Sequence running" : "Oscillator idle"
        }
        if controller.stage == .stopped, controller.txOffReport?.txOffVerified == true { return controller.stoppedLabel }
        if controller.stage == .transmitting { return "On air" }
        return controller.stage.rawValue
    }

    var body: some View {
        HStack(spacing: 4) {
            if controller.stage == .transmitting || controller.oscillator?.isRunning == true { Image(systemName: "record.circle.fill") }
            Text(state)
        }
            .font(.callout.weight(.medium))
            .foregroundStyle(controller.stage == .preparing ? Color.orange :
                (controller.stage == .transmitting || controller.oscillator?.isRunning == true || controller.stage == .failed ? .red : .primary))
    }
}

package enum TXFileKind: String {
    case audio = "Audio", iq = "I/Q", image = "Image"

    private static let iqExtensions = ["iq", "sigmf-data", "sigmf-meta", "sigmf", "wav", "c8", "cs8", "c16", "cs16", "cf32"]

    var types: [UTType] {
        switch self {
        case .iq: Self.iqExtensions.compactMap { UTType(filenameExtension: $0) }
        case .audio: [.audio]
        case .image: [.image]
        }
    }

    package func accepts(_ files: [URL]) -> Bool {
        guard files.count == 1, let file = files.first, file.isFileURL, !file.hasDirectoryPath else { return false }
        if self == .iq { return Self.iqExtensions.contains(file.pathExtension.lowercased()) }
        guard let type = UTType(filenameExtension: file.pathExtension) else { return false }
        return types.contains { type.conforms(to: $0) }
    }
}

private struct TXFileField: View {
    @ObservedObject var controller: DuplexController
    @Binding var url: URL?
    let kind: TXFileKind
    @StateObject private var selection = FileSelection()

    private final class FileSelection: ObservableObject {
        weak var anchor: NSView?
        @Published var picker: NSOpenPanel?
        @Published var targeted = false
        @Published var invalidFile = false
    }

    private struct WindowAnchor: NSViewRepresentable {
        let selection: FileSelection

        func makeNSView(context: Context) -> NSView { NSView() }
        func updateNSView(_ view: NSView, context: Context) { selection.anchor = view }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button("Choose \(kind.rawValue)…", action: choose)
                    .background(WindowAnchor(selection: selection).allowsHitTesting(false))
                    .disabled(selection.picker != nil)
                if let url {
                    Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(url.path)
                    Button { self.url = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Clear selected file")
                } else {
                    Text("or drop a file").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .background(selection.targeted ? Color.accentColor.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .dropDestination(for: URL.self) { files, _ in
                guard selection.picker == nil, !controller.controlsLocked else { return false }
                select(files)
                return true
            } isTargeted: { selection.targeted = $0 }
            if selection.invalidFile {
                Text("Choose one local \(kind.rawValue.lowercased()) file.").font(.caption).foregroundStyle(.red)
            }
        }
        .onDisappear {
            let open = selection.picker
            selection.picker = nil
            open?.cancel(nil)
        }
    }

    private func select(_ files: [URL]) {
        selection.invalidFile = !kind.accepts(files)
        if !selection.invalidFile { url = files.first }
    }

    private func choose() {
        guard selection.picker == nil, !controller.controlsLocked, let window = selection.anchor?.window,
              window.attachedSheet == nil else { return }
        let form = controller.form
        let radio = controller.selectedRadio
        let panel = NSOpenPanel()
        panel.title = "Choose \(kind.rawValue)"
        panel.prompt = "Choose"
        panel.allowedContentTypes = kind.types
        selection.picker = panel
        panel.beginSheetModal(for: window) { response in
            guard selection.picker === panel else { return }
            selection.picker = nil
            guard response == .OK, selection.anchor?.window === window,
                  controller.form == form, controller.selectedRadio == radio,
                  !controller.controlsLocked else { return }
            select(panel.urls)
        }
    }
}
