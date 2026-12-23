import ChromaSDRCore
import Foundation

private func samNextNoise(_ state: inout UInt64) -> Double {
    state ^= state << 13
    state ^= state >> 7
    state ^= state << 17
    return Double(state >> 40) / Double(UInt64(1) << 24) - 0.5
}

private func samIQ(
    sampleRate: Double,
    count: Int,
    modulationHz: Double = 1_000,
    modulationDepth: Double = 0.4,
    carrierAmplitude: Double = 0.5,
    frequencyErrorHz: Double = 0,
    carrierPhase: Double = 0,
    noiseAmplitude: Double = 0
) -> IQBuffer {
    var state: UInt64 = 0x1234_5678_9abc_def0
    var samples = [Float](repeating: 0, count: count * 2)
    for index in 0..<count {
        let time = Double(index) / sampleRate
        let envelope = carrierAmplitude * (1 + modulationDepth * cos(2 * Double.pi * modulationHz * time))
        let phase = 2 * Double.pi * frequencyErrorHz * time + carrierPhase
        let noiseI = noiseAmplitude * samNextNoise(&state)
        let noiseQ = noiseAmplitude * samNextNoise(&state)
        samples[index * 2] = Float(envelope * cos(phase) + noiseI)
        samples[index * 2 + 1] = Float(envelope * sin(phase) + noiseQ)
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: 100_000_000)
}

private func samFadingIQ(sampleRate: Double, count: Int) -> IQBuffer {
    var state: UInt64 = 0x1234_5678_9abc_def0
    var samples = [Float](repeating: 0, count: count * 2)
    for index in 0..<count {
        let time = Double(index) / sampleRate
        let amplitude: Double
        if time < 0.2 {
            amplitude = 0.5
        } else if time < 0.4 {
            amplitude = 0.5 + (0.001 - 0.5) * (time - 0.2) / 0.2
        } else if time < 0.8 {
            amplitude = 0.001
        } else if time < 1.0 {
            amplitude = 0.001 + (0.5 - 0.001) * (time - 0.8) / 0.2
        } else {
            amplitude = 0.5
        }
        let envelope = amplitude * (1 + 0.4 * cos(2 * Double.pi * 1_000 * time))
        let phase = 2 * Double.pi * 37 * time + 0.8
        let noiseI = 0.03 * samNextNoise(&state)
        let noiseQ = 0.03 * samNextNoise(&state)
        samples[index * 2] = Float(envelope * cos(phase) + noiseI)
        samples[index * 2 + 1] = Float(envelope * sin(phase) + noiseQ)
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: 100_000_000)
}

private func samTrack(_ input: IQBuffer) -> (samples: [Float], locked: [Bool]) {
    let tracker = SAMCarrierTracker()
    var samples = [Float]()
    var locked = [Bool]()
    samples.reserveCapacity(input.count)
    locked.reserveCapacity(input.count)
    for index in 0..<input.count {
        let result = tracker.process(
            real: input.real(index),
            imaginary: input.imaginary(index),
            sampleRate: input.sampleRate
        )
        samples.append(result.real)
        locked.append(result.locked)
    }
    return (samples, locked)
}

private func samToneAmplitude(_ samples: ArraySlice<Float>, frequency: Double, sampleRate: Double) -> Double {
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

private func samMean(_ samples: ArraySlice<Float>) -> Double {
    guard !samples.isEmpty else { return 0 }
    return samples.reduce(0.0) { $0 + Double($1) } / Double(samples.count)
}

private func samRMS(_ samples: ArraySlice<Float>) -> Double {
    guard !samples.isEmpty else { return 0 }
    let power = samples.reduce(0.0) { $0 + Double($1 * $1) } / Double(samples.count)
    return sqrt(max(power, 0))
}

private func samMaximumDifference(_ lhs: [Float], _ rhs: [Float]) -> Double {
    zip(lhs, rhs).reduce(0.0) { max($0, abs(Double($1.0 - $1.1))) }
}

public func samTests() -> [TestCase] {
    [
        TestCase(name: "SAM coherently tracks an arbitrary carrier phase") {
            let input = samIQ(sampleRate: 96_000, count: 96_000, carrierPhase: 2.4)
            let tracked = samTrack(input)
            let settled = tracked.samples.dropFirst(24_000)
            try expect(tracked.locked.last == true, "SAM did not lock")
            try expectNear(samMean(settled), 0.5, tolerance: 0.01, "Corrected carrier DC")
            try expectNear(samToneAmplitude(settled, frequency: 1_000, sampleRate: 96_000), 0.2, tolerance: 0.01)

            let audio = Demodulator().process(input, mode: .sam, squelchDBFS: -85)
            guard let audio else { throw TestFailure("SAM returned no audio") }
            let captured = audio.samples.dropFirst(9_600).prefix(9_600)
            try expectNear(samToneAmplitude(captured, frequency: 1_000, sampleRate: 48_000), 0.2, tolerance: 0.02)
        },
        TestCase(name: "SAM tracks a small carrier frequency error") {
            let input = samIQ(
                sampleRate: 96_000,
                count: 96_000,
                frequencyErrorHz: 50,
                carrierPhase: 1.1
            )
            let tracked = samTrack(input)
            let settled = tracked.samples.dropFirst(24_000)
            try expect(tracked.locked.last == true, "SAM did not acquire the frequency error")
            try expectNear(samMean(settled), 0.5, tolerance: 0.01, "Corrected carrier DC")
            try expectNear(samToneAmplitude(settled, frequency: 1_000, sampleRate: 96_000), 0.2, tolerance: 0.01)
            let settledMean = samMean(settled)
            let zeroMean = settled.map { Float(Double($0) - settledMean) }
            let residualCarrier = samToneAmplitude(zeroMean[...], frequency: 50, sampleRate: 96_000)
            try expect(residualCarrier < 0.005, "Residual carrier tone: \(residualCarrier)")

            let audio = Demodulator().process(input, mode: .sam, squelchDBFS: -85)
            guard let audio else { throw TestFailure("SAM returned no audio") }
            let captured = audio.samples.dropFirst(9_600).prefix(9_600)
            try expectNear(samToneAmplitude(captured, frequency: 1_000, sampleRate: 48_000), 0.2, tolerance: 0.02)
        },
        TestCase(name: "SAM loses lock in a fade and reacquires the carrier") {
            let sampleRate = 96_000.0
            let input = samFadingIQ(sampleRate: sampleRate, count: 115_200)
            let tracked = samTrack(input)
            try expect(tracked.locked[Int(0.1 * sampleRate)], "Initial carrier did not lock")
            try expect(!tracked.locked[Int(0.6 * sampleRate)], "Weak faded carrier retained lock")
            try expect(tracked.locked[Int(1.1 * sampleRate)], "Recovered carrier did not lock")
        },
        TestCase(name: "SAM falls back to envelope detection for a weak noisy carrier") {
            let input = samIQ(
                sampleRate: 96_000,
                count: 48_000,
                carrierAmplitude: 0.001,
                noiseAmplitude: 0.03
            )
            let tracked = samTrack(input)
            try expect(!tracked.locked.contains(true), "Noise incorrectly reported carrier lock")
            let sam = Demodulator().process(input, mode: .sam, squelchDBFS: -50)
            let envelope = Demodulator().process(input, mode: .am, squelchDBFS: -50)
            guard let sam, let envelope else { throw TestFailure("Weak-carrier fallback returned no audio") }
            try expect(samMaximumDifference(sam.samples, envelope.samples) < 1e-6, "Fallback differs from envelope AM")
        },
        TestCase(name: "SAM removes the coherent carrier DC") {
            let input = samIQ(
                sampleRate: 96_000,
                count: 96_000,
                modulationDepth: 0,
                carrierPhase: 1.2
            )
            let audio = Demodulator().process(input, mode: .sam, squelchDBFS: -85)
            guard let audio else { throw TestFailure("SAM returned no audio") }
            let settled = audio.samples.dropFirst(9_600)
            try expectNear(samMean(settled), 0, tolerance: 1e-5, "Carrier DC mean")
            try expect(samRMS(settled) < 1e-5, "Carrier DC RMS: \(samRMS(settled))")
        },
        TestCase(name: "SAM state is identical across split buffers") {
            let input = samIQ(
                sampleRate: 192_000,
                count: 96_000,
                modulationHz: 500,
                frequencyErrorHz: 50,
                carrierPhase: 1.1
            )
            let whole = Demodulator().process(input, mode: .sam, squelchDBFS: -85)
            let splitDemodulator = Demodulator()
            var splitSamples: [Float] = []
            var start = 0
            for length in [1_003, 7_777, 20_001, 67_219] {
                let end = min(start + length, input.count)
                let chunk = IQBuffer(
                    samples: Array(input.samples[(start * 2)..<(end * 2)]),
                    sampleRate: input.sampleRate,
                    centerFrequency: input.centerFrequency
                )
                if let audio = splitDemodulator.process(chunk, mode: .sam, squelchDBFS: -85) {
                    splitSamples.append(contentsOf: audio.samples)
                }
                start = end
            }
            guard let whole else { throw TestFailure("Whole SAM buffer returned no audio") }
            try expectEqual(splitSamples.count, whole.samples.count)
            try expect(samMaximumDifference(splitSamples, whole.samples) < 1e-6, "SAM split output differs")
        },
        TestCase(name: "SAM carrier tracker reset discards phase history") {
            let input = samIQ(sampleRate: 96_000, count: 9_600, carrierPhase: 0)
            let tracker = SAMCarrierTracker()
            var locked = false
            for index in 0..<input.count {
                locked = tracker.process(
                    real: input.real(index),
                    imaginary: input.imaginary(index),
                    sampleRate: input.sampleRate
                ).locked
            }
            try expect(locked)
            tracker.reset()
            let inverted = samIQ(sampleRate: 96_000, count: 1, modulationDepth: 0, carrierPhase: .pi)
            let first = tracker.process(
                real: inverted.real(0),
                imaginary: inverted.imaginary(0),
                sampleRate: inverted.sampleRate
            )
            try expect(!first.locked)
            try expectNear(Double(first.real), -0.5, tolerance: 1e-6)
        },
        TestCase(name: "SAM squelches weak carriers and rejects invalid input") {
            let demodulator = Demodulator()
            let strong = samIQ(sampleRate: 192_000, count: 38_400)
            let weak = samIQ(sampleRate: 192_000, count: 38_400, carrierAmplitude: 0.001)
            try expect(demodulator.process(strong, mode: .sam, squelchDBFS: -30) != nil)
            try expect(demodulator.process(weak, mode: .sam, squelchDBFS: -30) == nil)
            try expect(demodulator.process(weak, mode: .sam, squelchDBFS: -120) != nil)
            try expect(demodulator.process(strong, mode: .sam, squelchDBFS: .nan) != nil)
            try expect(demodulator.process(strong, mode: .raw, squelchDBFS: -120) == nil)
            try expect(demodulator.process(
                IQBuffer(samples: [1, 2, 3], sampleRate: 48_000, centerFrequency: 0),
                mode: .sam,
                squelchDBFS: -120
            ) == nil)
            try expect(demodulator.process(
                IQBuffer(samples: [], sampleRate: 48_000, centerFrequency: 0),
                mode: .sam,
                squelchDBFS: -120
            ) == nil)
            for rate in [0.0, .nan, .infinity] {
                try expect(demodulator.process(
                    IQBuffer(samples: [1, 2], sampleRate: rate, centerFrequency: 0),
                    mode: .sam,
                    squelchDBFS: -120
                ) == nil)
            }
            try expect(demodulator.process(
                IQBuffer(samples: [0.5, 0, .nan, 0], sampleRate: 48_000, centerFrequency: 0),
                mode: .sam,
                squelchDBFS: -120
            ) == nil)
        },
        TestCase(name: "SAM mode metadata and configuration round-trip through Codable") {
            try expectEqual(DemodulationMode.allCases.count, 9)
            try expect(DemodulationMode.allCases.contains(.sam))
            try expectEqual(DemodulationMode.sam.rawValue, "sam")
            try expectEqual(DemodulationMode.sam.title, "SAM")
            try expect(DemodulationMode.sam.help.contains("Synchronous"))

            let configuration = ReceiverConfiguration(demodulationMode: .sam)
            let data = try JSONEncoder().encode(configuration)
            let decoded = try JSONDecoder().decode(ReceiverConfiguration.self, from: data)
            try expectEqual(decoded.demodulationMode, .sam)

            let modeData = try JSONEncoder().encode(DemodulationMode.sam)
            try expectEqual(String(decoding: modeData, as: UTF8.self), "\"sam\"")
            try expectEqual(try JSONDecoder().decode(DemodulationMode.self, from: modeData), .sam)
        }
    ]
}
