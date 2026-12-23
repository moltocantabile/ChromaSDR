import Foundation

public struct WFMStereoStatus: Sendable, Equatable {
    public let isLocked: Bool
    public let pilotPresent: Bool
    public let blend: Float
    public let pilotLevel: Float
    public let pilotFrequencyHz: Double
    /// Weak FM's strongest bin within 5 Hz of 19 kHz relative to nearby bins.
    /// This is a spectral contrast measurement, independent of stereo acquisition.
    public let pilotContrastDB: Double?

    public init(
        isLocked: Bool = false,
        pilotPresent: Bool = false,
        blend: Float = 0,
        pilotLevel: Float = 0,
        pilotFrequencyHz: Double = 19_000,
        pilotContrastDB: Double? = nil
    ) {
        self.isLocked = isLocked
        self.pilotPresent = pilotPresent
        self.blend = blend
        self.pilotLevel = pilotLevel
        self.pilotFrequencyHz = pilotFrequencyHz
        self.pilotContrastDB = pilotContrastDB
    }
}

/// Measure the discriminator multiplex before the mono low-pass removes the pilot.
final class WeakFMPilotMeter {
    private let stepCosine: Double
    private let stepSine: Double
    private let samplesPerBlock: Int
    private let blockCount: Int
    private var oscillator = SIMD2<Double>(1, 0)
    private var sum = SIMD2<Double>.zero
    private var integral = SIMD2<Double>.zero
    private var previousTail = SIMD2<Double>.zero
    private var count = 0
    private var blocks: [SIMD2<Double>] = []
    private(set) var contrastDB: Double?

    init(sampleRate: Double) {
        let step = -2 * Double.pi * 19_000 / sampleRate
        stepCosine = cos(step)
        stepSine = sin(step)
        samplesPerBlock = Int((sampleRate / 1_000).rounded())
        blockCount = Int((2 * sampleRate / Double(samplesPerBlock)).rounded())
        blocks.reserveCapacity(blockCount)
    }

    func process(_ multiplex: [Float]) {
        // Mix once at the actual discriminator rate. Only retain 1 ms complex sums.
        for sample in multiplex {
            sum += oscillator * Double(sample)
            integral += sum
            oscillator = SIMD2(oscillator.x * stepCosine - oscillator.y * stepSine,
                               oscillator.x * stepSine + oscillator.y * stepCosine)
            count += 1
            guard count == samplesPerBlock else { continue }
            // A triangular average rejects tones near the decimator's 1 kHz images.
            let size = Double(samplesPerBlock)
            let hann = 0.5 - 0.5 * cos(2 * Double.pi * Double(blocks.count) / Double(blockCount))
            blocks.append((previousTail + integral) * (hann / size))
            previousTail = sum * size - integral
            count = 0
            sum = .zero
            integral = .zero
            if blocks.count == blockCount {
                // A 2 s window gives 0.5 Hz bins. Leave a guard between the peak and its reference.
                var peak = 0.0
                var reference = 0.0
                for bin in -10...10 { peak = max(peak, power(bin)) }
                for bin in 20...60 { reference += power(bin) + power(-bin) }
                // Avoid amplifying roundoff on quiet multiplexes. A unit cosine has gain N/4.
                let floor = pow(Double(blockCount * samplesPerBlock) * 0.0004 / 4, 2)
                contrastDB = 10 * log10(max(floor, peak) / max(floor, reference / 82))
                blocks.removeAll(keepingCapacity: true)
                oscillator = SIMD2(1, 0)
                previousTail = .zero
            }
        }
    }

    private func power(_ bin: Int) -> Double {
        let step = 2 * Double.pi * Double(bin) / Double(blockCount)
        let c = cos(step), s = sin(step)
        var x = 0.0, y = 0.0
        for block in blocks {
            (x, y) = (x * c - y * s + block.x, x * s + y * c + block.y)
        }
        return x * x + y * y
    }
}

/// Recover stereo from the 96 kHz WFM discriminator output.
public final class WFMStereoDecoder {
    public static let inputSampleRate = 96_000.0
    public static let outputSampleRate = 48_000.0

    private static let pilotFrequencyHz = 19_000.0
    private static let maximumPilotOffsetHz = 2_000.0
    private static let acquirePilotLevel: Float = 0.03
    private static let releasePilotLevel: Float = 0.008
    private static let acquireSamples = 4_800
    private static let releaseSamples = 24_000
    private static let blendAttackCoefficient = Float(1 - exp(-1 / (96_000 * 0.02)))
    private static let blendReleaseCoefficient = Float(1 - exp(-1 / (96_000 * 0.08)))
    private static let phaseStep = 2 * Double.pi / 96_000
    private static let nominalStep = phaseStep * 19_000
    private static let nominalStepCosine = cos(nominalStep)
    private static let nominalStepSine = sin(nominalStep)
    private static let pilotFilterHalfSpan = 64.0
    private static let pilotPhaseCorrection = 2 * Double.pi * 19_000 * pilotFilterHalfSpan / 96_000
    private static let pilotCorrectionCosine = cos(pilotPhaseCorrection)
    private static let pilotCorrectionSine = sin(pilotPhaseCorrection)
    private static let dcFeedback = Float(exp(-2 * Double.pi * 20 / 48_000))
    private static let deemphasisFeedback = Float(exp(-2 * Double.pi * 2_122 / 48_000))

    private var pilotFilter: PolyphaseComplexResampler
    private var audioFilter: PolyphaseComplexResampler
    private var referenceCosine = 1.0
    private var referenceSine = 0.0
    private var offsetCosine = 1.0
    private var offsetSine = 0.0
    private var oscillatorSamples = 0
    private var frequencyHz: Double = 19_000
    private var estimatedFrequencyHz: Double = 19_000
    private var previousPilotReal: Double = 0
    private var previousPilotImaginary: Double = 0
    private var hasPreviousPilot = false
    private var pilotInPhase = 0.0
    private var pilotQuadrature = 0.0
    private var pilotPower = 0.0
    private var goodSamples = 0
    private var weakSamples = 0
    private var locked = false
    private var blend: Float = 0
    private var blendHistory: [Float] = []

    private var sumPreviousInput: Float = 0
    private var sumPreviousOutput: Float = 0
    private var differencePreviousInput: Float = 0
    private var differencePreviousOutput: Float = 0
    private var sumDeemphasisPreviousOutput: Float = 0
    private var differenceDeemphasisPreviousOutput: Float = 0

    public private(set) var status = WFMStereoStatus()

    public init() {
        pilotFilter = PolyphaseComplexResampler(
            inputRate: Self.inputSampleRate,
            outputRate: Self.inputSampleRate,
            band: .init(cutoffHz: 2_000, centerHz: Self.pilotFrequencyHz, minimumTapCount: 129)
        )
        audioFilter = PolyphaseComplexResampler(
            inputRate: Self.inputSampleRate,
            outputRate: Self.outputSampleRate,
            band: .init(cutoffHz: 20_000, minimumTapCount: 193)
        )
    }

    public func reset() {
        pilotFilter = PolyphaseComplexResampler(
            inputRate: Self.inputSampleRate,
            outputRate: Self.inputSampleRate,
            band: .init(cutoffHz: 2_000, centerHz: Self.pilotFrequencyHz, minimumTapCount: 129)
        )
        audioFilter = PolyphaseComplexResampler(
            inputRate: Self.inputSampleRate,
            outputRate: Self.outputSampleRate,
            band: .init(cutoffHz: 20_000, minimumTapCount: 193)
        )
        referenceCosine = 1
        referenceSine = 0
        offsetCosine = 1
        offsetSine = 0
        oscillatorSamples = 0
        frequencyHz = Self.pilotFrequencyHz
        estimatedFrequencyHz = Self.pilotFrequencyHz
        previousPilotReal = 0
        previousPilotImaginary = 0
        hasPreviousPilot = false
        pilotInPhase = 0
        pilotQuadrature = 0
        pilotPower = 0
        goodSamples = 0
        weakSamples = 0
        locked = false
        blend = 0
        blendHistory.removeAll(keepingCapacity: true)
        sumPreviousInput = 0
        sumPreviousOutput = 0
        differencePreviousInput = 0
        differencePreviousOutput = 0
        sumDeemphasisPreviousOutput = 0
        differenceDeemphasisPreviousOutput = 0
        status = WFMStereoStatus()
    }

    public func process(_ multiplex: [Float]) -> AudioBuffer {
        guard !multiplex.isEmpty, multiplex.allSatisfy({ $0.isFinite }) else {
            reset()
            return AudioBuffer(samples: [], sampleRate: Self.outputSampleRate, channelLayout: .stereo)
        }

        var baseband = [Float](repeating: 0, count: multiplex.count * 2)
        for index in multiplex.indices {
            baseband[index * 2] = multiplex[index]
        }
        let pilot = pilotFilter.process(baseband)
        blendHistory.removeAll(keepingCapacity: true)
        blendHistory.reserveCapacity((multiplex.count + 1) / 2)

        var pilotLevel: Float = 0
        var pilotPresent = false
        for index in multiplex.indices {
            // The complex pilot FIR adds -(f - 19 kHz) × groupDelay phase.
            let subcarrierBaseCosine = referenceCosine * referenceCosine - referenceSine * referenceSine
            let subcarrierBaseSine = 2 * referenceCosine * referenceSine
            let subcarrierCosine = subcarrierBaseCosine * offsetCosine
                - subcarrierBaseSine * offsetSine
            let filteredReal = Double(pilot.real[index])
            let filteredImaginary = Double(pilot.imaginary[index])
            let pilotReal = filteredReal * Self.pilotCorrectionCosine
                - filteredImaginary * Self.pilotCorrectionSine
            let pilotImaginary = filteredReal * Self.pilotCorrectionSine
                + filteredImaginary * Self.pilotCorrectionCosine
            let pilotAmplitude = hypot(pilotReal, pilotImaginary)
            if hasPreviousPilot, pilotAmplitude >= Double(Self.releasePilotLevel / 2) {
                let cross = pilotImaginary * previousPilotReal - pilotReal * previousPilotImaginary
                let dot = pilotReal * previousPilotReal + pilotImaginary * previousPilotImaginary
                let measuredHz = atan2(cross, dot) * Self.inputSampleRate / (2 * Double.pi)
                if abs(measuredHz - Self.pilotFrequencyHz) <= Self.maximumPilotOffsetHz {
                    estimatedFrequencyHz += 0.002 * (measuredHz - estimatedFrequencyHz)
                }
            }
            previousPilotReal = pilotReal
            previousPilotImaginary = pilotImaginary
            hasPreviousPilot = true

            let inPhase = pilotReal * referenceCosine + pilotImaginary * referenceSine
            let quadrature = pilotImaginary * referenceCosine - pilotReal * referenceSine
            let phaseError = atan2(quadrature, inPhase)
            // A vacant channel can have plenty of noise in the pilot passband.
            // Require the tracked tone to carry at least half of that band's power.
            pilotInPhase += 0.002 * (inPhase - pilotInPhase)
            pilotQuadrature += 0.002 * (quadrature - pilotQuadrature)
            pilotPower += 0.002 * (pilotAmplitude * pilotAmplitude - pilotPower)
            let coherentPower = pilotInPhase * pilotInPhase + pilotQuadrature * pilotQuadrature
            pilotLevel = Float(2 * sqrt(coherentPower))
            pilotPresent = coherentPower >= 0.5 * pilotPower && pilotLevel >= Self.releasePilotLevel

            let previousFrequencyHz = frequencyHz
            if locked {
                frequencyHz += 0.000_065 * phaseError
            } else {
                frequencyHz += 0.02 * (estimatedFrequencyHz - frequencyHz)
            }
            frequencyHz = min(max(frequencyHz, Self.pilotFrequencyHz - Self.maximumPilotOffsetHz),
                              Self.pilotFrequencyHz + Self.maximumPilotOffsetHz)
            let previousReferenceCosine = referenceCosine
            referenceCosine = referenceCosine * Self.nominalStepCosine
                - referenceSine * Self.nominalStepSine
            referenceSine = previousReferenceCosine * Self.nominalStepSine
                + referenceSine * Self.nominalStepCosine
            let phaseCorrection = Self.phaseStep * (frequencyHz - Self.pilotFrequencyHz)
                + (locked ? 0.016 * phaseError : 0)
            Self.rotateSmall(&referenceCosine, &referenceSine, angle: phaseCorrection)
            let offsetDelta = 2 * (frequencyHz - previousFrequencyHz) * Self.phaseStep
                * Self.pilotFilterHalfSpan
            Self.rotateSmall(&offsetCosine, &offsetSine, angle: offsetDelta)
            oscillatorSamples += 1
            if oscillatorSamples == 4_096 {
                let referenceNorm = hypot(referenceCosine, referenceSine)
                referenceCosine /= referenceNorm
                referenceSine /= referenceNorm
                let offsetNorm = hypot(offsetCosine, offsetSine)
                offsetCosine /= offsetNorm
                offsetSine /= offsetNorm
                oscillatorSamples = 0
            }

            if locked {
                weakSamples = pilotPresent ? 0 : weakSamples + 1
                if weakSamples >= Self.releaseSamples {
                    locked = false
                    goodSamples = 0
                }
            } else {
                goodSamples = pilotPresent && pilotLevel >= Self.acquirePilotLevel ? goodSamples + 1 : 0
                if goodSamples >= Self.acquireSamples {
                    locked = true
                    weakSamples = 0
                }
            }
            let blendCoefficient = locked ? Self.blendAttackCoefficient : Self.blendReleaseCoefficient
            let targetBlend: Float = locked ? 1 : 0
            blend += (targetBlend - blend) * blendCoefficient
            if abs(targetBlend - blend) < 0.000_001 { blend = targetBlend }
            // The 2:1 audio filter keeps its phase across odd-sized chunks.
            if !oscillatorSamples.isMultiple(of: 2) { blendHistory.append(blend) }

            baseband[index * 2] = Float(2 * Double(multiplex[index]) * subcarrierCosine)
            baseband[index * 2 + 1] = multiplex[index]
        }
        // The identical real filters pack sum into Q and difference into I.
        let filteredAudio = audioFilter.process(baseband)
        let difference = filteredAudio.real
        let sum = filteredAudio.imaginary
        var samples = [Float](repeating: 0, count: sum.count * 2)

        for index in sum.indices {
            let blockedSum = sum[index] - sumPreviousInput + Self.dcFeedback * sumPreviousOutput
            sumPreviousInput = sum[index]
            sumPreviousOutput = blockedSum
            let blockedDifference = difference[index] - differencePreviousInput
                + Self.dcFeedback * differencePreviousOutput
            differencePreviousInput = difference[index]
            differencePreviousOutput = blockedDifference

            let emphasizedSum = Self.deemphasisFeedback * sumDeemphasisPreviousOutput
                + (1 - Self.deemphasisFeedback) * blockedSum
            sumDeemphasisPreviousOutput = emphasizedSum
            let emphasizedDifference = Self.deemphasisFeedback * differenceDeemphasisPreviousOutput
                + (1 - Self.deemphasisFeedback) * blockedDifference
            differenceDeemphasisPreviousOutput = emphasizedDifference

            // blend 0 is the legacy dual-mono sum; blend 1 is (sum ± difference) / 2.
            let frameBlend = blendHistory[index]
            let commonGain = 1 - 0.5 * frameBlend
            let differenceGain = 0.5 * frameBlend
            samples[index * 2] = commonGain * emphasizedSum + differenceGain * emphasizedDifference
            samples[index * 2 + 1] = commonGain * emphasizedSum - differenceGain * emphasizedDifference
        }

        status = WFMStereoStatus(
            isLocked: locked,
            pilotPresent: pilotPresent,
            blend: blend,
            pilotLevel: pilotLevel,
            pilotFrequencyHz: frequencyHz
        )
        return AudioBuffer(samples: samples, sampleRate: Self.outputSampleRate, channelLayout: .stereo)
    }

    private static func rotateSmall(_ cosine: inout Double, _ sine: inout Double, angle: Double) {
        let square = angle * angle
        let sineAngle = angle * (1 - square * (1.0 / 6 - square * (1.0 / 120 - square / 5_040)))
        let cosineAngle = 1 - square * (0.5 - square * (1.0 / 24 - square * (1.0 / 720 - square / 40_320)))
        let previousCosine = cosine
        cosine = cosine * cosineAngle - sine * sineAngle
        sine = previousCosine * sineAngle + sine * cosineAngle
    }
}
