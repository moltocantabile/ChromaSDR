import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private func dsbIQ(
    sampleRate: Double,
    count: Int,
    toneHz: Double = 1_000,
    sidebandAmplitude: Double = 0.3,
    carrierAmplitude: Double = 0.7,
    carrierPhase: Double = 0,
    realDC: Double = 0
) -> IQBuffer {
    var samples = [Float](repeating: 0, count: count * 2)
    for index in 0..<count {
        let time = Double(index) / sampleRate
        let audio = sidebandAmplitude * cos(2 * Double.pi * toneHz * time)
        let i = carrierAmplitude + audio
        let q = audio
        let cosine = cos(carrierPhase)
        let sine = sin(carrierPhase)
        samples[index * 2] = Float(i * cosine - q * sine) + Float(realDC)
        samples[index * 2 + 1] = Float(i * sine + q * cosine)
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: 100_000_000)
}

private func dsbTone(_ samples: ArraySlice<Float>, frequency: Double, sampleRate: Double = 48_000) -> (real: Double, imaginary: Double) {
    guard !samples.isEmpty else { return (0, 0) }
    var real = 0.0
    var imaginary = 0.0
    for (index, sample) in samples.enumerated() {
        let angle = 2 * Double.pi * frequency * Double(index) / sampleRate
        real += Double(sample) * cos(angle)
        imaginary += Double(sample) * sin(angle)
    }
    return (2 * real / Double(samples.count), 2 * imaginary / Double(samples.count))
}

private func dsbMaximumDifference(_ lhs: [Float], _ rhs: [Float]) -> Double {
    zip(lhs, rhs).reduce(0.0) { max($0, abs(Double($1.0 - $1.1))) }
}

public func dsbTests() -> [TestCase] {
    [
        TestCase(name: "DSB coherently recovers a full-carrier tone") {
            let input = dsbIQ(sampleRate: 192_000, count: 57_600)
            let audio = Demodulator().process(input, mode: .dsb, squelchDBFS: -85)
            guard let audio else { throw TestFailure("DSB returned no audio") }
            try expectEqual(audio.sampleRate, 48_000)
            try expectEqual(audio.channelLayout, .mono)
            try expectEqual(audio.samples.count, 14_400)
            let tone = dsbTone(audio.samples.dropFirst(4_800), frequency: 1_000)
            try expectNear(hypot(tone.real, tone.imaginary), 0.3, tolerance: 0.015, "DSB tone amplitude")
        },
        TestCase(name: "DSB carrierless phase offset preserves cosine attenuation and polarity") {
            let inPhase = Demodulator().process(
                dsbIQ(sampleRate: 192_000, count: 38_400, carrierAmplitude: 0, carrierPhase: 0),
                mode: .dsb, squelchDBFS: -85
            )
            let quadrature = Demodulator().process(
                dsbIQ(sampleRate: 192_000, count: 38_400, carrierAmplitude: 0, carrierPhase: .pi / 2),
                mode: .dsb, squelchDBFS: -85
            )
            guard let inPhase, let quadrature else { throw TestFailure("Carrierless DSB returned no audio") }
            let positive = dsbTone(inPhase.samples.dropFirst(4_800), frequency: 1_000)
            let negative = dsbTone(quadrature.samples.dropFirst(4_800), frequency: 1_000)
            try expectNear(hypot(positive.real, positive.imaginary), 0.3, tolerance: 0.015)
            try expectNear(hypot(negative.real, negative.imaginary), 0.3, tolerance: 0.015)
            try expect(positive.real > 0 && negative.real < 0, "DSB phase offset lost audio polarity")
        },
        TestCase(name: "DSB removes unmodulated carrier DC and real IQ offset") {
            let input = dsbIQ(sampleRate: 192_000, count: 57_600, sidebandAmplitude: 0, realDC: 0.4)
            let audio = Demodulator().process(input, mode: .dsb, squelchDBFS: -85)
            guard let audio else { throw TestFailure("DSB returned no audio") }
            let settled = audio.samples.dropFirst(4_800)
            let mean = settled.reduce(0.0) { $0 + Double($1) } / Double(settled.count)
            let rms = sqrt(settled.reduce(0.0) { $0 + Double($1 * $1) } / Double(settled.count))
            try expectNear(mean, 0, tolerance: 1e-5, "DSB DC mean")
            try expect(rms.isFinite && rms < 1e-5, "DSB DC RMS: \(rms), invalid: \(settled.filter { !$0.isFinite }.count), mean: \(mean)")
        },
        TestCase(name: "DSB audio polarity inverts with the input signal") {
            let input = dsbIQ(sampleRate: 192_000, count: 38_400)
            let positive = Demodulator().process(input, mode: .dsb, squelchDBFS: -85)
            let negative = Demodulator().process(
                IQBuffer(samples: input.samples.map { -$0 }, sampleRate: input.sampleRate, centerFrequency: input.centerFrequency),
                mode: .dsb, squelchDBFS: -85
            )
            guard let positive, let negative else { throw TestFailure("DSB returned no audio") }
            try expect(dsbMaximumDifference(positive.samples.map { -$0 }, negative.samples) < 1e-6)
        },
        TestCase(name: "DSB state is identical across uneven split buffers") {
            let input = dsbIQ(sampleRate: 2_048_000, count: 65_536, toneHz: 500)
            let whole = Demodulator().process(input, mode: .dsb, squelchDBFS: -85)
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
                if let audio = splitDemodulator.process(chunk, mode: .dsb, squelchDBFS: -85) {
                    splitSamples.append(contentsOf: audio.samples)
                }
                start = end
            }
            guard let whole else { throw TestFailure("Whole DSB buffer returned no audio") }
            try expectEqual(splitSamples.count, whole.samples.count)
            try expect(dsbMaximumDifference(splitSamples, whole.samples) < 1e-6)
        },
        TestCase(name: "DSB reset discards all channel and DC history") {
            let input = dsbIQ(sampleRate: 192_000, count: 19_200)
            let demodulator = Demodulator()
            _ = demodulator.process(input, mode: .dsb, squelchDBFS: -85)
            demodulator.reset()
            let reset = demodulator.process(input, mode: .dsb, squelchDBFS: -85)
            let fresh = Demodulator().process(input, mode: .dsb, squelchDBFS: -85)
            guard let reset, let fresh else { throw TestFailure("DSB returned no audio") }
            try expectEqual(reset.samples, fresh.samples)
        },
        TestCase(name: "DSB squelches weak carriers and rejects invalid input") {
            let demodulator = Demodulator()
            let strong = dsbIQ(sampleRate: 192_000, count: 19_200)
            let weak = dsbIQ(sampleRate: 192_000, count: 19_200, sidebandAmplitude: 0.0004, carrierAmplitude: 0.001)
            try expect(demodulator.process(weak, mode: .dsb, squelchDBFS: -30) == nil, "Weak carrier opened squelch")
            try expect(demodulator.process(weak, mode: .dsb, squelchDBFS: -120) != nil, "Low-threshold carrier stayed muted")
            try expect(demodulator.process(strong, mode: .dsb, squelchDBFS: -30) != nil, "Strong carrier squelched")
            try expect(demodulator.process(strong, mode: .dsb, squelchDBFS: .nan) != nil)
            try expect(demodulator.process(strong, mode: .raw, squelchDBFS: -120) == nil)
            try expect(demodulator.process(
                IQBuffer(samples: [1, 2, 3], sampleRate: 48_000, centerFrequency: 0),
                mode: .dsb, squelchDBFS: -120
            ) == nil)
            for rate in [0.0, .nan, .infinity] {
                try expect(demodulator.process(
                    IQBuffer(samples: [1, 2], sampleRate: rate, centerFrequency: 0),
                    mode: .dsb, squelchDBFS: -120
                ) == nil)
            }
            try expect(demodulator.process(
                IQBuffer(samples: [0.5, 0, .nan, 0], sampleRate: 48_000, centerFrequency: 0),
                mode: .dsb, squelchDBFS: -120
            ) == nil)
            try expect(demodulator.process(
                strong, mode: .dsb, squelchDBFS: -120,
                configuration: .init(lowPassHz: 0)
            ) == nil)
        },
        TestCase(name: "DSB mode metadata and configuration round-trip through Codable") {
            try expectEqual(DemodulationMode.allCases.count, 9)
            try expectEqual(DemodulationMode.dsb.rawValue, "dsb")
            try expectEqual(DemodulationMode.dsb.id, "dsb")
            try expectEqual(DemodulationMode.dsb.title, "DSB")
            try expect(DemodulationMode.dsb.help.contains("Coherent"))
            let configuration = ReceiverConfiguration(demodulationMode: .dsb)
            let decoded = try JSONDecoder().decode(ReceiverConfiguration.self, from: JSONEncoder().encode(configuration))
            try expectEqual(decoded.demodulationMode, .dsb)
            let data = try JSONEncoder().encode(DemodulationMode.dsb)
            try expectEqual(String(decoding: data, as: UTF8.self), "\"dsb\"")
            try expectEqual(try JSONDecoder().decode(DemodulationMode.self, from: data), .dsb)
        },
        TestCase(name: "DSB WAV metadata mode round-trips through the sidecar") {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ChromaSDRDSBTests-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let input = dsbIQ(sampleRate: 192_000, count: 19_200)
            let audio = Demodulator().process(input, mode: .dsb, squelchDBFS: -85)
            let recorder = try AudioRecorder(
                directoryURL: directory,
                configuration: ReceiverConfiguration(sampleRate: input.sampleRate, demodulationMode: .dsb),
                deviceID: "dsb-test",
                volume: 0.5
            )
            try recorder.append(audio, input: input)
            let metadata = try recorder.finish()
            try expectEqual(metadata.mode, .dsb)
            try expectEqual(metadata.channelCount, 1)
            let sidecar = recorder.url.deletingPathExtension().appendingPathExtension("json")
            let decoded = try JSONDecoder().decode(AudioRecorder.Metadata.self, from: Data(contentsOf: sidecar))
            try expectEqual(decoded.mode, .dsb)
            try expectEqual(decoded.audioSampleRateHz, 48_000)
        }
    ]
}
