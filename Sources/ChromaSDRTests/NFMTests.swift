import ChromaSDRCore
import Foundation

private func nfmNextNoise(_ state: inout UInt64) -> Double {
    state ^= state << 13
    state ^= state >> 7
    state ^= state << 17
    return Double(state >> 40) / Double(UInt64(1) << 24) - 0.5
}

private func nfmIQ(
    sampleRate: Double,
    count: Int,
    audioHz: Double = 1_000,
    audioDeviationHz: Double = 1_000,
    ctcssHz: Double? = nil,
    ctcssDeviationHz: Double = 600,
    dcsWord: UInt32? = nil,
    dcsInverted: Bool = false,
    carrierOffsetHz: Double = 0,
    noiseAmplitude: Double = 0
) -> IQBuffer {
    var noiseState: UInt64 = 0x1234_5678_9abc_def0
    var samples = [Float](repeating: 0, count: count * 2)
    var phase = 0.0
    for index in 0..<count {
        let time = Double(index) / sampleRate
        var deviation = carrierOffsetHz + audioDeviationHz * cos(2 * Double.pi * audioHz * time)
        if let ctcssHz {
            deviation += ctcssDeviationHz * sin(2 * Double.pi * ctcssHz * time)
        }
        if let dcsWord {
            let bitIndex = Int(time * 134.4) % 23
            let bit = Int((dcsWord >> UInt32(bitIndex)) & 1)
            deviation += (bit == 1 ? 500.0 : -500.0) * (dcsInverted ? -1 : 1)
        }
        phase += 2 * Double.pi * deviation / sampleRate
        let noiseI = noiseAmplitude * nfmNextNoise(&noiseState)
        let noiseQ = noiseAmplitude * nfmNextNoise(&noiseState)
        samples[index * 2] = Float(0.5 * cos(phase) + noiseI)
        samples[index * 2 + 1] = Float(0.5 * sin(phase) + noiseQ)
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: 100_000_000)
}

private func nfmToneAmplitude(_ samples: ArraySlice<Float>, frequencyHz: Double, sampleRate: Double) -> Double {
    guard !samples.isEmpty else { return 0 }
    let coefficient = 2 * cos(2 * Double.pi * frequencyHz / sampleRate)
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

private func nfmMaximumDifference(_ lhs: [Float], _ rhs: [Float]) -> Double {
    zip(lhs, rhs).reduce(0.0) { max($0, abs(Double($1.0 - $1.1))) }
}

private func nfmSplit(_ input: IQBuffer, lengths: [Int], demodulator: Demodulator, configuration: NFMConfiguration) -> (samples: [Float], state: NFMState) {
    var output: [Float] = []
    var start = 0
    var state = NFMState()
    for length in lengths {
        let end = min(start + length, input.count)
        let chunk = IQBuffer(
            samples: Array(input.samples[(start * 2)..<(end * 2)]),
            sampleRate: input.sampleRate,
            centerFrequency: input.centerFrequency
        )
        if let audio = demodulator.processNFM(chunk, squelchDBFS: -85, configuration: configuration) {
            output.append(contentsOf: audio.samples)
        }
        state = demodulator.nfmState
        start = end
    }
    return (output, state)
}

public func nfmTests() -> [TestCase] {
    [
        TestCase(name: "NFM exposes standard EIA CTCSS and DCS tables") {
            try expectEqual(NFMStandard.ctcssFrequenciesHz.count, 50)
            try expect(NFMStandard.ctcssFrequenciesHz.contains(67.0))
            try expect(NFMStandard.ctcssFrequenciesHz.contains(151.4))
            try expect(NFMStandard.ctcssFrequenciesHz.contains(254.1))
            try expectEqual(NFMStandard.dcsCodes.count, 104)
            try expect(NFMStandard.dcsCodes.contains(23))
            try expect(NFMStandard.dcsCodes.contains(754))
            try NFMConfiguration(
                deviationHz: 2_500,
                deEmphasis: .microseconds50,
                squelch: .ctcss(frequencyHz: 100)
            ).validate()
            try NFMConfiguration(squelch: .dcs(code: 23, inverted: true)).validate()
        },
        TestCase(name: "NFM decodes CTCSS under voice and reports confidence") {
            let input = nfmIQ(sampleRate: 192_000, count: 192_000, ctcssHz: 100)
            let demodulator = Demodulator()
            let audio = demodulator.processNFM(
                input,
                squelchDBFS: -85,
                configuration: .init(squelch: .ctcss(frequencyHz: 100))
            )
            guard let audio else { throw TestFailure("CTCSS gate did not open") }
            guard case .ctcss(let frequencyHz, let confidence) = demodulator.nfmState.detection else {
                throw TestFailure("Expected CTCSS detection, got \(demodulator.nfmState.detection.map(String.init(describing:)) ?? "nil")")
            }
            try expectNear(frequencyHz, 100, tolerance: 0.001)
            try expect(confidence >= 0.45 && confidence <= 1, "CTCSS confidence: \(confidence)")
            try expect(demodulator.nfmState.squelchOpen)
            try expect(!audio.samples.isEmpty)
        },
        TestCase(name: "NFM rejects off-table adjacent and wrong CTCSS tones") {
            let offTable = nfmIQ(sampleRate: 192_000, count: 192_000, ctcssHz: 90)
            let wrongTone = nfmIQ(sampleRate: 192_000, count: 192_000, ctcssHz: 123)
            let configuration = NFMConfiguration(squelch: .ctcss(frequencyHz: 100))
            let offTableDemodulator = Demodulator()
            let wrongToneDemodulator = Demodulator()
            try expect(offTableDemodulator.processNFM(offTable, squelchDBFS: -85, configuration: configuration) == nil)
            try expect(offTableDemodulator.nfmState.detection == nil)
            try expect(!offTableDemodulator.nfmState.squelchOpen)
            try expect(wrongToneDemodulator.processNFM(wrongTone, squelchDBFS: -85, configuration: configuration) == nil)
            guard case .ctcss(let frequencyHz, _) = wrongToneDemodulator.nfmState.detection else {
                throw TestFailure("Wrong standard tone was not decoded")
            }
            try expectNear(frequencyHz, 123, tolerance: 0.001)
            try expect(!wrongToneDemodulator.nfmState.squelchOpen)
        },
        TestCase(name: "NFM DCS corrects all patterns through three errors on D023") {
            func verify(_ errors: UInt32) throws {
                let result = NFMDetector.nearestDCS(0x763813 ^ errors)
                try expect(result?.code == 23 && result?.inverted == false && result?.distance == errors.nonzeroBitCount)
            }
            try verify(0)
            for i in 0..<23 {
                let one: UInt32 = 1 << i
                try verify(one)
                for j in 0..<i {
                    let two = one | (1 << j)
                    try verify(two)
                    for k in 0..<j { try verify(two | (1 << k)) }
                }
            }
            try expect(NFMDetector.nearestDCS(0) == nil)
            try expect(NFMDetector.nearestDCS(1 << 23) == nil)
        },
        TestCase(name: "NFM CTCSS detects the final tone in a partial SIMD group") {
            let input = nfmIQ(sampleRate: 192_000, count: 144_000, ctcssHz: 254.1)
            let demodulator = Demodulator()
            _ = demodulator.processNFM(input, squelchDBFS: -85, configuration: .init(squelch: .ctcss(frequencyHz: 254.1)))
            guard case .ctcss(let frequencyHz, _) = demodulator.nfmState.detection else {
                throw TestFailure("Missing 254.1 Hz tone")
            }
            try expectEqual(frequencyHz, 254.1)
            try expect(demodulator.nfmState.squelchOpen)
        },
        TestCase(name: "NFM decodes DCS normal polarity and rejects another code") {
            let input = nfmIQ(sampleRate: 192_000, count: 288_000, dcsWord: 0x763813)
            let demodulator = Demodulator()
            let audio = demodulator.processNFM(
                input,
                squelchDBFS: -85,
                configuration: .init(squelch: .dcs(code: 23, inverted: false))
            )
            guard let audio else { throw TestFailure("DCS gate did not open: \(demodulator.nfmState)") }
            guard case .dcs(let code, let inverted, let confidence) = demodulator.nfmState.detection else {
                throw TestFailure("Expected DCS detection")
            }
            try expectEqual(code, 23)
            try expect(!inverted)
            try expect(confidence > 0.85, "DCS confidence: \(confidence)")
            try expect(demodulator.nfmState.squelchOpen)
            try expect(!audio.samples.isEmpty)

            let wrong = nfmIQ(sampleRate: 192_000, count: 288_000, dcsWord: 0x20F9EC)
            let wrongDemodulator = Demodulator()
            try expect(wrongDemodulator.processNFM(
                wrong,
                squelchDBFS: -85,
                configuration: .init(squelch: .dcs(code: 23, inverted: false))
            ) == nil)
            try expect(!wrongDemodulator.nfmState.squelchOpen)
        },
        TestCase(name: "NFM DCS gate honors inverted polarity and its standard aliases") {
            let input = nfmIQ(sampleRate: 192_000, count: 288_000, dcsWord: 0x763813, dcsInverted: true)
            let matching = Demodulator()
            let normal = Demodulator()
            let configuration = NFMConfiguration(squelch: .dcs(code: 23, inverted: true))
            try expect(matching.processNFM(input, squelchDBFS: -85, configuration: configuration) != nil)
            try expect(matching.nfmState.squelchOpen)
            guard case .dcs(_, _, let confidence) = matching.nfmState.detection else {
                throw TestFailure("Inverted DCS was not decoded")
            }
            try expect(confidence > 0.85)
            try expect(normal.processNFM(
                input,
                squelchDBFS: -85,
                configuration: .init(squelch: .dcs(code: 23, inverted: false))
            ) == nil)
            try expect(!normal.nfmState.squelchOpen)
        },
        TestCase(name: "NFM tone and code gates reject bare carriers and deterministic noise") {
            let bare = nfmIQ(sampleRate: 192_000, count: 192_000, audioDeviationHz: 0)
            let noisy = nfmIQ(
                sampleRate: 192_000,
                count: 288_000,
                audioDeviationHz: 0,
                noiseAmplitude: 0.04
            )
            for configuration in [NFMConfiguration(squelch: .ctcss(frequencyHz: 100)), NFMConfiguration(squelch: .dcs(code: 23, inverted: false))] {
                let demodulator = Demodulator()
                try expect(demodulator.processNFM(bare, squelchDBFS: -85, configuration: configuration) == nil)
                try expect(!demodulator.nfmState.squelchOpen)
                try expect(demodulator.processNFM(noisy, squelchDBFS: -85, configuration: configuration) == nil)
                try expect(!demodulator.nfmState.squelchOpen)
            }
        },
        TestCase(name: "NFM gating mutes mismatches without changing passing audio") {
            let matching = nfmIQ(sampleRate: 192_000, count: 192_000, ctcssHz: 100)
            let gated = Demodulator()
            let ungated = Demodulator()
            let gatedAudio = gated.processNFM(
                matching,
                squelchDBFS: -85,
                configuration: .init(squelch: .ctcss(frequencyHz: 100))
            )
            let ungatedAudio = ungated.processNFM(matching, squelchDBFS: -85)
            guard let gatedAudio, let ungatedAudio else { throw TestFailure("Matching tone produced no audio") }
            try expectEqual(gatedAudio.samples, ungatedAudio.samples, "Tone gate changed passing audio")
            try expect(ungated.nfmState.squelchOpen)

            let mismatch = IQBuffer(
                samples: matching.samples,
                sampleRate: matching.sampleRate,
                centerFrequency: matching.centerFrequency,
                discontinuity: true
            )
            try expect(gated.processNFM(
                mismatch,
                squelchDBFS: -85,
                configuration: .init(squelch: .dcs(code: 23, inverted: false))
            ) == nil)
            try expect(!gated.nfmState.squelchOpen, "Mismatched gate remained open")
            guard case .ctcss(let frequencyHz, _) = gated.nfmState.detection else {
                throw TestFailure("Tone detection should remain observable with a DCS gate: \(gated.nfmState)")
            }
            try expectNear(frequencyHz, 100, tolerance: 0.001)
        },
        TestCase(name: "NFM deviation selection scales recovered audio") {
            let input = nfmIQ(sampleRate: 192_000, count: 96_000, audioHz: 500, audioDeviationHz: 1_000)
            let narrow = Demodulator().processNFM(
                input,
                squelchDBFS: -85,
                configuration: .init(deviationHz: 5_000, deEmphasis: .microseconds50)
            )
            let wide = Demodulator().processNFM(
                input,
                squelchDBFS: -85,
                configuration: .init(deviationHz: 10_000, deEmphasis: .microseconds50)
            )
            guard let narrow, let wide else { throw TestFailure("Deviation response returned no audio") }
            let narrowAmplitude = nfmToneAmplitude(narrow.samples.suffix(12_000), frequencyHz: 500, sampleRate: 48_000)
            let wideAmplitude = nfmToneAmplitude(wide.samples.suffix(12_000), frequencyHz: 500, sampleRate: 48_000)
            try expectNear(narrowAmplitude / wideAmplitude, 2, tolerance: 0.03, "Deviation amplitudes \(narrowAmplitude), \(wideAmplitude)")
        },
        TestCase(name: "NFM 50 and 75 microsecond de-emphasis have the expected response") {
            let input = nfmIQ(sampleRate: 192_000, count: 96_000, audioHz: 4_000, audioDeviationHz: 4_000)
            let fifty = Demodulator().processNFM(
                input,
                squelchDBFS: -85,
                configuration: .init(deviationHz: 20_000, deEmphasis: .microseconds50)
            )
            let seventyFive = Demodulator().processNFM(
                input,
                squelchDBFS: -85,
                configuration: .init(deviationHz: 20_000, deEmphasis: .microseconds75)
            )
            guard let fifty, let seventyFive else { throw TestFailure("De-emphasis response returned no audio") }
            let fiftyAmplitude = nfmToneAmplitude(fifty.samples.suffix(12_000), frequencyHz: 4_000, sampleRate: 48_000)
            let seventyFiveAmplitude = nfmToneAmplitude(seventyFive.samples.suffix(12_000), frequencyHz: 4_000, sampleRate: 48_000)
            let expected = sqrt(1 + pow(4_000 / NFMDeEmphasis.microseconds75.cutoffHz, 2))
                / sqrt(1 + pow(4_000 / NFMDeEmphasis.microseconds50.cutoffHz, 2))
            try expectNear(fiftyAmplitude / seventyFiveAmplitude, expected, tolerance: 0.04, "50/75 ratio; amplitudes \(fiftyAmplitude), \(seventyFiveAmplitude)")
            try expect(fiftyAmplitude > seventyFiveAmplitude * 1.3)
        },
        TestCase(name: "NFM default configuration preserves legacy FM samples exactly") {
            let input = nfmIQ(sampleRate: 192_000, count: 38_400)
            let legacy = Demodulator().process(input, mode: .fm, squelchDBFS: -85)
            let explicit = Demodulator().processNFM(input, squelchDBFS: -85)
            guard let legacy, let explicit else { throw TestFailure("Default FM returned no audio") }
            try expectEqual(explicit.samples, legacy.samples)
        },
        TestCase(name: "NFM CTCSS audio and detection are invariant across uneven chunks") {
            let input = nfmIQ(sampleRate: 192_000, count: 192_000, ctcssHz: 100)
            let configuration = NFMConfiguration()
            let wholeDemodulator = Demodulator()
            let whole = wholeDemodulator.processNFM(input, squelchDBFS: -85, configuration: configuration)
            let split = nfmSplit(input, lengths: [1_003, 7_777, 20_001, 163_219], demodulator: Demodulator(), configuration: configuration)
            guard let whole else { throw TestFailure("Whole NFM buffer returned no audio") }
            try expectEqual(split.samples.count, whole.samples.count)
            try expect(nfmMaximumDifference(split.samples, whole.samples) < 1e-6)
            try expectEqual(split.state, wholeDemodulator.nfmState)
            guard case .ctcss? = split.state.detection else { throw TestFailure("Split CTCSS detection missing") }
        },
        TestCase(name: "NFM DCS audio and detection are invariant across uneven chunks") {
            let input = nfmIQ(sampleRate: 192_000, count: 230_400, dcsWord: 0x763813)
            let configuration = NFMConfiguration()
            let wholeDemodulator = Demodulator()
            let whole = wholeDemodulator.processNFM(input, squelchDBFS: -85, configuration: configuration)
            let split = nfmSplit(input, lengths: [1_234, 15_678, 45_001, 168_487], demodulator: Demodulator(), configuration: configuration)
            guard let whole else { throw TestFailure("Whole DCS buffer returned no audio") }
            try expectEqual(split.samples.count, whole.samples.count)
            try expect(nfmMaximumDifference(split.samples, whole.samples) < 1e-6)
            try expectEqual(split.state, wholeDemodulator.nfmState)
            guard case .dcs? = split.state.detection else { throw TestFailure("Split DCS detection missing") }
        },
        TestCase(name: "NFM reset clears detection and reproduces a fresh demodulator") {
            let input = nfmIQ(sampleRate: 192_000, count: 192_000, ctcssHz: 100)
            let configuration = NFMConfiguration(squelch: .ctcss(frequencyHz: 100))
            let demodulator = Demodulator()
            let first = demodulator.processNFM(input, squelchDBFS: -85, configuration: configuration)
            guard first != nil, demodulator.nfmState.detection != nil else { throw TestFailure("Setup did not detect CTCSS") }
            demodulator.reset()
            try expectEqual(demodulator.nfmState, NFMState())
            let resetAudio = demodulator.processNFM(input, squelchDBFS: -85, configuration: configuration)
            let freshAudio = Demodulator().processNFM(input, squelchDBFS: -85, configuration: configuration)
            guard let resetAudio, let freshAudio else { throw TestFailure("Reset NFM returned no audio") }
            try expectEqual(resetAudio.samples, freshAudio.samples)
            let fresh = Demodulator()
            _ = fresh.processNFM(input, squelchDBFS: -85, configuration: configuration)
            try expectEqual(demodulator.nfmState, fresh.nfmState)
        },
        TestCase(name: "NFM rejects invalid configuration and input without stale detection") {
            let invalidConfigurations: [NFMConfiguration] = [
                .init(deviationHz: 0),
                .init(deviationHz: .nan),
                .init(deviationHz: .infinity),
                .init(deviationHz: 25_001),
                .init(squelch: .ctcss(frequencyHz: 90)),
                .init(squelch: .ctcss(frequencyHz: .nan)),
                .init(squelch: .dcs(code: 0, inverted: false)),
                .init(squelch: .dcs(code: 777, inverted: false))
            ]
            for configuration in invalidConfigurations {
                do {
                    try configuration.validate()
                    throw TestFailure("Invalid NFM configuration accepted: \(configuration)")
                } catch is NFMConfigurationError {
                }
            }

            let input = nfmIQ(sampleRate: 192_000, count: 192_000, ctcssHz: 100)
            let configuration = NFMConfiguration(squelch: .ctcss(frequencyHz: 100))
            let demodulator = Demodulator()
            try expect(demodulator.processNFM(input, squelchDBFS: -85, configuration: configuration) != nil)
            let invalidBuffers = [
                IQBuffer(samples: [], sampleRate: 192_000, centerFrequency: 100_000_000),
                IQBuffer(samples: [1, 2, 3], sampleRate: 192_000, centerFrequency: 100_000_000),
                IQBuffer(samples: [0.5, 0, .nan, 0], sampleRate: 192_000, centerFrequency: 100_000_000),
                IQBuffer(samples: [0.5, 0, 0, .infinity], sampleRate: 192_000, centerFrequency: 100_000_000)
            ]
            for buffer in invalidBuffers {
                try expect(demodulator.processNFM(buffer, squelchDBFS: -85, configuration: configuration) == nil)
                try expectEqual(demodulator.nfmState, NFMState())
            }
            for rate in [0.0, .nan, .infinity] {
                let buffer = IQBuffer(samples: [0.5, 0], sampleRate: rate, centerFrequency: 100_000_000)
                try expect(demodulator.processNFM(buffer, squelchDBFS: -85, configuration: configuration) == nil)
                try expectEqual(demodulator.nfmState, NFMState())
            }
            try expect(demodulator.processNFM(
                input,
                squelchDBFS: -85,
                configuration: .init(deviationHz: 0)
            ) == nil)
            try expectEqual(demodulator.nfmState, NFMState())
            try expect(demodulator.process(
                input,
                mode: .wfm,
                squelchDBFS: -85,
                nfmConfiguration: configuration
            ) == nil)
        }
    ]
}
