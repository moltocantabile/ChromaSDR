import ChromaSDRFixtures
import ChromaSDRCore
import ChromaSDRFeatures
import ChromaSDRHardware
import ChromaSDRStressKit
import Foundation

@main
struct ChromaSDRStress {
    static func main() async {
        do {
            guard let options = try StressOptions.parse(Array(CommandLine.arguments.dropFirst())) else { return }
            let summary = await StressRun(options: options).run()
            emit(summary)
            exit(summary.ok ? 0 : 1)
        } catch {
            emit(FailureSummary(error: error))
            fputs("ChromaSDRStress: \(error.localizedDescription)\n", stderr)
            exit(2)
        }
    }

    private static func emit<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            let data = try encoder.encode(value)
            print(String(decoding: data, as: UTF8.self))
        } catch {
            print("{\"errors\":[\"Could not encode the stress summary.\"],\"ok\":false,\"schema\":1}")
        }
    }
}

private struct StressError: LocalizedError, Sendable {
    let message: String

    init(_ message: String) { self.message = message }

    var errorDescription: String? { message }
}

private struct FailureSummary: Encodable {
    let schema = 1
    let ok = false
    let errors: [String]

    init(error: Error) { errors = [error.localizedDescription] }
}

private struct BankProcessingSummary: Encodable {
    enum CodingKeys: String, CodingKey {
        case sampleCount = "sample_count"
        case p50Milliseconds = "p50_ms"
        case p95Milliseconds = "p95_ms"
        case p99Milliseconds = "p99_ms"
        case maxMilliseconds = "max_ms"
    }

    let sampleCount: Int
    let p50Milliseconds: Double
    let p95Milliseconds: Double
    let p99Milliseconds: Double
    let maxMilliseconds: Double

    init(milliseconds: [Double]) {
        let sorted = milliseconds.sorted()
        sampleCount = sorted.count
        p50Milliseconds = Self.percentile(sorted, fraction: 0.50)
        p95Milliseconds = Self.percentile(sorted, fraction: 0.95)
        p99Milliseconds = Self.percentile(sorted, fraction: 0.99)
        maxMilliseconds = sorted.last ?? 0
    }

    private static func percentile(_ sorted: [Double], fraction: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let rank = Int(ceil(fraction * Double(sorted.count))) - 1
        return sorted[min(max(rank, 0), sorted.count - 1)]
    }
}

private struct NFMStatusSummary: Encodable {
    enum CodingKeys: String, CodingKey {
        case squelchOpen = "squelch_open"
        case detection
        case frequencyHz = "frequency_hz"
        case code
        case inverted
        case confidence
    }

    let squelchOpen: Bool
    let detection: String?
    let frequencyHz: Double?
    let code: Int?
    let inverted: Bool?
    let confidence: Double?

    init(_ state: NFMState) {
        squelchOpen = state.squelchOpen
        switch state.detection {
        case .none:
            detection = nil
            frequencyHz = nil
            code = nil
            inverted = nil
            confidence = nil
        case let .ctcss(frequencyHz, confidence):
            detection = "ctcss"
            self.frequencyHz = frequencyHz
            code = nil
            inverted = nil
            self.confidence = confidence
        case let .dcs(code, inverted, confidence):
            detection = "dcs"
            frequencyHz = nil
            self.code = code
            self.inverted = inverted
            self.confidence = confidence
        }
    }
}

private struct WFMStatusSummary: Encodable {
    enum CodingKeys: String, CodingKey {
        case isLocked = "is_locked"
        case pilotPresent = "pilot_present"
        case blend
        case pilotLevel = "pilot_level"
        case pilotFrequencyHz = "pilot_frequency_hz"
    }

    let isLocked: Bool
    let pilotPresent: Bool
    let blend: Float
    let pilotLevel: Float
    let pilotFrequencyHz: Double

    init(_ status: WFMStereoStatus) {
        isLocked = status.isLocked
        pilotPresent = status.pilotPresent
        blend = status.blend
        pilotLevel = status.pilotLevel
        pilotFrequencyHz = status.pilotFrequencyHz
    }
}

private struct SliceResult: Encodable {
    enum CodingKeys: String, CodingKey {
        case session, id
        case centerFrequencyHz = "center_frequency_hz"
        case mode
        case processedFrames = "processed_frames"
        case audioFrames = "audio_frames"
        case audioSamples = "audio_samples"
        case audioRMSDBFS = "audio_rms_dbfs"
        case audioPeakFrameRMSDBFS = "audio_peak_frame_rms_dbfs"
        case nfmStatus = "nfm_status"
        case wfmStatus = "wfm_status"
    }

    let session: Int
    let id: UUID
    let centerFrequencyHz: Double
    let mode: DemodulationMode
    let processedFrames: Int
    let audioFrames: Int
    let audioSamples: Int
    let audioRMSDBFS: Double?
    let audioPeakFrameRMSDBFS: Double?
    let nfmStatus: NFMStatusSummary?
    let wfmStatus: WFMStatusSummary?
}

private struct SliceMetrics: Sendable {
    let id: UUID
    let centerFrequencyHz: Double
    let mode: DemodulationMode
    var processedFrames = 0
    var audioFrames = 0
    var audioSamples = 0
    var audioPower = 0.0
    var peakAudioRMSDBFS = -Double.infinity
    var nfmState = NFMState()
    var wfmStereoStatus = WFMStereoStatus()

    init(_ configuration: VFOSliceConfiguration) {
        id = configuration.id
        centerFrequencyHz = configuration.centerFrequencyHz
        mode = configuration.mode
    }

    mutating func observe(_ output: VFODemodulatorBank.Output) {
        processedFrames += 1
        nfmState = output.nfmState
        wfmStereoStatus = output.wfmStereoStatus
        guard let audio = output.audio, !audio.samples.isEmpty else { return }
        audioFrames += 1
        audioSamples += audio.samples.count
        let rmsDBFS = Double(audio.rmsDBFS)
        audioPower += pow(10, rmsDBFS / 10) * Double(audio.samples.count)
        peakAudioRMSDBFS = max(peakAudioRMSDBFS, rmsDBFS)
    }

    mutating func add(_ other: SliceMetrics) {
        processedFrames += other.processedFrames
        audioFrames += other.audioFrames
        audioSamples += other.audioSamples
        audioPower += other.audioPower
        peakAudioRMSDBFS = max(peakAudioRMSDBFS, other.peakAudioRMSDBFS)
        if other.processedFrames > 0 {
            nfmState = other.nfmState
            wfmStereoStatus = other.wfmStereoStatus
        }
    }

    func result(session: Int) -> SliceResult {
        SliceResult(
            session: session,
            id: id,
            centerFrequencyHz: centerFrequencyHz,
            mode: mode,
            processedFrames: processedFrames,
            audioFrames: audioFrames,
            audioSamples: audioSamples,
            audioRMSDBFS: audioSamples > 0 ? 10 * log10(max(audioPower / Double(audioSamples), 1e-12)) : nil,
            audioPeakFrameRMSDBFS: audioFrames > 0 ? peakAudioRMSDBFS : nil,
            nfmStatus: mode == .fm ? NFMStatusSummary(nfmState) : nil,
            wfmStatus: mode == .wfm ? WFMStatusSummary(wfmStereoStatus) : nil
        )
    }
}

private struct CycleResult: Sendable {
    var window = StressWindow()
    var readbackRateHz: Double?
    var frames = 0
    var samples = 0
    var droppedSamples: UInt64 = 0
    var discontinuities = 0
    var recordings = 0
    var verifiedRecordings = 0
    var recordedSamples = 0
    var sliceMetrics: [SliceMetrics] = []
    var bankProcessingMilliseconds: [Double] = []
    var error: String?
}

private struct SessionResult: Sendable, Encodable {
    enum CodingKeys: String, CodingKey {
        case session, deviceID = "device_id", error
        case frequencyHz = "frequency_hz"
        case sampleRateHz = "sample_rate_hz"
        case readbackRateHz = "readback_rate_hz"
        case minimumPaceHz = "minimum_processed_samples_per_second"
        case cyclesCompleted = "cycles_completed"
        case frames, samples
        case droppedSamples = "dropped_samples"
        case discontinuities
        case recordings
        case verifiedRecordings = "verified_recordings"
        case recordedSamples = "recorded_samples"
        case bankProcessing = "bank_processing_ms"
        case sliceResults = "slice_results"
    }

    let session: Int
    let frequencyHz: Double
    let sampleRateHz: Double
    var readbackRateHz: Double?
    var minimumPaceHz: Double?
    var windows = [StressWindow]()
    var deviceID: String?
    var cyclesCompleted = 0
    var frames = 0
    var samples = 0
    var droppedSamples: UInt64 = 0
    var discontinuities = 0
    var recordings = 0
    var verifiedRecordings = 0
    var recordedSamples = 0
    var sliceMetrics: [SliceMetrics] = []
    var bankProcessingMilliseconds: [Double] = []
    var bankProcessing: BankProcessingSummary?
    var sliceResults: [SliceResult]?
    var error: String?

    mutating func add(_ cycle: CycleResult) {
        windows.append(cycle.window)
        readbackRateHz = cycle.readbackRateHz
        if let pace = cycle.window.samplesPerSecond {
            minimumPaceHz = min(minimumPaceHz ?? pace, pace)
        }
        frames += cycle.frames
        samples += cycle.samples
        droppedSamples += cycle.droppedSamples
        discontinuities += cycle.discontinuities
        recordings += cycle.recordings
        verifiedRecordings += cycle.verifiedRecordings
        recordedSamples += cycle.recordedSamples
        if sliceMetrics.isEmpty {
            sliceMetrics = cycle.sliceMetrics
        } else {
            for index in sliceMetrics.indices {
                sliceMetrics[index].add(cycle.sliceMetrics[index])
            }
        }
        bankProcessingMilliseconds.append(contentsOf: cycle.bankProcessingMilliseconds)
        if let error = cycle.error {
            self.error = error
        } else {
            cyclesCompleted += 1
        }
    }
}

private struct Summary: Encodable {
    enum CodingKeys: String, CodingKey {
        case schema, ok, errors
        case device
        case frequencyHz = "frequency_hz"
        case cycleSeconds = "cycle_seconds"
        case sampleRateHz = "sample_rate_hz"
        case fftSize = "fft_size"
        case sessions, slices, cycles
        case timeoutSeconds = "timeout_seconds"
        case wallSeconds = "wall_seconds"
        case overlapSeconds = "overlap_seconds_per_cycle"
        case cyclesCompleted = "cycles_completed"
        case frames
        case processedSamples = "processed_samples"
        case droppedSamples = "dropped_samples"
        case discontinuities, recordings
        case verifiedRecordings = "verified_recordings"
        case recordedSamples = "recorded_samples"
        case recordDirectory = "record_directory"
        case sessionResults = "session_results"
        case bankProcessing = "bank_processing_ms"
        case sliceResults = "slice_results"
        case audioDropCounters = "audio_drop_counters"
        case audioDropNote = "audio_drop_note"
    }

    let schema = 1
    let ok: Bool
    let device: String
    let frequencyHz: Double
    let cycleSeconds: Double
    let sampleRateHz: Double
    let fftSize: Int
    let sessions: Int
    let slices: Int
    let cycles: Int
    let timeoutSeconds: Double
    let wallSeconds: Double
    let overlapSeconds: [Double]?
    let cyclesCompleted: Int
    let frames: Int
    let processedSamples: Int
    let droppedSamples: UInt64
    let discontinuities: Int
    let recordings: Int
    let verifiedRecordings: Int
    let recordedSamples: Int
    let recordDirectory: String?
    let sessionResults: [SessionResult]
    let bankProcessing: BankProcessingSummary?
    let sliceResults: [SliceResult]
    let audioDropCounters: [String: UInt64]?
    let audioDropNote: String
    let errors: [String]

    init(options: StressOptions, sessionResults: [SessionResult], timedOut: Bool, wallSeconds: Double) {
        device = options.device.rawValue
        frequencyHz = options.frequencyHz
        cycleSeconds = options.seconds
        sampleRateHz = options.sampleRateHz
        fftSize = options.fftSize
        sessions = options.sessions
        slices = options.slices
        cycles = options.cycles
        timeoutSeconds = options.timeoutSeconds
        self.wallSeconds = wallSeconds
        recordDirectory = options.recordDirectoryURL?.path
        self.sessionResults = sessionResults

        cyclesCompleted = sessionResults.reduce(0) { $0 + $1.cyclesCompleted }
        frames = sessionResults.reduce(0) { $0 + $1.frames }
        processedSamples = sessionResults.reduce(0) { $0 + $1.samples }
        droppedSamples = sessionResults.reduce(0) { $0 + $1.droppedSamples }
        discontinuities = sessionResults.reduce(0) { $0 + $1.discontinuities }
        recordings = sessionResults.reduce(0) { $0 + $1.recordings }
        verifiedRecordings = sessionResults.reduce(0) { $0 + $1.verifiedRecordings }
        recordedSamples = sessionResults.reduce(0) { $0 + $1.recordedSamples }
        bankProcessing = options.slices == 2 ? BankProcessingSummary(
            milliseconds: sessionResults.flatMap { $0.bankProcessingMilliseconds }
        ) : nil
        // Slice IDs identify positions within a radio. Never merge different radios by index.
        sliceResults = sessionResults.flatMap { $0.sliceResults ?? [] }
        audioDropCounters = nil
        audioDropNote = "Not applicable: this stress harness has no audio renderer or output queue."

        var failures = sessionResults.compactMap { result -> String? in
            guard let error = result.error else { return nil }
            return "session \(result.session): \(error)"
        }
        if options.device == .both && sessionResults.count == 2 {
            let overlap = zip(sessionResults[0].windows, sessionResults[1].windows).map {
                $0.overlapSeconds(with: $1)
            }
            overlapSeconds = overlap
            if overlap.count != cycles || overlap.contains(0) {
                failures.append("Expected simultaneous RTL-SDR and Pluto samples in every cycle")
            }
        } else {
            overlapSeconds = nil
        }
        if timedOut {
            failures.append("timeout after \(options.timeoutSeconds) seconds")
        } else {
            for result in sessionResults where result.error == nil && result.cyclesCompleted < options.cycles {
                failures.append("session \(result.session) completed \(result.cyclesCompleted)/\(options.cycles) cycles")
            }
        }
        errors = failures
        ok = failures.isEmpty
    }
}

private struct StressRun: Sendable {
    let options: StressOptions

    func run() async -> Summary {
        let started = ContinuousClock.now
        let deadline = started.advanced(by: .seconds(options.timeoutSeconds))
        var results = [SessionResult]()
        var timedOut = false

        let manager = FixtureDeviceRepository(discoverPhysicalDevices: options.device != .simulator)
        let targets: [DeviceDescriptor]
        do {
            let devices = try await manager.discover()
            targets = try (0..<options.sessions).map { session in
                options.device == .simulator ? .simulator : try options.forSession(session).selectReceiver(in: devices)
            }
        } catch {
            let failed = SessionResult(session: 0, frequencyHz: options.frequencyHz,
                                       sampleRateHz: options.sampleRateHz, error: error.localizedDescription)
            return Summary(options: options, sessionResults: [failed], timedOut: false,
                           wallSeconds: Self.seconds(started.duration(to: .now)))
        }

        await withTaskGroup(of: Event.self) { group in
            for session in 0..<options.sessions {
                group.addTask {
                    .session(await Self.runSession(session: session, options: options.forSession(session),
                                                   descriptor: targets[session], manager: manager, deadline: deadline))
                }
            }
            group.addTask {
                do {
                    try await Task.sleep(until: deadline, tolerance: .milliseconds(1), clock: .continuous)
                    return .timeout
                } catch {
                    return .cancelled
                }
            }

            var finishedSessions = 0
            for await event in group {
                switch event {
                case let .session(result):
                    results.append(result)
                    finishedSessions += 1
                    if result.error != nil { group.cancelAll() }
                case .timeout:
                    timedOut = true
                    group.cancelAll()
                case .cancelled:
                    break
                }
                if finishedSessions == options.sessions { group.cancelAll() }
            }
        }

        let wallSeconds = Self.seconds(started.duration(to: ContinuousClock.now))
        return Summary(
            options: options,
            sessionResults: results.sorted { $0.session < $1.session },
            timedOut: timedOut,
            wallSeconds: wallSeconds
        )
    }

    private enum Event: Sendable {
        case session(SessionResult)
        case timeout
        case cancelled
    }

    private static func runSession(session: Int, options: StressOptions, descriptor: DeviceDescriptor,
                                   manager: FixtureDeviceRepository, deadline: ContinuousClock.Instant) async -> SessionResult {
        let recorder = IQRecorder(directoryURL: options.recordDirectoryURL)
        var result = SessionResult(session: session, frequencyHz: options.frequencyHz,
                                   sampleRateHz: options.sampleRateHz)
        if options.slices == 2 {
            result.sliceMetrics = options.sliceConfigurations.map(SliceMetrics.init)
        }
        do {
            let device = try await manager.open(descriptor)
            result.deviceID = device.descriptor.id
            for cycle in 1...options.cycles {
                if Task.isCancelled { break }
                let outcome = await runCycle(
                    cycle: cycle,
                    options: options,
                    deadline: deadline,
                    device: device,
                    recorder: recorder
                )
                result.add(outcome)
                if outcome.error != nil { break }
            }
            await device.stop()
        } catch {
            result.error = error.localizedDescription
        }
        if !result.sliceMetrics.isEmpty {
            result.bankProcessing = BankProcessingSummary(milliseconds: result.bankProcessingMilliseconds)
            result.sliceResults = result.sliceMetrics.map { $0.result(session: session) }
        }
        return result
    }

    private static func runCycle(
        cycle: Int,
        options: StressOptions,
        deadline: ContinuousClock.Instant,
        device: any SDRDevice,
        recorder: IQRecorder
    ) async -> CycleResult {
        var result = CycleResult()
        if options.slices == 2 {
            result.sliceMetrics = options.sliceConfigurations.map(SliceMetrics.init)
        }
        var recordingURL: URL?
        var stopper: Task<Void, Never>?
        let configuration = options.configuration
        let analyzer = SpectrumAnalyzer(fftSize: options.fftSize)
        let started = ContinuousClock.now

        do {
            try Task.checkCancellation()
            try await device.start(configuration: configuration)
            guard let readback = await device.readback(),
                  options.matchesReadback(frequencyHz: readback.frequencyHz, rateHz: readback.sampleRateHz) else {
                throw StressError("receiver restart/readback failed")
            }
            result.readbackRateHz = readback.sampleRateHz
            if options.recordDirectoryURL != nil {
                recordingURL = try await recorder.start(
                    deviceID: device.descriptor.id,
                    configuration: configuration
                )
            }
            let bank: VFODemodulatorBank?
            if options.slices == 2 {
                bank = VFODemodulatorBank(try options.makeVFOSet())
            } else {
                bank = nil
            }

            let remaining = ContinuousClock.now.duration(to: deadline)
            let cycleLimit = min(.seconds(options.seconds), max(.zero, remaining))
            stopper = Task {
                if cycleLimit > .zero {
                    try? await Task.sleep(for: cycleLimit, tolerance: .milliseconds(1))
                }
                await device.stop()
            }

            var continuity = IQContinuity(expectedFirstIndex: 0)
            for await buffer in device.samples() {
                try Task.checkCancellation()
                guard buffer.firstSampleIndex != nil else {
                    throw StressError("received an unindexed I/Q buffer")
                }
                guard buffer.samples.count.isMultiple(of: 2), buffer.count > 0 else {
                    throw StressError("received an empty or unpaired I/Q buffer")
                }
                guard buffer.sampleRate == configuration.sampleRate,
                      buffer.centerFrequency == configuration.centerFrequency else {
                    throw StressError("I/Q buffer configuration changed during a cycle")
                }
                continuity.observe(buffer)
                result.window.observe(buffer.count, at: .now)
                result.droppedSamples = continuity.droppedSamples
                result.discontinuities = continuity.discontinuities
                _ = analyzer.process(buffer)
                if let bank {
                    let bankStarted = ContinuousClock.now
                    let bankResult = bank.process(buffer)
                    result.bankProcessingMilliseconds.append(
                        seconds(bankStarted.duration(to: ContinuousClock.now)) * 1_000
                    )
                    for index in result.sliceMetrics.indices {
                        let id = result.sliceMetrics[index].id
                        guard let output = bankResult.output(for: id) else {
                            throw StressError("VFO bank omitted slice \(id)")
                        }
                        result.sliceMetrics[index].observe(output)
                    }
                }
                result.frames += 1
                result.samples += buffer.count
                if recordingURL != nil {
                    try await recorder.append(buffer)
                    result.recordedSamples += buffer.count
                }
            }
            if let error = await device.lastError {
                throw StressError(error.localizedDescription)
            }
            stopper?.cancel()
            await stopper?.value
            stopper = nil
            await device.stop()
            let stoppedReadback = await device.readback()
            guard stoppedReadback == nil else { throw StressError("receiver remained active after stop") }
            try Task.checkCancellation()
            guard result.samples > 0 else { throw StressError("receiver produced no samples") }
            guard seconds(started.duration(to: ContinuousClock.now)) + 0.05 >= seconds(cycleLimit) else {
                throw StressError("indexed stream ended before the cycle deadline")
            }

            if let recordingURL {
                let metadata = try await recorder.stop()
                result.recordings += 1
                try await validateRecording(
                    recordingURL,
                    metadata: metadata,
                    expectedSamples: result.samples,
                    expectedDeviceID: device.descriptor.id,
                    continuity: continuity,
                    configuration: configuration
                )
                result.verifiedRecordings += 1
            }

            guard continuity.discontinuities == 0, continuity.droppedSamples == 0 else {
                throw StressError(
                    "\(continuity.discontinuities) discontinuities, \(continuity.droppedSamples) dropped samples"
                )
            }
            if options.device != .simulator, options.seconds >= 2,
               (result.window.samplesPerSecond ?? 0) < 0.95 * configuration.sampleRate {
                throw StressError("Processing pace below 95% of nominal rate")
            }
        } catch {
            stopper?.cancel()
            await device.stop()
            await stopper?.value
            await recorder.cancel()
            result.error = "cycle \(cycle): \(error.localizedDescription)"
        }
        return result
    }

    private static func validateRecording(
        _ url: URL,
        metadata: IQRecordingMetadata,
        expectedSamples: Int,
        expectedDeviceID: String,
        continuity: IQContinuity,
        configuration: ReceiverConfiguration
    ) async throws {
        let reopened = try IQRecorder.loadMetadata(from: url)
        guard reopened == metadata,
              reopened.frameCount == expectedSamples,
              reopened.sampleRate == configuration.sampleRate,
              reopened.centerFrequency == configuration.centerFrequency,
              reopened.deviceID == expectedDeviceID,
              reopened.configurationAtStart == configuration,
              reopened.discontinuities == continuity.discontinuities,
              reopened.droppedSamples == continuity.droppedSamples,
              reopened.gapOffsets?.count == reopened.discontinuities,
              reopened.sha256 != nil else {
            throw StressError("recording metadata does not match the observed stream")
        }

        let playback = try IQPlaybackSource(
            dataFileURL: url,
            chunkFrameCount: 65_536,
            rateMultiplier: .greatestFiniteMagnitude
        )
        do {
            try await playback.play()
            var count = 0
            var playbackContinuity = IQContinuity(expectedFirstIndex: 0)
            while let buffer = try await playback.next() {
                playbackContinuity.observe(buffer)
                count += buffer.count
            }
            await playback.cancel()
            guard count == expectedSamples,
                  playbackContinuity.discontinuities == continuity.discontinuities,
                  playbackContinuity.droppedSamples == continuity.droppedSamples else {
                throw StressError("reopened recording does not match the observed stream")
            }
        } catch {
            await playback.cancel()
            throw error
        }
    }

    private static func seconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
