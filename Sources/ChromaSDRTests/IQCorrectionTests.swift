import ChromaSDRCore
import Foundation

private func correctionBuffer(
    samples: [Float],
    sampleRate: Double = 48_000,
    centerFrequency: Double = 100_000_000,
    firstSampleIndex: UInt64? = nil,
    discontinuity: Bool = false
) -> IQBuffer {
    IQBuffer(
        samples: samples,
        sampleRate: sampleRate,
        centerFrequency: centerFrequency,
        firstSampleIndex: firstSampleIndex,
        discontinuity: discontinuity
    )
}

private func constantCorrectionBuffer(
    count: Int,
    sampleRate: Double = 48_000,
    centerFrequency: Double = 100_000_000,
    firstSampleIndex: UInt64? = nil,
    discontinuity: Bool = false
) -> IQBuffer {
    correctionBuffer(
        samples: [Float](repeating: 0.4, count: count * 2),
        sampleRate: sampleRate,
        centerFrequency: centerFrequency,
        firstSampleIndex: firstSampleIndex,
        discontinuity: discontinuity
    )
}

private func expectCorrectionSamples(
    _ actual: [Float],
    _ expected: [Float],
    tolerance: Double,
    _ message: String = "I/Q samples differ"
) throws {
    try expectEqual(actual.count, expected.count, message)
    for (actualValue, expectedValue) in zip(actual, expected) {
        try expectNear(Double(actualValue), Double(expectedValue), tolerance: tolerance, message)
    }
}

public func iqCorrectionTests() -> [TestCase] {
    [
        TestCase(name: "IQ correction defaults to identity and preserves metadata") {
            let configuration = IQCorrectionConfiguration()
            try expect(configuration.isIdentity)
            try expectEqual(try configuration.validated(), configuration)
            let input = correctionBuffer(
                samples: [0.25, -0.5, 1, 2],
                firstSampleIndex: 42,
                discontinuity: true
            )
            let output = try IQCorrector().process(input)
            try expectEqual(output, input)
            try expectEqual(output.firstSampleIndex, 42)
            try expectEqual(output.discontinuity, true)
        },
        TestCase(name: "IQ correction swaps interleaved I and Q") {
            let corrector = try IQCorrector(configuration: IQCorrectionConfiguration(swapIQ: true))
            let output = try corrector.process(correctionBuffer(samples: [1, 2, 3, 4]))
            try expectEqual(output.samples, [2, 1, 4, 3])
        },
        TestCase(name: "IQ correction inverts the spectrum by conjugating Q") {
            let corrector = try IQCorrector(configuration: IQCorrectionConfiguration(invertSpectrum: true))
            let output = try corrector.process(correctionBuffer(samples: [1, 2, 3, 4]))
            try expectEqual(output.samples, [1, -2, 3, -4])
        },
        TestCase(name: "IQ correction applies amplitude balance as Q gain in dB") {
            let boosted = try IQCorrector(configuration: IQCorrectionConfiguration(amplitudeBalanceDB: 20))
            let boostedOutput = try boosted.process(correctionBuffer(samples: [0.5, -0.25]))
            try expectCorrectionSamples(boostedOutput.samples, [0.5, -2.5], tolerance: 1e-6)

            let attenuated = try IQCorrector(configuration: IQCorrectionConfiguration(amplitudeBalanceDB: -20))
            let attenuatedOutput = try attenuated.process(correctionBuffer(samples: [0.5, -0.25]))
            try expectCorrectionSamples(attenuatedOutput.samples, [0.5, -0.025], tolerance: 1e-7)
        },
        TestCase(name: "IQ correction removes positive Q phase lead") {
            let corrector = try IQCorrector(configuration: IQCorrectionConfiguration(phaseDegrees: 45))
            let phase = Double.pi / 4
            let impaired = correctionBuffer(samples: [
                1, Float(sin(phase)),
                0, Float(cos(phase)),
            ])
            let output = try corrector.process(impaired)
            try expectCorrectionSamples(output.samples, [1, 0, 0, 1], tolerance: 1e-6)
        },
        TestCase(name: "IQ correction removes DC with a streaming high-pass filter") {
            let corrector = try IQCorrector(configuration: IQCorrectionConfiguration(removeDC: true))
            let input = constantCorrectionBuffer(count: 4_096)
            let output = try corrector.process(input)
            try expectCorrectionSamples(Array(output.samples.prefix(2)), [0.4, 0.4], tolerance: 1e-7)
            try expect(abs(Double(output.samples[output.samples.count - 2])) < 1e-4)
            try expect(abs(Double(output.samples[output.samples.count - 1])) < 1e-4)
        },
        TestCase(name: "IQ correction resets DC on discontinuities without rewriting metadata") {
            let corrector = try IQCorrector(configuration: IQCorrectionConfiguration(removeDC: true))
            _ = try corrector.process(constantCorrectionBuffer(count: 4_096, firstSampleIndex: 0))
            let input = constantCorrectionBuffer(count: 2, firstSampleIndex: 4_096, discontinuity: true)
            let output = try corrector.process(input)
            try expectCorrectionSamples(Array(output.samples.prefix(2)), [0.4, 0.4], tolerance: 1e-7)
            try expectEqual(output.firstSampleIndex, 4_096)
            try expectEqual(output.discontinuity, true)
        },
        TestCase(name: "IQ correction resets DC on sample rate and center frequency changes") {
            let corrector = try IQCorrector(configuration: IQCorrectionConfiguration(removeDC: true))
            _ = try corrector.process(constantCorrectionBuffer(count: 4_096, sampleRate: 48_000, firstSampleIndex: 0))
            let rateChange = try corrector.process(constantCorrectionBuffer(
                count: 2,
                sampleRate: 96_000,
                firstSampleIndex: 4_096
            ))
            try expectCorrectionSamples(Array(rateChange.samples.prefix(2)), [0.4, 0.4], tolerance: 1e-7)

            _ = try corrector.process(constantCorrectionBuffer(
                count: 4_096,
                sampleRate: 96_000,
                firstSampleIndex: 4_098
            ))
            let retune = try corrector.process(constantCorrectionBuffer(
                count: 2,
                sampleRate: 96_000,
                centerFrequency: 101_000_000,
                firstSampleIndex: 8_194
            ))
            try expectCorrectionSamples(Array(retune.samples.prefix(2)), [0.4, 0.4], tolerance: 1e-7)
            try expectEqual(retune.centerFrequency, 101_000_000)
            try expectEqual(retune.discontinuity, false)
        },
        TestCase(name: "IQ correction infers indexed gaps while preserving discontinuity flags") {
            let corrector = try IQCorrector(configuration: IQCorrectionConfiguration(removeDC: true))
            _ = try corrector.process(constantCorrectionBuffer(count: 4_096, firstSampleIndex: 0))
            let output = try corrector.process(constantCorrectionBuffer(count: 2, firstSampleIndex: 5_000))
            try expectCorrectionSamples(Array(output.samples.prefix(2)), [0.4, 0.4], tolerance: 1e-7)
            try expectEqual(output.firstSampleIndex, 5_000)
            try expectEqual(output.discontinuity, false)
        },
        TestCase(name: "IQ correction is invariant across uneven chunks with all options enabled") {
            let configuration = IQCorrectionConfiguration(
                swapIQ: true,
                invertSpectrum: true,
                amplitudeBalanceDB: 3,
                phaseDegrees: -17,
                removeDC: true
            )
            var samples = [Float](repeating: 0, count: 10_000 * 2)
            for index in 0..<10_000 {
                let phase = 2 * Double.pi * 1_000 * Double(index) / 48_000
                samples[index * 2] = 0.3 * Float(cos(phase)) + 0.05
                samples[index * 2 + 1] = 0.2 * Float(sin(phase)) - 0.02
            }
            let input = correctionBuffer(samples: samples, firstSampleIndex: 100)
            let whole = try IQCorrector(configuration: configuration).process(input)
            let chunkedCorrector = try IQCorrector(configuration: configuration)
            var chunkedSamples: [Float] = []
            var start = 0
            for length in [1, 2, 17, 128, 1_024, 4_096] {
                let end = min(start + length, input.count)
                let chunk = correctionBuffer(
                    samples: Array(samples[(start * 2)..<(end * 2)]),
                    firstSampleIndex: 100 + UInt64(start)
                )
                let output = try chunkedCorrector.process(chunk)
                try expectEqual(output.firstSampleIndex, chunk.firstSampleIndex)
                try expectEqual(output.discontinuity, chunk.discontinuity)
                chunkedSamples.append(contentsOf: output.samples)
                start = end
            }
            if start < input.count {
                let chunk = correctionBuffer(
                    samples: Array(samples[(start * 2)...]),
                    firstSampleIndex: 100 + UInt64(start)
                )
                chunkedSamples.append(contentsOf: try chunkedCorrector.process(chunk).samples)
            }
            try expectEqual(chunkedSamples, whole.samples)
        },
        TestCase(name: "IQ correction rejects invalid configuration and buffer values atomically") {
            let invalidConfigurations = [
                IQCorrectionConfiguration(amplitudeBalanceDB: .nan),
                IQCorrectionConfiguration(amplitudeBalanceDB: .infinity),
                IQCorrectionConfiguration(amplitudeBalanceDB: 1_000_000),
                IQCorrectionConfiguration(phaseDegrees: .nan),
                IQCorrectionConfiguration(phaseDegrees: -.infinity),
                IQCorrectionConfiguration(phaseDegrees: 90),
                IQCorrectionConfiguration(phaseDegrees: -90),
                IQCorrectionConfiguration(phaseDegrees: 180),
            ]
            for configuration in invalidConfigurations {
                do {
                    _ = try IQCorrector(configuration: configuration)
                    throw TestFailure("Invalid I/Q configuration was accepted: \(configuration)")
                } catch SDRError.invalidConfiguration { }
            }

            let configuration = IQCorrectionConfiguration(removeDC: true)
            let corrector = try IQCorrector(configuration: configuration)
            let control = try IQCorrector(configuration: configuration)
            let first = constantCorrectionBuffer(count: 128, firstSampleIndex: 0)
            _ = try corrector.process(first)
            _ = try control.process(first)
            do {
                try corrector.update(configuration: IQCorrectionConfiguration(phaseDegrees: .nan))
                throw TestFailure("Invalid I/Q configuration update was accepted")
            } catch SDRError.invalidConfiguration { }
            try expectEqual(corrector.configuration, configuration)

            let invalidBuffers = [
                correctionBuffer(samples: [1, 2, 3]),
                correctionBuffer(samples: [1, .nan]),
                correctionBuffer(samples: [1, 2], sampleRate: 0),
                correctionBuffer(samples: [1, 2], sampleRate: .infinity),
                correctionBuffer(samples: [1, 2], centerFrequency: .nan),
            ]
            for buffer in invalidBuffers {
                do {
                    _ = try corrector.process(buffer)
                    throw TestFailure("Invalid I/Q buffer was accepted")
                } catch SDRError.invalidConfiguration { }
            }
            let second = constantCorrectionBuffer(count: 128, firstSampleIndex: 128)
            try expectEqual(try corrector.process(second), try control.process(second))
        },
        TestCase(name: "IQ correction configuration changes reset filter history") {
            let corrector = try IQCorrector(configuration: IQCorrectionConfiguration(removeDC: true))
            _ = try corrector.process(constantCorrectionBuffer(count: 4_096))
            let updatedConfiguration = IQCorrectionConfiguration(phaseDegrees: 10, removeDC: true)
            try corrector.update(configuration: updatedConfiguration)
            let output = try corrector.process(constantCorrectionBuffer(count: 1))
            let freshOutput = try IQCorrector(configuration: updatedConfiguration).process(constantCorrectionBuffer(count: 1))
            try expectEqual(output, freshOutput)
            try expectEqual(corrector.configuration, updatedConfiguration)
        },
    ]
}
