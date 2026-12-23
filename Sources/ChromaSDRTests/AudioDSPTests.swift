import ChromaSDRCore
import Foundation

private let audioDSPTestSampleRate = 48_000.0

private func audioDSPTone(
    amplitude: Double,
    frequency: Double = 1_000,
    count: Int = 9_600
) -> [Float] {
    var samples = [Float](repeating: 0, count: count)
    for index in samples.indices {
        samples[index] = Float(amplitude * sin(2 * Double.pi * frequency * Double(index) / audioDSPTestSampleRate))
    }
    return samples
}

private func audioDSPStereoTone(
    leftHz: Double,
    rightHz: Double,
    count: Int = 9_600
) -> [Float] {
    var samples = [Float](repeating: 0, count: count * 2)
    for index in 0..<count {
        let time = Double(index) / audioDSPTestSampleRate
        samples[index * 2] = Float(0.2 * sin(2 * Double.pi * leftHz * time))
        samples[index * 2 + 1] = Float(0.2 * sin(2 * Double.pi * rightHz * time))
    }
    return samples
}

private func audioDSPChannel(_ samples: [Float], _ channel: Int) -> [Float] {
    stride(from: channel, to: samples.count, by: 2).map { samples[$0] }
}

private func audioDSPToneAmplitude(_ samples: [Float], frequency: Double) -> Double {
    guard !samples.isEmpty else { return 0 }
    var real = 0.0
    var imaginary = 0.0
    for (index, sample) in samples.enumerated() {
        let angle = 2 * Double.pi * frequency * Double(index) / audioDSPTestSampleRate
        real += Double(sample) * cos(angle)
        imaginary += Double(sample) * sin(angle)
    }
    return 2 * sqrt(real * real + imaginary * imaginary) / Double(samples.count)
}

private func audioDSPComplexTone(
    sampleRate: Double,
    count: Int,
    frequency: Double = 10_000,
    amplitude: Float = 0.1
) -> IQBuffer {
    var samples = [Float](repeating: 0, count: count * 2)
    for index in 0..<count {
        let phase = 2 * Double.pi * frequency * Double(index) / sampleRate
        samples[index * 2] = amplitude * Float(cos(phase))
        samples[index * 2 + 1] = amplitude * Float(sin(phase))
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: 100_000_000)
}

private func audioDSPFM(
    sampleRate: Double,
    count: Int,
    toneHz: Double = 500,
    deviationHz: Double = 1_000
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

private func audioDSPAM(sampleRate: Double, count: Int, toneHz: Double = 1_000) -> IQBuffer {
    var samples = [Float](repeating: 0, count: count * 2)
    for index in 0..<count {
        let time = Double(index) / sampleRate
        let envelope = 0.2 + 0.1 * cos(2 * Double.pi * toneHz * time)
        let phase = 2 * Double.pi * 10_000 * time
        samples[index * 2] = Float(envelope * cos(phase))
        samples[index * 2 + 1] = Float(envelope * sin(phase))
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: 100_000_000)
}

private func audioDSPRMSDBFS(_ samples: ArraySlice<Float>) -> Double {
    guard !samples.isEmpty else { return -.infinity }
    let power = samples.reduce(0.0) { $0 + Double($1 * $1) } / Double(samples.count)
    return 10 * log10(max(power, 1e-24))
}

private func audioDSPGainDB(_ output: ArraySlice<Float>, _ input: ArraySlice<Float>) -> Double {
    audioDSPRMSDBFS(output) - audioDSPRMSDBFS(input)
}

private func audioDSPMaximumDifference(_ lhs: [Float], _ rhs: [Float]) -> Double {
    zip(lhs, rhs).reduce(0.0) { max($0, abs(Double($1.0 - $1.1))) }
}

private func expectInvalidAudioDSPConfiguration(_ configuration: AudioDSPConfiguration) throws {
    do {
        try configuration.validate()
    } catch is AudioDSPError {
        return
    }
    throw TestFailure("Configuration should be invalid: \(configuration)")
}

public func audioDSPTests() -> [TestCase] {
    [
        TestCase(name: "audio low-pass preserves passband and attenuates out-of-band tone") {
            let configuration = AudioDSPConfiguration(lowPassHz: 1_000)
            let dsp = AudioDSP(configuration: configuration)
            let passband = audioDSPTone(amplitude: 0.2, frequency: 500)
            let rejected = audioDSPTone(amplitude: 0.2, frequency: 10_000)
            var passedOutput = passband
            var rejectedOutput = rejected
            dsp.processAudio(&passedOutput)
            dsp.processAudio(&rejectedOutput)

            try expectNear(audioDSPGainDB(passedOutput.suffix(4_800), passband.suffix(4_800)), 0, tolerance: 0.35)
            try expect(audioDSPGainDB(rejectedOutput.suffix(4_800), rejected.suffix(4_800)) < -35)
        },
        TestCase(name: "audio high-pass preserves passband and attenuates low frequency") {
            let dsp = AudioDSP(configuration: .init(highPassHz: 1_000))
            let passband = audioDSPTone(amplitude: 0.2, frequency: 2_000)
            let rejected = audioDSPTone(amplitude: 0.2, frequency: 100)
            var passedOutput = passband
            var rejectedOutput = rejected
            dsp.processAudio(&passedOutput)
            dsp.processAudio(&rejectedOutput)

            try expectNear(audioDSPGainDB(passedOutput.suffix(4_800), passband.suffix(4_800)), 0, tolerance: 0.35)
            try expect(audioDSPGainDB(rejectedOutput.suffix(4_800), rejected.suffix(4_800)) < -35)
        },
        TestCase(name: "audio notch attenuates selected tone and preserves nearby audio") {
            let dsp = AudioDSP(configuration: .init(notchHz: 1_000))
            let selected = audioDSPTone(amplitude: 0.2, frequency: 1_000)
            let nearby = audioDSPTone(amplitude: 0.2, frequency: 1_500)
            var selectedOutput = selected
            var nearbyOutput = nearby
            dsp.processAudio(&selectedOutput)
            dsp.processAudio(&nearbyOutput)

            try expect(audioDSPGainDB(selectedOutput.suffix(4_800), selected.suffix(4_800)) < -30)
            try expectNear(audioDSPGainDB(nearbyOutput.suffix(4_800), nearby.suffix(4_800)), 0, tolerance: 0.5)
        },
        TestCase(name: "stereo audio low-pass keeps independent channel state") {
            let dsp = AudioDSP(configuration: .init(lowPassHz: 1_000))
            var samples = audioDSPStereoTone(leftHz: 500, rightHz: 10_000)
            dsp.processAudio(&samples, channelCount: 2)
            let left = Array(audioDSPChannel(samples, 0).suffix(4_800))
            let right = Array(audioDSPChannel(samples, 1).suffix(4_800))

            try expectNear(audioDSPToneAmplitude(left, frequency: 500), 0.2, tolerance: 0.01)
            try expect(audioDSPToneAmplitude(right, frequency: 10_000) < 0.003)
            try expect(audioDSPToneAmplitude(left, frequency: 10_000) < 0.003)
            try expect(audioDSPToneAmplitude(right, frequency: 500) < 0.003)
        },
        TestCase(name: "stereo audio high-pass keeps independent channel state") {
            let dsp = AudioDSP(configuration: .init(highPassHz: 1_000))
            var samples = audioDSPStereoTone(leftHz: 100, rightHz: 2_000)
            dsp.processAudio(&samples, channelCount: 2)
            let left = Array(audioDSPChannel(samples, 0).suffix(4_800))
            let right = Array(audioDSPChannel(samples, 1).suffix(4_800))

            try expect(audioDSPToneAmplitude(left, frequency: 100) < 0.003)
            try expectNear(audioDSPToneAmplitude(right, frequency: 2_000), 0.2, tolerance: 0.01)
            try expect(audioDSPToneAmplitude(left, frequency: 2_000) < 0.003)
            try expect(audioDSPToneAmplitude(right, frequency: 100) < 0.003)
        },
        TestCase(name: "stereo audio notch keeps independent channel state") {
            let dsp = AudioDSP(configuration: .init(notchHz: 1_000))
            var samples = audioDSPStereoTone(leftHz: 1_000, rightHz: 1_500)
            dsp.processAudio(&samples, channelCount: 2)
            let left = Array(audioDSPChannel(samples, 0).suffix(4_800))
            let right = Array(audioDSPChannel(samples, 1).suffix(4_800))

            try expect(audioDSPToneAmplitude(left, frequency: 1_000) < 0.001)
            try expectNear(audioDSPToneAmplitude(right, frequency: 1_500), 0.2, tolerance: 0.01)
            try expect(audioDSPToneAmplitude(left, frequency: 1_500) < 0.003)
            try expect(audioDSPToneAmplitude(right, frequency: 1_000) < 0.003)
        },
        TestCase(name: "stereo audio filter state is identical across uneven chunks") {
            let configuration = AudioDSPConfiguration(lowPassHz: 5_000, highPassHz: 100)
            let input = audioDSPStereoTone(leftHz: 500, rightHz: 3_000, count: 38_400)
            var whole = input
            AudioDSP(configuration: configuration).processAudio(&whole, channelCount: 2)
            let splitDSP = AudioDSP(configuration: configuration)
            var split: [Float] = []
            var start = 0
            for length in [1_003, 7_777, 20_001, 9_619] {
                let end = min(start + length, input.count / 2)
                var chunk = Array(input[(start * 2)..<(end * 2)])
                splitDSP.processAudio(&chunk, channelCount: 2)
                split.append(contentsOf: chunk)
                start = end
            }
            try expectEqual(split, whole)
        },
        TestCase(name: "explicit mono channel count preserves default audio processing") {
            let configuration = AudioDSPConfiguration(lowPassHz: 1_000, highPassHz: 100, notchHz: 2_000)
            let input = audioDSPTone(amplitude: 0.2, frequency: 500)
            var defaultOutput = input
            var explicitOutput = input
            AudioDSP(configuration: configuration).processAudio(&defaultOutput)
            AudioDSP(configuration: configuration).processAudio(&explicitOutput, channelCount: 1)
            try expectEqual(explicitOutput, defaultOutput)
        },
        TestCase(name: "audio AGC converges to target level without clipping") {
            let dsp = AudioDSP(configuration: .init(agc: .init(
                targetDBFS: -20,
                attackSeconds: 0.005,
                releaseSeconds: 0.05
            )))
            var samples = audioDSPTone(amplitude: 0.02, count: 48_000)
            dsp.processAudio(&samples)

            try expectNear(audioDSPRMSDBFS(samples.suffix(9_600)), -20, tolerance: 0.75)
            try expect(samples.allSatisfy { abs($0) < 1 })
        },
        TestCase(name: "audio AGC releases gradually after a signal level drop") {
            let dsp = AudioDSP(configuration: .init(agc: .init(
                targetDBFS: -20,
                attackSeconds: 0.005,
                releaseSeconds: 0.05
            )))
            var samples = audioDSPTone(amplitude: 0.2, count: 24_000)
                + audioDSPTone(amplitude: 0.002, count: 19_200)
            dsp.processAudio(&samples)

            let earlyDBFS = audioDSPRMSDBFS(samples[24_000..<24_480])
            let settledDBFS = audioDSPRMSDBFS(samples.suffix(9_600))
            try expect(earlyDBFS < settledDBFS - 10, "Release was not gradual: \(earlyDBFS) -> \(settledDBFS) dBFS")
            try expectNear(settledDBFS, -20, tolerance: 2)
        },
        TestCase(name: "audio impulse blanker replaces only the offending IQ sample") {
            let clean = audioDSPComplexTone(sampleRate: 48_000, count: 4_096, amplitude: 0.05)
            var impairedSamples = clean.samples
            let impulseIndex = 2_048 * 2
            impairedSamples[impulseIndex] = 1.2
            impairedSamples[impulseIndex + 1] = -1
            var expected = impairedSamples
            expected[impulseIndex] = clean.samples[impulseIndex - 2]
            expected[impulseIndex + 1] = clean.samples[impulseIndex - 1]

            let dsp = AudioDSP(configuration: .init(impulseBlanker: .init(thresholdDBFS: -3)))
            let blanked = dsp.processIQ(impairedSamples)
            try expectEqual(blanked, expected)
        },
        TestCase(name: "audio impulse blanker suppresses a demodulated impulse") {
            let cleanIQ = audioDSPAM(sampleRate: 192_000, count: 19_200)
            var impairedSamples = cleanIQ.samples
            let impulseIndex = 9_600 * 2
            impairedSamples[impulseIndex] = 1.2
            impairedSamples[impulseIndex + 1] = -1
            let impairedIQ = IQBuffer(
                samples: impairedSamples,
                sampleRate: cleanIQ.sampleRate,
                centerFrequency: cleanIQ.centerFrequency
            )
            let clean = Demodulator().process(cleanIQ, mode: .am, squelchDBFS: -85)
            let impaired = Demodulator().process(impairedIQ, mode: .am, squelchDBFS: -85)
            let suppressed = Demodulator().process(
                impairedIQ,
                mode: .am,
                squelchDBFS: -85,
                configuration: .init(impulseBlanker: .init(thresholdDBFS: -3))
            )
            guard let clean, let impaired, let suppressed else {
                throw TestFailure("AM demodulation returned no audio")
            }

            let impairedError = audioDSPMaximumDifference(impaired.samples, clean.samples)
            let suppressedError = audioDSPMaximumDifference(suppressed.samples, clean.samples)
            try expect(suppressedError < impairedError * 0.35, "Impulse error: \(impairedError) -> \(suppressedError)")
        },
        TestCase(name: "audio DSP state is identical across uneven IQ chunks") {
            var inputSamples = audioDSPFM(sampleRate: 192_000, count: 38_400).samples
            for sampleIndex in [4_000, 17_000, 30_000] {
                inputSamples[sampleIndex * 2] = 1.1
                inputSamples[sampleIndex * 2 + 1] = -1
            }
            let input = IQBuffer(
                samples: inputSamples,
                sampleRate: 192_000,
                centerFrequency: 100_000_000
            )
            let configuration = AudioDSPConfiguration(
                lowPassHz: 5_000,
                highPassHz: 100,
                agc: .init(targetDBFS: -18, attackSeconds: 0.01, releaseSeconds: 0.1),
                impulseBlanker: .init(thresholdDBFS: -3)
            )
            let whole = Demodulator().process(
                input,
                mode: .fm,
                squelchDBFS: -85,
                configuration: configuration
            )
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
                if let audio = splitDemodulator.process(
                    chunk,
                    mode: .fm,
                    squelchDBFS: -85,
                    configuration: configuration
                ) {
                    splitSamples.append(contentsOf: audio.samples)
                }
                start = end
            }
            guard let whole else { throw TestFailure("Whole FM buffer returned no audio") }
            try expectEqual(splitSamples.count, whole.samples.count)
            try expect(audioDSPMaximumDifference(splitSamples, whole.samples) < 1e-6)
        },
        TestCase(name: "audio DSP rejects invalid settings and accepts valid boundaries") {
            let invalid = [
                AudioDSPConfiguration(lowPassHz: 0),
                AudioDSPConfiguration(lowPassHz: .nan),
                AudioDSPConfiguration(lowPassHz: 24_000),
                AudioDSPConfiguration(highPassHz: -.infinity),
                AudioDSPConfiguration(notchHz: -1),
                AudioDSPConfiguration(notchHz: .infinity),
                AudioDSPConfiguration(lowPassHz: 1_000, highPassHz: 2_000),
                AudioDSPConfiguration(lowPassHz: 1_000, highPassHz: 1_000),
                AudioDSPConfiguration(agc: .init(targetDBFS: 1)),
                AudioDSPConfiguration(agc: .init(targetDBFS: .nan)),
                AudioDSPConfiguration(agc: .init(attackSeconds: 0)),
                AudioDSPConfiguration(agc: .init(releaseSeconds: .infinity)),
                AudioDSPConfiguration(impulseBlanker: .init(thresholdDBFS: 1)),
                AudioDSPConfiguration(impulseBlanker: .init(thresholdDBFS: .nan))
            ]
            for configuration in invalid {
                try expectInvalidAudioDSPConfiguration(configuration)
            }
            try AudioDSPConfiguration(
                lowPassHz: 23_999,
                highPassHz: 1,
                notchHz: 1_000,
                agc: .init(targetDBFS: -120, attackSeconds: 1e-6, releaseSeconds: 10),
                impulseBlanker: .init(thresholdDBFS: -120)
            ).validate()
            try AudioDSPConfiguration(
                agc: .init(targetDBFS: 0),
                impulseBlanker: .init(thresholdDBFS: 0)
            ).validate()
            try AudioDSPConfiguration().validate()

            let input = audioDSPFM(sampleRate: 192_000, count: 1_920)
            try expect(Demodulator().process(
                input,
                mode: .fm,
                squelchDBFS: -85,
                configuration: .init(lowPassHz: 0)
            ) == nil)
        },
        TestCase(name: "default audio DSP and demodulator configuration preserve identity") {
            let configuration = AudioDSPConfiguration()
            var samples = audioDSPTone(amplitude: 0.2)
            let original = samples
            AudioDSP(configuration: configuration).processAudio(&samples)
            try expectEqual(samples, original)
            try expect(configuration.isPassthrough)

            let input = audioDSPFM(sampleRate: 192_000, count: 38_400)
            let omitted = Demodulator().process(input, mode: .fm, squelchDBFS: -85)
            let explicitDefault = Demodulator().process(
                input,
                mode: .fm,
                squelchDBFS: -85,
                configuration: configuration
            )
            guard let omitted, let explicitDefault else {
                throw TestFailure("Default FM demodulation returned no audio")
            }
            try expectEqual(explicitDefault.sampleRate, omitted.sampleRate)
            try expectEqual(explicitDefault.samples, omitted.samples)
        }
    ]
}
