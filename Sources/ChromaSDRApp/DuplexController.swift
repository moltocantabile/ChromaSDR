import Combine
import ChromaSDRCore
import ChromaSDRHardware
import ChromaSDRFeatures
import ChromaSDRScripting
import SwiftUI

package protocol TXMicrophoneCapture: Sendable {
    var audio: TXLiveAudio { get }
    func stop()
}

extension TXMicrophone: TXMicrophoneCapture {}

@MainActor
package final class DuplexController: ObservableObject {
    enum Stage: String {
        case idle = "TX off", refreshing = "Refreshing…", preparing = "Preparing…", previewing = "Previewing…"
        case transmitting = "Transmitting", stopping = "Stopping…", stopped = "Stopped", failed = "Error"
    }

    @Published package var form: DuplexLabForm {
        didSet {
            guard form != oldValue else { return }
            readback = nil
            observation = nil
            notice = nil
            progress = nil
            previewSpectrum = nil
            if stage == .previewing { cancelPreview() }
            if !controlsLocked {
                error = nil
                stage = .idle
            }
            if canStop { cancel("Settings changed. Transmission canceled.") }
        }
    }
    @Published private(set) var stage: Stage = .idle
    @Published private(set) var readback: TXReadback?
    @Published package private(set) var error: String?
    @Published private(set) var notice: String?
    @Published package private(set) var txOffReport: TXOffReport?
    @Published package private(set) var observation: String?
    private var monitorGainDB: Double?
    private var pilotStatus: String?
    private(set) var stoppedLabel = "TX off verified"
    @Published package private(set) var progress: TXStreamProgress?
    @Published package private(set) var previewSpectrum: SpectrumSlice?
    @Published private var pushToTalkID: UUID?
    private var streamMeter: TXStreamMeter?
    private var meterTask: Task<Void, Never>?
    package var openMicrophone: @Sendable () async throws -> any TXMicrophoneCapture = {
        try await TXMicrophone.start()
    }
    private var openingMicrophone: Task<any TXMicrophoneCapture, Error>?
    private var microphone: (any TXMicrophoneCapture)?
    private var monitor: (receiver: DuplexToneMonitor, before: DuplexToneMonitor.Peak)?
    private var generation = UUID()
    private var requiresShutdownReport = false
    private var shutdownTask: Task<Void, Never>?
    @Published private var scriptTask: Task<[String], Error>?
    private var scriptID: UUID?
    private var previousReceiver: ReceiverSession.DuplexTuning?
    private var hasExited = false
    private var tuning: (listening: ReceiverSession.DuplexTuning, lab: ReceiverSession.DuplexTuning)?
    // A companion TX pane operates the RX owner's one device and DSP pipeline.
    let session: ReceiverSession
    let pane: ReceiverSession
    let workspace: ReceiverWorkspace
    private var resumeReceiver: ReceiverSession.DuplexTuning?

    var isPaired: Bool { pane !== session }
    var receiverPaneNumber: Int? { isPaired ? workspace.paneNumber(for: session.id) : nil }
    func preventReceiverRestart() { resumeReceiver = nil }

    private var oscillatorChanges: AnyCancellable?
    package var oscillator: (any OscillatorSession)? {
        guard let selectedRadio, session.oscillator?.supports(selectedRadio) == true else { return nil }
        return session.oscillator
    }
    private func availableForTX(_ radio: DeviceDescriptor) -> Bool {
        radio.supportsTransmit || (!isPaired && session.oscillator?.supports(radio) == true)
    }

    package init(session: ReceiverSession, workspace: ReceiverWorkspace, pane: ReceiverSession? = nil) {
        self.session = session
        self.pane = pane ?? session
        self.workspace = workspace
        form = Self.initialForm(for: session)
        oscillatorChanges = session.oscillator?.changes.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        if let previous = session.lastDuplexTXOffReport, !previous.txOffVerified {
            txOffReport = previous
        }
    }

    private static func initialForm(for session: ReceiverSession) -> DuplexLabForm {
        let rate = session.configuration.sampleRate
        let rates = session.selectedDevice?.transmitRates.sorted() ?? []
        let center = session.configuration.centerFrequency
        // Preserve the listening dial across device changes. Seed only the TX editor
        // inside the driver's numeric limits, even if the reported RF band is narrower.
        let seed = session.selectedDevice.map {
            min(max(center, $0.tuningLimitsHz.lowerBound), $0.tuningLimitsHz.upperBound)
        } ?? center
        let preferred = rates.contains(2_097_152) ? 2_097_152 : (rates.first ?? 2_097_152)
        var form = DuplexLabForm(centerFrequencyHz: seed, sampleRateHz: rates.contains(rate) ? rate : preferred)
        if let device = session.selectedDevice, let tx = device.transmit {
            form.defaultGainDB = String(format: "%g", tx.gainRangeDB?.lowerBound ?? 0)
            form.gainDB = form.defaultGainDB
            form.antenna = tx.antennas.first(where: { $0 == device.output?.name }) ?? tx.antennas.first
            let bandwidth = min(form.sampleRateHz, 1_000_000)
            let choices = tx.bandwidthsHz.map { min(max(bandwidth, $0.lowerBound), $0.upperBound) }
            let nearest = choices.filter { $0 <= form.sampleRateHz }.min { abs($0 - bandwidth) < abs($1 - bandwidth) }
            form.bandwidthMHz = formattedFrequency(nearest ?? bandwidth)
        }
        return form
    }

    var plan: DuplexLabPlan? { try? makePlan() }
    var planError: String? {
        do { _ = try makePlan(); return nil }
        catch { return Self.describe(error) }
    }
    package var controlsLocked: Bool { hasExited || canStop || stage == .stopping || stage == .refreshing || stage == .previewing }
    package var canConnectRadio: Bool {
        !isPaired && !controlsLocked && txOffReport?.txOffVerified != false
            && !session.isActive && !session.isScanning && !session.hasRecordingInProgress && !session.isMultiSlice
            && !session.isOpeningDuplex && !session.isDuplexOpen
    }
    private var sending: Bool { stage == .preparing || stage == .transmitting || pushToTalkID != nil }
    package var canStop: Bool { sending || scriptTask != nil || oscillator?.isRunning == true }
    package var isHoldingToTalk: Bool { pushToTalkID != nil || oscillator?.holding == true }
    var usesMicrophone: Bool {
        form.mode == .continuous && form.usesAudio && form.audioInput == .microphone
    }
    package var radios: [DeviceDescriptor] {
        if isPaired { return selectedRadio.map { [$0] } ?? [] }
        return workspace.devices.filter {
            availableForTX($0) && ReceiverWorkspacePolicy.duplicateSessionID(
                selecting: $0, in: workspace.sessions, excluding: session.id
            ) == nil
        }
    }
    var selectedRadio: DeviceDescriptor? {
        guard workspace.session(for: session.id) === session,
              let selected = session.selectedDevice, availableForTX(selected),
              !isPaired || selected.supportsDuplexMonitor else { return nil }
        return selected
    }
    package var selectionGuidance: String? {
        if let number = receiverPaneNumber {
            if selectedRadio == nil { return "Select a receiver with a duplex monitor in pane \(number), or return this pane to Receiver." }
            if session.isMultiSlice { return "Remove the second VFO in pane \(number) before transmitting." }
            if session.hasRecordingInProgress && !session.isDuplexOpen {
                return "Finish recording in pane \(number) before switching the radio to duplex."
            }
        }
        if session.isMultiSlice { return "Switch to Receiver and remove the second VFO before transmitting." }
        if selectedRadio == nil && radios.isEmpty {
            if let other = workspace.sessions.first(where: { $0 !== session && $0.selectedDevice.map(availableForTX) == true }) {
                return "The transmitter is assigned to pane \(workspace.paneNumber(for: other.id) ?? 1). Choose Transmitter in that pane or select another radio there."
            }
            return "Connect a supported transmitter and refresh devices, or use Connect Radio to add a SoapySDR transmitter."
        }
        if session.hasRecordingInProgress && !session.isDuplexOpen {
            return "This receiver is recording or waiting for a clip. Stop the receiver to finish recording and set up the transmitter, or return to Receiver to continue."
        }
        if selectedRadio != nil { return nil }
        if session.isActive || session.isScanning {
            return "Stop reception in this pane to choose a transmitter. A second pane can keep listening independently."
        }
        return "Select a radio above to configure the transmitter."
    }

    func enterMode() {
        guard !isPaired, !session.hasRecordingInProgress, !session.isMultiSlice,
              selectedRadio != nil || radios.count == 1 else { return }
        stopReceiver()
    }

    package func stopReceiver() {
        guard !isPaired, !controlsLocked, !session.isDuplexOpen, !session.isOpeningDuplex else { return }
        if session.isScanning { session.stopScan() }
        if session.isActive { session.stop() }
        if let radio = selectedRadio ?? (radios.count == 1 ? radios.first : nil) {
            selectRadio(radio.id)
        }
    }

    func endMode() async {
        // Reject a queued Start before yielding to shutdown.
        hasExited = true
        oscillator?.closePanel()
        await stop()
    }

    func restoreReceiver() {
        guard let previousReceiver, let radio = previousReceiver.device,
              !session.isActive, !session.isScanning, !session.isOpeningDuplex,
              session.selectedDevice == nil || selectedRadio != nil else { return }
        guard workspace.devices.contains(radio) else {
            session.errorMessage = "The previous receiver is unavailable. Refresh devices or select another receiver."
            return
        }
        guard workspace.selectDevice(radio.id, for: session, focus: false) else { return }
        session.restoreReceiverTuning(previousReceiver)
    }

    package func selectRadio(_ id: String) {
        guard !isPaired, !controlsLocked, !session.isActive, !session.isScanning, !session.isMultiSlice,
              radios.contains(where: { $0.id == id }) else { return }
        let before = session.duplexTuning
        guard workspace.selectDevice(id, for: session) else { return }
        if previousReceiver == nil, let device = before.device, device.id != id {
            previousReceiver = before
        }
        form = Self.initialForm(for: session)
        deviceChanged()
    }

    package var transmissionWarning: String? {
        guard !controlsLocked else { return nil }
        if session.isScanning { return "Stop the scan before transmitting." }
        guard session.isActive else { return nil }
        if isPaired { return "RX briefly restarts when entering and leaving duplex. Its tuning stays unchanged." }
        return "Transmitting stops reception, recordings and decoders on this pane and retunes the radio."
    }

    package var canTransmit: Bool {
        if let oscillator, let radio = selectedRadio {
            return !controlsLocked && txOffReport?.txOffVerified != false &&
                oscillator.ready(radio, session: session, workspace: workspace)
        }
        return !controlsLocked && !session.hasRecordingInProgress && !session.isScanning && !session.isMultiSlice
            && (!isPaired || (session.phase != .connecting && !session.isApplyingConfiguration))
            && txOffReport?.txOffVerified != false && plan != nil
    }

    private var inputsMatch: Bool {
        guard let expected = tuning?.lab else { return false }
        return session.phase == (expected.device?.supportsDuplexMonitor == true ? .receiving : .idle)
            && session.isDuplexOpen && expected.device == session.selectedDevice
            && expected.configuration.centerFrequency == session.configuration.centerFrequency
            && expected.configuration.sampleRate == session.configuration.sampleRate
            && expected.configuration.gainDB == session.configuration.gainDB
            && expected.configuration.correctionPPM == session.configuration.correctionPPM
    }

    func makePlan(overriding script: DuplexLabForm? = nil) throws -> DuplexLabPlan {
        guard let device = selectedRadio, device.supportsTransmit, workspace.session(for: pane.id) === pane else {
            throw SDRError.io("Transmitter unavailable. Check the connection and refresh devices.")
        }
        var settings = script ?? form
        if isPaired {
            settings.rxMHz = "\(session.configuration.centerFrequency) Hz"
            settings.sampleRateHz = session.configuration.sampleRate
        }
        return try settings.plan(device: device, sessionID: session.id)
    }

    func refreshDevices() async {
        guard !controlsLocked else { return }
        stage = .refreshing
        readback = nil
        observation = nil
        error = nil
        let before = session.selectedDevice
        await workspace.refreshDevices()
        stage = .idle
        if let current = selectedRadio {
            notice = current.id == before?.id
                ? "\(current.name) is available."
                : session.statusMessage
        } else {
            notice = session.errorMessage
        }
    }

    package var canPreview: Bool { !controlsLocked && plan?.signal.useMicrophone == false }

    package func preview() async {
        guard canPreview, let plan else { return }
        let token = UUID()
        generation = token
        stage = .previewing
        previewSpectrum = nil
        notice = nil
        error = nil
        do {
            let spectrum = try await Task.detached(priority: .userInitiated) { try plan.preview() }.value
            guard generation == token else { return }
            previewSpectrum = spectrum
            stage = .idle
        } catch {
            guard generation == token else { return }
            self.error = Self.describe(error)
            stage = .failed
        }
    }

    private func cancelPreview() {
        generation = UUID()
        stage = .idle
    }

    package func beginPushToTalk() {
        if oscillator != nil { sendOscillator(hold: true); return }
        guard usesMicrophone, canTransmit, let plan else { return }
        let token = UUID()
        pushToTalkID = token
        Task { [weak self] in
            // A short tap can release before this task runs.
            guard let self, self.pushToTalkID == token else { return }
            await self.start(plan)
        }
    }

    package func releasePushToTalk() {
        guard isHoldingToTalk else { return }
        cancel()
    }

    package func sendOscillator(hold: Bool = false) {
        guard let oscillator, let device = selectedRadio, canTransmit, !Task.isCancelled else { return }
        workspace.activate(pane)
        oscillator.send(device, session: session, workspace: workspace, hold: hold)
    }

    package func transmit() async {
        if let oscillator {
            sendOscillator()
            await oscillator.waitForCompletion()
            return
        }
        guard canTransmit, let plan, !Task.isCancelled else { return }
        await start(plan)
    }

    func runScript(_ commands: [ScriptCommand], progress: @MainActor @escaping (String) -> Void) async throws -> [String] {
        guard !controlsLocked, txOffReport?.txOffVerified != false else {
            throw SDRError.invalidConfiguration("Wait for the transmitter to stop and check its shutdown status.")
        }
        let steps = try prepareScript(commands)
        let expectsReceiver = isPaired && session.isActive
        let id = UUID()
        scriptID = id
        let task = Task { @MainActor in
            var messages = [String]()
            for (index, step) in steps.enumerated() {
                try Task.checkCancellation()
                if expectsReceiver, case .send = step {
                    // Restoring RX after a completed send starts an asynchronous
                    // reconnect. Consecutive sends must let it finish first.
                    let deadline = ContinuousClock.now + .seconds(5)
                    while session.phase == .connecting, ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(25))
                    }
                    guard session.phase == .receiving else {
                        throw SDRError.io(session.errorMessage ?? "Paired receiver did not resume. Sequence canceled.")
                    }
                }
                guard !hasExited, workspace.activeSession === pane, pane.scriptTransmitter === self else {
                    throw CancellationError()
                }
                let position = "Step \(index + 1)/\(steps.count)"
                switch step {
                case .wait(let seconds):
                    progress("\(position) · Waiting \(seconds) s…")
                    try await Task.sleep(for: .seconds(seconds))
                case .oscillator(let device, let send):
                    guard selectedRadio == device, txOffReport?.txOffVerified != false else { throw CancellationError() }
                    progress("\(position) · RTL Oscillator")
                    messages.append(try await send())
                    try Task.checkCancellation()
                case .send(let plan):
                    guard plan.configuration.device == selectedRadio, !session.hasRecordingInProgress,
                          !session.isScanning, !session.isMultiSlice, txOffReport?.txOffVerified != false else {
                        throw SDRError.invalidConfiguration("Radio settings changed. Check the transmitter and retry.")
                    }
                    let label = "\(plan.signal.kind.rawValue) · \(plan.frequencyLabel) · \(plan.durationLabel)"
                    progress("\(position) · TX · \(label)")
                    await start(plan)
                    await shutdownTask?.value
                    if let error { throw SDRError.io(error) }
                    try Task.checkCancellation()
                    guard stage == .stopped, txOffReport?.txOffVerified == true else {
                        throw SDRError.io("Missing TX shutdown report.")
                    }
                    messages.append("\(label) · \(stoppedLabel)")
                }
            }
            return messages
        }
        scriptTask = task
        defer { scriptTask = nil; scriptID = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
            Task { @MainActor in
                guard self.scriptID == id else { return }
                self.cancel()
            }
        }
    }

    private func start(_ plan: DuplexLabPlan) async {
        workspace.activate(pane)
        let token = UUID()
        generation = token
        stage = .preparing
        error = nil
        notice = nil
        txOffReport = nil
        stoppedLabel = plan.configuration.device.transport == .soapy ? "Driver TX stopped" : "TX off verified"
        requiresShutdownReport = false
        observation = nil
        readback = nil
        previewSpectrum = nil
        progress = nil
        do {
            if plan.signal.useMicrophone {
                let opening = Task { [openMicrophone] in try await openMicrophone() }
                openingMicrophone = opening
                let mic = try await withTaskCancellationHandler {
                    try await opening.value
                } onCancel: { opening.cancel() }
                guard generation == token else { mic.stop(); return }
                openingMicrophone = nil
                microphone = mic
            }
            // Prepare files and audio before opening the radio. A carrier needs the actual TX clock.
            let prepared = plan.signal.kind == .tone ? nil : try await plan.prepareTransmission(liveAudio: microphone?.audio)
            guard generation == token else { return }
            try Task.checkCancellation()
            let monitor = try (plan.monitorTargetHz ?? plan.wfmMonitorHz).map {
                try DuplexToneMonitor(targetHz: $0, wfm: plan.wfmMonitorHz != nil)
            }
            let listening = session.duplexTuning
            guard !session.hasRecordingInProgress, !session.isScanning,
                  !isPaired || (plan.rxHz == session.configuration.centerFrequency
                                 && plan.configuration.sampleRate == session.configuration.sampleRate
                                 && session.phase != .connecting && !session.isApplyingConfiguration) else {
                throw SDRError.invalidConfiguration("Receiver changed. Check the RX settings and try again.")
            }
            resumeReceiver = isPaired && session.phase == .receiving ? listening : nil
            try await workspace.openDuplex(for: session, plan: plan, monitor: monitor)
            guard generation == token else { return }
            tuning = (listening, session.duplexTuning)
            let configuration = plan.configuration
            let applied = try await session.configureDuplex(configuration)
            guard generation == token else { return }
            // A preflight rejection before configuration has no hardware shutdown evidence.
            requiresShutdownReport = true
            try plan.verifyIdentity(uri: applied.uri, serialNumber: applied.serialNumber)
            readback = applied
            let transmission: DuplexTransmission
            if let prepared {
                transmission = prepared
            } else {
                transmission = try await plan.prepareTransmission(readback: applied)
                guard generation == token else { return }
            }
            let before = await monitor?.beginBurst()
            guard generation == token else { return }
            try Task.checkCancellation()
            guard inputsMatch else { throw SDRError.io("RX settings changed. Transmission canceled.") }
            if let monitor, let before { self.monitor = (monitor, before) }
            monitorGainDB = session.controlTelemetry.readback?.gainDB
            pilotStatus = nil
            if case let .stream(_, meter) = transmission {
                streamMeter = meter
                meter.startTracking()
                meterTask = Task { [weak self] in
                    var nextGain = ContinuousClock.now + .milliseconds(400)
                    while !Task.isCancelled, let self, self.generation == token {
                        self.progress = meter.progress
                        if let monitor, monitor.wfm, let before {
                            if ContinuousClock.now >= nextGain {
                                let gain = await self.session.duplexRXGainDB()
                                guard self.generation == token else { return }
                                self.monitorGainDB = gain
                                nextGain = .now + .seconds(1)
                            }
                            let band = await monitor.peak.band
                            guard self.generation == token else { return }
                            if self.session.configuration.demodulationMode == .wfm,
                               let target = plan.targetHz, abs(target - self.session.configuration.centerFrequency) < 1 {
                                let pilot = self.session.wfmStereoStatus
                                self.pilotStatus = pilot.pilotPresent
                                    ? String(format: "Pilot %.1f Hz", pilot.pilotFrequencyHz) : "No pilot lock"
                            }
                            self.observeWFM(band, before: before.band)
                        }
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                }
            }
            stage = .transmitting
            let report = try await session.transmitDuplex(transmission, configuration: configuration)
            guard generation == token else { return }
            txOffReport = report
            let completed: DuplexKillReason = plan.mode == .burst ? .burstComplete : .streamComplete
            let reason = report.reason == completed.rawValue ? nil : "Transmission interrupted (\(report.reason))."
            await endStep(reason)
        } catch {
            guard generation == token else { return }
            if error is CancellationError && !session.isDuplexOpen && !session.isOpeningDuplex {
                preventReceiverRestart()
            }
            let detail = Self.describe(error)
            await endStep(detail.contains("(-19)") ? "\(detail) The USB address may have changed. Refresh devices." : detail)
        }
    }

    private func observeWFM(_ band: DuplexToneMonitor.WFMBand, before: DuplexToneMonitor.WFMBand) {
        guard let level = band.summary(before: before, gainDB: monitorGainDB,
                                       automatic: session.configuration.gainDB == nil) else { return }
        observation = level + (pilotStatus.map { " · " + $0 } ?? "")
    }

    package func receiverChanged() {
        // Closing a completed step also publishes an idle RX phase and restored
        // tuning. These expected changes must not cancel the remaining steps.
        if sending && tuning != nil && !inputsMatch { cancel("Receiver changed. Transmission canceled.") }
    }

    func deviceChanged() {
        if canStop { cancel("Receiver changed. Transmission canceled.") }
        readback = nil
        observation = nil
        progress = nil
        previewSpectrum = nil
        notice = session.errorMessage
    }

    // Invalidate pending work before yielding to shutdown, including while Pluto is opening.
    package func cancel(_ message: String? = nil) {
        oscillator?.stop()
        scriptTask?.cancel()
        cancelStep(message)
    }

    private func endStep(_ message: String?) async {
        cancelStep(message)
        await shutdownTask?.value
    }

    private func cancelStep(_ message: String?) {
        pushToTalkID = nil
        if stage == .previewing { cancelPreview(); return }
        guard sending else { return }
        beginShutdown()
        shutdownTask = Task { await finishShutdown(message) }
    }

    func stop(_ message: String? = nil) async {
        cancel(message)
        await oscillator?.waitForCompletion()
        await shutdownTask?.value
    }

    private func beginShutdown() {
        stage = .stopping
        generation = UUID()
        // An explicit stop or a device change in the RX pane takes precedence over resuming it.
        if tuning != nil && !session.isDuplexOpen && !session.isOpeningDuplex { preventReceiverRestart() }
        session.cancelDuplex()
        openingMicrophone?.cancel()
        openingMicrophone = nil
        microphone?.stop()
        microphone = nil
        meterTask?.cancel()
        meterTask = nil
        progress = streamMeter?.progress
        streamMeter = nil
    }

    private func finishShutdown(_ message: String?) async {
        let report = await session.duplexShutdownReport()
        if report?.txOffVerified == false || (requiresShutdownReport && txOffReport?.txOffVerified != false) {
            txOffReport = report ?? txOffReport ?? TXOffReport(
                steps: [], failures: ["Missing transmitter shutdown readback"], reason: "cleanup"
            )
        }
        if report?.txOffVerified == true, let tuning {
            session.restoreDuplexTuning(tuning.listening, replacing: tuning.lab)
        }
        // A refused preflight or failed open has no TX readback to display. The untouched
        // receiver can still resume once its temporary handle has finished disconnecting.
        if let resumeReceiver, session.duplexTuning == resumeReceiver, session.phase == .idle,
           !session.isScanning, txOffReport?.txOffVerified != false,
           !requiresShutdownReport || txOffReport?.txOffVerified == true {
            workspace.start(session)
        }
        resumeReceiver = nil
        tuning = nil
        if let monitor {
            let before = monitor.before
            let during = await monitor.receiver.peak
            if monitor.receiver.wfm {
                observeWFM(during.band, before: before.band)
            } else if before.frames > 0, during.frames > 0 {
                observation = String(format: "Estimated RX peak %.6f MHz · %+.1f dB\nBefore %.1f dBFS (%d frames) · TX %.1f dBFS (%d)",
                                     during.frequencyHz / 1e6, during.dBFS - before.dBFS,
                                     before.dBFS, before.frames, during.dBFS, during.frames)
            } else {
                observation = "Too few RX frames for comparison (before \(before.frames), TX \(during.frames))."
            }
            self.monitor = nil
        }
        error = txOffReport?.txOffVerified == false ? txOffReport?.summary : message
        stage = error == nil ? .stopped : .failed
    }

    private static func describe(_ failure: Error) -> String {
        switch failure {
        case DuplexError.invalidConfiguration(let detail), DuplexError.unsupportedDevice(let detail),
             DuplexError.invalidTransition(let detail): return detail
        case is CancellationError: return "Transmission canceled."
        default: return failure.localizedDescription
        }
    }
}
