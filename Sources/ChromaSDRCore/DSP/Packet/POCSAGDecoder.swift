import Foundation

public enum POCSAGBaudRate: Double, Sendable, CaseIterable {
    case baud512 = 512
    case baud1200 = 1200
    case baud2400 = 2400
}

public enum POCSAGMessageFormat: String, Sendable {
    case toneOnly
    case numeric
    case alphanumeric
}

public struct POCSAGMessage: Sendable, Equatable {
    /// Full 21-bit RIC; the low three bits identify the pager's frame in the batch.
    public let address: UInt32
    /// Two-bit function code. Standard direct FSK uses 0 for numeric and 3 for alphanumeric.
    public let function: UInt8
    public let format: POCSAGMessageFormat
    public let text: String
    public let codewordCount: Int

    public init(address: UInt32, function: UInt8, format: POCSAGMessageFormat, text: String, codewordCount: Int) {
        self.address = address
        self.function = function
        self.format = format
        self.text = text
        self.codewordCount = codewordCount
    }
}

public struct POCSAGStatistics: Sendable, Equatable {
    public var preamblesDetected: UInt64 = 0
    public var syncWords: UInt64 = 0
    public var batchesDecoded: UInt64 = 0
    public var batchResyncs: UInt64 = 0
    public var incompleteBatches: UInt64 = 0
    public var validCodewords: UInt64 = 0
    public var bchFailures: UInt64 = 0
    public var parityFailures: UInt64 = 0
    public var idleCodewords: UInt64 = 0
    public var orphanMessageCodewords: UInt64 = 0
    public var messages: UInt64 = 0
    public var droppedMessages: UInt64 = 0
    public var overlongMessages: UInt64 = 0
    public var samplesProcessed: UInt64 = 0
    public var bitsProcessed: UInt64 = 0

    public init() {}
}

public enum POCSAGConfigurationError: LocalizedError, Sendable {
    case invalidToneFrequency(Double)
    case identicalTones
    case impracticalTonePair(markFrequencyHz: Double, spaceFrequencyHz: Double)
    case invalidMessageCodewordLimit(Int)

    public var errorDescription: String? {
        switch self {
        case let .invalidToneFrequency(frequency):
            "POCSAG tone frequencies must be finite and between 0 and 24,000 Hz; got \(frequency)."
        case .identicalTones:
            "POCSAG mark and space tones must differ."
        case let .impracticalTonePair(markFrequencyHz, spaceFrequencyHz):
            "POCSAG tones \(markFrequencyHz)/\(spaceFrequencyHz) Hz require an impractically long discriminator delay; use higher audio tones."
        case let .invalidMessageCodewordLimit(limit):
            "POCSAG message codeword limit must be between 1 and 4,096; got \(limit)."
        }
    }
}

/// Serial POCSAG receiver for mono 48 kHz audio. Use one instance per receiver
/// and call it from one DSP queue. Accepts FM discriminator levels in either
/// polarity and the legacy audio FSK pair (1200 Hz mark and 2200 Hz space).
public final class POCSAGDecoder {
    public static let sampleRateHz = 48_000.0

    public let baudRate: POCSAGBaudRate
    public let markFrequencyHz: Double
    public let spaceFrequencyHz: Double
    public let maximumMessageCodewords: Int

    public private(set) var statistics = POCSAGStatistics()

    private enum Phase {
        case hunting
        case batch
        case radioBatch
        case radioSync
    }

    private struct PendingMessage {
        let address: UInt32
        let function: UInt8
        let format: POCSAGMessageFormat
        var bits: [UInt8]
        var codewordCount = 0
        var overflowed = false
    }

    private static let syncWord: UInt32 = 0x7cd2_15d8
    private static let idleWord: UInt32 = 0x7a89_c197
    private static let bchGenerator: UInt32 = 0x769
    private static let minimumPreambleBits = 576
    private static let minimumTonePower = 1e-5
    private static let maximumDiscriminatorDelaySamples = 480

    private let nominalSamplesPerSymbol: Double
    private var toneClock: POCSAGSymbolClock
    private var radioClock: POCSAGSymbolClock
    private var radioWindow: UInt64 = 0
    private var radioInverted = false
    private var radioLevel = 0.0
    private var radioQuiet = 0
    private var radioActive: Bool { phase == .radioBatch || phase == .radioSync }
    private var discriminator: POCSAGFSKDiscriminator
    private var phase: Phase = .hunting
    private var shift: UInt32 = 0
    private var word: UInt32 = 0
    private var bitsInWord = 0
    private var wordsInBatch = 0
    private var pending: PendingMessage?
    private var previousBit: UInt8?
    private var alternatingBits = 0
    private var alternatingHistory = [Int](repeating: 0, count: 32)
    private var alternatingHistoryIndex = 0
    private var alternatingHistoryCount = 0

    private var audioSampleIndex: UInt64 = 0
    private var dcPreviousInput = 0.0
    private var dcPreviousOutput = 0.0
    private let dcFeedback: Double
    private var lowEnergySamples = 0
    private let timingReleaseSamples: Int

    public init(
        baudRate: POCSAGBaudRate = .baud1200,
        markFrequencyHz: Double = 1_200,
        spaceFrequencyHz: Double = 2_200,
        maximumMessageCodewords: Int = 64
    ) throws {
        guard markFrequencyHz.isFinite, markFrequencyHz > 0, markFrequencyHz < Self.sampleRateHz / 2 else {
            throw POCSAGConfigurationError.invalidToneFrequency(markFrequencyHz)
        }
        guard spaceFrequencyHz.isFinite, spaceFrequencyHz > 0, spaceFrequencyHz < Self.sampleRateHz / 2 else {
            throw POCSAGConfigurationError.invalidToneFrequency(spaceFrequencyHz)
        }
        guard markFrequencyHz != spaceFrequencyHz else {
            throw POCSAGConfigurationError.identicalTones
        }
        let centerFrequencyHz = (markFrequencyHz + spaceFrequencyHz) / 2
        let discriminatorDelay = Self.sampleRateHz / (4 * centerFrequencyHz)
        guard discriminatorDelay.isFinite,
              discriminatorDelay <= Double(Self.maximumDiscriminatorDelaySamples) else {
            throw POCSAGConfigurationError.impracticalTonePair(
                markFrequencyHz: markFrequencyHz,
                spaceFrequencyHz: spaceFrequencyHz
            )
        }
        guard (1...4_096).contains(maximumMessageCodewords) else {
            throw POCSAGConfigurationError.invalidMessageCodewordLimit(maximumMessageCodewords)
        }
        self.baudRate = baudRate
        self.markFrequencyHz = markFrequencyHz
        self.spaceFrequencyHz = spaceFrequencyHz
        self.maximumMessageCodewords = maximumMessageCodewords
        nominalSamplesPerSymbol = Self.sampleRateHz / baudRate.rawValue
        toneClock = POCSAGSymbolClock(nominalSamplesPerSymbol)
        radioClock = POCSAGSymbolClock(nominalSamplesPerSymbol)
        discriminator = POCSAGFSKDiscriminator(
            markFrequencyHz: markFrequencyHz,
            spaceFrequencyHz: spaceFrequencyHz,
            samplesPerSymbol: nominalSamplesPerSymbol
        )
        dcFeedback = exp(-2 * Double.pi * 20 / Self.sampleRateHz)
        timingReleaseSamples = max(2, Int((nominalSamplesPerSymbol * 2).rounded()))
    }

    public func process(_ audio: AudioBuffer, progress: ((Double) -> Void)? = nil) -> [POCSAGMessage] {
        guard audio.sampleRate == Self.sampleRateHz,
              audio.channelLayout == .mono,
              audio.samples.allSatisfy(\.isFinite) else {
            reset()
            return []
        }
        progress?(0)
        var messages: [POCSAGMessage] = []
        let reportStride = max(1, audio.samples.count / 16)
        for (offset, sample) in audio.samples.enumerated() {
            let blocked = Double(sample) - dcPreviousInput + dcFeedback * dcPreviousOutput
            dcPreviousInput = Double(sample)
            dcPreviousOutput = blocked
            let index = Double(audioSampleIndex)
            audioSampleIndex &+= 1
            if phase != .batch {
                processBaseband(Double(sample), at: index, messages: &messages)
            }
            if !radioActive, let (decision, level) = discriminator.process(blocked) {
                if level < Self.minimumTonePower {
                    lowEnergySamples += 1
                    if lowEnergySamples == timingReleaseSamples {
                        finish()
                    }
                } else {
                    lowEnergySamples = 0
                    if let bit = toneClock.sample(decision, at: index) {
                        receiveBit(bit, messages: &messages)
                    }
                }
            }
            if offset % reportStride == 0 {
                progress?(Double(offset) / Double(audio.samples.count))
            }
        }
        statistics.samplesProcessed &+= UInt64(audio.samples.count)
        progress?(1)
        return messages
    }

    /// Feeds bits in the legacy eight-codeword audio FSK format.
    package func process(bits: [UInt8], progress: ((Double) -> Void)? = nil) -> [POCSAGMessage] {
        guard bits.allSatisfy({ $0 <= 1 }) else {
            reset()
            return []
        }
        progress?(0)
        var messages: [POCSAGMessage] = []
        let reportStride = max(1, bits.count / 16)
        for (index, bit) in bits.enumerated() {
            receiveBit(bit, messages: &messages)
            if index % reportStride == 0 {
                progress?(bits.isEmpty ? 1 : Double(index) / Double(bits.count))
            }
        }
        progress?(1)
        return messages
    }

    /// Discards an incomplete batch and releases synchronization without clearing statistics.
    public func finish() {
        if phase == .batch || phase == .radioBatch { statistics.incompleteBatches += 1 }
        discardPendingMessage()
        phase = .hunting
        resetCodewordCollector()
        resetPreambleTracking()
        resetTiming()
    }

    public func reset() {
        discriminator = POCSAGFSKDiscriminator(
            markFrequencyHz: markFrequencyHz,
            spaceFrequencyHz: spaceFrequencyHz,
            samplesPerSymbol: nominalSamplesPerSymbol
        )
        phase = .hunting
        resetCodewordCollector()
        resetPreambleTracking()
        resetTiming()
        audioSampleIndex = 0
        dcPreviousInput = 0
        dcPreviousOutput = 0
        lowEnergySamples = 0
        statistics = POCSAGStatistics()
    }

    private func resetCodewordCollector() {
        shift = 0
        word = 0
        bitsInWord = 0
        wordsInBatch = 0
        pending = nil
    }

    private func resetPreambleTracking() {
        previousBit = nil
        alternatingBits = 0
        alternatingHistory = [Int](repeating: 0, count: 32)
        alternatingHistoryIndex = 0
        alternatingHistoryCount = 0
    }

    private func resetTiming() {
        toneClock = POCSAGSymbolClock(nominalSamplesPerSymbol)
        radioClock = POCSAGSymbolClock(nominalSamplesPerSymbol)
        radioWindow = 0
        radioInverted = false
        radioLevel = 0
        radioQuiet = 0
    }

    private func processBaseband(_ sample: Double, at index: Double, messages: inout [POCSAGMessage]) {
        // Smooth over a fraction of a symbol, independent of the chosen baud rate.
        radioLevel += (8 / nominalSamplesPerSymbol) * (sample - radioLevel)
        if abs(radioLevel) < 0.002 {
            radioQuiet += 1
            if radioQuiet == timingReleaseSamples {
                if radioActive { finish() }
                radioWindow = 0
                radioClock = POCSAGSymbolClock(nominalSamplesPerSymbol)
                return
            }
            if radioQuiet > timingReleaseSamples { return }
        } else {
            radioQuiet = 0
        }
        guard let bit = radioClock.sample(radioLevel >= 0, at: index) else { return }
        if phase == .radioBatch {
            receiveBit(radioInverted ? bit ^ 1 : bit, messages: &messages)
            return
        }

        radioWindow = radioWindow << 1 | UInt64(bit)
        let candidate = UInt32(truncatingIfNeeded: radioWindow)
        if phase == .radioSync {
            bitsInWord += 1
            guard bitsInWord == 32 else { return }
            guard candidate == (radioInverted ? ~Self.syncWord : Self.syncWord) else {
                finish()
                return
            }
        } else {
            guard candidate == Self.syncWord || candidate == ~Self.syncWord else { return }
            // Require the alternating preamble tail before switching from the audio FSK detector.
            let tail = UInt16(truncatingIfNeeded: radioWindow >> 32)
            guard tail == 0xaaaa || tail == 0x5555 else { return }
            radioInverted = candidate == ~Self.syncWord
            statistics.preamblesDetected += 1
            toneClock = POCSAGSymbolClock(nominalSamplesPerSymbol)
            resetPreambleTracking()
        }
        statistics.syncWords += 1
        statistics.bitsProcessed += 32
        phase = .radioBatch
        bitsInWord = 0
        word = 0
        wordsInBatch = 0
    }

    private func receiveBit(_ bit: UInt8, messages: inout [POCSAGMessage]) {
        statistics.bitsProcessed &+= 1
        switch phase {
        case .hunting:
            receiveHuntingBit(bit)
        case .batch, .radioBatch:
            receiveBatchBit(bit, messages: &messages)
        case .radioSync:
            break
        }
    }

    private func receiveHuntingBit(_ bit: UInt8) {
        let runBeforeWindow = alternatingHistoryCount == 32 ? alternatingHistory[alternatingHistoryIndex] : 0
        if let previous = previousBit {
            alternatingBits = bit == previous ? 1 : alternatingBits + 1
        } else {
            alternatingBits = 1
        }
        previousBit = bit
        shift = (shift << 1) | UInt32(bit)
        if shift == Self.syncWord, runBeforeWindow >= Self.minimumPreambleBits {
            statistics.preamblesDetected += 1
        }
        alternatingHistory[alternatingHistoryIndex] = alternatingBits
        alternatingHistoryIndex = (alternatingHistoryIndex + 1) % 32
        alternatingHistoryCount = min(32, alternatingHistoryCount + 1)
        guard shift == Self.syncWord else { return }
        statistics.syncWords += 1
        phase = .batch
        radioClock = POCSAGSymbolClock(nominalSamplesPerSymbol)
        radioWindow = 0
        radioLevel = 0
        wordsInBatch = 0
        word = 0
        bitsInWord = 0
        resetPreambleTracking()
    }

    private func receiveBatchBit(_ bit: UInt8, messages: inout [POCSAGMessage]) {
        word = (word << 1) | UInt32(bit)
        bitsInWord += 1
        guard bitsInWord == 32 else { return }
        bitsInWord = 0
        if word == Self.syncWord {
            statistics.syncWords += 1
            statistics.batchResyncs += 1
            if wordsInBatch != 0 { statistics.incompleteBatches += 1 }
            discardPendingMessage()
            wordsInBatch = 0
            word = 0
            return
        }
        switch Self.validateCodeword(word) {
        case .invalidBCH:
            statistics.bchFailures += 1
            discardPendingMessage()
        case .invalidParity:
            statistics.parityFailures += 1
            discardPendingMessage()
        case .valid:
            statistics.validCodewords += 1
            receiveValidCodeword(word, messages: &messages)
        }
        wordsInBatch += 1
        word = 0
        if phase == .radioBatch {
            if wordsInBatch == 16 {
                // A message may continue across batch sync. Retain it until idle or a new address.
                phase = .radioSync
                statistics.batchesDecoded += 1
            }
        } else if wordsInBatch == 8 {
            flushPendingMessage(messages: &messages)
            statistics.batchesDecoded += 1
            phase = .hunting
            wordsInBatch = 0
            resetPreambleTracking()
        }
    }

    private static func validateCodeword(_ codeword: UInt32) -> POCSAGCodewordValidation {
        var remainder = (codeword >> 1) & 0x7fff_ffff
        for bit in stride(from: 30, through: 10, by: -1) {
            if (remainder & (UInt32(1) << bit)) != 0 {
                remainder ^= Self.bchGenerator << (bit - 10)
            }
        }
        guard (remainder & 0x3ff) == 0 else { return .invalidBCH }
        guard codeword.nonzeroBitCount.isMultiple(of: 2) else { return .invalidParity }
        return .valid
    }

    private func receiveValidCodeword(_ codeword: UInt32, messages: inout [POCSAGMessage]) {
        guard codeword != Self.idleWord else {
            flushPendingMessage(messages: &messages)
            statistics.idleCodewords += 1
            return
        }
        if (codeword & 0x8000_0000) == 0 {
            flushPendingMessage(messages: &messages)
            let frame = UInt32(wordsInBatch / 2)
            let address = ((codeword >> 13) & 0x0003_ffff) << 3 | frame
            let function = UInt8((codeword >> 11) & 0x03)
            if radioActive {
                let format: POCSAGMessageFormat = function < 2 ? .numeric : .alphanumeric
                pending = PendingMessage(address: address, function: function, format: format, bits: [])
                return
            }
            switch function {
            case 0, 3:
                messages.append(POCSAGMessage(
                    address: address,
                    function: function,
                    format: .toneOnly,
                    text: "",
                    codewordCount: 0
                ))
                statistics.messages += 1
            case 1:
                pending = PendingMessage(address: address, function: function, format: .numeric, bits: [])
            case 2:
                pending = PendingMessage(address: address, function: function, format: .alphanumeric, bits: [])
            default:
                break
            }
            return
        }
        guard var message = pending else {
            statistics.orphanMessageCodewords += 1
            return
        }
        guard !message.overflowed else { return }
        guard message.codewordCount < maximumMessageCodewords else {
            message.overflowed = true
            message.bits.removeAll(keepingCapacity: false)
            pending = message
            statistics.overlongMessages += 1
            return
        }
        let payload = (codeword >> 11) & 0x000f_ffff
        for shift in stride(from: 19, through: 0, by: -1) {
            message.bits.append(UInt8((payload >> shift) & 1))
        }
        message.codewordCount += 1
        pending = message
    }

    private func flushPendingMessage(messages: inout [POCSAGMessage]) {
        guard let message = pending else { return }
        pending = nil
        if radioActive, message.codewordCount == 0, !message.overflowed {
            messages.append(POCSAGMessage(
                address: message.address, function: message.function, format: .toneOnly, text: "", codewordCount: 0
            ))
            statistics.messages += 1
            return
        }
        guard !message.overflowed, message.codewordCount > 0 else {
            if message.overflowed { statistics.droppedMessages += 1 }
            return
        }
        let text: String
        switch message.format {
        case .numeric:
            text = Self.decodeNumeric(message.bits, leastSignificantFirst: radioActive)
        case .alphanumeric:
            text = Self.decodeAlphanumeric(message.bits, leastSignificantFirst: radioActive)
        case .toneOnly:
            text = ""
        }
        messages.append(POCSAGMessage(
            address: message.address,
            function: message.function,
            format: message.format,
            text: Self.trimPadding(text),
            codewordCount: message.codewordCount
        ))
        statistics.messages += 1
    }

    private func discardPendingMessage() {
        guard pending != nil else { return }
        pending = nil
        statistics.droppedMessages += 1
    }

    private static func decodeNumeric(_ bits: [UInt8], leastSignificantFirst: Bool) -> String {
        let alphabet = Array(leastSignificantFirst ? "0123456789.U -)(" : "0123456789*U -)(")
        var text = ""
        text.reserveCapacity(bits.count / 4)
        for start in stride(from: 0, to: bits.count, by: 4) where start + 4 <= bits.count {
            var value: UInt8 = 0
            for offset in 0..<4 {
                value = (value << 1) | bits[start + (leastSignificantFirst ? 3 - offset : offset)]
            }
            text.append(alphabet[Int(value)])
        }
        return text
    }

    private static func decodeAlphanumeric(_ bits: [UInt8], leastSignificantFirst: Bool) -> String {
        var text = ""
        text.reserveCapacity(bits.count / 7)
        for start in stride(from: 0, to: bits.count, by: 7) where start + 7 <= bits.count {
            var value: UInt8 = 0
            for offset in 0..<7 {
                value = (value << 1) | bits[start + (leastSignificantFirst ? 6 - offset : offset)]
            }
            text.unicodeScalars.append(UnicodeScalar(value))
        }
        return text
    }

    private static func trimPadding(_ text: String) -> String {
        var result = text
        while let scalar = result.unicodeScalars.last,
              scalar.value == 0x20 || scalar.value == 0x00 || scalar.value == 0x03 || scalar.value == 0x1a {
            result.removeLast()
        }
        return result
    }
}

private struct POCSAGSymbolClock {
    private let nominalSamplesPerSymbol: Double
    private var samplesPerSymbol: Double
    private var nextSampleTime = 0.0
    private var previousDecision: Bool?
    private var periodAnchorTime: Double?
    private var hasTimingReference = false
    private var hasSampledTone = false

    init(_ period: Double) {
        nominalSamplesPerSymbol = period
        samplesPerSymbol = period
    }

    mutating func sample(_ decision: Bool, at index: Double) -> UInt8? {
        if let previous = previousDecision, previous != decision {
            recoverTiming(transition: index - 0.5)
        }
        previousDecision = decision
        guard hasTimingReference, nextSampleTime <= index else { return nil }
        nextSampleTime += samplesPerSymbol
        defer { hasSampledTone = true }
        return hasSampledTone ? (decision ? 1 : 0) : nil
    }

    private mutating func recoverTiming(transition: Double) {
        if !hasTimingReference {
            hasTimingReference = true
            nextSampleTime = transition + samplesPerSymbol / 2
            periodAnchorTime = transition
            return
        }
        if let anchor = periodAnchorTime {
            let symbols = ((transition - anchor) / samplesPerSymbol).rounded()
            // Averaging over 16 symbols avoids transition jitter at 20 samples per symbol.
            if symbols >= 16 {
                let measured = (transition - anchor) / symbols
                if measured >= nominalSamplesPerSymbol * 0.8, measured <= nominalSamplesPerSymbol * 1.2 {
                    samplesPerSymbol += 0.1 * (measured - samplesPerSymbol)
                }
                periodAnchorTime = transition
            }
        }
        let boundary = nextSampleTime - samplesPerSymbol / 2
        let nearest = boundary + ((transition - boundary) / samplesPerSymbol).rounded() * samplesPerSymbol
        nextSampleTime += 0.1 * (transition - nearest)
    }
}

private enum POCSAGCodewordValidation {
    case valid
    case invalidBCH
    case invalidParity
}

private struct POCSAGFSKDiscriminator {
    private let delay: Int
    private let smoothingWindow: Int
    private let markIsPositive: Bool
    private var delayRing: [Double]
    private var nextIndex = 0
    private var productRing: [Double]
    private var productIndex = 0
    private var productSum = 0.0
    private var productCount = 0

    init(markFrequencyHz: Double, spaceFrequencyHz: Double, samplesPerSymbol: Double) {
        let centerFrequencyHz = (markFrequencyHz + spaceFrequencyHz) / 2
        delay = max(1, Int((POCSAGDecoder.sampleRateHz / (4 * centerFrequencyHz)).rounded()))
        smoothingWindow = max(4, Int((samplesPerSymbol * 0.8).rounded()))
        markIsPositive = markFrequencyHz < spaceFrequencyHz
        delayRing = [Double](repeating: 0, count: delay)
        productRing = [Double](repeating: 0, count: smoothingWindow)
    }

    mutating func process(_ sample: Double) -> (decision: Bool, level: Double)? {
        let delayed = delayRing[nextIndex]
        delayRing[nextIndex] = sample
        nextIndex = (nextIndex + 1) % delay
        let product = sample * delayed
        productSum += product - productRing[productIndex]
        productRing[productIndex] = product
        productIndex = (productIndex + 1) % smoothingWindow
        productCount += 1
        guard productCount >= smoothingWindow else { return nil }
        let average = productSum / Double(smoothingWindow)
        let decision = markIsPositive ? average > 0 : average < 0
        return (decision, abs(average))
    }
}
