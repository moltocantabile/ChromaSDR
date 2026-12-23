import AppKit
import ChromaSDRCore
import ChromaSDRFeatures
import ChromaSDRHardware
import ChromaSDRScripting
import SwiftUI

// Keep high-rate display invalidations out of workspace navigation and receiver controls.
@MainActor
package final class SpectrumDisplay: ObservableObject {
    // A peak-held frame can equal the previous one and still represent a new instant.
    private(set) var frameNumber: UInt64 = 0
    @Published private(set) var slice: SpectrumSlice?
    @Published package internal(set) var diagnostics = "ChromaSDR receive console\nReady."
    package private(set) var markers: [SpectrumMarkerID: SpectrumMarker] = [:]
    private var observedAt = Date.distantPast

    // Publish once per frame, even if both markers set new maxima.
    package func publish(_ slice: SpectrumSlice?, at date: Date = .now) {
        frameNumber &+= 1
        observedAt = date
        if let slice, !markers.isEmpty {
            for id in SpectrumMarkerID.allCases { markers[id]?.observe(slice, at: date) }
        }
        self.slice = slice
    }

    package func setMarker(_ id: SpectrumMarkerID, at frequencyHz: Double, in viewport: SpectrumViewport, live: Bool) {
        guard frequencyHz.isFinite, abs(frequencyHz - viewport.centerFrequencyHz) <= viewport.sampleRateHz / 2 else { return }
        var marker = SpectrumMarker(frequencyHz: frequencyHz)
        if live, let slice { marker.observe(slice, at: observedAt) }
        objectWillChange.send()
        markers[id] = marker
    }

    package func clearMarker(_ id: SpectrumMarkerID) {
        guard markers[id] != nil else { return }
        objectWillChange.send()
        markers[id] = nil
    }

    package func resetMaxima() {
        objectWillChange.send()
        for id in SpectrumMarkerID.allCases { markers[id]?.maximum = nil }
    }
}

@MainActor
package final class SensingDisplay: ObservableObject {
    @Published package var snapshot: (any SensingResult)?
}

/// A paused stream may never deliver another snapshot after a retune.
package struct BroadcastStatus {
    package private(set) var tuningRevision = VFOTuningRevision()
    package private(set) var stereo = WFMStereoStatus()
    package private(set) var rds: RDSState?

    package init() {}

    package mutating func retune(from old: VFOSet?, to new: VFOSet, receiverRetuned: Bool = false) {
        var invalidate = receiverRetuned || old?.selectedSliceID != new.selectedSliceID
        tuningRevision.slices = tuningRevision.slices.filter { new.slice(for: $0.key) != nil }
        for slice in new.slices {
            guard let previous = old?.slice(for: slice.id),
                  previous.centerFrequencyHz != slice.centerFrequencyHz || previous.mode != slice.mode else { continue }
            tuningRevision.slices[slice.id, default: 0] &+= 1
            if slice.id == new.selectedSliceID { invalidate = true }
        }
        guard invalidate else { return }
        tuningRevision.display &+= 1
        stereo = WFMStereoStatus()
        rds = nil
    }

    package mutating func publish(_ snapshot: ReceiverSnapshot, for set: VFOSet?, remoteSampleRateHz: Double? = nil) {
        guard snapshot.tuningRevision == tuningRevision.display,
              snapshot.selectedSliceID == set?.selectedSliceID,
              snapshot.spectrum.centerFrequency == set?.receiverCenterFrequencyHz,
              snapshot.spectrum.sampleRate == (remoteSampleRateHz ?? set?.sampleRateHz) else { return }
        stereo = snapshot.wfmStereoStatus
        rds = snapshot.rdsState
    }
}

@MainActor
package final class ReceiverSession: ObservableObject, Identifiable {
    package let id = UUID()
    package enum Phase: Equatable {
        case idle, connecting, receiving
    }

    @Published package var devices: [DeviceDescriptor] = []
    package let oscillator = FeaturePacks.shared.oscillator?()
    // A paired transmitter displays its owner's radio and must leave new USB devices free.
    var isPairedTransmitterPane = false
    @Published package var selectedDeviceID: String? {
        didSet {
            if oldValue != selectedDeviceID {
                oscillator?.closePanel()
                spectrumScale = .standard
                resetSpectrumViewport()
                resetPacing()
                for id in SpectrumMarkerID.allCases { display.clearMarker(id) }
            }
        }
    }
    @Published package private(set) var phase: Phase = .idle {
        didSet { if oldValue != phase { resetPacing() } }
    }
    @Published package private(set) var isApplyingConfiguration = false {
        didSet { if oldValue != isApplyingConfiguration { resetPacing() } }
    }
    @Published package var configuration = ReceiverConfiguration() {
        didSet { if oldValue != configuration { resetPacing() } }
    }
    private var pacing = ReceiverPacing()
    private var rtlDiagnostics = RTLSampleDiagnostics()
    @Published private(set) var slowReceivePercent: Int?

    private func resetPacing() {
        pacing = ReceiverPacing()
        rtlDiagnostics = RTLSampleDiagnostics()
        if slowReceivePercent != nil { slowReceivePercent = nil }
    }
    @Published package var audioDSPConfiguration = AudioDSPConfiguration()
    @Published var iqCorrectionConfiguration = IQCorrectionConfiguration()
    @Published package var spectrumAnalyzerConfiguration = SpectrumAnalyzerConfiguration()
    @Published package var nfmConfiguration = NFMConfiguration()
    // The DSP slice must drop NFM settings outside FM. Keep the inspector's last choice per VFO.
    private var nfmBySlice: [UUID: NFMConfiguration] = [:]
    @Published package private(set) var vfoSet: VFOSet? {
        didSet {
            nfmBySlice = nfmBySlice.filter { vfoSet?.slice(for: $0.key) != nil }
            guard let selected = vfoSet?.selectedSlice else { return }
            let tone = selected.nfmConfiguration ?? nfmBySlice[selected.id] ?? NFMConfiguration()
            nfmBySlice[selected.id] = tone
            if tone != nfmConfiguration { nfmConfiguration = tone }
        }
    }
    // Each receiver owns its DSP worker and slice bank. Extra panes do not consume slots in this bank.
    let vfoCapacity = MultiSliceCapacity()
    @Published package var tuningStepHz: Double?
    @Published package var spectrumScale = SpectrumScale.standard
    @Published package var spectrumViewport: SpectrumViewport?
    @Published var showsWaterfall = AppPreferences.shared.waterfall
    @Published private(set) var waterfallHistoryGeneration = 0
    @Published private(set) var dspErrorMessage: String?
    package let display = SpectrumDisplay()
    package let channelScanner = ChannelScanner()
    package let satelliteTracker = SatelliteTracker()

    func setDopplerOffsetHz(_ offsetHz: Double, for sliceID: UUID) async -> Bool {
        guard let processor, phase == .receiving else { return false }
        return await processor.setDopplerOffsetHz(offsetHz, for: sliceID)
    }
    package let sensing = SensingDisplay()
    package var spectrum: SpectrumSlice? { display.slice }
    @Published package private(set) var audioStatus = "Audio off"
    @Published private(set) var audioChannelLayout: ChromaSDRCore.AudioChannelLayout = .mono
    @Published private(set) var audioOutputRateHz: Double = AudioOutput.sampleRateHz
    @Published private(set) var appliedAudioOutputRateHz: Double = AudioOutput.sampleRateHz
    @Published private(set) var audioOutputRateStatus = "Output 48 kHz · ready"
    @Published private(set) var audioOutputRateError: String?
    // Like nfmState, these values are delivered with display.slice so a pilot update
    // does not invalidate every control in the receiver pane.
    private var broadcast = BroadcastStatus()
    var wfmStereoStatus: WFMStereoStatus { broadcast.stereo }
    var rdsState: RDSState? { broadcast.rds }
    @Published private(set) var audioFailure: String?
    @Published private(set) var outputDeviceID: AudioDeviceID?
    @Published private(set) var outputDevices: [AudioOutputDevice] = []
    @Published private(set) var effectiveOutputDevice: AudioOutputDevice?
    @Published private(set) var audioOutputDeviceNotice: String?
    @Published private(set) var audioOutputDeviceError: String?
    @Published var udpAudioEnabled = false
    @Published var udpAudioHost = "127.0.0.1"
    @Published private(set) var udpAudioPort: UInt16 = 7_355
    @Published var udpAudioPortText = "7355"
    @Published private(set) var udpAudioStatus = "UDP audio off"
    @Published private(set) var udpAudioError: String?
    @Published private(set) var udpAudioChannelLayout: ChromaSDRCore.AudioChannelLayout = .mono
    @Published private(set) var udpAudioPendingFrames = 0
    @Published private(set) var udpAudioPendingBuffers = 0
    @Published private(set) var udpAudioPendingMilliseconds = 0.0
    @Published private(set) var udpAudioDroppedFrames: UInt64 = 0
    @Published private(set) var udpAudioSentFrames: UInt64 = 0
    @Published private(set) var udpAudioSentPackets: UInt64 = 0
    @Published private(set) var udpAudioFailedPackets: UInt64 = 0
    @Published private(set) var udpAudioErrorCount: UInt64 = 0
    @Published private(set) var rigctlEnabled = false
    @Published private(set) var rigctlStarting = false
    @Published var rigctlPortText = String(RigctlServer.defaultPort)
    @Published private(set) var rigctlPort: UInt16?
    @Published private(set) var rigctlStatus = "rigctld off"
    @Published private(set) var rigctlClientCount = 0
    @Published private(set) var rigctlError: String?
    @Published private(set) var decoderEnabled = false
    @Published private(set) var decoderStatus = "AX.25 off"
    @Published private(set) var decoderPackets: [ReceiverPacketSnapshot] = []
    @Published private(set) var decoderError: String?
    @Published private(set) var pocsagEnabled = false
    @Published private(set) var pocsagBaudRate: POCSAGBaudRate = .baud1200
    @Published private(set) var pocsagStatus = "POCSAG off"
    @Published private(set) var pocsagMessages: [POCSAGMessage] = []
    @Published private(set) var pocsagError: String?
    @Published private(set) var morseEnabled = false
    @Published var morseToneFrequencyHz: Double = 600
    @Published var morseThreshold: Double = 0.04
    @Published var morseMinimumWordsPerMinute: Double = 5
    @Published var morseMaximumWordsPerMinute: Double = 40
    @Published private(set) var morseStatus = "Morse off"
    @Published private(set) var morseMessages: [MorseMessage] = []
    @Published private(set) var morseError: String?
    @Published private(set) var dtmfEnabled = false
    @Published package private(set) var trafficDecoder: TrafficDecoder?
    @Published package private(set) var trafficOutput: TrafficOutput?
    @Published package private(set) var adsbReference: ADSBReference?
    @Published package private(set) var shipping = AISSnapshot()
    @Published package private(set) var aircraft = ADSBSnapshot()
    private var trafficRevision: UInt64 = 0
    @Published var dtmfMinimumWindowPowerDBFS: Double = -40
    @Published var dtmfMaximumTwistDB: Double = DTMFConfiguration().maximumTwistDB
    @Published var dtmfMinimumToneSeconds: Double = DTMFConfiguration().minimumToneSeconds
    @Published var dtmfMinimumGapSeconds: Double = DTMFConfiguration().minimumGapSeconds
    @Published private(set) var dtmfStatus = "DTMF off"
    @Published private(set) var dtmfMessages: [DTMFMessage] = []
    @Published private(set) var dtmfError: String?
    @Published private(set) var motionEnabled = false
    @Published var motionThresholdDB: Double = 6
    @Published private(set) var motionArmed = false
    @Published private(set) var motionStatus = "Motion clips off"
    @Published private(set) var motionClipCount = 0
    @Published private(set) var motionError: String?
    @Published private(set) var statusMessage = "Choose a receiver and press Start."
    @Published package internal(set) var errorMessage: String?
    @Published private(set) var bookmarks: [Bookmark] = []
    @Published private(set) var scanSignals: [DetectedSignal] = []
    @Published package private(set) var isScanning = false
    @Published private(set) var isCapturing = false
    package var hasRecordingInProgress: Bool {
        isCapturing || captureStartToken != nil || isRecordingAudio || audioRecordingBusy || clipArmed || motionArmed
    }
    @Published private(set) var captureSummary = ""
    @Published var captureFormat: IQRecordingFormat = .iq
    @Published var captureWAVSampleFormat: WAVIQSampleFormat = .float32
    @Published var captureSigMFSampleFormat: SigMFSampleFormat = .cf32_le
    @Published private(set) var videoSnapshot: SSTVSnapshot?
    @Published package private(set) var sstvSelected = false
    @Published package private(set) var decodingVideo = false
    private var videoTask: Task<Void, Never>?
    private var videoID: UUID?

    @Published private(set) var isRecordingAudio = false
    @Published private(set) var audioRecordingBusy = false
    @Published package private(set) var lastAudioURL: URL?
    @Published package private(set) var audioEnabled = false
    package var isMonitoringAudio: Bool {
        audioEnabled && phase == .receiving && configuration.demodulationMode != .raw && audioFailure == nil
    }
    private var idleAudioStatus: String { audioEnabled ? "Audio starts with receiver" : "Audio off" }
    @Published var volume: Double = AppPreferences.shared.volume
    @Published package private(set) var referenceTrace: SpectrumSlice?

    private let hardware: any DeviceRepository
    package let atlas: ActivityAtlas
    @Published var saveHistory = false
    @Published var clipThresholdDBFS: Float = -45
    @Published private(set) var clipArmed = false
    @Published private(set) var clipSaving = false
    private var clipTask: Task<Void, Never>?
    private var clipSaveGeneration = UUID()
    private var lastTrace = Date.distantPast
    private var traceTask: Task<Void, Never>?
    var bookmarksChanged: (([Bookmark]) -> Void)?
    private let bookmarkStore: BookmarkStore
    private var device: (any SDRDevice)?
    private var duplexDevice: (any DuplexSDRDevice)?
    package var duplexDeviceFactory: @Sendable (DeviceDescriptor, DuplexPolicy) async throws -> any DuplexSDRDevice = {
        try await HardwareManager.openTransmitter($0, policy: $1)
    }
    private var duplexOpenID: UUID?
    private var duplexFactoryTask: Task<Void, Error>?
    private var duplexMonitor: DuplexToneMonitor?
    private var duplexTXInFlight = false
    private var processor: ReceiverProcessor?
    private var vfoTask: Task<Void, Never>?
    private var vfoRevision = UUID()
    private var receiveTask: Task<Void, Never>?
    private var configurationTask: Task<Void, Never>?
    // Retain an absolute channel request across the gain/rate observers' debounced RF updates.
    private var pendingChannel: (configuration: ReceiverConfiguration, set: VFOSet)?
    private var configurationRevision = UUID()
    private var dspConfigurationTask: Task<Void, Never>?
    private var dspGeneration = DSPGenerationGate()
    package private(set) var isApplyingScriptCommands = false
    package weak var scriptTransmitter: DuplexController?
    private var scanTask: Task<Void, Never>?
    private let recorder: IQCapture
    private let sensingMonitor = FeaturePacks.shared.monitor?()
    private var sensingSessionID: UUID?
    private var lastSensingAt: Date?
    private var sensingNeedsRefresh = false
    private var controlSpectrum: ControlAPISpectrum?
    private var scanBaseConfiguration: ReceiverConfiguration?
    private var scanID: UUID?
    private var receiveSessionID: UUID?
    private var appliedConfiguration: ReceiverConfiguration?
    private var hasAppliedDeviceDefaults = false
    var isConfigurationApplied: Bool { (phase == .idle && appliedConfiguration == nil) || configuration == appliedConfiguration }
    private var captureStartToken: UUID?
    private var captureStartTask: Task<Void, Never>?
    private var captureSessionID: UUID?
    private var captureID: UUID?
    private var isFinalizingCapture = false
    private var shutdownTask: Task<Void, Never>?
    package func waitForReceiverClose() async { await shutdownTask?.value }
    private var discoveryIssueDetails = ""
    @Published private var readback: ReceiverReadback?

    var activeRFInput: RFPath? {
        if configuration == appliedConfiguration, let input = readback?.input { return input }
        guard let descriptor = selectedDevice else { return nil }
        return descriptor.receiveInputs.first { $0.id == configuration.rfInputID } ?? descriptor.input
    }

    var rfTuningWarning: String? {
        let requested = configuration.hardwareFrequencyHz
        if let selectedDevice, !selectedDevice.tuningLimitsHz.contains(requested) {
            return "The selected driver cannot represent this LO frequency."
        }
        if !isApplyingConfiguration, configuration == appliedConfiguration,
           let warning = readback?.tuningWarning(requestedLOHz: requested, transport: selectedDevice?.transport) { return warning }
        return activeRFInput?.warning(at: requested)
    }

    func refreshRFInput() async {
        guard phase == .receiving, !isApplyingConfiguration, configuration == appliedConfiguration,
              !isDuplexOpen, let device else { return }
        let id = receiveSessionID
        let expected = configuration
        guard let state = await device.readback(), state.input != nil, state != readback,
              phase == .receiving, id == receiveSessionID, configuration == expected,
              !isApplyingConfiguration, !isDuplexOpen else { return }
        readback = state
        if selectedDevice?.transport.manuallyAdded == true { remoteReadbackMessage = state.summary }
    }

    // Network servers can negotiate a different DSP grid. Soapy and native I/Q
    // keep the requested grid even when the converter rounds its sample clock.
    private var negotiatedRateHz: Double? {
        selectedDevice?.transport == .remote ? readback?.sampleRateHz : nil
    }

    var controlTelemetry: (readback: ReceiverReadback?, spectrum: ControlAPISpectrum?) {
        guard phase == .receiving, !isApplyingConfiguration, configuration == appliedConfiguration else {
            return (nil, nil)
        }
        // A display update queued before a retune can arrive after the new device readback.
        let rate = negotiatedRateHz ?? vfoSet?.sampleRateHz
        guard let controlSpectrum, controlSpectrum.centerFrequencyHz == vfoSet?.receiverCenterFrequencyHz,
              controlSpectrum.sampleRateHz == rate else { return (readback, nil) }
        return (readback, controlSpectrum)
    }

    private var audioDeviceReconcileTask: Task<Void, Never>?
    private var audioOutputRateTask: Task<Void, Never>?
    private var audioOutputRateRevision = UUID()
    private var appliedUDPAudioHost = "127.0.0.1"
    private var rigctlServer: RigctlServer?
    private var rigctlPendingServer: RigctlServer?
    private var rigctlGeneration = UUID()
    private var rigctlCommandGeneration = UUID()
    private var rigctlMonitorTask: Task<Void, Never>?
    @Published private(set) var lastDuplexTXOffReport: TXOffReport?
    @Published private(set) var remoteReadbackMessage = "Not connected"
    @Published private(set) var biasTeeState: BiasTeeState?
    @Published private(set) var biasTeeBusy = false
    @Published private(set) var biasTeeError: String?
    var nfmState = NFMState()
    var nfmCTCSSFrequencyHz: Double {
        if case .ctcss(let frequency) = nfmConfiguration.squelch { return frequency }
        return 100
    }
    var nfmDCSCode: Int {
        if case .dcs(let code, _) = nfmConfiguration.squelch { return code }
        return 23
    }
    var nfmDCSInverted: Bool {
        if case .dcs(_, let inverted) = nfmConfiguration.squelch { return inverted }
        return false
    }
    var nfmStateDescription: String {
        let detection: String
        switch nfmState.detection {
        case .ctcss(let frequency, let confidence):
            detection = String(format: "CTCSS %.1f Hz · %.0f%%", frequency, confidence * 100)
        case .dcs(let code, let inverted, let confidence):
            detection = String(format: "DCS D%03d%@ · %.0f%%", code, inverted ? " inverted" : "", confidence * 100)
        case nil:
            detection = "No tone/code detected"
        }
        return detection + " · Squelch " + (nfmState.squelchOpen ? "open" : "closed")
    }

    package var isDuplexOpen: Bool { duplexDevice != nil }
    package var isOpeningDuplex: Bool { duplexOpenID != nil }
    package var selectedVFOSlice: VFOSliceConfiguration? { vfoSet?.selectedSlice }
    var morseConfiguration: MorseConfiguration {
        MorseConfiguration(
            toneFrequencyHz: morseToneFrequencyHz,
            threshold: morseThreshold,
            minimumWordsPerMinute: morseMinimumWordsPerMinute,
            maximumWordsPerMinute: morseMaximumWordsPerMinute
        )
    }
    var dtmfConfiguration: DTMFConfiguration {
        DTMFConfiguration(
            minimumWindowPower: pow(10, dtmfMinimumWindowPowerDBFS / 10),
            maximumTwistDB: dtmfMaximumTwistDB,
            minimumToneSeconds: dtmfMinimumToneSeconds,
            minimumGapSeconds: dtmfMinimumGapSeconds
        )
    }
    package var isMultiSlice: Bool { (vfoSet?.slices.count ?? 1) > 1 }
    var supportsBiasTee: Bool { device is any BiasTeeControl }
    var selectedVFONumber: Int {
        guard let id = selectedVFOSlice?.id, let index = vfoSet?.slices.firstIndex(where: { $0.id == id }) else { return 1 }
        return index + 1
    }

    private func vfoSet(for config: ReceiverConfiguration) throws -> VFOSet {
        if let pendingChannel, pendingChannel.configuration == config {
            try pendingChannel.set.validate(capacity: vfoCapacity)
            return pendingChannel.set
        }
        let previous = vfoSet
        let receiverCenterFrequencyHz = config.centerFrequency
        let sampleRateHz = config.sampleRate
        let minimumFrequencyHz = receiverCenterFrequencyHz - sampleRateHz / 2
        let maximumFrequencyHz = receiverCenterFrequencyHz + sampleRateHz / 2
        let centerDeltaHz = receiverCenterFrequencyHz - (previous?.receiverCenterFrequencyHz ?? receiverCenterFrequencyHz)
        let selectedID = previous?.selectedSliceID
        let slices = (previous?.slices ?? [VFOSliceConfiguration(
            centerFrequencyHz: receiverCenterFrequencyHz,
            mode: config.demodulationMode,
            squelchDBFS: config.squelchDBFS,
            nfmConfiguration: config.demodulationMode == .fm ? nfmConfiguration : nil
        )]).map { slice -> VFOSliceConfiguration in
            var updated = slice
            updated.centerFrequencyHz = min(max(slice.centerFrequencyHz + centerDeltaHz, minimumFrequencyHz), maximumFrequencyHz)
            if slice.id == selectedID || previous == nil {
                updated.mode = config.demodulationMode
                updated.squelchDBFS = config.squelchDBFS
                updated.nfmConfiguration = config.demodulationMode == .fm
                    ? (slice.nfmConfiguration ?? nfmConfiguration) : nil
            }
            return updated
        }
        return try VFOSet(
            slices: slices,
            selectedSliceID: selectedID ?? slices[0].id,
            receiverCenterFrequencyHz: receiverCenterFrequencyHz,
            sampleRateHz: sampleRateHz,
            capacity: vfoCapacity
        )
    }

    private func validateVFOSet() throws {
        guard let vfoSet else { throw SDRError.invalidConfiguration("The receiver has no VFO slice.") }
        try vfoSet.validate(capacity: vfoCapacity)
    }

    private func commitVFOSet(_ set: VFOSet) {
        guard !isApplyingConfiguration else {
            errorMessage = "Wait for the receiver settings to finish applying."
            return
        }
        do {
            try set.validate(capacity: vfoCapacity)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        if processor != nil { broadcast.retune(from: vfoSet, to: set) }
        vfoSet = set
        if let selected = set.selectedSlice {
            configuration.demodulationMode = selected.mode
            configuration.squelchDBFS = selected.squelchDBFS
            appliedConfiguration?.demodulationMode = selected.mode
            appliedConfiguration?.squelchDBFS = selected.squelchDBFS
        }
        guard let processor else { return }
        let tuningRevision = broadcast.tuningRevision
        let revision = UUID()
        vfoRevision = revision
        let previousTask = vfoTask
        vfoTask = Task { [weak self] in
            await previousTask?.value
            guard let self, self.vfoRevision == revision, self.processor === processor else { return }
            defer {
                if self.vfoRevision == revision { self.vfoTask = nil }
            }
            do {
                if let url = try await processor.applyVFOSet(set, audioEnabled: self.audioEnabled, volume: self.volume,
                                                             tuningRevision: tuningRevision) {
                    self.lastAudioURL = url
                    self.isRecordingAudio = false
                    self.statusMessage = "WAV recording saved."
                }
                await self.refreshUDPAudioSnapshot(using: processor)
            } catch {
                self.errorMessage = error.localizedDescription
                self.isRecordingAudio = false
            }
        }
    }

    func addVFOSlice() {
        guard var set = vfoSet, set.slices.count < MultiSliceCapacity.maximumSlicesPerSession else { return }
        guard !sstvSelected else {
            errorMessage = "Choose another mode before adding a second VFO to SSTV."
            return
        }
        guard !isDuplexOpen, !isOpeningDuplex else {
            errorMessage = "Stop the transmitter before adding a second VFO slice."
            return
        }
        guard let selected = set.selectedSlice else { return }
        let halfSpanHz = set.sampleRateHz / 2
        let proposedFrequencyHz = selected.centerFrequencyHz + min(100_000, set.sampleRateHz / 8)
        let slice = VFOSliceConfiguration(
            centerFrequencyHz: min(max(proposedFrequencyHz, set.receiverCenterFrequencyHz - halfSpanHz),
                                   set.receiverCenterFrequencyHz + halfSpanHz),
            mode: selected.mode,
            squelchDBFS: selected.squelchDBFS,
            nfmConfiguration: selected.nfmConfiguration
        )
        do {
            try set.add(slice, capacity: vfoCapacity)
            commitVFOSet(set)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeVFOSlice(id: UUID) {
        guard var set = vfoSet else { return }
        do {
            try set.remove(id: id)
            commitVFOSet(set)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    package func selectVFOSlice(id: UUID) {
        guard var set = vfoSet else { return }
        do {
            try set.select(id: id)
            commitVFOSet(set)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func tuneSelectedVFO(to frequencyHz: Double) {
        guard var set = vfoSet, var selected = set.selectedSlice else { return }
        selected.centerFrequencyHz = frequencyHz
        do {
            try set.update(selected, capacity: vfoCapacity)
            commitVFOSet(set)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    package func setSelectedVFOMode(_ mode: DemodulationMode) {
        guard var set = vfoSet, var selected = set.selectedSlice else { return }
        selected.mode = mode
        selected.nfmConfiguration = mode == .fm ? (selected.nfmConfiguration ?? nfmConfiguration) : nil
        do {
            try set.update(selected, capacity: vfoCapacity)
            commitVFOSet(set)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func setSelectedVFOSquelch(_ squelchDBFS: Double) {
        guard var set = vfoSet, var selected = set.selectedSlice else { return }
        selected.squelchDBFS = squelchDBFS
        do {
            try set.update(selected, capacity: vfoCapacity)
            commitVFOSet(set)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func correctionKey(_ descriptor: DeviceDescriptor) -> String {
        "receiver.ppm.\(descriptor.transport.rawValue).\(descriptor.serialNumber ?? descriptor.id)"
    }

    func setCorrection(_ ppm: Double) {
        guard let selectedDevice, selectedDevice.transport != .simulator, (-200...200).contains(ppm) else { return }
        var proposed = configuration
        proposed.correctionPPM = ppm
        guard selectedDevice.tuningLimitsHz.contains(proposed.hardwareFrequencyHz) else {
            errorMessage = "This correction moves the LO outside the receiver range."
            return
        }
        configuration = proposed
        UserDefaults.standard.set(ppm, forKey: correctionKey(selectedDevice))
        updateConfiguration()
    }

    package var selectedDevice: DeviceDescriptor? { devices.first { $0.id == selectedDeviceID } }
    private var missingUSBDevice: DeviceDescriptor?
    package var isActive: Bool { phase == .receiving || phase == .connecting }
    package let captureDirectoryURL: URL
    private static var defaultCaptureDirectoryURL: URL {
        if let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return applicationSupport.appendingPathComponent("ChromaSDR/Recordings", isDirectory: true)
        }
        return FileManager.default.temporaryDirectory.appendingPathComponent("ChromaSDR/Recordings", isDirectory: true)
    }

    init(bookmarkStore: BookmarkStore = BookmarkStore(), atlas: ActivityAtlas = ActivityAtlas(),
         captureDirectoryURL: URL? = nil, hardware: any DeviceRepository = HardwareManager()) {
        self.hardware = hardware
        self.captureDirectoryURL = captureDirectoryURL ?? Self.defaultCaptureDirectoryURL
        recorder = IQCapture(directoryURL: self.captureDirectoryURL)
        self.atlas = atlas
        self.bookmarkStore = bookmarkStore
        let slice = VFOSliceConfiguration(
            centerFrequencyHz: configuration.centerFrequency,
            mode: configuration.demodulationMode,
            squelchDBFS: configuration.squelchDBFS,
            nfmConfiguration: nfmConfiguration
        )
        vfoSet = try? VFOSet(
            slices: [slice],
            selectedSliceID: slice.id,
            receiverCenterFrequencyHz: configuration.centerFrequency,
            sampleRateHz: configuration.sampleRate
        )
        let discoveredOutputDevices = (try? AudioDeviceCatalog.outputDevices()) ?? []
        outputDevices = discoveredOutputDevices
        outputDeviceID = AudioDeviceCatalog.restoreOutputDeviceID(from: discoveredOutputDevices)
        refreshAudioOutputDevices()
        Task { await loadBookmarks() }
    }

    // Preferences seed the pane once. At receiver start nil explicitly means System Default.
    package nonisolated static func makeAudioRenderer(
        outputDeviceID: AudioDeviceID?, defaults: UserDefaults = .standard
    ) -> AVAudioEngineRenderer {
        AVAudioEngineRenderer(outputDeviceID: outputDeviceID, restorePersistedDevice: false, defaults: defaults)
    }

    func refreshAudioOutputDevices() {
        do {
            let discovered = try AudioDeviceCatalog.outputDevices()
            let defaultID = try AudioDeviceCatalog.defaultOutputDeviceID()
            let resolution = try AudioDeviceCatalog.resolve(
                requestedID: outputDeviceID,
                defaultDeviceID: defaultID,
                devices: discovered
            )
            outputDevices = discovered
            effectiveOutputDevice = resolution.device
            audioOutputDeviceNotice = resolution.notice
            audioOutputDeviceError = nil
            guard let processor else { return }
            audioDeviceReconcileTask?.cancel()
            let requestedID = outputDeviceID
            audioDeviceReconcileTask = Task { [weak self] in
                let snapshot = await processor.refreshOutputDevice()
                guard !Task.isCancelled, let self, self.processor === processor,
                      self.outputDeviceID == requestedID else { return }
                self.applyAudioSnapshot(snapshot)
            }
        } catch {
            outputDevices = []
            effectiveOutputDevice = nil
            audioOutputDeviceNotice = nil
            audioOutputDeviceError = error.localizedDescription
        }
    }

    func monitorAudioOutputDevices() async {
        while !Task.isCancelled {
            refreshAudioOutputDevices()
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    func selectOutputDevice(_ deviceID: AudioDeviceID?) {
        outputDeviceID = deviceID
        AudioDeviceCatalog.persistOutputDeviceID(
            deviceID,
            device: outputDevices.first(where: { $0.id == deviceID })
        )
        refreshAudioOutputDevices()
        guard let processor else { return }
        Task { [weak self] in
            let snapshot = await processor.setOutputDevice(deviceID)
            guard let self, self.processor === processor, self.outputDeviceID == deviceID else { return }
            self.applyAudioSnapshot(snapshot)
        }
    }

    private func applyAudioSnapshot(_ snapshot: AudioOutputSnapshot) {
        audioStatus = configuration.demodulationMode == .raw ? "Raw I/Q · audio off" : snapshot.status
        audioChannelLayout = snapshot.channelLayout
        audioFailure = snapshot.lastError
        if snapshot.outputSampleRateHz == audioOutputRateHz {
            appliedAudioOutputRateHz = snapshot.outputSampleRateHz
            updateAudioOutputRateStatus(rate: snapshot.outputSampleRateHz, failure: snapshot.lastError)
        }
        if let id = snapshot.effectiveOutputDeviceID,
           let device = outputDevices.first(where: { $0.id == id }) {
            effectiveOutputDevice = device
        }
        audioOutputDeviceNotice = snapshot.outputDeviceNotice
    }

    private func updateAudioOutputRateStatus(rate: Double, failure: String?) {
        let prefix = "Output \(formattedAudioOutputRate(rate))"
        if failure != nil {
            audioOutputRateStatus = prefix + " · unavailable"
        } else {
            audioOutputRateStatus = prefix + (phase == .receiving ? " · applied" : " · ready")
        }
    }

    private func formattedAudioOutputRate(_ rate: Double) -> String {
        rate == 44_100 ? "44.1 kHz" : "\(Int(rate / 1_000)) kHz"
    }

    func setAudioOutputSampleRate(_ sampleRateHz: Double) {
        guard AudioOutput.isSupportedOutputSampleRate(sampleRateHz) else {
            audioOutputRateError = AudioOutputError.invalidOutputSampleRate(sampleRateHz).localizedDescription
            return
        }
        audioOutputRateError = nil
        guard sampleRateHz != audioOutputRateHz else { return }
        audioOutputRateHz = sampleRateHz
        let revision = UUID()
        audioOutputRateRevision = revision
        let previousTask = audioOutputRateTask
        guard let processor else {
            appliedAudioOutputRateHz = sampleRateHz
            updateAudioOutputRateStatus(rate: sampleRateHz, failure: nil)
            return
        }
        audioOutputRateStatus = "Output \(formattedAudioOutputRate(sampleRateHz)) · applying…"
        audioOutputRateTask = Task { [weak self] in
            await previousTask?.value
            guard let self, self.audioOutputRateRevision == revision, self.processor === processor else { return }
            do {
                let snapshot = try await processor.setAudioOutputSampleRate(sampleRateHz)
                guard self.audioOutputRateRevision == revision, self.processor === processor else { return }
                self.applyAudioSnapshot(snapshot)
                self.audioOutputRateError = nil
            } catch {
                guard self.audioOutputRateRevision == revision, self.processor === processor else { return }
                self.audioOutputRateHz = self.appliedAudioOutputRateHz
                self.audioOutputRateError = error.localizedDescription
                self.updateAudioOutputRateStatus(
                    rate: self.appliedAudioOutputRateHz,
                    failure: error.localizedDescription
                )
            }
            if self.audioOutputRateRevision == revision { self.audioOutputRateTask = nil }
        }
    }

    private func applyUDPAudioSnapshot(_ snapshot: UDPAudioSinkSnapshot) {
        if udpAudioEnabled != snapshot.isEnabled { udpAudioEnabled = snapshot.isEnabled }
        if udpAudioStatus != snapshot.status { udpAudioStatus = snapshot.status }
        if udpAudioError != snapshot.lastError { udpAudioError = snapshot.lastError }
        if udpAudioChannelLayout != snapshot.channelLayout { udpAudioChannelLayout = snapshot.channelLayout }
        if udpAudioPendingFrames != snapshot.pendingFrames { udpAudioPendingFrames = snapshot.pendingFrames }
        if udpAudioPendingBuffers != snapshot.pendingBuffers { udpAudioPendingBuffers = snapshot.pendingBuffers }
        if udpAudioPendingMilliseconds != snapshot.pendingMilliseconds { udpAudioPendingMilliseconds = snapshot.pendingMilliseconds }
        if udpAudioDroppedFrames != snapshot.droppedFrames { udpAudioDroppedFrames = snapshot.droppedFrames }
        if udpAudioSentFrames != snapshot.sentFrames { udpAudioSentFrames = snapshot.sentFrames }
        if udpAudioSentPackets != snapshot.sentPackets { udpAudioSentPackets = snapshot.sentPackets }
        if udpAudioFailedPackets != snapshot.failedPackets { udpAudioFailedPackets = snapshot.failedPackets }
        if udpAudioErrorCount != snapshot.errorCount { udpAudioErrorCount = snapshot.errorCount }
    }

    private func applyDecoderSnapshot(_ snapshot: ReceiverDecoderSnapshot) {
        if decoderEnabled != snapshot.enabled { decoderEnabled = snapshot.enabled }
        if decoderStatus != snapshot.status { decoderStatus = snapshot.status }
        if decoderPackets.map(\.packet) != snapshot.packets.map(\.packet) {
            decoderPackets = snapshot.packets
        }
        if decoderError != snapshot.error { decoderError = snapshot.error }
    }

    private func applyPOCSAGSnapshot(_ snapshot: ReceiverPOCSAGSnapshot) {
        if pocsagEnabled != snapshot.enabled { pocsagEnabled = snapshot.enabled }
        if pocsagBaudRate != snapshot.baudRate { pocsagBaudRate = snapshot.baudRate }
        if pocsagStatus != snapshot.status { pocsagStatus = snapshot.status }
        if pocsagMessages != snapshot.messages { pocsagMessages = snapshot.messages }
        if pocsagError != snapshot.error { pocsagError = snapshot.error }
    }

    private func applyMorseSnapshot(_ snapshot: ReceiverMorseSnapshot) {
        if morseEnabled != snapshot.enabled { morseEnabled = snapshot.enabled }
        if morseStatus != snapshot.status { morseStatus = snapshot.status }
        if morseMessages != snapshot.messages { morseMessages = snapshot.messages }
        if morseError != snapshot.error { morseError = snapshot.error }
    }

    private func applyDTMFSnapshot(_ snapshot: ReceiverDTMFSnapshot) {
        if dtmfEnabled != snapshot.enabled { dtmfEnabled = snapshot.enabled }
        if dtmfStatus != snapshot.status { dtmfStatus = snapshot.status }
        if dtmfMessages != snapshot.messages { dtmfMessages = snapshot.messages }
        if dtmfError != snapshot.error { dtmfError = snapshot.error }
    }

    private func applyMotionSnapshot(_ snapshot: ReceiverMotionSnapshot) {
        if motionEnabled != snapshot.enabled { motionEnabled = snapshot.enabled }
        if motionArmed != snapshot.armed { motionArmed = snapshot.armed }
        if motionStatus != snapshot.status { motionStatus = snapshot.status }
        if motionClipCount != snapshot.completedClipCount { motionClipCount = snapshot.completedClipCount }
        if motionError != snapshot.error { motionError = snapshot.error }
    }

    func setDecoderEnabled(_ enabled: Bool) async {
        decoderEnabled = enabled
        decoderPackets = []
        decoderError = nil
        decoderStatus = enabled ? "AX.25 starting…" : "AX.25 off"
        guard let processor else {
            decoderStatus = enabled ? "AX.25 starts with receiver" : "AX.25 off"
            return
        }
        do {
            try await processor.setDecoderEnabled(enabled)
            guard self.processor === processor else { return }
            applyDecoderSnapshot(await processor.decoderSnapshot())
        } catch {
            guard self.processor === processor else { return }
            decoderEnabled = false
            decoderStatus = "AX.25 unavailable"
            decoderError = error.localizedDescription
        }
    }

    func setPOCSAGEnabled(_ enabled: Bool) async {
        pocsagEnabled = enabled
        pocsagMessages = []
        pocsagError = nil
        pocsagStatus = enabled ? "POCSAG starting…" : "POCSAG off"
        guard let processor else {
            pocsagStatus = enabled ? "POCSAG starts with receiver" : "POCSAG off"
            return
        }
        do {
            try await processor.setPOCSAGEnabled(enabled)
            guard self.processor === processor else { return }
            applyPOCSAGSnapshot(await processor.pocsagSnapshot())
        } catch {
            guard self.processor === processor else { return }
            pocsagEnabled = false
            pocsagStatus = "POCSAG unavailable"
            pocsagError = error.localizedDescription
        }
    }

    func setPOCSAGBaudRate(_ baudRate: POCSAGBaudRate) async {
        pocsagBaudRate = baudRate
        pocsagMessages = []
        pocsagError = nil
        pocsagStatus = pocsagEnabled ? "POCSAG starting…" : "POCSAG off"
        guard let processor else {
            pocsagStatus = pocsagEnabled ? "POCSAG starts with receiver" : "POCSAG off"
            return
        }
        do {
            try await processor.setPOCSAGBaudRate(baudRate)
            guard self.processor === processor else { return }
            applyPOCSAGSnapshot(await processor.pocsagSnapshot())
        } catch {
            guard self.processor === processor else { return }
            pocsagStatus = "POCSAG unavailable"
            pocsagError = error.localizedDescription
        }
    }

    func setMorseEnabled(_ enabled: Bool) async {
        morseEnabled = enabled
        morseMessages = []
        morseError = nil
        morseStatus = enabled ? "Morse starting…" : "Morse off"
        guard let processor else {
            morseStatus = enabled ? "Morse starts with receiver" : "Morse off"
            return
        }
        do {
            try await processor.setMorseEnabled(enabled)
            guard self.processor === processor else { return }
            applyMorseSnapshot(await processor.morseSnapshot())
        } catch {
            guard self.processor === processor else { return }
            morseEnabled = false
            morseStatus = "Morse unavailable"
            morseError = error.localizedDescription
        }
    }

    func updateMorseConfiguration() async {
        morseError = nil
        morseStatus = morseEnabled ? "Morse starting…" : "Morse off"
        guard let processor else {
            do {
                _ = try MorseDecoder(configuration: morseConfiguration)
                morseStatus = morseEnabled ? "Morse starts with receiver" : "Morse off"
            } catch {
                morseError = error.localizedDescription
                morseStatus = "Morse configuration invalid"
            }
            return
        }
        do {
            try await processor.setMorseConfiguration(morseConfiguration)
            guard self.processor === processor else { return }
            applyMorseSnapshot(await processor.morseSnapshot())
        } catch {
            guard self.processor === processor else { return }
            let applied = await processor.morseSnapshot()
            morseToneFrequencyHz = applied.configuration.toneFrequencyHz
            morseThreshold = applied.configuration.threshold
            morseMinimumWordsPerMinute = applied.configuration.minimumWordsPerMinute
            morseMaximumWordsPerMinute = applied.configuration.maximumWordsPerMinute
            morseError = error.localizedDescription
            morseStatus = "Morse configuration invalid"
        }
    }

    package func setTrafficDecoder(_ decoder: TrafficDecoder?) async {
        if decoder != trafficDecoder { stopTrafficOutput() }
        trafficDecoder = decoder
        shipping = AISSnapshot()
        trafficRevision &+= 1
        aircraft = ADSBSnapshot()
        await processor?.setTrafficDecoder(decoder, revision: trafficRevision, reference: adsbReference)
    }

    package func setADSBReference(_ reference: ADSBReference?) async {
        adsbReference = reference
        if trafficDecoder == .adsb { await setTrafficDecoder(.adsb) }
    }

    package func startTrafficOutput(_ destination: TrafficOutput.Destination) async {
        guard phase == .receiving, let processor else { return }
        switch (trafficDecoder, destination) {
        case (.adsb, .beast), (.ais, .ais): break
        default: return
        }
        trafficOutput?.stop()
        let output = TrafficOutput(destination)
        trafficOutput = output
        await processor.setTrafficOutput(output)
    }

    package func stopTrafficOutput() {
        guard let output = trafficOutput else { return }
        output.stop()
        trafficOutput = nil
        if let processor { Task { await processor.clearTrafficOutput(output) } }
    }

    package var canTunePreset: Bool {
        selectedDevice?.supportsReceive == true && phase != .connecting && !isScanning && !isApplyingConfiguration
            && !isApplyingScriptCommands && !hasRecordingInProgress && !isOpeningDuplex && !isDuplexOpen && !isMultiSlice
    }

    package func tunePreset(to frequencyHz: Double, decoder: TrafficDecoder? = nil, spacing: AirbandSpacing? = nil) async {
        guard canTunePreset, let selectedDevice else { return }
        var next = configuration
        if let decoder, !decoder.ratesHz.contains(next.sampleRate) {
            guard let rate = selectedDevice.sampleRates.first(where: decoder.ratesHz.contains) else {
                errorMessage = "\(decoder.rawValue) requires a different receiver sample rate."
                return
            }
            next.sampleRate = rate
        }
        if sstvSelected { await setSSTVMode(false) }
        if decoder != nil || trafficDecoder != nil { await setTrafficDecoder(decoder) }
        guard canTunePreset, self.selectedDeviceID == selectedDevice.id else { return }
        next.demodulationMode = decoder == nil ? .am : .raw
        tuningStepHz = spacing?.stepHz
        tuneSelectedChannel(to: frequencyHz, using: next)
        await waitForConfigurationIdle()
    }

    func setDTMFEnabled(_ enabled: Bool) async {
        dtmfEnabled = enabled
        dtmfMessages = []
        dtmfError = nil
        dtmfStatus = enabled ? "DTMF starting…" : "DTMF off"
        guard let processor else {
            dtmfStatus = enabled ? "DTMF starts with receiver" : "DTMF off"
            return
        }
        do {
            try await processor.setDTMFEnabled(enabled)
            guard self.processor === processor else { return }
            applyDTMFSnapshot(await processor.dtmfSnapshot())
        } catch {
            guard self.processor === processor else { return }
            dtmfEnabled = false
            dtmfStatus = "DTMF unavailable"
            dtmfError = error.localizedDescription
        }
    }

    func updateDTMFConfiguration() async {
        dtmfError = nil
        dtmfStatus = dtmfEnabled ? "DTMF starting…" : "DTMF off"
        guard let processor else {
            do {
                _ = try DTMFDecoder(configuration: dtmfConfiguration)
                dtmfStatus = dtmfEnabled ? "DTMF starts with receiver" : "DTMF off"
            } catch {
                dtmfError = error.localizedDescription
                dtmfStatus = "DTMF configuration invalid"
            }
            return
        }
        do {
            try await processor.setDTMFConfiguration(dtmfConfiguration)
            guard self.processor === processor else { return }
            applyDTMFSnapshot(await processor.dtmfSnapshot())
        } catch {
            guard self.processor === processor else { return }
            let applied = await processor.dtmfSnapshot()
            dtmfMinimumWindowPowerDBFS = 10 * log10(max(applied.configuration.minimumWindowPower, 1e-12))
            dtmfMaximumTwistDB = applied.configuration.maximumTwistDB
            dtmfMinimumToneSeconds = applied.configuration.minimumToneSeconds
            dtmfMinimumGapSeconds = applied.configuration.minimumGapSeconds
            dtmfError = error.localizedDescription
            dtmfStatus = "DTMF configuration invalid"
        }
    }

    func setMotionEnabled(_ enabled: Bool) async {
        motionEnabled = enabled
        motionArmed = false
        motionClipCount = 0
        motionError = nil
        motionStatus = enabled ? "Motion clips starting…" : "Motion clips off"
        guard let processor else {
            motionStatus = enabled ? "Motion clips start with receiver" : "Motion clips off"
            return
        }
        do {
            try await processor.configureMotionClip(enabled: enabled, thresholdDB: motionThresholdDB)
            guard self.processor === processor else { return }
            applyMotionSnapshot(await processor.motionSnapshot())
        } catch {
            guard self.processor === processor else { return }
            motionEnabled = false
            motionStatus = "Motion clips unavailable"
            motionError = error.localizedDescription
        }
    }

    func setMotionThresholdDB(_ thresholdDB: Double) async {
        motionThresholdDB = thresholdDB
        guard motionEnabled else { return }
        guard let processor else {
            motionStatus = "Motion clips start with receiver"
            return
        }
        do {
            try await processor.configureMotionClip(enabled: true, thresholdDB: thresholdDB)
            guard self.processor === processor else { return }
            applyMotionSnapshot(await processor.motionSnapshot())
        } catch {
            guard self.processor === processor else { return }
            motionArmed = false
            await processor.setMotionClipArmed(false)
            motionStatus = "Motion clip threshold invalid"
            motionError = error.localizedDescription
        }
    }

    func setMotionArmed(_ armed: Bool) async {
        guard motionEnabled else { return }
        if armed {
            guard !clipArmed else {
                motionError = "Disarm the manual clip before arming Motion Clip."
                return
            }
            guard processor != nil, phase == .receiving else {
                motionError = "Start the receiver before arming Motion Clip."
                return
            }
        }
        guard let processor else { return }
        await processor.setMotionClipArmed(armed)
        guard self.processor === processor else { return }
        applyMotionSnapshot(await processor.motionSnapshot())
    }

    func resetMotionClips() async {
        motionClipCount = 0
        motionError = nil
        guard let processor else {
            motionStatus = motionEnabled ? "Motion clips start with receiver" : "Motion clips off"
            return
        }
        await processor.resetMotionClip()
        guard self.processor === processor else { return }
        applyMotionSnapshot(await processor.motionSnapshot())
    }

    private func refreshUDPAudioSnapshot(using processor: ReceiverProcessor) async {
        let snapshot = await processor.udpAudioSnapshot()
        guard self.processor === processor else { return }
        applyUDPAudioSnapshot(snapshot)
    }

    func updateUDPAudioHost(_ host: String) {
        udpAudioHost = host
        udpAudioError = nil
    }

    func updateUDPAudioPortText(_ text: String) {
        udpAudioPortText = text
        udpAudioError = nil
    }

    func applyUDPAudioDestination() async {
        do {
            let destination = try validatedUDPAudioDestination()
            udpAudioHost = destination.host
            appliedUDPAudioHost = destination.host
            udpAudioPort = destination.port
            udpAudioPortText = String(destination.port)
            udpAudioError = nil
            await applyUDPAudioConfiguration(
                enabled: udpAudioEnabled,
                host: destination.host,
                port: destination.port
            )
        } catch {
            udpAudioError = error.localizedDescription
        }
    }

    func setUDPAudioEnabled(_ enabled: Bool) async {
        guard enabled else {
            udpAudioEnabled = false
            udpAudioError = nil
            await applyUDPAudioConfiguration(enabled: false, host: "", port: 0)
            return
        }
        do {
            let destination = try validatedUDPAudioDestination()
            guard (selectedVFOSlice?.mode ?? configuration.demodulationMode) != .raw else {
                throw SDRError.invalidConfiguration("Select a demodulated VFO mode before enabling UDP audio.")
            }
            udpAudioHost = destination.host
            appliedUDPAudioHost = destination.host
            udpAudioPort = destination.port
            udpAudioPortText = String(destination.port)
            udpAudioEnabled = true
            udpAudioError = nil
            await applyUDPAudioConfiguration(
                enabled: true,
                host: destination.host,
                port: destination.port
            )
        } catch {
            udpAudioEnabled = false
            udpAudioError = error.localizedDescription
        }
    }

    private func validatedUDPAudioDestination() throws -> (host: String, port: UInt16) {
        let trimmed = udpAudioPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = UInt16(trimmed), port > 0 else {
            throw SDRError.invalidConfiguration("UDP audio port must be a whole number from 1 to 65535.")
        }
        return try ReceiverProcessor.validateUDPAudioDestination(host: udpAudioHost, port: port)
    }

    private func applyUDPAudioConfiguration(enabled: Bool, host: String, port: UInt16) async {
        guard let processor else {
            udpAudioStatus = enabled ? "UDP audio starts with receiver" : "UDP audio off"
            if !enabled { resetUDPAudioCounters() }
            return
        }
        do {
            try await processor.configureUDPAudio(enabled: enabled, host: host, port: port)
            guard self.processor === processor else {
                try? await processor.configureUDPAudio(enabled: false, host: "", port: 0)
                return
            }
            await refreshUDPAudioSnapshot(using: processor)
        } catch {
            guard self.processor === processor else {
                try? await processor.configureUDPAudio(enabled: false, host: "", port: 0)
                return
            }
            udpAudioEnabled = false
            udpAudioError = error.localizedDescription
            udpAudioStatus = "UDP audio unavailable"
        }
    }

    private func resetUDPAudioCounters() {
        udpAudioChannelLayout = .mono
        udpAudioPendingFrames = 0
        udpAudioPendingBuffers = 0
        udpAudioPendingMilliseconds = 0
        udpAudioDroppedFrames = 0
        udpAudioSentFrames = 0
        udpAudioSentPackets = 0
        udpAudioFailedPackets = 0
        udpAudioErrorCount = 0
    }

    func updateRigctlPortText(_ text: String) {
        rigctlPortText = text
        rigctlError = nil
    }

    func setRigctlEnabled(_ enabled: Bool) async {
        if enabled {
            await startRigctlServer()
        } else {
            stopRigctlServer()
        }
    }

    func startRigctlServer() async {
        guard rigctlServer == nil, rigctlPendingServer == nil else { return }
        do {
            await startRigctlListener(on: try validatedRigctlPort())
        } catch {
            rigctlError = error.localizedDescription
        }
    }

    func applyRigctlPort() async {
        guard !rigctlStarting else { return }
        do {
            let port = try validatedRigctlPort()
            guard rigctlEnabled else {
                rigctlPortText = String(port)
                rigctlError = nil
                return
            }
            guard rigctlPort != port else {
                rigctlPortText = String(port)
                rigctlError = nil
                return
            }
            await startRigctlListener(on: port)
        } catch {
            rigctlError = error.localizedDescription
        }
    }

    func stopRigctlServer() {
        rigctlGeneration = UUID()
        rigctlCommandGeneration = UUID()
        rigctlStarting = false
        let runningServer = rigctlServer
        let pendingServer = rigctlPendingServer
        rigctlServer = nil
        rigctlPendingServer = nil
        rigctlMonitorTask?.cancel()
        rigctlMonitorTask = nil
        runningServer?.stop()
        pendingServer?.stop()
        rigctlEnabled = false
        rigctlPort = nil
        rigctlClientCount = 0
        rigctlStatus = "rigctld off"
        rigctlError = nil
    }

    private func validatedRigctlPort() throws -> UInt16 {
        let trimmed = rigctlPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = UInt16(trimmed), port > 0 else {
            throw SDRError.invalidConfiguration("rigctld port must be a whole number from 1 to 65535.")
        }
        return port
    }

    private func startRigctlListener(on port: UInt16) async {
        let previousPortText = rigctlPortText
        let generation = UUID()
        rigctlGeneration = generation
        let server: RigctlServer
        do {
            server = try RigctlServer(handler: ReceiverRigctlAdapter(session: self), port: port)
        } catch {
            rigctlError = error.localizedDescription
            if rigctlServer == nil { rigctlStatus = "rigctld unavailable" }
            return
        }
        rigctlPendingServer = server
        rigctlStarting = true
        rigctlError = nil
        if rigctlServer == nil {
            rigctlStatus = "Starting on \(RigctlServer.loopbackHost):\(port)…"
        }
        do {
            let boundPort = try await server.start()
            guard rigctlGeneration == generation, rigctlPendingServer === server else {
                server.stop()
                return
            }
            rigctlServer?.stop()
            rigctlPendingServer = nil
            rigctlServer = server
            rigctlEnabled = true
            rigctlStarting = false
            rigctlPort = boundPort
            rigctlPortText = String(boundPort)
            rigctlStatus = "Listening on \(RigctlServer.loopbackHost):\(boundPort)"
            monitorRigctlServer(server)
        } catch {
            server.stop()
            guard rigctlGeneration == generation, rigctlPendingServer === server else { return }
            rigctlPendingServer = nil
            rigctlStarting = false
            rigctlPortText = previousPortText
            rigctlError = error.localizedDescription
            if rigctlServer == nil {
                rigctlPort = nil
                rigctlStatus = "rigctld unavailable"
            }
        }
    }

    private func monitorRigctlServer(_ server: RigctlServer) {
        rigctlMonitorTask?.cancel()
        rigctlMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.rigctlServer === server else { return }
                let activeConnections = server.snapshot.activeConnections
                if self.rigctlClientCount != activeConnections {
                    self.rigctlClientCount = activeConnections
                }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
    }

    fileprivate func rigctlReceiverState() throws -> RigctlReceiverState {
        guard rigctlEnabled else { throw CancellationError() }
        guard let set = vfoSet, let selected = set.selectedSlice,
              let index = set.slices.firstIndex(where: { $0.id == selected.id }) else {
            throw SDRError.invalidConfiguration("The receiver has no selected VFO slice.")
        }
        // ChromaSDR demodulates the full receiver span and has no separate passband control.
        let passbandHz = Int(min(max(set.sampleRateHz.rounded(), 1), Double(Int32.max)))
        let halfSpanHz = set.sampleRateHz / 2
        return RigctlReceiverState(
            frequencyHz: selected.centerFrequencyHz,
            frequencyRangeHz: (set.receiverCenterFrequencyHz - halfSpanHz)...(set.receiverCenterFrequencyHz + halfSpanHz),
            mode: selected.mode,
            passbandHz: passbandHz,
            vfo: index == 0 ? "VFOA" : "VFOB",
            hasVFOB: set.slices.count > 1,
            squelchDBFS: selected.squelchDBFS
        )
    }

    fileprivate func performRigctlCommand(_ command: RigctlCommand) async throws -> RigctlReceiverState {
        guard rigctlEnabled else { throw CancellationError() }
        try Task.checkCancellation()
        let commandGeneration = rigctlCommandGeneration
        let previousDSPError = dspErrorMessage
        errorMessage = nil
        switch command {
        case .setFrequencyHz(let frequencyHz):
            tuneSelectedVFO(to: frequencyHz)
        case .setMode(let mode, _):
            setSelectedVFOMode(mode)
        case .setVFO(let vfo):
            guard var set = vfoSet else { throw SDRError.invalidConfiguration("The receiver has no VFO slices.") }
            switch vfo.uppercased() {
            case "VFOA":
                guard let first = set.slices.first else { throw SDRError.invalidConfiguration("The receiver has no VFO slices.") }
                try set.select(id: first.id)
                commitVFOSet(set)
            case "VFOB":
                guard set.slices.count > 1, let second = set.slices.dropFirst().first else {
                    throw SDRError.invalidConfiguration("VFO B is not available. Add a second VFO slice first.")
                }
                try set.select(id: second.id)
                commitVFOSet(set)
            case "CURRVFO", "VFO", "RX":
                break
            default:
                throw SDRError.invalidConfiguration("Unsupported VFO selection.")
            }
        case .setSquelchDBFS(let squelchDBFS):
            setSelectedVFOSquelch(squelchDBFS)
        }
        await waitForConfigurationIdle()
        try Task.checkCancellation()
        guard rigctlEnabled, rigctlCommandGeneration == commandGeneration else { throw CancellationError() }
        if let error = errorMessage { throw SDRError.invalidConfiguration(error) }
        if let error = dspErrorMessage, error != previousDSPError { throw SDRError.invalidConfiguration(error) }
        return try rigctlReceiverState()
    }

    func setBiasTee(enabled: Bool, confirmed: Bool) async {
        guard !enabled || confirmed else {
            biasTeeError = "Confirm the antenna-power change before enabling the bias tee."
            return
        }
        guard let control = device as? any BiasTeeControl, phase == .receiving else {
            biasTeeError = "Bias tee control is unavailable on the active receiver."
            return
        }
        guard !biasTeeBusy else { return }
        biasTeeBusy = true
        biasTeeError = nil
        defer { if device === control { biasTeeBusy = false } }
        do {
            try await control.setBiasTee(enabled: enabled)
            guard device === control else {
                try? await control.setBiasTee(enabled: false)
                return
            }
            let state = await control.biasTeeState
            guard device === control else {
                try? await control.setBiasTee(enabled: false)
                return
            }
            biasTeeState = state
        } catch {
            guard device === control else {
                try? await control.setBiasTee(enabled: false)
                return
            }
            let state = await control.biasTeeState
            guard device === control else {
                try? await control.setBiasTee(enabled: false)
                return
            }
            biasTeeState = state
            biasTeeError = error.localizedDescription
        }
    }

    func reconcileDiscovery(_ discovered: [DeviceDescriptor], issues: [String], reserved: Set<String>) {
        if isPairedTransmitterPane {
            devices = discovered
            return
        }
        guard let previous = selectedDevice ?? missingUSBDevice,
              previous.transport == .pluto || previous.transport == .rtlSDR else {
            updateAvailableDevices(discovered, issues: issues, reserved: reserved)
            return
        }
        let matching = discovered.filter { candidate in
            guard candidate.transport == previous.transport else { return false }
            if let serial = previous.serialNumber, !serial.isEmpty { return candidate.serialNumber == serial }
            return candidate.id == previous.id
        }
        if missingUSBDevice == nil, matching.contains(where: { $0.id == previous.id }) {
            updateAvailableDevices(discovered, issues: issues)
            return
        }
        if isScanning { stopScan() }
        if isActive || isDuplexOpen || isOpeningDuplex { stop() }
        let name = previous.transport == .pluto ? "Pluto" : "RTL-SDR"
        if matching.count == 1, let current = matching.first, !reserved.contains(current.id) {
            missingUSBDevice = nil
            selectedDeviceID = current.id
            statusMessage = current.id == previous.id
                ? "\(name) reconnected at \(current.id). Review settings before restarting."
                : "\(name) USB address changed from \(previous.id) to \(current.id). Serial matched. Review settings before restarting."
        } else {
            missingUSBDevice = previous
            selectedDeviceID = nil
            statusMessage = "\(name) at \(previous.id) is unavailable. Check USB and choose Refresh Devices (⌘R), or select a receiver."
        }
        display.publish(nil)
        errorMessage = statusMessage
        updateAvailableDevices(discovered, issues: issues)
    }

    package func updateAvailableDevices(_ discovered: [DeviceDescriptor], issues: [String] = [], reserved: Set<String> = []) {
        let previousID = selectedDeviceID
        devices = discovered
        if missingUSBDevice == nil, !discovered.contains(where: { $0.id == previousID }) {
            selectedDeviceID = discovered.first {
                ($0.transport == .rtlSDR || $0.transport == .pluto) && !reserved.contains($0.id)
            }?.id ?? discovered.first(where: { $0.transport == .simulator })?.id
        }
        if phase == .idle, !isScanning, previousID != selectedDeviceID { applyDeviceDefaults() }
        let issueDetails = issues.isEmpty ? "No discovery issues." : issues.joined(separator: "\n")
        discoveryIssueDetails = issueDetails
        if phase == .idle {
            display.diagnostics = "Discovery complete\n\(discovered.map(\.name).joined(separator: "\n"))\n\(issueDetails)"
        }
    }

    private func applyDeviceDefaults() {
        guard let descriptor = selectedDevice else { return }
        if !descriptor.sampleRates.contains(configuration.sampleRate) {
            let defaultRate = ReceiverConfiguration().sampleRate
            configuration.sampleRate = descriptor.sampleRates.contains(defaultRate)
                ? defaultRate : descriptor.sampleRates.first ?? defaultRate
        }
        if !hasAppliedDeviceDefaults, configuration.centerFrequency == ReceiverConfiguration().centerFrequency {
            let range = descriptor.frequencyRange
            configuration.centerFrequency = min(max(configuration.centerFrequency, range.lowerBound), range.upperBound)
        }
        hasAppliedDeviceDefaults = true
        configuration.rfInputID = nil
        configuration.gainDB = nil
        configuration.fftSize = 2_048
        configuration.correctionPPM = UserDefaults.standard.double(forKey: correctionKey(descriptor))
        vfoSet = nil
        vfoSet = try? vfoSet(for: configuration)
    }

    func selectDevice(_ id: String?) {
        guard id != selectedDeviceID else { return }
        if isScanning { stopScan() }
        if phase != .idle { stop() }
        missingUSBDevice = nil
        errorMessage = nil
        selectedDeviceID = id
        scanSignals = []
        display.publish(nil)
        sensing.snapshot = nil
        clearWaterfallHistory()
        sensingSessionID = nil
        lastSensingAt = nil
        sensingNeedsRefresh = false
        applyDeviceDefaults()
        statusMessage = selectedDevice.map { "\($0.name) selected." } ?? "Choose a receiver and press Start."
        display.diagnostics = statusMessage
    }

    func start() {
        startReceive(using: nil)
    }

    private func startReceive(using preopened: (any SDRDevice)?) {
        if let selectedDevice, ReceiverWorkspacePolicy.oscillatorUses(selectedDevice, excluding: self) {
            errorMessage = "Stop the text listener or oscillator using this receiver first."
            return
        }
        guard oscillator?.isRunning != true else {
            errorMessage = "Stop the RTL oscillator before starting this receiver."
            return
        }
        guard phase == .idle, !isScanning, preopened != nil || (duplexOpenID == nil && duplexDevice == nil) else { return }
        guard let descriptor = selectedDevice else {
            errorMessage = "Select a receiver before starting."
            return
        }
        guard descriptor.supportsReceive else {
            errorMessage = "This radio has only TX channels. Switch to Transmitter or choose a receiver."
            return
        }
        guard descriptor.tuningLimitsHz.contains(configuration.centerFrequency) else {
            errorMessage = "Frequency is outside the receiver's supported range."
            return
        }
        do {
            try validateDSPConfigurations()
            try validateVFOSet()
            let synchronizedSet = try vfoSet(for: configuration)
            vfoSet = synchronizedSet
        } catch {
            dspErrorMessage = error.localizedDescription
            errorMessage = "DSP settings need attention. " + error.localizedDescription
            return
        }
        display.publish(nil)
        resetSpectrumViewport()
        clearWaterfallHistory()
        phase = .connecting
        errorMessage = nil
        biasTeeState = nil
        biasTeeError = nil
        biasTeeBusy = false
        statusMessage = "Opening \(descriptor.name)…"
        display.diagnostics = statusMessage
        let sessionID = UUID()
        receiveSessionID = sessionID
        let pendingShutdown = shutdownTask
        receiveTask = Task { [weak self] in
            guard let self else { return }
            var opened: (any SDRDevice)?
            do {
                await pendingShutdown?.value
                guard !Task.isCancelled, self.receiveSessionID == sessionID else { return }
                if let preopened {
                    opened = preopened
                } else {
                    opened = try await self.hardware.open(descriptor)
                }
                let activeDevice = opened
                guard let activeDevice else { return }
                if Task.isCancelled || self.receiveSessionID != sessionID { await activeDevice.stop(); return }
                let startingConfiguration = self.configuration
                try await activeDevice.start(configuration: startingConfiguration)
                if Task.isCancelled || self.receiveSessionID != sessionID { await activeDevice.stop(); return }
                guard let startingVFOSet = self.vfoSet else { throw SDRError.invalidConfiguration("The receiver has no VFO slice.") }
                let processor = try ReceiverProcessor(
                    startingVFOSet,
                    fftSize: self.configuration.fftSize,
                    audioDSPConfiguration: self.audioDSPConfiguration,
                    iqCorrectionConfiguration: self.iqCorrectionConfiguration,
                    spectrumAnalyzerConfiguration: self.spectrumAnalyzerConfiguration,
                    renderer: Self.makeAudioRenderer(outputDeviceID: self.outputDeviceID)
                )
                self.aircraft = ADSBSnapshot()
                self.shipping = AISSnapshot()
                await processor.setTrafficDecoder(self.trafficDecoder, revision: self.trafficRevision, reference: self.adsbReference)
                do {
                    try await processor.setDecoderEnabled(self.decoderEnabled)
                } catch {
                    self.decoderEnabled = false
                    self.decoderError = error.localizedDescription
                }
                do {
                    try await processor.setPOCSAGBaudRate(self.pocsagBaudRate)
                    try await processor.setPOCSAGEnabled(self.pocsagEnabled)
                } catch {
                    self.pocsagEnabled = false
                    self.pocsagError = error.localizedDescription
                }
                var morseStartupError: String?
                do {
                    try await processor.setMorseConfiguration(self.morseConfiguration)
                    try await processor.setMorseEnabled(self.morseEnabled)
                } catch {
                    self.morseEnabled = false
                    morseStartupError = error.localizedDescription
                }
                var dtmfStartupError: String?
                do {
                    try await processor.setDTMFConfiguration(self.dtmfConfiguration)
                    try await processor.setDTMFEnabled(self.dtmfEnabled)
                } catch {
                    self.dtmfEnabled = false
                    dtmfStartupError = error.localizedDescription
                }
                do {
                    try await processor.configureMotionClip(enabled: self.motionEnabled, thresholdDB: self.motionThresholdDB)
                } catch {
                    self.motionEnabled = false
                    self.motionError = error.localizedDescription
                }
                self.applyDecoderSnapshot(await processor.decoderSnapshot())
                self.applyPOCSAGSnapshot(await processor.pocsagSnapshot())
                self.applyMorseSnapshot(await processor.morseSnapshot())
                self.applyDTMFSnapshot(await processor.dtmfSnapshot())
                if let morseStartupError {
                    self.morseError = morseStartupError
                    self.morseStatus = "Morse configuration invalid"
                }
                if let dtmfStartupError {
                    self.dtmfError = dtmfStartupError
                    self.dtmfStatus = "DTMF configuration invalid"
                }
                self.applyMotionSnapshot(await processor.motionSnapshot())
                let readback = await activeDevice.readback()
                guard !Task.isCancelled, self.receiveSessionID == sessionID else { await activeDevice.stop(); return }
                var startingBiasTeeState: BiasTeeState?
                if let control = activeDevice as? any BiasTeeControl {
                    startingBiasTeeState = await control.biasTeeState
                }
                guard !Task.isCancelled, self.receiveSessionID == sessionID else { await activeDevice.stop(); return }
                let startingMode = startingVFOSet.selectedSlice?.mode ?? .raw
                do {
                    try await processor.configureUDPAudio(
                        enabled: self.udpAudioEnabled && startingMode != .raw,
                        host: self.appliedUDPAudioHost,
                        port: self.udpAudioPort
                    )
                    let udpSnapshot = await processor.udpAudioSnapshot()
                    guard !Task.isCancelled, self.receiveSessionID == sessionID else {
                        try? await processor.configureUDPAudio(enabled: false, host: "", port: 0)
                        await activeDevice.stop()
                        return
                    }
                    self.applyUDPAudioSnapshot(udpSnapshot)
                } catch {
                    self.udpAudioEnabled = false
                    self.udpAudioError = error.localizedDescription
                    self.udpAudioStatus = "UDP audio unavailable"
                    try? await processor.configureUDPAudio(enabled: false, host: "", port: 0)
                }
                guard !Task.isCancelled, self.receiveSessionID == sessionID else {
                    try? await processor.configureUDPAudio(enabled: false, host: "", port: 0)
                    await activeDevice.stop()
                    return
                }
                self.readback = readback
                remoteReadbackMessage = descriptor.transport.manuallyAdded
                    ? (readback?.summary ?? "Readback unavailable") : "Not connected"
                self.device = activeDevice
                self.processor = processor
                // A handoff during device startup must reach the same processor before samples flow.
                let audioSnapshot = await processor.configure(
                    mode: startingMode, squelchDBFS: startingVFOSet.selectedSlice?.squelchDBFS ?? 0,
                    audioEnabled: self.audioEnabled, volume: self.volume, outputSampleRateHz: self.audioOutputRateHz
                )
                guard !Task.isCancelled, self.receiveSessionID == sessionID else { return }
                self.applyAudioSnapshot(audioSnapshot)
                self.biasTeeState = startingBiasTeeState
                self.appliedConfiguration = startingConfiguration
                self.scheduleDSPConfigurationUpdate()
                if self.configuration != startingConfiguration { self.updateConfiguration() }
                if self.sstvSelected {
                    await self.setSSTVMode(true)
                    guard !Task.isCancelled, self.receiveSessionID == sessionID else { return }
                }
                self.phase = .receiving
                self.updateAudioOutputRateStatus(rate: self.appliedAudioOutputRateHz, failure: self.audioFailure)
                self.statusMessage = "Receiving \(descriptor.name)"
                self.display.diagnostics = "Waiting for I/Q samples…"
                self.consume(activeDevice.samples(), processor: processor, sessionID: sessionID)
            } catch {
                let detail = await opened?.lastError
                if let duplex = preopened as? any DuplexSDRDevice {
                    let report = await duplex.stopTransmit()
                    await duplex.disconnect()
                    if self.duplexDevice === duplex {
                        if !report.txOffVerified { self.lastDuplexTXOffReport = report }
                        self.duplexDevice = nil
                        self.duplexMonitor = nil
                    }
                } else {
                    await opened?.stop()
                }
                guard !Task.isCancelled, self.receiveSessionID == sessionID else { return }
                self.phase = .idle
                self.receiveSessionID = nil
                self.errorMessage = detail?.localizedDescription ?? error.localizedDescription
                self.statusMessage = "Receiver could not start."
                self.display.diagnostics = self.statusMessage + "\n" + (self.errorMessage ?? "")
            }
        }
    }

    private func consume(_ stream: AsyncStream<IQBuffer>, processor: ReceiverProcessor, sessionID: UUID) {
        // Display backpressure must never stall capture or the independent decoder queue.
        typealias Update = (ReceiverSnapshot, Int, Int, IQContinuity, ControlAPISpectrum?, ContinuousClock.Instant,
                            RTLSampleDiagnostics.Finding?)
        let checkRTL = selectedDevice?.transport == .rtlSDR
        let (updates, display) = AsyncStream<Update>.makeStream(bufferingPolicy: .bufferingNewest(1))
        // Keep hidden panes and late network sync messages current independently of view lifetime.
        let inputTask = Task { [weak self] in
            guard let transport = self?.selectedDevice?.transport, transport != .simulator else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(transport == .pluto ? 5 : 2)) } catch { return }
                guard let self, self.receiveSessionID == sessionID else { return }
                await self.refreshRFInput()
            }
        }
        let displayTask = Task { [weak self] in
            defer { inputTask.cancel() }
            for await (snapshot, received, total, continuity, spectrum, processedAt, finding) in updates {
                guard !Task.isCancelled, let self, self.receiveSessionID == sessionID else { break }
                self.controlSpectrum = spectrum
                if checkRTL && !self.isApplyingConfiguration && snapshot.spectrum.centerFrequency == self.configuration.centerFrequency &&
                    snapshot.spectrum.sampleRate == self.configuration.sampleRate {
                    self.rtlDiagnostics.observe(finding, at: processedAt)
                }
                await self.publish(snapshot, received: received, totalSamples: total, continuity: continuity,
                                   processedAt: processedAt, sessionID: sessionID)
            }
        }
        let recorder = self.recorder
        let monitor = duplexMonitor
        receiveTask = Task.detached(priority: .userInitiated) { [weak self] in
            var nextDisplay = ContinuousClock.now
            var received = 0
            var totalSamples = 0
            var continuity = IQContinuity(expectedFirstIndex: 0)
            for await buffer in stream {
                guard !Task.isCancelled else { break }
                do {
                    try await recorder.append(buffer, sessionID: sessionID)
                } catch {
                    await self?.captureFailed(error, sessionID: sessionID)
                }
                continuity.observe(buffer)
                if let monitor { await monitor.observe(buffer) }
                var snapshot: ReceiverSnapshot
                do { snapshot = try await processor.process(buffer) }
                catch {
                    await self?.processingFailed(error, processor: processor)
                    continue
                }
                if let clip = snapshot.clip {
                    snapshot.clip = nil
                    await self?.saveClip(clip, sessionID: sessionID)
                }
                received += 1
                totalSamples += buffer.count
                let processedAt = ContinuousClock.now
                if processedAt >= nextDisplay {
                    nextDisplay = processedAt.advanced(by: .milliseconds(50))
                    let spectrum = ControlAPISpectrum(snapshot.spectrum, sampleCount: totalSamples)
                    let finding = checkRTL ? RTLSampleDiagnostics.inspect(buffer) : nil
                    display.yield((snapshot, received, totalSamples, continuity, spectrum, processedAt, finding))
                }
            }
            display.finish()
            await displayTask.value
            await self?.receiveEnded(sessionID: sessionID)
        }
    }

    private func receiveEnded(sessionID: UUID) async {
        guard receiveSessionID == sessionID, phase == .receiving, let opened = device else { return }
        // The TX path intentionally ends RX and owns the shutdown report.
        guard !duplexTXInFlight else { return }
        let detail = await opened.lastError
        guard receiveSessionID == sessionID, phase == .receiving, device === opened, !duplexTXInFlight else { return }
        receiveTask = nil
        stop(disconnection: detail?.localizedDescription ?? "The receiver's sample stream ended. Check the connection and restart.")
    }

    private func publish(_ snapshot: ReceiverSnapshot, received: Int, totalSamples: Int, continuity: IQContinuity,
                         processedAt: ContinuousClock.Instant, sessionID: UUID) async {
        guard receiveSessionID == sessionID else { return }
        let now = Date.now
        nfmState = snapshot.nfmState
        if snapshot.trafficRevision == trafficRevision {
            if let frames = snapshot.adsbSnapshot, frames != aircraft { aircraft = frames }
            if let frames = snapshot.aisSnapshot, frames != shipping { shipping = frames }
        }
        broadcast.publish(snapshot, for: vfoSet, remoteSampleRateHz: negotiatedRateHz)
        if !isApplyingConfiguration, let transport = selectedDevice?.transport,
           snapshot.spectrum.centerFrequency == configuration.centerFrequency {
            pacing.observe(totalSamples: totalSamples, rateHz: snapshot.spectrum.sampleRate,
                           transport: transport, at: processedAt)
            if slowReceivePercent != pacing.reading?.warningPercent { slowReceivePercent = pacing.reading?.warningPercent }
        }
        display.publish(snapshot.spectrum, at: now)
        if audioChannelLayout != snapshot.audioChannelLayout { audioChannelLayout = snapshot.audioChannelLayout }
        if audioStatus != snapshot.audioStatus { audioStatus = snapshot.audioStatus }
        if audioFailure != snapshot.audioFailure { audioFailure = snapshot.audioFailure }
        if let id = snapshot.audioOutputDeviceID,
           let device = outputDevices.first(where: { $0.id == id }), effectiveOutputDevice != device {
            effectiveOutputDevice = device
        }
        if audioOutputDeviceNotice != snapshot.audioOutputDeviceNotice {
            audioOutputDeviceNotice = snapshot.audioOutputDeviceNotice
        }
        if let udpSnapshot = snapshot.udpAudioSnapshot {
            applyUDPAudioSnapshot(udpSnapshot)
        }
        if let decoderSnapshot = snapshot.decoderSnapshot {
            applyDecoderSnapshot(decoderSnapshot)
        }
        if let pocsagSnapshot = snapshot.pocsagSnapshot {
            applyPOCSAGSnapshot(pocsagSnapshot)
        }
        if let morseSnapshot = snapshot.morseSnapshot {
            applyMorseSnapshot(morseSnapshot)
        }
        if let dtmfSnapshot = snapshot.dtmfSnapshot {
            applyDTMFSnapshot(dtmfSnapshot)
        }
        if let motionSnapshot = snapshot.motionSnapshot {
            applyMotionSnapshot(motionSnapshot)
        }
        display.diagnostics = String(format: "Stream active\nFFT %d bins · RBW %.1f Hz\nPeak %.1f dBFS · Noise floor %.1f dBFS\nAudio RMS %.1f dBFS\nProcessed %lld buffers · %lld samples",
                             snapshot.spectrum.binsDBFS.count, snapshot.spectrum.resolutionBandwidthHz,
                             controlSpectrum?.peakDBFS ?? snapshot.spectrum.peakDBFS, snapshot.spectrum.noiseFloorDBFS,
                             snapshot.audioRMSDBFS, received, totalSamples)
            + "\n" + (pacing.reading?.diagnostic ?? "Processing pace · measuring…")
            + (rtlDiagnostics.diagnostic.map { "\n" + $0 } ?? "")
            + (slowReceivePercent == nil ? "" : "\nSlow processing pace · Check the radio connection or select a lower sample rate.")
            + "\nAudio pending · \(snapshot.audioPendingFrames) frames · dropped \(snapshot.audioDroppedFrames)"
            + (snapshot.audioFailure.map { "\nAudio error · \($0)" } ?? "")
            + "\nUDP · \(snapshot.udpAudioSnapshot?.status ?? "UDP audio off") · pending \(snapshot.udpAudioSnapshot?.pendingFrames ?? 0) frames · dropped \(snapshot.udpAudioSnapshot?.droppedFrames ?? 0)"
            + "\nQueue loss · \(continuity.droppedSamples) samples in \(continuity.discontinuities) gaps"
            + "\nVFO · \(vfoSet?.slices.count ?? 1) slice\(isMultiSlice ? "s" : "") · \(selectedVFOSlice.map { String(format: "%.6f MHz", $0.centerFrequencyHz / 1e6) } ?? "—") · \(selectedVFOSlice?.mode.title ?? "—") · Squelch \(selectedVFOSlice.map { String(format: "%.0f dBFS", $0.squelchDBFS) } ?? "—")"
            + "\nLO trim · \(appliedConfiguration?.correctionPPM ?? 0) ppm"
            + "\n" + (readback?.summary ?? "Readback unavailable")
            + "\n" + discoveryIssueDetails

        if saveHistory, let selectedDeviceID, traceTask == nil, now.timeIntervalSince(lastTrace) >= 1 {
            lastTrace = now
            traceTask = Task {
                defer { traceTask = nil }
                do { try await atlas.append(snapshot.spectrum, deviceID: selectedDeviceID, date: now) }
                catch {
                    saveHistory = false
                    errorMessage = "History stopped. " + error.localizedDescription
                }
            }
        }
        guard let sensingMonitor else { return }
        if sensingSessionID != sessionID {
            sensingSessionID = sessionID
            lastSensingAt = nil
            sensingNeedsRefresh = false
            await sensingMonitor.reset()
            guard receiveSessionID == sessionID else { return }
        }
        let elapsedSeconds = lastSensingAt.map { min(max(now.timeIntervalSince($0), 0), 1) } ?? 0.1
        if lastSensingAt == nil || sensingNeedsRefresh || elapsedSeconds >= 0.1 {
            sensingNeedsRefresh = false
            lastSensingAt = now
            let report = await sensingMonitor.process(snapshot.spectrum, reference: referenceTrace, elapsedSeconds: elapsedSeconds)
            guard receiveSessionID == sessionID else { return }
            sensing.snapshot = report
        }
    }

    package func stop() {
        stop(disconnection: nil)
    }

    private func stop(disconnection: String?) {
        stopTrafficOutput()
        channelScanner.stop()
        satelliteTracker.stop()
        stopRigctlServer()
        duplexOpenID = nil
        let endingFactory = duplexFactoryTask
        endingFactory?.cancel()
        duplexFactoryTask = nil
        receiveSessionID = nil
        readback = nil
        controlSpectrum = nil
        captureStartToken = nil
        captureID = nil
        captureSessionID = nil
        sensingSessionID = nil
        lastSensingAt = nil
        sensingNeedsRefresh = false
        sensing.snapshot = nil
        if isCapturing { captureSummary = "Finalizing I/Q…" }
        clipArmed = false
        let endingVideo = videoTask
        videoTask?.cancel()
        videoTask = nil
        videoID = nil
        decodingVideo = false
        videoSnapshot?.resetReception()
        let endingReceiveTask = receiveTask
        receiveTask?.cancel()
        receiveTask = nil
        configurationTask?.cancel()
        configurationTask = nil
        dspConfigurationTask?.cancel()
        dspConfigurationTask = nil
        audioDeviceReconcileTask?.cancel()
        audioDeviceReconcileTask = nil
        audioOutputRateRevision = UUID()
        audioOutputRateTask?.cancel()
        audioOutputRateTask = nil
        vfoRevision = UUID()
        let endingVFOTask = vfoTask
        vfoTask = nil
        isCapturing = false
        let opened = device
        let duplex = duplexDevice
        // Do not queue the emergency kill behind the device actor, DSP drain or RX shutdown.
        let emergencyOff = duplex.map { backend in
            Task.detached(priority: .high) { backend.synchronousTXOff() }
        }
        duplexDevice = nil
        duplexMonitor = nil
        duplexTXInFlight = false
        let processor = processor
        device = nil
        self.processor = nil
        isRecordingAudio = false
        audioRecordingBusy = false
        appliedConfiguration = nil
        isApplyingConfiguration = false
        phase = .idle
        // Stop can cancel a debounced RF edit before its new grid reaches the slice bank.
        if !isScanning, pendingChannel != nil || vfoSet?.receiverCenterFrequencyHz != configuration.centerFrequency ||
            vfoSet?.sampleRateHz != configuration.sampleRate {
            synchronizeIdleVFOSet()
        }
        pendingChannel = nil
        audioStatus = idleAudioStatus
        audioChannelLayout = .mono
        appliedAudioOutputRateHz = audioOutputRateHz
        audioOutputRateError = nil
        updateAudioOutputRateStatus(rate: appliedAudioOutputRateHz, failure: nil)
        broadcast = BroadcastStatus()
        nfmState = NFMState()
        remoteReadbackMessage = "Not connected"
        audioFailure = nil
        udpAudioEnabled = false
        udpAudioStatus = "UDP audio off"
        udpAudioError = nil
        resetUDPAudioCounters()
        decoderEnabled = false
        decoderStatus = "AX.25 off"
        decoderPackets = []
        decoderError = nil
        pocsagEnabled = false
        pocsagStatus = "POCSAG off"
        pocsagMessages = []
        pocsagError = nil
        morseEnabled = false
        morseStatus = "Morse off"
        morseMessages = []
        morseError = nil
        dtmfEnabled = false
        dtmfStatus = "DTMF off"
        dtmfMessages = []
        dtmfError = nil
        motionEnabled = false
        motionArmed = false
        motionStatus = "Motion clips off"
        motionClipCount = 0
        motionError = nil
        biasTeeState = nil
        biasTeeError = nil
        biasTeeBusy = false
        statusMessage = disconnection == nil ? "Receiver stopped." : "Receiver disconnected."
        if let disconnection { errorMessage = disconnection }
        let liveHeading = "Stream active\n"
        let lastMeasurements = display.diagnostics.hasPrefix(liveHeading)
            ? "\n\nLast received measurements\n" + display.diagnostics.dropFirst(liveHeading.count) : ""
        display.diagnostics = statusMessage + (disconnection.map { "\n" + $0 } ?? "") + lastMeasurements
        clearWaterfallHistory()
        let previousShutdown = shutdownTask
        let pendingCaptureStart = captureStartTask
        shutdownTask = Task {
            if let processor {
                try? await processor.setDecoderEnabled(false)
                try? await processor.setPOCSAGEnabled(false)
                try? await processor.setMorseEnabled(false)
                try? await processor.setDTMFEnabled(false)
                try? await processor.configureMotionClip(enabled: false, thresholdDB: motionThresholdDB)
                await processor.reset()
                try? await processor.configureUDPAudio(enabled: false, host: "", port: 0)
            }
            await previousShutdown?.value
            _ = await endingFactory?.result
            await pendingCaptureStart?.value
            await finalizeCapture()
            await endingReceiveTask?.value
            await endingVideo?.value
            await clipTask?.value
            await endingVFOTask?.value
            if let duplex {
                let immediate = await emergencyOff?.value
                let report = await duplex.stopTransmit()
                lastDuplexTXOffReport = immediate?.txOffVerified == false ? immediate : report
                await duplex.disconnect()
            } else {
                await opened?.stop()
            }
            if let processor {
                await finishAudioRecording(processor)
                await processor.configure(mode: configuration.demodulationMode, squelchDBFS: configuration.squelchDBFS,
                                          audioEnabled: false, volume: volume,
                                          outputSampleRateHz: audioOutputRateHz)
            }
        }
    }

    private func synchronizeIdleVFOSet() {
        do {
            vfoSet = try vfoSet(for: configuration)
        } catch {
            if let vfoSet {
                configuration.centerFrequency = vfoSet.receiverCenterFrequencyHz
                configuration.sampleRate = vfoSet.sampleRateHz
            }
            errorMessage = error.localizedDescription
        }
    }

    func updateConfiguration() {
        guard !isApplyingScriptCommands else { return }
        if pendingChannel?.configuration != configuration { pendingChannel = nil }
        if phase == .idle, !isScanning {
            synchronizeIdleVFOSet()
            pendingChannel = nil
            return
        }
        let revision = UUID()
        configurationRevision = revision
        configurationTask?.cancel()
        guard device != nil, processor != nil else { return }
        isApplyingConfiguration = true
        let config = configuration
        configurationTask = Task {
            defer {
                if self.configurationRevision == revision {
                    self.isApplyingConfiguration = false
                    self.configurationTask = nil
                    self.pendingChannel = nil
                }
            }
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, self.configurationRevision == revision else { return }
            do {
                try await commitConfiguration(config, revision: revision)
            } catch {
                if !Task.isCancelled, configurationRevision == revision { errorMessage = error.localizedDescription }
            }
        }
    }

    /// Yields while debounced RF/VFO/DSP work settles so API acknowledgements reflect applied state.
    func waitForConfigurationIdle() async {
        while !Task.isCancelled {
            let pendingConfiguration = configurationTask
            let pendingVFO = vfoTask
            let pendingDSP = dspConfigurationTask
            let pendingAudioOutputRate = audioOutputRateTask
            guard pendingConfiguration != nil || pendingVFO != nil || pendingDSP != nil
                    || pendingAudioOutputRate != nil || isApplyingConfiguration else { return }
            if pendingConfiguration == nil, pendingVFO == nil, pendingDSP == nil, pendingAudioOutputRate == nil {
                await Task.yield()
                continue
            }
            await pendingConfiguration?.value
            await pendingVFO?.value
            await pendingDSP?.value
            await pendingAudioOutputRate?.value
        }
    }

    func updateAudioDSPConfiguration() {
        scheduleDSPConfigurationUpdate()
    }

    func setNoiseReduction(_ noiseReduction: AudioDSPConfiguration.NoiseReduction?) {
        var configuration = audioDSPConfiguration
        configuration.noiseReduction = noiseReduction
        do {
            try configuration.validate()
            audioDSPConfiguration = configuration
            dspErrorMessage = nil
        } catch {
            dspErrorMessage = error.localizedDescription
        }
    }

    func updateIQCorrectionConfiguration() {
        scheduleDSPConfigurationUpdate()
    }

    package func updateNFMConfiguration() {
        guard var set = vfoSet, var selected = set.selectedSlice, selected.mode == .fm,
              selected.nfmConfiguration != nfmConfiguration else { return }
        do {
            try nfmConfiguration.validate()
            dspErrorMessage = nil
        } catch {
            dspErrorMessage = error.localizedDescription
            return
        }
        selected.nfmConfiguration = nfmConfiguration
        do {
            try set.update(selected, capacity: vfoCapacity)
            commitVFOSet(set)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func updateSpectrumConfiguration() {
        scheduleDSPConfigurationUpdate()
    }

    func setSpectrumFloor(_ floorDB: Float) {
        let upper = min(SpectrumScale.floorRange.upperBound, spectrumScale.ceilingDB - SpectrumScale.minimumRangeDB)
        let value = min(max(floorDB, SpectrumScale.floorRange.lowerBound), upper)
        spectrumScale = (try? SpectrumScale(floorDB: value, ceilingDB: spectrumScale.ceilingDB)) ?? spectrumScale
    }

    func setSpectrumCeiling(_ ceilingDB: Float) {
        let lower = max(SpectrumScale.ceilingRange.lowerBound, spectrumScale.floorDB + SpectrumScale.minimumRangeDB)
        let value = min(max(ceilingDB, lower), SpectrumScale.ceilingRange.upperBound)
        spectrumScale = (try? SpectrumScale(floorDB: spectrumScale.floorDB, ceilingDB: value)) ?? spectrumScale
    }

    func resetSpectrumViewport() {
        spectrumViewport = nil
    }

    func spectrumGridDidChange() {
        let zoom = spectrumViewport?.zoom ?? 1
        spectrumViewport = zoom > 1 ? SpectrumViewport(
            centerFrequencyHz: configuration.centerFrequency,
            sampleRateHz: configuration.sampleRate,
            zoom: zoom
        ) : nil
    }

    func clearWaterfallHistory() {
        waterfallHistoryGeneration += 1
    }

    private func validateDSPConfigurations() throws {
        try audioDSPConfiguration.validate()
        _ = try iqCorrectionConfiguration.validated()
        try spectrumAnalyzerConfiguration.validate()
    }

    private func scheduleDSPConfigurationUpdate() {
        do {
            try validateDSPConfigurations()
        } catch {
            _ = dspGeneration.issue()
            dspConfigurationTask?.cancel()
            dspConfigurationTask = nil
            dspErrorMessage = error.localizedDescription
            return
        }

        let generation = dspGeneration.issue()
        dspConfigurationTask?.cancel()
        guard let processor else {
            dspConfigurationTask = nil
            dspErrorMessage = nil
            return
        }
        let audio = audioDSPConfiguration
        let iq = iqCorrectionConfiguration
        let spectrum = spectrumAnalyzerConfiguration
        let fftSize = configuration.fftSize
        dspConfigurationTask = Task {
            defer {
                if self.dspGeneration.accepts(generation) { self.dspConfigurationTask = nil }
            }
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, self.dspGeneration.accepts(generation) else { return }
            do {
                try await processor.applyDSPConfiguration(
                    audioDSPConfiguration: audio,
                    iqCorrectionConfiguration: iq,
                    spectrumAnalyzerConfiguration: spectrum,
                    fftSize: fftSize,
                    generation: generation
                )
                guard !Task.isCancelled, self.dspGeneration.accepts(generation) else { return }
                if self.dspErrorMessage != nil { self.dspErrorMessage = nil }
            } catch {
                guard !Task.isCancelled, self.dspGeneration.accepts(generation) else { return }
                self.dspErrorMessage = error.localizedDescription
            }
        }
    }

    private func commitConfiguration(_ config: ReceiverConfiguration, revision: UUID? = nil) async throws {
        guard let opened = device, let processor, let sessionID = receiveSessionID else {
            throw SDRError.disconnected
        }
        if let revision, configurationRevision != revision { throw CancellationError() }
        isApplyingConfiguration = true
        defer {
            if revision == nil || configurationRevision == revision { isApplyingConfiguration = false }
        }
        // Finish the selected slice update even when only the gain is changing.
        await vfoTask?.value
        guard receiveSessionID == sessionID else { throw SDRError.disconnected }
        if let revision, configurationRevision != revision { throw CancellationError() }
        let retuning = config.rfInputID != appliedConfiguration?.rfInputID ||
            config.centerFrequency != appliedConfiguration?.centerFrequency ||
            config.sampleRate != appliedConfiguration?.sampleRate || config.correctionPPM != appliedConfiguration?.correctionPPM
        let fftSizeChanged = config.fftSize != appliedConfiguration?.fftSize
        let nextVFOSet: VFOSet
        do {
            nextVFOSet = try vfoSet(for: config)
        } catch {
            if configuration == config, let appliedConfiguration { configuration = appliedConfiguration }
            throw error
        }
        if config != appliedConfiguration {
            await finishAudioRecording(processor)
            guard receiveSessionID == sessionID else { throw CancellationError() }
        }
        if retuning {
            captureStartToken = nil
            await captureStartTask?.value
            guard receiveSessionID == sessionID else { throw SDRError.disconnected }
            if let revision, configurationRevision != revision { throw CancellationError() }
            await finalizeCapture()
        }
        guard receiveSessionID == sessionID else { throw SDRError.disconnected }
        if let revision, configurationRevision != revision { throw CancellationError() }
        do {
            if retuning || config.gainDB != appliedConfiguration?.gainDB {
                readback = nil
                // A failed update can leave some settings applied. Read the device in either case.
                var updateFailure: Error?
                do { try await opened.update(configuration: config) }
                catch { updateFailure = error }
                guard receiveSessionID == sessionID else { throw CancellationError() }
                let state = await opened.readback()
                guard receiveSessionID == sessionID else { throw CancellationError() }
                readback = state
                controlSpectrum = nil
                if selectedDevice?.transport.manuallyAdded == true {
                    remoteReadbackMessage = state?.summary ?? "Readback unavailable"
                }
                if let updateFailure { throw updateFailure }
            }
            broadcast.retune(from: vfoSet, to: nextVFOSet, receiverRetuned: retuning)
            if retuning { await processor.reset() }
            guard receiveSessionID == sessionID else { throw CancellationError() }
            if retuning || nextVFOSet != vfoSet {
                do {
                    if let url = try await processor.applyVFOSet(nextVFOSet, audioEnabled: audioEnabled, volume: volume,
                                                                 tuningRevision: broadcast.tuningRevision) {
                        lastAudioURL = url
                        isRecordingAudio = false
                    }
                } catch {
                    errorMessage = error.localizedDescription
                }
                guard receiveSessionID == sessionID else { throw CancellationError() }
                vfoSet = nextVFOSet
            }
            appliedConfiguration = config
            if let revision, configurationRevision != revision { throw CancellationError() }
            let snapshot = await processor.configure(mode: config.demodulationMode, squelchDBFS: config.squelchDBFS,
                                                     audioEnabled: audioEnabled, volume: volume,
                                                     outputSampleRateHz: audioOutputRateHz)
            applyAudioSnapshot(snapshot)
            await refreshUDPAudioSnapshot(using: processor)
            if fftSizeChanged { self.scheduleDSPConfigurationUpdate() }
        } catch {
            let detail = await opened.lastError
            if receiveSessionID == sessionID, configuration == config, let appliedConfiguration {
                configuration = appliedConfiguration
            }
            throw detail ?? error
        }
    }

    func toggleClip() async {
        guard !motionArmed else {
            errorMessage = "Disarm Motion Clip before arming a manual clip."
            return
        }
        guard let processor, !clipSaving else { return }
        clipArmed.toggle()
        await processor.setClipThreshold(clipArmed ? clipThresholdDBFS : nil)
    }

    private func saveClip(_ result: Result<[IQBuffer], Error>, sessionID: UUID) {
        guard receiveSessionID == sessionID, clipArmed || motionArmed else { return }
        let manual = clipArmed
        if manual { clipArmed = false }
        let generation = UUID()
        clipSaveGeneration = generation
        let previousTask = clipTask
        clipSaving = true
        clipTask = Task { [selectedDeviceID, appliedConfiguration] in
            await previousTask?.value
            defer {
                if clipSaveGeneration == generation {
                    clipSaving = false
                    clipTask = nil
                }
            }
            let writer = IQRecorder(directoryURL: captureDirectoryURL)
            do {
                let buffers = try result.get()
                let url = try await writer.start(deviceID: selectedDeviceID, configuration: appliedConfiguration)
                for buffer in buffers { try await writer.append(buffer) }
                let metadata = try await writer.stop()
                captureSummary = String(format: "%@ · %.3f s", manual ? "Clip saved" : "Motion clip saved", metadata.durationSeconds)
                if receiveSessionID == sessionID { statusMessage = "Saved " + url.lastPathComponent }
            } catch {
                await writer.cancel()
                errorMessage = error.localizedDescription
            }
        }
    }

    package func setSSTVMode(_ enabled: Bool) async {
        if enabled {
            guard !isMultiSlice else {
                errorMessage = "SSTV needs one VFO. Remove the extra channel in VFO and try again."
                return
            }
            guard (48_000...61_440_000).contains(configuration.sampleRate) else {
                errorMessage = "SSTV needs a sample rate between 48 kS/s and 61.44 MS/s."
                return
            }
            if !sstvSelected {
                guard let slice = selectedVFOSlice, selectedDevice != nil else {
                    errorMessage = "Choose a receiver before selecting SSTV."
                    return
                }
                guard !isApplyingConfiguration, !isScanning else {
                    errorMessage = "Wait for receiver tuning or scanning to finish before selecting SSTV."
                    return
                }
                if slice.mode != .fm { setSelectedVFOMode(.fm) }
                guard selectedVFOSlice?.mode == .fm else { return }
                // SSTV uses full-span I/Q, so put the selected channel at the LO.
                if slice.centerFrequencyHz != configuration.centerFrequency {
                    tuneSelectedChannel(to: slice.centerFrequencyHz)
                    guard configuration.centerFrequency == slice.centerFrequencyHz else { return }
                }
            }
        }
        sstvSelected = enabled
        guard let processor, let sessionID = receiveSessionID, decodingVideo != enabled else { return }
        if !enabled {
            videoID = nil
            let ending = videoTask
            videoTask = nil
            ending?.cancel()
            decodingVideo = false
            videoSnapshot?.resetReception()
            await processor.setVideoOutput(nil)
            await ending?.value
            return
        }

        let id = UUID()
        videoID = id
        decodingVideo = true
        let (stream, output) = AsyncStream<IQBuffer>.makeStream(bufferingPolicy: .bufferingNewest(32))
        let decoder = LiveSSTVDecoder(stream, initial: videoSnapshot ?? SSTVSnapshot())
        videoTask = decoder.worker
        Task { [weak self, updates = decoder.updates] in
            for await snapshot in updates {
                guard let self, self.videoID == id, self.receiveSessionID == sessionID else { return }
                self.videoSnapshot = snapshot
            }
        }
        await processor.setVideoOutput(output)
    }

    func toggleAudioRecording() async {
        guard let processor, let selectedDeviceID, !audioRecordingBusy else { return }
        guard vfoTask == nil, dspConfigurationTask == nil, !isApplyingConfiguration else {
            errorMessage = "Wait for the VFO and receiver settings to finish applying before recording."
            return
        }
        audioRecordingBusy = true
        defer { if self.processor === processor { audioRecordingBusy = false } }
        if isRecordingAudio {
            await finishAudioRecording(processor)
            return
        }
        guard configuration == appliedConfiguration else {
            errorMessage = "Wait for receiver settings to apply before recording."
            return
        }
        do {
            try await processor.startAudioRecording(directory: captureDirectoryURL, configuration: configuration,
                                                     deviceID: selectedDeviceID, volume: volume,
                                                     slice: selectedVFOSlice)
            guard self.processor === processor else {
                await finishAudioRecording(processor)
                return
            }
            isRecordingAudio = true
            statusMessage = "Recording demodulated audio…"
        } catch { errorMessage = error.localizedDescription }
    }

    private func finishAudioRecording(_ processor: ReceiverProcessor) async {
        do {
            if let url = try await processor.endAudioRecording() {
                lastAudioURL = url
                if self.processor === processor { statusMessage = "WAV recording saved." }
            }
        } catch { errorMessage = error.localizedDescription }
        if self.processor === processor { isRecordingAudio = false }
    }

    private func processingFailed(_ error: Error, processor: ReceiverProcessor) async {
        guard self.processor === processor else { return }
        await finishAudioRecording(processor)
        errorMessage = "Receiver processing interrupted. " + error.localizedDescription
    }

    func updateAudio() {
        guard let processor else {
            audioStatus = idleAudioStatus
            return
        }
        Task { [weak self] in
            guard let self, self.processor === processor else { return }
            let snapshot = await processor.configure(mode: self.configuration.demodulationMode,
                                                     squelchDBFS: self.configuration.squelchDBFS,
                                                     audioEnabled: self.audioEnabled, volume: self.volume,
                                                     outputSampleRateHz: self.audioOutputRateHz)
            guard self.processor === processor else { return }
            self.applyAudioSnapshot(snapshot)
            await self.refreshUDPAudioSnapshot(using: processor)
        }
    }

    func setAudioEnabled(_ enabled: Bool) async {
        audioEnabled = enabled
        if let processor {
            let snapshot = await processor.configure(mode: configuration.demodulationMode,
                                                     squelchDBFS: configuration.squelchDBFS,
                                                     audioEnabled: enabled, volume: volume,
                                                     outputSampleRateHz: audioOutputRateHz)
            guard self.processor === processor else { return }
            applyAudioSnapshot(snapshot)
            await refreshUDPAudioSnapshot(using: processor)
        } else {
            audioStatus = idleAudioStatus
            audioFailure = nil
            if !enabled { await shutdownTask?.value }
        }
    }

    func shutdown() async {
        if isScanning { stopScan() }
        audioEnabled = false
        oscillator?.closePanel()
        stop()
        await oscillator?.waitForCompletion()
        await shutdownTask?.value
        await traceTask?.value
    }

    struct DuplexTuning: Equatable {
        let device: DeviceDescriptor?
        let configuration: ReceiverConfiguration
        let vfoSet: VFOSet?
    }

    var duplexTuning: DuplexTuning {
        DuplexTuning(device: selectedDevice, configuration: configuration, vfoSet: vfoSet)
    }

    func restoreDuplexTuning(_ listening: DuplexTuning, replacing lab: DuplexTuning) {
        // Shutdown can yield to a device change, a retune or another receiver start.
        guard lastDuplexTXOffReport?.txOffVerified == true, duplexTuning == lab else { return }
        restoreReceiverTuning(listening)
    }

    func restoreReceiverTuning(_ listening: DuplexTuning) {
        guard phase == .idle, !isScanning, !isDuplexOpen, !isOpeningDuplex,
              selectedDevice == listening.device else { return }
        configuration = listening.configuration
        vfoSet = listening.vfoSet
        display.publish(nil)
    }

    func openDuplex(plan: DuplexLabPlan, monitor: DuplexToneMonitor?) async throws {
        guard !isMultiSlice else { throw SDRError.invalidConfiguration("The transmitter requires a single VFO slice.") }
        guard let descriptor = selectedDevice, descriptor.supportsTransmit,
              descriptor == plan.configuration.device, id == plan.configuration.sessionID else {
            throw SDRError.unsupported("Select the same radio before transmitting.")
        }
        guard !isScanning, duplexDevice == nil, duplexOpenID == nil else {
            throw SDRError.invalidConfiguration("Stop the current scan or transmitter session first.")
        }
        guard lastDuplexTXOffReport?.txOffVerified != false else {
            throw SDRError.io("Previous TX shutdown is unverified. Check the radio before reconnecting.")
        }
        stop()
        let openID = UUID()
        duplexOpenID = openID
        defer { if duplexOpenID == openID { duplexOpenID = nil } }
        await shutdownTask?.value
        guard duplexOpenID == openID, !Task.isCancelled, descriptor == selectedDevice else { throw CancellationError() }
        // Stop detaches the handle immediately. Its final readback may have arrived while we waited.
        guard lastDuplexTXOffReport?.txOffVerified != false else {
            throw SDRError.io("Previous TX shutdown is unverified. Check the radio before reconnecting.")
        }
        lastDuplexTXOffReport = nil
        // An in-progress USB open can finish after Stop. Shutdown must drain its handle
        // before another receiver can claim the device, even if the factory ignores cancellation.
        let opening = Task {
            let duplex = try await duplexDeviceFactory(descriptor, plan.path.policy)
            guard duplexOpenID == openID, !Task.isCancelled, descriptor == selectedDevice,
                  duplex.descriptor == descriptor else {
                let report = await duplex.stopTransmit()
                await duplex.disconnect()
                if !report.txOffVerified { lastDuplexTXOffReport = report }
                throw CancellationError()
            }
            duplexDevice = duplex
        }
        duplexFactoryTask = opening
        defer { if duplexOpenID == openID { duplexFactoryTask = nil } }
        try await withTaskCancellationHandler {
            try await opening.value
        } onCancel: { opening.cancel() }
        guard duplexOpenID == openID, !Task.isCancelled, let duplex = duplexDevice else { throw CancellationError() }
        guard descriptor.supportsDuplexMonitor else { return }
        // Start on the requested RX grid. Reconfiguring a live RX stream can invalidate the shared TX context.
        configuration.centerFrequency = plan.rxHz
        configuration.sampleRate = plan.configuration.sampleRate
        synchronizeIdleVFOSet()
        duplexMonitor = monitor
        startReceive(using: duplex)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while phase == .connecting, duplexOpenID == openID {
            guard ContinuousClock.now < deadline else { throw SDRError.io("Duplex receiver startup timed out.") }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard duplexOpenID == openID, !Task.isCancelled, descriptor == selectedDevice else { throw CancellationError() }
        guard phase == .receiving else { throw SDRError.io(errorMessage ?? "Duplex receiver could not start.") }
    }

    func duplexRXGainDB() async -> Double? {
        await duplexDevice?.receiveGainDB()
    }

    func cancelDuplex() {
        if duplexDevice != nil || duplexOpenID != nil || duplexFactoryTask != nil { stop() }
    }

    func synchronousDuplexTXOff() -> TXOffReport? {
        duplexOpenID = nil
        let report = duplexDevice?.synchronousTXOff()
        if let report { lastDuplexTXOffReport = report }
        return report
    }

    func configureDuplex(_ configuration: TransmitConfiguration) async throws -> TXReadback {
        guard let duplexDevice else { throw SDRError.deviceNotFound }
        return try await duplexDevice.configureTransmit(configuration)
    }

    func transmitDuplex(_ transmission: DuplexTransmission, configuration: TransmitConfiguration) async throws -> TXOffReport {
        guard let duplexDevice else { throw SDRError.deviceNotFound }
        duplexTXInFlight = true
        let report: TXOffReport
        switch transmission {
        case let .burst(burst):
            report = try await duplexDevice.transmit(burst, configuration: configuration)
        case let .stream(source, meter):
            report = try await duplexDevice.streamTransmit(configuration: configuration) { count in
                try meter.read(source, count: count)
            } progress: { samples in
                meter.pushed(samples)
            }
        }
        if self.duplexDevice === duplexDevice { lastDuplexTXOffReport = report }
        return report
    }

    func duplexShutdownReport() async -> TXOffReport? {
        await shutdownTask?.value
        return lastDuplexTXOffReport
    }

    package func tune(to frequency: Double) {
        guard frequency.isFinite, frequency >= 1, selectedDevice?.tuningLimitsHz.contains(frequency) != false else {
            errorMessage = "This driver cannot represent the requested frequency."
            return
        }
        configuration.centerFrequency = frequency
        updateConfiguration()
    }

    /// A scan result or bookmark identifies the channel to hear, independent of its previous VFO offset.
    package func tuneSelectedChannel(to frequencyHz: Double) {
        if isScanning { stopScan() }
        tuneSelectedChannel(to: frequencyHz, using: configuration)
    }

    func tuneSelectedChannel(to frequencyHz: Double, using proposed: ReceiverConfiguration) {
        guard let descriptor = selectedDevice, descriptor.tuningLimitsHz.contains(frequencyHz),
              let current = vfoSet else {
            errorMessage = "Frequency is outside the selected receiver’s supported range."
            return
        }
        guard phase != .connecting, !isApplyingConfiguration, !isApplyingScriptCommands else {
            errorMessage = "Wait for the receiver settings to finish applying."
            return
        }
        var next = proposed
        next.centerFrequency = frequencyHz
        let halfSpan = next.sampleRate / 2
        if let other = current.slices.first(where: { $0.id != current.selectedSliceID }) {
            let otherHz = other.centerFrequencyHz
            if abs(frequencyHz - configuration.centerFrequency) <= halfSpan,
               abs(otherHz - configuration.centerFrequency) <= halfSpan {
                next.centerFrequency = configuration.centerFrequency
            } else if abs(frequencyHz - otherHz) <= next.sampleRate {
                next.centerFrequency = min(max((frequencyHz + otherHz) / 2, descriptor.tuningLimitsHz.lowerBound),
                                           descriptor.tuningLimitsHz.upperBound)
            }
        }
        guard descriptor.tuningLimitsHz.contains(next.hardwareFrequencyHz) else {
            errorMessage = "This correction moves the LO outside the receiver range."
            return
        }
        do {
            var set = try vfoSet(for: next)
            for original in current.slices {
                guard var slice = set.slice(for: original.id) else { continue }
                if slice.id == current.selectedSliceID {
                    slice.centerFrequencyHz = frequencyHz
                } else {
                    slice.centerFrequencyHz = min(max(original.centerFrequencyHz, next.centerFrequency - halfSpan),
                                                  next.centerFrequency + halfSpan)
                }
                try set.update(slice, capacity: vfoCapacity)
            }
            if next.centerFrequency == configuration.centerFrequency, next.sampleRate == configuration.sampleRate,
               next.gainDB == configuration.gainDB {
                commitVFOSet(set)
            } else {
                pendingChannel = (next, set)
                configuration = next
                updateConfiguration()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func stepFrequency(by multiplier: Double) {
        tune(to: configuration.centerFrequency + stepSizeHz * multiplier)
    }

    var stepSizeHz: Double { tuningStepHz ?? automaticStepHz }

    var automaticStepHz: Double {
        switch configuration.centerFrequency {
        case 0..<30_000_000: 1_000
        case 30_000_000..<300_000_000: 12_500
        case 300_000_000..<1_000_000_000: 25_000
        default: 100_000
        }
    }

    func loadBookmarks() async {
        do { bookmarks = try await bookmarkStore.load() } catch { errorMessage = error.localizedDescription }
    }

    func savedChannelGroups() async throws -> [FrequencyList] {
        try await bookmarkStore.loadDocument().lists
    }

    func replaceBookmarks(_ updated: [Bookmark]) { bookmarks = updated }

    func dismissError() { errorMessage = nil }

    /// Saves the current spectrum for later interference comparisons; one reference per pane.
    package func saveReferenceTrace() {
        guard phase == .receiving, let spectrum else { return }
        useReference(spectrum)
    }

    package func useReference(_ spectrum: SpectrumSlice) {
        referenceTrace = spectrum
        sensingNeedsRefresh = true
        statusMessage = "Reference trace saved · \(String(format: "%.3f MHz", spectrum.centerFrequency / 1_000_000))."
    }

    package func clearReferenceTrace() {
        guard referenceTrace != nil else { return }
        referenceTrace = nil
        sensingNeedsRefresh = true
        statusMessage = "Reference trace cleared."
    }

    package func currentChannelBookmark(name: String? = nil) -> Bookmark {
        let channel = selectedVFOSlice
        let frequency = channel?.centerFrequencyHz ?? configuration.centerFrequency
        return Bookmark(name: name ?? String(format: "%.6f MHz", frequency / 1_000_000), frequency: frequency,
                        mode: channel?.mode ?? configuration.demodulationMode, sampleRate: configuration.sampleRate,
                        gainDB: configuration.gainDB, squelchDBFS: channel?.squelchDBFS ?? configuration.squelchDBFS)
    }

    func saveBookmark() {
        let bookmark = currentChannelBookmark()
        Task {
            do {
                try await bookmarkStore.add(bookmark)
                await loadBookmarks()
                bookmarksChanged?(bookmarks)
                statusMessage = "Bookmark saved."
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func deleteBookmark(_ bookmark: Bookmark) {
        Task {
            do {
                try await bookmarkStore.remove(id: bookmark.id)
                await loadBookmarks()
                bookmarksChanged?(bookmarks)
            } catch { errorMessage = error.localizedDescription }
        }
    }

    package func recallBookmark(_ bookmark: Bookmark) {
        if isScanning { stopScan() }
        guard let descriptor = selectedDevice else {
            errorMessage = "Select a receiver before recalling a bookmark."
            return
        }
        guard descriptor.tuningLimitsHz.contains(bookmark.frequency) else {
            errorMessage = "This bookmark is outside \(descriptor.name)'s supported frequency range."
            return
        }
        guard descriptor.sampleRates.contains(bookmark.sampleRate) else {
            errorMessage = "This bookmark's sample rate is not supported by \(descriptor.name)."
            return
        }
        if let gain = bookmark.gainDB, descriptor.gainRange?.contains(gain) != true {
            errorMessage = "This bookmark’s gain is unsupported on the selected receiver."
            return
        }
        var next = configuration
        next.gainDB = bookmark.gainDB
        if let squelch = bookmark.squelchDBFS {
            next.squelchDBFS = min(0, max(-110, squelch))
        }
        next.demodulationMode = bookmark.mode
        next.sampleRate = bookmark.sampleRate
        tuneSelectedChannel(to: bookmark.frequency, using: next)
    }

    package func applyScriptCommands(
        _ commands: [ScriptCommand], progress: @MainActor @escaping (String) -> Void = { _ in }
    ) async throws -> [String] {
        guard !commands.isEmpty else { return [] }
        if let scriptTransmitter {
            return try await scriptTransmitter.runScript(commands, progress: progress)
        }
        guard let descriptor = selectedDevice, descriptor.supportsReceive else {
            throw SDRError.unsupported("Choose a receiver or switch this pane to Transmitter.")
        }
        let sessionID = receiveSessionID
        var destinations = [Int: URL]()
        var sidecars = Set<URL>()
        for (index, command) in commands.enumerated() {
            try validateScriptCommand(command, descriptor: descriptor)
            if command.op == .capture, let path = command.payload.path, !path.isEmpty {
                let destination = try await recorder.validatedCaptureURL(path)
                guard sidecars.insert(destination.deletingPathExtension().appendingPathExtension("json")).inserted else {
                    throw SDRError.invalidConfiguration("Script requests the same capture path twice.")
                }
                destinations[index] = destination
            }
        }
        try Task.checkCancellation()
        guard selectedDevice?.id == descriptor.id, sessionID == receiveSessionID else { throw CancellationError() }
        if isScanning { stopScan() }
        let updatesConfiguration = commands.contains { $0.op == .tune || $0.op == .setSampleRate }
        let revision = UUID()
        if updatesConfiguration {
            configurationRevision = revision
            configurationTask?.cancel()
            configurationTask = nil
            pendingChannel = nil
            isApplyingScriptCommands = true
        }
        defer { if updatesConfiguration { isApplyingScriptCommands = false } }
        var messages: [String] = []
        for (index, command) in commands.enumerated() {
            try Task.checkCancellation()
            switch command.op {
            case .tune:
                guard let frequency = command.payload.centerFrequencyHz else { throw SDRError.invalidConfiguration("Missing tune frequency.") }
                var next = configuration
                next.centerFrequency = frequency
                try await applyScriptConfiguration(next, revision: revision)
                messages.append("Tuned to \(String(format: "%.6f", frequency / 1e6)) MHz.")
            case .setSampleRate:
                guard let rate = command.payload.sampleRateHz else { throw SDRError.invalidConfiguration("Missing sample rate.") }
                var next = configuration
                next.sampleRate = rate
                try await applyScriptConfiguration(next, revision: revision)
                messages.append("Sample rate set to \(String(format: "%.6f", rate / 1e6)) MHz.")
            case .capture:
                let url = try await captureIQ(durationSeconds: command.payload.durationSeconds ?? 1, destination: destinations[index])
                messages.append("Captured \(url.lastPathComponent).")
            case .wait:
                let seconds = command.payload.durationSeconds ?? 0
                progress("Waiting \(seconds) s…")
                try await Task.sleep(for: .seconds(seconds))
            case .transmit:
                throw SDRError.invalidConfiguration("Switch this pane to Transmitter before running a transmit command.")
            }
        }
        return messages
    }

    private func applyScriptConfiguration(_ next: ReceiverConfiguration, revision: UUID) async throws {
        if phase == .idle { vfoSet = try vfoSet(for: next) }
        configuration = next
        if device != nil { try await commitConfiguration(next, revision: revision) }
    }

    private func validateScriptCommand(_ command: ScriptCommand, descriptor: DeviceDescriptor) throws {
        switch command.op {
        case .transmit:
            throw SDRError.invalidConfiguration("Switch this pane to Transmitter before running a transmit command.")
        case .wait:
            if let issue = command.payload.timingError(for: .wait) { throw SDRError.invalidConfiguration(issue) }
        case .tune:
            guard let frequency = command.payload.centerFrequencyHz, frequency.isFinite,
                  descriptor.tuningLimitsHz.contains(frequency) else {
                throw SDRError.invalidConfiguration("Script tune frequency is outside \(descriptor.name)'s supported range.")
            }
        case .setSampleRate:
            guard let rate = command.payload.sampleRateHz, rate.isFinite, descriptor.sampleRates.contains(rate) else {
                throw SDRError.invalidConfiguration("Script sample rate is not supported by \(descriptor.name).")
            }
        case .capture:
            let duration = command.payload.durationSeconds ?? 1
            guard duration.isFinite, (0.1...60).contains(duration) else {
                throw SDRError.invalidConfiguration("Script capture duration must be between 0.1 and 60 seconds.")
            }
            guard phase == .receiving else { throw SDRError.invalidConfiguration("Start the receiver before running a scripted capture.") }
        }
    }

    private func captureIQ(durationSeconds: Double, destination: URL?) async throws -> URL {
        guard phase == .receiving, !isCapturing, captureStartTask == nil, !isFinalizingCapture,
              !isApplyingConfiguration, let appliedConfiguration, configuration == appliedConfiguration,
              let sessionID = receiveSessionID else {
            throw SDRError.invalidConfiguration("The receiver must be running and idle before a scripted capture.")
        }
        let id = UUID()
        captureID = id
        captureSessionID = sessionID
        isCapturing = true
        captureSummary = String(format: "Script capture · %.1f s", durationSeconds)
        statusMessage = "Running scripted I/Q capture…"
        defer { clearScriptCapture(id) }
        do {
            let completed = try await recorder.captureScripted(
                sessionID: sessionID, deviceID: selectedDeviceID, configuration: appliedConfiguration,
                durationSeconds: durationSeconds, destination: destination
            )
            guard captureID == id, receiveSessionID == sessionID else { throw CancellationError() }
            captureSummary = String(format: "Saved %lld frames · %.3f s", completed.metadata.frameCount, completed.metadata.durationSeconds)
            statusMessage = "Scripted I/Q capture saved."
            return completed.url
        } catch {
            if captureID == id {
                captureSummary = error is CancellationError ? "Script capture canceled." : "Script capture failed."
                statusMessage = captureSummary
            }
            throw error
        }
    }

    private func clearScriptCapture(_ id: UUID) {
        guard captureID == id else { return }
        isCapturing = false
        captureID = nil
        captureSessionID = nil
    }

    package func startScan(airband: AirbandSpacing? = nil) {
        if let selectedDevice, ReceiverWorkspacePolicy.oscillatorUses(selectedDevice, excluding: self) {
            errorMessage = "Stop the text listener or oscillator using this receiver first."
            return
        }
        guard oscillator?.isRunning != true, !isScanning, scanID == nil, let descriptor = selectedDevice else { return }
        do {
            try spectrumAnalyzerConfiguration.validate()
        } catch {
            dspErrorMessage = error.localizedDescription
            return
        }
        stop()
        isScanning = true
        scanSignals = []
        errorMessage = nil
        statusMessage = "Scanning \(descriptor.name)…"
        let sweep = airband?.scan(sampleRateHz: configuration.sampleRate) ?? ScanConfiguration(
                                       startFrequency: configuration.centerFrequency - configuration.sampleRate / 2,
                                       endFrequency: configuration.centerFrequency + configuration.sampleRate / 2,
                                       stepHz: max(configuration.sampleRate / 8, 12_500),
                                       dwellSeconds: 0.12)
        let config = sweep.clamped(to: descriptor.tuningLimitsHz)
        let base = configuration
        let id = UUID()
        let pendingShutdown = shutdownTask
        scanID = id
        scanBaseConfiguration = base
        scanTask = Task {
            await pendingShutdown?.value
            guard !Task.isCancelled, scanID == id else { return }
            var opened: (any SDRDevice)?
            do {
                opened = try await hardware.open(descriptor)
                let activeDevice = opened
                guard let activeDevice else { return }
                if Task.isCancelled { await activeDevice.stop(); return }
                let analyzer = try SpectrumAnalyzer(fftSize: base.fftSize, configuration: self.spectrumAnalyzerConfiguration)
                let engine = ScanEngine(device: activeDevice, analyzer: analyzer)
                let events = await engine.scan(config, base: base)
                for await event in events {
                    if Task.isCancelled || scanID != id { break }
                    switch event {
                    case let .started(configuration):
                        statusMessage = String(format: "Scanning %.3f–%.3f MHz", configuration.startFrequency / 1e6, configuration.endFrequency / 1e6)
                    case let .tuned(frequency):
                        self.configuration.centerFrequency = frequency
                    case let .detected(signals):
                        scanSignals = SignalDetector.mergedScanPeaks(
                            scanSignals, adding: airband?.snap(signals) ?? signals,
                            resolutionHz: base.sampleRate / Double(base.fftSize),
                            in: config.startFrequency...config.endFrequency
                        )
                    case .completed:
                        statusMessage = "Scan complete · \(scanSignals.count) signals found."
                    case let .failed(message):
                        errorMessage = message
                    }
                }
                await engine.stop()
                await activeDevice.stop()
                finishScan(id: id)
            } catch {
                await opened?.stop()
                if scanID == id { errorMessage = error.localizedDescription }
                finishScan(id: id)
            }
        }
    }

    private func finishScan(id: UUID) {
        guard scanID == id else { return }
        configuration = scanBaseConfiguration ?? configuration
        scanBaseConfiguration = nil
        scanID = nil
        isScanning = false
        scanTask = nil
        vfoSet = try? vfoSet(for: configuration)
    }

    func stopScan() {
        guard isScanning else { return }
        scanID = nil
        let ending = scanTask
        ending?.cancel()
        scanTask = nil
        // The scan task owns its device until restoration and shutdown finish.
        shutdownTask = Task { await ending?.value }
        isScanning = false
        if let scanBaseConfiguration {
            configuration = scanBaseConfiguration
            self.scanBaseConfiguration = nil
            vfoSet = try? vfoSet(for: configuration)
        }
        statusMessage = "Scan stopped."
    }

    func toggleCapture() {
        if isCapturing { stopCapture(); return }
        guard phase == .receiving, captureStartToken == nil, captureStartTask == nil, !isFinalizingCapture, let sessionID = receiveSessionID else { return }
        let token = UUID()
        captureStartToken = token
        captureStartTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await recorder.start(sessionID: sessionID, deviceID: selectedDeviceID, configuration: appliedConfiguration,
                                         format: captureFormat, wavSampleFormat: captureWAVSampleFormat,
                                         sigMFSampleFormat: captureSigMFSampleFormat)
                guard self.captureStartToken == token, self.receiveSessionID == sessionID, self.phase == .receiving else {
                    if self.captureStartToken == token { self.captureStartToken = nil }
                    _ = try? await recorder.stopIfRecording()
                    return
                }
                self.captureStartToken = nil
                self.captureStartTask = nil
                captureSessionID = sessionID
                captureID = UUID()
                isCapturing = true
                captureSummary = "Recording I/Q…"
                statusMessage = "I/Q capture started."
            } catch {
                guard self.captureStartToken == token else { return }
                self.captureStartToken = nil
                self.captureStartTask = nil
                self.captureFailed(error)
            }
        }
    }

    func stopCapture() {
        Task { await finalizeCapture() }
    }

    private func finalizeCapture() async {
        captureStartToken = nil
        let finalizingID = captureID
        let sessionID = captureSessionID
        isFinalizingCapture = true
        defer {
            isFinalizingCapture = false
            captureStartTask = nil
            if captureID == finalizingID {
                isCapturing = false
                captureID = nil
                captureSessionID = nil
            }
        }
        do {
            guard let completed = try await recorder.stopIfRecording() else { return }
            guard captureID == finalizingID, sessionID == nil || receiveSessionID == sessionID else { return }
            isCapturing = false
            captureSummary = String(format: "Saved %lld frames · %.1f s", completed.metadata.frameCount, completed.metadata.durationSeconds)
            if phase == .receiving { statusMessage = "I/Q capture saved." }
        } catch is CancellationError {
            if captureID == finalizingID {
                isCapturing = false
                captureSummary = "Script capture canceled."
                if phase == .receiving { statusMessage = captureSummary }
            }
        } catch {
            captureFailed(error)
        }
    }

    private func captureFailed(_ error: Error, sessionID: UUID? = nil) {
        if let sessionID, receiveSessionID != sessionID { return }
        isCapturing = false
        captureSessionID = nil
        captureID = nil
        captureSummary = "Capture failed."
        errorMessage = error.localizedDescription
    }
}

@MainActor
private final class ReceiverRigctlAdapter: RigctlHandling {
    private weak var session: ReceiverSession?

    init(session: ReceiverSession) {
        self.session = session
    }

    func currentState() async throws -> RigctlReceiverState {
        try Task.checkCancellation()
        guard let session else { throw SDRError.disconnected }
        return try session.rigctlReceiverState()
    }

    func perform(_ command: RigctlCommand) async throws -> RigctlReceiverState {
        try Task.checkCancellation()
        guard let session else { throw SDRError.disconnected }
        return try await session.performRigctlCommand(command)
    }
}

package actor IQCapture {
    private struct TimedCapture {
        let id = UUID()
        let configuration: ReceiverConfiguration
        let signal: AsyncThrowingStream<Void, Error>.Continuation
        var remaining: Int
        var continuity = IQContinuity()
        var hasSamples = false
        var lastProgress = ContinuousClock.now

        mutating func take(_ buffer: IQBuffer) throws -> IQBuffer? {
            // A completed retune can leave old blocks in the device queue.
            guard buffer.sampleRate == configuration.sampleRate, buffer.centerFrequency == configuration.centerFrequency else {
                if !hasSamples { return nil }
                throw IQRecorderError.configurationMismatch
            }
            // A restart marker on the first matching block precedes this recording.
            guard !continuity.observe(buffer) || !hasSamples else {
                throw SDRError.io("Script capture interrupted by an I/Q sample gap.")
            }
            guard buffer.samples.count.isMultiple(of: 2) else {
                throw IQRecorderError.invalidBuffer("Incomplete I/Q sample pair.")
            }
            let count = min(remaining, buffer.count)
            remaining -= count
            hasSamples = true
            lastProgress = .now
            guard count < buffer.count || buffer.discontinuity else { return buffer }
            let samples = count < buffer.count ? Array(buffer.samples.prefix(count * 2)) : buffer.samples
            return IQBuffer(samples: samples, sampleRate: buffer.sampleRate,
                            centerFrequency: buffer.centerFrequency, firstSampleIndex: buffer.firstSampleIndex)
        }
    }

    private var timed: TimedCapture?
    package var isRecording: Bool { recording != nil }

    private let recorder: IQRecorder
    private let directoryURL: URL
    private var recording: (sessionID: UUID, fileURL: URL)?

    package init(directoryURL: URL) {
        self.directoryURL = directoryURL
        recorder = IQRecorder(directoryURL: directoryURL)
    }

    func validatedCaptureURL(_ path: String) throws -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        let directory = directoryURL.standardizedFileURL
        guard url.pathExtension.lowercased() == "iq",
              url.lastPathComponent != ".iq",
              url.deletingLastPathComponent().standardizedFileURL.path == directory.path else {
            throw SDRError.invalidConfiguration("Capture path must be an .iq file directly inside \(directory.path).")
        }
        try checkDestination(url)
        return url
    }

    private func checkDestination(_ url: URL) throws {
        // lstat also sees dangling links. Only a missing entry is an available filename.
        for item in [url, url.deletingPathExtension().appendingPathExtension("json")] {
            var info = stat()
            guard lstat(item.path, &info) != 0, errno == ENOENT else {
                throw SDRError.invalidConfiguration("Capture destination already exists or is inaccessible: \(item.path).")
            }
        }
    }

    private func moveExclusive(_ source: URL, to destination: URL) throws {
        // Another process may create the destination between preflight and publication.
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: destination.path])
        }
    }

    private func moveCapture(_ fileURL: URL, to destination: URL) throws {
        try checkDestination(destination)
        let metadataSource = fileURL.deletingPathExtension().appendingPathExtension("json")
        let metadataDestination = destination.deletingPathExtension().appendingPathExtension("json")
        try moveExclusive(metadataSource, to: metadataDestination)
        do {
            try moveExclusive(fileURL, to: destination)
        } catch {
            try? moveExclusive(metadataDestination, to: metadataSource)
            throw error
        }
    }

    package func captureScripted(sessionID: UUID, deviceID: String?, configuration: ReceiverConfiguration,
                                 durationSeconds: Double, destination: URL?) async throws -> (url: URL, metadata: IQRecordingMetadata) {
        try Task.checkCancellation()
        guard recording == nil, timed == nil else { throw IQRecorderError.alreadyRecording }
        // Decimal durations such as 0.14 may multiply to one ULP above a whole sample.
        let sampleCount = durationSeconds * configuration.sampleRate
        guard (0.1...60).contains(durationSeconds),
              let frames = Int(exactly: sampleCount.nextDown.rounded(.up)), frames > 0 else {
            throw SDRError.invalidConfiguration("Invalid scripted capture duration or sample rate.")
        }
        if let destination { try checkDestination(destination) }
        let (completion, signal) = AsyncThrowingStream<Void, Error>.makeStream()
        let request = TimedCapture(configuration: configuration, signal: signal, remaining: frames)
        timed = request
        do {
            let url = try await recorder.start(deviceID: deviceID, configuration: configuration)
            guard timed?.id == request.id else { throw CancellationError() }
            recording = (sessionID, url)
            // Count contiguous input samples. Wall time only bounds slow or stalled sources.
            let deadline = ContinuousClock.now + .seconds(3 * durationSeconds + 2)
            let watchdog = Task {
                while let current = timed, current.id == request.id {
                    let limit = min(deadline, current.lastProgress + .seconds(3))
                    if ContinuousClock.now >= limit {
                        let waitingFor = current.hasSamples ? "I/Q samples" : "I/Q at the requested frequency and sample rate"
                        signal.finish(throwing: SDRError.io("Script capture timed out waiting for \(waitingFor)."))
                        return
                    }
                    do { try await Task.sleep(until: limit, clock: .continuous) } catch { return }
                }
            }
            defer { watchdog.cancel() }
            for try await _ in completion {}
            try Task.checkCancellation()
            guard timed?.id == request.id, timed?.remaining == 0 else { throw CancellationError() }
            timed = nil
            recording = nil
            let metadata = try await recorder.stop()
            if let destination { try moveCapture(url, to: destination) }
            return (destination ?? url, metadata)
        } catch {
            if timed?.id == request.id { await cancelScript() }
            throw error
        }
    }

    private func cancelScript() async {
        let signal = timed?.signal
        timed = nil
        recording = nil
        await recorder.cancel()
        signal?.finish(throwing: CancellationError())
    }

    func start(sessionID: UUID, deviceID: String?, configuration: ReceiverConfiguration?,
               format: IQRecordingFormat, wavSampleFormat: WAVIQSampleFormat,
               sigMFSampleFormat: SigMFSampleFormat) async throws {
        let url = try await recorder.start(format: format, wavSampleFormat: wavSampleFormat,
                                           sigMFSampleFormat: sigMFSampleFormat,
                                           deviceID: deviceID, configuration: configuration)
        recording = (sessionID, url)
    }

    package func append(_ buffer: IQBuffer, sessionID: UUID) async throws {
        guard let active = recording, active.sessionID == sessionID else { return }
        if let request = timed {
            guard request.remaining > 0, !buffer.samples.isEmpty else { return }
            do {
                guard let part = try timed?.take(buffer) else { return }
                try await recorder.append(part)
                if timed?.id == request.id, timed?.remaining == 0 { request.signal.finish() }
            } catch {
                request.signal.finish(throwing: error)
            }
            return
        }
        do {
            try await recorder.append(buffer)
        } catch {
            guard recording?.fileURL == active.fileURL else { return }
            recording = nil
            await recorder.cancel()
            throw error
        }
    }

    fileprivate func stopIfRecording() async throws -> CompletedCapture? {
        if timed != nil {
            await cancelScript()
            throw CancellationError()
        }
        // The receive loop can reenter this actor while the recorder writes its sidecar.
        guard let active = recording else { return nil }
        recording = nil
        let metadata = try await recorder.stop()
        return CompletedCapture(metadata: metadata, fileURL: active.fileURL)
    }
}

private struct CompletedCapture: Sendable {
    let metadata: IQRecordingMetadata
    let fileURL: URL
}
