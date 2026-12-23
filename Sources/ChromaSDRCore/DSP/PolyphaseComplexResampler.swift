import Accelerate
import Foundation

/// Streaming windowed-sinc resampler. Fractional output positions are represented
/// by a phase accumulator, so splitting input buffers does not reset the clock.
package final class PolyphaseComplexResampler {
    struct Bandpass {
        var cutoffHz: Double
        var centerHz: Double = 0
        var minimumTapCount: Int = 65
    }

    private let phaseCount: Int
    private let tapCount: Int
    private let stride: Int
    private let fractionalStep: Double
    private let tapsReal: [Float]
    private let tapsImaginary: [Float]
    private var historyReal: [Float]
    private var historyImaginary: [Float]

    private var nextIndex = 0
    private var phase = 0.0
    private var outputReal: [Float] = []
    private var outputImaginary: [Float] = []

    init(inputRate: Double, outputRate: Double, band: Bandpass) {
        let ratio = inputRate / outputRate
        let requestedTaps = max(65, Int((ratio * 16).rounded(.up)), band.minimumTapCount)
        self.tapCount = requestedTaps.isMultiple(of: 2) ? requestedTaps + 1 : requestedTaps

        var phases = 64
        while phases < Int(ratio * 2) && phases < 256 {
            phases *= 2
        }
        self.phaseCount = phases
        self.stride = Int(ratio)
        self.fractionalStep = ratio - Double(stride)

        let cutoff = min(max(band.cutoffHz / inputRate, 0.000_001), 0.499)
        let center = 2 * Double.pi * band.centerHz / inputRate
        let halfSpan = Double(tapCount - 1) / 2
        var real = [Float]()
        var imaginary = [Float]()
        real.reserveCapacity(phases * tapCount)
        if center != 0 { imaginary.reserveCapacity(phases * tapCount) }

        for phaseIndex in 0..<phases {
            let offset = Double(phaseIndex) / Double(phases)
            var sumAmplitude = 0.0
            var phaseReal = [Double](repeating: 0, count: tapCount)
            var phaseImaginary = [Double](repeating: 0, count: center == 0 ? 0 : tapCount)
            for tap in 0..<tapCount {
                let position = Double(tap) - halfSpan + offset
                let argument = 2 * Double.pi * cutoff * position
                let sinc = abs(argument) < 1e-12 ? 1.0 : sin(argument) / argument
                let window = 0.5 + 0.5 * cos(Double.pi * position / (halfSpan + 0.5))
                let amplitude = 2 * cutoff * sinc * window
                if center == 0 {
                    phaseReal[tap] = amplitude
                } else {
                    phaseReal[tap] = amplitude * cos(center * position)
                    phaseImaginary[tap] = amplitude * sin(center * position)
                }
                sumAmplitude += amplitude
            }
            let gain = 1 / max(sumAmplitude, 1e-12)
            // Store each phase oldest first for a forward pass over I/Q.
            for tap in (0..<tapCount).reversed() {
                real.append(Float(phaseReal[tap] * gain))
                if center != 0 { imaginary.append(Float(phaseImaginary[tap] * gain)) }
            }
        }
        self.tapsReal = real
        self.tapsImaginary = imaginary
        self.historyReal = [Float](repeating: 0, count: tapCount - 1)
        self.historyImaginary = [Float](repeating: 0, count: tapCount - 1)
    }

    package convenience init(inputRate: Double, outputRate: Double, cutoffHz: Double,
                             centerHz: Double = 0, minimumTapCount: Int = 65) {
        self.init(inputRate: inputRate, outputRate: outputRate,
                  band: Bandpass(cutoffHz: cutoffHz, centerHz: centerHz, minimumTapCount: minimumTapCount))
        // TX playback uses centered filtering so a short file starts at sample zero.
        nextIndex = (tapCount - 1) / 2
    }

    package func process(_ samples: [Float]) -> (real: [Float], imaginary: [Float]) {
        outputReal.removeAll(keepingCapacity: true)
        outputImaginary.removeAll(keepingCapacity: true)
        guard !samples.isEmpty, samples.count.isMultiple(of: 2) else { return (outputReal, outputImaginary) }
        let ratio = Double(stride) + fractionalStep
        let capacity = Int(Double(samples.count / 2) / ratio) + 2
        if outputReal.capacity < capacity {
            outputReal.reserveCapacity(capacity)
            outputImaginary.reserveCapacity(capacity)
        }

        // Keep tapCount - 1 previous samples at the front of each split channel.
        // Cap the scratch space even when replay passes a whole recording at once.
        let frames = samples.count / 2
        let blockSize = min(frames, 32_768)
        let prefix = tapCount - 1
        let extra = prefix + blockSize - historyReal.count
        if extra > 0 {
            historyReal.append(contentsOf: repeatElement(0, count: extra))
            historyImaginary.append(contentsOf: repeatElement(0, count: extra))
        }
        samples.withUnsafeBufferPointer { interleaved in
            interleaved.withMemoryRebound(to: DSPComplex.self) { input in
                processBlocks(input, blockSize: blockSize)
            }
        }
        return (outputReal, outputImaginary)
    }

    private func processBlocks(_ input: UnsafeBufferPointer<DSPComplex>, blockSize: Int) {
        let prefix = tapCount - 1
        historyReal.withUnsafeMutableBufferPointer { re in
            historyImaginary.withUnsafeMutableBufferPointer { im in
                guard let source = input.baseAddress, let i = re.baseAddress, let q = im.baseAddress else { return }
                var split = DSPSplitComplex(realp: i + prefix, imagp: q + prefix)
                var start = 0
                while start < input.count {
                    let count = min(blockSize, input.count - start)
                    vDSP_ctoz(source + start, 2, &split, 1, vDSP_Length(count))
                    filter(i: i, q: q, count: count)
                    i.update(from: i + count, count: prefix)
                    q.update(from: q + count, count: prefix)
                    start += count
                }
            }
        }
    }

    private func filter(i: UnsafePointer<Float>, q: UnsafePointer<Float>, count: Int) {
        tapsReal.withUnsafeBufferPointer { real in
            tapsImaginary.withUnsafeBufferPointer { imaginary in
                guard let taps = real.baseAddress else { return }
                while nextIndex < count {
                    let phaseIndex = min(phaseCount - 1, Int(phase * Double(phaseCount)))
                    let offset = phaseIndex * tapCount
                    let x = i + nextIndex
                    let y = q + nextIndex
                    var valueReal: Float = 0
                    var valueImaginary: Float = 0
                    vDSP_dotpr2(x, 1, y, 1, taps + offset, 1,
                                &valueReal, &valueImaginary, vDSP_Length(tapCount))
                    // Only an offset band (USB/LSB/CW) has complex coefficients.
                    if !imaginary.isEmpty, let taps = imaginary.baseAddress {
                        var iImaginary: Float = 0
                        var qImaginary: Float = 0
                        vDSP_dotpr2(x, 1, y, 1, taps + offset, 1,
                                    &iImaginary, &qImaginary, vDSP_Length(tapCount))
                        valueReal -= qImaginary
                        valueImaginary += iImaginary
                    }
                    outputReal.append(valueReal)
                    outputImaginary.append(valueImaginary)
                    nextIndex += stride
                    phase += fractionalStep
                    if phase >= 1 {
                        phase -= 1
                        nextIndex += 1
                    }
                }
                nextIndex -= count
            }
        }
    }
}
