import ChromaSDRCore
import Foundation

private func statisticsSlice(
    _ binsDBFS: [Float],
    centerFrequency: Double = 100_000_000,
    sampleRate: Double = 128_000,
    resolutionBandwidthHz: Double = 1_000
) -> SpectrumSlice {
    SpectrumSlice(
        binsDBFS: binsDBFS,
        centerFrequency: centerFrequency,
        sampleRate: sampleRate,
        resolutionBandwidthHz: resolutionBandwidthHz
    )
}

private func deterministicNoiseIQ(sampleRate: Double, count: Int, scale: Float) -> IQBuffer {
    var state: UInt64 = 0x1234_5678_9abc_def0
    var samples = [Float](repeating: 0, count: count * 2)
    for index in samples.indices {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        samples[index] = (Float(state >> 40) / Float(UInt64(1) << 24) - 0.5) * scale
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: 100_000_000)
}

public func signalStatisticsTests() -> [TestCase] {
    [
        TestCase(name: "signal statistics pure tone has low entropy and one-bin occupied bandwidth") {
            var bins = [Float](repeating: -100, count: 128)
            bins[64] = -10
            let report = SignalStatisticsAnalyzer().process(statisticsSlice(bins))

            try expect(report.isValid)
            try expect(report.gridChanged)
            try expectNear(report.normalizedSpectralEntropy, 0, tolerance: 1e-6)
            try expect(report.spectralFlatness < 1e-6)
            try expectNear(report.spectralCrestFactorDB, 10 * log10(128), tolerance: 1e-4)
            try expectNear(report.occupiedBandwidth99Hz, 1_000, tolerance: 1e-9)
            try expectNear(report.noiseFloorDBFS, -100, tolerance: 1e-9)
            try expectNear(report.noiseFloorRelativeOccupancy, 1.0 / 128, tolerance: 1e-12)
        },
        TestCase(name: "signal statistics deterministic white noise has high entropy") {
            let noise = deterministicNoiseIQ(sampleRate: 48_000, count: 4_096, scale: 0.1)
            let slice = SpectrumAnalyzer(fftSize: 1_024).process(noise)
            let report = SignalStatisticsAnalyzer().process(slice)

            try expect(report.isValid)
            try expect(report.normalizedSpectralEntropy > 0.75)
            try expect(report.normalizedSpectralEntropy < 1)
            try expect(report.spectralFlatness > 0.2)
            try expect(report.occupiedBandwidth99Hz > slice.sampleRate * 0.9)
        },
        TestCase(name: "signal statistics flat spectrum has unit flatness and deterministic 99 percent width") {
            let report = SignalStatisticsAnalyzer().process(statisticsSlice(
                [Float](repeating: -30, count: 256),
                sampleRate: 256_000
            ))

            try expect(report.isValid)
            try expectNear(report.normalizedSpectralEntropy, 1, tolerance: 1e-12)
            try expectNear(report.spectralFlatness, 1, tolerance: 1e-12)
            try expectNear(report.spectralCrestFactorDB, 0, tolerance: 1e-12)
            try expectNear(report.occupiedBandwidth99Hz, 254_000, tolerance: 1e-6)
            try expectNear(report.noiseFloorRelativeOccupancy, 0, tolerance: 1e-12)
        },
        TestCase(name: "signal statistics occupied bandwidth covers known contiguous and disjoint bands") {
            var contiguousBins = [Float](repeating: -100, count: 100)
            for index in 40..<50 {
                contiguousBins[index] = -10
            }
            let analyzer = SignalStatisticsAnalyzer()
            let contiguous = analyzer.process(statisticsSlice(contiguousBins, sampleRate: 100_000))

            try expect(contiguous.isValid)
            try expectNear(contiguous.occupiedBandwidth99Hz, 10_000, tolerance: 1e-6)
            try expectNear(contiguous.spectralCrestFactorDB, 10, tolerance: 1e-6)
            try expectNear(contiguous.noiseFloorRelativeOccupancy, 0.1, tolerance: 1e-12)

            var disjointBins = contiguousBins
            for index in 40..<50 {
                disjointBins[index] = -100
            }
            for index in 40..<45 {
                disjointBins[index] = -10
            }
            for index in 60..<65 {
                disjointBins[index] = -10
            }
            let disjoint = analyzer.process(statisticsSlice(disjointBins, sampleRate: 100_000))

            try expect(!disjoint.gridChanged)
            try expectNear(disjoint.occupiedBandwidth99Hz, 25_000, tolerance: 1e-6)
        },
        TestCase(name: "signal statistics occupancy uses the upper-median noise floor margin") {
            let bins = [Float](repeating: -100, count: 15) + [-90, -90, -90, -90, -80]
            let slice = statisticsSlice(bins, sampleRate: 20_000)

            for (margin, expected) in [(0.0, 1.0), (10.0, 0.25), (20.0, 0.05), (21.0, 0.0)] {
                let analyzer = SignalStatisticsAnalyzer(configuration: .init(noiseFloorMarginDB: margin))
                let report = analyzer.process(slice)
                try expect(report.isValid)
                try expectNear(report.noiseFloorDBFS, -100, tolerance: 1e-9)
                try expectNear(report.noiseFloorRelativeOccupancy, expected, tolerance: 1e-12)
            }
        },
        TestCase(name: "signal statistics IQ RMS crest and DC fraction match known samples") {
            let spectrum = statisticsSlice(
                [Float](repeating: -20, count: 8),
                sampleRate: 8_000
            )
            let analyzer = SignalStatisticsAnalyzer()
            let buffer = IQBuffer(
                samples: [1, 0, 0, 0, -1, 0, 0, 0],
                sampleRate: 8_000,
                centerFrequency: 100_000_000
            )
            let report = analyzer.process(buffer, spectrum: spectrum)

            try expect(report.isValid)
            guard let timeDomain = report.timeDomain else {
                throw TestFailure("Expected time-domain statistics")
            }
            try expectNear(timeDomain.rmsDBFS, 10 * log10(0.5), tolerance: 1e-12)
            try expectNear(timeDomain.crestFactorDB, 10 * log10(2), tolerance: 1e-12)
            try expectNear(timeDomain.dcFraction, 0, tolerance: 1e-12)

            var dcSamples = [Float](repeating: 0, count: 16)
            for index in stride(from: 0, to: dcSamples.count, by: 2) {
                dcSamples[index] = 0.5
            }
            let dcBuffer = IQBuffer(
                samples: dcSamples,
                sampleRate: 8_000,
                centerFrequency: 100_000_000
            )
            guard let dc = analyzer.process(dcBuffer, spectrum: spectrum).timeDomain else {
                throw TestFailure("Expected DC time-domain statistics")
            }
            try expectNear(dc.rmsDBFS, 10 * log10(0.25), tolerance: 1e-12)
            try expectNear(dc.crestFactorDB, 0, tolerance: 1e-12)
            try expectNear(dc.dcFraction, 1, tolerance: 1e-12)

            let silence = IQBuffer(
                samples: [Float](repeating: 0, count: 16),
                sampleRate: 8_000,
                centerFrequency: 100_000_000
            )
            guard let silenceStatistics = analyzer.process(silence, spectrum: spectrum).timeDomain else {
                throw TestFailure("Expected silence time-domain statistics")
            }
            try expectNear(silenceStatistics.rmsDBFS, -200, tolerance: 1e-12)
            try expectNear(silenceStatistics.crestFactorDB, 0, tolerance: 1e-12)
            try expectNear(silenceStatistics.dcFraction, 0, tolerance: 1e-12)
        },
        TestCase(name: "signal statistics rejects invalid spectra and clears grid state") {
            let analyzer = SignalStatisticsAnalyzer()
            let valid = statisticsSlice([Float](repeating: -20, count: 8), sampleRate: 8_000)
            _ = analyzer.process(valid)
            let invalidSlices = [
                statisticsSlice([]),
                statisticsSlice([-10, .nan]),
                statisticsSlice([-10, .infinity]),
                statisticsSlice([-10], sampleRate: 0),
                statisticsSlice([-10], sampleRate: .nan),
                statisticsSlice([-10], centerFrequency: .infinity),
                statisticsSlice([-10], resolutionBandwidthHz: -1),
                statisticsSlice([Float.greatestFiniteMagnitude]),
                statisticsSlice(
                    [-10],
                    centerFrequency: .greatestFiniteMagnitude,
                    sampleRate: .greatestFiniteMagnitude
                ),
            ]

            for slice in invalidSlices {
                let report = analyzer.process(slice)
                try expect(!report.isValid)
                try expect(!report.gridChanged)
                try expectEqual(report.normalizedSpectralEntropy, 0)
                try expectEqual(report.spectralFlatness, 0)
                try expectEqual(report.spectralCrestFactorDB, 0)
                try expectEqual(report.occupiedBandwidth99Hz, 0)
                try expectEqual(report.noiseFloorDBFS, -.infinity)
                try expectEqual(report.noiseFloorRelativeOccupancy, 0)
                try expect(report.timeDomain == nil)
            }

            let recovered = analyzer.process(valid)
            try expect(recovered.isValid)
            try expect(recovered.gridChanged)
        },
        TestCase(name: "signal statistics rejects invalid IQ and mismatched grids") {
            let analyzer = SignalStatisticsAnalyzer()
            let spectrum = statisticsSlice(
                [Float](repeating: -20, count: 8),
                sampleRate: 8_000
            )
            let invalidBuffers = [
                IQBuffer(samples: [], sampleRate: 8_000, centerFrequency: 100_000_000),
                IQBuffer(samples: [0, 0, 0], sampleRate: 8_000, centerFrequency: 100_000_000),
                IQBuffer(samples: [0, .nan], sampleRate: 8_000, centerFrequency: 100_000_000),
                IQBuffer(samples: [0, 0], sampleRate: 0, centerFrequency: 100_000_000),
                IQBuffer(samples: [0, 0], sampleRate: 9_000, centerFrequency: 100_000_000),
                IQBuffer(samples: [0, 0], sampleRate: 8_000, centerFrequency: 100_000_001),
            ]

            for buffer in invalidBuffers {
                let report = analyzer.process(buffer, spectrum: spectrum)
                try expect(!report.isValid)
                try expect(!report.gridChanged)
                try expect(report.timeDomain == nil)
            }

            let validBuffer = IQBuffer(
                samples: [0, 0],
                sampleRate: 8_000,
                centerFrequency: 100_000_000
            )
            try expect(!analyzer.process(validBuffer, spectrum: statisticsSlice([])).isValid)
            let recovered = analyzer.process(validBuffer, spectrum: spectrum)
            try expect(recovered.isValid)
            try expect(recovered.gridChanged)
        },
        TestCase(name: "signal statistics grid changes and resets are explicit") {
            let analyzer = SignalStatisticsAnalyzer()
            let firstSlice = statisticsSlice([Float](repeating: -20, count: 8), sampleRate: 8_000)
            let first = analyzer.process(firstSlice)
            let second = analyzer.process(firstSlice)

            try expect(first.gridChanged)
            try expect(!second.gridChanged)
            try expectEqual(first.normalizedSpectralEntropy, second.normalizedSpectralEntropy)
            try expectEqual(first.occupiedBandwidth99Hz, second.occupiedBandwidth99Hz)

            let changedGrids = [
                statisticsSlice([Float](repeating: -20, count: 8), centerFrequency: 100_000_100, sampleRate: 8_000),
                statisticsSlice([Float](repeating: -20, count: 8), sampleRate: 16_000),
                statisticsSlice([Float](repeating: -20, count: 9), sampleRate: 8_000),
                statisticsSlice([Float](repeating: -20, count: 8), sampleRate: 8_000, resolutionBandwidthHz: 1_001),
            ]
            for slice in changedGrids {
                try expect(analyzer.process(slice).gridChanged)
            }
            let unchanged = changedGrids[3]
            try expect(!analyzer.process(unchanged).gridChanged)

            let invalid = analyzer.process(statisticsSlice([]))
            try expect(!invalid.isValid)
            try expect(!invalid.gridChanged)
            try expect(analyzer.process(unchanged).gridChanged)

            analyzer.reset()
            try expect(analyzer.process(unchanged).gridChanged)
            let originalAgain = analyzer.process(firstSlice)
            try expect(originalAgain.gridChanged)
            try expectEqual(originalAgain.normalizedSpectralEntropy, first.normalizedSpectralEntropy)
            try expectEqual(originalAgain.occupiedBandwidth99Hz, first.occupiedBandwidth99Hz)
        },
        TestCase(name: "signal statistics does not accumulate across slices or chunks") {
            let analyzer = SignalStatisticsAnalyzer()
            let quietSlice = statisticsSlice([Float](repeating: -100, count: 64), sampleRate: 64_000)
            let loudSlice = statisticsSlice([Float](repeating: -10, count: 64), sampleRate: 64_000)

            let quiet = analyzer.process(quietSlice)
            let loud = analyzer.process(loudSlice)
            let quietAgain = analyzer.process(quietSlice)

            try expect(!loud.gridChanged)
            try expect(!quietAgain.gridChanged)
            try expectEqual(quiet.normalizedSpectralEntropy, quietAgain.normalizedSpectralEntropy)
            try expectEqual(quiet.spectralFlatness, quietAgain.spectralFlatness)
            try expectEqual(quiet.occupiedBandwidth99Hz, quietAgain.occupiedBandwidth99Hz)
            try expectNear(loud.spectralFlatness, 1, tolerance: 1e-12)
        },
        TestCase(name: "signal statistics matches direct spectral formulas on deterministic grids") {
            var state: UInt64 = 0x0bad_f00d_d15ea5e5
            let margin = 10.0
            let analyzer = SignalStatisticsAnalyzer(configuration: .init(noiseFloorMarginDB: margin))

            for count in [1, 2, 3, 7, 64, 257] {
                var bins = [Float]()
                bins.reserveCapacity(count)
                for _ in 0..<count {
                    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                    bins.append(Float(-120 + Int(state % 21) * 5))
                }
                let sampleRate = Double(count) * 1_000
                let report = analyzer.process(statisticsSlice(bins, sampleRate: sampleRate))
                let values = bins.map { Double($0) }
                let powers = values.map { pow(10.0, $0 / 10) }
                let totalPower = powers.reduce(0, +)
                let meanPower = totalPower / Double(count)
                let peakPower = powers.max() ?? 0
                var entropy = 0.0
                var logPowerSum = 0.0
                for power in powers {
                    let probability = power / totalPower
                    entropy -= probability * log(probability)
                    logPowerSum += log(power)
                }
                let expectedEntropy = count > 1 ? entropy / log(Double(count)) : 0
                let expectedFlatness = exp(logPowerSum / Double(count)) / meanPower
                let expectedCrest = 10 * log10(peakPower / meanPower)
                let sortedBins = values.sorted()
                let expectedFloor = sortedBins[count / 2]
                let expectedOccupancy = Double(values.filter {
                    $0 - expectedFloor >= margin
                }.count) / Double(count)

                let descending = bins.indices.sorted { first, second in
                    powers[first] == powers[second] ? first < second : powers[first] > powers[second]
                }
                var accumulatedPower = 0.0
                var selectedIndices: [Int] = []
                for index in descending {
                    selectedIndices.append(index)
                    accumulatedPower += powers[index]
                    if accumulatedPower >= totalPower * 0.99 { break }
                }
                let lower = selectedIndices.min() ?? 0
                let upper = selectedIndices.max() ?? 0
                let expectedBandwidth = Double(upper - lower + 1) * 1_000

                try expect(report.isValid)
                try expectNear(report.normalizedSpectralEntropy, expectedEntropy, tolerance: 1e-12)
                try expectNear(report.spectralFlatness, expectedFlatness, tolerance: 1e-12)
                try expectNear(report.spectralCrestFactorDB, expectedCrest, tolerance: 1e-10)
                try expectNear(report.noiseFloorDBFS, expectedFloor, tolerance: 1e-12)
                try expectNear(report.noiseFloorRelativeOccupancy, expectedOccupancy, tolerance: 1e-12)
                try expectNear(report.occupiedBandwidth99Hz, expectedBandwidth, tolerance: 1e-6)
            }
        },
        TestCase(name: "signal statistics single-bin spectra stay finite") {
            let report = SignalStatisticsAnalyzer().process(statisticsSlice(
                [-20],
                sampleRate: 1_000,
                resolutionBandwidthHz: 1_000
            ))

            try expect(report.isValid)
            try expectNear(report.normalizedSpectralEntropy, 0, tolerance: 1e-12)
            try expectNear(report.spectralFlatness, 1, tolerance: 1e-12)
            try expectNear(report.spectralCrestFactorDB, 0, tolerance: 1e-12)
            try expectNear(report.occupiedBandwidth99Hz, 1_000, tolerance: 1e-12)
            try expectNear(report.noiseFloorRelativeOccupancy, 0, tolerance: 1e-12)
        },
        TestCase(name: "signal statistics rejects invalid configuration") {
            let slice = statisticsSlice([Float](repeating: -20, count: 8))
            for margin in [-1.0, .nan, .infinity] {
                let analyzer = SignalStatisticsAnalyzer(configuration: .init(noiseFloorMarginDB: margin))
                let report = analyzer.process(slice)
                try expect(!report.isValid)
                try expect(!report.gridChanged)
                try expectEqual(report.noiseFloorDBFS, -.infinity)
            }
        },
    ]
}
