import Foundation

public struct MorseConfiguration: Sendable, Equatable {
    public var toneFrequencyHz: Double
    /// Coherent tone power divided by total window power, in the range 0...1.
    public var threshold: Double
    public var minimumWordsPerMinute: Double
    public var maximumWordsPerMinute: Double
    /// Optional slower spacing speed; character speed remains set by the audio.
    public var farnsworthWordsPerMinute: Double?
    public var maximumTextCharacters: Int

    public init(
        toneFrequencyHz: Double = 600,
        threshold: Double = 0.04,
        minimumWordsPerMinute: Double = 5,
        maximumWordsPerMinute: Double = 40,
        farnsworthWordsPerMinute: Double? = nil,
        maximumTextCharacters: Int = 512
    ) {
        self.toneFrequencyHz = toneFrequencyHz
        self.threshold = threshold
        self.minimumWordsPerMinute = minimumWordsPerMinute
        self.maximumWordsPerMinute = maximumWordsPerMinute
        self.farnsworthWordsPerMinute = farnsworthWordsPerMinute
        self.maximumTextCharacters = maximumTextCharacters
    }
}

public enum MorseConfigurationError: LocalizedError, Sendable {
    case invalidToneFrequency(Double)
    case invalidThreshold(Double)
    case invalidSpeedRange(minimum: Double, maximum: Double)
    case invalidFarnsworthSpeed(Double)
    case invalidTextLimit(Int)

    public var errorDescription: String? {
        switch self {
        case let .invalidToneFrequency(frequency):
            "Morse tone frequency must be finite and between 200 and 3,000 Hz; got \(frequency)."
        case let .invalidThreshold(threshold):
            "Morse threshold must be finite and between 0.001 and 0.95; got \(threshold)."
        case let .invalidSpeedRange(minimum, maximum):
            "Morse speed range must be finite, ordered, and within 3...80 WPM; got \(minimum)...\(maximum)."
        case let .invalidFarnsworthSpeed(speed):
            "Farnsworth spacing speed must be finite and slower than the maximum character speed; got \(speed)."
        case let .invalidTextLimit(limit):
            "Morse text limit must be between 1 and 4,096 characters; got \(limit)."
        }
    }
}

public struct MorseMessage: Sendable, Equatable {
    public let text: String
    public let estimatedWordsPerMinute: Double
    /// The configured carrier used by the tone detector, not an RF frequency.
    public let toneFrequencyHz: Double
    /// Zero-based audio-frame range; stereo pairs count as one frame.
    public let sampleRange: ClosedRange<UInt64>

    public init(
        text: String,
        estimatedWordsPerMinute: Double,
        toneFrequencyHz: Double,
        sampleRange: ClosedRange<UInt64>
    ) {
        self.text = text
        self.estimatedWordsPerMinute = estimatedWordsPerMinute
        self.toneFrequencyHz = toneFrequencyHz
        self.sampleRange = sampleRange
    }
}

public struct MorseStatistics: Sendable, Equatable {
    public var samplesProcessed: UInt64 = 0
    public var marksDetected: UInt64 = 0
    public var rejectedShortTones: UInt64 = 0
    public var dotsDecoded: UInt64 = 0
    public var dashesDecoded: UInt64 = 0
    public var charactersDecoded: UInt64 = 0
    public var unrecognizedCharacters: UInt64 = 0
    public var droppedCharacters: UInt64 = 0
    public var suppressedAmbiguousMarks: UInt64 = 0
    public var letterGaps: UInt64 = 0
    public var wordGaps: UInt64 = 0
    public var messages: UInt64 = 0
    public var estimatedWordsPerMinute: Double = 0

    public init() {}
}

/// Serial streaming CW receiver for mono or stereo 48 kHz audio. Call it from one
/// DSP queue. `finish` flushes a burst without clearing cumulative statistics;
/// `reset` also clears statistics and the audio-frame counter.
public final class MorseDecoder {
    public static let sampleRateHz = 48_000.0

    public let configuration: MorseConfiguration
    public private(set) var statistics = MorseStatistics()

    public var toneFrequencyHz: Double { configuration.toneFrequencyHz }
    public var estimatedWordsPerMinute: Double { statistics.estimatedWordsPerMinute }

    private let minimumSamplesPerDot: Double
    private let maximumSamplesPerDot: Double
    private let minimumMarkSamples: Double
    private var detector: MorseToneDetector
    private var audioSampleIndex: UInt64 = 0
    private var toneActive = false
    private var toneStart = 0.0
    private var pendingMark: PendingMark?
    private var lastMarkEnd: Double?
    private var dotSamples: Double
    private var timingSamples = [Double]()
    private var hasTimingReference = false
    private var symbols = [Bool]()
    private var messageText = ""
    private var messageStart: UInt64?
    private var messageEnd: UInt64 = 0
    private var lastIdleGap = 0.0
    private var wordGapRecorded = false
    private var uncertainFirstMarkDuration: Double?

    private struct PendingMark {
        let end: UInt64
        let duration: Double
    }

    static let alphabet: [String: Character] = [
        ".-": "A", "-...": "B", "-.-.": "C", "-..": "D", ".": "E", "..-.": "F",
        "--.": "G", "....": "H", "..": "I", ".---": "J", "-.-": "K", ".-..": "L",
        "--": "M", "-.": "N", "---": "O", ".--.": "P", "--.-": "Q", ".-.": "R",
        "...": "S", "-": "T", "..-": "U", "...-": "V", ".--": "W", "-..-": "X",
        "-.--": "Y", "--..": "Z",
        "-----": "0", ".----": "1", "..---": "2", "...--": "3", "....-": "4",
        ".....": "5", "-....": "6", "--...": "7", "---..": "8", "----.": "9",
        ".-.-.-": ".", "--..--": ",", "..--..": "?", ".----.": "'", "-.-.--": "!",
        "-..-.": "/", "-.--.": "(", "-.--.-": ")", ".-...": "&", "---...": ":",
        "-.-.-.": ";", "-...-": "=", ".-.-.": "+", "-....-": "-", "..--.-": "_",
        ".-..-.": "\"", "...-..-": "$", ".--.-.": "@",
    ]

    public init(configuration: MorseConfiguration = MorseConfiguration()) throws {
        guard configuration.toneFrequencyHz.isFinite,
              (200...3_000).contains(configuration.toneFrequencyHz) else {
            throw MorseConfigurationError.invalidToneFrequency(configuration.toneFrequencyHz)
        }
        guard configuration.threshold.isFinite, (0.001...0.95).contains(configuration.threshold) else {
            throw MorseConfigurationError.invalidThreshold(configuration.threshold)
        }
        guard configuration.minimumWordsPerMinute.isFinite,
              configuration.maximumWordsPerMinute.isFinite,
              configuration.minimumWordsPerMinute >= 3,
              configuration.maximumWordsPerMinute <= 80,
              configuration.minimumWordsPerMinute < configuration.maximumWordsPerMinute else {
            throw MorseConfigurationError.invalidSpeedRange(
                minimum: configuration.minimumWordsPerMinute,
                maximum: configuration.maximumWordsPerMinute
            )
        }
        if let speed = configuration.farnsworthWordsPerMinute {
            guard speed.isFinite, speed >= configuration.minimumWordsPerMinute,
                  speed < configuration.maximumWordsPerMinute else {
                throw MorseConfigurationError.invalidFarnsworthSpeed(speed)
            }
        }
        guard (1...4_096).contains(configuration.maximumTextCharacters) else {
            throw MorseConfigurationError.invalidTextLimit(configuration.maximumTextCharacters)
        }
        self.configuration = configuration
        minimumSamplesPerDot = Self.sampleRateHz * 1.2 / configuration.maximumWordsPerMinute
        maximumSamplesPerDot = Self.sampleRateHz * 1.2 / configuration.minimumWordsPerMinute
        minimumMarkSamples = max(24, minimumSamplesPerDot * 0.6)
        dotSamples = maximumSamplesPerDot
        timingSamples.reserveCapacity(32)
        detector = MorseToneDetector(toneFrequencyHz: configuration.toneFrequencyHz)
    }

    public func process(_ audio: AudioBuffer, progress: ((Double) -> Void)? = nil) -> [MorseMessage] {
        guard audio.sampleRate == Self.sampleRateHz,
              audio.samples.count.isMultiple(of: audio.channelLayout.channelCount),
              audio.samples.allSatisfy(\.isFinite) else {
            reset()
            return []
        }
        progress?(0)
        var messages = [MorseMessage]()
        let channelCount = audio.channelLayout.channelCount
        let reportStride = max(1, audio.frameCount / 16)
        for offset in stride(from: 0, to: audio.samples.count, by: channelCount) {
            let frame = offset / channelCount
            var sample = Double(audio.samples[offset])
            if channelCount == 2 { sample = (sample + Double(audio.samples[offset + 1])) / 2 }
            let index = Double(audioSampleIndex)
            audioSampleIndex &+= 1
            lastIdleGap = 0
            if let ratio = detector.process(sample) {
                let center = index - Double(detector.windowSize - 1) / 2
                let active = toneActive ? ratio > configuration.threshold * 0.65 : ratio > configuration.threshold
                if active != toneActive {
                    // Rectangular correlation reports edges at the window center; compensate
                    // the asymmetric power ramp so run lengths remain sample-accurate.
                    let correction = Double(detector.windowSize) * 0.42
                    let edge = center + (active ? correction : -correction)
                    if active { beginTone(at: edge, messages: &messages) }
                    else { endTone(at: edge) }
                }
            }
            if !toneActive, let end = lastMarkEnd {
                lastIdleGap = max(0, index - end)
                let deferredFirstMark = pendingMark.map {
                    statistics.marksDetected == 1 && firstMarkIsAmbiguous($0.duration)
                } ?? false
                if !deferredFirstMark, let pending = pendingMark,
                   lastIdleGap >= min(2.2 * dotSamples, letterGapThreshold) {
                    observeTiming(lastIdleGap)
                    resolveUncertainTiming(messages: &messages, gap: lastIdleGap)
                    flushPendingMark(gap: lastIdleGap)
                    resolveUncertainTiming(messages: &messages, gap: lastIdleGap)
                    lastMarkEnd = Double(pending.end)
                }
                if !deferredFirstMark {
                    if lastIdleGap >= letterGapThreshold { finishLetter(messages: &messages) }
                    if lastIdleGap >= wordGapThreshold, !wordGapRecorded {
                        finishLetter(messages: &messages)
                        appendWordSeparator(messages: &messages)
                        statistics.wordGaps += 1
                        wordGapRecorded = true
                    }
                    if lastIdleGap >= burstGapThreshold {
                        trimTrailingSpaces()
                        emitMessage(messages: &messages)
                        lastMarkEnd = nil
                        wordGapRecorded = false
                    }
                }
            }
            if frame % reportStride == 0 {
                progress?(audio.frameCount == 0 ? 1 : Double(frame) / Double(audio.frameCount))
            }
        }
        statistics.samplesProcessed &+= UInt64(audio.frameCount)
        progress?(1)
        return messages
    }

    /// Flushes an unterminated burst. Repeated calls do not duplicate output.
    @discardableResult
    public func finish() -> [MorseMessage] {
        var messages = [MorseMessage]()
        if toneActive {
            endTone(at: Double(audioSampleIndex))
            toneActive = false
        }
        if let end = lastMarkEnd {
            let trailingGap = max(0, Double(audioSampleIndex) - end)
            resolveUncertainTiming(messages: &messages, gap: trailingGap)
            if pendingMark != nil {
                flushPendingMark(gap: trailingGap, allowAmbiguousGuess: false)
            }
        }
        resolveUncertainTiming(messages: &messages)
        finishLetter(messages: &messages, countsAsGap: false)
        trimTrailingSpaces()
        emitMessage(messages: &messages)
        resetTransmission()
        return messages
    }

    public func reset() {
        detector = MorseToneDetector(toneFrequencyHz: configuration.toneFrequencyHz)
        audioSampleIndex = 0
        statistics = MorseStatistics()
        resetTransmission()
    }

    private func resetTransmission() {
        toneActive = false
        toneStart = 0
        pendingMark = nil
        lastMarkEnd = nil
        dotSamples = maximumSamplesPerDot
        timingSamples.removeAll(keepingCapacity: true)
        hasTimingReference = false
        symbols.removeAll(keepingCapacity: true)
        messageText.removeAll(keepingCapacity: true)
        messageStart = nil
        messageEnd = 0
        lastIdleGap = 0
        wordGapRecorded = false
        uncertainFirstMarkDuration = nil
    }

    private var spacingSamplesPerDot: Double {
        guard let speed = configuration.farnsworthWordsPerMinute else { return dotSamples }
        return Self.sampleRateHz * 1.2 / speed
    }

    private var letterGapThreshold: Double {
        (dotSamples + 2 * spacingSamplesPerDot) * 0.65
    }

    private var wordGapThreshold: Double {
        (3 * dotSamples + 4 * spacingSamplesPerDot) * 0.70
    }

    private var burstGapThreshold: Double { wordGapThreshold * 1.5 }

    private func beginTone(at index: Double, messages: inout [MorseMessage]) {
        toneActive = true
        toneStart = index
        if let end = lastMarkEnd {
            let gap = max(0, index - end)
            let hadTimingReference = hasTimingReference
            observeTiming(gap)
            if !hadTimingReference, let mark = pendingMark,
               abs(gap - mark.duration) <= max(gap, mark.duration) * 0.25 {
                uncertainFirstMarkDuration = mark.duration
            }
            resolveUncertainTiming(messages: &messages, gap: gap)
            flushPendingMark(gap: gap)
            if gap >= wordGapThreshold {
                finishLetter(messages: &messages)
                if !wordGapRecorded {
                    appendWordSeparator(messages: &messages)
                    statistics.wordGaps += 1
                    wordGapRecorded = true
                }
            } else if gap >= letterGapThreshold {
                finishLetter(messages: &messages)
            }
        }
    }

    private func endTone(at index: Double) {
        toneActive = false
        let duration = max(0, index - toneStart)
        let minimumDuration = hasTimingReference
            ? max(minimumMarkSamples, dotSamples * 0.55)
            : minimumMarkSamples
        guard duration >= minimumDuration else {
            statistics.rejectedShortTones += 1
            pendingMark = nil
            return
        }
        let start = UInt64(max(0, toneStart.rounded()))
        let end = UInt64(max(0, index.rounded()))
        if messageStart == nil { messageStart = start }
        messageEnd = max(messageEnd, end)
        pendingMark = PendingMark(end: end, duration: duration)
        statistics.marksDetected += 1
        observeTiming(duration)
        lastMarkEnd = index
        wordGapRecorded = false
    }

    private func observeTiming(_ duration: Double) {
        guard duration >= minimumSamplesPerDot * 0.35,
              duration <= maximumSamplesPerDot * 1.10 else { return }
        if !timingSamples.isEmpty, duration < dotSamples * 0.65 {
            timingSamples.removeAll(keepingCapacity: true)
            hasTimingReference = false
        }
        if hasTimingReference, duration > dotSamples * 1.60 { return }
        timingSamples.append(duration)
        if timingSamples.count > 32 { timingSamples.removeFirst() }
        let sorted = timingSamples.sorted()
        let sampleCount = hasTimingReference ? sorted.count : max(1, sorted.count / 3)
        var estimate = 0.0
        for index in 0..<sampleCount { estimate += sorted[index] }
        estimate /= Double(sampleCount)
        if !hasTimingReference {
            dotSamples = estimate
            hasTimingReference = timingSamples.count >= 2
        } else {
            dotSamples += 0.25 * (estimate - dotSamples)
        }
        dotSamples = min(max(dotSamples, minimumSamplesPerDot), maximumSamplesPerDot)
        statistics.estimatedWordsPerMinute = min(
            max(Self.sampleRateHz * 1.2 / dotSamples,
                configuration.minimumWordsPerMinute),
            configuration.maximumWordsPerMinute
        )
    }

    private func firstMarkIsAmbiguous(_ duration: Double) -> Bool {
        canBeDot(duration) && canBeDot(duration / 3)
    }

    private func canBeDot(_ duration: Double) -> Bool {
        duration >= minimumSamplesPerDot * 0.75 && duration <= maximumSamplesPerDot * 1.15
    }

    private func flushPendingMark(gap: Double? = nil, allowAmbiguousGuess: Bool = true) {
        guard let mark = pendingMark else { return }
        pendingMark = nil
        let hasDecisiveGap = gap.map { $0 >= mark.duration * 1.8 && $0 <= mark.duration * 8 } ?? false
        if statistics.marksDetected == 1, !allowAmbiguousGuess,
           firstMarkIsAmbiguous(mark.duration), !hasDecisiveGap {
            statistics.suppressedAmbiguousMarks += 1
            return
        }
        let isDot: Bool
        if statistics.marksDetected == 1 {
            let dotPossible = canBeDot(mark.duration)
            let dashPossible = canBeDot(mark.duration / 3)
            if !dotPossible && dashPossible {
                isDot = false
            } else if dotPossible && !dashPossible {
                isDot = true
            } else if let gap, gap >= mark.duration * 1.8, gap <= mark.duration * 8 {
                let dotError = abs(gap - 7 * mark.duration)
                let dashError = abs(gap - 7 * mark.duration / 3)
                isDot = dotError <= dashError
            } else {
                isDot = mark.duration < 2.3 * dotSamples
            }
        } else {
            isDot = mark.duration < 2.3 * dotSamples
        }
        if isDot {
            symbols.append(true)
            statistics.dotsDecoded += 1
        } else {
            symbols.append(false)
            statistics.dashesDecoded += 1
        }
        if symbols.count > 8 {
            symbols.removeAll(keepingCapacity: true)
            statistics.droppedCharacters += 1
        }
        lastMarkEnd = Double(mark.end)
    }

    private func resolveUncertainTiming(messages: inout [MorseMessage], gap: Double? = nil) {
        // An opening dash looks like a dot until a later intra-gap reveals the dot length.
        guard let duration = uncertainFirstMarkDuration, !symbols.isEmpty else { return }
        let pendingIsFirstMark = pendingMark.map { abs($0.duration - duration) <= duration * 0.01 } ?? false
        let isolatedDashGap = pendingMark == nil
            && gap.map { $0 >= duration * 1.5 && $0 < duration * 2.8 } ?? false
        guard symbols.count == 1, duration >= 2.3 * dotSamples || isolatedDashGap else {
            if !pendingIsFirstMark { uncertainFirstMarkDuration = nil }
            return
        }
        uncertainFirstMarkDuration = nil
        if symbols[0] {
            symbols[0] = false
            statistics.dotsDecoded -= 1
            statistics.dashesDecoded += 1
        }
        finishLetter(messages: &messages)
    }

    private func finishLetter(messages: inout [MorseMessage], countsAsGap: Bool = true) {
        guard !symbols.isEmpty else { return }
        if countsAsGap { statistics.letterGaps += 1 }
        var pattern = ""
        for symbol in symbols { pattern.append(symbol ? "." : "-") }
        symbols.removeAll(keepingCapacity: true)
        guard let character = Self.alphabet[pattern] else {
            statistics.unrecognizedCharacters += 1
            return
        }
        statistics.charactersDecoded += 1
        appendText(character, messages: &messages)
    }

    private func appendWordSeparator(messages: inout [MorseMessage]) {
        guard !messageText.isEmpty, messageText.last != " " else { return }
        appendText(" ", messages: &messages)
    }

    private func appendText(_ character: Character, messages: inout [MorseMessage]) {
        if messageText.count >= configuration.maximumTextCharacters {
            emitMessage(messages: &messages)
        }
        messageText.append(character)
        if messageText.count == configuration.maximumTextCharacters {
            emitMessage(messages: &messages)
        }
    }

    private func trimTrailingSpaces() {
        while messageText.last == " " { messageText.removeLast() }
    }

    private func emitMessage(messages: inout [MorseMessage]) {
        guard !messageText.isEmpty, let start = messageStart else { return }
        messages.append(MorseMessage(
            text: messageText,
            estimatedWordsPerMinute: estimatedWordsPerMinute,
            toneFrequencyHz: configuration.toneFrequencyHz,
            sampleRange: start...messageEnd
        ))
        statistics.messages += 1
        messageText.removeAll(keepingCapacity: true)
        messageStart = nil
        messageEnd = 0
    }
}

/// Fixed-frequency sliding quadrature correlator. Power is normalized by the
/// same window's total power so gain changes do not alter the threshold.
private struct MorseToneDetector {
    let windowSize: Int
    private var cosine = 1.0
    private var sine = 0.0
    private var cosineStep: Double
    private var sineStep: Double
    private var ringCosine: [Double]
    private var ringSine: [Double]
    private var ringPower: [Double]
    private var nextIndex = 0
    private var count = 0
    private var sumCosine = 0.0
    private var sumSine = 0.0
    private var sumPower = 0.0
    private var previousSample = 0.0

    init(toneFrequencyHz: Double) {
        windowSize = max(96, min(512, Int((MorseDecoder.sampleRateHz / toneFrequencyHz).rounded())))
        let omega = 2 * Double.pi * toneFrequencyHz / MorseDecoder.sampleRateHz
        cosineStep = cos(omega)
        sineStep = sin(omega)
        ringCosine = [Double](repeating: 0, count: windowSize)
        ringSine = [Double](repeating: 0, count: windowSize)
        ringPower = [Double](repeating: 0, count: windowSize)
    }

    mutating func process(_ sample: Double) -> Double? {
        // A first difference rejects DC and slow AM envelope tails without a filter ring-down.
        let filtered = sample - previousSample
        previousSample = sample
        let mixedCosine = filtered * cosine
        let mixedSine = filtered * sine
        let power = filtered * filtered
        sumCosine += mixedCosine - ringCosine[nextIndex]
        sumSine += mixedSine - ringSine[nextIndex]
        sumPower += power - ringPower[nextIndex]
        ringCosine[nextIndex] = mixedCosine
        ringSine[nextIndex] = mixedSine
        ringPower[nextIndex] = power
        let nextCosine = cosine * cosineStep - sine * sineStep
        sine = sine * cosineStep + cosine * sineStep
        cosine = nextCosine
        nextIndex += 1
        if nextIndex == windowSize { nextIndex = 0 }
        count = min(count + 1, windowSize)
        guard count == windowSize else { return nil }
        let coherentPower = (sumCosine * sumCosine + sumSine * sumSine)
            / Double(windowSize * windowSize)
        return coherentPower / max(sumPower / Double(windowSize), 1e-12)
    }
}
