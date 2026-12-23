import ChromaSDRCore
import Foundation

private func amDemodulatorIQ(
    sampleRate: Double,
    count: Int,
    modulationHz: Double = 0,
    modulationDepth: Double = 0
) -> IQBuffer {
    var samples = [Float](repeating: 0, count: count * 2)
    for index in 0..<count {
        let time = Double(index) / sampleRate
        let envelope = 0.5 + modulationDepth * cos(2 * Double.pi * modulationHz * time)
        let phase = 2 * Double.pi * 10_000 * time
        samples[index * 2] = Float(envelope * cos(phase))
        samples[index * 2 + 1] = Float(envelope * sin(phase))
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: 100_000_000)
}

private func amDemodulatorToneAmplitude(_ samples: ArraySlice<Float>, frequency: Double, sampleRate: Double) -> Double {
    guard !samples.isEmpty else { return 0 }
    let coefficient = 2 * cos(2 * Double.pi * frequency / sampleRate)
    var previous = 0.0
    var previousPrevious = 0.0
    for sample in samples {
        let current = Double(sample) + coefficient * previous - previousPrevious
        previousPrevious = previous
        previous = current
    }
    let power = previous * previous + previousPrevious * previousPrevious
        - coefficient * previous * previousPrevious
    return 2 * sqrt(max(power, 0)) / Double(samples.count)
}

private func amDemodulatorRMS(_ samples: ArraySlice<Float>) -> Double {
    guard !samples.isEmpty else { return 0 }
    let power = samples.reduce(0.0) { $0 + Double($1 * $1) } / Double(samples.count)
    return sqrt(max(power, 0))
}

private func amDemodulatorMaximumDifference(_ lhs: [Float], _ rhs: [Float]) -> Double {
    zip(lhs, rhs).reduce(0.0) { max($0, abs(Double($1.0 - $1.1))) }
}

public func amDemodulatorTests() -> [TestCase] {
    [
        TestCase(name: "AM demodulator rejects an unmodulated DC carrier") {
            let input = amDemodulatorIQ(sampleRate: 192_000, count: 57_600)
            let audio = Demodulator().process(input, mode: .am, squelchDBFS: -85)
            guard let audio else { throw TestFailure("AM returned no audio") }

            let settled = audio.samples.dropFirst(9_600)
            let settledRMS = amDemodulatorRMS(settled)
            let settledMean = settled.reduce(0.0) { $0 + Double($1) } / Double(settled.count)
            try expectEqual(settled.count, 4_800)
            try expect(settledRMS < 0.000_001, "DC carrier settled RMS: \(settledRMS)")
            try expect(abs(settledMean) < 0.000_001, "DC carrier settled mean: \(settledMean)")
        },
        TestCase(name: "AM demodulator rejects low-frequency envelope rumble") {
            let input = amDemodulatorIQ(
                sampleRate: 192_000,
                count: 384_000,
                modulationHz: 5,
                modulationDepth: 0.2
            )
            let audio = Demodulator().process(input, mode: .am, squelchDBFS: -85)
            guard let audio else { throw TestFailure("AM returned no audio") }

            let rumble = amDemodulatorToneAmplitude(audio.samples.dropFirst(48_000), frequency: 5, sampleRate: 48_000)
            try expect(rumble < 0.015, "5 Hz envelope rumble amplitude: \(rumble)")
        },
        TestCase(name: "AM demodulator envelope state is identical across split buffers") {
            let input = amDemodulatorIQ(
                sampleRate: 2_048_000,
                count: 65_536,
                modulationHz: 500,
                modulationDepth: 0.4
            )
            let whole = Demodulator().process(input, mode: .am, squelchDBFS: -85)
            let splitDemodulator = Demodulator()
            var splitSamples: [Float] = []
            var start = 0
            for length in [1_003, 7_777, 20_001, 36_755] {
                let end = min(start + length, input.count)
                let chunk = IQBuffer(
                    samples: Array(input.samples[(start * 2)..<(end * 2)]),
                    sampleRate: input.sampleRate,
                    centerFrequency: input.centerFrequency
                )
                if let audio = splitDemodulator.process(chunk, mode: .am, squelchDBFS: -85) {
                    splitSamples.append(contentsOf: audio.samples)
                }
                start = end
            }
            guard let whole else { throw TestFailure("Whole AM buffer returned no audio") }
            try expectEqual(splitSamples.count, whole.samples.count)
            try expect(
                amDemodulatorMaximumDifference(splitSamples, whole.samples) < 1e-6,
                "AM split output differs"
            )
        }
    ]
}
