import ChromaSDRCore
import Foundation

public func dspRoutingTests() -> [TestCase] {
    [
        TestCase(name: "DSP generation gate rejects stale work and accepts idempotent current work") {
            var gate = DSPGenerationGate()
            let first = gate.issue()
            let second = gate.issue()
            try expect(!gate.accepts(first))
            var consumer = DSPGenerationGate()
            try expect(consumer.accept(second))
            try expect(!consumer.accept(first))
            try expect(consumer.accept(second))
        },
        TestCase(name: "IQ processing route preserves raw samples while returning corrected samples") {
            let buffer = IQBuffer(
                samples: [0.5, -0.25, 0.1, 0.2, -0.3, 0.4],
                sampleRate: 2_048_000,
                centerFrequency: 100_000_000,
                firstSampleIndex: 42,
                discontinuity: false
            )
            let corrector = try IQCorrector(configuration: IQCorrectionConfiguration(swapIQ: true, removeDC: true))
            let route = try corrector.processPreservingRaw(buffer)
            try expectEqual(route.raw, buffer)
            try expectEqual(route.corrected.samples[0], buffer.samples[1])
            try expectEqual(route.corrected.samples[1], buffer.samples[0])
            try expectEqual(route.corrected.firstSampleIndex, buffer.firstSampleIndex)
            try expectEqual(route.corrected.discontinuity, buffer.discontinuity)
        },
        TestCase(name: "IQ processing route identity correction leaves both streams identical") {
            let buffer = IQBuffer(
                samples: [0.5, -0.25, 0.1, 0.2],
                sampleRate: 2_048_000,
                centerFrequency: 100_000_000
            )
            let corrector = try IQCorrector()
            let route = try corrector.processPreservingRaw(buffer)
            try expectEqual(route.raw, route.corrected)
        },
    ]
}
