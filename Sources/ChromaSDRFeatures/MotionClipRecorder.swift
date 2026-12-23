import ChromaSDRCore
import Foundation

public enum MotionPhase: String, Sendable, Equatable {
    case idle, attack, active, hang, cooldown
}

public struct SpectrumMotionConfiguration: Sendable, Equatable {
    public let thresholdDB: Double
    public let hysteresisDB: Double
    public let attackFrameCount: Int
    public let hangFrameCount: Int
    public let cooldownFrameCount: Int
    public let noiseFloorAdaptation: Double
    public let noiseFloorMultiplier: Double
    public let initialNoiseFloorDB: Double

    public init(
        thresholdDB: Double = 6,
        hysteresisDB: Double = 2,
        attackFrameCount: Int = 1,
        hangFrameCount: Int = 2,
        cooldownFrameCount: Int = 2,
        noiseFloorAdaptation: Double = 0.05,
        noiseFloorMultiplier: Double = 2,
        initialNoiseFloorDB: Double = 1
    ) {
        self.thresholdDB = thresholdDB
        self.hysteresisDB = hysteresisDB
        self.attackFrameCount = attackFrameCount
        self.hangFrameCount = hangFrameCount
        self.cooldownFrameCount = cooldownFrameCount
        self.noiseFloorAdaptation = noiseFloorAdaptation
        self.noiseFloorMultiplier = noiseFloorMultiplier
        self.initialNoiseFloorDB = initialNoiseFloorDB
    }

    public func validated() throws -> Self {
        guard thresholdDB.isFinite, thresholdDB > 0,
              hysteresisDB.isFinite, hysteresisDB >= 0, hysteresisDB < thresholdDB,
              attackFrameCount >= 1, hangFrameCount >= 0, cooldownFrameCount >= 0,
              noiseFloorAdaptation.isFinite, noiseFloorAdaptation > 0, noiseFloorAdaptation <= 1,
              noiseFloorMultiplier.isFinite, noiseFloorMultiplier >= 1,
              initialNoiseFloorDB.isFinite, initialNoiseFloorDB >= 0 else {
            throw SDRError.invalidConfiguration("Invalid spectrum motion detector settings.")
        }
        return self
    }
}

public struct MotionDetection: Sendable, Equatable {
    public let scoreDB: Double
    public let noiseFloorDB: Double
    public let commonOffsetDB: Double
    public let peakDeltaDB: Double
    public let peakBinIndex: Int?
    public let phase: MotionPhase
    public let didTrigger: Bool
    public let didStop: Bool
    public let gridChanged: Bool

    public var isActive: Bool { phase == .active || phase == .hang }
}

private struct MotionSpectrumGrid: Equatable, Sendable {
    let centerFrequencyHz: Double
    let sampleRateHz: Double
    let resolutionBandwidthHz: Double
    let binCount: Int
}

private struct MotionSpectrumHistory: Sendable {
    struct Score {
        let scoreDB: Double
        let noiseFloorDB: Double
        let commonOffsetDB: Double
        let peakDeltaDB: Double
        let peakBinIndex: Int?
    }

    private var previousDBFS: [Float] = []
    private var deltasDB: [Double] = []
    private var noiseFloorsDB: [Double] = []

    mutating func measure(_ spectrum: SpectrumSlice, configuration: SpectrumMotionConfiguration) -> Score {
        // A single tapered FFT bin can fade to nearly zero in stationary noise.
        // Overlap the peak windows so one-bin carrier shifts are still visible.
        // Limit each window to eight bins or 1/16 of a coarse spectrum.
        let width = min(8, max(1, spectrum.binsDBFS.count / 16))
        let windows = spectrum.binsDBFS.count - width + 1
        if previousDBFS.isEmpty {
            previousDBFS = spectrum.binsDBFS
            deltasDB = [Double](repeating: 0, count: windows)
            noiseFloorsDB = [Double](repeating: configuration.initialNoiseFloorDB, count: windows)
            return Score(scoreDB: 0, noiseFloorDB: configuration.initialNoiseFloorDB,
                         commonOffsetDB: 0, peakDeltaDB: 0, peakBinIndex: nil)
        }

        var currentPeak = -1
        var previousPeak = -1
        var deltaSumDB = 0.0
        for index in deltasDB.indices {
            currentPeak = Self.peak(in: spectrum.binsDBFS, at: index, width: width, prior: currentPeak)
            previousPeak = Self.peak(in: previousDBFS, at: index, width: width, prior: previousPeak)
            let deltaDB = Double(spectrum.binsDBFS[currentPeak]) - Double(previousDBFS[previousPeak])
            deltasDB[index] = deltaDB
            deltaSumDB += deltaDB
        }
        let commonOffsetDB = deltaSumDB / Double(windows)

        var peakDeltaDB = 0.0
        var peakWindow = 0
        var totalChangeDB = 0.0
        for index in deltasDB.indices {
            let deltaDB = abs(deltasDB[index] - commonOffsetDB)
            totalChangeDB += deltaDB
            if deltaDB > peakDeltaDB {
                peakDeltaDB = deltaDB
                peakWindow = index
            }
        }
        let rising = deltasDB[peakWindow] >= commonOffsetDB
        let peakBinIndex = Self.peak(in: rising ? spectrum.binsDBFS : previousDBFS, at: peakWindow, width: width)
        previousDBFS.replaceSubrange(previousDBFS.indices, with: spectrum.binsDBFS)

        // A single outlier and its balancing residual contribute twice its
        // magnitude. Estimate the remaining background and allow for larger
        // noise peaks as the number of independent frequency regions grows.
        let backgroundDB = max(0, totalChangeDB - 2 * peakDeltaDB) / Double(windows)
        let noisePeakDB = backgroundDB * log(Double(windows) / Double(width))
        var peakExcessDB = -Double.infinity
        var noiseFloorAtScoreDB = configuration.initialNoiseFloorDB
        for index in deltasDB.indices {
            let deltaDB = abs(deltasDB[index] - commonOffsetDB)
            let floorDB = noiseFloorsDB[index]
            let excessDB = deltaDB - max(noisePeakDB, floorDB * configuration.noiseFloorMultiplier)
            if excessDB > peakExcessDB {
                peakExcessDB = excessDB
                noiseFloorAtScoreDB = floorDB
            }
            noiseFloorsDB[index] += configuration.noiseFloorAdaptation * (deltaDB - floorDB)
        }

        let scoreDB = max(0, peakExcessDB)
        return Score(scoreDB: scoreDB, noiseFloorDB: noiseFloorAtScoreDB, commonOffsetDB: commonOffsetDB,
                     peakDeltaDB: peakDeltaDB, peakBinIndex: peakBinIndex)
    }

    private static func peak(in bins: [Float], at first: Int, width: Int, prior: Int = -1) -> Int {
        if prior >= first {
            let last = first + width - 1
            return bins[last] > bins[prior] ? last : prior
        }
        var best = first
        for index in (first + 1)..<(first + width) where bins[index] > bins[best] {
            best = index
        }
        return best
    }
}

/// Scores changes in local spectral peaks against both current and historical variation.
public struct SpectrumMotionDetector: Sendable {
    private let configuration: SpectrumMotionConfiguration
    private var grid: MotionSpectrumGrid?
    private var blockHistory = MotionSpectrumHistory()
    private var interiorHistory = MotionSpectrumHistory()
    private var attackCount = 0
    private var hangCount = 0
    private var cooldownRemaining = 0
    public private(set) var phase: MotionPhase = .idle
    public private(set) var lastDetection: MotionDetection?

    public init(configuration: SpectrumMotionConfiguration = .init()) throws {
        self.configuration = try configuration.validated()
    }

    public mutating func reset() {
        grid = nil
        blockHistory = MotionSpectrumHistory()
        interiorHistory = MotionSpectrumHistory()
        attackCount = 0
        hangCount = 0
        cooldownRemaining = 0
        phase = .idle
        lastDetection = nil
    }

    public mutating func process(
        magnitudesDBFS: [Float],
        centerFrequencyHz: Double,
        sampleRateHz: Double,
        resolutionBandwidthHz: Double
    ) throws -> MotionDetection {
        try process(SpectrumSlice(
            binsDBFS: magnitudesDBFS,
            centerFrequency: centerFrequencyHz,
            sampleRate: sampleRateHz,
            resolutionBandwidthHz: resolutionBandwidthHz
        ))
    }

    public mutating func process(_ spectrum: SpectrumSlice) throws -> MotionDetection {
        try process(spectrum, interior: nil)
    }

    fileprivate mutating func process(_ spectrum: SpectrumSlice, interior: SpectrumSlice?) throws -> MotionDetection {
        let nextGrid = try Self.grid(for: spectrum)
        if let interior, try Self.grid(for: interior) != nextGrid {
            throw SDRError.invalidConfiguration("Motion spectra must share a frequency grid.")
        }
        let gridChanged = grid != nil && grid != nextGrid
        if gridChanged { reset() }
        grid = nextGrid

        // Compare each view to its own history. Only the stronger change
        // advances attack, hang and cooldown for this input block.
        var score = blockHistory.measure(spectrum, configuration: configuration)
        if let interior {
            let candidate = interiorHistory.measure(interior, configuration: configuration)
            if candidate.scoreDB > score.scoreDB { score = candidate }
        } else {
            interiorHistory = MotionSpectrumHistory()
        }
        let transition = advance(scoreDB: score.scoreDB)
        let detection = MotionDetection(
            scoreDB: score.scoreDB,
            noiseFloorDB: score.noiseFloorDB,
            commonOffsetDB: score.commonOffsetDB,
            peakDeltaDB: score.peakDeltaDB,
            peakBinIndex: score.peakBinIndex,
            phase: phase,
            didTrigger: transition.didTrigger,
            didStop: transition.didStop,
            gridChanged: gridChanged
        )
        lastDetection = detection
        return detection
    }

    private mutating func advance(scoreDB: Double) -> (didTrigger: Bool, didStop: Bool) {
        if phase == .cooldown {
            cooldownRemaining -= 1
            if cooldownRemaining > 0 { return (false, false) }
            phase = .idle
        }

        let releaseDB = configuration.thresholdDB - configuration.hysteresisDB
        switch phase {
        case .idle, .attack:
            guard scoreDB >= configuration.thresholdDB else {
                attackCount = 0
                phase = .idle
                return (false, false)
            }
            if attackCount < configuration.attackFrameCount { attackCount += 1 }
            if attackCount >= configuration.attackFrameCount {
                attackCount = 0
                phase = .active
                return (true, false)
            }
            phase = .attack
        case .active, .hang:
            guard scoreDB < releaseDB else {
                hangCount = 0
                phase = .active
                return (false, false)
            }
            hangCount += 1
            phase = .hang
            if hangCount >= max(1, configuration.hangFrameCount) {
                hangCount = 0
                cooldownRemaining = configuration.cooldownFrameCount
                phase = cooldownRemaining > 0 ? .cooldown : .idle
                return (false, true)
            }
        case .cooldown:
            break
        }
        return (false, false)
    }

    fileprivate static func grid(for spectrum: SpectrumSlice) throws -> MotionSpectrumGrid {
        guard (1...32_768).contains(spectrum.binsDBFS.count),
              spectrum.binsDBFS.allSatisfy({ $0.isFinite }),
              spectrum.centerFrequency.isFinite, spectrum.centerFrequency > 0,
              spectrum.sampleRate.isFinite, spectrum.sampleRate > 0,
              spectrum.resolutionBandwidthHz.isFinite, spectrum.resolutionBandwidthHz > 0 else {
            throw SDRError.invalidConfiguration("Invalid spectrum frame for motion detection.")
        }
        return MotionSpectrumGrid(
            centerFrequencyHz: spectrum.centerFrequency,
            sampleRateHz: spectrum.sampleRate,
            resolutionBandwidthHz: spectrum.resolutionBandwidthHz,
            binCount: spectrum.binsDBFS.count
        )
    }
}

public struct MotionClipRecorderConfiguration: Sendable, Equatable {
    public let motion: SpectrumMotionConfiguration
    public let preRollSeconds: Double
    public let postRollSeconds: Double
    /// Total clip duration, including pre-roll and the triggering frame.
    public let maximumDurationSeconds: Double
    /// Lifetime emission budget; `reset()` starts a new budget.
    public let maximumClipCount: Int
    /// Float sample storage only; pair with a buffer-count limit to bound metadata.
    public let maximumBufferedBytes: Int
    public let maximumBufferedBufferCount: Int

    public init(
        motion: SpectrumMotionConfiguration = .init(),
        preRollSeconds: Double = 0.1,
        postRollSeconds: Double = 0.5,
        maximumDurationSeconds: Double = 5,
        maximumClipCount: Int = 4,
        maximumBufferedBytes: Int = 128 * 1_024 * 1_024,
        maximumBufferedBufferCount: Int = 4_096
    ) {
        self.motion = motion
        self.preRollSeconds = preRollSeconds
        self.postRollSeconds = postRollSeconds
        self.maximumDurationSeconds = maximumDurationSeconds
        self.maximumClipCount = maximumClipCount
        self.maximumBufferedBytes = maximumBufferedBytes
        self.maximumBufferedBufferCount = maximumBufferedBufferCount
    }

    public func validated() throws -> Self {
        _ = try motion.validated()
        guard preRollSeconds.isFinite, preRollSeconds >= 0,
              postRollSeconds.isFinite, postRollSeconds >= 0,
              maximumDurationSeconds.isFinite, maximumDurationSeconds > preRollSeconds,
              maximumClipCount >= 1, maximumBufferedBytes >= 64,
              maximumBufferedBufferCount >= 2 else {
            throw SDRError.invalidConfiguration("Invalid motion clip recorder limits.")
        }
        return self
    }
}

/// Retains raw I/Q by value and emits contiguous clips without per-sample copying.
/// The byte budget counts Float sample storage; the buffer-count limit bounds metadata.
public struct MotionClipRecorder: Sendable {
    public enum EndReason: String, Sendable, Equatable {
        case postRoll, durationLimit, memoryLimit, bufferLimit
    }

    public struct Clip: Sendable, Equatable {
        public let buffers: [IQBuffer]
        public let triggerScoreDB: Double
        public let endReason: EndReason
        public let centerFrequencyHz: Double
        public let sampleRateHz: Double
        public let firstSampleIndex: UInt64?
        public let sampleCount: Int
        public let byteCount: Int

        public var durationSeconds: Double { Double(sampleCount) / sampleRateHz }
        public var lastSampleIndex: UInt64? {
            firstSampleIndex.map { $0 &+ UInt64(sampleCount - 1) }
        }
    }

    public struct Snapshot: Sendable, Equatable {
        public let phase: MotionPhase
        public let isRecording: Bool
        public let preRollSamples: Int
        public let activeSamples: Int
        public let bufferedBytes: Int
        public let completedClipCount: Int
        public let isExhausted: Bool
        public let streamResetCount: Int
    }

    private struct ActiveClip {
        var buffers: [IQBuffer] = []
        var sampleCount = 0
        var byteCount = 0
        var postRollRemaining = 0
        let triggerScoreDB: Double
        let centerFrequencyHz: Double
        let sampleRateHz: Double
    }

    public let configuration: MotionClipRecorderConfiguration
    private var detector: SpectrumMotionDetector
    private var continuity = IQContinuity()
    private var lastGrid: MotionSpectrumGrid?
    private var preRoll: [IQBuffer] = []
    private var preRollSamples = 0
    private var preRollBytes = 0
    private var active: ActiveClip?
    public private(set) var completedClipCount = 0
    private var exhausted = false
    private var streamResetCount = 0

    public init(configuration: MotionClipRecorderConfiguration = .init()) throws {
        self.configuration = try configuration.validated()
        detector = try SpectrumMotionDetector(configuration: configuration.motion)
    }

    public var isExhausted: Bool { exhausted }

    public var snapshot: Snapshot {
        Snapshot(
            phase: detector.phase,
            isRecording: active != nil,
            preRollSamples: preRollSamples,
            activeSamples: active?.sampleCount ?? 0,
            bufferedBytes: preRollBytes + (active?.byteCount ?? 0),
            completedClipCount: completedClipCount,
            isExhausted: exhausted,
            streamResetCount: streamResetCount
        )
    }

    public mutating func reset() {
        detector.reset()
        continuity = IQContinuity()
        lastGrid = nil
        clearPreRoll()
        active = nil
        completedClipCount = 0
        exhausted = false
        streamResetCount = 0
    }

    /// Returns one clip when post-roll or a configured bound completes it.
    public mutating func ingest(_ buffer: IQBuffer, spectrum: SpectrumSlice) throws -> Clip? {
        guard !exhausted else { return nil }
        return try ingest(buffer, grid: SpectrumMotionDetector.grid(for: spectrum)) { _ in (spectrum, nil) }
    }

    /// The analyzer belongs to this recording stream. Corrected samples drive
    /// detection while the original buffers supply the complete, unmodified clip.
    package mutating func ingest(
        _ buffer: IQBuffer, corrected: IQBuffer, analyzer: SpectrumAnalyzer
    ) throws -> Clip? {
        guard !exhausted else { return nil }
        guard corrected.samples.count == buffer.samples.count else {
            throw SDRError.invalidConfiguration("Motion clip input lengths do not match.")
        }
        let grid = MotionSpectrumGrid(
            centerFrequencyHz: corrected.centerFrequency,
            sampleRateHz: corrected.sampleRate,
            resolutionBandwidthHz: analyzer.resolutionBandwidthHz(sampleRate: corrected.sampleRate),
            binCount: analyzer.fftSize
        )
        return try ingest(buffer, grid: grid) { reset in
            if reset { analyzer.reset() }
            return analyzer.processBlockPeak(corrected)
        }
    }

    private mutating func ingest(
        _ buffer: IQBuffer, grid: MotionSpectrumGrid,
        measure: (Bool) -> (peak: SpectrumSlice, interior: SpectrumSlice?)?
    ) throws -> Clip? {
        try validate(buffer, grid: grid)
        let preRollLimit = try Self.sampleCount(configuration.preRollSeconds, sampleRateHz: buffer.sampleRate)
        let postRollLimit = try Self.sampleCount(configuration.postRollSeconds, sampleRateHz: buffer.sampleRate)
        let durationLimit = try Self.sampleCount(configuration.maximumDurationSeconds, sampleRateHz: buffer.sampleRate)
        guard durationLimit > preRollLimit,
              preRollLimit < configuration.maximumBufferedBytes / 8 else {
            throw SDRError.invalidConfiguration("Motion clip limits cannot hold pre-roll and a trigger sample.")
        }

        let gap = continuity.observe(buffer)
        if gap || (lastGrid != nil && lastGrid != grid) {
            resetStreamState()
            _ = continuity.observe(buffer)
        }
        // Even before a full FFT is available, keep raw pre/post-roll sample-accurate.
        let spectrum = measure(lastGrid == nil)
        lastGrid = grid
        let detection = try spectrum.map { try detector.process($0.peak, interior: $0.interior) }

        if active != nil {
            return appendToActive(buffer, detection: detection, postRollLimit: postRollLimit, durationLimit: durationLimit)
        }
        if let detection, detection.didTrigger {
            return beginClip(buffer, detection: detection, postRollLimit: postRollLimit, durationLimit: durationLimit)
        }
        appendToPreRoll(buffer, sampleLimit: preRollLimit)
        return nil
    }

    private mutating func beginClip(
        _ buffer: IQBuffer,
        detection: MotionDetection,
        postRollLimit: Int,
        durationLimit: Int
    ) -> Clip? {
        var clip = ActiveClip(
            triggerScoreDB: detection.scoreDB,
            centerFrequencyHz: buffer.centerFrequency,
            sampleRateHz: buffer.sampleRate
        )
        clip.buffers = preRoll
        clip.sampleCount = preRollSamples
        clip.byteCount = preRollBytes
        clearPreRoll()
        active = clip
        return appendToActive(buffer, detection: detection, postRollLimit: postRollLimit, durationLimit: durationLimit)
    }

    private mutating func appendToActive(
        _ buffer: IQBuffer,
        detection: MotionDetection?,
        postRollLimit: Int,
        durationLimit: Int
    ) -> Clip? {
        guard var clip = active else { return nil }
        active = nil
        guard clip.buffers.count < configuration.maximumBufferedBufferCount else {
            return finish(clip, reason: .bufferLimit)
        }

        // Renewed motion keeps the current clip open through the next release.
        if detection?.didTrigger == true { clip.postRollRemaining = 0 }
        let didStop = detection?.didStop == true
        let requested: Int
        if didStop {
            requested = buffer.count
        } else if clip.postRollRemaining > 0 {
            requested = min(buffer.count, clip.postRollRemaining)
        } else {
            requested = buffer.count
        }
        let durationRemaining = durationLimit - clip.sampleCount
        let bytesRemaining = configuration.maximumBufferedBytes - clip.byteCount
        let allowed = min(requested, durationRemaining, bytesRemaining / 8)
        guard allowed > 0 else {
            let reason: EndReason = durationRemaining <= 0 ? .durationLimit : .memoryLimit
            return finish(clip, reason: reason)
        }

        clip.buffers.append(Self.slice(buffer, start: 0, count: allowed))
        clip.sampleCount += allowed
        clip.byteCount += allowed * 8
        var reason: EndReason?
        if !didStop && clip.postRollRemaining > 0 {
            clip.postRollRemaining -= allowed
            if clip.postRollRemaining == 0 { reason = .postRoll }
        }

        if allowed < requested {
            reason = durationRemaining <= bytesRemaining / 8 ? .durationLimit : .memoryLimit
        } else if didStop {
            clip.postRollRemaining = postRollLimit
            if clip.postRollRemaining == 0 { reason = .postRoll }
        }
        if reason == nil {
            if clip.sampleCount >= durationLimit {
                reason = .durationLimit
            } else if clip.byteCount >= configuration.maximumBufferedBytes {
                reason = .memoryLimit
            } else if clip.buffers.count >= configuration.maximumBufferedBufferCount && clip.postRollRemaining > 0 {
                reason = .bufferLimit
            }
        }

        active = clip
        guard let reason else { return nil }
        return finish(clip, reason: reason)
    }

    private mutating func finish(_ clip: ActiveClip, reason: EndReason) -> Clip {
        active = nil
        completedClipCount += 1
        let restartedDuringPostRoll = detector.phase == .active || detector.phase == .hang || detector.phase == .attack
        if reason != .postRoll || restartedDuringPostRoll { detector.reset() }
        if completedClipCount >= configuration.maximumClipCount {
            exhausted = true
            clearPreRoll()
            detector.reset()
        }
        return Clip(
            buffers: clip.buffers,
            triggerScoreDB: clip.triggerScoreDB,
            endReason: reason,
            centerFrequencyHz: clip.centerFrequencyHz,
            sampleRateHz: clip.sampleRateHz,
            firstSampleIndex: clip.buffers.first?.firstSampleIndex,
            sampleCount: clip.sampleCount,
            byteCount: clip.byteCount
        )
    }

    private mutating func appendToPreRoll(_ buffer: IQBuffer, sampleLimit: Int) {
        guard sampleLimit > 0 else { return }
        preRoll.append(buffer)
        preRollSamples += buffer.count
        preRollBytes += Self.byteCount(buffer)
        while preRollSamples > sampleLimit {
            let excess = preRollSamples - sampleLimit
            let first = preRoll[0]
            if excess >= first.count {
                preRoll.removeFirst()
                preRollSamples -= first.count
                preRollBytes -= Self.byteCount(first)
            } else {
                let suffix = Self.slice(first, start: excess, count: first.count - excess)
                preRollBytes += Self.byteCount(suffix) - Self.byteCount(first)
                preRollSamples -= excess
                preRoll[0] = suffix
            }
        }
        let bufferLimit = configuration.maximumBufferedBufferCount - 1
        while preRoll.count > bufferLimit {
            let first = preRoll.removeFirst()
            preRollSamples -= first.count
            preRollBytes -= Self.byteCount(first)
        }
    }

    private mutating func clearPreRoll() {
        preRoll.removeAll(keepingCapacity: true)
        preRollSamples = 0
        preRollBytes = 0
    }

    mutating func resetStreamState() {
        detector.reset()
        continuity = IQContinuity()
        lastGrid = nil
        clearPreRoll()
        active = nil
        streamResetCount += 1
    }

    private func validate(_ buffer: IQBuffer, grid: MotionSpectrumGrid) throws {
        guard buffer.sampleRate.isFinite, (1...30_720_000).contains(buffer.sampleRate),
              buffer.centerFrequency.isFinite, buffer.centerFrequency > 0,
              (1...65_536).contains(buffer.count), buffer.samples.count.isMultiple(of: 2),
              grid.resolutionBandwidthHz.isFinite, grid.resolutionBandwidthHz > 0,
              grid.centerFrequencyHz == buffer.centerFrequency,
              grid.sampleRateHz == buffer.sampleRate else {
            throw SDRError.invalidConfiguration("Motion clip I/Q and spectrum grids do not match.")
        }
    }

    private static func sampleCount(_ seconds: Double, sampleRateHz: Double) throws -> Int {
        let count = (seconds * sampleRateHz).rounded(.up)
        guard count.isFinite, count >= 0, count <= Double(Int.max / 8) else {
            throw SDRError.invalidConfiguration("Motion clip duration is too large.")
        }
        return Int(count)
    }

    private static func byteCount(_ buffer: IQBuffer) -> Int {
        buffer.samples.count * MemoryLayout<Float>.stride
    }

    /// Boundary splitting is one bulk array copy; steady-state retention is copy-on-write.
    private static func slice(_ buffer: IQBuffer, start: Int, count: Int) -> IQBuffer {
        guard start > 0 || count < buffer.count else { return buffer }
        let range = (start * 2)..<((start + count) * 2)
        return IQBuffer(
            samples: Array(buffer.samples[range]),
            sampleRate: buffer.sampleRate,
            centerFrequency: buffer.centerFrequency,
            firstSampleIndex: buffer.firstSampleIndex.map { $0 &+ UInt64(start) },
            discontinuity: start == 0 ? buffer.discontinuity : false
        )
    }
}
