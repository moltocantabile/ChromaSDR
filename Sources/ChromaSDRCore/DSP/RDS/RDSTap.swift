import Foundation

/// Coherently translates the real 57 kHz WFM subcarrier to complex DC and
/// decimates it to the rate expected by the clean-room RDS group decoder.
public final class RDSTap {
    public static let subcarrierFrequencyHz = 57_000.0
    public static let outputSampleRate = 4_750.0

    private let decoder = RDSDecoder(broadcast: true)
    private var inputRate: Double?
    private var preDecimator: CICDecimator?
    private var filter: PolyphaseComplexResampler?
    private var cosine = 1.0
    private var sine = 0.0
    private var stepCosine = 1.0
    private var stepSine = 0.0
    private var oscillatorSamples = 0

    public private(set) var state = RDSState()

    public init() {}

    public func process(_ multiplex: [Float], sampleRate: Double) {
        guard sampleRate.isFinite, sampleRate >= 96_000,
              multiplex.allSatisfy(\.isFinite) else {
            reset()
            return
        }
        if inputRate != sampleRate {
            reset()
            inputRate = sampleRate
            let factor = sampleRate > 256_000 ? max(2, Int((sampleRate / 256_000).rounded())) : 1
            preDecimator = factor > 1 ? CICDecimator(factor: factor, inputRate: sampleRate) : nil
            let processingRate = sampleRate / Double(factor)
            let step = 2 * Double.pi * Self.subcarrierFrequencyHz / processingRate
            stepCosine = cos(step)
            stepSine = sin(step)
            filter = PolyphaseComplexResampler(
                inputRate: processingRate,
                outputRate: Self.outputSampleRate,
                band: .init(cutoffHz: 2_400, minimumTapCount: 257)
            )
        }
        guard let filter else { return }
        var realMultiplex = multiplex
        if let preDecimator {
            var interleaved = [Float](repeating: 0, count: multiplex.count * 2)
            for (index, sample) in multiplex.enumerated() { interleaved[index * 2] = sample }
            let decimated = preDecimator.process(interleaved)
            realMultiplex = stride(from: 0, to: decimated.count, by: 2).map { decimated[$0] }
        }
        var baseband = [Float](repeating: 0, count: realMultiplex.count * 2)
        for (index, sample) in realMultiplex.enumerated() {
            baseband[index * 2] = Float(Double(sample) * cosine)
            baseband[index * 2 + 1] = Float(-Double(sample) * sine)
            let nextCosine = cosine * stepCosine - sine * stepSine
            sine = cosine * stepSine + sine * stepCosine
            cosine = nextCosine
            oscillatorSamples += 1
            if oscillatorSamples == 4_096 {
                let norm = hypot(cosine, sine)
                cosine /= norm
                sine /= norm
                oscillatorSamples = 0
            }
        }
        let output = filter.process(baseband)
        var interleaved = [Float](repeating: 0, count: output.real.count * 2)
        for index in output.real.indices {
            // Residuals from a decaying DC transient can clock spurious bits
            // even below one Float ULP at full scale. Keep the sample clock.
            let i = output.real[index]
            let q = output.imaginary[index]
            if i * i + q * q >= Float.ulpOfOne * Float.ulpOfOne {
                interleaved[index * 2] = i
                interleaved[index * 2 + 1] = q
            }
        }
        state = decoder.process(complex: interleaved, sampleRate: Self.outputSampleRate) ?? RDSState()
    }

    public func reset() {
        decoder.reset()
        inputRate = nil
        preDecimator = nil
        filter = nil
        cosine = 1
        sine = 0
        stepCosine = 1
        stepSine = 0
        oscillatorSamples = 0
        state = RDSState()
    }
}
