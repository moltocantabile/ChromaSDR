import ChromaSDRFeatures
import Combine
import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRScripting
import ChromaSDRHardware
import SwiftUI

@MainActor
package final class RTLOscillatorController: NSObject, ObservableObject, NSWindowDelegate, OscillatorSession {
    package var changes: ObservableObjectPublisher { objectWillChange }
    package func supports(_ device: DeviceDescriptor) -> Bool { RTLOscillator.supports(device) }
    package let form = RTLOscillatorForm()
    package var centerHz: Double? { FrequencyParser.parse(form.center, defaultUnit: .mhz) }

    package func transmitter(_ device: DeviceDescriptor, session: ReceiverSession, workspace: ReceiverWorkspace,
                             owner: DuplexController, dismiss: @escaping () -> Void) -> AnyView {
        AnyView(RTLOscillatorSheet(session: session, workspace: workspace, device: device,
                                  controller: self, owner: owner, dismiss: dismiss))
    }

    package typealias Run = @Sendable (DeviceDescriptor, RTLOscillatorPlan,
                                       @escaping @Sendable (RTLOscillatorProgress) -> Void) async throws -> RTLOscillatorReport
    package var runner: Run = RTLOscillator.run
    @Published package private(set) var holding = false
    private var task: Task<Bool, Never>?
    private var formChanges: AnyCancellable?

    override init() {
        super.init()
        formChanges = form.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    package func ready(_ device: DeviceDescriptor, session: ReceiverSession, workspace: ReceiverWorkspace) -> Bool {
        !isRunning && issue(for: device, session: session, workspace: workspace) == nil && (try? form.makePlan()) != nil
    }

    package func send(_ device: DeviceDescriptor, session: ReceiverSession, workspace: ReceiverWorkspace, hold: Bool) {
        guard !isRunning, let plan = try? form.makePlan() else { return }
        start(plan, device: device, session: session, workspace: workspace, hold: hold)
    }

    package func prepare(_ payload: ScriptPayload, device: DeviceDescriptor, session: ReceiverSession,
                         workspace: ReceiverWorkspace) throws -> OscillatorStep {
        let plan = try form.makePlan(payload)
        return { [self] in
            try Task.checkCancellation()
            guard !isRunning else { throw SDRError.io("RTL oscillator busy.") }
            start(plan, device: device, session: session, workspace: workspace)
            let completed = await task?.value
            try Task.checkCancellation()
            guard completed == true else { throw SDRError.io(status) }
            return "RTL Oscillator · \(mhz(plan.centerHz)) MHz · \(status)"
        }
    }

    private var generation: UUID?
    @Published package private(set) var status = ""
    @Published package private(set) var progress: RTLOscillatorProgress?
    @Published package private(set) var isRunning = false
    @Published private(set) var isStopping = false
    private var panel: NSPanel?
    let listener = FundamentalListener()
    package var listeningDevice: DeviceDescriptor? { listener.activeDevice }

    // A document-modal sheet disables Quit before it can reach the app's radio shutdown handler.
    @discardableResult
    package func present(_ device: DeviceDescriptor, session: ReceiverSession, workspace: ReceiverWorkspace,
                         in window: NSWindow) -> NSPanel {
        if let panel {
            panel.makeKeyAndOrderFront(nil)
            return panel
        }
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.title = "Fundamental Text"
        let content = RTLOscillatorSheet(session: session, workspace: workspace, device: device, controller: self) { [weak panel] in
            panel?.close()
        }
        let host = NSHostingController(rootView: content.environment(\.accessibilityEnabled, true))
        host.sizingOptions = [.minSize, .intrinsicContentSize, .maxSize]
        panel.contentViewController = host
        panel.setContentSize(host.view.fittingSize)
        panel.setFrameOrigin(NSPoint(x: window.frame.midX - panel.frame.width / 2,
                                     y: window.frame.midY - panel.frame.height / 2))
        self.panel = panel
        NotificationCenter.default.addObserver(self, selector: #selector(ownerClosing(_:)),
                                               name: NSWindow.willCloseNotification, object: window)
        window.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        return panel
    }

    @objc private func ownerClosing(_ notification: Notification) { closePanel() }

    package func closePanel() {
        listener.stop()
        stop()
        panel?.close()
    }

    package func windowWillClose(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        stop()
        listener.stop()
        if let panel { panel.parent?.removeChildWindow(panel) }
        panel = nil
    }

    package func issue(for device: DeviceDescriptor, session: ReceiverSession, workspace: ReceiverWorkspace) -> String? {
        guard RTLOscillator.supports(device) else { return "Choose a local RTL-SDR with a unique serial number." }
        guard workspace.canAddPane, workspace.session(for: session.id) === session,
              session.selectedDevice == device, !session.isMultiSlice else {
            return "The selected receiver changed. Reopen the experiment on the RTL-SDR."
        }
        if ReceiverWorkspacePolicy.oscillatorUses(device, excluding: session) { return "The RTL-SDR is already in use." }
        if session.hasRecordingInProgress { return "Finish recording or disarm the clip first." }
        if session.isScanning { return "Stop the scan before running the oscillator." }
        if session.isActive || session.isDuplexOpen || session.isOpeningDuplex { return "Stop this receiver to release its tuner." }
        if session.isApplyingConfiguration || session.isApplyingScriptCommands {
            return "Wait for the receiver settings to finish applying."
        }
        for window in WorkspaceTerminationOwner.shared.workspaces {
            for pane in window.sessions where pane !== session {
                guard let other = pane.selectedDevice,
                      ReceiverWorkspacePolicy.overlaps(other, device) else { continue }
                if pane.isActive || pane.isScanning || pane.isDuplexOpen || pane.isOpeningDuplex {
                    return "The RTL-SDR is in use in another pane."
                }
            }
        }
        return nil
    }

    package func start(_ plan: RTLOscillatorPlan, device: DeviceDescriptor, session: ReceiverSession,
                       workspace: ReceiverWorkspace, hold: Bool = false, run: Run? = nil) {
        guard !isRunning else { return }
        if let issue = issue(for: device, session: session, workspace: workspace) { status = issue; return }
        let token = UUID()
        let run = run ?? runner
        holding = hold
        generation = token
        progress = nil
        status = "Checking the R820T/2 tuner…"
        isRunning = true
        task = Task { [self] in
            defer { generation = nil; holding = false; isRunning = false; isStopping = false; task = nil }
            await session.waitForReceiverClose()
            do {
                try Task.checkCancellation()
                if let issue = issue(for: device, session: session, workspace: workspace) { status = issue; return false }
                let updateStride = max(1, Int((1 / (12 * plan.symbolSeconds)).rounded(.up)))
                let report = try await run(device, plan) { [weak self] update in
                    guard update.index.isMultiple(of: updateStride) || update.index == update.count - 1 else { return }
                    Task { @MainActor in
                        guard let self, self.generation == token, !self.isStopping else { return }
                        self.progress = update
                        let count = update.count == 0 ? "" : " of \(update.count)"
                        self.status = "Step \(update.index + 1)\(count) · LO \(mhz(update.programmedHz)) MHz"
                    }
                }
                let result = report.cancelled ? "Stopped" : "Completed"
                let cleanup = report.standbyAccepted && report.closed ? "Standby accepted · Device closed" : "Check tuner shutdown"
                status = "Last run · \(result) · \(report.completedSymbols) symbols · \(cleanup)"
                return !report.cancelled && report.standbyAccepted && report.closed
            } catch is CancellationError {
                status = "Last run · Stopped."
            } catch {
                status = "Last run · \(error.localizedDescription)"
            }
            return false
        }
    }

    package func stop() {
        guard isRunning, !isStopping else { return }
        isStopping = true
        status = "Stopping the oscillator…"
        task?.cancel()
    }

    package func waitForCompletion() async {
        _ = await task?.value
        if listener.stopping { await listener.waitForCompletion() }
    }
}

private func mhz(_ hz: Double) -> String {
    String(format: "%.6f", hz / 1_000_000)
}

package struct RTLOscillatorSheet: View {
    @ObservedObject private var session: ReceiverSession
    @ObservedObject private var workspace: ReceiverWorkspace
    @ObservedObject private var controller: RTLOscillatorController
    @ObservedObject private var listener: FundamentalListener
    private let device: DeviceDescriptor
    private let dismiss: () -> Void
    @ObservedObject private var form: RTLOscillatorForm
    private let owner: DuplexController?

    package init(session: ReceiverSession, workspace: ReceiverWorkspace, device: DeviceDescriptor,
                 controller: RTLOscillatorController, owner: DuplexController? = nil, dismiss: @escaping () -> Void) {
        self.session = session
        self.workspace = workspace
        self.controller = controller
        self.listener = controller.listener
        self.form = controller.form
        self.owner = owner
        self.device = device
        self.dismiss = dismiss
    }

    private var locked: Bool { controller.isRunning || owner?.controlsLocked == true }

    package var body: some View {
        if let owner {
            let result = Result { try form.makePlan() }
            let issue = controller.issue(for: device, session: session, workspace: workspace)
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Label("RTL Oscillator", systemImage: "waveform.path").font(.headline)
                        Text("R820T/2 tuner leakage · Power is uncontrolled. Use a cleared or shielded path.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        setup
                        if form.source == .direct { directControls }
                        else { sourceControls.disabled(locked) }
                        if case .success(let plan) = result { preview(plan) }
                        Text("One PLL frequency at a time. For audio, images, I/Q playback, simultaneous tones or power control, select an I/Q transmitter.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: 600, alignment: .leading)
                    .padding(16)
                    .frame(maxWidth: .infinity)
                }
                Divider()
                actions(result, issue: issue, owner: owner)
                    .padding(.horizontal, 16).padding(.vertical, 8)
            }
        } else {
            VStack(alignment: .leading, spacing: 16) {
                Label(device.name, systemImage: "text.bubble").font(.headline).lineLimit(1).truncationMode(.middle)
                directControls
                HStack {
                    if session.isActive && !session.hasRecordingInProgress {
                        Button("Stop Receiver") { session.stop() }
                    }
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
            .padding(24).frame(width: 544)
        }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Mode", selection: $form.mode) {
                ForEach(RTLOscillatorForm.Mode.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
            }.pickerStyle(.segmented)
            if form.mode == .timed {
                TextField("Duration (ms)", text: $form.durationMS)
                Text("Repeats or trims the pattern to fit the duration. A partial text frame cannot pass CRC.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Picker("Source", selection: $form.source) {
                    ForEach(RTLOscillatorForm.Source.allCases, id: \.self) { kind in Text(kind.rawValue).tag(kind) }
                }
                .disabled(listener.running)
                .onChange(of: form.source) { form.fileError = nil }
                Button(form.showPreview ? "Hide Preview" : "Preview") { form.showPreview.toggle() }
                    .help("Show the predicted frequencies without opening the radio")
            }
        }.disabled(locked)
    }

    private var directControls: some View {
        let center = FrequencyParser.parse(form.center, defaultUnit: .mhz)
        let channel = center.flatMap { try? FundamentalChannel(centerHz: $0) }
        let keyed = center.map { form.keysReference(at: $0) } ?? false
        let usesPilot = !keyed && channel?.tracksPilot(symbolSeconds: form.directSeconds) == true
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Oscillator center")
                TextField("MHz", text: $form.center).monospacedDigit()
                    .accessibilityLabel("Fundamental center in MHz")
                Text("MHz")
                Menu("Presets") {
                    Button("325 MHz · Keyed clock") {
                        form.center = "325.000000"; form.directSeconds = 0.25; form.keyReference = true
                    }
                    Button("325 MHz · Fixed reference") {
                        form.center = "325.000000"; form.directSeconds = 1.5; form.keyReference = false
                    }
                    Button("915 MHz · Direct tones") { form.center = "915.000000"; form.directSeconds = 1.0 / 32 }
                    Button("920 MHz · Direct tones") { form.center = "920.000000"; form.directSeconds = 1.0 / 32 }
                }.fixedSize()
            }.disabled(locked || listener.running)
            Picker("Symbol duration", selection: $form.directSeconds) {
                ForEach(FundamentalText.symbolSeconds, id: \.self) { seconds in
                    if seconds < 1 {
                        let suffix = (seconds < 1.0 / 32 || seconds == 0.1875) ? " · Experimental" : ""
                        let baud = (1 / seconds).formatted(.number.precision(.fractionLength(0...3)))
                        Text("\(baud) baud · \((1000 * seconds).formatted()) ms\(suffix)").tag(seconds)
                    } else {
                        Text("\(seconds.formatted()) s").tag(seconds)
                    }
                }
            }.disabled(locked || listener.running)
            if let center, FundamentalChannel.supportsKeying(centerHz: center, symbolSeconds: form.directSeconds) {
                Toggle("Key the in-band clock with the LO", isOn: $form.keyReference)
                    .disabled(locked || listener.running)
            }
            if channel == nil {
                Text("Enter a valid center with room for all 32 tones.").foregroundStyle(.orange)
            } else if keyed {
                Text("32-FSK · Both the LO and clock line carry text near 325 MHz. Match this setting on the receiver.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(usesPilot
                    ? "32-FSK · In-band reference. Match the center and duration, then listen before sending."
                    : "32-FSK · Direct tones. Match the center and duration. Reception depends on signal strength and clock drift.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            FundamentalListenerView(listener: listener,
                devices: owner == nil ? [device] : workspace.devices.filter {
                    $0.supportsReceive && !ReceiverWorkspacePolicy.overlaps(device, $0)
                }, hardware: workspace.hardware,
                seconds: form.directSeconds, channel: channel, keyReference: keyed)
            if owner != nil {
                HStack {
                    TextField("Text to send", text: $form.message).accessibilityLabel("Fundamental message")
                    Text("\(form.message.utf8.count)/12 bytes").monospacedDigit().foregroundStyle(.secondary)
                    Toggle("Pack A–Z", isOn: $form.compactText)
                        .help("Shorten messages of 4–12 uppercase letters, spaces or . , ? ! Other text uses UTF-8. Requires a receiver with packed text support.")
                }.disabled(locked)
            }
        }
    }

    private var sourceControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Oscillator center (MHz)", text: $form.center).monospacedDigit()
                .accessibilityLabel("Oscillator center in MHz")
            if form.source.usesShift {
                TextField(form.source == .sweep ? "Span (Hz)" : "Shift (Hz)", text: $form.shiftHz)
            }
            switch form.source {
            case .carrier:
                Text("Once holds the carrier for 250 ms.").foregroundStyle(.secondary)
            case .sweep:
                Stepper("\(form.steps) positions", value: $form.steps, in: 2...128)
            case .alternate:
                Text("The PLL alternates between the lower and upper frequencies.").foregroundStyle(.secondary)
            case .morse:
                TextField("Speed (WPM)", text: $form.wordsPerMinute)
                Text("Marks use the higher frequency. Spaces park on the lower frequency.").foregroundStyle(.secondary)
            case .rtty:
                TextField("RTTY (baud)", text: $form.baud)
                Text("ITA2 · 5 data bits · 1.5 stop bits · Mark high").foregroundStyle(.secondary)
            case .fsk:
                Picker("FSK tones", selection: $form.toneCount) {
                    ForEach([2, 4, 8], id: \.self) { count in Text("\(count)").tag(count) }
                }.pickerStyle(.segmented)
                Text("\(Int((1 / form.seconds).rounded()) * form.toneCount.trailingZeroBitCount) bit/s raw · CRC-8 · \(form.message.utf8.count)/12 bytes")
                    .monospacedDigit().foregroundStyle(.secondary)
            case .packet:
                HStack {
                    TextField("From", text: $form.callsign)
                    TextField("To", text: $form.destination)
                }
                Text("AX.25 UI frame with FCS and NRZI over slow direct FSK. Requires a matching decoder.")
                    .foregroundStyle(.secondary)
            case .binary:
                HStack {
                    Picker("Format", selection: $form.format) {
                        ForEach(TXBinarySettings.Format.allCases, id: \.self) { format in Text(format.rawValue).tag(format) }
                    }
                    Button("Open File…") { Task { await loadFile() } }.help("Load 1–512 bytes as hexadecimal data")
                }
                if let error = form.fileError { Text(error).foregroundStyle(.orange) }
            default: EmptyView()
            }
            if form.source.usesMessage {
                TextField(form.source == .binary ? "Payload" : "Message", text: $form.message)
            }
            if ![.carrier, .rtty, .morse].contains(form.source) {
                Picker("Symbol rate", selection: $form.seconds) {
                    ForEach(RTLOscillatorPlan.symbolRatesHz, id: \.self) { rate in
                        let ms = (1_000 / Double(rate)).formatted(.number.precision(.fractionLength(0...4)))
                        let suffix = rate > 128 ? " · Experimental" : ""
                        Text("\(rate) baud · \(ms) ms\(suffix)").tag(1 / Double(rate))
                    }
                }
            }
        }
    }

    private func loadFile() async {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.title = "Load Binary Payload"
        guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return }
        do {
            let hex = try await Task.detached { try RTLOscillatorForm.fileHex(url) }.value
            guard !locked else { return }
            form.format = .hex
            form.message = hex
            form.fileError = nil
        } catch { form.fileError = error.localizedDescription }
    }

    private func actions(_ result: Result<RTLOscillatorPlan, Error>, issue: String?, owner: DuplexController) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if controller.isRunning, let update = controller.progress, update.count > 0 {
                ProgressView(value: Double(update.index + 1), total: Double(update.count))
            }
            if let issue, !owner.canStop {
                Text(issue)
                if session.isActive && !session.hasRecordingInProgress {
                    Button("Stop Receiver") { owner.stopReceiver() }
                }
            } else if case .failure(let error) = result, !owner.canStop {
                Label(error.localizedDescription, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            } else {
                let status = controller.status.isEmpty ? "Ready · Sending checks tuner identity and PLL lock." : controller.status
                Text(status).monospacedDigit().accessibilityLabel("Oscillator status").accessibilityValue(status)
            }
            HStack {
                Button("Return to Receiver", action: dismiss).disabled(owner.canStop)
                Spacer()
                if form.mode == .continuous { owner.holdButton }
                if owner.canStop {
                    Button("Stop") { owner.cancel() }.disabled(controller.isStopping)
                        .keyboardShortcut(".", modifiers: .command)
                } else {
                    Button(form.mode == .continuous ? "Start" : form.source == .direct ? "Send Text" : "Send") {
                        owner.sendOscillator()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!owner.canTransmit)
                    .keyboardShortcut(.return, modifiers: [.command, .shift])
                }
            }
        }
    }

    private func preview(_ plan: RTLOscillatorPlan) -> some View {
        let low = plan.programmedHz.min() ?? plan.centerHz
        let high = plan.programmedHz.max() ?? plan.centerHz
        return GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text(low == high ? "PLL · \(mhz(low)) MHz" : "PLL · \(mhz(low))–\(mhz(high)) MHz")
                    .monospacedDigit().fontWeight(.medium)
                Text("\(plan.positionsHz.count) \(plan.positionsHz.count == 1 ? "step" : "steps") · \(plan.durationSeconds, specifier: "%.4g") s per cycle")
                if plan.isFundamentalText {
                    let packed = plan.positionsHz.count < 42 + 8 * plan.message.utf8.count
                    Text("\(Double(plan.message.utf8.count * 8) / plan.durationSeconds, specifier: "%.3f") text bit/s · \(packed ? "Packed" : "UTF-8") · CRC-16")
                }
                if form.showPreview {
                    let points = plan.programmedHz.prefix(256)
                    Canvas { context, size in
                        var path = Path()
                        let width = size.width / CGFloat(points.count)
                        for (index, hz) in points.enumerated() {
                            let y = low == high ? size.height / 2 : 2 + (size.height - 4) * (high - hz) / (high - low)
                            let point = CGPoint(x: CGFloat(index) * width, y: y)
                            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
                            path.addLine(to: CGPoint(x: point.x + width, y: y))
                        }
                        context.stroke(path, with: .color(.accentColor), lineWidth: 1.5)
                    }.frame(height: 88).background(.background)
                    Text("Predicted LO before clock error · First \(points.count) steps").font(.caption)
                    if plan.toneCount <= 8 {
                        Grid(alignment: .trailing, horizontalSpacing: 16, verticalSpacing: 2) {
                            GridRow {
                                Text("Requested MHz")
                                Text("PLL MHz")
                                Text("4× MHz")
                            }.foregroundStyle(.secondary)
                            ForEach(Set(plan.positionsHz).sorted(), id: \.self) { hz in
                                if let i = plan.positionsHz.firstIndex(of: hz) {
                                    GridRow {
                                        Text(mhz(hz))
                                        Text(mhz(plan.programmedHz[i]))
                                        Text(mhz(plan.programmedHz[i] * 4))
                                    }
                                }
                            }
                        }.font(.callout).monospacedDigit()
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
        }
    }
}
