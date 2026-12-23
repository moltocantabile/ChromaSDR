import ChromaSDRCore
import Foundation

private let noiseReductionSampleRate = 48_000.0
private let noiseReductionConfiguration = AudioDSPConfiguration.NoiseReduction(
    reductionDB: 12,
    noiseFloorDBFS: -70,
    adaptationSeconds: 0.5
)

private struct AudioNoiseGenerator {
    var state: UInt64

    mutating func next() -> Float {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let value = Float((state >> 24) & 0xffff_ffff) / Float(0xffff_ffff)
        return value * 2 - 1
    }
}

private func noiseReductionTone(
    frequency: Double,
    amplitude: Double,
    count: Int,
    phase: Double = 0
) -> [Float] {
    (0..<count).map { index in
        Float(amplitude * sin(2 * Double.pi * frequency * Double(index) / noiseReductionSampleRate + phase))
    }
}

private func noiseReductionWhiteNoise(amplitude: Double, count: Int, seed: UInt64) -> [Float] {
    var generator = AudioNoiseGenerator(state: seed)
    return (0..<count).map { _ in generator.next() * Float(amplitude) }
}

private func noiseReductionMixture(count: Int = 48_000) -> [Float] {
    zip(
        noiseReductionTone(frequency: 1_000, amplitude: 0.1, count: count),
        noiseReductionWhiteNoise(amplitude: 0.03, count: count, seed: 0x5eed)
    ).map(+)
}

private func noiseReductionRMS(_ samples: ArraySlice<Float>) -> Double {
    guard !samples.isEmpty else { return 0 }
    return sqrt(samples.reduce(0.0) { $0 + Double($1 * $1) } / Double(samples.count))
}

private func noiseReductionRMSDBFS(_ samples: ArraySlice<Float>) -> Double {
    20 * log10(max(noiseReductionRMS(samples), 1e-24))
}

private func noiseReductionToneComponents(_ samples: ArraySlice<Float>, frequency: Double) -> (cosine: Double, sine: Double) {
    var cosine = 0.0
    var sine = 0.0
    for (offset, sample) in samples.enumerated() {
        let angle = 2 * Double.pi * frequency * Double(offset) / noiseReductionSampleRate
        cosine += Double(sample) * cos(angle)
        sine += Double(sample) * sin(angle)
    }
    let scale = 2 / Double(samples.count)
    return (cosine * scale, sine * scale)
}

private func noiseReductionToneAmplitude(_ samples: ArraySlice<Float>, frequency: Double) -> Double {
    let components = noiseReductionToneComponents(samples, frequency: frequency)
    return sqrt(components.cosine * components.cosine + components.sine * components.sine)
}

private func noiseReductionSNR(_ samples: ArraySlice<Float>, frequency: Double) -> Double {
    let components = noiseReductionToneComponents(samples, frequency: frequency)
    var residualPower = 0.0
    for (offset, sample) in samples.enumerated() {
        let angle = 2 * Double.pi * frequency * Double(offset) / noiseReductionSampleRate
        let residual = Double(sample) - components.cosine * cos(angle) - components.sine * sin(angle)
        residualPower += residual * residual
    }
    residualPower /= Double(samples.count)
    let signalPower = (components.cosine * components.cosine + components.sine * components.sine) / 2
    return 10 * log10(max(signalPower, 1e-24) / max(residualPower, 1e-24))
}

private func noiseReductionChannel(_ samples: [Float], channel: Int, channelCount: Int) -> [Float] {
    stride(from: channel, to: samples.count, by: channelCount).map { samples[$0] }
}

private func expectNoiseReductionEqual(_ actual: [Float], _ expected: [Float]) throws {
    guard actual.count == expected.count else {
        throw TestFailure("Audio counts differ: \(actual.count) != \(expected.count)")
    }
    guard actual == expected else {
        let difference = zip(actual, expected).reduce(0.0) { max($0, abs(Double($1.0 - $1.1))) }
        throw TestFailure("Audio differs by up to \(difference)")
    }
}

private func expectInvalidNoiseReduction(_ configuration: AudioDSPConfiguration) throws {
    do {
        try configuration.validate()
    } catch is AudioDSPError {
        return
    }
    throw TestFailure("Noise-reduction configuration should be invalid: \(configuration)")
}

private func weakFMNoisyCarrier() -> IQBuffer {
    var random = AudioNoiseGenerator(state: 0x6262_1000)
    var samples = [Float]()
    samples.reserveCapacity(720_000)
    for _ in 0..<360_000 {
        samples.append(0.22 + 0.2 * (random.next() + random.next() + random.next()))
        samples.append(0.2 * (random.next() + random.next() + random.next()))
    }
    return IQBuffer(samples: samples, sampleRate: 240_000, centerFrequency: 100_000_000)
}

private func weakFMAudio(_ buffer: IQBuffer, reduce: Bool) throws -> [Float] {
    let dsp = AudioDSPConfiguration(noiseReduction: reduce ? .init() : nil, weakFM: true)
    guard let audio = Demodulator().process(buffer, mode: .wfm, squelchDBFS: -.infinity,
                                             configuration: dsp), audio.channelLayout == .stereo else {
        throw TestFailure("Missing weak carrier audio")
    }
    return noiseReductionChannel(audio.samples, channel: 0, channelCount: 2)
}

// Integrate the same positive-frequency bins for reference, error and noise.
private func weakFMBand(_ audio: ArraySlice<Float>) -> (power: Double, peak: Double) {
    let size = 32_768
    var iq = [Float](repeating: 0, count: 2 * size)
    for (index, value) in audio.suffix(size).enumerated() { iq[index * 2] = value }
    let buffer = IQBuffer(samples: iq, sampleRate: noiseReductionSampleRate, centerFrequency: 0)
    let bins = SpectrumAnalyzer(fftSize: size).process(buffer).binsDBFS
    let last = size / 2 + Int(5_000 * Double(size) / noiseReductionSampleRate)
    let power = bins[(size / 2 + 1)...last].map { pow(10, Double($0) / 10) }
    return (power.reduce(0, +), power.max() ?? 0)
}

// A plucked melody and short, inharmonic percussion bursts at known times.
// Modulate before adding I/Q noise so both FM discriminators face the same fades.
private func musicCarrier(noisy: Bool, duration: Double = 1.2, rate: Double = 240_000) -> IQBuffer {
    var random = AudioNoiseGenerator(state: 0xf00d_3912)
    let notes = [185.0, 246.94, 293.66, 369.99, 415.30, 329.63]
    let noteLength = Int(0.2 * rate)
    let count = Int(duration * rate)
    var samples = [Float]()
    samples.reserveCapacity(2 * count)
    var phase = 0.0
    for n in 0..<count {
        let t = Double(n % noteLength) / rate
        let pitch = notes[n / noteLength % notes.count]
        let angle = 2 * Double.pi * pitch * t + 0.08 * sin(2 * .pi * 5 * t)
        let envelope = (1 - exp(-800 * t)) * exp(-8 * t)
        let note = sin(angle) + 0.44 * sin(2 * angle) + 0.27 * sin(5 * angle) + 0.19 * sin(8 * angle)
        let hit = max(0, t - 0.105)
        let strike = sin(2 * .pi * 2_473 * hit) + sin(2 * .pi * 3_782 * hit)
        let deviationHz = 18_000 * envelope * note + 10_000 * exp(-70 * hit) * strike
        phase += 2 * .pi * deviationHz / rate
        let noise = noisy ? Float(0.16) : 0
        samples.append(0.18 * Float(cos(phase)) + noise * (random.next() + random.next() + random.next()))
        samples.append(0.18 * Float(sin(phase)) + noise * (random.next() + random.next() + random.next()))
    }
    return IQBuffer(samples: samples, sampleRate: rate, centerFrequency: 107_500_000)
}

private func musicAudio(
    _ input: IQBuffer,
    reduction: AudioDSPConfiguration.NoiseReduction? = .init(profile: .music),
    decoder: Demodulator = Demodulator()
) throws -> [Float] {
    let config = AudioDSPConfiguration(noiseReduction: reduction, weakFM: true)
    guard let audio = decoder.process(input, mode: .wfm, squelchDBFS: -.infinity, configuration: config),
          audio.channelLayout == .stereo, audio.sampleRate == 48_000 else {
        throw TestFailure("Missing Weak FM music output")
    }
    let mono = noiseReductionChannel(audio.samples, channel: 0, channelCount: 2)
    try expectNoiseReductionEqual(mono, noiseReductionChannel(audio.samples, channel: 1, channelCount: 2))
    try expect(mono.allSatisfy { $0.isFinite && abs($0) < 1 })
    return mono
}

private func musicScore(_ reference: ArraySlice<Float>, _ output: ArraySlice<Float>) -> (sdr: Double, gainDB: Double) {
    let power = reference.reduce(0.0) { $0 + Double($1 * $1) }
    let gain = zip(output, reference).reduce(0.0) { $0 + Double($1.0 * $1.1) } / power
    let error = zip(output, reference).reduce(0.0) { sum, pair in
        let residual = Double(pair.0) - gain * Double(pair.1)
        return sum + residual * residual
    }
    return (10 * log10(power * gain * gain / error), 20 * log10(gain))
}

public func audioNoiseReductionTests() -> [TestCase] {
    [
        TestCase(name: "WFM denoising Music edits keep live audio and RDS continuous") {
            let input = playbackRDSSignal(offsetHz: 0)
            let live = Demodulator()
            let reference = Demodulator()
            let count = 3_840 // 10 ms of I/Q, shorter than the Music analysis window.
            var quietest = 0.0
            for block in 0..<120 {
                let start = block * count
                let chunk = IQBuffer(samples: Array(input.samples[(2 * start)..<(2 * (start + count))]),
                                     sampleRate: input.sampleRate, centerFrequency: input.centerFrequency,
                                     firstSampleIndex: UInt64(start))
                let profile: AudioDSPConfiguration.NoiseReduction.Profile = (60..<100).contains(block) ? .music : .standard
                let reduction = AudioDSPConfiguration.NoiseReduction(reductionDB: block < 80 ? 12 : 18, profile: profile)
                let audio = try musicAudio(chunk, reduction: reduction, decoder: live)
                let plain = try musicAudio(chunk, reduction: nil, decoder: reference)
                try expectEqual(live.rdsState, reference.rdsState)
                try expectEqual(audio.count, plain.count)
                if block >= 50 { quietest = min(quietest, noiseReductionRMSDBFS(audio[...])) }
            }
            try expect(live.rdsState.validGroups > 0)
            try expect(quietest > -42, "Audio gap during Music edits, quietest 10 ms at \(quietest) dBFS")
        },
        TestCase(name: "WFM denoising Music separates centered I/Q leakage from changing modulation") {
            let delay = AudioNoiseReduction.musicLatencySamples
            let clean = musicCarrier(noisy: false)
            let reference = try musicAudio(clean, reduction: nil).dropFirst(9_600).dropLast(delay)
            for input in [clean, musicCarrier(noisy: true)] {
                // A stable receiver offset can exceed the wanted carrier.
                var samples = input.samples
                for i in stride(from: 0, to: samples.count, by: 2) {
                    samples[i] += 0.23
                    samples[i + 1] -= 0.19
                }
                let iq = IQBuffer(samples: samples, sampleRate: input.sampleRate, centerFrequency: input.centerFrequency)
                let plain = try musicAudio(iq, reduction: nil)
                let result = try musicAudio(iq)
                let before = musicScore(reference, plain.dropFirst(9_600))
                let after = musicScore(reference, result.dropFirst(9_600 + delay))
                let report = String(format: "Music with center leakage SI-SDR %.2f to %.2f dB, gain %.2f dB",
                                    before.sdr, after.sdr, after.gainDB)
                print(report)
                try expect(after.sdr > 6 && after.sdr > before.sdr + 3, report)
            }
        },
        TestCase(name: "WFM denoising Music preserves a centered carrier with shallow musical modulation") {
            // Most power lies in the center line, but the envelope is constant.
            let rate = 240_000.0
            var samples: [Float] = []
            for i in 0..<96_000 {
                let t = Double(i) / rate
                let phase = 0.6 * sin(2 * .pi * 750 * t) + 0.25 * sin(2 * .pi * 1_250 * t)
                samples.append(Float(cos(phase)))
                samples.append(Float(sin(phase)))
            }
            let input = IQBuffer(samples: samples, sampleRate: rate, centerFrequency: 107_500_000)
            let plain = try musicAudio(input, reduction: nil).dropFirst(9_600)
            let music = try musicAudio(input).dropFirst(9_600 + AudioNoiseReduction.musicLatencySamples)
            let difference = zip(plain, music).map(-)
            try expect(noiseReductionRMS(difference[...]) < 1e-6, "Altered a clean carrier")
        },
        TestCase(name: "WFM denoising Music improves changing notes and attacks through noisy I/Q") {
            let delay = AudioNoiseReduction.musicLatencySamples
            let clean = try musicAudio(musicCarrier(noisy: false), reduction: nil)
            let noisy = musicCarrier(noisy: true)
            let plain = try musicAudio(noisy, reduction: nil)
            let standard = try musicAudio(noisy, reduction: .init())
            let music = try musicAudio(noisy)
            let span = 4_800..<(clean.count - delay)
            let reference = clean[span]
            let raw = musicScore(reference, plain[span])
            let baseline = musicScore(reference, standard.dropFirst(span.lowerBound + AudioNoiseReduction.latencySamples))
            let enhanced = musicScore(reference, music.dropFirst(span.lowerBound + delay))
            var hits: [Float] = []
            var expected: [Float] = []
            for start in stride(from: 5_040, to: clean.count - delay, by: 9_600) {
                hits += music[(start + delay)..<(start + delay + 960)]
                expected += clean[start..<(start + 960)]
            }
            let strike = musicScore(expected[...], hits[...])
            let report = String(format: "Music I/Q SI-SDR raw %.2f, standard %.2f, music %.2f dB, gain %.2f dB, attack SI-SDR %.2f dB",
                                raw.sdr, baseline.sdr, enhanced.sdr, enhanced.gainDB, strike.sdr)
            print(report)
            try expect(enhanced.sdr > baseline.sdr + 0.5 && enhanced.sdr > raw.sdr + 2, report)
            try expect(enhanced.gainDB > raw.gainDB - 2 && strike.sdr > 2, report)
        },
        TestCase(name: "WFM denoising Music preserves clear RF and zero reduction and suppresses carrier hiss") {
            let delay = AudioNoiseReduction.musicLatencySamples
            let clear = musicCarrier(noisy: false, duration: 0.4)
            let noisy = weakFMNoisyCarrier()
            for (input, amount) in [(clear, 12.0), (noisy, 0.0)] {
                let plain = try musicAudio(input, reduction: nil).dropLast(delay).dropFirst(6_000)
                let output = try musicAudio(input, reduction: .init(reductionDB: amount, profile: .music))
                let diff = zip(output.dropFirst(delay + 6_000), plain).map(-)
                try expect(noiseReductionRMS(diff[...]) < 1e-5, "Music bypass error \(noiseReductionRMS(diff[...]))")
            }
            let before = try musicAudio(noisy, reduction: nil).dropLast(delay)
            let after = try musicAudio(noisy).dropFirst(delay)
            let filtered = weakFMBand(after)
            let suppression = 10 * log10(weakFMBand(before).power / filtered.power)
            try expect(suppression > 9 && filtered.peak / filtered.power < 0.02, "Music hiss attenuation \(suppression) dB")
        },
        TestCase(name: "WFM denoising Music keeps RDS data and operates across discriminator rates") {
            let rds = playbackRDSSignal(offsetHz: 0)
            let plain = Demodulator()
            let music = Demodulator()
            _ = try musicAudio(rds, reduction: nil, decoder: plain)
            _ = try musicAudio(rds, decoder: music)
            try expect(plain.rdsState.validGroups > 0)
            try expectEqual(music.rdsState, plain.rdsState)
            for rate in [96_000.0, 192_000, 240_000, 1_024_000] {
                let input = musicCarrier(noisy: false, duration: 0.21, rate: rate)
                let clean = try musicAudio(input, reduction: nil)
                let output = try musicAudio(input)
                let delay = AudioNoiseReduction.musicLatencySamples
                try expectEqual(output.count, clean.count)
                let difference = zip(output.dropFirst(delay + 6_000), clean.dropFirst(6_000)).map(-)
                try expect(noiseReductionRMS(difference[...]) < 1e-5, "Music bypass at \(rate) Hz")
            }
        },
        TestCase(name: "WFM denoising Music is independent of I/Q chunks and resets on retune and gaps") {
            let iq = musicCarrier(noisy: true, duration: 0.33)
            let expected = try musicAudio(iq)
            let decoder = Demodulator()
            var actual = [Float]()
            var index = 0
            for length in [43, 3_249, 2_048, 9_777, 11_013, iq.count] {
                let end = min(index + length, iq.count)
                let part = IQBuffer(samples: Array(iq.samples[(2 * index)..<(2 * end)]),
                                    sampleRate: iq.sampleRate, centerFrequency: iq.centerFrequency,
                                    firstSampleIndex: UInt64(index))
                actual += try musicAudio(part, decoder: decoder)
                index = end
            }
            try expectNoiseReductionEqual(actual, expected)
            for (center, start) in [(iq.centerFrequency, iq.count + 1),
                                    (iq.centerFrequency + 200_000, 2 * iq.count + 1)] {
                let changed = IQBuffer(samples: iq.samples, sampleRate: iq.sampleRate, centerFrequency: center,
                                       firstSampleIndex: UInt64(start))
                try expectNoiseReductionEqual(try musicAudio(changed, decoder: decoder), expected)
            }
            decoder.reset()
            try expectNoiseReductionEqual(try musicAudio(iq, decoder: decoder), expected)
        },
        TestCase(name: "WFM denoising follows RF fades while preserving a clean broadcast") {
            let latency = AudioNoiseReduction.latencySamples
            let impaired = weakFMNoisyCarrier()
            let before = try weakFMAudio(impaired, reduce: false).dropLast(latency)
            let after = try weakFMAudio(impaired, reduce: true).dropFirst(latency)
            let suppression = 10 * log10(weakFMBand(before).power / weakFMBand(after).power)
            let signal = WFMTestSignal(leftAmplitude: 0.1, rightAmplitude: 0.07)
            let clear = signal.iq(duration: 0.3, sampleRate: 240_000)
            let reference = try weakFMAudio(clear, reduce: false).dropLast(latency)
            let filtered = try weakFMAudio(clear, reduce: true).dropFirst(latency)
            let error = zip(reference, filtered).map(-)
            let relativeError = noiseReductionRMS(error.suffix(9_600)) / noiseReductionRMS(reference.suffix(9_600))
            let report = String(format: "WFM RF hiss attenuation %.2f dB, clean relative error %.6f",
                                suppression, relativeError)
            try expect(suppression > 6 && relativeError < 0.01, report)
            print(report)
        },
        TestCase(name: "WFM denoising reduces 5 kHz hiss and preserves sustained and changing harmonics") {
            // Mix known audio into demodulated 5 kHz hiss to retain a clean reference.
            let mono = try weakFMAudio(weakFMNoisyCarrier(), reduce: false)
            let scale = Float(0.035 / noiseReductionRMS(mono[...]))
            let noise = mono.map { $0 * scale }
            let latency = AudioNoiseReduction.latencySamples
            let configuration = AudioDSPConfiguration(noiseReduction: .init(), weakFM: true)
            var hiss = noise
            AudioDSP(configuration: configuration).processAudio(&hiss)
            let inputBand = weakFMBand(noise.dropLast(latency))
            let outputBand = weakFMBand(hiss[...])
            let attenuationDB = 10 * log10(inputBand.power / outputBand.power)
            let peakFraction = outputBand.peak / outputBand.power
            try expect(attenuationDB > 6, "Weak FM hiss attenuation \(attenuationDB) dB")
            try expect(peakFraction < 0.02, "A narrow tone holds \(peakFraction) of residual power")
            let tone = noiseReductionTone(frequency: 1_000, amplitude: 0.08, count: noise.count)
            var phase = 0.0
            let voice = noise.indices.map { index -> Float in
                let angle = 2 * Double.pi * Double(index) / noiseReductionSampleRate
                phase += 2 * Double.pi * (180 + 32 * sin(2 * angle)) / noiseReductionSampleRate
                let envelope = 0.65 + 0.35 * cos(4 * angle)
                let vowel = 0.07 * sin(phase) + 0.04 * sin(4 * phase) + 0.025 * sin(11 * phase) + 0.015 * sin(18 * phase)
                return Float(envelope * vowel)
            }
            for (name, clean, minimumImprovement, maximumLoss) in [
                ("tone", tone, 4.0, 1.0), ("voice", voice, 3.0, 2.4)
            ] {
                var output = zip(clean, noise).map(+)
                AudioDSP(configuration: configuration).processAudio(&output)
                try expect(output.allSatisfy { $0.isFinite && abs($0) < 1 })
                let reference = clean.dropLast(latency)
                let aligned = output.dropFirst(latency)
                let error = zip(aligned, reference).map(-)
                let signal = weakFMBand(reference).power
                let beforeDB = 10 * log10(signal / inputBand.power)
                let afterDB = 10 * log10(signal / weakFMBand(error[...]).power)
                let projection = zip(aligned, reference).reduce(0.0) { $0 + Double($1.0 * $1.1) }
                let gainDB = 20 * log10(projection / reference.reduce(0.0) { $0 + Double($1 * $1) })
                let report = String(format: "WFM %@ SNR %.2f to %.2f dB, gain %.2f dB, hiss attenuation %.2f dB",
                                    name, beforeDB, afterDB, gainDB, attenuationDB)
                try expect(afterDB - beforeDB > minimumImprovement && abs(gainDB) < maximumLoss, report)
                print(report)
            }
        },
        TestCase(name: "WFM denoising respects zero attenuation, bypass and non-WFM modes") {
            let input = noiseReductionMixture(count: 16_000)
            var output = input
            AudioDSP(configuration: .init(weakFM: true)).processAudio(&output)
            try expectNoiseReductionEqual(output, input)
            AudioDSP(configuration: .init(noiseReduction: .init(reductionDB: 0), weakFM: true)).processAudio(&output)
            let latency = AudioNoiseReduction.latencySamples
            let difference = zip(output.dropFirst(latency + AudioNoiseReduction.hopSize),
                                 input.dropFirst(AudioNoiseReduction.hopSize)).map { abs($0 - $1) }
            try expect((difference.max() ?? .infinity) < 1e-6)
            let iq = WFMTestSignal().iq(duration: 0.12, sampleRate: 240_000)
            for mode in [DemodulationMode.fm, .am] {
                func decode(weak: Bool) -> [Float]? {
                    Demodulator().process(iq, mode: mode, squelchDBFS: -.infinity,
                                          configuration: .init(noiseReduction: .init(), weakFM: weak))?.samples
                }
                guard let normal = decode(weak: false), let inactive = decode(weak: true) else {
                    throw TestFailure("No audio for \(mode)")
                }
                try expectNoiseReductionEqual(normal, inactive)
            }
        },
        TestCase(name: "audio noise reduction zero gain reduction reconstructs delayed input") {
            let configuration = AudioDSPConfiguration.NoiseReduction(
                reductionDB: 0,
                noiseFloorDBFS: -120,
                adaptationSeconds: 0.5
            )
            let input = noiseReductionMixture(count: 12_000)
            var output = input
            AudioDSP(configuration: .init(noiseReduction: configuration)).processAudio(&output)
            let latency = AudioNoiseReduction.latencySamples
            let start = AudioNoiseReduction.hopSize
            let expected = Array(input[start..<(input.count - latency)])
            let difference = zip(output[(start + latency)...], expected).reduce(0.0) {
                max($0, abs(Double($1.0 - $1.1)))
            }
            try expect(difference < 1e-6, "Reconstruction difference: \(difference)")
        },
        TestCase(name: "audio noise reduction attenuates deterministic stationary white noise") {
            let input = noiseReductionWhiteNoise(amplitude: 0.05, count: 48_000, seed: 42)
            var output = input
            AudioDSP(configuration: .init(noiseReduction: .init(
                reductionDB: 24,
                noiseFloorDBFS: -70,
                adaptationSeconds: 0.5
            ))).processAudio(&output)

            let inputDBFS = noiseReductionRMSDBFS(input.suffix(9_600))
            let outputDBFS = noiseReductionRMSDBFS(output.suffix(9_600))
            try expect(inputDBFS - outputDBFS > 16, "Noise attenuation: \(inputDBFS) -> \(outputDBFS) dBFS")
        },
        TestCase(name: "audio noise reduction preserves a tone in stationary noise") {
            let input = noiseReductionMixture()
            var output = input
            AudioDSP(configuration: .init(noiseReduction: noiseReductionConfiguration)).processAudio(&output)

            let inputAmplitude = noiseReductionToneAmplitude(input.suffix(9_600), frequency: 1_000)
            let outputAmplitude = noiseReductionToneAmplitude(output.suffix(9_600), frequency: 1_000)
            let changeDB = 20 * log10(outputAmplitude / inputAmplitude)
            try expect(abs(changeDB) < 1, "Tone amplitude changed by \(changeDB) dB")
        },
        TestCase(name: "audio noise reduction improves tone-to-noise ratio") {
            let input = noiseReductionMixture()
            var output = input
            AudioDSP(configuration: .init(noiseReduction: noiseReductionConfiguration)).processAudio(&output)

            let inputSNR = noiseReductionSNR(input.suffix(9_600), frequency: 1_000)
            let outputSNR = noiseReductionSNR(output.suffix(9_600), frequency: 1_000)
            try expect(outputSNR - inputSNR > 6, "SNR improvement: \(inputSNR) -> \(outputSNR) dB")
        },
        TestCase(name: "audio noise reduction keeps independent stereo channel state") {
            let left = zip(
                noiseReductionTone(frequency: 700, amplitude: 0.1, count: 48_000),
                noiseReductionWhiteNoise(amplitude: 0.04, count: 48_000, seed: 1)
            ).map(+)
            let right = zip(
                noiseReductionTone(frequency: 2_300, amplitude: 0.08, count: 48_000),
                noiseReductionWhiteNoise(amplitude: 0.015, count: 48_000, seed: 2)
            ).map(+)
            var stereo = [Float](repeating: 0, count: left.count * 2)
            for frame in left.indices {
                stereo[frame * 2] = left[frame]
                stereo[frame * 2 + 1] = right[frame]
            }
            AudioDSP(configuration: .init(noiseReduction: noiseReductionConfiguration))
                .processAudio(&stereo, channelCount: 2)

            var leftOutput = left
            var rightOutput = right
            let dsp = AudioDSP(configuration: .init(noiseReduction: noiseReductionConfiguration))
            dsp.processAudio(&leftOutput)
            let rightDSP = AudioDSP(configuration: .init(noiseReduction: noiseReductionConfiguration))
            rightDSP.processAudio(&rightOutput)
            try expectNoiseReductionEqual(noiseReductionChannel(stereo, channel: 0, channelCount: 2), leftOutput)
            try expectNoiseReductionEqual(noiseReductionChannel(stereo, channel: 1, channelCount: 2), rightOutput)
        },
        TestCase(name: "audio noise reduction is invariant across uneven chunks") {
            let input = noiseReductionMixture()
            for weakFM in [false, true] {
                var whole = input
                let configuration = AudioDSPConfiguration(noiseReduction: noiseReductionConfiguration, weakFM: weakFM)
                AudioDSP(configuration: configuration).processAudio(&whole)
                let dsp = AudioDSP(configuration: configuration)
                var split: [Float] = []
                var start = 0
                for length in [1, 511, 512, 513, 4_093, 10_007, 32_363] {
                    let end = min(start + length, input.count)
                    var chunk = Array(input[start..<end])
                    dsp.processAudio(&chunk)
                    split.append(contentsOf: chunk)
                    start = end
                }
                try expectNoiseReductionEqual(split, whole)
            }
        },
        TestCase(name: "audio noise reduction reset discards adaptation and overlap history") {
            guard let stage = AudioNoiseReduction(configuration: noiseReductionConfiguration) else {
                throw TestFailure("Valid noise reduction failed to initialize")
            }
            let input = noiseReductionMixture(count: 12_000)
            var warmup = input
            stage.process(&warmup, channelCount: 1)
            stage.reset()
            var resetOutput = input
            stage.process(&resetOutput, channelCount: 1)
            var freshOutput = input
            guard let fresh = AudioNoiseReduction(configuration: noiseReductionConfiguration) else {
                throw TestFailure("Valid noise reduction failed to initialize")
            }
            fresh.process(&freshOutput, channelCount: 1)
            try expectNoiseReductionEqual(resetOutput, freshOutput)
        },
        TestCase(name: "audio noise reduction resets on channel layout change") {
            guard let stage = AudioNoiseReduction(configuration: noiseReductionConfiguration) else {
                throw TestFailure("Valid noise reduction failed to initialize")
            }
            let mono = noiseReductionMixture(count: 12_000)
            var warmup = mono
            stage.process(&warmup, channelCount: 1)
            var stereo = [Float](repeating: 0, count: mono.count * 2)
            for frame in mono.indices {
                stereo[frame * 2] = mono[frame]
                stereo[frame * 2 + 1] = mono[mono.count - 1 - frame]
            }
            let originalStereo = stereo
            stage.process(&stereo, channelCount: 2)
            var freshOutput = originalStereo
            guard let fresh = AudioNoiseReduction(configuration: noiseReductionConfiguration) else {
                throw TestFailure("Valid noise reduction failed to initialize")
            }
            fresh.process(&freshOutput, channelCount: 2)
            try expectNoiseReductionEqual(stereo, freshOutput)
        },
        TestCase(name: "audio noise reduction validates controls and rejects invalid configuration") {
            let invalid = [
                AudioDSPConfiguration.NoiseReduction(reductionDB: -0.1),
                AudioDSPConfiguration.NoiseReduction(reductionDB: 24.1),
                AudioDSPConfiguration.NoiseReduction(reductionDB: .nan),
                AudioDSPConfiguration.NoiseReduction(noiseFloorDBFS: -120.1),
                AudioDSPConfiguration.NoiseReduction(noiseFloorDBFS: 0.1),
                AudioDSPConfiguration.NoiseReduction(noiseFloorDBFS: .infinity),
                AudioDSPConfiguration.NoiseReduction(adaptationSeconds: 0.009),
                AudioDSPConfiguration.NoiseReduction(adaptationSeconds: 10.1),
                AudioDSPConfiguration.NoiseReduction(adaptationSeconds: .nan)
            ]
            for controls in invalid {
                try expectInvalidNoiseReduction(.init(noiseReduction: controls))
                try expect(AudioNoiseReduction(configuration: controls) == nil)
            }
            try AudioDSPConfiguration(noiseReduction: .init(
                reductionDB: 0,
                noiseFloorDBFS: -120,
                adaptationSeconds: 0.01
            )).validate()
            try AudioDSPConfiguration(noiseReduction: .init(
                reductionDB: 24,
                noiseFloorDBFS: 0,
                adaptationSeconds: 10
            )).validate()
            try AudioDSPConfiguration().validate()
            try expect(AudioDSPConfiguration().noiseReduction == nil)
            try expect(AudioDSPConfiguration().isPassthrough)
        },
        TestCase(name: "audio noise reduction bypasses invalid layout and bounds latency and output") {
            guard let stage = AudioNoiseReduction(configuration: noiseReductionConfiguration) else {
                throw TestFailure("Valid noise reduction failed to initialize")
            }
            var invalid = [Float](repeating: 0.1, count: 7)
            let original = invalid
            stage.process(&invalid, channelCount: 2)
            stage.process(&invalid, channelCount: 0)
            try expectEqual(invalid, original)

            let input = noiseReductionTone(frequency: 1_000, amplitude: 0.2, count: 12_000)
                + noiseReductionWhiteNoise(amplitude: 0.02, count: 12_000, seed: 7)
            var output = input
            stage.process(&output, channelCount: 1)
            try expectEqual(output.count, input.count)
            try expect(output.prefix(AudioNoiseReduction.latencySamples).allSatisfy { $0 == 0 })
            try expect(output.allSatisfy { $0.isFinite && abs($0) <= 1 })
            try expect(!output.suffix(4_000).allSatisfy { $0 == 0 })
        },
        TestCase(name: "audio noise reduction runs before automatic gain control") {
            let agc = AudioDSPConfiguration.AutomaticGainControl(
                targetDBFS: -20,
                attackSeconds: 0.005,
                releaseSeconds: 0.05
            )
            var combinedOutput = noiseReductionMixture(count: 12_000)
            AudioDSP(configuration: .init(agc: agc, noiseReduction: noiseReductionConfiguration))
                .processAudio(&combinedOutput)

            var referenceOutput = noiseReductionMixture(count: 12_000)
            guard let stage = AudioNoiseReduction(configuration: noiseReductionConfiguration) else {
                throw TestFailure("Valid noise reduction failed to initialize")
            }
            stage.process(&referenceOutput, channelCount: 1)
            AudioDSP(configuration: .init(agc: agc)).processAudio(&referenceOutput)
            try expectNoiseReductionEqual(combinedOutput, referenceOutput)
        },
        TestCase(name: "audio noise reduction floor preserves very low-level audio") {
            let configuration = AudioDSPConfiguration.NoiseReduction(
                reductionDB: 24,
                noiseFloorDBFS: -60,
                adaptationSeconds: 0.1
            )
            let input = noiseReductionWhiteNoise(amplitude: 0.0001, count: 48_000, seed: 9)
            var output = input
            AudioDSP(configuration: .init(noiseReduction: configuration)).processAudio(&output)
            let changeDB = noiseReductionRMSDBFS(output.suffix(9_600))
                - noiseReductionRMSDBFS(input.suffix(9_600))
            try expect(abs(changeDB) < 0.1, "Low-level audio changed by \(changeDB) dB")
        }
    ]
}
