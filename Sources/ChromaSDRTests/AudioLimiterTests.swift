import ChromaSDRCore
import Foundation

private func audioLimiterToneIQ(
    sampleRate: Double,
    count: Int,
    frequency: Double,
    amplitude: Float
) -> IQBuffer {
    var samples = [Float](repeating: 0, count: count * 2)
    for index in 0..<count {
        let phase = 2 * Double.pi * frequency * Double(index) / sampleRate
        samples[index * 2] = amplitude * Float(cos(phase))
        samples[index * 2 + 1] = amplitude * Float(sin(phase))
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: 100_000_000)
}

private func audioLimiterFM(
    sampleRate: Double,
    count: Int,
    toneHz: Double = 500,
    deviationHz: Double
) -> IQBuffer {
    var samples = [Float](repeating: 0, count: count * 2)
    var phase = 0.0
    for index in 0..<count {
        let time = Double(index) / sampleRate
        phase += 2 * Double.pi * deviationHz * cos(2 * Double.pi * toneHz * time) / sampleRate
        samples[index * 2] = 0.5 * Float(cos(phase))
        samples[index * 2 + 1] = 0.5 * Float(sin(phase))
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: 100_000_000)
}

private func audioLimiterAM(sampleRate: Double, count: Int) -> IQBuffer {
    var samples = [Float](repeating: 0, count: count * 2)
    for index in 0..<count {
        let time = Double(index) / sampleRate
        let envelope = 1.5 + cos(2 * Double.pi * 500 * time)
        let phase = 2 * Double.pi * 10_000 * time
        samples[index * 2] = Float(envelope * cos(phase))
        samples[index * 2 + 1] = Float(envelope * sin(phase))
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: 100_000_000)
}

private func audioLimiterSAM(sampleRate: Double, count: Int) -> IQBuffer {
    var samples = [Float](repeating: 0, count: count * 2)
    for index in 0..<count {
        let time = Double(index) / sampleRate
        samples[index * 2] = Float(1.5 + cos(2 * Double.pi * 500 * time))
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: 100_000_000)
}

private func audioLimiterMaximumDifference(_ lhs: [Float], _ rhs: [Float]) -> Double {
    zip(lhs, rhs).reduce(0.0) { max($0, abs(Double($1.0 - $1.1))) }
}

public func audioLimiterTests() -> [TestCase] {
    [
        TestCase(name: "audio limiter bounds oversized samples symmetrically") {
            let inputs: [Float] = [
                -.greatestFiniteMagnitude, -100, -4.12, -1, -0.8,
                0, 0.8, 1, 4.12, 100, .greatestFiniteMagnitude
            ]
            for input in inputs {
                let output = AudioLimiter.process(input)
                try expect(output.isFinite, "Limiter produced nonfinite output for \(input)")
                try expect(abs(output) <= 1, "Limiter exceeded full scale for \(input): \(output)")
                try expectEqual(AudioLimiter.process(-input), -output)
            }
        },
        TestCase(name: "audio limiter preserves low-level samples exactly") {
            let inputs: [Float] = [-0.8, -0.5, -0.001, 0, 0.001, 0.5, 0.8]
            var output = inputs
            AudioLimiter.process(&output)
            try expectEqual(output, inputs)
            try expectEqual(AudioLimiter.process(-0.0), -0.0)
        },
        TestCase(name: "audio limiter uses a soft knee instead of hard clipping") {
            let expected = 0.8 + 0.2 * tanh(1.0)
            let limited = AudioLimiter.process(1)
            try expectNear(Double(limited), expected, tolerance: 1e-6)
            try expect(limited < 1, "A moderate overload should not hard-clip")

            var samples = [Float](repeating: 0, count: 4_800)
            for index in samples.indices {
                samples[index] = Float(4.12 * sin(2 * Double.pi * 1_000 * Double(index) / 48_000))
            }
            AudioLimiter.process(&samples)
            let peak = samples.reduce(0.0) { max($0, abs(Double($1))) }
            try expect(samples.allSatisfy { $0.isFinite && abs($0) <= 1 })
            try expect(peak > 0.99 && peak <= 1, "Unexpected limited peak: \(peak)")
        },
        TestCase(name: "demodulator limiter bounds every audio mode") {
            let inputs: [(DemodulationMode, IQBuffer)] = [
                (.am, audioLimiterAM(sampleRate: 192_000, count: 19_200)),
                (.fm, audioLimiterFM(sampleRate: 192_000, count: 19_200, deviationHz: 5_000)),
                (.wfm, audioLimiterFM(sampleRate: 192_000, count: 19_200, deviationHz: 1_500)),
                (.usb, audioLimiterToneIQ(sampleRate: 192_000, count: 19_200, frequency: 500, amplitude: 2)),
                (.lsb, audioLimiterToneIQ(sampleRate: 192_000, count: 19_200, frequency: -500, amplitude: 2)),
                (.cw, audioLimiterToneIQ(sampleRate: 192_000, count: 19_200, frequency: 700, amplitude: 2)),
                (.sam, audioLimiterSAM(sampleRate: 192_000, count: 19_200))
            ]
            for (mode, input) in inputs {
                let audio = Demodulator().process(input, mode: mode, squelchDBFS: -85)
                guard let audio else { throw TestFailure("\(mode) returned no audio") }
                try expectEqual(audio.sampleRate, 48_000)
                try expect(!audio.samples.isEmpty)
                try expect(
                    audio.samples.allSatisfy { $0.isFinite && abs($0) <= 1 },
                    "\(mode) output exceeded the limiter bound"
                )
            }
        },
        TestCase(name: "demodulator limiter is invariant across uneven chunks") {
            let input = audioLimiterAM(sampleRate: 192_000, count: 38_400)
            let whole = Demodulator().process(input, mode: .am, squelchDBFS: -85)
            let splitDemodulator = Demodulator()
            var splitSamples: [Float] = []
            var start = 0
            for length in [1_003, 7_777, 20_001, 9_619] {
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
            let wholePeak = whole.samples.reduce(0.0) { max($0, abs(Double($1))) }
            try expect(wholePeak > 0.8, "Fixture did not exercise the limiter")
            try expect(wholePeak <= 1)
            try expectEqual(splitSamples.count, whole.samples.count)
            try expect(audioLimiterMaximumDifference(splitSamples, whole.samples) < 1e-6)
        }
    ]
}
