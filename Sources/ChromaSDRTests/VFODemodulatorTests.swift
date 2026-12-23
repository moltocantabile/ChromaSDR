import ChromaSDRCore
import Foundation

private let vfoTestReceiverHz = 100_500_000.0
private let vfoTestRateHz = 192_000.0

private func vfoTestID(_ lastByte: UInt8) -> UUID {
    UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, lastByte))
}

private func vfoTestSlice(
    _ id: UUID,
    offsetHz: Double,
    mode: DemodulationMode,
    squelchDBFS: Double = -85,
    nfmConfiguration: NFMConfiguration? = nil
) -> VFOSliceConfiguration {
    VFOSliceConfiguration(
        id: id,
        centerFrequencyHz: vfoTestReceiverHz + offsetHz,
        mode: mode,
        squelchDBFS: squelchDBFS,
        nfmConfiguration: nfmConfiguration
    )
}

private func vfoTestSet(
    _ slices: [VFOSliceConfiguration],
    selectedSliceID: UUID,
    receiverCenterHz: Double = vfoTestReceiverHz,
    sampleRateHz: Double = vfoTestRateHz
) throws -> VFOSet {
    try VFOSet(
        slices: slices,
        selectedSliceID: selectedSliceID,
        receiverCenterFrequencyHz: receiverCenterHz,
        sampleRateHz: sampleRateHz
    )
}

private func vfoTestAM(
    count: Int,
    carrierOffsetHz: Double,
    modulationHz: Double = 700,
    modulationDepth: Double = 0.4,
    amplitude: Double = 0.5,
    carrierPhase: Double = 0,
    sampleRate: Double = vfoTestRateHz
) -> IQBuffer {
    var samples = [Float](repeating: 0, count: count * 2)
    for index in 0..<count {
        let time = Double(index) / sampleRate
        let envelope = amplitude * (1 + modulationDepth * cos(2 * Double.pi * modulationHz * time))
        let phase = 2 * Double.pi * carrierOffsetHz * time + carrierPhase
        samples[index * 2] = Float(envelope * cos(phase))
        samples[index * 2 + 1] = Float(envelope * sin(phase))
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: vfoTestReceiverHz)
}

private func vfoTestFM(
    count: Int,
    carrierOffsetHz: Double,
    modulationHz: Double = 900,
    deviationHz: Double = 1_000,
    ctcssHz: Double? = nil,
    amplitude: Double = 0.5,
    sampleRate: Double = vfoTestRateHz
) -> IQBuffer {
    var samples = [Float](repeating: 0, count: count * 2)
    var phase = 0.0
    for index in 0..<count {
        let time = Double(index) / sampleRate
        var frequency = carrierOffsetHz + deviationHz * cos(2 * Double.pi * modulationHz * time)
        if let ctcssHz {
            frequency += 600 * sin(2 * Double.pi * ctcssHz * time)
        }
        phase += 2 * Double.pi * frequency / sampleRate
        samples[index * 2] = Float(amplitude * cos(phase))
        samples[index * 2 + 1] = Float(amplitude * sin(phase))
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: vfoTestReceiverHz)
}

private func vfoTestTone(
    count: Int,
    frequencyHz: Double,
    amplitude: Double = 0.5,
    sampleRate: Double = vfoTestRateHz
) -> IQBuffer {
    var samples = [Float](repeating: 0, count: count * 2)
    for index in 0..<count {
        let phase = 2 * Double.pi * frequencyHz * Double(index) / sampleRate
        samples[index * 2] = Float(amplitude * cos(phase))
        samples[index * 2 + 1] = Float(amplitude * sin(phase))
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: vfoTestReceiverHz)
}

private func vfoTestMix(_ signals: [IQBuffer]) -> IQBuffer {
    guard let first = signals.first else {
        return IQBuffer(samples: [], sampleRate: vfoTestRateHz, centerFrequency: vfoTestReceiverHz)
    }
    var samples = [Float](repeating: 0, count: first.samples.count)
    for signal in signals {
        for index in samples.indices { samples[index] += signal.samples[index] }
    }
    return IQBuffer(samples: samples, sampleRate: first.sampleRate, centerFrequency: first.centerFrequency)
}

private func vfoTestChunk(
    _ input: IQBuffer,
    start: Int,
    length: Int,
    discontinuity: Bool = false
) -> IQBuffer {
    let end = min(start + length, input.count)
    return IQBuffer(
        samples: Array(input.samples[(start * 2)..<(end * 2)]),
        sampleRate: input.sampleRate,
        centerFrequency: input.centerFrequency,
        firstSampleIndex: UInt64(start),
        discontinuity: discontinuity
    )
}

private func vfoTestToneAmplitude(_ samples: ArraySlice<Float>, frequencyHz: Double) -> Double {
    guard !samples.isEmpty else { return 0 }
    let coefficient = 2 * cos(2 * Double.pi * frequencyHz / 48_000)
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

private func vfoTestMaximumDifference(_ lhs: [Float], _ rhs: [Float]) -> Double {
    zip(lhs, rhs).reduce(0.0) { max($0, abs(Double($1.0 - $1.1))) }
}

private func vfoTestExpectSame(_ lhs: VFODemodulatorBank.Output?, _ rhs: VFODemodulatorBank.Output?) throws {
    guard let lhs, let rhs else {
        try expect(lhs == nil && rhs == nil, "One VFO output is missing audio")
        return
    }
    try expectEqual(lhs.audio?.samples, rhs.audio?.samples)
    try expectEqual(lhs.nfmState, rhs.nfmState)
    try expectEqual(lhs.wfmStereoStatus, rhs.wfmStereoStatus)
}

public func vfoDemodulatorTests() -> [TestCase] {
    let firstID = vfoTestID(1)
    let secondID = vfoTestID(2)

    return [
        TestCase(name: "VFO nil tuned frequency preserves legacy output exactly") {
            let fixtures: [(DemodulationMode, IQBuffer)] = [
                (.fm, vfoTestFM(count: 38_400, carrierOffsetHz: 0, modulationHz: 500)),
                (.am, vfoTestAM(count: 38_400, carrierOffsetHz: 0, modulationHz: 500)),
                (.usb, vfoTestTone(count: 38_400, frequencyHz: 500))
            ]
            for (mode, input) in fixtures {
                let legacy = Demodulator().process(input, mode: mode, squelchDBFS: -85)
                let explicitNil = Demodulator().process(input, mode: mode, squelchDBFS: -85, tunedFrequencyHz: nil)
                let centered = Demodulator().process(
                    input,
                    mode: mode,
                    squelchDBFS: -85,
                    tunedFrequencyHz: input.centerFrequency
                )
                try expectEqual(explicitNil, legacy, "Explicit nil changed \(mode)")
                try expectEqual(centered, legacy, "Zero-offset translation changed \(mode)")
            }
            let input = vfoTestFM(count: 38_400, carrierOffsetHz: 0, modulationHz: 500)
            let legacyNFM = Demodulator().processNFM(input, squelchDBFS: -85)
            let explicitNilNFM = Demodulator().processNFM(input, squelchDBFS: -85, tunedFrequencyHz: nil)
            try expectEqual(explicitNilNFM, legacyNFM, "Explicit nil changed NFM")
        },
        TestCase(name: "VFO bank demodulates independent offset AM and FM tones") {
            let input = vfoTestMix([
                vfoTestAM(count: 96_000, carrierOffsetHz: 20_000, modulationHz: 700),
                vfoTestFM(count: 96_000, carrierOffsetHz: -25_000, modulationHz: 900)
            ])
            let first = vfoTestSlice(firstID, offsetHz: 20_000, mode: .am)
            let second = vfoTestSlice(secondID, offsetHz: -25_000, mode: .fm)
            let bank = VFODemodulatorBank(try vfoTestSet([first, second], selectedSliceID: firstID))
            let result = bank.process(input)
            guard let am = result.output(for: firstID)?.audio, let fm = result.output(for: secondID)?.audio else {
                throw TestFailure("Offset AM/FM bank returned no audio")
            }
            let amAudio = am.samples.dropFirst(9_600)
            let fmAudio = fm.samples.dropFirst(9_600)
            try expect(vfoTestToneAmplitude(amAudio, frequencyHz: 700) > 0.1, "Offset AM tone missing")
            try expect(vfoTestToneAmplitude(amAudio, frequencyHz: 900) < 0.01, "AM heard the FM slice")
            try expect(vfoTestToneAmplitude(fmAudio, frequencyHz: 900) > 0.05, "Offset FM tone missing")
            try expect(vfoTestToneAmplitude(fmAudio, frequencyHz: 700) < 0.01, "FM heard the AM slice")
            try expectEqual(result.selected?.id, firstID)
        },
        TestCase(name: "VFO bank keeps per-slice squelch thresholds independent") {
            let input = vfoTestMix([
                vfoTestFM(count: 38_400, carrierOffsetHz: 15_000, amplitude: 0.001),
                vfoTestFM(count: 38_400, carrierOffsetHz: -15_000, amplitude: 0.5)
            ])
            let first = vfoTestSlice(firstID, offsetHz: 15_000, mode: .fm, squelchDBFS: -30)
            let second = vfoTestSlice(secondID, offsetHz: -15_000, mode: .fm, squelchDBFS: -30)
            var set = try vfoTestSet([first, second], selectedSliceID: firstID)
            let bank = VFODemodulatorBank(set)
            let squelched = bank.process(input)
            try expect(squelched.output(for: firstID)?.audio == nil, "Weak slice ignored its squelch")
            try expect(squelched.output(for: secondID)?.audio != nil, "Strong slice used the wrong squelch")

            var opened = first
            opened.squelchDBFS = -100
            try set.update(opened)
            bank.update(set)
            let openedResult = bank.process(input)
            try expect(openedResult.output(for: firstID)?.audio != nil, "Updated squelch did not open")
            try expect(openedResult.output(for: secondID)?.audio != nil)
        },
        TestCase(name: "VFO bank keeps per-slice CTCSS detection and gates independent") {
            let input = vfoTestMix([
                vfoTestFM(count: 192_000, carrierOffsetHz: 20_000, deviationHz: 0, ctcssHz: 100),
                vfoTestFM(count: 192_000, carrierOffsetHz: -20_000, deviationHz: 0, ctcssHz: 123)
            ])
            let first = vfoTestSlice(
                firstID,
                offsetHz: 20_000,
                mode: .fm,
                nfmConfiguration: .init(squelch: .ctcss(frequencyHz: 100))
            )
            let second = vfoTestSlice(
                secondID,
                offsetHz: -20_000,
                mode: .fm,
                nfmConfiguration: .init(squelch: .ctcss(frequencyHz: 123))
            )
            var set = try vfoTestSet([first, second], selectedSliceID: firstID)
            let bank = VFODemodulatorBank(set)
            let matched = bank.process(input)
            for (id, frequencyHz) in [(firstID, 100.0), (secondID, 123.0)] {
                guard let output = matched.output(for: id) else { throw TestFailure("Missing CTCSS slice") }
                try expect(output.audio != nil)
                try expect(output.nfmState.squelchOpen)
                guard case .ctcss(let detectedHz, _) = output.nfmState.detection else {
                    throw TestFailure("CTCSS \(frequencyHz) Hz was not detected")
                }
                try expectNear(detectedHz, frequencyHz, tolerance: 0.001)
            }

            var mismatched = second
            mismatched.nfmConfiguration = .init(squelch: .ctcss(frequencyHz: 100))
            try set.update(mismatched)
            bank.update(set)
            let gated = bank.process(input)
            try expect(gated.output(for: firstID)?.audio != nil)
            try expect(gated.output(for: firstID)?.nfmState.squelchOpen == true)
            try expect(gated.output(for: secondID)?.audio == nil)
            try expect(gated.output(for: secondID)?.nfmState.squelchOpen == false)
            guard case .ctcss(let detectedHz, _) = gated.output(for: secondID)?.nfmState.detection else {
                throw TestFailure("Mismatched gate hid CTCSS detection")
            }
            try expectNear(detectedHz, 123, tolerance: 0.001)
        },
        TestCase(name: "VFO NCO phase and audio DSP continue across uneven split buffers") {
            let input = vfoTestMix([
                vfoTestAM(count: 96_000, carrierOffsetHz: 20_000),
                vfoTestFM(count: 96_000, carrierOffsetHz: -25_000)
            ])
            let first = vfoTestSlice(firstID, offsetHz: 20_000, mode: .am)
            let second = vfoTestSlice(secondID, offsetHz: -25_000, mode: .fm)
            let set = try vfoTestSet([first, second], selectedSliceID: firstID)
            let audioConfiguration = AudioDSPConfiguration(lowPassHz: 5_000, highPassHz: 100, notchHz: 1_200)
            let whole = VFODemodulatorBank(set, audioConfiguration: audioConfiguration).process(input)
            let splitBank = VFODemodulatorBank(set, audioConfiguration: audioConfiguration)
            var splitSamples: [UUID: [Float]] = [firstID: [], secondID: []]
            var splitStates: [UUID: NFMState] = [:]
            var start = 0
            for length in [1_003, 7_777, 20_001, 67_219] {
                let split = splitBank.process(vfoTestChunk(input, start: start, length: length))
                for id in [firstID, secondID] {
                    splitSamples[id, default: []].append(contentsOf: split.output(for: id)?.audio?.samples ?? [])
                    splitStates[id] = split.output(for: id)?.nfmState
                }
                start += length
            }
            for id in [firstID, secondID] {
                let expected = whole.output(for: id)
                let actualSamples = splitSamples[id] ?? []
                try expectEqual(actualSamples.count, expected?.audio?.samples.count)
                if let expectedAudio = expected?.audio {
                    let error = vfoTestMaximumDifference(actualSamples, expectedAudio.samples)
                    try expect(error < 1e-6, "Split VFO error for \(id): \(error)")
                }
                try expectEqual(splitStates[id], expected?.nfmState)
            }
        },
        TestCase(name: "VFO retuning one slice leaves the other bit-identical") {
            let input = vfoTestMix([
                vfoTestAM(count: 96_000, carrierOffsetHz: 20_000),
                vfoTestFM(count: 96_000, carrierOffsetHz: -25_000)
            ])
            let first = vfoTestSlice(firstID, offsetHz: 20_000, mode: .am)
            let second = vfoTestSlice(secondID, offsetHz: -25_000, mode: .fm)
            var set = try vfoTestSet([first, second], selectedSliceID: firstID)
            let bank = VFODemodulatorBank(set)
            let control = VFODemodulatorBank(set)
            _ = bank.process(input)
            _ = control.process(input)
            var retuned = first
            retuned.centerFrequencyHz = vfoTestReceiverHz + 10_000
            try set.update(retuned)
            bank.update(set)
            let actual = bank.process(input)
            let expected = control.process(input)
            try vfoTestExpectSame(actual.output(for: secondID), expected.output(for: secondID))
            try expect(actual.output(for: firstID)?.audio?.samples != expected.output(for: firstID)?.audio?.samples)
            try expectEqual(actual.output(for: firstID)?.configuration.centerFrequencyHz, vfoTestReceiverHz + 10_000)
            let fresh = VFODemodulatorBank(set).process(input)
            try vfoTestExpectSame(actual.output(for: firstID), fresh.output(for: firstID))
        },
        TestCase(name: "VFO selection changes reset neither slice") {
            let input = vfoTestMix([
                vfoTestAM(count: 96_000, carrierOffsetHz: 20_000),
                vfoTestFM(count: 96_000, carrierOffsetHz: -25_000)
            ])
            let first = vfoTestSlice(firstID, offsetHz: 20_000, mode: .am)
            let second = vfoTestSlice(secondID, offsetHz: -25_000, mode: .fm)
            var set = try vfoTestSet([first, second], selectedSliceID: firstID)
            let bank = VFODemodulatorBank(set)
            let control = VFODemodulatorBank(set)
            _ = bank.process(input)
            _ = control.process(input)
            try set.select(id: secondID)
            bank.update(set)
            let actual = bank.process(input)
            let expected = control.process(input)
            try expectEqual(actual.selectedSliceID, secondID)
            try expectEqual(actual.selected?.id, secondID)
            try vfoTestExpectSame(actual.output(for: firstID), expected.output(for: firstID))
            try vfoTestExpectSame(actual.output(for: secondID), expected.output(for: secondID))
        },
        TestCase(name: "VFO indexed gaps and discontinuities match a fresh bank") {
            let input = vfoTestFM(count: 38_400, carrierOffsetHz: 20_000, modulationHz: 500)
            let slice = vfoTestSlice(firstID, offsetHz: 20_000, mode: .fm)
            let set = try vfoTestSet([slice], selectedSliceID: firstID)
            let bank = VFODemodulatorBank(set)
            _ = bank.process(vfoTestChunk(input, start: 0, length: input.count))

            let discontinuous = vfoTestChunk(input, start: 10_000, length: input.count, discontinuity: true)
            try vfoTestExpectSame(
                bank.process(discontinuous).output(for: firstID),
                VFODemodulatorBank(set).process(discontinuous).output(for: firstID)
            )
            let afterGap = IQBuffer(
                samples: input.samples,
                sampleRate: input.sampleRate,
                centerFrequency: input.centerFrequency,
                firstSampleIndex: 50_000
            )
            try vfoTestExpectSame(
                bank.process(afterGap).output(for: firstID),
                VFODemodulatorBank(set).process(afterGap).output(for: firstID)
            )
        },
        TestCase(name: "VFO translation shifts USB into the selected audio sideband") {
            let input = vfoTestTone(count: 38_400, frequencyHz: 20_800)
            let translated = Demodulator().process(
                input,
                mode: .usb,
                squelchDBFS: -85,
                tunedFrequencyHz: vfoTestReceiverHz + 20_000
            )
            let centered = Demodulator().process(
                vfoTestTone(count: 38_400, frequencyHz: 800),
                mode: .usb,
                squelchDBFS: -85
            )
            guard let translated, let centered else { throw TestFailure("Translated USB returned no audio") }
            let captured = translated.samples.dropFirst(4_096).prefix(1_920)
            try expectNear(vfoTestToneAmplitude(captured, frequencyHz: 800), 0.5, tolerance: 0.08)
            try expect(vfoTestToneAmplitude(captured, frequencyHz: 400) < 0.01)
            try expect(vfoTestMaximumDifference(translated.samples, centered.samples) < 1e-5)
        },
        TestCase(name: "VFO SAM tracks the carrier remaining after translation") {
            let input = vfoTestAM(
                count: 96_000,
                carrierOffsetHz: 15_050,
                modulationHz: 1_000,
                carrierPhase: 1.1
            )
            let translated = Demodulator().process(
                input,
                mode: .sam,
                squelchDBFS: -85,
                tunedFrequencyHz: vfoTestReceiverHz + 15_000
            )
            let centered = Demodulator().process(
                vfoTestAM(count: 96_000, carrierOffsetHz: 50, modulationHz: 1_000, carrierPhase: 1.1),
                mode: .sam,
                squelchDBFS: -85
            )
            guard let translated, let centered else { throw TestFailure("Translated SAM returned no audio") }
            let error = vfoTestMaximumDifference(translated.samples, centered.samples)
            try expect(error < 1e-4, "Translated SAM differs from centered reference: \(error)")
            let captured = translated.samples.dropFirst(9_600)
            try expectNear(vfoTestToneAmplitude(captured, frequencyHz: 1_000), 0.2, tolerance: 0.02)
            let mean = captured.reduce(0.0) { $0 + Double($1) } / Double(captured.count)
            try expect(abs(mean) < 0.001, "SAM carrier DC: \(mean)")
        },
        TestCase(name: "VFO rate and mode changes match fresh demodulators") {
            let input = vfoTestFM(count: 38_400, carrierOffsetHz: 20_000)
            let demodulator = Demodulator()
            _ = demodulator.process(input, mode: .fm, squelchDBFS: -85, tunedFrequencyHz: vfoTestReceiverHz + 20_000)
            let lowerRate = IQBuffer(
                samples: input.samples,
                sampleRate: 96_000,
                centerFrequency: input.centerFrequency
            )
            let rateAudio = demodulator.process(
                lowerRate,
                mode: .fm,
                squelchDBFS: -85,
                tunedFrequencyHz: vfoTestReceiverHz + 20_000
            )
            let freshRateAudio = Demodulator().process(
                lowerRate,
                mode: .fm,
                squelchDBFS: -85,
                tunedFrequencyHz: vfoTestReceiverHz + 20_000
            )
            try expectEqual(rateAudio, freshRateAudio, "Rate change retained VFO history")

            let amInput = vfoTestAM(count: 38_400, carrierOffsetHz: 20_000)
            let modeAudio = demodulator.process(
                amInput,
                mode: .am,
                squelchDBFS: -85,
                tunedFrequencyHz: vfoTestReceiverHz + 20_000
            )
            let freshModeAudio = Demodulator().process(
                amInput,
                mode: .am,
                squelchDBFS: -85,
                tunedFrequencyHz: vfoTestReceiverHz + 20_000
            )
            try expectEqual(modeAudio, freshModeAudio, "Mode change retained VFO history")
        }
    ]
}
