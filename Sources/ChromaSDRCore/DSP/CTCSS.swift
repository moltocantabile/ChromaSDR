import Foundation

/// Standard EIA CTCSS frequencies, including the later 50/51-channel additions.
public enum NFMStandard {
    public static let ctcssFrequenciesHz: [Double] = [
        67.0, 69.3, 71.9, 74.4, 77.0, 79.7, 82.5, 85.4, 88.5, 91.5,
        94.8, 97.4, 100.0, 103.5, 107.2, 110.9, 114.8, 118.8, 123.0, 127.3,
        131.8, 136.5, 141.3, 146.2, 151.4, 156.7, 159.8, 162.2, 165.5, 167.9,
        171.3, 173.8, 177.3, 179.9, 183.5, 186.2, 189.9, 192.8, 196.6, 199.5,
        203.5, 206.5, 210.7, 218.1, 225.7, 229.1, 233.6, 241.8, 250.3, 254.1
    ]

    /// Decimal values of the three-digit octal codes: 23 means D023.
    public static let dcsCodes: [Int] = [
        23, 25, 26, 31, 32, 36, 43, 47, 51, 53, 54, 65, 71, 72, 73, 74,
        114, 115, 116, 122, 125, 131, 132, 134, 143, 145, 152, 155, 156, 162,
        165, 172, 174, 205, 212, 223, 225, 226, 243, 244, 245, 246,
        251, 252, 255, 261, 263, 265, 266, 271, 274, 306, 311, 315, 325, 331,
        332, 343, 346, 351, 356, 364, 365, 371, 411, 412, 413, 423, 431, 432,
        445, 446, 452, 454, 455, 462, 464, 465, 466, 503, 506, 516, 523,
        526, 532, 546, 565, 606, 612, 624, 627, 631, 632, 654, 662, 664, 703,
        712, 723, 731, 732, 734, 743, 754
    ]
}

public enum NFMDeEmphasis: String, Sendable, Equatable, CaseIterable {
    case microseconds50
    case microseconds75

    public var cutoffHz: Double {
        switch self {
        case .microseconds50: 3_183
        case .microseconds75: 2_122
        }
    }
}

public enum NFMSquelch: Sendable, Equatable {
    case ctcss(frequencyHz: Double)
    case dcs(code: Int, inverted: Bool)
}

public struct NFMConfiguration: Sendable, Equatable {
    public var deviationHz: Double
    public var deEmphasis: NFMDeEmphasis
    /// Nil detects and reports tones/codes without gating the audio.
    public var squelch: NFMSquelch?

    public init(
        deviationHz: Double = 5_000,
        deEmphasis: NFMDeEmphasis = .microseconds75,
        squelch: NFMSquelch? = nil
    ) {
        self.deviationHz = deviationHz
        self.deEmphasis = deEmphasis
        self.squelch = squelch
    }

    public func validate() throws {
        guard deviationHz.isFinite, (100...25_000).contains(deviationHz) else {
            throw NFMConfigurationError.invalidDeviationHz(deviationHz)
        }
        switch squelch {
        case .ctcss(let frequencyHz):
            guard NFMStandard.ctcssFrequenciesHz.contains(where: { abs($0 - frequencyHz) < 0.05 }) else {
                throw NFMConfigurationError.invalidCTCSSFrequencyHz(frequencyHz)
            }
        case .dcs(let code, _):
            guard NFMStandard.dcsCodes.contains(code) else {
                throw NFMConfigurationError.invalidDCSCode(code)
            }
        case nil:
            break
        }
    }
}

public enum NFMConfigurationError: Error, Sendable, Equatable, LocalizedError, CustomStringConvertible {
    case invalidDeviationHz(Double)
    case invalidCTCSSFrequencyHz(Double)
    case invalidDCSCode(Int)

    public var description: String {
        switch self {
        case .invalidDeviationHz(let value):
            "NFM deviation must be finite and between 100 and 25,000 Hz: \(value)"
        case .invalidCTCSSFrequencyHz(let value):
            "CTCSS squelch must use a standard EIA frequency: \(value) Hz"
        case .invalidDCSCode(let value):
            "DCS squelch must use a standard code in decimal octal notation (23 means D023): \(value)"
        }
    }

    public var errorDescription: String? { description }
}

public enum NFMDetection: Sendable, Equatable {
    case ctcss(frequencyHz: Double, confidence: Double)
    case dcs(code: Int, inverted: Bool, confidence: Double)

    public var confidence: Double {
        switch self {
        case .ctcss(_, let confidence), .dcs(_, _, let confidence): confidence
        }
    }
}

/// Value snapshot for UI or scanning. A nil detection means no confirmed tone/code.
public struct NFMState: Sendable, Equatable {
    public private(set) var detection: NFMDetection?
    public private(set) var squelchOpen: Bool

    public init(detection: NFMDetection? = nil, squelchOpen: Bool = false) {
        self.detection = detection
        self.squelchOpen = squelchOpen
    }
}

/// Serial detector for the demodulator's 48 kHz mono audio before audio DSP.
package final class NFMDetector {
    static let sampleRate = 48_000.0
    private static let ctcssBlockSamples = 12_000
    private static let ctcssHoldSamples = 14_400
    private static let dcsHoldSamples = 16_800
    private static let dcsBitsPerWord = 23
    static let dcsBitRate = 134.4
    private static let dcsMask: UInt32 = (1 << 23) - 1

    private let configuration: NFMConfiguration
    private var sampleIndex = 0
    private var ctcssPending: [Float] = []
    private var ctcssCandidate: (frequencyHz: Double, confidence: Double)?
    private var ctcssStreak = 0
    private var lastCTCSS: (detection: NFMDetection, sampleIndex: Int)?
    private var dcsLowPass = 0.0
    private var dcsMinimum = 0.0
    private var dcsMaximum = 0.0
    private var dcsLevelSamples = 0
    private var dcsMidpoint = 0.0
    private var dcsPhases: [DCSPhase]
    private var lastDCS: (detection: NFMDetection, sampleIndex: Int)?

    package init(configuration: NFMConfiguration) {
        self.configuration = configuration
        ctcssPending.reserveCapacity(Self.ctcssBlockSamples)
        dcsPhases = (0..<8).map { DCSPhase(firstBoundary: Double($0) * Self.sampleRate / Self.dcsBitRate / 8) }
    }

    package func process(_ samples: [Float]) -> NFMState {
        for sample in samples {
            sampleIndex += 1
            processCTCSS(sample)
            processDCS(sample)
        }

        let ctcss = lastCTCSS.flatMap { entry -> NFMDetection? in
            sampleIndex - entry.sampleIndex <= Self.ctcssHoldSamples ? entry.detection : nil
        }
        let dcs = lastDCS.flatMap { entry -> NFMDetection? in
            sampleIndex - entry.sampleIndex <= Self.dcsHoldSamples ? entry.detection : nil
        }
        let detection: NFMDetection?
        if let ctcss, let dcs, let ctcssEntry = lastCTCSS, let dcsEntry = lastDCS {
            detection = ctcssEntry.sampleIndex >= dcsEntry.sampleIndex ? ctcss : dcs
        } else {
            detection = ctcss ?? dcs
        }
        let open: Bool
        switch configuration.squelch {
        case nil:
            open = true
        case .ctcss(let frequencyHz):
            open = ctcss.map { detection in
                guard case .ctcss(let detectedHz, _) = detection else { return false }
                return abs(detectedHz - frequencyHz) < 0.05
            } ?? false
        case .dcs(let code, let inverted):
            open = dcs.map { Self.matchesDCS($0, code: code, inverted: inverted) } ?? false
        }
        return NFMState(detection: detection, squelchOpen: open)
    }

    package func reset() {
        sampleIndex = 0
        ctcssPending.removeAll(keepingCapacity: true)
        ctcssCandidate = nil
        ctcssStreak = 0
        lastCTCSS = nil
        dcsLowPass = 0
        dcsMinimum = 0
        dcsMaximum = 0
        dcsLevelSamples = 0
        dcsMidpoint = 0
        for index in dcsPhases.indices { dcsPhases[index] = DCSPhase() }
        lastDCS = nil
    }

    private func processCTCSS(_ sample: Float) {
        ctcssPending.append(sample)
        guard ctcssPending.count == Self.ctcssBlockSamples else { return }
        defer { ctcssPending.removeAll(keepingCapacity: true) }
        guard sampleIndex >= Self.ctcssBlockSamples else { return }

        var energy = 0.0
        for value in ctcssPending { energy += Double(value * value) }
        guard energy > 1e-10 else {
            ctcssStreak = 0
            ctcssCandidate = nil
            return
        }

        var bestPower = 0.0
        var secondPower = 0.0
        var bestFrequency = 0.0
        let frequencies = NFMStandard.ctcssFrequenciesHz
        for start in stride(from: 0, to: frequencies.count, by: 8) {
            let end = min(start + 8, frequencies.count)
            var coefficient = SIMD8<Double>.zero
            for i in start..<end {
                coefficient[i - start] = 2 * cos(2 * Double.pi * frequencies[i] / Self.sampleRate)
            }
            let powers = goertzelPowers(coefficient, samples: ctcssPending)
            for i in start..<end {
                let power = powers[i - start]
                if power > bestPower {
                    secondPower = bestPower
                    bestPower = power
                    bestFrequency = frequencies[i]
                } else if power > secondPower {
                    secondPower = power
                }
            }
        }

        let meanSquare = energy / Double(ctcssPending.count)
        let toneFraction = bestPower / (Double(ctcssPending.count) * meanSquare)
        let separation = bestPower / max(secondPower, 1e-12)
        let confidence = min(1, toneFraction / 0.08) * min(1, log2(separation) / log2(3))
        guard confidence >= 0.45 else {
            ctcssStreak = 0
            ctcssCandidate = nil
            return
        }

        if let candidate = ctcssCandidate, abs(candidate.frequencyHz - bestFrequency) < 0.05 {
            ctcssStreak += 1
            ctcssCandidate = (bestFrequency, (candidate.confidence + confidence) / 2)
        } else {
            ctcssStreak = 1
            ctcssCandidate = (bestFrequency, confidence)
        }
        if ctcssStreak >= 2, let candidate = ctcssCandidate {
            lastCTCSS = (.ctcss(frequencyHz: candidate.frequencyHz, confidence: candidate.confidence), sampleIndex)
        }
    }

    // Independent recurrences across tones keep the original time order and precision.
    private func goertzelPowers(_ coefficient: SIMD8<Double>, samples: [Float]) -> SIMD8<Double> {
        var previous = SIMD8<Double>.zero
        var previousPrevious = SIMD8<Double>.zero
        for sample in samples {
            let current = Double(sample) + coefficient * previous - previousPrevious
            previousPrevious = previous
            previous = current
        }
        return previous * previous + previousPrevious * previousPrevious - coefficient * previous * previousPrevious
    }

    private func processDCS(_ sample: Float) {
        let alpha = 1 - exp(-2 * Double.pi * 250 / Self.sampleRate)
        dcsLowPass += alpha * (Double(sample) - dcsLowPass)
        dcsMinimum = min(dcsMinimum, dcsLowPass)
        dcsMaximum = max(dcsMaximum, dcsLowPass)
        dcsLevelSamples += 1
        let levelSamples = Int((Self.sampleRate / Self.dcsBitRate * 12).rounded())
        if dcsLevelSamples >= levelSamples {
            dcsMidpoint = (dcsMinimum + dcsMaximum) / 2
            dcsMinimum = dcsLowPass
            dcsMaximum = dcsLowPass
            dcsLevelSamples = 0
        }

        let samplesPerBit = Self.sampleRate / Self.dcsBitRate
        let centered = dcsLowPass - dcsMidpoint
        var best: (detection: NFMDetection, streak: Int, distance: Int)?
        for index in dcsPhases.indices {
            dcsPhases[index].accumulator += centered
            guard Double(sampleIndex) >= dcsPhases[index].nextBoundary else { continue }
            dcsPhases[index].nextBoundary += samplesPerBit
            let bit: UInt32 = dcsPhases[index].accumulator >= 0 ? 1 : 0
            dcsPhases[index].accumulator = 0
            dcsPhases[index].window = (dcsPhases[index].window >> 1) | (bit << 22)
            dcsPhases[index].bitsSeen += 1
            guard dcsPhases[index].bitsSeen >= Self.dcsBitsPerWord else { continue }
            guard let match = Self.nearestDCS(dcsPhases[index].window) else {
                dcsPhases[index].streak = 0
                dcsPhases[index].lastCode = nil
                continue
            }

            if dcsPhases[index].lastCode == match.code && dcsPhases[index].lastInverted == match.inverted {
                dcsPhases[index].streak += 1
            } else {
                dcsPhases[index].streak = 1
            }
            dcsPhases[index].lastCode = match.code
            dcsPhases[index].lastInverted = match.inverted
            guard dcsPhases[index].streak >= 16 else { continue }
            let confidence = Double(Self.dcsBitsPerWord - match.distance) / Double(Self.dcsBitsPerWord)
                * min(1, (dcsMaximum - dcsMinimum) / 0.02)
            let detection = NFMDetection.dcs(code: match.code, inverted: match.inverted, confidence: confidence)
            if let current = best {
                if dcsPhases[index].streak > current.streak
                    || (dcsPhases[index].streak == current.streak && match.distance < current.distance) {
                    best = (detection, dcsPhases[index].streak, match.distance)
                }
            } else {
                best = (detection, dcsPhases[index].streak, match.distance)
            }
        }
        if let best {
            lastDCS = (best.detection, sampleIndex)
        }
    }

    package static func nearestDCS(_ window: UInt32) -> (code: Int, inverted: Bool, distance: Int)? {
        guard window <= dcsMask else { return nil }
        let errors = dcsCorrections[syndrome(window)]
        guard let target = dcsTargets[Int((window ^ errors) & 0xfff)] else { return nil }
        return (target.code, target.inverted, errors.nonzeroBitCount)
    }

    // The 2,048 patterns of up to three flipped bits in a Golay(23,12) word
    // have distinct syndromes. This replaces a scan over all codes and phases.
    private static let dcsCorrections: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 2048)
        for i in 0..<dcsBitsPerWord {
            let one: UInt32 = 1 << i
            table[syndrome(one)] = one
            for j in 0..<i {
                let two = one | (1 << j)
                table[syndrome(two)] = two
                for k in 0..<j {
                    let three = two | (1 << k)
                    table[syndrome(three)] = three
                }
            }
        }
        return table
    }()

    private static func syndrome(_ word: UInt32) -> Int {
        Int((word >> 12) ^ parity(word & 0xfff))
    }

    private static func matchesDCS(_ detection: NFMDetection, code: Int, inverted: Bool) -> Bool {
        guard case .dcs(let detectedCode, let detectedInverted, _) = detection else { return false }
        let wanted = dcsCodeword(code) ^ (inverted ? dcsMask : 0)
        let observed = dcsCodeword(detectedCode) ^ (detectedInverted ? dcsMask : 0)
        var rotated = observed
        for _ in 0..<dcsBitsPerWord {
            if rotated == wanted { return true }
            rotated = (rotated >> 1) | ((rotated & 1) << 22)
        }
        return false
    }

    private static let dcsTargets: [DCSTarget?] = {
        var targets = [DCSTarget?](repeating: nil, count: 4096)
        for code in NFMStandard.dcsCodes {
            let word = dcsCodeword(code)
            var rotated = word
            for _ in 0..<dcsBitsPerWord {
                // The first standard alias wins, as in the original ordered search.
                for inverted in [false, true] {
                    let data = Int((inverted ? rotated ^ dcsMask : rotated) & 0xfff)
                    if targets[data] == nil { targets[data] = DCSTarget(code: code, inverted: inverted) }
                }
                rotated = (rotated >> 1) | ((rotated & 1) << 22)
            }
        }
        return targets
    }()

    /// Systematic Golay(23,12) encoding in on-air order: code bits 0...8,
    /// fixed 001 at bits 9...11, then parity bits 12...22.
    private static func dcsCodeword(_ code: Int) -> UInt32 {
        let octalValue = (code / 100 * 8 + code / 10 % 10) * 8 + code % 10
        let data = UInt32(octalValue) | (1 << 11)
        return data | (parity(data) << 12)
    }

    private static func parity(_ data: UInt32) -> UInt32 {
        var dividend = reverseBits(data, count: 12) << 11
        for degree in stride(from: 22, through: 11, by: -1) {
            if (dividend >> UInt32(degree)) & 1 != 0 {
                dividend ^= UInt32(0xAE3) << UInt32(degree - 11)
            }
        }
        return reverseBits(dividend & 0x7FF, count: 11)
    }

    private static func reverseBits(_ value: UInt32, count: Int) -> UInt32 {
        var value = value
        var result: UInt32 = 0
        for _ in 0..<count {
            result = (result << 1) | (value & 1)
            value >>= 1
        }
        return result
    }
}

private struct DCSTarget {
    var code: Int
    var inverted: Bool
}

private struct DCSPhase {
    var nextBoundary: Double
    var accumulator = 0.0
    var window: UInt32 = 0
    var bitsSeen = 0
    var streak = 0
    var lastCode: Int?
    var lastInverted = false

    init(firstBoundary: Double = 0) {
        nextBoundary = firstBoundary == 0 ? NFMDetector.sampleRate / NFMDetector.dcsBitRate : firstBoundary
    }
}
