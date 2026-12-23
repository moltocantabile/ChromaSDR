import ChromaSDRCore
import Foundation

private func spectrumControlsTone(
    frequency: Double = 6_000,
    amplitude: Float = 0.5,
    sampleRate: Double = 48_000,
    centerFrequency: Double = 100_000_000
) -> IQBuffer {
    var samples = [Float](repeating: 0, count: 2_048)
    for index in 0..<1_024 {
        let phase = 2 * Double.pi * frequency * Double(index) / sampleRate
        samples[index * 2] = amplitude * Float(cos(phase))
        samples[index * 2 + 1] = amplitude * Float(sin(phase))
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: centerFrequency)
}

private func spectrumControlsWindowCoefficients(_ window: SpectrumWindow, size: Int) -> (sum: Double, sumSquared: Double) {
    var sum = 0.0
    var sumSquared = 0.0
    for index in 0..<size {
        let phase = 2 * Double.pi * Double(index) / Double(size - 1)
        let value: Double
        switch window {
        case .hann: value = 0.5 - 0.5 * cos(phase)
        case .hamming: value = 0.54 - 0.46 * cos(phase)
        case .blackman: value = 0.42 - 0.5 * cos(phase) + 0.08 * cos(2 * phase)
        case .rectangular: value = 1
        }
        sum += value
        sumSquared += value * value
    }
    return (sum, sumSquared)
}

private func expectSpectrumControlsInvalidAveragingCount(_ count: Int) throws {
    let analyzer = SpectrumAnalyzer(fftSize: 1_024)
    let original = analyzer.configuration
    do {
        try analyzer.setConfiguration(.init(averagingCount: count))
        throw TestFailure("Invalid averaging count \(count) was accepted")
    } catch let error as SpectrumAnalyzerConfiguration.ValidationError {
        try expectEqual(error, .invalidAveragingCount(count))
    }
    try expectEqual(analyzer.configuration, original)
}

public func spectrumControlsTests() -> [TestCase] {
    [
        TestCase(name: "spectrum controls windows preserve tone calibration and report ENBW") {
            for window in SpectrumWindow.allCases {
                let analyzer = try SpectrumAnalyzer(fftSize: 1_024, configuration: .init(window: window))
                let slice = analyzer.process(spectrumControlsTone())
                let coefficients = spectrumControlsWindowCoefficients(window, size: 1_024)
                let expectedRBW = 48_000 * coefficients.sumSquared / (coefficients.sum * coefficients.sum)
                try expectNear(Double(slice.peakDBFS), 10 * log10(0.25), tolerance: 0.001, "\(window) calibration")
                try expectNear(slice.resolutionBandwidthHz, expectedRBW, tolerance: 0.001, "\(window) ENBW")
                try expectEqual(analyzer.configuration.window, window)
            }
            let analyzer = SpectrumAnalyzer(fftSize: 1_024)
            let hann = analyzer.process(spectrumControlsTone())
            try analyzer.setConfiguration(.init(window: .rectangular))
            let rectangular = analyzer.process(spectrumControlsTone())
            try expectEqual(analyzer.configuration.window, .rectangular)
            try expectNear(rectangular.resolutionBandwidthHz, 46.875, tolerance: 0.001)
            try expect(rectangular.resolutionBandwidthHz < hann.resolutionBandwidthHz)
        },
        TestCase(name: "spectrum controls averaging count sets EMA alpha and one bypasses") {
            let silence = spectrumControlsTone(amplitude: 0)
            let tone = spectrumControlsTone()
            for count in [1, 4, 8, 256] {
                let analyzer = try SpectrumAnalyzer(fftSize: 1_024, configuration: .init(averagingCount: count))
                _ = analyzer.process(silence)
                let slice = analyzer.process(tone)
                let expectedDBFS = 10 * log10(0.25 / Double(count))
                try expectNear(Double(slice.peakDBFS), expectedDBFS, tolerance: 0.001)
                try expectEqual(analyzer.configuration.averagingCount, count)
            }
        },
        TestCase(name: "spectrum controls peak hold retains maxima and reset clears them") {
            let analyzer = try SpectrumAnalyzer(fftSize: 1_024, configuration: .init(
                averagingCount: 1,
                detector: .peakHold
            ))
            let loud = analyzer.process(spectrumControlsTone())
            for _ in 0..<4 {
                let quiet = analyzer.process(spectrumControlsTone(amplitude: 0.25))
                try expectNear(Double(quiet.peakDBFS), Double(loud.peakDBFS), tolerance: 0.001)
            }
            analyzer.reset()
            let afterReset = analyzer.process(spectrumControlsTone(amplitude: 0.25))
            try expectNear(Double(afterReset.peakDBFS), 10 * log10(0.0625), tolerance: 0.001)
            let silence = analyzer.process(spectrumControlsTone(amplitude: 0))
            try expectNear(Double(silence.peakDBFS), 10 * log10(0.0625), tolerance: 0.001)
            analyzer.reset()
            let clearedSilence = analyzer.process(spectrumControlsTone(amplitude: 0))
            try expectEqual(clearedSilence.peakDBFS, -200)
            let loudAgain = analyzer.process(spectrumControlsTone())
            try expectNear(Double(loudAgain.peakDBFS), Double(loud.peakDBFS), tolerance: 0.001)
        },
        TestCase(name: "spectrum controls min hold retains minima across rising power") {
            let analyzer = try SpectrumAnalyzer(fftSize: 1_024, configuration: .init(
                averagingCount: 1,
                detector: .minHold
            ))
            let quiet = analyzer.process(spectrumControlsTone(amplitude: 0.25))
            for _ in 0..<4 {
                let loud = analyzer.process(spectrumControlsTone())
                try expectNear(Double(loud.peakDBFS), Double(quiet.peakDBFS), tolerance: 0.001)
            }
        },
        TestCase(name: "spectrum controls grid changes clear averaging and hold state") {
            let loud = spectrumControlsTone()
            let averaging = try SpectrumAnalyzer(fftSize: 1_024, configuration: .init(averagingCount: 8))
            _ = averaging.process(loud)
            _ = averaging.process(loud)
            for changed in [
                spectrumControlsTone(amplitude: 0.25, centerFrequency: 101_000_000),
                spectrumControlsTone(amplitude: 0.25, sampleRate: 96_000)
            ] {
                let slice = averaging.process(changed)
                try expectNear(Double(slice.peakDBFS), 10 * log10(0.0625), tolerance: 0.001)
            }

            let peakHold = try SpectrumAnalyzer(fftSize: 1_024, configuration: .init(
                averagingCount: 1,
                detector: .peakHold
            ))
            _ = peakHold.process(loud)
            let retuned = peakHold.process(spectrumControlsTone(amplitude: 0.25, centerFrequency: 101_000_000))
            try expectNear(Double(retuned.peakDBFS), 10 * log10(0.0625), tolerance: 0.001, "Retune must clear peak hold")
        },
        TestCase(name: "spectrum controls explicit reset and detector changes clear history") {
            let loud = spectrumControlsTone()
            let quiet = spectrumControlsTone(amplitude: 0.25)
            let analyzer = try SpectrumAnalyzer(fftSize: 1_024, configuration: .init(averagingCount: 8))
            _ = analyzer.process(loud)
            _ = analyzer.process(loud)
            analyzer.reset()
            let resetSlice = analyzer.process(quiet)
            try expectNear(Double(resetSlice.peakDBFS), 10 * log10(0.0625), tolerance: 0.001, "Reset must clear averaging")

            try analyzer.setConfiguration(.init(averagingCount: 1, detector: .peakHold))
            _ = analyzer.process(loud)
            try analyzer.setConfiguration(.init(averagingCount: 1, detector: .minHold))
            let minimum = analyzer.process(quiet)
            try expectNear(Double(minimum.peakDBFS), 10 * log10(0.0625), tolerance: 0.001, "Detector change must clear peak hold")
            try analyzer.setConfiguration(.init(averagingCount: 1))
            let average = analyzer.process(quiet)
            try expectNear(Double(average.peakDBFS), 10 * log10(0.0625), tolerance: 0.001, "Average must bypass minimum hold")
        },
        TestCase(name: "spectrum controls invalid configurations are rejected atomically") {
            for count in [-1, 0, 257, Int.max] {
                try expectSpectrumControlsInvalidAveragingCount(count)
                do {
                    _ = try SpectrumAnalyzer(fftSize: 1_024, configuration: .init(averagingCount: count))
                    throw TestFailure("Invalid averaging count \(count) initialized an analyzer")
                } catch let error as SpectrumAnalyzerConfiguration.ValidationError {
                    try expectEqual(error, .invalidAveragingCount(count))
                }
            }

            let analyzer = SpectrumAnalyzer(fftSize: 1_024)
            let silence = spectrumControlsTone(amplitude: 0)
            let tone = spectrumControlsTone()
            _ = analyzer.process(silence)
            _ = analyzer.process(tone)
            try expectSpectrumControlsInvalidAveragingCount(0)
            let unchanged = analyzer.process(tone)
            try expectNear(Double(unchanged.peakDBFS), 10 * log10(0.25 * (1.0 / 8 + 7.0 / 64)), tolerance: 0.001)
        },
        TestCase(name: "spectrum controls configuration round-trips through Codable") {
            let configuration = SpectrumAnalyzerConfiguration(window: .blackman, averagingCount: 4, detector: .minHold)
            let data = try JSONEncoder().encode(configuration)
            let decoded = try JSONDecoder().decode(SpectrumAnalyzerConfiguration.self, from: data)
            try expectEqual(decoded, configuration)
        }
    ]
}
