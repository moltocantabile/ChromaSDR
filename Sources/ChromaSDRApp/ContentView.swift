import Combine
import ChromaSDRCore
import ChromaSDRFeatures
import SwiftUI
import UniformTypeIdentifiers

extension Notification.Name {
    package static let focusActiveFrequency = Notification.Name("ChromaSDR.focusActiveFrequency")
    static let bookmarkActiveFrequency = Notification.Name("ChromaSDR.bookmarkActiveFrequency")
}

package struct ContentView: View {
    private static let recordingExtensions = ["iq", "sigmf-data", "sigmf-meta", "sigmf", "wav"]
    private static let headerHeight: CGFloat = 40
    @StateObject private var workspace: ReceiverWorkspace
    @StateObject private var viewState: ConsoleViewState

    package init(workspace: ReceiverWorkspace = ReceiverWorkspace(), viewState: ConsoleViewState = ConsoleViewState()) {
        _workspace = StateObject(wrappedValue: workspace)
        _viewState = StateObject(wrappedValue: viewState)
    }

    package var body: some View {
        // One native divider spans the title bar and both columns. The child hosts
        // still observe the toolbar's safe area, so only the backgrounds extend up.
        HSplitView {
            if viewState.showsSidebar {
                workspaceSidebar
                    .frame(minWidth: 248, maxWidth: 264)
                    .background(.regularMaterial)
            }
            VStack(spacing: 0) {
                workspaceContent
                Divider()
                statusBar
            }
            .frame(minWidth: 640, minHeight: 480)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .ignoresSafeArea(.container, edges: .top)
        .toolbarBackground(.hidden, for: .windowToolbar)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button(viewState.showsSidebar ? "Hide Sidebar" : "Show Sidebar", systemImage: "sidebar.left") {
                    viewState.showsSidebar.toggle()
                }
                .help(viewState.showsSidebar ? "Hide Sidebar (⌃⌘S)" : "Show Sidebar (⌃⌘S)")
            }
            ToolbarItemGroup {
                Button { openRecording() } label: { Image(systemName: "play.square.stack") }
                    .help("Open I/Q or WAV recording (⌘O)")
                    .accessibilityLabel("Open I/Q or WAV recording")
                Button { viewState.showingDiagnostics = true } label: { Image(systemName: "waveform.path.ecg.rectangle") }
                    .help("Active receiver diagnostics")
                    .accessibilityLabel("Active receiver diagnostics")
                if FeaturePacks.shared.python != nil {
                    Button { viewState.showingScripting = true } label: { Image(systemName: "terminal") }
                        .help("Python console · automate the active receiver or transmitter")
                        .accessibilityLabel("Open Python scripting console")
                }
                if FeaturePacks.shared.control != nil {
                    Button { viewState.showingControlAPI = true } label: { Image(systemName: "server.rack") }
                        .help("Local Control API")
                        .accessibilityLabel("Configure local Control API")
                }
                Button { viewState.showingShortcuts = true } label: { Image(systemName: "keyboard") }
                    .help("Keyboard shortcuts")
                    .accessibilityLabel("Keyboard shortcuts")
            }
        }
        .navigationTitle("ChromaSDR")
        .focusedSceneObject(workspace)
        .focusedSceneObject(viewState)
        .onChange(of: viewState.showingOpenPanel) { _, show in
            if show { viewState.showingOpenPanel = false; openRecording() }
        }
        .sheet(isPresented: $viewState.showingRecordings) {
            if let session = workspace.activeSession {
                RecordingBrowser(directory: session.captureDirectoryURL)
            }
        }
        .sheet(item: $viewState.wavRecording) { WAVPlayerSheet(url: $0.url, autoplay: $0.autoplay) }
        .dropDestination(for: URL.self) { urls, _ in
            guard activeTransmitter == nil, let url = urls.first, url.isFileURL,
                  Self.recordingExtensions.contains(url.pathExtension.lowercased()) else { return false }
            openRecording(url)
            return true
        }
        .onChange(of: workspace.activeSessionID) { _, id in
            if let session = workspace.session(for: id) { viewState.console?.bind(to: session) }
        }
        .sheet(item: $viewState.tool) { tool in
            VStack(alignment: .leading, spacing: 8) {
                Text(tool.name).font(.headline)
                if let session = workspace.activeSession {
                    ToolView(tool: tool, display: session.display, session: session)
                }
                HStack {
                    Spacer()
                    Button("Done") { viewState.tool = nil }.keyboardShortcut(.cancelAction)
                }
            }.padding(16)
        }
        .sheet(isPresented: $viewState.showingDiagnostics) { diagnosticsSheet }
        .sheet(isPresented: $viewState.showingShortcuts) { shortcutsSheet }
        .sheet(isPresented: $viewState.showingScripting) {
            if let session = workspace.activeSession {
                viewState.console(for: session)?.sheet(summary: contextSummary) {
                    viewState.showingScripting = false
                }
            }
        }
        .sheet(isPresented: $viewState.showingControlAPI) {
            FeaturePacks.shared.control?(workspace) {
                viewState.showingControlAPI = false
            }
        }
        .sheet(item: $viewState.radioConnection) { session in
            RemoteSourceSheet(workspace: workspace, session: session, transmitter: viewState.transmitters[session.id],
                              onTransmitter: {
                viewState.radioConnection = nil
                viewState.showTransmitter(session, in: workspace)
            }) {
                viewState.radioConnection = nil
            }
        }
        .sheet(isPresented: $viewState.showingFrequencyManager) {
            if let session = workspace.activeSession {
                FrequencyManagerSheet(session: session)
            }
        }
        .onDisappear {
            viewState.pendingOpen?.cancel()
            for transmitter in viewState.transmitters.values { transmitter.cancel() }
            Task { await workspace.shutdownAll() }
        }
    }

    private func openRecording() {
        guard let window = NSApp.mainWindow ?? NSApp.keyWindow, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Open Recording"
        panel.message = "Select .iq with JSON, SigMF data or metadata, audio .wav, or WAV-IQ with JSON or an SDRangel auxi header."
        panel.directoryURL = workspace.activeSession?.captureDirectoryURL
        panel.allowedContentTypes = Self.recordingExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.beginSheetModal(for: window) { result in
            guard result == .OK, let url = panel.url else { return }
            // Finish the file panel's event before attaching the player to this window.
            DispatchQueue.main.async { openRecording(url, in: window) }
        }
    }

    private func openRecording(_ url: URL, in owner: NSWindow? = nil) {
        guard let window = owner ?? NSApp.mainWindow ?? NSApp.keyWindow else { return }
        viewState.pendingOpen?.cancel()
        viewState.pendingOpen = Task {
            let isAudio = await recordingUsesAudioPlayer(url)
            guard !Task.isCancelled, window.isVisible else { return }
            if isAudio {
                viewState.wavRecording = RecordingSelection(url: url)
            } else {
                RecordingPlayer.present(url: url, in: window)
            }
        }
    }

    private var activeTransmitter: DuplexController? { viewState.transmitters[workspace.activeSessionID] }

    private func pane(_ session: ReceiverSession) -> some View {
        let transmitter = viewState.transmitters[session.id]
        let number = workspace.paneNumber(for: session.id) ?? 1
        let active = session.id == workspace.activeSessionID
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                if workspace.sessions.count > 1 {
                    Text("Pane \(number)").font(.caption.weight(.medium))
                        .foregroundStyle(active ? Color.accentColor : .secondary)
                }
                Picker("Pane \(number) mode", selection: Binding(
                    get: { transmitter != nil },
                    set: { transmitting in
                        workspace.activate(session)
                        if transmitting { viewState.showTransmitter(session, in: workspace) }
                        else { Task { await viewState.showReceiver(session) } }
                    }
                )) {
                    Text("Receiver").tag(false)
                    Text("Transmitter").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 240)
                Spacer(minLength: 0)
                if transmitter == nil {
                    Button {
                        workspace.activate(session)
                        NotificationCenter.default.post(name: .focusActiveFrequency, object: session)
                    } label: { Image(systemName: "textformat") }
                    .help("Focus frequency (⌘F)").accessibilityLabel("Focus frequency")
                    Button {
                        workspace.activate(session)
                        session.saveBookmark()
                    } label: { Image(systemName: "bookmark") }
                    .help("Bookmark frequency (⌘B)").accessibilityLabel("Bookmark frequency")
                }
                if !viewState.showsSidebar && workspace.canAddPane {
                    Button { workspace.addSession() } label: { Image(systemName: "plus.rectangle.on.rectangle") }
                        .help("Add pane").accessibilityLabel("Add pane")
                }
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 12)
            .frame(height: Self.headerHeight)
            .background(.bar)
            Divider()
            if let transmitter {
                DuplexPane(session: transmitter.session, workspace: workspace, controller: transmitter, connectRadio: {
                    viewState.connectRadio(session, in: workspace)
                }) {
                    Task { await viewState.showReceiver(session, acknowledgeFailure: true) }
                }
                .simultaneousGesture(TapGesture().onEnded { workspace.activate(session) })
            } else {
                ReceiverPane(
                    session: session,
                    workspace: workspace,
                    connectRemote: { viewState.connectRadio(session, in: workspace) },
                    browseRecordings: {
                        workspace.activate(session)
                        viewState.showingRecordings = true
                    },
                    showTransmitter: { viewState.showTransmitter(session, in: workspace) }
                ) {
                    viewState.wavRecording = RecordingSelection(url: $0, autoplay: true)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(workspace.closingSessionIDs.contains(session.id))
        .id(session.id)
    }

    @ViewBuilder
    private var workspaceContent: some View {
        if workspace.layout == .single || workspace.sessions.count == 1 {
            if let session = workspace.activeSession { pane(session) }
        } else {
            GeometryReader { geometry in
                let panes = WorkspacePaneLayout(mode: workspace.layout, size: geometry.size, count: workspace.sessions.count)
                ScrollViewReader { proxy in
                    ScrollView(panes.axes) {
                        panes {
                            ForEach(workspace.sessions) { session in
                                pane(session)
                                    .overlay(alignment: .trailing) { HStack(spacing: 0) { Divider() } }
                                    .overlay(alignment: .bottom) { Divider() }
                            }
                        }
                    }
                    .onChange(of: workspace.activeSessionID, initial: true) { _, id in
                        if !panes.axes.isEmpty { proxy.scrollTo(id) }
                    }
                }
            }
        }
    }

    private var workspaceSidebar: some View {
        VStack(spacing: 0) {
            HStack {
                sidebarHeading("WORKSPACE", symbol: "rectangle.3.group")
                Spacer()
                Button { Task { await viewState.refreshDevices(in: workspace) } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless).help("Refresh devices (⌘R)").accessibilityLabel("Refresh devices")
            }
            .padding(.horizontal, 16)
            .frame(height: Self.headerHeight)
            .background(.bar)
            Divider()
            sidebar
        }
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Layout", selection: Binding(get: { workspace.layout }, set: { workspace.selectLayout($0) })) {
                        ForEach(WorkspaceLayout.allCases) { layout in
                            Label(layout.title, systemImage: layout.symbol).tag(layout)
                        }
                    }
                    .labelsHidden().accessibilityLabel("Workspace layout")
                    .disabled(!workspace.closingSessionIDs.isEmpty)
                    .help("Show one pane or arrange panes in columns, rows or a grid.")
                    Toggle("Linked Tuning", isOn: $workspace.linkedTuning)
                        .toggleStyle(.switch).controlSize(.small)
                        .disabled(!viewState.transmitters.isEmpty)
                    Text(viewState.transmitters.isEmpty
                         ? "Tune receiver centers together. Each driver reports its own limits."
                         : "Receiver and transmitter frequencies are independent.")
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button { workspace.addSession() } label: { Label("Add Pane", systemImage: "plus") }
                        .disabled(!workspace.canAddPane)
                        .help("Add a pane for a receiver, a recording or a transmitter")
                    if let source = workspace.activeSession, viewState.canPair(source, in: workspace) {
                        Button { viewState.addTransmitter(for: source, in: workspace) } label: {
                            Label("Add Transmitter Pane", systemImage: "antenna.radiowaves.left.and.right")
                        }
                        .help("Keep this receiver visible and share its radio with a separate transmitter pane")
                    }
                    RadioConnectionButton(workspace: workspace, state: viewState)
                    Button { viewState.showingRecordings = true } label: {
                        Label("Recordings", systemImage: "waveform")
                    }
                    .help("Browse saved recordings (⇧⌘O)")
                    Button { viewState.showingFrequencyManager = true } label: {
                        Label("Frequency Manager…", systemImage: "list.bullet.rectangle")
                    }
                    .disabled(activeTransmitter != nil)
                    .help("Manage grouped bookmarks, notes, tags and channel bandwidth (⌘L)")
                }
                Divider()
                if workspace.sessions.count > 1 {
                    VStack(alignment: .leading, spacing: 4) {
                        sidebarHeading("PANES", symbol: "rectangle.2.split")
                        ForEach(workspace.sessions) { session in
                            SessionContent(session: session) { snapshot in
                                sessionRow(session, snapshot: snapshot)
                            }
                        }
                    }
                    Divider()
                }
                if let session = workspace.activeSession, activeTransmitter == nil {
                    SessionContent(session: session) { snapshot in
                        VStack(alignment: .leading, spacing: 8) {
                            sidebarHeading("BOOKMARKS", symbol: "bookmark")
                            if snapshot.bookmarks.isEmpty {
                                Text("Bookmarks are shared across panes.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            ForEach(snapshot.bookmarks.prefix(12)) { bookmark in
                                Button { session.recallBookmark(bookmark) } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(bookmark.name).font(.callout).lineLimit(1)
                                        Text("\(formatHz(bookmark.frequency)) · \(bookmark.mode.title)")
                                            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.plain)
                            }
                            if snapshot.bookmarks.count > 12 {
                                Button("Show All…") { viewState.showingFrequencyManager = true }
                            }
                            Button { session.saveBookmark() } label: { Label("Bookmark Frequency", systemImage: "plus") }
                                .help("Bookmark frequency (⌘B)")
                        }
                    }
                    .id(session.id)
                }
            }
            .padding(16)
        }
    }

    private func sessionRow(_ session: ReceiverSession, snapshot: SessionSnapshot) -> some View {
        let number = workspace.paneNumber(for: session.id) ?? 1
        let transmitter = viewState.transmitters[session.id]
        let device = transmitter == nil ? snapshot.device : transmitter?.selectedRadio
        let deviceTitle = device?.receiverTitle(in: workspace.devices) ?? (transmitter == nil ? "No receiver" : "No transmitter")
        let selected = workspace.activeSessionID == session.id
        return HStack(spacing: 8) {
            Button { workspace.activate(session) } label: {
                HStack(spacing: 8) {
                    if transmitter != nil {
                        Image(systemName: "antenna.radiowaves.left.and.right").accessibilityLabel("Transmitter")
                    } else {
                        Circle().fill(snapshot.color).frame(width: 7, height: 7)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            if snapshot.monitored {
                                Image(systemName: "speaker.wave.2.fill")
                                    .foregroundStyle(Color.accentColor)
                                    .accessibilityLabel("Speaker source")
                            }
                            Text("Pane \(number) · \(deviceTitle)").fontWeight(.medium).lineLimit(1)
                        }
                        if let transmitter {
                            TransmitterStatus(controller: transmitter)
                        } else {
                            Text("\(formatHz(snapshot.frequencyHz)) · \(snapshot.modeTitle)")
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if !selected, let percent = snapshot.slowReceivePercent {
                            Label("Slow RX · \(percent)%", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(device?.name ?? deviceTitle)
            .accessibilityValue(transmitter == nil ? snapshot.shortStatus(in: workspace.devices) : "")
            .accessibilityAddTraits(selected ? .isSelected : [])
            if workspace.closingSessionIDs.contains(session.id) {
                ProgressView().controlSize(.mini)
            } else if workspace.sessions.count > 1 {
                Button {
                    Task { await viewState.closePane(session, in: workspace) }
                } label: {
                    Image(systemName: "xmark").font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Close pane")
                .accessibilityLabel("Close pane \(number)")
            }
        }
        .padding(8)
        .background(selected ? Color.accentColor.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            if let session = workspace.activeSession {
                SessionContent(session: session) { snapshot in
                    if workspace.sessions.count > 1, let number = workspace.paneNumber(for: session.id) {
                        Text("Pane \(number)").fontWeight(.semibold)
                    }
                    if let transmitter = activeTransmitter {
                        TransmitterFooter(controller: transmitter)
                    } else {
                        ReceiverFooter(snapshot: snapshot, sensing: session.sensing)
                    }
                    Spacer(minLength: 0)
                    if workspace.linkedTuning && workspace.sessions.count > 1 {
                        Label("Linked", systemImage: "link")
                    }
                    if let capture = snapshot.capture {
                        Label(capture, systemImage: "record.circle.fill").foregroundStyle(.red)
                    }
                    if snapshot.monitored || (activeTransmitter == nil && !workspace.sessions.contains(where: { $0.isMonitoringAudio })) {
                        Text(snapshot.audio)
                    }
                    ForEach(workspace.sessions.filter { $0.id != session.id }) { other in
                        SessionContent(session: other) { alternate in
                            let number = workspace.paneNumber(for: other.id) ?? 1
                            if let capture = alternate.capture {
                                Label("Pane \(number) · \(capture)", systemImage: "record.circle.fill").foregroundStyle(.red)
                            }
                            if alternate.monitored { Text("Pane \(number) · \(alternate.audio)") }
                        }
                    }
                }
                .id(session.id)
            }
        }
        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, minHeight: 32)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Active pane status")
    }

    private var contextSummary: String {
        guard let session = workspace.activeSession else { return "No active receiver" }
        if let tx = activeTransmitter {
            if let lo = tx.oscillator { return "RTL Oscillator · " + (lo.status.isEmpty ? "Ready" : lo.status) }
            return "Transmitter · \(tx.selectedRadio?.name ?? "No radio") · \(tx.form.kind.rawValue) · \(tx.form.txMHz) MHz"
        }
        return "Pane \(workspace.paneNumber(for: session.id) ?? 1) · \(session.selectedDevice?.receiverTitle(in: workspace.devices) ?? "No receiver") · \(formatHz(session.configuration.centerFrequency)) · \(formatHz(session.configuration.sampleRate)) · \(session.vfoSet?.slices.count ?? 1) VFO\(session.isMultiSlice ? "s" : "")"
    }

    private var diagnosticsSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Receiver Diagnostics", systemImage: "waveform.path.ecg.rectangle").font(.headline)
                Spacer()
                Button("Done") { viewState.showingDiagnostics = false }.keyboardShortcut(.defaultAction)
            }
            if let session = workspace.activeSession {
                ScrollView {
                    SpectrumContent(display: session.display) { display in
                        Text(display.diagnostics).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(16)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(24)
        .frame(width: 540, height: 380)
    }

    private var shortcutsSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Keyboard Shortcuts").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 32, verticalSpacing: 12) {
                shortcutRow("Show Receiver", "⌃ ⌘ R")
                shortcutRow("Show Transmitter", "⌃ ⌘ T")
                shortcutRow("Toggle sidebar", "⌃ ⌘ S")
                shortcutRow("Start / stop active receiver", "Space")
                shortcutRow("Open recording", "⌘ O")
                shortcutRow("Browse recordings", "⇧ ⌘ O")
                shortcutRow("Record WAV audio", "⇧ ⌘ R")
                shortcutRow("Capture I/Q", "⇧ ⌘ I")
                shortcutRow("Arm or cancel clip", "⇧ ⌘ C")
                shortcutRow("Refresh devices", "⌘ R")
                shortcutRow("Focus active frequency", "⌘ F")
                shortcutRow("Tune one step", "↑ → / ↓ ←")
                shortcutRow("Tune ten steps", "⇧ + arrows")
                if FeaturePacks.shared.analysis != nil { shortcutRow("Signal analysis", "⌃ ⌘ A") }
                shortcutRow("Signal processing", "⌃ ⌘ P")
                shortcutRow("Bookmark active frequency", "⌘ B")
                shortcutRow("Open frequency manager", "⌘ L")
                if FeaturePacks.shared.python != nil {
                    shortcutRow("Run Python", "⌘ Return")
                    shortcutRow("Stop waiting for Python", "⌘ .")
                }
            }
            Button("Done") { viewState.showingShortcuts = false }.keyboardShortcut(.defaultAction)
        }
        .padding(24)
        .frame(width: 380)
    }

    private func shortcutRow(_ title: String, _ keys: String) -> some View {
        GridRow {
            Text(title)
            Text(keys).monospacedDigit().foregroundStyle(.secondary)
        }
    }

    private func sidebarHeading(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }
}

// Keep one view identity per pane while resizing or changing the split direction.
// The outer scroll view only takes an axis if the controls would otherwise be clipped.
package struct WorkspacePaneLayout: Layout {
    package let columns: Int
    package let rows: Int
    package let axes: Axis.Set
    private let extent: CGSize

    package init(mode: WorkspaceLayout, size: CGSize, count: Int) {
        let count = max(1, count)
        switch mode {
        case .single, .rows: columns = 1
        case .columns: columns = count
        case .grid:
            let ideal = Int(ceil(sqrt(Double(count))))
            columns = min(ideal, max(1, Int(size.width / 320)))
        }
        rows = (count + columns - 1) / columns
        extent = CGSize(width: max(size.width, 320 * CGFloat(columns)), height: max(size.height, 260 * CGFloat(rows)))
        var scroll: Axis.Set = []
        if extent.width > size.width { scroll.insert(.horizontal) }
        if extent.height > size.height { scroll.insert(.vertical) }
        axes = scroll
    }

    package func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { extent }

    package func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let height = bounds.height / CGFloat(rows)
        for (index, view) in subviews.enumerated() {
            let row = index / columns
            let width = bounds.width / CGFloat(min(columns, subviews.count - row * columns))
            let point = CGPoint(x: bounds.minX + CGFloat(index % columns) * width, y: bounds.minY + CGFloat(row) * height)
            view.place(at: point, anchor: .topLeading, proposal: ProposedViewSize(width: width, height: height))
        }
    }
}

private struct TransmitterFooter: View {
    @ObservedObject var controller: DuplexController

    var body: some View {
        TransmitterStatus(controller: controller).fixedSize()
        if controller.selectedRadio == nil {
            Text("No transmitter selected")
        } else if let lo = controller.oscillator {
            Text(lo.status.isEmpty ? "RTL Oscillator · R820T/2" : lo.status)
        } else if let plan = controller.plan {
            let config = plan.configuration
            Text("\(plan.signal.kind.rawValue) · \(plan.frequencyLabel)")
            Text(String(format: "%@ · %@ · Gain %.2f dB", plan.path.rawValue, plan.durationLabel, config.attenuationDB))
                .layoutPriority(-1)
        } else {
            Text("Check transmitter settings").foregroundStyle(.orange)
        }
    }
}

private struct ReceiverFooter: View {
    let snapshot: SessionSnapshot
    let sensing: SensingDisplay
    @StateObject private var feedback = Feedback()

    private final class Feedback: ObservableObject {
        @Published var text: String?
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(snapshot.color).frame(width: 7, height: 7)
            Text(snapshot.stateTitle).fontWeight(.medium).foregroundStyle(.primary)
        }
        .fixedSize(horizontal: !snapshot.scanning, vertical: true)
        .help(snapshot.error ?? snapshot.status)
        .onChange(of: snapshot.notice) { _, notice in feedback.text = notice }
        .task(id: feedback.text) {
            guard feedback.text != nil else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            feedback.text = nil
        }
        if let percent = snapshot.slowReceivePercent {
            Label("Slow RX · \(percent)%", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .help("Open Receiver Diagnostics for the processed sample rate. Check the radio connection or select a lower rate.")
        }
        if snapshot.device != nil, !snapshot.scanning {
            Text(snapshot.channel)
                .help("Selected VFO · receiver center \(formatHz(snapshot.centerHz))")
        }
        Group {
            if let error = snapshot.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red).accessibilityLabel(error).help(error)
            } else if let text = feedback.text, !snapshot.scanning {
                Text(text).help(text)
            } else if !snapshot.scanning, snapshot.device != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        Text(snapshot.settings)
                        if snapshot.phase == .receiving { FooterNoiseFloor(sensing: sensing) }
                    }
                    Text(snapshot.settings)
                    Text(snapshot.sampleRate)
                    Color.clear.frame(width: 0, height: 0)
                }
                .help(snapshot.settings)
            }
        }
        .layoutPriority(-1)
    }
}

/// Read the existing sensing result without re-sorting FFT bins on the main thread.
private struct FooterNoiseFloor: View {
    @ObservedObject var sensing: SensingDisplay

    var body: some View {
        if let report = sensing.snapshot?.signalStatistics, report.noiseFloorDBFS.isFinite {
            Text(String(format: "Floor %.1f dBFS", report.noiseFloorDBFS))
        }
    }
}

package struct SessionSnapshot: Equatable {
    let device: DeviceDescriptor?
    let phase: ReceiverSession.Phase
    let centerHz: Double
    let frequencyHz: Double
    let modeTitle: String
    let vfo: Int
    let vfoCount: Int
    let rateHz: Double
    let gainDB: Double?
    let fftSize: Int
    let squelch: Double
    let scanning: Bool
    let bookmarks: [Bookmark]
    let status: String
    let error: String?
    let slowReceivePercent: Int?
    package let audio: String
    let monitored: Bool
    package let capture: String?

    package var stateTitle: String {
        if scanning { return "Scanning" }
        if device == nil { return "No receiver" }
        switch phase {
        case .idle: return "Stopped"
        case .connecting: return "Connecting"
        case .receiving: return "Receiving"
        }
    }

    // Device and transport details remain available in the state tooltip. Only
    // show a temporary message for an action whose result isn't already visible.
    package var notice: String? {
        guard let device, error == nil, !scanning, phase != .connecting, capture == nil else { return nil }
        switch status {
        case "Choose a receiver and press Start.", "Receiver stopped.",
             "\(device.name) selected.", "Receiving \(device.name)": return nil
        default: return status
        }
    }

    package var channel: String {
        let slice = vfoCount == 1 ? "VFO" : "VFO \(vfo)/\(vfoCount)"
        return "\(slice) · \(formatHz(frequencyHz)) · \(modeTitle)"
    }

    var sampleRate: String { String(format: "%.9g MS/s", rateHz / 1e6) }

    package var settings: String {
        let gain = gainDB.map { String(format: "Gain %g dB", $0) } ?? "AGC"
        return "\(sampleRate) · \(gain) · FFT \(fftSize) · " + String(format: "Squelch %.0f dBFS", squelch)
    }

    func shortStatus(in devices: [DeviceDescriptor]) -> String {
        guard let device else { return status }
        return status.replacingOccurrences(of: device.name, with: device.receiverTitle(in: devices))
    }

    @MainActor package init(_ session: ReceiverSession) {
        device = session.selectedDevice
        phase = session.phase
        centerHz = session.configuration.centerFrequency
        frequencyHz = session.selectedVFOSlice?.centerFrequencyHz ?? session.configuration.centerFrequency
        modeTitle = session.sstvSelected ? "SSTV" : (session.selectedVFOSlice?.mode ?? session.configuration.demodulationMode).title
        vfo = session.selectedVFONumber
        vfoCount = session.vfoSet?.slices.count ?? 1
        rateHz = session.configuration.sampleRate
        gainDB = session.configuration.gainDB
        fftSize = session.configuration.fftSize
        squelch = session.selectedVFOSlice?.squelchDBFS ?? session.configuration.squelchDBFS
        scanning = session.isScanning
        bookmarks = session.bookmarks
        status = session.statusMessage
        error = session.errorMessage
        slowReceivePercent = session.slowReceivePercent
        monitored = session.isMonitoringAudio
        audio = monitored && session.volume == 0 ? "Audio muted" : session.audioStatus
        var captures: [String] = []
        if session.isCapturing { captures.append("I/Q") }
        if session.isRecordingAudio { captures.append("WAV") }
        if session.clipArmed || session.clipSaving { captures.append(session.clipArmed ? "Clip armed" : "Saving clip") }
        if session.motionArmed { captures.append("Motion armed") }
        capture = captures.isEmpty ? nil : captures.joined(separator: " + ")
    }

    var color: Color {
        if scanning || error != nil { return .orange }
        switch phase {
        case .receiving: return slowReceivePercent == nil ? .green : .orange
        case .connecting: return .orange
        case .idle: return .secondary.opacity(0.5)
        }
    }
}

/// Keep spectrum, audio meter and decoder events from redrawing workspace navigation.
@MainActor
private final class SessionSummary: ObservableObject {
    @Published private(set) var snapshot: SessionSnapshot
    private var subscription: AnyCancellable?

    init(_ session: ReceiverSession) {
        snapshot = SessionSnapshot(session)
        subscription = session.objectWillChange
            .throttle(for: .milliseconds(100), scheduler: DispatchQueue.main, latest: true)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak session] _ in
                guard let self, let session else { return }
                let next = SessionSnapshot(session)
                if self.snapshot != next { self.snapshot = next }
            }
    }
}

private struct SessionContent<Content: View>: View {
    @StateObject private var summary: SessionSummary
    let content: (SessionSnapshot) -> Content

    init(session: ReceiverSession, @ViewBuilder content: @escaping (SessionSnapshot) -> Content) {
        _summary = StateObject(wrappedValue: SessionSummary(session))
        self.content = content
    }

    var body: some View { content(summary.snapshot) }
}

private struct RadioConnectionButton: View {
    @ObservedObject var workspace: ReceiverWorkspace
    @ObservedObject var state: ConsoleViewState

    var body: some View {
        if let session = workspace.activeSession {
            if let transmitter = state.transmitters[session.id] {
                TransmitterButton(controller: transmitter) { state.connectRadio(session, in: workspace) }
            } else {
                Button("Connect Radio…", systemImage: "network") { state.connectRadio(session, in: workspace) }
                    .disabled(state.transmitters.values.contains { $0.session === session })
                    .help("Connect to a SoapySDR radio, rtl_tcp server or SpyServer")
            }
        }
    }

    private struct TransmitterButton: View {
        @ObservedObject var controller: DuplexController
        let connect: () -> Void
        var body: some View {
            Button("Connect Radio…", systemImage: "network", action: connect)
                .disabled(!controller.canConnectRadio)
                .help("Choose a SoapySDR transmitter")
        }
    }
}

struct WorkspaceCommands: Commands {
    @ObservedObject private var tools = ToolStore.shared
    @FocusedObject private var workspace: ReceiverWorkspace?
    @FocusedObject private var state: ConsoleViewState?

    private var activeTransmitter: DuplexController? {
        guard let id = workspace?.activeSessionID else { return nil }
        return state?.transmitters[id]
    }

    var body: some Commands {
        CommandGroup(before: .toolbar) {
            Button(state?.showsSidebar == false ? "Show Sidebar" : "Hide Sidebar") {
                state?.showsSidebar.toggle()
            }
            .keyboardShortcut("s", modifiers: [.control, .command])
            .disabled(state == nil)
        }
        CommandGroup(replacing: .newItem) {
            Button("Open Recording…") { state?.showingOpenPanel = true }
                .keyboardShortcut("o")
            Button("Recordings…") { state?.showingRecordings = true }
                .keyboardShortcut("o", modifiers: [.shift, .command])
        }
        CommandMenu("Plugins") {
            ForEach(tools.tools.filter(\.enabled)) { tool in
                Button(tool.info.name) {
                    do { state?.tool = try tools.open(tool.id) }
                    catch { NSAlert(error: error).runModal() }
                }.disabled(state == nil || workspace?.activeSession == nil || activeTransmitter != nil)
            }
            if !tools.tools.isEmpty { Divider() }
            Button("Install Plugin…") { PluginActions.install(in: tools) }
            ManagePluginsButton()
        }
        CommandMenu("Receiver") {
            Button("Show Receiver") {
                if let session = workspace?.activeSession { Task { await state?.showReceiver(session) } }
            }
            .keyboardShortcut("r", modifiers: [.command, .control])
            Button("Show Transmitter") {
                if let workspace, let session = workspace.activeSession {
                    state?.showTransmitter(session, in: workspace)
                }
            }
            .keyboardShortcut("t", modifiers: [.command, .control])
            Button("Stop Transmitter") { activeTransmitter?.cancel() }
                .disabled(activeTransmitter == nil)
            if let workspace, let session = workspace.activeSession, activeTransmitter == nil {
                RTLOscillatorButton(session: session, workspace: workspace) { state?.showTransmitter(session, in: workspace) }
            }
            if FeaturePacks.shared.python != nil {
                Button("Python Console…") { state?.showingScripting = true }
                    .disabled(state == nil)
            }
            Divider()
            Button("Start or Stop Receiver") {
                guard let workspace, let session = workspace.activeSession,
                      activeTransmitter == nil, !session.isScanning, session.phase != .connecting else { return }
                if session.isActive { session.stop() } else { workspace.start(session) }
            }
            .keyboardShortcut(.space, modifiers: [])
            .disabled(activeTransmitter != nil || workspace?.activeSession?.selectedDevice?.supportsReceive == false)
            Button("Focus Frequency") {
                NotificationCenter.default.post(name: .focusActiveFrequency, object: workspace?.activeSession)
            }
            .keyboardShortcut("f")
            .disabled(activeTransmitter != nil)
            Button("Bookmark Frequency") { workspace?.activeSession?.saveBookmark() }
                .keyboardShortcut("b")
                .disabled(activeTransmitter != nil)
            Button("Frequency Manager…") { state?.showingFrequencyManager = true }
                .keyboardShortcut("l")
                .disabled(activeTransmitter != nil)
            Divider()
            Button("Refresh Devices") {
                if let workspace, let state { Task { await state.refreshDevices(in: workspace) } }
            }
                .keyboardShortcut("r")
            if let workspace, let state { RadioConnectionButton(workspace: workspace, state: state) }
            Button("Keyboard Shortcuts") { state?.showingShortcuts = true }
                .keyboardShortcut("/")
        }
    }
}

@MainActor
package final class ConsoleViewState: ObservableObject {
    package init() {}
    @Published var tool: OpenTool?
    @Published package var showsSidebar = AppPreferences.shared.sidebar
    var pendingOpen: Task<Void, Never>?
    @Published var wavRecording: RecordingSelection?
    @Published var showingOpenPanel = false
    @Published var showingRecordings = false
    @Published var showingDiagnostics = false
    @Published var showingShortcuts = false
    @Published var showingScripting = false
    private(set) var console: (any ScriptConsole)?

    func console(for session: ReceiverSession) -> (any ScriptConsole)? {
        if console == nil { console = FeaturePacks.shared.python?(session) }
        return console
    }

    @Published var showingControlAPI = false
    @Published package var radioConnection: ReceiverSession?
    @Published var showingFrequencyManager = false
    @Published package private(set) var transmitters: [UUID: DuplexController] = [:]

    package func connectRadio(_ session: ReceiverSession, in workspace: ReceiverWorkspace) {
        guard workspace.session(for: session.id) === session, !workspace.closingSessionIDs.contains(session.id),
              transmitters[session.id]?.canConnectRadio != false,
              !transmitters.values.contains(where: { $0.isPaired && $0.session === session }) else { return }
        workspace.activate(session)
        radioConnection = session
    }

    package func refreshDevices(in workspace: ReceiverWorkspace) async {
        if let transmitter = transmitters[workspace.activeSessionID] {
            await transmitter.refreshDevices()
        } else {
            await workspace.refreshDevices()
        }
    }

    func canPair(_ receiver: ReceiverSession, in workspace: ReceiverWorkspace) -> Bool {
        workspace.canAddPane && workspace.session(for: receiver.id) === receiver
            && receiver.selectedDevice?.supportsDuplexMonitor == true && transmitters[receiver.id] == nil
            && !transmitters.values.contains(where: { $0.session === receiver })
    }

    package func addTransmitter(for receiver: ReceiverSession, in workspace: ReceiverWorkspace) {
        guard canPair(receiver, in: workspace) else { return }
        workspace.addSession()
        guard let pane = workspace.activeSession, pane !== receiver else { return }
        // The new view uses the receiver's stream and must not reserve another USB device.
        pane.selectDevice(nil)
        installTransmitter(in: pane, using: receiver, workspace: workspace)
    }

    package func showTransmitter(_ session: ReceiverSession, in workspace: ReceiverWorkspace) {
        guard workspace.session(for: session.id) === session, transmitters[session.id] == nil,
              !workspace.closingSessionIDs.contains(session.id) else { return }
        if let existing = transmitters.values.first(where: { $0.session === session }) {
            workspace.activate(existing.pane)
            return
        }
        if session.selectedDevice == nil, !session.isActive, !session.isScanning {
            let available = workspace.sessions.filter { canPair($0, in: workspace) }
            if available.count == 1, let receiver = available.first {
                installTransmitter(in: session, using: receiver, workspace: workspace)
                return
            }
        }
        installTransmitter(in: session, using: session, workspace: workspace)
    }

    private func installTransmitter(in pane: ReceiverSession, using receiver: ReceiverSession, workspace: ReceiverWorkspace) {
        pane.oscillator?.closePanel()
        workspace.linkedTuning = false
        workspace.activate(pane)
        let transmitter = DuplexController(session: receiver, workspace: workspace, pane: pane)
        pane.scriptTransmitter = transmitter
        pane.isPairedTransmitterPane = transmitter.isPaired
        transmitter.enterMode()
        transmitters[pane.id] = transmitter
    }

    package func showReceiver(_ session: ReceiverSession, acknowledgeFailure: Bool = false) async {
        guard let transmitter = transmitters[session.id] else { return }
        let acknowledged = acknowledgeFailure && transmitter.txOffReport?.txOffVerified == false
        await transmitter.endMode()
        guard transmitters[session.id] === transmitter,
              acknowledged || transmitter.txOffReport?.txOffVerified != false else { return }
        transmitter.restoreReceiver()
        session.scriptTransmitter = nil
        session.isPairedTransmitterPane = false
        transmitters.removeValue(forKey: session.id)
    }

    package func closePane(_ session: ReceiverSession, in workspace: ReceiverWorkspace) async {
        if let shared = transmitters.values.first(where: { $0.session === session && $0.isPaired }) {
            shared.preventReceiverRestart()
            await showReceiver(shared.pane)
            guard transmitters[shared.pane.id] == nil else { return }
        }
        await showReceiver(session)
        guard transmitters[session.id] == nil else { return }
        await workspace.removeSession(session.id)
    }
}

package func formatHz(_ hz: Double) -> String {
    if hz >= 1_000_000_000 { return String(format: "%.6f GHz", hz / 1e9) }
    if hz >= 1_000_000 { return String(format: "%.6f MHz", hz / 1e6) }
    if hz >= 1_000 { return String(format: "%.3f kHz", hz / 1e3) }
    return String(format: "%.0f Hz", hz)
}

package func formatFrequencySpan(_ hz: Double) -> String {
    if hz >= 1_000_000 { return String(format: "%.3f MHz", hz / 1e6) }
    return String(format: "%.0f kHz", hz / 1e3)
}

func formattedFrequency(_ hz: Double) -> String { String(format: "%.6f", hz / 1e6) }
