import ChromaSDRCore
import Foundation

struct WFMTestSignal {
    var leftHz: Double = 1_000
    var rightHz: Double = 3_000
    var leftAmplitude: Double = 0.25
    var rightAmplitude: Double = 0.18
    var leftDC: Double = 0
    var rightDC: Double = 0
    var pilotAmplitude: Double = 0.1
    var pilotOffsetHz: Double = 0
    var pilotPhase: Double = 0

    func sample(at time: Double) -> (left: Float, right: Float, sum: Float, multiplex: Float) {
        let left = leftDC + leftAmplitude * cos(2 * Double.pi * leftHz * time)
        let right = rightDC + rightAmplitude * cos(2 * Double.pi * rightHz * time)
        let pilotAngle = 2 * Double.pi * (19_000 + pilotOffsetHz) * time + pilotPhase
        let sum = left + right
        let multiplex = sum + pilotAmplitude * cos(pilotAngle) + (left - right) * cos(2 * pilotAngle)
        return (Float(left), Float(right), Float(sum), Float(multiplex))
    }

    func fixture(duration: Double) -> (multiplex: [Float], sum: [Float]) {
        let count = Int((duration * WFMStereoDecoder.inputSampleRate).rounded())
        var multiplex = [Float](repeating: 0, count: count)
        var sum = [Float](repeating: 0, count: count / 2)
        for index in 0..<count {
            let values = sample(at: Double(index) / WFMStereoDecoder.inputSampleRate)
            multiplex[index] = values.multiplex
            if index.isMultiple(of: 2) { sum[index / 2] = values.sum }
        }
        return (multiplex, sum)
    }

    func iq(duration: Double, sampleRate: Double = 192_000, centerFrequency: Double = 100_000_000) -> IQBuffer {
        let count = Int((duration * sampleRate).rounded())
        var samples = [Float](repeating: 0, count: count * 2)
        var phase = 0.0
        for index in 0..<count {
            let multiplex = Double(sample(at: Double(index) / sampleRate).multiplex)
            phase += 2 * Double.pi * 75_000 * multiplex / sampleRate
            samples[index * 2] = Float(0.5 * cos(phase))
            samples[index * 2 + 1] = Float(0.5 * sin(phase))
        }
        return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: centerFrequency)
    }
}

private func wfmDeemphasisGain(_ frequencyHz: Double) -> Double {
    let feedback = exp(-2 * Double.pi * 2_122 / WFMStereoDecoder.outputSampleRate)
    let angle = 2 * Double.pi * frequencyHz / WFMStereoDecoder.outputSampleRate
    return (1 - feedback) / hypot(1 - feedback * cos(angle), feedback * sin(angle))
}

private func wfmChannel(_ audio: AudioBuffer, _ channel: Int) -> [Float] {
    guard audio.channelLayout == .stereo else { return [] }
    return stride(from: channel, to: audio.samples.count, by: 2).map { audio.samples[$0] }
}

private func wfmToneAmplitude(_ samples: [Float], frequencyHz: Double) -> Double {
    guard !samples.isEmpty else { return 0 }
    var real = 0.0
    var imaginary = 0.0
    for (index, sample) in samples.enumerated() {
        let angle = 2 * Double.pi * frequencyHz * Double(index) / WFMStereoDecoder.outputSampleRate
        real += Double(sample) * cos(angle)
        imaginary += Double(sample) * sin(angle)
    }
    return 2 * sqrt(real * real + imaginary * imaginary) / Double(samples.count)
}

private func wfmSettledChannel(_ audio: AudioBuffer, _ channel: Int, dropSeconds: Double = 0.12) -> [Float] {
    let samples = wfmChannel(audio, channel)
    let start = min(samples.count, Int((dropSeconds * WFMStereoDecoder.outputSampleRate).rounded()))
    let end = min(samples.count, start + Int((0.12 * WFMStereoDecoder.outputSampleRate).rounded()))
    return Array(samples[start..<end])
}

private func wfmMaximumDifference(_ lhs: [Float], _ rhs: [Float]) -> Double {
    zip(lhs, rhs).reduce(0.0) { max($0, abs(Double($1.0 - $1.1))) }
}

private func wfmMean(_ samples: [Float]) -> Double {
    guard !samples.isEmpty else { return 0 }
    return samples.reduce(0.0) { $0 + Double($1) } / Double(samples.count)
}

// Cambridge DSP Exercise 14, little-endian complex Float32.
private func wfmBroadcastTests() -> [TestCase] {
    guard let path = ProcessInfo.processInfo.environment["CHROMASDR_RDS_CAMBRIDGE_WIDEBAND_IQ"] else {
        return []
    }
    return [TestCase(name: "RDS Cambridge wideband WFM separates three recorded stations by VFO") {
        let data = try rdsCambridgeIQ(path: path, wideband: true)
        let sampleRate = 3_600_000.0
        let center = 97_000_000.0
        let stations: [(hz: Double, pi: UInt16?, ps: String?, groups: UInt64, repaired: UInt64)] = [
            (96_000_000, 0xC41A, "BBC Camb", 39, 0),
            (97_000_000, nil, nil, 0, 0),
            (97_200_000, 0xCE83, " Cam FM", 38, 1),
            (98_500_000, 0xC201, "Radio 1", 39, 0)
        ]
        let id = UUID()
        func configuration(_ frequency: Double) throws -> VFOSet {
            let slice = VFOSliceConfiguration(id: id, centerFrequencyHz: frequency, mode: .wfm, squelchDBFS: -110)
            return try VFOSet(slices: [slice], selectedSliceID: id,
                              receiverCenterFrequencyHz: center, sampleRateHz: sampleRate)
        }
        let bank = VFODemodulatorBank(try configuration(center))
        try data.withUnsafeBytes { bytes in
            let samples = bytes.bindMemory(to: Float.self)
            let count = samples.count / 2
            var sampleIndex: UInt64 = 0
            for station in stations {
                bank.update(try configuration(station.hz))
                var frames = 0
                var state = RDSState()
                var locked = false
                for start in stride(from: 0, to: count, by: 16_381) {
                    let end = min(start + 16_381, count)
                    let buffer = IQBuffer(samples: Array(samples[(start * 2)..<(end * 2)]),
                                          sampleRate: sampleRate, centerFrequency: center,
                                          firstSampleIndex: sampleIndex)
                    sampleIndex += UInt64(buffer.count)
                    guard let output = bank.process(buffer).selected, let audio = output.audio else {
                        throw TestFailure("No WFM output at \(station.hz) Hz, sample \(start)")
                    }
                    frames += audio.frameCount
                    state = output.rdsState
                    locked = output.wfmStereoStatus.isLocked
                    if let pi = state.programmeIdentification { try expectEqual(pi, station.pi) }
                    if station.pi == nil {
                        try expect(!locked && state.validGroups == 0, "Vacant channel retained stereo or RDS")
                    }
                }
                try expectEqual(locked, station.pi != nil, "Stereo pilot at \(station.hz) Hz")
                try expectNear(Double(frames), Double(count) * 48_000 / sampleRate, tolerance: 1)
                try expectEqual(state.programmeIdentification, station.pi)
                try expectEqual(state.programmeService, station.ps)
                try expectEqual(state.validGroups, station.groups, "Groups at \(station.hz) Hz")
                try expectEqual(state.correctedGroups, station.repaired, "Repairs at \(station.hz) Hz")
                let pi = state.programmeIdentification.map { String($0, radix: 16) } ?? "none"
                print("WFM \(station.hz) Hz  PI \(pi)  PS '\(state.programmeService ?? "")'  groups \(state.validGroups)")
            }
        }
    }]
}

public func wfmStereoTests() -> [TestCase] {
    [
        TestCase(name: "WFM Weak FM measures an offset pilot without declaring lock and resets on gaps") {
            let receiver = Demodulator()
            let weak = AudioDSPConfiguration(weakFM: true)
            let signal = WFMTestSignal(pilotAmplitude: 0.01, pilotOffsetHz: -4.1)
            let input = signal.iq(duration: 2.05, sampleRate: 192_000)
            for start in stride(from: 0, to: input.count, by: 16_381) {
                let end = min(start + 16_381, input.count)
                let block = IQBuffer(samples: Array(input.samples[(start * 2)..<(end * 2)]),
                                     sampleRate: input.sampleRate, centerFrequency: input.centerFrequency,
                                     firstSampleIndex: UInt64(start))
                _ = receiver.process(block, mode: .wfm, squelchDBFS: -95, configuration: weak)
                if end < 384_000 { try expect(receiver.wfmStereoStatus.pilotContrastDB == nil) }
            }
            let status = receiver.wfmStereoStatus
            try expect((status.pilotContrastDB ?? 0) > 18)
            try expect(!status.pilotPresent && !status.isLocked && status.blend == 0)
            let gap = IQBuffer(samples: Array(input.samples.prefix(4_096)), sampleRate: input.sampleRate,
                               centerFrequency: input.centerFrequency, discontinuity: true)
            _ = receiver.process(gap, mode: .wfm, squelchDBFS: -95, configuration: weak)
            try expectEqual(receiver.wfmStereoStatus, WFMStereoStatus())
        },
        TestCase(name: "WFM Weak FM distinguishes a 19 kHz peak from noise and nearby tones") {
            func contrast(pilot: Double, offsetHz: Double, noise: Float) throws -> Double {
                let signal = WFMTestSignal(pilotAmplitude: pilot, pilotOffsetHz: offsetHz)
                let input = signal.iq(duration: 2.01, sampleRate: 240_000)
                var seed: UInt32 = 0x1234
                let samples = input.samples.map { sample in
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    return sample + noise * Float(Int32(bitPattern: seed)) / Float(Int32.max)
                }
                let buffer = IQBuffer(samples: samples, sampleRate: input.sampleRate,
                                      centerFrequency: input.centerFrequency)
                let receiver = Demodulator()
                _ = receiver.process(buffer, mode: .wfm, squelchDBFS: -95, configuration: .init(weakFM: true))
                guard let result = receiver.wfmStereoStatus.pilotContrastDB, result.isFinite else {
                    throw TestFailure("Missing 19 kHz measurement")
                }
                return result
            }
            let weak = try contrast(pilot: 0.01, offsetHz: 3.25, noise: 0.05)
            let noPilot = try contrast(pilot: 0, offsetHz: 0, noise: 0.35)
            let adjacent = try contrast(pilot: 0.1, offsetHz: 22, noise: 0)
            let image = try contrast(pilot: 0.1, offsetHz: 1_004, noise: 0)
            try expect(weak > 18 && noPilot < 10 && adjacent < 0 && image < 3)
        },
        TestCase(name: "WFM Weak FM improves recovered tones relative to noise at broadcast and dongle rates") {
            let signal = WFMTestSignal(rightHz: 2_000, leftAmplitude: 0.10, rightAmplitude: 0.07, pilotAmplitude: 0)
            func toneRatioDB(_ audio: AudioBuffer) throws -> Double {
                let samples = wfmSettledChannel(audio, 0)
                let a = wfmToneAmplitude(samples, frequencyHz: signal.leftHz)
                let b = wfmToneAmplitude(samples, frequencyHz: signal.rightHz)
                try expect(a > 0.008 && b > 0.008, "Lost one or both tones (\(a), \(b))")
                let tones = (a * a + b * b) / 2
                let total = samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count)
                return 10 * log10(tones / (total - tones))
            }
            for rate in [240_000.0, 2_048_000.0] {
                let clean = signal.iq(duration: 0.25, sampleRate: rate)
                // Keep the carrier-to-noise ratio in a 240 kHz reference band fixed across rates.
                let scale = Float(0.45 * sqrt(240_000 / rate))
                var seed: UInt32 = 0x1a53f7
                let noisy = clean.samples.map { sample in
                    var noise: Float = 0
                    for _ in 0..<3 {
                        seed = seed &* 1_664_525 &+ 1_013_904_223
                        noise += Float(Int32(bitPattern: seed)) / Float(Int32.max)
                    }
                    return sample * scale + 0.2 * noise
                }
                let input = IQBuffer(samples: noisy, sampleRate: rate, centerFrequency: clean.centerFrequency)
                let receiver = Demodulator()
                guard let normal = receiver.process(input, mode: .wfm, squelchDBFS: -95),
                      let weak = receiver.process(input, mode: .wfm, squelchDBFS: -95, configuration: .init(weakFM: true))
                else { throw TestFailure("No WFM output at \(rate) Hz") }
                let gain = try toneRatioDB(weak) - toneRatioDB(normal)
                try expect(gain > 3, "Weak FM improved tone-to-residual ratio by \(gain) dB at \(rate) Hz")
                try expectEqual(weak.frameCount, normal.frameCount)
                try expectEqual(wfmChannel(weak, 0), wfmChannel(weak, 1))
                try expectEqual(receiver.wfmStereoStatus, WFMStereoStatus())
            }
        },
        TestCase(name: "WFM Weak FM is continuous across chunks and switching off restores stereo") {
            let input = WFMTestSignal().iq(duration: 0.3, sampleRate: 240_000)
            let weak = AudioDSPConfiguration(weakFM: true)
            let receiver = Demodulator()
            guard let normal = receiver.process(input, mode: .wfm, squelchDBFS: -95),
                  let whole = Demodulator().process(input, mode: .wfm, squelchDBFS: -95, configuration: weak)
            else { throw TestFailure("No WFM output") }
            try expect(receiver.wfmStereoStatus.isLocked)
            var split = [Float]()
            for start in stride(from: 0, to: input.count, by: 1_021) {
                let end = min(input.count, start + 1_021)
                let block = IQBuffer(samples: Array(input.samples[(start * 2)..<(end * 2)]),
                                     sampleRate: input.sampleRate, centerFrequency: input.centerFrequency,
                                     firstSampleIndex: UInt64(start))
                if let audio = receiver.process(block, mode: .wfm, squelchDBFS: -95, configuration: weak) {
                    split.append(contentsOf: audio.samples)
                }
            }
            try expectEqual(split.count, whole.samples.count)
            try expect(wfmMaximumDifference(split, whole.samples) < 1e-5)
            try expectEqual(receiver.wfmStereoStatus, WFMStereoStatus())
            let restored = receiver.process(input, mode: .wfm, squelchDBFS: -95, configuration: .init())
            try expect(receiver.wfmStereoStatus.isLocked)
            try expect(restored?.samples == normal.samples, "Stereo filter history survived a mode switch")
        },
        TestCase(name: "WFM Weak FM preserves the other slice's non-WFM audio filters") {
            let input = WFMTestSignal().iq(duration: 0.03)
            let normal = AudioDSPConfiguration(lowPassHz: 3_000)
            var weak = normal
            weak.weakFM = true
            let reference = Demodulator()
            let other = Demodulator()
            for receiver in [reference, other] {
                _ = receiver.process(input, mode: .dsb, squelchDBFS: -95, configuration: normal)
            }
            let expected = reference.process(input, mode: .dsb, squelchDBFS: -95, configuration: normal)
            let actual = other.process(input, mode: .dsb, squelchDBFS: -95, configuration: weak)
            try expect(expected != nil && actual?.samples == expected?.samples)
        },
        TestCase(name: "AudioBuffer exposes frames with mono as the default layout") {
            let mono = AudioBuffer(samples: [0.1, 0.2, 0.3])
            let stereo = AudioBuffer(samples: [0.1, 0.2, 0.3, 0.4, 0.5, 0.6], channelLayout: .stereo)
            try expectEqual(mono.channelLayout, .mono)
            try expectEqual(mono.frameCount, 3)
            try expectEqual(stereo.channelLayout, .stereo)
            try expectEqual(stereo.frameCount, 3)
            try expectEqual(AudioChannelLayout.stereo.channelCount, 2)
        },
        TestCase(name: "WFM stereo coherently recovers independent left and right tones") {
            let signal = WFMTestSignal()
            let fixture = signal.fixture(duration: 0.35)
            let decoder = WFMStereoDecoder()
            let audio = decoder.process(fixture.multiplex)
            guard decoder.status.isLocked else { throw TestFailure("Pilot did not lock: \(decoder.status)") }
            try expect(decoder.status.blend > 0.99)
            try expectEqual(audio.channelLayout, .stereo)
            try expectEqual(audio.frameCount, fixture.sum.count)
            try expectEqual(audio.sampleRate, 48_000)

            let left = wfmSettledChannel(audio, 0)
            let right = wfmSettledChannel(audio, 1)
            try expectNear(
                wfmToneAmplitude(left, frequencyHz: signal.leftHz),
                signal.leftAmplitude * wfmDeemphasisGain(signal.leftHz),
                tolerance: 0.02,
                "Left tone"
            )
            try expectNear(
                wfmToneAmplitude(right, frequencyHz: signal.rightHz),
                signal.rightAmplitude * wfmDeemphasisGain(signal.rightHz),
                tolerance: 0.02,
                "Right tone"
            )
            try expect(wfmToneAmplitude(left, frequencyHz: signal.rightHz) < 0.004, "Right leaked into left")
            try expect(wfmToneAmplitude(right, frequencyHz: signal.leftHz) < 0.004, "Left leaked into right")
        },
        TestCase(name: "WFM stereo left-only and right-only fixtures reject the opposite channel") {
            for signal in [
                WFMTestSignal(leftHz: 700, rightAmplitude: 0),
                WFMTestSignal(rightHz: 2_300, leftAmplitude: 0)
            ] {
                let fixture = signal.fixture(duration: 0.35)
                let decoder = WFMStereoDecoder()
                let audio = decoder.process(fixture.multiplex)
                guard decoder.status.isLocked else { throw TestFailure("Pilot did not lock") }
                let frequency = signal.leftAmplitude > 0 ? signal.leftHz : signal.rightHz
                let active = signal.leftAmplitude > 0 ? wfmSettledChannel(audio, 0) : wfmSettledChannel(audio, 1)
                let inactive = signal.leftAmplitude > 0 ? wfmSettledChannel(audio, 1) : wfmSettledChannel(audio, 0)
                let amplitude = signal.leftAmplitude > 0 ? signal.leftAmplitude : signal.rightAmplitude
                try expectNear(
                    wfmToneAmplitude(active, frequencyHz: frequency),
                    amplitude * wfmDeemphasisGain(frequency),
                    tolerance: 0.02
                )
                try expect(wfmToneAmplitude(inactive, frequencyHz: frequency) < 0.004, "Opposite channel was not rejected")
            }
        },
        TestCase(name: "WFM stereo pilot loss hysteresis releases to dual mono and restore reacquires") {
            let decoder = WFMStereoDecoder()
            let strong = WFMTestSignal().fixture(duration: 0.25)
            let silentPilot = WFMTestSignal(pilotAmplitude: 0).fixture(duration: 0.8)
            _ = decoder.process(strong.multiplex)
            guard decoder.status.isLocked else { throw TestFailure("Setup did not lock") }

            let shortLoss = WFMTestSignal(pilotAmplitude: 0).fixture(duration: 0.05)
            _ = decoder.process(shortLoss.multiplex)
            try expect(decoder.status.isLocked, "A short pilot fade released stereo: \(decoder.status)")
            try expect(!decoder.status.pilotPresent, "Short fade still reports a pilot")

            let fallback = decoder.process(silentPilot.multiplex)
            try expect(!decoder.status.isLocked, "Long loss remained locked: \(decoder.status)")
            try expect(!decoder.status.pilotPresent, "Long loss still reports a pilot")
            try expect(decoder.status.blend < 0.002, "Stereo blend did not fall back: \(decoder.status)")
            let fallbackLeft = wfmChannel(fallback, 0).dropFirst(28_800)
            let fallbackRight = wfmChannel(fallback, 1).dropFirst(28_800)
            try expect(
                wfmMaximumDifference(Array(fallbackLeft), Array(fallbackRight)) < 0.002,
                "Fallback channels differ by \(wfmMaximumDifference(Array(fallbackLeft), Array(fallbackRight)))"
            )

            let restored = WFMTestSignal().fixture(duration: 0.3)
            let audio = decoder.process(restored.multiplex)
            try expect(decoder.status.isLocked, "Restored pilot did not lock: \(decoder.status)")
            try expect(decoder.status.pilotPresent, "Restored pilot is absent")
            try expect(decoder.status.blend > 0.99, "Restored blend: \(decoder.status.blend)")
            try expect(
                wfmToneAmplitude(wfmSettledChannel(audio, 0), frequencyHz: 1_000) > 0.15,
                "Restored left amplitude \(wfmToneAmplitude(wfmSettledChannel(audio, 0), frequencyHz: 1_000))"
            )
        },
        TestCase(name: "WFM stereo rejects a weak pilot and tracks an offset pilot") {
            let weakSignal = WFMTestSignal(pilotAmplitude: 0.004)
            let weakFixture = weakSignal.fixture(duration: 0.25)
            let weakDecoder = WFMStereoDecoder()
            let weakAudio = weakDecoder.process(weakFixture.multiplex)
            try expect(!weakDecoder.status.isLocked)
            try expectEqual(weakDecoder.status.blend, 0)
            try expect(wfmMaximumDifference(wfmChannel(weakAudio, 0), wfmChannel(weakAudio, 1)) < 0.000_001)

            let offsetSignal = WFMTestSignal(pilotOffsetHz: 300)
            let offsetFixture = offsetSignal.fixture(duration: 0.4)
            let offsetDecoder = WFMStereoDecoder()
            let offsetAudio = offsetDecoder.process(offsetFixture.multiplex)
            guard offsetDecoder.status.isLocked else {
                throw TestFailure("Offset pilot did not lock: \(offsetDecoder.status)")
            }
            try expectNear(offsetDecoder.status.pilotFrequencyHz, 19_300, tolerance: 15)
            try expectNear(
                wfmToneAmplitude(wfmSettledChannel(offsetAudio, 0), frequencyHz: 1_000),
                offsetSignal.leftAmplitude * wfmDeemphasisGain(1_000),
                tolerance: 0.025
            )
            try expectNear(
                wfmToneAmplitude(wfmSettledChannel(offsetAudio, 1), frequencyHz: 3_000),
                offsetSignal.rightAmplitude * wfmDeemphasisGain(3_000),
                tolerance: 0.02
            )
        },
        TestCase(name: "WFM stereo rejects broadband noise and releases a previously locked pilot") {
            var seed: UInt32 = 7
            let noise = (0..<96_000).map { _ -> Float in
                seed = seed &* 1_664_525 &+ 1_013_904_223
                return Float(Int32(bitPattern: seed)) / Float(Int32.max)
            }
            let decoder = WFMStereoDecoder()
            let mono = decoder.process(noise)
            try expect(!decoder.status.isLocked && !decoder.status.pilotPresent)
            try expectEqual(wfmChannel(mono, 0), wfmChannel(mono, 1))
            _ = decoder.process(WFMTestSignal().fixture(duration: 0.25).multiplex)
            try expect(decoder.status.isLocked, "Valid pilot failed to acquire after noise")
            _ = decoder.process(noise)
            try expect(!decoder.status.isLocked && !decoder.status.pilotPresent)
            try expect(decoder.status.blend < 0.002)
        },
        TestCase(name: "WFM stereo independently applies 75 microsecond de-emphasis and DC blocking") {
            let lowSignal = WFMTestSignal(leftHz: 5_000, leftAmplitude: 0.2, rightAmplitude: 0)
            let highSignal = WFMTestSignal(leftHz: 15_000, leftAmplitude: 0.2, rightAmplitude: 0)
            let lowFixture = lowSignal.fixture(duration: 0.35)
            let highFixture = highSignal.fixture(duration: 0.35)
            let lowDecoder = WFMStereoDecoder()
            let highDecoder = WFMStereoDecoder()
            let lowAudio = lowDecoder.process(lowFixture.multiplex)
            let highAudio = highDecoder.process(highFixture.multiplex)
            guard lowDecoder.status.isLocked, highDecoder.status.isLocked else {
                throw TestFailure("De-emphasis fixtures did not lock")
            }
            let lowAmplitude = wfmToneAmplitude(wfmSettledChannel(lowAudio, 0), frequencyHz: 5_000)
            let highAmplitude = wfmToneAmplitude(wfmSettledChannel(highAudio, 0), frequencyHz: 15_000)
            let expectedRatio = wfmDeemphasisGain(15_000) / wfmDeemphasisGain(5_000)
            try expectNear(highAmplitude / lowAmplitude, expectedRatio, tolerance: 0.04, "De-emphasis ratio")

            let dcSignal = WFMTestSignal(leftAmplitude: 0, rightAmplitude: 0, leftDC: 0.2)
            let dcFixture = dcSignal.fixture(duration: 0.25)
            let dcDecoder = WFMStereoDecoder()
            let dcAudio = dcDecoder.process(dcFixture.multiplex)
            let left = wfmChannel(dcAudio, 0).dropFirst(6_000)
            let right = wfmChannel(dcAudio, 1).dropFirst(6_000)
            try expect(abs(wfmMean(Array(left))) < 0.000_1, "Sum DC was not blocked")
            try expect(abs(wfmMean(Array(right))) < 0.000_1, "Difference DC was not blocked")
        },
        TestCase(name: "WFM stereo output and lock state are invariant across uneven buffers") {
            let fixture = WFMTestSignal().fixture(duration: 0.5)
            let wholeDecoder = WFMStereoDecoder()
            let whole = wholeDecoder.process(fixture.multiplex)
            let splitDecoder = WFMStereoDecoder()
            var splitAudio: [Float] = []
            var multiplexStart = 0
            for length in [779, 4_093, 12_013, 20_000] {
                let multiplexEnd = min(multiplexStart + length, fixture.multiplex.count)
                let audio = splitDecoder.process(Array(fixture.multiplex[multiplexStart..<multiplexEnd]))
                splitAudio.append(contentsOf: audio.samples)
                multiplexStart = multiplexEnd
            }
            if multiplexStart < fixture.multiplex.count {
                let audio = splitDecoder.process(Array(fixture.multiplex[multiplexStart...]))
                splitAudio.append(contentsOf: audio.samples)
            }
            try expectEqual(splitAudio.count, whole.samples.count)
            try expect(
                wfmMaximumDifference(splitAudio, whole.samples) < 0.000_001,
                "Split stereo samples differ: \(wfmMaximumDifference(splitAudio, whole.samples)); \(splitDecoder.status) vs \(wholeDecoder.status)"
            )
            try expectEqual(splitDecoder.status, wholeDecoder.status)
        },
        TestCase(name: "WFM stereo reset discards lock blend and filter history") {
            let fixture = WFMTestSignal().fixture(duration: 0.3)
            let decoder = WFMStereoDecoder()
            _ = decoder.process(fixture.multiplex)
            guard decoder.status.isLocked else { throw TestFailure("Setup did not lock") }
            decoder.reset()
            try expectEqual(decoder.status, WFMStereoStatus())
            let resetAudio = decoder.process(fixture.multiplex)
            let freshDecoder = WFMStereoDecoder()
            let freshAudio = freshDecoder.process(fixture.multiplex)
            try expectEqual(resetAudio.samples, freshAudio.samples)
            try expectEqual(decoder.status, freshDecoder.status)
        },
        TestCase(name: "WFM demodulator emits stereo while other modes remain mono") {
            let input = WFMTestSignal(leftAmplitude: 0.12, rightAmplitude: 0.08).iq(duration: 0.35)
            let demodulator = Demodulator()
            guard let audio = demodulator.process(input, mode: .wfm, squelchDBFS: -85) else {
                throw TestFailure("WFM returned no audio")
            }
            try expectEqual(audio.channelLayout, .stereo)
            try expectEqual(audio.frameCount, audio.samples.count / 2)
            try expect(demodulator.wfmStereoStatus.isLocked)
            try expectNear(
                wfmToneAmplitude(wfmSettledChannel(audio, 0), frequencyHz: 1_000),
                0.12 * wfmDeemphasisGain(1_000),
                tolerance: 0.035
            )
            try expectNear(
                wfmToneAmplitude(wfmSettledChannel(audio, 1), frequencyHz: 3_000),
                0.08 * wfmDeemphasisGain(3_000),
                tolerance: 0.03
            )
            let left = wfmSettledChannel(audio, 0)
            let right = wfmSettledChannel(audio, 1)
            try expect(
                wfmToneAmplitude(left, frequencyHz: 3_000) < 0.004,
                "End-to-end right leaked into left: \(wfmToneAmplitude(left, frequencyHz: 3_000))"
            )
            try expect(
                wfmToneAmplitude(right, frequencyHz: 1_000) < 0.004,
                "End-to-end left leaked into right: \(wfmToneAmplitude(right, frequencyHz: 1_000))"
            )

            let short = IQBuffer(samples: Array(input.samples.prefix(9_600)), sampleRate: input.sampleRate,
                                 centerFrequency: input.centerFrequency)
            for mode in [DemodulationMode.fm, .am, .sam, .usb, .lsb, .cw] {
                guard let mono = Demodulator().process(short, mode: mode, squelchDBFS: -85) else {
                    throw TestFailure("\(mode) returned no audio")
                }
                try expectEqual(mono.channelLayout, .mono)
                try expectEqual(mono.frameCount, mono.samples.count)
            }
            let legacy = Demodulator().process(short, mode: .fm, squelchDBFS: -85)
            let explicit = Demodulator().processNFM(short, squelchDBFS: -85)
            try expectEqual(legacy?.samples, explicit?.samples)
        },
        TestCase(name: "WFM demodulator provides stable dual-mono fallback with and without pilot") {
            let noPilot = WFMTestSignal(pilotAmplitude: 0).iq(duration: 0.2)
            let demodulator = Demodulator()
            guard let audio = demodulator.process(noPilot, mode: .wfm, squelchDBFS: -85) else {
                throw TestFailure("Pilotless WFM returned no audio")
            }
            try expectEqual(audio.channelLayout, .stereo)
            try expect(!demodulator.wfmStereoStatus.isLocked, "Pilotless WFM locked: \(demodulator.wfmStereoStatus)")
            try expect(
                wfmMaximumDifference(wfmChannel(audio, 0), wfmChannel(audio, 1)) < 0.000_001,
                "Pilotless channels differ by \(wfmMaximumDifference(wfmChannel(audio, 0), wfmChannel(audio, 1)))"
            )

            let lowRate = WFMTestSignal().iq(duration: 0.05, sampleRate: 64_000)
            guard let fallback = demodulator.process(lowRate, mode: .wfm, squelchDBFS: -85) else {
                throw TestFailure("Low-rate WFM returned no audio")
            }
            try expectEqual(fallback.channelLayout, .stereo)
            try expectEqual(demodulator.wfmStereoStatus, WFMStereoStatus(), "Low-rate WFM retained stereo state")
            try expect(
                wfmMaximumDifference(wfmChannel(fallback, 0), wfmChannel(fallback, 1)) < 0.000_001,
                "Low-rate channels differ by \(wfmMaximumDifference(wfmChannel(fallback, 0), wfmChannel(fallback, 1)))"
            )
        },
        TestCase(name: "WFM demodulator preserves stereo at 96k and high input rates") {
            for (sampleRate, duration) in [(96_000.0, 0.25), (2_048_000.0, 0.4), (2_097_152.0, 0.4)] {
                let input = WFMTestSignal(leftAmplitude: 0.12, rightAmplitude: 0.08)
                    .iq(duration: duration, sampleRate: sampleRate)
                let demodulator = Demodulator()
                guard let audio = demodulator.process(input, mode: .wfm, squelchDBFS: -85) else {
                    throw TestFailure("WFM at \(sampleRate) Hz returned no audio")
                }
                try expectEqual(audio.channelLayout, .stereo)
                try expect(demodulator.wfmStereoStatus.isLocked, "Pilot did not lock at \(sampleRate) Hz")
                try expect(demodulator.wfmStereoStatus.blend > 0.99)
                let left = wfmSettledChannel(audio, 0)
                let right = wfmSettledChannel(audio, 1)
                try expectNear(
                    wfmToneAmplitude(left, frequencyHz: 1_000),
                    0.12 * wfmDeemphasisGain(1_000),
                    tolerance: 0.015,
                    "Left tone at \(sampleRate) Hz"
                )
                try expectNear(
                    wfmToneAmplitude(right, frequencyHz: 3_000),
                    0.08 * wfmDeemphasisGain(3_000),
                    tolerance: 0.015,
                    "Right tone at \(sampleRate) Hz"
                )
                try expect(wfmToneAmplitude(left, frequencyHz: 3_000) < 0.002, "Right leaked at \(sampleRate) Hz")
                try expect(wfmToneAmplitude(right, frequencyHz: 1_000) < 0.002, "Left leaked at \(sampleRate) Hz")
                if sampleRate >= 2_000_000 {
                    let settled = wfmSettledChannel(audio, 1, dropSeconds: 0.25)
                    try expect(wfmToneAmplitude(settled, frequencyHz: 1_000) < 0.0001,
                               "Left tone leaked after high-rate channel filtering at \(sampleRate) Hz")
                }
            }
        },
        TestCase(name: "WFM squelch opens and reopens from one IQ sample at a time") {
            let receiver = Demodulator()
            var next: UInt64 = 0
            func feed(_ level: Float, count: Int) -> Int {
                var frames = 0
                for _ in 0..<count {
                    let input = IQBuffer(samples: [level, 0], sampleRate: 2_048_000,
                                         centerFrequency: 96_000_000, firstSampleIndex: next)
                    next += 1
                    frames += receiver.process(input, mode: .wfm, squelchDBFS: -85)?.frameCount ?? 0
                }
                return frames
            }
            try expect(feed(1, count: 1_024) > 0, "A fresh FIR never opened")
            _ = feed(0, count: 512)
            try expectEqual(feed(0, count: 512), 0)
            try expect(feed(1, count: 1_024) > 0, "Squelch never reopened")
            next += 1
            try expectEqual(feed(0, count: 512), 0, "An indexed gap retained the carrier")
        },
        TestCase(name: "WFM selects a weaker stereo station before discrimination and squelch") {
            let signal = WFMTestSignal(leftAmplitude: 0.12, rightAmplitude: 0.08)
            for rate in [2_048_000.0, 2_097_152.0, 3_600_000.0] {
                let count = Int(rate / 4)
                let center = 100_000_000.0
                let tuned = center - 200_000
                var samples = [Float](repeating: 0, count: count * 2)
                var desired = 0.0
                var adjacent = 0.0
                for index in 0..<count {
                    let time = Double(index) / rate
                    let mpx = Double(signal.sample(at: time).multiplex)
                    desired += 2 * Double.pi * (tuned - center + 75_000 * mpx) / rate
                    adjacent += 2 * Double.pi * 60_000 * cos(2 * Double.pi * 2_000 * time) / rate
                    samples[index * 2] = Float(0.2 * cos(desired) + 0.7 * cos(adjacent))
                    samples[index * 2 + 1] = Float(0.2 * sin(desired) + 0.7 * sin(adjacent))
                }
                let input = IQBuffer(samples: samples, sampleRate: rate, centerFrequency: center)
                let receiver = Demodulator()
                try expect(receiver.process(input, mode: .wfm, squelchDBFS: -10, tunedFrequencyHz: tuned) == nil,
                           "Adjacent carrier opened squelch at \(rate) Hz")
                var split = [Float]()
                // Some slices contain too few input samples for one stereo frame.
                let tinyChunks = (count / 2)..<(count / 2 + 16)
                var start = 0
                while start < count {
                    let limit = start < tinyChunks.lowerBound ? tinyChunks.lowerBound : count
                    let end = min(start + (tinyChunks.contains(start) ? 1 : 16_381), limit)
                    let chunk = IQBuffer(samples: Array(samples[(start * 2)..<(end * 2)]),
                                         sampleRate: rate, centerFrequency: center, firstSampleIndex: UInt64(start))
                    if let audio = receiver.process(chunk, mode: .wfm, squelchDBFS: -30, tunedFrequencyHz: tuned) {
                        split.append(contentsOf: audio.samples)
                    }
                    if tinyChunks.contains(start) {
                        try expect(receiver.wfmStereoStatus.isLocked, "Short chunk reset WFM at \(rate) Hz")
                    }
                    start = end
                }
                let audio = AudioBuffer(samples: split, channelLayout: .stereo)
                try expectNear(Double(audio.frameCount), 12_000, tolerance: 1)
                try expect(receiver.wfmStereoStatus.isLocked, "Lost pilot at \(rate) Hz")
                for (channel, tone, level) in [(0, signal.leftHz, signal.leftAmplitude), (1, signal.rightHz, signal.rightAmplitude)] {
                    let settled = wfmSettledChannel(audio, channel)
                    try expectNear(wfmToneAmplitude(settled, frequencyHz: tone),
                                   level * wfmDeemphasisGain(tone), tolerance: 0.015)
                    try expect(wfmToneAmplitude(settled, frequencyHz: 2_000) < 0.002,
                               "Adjacent station leaked at \(rate) Hz")
                }
            }
        },
        TestCase(name: "WFM demodulator stereo is invariant across uneven IQ buffers") {
            let input = WFMTestSignal().iq(duration: 0.4)
            let wholeDemodulator = Demodulator()
            guard let whole = wholeDemodulator.process(input, mode: .wfm, squelchDBFS: -85) else {
                throw TestFailure("Whole WFM returned no audio")
            }
            let splitDemodulator = Demodulator()
            var split: [Float] = []
            var start = 0
            for length in [1_003, 7_777, 20_001, 123_219] {
                let end = min(start + length, input.count)
                let chunk = IQBuffer(samples: Array(input.samples[(start * 2)..<(end * 2)]),
                                     sampleRate: input.sampleRate, centerFrequency: input.centerFrequency)
                if let audio = splitDemodulator.process(chunk, mode: .wfm, squelchDBFS: -85) {
                    split.append(contentsOf: audio.samples)
                }
                start = end
            }
            if start < input.count {
                let chunk = IQBuffer(samples: Array(input.samples[(start * 2)...]),
                                     sampleRate: input.sampleRate, centerFrequency: input.centerFrequency)
                if let audio = splitDemodulator.process(chunk, mode: .wfm, squelchDBFS: -85) {
                    split.append(contentsOf: audio.samples)
                }
            }
            try expectEqual(split.count, whole.samples.count)
            try expect(wfmMaximumDifference(split, whole.samples) < 0.000_001, "Split WFM output differs")
            try expectEqual(splitDemodulator.wfmStereoStatus, wholeDemodulator.wfmStereoStatus)
        },
        TestCase(name: "WFM stereo limiter preserves complete interleaved frames") {
            let input = WFMTestSignal(leftAmplitude: 2, rightAmplitude: 1.5).iq(duration: 0.08)
            guard let audio = Demodulator().process(input, mode: .wfm, squelchDBFS: -85) else {
                throw TestFailure("Limiter WFM fixture returned no audio")
            }
            try expectEqual(audio.channelLayout, .stereo)
            try expect(audio.samples.count.isMultiple(of: 2))
            try expectEqual(audio.frameCount, audio.samples.count / 2)
            try expect(audio.samples.allSatisfy { $0.isFinite && abs($0) <= 1 })
        },
        TestCase(name: "WFM stereo resets on retune gap squelch mode rate and explicit reset") {
            let input = WFMTestSignal().iq(duration: 0.07)
            let short = IQBuffer(samples: Array(input.samples.prefix(384)), sampleRate: input.sampleRate,
                                 centerFrequency: input.centerFrequency)
            let demodulator = Demodulator()
            func lock() throws {
                guard demodulator.process(input, mode: .wfm, squelchDBFS: -85) != nil,
                      demodulator.wfmStereoStatus.isLocked else {
                    throw TestFailure("Setup did not lock WFM stereo")
                }
            }
            func expectReset() throws {
                try expect(!demodulator.wfmStereoStatus.isLocked)
                try expectEqual(demodulator.wfmStereoStatus.blend, 0)
                try expect(demodulator.wfmStereoStatus.pilotLevel < 0.02)
            }

            try lock()
            let retuned = IQBuffer(samples: short.samples, sampleRate: short.sampleRate,
                                   centerFrequency: short.centerFrequency + 1)
            _ = demodulator.process(retuned, mode: .wfm, squelchDBFS: -85)
            try expectReset()

            try lock()
            let indexed = IQBuffer(samples: input.samples, sampleRate: input.sampleRate,
                                   centerFrequency: input.centerFrequency, firstSampleIndex: 0)
            _ = demodulator.process(indexed, mode: .wfm, squelchDBFS: -85)
            let gap = IQBuffer(samples: short.samples, sampleRate: short.sampleRate,
                               centerFrequency: short.centerFrequency, firstSampleIndex: UInt64(input.count + 10))
            _ = demodulator.process(gap, mode: .wfm, squelchDBFS: -85)
            try expectReset()

            try lock()
            let discontinuity = IQBuffer(samples: short.samples, sampleRate: short.sampleRate,
                                         centerFrequency: short.centerFrequency, discontinuity: true)
            _ = demodulator.process(discontinuity, mode: .wfm, squelchDBFS: -85)
            try expectReset()

            try lock()
            try expect(demodulator.process(short, mode: .wfm, squelchDBFS: 10) == nil)
            try expectReset()
            let freshAfterSquelchDemodulator = Demodulator()
            guard let afterSquelch = demodulator.process(input, mode: .wfm, squelchDBFS: -85),
                  let freshAfterSquelch = freshAfterSquelchDemodulator.process(input, mode: .wfm, squelchDBFS: -85) else {
                throw TestFailure("WFM did not resume after squelch")
            }
            try expectEqual(afterSquelch.samples, freshAfterSquelch.samples)
            try expectEqual(demodulator.wfmStereoStatus, freshAfterSquelchDemodulator.wfmStereoStatus)

            try lock()
            guard let fm = demodulator.process(short, mode: .fm, squelchDBFS: -85) else {
                throw TestFailure("FM fallback returned no audio")
            }
            try expectEqual(fm.channelLayout, .mono)
            try expectReset()

            try lock()
            let higherRate = WFMTestSignal().iq(duration: 0.002, sampleRate: 256_000)
            _ = demodulator.process(higherRate, mode: .wfm, squelchDBFS: -85)
            try expectReset()

            let invalid = IQBuffer(samples: [.nan, 0], sampleRate: higherRate.sampleRate,
                                   centerFrequency: higherRate.centerFrequency)
            try expect(demodulator.process(invalid, mode: .wfm, squelchDBFS: -85) == nil)
            let resumed = demodulator.process(higherRate, mode: .wfm, squelchDBFS: -85)
            let clean = Demodulator().process(higherRate, mode: .wfm, squelchDBFS: -85)
            try expectEqual(resumed?.samples, clean?.samples, "Invalid IQ retained WFM channel history")

            demodulator.reset()
            try expectEqual(demodulator.wfmStereoStatus, WFMStereoStatus())
            guard let resetAudio = demodulator.process(input, mode: .wfm, squelchDBFS: -85),
                  let freshAudio = Demodulator().process(input, mode: .wfm, squelchDBFS: -85) else {
                throw TestFailure("Reset WFM returned no audio")
            }
            try expectEqual(resetAudio.samples, freshAudio.samples)
            let freshDemodulator = Demodulator()
            _ = freshDemodulator.process(input, mode: .wfm, squelchDBFS: -85)
            try expectEqual(demodulator.wfmStereoStatus, freshDemodulator.wfmStereoStatus)
        }
    ] + wfmBroadcastTests()
}
