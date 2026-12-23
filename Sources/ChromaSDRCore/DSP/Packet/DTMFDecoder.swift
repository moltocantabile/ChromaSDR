import Foundation

public struct DTMFConfiguration: Sendable, Equatable {
    /// Linear mean-square power required in the detector window.
    public var minimumWindowPower: Double
    /// Coherent power divided by total window power for each selected tone.
    public var tonePowerThreshold: Double
    /// Maximum non-selected tone power divided by the selected tone power.
    public var secondToneRatio: Double
    public var maximumTwistDB: Double
    public var minimumToneSeconds: Double
    public var minimumGapSeconds: Double
    public var maximumSequenceDigits: Int

    public init(
        minimumWindowPower: Double = 1e-4,
        tonePowerThreshold: Double = 0.025,
        secondToneRatio: Double = 0.25,
        maximumTwistDB: Double = 8,
        minimumToneSeconds: Double = 0.04,
        minimumGapSeconds: Double = 0.04,
        maximumSequenceDigits: Int = 32
    ) {
        self.minimumWindowPower = minimumWindowPower
        self.tonePowerThreshold = tonePowerThreshold
        self.secondToneRatio = secondToneRatio
        self.maximumTwistDB = maximumTwistDB
        self.minimumToneSeconds = minimumToneSeconds
        self.minimumGapSeconds = minimumGapSeconds
        self.maximumSequenceDigits = maximumSequenceDigits
    }
}

public enum DTMFConfigurationError: LocalizedError, Sendable {
    case invalidMinimumWindowPower(Double)
    case invalidTonePowerThreshold(Double)
    case invalidSecondToneRatio(Double)
    case invalidMaximumTwist(Double)
    case invalidMinimumToneSeconds(Double)
    case invalidMinimumGapSeconds(Double)
    case invalidSequenceLimit(Int)

    public var errorDescription: String? {
        switch self {
        case let .invalidMinimumWindowPower(power):
            "DTMF minimum window power must be finite and between 1e-12 and 1; got \(power)."
        case let .invalidTonePowerThreshold(threshold):
            "DTMF tone power threshold must be finite and between 0.001 and 0.5; got \(threshold)."
        case let .invalidSecondToneRatio(ratio):
            "DTMF second-tone ratio must be finite and between 0.01 and 1; got \(ratio)."
        case let .invalidMaximumTwist(twist):
            "DTMF maximum twist must be finite and between 0 and 20 dB; got \(twist)."
        case let .invalidMinimumToneSeconds(seconds):
            "DTMF minimum tone duration must be finite and between 0.02 and 0.5 seconds; got \(seconds)."
        case let .invalidMinimumGapSeconds(seconds):
            "DTMF minimum gap duration must be finite and between 0.02 and 0.5 seconds; got \(seconds)."
        case let .invalidSequenceLimit(limit):
            "DTMF sequence limit must be between 1 and 256 digits; got \(limit)."
        }
    }
}

public struct DTMFDigitTiming: Sendable, Equatable {
    public let digit: Character
    /// Zero-based inclusive audio-frame range; stereo pairs count as one frame.
    public let sampleRange: ClosedRange<UInt64>
    public let durationSeconds: Double

    public init(digit: Character, sampleRange: ClosedRange<UInt64>, durationSeconds: Double) {
        self.digit = digit
        self.sampleRange = sampleRange
        self.durationSeconds = durationSeconds
    }
}

public struct DTMFMessage: Sendable, Equatable {
    public let digits: String
    public let sampleRange: ClosedRange<UInt64>
    public let digitTimings: [DTMFDigitTiming]

    public init(digits: String, sampleRange: ClosedRange<UInt64>, digitTimings: [DTMFDigitTiming]) {
        self.digits = digits
        self.sampleRange = sampleRange
        self.digitTimings = digitTimings
    }
}

public struct DTMFStatistics: Sendable, Equatable {
    public var samplesProcessed: UInt64 = 0
    public var windowsProcessed: UInt64 = 0
    public var tonesDetected: UInt64 = 0
    public var digitsDecoded: UInt64 = 0
    public var rejectedShortTones: UInt64 = 0
    public var rejectedShortGaps: UInt64 = 0
    public var suppressedRepeats: UInt64 = 0
    public var messages: UInt64 = 0

    public init() {}
}

/// Serial streaming DTMF receiver for mono or stereo 48 kHz audio. Use one
/// instance per receiver and call it from one DSP queue. `finish` flushes the
/// current sequence without clearing cumulative statistics; `reset` also clears
/// statistics and the audio-frame counter.
public final class DTMFDecoder {
    public static let sampleRateHz = 48_000.0

    public let configuration: DTMFConfiguration
    public private(set) var statistics = DTMFStatistics()

    fileprivate static let rowFrequenciesHz: [Double] = [697, 770, 852, 941]
    fileprivate static let columnFrequenciesHz: [Double] = [1_209, 1_336, 1_477, 1_633]
    private static let symbols = Array("123A456B789C*0#D")
    private static let edgeCorrectionSamples = Double(DTMFDetectorBank.windowSize) * 0.26
    private static let releaseSeconds = 0.006

    private var detector = DTMFDetectorBank()
    private var audioSampleIndex: UInt64 = 0
    private var activeTone: ActiveTone?
    private var blockedSymbolIndex: Int?
    private var lastToneEnd: UInt64?
    private var lastAcceptedSymbolIndex: Int?
    private var sequence: [DTMFDigitTiming] = []

    private struct ActiveTone {
        let symbolIndex: Int
        let startSample: UInt64
        var invalidSinceCenter: Double?
    }

    public init(configuration: DTMFConfiguration = DTMFConfiguration()) throws {
        guard configuration.minimumWindowPower.isFinite,
              (1e-12...1).contains(configuration.minimumWindowPower) else {
            throw DTMFConfigurationError.invalidMinimumWindowPower(configuration.minimumWindowPower)
        }
        guard configuration.tonePowerThreshold.isFinite,
              (0.001...0.5).contains(configuration.tonePowerThreshold) else {
            throw DTMFConfigurationError.invalidTonePowerThreshold(configuration.tonePowerThreshold)
        }
        guard configuration.secondToneRatio.isFinite,
              (0.01...1).contains(configuration.secondToneRatio) else {
            throw DTMFConfigurationError.invalidSecondToneRatio(configuration.secondToneRatio)
        }
        guard configuration.maximumTwistDB.isFinite,
              (0...20).contains(configuration.maximumTwistDB) else {
            throw DTMFConfigurationError.invalidMaximumTwist(configuration.maximumTwistDB)
        }
        guard configuration.minimumToneSeconds.isFinite,
              (0.02...0.5).contains(configuration.minimumToneSeconds) else {
            throw DTMFConfigurationError.invalidMinimumToneSeconds(configuration.minimumToneSeconds)
        }
        guard configuration.minimumGapSeconds.isFinite,
              (0.02...0.5).contains(configuration.minimumGapSeconds) else {
            throw DTMFConfigurationError.invalidMinimumGapSeconds(configuration.minimumGapSeconds)
        }
        guard (1...256).contains(configuration.maximumSequenceDigits) else {
            throw DTMFConfigurationError.invalidSequenceLimit(configuration.maximumSequenceDigits)
        }
        self.configuration = configuration
        sequence.reserveCapacity(configuration.maximumSequenceDigits)
    }

    public func process(_ audio: AudioBuffer, progress: ((Double) -> Void)? = nil) -> [DTMFMessage] {
        guard audio.sampleRate == Self.sampleRateHz,
              audio.samples.count.isMultiple(of: audio.channelLayout.channelCount),
              audio.samples.allSatisfy(\.isFinite) else {
            reset()
            return []
        }
        progress?(0)
        var messages: [DTMFMessage] = []
        let channelCount = audio.channelLayout.channelCount
        let reportStride = max(1, audio.frameCount / 16)
        for frame in 0..<audio.frameCount {
            let offset = frame * channelCount
            var sample = Double(audio.samples[offset])
            if channelCount == 2 { sample = (sample + Double(audio.samples[offset + 1])) / 2 }
            let index = Double(audioSampleIndex)
            audioSampleIndex &+= 1
            if let measurement = detector.process(sample) {
                statistics.windowsProcessed &+= 1
                let center = index - Double(DTMFDetectorBank.windowSize - 1) / 2
                processMeasurement(measurement, center: center, messages: &messages)
            }
            if activeTone == nil, let end = lastToneEnd, !sequence.isEmpty,
               Double(audioSampleIndex) - Double(end) >= messageGapSamples {
                emitSequence(messages: &messages)
            }
            if frame % reportStride == 0 {
                progress?(audio.frameCount == 0 ? 1 : Double(frame) / Double(audio.frameCount))
            }
        }
        statistics.samplesProcessed &+= UInt64(audio.frameCount)
        progress?(1)
        return messages
    }

    /// Flushes an active tone and the pending digit sequence exactly once.
    @discardableResult
    public func finish() -> [DTMFMessage] {
        var messages: [DTMFMessage] = []
        if let tone = activeTone {
            endTone(tone, at: Double(audioSampleIndex), messages: &messages)
        }
        emitSequence(messages: &messages)
        resetTransmission()
        detector = DTMFDetectorBank()
        return messages
    }

    public func reset() {
        detector = DTMFDetectorBank()
        audioSampleIndex = 0
        statistics = DTMFStatistics()
        resetTransmission()
    }

    private var minimumToneSamples: Double {
        configuration.minimumToneSeconds * Self.sampleRateHz
    }

    private var minimumGapSamples: Double {
        configuration.minimumGapSeconds * Self.sampleRateHz
    }

    private var messageGapSamples: Double {
        max(0.25, configuration.minimumGapSeconds * 3) * Self.sampleRateHz
    }

    private func resetTransmission() {
        activeTone = nil
        blockedSymbolIndex = nil
        lastToneEnd = nil
        lastAcceptedSymbolIndex = nil
        sequence.removeAll(keepingCapacity: true)
    }

    private func processMeasurement(
        _ measurement: DTMFDetectorBank.Measurement,
        center: Double,
        messages: inout [DTMFMessage]
    ) {
        let acquired = symbolIndex(for: measurement, releasing: false)
        let retained = symbolIndex(for: measurement, releasing: true)
        if var tone = activeTone {
            if retained == tone.symbolIndex {
                tone.invalidSinceCenter = nil
                activeTone = tone
                blockedSymbolIndex = nil
                return
            }
            if let acquired, acquired != tone.symbolIndex {
                let end = max(Double(tone.startSample + 1), center - Self.edgeCorrectionSamples)
                endTone(tone, at: end, messages: &messages)
                activeTone = nil
                beginTone(
                    acquired,
                    startSample: UInt64(max(0, (center + Self.edgeCorrectionSamples).rounded())),
                    messages: &messages
                )
                return
            }
            if tone.invalidSinceCenter == nil { tone.invalidSinceCenter = center }
            if let invalidSince = tone.invalidSinceCenter,
               center - invalidSince >= Self.releaseSeconds * Self.sampleRateHz {
                endTone(tone, at: invalidSince + Self.edgeCorrectionSamples, messages: &messages)
                activeTone = nil
                blockedSymbolIndex = nil
            } else {
                activeTone = tone
            }
            return
        }

        if let blockedSymbolIndex, retained == blockedSymbolIndex { return }
        blockedSymbolIndex = nil
        guard let acquired else { return }
        beginTone(
            acquired,
            startSample: UInt64(max(0, (center - Self.edgeCorrectionSamples).rounded())),
            messages: &messages
        )
    }

    private func beginTone(
        _ symbolIndex: Int,
        startSample: UInt64,
        messages: inout [DTMFMessage]
    ) {
        if let lastToneEnd {
            let gap = startSample > lastToneEnd ? Double(startSample - lastToneEnd) : 0
            guard gap >= minimumGapSamples else {
                if lastAcceptedSymbolIndex == symbolIndex {
                    statistics.suppressedRepeats += 1
                } else {
                    statistics.rejectedShortGaps += 1
                }
                blockedSymbolIndex = symbolIndex
                return
            }
        }
        activeTone = ActiveTone(symbolIndex: symbolIndex, startSample: startSample)
    }

    private func endTone(
        _ tone: ActiveTone,
        at end: Double,
        messages: inout [DTMFMessage]
    ) {
        let endSample = UInt64(max(0, end.rounded()))
        guard endSample > tone.startSample else { return }
        let durationSamples = Double(endSample - tone.startSample)
        guard durationSamples >= minimumToneSamples else {
            statistics.rejectedShortTones += 1
            return
        }
        let digit = Self.symbols[tone.symbolIndex]
        let timing = DTMFDigitTiming(
            digit: digit,
            sampleRange: tone.startSample...(endSample - 1),
            durationSeconds: durationSamples / Self.sampleRateHz
        )
        sequence.append(timing)
        lastToneEnd = endSample
        lastAcceptedSymbolIndex = tone.symbolIndex
        statistics.tonesDetected += 1
        statistics.digitsDecoded += 1
        if sequence.count >= configuration.maximumSequenceDigits {
            emitSequence(messages: &messages)
        }
    }

    private func emitSequence(messages: inout [DTMFMessage]) {
        guard let first = sequence.first, let last = sequence.last else { return }
        messages.append(DTMFMessage(
            digits: String(sequence.map(\.digit)),
            sampleRange: first.sampleRange.lowerBound...last.sampleRange.upperBound,
            digitTimings: sequence
        ))
        statistics.messages += 1
        sequence.removeAll(keepingCapacity: true)
    }

    private func symbolIndex(
        for measurement: DTMFDetectorBank.Measurement,
        releasing: Bool
    ) -> Int? {
        let energyScale = releasing ? 0.5 : 1.0
        let toneScale = releasing ? 0.55 : 1.0
        // Each quadrature power accounts for one side of a real sine wave.
        // Require the pair to explain half the energy to reject speech harmonics.
        let pairFraction = 2 * (measurement.rowPower + measurement.columnPower)
        guard measurement.windowPower >= configuration.minimumWindowPower * energyScale,
              pairFraction >= (releasing ? 0.35 : 0.50),
              measurement.rowPower >= configuration.tonePowerThreshold * toneScale,
              measurement.columnPower >= configuration.tonePowerThreshold * toneScale,
              measurement.rowSecondRatio <= configuration.secondToneRatio * (releasing ? 1.5 : 1),
              measurement.columnSecondRatio <= configuration.secondToneRatio * (releasing ? 1.5 : 1),
              measurement.twistDB <= configuration.maximumTwistDB + (releasing ? 1.5 : 0),
              measurement.rowFrequencyRatio >= (releasing ? 0.75 : 0.82),
              measurement.columnFrequencyRatio >= (releasing ? 0.75 : 0.82) else {
            return nil
        }
        return measurement.rowIndex * 4 + measurement.columnIndex
    }
}

private struct DTMFDetectorBank {
    static let windowSize = 480
    private static let guardOffsetHz = 24.0

    struct Measurement {
        let windowPower: Double
        let rowPower: Double
        let columnPower: Double
        let rowSecondRatio: Double
        let columnSecondRatio: Double
        let rowFrequencyRatio: Double
        let columnFrequencyRatio: Double
        let twistDB: Double
        let rowIndex: Int
        let columnIndex: Int
    }

    private var correlators: [DTMFQuadratureCorrelator]
    private var powerRing: [Double]
    private var powerSum = 0.0
    private var nextIndex = 0
    private var count = 0
    private var dcPreviousInput = 0.0
    private var dcPreviousOutput = 0.0
    private let dcFeedback = exp(-2 * Double.pi * 20 / DTMFDecoder.sampleRateHz)

    init() {
        var correlators: [DTMFQuadratureCorrelator] = []
        for frequency in DTMFDecoder.rowFrequenciesHz + DTMFDecoder.columnFrequenciesHz {
            correlators.append(DTMFQuadratureCorrelator(frequencyHz: frequency))
            correlators.append(DTMFQuadratureCorrelator(frequencyHz: frequency - Self.guardOffsetHz))
            correlators.append(DTMFQuadratureCorrelator(frequencyHz: frequency + Self.guardOffsetHz))
        }
        self.correlators = correlators
        powerRing = [Double](repeating: 0, count: Self.windowSize)
    }

    mutating func process(_ sample: Double) -> Measurement? {
        let filtered = sample - dcPreviousInput + dcFeedback * dcPreviousOutput
        dcPreviousInput = sample
        dcPreviousOutput = filtered
        let power = filtered * filtered
        powerSum += power - powerRing[nextIndex]
        powerRing[nextIndex] = power
        for index in correlators.indices {
            correlators[index].process(filtered, slot: nextIndex)
        }
        nextIndex += 1
        if nextIndex == Self.windowSize { nextIndex = 0 }
        count = min(count + 1, Self.windowSize)
        guard count == Self.windowSize else { return nil }

        let windowPower = max(powerSum / Double(Self.windowSize), 1e-12)
        var rowIndex = 0
        var columnIndex = 0
        var rowPower = 0.0
        var columnPower = 0.0
        var rowSecondPower = 0.0
        var columnSecondPower = 0.0
        for index in 0..<4 {
            let row = correlators[index * 3].power / windowPower
            if row > rowPower {
                rowSecondPower = rowPower
                rowPower = row
                rowIndex = index
            } else if row > rowSecondPower {
                rowSecondPower = row
            }
            let column = correlators[(4 + index) * 3].power / windowPower
            if column > columnPower {
                columnSecondPower = columnPower
                columnPower = column
                columnIndex = index
            } else if column > columnSecondPower {
                columnSecondPower = column
            }
        }
        let rowFrequencyRatio = frequencyRatio(
            basePower: rowPower,
            lowerPower: correlators[rowIndex * 3 + 1].power / windowPower,
            upperPower: correlators[rowIndex * 3 + 2].power / windowPower
        )
        let columnFrequencyRatio = frequencyRatio(
            basePower: columnPower,
            lowerPower: correlators[(4 + columnIndex) * 3 + 1].power / windowPower,
            upperPower: correlators[(4 + columnIndex) * 3 + 2].power / windowPower
        )
        let twistDB = 10 * log10(max(rowPower, columnPower) / max(min(rowPower, columnPower), 1e-12))
        return Measurement(
            windowPower: windowPower,
            rowPower: rowPower,
            columnPower: columnPower,
            rowSecondRatio: rowSecondPower / max(rowPower, 1e-12),
            columnSecondRatio: columnSecondPower / max(columnPower, 1e-12),
            rowFrequencyRatio: rowFrequencyRatio,
            columnFrequencyRatio: columnFrequencyRatio,
            twistDB: twistDB,
            rowIndex: rowIndex,
            columnIndex: columnIndex
        )
    }

    private func frequencyRatio(basePower: Double, lowerPower: Double, upperPower: Double) -> Double {
        basePower / max(lowerPower, upperPower, 1e-12)
    }
}

private struct DTMFQuadratureCorrelator {
    private let cosineStep: Double
    private let sineStep: Double
    private var cosine = 1.0
    private var sine = 0.0
    private var ringCosine: [Double]
    private var ringSine: [Double]
    private var sumCosine = 0.0
    private var sumSine = 0.0

    init(frequencyHz: Double) {
        let omega = 2 * Double.pi * frequencyHz / DTMFDecoder.sampleRateHz
        cosineStep = cos(omega)
        sineStep = sin(omega)
        ringCosine = [Double](repeating: 0, count: DTMFDetectorBank.windowSize)
        ringSine = [Double](repeating: 0, count: DTMFDetectorBank.windowSize)
    }

    var power: Double {
        let scale = Double(DTMFDetectorBank.windowSize * DTMFDetectorBank.windowSize)
        return (sumCosine * sumCosine + sumSine * sumSine) / scale
    }

    mutating func process(_ sample: Double, slot: Int) {
        let mixedCosine = sample * cosine
        let mixedSine = sample * sine
        sumCosine += mixedCosine - ringCosine[slot]
        sumSine += mixedSine - ringSine[slot]
        ringCosine[slot] = mixedCosine
        ringSine[slot] = mixedSine
        let nextCosine = cosine * cosineStep - sine * sineStep
        sine = sine * cosineStep + cosine * sineStep
        cosine = nextCosine
    }
}
