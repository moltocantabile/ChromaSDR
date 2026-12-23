import Foundation

/// Optional receiver audio processing. The default leaves the legacy demodulator
/// output untouched.
public struct AudioDSPConfiguration: Sendable, Equatable {
    /// RMS level controller. Gain is limited to ±60 dB to bound silence/noise boost.
    public struct AutomaticGainControl: Sendable, Equatable {
        public var targetDBFS: Double
        public var attackSeconds: Double
        public var releaseSeconds: Double

        public init(
            targetDBFS: Double = -18,
            attackSeconds: Double = 0.01,
            releaseSeconds: Double = 0.25
        ) {
            self.targetDBFS = targetDBFS
            self.attackSeconds = attackSeconds
            self.releaseSeconds = releaseSeconds
        }
    }

    public struct ImpulseNoiseBlanker: Sendable, Equatable {
        /// Absolute complex-sample amplitude threshold. Keep this above the carrier.
        public var thresholdDBFS: Double

        public init(thresholdDBFS: Double = -3) {
            self.thresholdDBFS = thresholdDBFS
        }
    }

    /// Opt-in spectral noise subtraction. Reduction is the maximum per-bin
    /// attenuation; the floor prevents subtraction of very low-level audio.
    /// Standard adds 512 samples of delay. Music adds 2,048 samples in Weak FM.
    public struct NoiseReduction: Sendable, Equatable {
        public enum Profile: String, CaseIterable, Equatable, Sendable {
            case standard, music
        }

        public var reductionDB: Double
        public var noiseFloorDBFS: Double
        public var adaptationSeconds: Double
        public var profile: Profile

        public init(
            reductionDB: Double = 12,
            noiseFloorDBFS: Double = -70,
            adaptationSeconds: Double = 0.5,
            profile: Profile = .standard
        ) {
            self.reductionDB = reductionDB
            self.noiseFloorDBFS = noiseFloorDBFS
            self.adaptationSeconds = adaptationSeconds
            self.profile = profile
        }
    }

    /// Cutoffs at the final 48 kHz audio rate; nil disables the stage.
    public var lowPassHz: Double?
    public var highPassHz: Double?
    /// Zero disables the fixed-Q notch.
    public var notchHz: Double
    public var agc: AutomaticGainControl?
    public var impulseBlanker: ImpulseNoiseBlanker?
    public var noiseReduction: NoiseReduction?
    /// Narrow and deweight noisy WFM phase samples before extracting mono audio.
    public var weakFM: Bool

    public init(
        lowPassHz: Double? = nil,
        highPassHz: Double? = nil,
        notchHz: Double = 0,
        agc: AutomaticGainControl? = nil,
        impulseBlanker: ImpulseNoiseBlanker? = nil,
        noiseReduction: NoiseReduction? = nil,
        weakFM: Bool = false
    ) {
        self.lowPassHz = lowPassHz
        self.highPassHz = highPassHz
        self.notchHz = notchHz
        self.agc = agc
        self.impulseBlanker = impulseBlanker
        self.noiseReduction = noiseReduction
        self.weakFM = weakFM
    }

    public func validate() throws {
        if let lowPassHz {
            try Self.validateCutoff(lowPassHz, error: .invalidLowPassHz(lowPassHz))
        }
        if let highPassHz {
            try Self.validateCutoff(highPassHz, error: .invalidHighPassHz(highPassHz))
        }
        if let lowPassHz, let highPassHz, highPassHz >= lowPassHz {
            throw AudioDSPError.invalidBandOrder(highPassHz: highPassHz, lowPassHz: lowPassHz)
        }
        if notchHz != 0 {
            try Self.validateCutoff(notchHz, error: .invalidNotchHz(notchHz))
        }
        if let agc {
            guard agc.targetDBFS.isFinite, (-120...0).contains(agc.targetDBFS) else {
                throw AudioDSPError.invalidAGCTargetDBFS(agc.targetDBFS)
            }
            guard agc.attackSeconds.isFinite, agc.attackSeconds > 0 else {
                throw AudioDSPError.invalidAGCAttackSeconds(agc.attackSeconds)
            }
            guard agc.releaseSeconds.isFinite, agc.releaseSeconds > 0 else {
                throw AudioDSPError.invalidAGCReleaseSeconds(agc.releaseSeconds)
            }
        }
        if let impulseBlanker {
            let threshold = impulseBlanker.thresholdDBFS
            guard threshold.isFinite, (-120...0).contains(threshold) else {
                throw AudioDSPError.invalidBlankerThresholdDBFS(threshold)
            }
        }
        if let noiseReduction {
            guard noiseReduction.reductionDB.isFinite, (0...24).contains(noiseReduction.reductionDB) else {
                throw AudioDSPError.invalidNoiseReductionDB(noiseReduction.reductionDB)
            }
            guard noiseReduction.noiseFloorDBFS.isFinite, (-120...0).contains(noiseReduction.noiseFloorDBFS) else {
                throw AudioDSPError.invalidNoiseReductionFloorDBFS(noiseReduction.noiseFloorDBFS)
            }
            guard noiseReduction.adaptationSeconds.isFinite,
                  (0.01...10).contains(noiseReduction.adaptationSeconds) else {
                throw AudioDSPError.invalidNoiseReductionAdaptationSeconds(noiseReduction.adaptationSeconds)
            }
        }
    }

    // Weak FM runs in the discriminator, before this audio processor.
    package var isPassthrough: Bool {
        lowPassHz == nil && highPassHz == nil && notchHz == 0
            && agc == nil && impulseBlanker == nil && noiseReduction == nil
    }

    private static func validateCutoff(_ value: Double, error: AudioDSPError) throws {
        guard value.isFinite, value > 0, value < Self.sampleRate / 2 else {
            throw error
        }
    }

    private static let sampleRate = 48_000.0
}

public enum AudioDSPError: Error, Sendable, Equatable, CustomStringConvertible, LocalizedError {
    case invalidLowPassHz(Double)
    case invalidHighPassHz(Double)
    case invalidNotchHz(Double)
    case invalidBandOrder(highPassHz: Double, lowPassHz: Double)
    case invalidAGCTargetDBFS(Double)
    case invalidAGCAttackSeconds(Double)
    case invalidAGCReleaseSeconds(Double)
    case invalidBlankerThresholdDBFS(Double)
    case invalidNoiseReductionDB(Double)
    case invalidNoiseReductionFloorDBFS(Double)
    case invalidNoiseReductionAdaptationSeconds(Double)

    public var description: String {
        switch self {
        case .invalidLowPassHz(let value):
            "Low-pass cutoff must be finite and between 0 and 24,000 Hz: \(value)"
        case .invalidHighPassHz(let value):
            "High-pass cutoff must be finite and between 0 and 24,000 Hz: \(value)"
        case .invalidNotchHz(let value):
            "Notch frequency must be 0 (off) or finite and between 0 and 24,000 Hz: \(value)"
        case .invalidBandOrder(let highPassHz, let lowPassHz):
            "High-pass cutoff must be below the low-pass cutoff: \(highPassHz) >= \(lowPassHz) Hz"
        case .invalidAGCTargetDBFS(let value):
            "AGC target must be finite and between -120 and 0 dBFS: \(value)"
        case .invalidAGCAttackSeconds(let value):
            "AGC attack must be finite and positive: \(value) seconds"
        case .invalidAGCReleaseSeconds(let value):
            "AGC release must be finite and positive: \(value) seconds"
        case .invalidBlankerThresholdDBFS(let value):
            "Blanker threshold must be finite and between -120 and 0 dBFS: \(value)"
        case .invalidNoiseReductionDB(let value):
            "Noise reduction must be finite and between 0 and 24 dB: \(value)"
        case .invalidNoiseReductionFloorDBFS(let value):
            "Noise floor must be finite and between -120 and 0 dBFS: \(value)"
        case .invalidNoiseReductionAdaptationSeconds(let value):
            "Noise adaptation must be finite and between 0.01 and 10 seconds: \(value)"
        }
    }

    public var errorDescription: String? { description }
}

/// Serial, allocation-conscious processing used by one Demodulator instance.
package final class AudioDSP {
    private static let sampleRate = 48_000.0
    private static let maximumGainDB = 60.0

    private let highPassHz: Double?
    private let lowPassHz: Double?
    private let notchHz: Double?
    private var highPassFilters: [Biquad] = []
    private var lowPassFilters: [Biquad] = []
    private var notchFilters: [Biquad] = []
    private var filterChannelCount = 0
    private var blankerThresholdPower: Float?
    private var previousI: Float = 0
    private var previousQ: Float = 0
    private var blankedSamples: [Float] = []
    private let noiseReduction: AudioNoiseReduction?
    var warmupFrames: Int { noiseReduction?.warmupFrames ?? 0 }

    private var agcTargetPower: Double?
    private var agcPowerCoefficient: Double = 0
    private var agcAttackCoefficient: Double = 0
    private var agcReleaseCoefficient: Double = 0
    private var agcPower = 0.0
    private var agcGainDB = 0.0

    package init(configuration: AudioDSPConfiguration) {
        highPassHz = configuration.highPassHz
        lowPassHz = configuration.lowPassHz
        notchHz = configuration.notchHz == 0 ? nil : configuration.notchHz
        if let thresholdDBFS = configuration.impulseBlanker?.thresholdDBFS {
            let threshold = Float(pow(10, thresholdDBFS / 20))
            blankerThresholdPower = threshold * threshold
        }
        noiseReduction = configuration.noiseReduction.flatMap {
            AudioNoiseReduction(configuration: $0, weakFM: configuration.weakFM)
        }
        if let agc = configuration.agc {
            agcTargetPower = pow(10, agc.targetDBFS / 10)
            agcPowerCoefficient = coefficient(seconds: 0.01)
            agcAttackCoefficient = coefficient(seconds: agc.attackSeconds)
            agcReleaseCoefficient = coefficient(seconds: agc.releaseSeconds)
        }
    }

    /// Returns the input unchanged unless an impulse is found. Blanking replaces
    /// the offending complex sample with the last accepted sample, without lookahead.
    package func processIQ(_ samples: [Float]) -> [Float] {
        guard let blankerThresholdPower else { return samples }
        var copied = false
        var index = 0
        while index < samples.count {
            let i = samples[index]
            let q = samples[index + 1]
            if i * i + q * q > blankerThresholdPower {
                if !copied {
                    blankedSamples.removeAll(keepingCapacity: true)
                    blankedSamples.append(contentsOf: samples)
                    copied = true
                }
                blankedSamples[index] = previousI
                blankedSamples[index + 1] = previousQ
            } else {
                previousI = i
                previousQ = q
            }
            index += 2
        }
        return copied ? blankedSamples : samples
    }

    package func processAudio(_ samples: inout [Float], channelCount: Int = 1, weakFMDepth: [Float] = []) {
        guard channelCount > 0, samples.count.isMultiple(of: channelCount) else { return }
        noiseReduction?.process(&samples, channelCount: channelCount, weakFMDepth: weakFMDepth)
        prepareFilters(channelCount: channelCount)
        for index in samples.indices {
            let channel = channelCount == 1 ? 0 : index % channelCount
            var value = Double(samples[index])
            if !highPassFilters.isEmpty {
                value = highPassFilters[channel].process(value)
            }
            if !lowPassFilters.isEmpty {
                value = lowPassFilters[channel].process(value)
            }
            if !notchFilters.isEmpty {
                value = notchFilters[channel].process(value)
            }
            if let agcTargetPower {
                let power = value * value
                // Symmetric RMS estimation keeps attack/release from biasing sine level.
                agcPower += agcPowerCoefficient * (power - agcPower)
                let desiredGainDB = min(
                    Self.maximumGainDB,
                    max(-Self.maximumGainDB, 10 * log10(agcTargetPower / max(agcPower, 1e-12)))
                )
                let gainCoefficient = desiredGainDB < agcGainDB
                    ? agcAttackCoefficient : agcReleaseCoefficient
                agcGainDB += gainCoefficient * (desiredGainDB - agcGainDB)
                value *= pow(10, agcGainDB / 20)
            }
            samples[index] = Float(value)
        }
    }

    private func prepareFilters(channelCount: Int) {
        guard filterChannelCount != channelCount else { return }
        filterChannelCount = channelCount
        highPassFilters = highPassHz.map { frequency in
            (0..<channelCount).map { _ in Biquad(frequencyHz: frequency, kind: .highPass) }
        } ?? []
        lowPassFilters = lowPassHz.map { frequency in
            (0..<channelCount).map { _ in Biquad(frequencyHz: frequency, kind: .lowPass) }
        } ?? []
        notchFilters = notchHz.map { frequency in
            (0..<channelCount).map { _ in Biquad(frequencyHz: frequency, kind: .notch) }
        } ?? []
    }

    private func coefficient(seconds: Double) -> Double {
        1 - exp(-1 / (Self.sampleRate * seconds))
    }
}

/// Memoryless final-stage limiter. The linear knee and tanh curve meet with
/// continuous slope, while the output approaches but never exceeds full scale.
package enum AudioLimiter {
    private static let knee = 0.8

    package static func process(_ sample: Float) -> Float {
        let value = Double(sample)
        let magnitude = abs(value)
        guard magnitude > Self.knee else { return sample }
        let excess = (magnitude - Self.knee) / (1 - Self.knee)
        let limited = Self.knee + (1 - Self.knee) * tanh(excess)
        return Float(value < 0 ? -limited : limited)
    }

    package static func process(_ samples: inout [Float]) {
        for index in samples.indices {
            samples[index] = process(samples[index])
        }
    }
}

private struct Biquad {
    enum Kind {
        case lowPass
        case highPass
        case notch
    }

    private let b0: Double
    private let b1: Double
    private let b2: Double
    private let a1: Double
    private let a2: Double
    private var state1 = 0.0
    private var state2 = 0.0

    init(frequencyHz: Double, kind: Kind) {
        let angle = 2 * Double.pi * frequencyHz / 48_000
        let cosine = cos(angle)
        let q = kind == .notch ? 10 : 1 / sqrt(2)
        let alpha = sin(angle) / (2 * q)

        let rawB0: Double
        let rawB1: Double
        let rawB2: Double
        let rawA0: Double
        let rawA1: Double
        let rawA2: Double
        switch kind {
        case .lowPass:
            rawB0 = (1 - cosine) / 2
            rawB1 = 1 - cosine
            rawB2 = rawB0
            rawA0 = 1 + alpha
            rawA1 = -2 * cosine
            rawA2 = 1 - alpha
        case .highPass:
            rawB0 = (1 + cosine) / 2
            rawB1 = -(1 + cosine)
            rawB2 = rawB0
            rawA0 = 1 + alpha
            rawA1 = -2 * cosine
            rawA2 = 1 - alpha
        case .notch:
            rawB0 = 1
            rawB1 = -2 * cosine
            rawB2 = 1
            rawA0 = 1 + alpha
            rawA1 = -2 * cosine
            rawA2 = 1 - alpha
        }
        b0 = rawB0 / rawA0
        b1 = rawB1 / rawA0
        b2 = rawB2 / rawA0
        a1 = rawA1 / rawA0
        a2 = rawA2 / rawA0
    }

    mutating func process(_ input: Double) -> Double {
        let output = b0 * input + state1
        state1 = b1 * input - a1 * output + state2
        state2 = b2 * input - a2 * output
        return output
    }
}
