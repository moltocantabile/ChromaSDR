import ChromaSDRCore
import Foundation

/// Selecting another live slice changes the display without retuning either demodulator.
package struct VFOTuningRevision: Sendable {
    package var display: UInt64 = 0
    package var slices: [UUID: UInt64] = [:]

    package init() {}
}

package enum TrafficDecoder: String, Sendable {
    case adsb = "ADS-B", ais = "AIS", uat = "UAT"
    package var frequencyHz: Double {
        switch self {
        case .adsb: ADSBReceiver.frequencyHz
        case .ais: AISReceiver.centerHz
        case .uat: UATReceiver.frequencyHz
        }
    }
    package var ratesHz: ClosedRange<Double> {
        switch self {
        case .adsb: ADSBReceiver.ratesHz
        case .ais: AISReceiver.ratesHz
        case .uat: UATReceiver.ratesHz
        }
    }
}

package struct ReceiverSnapshot: Sendable {
    package var spectrum: SpectrumSlice
    package var audioRMSDBFS: Float = -.infinity
    package var sampleCount: Int = 0
    package var audioStatus: String = "Audio off"
    package var audioFailure: String?
    package var audioPendingFrames: Int = 0
    package var audioDroppedFrames: UInt64 = 0
    package var audioOutputSampleRateHz: Double = AudioOutput.sampleRateHz
    package var audioChannelLayout: ChromaSDRCore.AudioChannelLayout = .mono
    package var audioOutputDeviceID: AudioDeviceID?
    package var audioOutputDeviceName: String?
    package var audioOutputDeviceNotice: String?
    package var nfmState = NFMState()
    package var wfmStereoStatus = WFMStereoStatus()
    package var rdsState = RDSState()
    package var tuningRevision: UInt64 = 0
    package var selectedSliceID: UUID?
    package var clip: Result<[IQBuffer], Error>?
    package var udpAudioSnapshot: UDPAudioSinkSnapshot?
    package var decoderSnapshot: ReceiverDecoderSnapshot?
    package var pocsagSnapshot: ReceiverPOCSAGSnapshot?
    package var morseSnapshot: ReceiverMorseSnapshot?
    package var dtmfSnapshot: ReceiverDTMFSnapshot?
    package var adsbSnapshot: ADSBSnapshot?
    package var aisSnapshot: AISSnapshot?
    package var trafficRevision: UInt64 = 0
    package var motionSnapshot: ReceiverMotionSnapshot?
}

package struct ReceiverPacketSnapshot: Sendable, Identifiable {
    package let id = UUID()
    package let packet: AX25Packet
    package let aprs: APRSInformation?

    package init(packet: AX25Packet) {
        self.packet = packet
        self.aprs = APRSInformation.parse(packet)
    }
}

package struct ReceiverDecoderSnapshot: Sendable {
    package let enabled: Bool
    package let status: String
    package let packets: [ReceiverPacketSnapshot]
    package let job: DecoderJobSnapshot?
    package let error: String?
}

package struct ReceiverPOCSAGSnapshot: Sendable {
    package let enabled: Bool
    package let baudRate: POCSAGBaudRate
    package let status: String
    package let messages: [POCSAGMessage]
    package let job: DecoderJobSnapshot?
    package let error: String?
}

package struct ReceiverMorseSnapshot: Sendable {
    package let enabled: Bool
    package let configuration: MorseConfiguration
    package let status: String
    package let messages: [MorseMessage]
    package let job: DecoderJobSnapshot?
    package let error: String?
}

package struct ReceiverDTMFSnapshot: Sendable {
    package let enabled: Bool
    package let configuration: DTMFConfiguration
    package let status: String
    package let messages: [DTMFMessage]
    package let job: DecoderJobSnapshot?
    package let error: String?
}

package struct ReceiverMotionSnapshot: Sendable {
    package let enabled: Bool
    package let armed: Bool
    package let thresholdDB: Double?
    package let recorder: MotionClipRecorder.Snapshot?
    package let status: String
    package let error: String?

    package var completedClipCount: Int { recorder?.completedClipCount ?? 0 }
}

/// Serial DSP state stays off the main actor; only compact snapshots cross into SwiftUI.
package actor ReceiverProcessor {
    private var analyzer: SpectrumAnalyzer
    private var iqCorrector: IQCorrector?
    private var demodulators: VFODemodulatorBank
    private var tuningRevision = VFOTuningRevision()
    private var dspGeneration = DSPGenerationGate()
    private var wave: AudioRecordingWriter?
    private var clip: IQClipWindow?
    private let audio: AudioOutput
    private var audioEnabled = false
    private var volume: Double = 0.5
    private var squelchDBFS: Double = 0
    private var outputSampleRateHz = AudioOutput.sampleRateHz
    private let udpAudio: UDPAudioSink
    private var udpAudioEnabled = false
    private var udpAudioHost = ""
    private var udpAudioPort: UInt16 = 0
    private var video: AsyncStream<IQBuffer>.Continuation?
    private var mode: DemodulationMode
    private var followsBufferCenter = false
    private var legacyNFMConfiguration: NFMConfiguration?
    private let decoderRegistry: DecoderRegistry
    private var adsb: ADSBReceiver?
    private var uat: UATReceiver?
    private var ais: AISReceiver?
    private var trafficRevision: UInt64 = 0
    private var trafficOutput: TrafficOutput?
    private var adsbReference: ADSBReference?

    package func setTrafficDecoder(_ decoder: TrafficDecoder?, revision: UInt64 = 0, reference: ADSBReference? = nil) {
        trafficRevision = revision
        adsbReference = reference
        adsb = decoder == .adsb ? ADSBReceiver(reference: reference) : nil
        uat = decoder == .uat ? UATReceiver() : nil
        ais = decoder == .ais ? AISReceiver() : nil
        setTrafficOutput(trafficOutput)
    }

    package func setTrafficOutput(_ output: TrafficOutput?) {
        trafficOutput = output
        adsb?.onFrame = output?.publish(_:seconds:signalDBFS:)
        ais?.onFrame = output?.publish(_:channelB:)
    }

    package func clearTrafficOutput(_ output: TrafficOutput) {
        if output === trafficOutput { setTrafficOutput(nil) }
    }
    private var decoderEnabled = false
    private var decoderNeedsReset = false
    private var decoderAudioContinuity = false
    // Mirrors the registry's lifetime cumulative counter; reset barriers do not zero it.
    private var decoderSupersededInputs: UInt64 = 0
    private var decoderPackets: [ReceiverPacketSnapshot] = []
    private var lastCollectedDecoderJobID: UInt64?
    private var decoderError: String?
    private let pocsagReceiver: POCSAGReceiver
    private var pocsagEnabled = false
    private var pocsagBaudRate: POCSAGBaudRate = .baud1200
    private var pocsagAudioContinuity = false
    private var pocsagSupersededInputs: UInt64 = 0
    private var pocsagMessages: [POCSAGMessage] = []
    private var lastCollectedPOCSAGJobID: UInt64?
    private var pocsagError: String?
    private let morseReceiver: MorseReceiver
    private var morseEnabled = false
    private var morseConfiguration = MorseConfiguration()
    private var morseAudioContinuity = false
    private var morseSupersededInputs: UInt64 = 0
    private var morseMessages: [MorseMessage] = []
    private var lastCollectedMorseJobID: UInt64?
    private var morseError: String?
    private let dtmfReceiver: DTMFReceiver
    private var dtmfEnabled = false
    private var dtmfConfiguration = DTMFConfiguration()
    private var dtmfAudioContinuity = false
    private var dtmfSupersededInputs: UInt64 = 0
    private var dtmfMessages: [DTMFMessage] = []
    private var lastCollectedDTMFJobID: UInt64?
    private var dtmfError: String?
    private var motionRecorder: MotionClipRecorder?
    private var motionAnalyzer: SpectrumAnalyzer?
    private var motionEnabled = false
    private var motionArmed = false
    private var motionThresholdDB: Double = 6
    private var motionError: String?

    private static let ax25DecoderID = "ax25"
    private static let pocsagDecoderID = "pocsag"
    private static let morseDecoderID = "morse"
    private static let dtmfDecoderID = "dtmf"
    private static let maximumDecoderPackets = 64
    private static let maximumPOCSAGMessages = 64
    private static let maximumMorseMessages = 64
    private static let maximumDTMFMessages = 64

    package init(
        _ set: VFOSet,
        fftSize: Int = 2_048,
        audioDSPConfiguration: AudioDSPConfiguration = .init(),
        iqCorrectionConfiguration: IQCorrectionConfiguration = .init(),
        spectrumAnalyzerConfiguration: SpectrumAnalyzerConfiguration = .init(),
        renderer: any AudioOutputRendering = AVAudioEngineRenderer(),
        udpAudioSink: UDPAudioSink = UDPAudioSink(),
        maximumPendingFrames: Int? = nil,
        legacySingleSlice: Bool = false,
        legacyNFMConfiguration: NFMConfiguration? = nil,
        injectedDecoderRegistry: DecoderRegistry? = nil
    ) throws {
        try audioDSPConfiguration.validate()
        analyzer = try SpectrumAnalyzer(fftSize: fftSize, configuration: spectrumAnalyzerConfiguration)
        let validatedIQ = try iqCorrectionConfiguration.validated()
        if !validatedIQ.isIdentity {
            iqCorrector = try IQCorrector(configuration: validatedIQ)
        }
        demodulators = VFODemodulatorBank(set, audioConfiguration: audioDSPConfiguration)
        mode = set.selectedSlice?.mode ?? .raw
        followsBufferCenter = legacySingleSlice
        self.legacyNFMConfiguration = legacyNFMConfiguration
        audio = AudioOutput(renderer: renderer, maximumPendingFrames: maximumPendingFrames)
        udpAudio = udpAudioSink
        let pocsagReceiver = try POCSAGReceiver()
        self.pocsagReceiver = pocsagReceiver
        let morseReceiver = try MorseReceiver()
        self.morseReceiver = morseReceiver
        let dtmfReceiver = try DTMFReceiver()
        self.dtmfReceiver = dtmfReceiver
        if let injectedDecoderRegistry {
            decoderRegistry = injectedDecoderRegistry
        } else {
            decoderRegistry = try Self.makeDecoderRegistry(
                pocsagReceiver: pocsagReceiver,
                morseReceiver: morseReceiver,
                dtmfReceiver: dtmfReceiver
            )
        }
    }

    /// One-slice entry point retained for existing receiver callers.
    package init(
        fftSize: Int,
        mode: DemodulationMode,
        squelchDBFS: Double,
        nfmConfiguration: NFMConfiguration = NFMConfiguration(),
        audioDSPConfiguration: AudioDSPConfiguration = .init(),
        iqCorrectionConfiguration: IQCorrectionConfiguration = .init(),
        spectrumAnalyzerConfiguration: SpectrumAnalyzerConfiguration = .init(),
        outputDeviceID: AudioDeviceID? = nil
    ) throws {
        let slice = VFOSliceConfiguration(
            centerFrequencyHz: 100_000_000,
            mode: mode,
            squelchDBFS: squelchDBFS,
            nfmConfiguration: mode == .fm ? nfmConfiguration : nil
        )
        let set = try VFOSet(
            slices: [slice],
            selectedSliceID: slice.id,
            receiverCenterFrequencyHz: 100_000_000,
            sampleRateHz: 2_048_000
        )
        try self.init(
            set,
            fftSize: fftSize,
            audioDSPConfiguration: audioDSPConfiguration,
            iqCorrectionConfiguration: iqCorrectionConfiguration,
            spectrumAnalyzerConfiguration: spectrumAnalyzerConfiguration,
            renderer: AVAudioEngineRenderer(outputDeviceID: outputDeviceID),
            legacySingleSlice: true,
            legacyNFMConfiguration: nfmConfiguration
        )
    }

    package func setClipThreshold(_ threshold: Float?) {
        clip = threshold.map { IQClipWindow(thresholdDBFS: $0) }
    }

    package func setDecoderEnabled(_ enabled: Bool) throws {
        guard enabled != decoderEnabled else { return }
        if enabled {
            if decoderNeedsReset { resetDecoderState() }
            decoderEnabled = true
        } else {
            decoderEnabled = false
            decoderNeedsReset = true
            decoderAudioContinuity = false
            decoderRegistry.cancel(decoderID: Self.ax25DecoderID)
            decoderPackets.removeAll()
            lastCollectedDecoderJobID = nil
            decoderError = nil
        }
        collectDecoderOutput()
    }

    package func decoderSnapshot() -> ReceiverDecoderSnapshot {
        let job = collectDecoderOutput()
        let status: String
        if decoderError != nil {
            status = "AX.25 error"
        } else if !decoderEnabled {
            status = "AX.25 off"
        } else if job?.state == .queued || job?.state == .running {
            status = "AX.25 decoding"
        } else if (demodulators.sliceSet.selectedSlice?.mode ?? mode) == .raw {
            status = "AX.25 needs a demodulated VFO"
        } else if decoderPackets.isEmpty {
            status = "AX.25 listening"
        } else {
            status = "AX.25 · \(decoderPackets.count) packet\(decoderPackets.count == 1 ? "" : "s")"
        }
        return ReceiverDecoderSnapshot(
            enabled: decoderEnabled,
            status: status,
            packets: decoderPackets,
            job: Self.publishedDecoderJob(job),
            error: decoderError
        )
    }

    package func setPOCSAGEnabled(_ enabled: Bool) throws {
        guard enabled != pocsagEnabled else { return }
        if enabled {
            pocsagMessages.removeAll()
            lastCollectedPOCSAGJobID = nil
            pocsagError = nil
            pocsagAudioContinuity = false
            pocsagEnabled = true
        } else {
            pocsagEnabled = false
            pocsagAudioContinuity = false
            decoderRegistry.reset(decoderID: Self.pocsagDecoderID)
            pocsagMessages.removeAll()
            lastCollectedPOCSAGJobID = nil
            pocsagError = nil
        }
        _ = collectPOCSAGOutput()
    }

    package func setPOCSAGBaudRate(_ baudRate: POCSAGBaudRate) throws {
        guard baudRate != pocsagBaudRate else { return }
        try pocsagReceiver.setBaudRate(baudRate)
        pocsagBaudRate = baudRate
        pocsagAudioContinuity = false
        decoderRegistry.reset(decoderID: Self.pocsagDecoderID)
        pocsagMessages.removeAll()
        lastCollectedPOCSAGJobID = nil
        pocsagError = nil
        _ = collectPOCSAGOutput()
    }

    package func pocsagSnapshot() -> ReceiverPOCSAGSnapshot {
        let job = collectPOCSAGOutput()
        let status: String
        if pocsagError != nil {
            status = "POCSAG error"
        } else if !pocsagEnabled {
            status = "POCSAG off"
        } else if job?.state == .queued || job?.state == .running {
            status = "POCSAG decoding"
        } else if (demodulators.sliceSet.selectedSlice?.mode ?? mode) == .raw {
            status = "POCSAG needs a demodulated VFO"
        } else if pocsagMessages.isEmpty {
            status = "POCSAG listening"
        } else {
            status = "POCSAG · \(pocsagMessages.count) message\(pocsagMessages.count == 1 ? "" : "s")"
        }
        return ReceiverPOCSAGSnapshot(
            enabled: pocsagEnabled,
            baudRate: pocsagBaudRate,
            status: status,
            messages: pocsagMessages,
            job: Self.publishedDecoderJob(job),
            error: pocsagError
        )
    }

    package func setMorseEnabled(_ enabled: Bool) throws {
        guard enabled != morseEnabled else { return }
        morseEnabled = enabled
        morseAudioContinuity = false
        if !enabled { decoderRegistry.reset(decoderID: Self.morseDecoderID) }
        morseMessages.removeAll()
        lastCollectedMorseJobID = nil
        morseError = nil
        _ = collectMorseOutput()
    }

    package func setMorseConfiguration(_ configuration: MorseConfiguration) throws {
        try morseReceiver.setConfiguration(configuration)
        guard configuration != morseConfiguration else { return }
        morseConfiguration = configuration
        morseAudioContinuity = false
        decoderRegistry.reset(decoderID: Self.morseDecoderID)
        morseMessages.removeAll()
        lastCollectedMorseJobID = nil
        morseError = nil
        _ = collectMorseOutput()
    }

    package func morseSnapshot() -> ReceiverMorseSnapshot {
        let job = collectMorseOutput()
        let status: String
        if morseError != nil {
            status = "Morse error"
        } else if !morseEnabled {
            status = "Morse off"
        } else if job?.state == .queued || job?.state == .running {
            status = "Morse decoding"
        } else if (demodulators.sliceSet.selectedSlice?.mode ?? mode) == .raw {
            status = "Morse needs a demodulated VFO"
        } else if morseMessages.isEmpty {
            status = "Morse listening"
        } else {
            status = "Morse · \(morseMessages.count) message\(morseMessages.count == 1 ? "" : "s")"
        }
        return ReceiverMorseSnapshot(
            enabled: morseEnabled,
            configuration: morseConfiguration,
            status: status,
            messages: morseMessages,
            job: Self.publishedDecoderJob(job),
            error: morseError
        )
    }

    package func setDTMFEnabled(_ enabled: Bool) throws {
        guard enabled != dtmfEnabled else { return }
        dtmfEnabled = enabled
        dtmfAudioContinuity = false
        if !enabled { decoderRegistry.reset(decoderID: Self.dtmfDecoderID) }
        dtmfMessages.removeAll()
        lastCollectedDTMFJobID = nil
        dtmfError = nil
        _ = collectDTMFOutput()
    }

    package func setDTMFConfiguration(_ configuration: DTMFConfiguration) throws {
        try dtmfReceiver.setConfiguration(configuration)
        guard configuration != dtmfConfiguration else { return }
        dtmfConfiguration = configuration
        dtmfAudioContinuity = false
        decoderRegistry.reset(decoderID: Self.dtmfDecoderID)
        dtmfMessages.removeAll()
        lastCollectedDTMFJobID = nil
        dtmfError = nil
        _ = collectDTMFOutput()
    }

    package func dtmfSnapshot() -> ReceiverDTMFSnapshot {
        let job = collectDTMFOutput()
        let status: String
        if dtmfError != nil {
            status = "DTMF error"
        } else if !dtmfEnabled {
            status = "DTMF off"
        } else if job?.state == .queued || job?.state == .running {
            status = "DTMF decoding"
        } else if (demodulators.sliceSet.selectedSlice?.mode ?? mode) == .raw {
            status = "DTMF needs a demodulated VFO"
        } else if dtmfMessages.isEmpty {
            status = "DTMF listening"
        } else {
            status = "DTMF · \(dtmfMessages.count) sequence\(dtmfMessages.count == 1 ? "" : "s")"
        }
        return ReceiverDTMFSnapshot(
            enabled: dtmfEnabled,
            configuration: dtmfConfiguration,
            status: status,
            messages: dtmfMessages,
            job: Self.publishedDecoderJob(job),
            error: dtmfError
        )
    }

    package func configureMotionClip(enabled: Bool, thresholdDB: Double) throws {
        guard enabled else {
            motionRecorder = nil
            motionAnalyzer = nil
            motionEnabled = false
            motionArmed = false
            motionError = nil
            return
        }
        let configuration = MotionClipRecorderConfiguration(
            motion: SpectrumMotionConfiguration(thresholdDB: thresholdDB)
        )
        do {
            motionRecorder = try MotionClipRecorder(configuration: configuration)
        } catch {
            motionError = error.localizedDescription
            throw error
        }
        motionEnabled = true
        motionArmed = false
        motionAnalyzer = nil
        motionThresholdDB = thresholdDB
        motionError = nil
    }

    package func setMotionClipArmed(_ armed: Bool) {
        guard motionEnabled, motionRecorder != nil else { return }
        guard armed != motionArmed else { return }
        motionArmed = armed
        motionError = nil
        if !armed {
            motionAnalyzer = nil
            motionRecorder?.reset()
        }
    }

    package func resetMotionClip() {
        motionRecorder?.reset()
        motionError = nil
    }

    package func motionSnapshot() -> ReceiverMotionSnapshot {
        let recorderSnapshot = motionRecorder?.snapshot
        let status: String
        if motionError != nil {
            status = "Motion clip error"
        } else if !motionEnabled {
            status = "Motion clips off"
        } else if recorderSnapshot?.isExhausted == true {
            status = "Clip limit reached · reset to continue"
        } else if !motionArmed {
            status = (recorderSnapshot?.bufferedBytes ?? 0) == 0 ? "Motion clips ready" : "Motion clips disarmed"
        } else if recorderSnapshot?.isRecording == true {
            status = "Recording motion clip…"
        } else if recorderSnapshot?.phase == .active || recorderSnapshot?.phase == .hang {
            status = "Motion active"
        } else {
            status = "Armed · watching for motion"
        }
        return ReceiverMotionSnapshot(
            enabled: motionEnabled,
            armed: motionArmed,
            thresholdDB: motionEnabled ? motionThresholdDB : nil,
            recorder: recorderSnapshot,
            status: status,
            error: motionError
        )
    }

    private static func makeDecoderRegistry(
        pocsagReceiver: POCSAGReceiver,
        morseReceiver: MorseReceiver,
        dtmfReceiver: DTMFReceiver
    ) throws -> DecoderRegistry {
        let registry = DecoderRegistry()
        try registry.register(AX25DecoderTask())
        try registry.register(POCSAGDecoderTask(receiver: pocsagReceiver))
        try registry.register(MorseDecoderTask(receiver: morseReceiver))
        try registry.register(DTMFDecoderTask(receiver: dtmfReceiver))
        return registry
    }

    private func resetDecoderState(preservingPacketHistory: Bool = false) {
        decoderRegistry.reset(decoderID: Self.ax25DecoderID)
        decoderRegistry.reset(decoderID: Self.pocsagDecoderID)
        decoderRegistry.reset(decoderID: Self.morseDecoderID)
        decoderRegistry.reset(decoderID: Self.dtmfDecoderID)
        if !preservingPacketHistory { decoderPackets.removeAll() }
        if !preservingPacketHistory { pocsagMessages.removeAll() }
        if !preservingPacketHistory { morseMessages.removeAll() }
        if !preservingPacketHistory { dtmfMessages.removeAll() }
        lastCollectedDecoderJobID = nil
        lastCollectedPOCSAGJobID = nil
        lastCollectedMorseJobID = nil
        lastCollectedDTMFJobID = nil
        decoderError = nil
        pocsagError = nil
        morseError = nil
        dtmfError = nil
        decoderNeedsReset = false
        decoderAudioContinuity = false
        pocsagAudioContinuity = false
        morseAudioContinuity = false
        dtmfAudioContinuity = false
    }

    private func resetAX25ForAudioGap() {
        decoderRegistry.reset(decoderID: Self.ax25DecoderID)
        lastCollectedDecoderJobID = nil
        decoderError = nil
        decoderNeedsReset = false
        decoderAudioContinuity = false
    }

    private func resetPOCSAGForAudioGap() {
        decoderRegistry.reset(decoderID: Self.pocsagDecoderID)
        lastCollectedPOCSAGJobID = nil
        pocsagError = nil
        pocsagAudioContinuity = false
    }

    private func resetMorseForAudioGap() {
        decoderRegistry.reset(decoderID: Self.morseDecoderID)
        lastCollectedMorseJobID = nil
        morseError = nil
        morseAudioContinuity = false
    }

    private func resetDTMFForAudioGap() {
        decoderRegistry.reset(decoderID: Self.dtmfDecoderID)
        lastCollectedDTMFJobID = nil
        dtmfError = nil
        dtmfAudioContinuity = false
    }

    @discardableResult
    private func collectDecoderOutput(_ current: DecoderRegistrySnapshot? = nil) -> DecoderJobSnapshot? {
        let registrySnapshot = current ?? decoderRegistry.snapshot()
        guard let job = registrySnapshot.jobs.first(where: { $0.decoderID == Self.ax25DecoderID }) else { return nil }
        if decoderEnabled,
           let completedID = job.lastCompletedJobID,
           completedID != lastCollectedDecoderJobID,
           let packets = job.output as? [AX25Packet] {
            lastCollectedDecoderJobID = completedID
            decoderPackets.append(contentsOf: packets.map(ReceiverPacketSnapshot.init))
            if decoderPackets.count > Self.maximumDecoderPackets {
                decoderPackets.removeFirst(decoderPackets.count - Self.maximumDecoderPackets)
            }
        }
        if let error = job.lastError {
            decoderError = error
        }
        return job
    }

    private func collectPOCSAGOutput(_ current: DecoderRegistrySnapshot? = nil) -> DecoderJobSnapshot? {
        let registrySnapshot = current ?? decoderRegistry.snapshot()
        guard let job = registrySnapshot.jobs.first(where: { $0.decoderID == Self.pocsagDecoderID }) else { return nil }
        if pocsagEnabled,
           let completedID = job.lastCompletedJobID,
           completedID != lastCollectedPOCSAGJobID,
           let messages = job.output as? [POCSAGMessage] {
            lastCollectedPOCSAGJobID = completedID
            pocsagMessages.append(contentsOf: messages)
            if pocsagMessages.count > Self.maximumPOCSAGMessages {
                pocsagMessages.removeFirst(pocsagMessages.count - Self.maximumPOCSAGMessages)
            }
        }
        if let error = job.lastError {
            pocsagError = error
        }
        return job
    }

    private func collectMorseOutput(_ current: DecoderRegistrySnapshot? = nil) -> DecoderJobSnapshot? {
        let registrySnapshot = current ?? decoderRegistry.snapshot()
        guard let job = registrySnapshot.jobs.first(where: { $0.decoderID == Self.morseDecoderID }) else { return nil }
        if morseEnabled,
           let completedID = job.lastCompletedJobID,
           completedID != lastCollectedMorseJobID,
           let messages = job.output as? [MorseMessage] {
            lastCollectedMorseJobID = completedID
            morseMessages.append(contentsOf: messages)
            if morseMessages.count > Self.maximumMorseMessages {
                morseMessages.removeFirst(morseMessages.count - Self.maximumMorseMessages)
            }
        }
        if let error = job.lastError {
            morseError = error
        }
        return job
    }

    private func collectDTMFOutput(_ current: DecoderRegistrySnapshot? = nil) -> DecoderJobSnapshot? {
        let registrySnapshot = current ?? decoderRegistry.snapshot()
        guard let job = registrySnapshot.jobs.first(where: { $0.decoderID == Self.dtmfDecoderID }) else { return nil }
        if dtmfEnabled,
           let completedID = job.lastCompletedJobID,
           completedID != lastCollectedDTMFJobID,
           let messages = job.output as? [DTMFMessage] {
            lastCollectedDTMFJobID = completedID
            dtmfMessages.append(contentsOf: messages)
            if dtmfMessages.count > Self.maximumDTMFMessages {
                dtmfMessages.removeFirst(dtmfMessages.count - Self.maximumDTMFMessages)
            }
        }
        if let error = job.lastError {
            dtmfError = error
        }
        return job
    }

    private static func publishedDecoderJob(_ job: DecoderJobSnapshot?) -> DecoderJobSnapshot? {
        guard let job else { return nil }
        return DecoderJobSnapshot(
            decoderID: job.decoderID,
            state: job.state,
            activeJobID: job.activeJobID,
            queuedJobID: job.queuedJobID,
            lastCompletedJobID: job.lastCompletedJobID,
            lastCancelledJobID: job.lastCancelledJobID,
            progress: job.progress,
            output: nil,
            lastError: job.lastError,
            pendingInputBytes: job.pendingInputBytes,
            completedJobs: job.completedJobs,
            failedJobs: job.failedJobs,
            cancelledJobs: job.cancelledJobs,
            supersededInputs: job.supersededInputs,
            rejectedInputs: job.rejectedInputs
        )
    }

    private func submitDecoderAudio(_ audio: AudioBuffer?) {
        guard decoderEnabled || pocsagEnabled || morseEnabled || dtmfEnabled else {
            decoderAudioContinuity = false
            pocsagAudioContinuity = false
            morseAudioContinuity = false
            dtmfAudioContinuity = false
            return
        }
        let jobs = decoderRegistry.snapshot()
        if decoderEnabled { _ = collectDecoderOutput(jobs) }
        if pocsagEnabled { _ = collectPOCSAGOutput(jobs) }
        if morseEnabled { _ = collectMorseOutput(jobs) }
        if dtmfEnabled { _ = collectDTMFOutput(jobs) }
        guard let audio else {
            if decoderAudioContinuity { resetAX25ForAudioGap() }
            if pocsagAudioContinuity { resetPOCSAGForAudioGap() }
            if morseAudioContinuity { resetMorseForAudioGap() }
            if dtmfAudioContinuity { resetDTMFForAudioGap() }
            decoderAudioContinuity = false
            pocsagAudioContinuity = false
            morseAudioContinuity = false
            dtmfAudioContinuity = false
            return
        }
        guard let mono = Self.monoDecoderAudio(audio) else {
            if decoderAudioContinuity { resetAX25ForAudioGap() }
            if pocsagAudioContinuity { resetPOCSAGForAudioGap() }
            if morseAudioContinuity { resetMorseForAudioGap() }
            if dtmfAudioContinuity { resetDTMFForAudioGap() }
            decoderAudioContinuity = false
            pocsagAudioContinuity = false
            morseAudioContinuity = false
            dtmfAudioContinuity = false
            if decoderEnabled { decoderError = "AX.25 requires finite 48 kHz mono or stereo audio." }
            if pocsagEnabled { pocsagError = "POCSAG requires finite 48 kHz mono or stereo audio." }
            if morseEnabled { morseError = "Morse requires finite 48 kHz mono or stereo audio." }
            if dtmfEnabled { dtmfError = "DTMF requires finite 48 kHz mono or stereo audio." }
            return
        }
        if decoderEnabled {
            do {
                let previousSupersededInputs = decoderSupersededInputs
                _ = try decoderRegistry.submit(mono, decoderID: Self.ax25DecoderID)
                let job = decoderRegistry.snapshot().jobs.first { $0.decoderID == Self.ax25DecoderID }
                let supersededInputs = job?.supersededInputs ?? previousSupersededInputs
                decoderSupersededInputs = supersededInputs
                if supersededInputs > previousSupersededInputs {
                    resetAX25ForAudioGap()
                    _ = try decoderRegistry.submit(mono, decoderID: Self.ax25DecoderID)
                }
                decoderError = nil
                decoderAudioContinuity = true
            } catch {
                decoderError = error.localizedDescription
                decoderAudioContinuity = false
            }
        }
        if pocsagEnabled {
            do {
                let previousSupersededInputs = pocsagSupersededInputs
                _ = try decoderRegistry.submit(mono, decoderID: Self.pocsagDecoderID)
                let job = decoderRegistry.snapshot().jobs.first { $0.decoderID == Self.pocsagDecoderID }
                let supersededInputs = job?.supersededInputs ?? previousSupersededInputs
                pocsagSupersededInputs = supersededInputs
                if supersededInputs > previousSupersededInputs {
                    resetPOCSAGForAudioGap()
                    _ = try decoderRegistry.submit(mono, decoderID: Self.pocsagDecoderID)
                }
                pocsagError = nil
                pocsagAudioContinuity = true
            } catch {
                pocsagError = error.localizedDescription
                pocsagAudioContinuity = false
            }
        }
        if morseEnabled {
            do {
                let previousSupersededInputs = morseSupersededInputs
                _ = try decoderRegistry.submit(mono, decoderID: Self.morseDecoderID)
                let job = decoderRegistry.snapshot().jobs.first { $0.decoderID == Self.morseDecoderID }
                let supersededInputs = job?.supersededInputs ?? previousSupersededInputs
                morseSupersededInputs = supersededInputs
                if supersededInputs > previousSupersededInputs {
                    resetMorseForAudioGap()
                    _ = try decoderRegistry.submit(mono, decoderID: Self.morseDecoderID)
                }
                morseError = nil
                morseAudioContinuity = true
            } catch {
                morseError = error.localizedDescription
                morseAudioContinuity = false
            }
        }
        if dtmfEnabled {
            do {
                let previousSupersededInputs = dtmfSupersededInputs
                _ = try decoderRegistry.submit(mono, decoderID: Self.dtmfDecoderID)
                let job = decoderRegistry.snapshot().jobs.first { $0.decoderID == Self.dtmfDecoderID }
                let supersededInputs = job?.supersededInputs ?? previousSupersededInputs
                dtmfSupersededInputs = supersededInputs
                if supersededInputs > previousSupersededInputs {
                    resetDTMFForAudioGap()
                    _ = try decoderRegistry.submit(mono, decoderID: Self.dtmfDecoderID)
                }
                dtmfError = nil
                dtmfAudioContinuity = true
            } catch {
                dtmfError = error.localizedDescription
                dtmfAudioContinuity = false
            }
        }
    }

    private static func monoDecoderAudio(_ audio: AudioBuffer) -> AudioBuffer? {
        guard audio.sampleRate == AX25Decoder.sampleRateHz, !audio.samples.isEmpty else { return nil }
        switch audio.channelLayout {
        case .mono:
            guard audio.samples.allSatisfy(\.isFinite) else { return nil }
            return audio
        case .stereo:
            guard audio.samples.count.isMultiple(of: 2) else { return nil }
            var mono = [Float](repeating: 0, count: audio.samples.count / 2)
            for index in mono.indices {
                let left = audio.samples[index * 2]
                let right = audio.samples[index * 2 + 1]
                guard left.isFinite, right.isFinite else { return nil }
                mono[index] = (left + right) * 0.5
            }
            return AudioBuffer(samples: mono, sampleRate: audio.sampleRate)
        }
    }

    private func motionFFTSize(sampleRate: Double, preRollSeconds: Double) -> Int {
        // Keep the FFT inside the default 100 ms pre-roll at low replay rates,
        // down to the analyzer's minimum. A large display FFT needn't delay a trigger.
        var size = min(analyzer.fftSize, 2_048)
        while size > 64 && Double(size) > preRollSeconds * sampleRate { size /= 2 }
        return size
    }

    private func ingestMotionClip(_ buffer: IQBuffer, corrected: IQBuffer) -> MotionClipRecorder.Clip? {
        guard motionArmed, motionRecorder?.isExhausted == false,
              let preRoll = motionRecorder?.configuration.preRollSeconds else { return nil }
        guard buffer.count > 0 else {
            if buffer.discontinuity {
                motionAnalyzer = nil
                motionRecorder?.resetStreamState()
            }
            return nil
        }
        do {
            let size = motionFFTSize(sampleRate: buffer.sampleRate, preRollSeconds: preRoll)
            if motionAnalyzer?.fftSize != size {
                var configuration = analyzer.configuration
                configuration.detector = .average
                motionAnalyzer = try SpectrumAnalyzer(fftSize: size, configuration: configuration)
            }
            guard let motionAnalyzer else { return nil }
            return try motionRecorder?.ingest(buffer, corrected: corrected, analyzer: motionAnalyzer)
        } catch {
            motionError = error.localizedDescription
            motionAnalyzer = nil
            motionRecorder?.reset()
            motionArmed = false
            return nil
        }
    }

    package func setVideoOutput(_ output: AsyncStream<IQBuffer>.Continuation?) {
        video?.finish()
        video = output
    }

    package func applyDSPConfiguration(
        audioDSPConfiguration: AudioDSPConfiguration,
        iqCorrectionConfiguration: IQCorrectionConfiguration,
        spectrumAnalyzerConfiguration: SpectrumAnalyzerConfiguration,
        fftSize: Int,
        generation: UInt64
    ) throws {
        guard dspGeneration.accept(generation) else { return }
        try audioDSPConfiguration.validate()
        let validatedIQ = try iqCorrectionConfiguration.validated()
        try spectrumAnalyzerConfiguration.validate()

        let nextCorrector: IQCorrector?
        let previousCorrectorConfiguration = iqCorrector?.configuration
        if validatedIQ.isIdentity {
            nextCorrector = nil
        } else if iqCorrector?.configuration == validatedIQ {
            nextCorrector = iqCorrector
        } else {
            nextCorrector = try IQCorrector(configuration: validatedIQ)
        }

        let correctorChanged = previousCorrectorConfiguration != nextCorrector?.configuration
        let previousFFTSize = analyzer.fftSize
        if fftSize != previousFFTSize {
            analyzer = try SpectrumAnalyzer(fftSize: fftSize, configuration: spectrumAnalyzerConfiguration)
            iqCorrector = nextCorrector
        } else if correctorChanged {
            try analyzer.setConfiguration(spectrumAnalyzerConfiguration)
            analyzer.reset()
            iqCorrector = nextCorrector
        } else {
            try analyzer.setConfiguration(spectrumAnalyzerConfiguration)
            iqCorrector = nextCorrector
        }
        if let motionAnalyzer,
           correctorChanged || previousFFTSize != analyzer.fftSize
            || motionAnalyzer.configuration.window != analyzer.configuration.window
            || motionAnalyzer.configuration.averagingCount != analyzer.configuration.averagingCount {
            self.motionAnalyzer = nil
            motionRecorder?.resetStreamState()
        }
        demodulators.setAudioConfiguration(audioDSPConfiguration)
    }

    @discardableResult
    package func configure(
        mode: DemodulationMode,
        squelchDBFS: Double,
        audioEnabled: Bool,
        volume: Double,
        outputSampleRateHz: Double = AudioOutput.sampleRateHz
    ) async -> AudioOutputSnapshot {
        let modeChanged = self.mode != mode
        if followsBufferCenter {
            var set = demodulators.sliceSet
            if var selected = set.selectedSlice {
                selected.mode = mode
                selected.squelchDBFS = squelchDBFS
                selected.nfmConfiguration = mode == .fm ? legacyNFMConfiguration : nil
                do {
                    try set.update(selected)
                    demodulators.update(set)
                } catch {
                    // The audio mode still updates; invalid VFO metadata leaves the bank unchanged.
                }
            }
        }
        self.mode = mode
        self.audioEnabled = audioEnabled
        self.volume = volume
        self.squelchDBFS = squelchDBFS
        updateUDPAudioForModeChange(modeChanged)
        if modeChanged { resetDecoderState() }
        if modeChanged { await audio.stop() }
        await audio.configure(
            enabled: audioEnabled && mode != .raw,
            volume: volume,
            channelLayout: mode == .wfm ? .stereo : .mono,
            outputSampleRateHz: outputSampleRateHz
        )
        let snapshot = await audio.snapshot()
        self.outputSampleRateHz = snapshot.outputSampleRateHz
        return snapshot
    }

    package func setDopplerOffsetHz(_ offsetHz: Double, for sliceID: UUID) -> Bool {
        demodulators.setDopplerOffsetHz(offsetHz, for: sliceID)
    }

    /// Selection changes finalize the old WAV and flush queued speaker audio without resetting DSP.
    package func applyVFOSet(_ set: VFOSet, audioEnabled: Bool, volume: Double,
                             tuningRevision: VFOTuningRevision = .init()) async throws -> URL? {
        followsBufferCenter = false
        guard let selected = set.selectedSlice else {
            throw SDRError.invalidConfiguration("The VFO set has no selected slice.")
        }
        let previousSelected = demodulators.sliceSet.selectedSlice
        let selectionChanged = demodulators.selectedSliceID != set.selectedSliceID
        let receiverChanged = set.receiverCenterFrequencyHz != demodulators.sliceSet.receiverCenterFrequencyHz
            || set.sampleRateHz != demodulators.sliceSet.sampleRateHz
        if selectionChanged || receiverChanged || previousSelected?.centerFrequencyHz != selected.centerFrequencyHz {
            resetDecoderState()
        }
        var recordingURL: URL?
        var recordingError: Error?
        if previousSelected != selected {
            do {
                recordingURL = try await endAudioRecording()
            } catch {
                recordingError = error
            }
        }
        if selectionChanged { await audio.flush() }
        demodulators.update(set)
        // A coalesced A → B → A retune can leave no samples at B to trigger the usual reset.
        for (id, revision) in tuningRevision.slices where revision != self.tuningRevision.slices[id] {
            demodulators.resetSlice(id: id)
        }
        self.tuningRevision = tuningRevision
        await configure(mode: selected.mode, squelchDBFS: selected.squelchDBFS,
                        audioEnabled: audioEnabled, volume: volume,
                        outputSampleRateHz: outputSampleRateHz)
        if let recordingError { throw recordingError }
        return recordingURL
    }

    package func reset() {
        demodulators.reset()
        resetDecoderState()
        if adsb != nil { adsb = ADSBReceiver(reference: adsbReference) }
        if uat != nil { uat = UATReceiver() }
        if ais != nil { ais = AISReceiver() }
        setTrafficOutput(trafficOutput)
        motionRecorder?.reset()
        motionError = nil
    }

    package func setOutputDevice(_ deviceID: AudioDeviceID?) async -> AudioOutputSnapshot {
        await audio.selectOutputDevice(deviceID)
        return await audio.snapshot()
    }

    package func setAudioOutputSampleRate(_ sampleRateHz: Double) async throws -> AudioOutputSnapshot {
        guard AudioOutput.isSupportedOutputSampleRate(sampleRateHz) else {
            throw AudioOutputError.invalidOutputSampleRate(sampleRateHz)
        }
        return await configure(
            mode: mode,
            squelchDBFS: squelchDBFS,
            audioEnabled: audioEnabled,
            volume: volume,
            outputSampleRateHz: sampleRateHz
        )
    }

    package func refreshOutputDevice() async -> AudioOutputSnapshot {
        await audio.reconcileOutputDevice()
        return await audio.snapshot()
    }

    package func audioSnapshot() async -> AudioOutputSnapshot {
        await audio.snapshot()
    }

    package static func validateUDPAudioDestination(
        host: String,
        port: UInt16
    ) throws -> (host: String, port: UInt16) {
        var trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            trimmed = String(trimmed.dropFirst().dropLast())
        }
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !trimmed.contains("/"), !trimmed.contains("\\"),
              !trimmed.contains("@"), !trimmed.contains("?"), !trimmed.contains("#") else {
            throw UDPAudioSinkError.invalidHost(host)
        }
        guard port > 0 else { throw UDPAudioSinkError.invalidPort(port) }
        return (trimmed, port)
    }

    package func configureUDPAudio(enabled: Bool, host: String, port: UInt16) throws {
        guard enabled else {
            udpAudioEnabled = false
            udpAudio.stop()
            return
        }
        let destination = try Self.validateUDPAudioDestination(host: host, port: port)
        guard mode != .raw else {
            throw SDRError.invalidConfiguration("Select a demodulated VFO mode before enabling UDP audio.")
        }
        udpAudioEnabled = true
        udpAudioHost = destination.host
        udpAudioPort = port
        do {
            try udpAudio.start(
                host: destination.host,
                port: port,
                channelLayout: mode == .wfm ? .stereo : .mono
            )
        } catch {
            udpAudioEnabled = false
            throw error
        }
    }

    package func udpAudioSnapshot() -> UDPAudioSinkSnapshot {
        udpAudio.snapshot()
    }

    private func updateUDPAudioForModeChange(_ modeChanged: Bool) {
        guard modeChanged else { return }
        guard mode != .raw else {
            udpAudioEnabled = false
            udpAudio.stop()
            return
        }
        guard udpAudioEnabled else { return }
        guard udpAudio.snapshot().isEnabled else {
            udpAudioEnabled = false
            return
        }
        do {
            try udpAudio.start(
                host: udpAudioHost,
                port: udpAudioPort,
                channelLayout: mode == .wfm ? .stereo : .mono
            )
        } catch {
            udpAudioEnabled = false
        }
    }

    package func startAudioRecording(
        directory: URL,
        configuration: ReceiverConfiguration,
        deviceID: String,
        volume: Double,
        slice: VFOSliceConfiguration? = nil
    ) throws {
        guard wave == nil else { throw SDRError.io("An audio recording is already active.") }
        let selectedVFO = slice.map {
            AudioRecorder.Metadata.SelectedVFO(
                sliceID: $0.id,
                tunedFrequencyHz: $0.centerFrequencyHz,
                mode: $0.mode,
                squelchDBFS: $0.squelchDBFS
            )
        }
        wave = try AudioRecordingWriter(
            directoryURL: directory,
            configuration: configuration,
            deviceID: deviceID,
            volume: volume,
            selectedVFO: selectedVFO
        )
    }

    package func endAudioRecording() async throws -> URL? {
        guard let writer = wave else { return nil }
        wave = nil
        return try await writer.finish()
    }

    package func process(_ buffer: IQBuffer) async throws -> ReceiverSnapshot {
        let route = try iqCorrector?.processPreservingRaw(buffer)
        let correctedBuffer = route?.corrected ?? buffer
        if followsBufferCenter {
            let set = demodulators.sliceSet
            if var selected = set.selectedSlice,
                set.receiverCenterFrequencyHz != correctedBuffer.centerFrequency || set.sampleRateHz != correctedBuffer.sampleRate {
                resetDecoderState()
                motionRecorder?.reset()
                motionError = nil
                selected.centerFrequencyHz = correctedBuffer.centerFrequency
                if let recentered = try? VFOSet(
                    slices: [selected],
                    selectedSliceID: selected.id,
                    receiverCenterFrequencyHz: correctedBuffer.centerFrequency,
                    sampleRateHz: correctedBuffer.sampleRate
                ) {
                    demodulators.update(recentered)
                }
            }
        }
        video?.yield(correctedBuffer)
        // Traffic decoders consume full-rate I/Q, independent of audio mode and squelch.
        let aircraft = adsb?.process(correctedBuffer) ?? uat?.process(correctedBuffer)
        let vessels = ais?.process(correctedBuffer)
        let currentTrafficRevision = trafficRevision
        let spectrum = analyzer.process(correctedBuffer)
        let result = demodulators.process(correctedBuffer)
        // Audio awaits can let a retune run before this snapshot is delivered.
        let revision = tuningRevision.display
        let selected = result.selected
        let selectedMode = selected?.configuration.mode ?? .raw
        let audioBuffer = selected?.audio
        let motionClip = ingestMotionClip(buffer, corrected: correctedBuffer)
        try wave?.append(audioBuffer, input: correctedBuffer)
        submitDecoderAudio(audioBuffer)
        if let audioBuffer {
            udpAudio.append(audioBuffer)
            await audio.append(audioBuffer)
        }
        let audioSnapshot = await audio.snapshot()
        let udpSnapshot = udpAudio.snapshot()
        if !udpSnapshot.isEnabled { udpAudioEnabled = false }
        let status = selectedMode == .raw ? "Raw I/Q · audio off" : audioSnapshot.status
        var snapshot = ReceiverSnapshot(
            spectrum: spectrum,
            audioRMSDBFS: audioBuffer?.rmsDBFS ?? -.infinity,
            sampleCount: buffer.count,
            audioStatus: status,
            audioFailure: audioSnapshot.lastError,
            audioPendingFrames: audioSnapshot.pendingFrames,
            audioDroppedFrames: audioSnapshot.droppedFrames,
            audioOutputSampleRateHz: audioSnapshot.outputSampleRateHz,
            audioOutputDeviceID: audioSnapshot.effectiveOutputDeviceID,
            audioOutputDeviceName: audioSnapshot.outputDeviceName,
            audioOutputDeviceNotice: audioSnapshot.outputDeviceNotice,
            nfmState: selectedMode == .fm ? (selected?.nfmState ?? NFMState()) : NFMState(),
            wfmStereoStatus: selectedMode == .wfm ? (selected?.wfmStereoStatus ?? WFMStereoStatus()) : WFMStereoStatus(),
            rdsState: selectedMode == .wfm ? (selected?.rdsState ?? RDSState()) : RDSState(),
            tuningRevision: revision,
            selectedSliceID: selected?.id
        )
        snapshot.audioChannelLayout = audioSnapshot.channelLayout
        snapshot.udpAudioSnapshot = udpSnapshot
        snapshot.decoderSnapshot = decoderSnapshot()
        snapshot.pocsagSnapshot = pocsagSnapshot()
        snapshot.morseSnapshot = morseSnapshot()
        snapshot.dtmfSnapshot = dtmfSnapshot()
        snapshot.adsbSnapshot = aircraft
        snapshot.aisSnapshot = vessels
        snapshot.trafficRevision = currentTrafficRevision
        snapshot.motionSnapshot = motionSnapshot()
        do {
            if let buffers = try clip?.ingest(correctedBuffer, peakDBFS: spectrum.peakDBFS) {
                snapshot.clip = .success(buffers)
                clip = nil
            }
        } catch {
            snapshot.clip = .failure(error)
            clip = nil
        }
        if snapshot.clip == nil, let motionClip {
            snapshot.clip = .success(motionClip.buffers)
        }
        return snapshot
    }
}
