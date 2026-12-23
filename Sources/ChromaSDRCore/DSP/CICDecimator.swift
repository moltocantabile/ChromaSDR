import Foundation

/// Third-order CIC prefilters multi-megasample input before the expensive FIR.
/// At the decimated rate its passband droop is below 1 dB across WFM audio.
final class CICDecimator {
    let factor: Int
    private let normalization: Double
    private let dcFeedback: Double
    private var phase = 0
    private var previousInput = SIMD2<Double>.zero
    private var previousOutput = SIMD2<Double>.zero
    private var firstSum = SIMD2<Double>.zero
    private var secondSum = SIMD2<Double>.zero
    private var thirdSum = SIMD2<Double>.zero
    private var delays: [(SIMD2<Double>, SIMD2<Double>, SIMD2<Double>)]
    private var output: [Float] = []

    init(factor: Int, inputRate: Double) {
        self.factor = factor
        self.normalization = Double(factor * factor * factor)
        self.dcFeedback = exp(-2 * Double.pi * 20 / inputRate)
        self.delays = Array(repeating: (.zero, .zero, .zero), count: factor)
    }

    func process(_ samples: [Float]) -> [Float] {
        output.removeAll(keepingCapacity: true)
        if output.capacity < samples.count / factor * 2 + 2 {
            output.reserveCapacity(samples.count / factor * 2 + 2)
        }
        var index = 0
        while index < samples.count {
            let input = SIMD2(Double(samples[index]), Double(samples[index + 1]))
            let blocked = input - previousInput + dcFeedback * previousOutput
            previousInput = input
            previousOutput = blocked

            // Pair each integrator with its comb as a running sum over one
            // decimation interval. Unbounded floating-point integrators lose
            // small signals to cancellation during sustained reception.
            let delayed = delays[phase]
            firstSum += blocked - delayed.0
            secondSum += firstSum - delayed.1
            thirdSum += secondSum - delayed.2
            delays[phase] = (blocked, firstSum, secondSum)
            index += 2

            if phase == 0 {
                let value = thirdSum / normalization
                output.append(Float(value.x))
                output.append(Float(value.y))
            }
            phase += 1
            if phase == factor {
                phase = 0
            }
        }
        return output
    }
}
