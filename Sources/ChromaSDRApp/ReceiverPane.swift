import AppKit
import ChromaSDRCore
import ChromaSDRFeatures
import Combine
import SwiftUI

struct SpectrumContent<Content: View>: View {
    @ObservedObject var display: SpectrumDisplay
    @ViewBuilder var content: (SpectrumDisplay) -> Content
    var body: some View { content(display) }
}

extension DeviceDescriptor {
    func receiverTitle(in devices: [DeviceDescriptor]) -> String {
        let model: String
        switch transport {
        case .simulator, .remote, .soapy: return name
        case .rtlSDR: model = "RTL-SDR"
        case .pluto: model = "PlutoSDR"
        }
        let peers = devices.filter { $0.transport == transport }
        guard peers.count > 1, let index = peers.firstIndex(where: { $0.id == id }) else { return model }
        if let suffix = serialNumber?.suffix(5), !suffix.isEmpty,
           peers.allSatisfy({ $0.id == id || $0.serialNumber?.suffix(5) != suffix }) {
            return "\(model) · \(suffix)"
        }
        return "\(model) \(index + 1)"
    }
}

private struct ReceiverDisclosure<Content: View>: View {
    let title: LocalizedStringKey
    let accessibility: LocalizedStringKey
    let content: () -> Content
    private final class DisclosureState: ObservableObject { @Published var expanded = false }
    @StateObject private var state = DisclosureState()

    var body: some View {
        DisclosureGroup(isExpanded: $state.expanded) {
            if state.expanded { content() }
        } label: {
            Text(title).accessibilityLabel(accessibility)
        }
        .font(.caption.weight(.semibold))
        .controlSize(.small)
    }
}

package struct ReceiverPane: View {
    @ObservedObject var session: ReceiverSession
    @ObservedObject var workspace: ReceiverWorkspace
    @StateObject private var viewState = PaneViewState()
    let connectRemote: (() -> Void)?
    let browseRecordings: (() -> Void)?
    let showTransmitter: (() -> Void)?
    let openWAV: (URL) -> Void

    package init(session: ReceiverSession, workspace: ReceiverWorkspace,
                 connectRemote: (() -> Void)? = nil, browseRecordings: (() -> Void)? = nil,
                 showTransmitter: (() -> Void)? = nil, openWAV: @escaping (URL) -> Void) {
        self.session = session
        self.workspace = workspace
        self.connectRemote = connectRemote
        self.browseRecordings = browseRecordings
        self.showTransmitter = showTransmitter
        self.openWAV = openWAV
    }

    package var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 664
            let height = geometry.size.height
            ScrollViewReader { reader in
                ScrollView {
                    VStack(spacing: 8) {
                        paneHeader(compact: geometry.size.width < 480)
                        if let error = session.errorMessage { errorBanner(error) }
                        if session.selectedDevice?.supportsReceive != true {
                            emptyReceiver
                        } else {
                            tuningBar(compact: compact, narrow: geometry.size.width < 424)
                            FeaturePacks.shared.channelStatus?(session)
                            FeaturePacks.shared.satelliteStatus?(session)
                            switch viewState.tool {
                            case .analysis: sensingSettings
                            case .processing: processingSettings(compact: compact)
                            case nil: EmptyView()
                            }
                            ReceiverSpectrum(session: session, workspace: workspace)
                                .frame(height: height < 540 || compact ? 160 : min(480, max(250, height * 0.40)))
                            if session.sstvSelected { sstvPanel }
                            recordingBar(compact: compact, width: geometry.size.width)
                            if viewState.hasScanned || session.isScanning || !session.scanSignals.isEmpty { scanPanel }
                            controlRail(width: geometry.size.width)
                        }
                    }
                    .padding(geometry.size.width < 520 ? 8 : 16)
                    .id("receiverHeader")
                }
                .onChange(of: viewState.decoderJump) { _, _ in
                    reader.scrollTo("decoders", anchor: .top)
                }
                .onChange(of: viewState.tool) { _, _ in
                    if let dial = viewState.dial, dial.visibleRect.contains(dial.bounds) { return }
                    reader.scrollTo("receiverHeader", anchor: .top)
                }
                .onChange(of: session.sstvSelected) { _, selected in
                    if selected { reader.scrollTo("receiverHeader", anchor: .top) }
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $viewState.showHistory) { FeaturePacks.shared.history?(session) }
        .onChange(of: paneActive) { _, active in
            if !active { viewState.dial?.endEntry() }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { workspace.activate(session) })
        .onAppear {
            viewState.center = ReceiverFrequencyEntry(session.configuration.centerFrequency)
            viewState.channel = ReceiverFrequencyEntry(session.selectedVFOSlice?.centerFrequencyHz ?? session.configuration.centerFrequency)
        }
        .task { await session.monitorAudioOutputDevices() }
        .onChange(of: session.selectedDeviceID) { _, _ in
            viewState.center = ReceiverFrequencyEntry(session.configuration.centerFrequency)
            viewState.showVFO = false
            viewState.hasScanned = false
            if session.sstvSelected { Task { await session.setSSTVMode(false) } }
        }
        .onChange(of: session.selectedVFOSlice) { old, slice in
            if session.sstvSelected, slice?.mode != .fm || slice?.centerFrequencyHz != session.configuration.centerFrequency {
                Task { await session.setSSTVMode(false) }
            }
            if old?.id != slice?.id || old?.centerFrequencyHz != slice?.centerFrequencyHz {
                viewState.channel = ReceiverFrequencyEntry(slice?.centerFrequencyHz ?? session.configuration.centerFrequency)
            }
        }
        .onChange(of: session.configuration.centerFrequency) { _, value in
            viewState.center = ReceiverFrequencyEntry(value)
            session.spectrumGridDidChange()
            session.clearWaterfallHistory()
        }
        .onChange(of: session.configuration.sampleRate) { _, _ in
            session.spectrumGridDidChange()
            session.clearWaterfallHistory()
            session.updateConfiguration()
        }
        .onChange(of: session.configuration.fftSize) { _, _ in
            session.clearWaterfallHistory()
            session.updateConfiguration()
        }
        .onChange(of: session.configuration.gainDB) { _, _ in session.updateConfiguration() }
        .onChange(of: session.audioDSPConfiguration) { _, _ in session.updateAudioDSPConfiguration() }
        .onChange(of: session.iqCorrectionConfiguration) { _, _ in session.updateIQCorrectionConfiguration() }
        .onChange(of: session.nfmConfiguration) { _, _ in session.updateNFMConfiguration() }
        .onChange(of: session.spectrumAnalyzerConfiguration) { _, _ in
            session.clearWaterfallHistory()
            session.updateSpectrumConfiguration()
        }
        .onChange(of: session.volume) { _, _ in session.updateAudio() }
        .onReceive(NotificationCenter.default.publisher(for: .focusActiveFrequency)) { request in
            guard paneActive, let dial = viewState.dial, let window = dial.window, window.attachedSheet == nil else { return }
            // A device picker may still own key focus when the Receiver menu sends its command.
            if let target = request.object as? ReceiverSession {
                guard target === session else { return }
            } else {
                guard (NSApp.keyWindow ?? NSApp.mainWindow) === window else { return }
            }
            dial.selectDial()
        }
        .onReceive(NotificationCenter.default.publisher(for: .bookmarkActiveFrequency)) { _ in
            if workspace.activeSessionID == session.id { session.saveBookmark() }
        }
    }

    private var controlsLocked: Bool { session.isScanning || session.isApplyingConfiguration }
    private var tuningLocked: Bool {
        session.isScanning || session.phase == .connecting || session.isApplyingScriptCommands
            || session.isDuplexOpen || session.isOpeningDuplex || workspace.closingSessionIDs.contains(session.id)
    }

    private var paneActive: Bool { workspace.activeSessionID == session.id }

    private var emptyReceiver: some View {
        let txOnly = session.selectedDevice?.supportsReceive == false
        let hasReceivers = workspace.devices.contains(where: \.supportsReceive)
        return VStack(spacing: 12) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 32)).foregroundStyle(.secondary)
            Text(hasReceivers ? "Choose a Receiver" : "No Receiver Found").font(.headline)
            Text(txOnly ? "The selected radio has TX channels only. Choose Transmitter to use it or connect a receiver."
                 : hasReceivers ? "Choose an unused receiver or connect a remote radio. Choose Transmitter to share a receiver with a duplex monitor."
                 : "Connect a radio and refresh the device list, or use a remote receiver.")
                .multilineTextAlignment(.center)
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Refresh Devices") { Task { await workspace.refreshDevices() } }
                .help("Refresh devices (⌘R)")
                .recordingControl("refreshReceivers")
            if let connectRemote {
                Button("Connect Radio…", action: connectRemote).recordingControl("connectRemote")
            }
            if let browseRecordings {
                Button("Recordings", action: browseRecordings).recordingControl("browseRecordings")
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity)
    }

    private func paneHeader(compact: Bool) -> some View {
        HStack(spacing: 8) {
            Picker("Receiver", selection: Binding(
                get: { session.selectedDeviceID ?? "" },
                set: { _ = workspace.selectDevice($0, for: session) }
            )) {
                if session.selectedDeviceID == nil { Text("Select a radio…").tag("").disabled(true) }
                ForEach(workspace.devices.filter { $0.supportsReceive || $0.id == session.selectedDeviceID }) { device in
                    Label(device.receiverTitle(in: workspace.devices), systemImage: "antenna.radiowaves.left.and.right")
                        .tag(device.id)
                        .help(device.name)
                }
            }
            .labelsHidden()
            .frame(minWidth: 80, maxWidth: .infinity)
            .accessibilityLabel("Receiver for pane \(workspace.paneNumber(for: session.id) ?? 1)")
            .help(session.selectedDevice?.name ?? "Select a receiver")
            FeaturePacks.shared.satellite?(session, workspace, compact)
            if session.phase == .connecting {
                ProgressView().controlSize(.small)
            }
            Button {
                workspace.activate(session)
                if session.isActive { session.stop() } else { workspace.start(session) }
            } label: {
                Label(session.isActive ? "Stop" : "Start", systemImage: session.isActive ? "stop.fill" : "play.fill")
                    .frame(minWidth: 58)
            }
            .buttonStyle(.borderedProminent)
            .tint(session.isActive ? Color(nsColor: .systemRed) : .accentColor)
            .disabled(session.isScanning || session.phase == .connecting || session.selectedDevice?.supportsReceive != true)
            .help(session.isActive ? "Stop receiver (Space)" : "Start receiver (Space)")
            .recordingControl(session.isActive ? "stopReceiver" : "startReceiver")
        }
    }

    private var modePicker: some View {
        Picker("Mode", selection: Binding<DemodulationMode?>(
            get: { session.sstvSelected ? nil : (session.selectedVFOSlice?.mode ?? session.configuration.demodulationMode) },
            set: { mode in
                workspace.activate(session)
                Task {
                    await session.setSSTVMode(mode == nil)
                    if let mode { workspace.setVFOMode(mode, in: session) }
                }
            }
        )) {
            ForEach(DemodulationMode.allCases) { mode in
                Text(mode.title).tag(Optional(mode)).help(mode.help)
            }
            Divider()
            Text("SSTV").tag(DemodulationMode?.none).help("Decode Robot 36 or PD120 on the selected channel")
        }
        .accessibilityLabel("Mode")
        .frame(width: 110)
        .help("Choose the selected VFO’s mode. SSTV centers a single channel for Robot 36 or PD120.")
        .disabled(controlsLocked || session.phase == .connecting || session.selectedDevice == nil)
        .recordingControl("receiverMode")
    }

    private var weakFM: some View {
        Toggle("Weak FM", isOn: $session.audioDSPConfiguration.weakFM)
            .help("Use a narrower FM channel and mono audio for weak voices. Turn off for full stereo.")
            .recordingControl("weakFM")
    }

    private func monitorControls(narrow: Bool) -> some View {
        HStack(spacing: 8) {
            Toggle(isOn: Binding(
                get: { session.audioEnabled },
                set: { enabled in
                    workspace.activate(session)
                    workspace.setAudioEnabled(enabled, for: session)
                }
            )) {
                Label("Audio", systemImage: session.isMonitoringAudio ? "speaker.wave.2.fill"
                      : session.audioEnabled ? "speaker.fill" : "speaker.slash.fill")
            }
            .toggleStyle(.button)
            .fixedSize()
            .recordingControl("monitorAudio")
            .help("Listen to this VFO and mute other panes. Changing pane focus keeps the same speaker source.")
            if !narrow { volumeSlider.frame(minWidth: 60, idealWidth: 100, maxWidth: 128) }
        }
        .disabled(session.configuration.demodulationMode == .raw || session.isScanning)
    }

    private var volumeSlider: some View {
        Slider(value: $session.volume, in: 0...1)
            .accessibilityLabel("Speaker volume")
    }

    private func tuningBar(compact: Bool, narrow: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: narrow ? 4 : 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("RECEIVER CENTER").font(.caption2.weight(.semibold)).foregroundStyle(.secondary).fixedSize()
                    HStack(alignment: .firstTextBaseline, spacing: narrow ? 4 : 6) {
                        DialField(state: viewState, fontSize: narrow ? 16 : 24,
                                  isActive: { paneActive }, step: stepFrequency, submit: commitFrequency) {
                            viewState.center = ReceiverFrequencyEntry(session.configuration.centerFrequency)
                        }
                        .frame(width: narrow ? 116 : 170)
                        .accessibilityLabel("Center frequency in MHz")
                        .help("Tune the receiver center and move all VFOs. Enter MHz or include units (⌘F).")
                        .recordingControl("dial")
                        Text("MHz").font(narrow ? .caption : .callout).foregroundStyle(.secondary).fixedSize()
                        Button(action: commitFrequency) { Image(systemName: "return") }
                            .buttonStyle(.borderless)
                            .help("Apply frequency")
                            .accessibilityLabel("Apply frequency")
                            .recordingControl("applyFrequency")
                    }
                    stepPicker
                }
                .fixedSize()
                .disabled(tuningLocked)
                VStack(spacing: 0) {
                    stepButton(up: true, coarse: true)
                    stepButton(up: true)
                    stepButton(up: false)
                    stepButton(up: false, coarse: true)
                }
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                .disabled(tuningLocked)
                if compact {
                    VStack(spacing: 6) {
                        toolButtons(narrow: narrow)
                    }
                    Spacer(minLength: 0)
                } else {
                    Divider().frame(height: 64).padding(.horizontal, 4)
                    VStack(alignment: .leading, spacing: 12) {
                        modeAndAudio(compact: false, narrow: false)
                        HStack(spacing: 8) {
                            toolButtons(narrow: false)
                            decodersButton(iconOnly: false)
                        }
                        .controlSize(.small)
                    }
                }
            }
            if let issue = viewState.center.issue {
                Label(issue, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.red)
            } else if let warning = session.rfTuningWarning {
                Label(warning, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if compact { modeAndAudio(compact: true, narrow: narrow) }
        }
    }

    private func modeAndAudio(compact: Bool, narrow: Bool) -> some View {
        HStack(spacing: narrow ? 4 : 8) {
            modePicker
            if session.configuration.demodulationMode == .wfm {
                weakFM.fixedSize()
                if !compact, session.phase == .receiving {
                    SpectrumContent(display: session.display) { _ in
                        Text(session.rdsState?.programmeService ?? wfmSummary)
                            .lineLimit(1).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .help(wfmStatusHelp)
                    }
                }
            }
            if compact { decodersButton(iconOnly: true) }
            Spacer(minLength: 0)
            monitorControls(narrow: narrow)
        }
        .controlSize(.small)
    }

    private func decodersButton(iconOnly: Bool) -> some View {
        Button {
            viewState.inspectorOpen = true
            viewState.decoderJump += 1
        } label: {
            if iconOnly {
                Image(systemName: "text.viewfinder")
            } else {
                Label("Decoders", systemImage: "text.viewfinder")
            }
        }
        .accessibilityLabel("Show decoders")
        .help(FeaturePacks.shared.traffic == nil
              ? "SSTV, AX.25 / APRS, POCSAG, Morse and DTMF"
              : "ADS-B, UAT, AIS, VHF airband, SSTV, AX.25 / APRS, POCSAG, Morse and DTMF")
        .recordingControl("showDecoders")
    }

    @ViewBuilder
    private func toolButtons(narrow: Bool) -> some View {
        ForEach(SignalTool.allCases.filter { $0 != .analysis || FeaturePacks.shared.analysis != nil }, id: \.self) { tool in
            Toggle(isOn: Binding(
                get: { viewState.tool == tool },
                set: { enabled in
                    workspace.activate(session)
                    viewState.tool = enabled ? tool : nil
                }
            )) {
                HStack(spacing: 4) {
                    if !narrow { Image(systemName: tool == .analysis ? "chart.xyaxis.line" : "slider.horizontal.3") }
                    Text(tool.rawValue)
                }
                .frame(minWidth: narrow ? 64 : 88)
            }
            .toggleStyle(.button)
            .controlSize(.small)
            .fixedSize()
            .help(tool == .analysis
                  ? "RF sensing, signal metrics, reference traces and Activity Atlas (⌃⌘A)"
                  : "Audio filters, noise reduction, gain and I/Q correction (⌃⌘P)")
            .keyboardShortcut(paneActive ? KeyboardShortcut(tool == .analysis ? "a" : "p", modifiers: [.control, .command]) : nil)
            .recordingControl("show" + tool.rawValue)
        }
    }

    private var stepPicker: some View {
        Picker("Step", selection: $session.tuningStepHz) {
            Text("Auto · \(stepLabel(session.automaticStepHz))").tag(Double?.none)
            ForEach([10.0, 100, 500, 1_000, 5_000, 6_250, AirbandSpacing.narrow.stepHz, 10_000, 12_500, 25_000, 50_000, 100_000, 200_000, 1_000_000], id: \.self) { step in
                Text(stepLabel(step)).tag(Optional(step))
            }
        }
        .frame(width: 164)
        .controlSize(.small)
        .accessibilityLabel("Tuning step")
        .help("Auto selects a step by band. Use the arrow keys for one step or hold Shift for ten.")
        .recordingControl("stepPicker")
    }

    private func stepLabel(_ hz: Double) -> String {
        if hz == AirbandSpacing.narrow.stepHz { return AirbandSpacing.narrow.rawValue }
        if hz >= 1_000_000 { return String(format: "%g MHz", hz / 1_000_000) }
        if hz >= 1_000 { return String(format: "%g kHz", hz / 1_000) }
        return String(format: "%g Hz", hz)
    }

    private func stepFrequency(up: Bool, coarse: Bool) {
        guard !tuningLocked, let receiver = session.selectedDevice else { return }
        workspace.activate(session)
        viewState.dial?.endEntry()
        let step = session.stepSizeHz * (coarse ? 10 : 1)
        let target = session.configuration.centerFrequency + (up ? step : -step)
        if viewState.center.validate(target, rangeHz: receiver.tuningLimitsHz) {
            workspace.tune(session, to: target)
        }
    }

    private func stepButton(up: Bool, coarse: Bool = false) -> some View {
        let step = session.stepSizeHz * (coarse ? 10 : 1)
        let action = "\(coarse ? "Tune ten steps" : "Step frequency") \(up ? "up" : "down")"
        let keys = up ? "↑ or →" : "↓ or ←"
        return Button {
            stepFrequency(up: up, coarse: coarse)
        } label: {
            Image(systemName: (up ? "chevron.up" : "chevron.down") + (coarse ? ".2" : ""))
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 28, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .buttonRepeatBehavior(.enabled)
        .accessibilityLabel(action)
        .help("\(action) by \(stepLabel(step)) (\(coarse ? "Shift + " : "")\(keys))")
        .recordingControl((coarse ? "coarseStep" : "step") + (up ? "Up" : "Down"))
    }

    private var bookmarkMenu: some View {
        Menu {
            Button("Save Current Frequency") { session.saveBookmark() }
            if !session.bookmarks.isEmpty { Divider() }
            ForEach(session.bookmarks) { bookmark in
                Button(bookmark.name) { session.recallBookmark(bookmark) }
            }
        } label: {
            Label("Bookmarks", systemImage: "bookmark").labelStyle(.iconOnly)
        }
        .fixedSize()
        .help("Save or recall a frequency")
    }

    private var vfoButton: some View {
        Button {
            viewState.channel = ReceiverFrequencyEntry(session.selectedVFOSlice?.centerFrequencyHz ?? session.configuration.centerFrequency)
            viewState.showVFO.toggle()
        } label: {
            HStack(spacing: 4) {
                Text("VFO \(session.selectedVFONumber)")
                if let slice = session.selectedVFOSlice, slice.centerFrequencyHz != session.configuration.centerFrequency {
                    Text(formatHz(slice.centerFrequencyHz)).monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.down").font(.caption2)
            }
            .lineLimit(1)
        }
        .disabled(controlsLocked)
        .help("Tune, add or select an independent channel in the current span")
        .accessibilityLabel("Configure VFO \(session.selectedVFONumber)")
        .popover(isPresented: $viewState.showVFO) { vfoPanel }
    }

    private var vfoPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("VFO channels").font(.headline)
            HStack(spacing: 8) {
                Picker("Selected VFO slice", selection: Binding(
                    get: { session.selectedVFOSlice?.id },
                    set: { if let id = $0 { workspace.selectVFOSlice(id: id, in: session) } }
                )) {
                    ForEach(Array((session.vfoSet?.slices ?? []).enumerated()), id: \.element.id) { index, slice in
                        Text("VFO \(index + 1) · \(formatHz(slice.centerFrequencyHz)) · \(slice.mode.title)").tag(Optional(slice.id))
                    }
                }
                .labelsHidden()
                .accessibilityLabel("Selected VFO slice")
                Button { workspace.addVFOSlice(to: session) } label: { Image(systemName: "plus") }
                    .accessibilityLabel("Add VFO slice")
                    .help("Add a second VFO to this receiver")
                    .disabled(session.isMultiSlice || session.sstvSelected
                              || session.isDuplexOpen || session.isOpeningDuplex)
                Button {
                    if let id = session.selectedVFOSlice?.id { workspace.removeVFOSlice(id: id, from: session) }
                } label: { Image(systemName: "minus") }
                    .accessibilityLabel("Remove selected VFO slice")
                    .disabled(!session.isMultiSlice)
            }
            HStack {
                TextField("Selected VFO frequency", text: $viewState.channel.text)
                    .monospacedDigit()
                    .onSubmit(commitVFOFrequency)
                    .accessibilityLabel("Selected VFO frequency in MHz")
                Text("MHz").foregroundStyle(.secondary)
                Button("Tune VFO", action: commitVFOFrequency)
            }
            if let issue = viewState.channel.issue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            Button("Match receiver center") {
                viewState.channel = ReceiverFrequencyEntry(session.configuration.centerFrequency)
                workspace.tuneVFO(session, to: session.configuration.centerFrequency)
            }
            .disabled(session.selectedVFOSlice?.centerFrequencyHz == session.configuration.centerFrequency)
            Text("The selected channel feeds audio and WAV. Tuning it leaves the receiver center at \(formatHz(session.configuration.centerFrequency)).")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 348)
    }

    private func controlRail(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Button { viewState.inspectorOpen.toggle() } label: {
                    Image(systemName: viewState.inspectorOpen ? "chevron.down" : "chevron.right")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(viewState.inspectorOpen ? "Hide settings" : "Show settings")
                .recordingControl("toggleInspector")
                Text("SETTINGS")
                Spacer(minLength: 0)
                vfoButton
                bookmarkMenu
            }
            .font(.caption.weight(.semibold))
            .controlSize(.small)
            if viewState.inspectorOpen {
                if viewState.tool != .processing { dspErrorBanner }
                audioFailureBanner
                audioOutputDeviceBanner
                radioSettings.disabled(controlsLocked)
                receiverDisclosure("Audio Output", accessibility: "Audio settings") {
                    audioSettings(narrow: width < 424).disabled(controlsLocked)
                }
                Divider()
                decoderSettings.disabled(controlsLocked).id("decoders")
                Divider()
                udpAudioDisclosure
                rigctlDisclosure
            }
        }
        .padding(width < 420 ? 8 : 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary, lineWidth: 0.5) }
        .onChange(of: session.isScanning) { _, scanning in
            if scanning { showScanResults() }
        }
    }

    private func showScanResults() {
        viewState.hasScanned = true
    }

    private func rfInputControl(_ descriptor: DeviceDescriptor) -> some View {
        control(title: "RF input", symbol: "antenna.radiowaves.left.and.right") {
            HStack(spacing: 6) {
                if !descriptor.receiveInputs.isEmpty {
                    Picker("RF input", selection: Binding(
                        get: { session.configuration.rfInputID },
                        set: { input in
                            session.configuration.rfInputID = input
                            session.clearWaterfallHistory()
                            session.updateConfiguration()
                        }
                    )) {
                        Text("Driver default").tag(nil as String?)
                        ForEach(descriptor.receiveInputs) { path in Text(path.name).tag(Optional(path.id)) }
                    }
                    .labelsHidden()
                    .accessibilityLabel("RF input")
                    .help(descriptor.transport == .rtlSDR
                          ? "Auto I or Q uses the selected direct input below the ADC clock, then the tuner. Use a wired input."
                          : "Select an antenna reported by the driver.")
                    .disabled(tuningLocked || controlsLocked)
                }
                if session.phase == .receiving && !session.isDuplexOpen {
                    Button { Task { await session.refreshRFInput() } } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless).accessibilityLabel("Read RF input")
                        .help("Read the current input from the device.")
                }
            }
            if let input = session.activeRFInput {
                Text(input.summary).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var radioSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            if session.configuration.demodulationMode == .wfm {
                wfmDisclosure
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 148), spacing: 16)], alignment: .leading, spacing: 12) {
                control(title: "Sample rate", symbol: "clock") {
                    Picker("Sample rate", selection: $session.configuration.sampleRate) {
                        ForEach(session.selectedDevice?.sampleRates.sorted() ?? [2_048_000], id: \.self) { rate in
                            Text(formatHz(rate)).tag(rate)
                        }
                    }
                    .labelsHidden()
                    .accessibilityLabel("Sample rate")
                }
                if let device = session.selectedDevice, device.transport != .simulator {
                    rfInputControl(device)
                    RTLOscillatorButton(session: session, workspace: workspace, showTransmitter: showTransmitter)
                }
                if session.selectedDevice?.transport == .rtlSDR, let input = session.activeRFInput, ["i", "q"].contains(input.id) {
                    Text("Direct sampling bypasses tuner gain.").font(.caption).foregroundStyle(.secondary)
                } else if let range = session.selectedDevice?.gainRange {
                    control(title: "RF gain", symbol: "antenna.radiowaves.left.and.right") {
                        Picker("Gain mode", selection: Binding(
                            get: { session.configuration.gainDB == nil },
                            set: { session.configuration.gainDB = $0 ? nil : min(max(0, range.lowerBound), range.upperBound) }
                        )) {
                            Text(session.selectedDevice?.supportsAGC == false ? "Default" : "AGC").tag(true)
                            Text("Manual").tag(false)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .accessibilityLabel("Gain mode")
                    }
                    if let gain = session.configuration.gainDB {
                        control(title: "Manual gain (dB)", symbol: "slider.horizontal.3") {
                            ReceiverLevelControl("Manual RF gain in dB", value: Binding(
                                get: { session.configuration.gainDB ?? gain },
                                set: { session.configuration.gainDB = $0 }
                            ), range: range)
                            if session.phase == .receiving, session.selectedDevice?.transport != .remote {
                                let actual = session.controlTelemetry.readback?.gainDB
                                Text(actual.map { String(format: "Readback %.1f dB", $0) } ?? "Readback —")
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                let squelch = session.selectedVFOSlice?.squelchDBFS ?? session.configuration.squelchDBFS
                control(title: "Squelch · \(String(format: "%.0f dBFS", squelch))", symbol: "speaker.slash") {
                    Slider(value: Binding(
                        get: { session.selectedVFOSlice?.squelchDBFS ?? session.configuration.squelchDBFS },
                        set: { workspace.setVFOSquelch($0, in: session) }
                    ), in: -110...0, step: 1)
                    .accessibilityLabel("Selected VFO squelch in dBFS")
                }
                if let device = session.selectedDevice, device.transport != .simulator {
                    control(title: "LO trim (ppm)", symbol: "dial.low") {
                        ReceiverLevelControl("LO trim in ppm", value: Binding(
                            get: { session.configuration.correctionPPM },
                            set: { if session.selectedDeviceID == device.id { session.setCorrection($0) } }
                        ), range: -200...200, kind: .loTrim)
                        .id(device.id)
                    }
                }
                spectrumSettings
            }
            .controlSize(.small)
            if session.configuration.demodulationMode == .fm { nfmDisclosure }
            if session.supportsBiasTee { biasTeeDisclosure }
        }
    }

    @ViewBuilder
    private var spectrumSettings: some View {
        control(title: "FFT size", symbol: "square.grid.3x3") {
            Picker("Spectrum FFT size", selection: $session.configuration.fftSize) {
                ForEach([512, 1_024, 2_048, 4_096, 8_192, 16_384], id: \.self) { size in
                    Text("\(size) bins").tag(size)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .accessibilityLabel("Spectrum FFT size")
        }
        control(title: "Window", symbol: "macwindow") {
            Picker("Spectrum window", selection: $session.spectrumAnalyzerConfiguration.window) {
                ForEach(SpectrumWindow.allCases) { window in Text(window.title).tag(window) }
            }
            .labelsHidden()
            .controlSize(.small)
            .accessibilityLabel("Spectrum window")
        }
        control(title: "Averaging", symbol: "waveform.path") {
            Stepper(
                value: $session.spectrumAnalyzerConfiguration.averagingCount,
                in: 1...256,
                step: 1
            ) {
                Text("\(session.spectrumAnalyzerConfiguration.averagingCount) frames")
                    .monospacedDigit()
            }
            .controlSize(.small)
            .accessibilityLabel("Spectrum averaging count")
        }
        control(title: "Detector", symbol: "scope") {
            Picker("Spectrum detector", selection: $session.spectrumAnalyzerConfiguration.detector) {
                ForEach(SpectrumDetectorMode.allCases) { mode in Text(mode.title).tag(mode) }
            }
            .labelsHidden()
            .controlSize(.small)
            .accessibilityLabel("Spectrum detector")
        }
    }

    private func audioSettings(narrow: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 144), spacing: 16)], alignment: .leading, spacing: 12) {
                control(title: "Output device", symbol: "headphones") {
                    Picker("Output device", selection: Binding(
                        get: { session.outputDeviceID ?? AudioDeviceID(0) },
                        set: { session.selectOutputDevice($0 == 0 ? nil : $0) }
                    )) {
                        Text("System Default").tag(AudioDeviceID(0))
                        ForEach(session.outputDevices) { device in
                            Text(device.name)
                                .tag(device.id)
                                .disabled(!device.isAlive)
                                .help("\(device.manufacturer) · \(formatHz(device.sampleRateHz)) · \(device.channelCount) channels")
                        }
                        if let id = session.outputDeviceID, !session.outputDevices.contains(where: { $0.id == id }) {
                            Text("Unavailable (#\(id))").tag(id)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .accessibilityLabel("Live audio output device")
                }
                control(title: "Speaker rate", symbol: "waveform") {
                    Picker("Output sample rate", selection: Binding(
                        get: { session.audioOutputRateHz },
                        set: { session.setAudioOutputSampleRate($0) }
                    )) {
                        ForEach(AudioOutput.supportedOutputSampleRatesHz, id: \.self) { rate in
                            Text(rate == 44_100 ? "44.1 kHz" : "\(Int(rate / 1_000)) kHz").tag(rate)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .controlSize(.small)
                    .accessibilityLabel("Audio output sample rate")
                    .help("Resample speaker output to this rate. Demodulation and WAV recording remain at 48 kHz.")
                }
            }
            if narrow {
                HStack {
                    Image(systemName: "speaker.fill")
                    volumeSlider
                    Image(systemName: "speaker.wave.2.fill")
                }
            }
            Text("Speaker output is resampled. Demodulation and WAV recording remain 48 kHz.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(session.audioOutputRateStatus)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityLabel("Audio output rate status: \(session.audioOutputRateStatus)")
            if let error = session.audioOutputRateError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Audio output rate error: \(error)")
            }
            HStack(spacing: 6) {
                Text(session.effectiveOutputDevice.map {
                    "\($0.name) · \(formatHz($0.sampleRateHz)) · \($0.channelCount) ch"
                } ?? "No output device")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Button { session.refreshAudioOutputDevices() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Refresh audio output devices")
            }
        }
    }

    private var sstvPanel: some View {
        SSTVPanel(snapshot: session.videoSnapshot ?? SSTVSnapshot(), waitingForStart: !session.decodingVideo) {
            Task { await session.setSSTVMode(false) }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
    }

    private var decoderSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("DECODERS", systemImage: "waveform").font(.caption.weight(.semibold))
                Spacer()
                Button(session.sstvSelected ? "Return to FM" : "SSTV · Auto") {
                    Task { await session.setSSTVMode(!session.sstvSelected) }
                }
                .help("Center a single VFO and decode Robot 36 or PD120. Press Start if reception is stopped.")
                .disabled(session.phase == .connecting || session.selectedDevice == nil)
                .controlSize(.small)
                .recordingControl("chooseSSTV")
            }
            if !session.sstvSelected, let snapshot = session.videoSnapshot, snapshot.frame != nil {
                SSTVPanel(snapshot: snapshot, lastImageOnly: true)
            }
            if let traffic = FeaturePacks.shared.traffic {
                receiverDisclosure("ADS-B · 1090 MHz", accessibility: "ADS-B aircraft decoder controls") {
                    traffic(session, workspace, .adsb)
                }
                receiverDisclosure("UAT · 978 MHz", accessibility: "UAT aircraft decoder controls") {
                    traffic(session, workspace, .uat)
                }
                receiverDisclosure("AIS · Maritime", accessibility: "AIS vessel decoder controls") {
                    traffic(session, workspace, .ais)
                }
                receiverDisclosure("VHF airband · AM", accessibility: "VHF airband controls") {
                    traffic(session, workspace, nil)
                }
            }
            if session.configuration.demodulationMode == .raw {
                Text("Choose an audio mode to use audio decoders.").font(.caption).foregroundStyle(.secondary)
            }
            packetDecoderDisclosure
            pocsagDisclosure
            morseDisclosure
            dtmfDisclosure
        }
    }

    private var sensingSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 16) {
                Button { viewState.showHistory = true } label: {
                    Label("Activity Atlas", systemImage: "clock.arrow.circlepath")
                }
                .recordingControl("activityAtlas")
                Toggle("Save History", isOn: $session.saveHistory)
                    .help("Save one spectrum per second while receiving. Retain the latest 180 traces across panes.")
                    .recordingControl("saveHistory")
            }
            .controlSize(.small)
            FeaturePacks.shared.analysis?(session)
            motionClipDisclosure
        }
    }

    private func processingSettings(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            dspErrorBanner
            HStack(alignment: .top, spacing: compact ? 8 : 16) {
                audioProcessing
                    .frame(maxWidth: .infinity, alignment: .leading)
                iqCorrection
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .controlSize(.small)
            .toggleStyle(.checkbox)
            .disabled(controlsLocked)
        }
        .padding(compact ? 8 : 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
    }

    private func control<Content: View>(title: String, symbol: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title.uppercased(), systemImage: symbol).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }

    private func receiverDisclosure<Content: View>(_ title: LocalizedStringKey, accessibility: LocalizedStringKey,
                                                    @ViewBuilder content: @escaping () -> Content) -> some View {
        ReceiverDisclosure(title: title, accessibility: accessibility, content: content)
    }

    private var nfmDisclosure: some View {
        receiverDisclosure("NFM · CTCSS / DCS", accessibility: "NFM configuration controls") {
            VStack(alignment: .leading, spacing: 8) {
                processingSlider(
                    title: "Deviation",
                    value: $session.nfmConfiguration.deviationHz,
                    range: 100...25_000,
                    step: 100,
                    valueText: formatHz(session.nfmConfiguration.deviationHz),
                    accessibilityLabel: "NFM deviation in hertz"
                )
                Picker("De-emphasis", selection: $session.nfmConfiguration.deEmphasis) {
                    ForEach(NFMDeEmphasis.allCases, id: \.self) { mode in
                        Text(mode == .microseconds50 ? "50 µs" : "75 µs").tag(mode)
                    }
                }
                .accessibilityLabel("NFM de-emphasis")
                Picker("Squelch", selection: nfmSquelchChoice) {
                    Text("Off · detect only").tag(NFMSquelchChoice.off)
                    Text("CTCSS").tag(NFMSquelchChoice.ctcss)
                    Text("DCS").tag(NFMSquelchChoice.dcs)
                }
                .accessibilityLabel("NFM squelch mode")
                switch session.nfmConfiguration.squelch {
                case .ctcss:
                    Picker("CTCSS frequency", selection: Binding(
                        get: { session.nfmCTCSSFrequencyHz },
                        set: { session.nfmConfiguration.squelch = .ctcss(frequencyHz: $0) }
                    )) {
                        ForEach(NFMStandard.ctcssFrequenciesHz, id: \.self) { frequency in
                            Text(String(format: "%.1f Hz", frequency)).tag(frequency)
                        }
                    }
                    .accessibilityLabel("CTCSS squelch frequency")
                case .dcs:
                    Picker("DCS code", selection: Binding(
                        get: { session.nfmDCSCode },
                        set: { session.nfmConfiguration.squelch = .dcs(code: $0, inverted: session.nfmDCSInverted) }
                    )) {
                        ForEach(NFMStandard.dcsCodes, id: \.self) { code in
                            Text(String(format: "D%03d", code)).tag(code)
                        }
                    }
                    .accessibilityLabel("DCS squelch code")
                    Toggle("Inverted", isOn: Binding(
                        get: { session.nfmDCSInverted },
                        set: { session.nfmConfiguration.squelch = .dcs(code: session.nfmDCSCode, inverted: $0) }
                    ))
                    .toggleStyle(.switch)
                    .accessibilityLabel("Invert DCS squelch")
                case nil:
                    EmptyView()
                }
                SpectrumContent(display: session.display) { _ in
                    Text(session.nfmStateDescription)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 6)
        }
    }

    private var nfmSquelchChoice: Binding<NFMSquelchChoice> {
        Binding(
            get: {
                switch session.nfmConfiguration.squelch {
                case .ctcss: .ctcss
                case .dcs: .dcs
                case nil: .off
                }
            },
            set: { choice in
                switch choice {
                case .off: session.nfmConfiguration.squelch = nil
                case .ctcss:
                    session.nfmConfiguration.squelch = .ctcss(frequencyHz: session.nfmCTCSSFrequencyHz)
                case .dcs:
                    session.nfmConfiguration.squelch = .dcs(code: session.nfmDCSCode, inverted: session.nfmDCSInverted)
                }
            }
        )
    }

    private var wfmDisclosure: some View {
        receiverDisclosure("WFM · Stereo / RDS", accessibility: "WFM stereo and RDS status") {
            SpectrumContent(display: session.display) { _ in
                VStack(alignment: .leading, spacing: 4) {
                    let stereo = Text(wfmStereoDescription).foregroundStyle(.secondary).help(wfmStatusHelp)
                    if let state = session.rdsState {
                        wfmLine(wfmValue("RDS", state.isSynchronized ? "Synchronized" : "Waiting for sync"), stereo)
                        let station = HStack(spacing: 16) {
                            wfmValue("PI", state.programmeIdentification.map { String(format: "%04X", $0) } ?? "—")
                            wfmValue("PTY", state.programmeTypeCode.map { String(format: "%02d", $0) } ?? "—")
                            wfmValue("PS", state.programmeService ?? "—")
                        }
                        wfmLine(station, wfmValue("Flags", "TA \(flagDescription(state.trafficAnnouncement)) · TP \(flagDescription(state.trafficProgramme)) · MS \(flagDescription(state.musicSpeech))"))
                        wfmValue("RT", state.radiotext ?? "—")
                        wfmLine(
                            wfmValue("Valid", "\(state.validGroups) groups · \(state.validBlocks) blocks"),
                            wfmValue("Errors", "Blocks \(state.blockErrors) · CRC \(state.crcErrors) · Offset \(state.offsetErrors) · Incomplete \(state.incompleteGroups) · Resync \(state.resynchronizations)")
                        )
                        if state.correctedGroups > 0 {
                            wfmValue("Repaired", "Groups \(state.correctedGroups) · Blocks \(state.correctedBlocks)")
                                .help("Included in the valid totals. A weak symbol was corrected and all four blocks passed their CRC checks.")
                        }
                        wfmValue("Update age", "Group \(ageDescription(state.updateAge.group)) · PI \(ageDescription(state.updateAge.programmeIdentification)) · PS \(ageDescription(state.updateAge.programmeService)) · RT \(ageDescription(state.updateAge.radiotext)) · Flags \(ageDescription(state.updateAge.flags))")
                    } else {
                        wfmLine(wfmValue("RDS", "No decoder data"), stereo)
                    }
                }
                .font(.caption.monospacedDigit())
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
                .accessibilityElement(children: .contain)
            }
        }
    }

    private func wfmLine(_ first: some View, _ second: some View) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 24) { first; second }.fixedSize()
            VStack(alignment: .leading, spacing: 4) { first; second }
        }
    }

    private func wfmValue(_ label: String, _ value: String) -> some View {
        Text("\(Text(label).fontWeight(.semibold))  \(value)")
            .accessibilityLabel("\(label), \(value)")
    }

    private var wfmSummary: String {
        if session.audioDSPConfiguration.weakFM {
            guard let contrast = session.wfmStereoStatus.pilotContrastDB else { return "Mono · 19 kHz —" }
            return String(format: "19 kHz peak %+.1f dB", contrast)
        }
        return session.wfmStereoStatus.isLocked ? "Stereo" : "Mono"
    }

    private var wfmStatusHelp: String {
        session.audioDSPConfiguration.weakFM
            ? "Peak near 19 kHz relative to nearby frequencies over two seconds. Noise alone can produce a peak around +5 dB."
            : "Stereo follows the FM pilot. Open WFM · Stereo / RDS for station details."
    }

    private var wfmStereoDescription: String {
        let status = session.wfmStereoStatus
        if session.audioDSPConfiguration.weakFM {
            return status.pilotContrastDB == nil ? wfmSummary : "Mono · \(wfmSummary)"
        }
        let mode = status.isLocked ? "Stereo" : (status.pilotPresent ? "Mono" : "No pilot")
        return "\(mode) · Blend \(Int((status.blend * 100).rounded()))% · Pilot \(Int((status.pilotLevel * 100).rounded()))%"
    }

    private func flagDescription(_ value: Bool?) -> String {
        value.map { $0 ? "Yes" : "No" } ?? "—"
    }

    private func ageDescription(_ seconds: Double?) -> String {
        guard let seconds else { return "—" }
        return String(format: "%.1f s", seconds)
    }

    private var audioProcessing: some View {
        control(title: "Audio Processing", symbol: "waveform") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("High-pass", isOn: highPassEnabled)
                    .accessibilityLabel("High-pass filter")
                    .recordingControl("highPass")
                if session.audioDSPConfiguration.highPassHz != nil {
                    processingSlider(
                        title: "High-pass cutoff",
                        value: highPassFrequency,
                        range: highPassRange,
                        step: 10,
                        valueText: formatHz(session.audioDSPConfiguration.highPassHz ?? 0),
                        accessibilityLabel: "High-pass cutoff in hertz"
                    )
                    .recordingControl("highPassCutoff")
                }

                Toggle("Low-pass", isOn: lowPassEnabled)
                    .accessibilityLabel("Low-pass filter")
                if session.audioDSPConfiguration.lowPassHz != nil {
                    processingSlider(
                        title: "Low-pass cutoff",
                        value: lowPassFrequency,
                        range: lowPassRange,
                        step: 10,
                        valueText: formatHz(session.audioDSPConfiguration.lowPassHz ?? 0),
                        accessibilityLabel: "Low-pass cutoff in hertz"
                    )
                }

                Toggle("Notch", isOn: notchEnabled)
                    .accessibilityLabel("Notch filter")
                if session.audioDSPConfiguration.notchHz != 0 {
                    processingSlider(
                        title: "Notch frequency",
                        value: notchFrequency,
                        range: 50...20_000,
                        step: 10,
                        valueText: formatHz(session.audioDSPConfiguration.notchHz),
                        accessibilityLabel: "Notch frequency in hertz"
                    )
                }

                Divider()
                Toggle("AGC", isOn: agcEnabled)
                    .accessibilityLabel("Audio automatic gain control")
                if session.audioDSPConfiguration.agc != nil {
                    processingSlider(
                        title: "AGC target",
                        value: agcTarget,
                        range: -60...0,
                        step: 1,
                        valueText: String(format: "%.0f dBFS", session.audioDSPConfiguration.agc?.targetDBFS ?? -18),
                        accessibilityLabel: "AGC target in dBFS"
                    )
                }

                Toggle("Impulse blanker", isOn: impulseBlankerEnabled)
                    .accessibilityLabel("Impulse noise blanker")
                if session.audioDSPConfiguration.impulseBlanker != nil {
                    processingSlider(
                        title: "Blanker threshold",
                        value: blankerThreshold,
                        range: -60...0,
                        step: 1,
                        valueText: String(format: "%.0f dBFS", session.audioDSPConfiguration.impulseBlanker?.thresholdDBFS ?? -3),
                        accessibilityLabel: "Impulse blanker threshold in dBFS"
                    )
                }

                Divider()
                HStack(spacing: 12) {
                    Toggle("Noise reduction", isOn: noiseReductionEnabled)
                        .accessibilityLabel("Audio noise reduction")
                        .recordingControl("noiseReduction")
                    if session.configuration.demodulationMode == .wfm {
                        Toggle("Music", isOn: musicReduction)
                            .disabled(!session.audioDSPConfiguration.weakFM || !noiseReductionEnabled.wrappedValue)
                            .help("With Weak FM and Noise reduction enabled, preserve more musical detail.")
                            .recordingControl("music")
                    }
                }
                if let controls = session.audioDSPConfiguration.noiseReduction {
                    processingSlider(
                        title: "Reduction",
                        value: noiseReductionBinding(\.reductionDB),
                        range: 0...24,
                        step: 1,
                        valueText: String(format: "%.0f dB", controls.reductionDB),
                        accessibilityLabel: "Noise reduction in decibels"
                    )
                    processingSlider(
                        title: "Noise floor",
                        value: noiseReductionBinding(\.noiseFloorDBFS),
                        range: -120...0,
                        step: 1,
                        valueText: String(format: "%.0f dBFS", controls.noiseFloorDBFS),
                        accessibilityLabel: "Noise floor in dBFS"
                    )
                    processingSlider(
                        title: "Adaptation",
                        value: noiseReductionBinding(\.adaptationSeconds),
                        range: 0.01...10,
                        step: 0.01,
                        valueText: String(format: "%.2f s", controls.adaptationSeconds),
                        accessibilityLabel: "Noise adaptation in seconds"
                    )
                    Text(musicReduction.wrappedValue
                         ? "Music adds 2,048 samples of latency (42.7 ms at 48 kHz)."
                         : "Noise reduction adds 512 samples of latency (10.7 ms at 48 kHz).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("Filters and AGC use the 48 kHz demodulated audio rate.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var udpAudioDisclosure: some View {
        receiverDisclosure("UDP Audio", accessibility: "UDP audio controls") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Enable", isOn: Binding(
                    get: { session.udpAudioEnabled },
                    set: { enabled in Task { await session.setUDPAudioEnabled(enabled) } }
                ))
                .toggleStyle(.switch)
                .accessibilityLabel("Enable UDP audio")
                .disabled((session.selectedVFOSlice?.mode ?? session.configuration.demodulationMode) == .raw)
                HStack(spacing: 8) {
                    TextField("Host", text: Binding(
                        get: { session.udpAudioHost },
                        set: { session.updateUDPAudioHost($0) }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("UDP audio host")
                    .onSubmit { Task { await session.applyUDPAudioDestination() } }
                    TextField("Port", text: Binding(
                        get: { session.udpAudioPortText },
                        set: { session.updateUDPAudioPortText($0) }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
                    .accessibilityLabel("UDP audio port")
                    .onSubmit { Task { await session.applyUDPAudioDestination() } }
                    Button("Apply") { Task { await session.applyUDPAudioDestination() } }
                        .controlSize(.small)
                }
                Text("48 kHz S16LE from the selected VFO · \(session.udpAudioChannelLayout == .stereo ? "Stereo" : "Mono") · not saved")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(session.udpAudioStatus)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("UDP audio status: \(session.udpAudioStatus)")
                if let error = session.udpAudioError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("UDP audio error: \(error)")
                }
                LabeledContent("Pending", value: "\(session.udpAudioPendingFrames) frames · \(session.udpAudioPendingBuffers) buffers · \(Int(session.udpAudioPendingMilliseconds.rounded())) ms")
                LabeledContent("Dropped", value: "\(session.udpAudioDroppedFrames) frames")
                LabeledContent("Sent", value: "\(session.udpAudioSentPackets) packets · \(session.udpAudioSentFrames) frames")
                LabeledContent("Errors", value: "\(session.udpAudioErrorCount) · \(session.udpAudioFailedPackets) failed packets")
            }
            .padding(.top, 6)
        }
    }

    private var rigctlDisclosure: some View {
        receiverDisclosure("rigctld · Receive Only", accessibility: "Receive-only rigctld controls") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Enable", isOn: Binding(
                    get: { session.rigctlEnabled || session.rigctlStarting },
                    set: { enabled in Task { await session.setRigctlEnabled(enabled) } }
                ))
                .toggleStyle(.switch)
                .accessibilityLabel("Enable receive-only rigctld server")
                HStack(spacing: 8) {
                    TextField("Port", text: Binding(
                        get: { session.rigctlPortText },
                        set: { session.updateRigctlPortText($0) }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
                    .accessibilityLabel("rigctld TCP port")
                    .onSubmit { Task { await session.applyRigctlPort() } }
                    Button("Apply") { Task { await session.applyRigctlPort() } }
                        .controlSize(.small)
                        .disabled(session.rigctlStarting)
                    if session.rigctlStarting { ProgressView().controlSize(.small) }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Label("Loopback only", systemImage: "lock.shield")
                        .font(.caption2.weight(.semibold))
                    Text("Binds only to 127.0.0.1. No authentication; any local client that connects can control this receiver.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                Text("Receive-only rigctld controls the selected VFO frequency, mode, VFOA/VFOB selection, and squelch. Transmit, PTT, and mode passband changes are rejected; get_mode reports the receiver sample rate.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(session.rigctlStatus)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("rigctld status: \(session.rigctlStatus)")
                if let port = session.rigctlPort {
                    LabeledContent("Bound address", value: "\(RigctlServer.loopbackHost):\(port)")
                        .font(.caption2)
                }
                LabeledContent("Clients", value: "\(session.rigctlClientCount) active")
                    .font(.caption2)
                    .accessibilityLabel("\(session.rigctlClientCount) active rigctld clients")
                if let error = session.rigctlError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("rigctld error: \(error)")
                }
            }
            .padding(.top, 6)
        }
    }

    private var packetDecoderDisclosure: some View {
        receiverDisclosure("AX.25 / APRS", accessibility: "AX.25 packet decoder controls") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Enable", isOn: Binding(
                    get: { session.decoderEnabled },
                    set: { enabled in Task { await session.setDecoderEnabled(enabled) } }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled((session.selectedVFOSlice?.mode ?? session.configuration.demodulationMode) == .raw)
                .accessibilityLabel("Enable AX.25 packet decoder")
                Text("1200 baud AFSK · selected VFO · stereo is downmixed to 48 kHz mono")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(session.decoderStatus)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("AX.25 decoder status: \(session.decoderStatus)")
                if let error = session.decoderError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("AX.25 decoder error: \(error)")
                }
                if session.decoderPackets.isEmpty {
                    Label(
                        session.decoderEnabled ? "Listening for AX.25 and APRS packets…" : "Enable the decoder to inspect packets from the selected VFO.",
                        systemImage: "antenna.radiowaves.left.and.right"
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(session.decoderEnabled ? "No AX.25 packets received yet" : "AX.25 packet list is empty")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(session.decoderPackets.reversed()) { item in
                                PacketRow(item: item)
                            }
                        }
                    }
                    .frame(maxHeight: 180)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("AX.25 and APRS packet list")
                }
            }
            .padding(.top, 6)
        }
    }

    private var pocsagDisclosure: some View {
        receiverDisclosure("POCSAG", accessibility: "POCSAG decoder controls") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Enable", isOn: Binding(
                    get: { session.pocsagEnabled },
                    set: { enabled in Task { await session.setPOCSAGEnabled(enabled) } }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled((session.selectedVFOSlice?.mode ?? session.configuration.demodulationMode) == .raw)
                .accessibilityLabel("Enable POCSAG decoder")
                Picker("Baud rate", selection: Binding(
                    get: { session.pocsagBaudRate },
                    set: { baudRate in Task { await session.setPOCSAGBaudRate(baudRate) } }
                )) {
                    ForEach(POCSAGBaudRate.allCases, id: \.self) { baudRate in
                        Text("\(Int(baudRate.rawValue)) baud")
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("POCSAG baud rate")
                Text("FM discriminator or audio FSK · selected VFO · 48 kHz mono")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(session.pocsagStatus)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("POCSAG decoder status: \(session.pocsagStatus)")
                if let error = session.pocsagError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("POCSAG decoder error: \(error)")
                }
                if session.pocsagMessages.isEmpty {
                    Label(
                        session.pocsagEnabled ? "Listening for POCSAG messages…" : "Enable the decoder to inspect messages from the selected VFO.",
                        systemImage: "antenna.radiowaves.left.and.right"
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(session.pocsagEnabled ? "No POCSAG messages received yet" : "POCSAG message list is empty")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(session.pocsagMessages.enumerated().reversed()), id: \.offset) { _, message in
                                let text = packetDisplayText(message.text)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(String(format: "%07X", message.address) + " · F\(message.function) · " + pocsagFormatDescription(message.format))
                                        .font(.system(.caption2, design: .monospaced))
                                    if !text.isEmpty {
                                        Text(text)
                                            .font(.system(.caption2, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .textSelection(.enabled)
                                    } else if message.format == .toneOnly {
                                        Text("Tone-only call")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("POCSAG message: address \(message.address), function \(message.function), \(pocsagFormatDescription(message.format)), \(text)")
                            }
                        }
                    }
                    .frame(maxHeight: 180)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("POCSAG message list")
                }
            }
            .padding(.top, 6)
        }
    }

    private var morseDisclosure: some View {
        receiverDisclosure("Morse · CW", accessibility: "Morse C W decoder controls") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Enable", isOn: Binding(
                    get: { session.morseEnabled },
                    set: { enabled in Task { await session.setMorseEnabled(enabled) } }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled((session.selectedVFOSlice?.mode ?? session.configuration.demodulationMode) == .raw)
                .accessibilityLabel("Enable Morse C W decoder")
                processingSlider(
                    title: "Tone",
                    value: Binding(
                        get: { session.morseToneFrequencyHz },
                        set: { value in
                            session.morseToneFrequencyHz = value
                            Task { await session.updateMorseConfiguration() }
                        }
                    ),
                    range: 200...3_000,
                    step: 10,
                    valueText: String(format: "%.0f Hz", session.morseToneFrequencyHz),
                    accessibilityLabel: "Morse tone frequency in hertz"
                )
                processingSlider(
                    title: "Threshold",
                    value: Binding(
                        get: { session.morseThreshold },
                        set: { value in
                            session.morseThreshold = value
                            Task { await session.updateMorseConfiguration() }
                        }
                    ),
                    range: 0.001...0.95,
                    step: 0.001,
                    valueText: String(format: "%.3f", session.morseThreshold),
                    accessibilityLabel: "Morse coherent tone power threshold"
                )
                processingSlider(
                    title: "Minimum speed",
                    value: Binding(
                        get: { session.morseMinimumWordsPerMinute },
                        set: { value in
                            session.morseMinimumWordsPerMinute = value
                            Task { await session.updateMorseConfiguration() }
                        }
                    ),
                    range: 3...max(4, min(79, session.morseMaximumWordsPerMinute - 1)),
                    step: 1,
                    valueText: String(format: "%.0f WPM", session.morseMinimumWordsPerMinute),
                    accessibilityLabel: "Morse minimum speed in words per minute"
                )
                processingSlider(
                    title: "Maximum speed",
                    value: Binding(
                        get: { session.morseMaximumWordsPerMinute },
                        set: { value in
                            session.morseMaximumWordsPerMinute = value
                            Task { await session.updateMorseConfiguration() }
                        }
                    ),
                    range: max(4, session.morseMinimumWordsPerMinute + 1)...80,
                    step: 1,
                    valueText: String(format: "%.0f WPM", session.morseMaximumWordsPerMinute),
                    accessibilityLabel: "Morse maximum speed in words per minute"
                )
                Text("Coherent tone detection · selected VFO · stereo is downmixed to 48 kHz mono · latest 64 messages")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(session.morseStatus)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Morse decoder status: \(session.morseStatus)")
                if let error = session.morseError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Morse decoder error: \(error)")
                }
                if session.morseMessages.isEmpty {
                    Label(
                        session.morseEnabled ? "Listening for Morse code…" : "Enable the decoder to inspect Morse text from the selected VFO.",
                        systemImage: "antenna.radiowaves.left.and.right"
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(session.morseEnabled ? "No Morse messages received yet" : "Morse message list is empty")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(session.morseMessages.enumerated().reversed()), id: \.offset) { _, message in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(message.text)
                                        .font(.system(.caption2, design: .monospaced))
                                        .fixedSize(horizontal: false, vertical: true)
                                        .textSelection(.enabled)
                                    Text(String(
                                        format: "%.1f WPM · %.0f Hz · samples %llu–%llu",
                                        message.estimatedWordsPerMinute,
                                        message.toneFrequencyHz,
                                        message.sampleRange.lowerBound,
                                        message.sampleRange.upperBound
                                    ))
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("Morse message: \(message.text), \(String(format: "%.1f", message.estimatedWordsPerMinute)) words per minute, \(String(format: "%.0f", message.toneFrequencyHz)) hertz, samples \(message.sampleRange.lowerBound) through \(message.sampleRange.upperBound)")
                            }
                        }
                    }
                    .frame(maxHeight: 180)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Morse message list")
                }
            }
            .padding(.top, 6)
        }
    }

    private var dtmfDisclosure: some View {
        receiverDisclosure("DTMF", accessibility: "DTMF decoder controls") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Enable", isOn: Binding(
                    get: { session.dtmfEnabled },
                    set: { enabled in Task { await session.setDTMFEnabled(enabled) } }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled((session.selectedVFOSlice?.mode ?? session.configuration.demodulationMode) == .raw)
                .accessibilityLabel("Enable DTMF decoder")
                processingSlider(
                    title: "Minimum power",
                    value: Binding(
                        get: { session.dtmfMinimumWindowPowerDBFS },
                        set: { value in
                            session.dtmfMinimumWindowPowerDBFS = value
                            Task { await session.updateDTMFConfiguration() }
                        }
                    ),
                    range: -80...0,
                    step: 1,
                    valueText: String(format: "%.0f dBFS", session.dtmfMinimumWindowPowerDBFS),
                    accessibilityLabel: "DTMF minimum window power in decibels full scale"
                )
                processingSlider(
                    title: "Maximum twist",
                    value: Binding(
                        get: { session.dtmfMaximumTwistDB },
                        set: { value in
                            session.dtmfMaximumTwistDB = value
                            Task { await session.updateDTMFConfiguration() }
                        }
                    ),
                    range: 0...20,
                    step: 0.5,
                    valueText: String(format: "%.1f dB", session.dtmfMaximumTwistDB),
                    accessibilityLabel: "DTMF maximum twist in decibels"
                )
                processingSlider(
                    title: "Minimum tone",
                    value: Binding(
                        get: { session.dtmfMinimumToneSeconds },
                        set: { value in
                            session.dtmfMinimumToneSeconds = value
                            Task { await session.updateDTMFConfiguration() }
                        }
                    ),
                    range: 0.02...0.5,
                    step: 0.01,
                    valueText: String(format: "%.0f ms", session.dtmfMinimumToneSeconds * 1_000),
                    accessibilityLabel: "DTMF minimum tone duration in milliseconds"
                )
                processingSlider(
                    title: "Minimum gap",
                    value: Binding(
                        get: { session.dtmfMinimumGapSeconds },
                        set: { value in
                            session.dtmfMinimumGapSeconds = value
                            Task { await session.updateDTMFConfiguration() }
                        }
                    ),
                    range: 0.02...0.5,
                    step: 0.01,
                    valueText: String(format: "%.0f ms", session.dtmfMinimumGapSeconds * 1_000),
                    accessibilityLabel: "DTMF minimum gap duration in milliseconds"
                )
                Text("Dual-tone detection · selected VFO · stereo is downmixed to 48 kHz mono · latest 64 sequences")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(session.dtmfStatus)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("DTMF decoder status: \(session.dtmfStatus)")
                if let error = session.dtmfError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("DTMF decoder error: \(error)")
                }
                if session.dtmfMessages.isEmpty {
                    Label(
                        session.dtmfEnabled ? "Listening for DTMF digits…" : "Enable the decoder to inspect DTMF sequences from the selected VFO.",
                        systemImage: "antenna.radiowaves.left.and.right"
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(session.dtmfEnabled ? "No DTMF sequences received yet" : "DTMF sequence list is empty")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(session.dtmfMessages.enumerated().reversed()), id: \.offset) { _, message in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(message.digits)
                                        .font(.system(.caption, design: .monospaced))
                                        .textSelection(.enabled)
                                    Text(String(
                                        format: "samples %llu–%llu",
                                        message.sampleRange.lowerBound,
                                        message.sampleRange.upperBound
                                    ))
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    Text(message.digitTimings.map { timing in
                                        String(
                                            format: "%@ %.0f ms [%llu–%llu]",
                                            String(timing.digit),
                                            timing.durationSeconds * 1_000,
                                            timing.sampleRange.lowerBound,
                                            timing.sampleRange.upperBound
                                        )
                                    }.joined(separator: "\n"))
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("DTMF sequence: \(message.digits), samples \(message.sampleRange.lowerBound) through \(message.sampleRange.upperBound), digit timings \(message.digitTimings.map { "\($0.digit) \(Int(($0.durationSeconds * 1_000).rounded())) milliseconds" }.joined(separator: ", "))")
                            }
                        }
                    }
                    .frame(maxHeight: 180)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("DTMF sequence list")
                }
            }
            .padding(.top, 6)
        }
    }

    private func pocsagFormatDescription(_ format: POCSAGMessageFormat) -> String {
        switch format {
        case .toneOnly: "Tone only"
        case .numeric: "Numeric"
        case .alphanumeric: "Alphanumeric"
        }
    }

    private var motionClipDisclosure: some View {
        receiverDisclosure("Motion Clip", accessibility: "Motion clip controls") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Enable", isOn: Binding(
                    get: { session.motionEnabled },
                    set: { enabled in Task { await session.setMotionEnabled(enabled) } }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityLabel("Enable motion-triggered I Q clips")
                HStack(spacing: 8) {
                    Text("Threshold").font(.caption2)
                    Slider(
                        value: Binding(
                            get: { session.motionThresholdDB },
                            set: { value in
                                session.motionThresholdDB = value
                                Task { await session.setMotionThresholdDB(value) }
                            }
                        ),
                        in: 3...30,
                        step: 0.5
                    )
                    .controlSize(.small)
                    .disabled(!session.motionEnabled || session.motionArmed)
                    .accessibilityLabel("Motion detection threshold in decibels")
                    .accessibilityValue(String(format: "%.1f decibels", session.motionThresholdDB))
                    Text(String(format: "%.1f dB", session.motionThresholdDB))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 48, alignment: .trailing)
                }
                HStack(spacing: 8) {
                    Button(session.motionArmed ? "Disarm" : "Arm") {
                        Task { await session.setMotionArmed(!session.motionArmed) }
                    }
                    .controlSize(.small)
                    .disabled(!session.motionEnabled || session.phase != .receiving || session.clipArmed || session.clipSaving)
                    .accessibilityLabel(session.motionArmed ? "Disarm motion-triggered clips" : "Arm motion-triggered clips")
                    Button("Reset") {
                        Task { await session.resetMotionClips() }
                    }
                    .controlSize(.small)
                    .disabled(!session.motionEnabled)
                    .accessibilityLabel("Reset motion clip count and buffer")
                }
                Text(session.motionStatus)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Motion clip status: \(session.motionStatus)")
                LabeledContent("Completed clips", value: "\(session.motionClipCount)")
                    .font(.caption2)
                if let error = session.motionError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Motion clip error: \(error)")
                }
                Text("Saves raw I/Q around spectrum motion to Recordings. Reset clears the four-clip budget and buffered pre-roll.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 6)
        }
    }

    private var biasTeeDisclosure: some View {
        receiverDisclosure("Bias Tee", accessibility: "Bias tee controls") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(biasTeeStateDescription)
                        .font(.caption2.weight(.semibold))
                    if session.biasTeeBusy { ProgressView().controlSize(.small) }
                    Spacer()
                    Button {
                        if session.biasTeeState == BiasTeeState.on {
                            Task { await session.setBiasTee(enabled: false, confirmed: false) }
                        } else {
                            viewState.showsBiasTeeConfirmation = true
                        }
                    } label: {
                        Label(session.biasTeeState == BiasTeeState.on ? "Disable" : "Enable",
                              systemImage: session.biasTeeState == BiasTeeState.on ? "power.circle" : "power.circle.fill")
                    }
                    .controlSize(.small)
                    .disabled(session.biasTeeBusy || session.biasTeeState == nil || biasTeeUnsupportedReason != nil)
                    .accessibilityLabel(session.biasTeeState == BiasTeeState.on ? "Disable bias tee" : "Enable bias tee")
                }
                if let reason = biasTeeUnsupportedReason {
                    Text(reason)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let error = session.biasTeeError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Bias tee error: \(error)")
                }
                Text("Supplies DC power to the antenna. Off when the receiver starts, stops, or disconnects; not saved in bookmarks or scripts.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 6)
        }
        .confirmationDialog("Enable Bias Tee?", isPresented: $viewState.showsBiasTeeConfirmation, titleVisibility: .visible) {
            Button("Enable Bias Tee") {
                Task { await session.setBiasTee(enabled: true, confirmed: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Enable antenna DC power only for a supported antenna or device. The receiver turns the bias tee off on stop or disconnect.")
        }
    }

    private var biasTeeStateDescription: String {
        guard let state = session.biasTeeState else { return "Unknown" }
        switch state {
        case .off: return "Off"
        case .on: return "On"
        case .unsupported: return "Unsupported"
        }
    }

    private var biasTeeUnsupportedReason: String? {
        guard case let .unsupported(reason)? = session.biasTeeState else { return nil }
        return reason
    }

    private var iqCorrection: some View {
        control(title: "I/Q Correction", symbol: "slider.horizontal.3") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Swap I/Q", isOn: $session.iqCorrectionConfiguration.swapIQ)
                    .accessibilityLabel("Swap I and Q")
                    .recordingControl("swapIQ")
                Toggle("Invert spectrum", isOn: $session.iqCorrectionConfiguration.invertSpectrum)
                    .accessibilityLabel("Invert spectrum")
                processingSlider(
                    title: "Amplitude balance",
                    value: $session.iqCorrectionConfiguration.amplitudeBalanceDB,
                    range: -24...24,
                    step: 0.5,
                    valueText: String(format: "%+.1f dB", session.iqCorrectionConfiguration.amplitudeBalanceDB),
                    accessibilityLabel: "Q amplitude balance in decibels"
                )
                processingSlider(
                    title: "Phase",
                    value: $session.iqCorrectionConfiguration.phaseDegrees,
                    range: -89...89,
                    step: 1,
                    valueText: String(format: "%+.0f°", session.iqCorrectionConfiguration.phaseDegrees),
                    accessibilityLabel: "Q phase correction in degrees"
                )
                Toggle("Remove DC", isOn: $session.iqCorrectionConfiguration.removeDC)
                    .accessibilityLabel("Remove I and Q DC offset")
            }
        }
    }

    @ViewBuilder
    private var dspErrorBanner: some View {
        if let message = session.dspErrorMessage {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.caption2)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("DSP settings error: \(message)")
        }
    }

    @ViewBuilder
    private var audioFailureBanner: some View {
        if let message = session.audioFailure {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.caption2)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Audio output error: \(message)")
        }
    }

    @ViewBuilder
    private var audioOutputDeviceBanner: some View {
        if let message = session.audioOutputDeviceNotice {
            Label(message, systemImage: "arrow.triangle.2.circlepath")
                .font(.caption2)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Audio output route: \(message)")
        }
        if let message = session.audioOutputDeviceError {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.caption2)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Audio device error: \(message)")
        }
    }

    private var highPassEnabled: Binding<Bool> {
        Binding(
            get: { session.audioDSPConfiguration.highPassHz != nil },
            set: { enabled in
                session.audioDSPConfiguration.highPassHz = enabled ? 300 : nil
            }
        )
    }

    private var lowPassEnabled: Binding<Bool> {
        Binding(
            get: { session.audioDSPConfiguration.lowPassHz != nil },
            set: { enabled in
                guard enabled else {
                    session.audioDSPConfiguration.lowPassHz = nil
                    return
                }
                let highPass = session.audioDSPConfiguration.highPassHz ?? 0
                session.audioDSPConfiguration.lowPassHz = min(20_000, max(8_000, highPass + 100))
            }
        )
    }

    private var notchEnabled: Binding<Bool> {
        Binding(
            get: { session.audioDSPConfiguration.notchHz != 0 },
            set: { enabled in
                session.audioDSPConfiguration.notchHz = enabled ? 1_000 : 0
            }
        )
    }

    private var agcEnabled: Binding<Bool> {
        Binding(
            get: { session.audioDSPConfiguration.agc != nil },
            set: { enabled in
                session.audioDSPConfiguration.agc = enabled ? .init() : nil
            }
        )
    }

    private var impulseBlankerEnabled: Binding<Bool> {
        Binding(
            get: { session.audioDSPConfiguration.impulseBlanker != nil },
            set: { enabled in
                session.audioDSPConfiguration.impulseBlanker = enabled ? .init() : nil
            }
        )
    }

    private var noiseReductionEnabled: Binding<Bool> {
        Binding(
            get: { session.audioDSPConfiguration.noiseReduction != nil },
            set: { enabled in session.setNoiseReduction(enabled ? .init() : nil) }
        )
    }

    private var musicReduction: Binding<Bool> {
        Binding(
            get: {
                session.configuration.demodulationMode == .wfm && session.audioDSPConfiguration.weakFM
                    && session.audioDSPConfiguration.noiseReduction?.profile == .music
            },
            set: { enabled in
                guard var controls = session.audioDSPConfiguration.noiseReduction else { return }
                controls.profile = enabled ? .music : .standard
                session.setNoiseReduction(controls)
            }
        )
    }

    private func noiseReductionBinding(
        _ keyPath: WritableKeyPath<AudioDSPConfiguration.NoiseReduction, Double>
    ) -> Binding<Double> {
        Binding(
            get: {
                let defaults = AudioDSPConfiguration.NoiseReduction()
                return session.audioDSPConfiguration.noiseReduction?[keyPath: keyPath] ?? defaults[keyPath: keyPath]
            },
            set: { value in
                var controls = session.audioDSPConfiguration.noiseReduction ?? .init()
                controls[keyPath: keyPath] = value
                session.setNoiseReduction(controls)
            }
        )
    }

    private var highPassFrequency: Binding<Double> {
        Binding(
            get: { session.audioDSPConfiguration.highPassHz ?? 300 },
            set: { session.audioDSPConfiguration.highPassHz = $0 }
        )
    }

    private var lowPassFrequency: Binding<Double> {
        Binding(
            get: { session.audioDSPConfiguration.lowPassHz ?? 8_000 },
            set: { session.audioDSPConfiguration.lowPassHz = $0 }
        )
    }

    private var notchFrequency: Binding<Double> {
        Binding(
            get: { session.audioDSPConfiguration.notchHz },
            set: { session.audioDSPConfiguration.notchHz = $0 }
        )
    }

    private var agcTarget: Binding<Double> {
        Binding(
            get: { session.audioDSPConfiguration.agc?.targetDBFS ?? -18 },
            set: { target in
                var agc = session.audioDSPConfiguration.agc ?? .init()
                agc.targetDBFS = target
                session.audioDSPConfiguration.agc = agc
            }
        )
    }

    private var blankerThreshold: Binding<Double> {
        Binding(
            get: { session.audioDSPConfiguration.impulseBlanker?.thresholdDBFS ?? -3 },
            set: { threshold in
                var blanker = session.audioDSPConfiguration.impulseBlanker ?? .init()
                blanker.thresholdDBFS = threshold
                session.audioDSPConfiguration.impulseBlanker = blanker
            }
        )
    }

    private var highPassRange: ClosedRange<Double> {
        let upper = min(19_000, (session.audioDSPConfiguration.lowPassHz ?? 24_000) - 100)
        return 20...max(20, upper)
    }

    private var lowPassRange: ClosedRange<Double> {
        let lower = min(20_000, max(500, (session.audioDSPConfiguration.highPassHz ?? 0) + 100))
        return lower...20_000
    }

    private func processingSlider(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        valueText: String,
        accessibilityLabel: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(title).font(.caption2)
                Spacer(minLength: 0)
                Text(valueText)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            // AppKit draws a tick for every discrete step. Quantize in the binding for dense ranges.
            Group {
                if (range.upperBound - range.lowerBound) / step > 24 {
                    Slider(value: Binding(
                        get: { value.wrappedValue },
                        set: { next in
                            let steps = ((next - range.lowerBound) / step).rounded()
                            value.wrappedValue = min(range.upperBound, range.lowerBound + steps * step)
                        }
                    ), in: range)
                } else {
                    Slider(value: value, in: range, step: step)
                }
            }
            .controlSize(.small)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue(valueText)
        }
    }

    private var canListenToScan: Bool {
        guard let channel = session.selectedVFOSlice, channel.mode != .raw else { return false }
        return session.selectedDevice != nil && !controlsLocked && session.phase != .connecting
            && !session.isApplyingScriptCommands && !session.isOpeningDuplex && !session.isDuplexOpen
            && !session.isCapturing && !session.isRecordingAudio && !workspace.closingSessionIDs.contains(session.id)
    }

    private func listenToScanResult(_ signal: DetectedSignal) {
        guard canListenToScan, session.scanSignals.contains(signal) else { return }
        workspace.activate(session)
        session.tuneSelectedChannel(to: signal.frequencyHz)
        guard session.selectedVFOSlice?.centerFrequencyHz == signal.frequencyHz || session.isApplyingConfiguration else { return }
        if session.phase == .idle { workspace.start(session) }
        if session.isActive && !session.audioEnabled { workspace.setAudioEnabled(true, for: session) }
    }

    private var scanPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("SCAN RESULTS", systemImage: "dot.radiowaves.left.and.right").font(.caption.weight(.semibold))
                Spacer()
            }
            if session.scanSignals.isEmpty {
                Text(session.isScanning ? "Listening for activity…" : "No signals detected.").font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(session.scanSignals.prefix(viewState.showAllSignals ? session.scanSignals.count : 4)) { signal in
                    HStack(spacing: 8) {
                        Button {
                            workspace.activate(session)
                            session.tuneSelectedChannel(to: signal.frequencyHz)
                        } label: {
                            HStack {
                                Text(formatHz(signal.frequencyHz)).monospacedDigit()
                                Spacer(minLength: 4)
                                Text(String(format: "%.1f dBFS", signal.powerDBFS)).monospacedDigit().foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Tune the selected VFO without changing speaker monitoring")
                        .recordingControl("scanTune-\(signal.frequencyHz)")
                        Button("Listen") { listenToScanResult(signal) }
                            .controlSize(.small)
                            .fixedSize()
                            .accessibilityLabel("Listen to \(formatHz(signal.frequencyHz))")
                            .help("Tune this VFO, start reception and move speaker monitoring to this pane")
                            .disabled(!canListenToScan)
                            .recordingControl("scanListen-\(signal.frequencyHz)")
                    }
                }
                if session.scanSignals.count > 4 {
                    Button(viewState.showAllSignals ? "Show Top 4" : "Show All \(session.scanSignals.count) Signals") {
                        viewState.showAllSignals.toggle()
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
    }

    private func recordingBar(compact: Bool, width: CGFloat) -> some View {
        VStack(spacing: 8) {
            if compact {
                HStack(spacing: 8) {
                    captureControls(shortLabel: width < 424, narrow: width < 360)
                    Spacer(minLength: 0)
                    wavButton
                }
                HStack(spacing: 8) {
                    clipControls
                    Spacer(minLength: 0)
                    FeaturePacks.shared.channels?(session, workspace, width < 480)
                    scanButton
                }
            } else {
                HStack(spacing: 8) {
                    captureControls(shortLabel: width < 760)
                    wavButton
                    Divider().frame(height: 16)
                    clipControls
                    Spacer(minLength: 0)
                    FeaturePacks.shared.channels?(session, workspace, width < 840)
                    scanButton
                }
            }
            if session.lastAudioURL != nil || !session.captureSummary.isEmpty {
                HStack(spacing: 8) {
                    if let url = session.lastAudioURL {
                        Button { openWAV(url) } label: {
                            Label("Play WAV", systemImage: "play.circle")
                        }
                        .buttonStyle(.borderless)
                        .help("Play \(url.lastPathComponent)")
                        .accessibilityLabel("Play last WAV recording")
                        .recordingControl("playLastWAV")
                        Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                            Label(url.lastPathComponent, systemImage: "folder")
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .buttonStyle(.borderless)
                        .help("Reveal last WAV recording in Finder")
                        .accessibilityLabel("Reveal last WAV recording in Finder")
                    }
                    Spacer(minLength: 0)
                    if !session.captureSummary.isEmpty {
                        Text(session.captureSummary).foregroundStyle(.secondary).lineLimit(1)
                            .help(session.captureSummary)
                    }
                }
                .font(.caption)
            }
        }
        .controlSize(.small)
    }

    private var scanButton: some View {
        Button {
            if session.isScanning { session.stopScan() } else {
                showScanResults()
                session.startScan()
            }
        } label: {
            Label(session.isScanning ? "Stop Scan" : "Scan Band", systemImage: session.isScanning ? "stop.fill" : "dot.radiowaves.left.and.right")
        }
        .disabled(session.phase != .idle && !session.isScanning)
        .help(session.isScanning ? "Stop scanning" : session.phase == .idle
              ? "Scan the full receiver span, regardless of zoom"
              : "Stop reception to scan the full receiver span, regardless of zoom")
        .recordingControl(session.isScanning ? "stopScan" : "scan")
    }

    private func captureControls(shortLabel: Bool, narrow: Bool = false) -> some View {
        HStack(spacing: 4) {
            Button { session.toggleCapture() } label: {
                Label(session.isCapturing ? "Stop I/Q" : "Capture I/Q", systemImage: session.isCapturing ? "stop.fill" : "waveform")
            }
            .keyboardShortcut(activeShortcut("i"))
            .tint(session.isCapturing ? .red : nil)
            .disabled(session.phase != .receiving)
            .help("Record raw I/Q (⇧⌘I)")
            .recordingControl(session.isCapturing ? "stopIQ" : "captureIQ")
            Menu {
                Picker("I/Q capture format", selection: $session.captureFormat) {
                    Text("Native I/Q + JSON").tag(IQRecordingFormat.iq)
                    Text("SigMF").tag(IQRecordingFormat.sigmf)
                    Text("WAV-IQ").tag(IQRecordingFormat.wavIQ)
                }
                .pickerStyle(.inline)
                switch session.captureFormat {
                case .iq: EmptyView()
                case .sigmf:
                    Divider()
                    Picker("SigMF samples", selection: $session.captureSigMFSampleFormat) {
                        ForEach([SigMFSampleFormat.ci8_le, .ci16_le, .cf32_le], id: \.self) { format in
                            Text(format.rawValue).tag(format)
                        }
                    }.pickerStyle(.inline)
                case .wavIQ:
                    Divider()
                    Picker("WAV-IQ samples", selection: $session.captureWAVSampleFormat) {
                        ForEach([WAVIQSampleFormat.pcm16, .float32], id: \.self) { format in
                            Text(format.rawValue).tag(format)
                        }
                    }.pickerStyle(.inline)
                }
            } label: { Text(captureFormatLabel(short: shortLabel)) }
            .frame(width: narrow ? 68 : shortLabel ? 88 : 136)
            .disabled(session.isCapturing)
            .accessibilityLabel("I/Q capture format")
            .accessibilityValue(captureFormatLabel(short: false))
            .help("Select file format and sample encoding")
        }
        .fixedSize()
    }

    private func captureFormatLabel(short: Bool) -> String {
        switch session.captureFormat {
        case .iq: short ? "Native" : "I/Q + JSON"
        case .sigmf: short ? "SigMF" : "SigMF · \(session.captureSigMFSampleFormat.rawValue)"
        case .wavIQ: short ? "WAV-IQ" : "WAV-IQ · \(session.captureWAVSampleFormat.rawValue)"
        }
    }

    private var wavButton: some View {
        Button {
            Task { await session.toggleAudioRecording() }
        } label: {
            Label(session.isRecordingAudio ? "Stop WAV" : "Record WAV",
                  systemImage: session.isRecordingAudio ? "stop.fill" : "record.circle")
        }
        .keyboardShortcut(activeShortcut("r"))
        .tint(session.isRecordingAudio ? .red : nil)
        .disabled(session.phase != .receiving || session.audioRecordingBusy || session.configuration.demodulationMode == .raw)
        .help("Record the selected VFO before speaker volume (⇧⌘R). Changing the selected VFO ends the recording.")
        .recordingControl(session.isRecordingAudio ? "stopWAV" : "recordWAV")
    }

    private var clipControls: some View {
        HStack(spacing: 4) {
            Button {
                Task { await session.toggleClip() }
            } label: {
                Label(session.clipSaving ? "Saving…" : session.clipArmed ? "Cancel Clip" : "Arm Clip", systemImage: "scissors")
            }
            .keyboardShortcut(activeShortcut("c"))
            .disabled(session.phase != .receiving || session.clipSaving || session.motionArmed)
            .recordingControl("armClip")
            .help("Save one I/Q clip with 50 ms before and 200 ms from a peak over the threshold (⇧⌘C).")
            Button { viewState.showThreshold.toggle() } label: {
                HStack(spacing: 4) {
                    Text(String(format: "%g dBFS", session.clipThresholdDBFS)).monospacedDigit()
                    Image(systemName: "chevron.down").font(.caption2)
                }
            }
            .disabled(session.clipArmed)
            .help("Clip trigger threshold")
            .accessibilityLabel("Clip trigger threshold")
            .popover(isPresented: $viewState.showThreshold) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Trigger peak (dBFS)").font(.headline)
                    ReceiverLevelControl("Trigger peak level in dBFS", value: Binding(
                        get: { Double(session.clipThresholdDBFS) },
                        set: { session.clipThresholdDBFS = Float($0) }
                    ), range: -110...0)
                    .disabled(session.clipArmed)
                }
                .padding(16).frame(width: 240)
            }
        }
    }

    private func activeShortcut(_ key: KeyEquivalent) -> KeyboardShortcut? {
        paneActive ? KeyboardShortcut(key, modifiers: [.command, .shift]) : nil
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text("Receiver needs attention").font(.callout.weight(.semibold))
                Text(message).font(.caption).foregroundStyle(.secondary)
                if session.selectedDevice != nil {
                    Button("Refresh Devices") { Task { await workspace.refreshDevices() } }
                }
            }
            Spacer()
            Button { session.dismissError() } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .help("Dismiss error")
        }
        .padding(10)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    private func commitFrequency() {
        guard let device = session.selectedDevice,
              let frequency = viewState.center.submit(rangeHz: device.tuningLimitsHz) else { return }
        workspace.tune(session, to: frequency)
        viewState.dial?.endEntry()
    }

    private func commitVFOFrequency() {
        guard let set = session.vfoSet else { return }
        let low = set.receiverCenterFrequencyHz - set.sampleRateHz / 2
        let high = set.receiverCenterFrequencyHz + set.sampleRateHz / 2
        guard let frequency = viewState.channel.submit(rangeHz: low...high) else { return }
        workspace.tuneVFO(session, to: frequency)
    }
}

package struct ReceiverLevelControl: View {
    package enum Kind {
        case level, loTrim
        var scale: Double { self == .loTrim ? 10_000 : 10 }
    }

    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let kind: Kind
    @StateObject private var state = EditState()
    private final class EditState: ObservableObject {
        @Published var draft: String?
        @Published var dragValue: Double?
        @Published var invalid = false
    }
    @FocusState private var editing: Bool

    package init(_ label: String, value: Binding<Double>, range: ClosedRange<Double>, kind: Kind = .level) {
        self.label = label
        self._value = value
        self.range = range
        self.kind = kind
    }

    package nonisolated static func parse(_ text: String, range: ClosedRange<Double>, kind: Kind = .level) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "−", with: "-")
        guard let value = Double(trimmed), value.isFinite, range.contains(value),
              (value * kind.scale).rounded() / kind.scale == value else { return nil }
        return value
    }

    private var instruction: String {
        kind == .loTrim ? "Enter −200 to +200 ppm with up to four decimals."
            : String(format: "Use %g to %g in steps of 0.1.", range.lowerBound, range.upperBound)
    }

    private var slider: some View {
        Slider(value: Binding(get: { state.dragValue ?? value }, set: { next in
            state.draft = nil
            state.invalid = false
            let rounded = (next * 10).rounded() / 10
            if state.dragValue == nil { value = rounded } else { state.dragValue = rounded }
        }), in: range, step: 0.1) { dragging in
            // Publishing gain mid-drag locks the inspector while the radio applies it.
            if dragging {
                state.dragValue = value
            } else if let dragValue = state.dragValue {
                state.dragValue = nil
                if dragValue != value { value = dragValue }
            }
        }
        .accessibilityLabel(label)
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if kind == .level { slider }
                TextField(label, text: Binding(
                    get: { state.draft ?? String(format: kind == .loTrim ? "%+.4f" : "%.1f", state.dragValue ?? value) },
                    set: { state.draft = $0; state.invalid = false }
                ))
                .textFieldStyle(.roundedBorder).monospacedDigit().multilineTextAlignment(.trailing)
                .frame(width: kind == .loTrim ? 76 : 56).focused($editing)
                .accessibilityLabel("\(label), exact value")
                .help(instruction + " Press Return to apply." + (kind == .loTrim ? " Positive trim raises the hardware LO. Saved per receiver." : ""))
                .onSubmit { commit() }
                .onChange(of: editing) { _, focused in if !focused { commit() } }
                .onExitCommand { state.draft = nil; state.invalid = false; editing = false }
                if kind == .loTrim {
                    Stepper(label, value: Binding(get: { value }, set: { next in
                        apply((next * kind.scale).rounded() / kind.scale)
                    }), in: range, step: 0.01)
                    .labelsHidden()
                    .accessibilityLabel("Adjust LO trim by 0.01 ppm")
                    .help("Adjust by 0.01 ppm. Positive trim raises the hardware LO.")
                    Button { apply(0) } label: { Image(systemName: "arrow.counterclockwise") }
                        .help("Reset trim")
                        .accessibilityLabel("Reset trim")
                }
            }
            if state.invalid {
                Text(instruction)
                    .font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: value) { _, _ in state.draft = nil; state.invalid = false }
    }

    private func commit() {
        guard let draft = state.draft else { return }
        guard let level = Self.parse(draft, range: range, kind: kind) else { state.invalid = true; return }
        apply(level)
    }

    private func apply(_ level: Double) {
        state.draft = nil
        state.invalid = false
        editing = false
        if value != level { value = level }
    }
}

private struct DialField: NSViewRepresentable {
    @ObservedObject var state: PaneViewState
    let fontSize: CGFloat
    let isActive: () -> Bool
    let step: (_ up: Bool, _ coarse: Bool) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    func makeNSView(context: Context) -> DialTextField {
        let field = DialTextField()
        field.delegate = field
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setAccessibilityLabel("Center frequency in MHz")
        field.identifier = NSUserInterfaceItemIdentifier("receiverCenter")
        state.dial = field
        return field
    }

    func updateNSView(_ field: DialTextField, context: Context) {
        field.dial = self
        field.isEnabled = context.environment.isEnabled
        if field.font?.pointSize != fontSize {
            field.font = .monospacedSystemFont(ofSize: fontSize, weight: .semibold)
        }
        if field.stringValue != state.center.text { field.stringValue = state.center.text }
    }
}

/// AppKit otherwise selects the first editable control as the window opens, swallowing Space.
private final class DialTextField: NSTextField, NSTextFieldDelegate {
    var dial: DialField?
    private var requestingEntry = false
    private var arrowMonitor: Any?

    // Bare arrows otherwise scroll the receiver pane before SwiftUI sees a shortcut.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let arrowMonitor {
            NSEvent.removeMonitor(arrowMonitor)
            self.arrowMonitor = nil
        }
        super.viewWillMove(toWindow: newWindow)
        if newWindow != nil {
            arrowMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.handleArrow(event) == true ? nil : event
            }
        }
    }

    private func handleArrow(_ event: NSEvent) -> Bool {
        let up: Bool
        switch event.specialKey {
        case .upArrow, .rightArrow: up = true
        case .downArrow, .leftArrow: up = false
        default: return false
        }
        guard event.modifierFlags.isDisjoint(with: [.command, .control]),
              let window, event.window === window, NSApp.keyWindow == nil || NSApp.keyWindow === window,
              window.attachedSheet == nil, NSApp.modalWindow == nil, RunLoop.current.currentMode != .eventTracking,
              !isHiddenOrHasHiddenAncestor, isEnabled, currentEditor() == nil,
              let dial, dial.isActive(), !dial.state.showVFO, !dial.state.showThreshold else { return false }
        switch window.firstResponder {
        case is NSText, is NSTextField, is NSSlider, is NSStepper, is NSPopUpButton,
             is NSSegmentedControl, is NSCollectionView, is NSTableView:
            return false
        default:
            dial.step(up, event.modifierFlags.contains(.shift))
            return true
        }
    }

    override var acceptsFirstResponder: Bool {
        guard isEnabled else { return false }
        if requestingEntry || currentEditor() != nil { return true }
        guard let event = NSApp.currentEvent, event.type == .keyDown else { return false }
        return event.charactersIgnoringModifiers == "\t" || event.charactersIgnoringModifiers == "\u{19}"
    }

    @discardableResult
    func selectDial() -> Bool {
        guard isEnabled, let window, window.attachedSheet == nil else { return false }
        requestingEntry = true
        defer { requestingEntry = false }
        scrollToVisible(bounds)
        guard window.makeFirstResponder(self) else { return false }
        selectText(nil)
        return true
    }

    func endEntry() {
        if currentEditor() != nil { window?.makeFirstResponder(nil) }
    }

    override func mouseDown(with event: NSEvent) {
        requestingEntry = true
        defer { requestingEntry = false }
        super.mouseDown(with: event)
    }

    override func accessibilityPerformPress() -> Bool { selectDial() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if dial?.isActive() == true, event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "f", selectDial() { return true }
        return super.performKeyEquivalent(with: event)
    }

    func controlTextDidChange(_ notification: Notification) { dial?.state.center.text = stringValue }
    func controlTextDidEndEditing(_ notification: Notification) {
        // Return and Apply have already tuned. Leaving the field otherwise abandons the draft.
        dial?.cancel()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.insertNewline(_:)):
            dial?.state.center.text = textView.string
            dial?.submit()
        case #selector(NSResponder.cancelOperation(_:)):
            dial?.cancel()
            endEntry()
        case #selector(NSResponder.insertTab(_:)):
            window?.selectNextKeyView(self)
            endEntry()
        case #selector(NSResponder.insertBacktab(_:)):
            window?.selectPreviousKeyView(self)
            endEntry()
        default:
            return false
        }
        return true
    }
}

/// Input feedback belongs to its field. A valid edit must not dismiss an unrelated hardware error.
package struct ReceiverFrequencyEntry {
    package var text: String
    package private(set) var issue: String?

    package init(_ frequencyHz: Double) {
        text = formattedFrequency(frequencyHz)
    }

    package mutating func submit(rangeHz: ClosedRange<Double>) -> Double? {
        guard let frequencyHz = FrequencyParser.parse(text, defaultUnit: .mhz) else {
            issue = "Enter a frequency such as 100 MHz or 100000000 Hz."
            return nil
        }
        return validate(frequencyHz, rangeHz: rangeHz) ? frequencyHz : nil
    }

    mutating func validate(_ frequencyHz: Double, rangeHz: ClosedRange<Double>) -> Bool {
        guard rangeHz.contains(frequencyHz) else {
            issue = "Choose a frequency from \(formattedFrequency(rangeHz.lowerBound)) to \(formattedFrequency(rangeHz.upperBound)) MHz."
            return false
        }
        self = ReceiverFrequencyEntry(frequencyHz)
        return true
    }
}

private enum SignalTool: String, CaseIterable {
    case analysis = "Analysis"
    case processing = "Processing"
}

@MainActor
private final class PaneViewState: ObservableObject {
    weak var dial: DialTextField?
    @Published var center = ReceiverFrequencyEntry(100_000_000)
    @Published var channel = ReceiverFrequencyEntry(100_000_000)
    @Published var showHistory = false
    @Published var showAllSignals = false
    @Published var tool: SignalTool?
    @Published var inspectorOpen = true
    @Published var decoderJump = 0
    @Published var showVFO = false
    @Published var showThreshold = false
    @Published var hasScanned = false
    @Published var showsBiasTeeConfirmation = false
}

private enum NFMSquelchChoice: Hashable {
    case off, ctcss, dcs
}

struct PacketRow: View {
    let item: ReceiverPacketSnapshot

    var body: some View {
        let summary = item.packet.summary
        let detail = item.aprs.map { packetDisplayText(aprsDescription($0)) }
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(summary)
                    .font(.system(.caption2, design: .monospaced))
                    .lineLimit(3)
                if item.aprs != nil {
                    Text("APRS")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                }
            }
            if let detail {
                Text(detail)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("AX.25 packet: \(summary)\(detail.map { ". APRS: \($0)" } ?? "")")
    }

    private func aprsDescription(_ information: APRSInformation) -> String {
        switch information {
        case let .position(position):
            var parts = [
                String(format: "%.5f°%@, %.5f°%@",
                       abs(position.latitudeDegrees), position.latitudeDegrees >= 0 ? "N" : "S",
                       abs(position.longitudeDegrees), position.longitudeDegrees >= 0 ? "E" : "W"),
                "symbol \(position.symbolTable)\(position.symbolCode)"
            ]
            if let courseDegrees = position.courseDegrees {
                parts.append("course \(courseDegrees)°")
            }
            if let speedKnots = position.speedKnots {
                parts.append(String(format: "speed %.1f kn", speedKnots))
            }
            if let altitudeFeet = position.altitudeFeet {
                parts.append(String(format: "altitude %.0f ft", altitudeFeet))
            }
            if let timestamp = position.timestamp {
                parts.append(aprsTimestampDescription(timestamp))
            }
            if let comment = position.comment, !comment.isEmpty {
                parts.append(comment)
            }
            return parts.joined(separator: " · ")
        case let .object(object):
            var parts = ["object \(object.name)", object.isLive ? "live" : "dead"]
            if let timestamp = object.timestamp {
                parts.append(aprsTimestampDescription(timestamp))
            }
            parts.append(aprsPositionDescription(object.position))
            return parts.joined(separator: " · ")
        case let .item(item):
            return ["item \(item.name)", item.isLive ? "live" : "dead", aprsPositionDescription(item.position)]
                .joined(separator: " · ")
        case let .weather(weather):
            var parts: [String] = []
            if let position = weather.position {
                parts.append(aprsPositionDescription(position))
            }
            if let timestamp = weather.timestamp {
                parts.append(aprsTimestampDescription(timestamp))
            }
            if let direction = weather.windDirectionDegrees {
                parts.append("wind from \(direction)°")
            }
            if let speed = weather.windSpeedMph {
                parts.append(String(format: "wind %.1f mph", speed))
            }
            if let gust = weather.gustSpeedMph {
                parts.append(String(format: "gust %.0f mph", gust))
            }
            if let temperature = weather.temperatureFahrenheit {
                parts.append(String(format: "temp %.0f °F", temperature))
            }
            if let rain = weather.rainfallLastHourInches {
                parts.append(String(format: "rain 1h %.2f in", rain))
            }
            if let rain = weather.rainfallLast24HoursInches {
                parts.append(String(format: "rain 24h %.2f in", rain))
            }
            if let rain = weather.rainfallSinceMidnightInches {
                parts.append(String(format: "rain since midnight %.2f in", rain))
            }
            if let snow = weather.snowfallLast24HoursInches {
                parts.append(String(format: "snow 24h %.2f in", snow))
            }
            if let humidity = weather.humidityPercent {
                parts.append(String(format: "humidity %.0f%%", humidity))
            }
            if let comment = weather.comment, !comment.isEmpty {
                parts.append(comment)
            }
            parts.append(weather.rawText)
            return parts.joined(separator: " · ")
        case let .message(addressee, text, identifier):
            let identifierText = identifier.map { " · id \($0)" } ?? ""
            return "to \(addressee) · \(text)\(identifierText)"
        case let .status(text, timestamp):
            guard let timestamp else { return text }
            return "\(text) · \(aprsTimestampDescription(timestamp))"
        case let .telemetry(telemetry, comment):
            return aprsTelemetryDescription(telemetry) + (comment.map { " · \($0)" } ?? "")
        case let .micE(micE):
            let message: String
            switch micE.message {
            case let .standard(value): message = "standard message \(value)"
            case let .custom(value): message = "custom message \(value)"
            case .emergency: message = "emergency"
            case .unknown: message = "unknown message"
            }
            var parts = [
                "Mic-E",
                micE.isCurrentGPS ? "DTI current GPS" : "DTI previous beacon",
                message,
                aprsPositionDescription(micE.position, includesAltitude: false, includesComment: false)
            ]
            let ambiguityDigits = micE.position.latitudeAmbiguityDigits
            if ambiguityDigits > 0 {
                parts.append("position ambiguity \(ambiguityDigits) digit\(ambiguityDigits == 1 ? "" : "s")")
            }
            if let altitudeMeters = micE.altitudeMeters {
                parts.append(String(format: "altitude %.0f m", altitudeMeters))
            }
            if let telemetry = micE.telemetry {
                parts.append(aprsTelemetryDescription(telemetry))
            }
            if let statusText = micE.statusText, !statusText.isEmpty {
                parts.append("status \(statusText)")
            }
            return parts.joined(separator: " · ")
        case let .other(rawText):
            return rawText
        }
    }

    private func aprsTelemetryDescription(_ telemetry: APRSTelemetry) -> String {
        var parts = telemetry.analogChannels.enumerated().map { index, value in
            "A\(index + 1) \(value.map(String.init) ?? "—")"
        }
        if let digitalBits = telemetry.digitalBits {
            parts.append("digital \(digitalBits.map { $0 ? "1" : "0" }.joined())")
        }
        if let sequence = telemetry.sequence {
            switch sequence {
            case let .number(value): parts.append("sequence \(value)")
            case .mic: parts.append("sequence MIC")
            }
        }
        return "telemetry " + parts.joined(separator: " · ")
    }

    private func aprsPositionDescription(
        _ position: APRSPosition,
        includesAltitude: Bool = true,
        includesComment: Bool = true
    ) -> String {
        var parts = [
            String(format: "%.5f°%@, %.5f°%@",
                   abs(position.latitudeDegrees), position.latitudeDegrees >= 0 ? "N" : "S",
                   abs(position.longitudeDegrees), position.longitudeDegrees >= 0 ? "E" : "W"),
            "symbol \(position.symbolTable)\(position.symbolCode)"
        ]
        if let courseDegrees = position.courseDegrees {
            parts.append("course \(courseDegrees)°")
        }
        if let speedKnots = position.speedKnots {
            parts.append(String(format: "speed %.1f kn", speedKnots))
        }
        if includesAltitude, let altitudeFeet = position.altitudeFeet {
            parts.append(String(format: "altitude %.0f ft", altitudeFeet))
        }
        if includesComment, let comment = position.comment, !comment.isEmpty {
            parts.append(comment)
        }
        return parts.joined(separator: " · ")
    }

    private func aprsTimestampDescription(_ timestamp: APRSTimestamp) -> String {
        switch timestamp {
        case let .dayHoursMinutes(day, hour, minute, timeZone):
            let zone: String
            switch timeZone {
            case .utc: zone = "UTC"
            case .local: zone = "local"
            }
            return String(format: "%02d %02d:%02d %@", day, hour, minute, zone)
        case let .monthDayHoursMinutes(month, day, hour, minute):
            return String(format: "%02d/%02d %02d:%02d", month, day, hour, minute)
        case let .hoursMinutesSeconds(hour, minute, second):
            return String(format: "%02d:%02d:%02d", hour, minute, second)
        }
    }
}
