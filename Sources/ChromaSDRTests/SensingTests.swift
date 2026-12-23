import ChromaSDRCore
import Foundation

private func sensingSlice(
    _ binsDBFS: [Float],
    centerFrequency: Double = 0,
    sampleRate: Double = 16_000,
    resolutionBandwidthHz: Double = 1_000
) -> SpectrumSlice {
    SpectrumSlice(
        binsDBFS: binsDBFS,
        centerFrequency: centerFrequency,
        sampleRate: sampleRate,
        resolutionBandwidthHz: resolutionBandwidthHz
    )
}

private func expectedMeanPowerDBFS(_ binsDBFS: [Float]) -> Double {
    let meanPower = binsDBFS.reduce(0.0) { sum, bin in
        sum + pow(10, Double(bin) / 10)
    } / Double(binsDBFS.count)
    return 10 * log10(meanPower)
}

public func sensingTests() -> [TestCase] {
    [
        TestCase(name: "energy detector averages linear power against absolute threshold") {
            let detector = EnergyDetector(configuration: EnergyDetectorConfiguration(
                absoluteThresholdDBFS: -50,
                relativeThresholdDB: 0
            ))
            let strongBins = [Float](repeating: -100, count: 7) + [-40]
            let strong = detector.process(sensingSlice(strongBins), elapsedSeconds: 1)

            try expectNear(strong.powerDBFS, expectedMeanPowerDBFS(strongBins), tolerance: 0.001)
            try expect(strong.aboveThreshold)
            try expect(strong.active)
            try expectNear(strong.remainingHangSeconds, 0, tolerance: 0.001)

            let weak = detector.process(
                sensingSlice([Float](repeating: -100, count: 7) + [-60]),
                elapsedSeconds: 1
            )
            try expect(!weak.aboveThreshold)
            try expect(!weak.active)
        },
        TestCase(name: "energy detector applies relative threshold above median floor") {
            let bins = [Float](repeating: -100, count: 9) + [Float](repeating: -80, count: 7)
            let sensitive = EnergyDetector(configuration: EnergyDetectorConfiguration(
                absoluteThresholdDBFS: -120,
                relativeThresholdDB: 15
            ))
            let strict = EnergyDetector(configuration: EnergyDetectorConfiguration(
                absoluteThresholdDBFS: -120,
                relativeThresholdDB: 20
            ))

            try expect(sensitive.process(sensingSlice(bins), elapsedSeconds: 1).active)
            try expect(!strict.process(sensingSlice(bins), elapsedSeconds: 1).active)
        },
        TestCase(name: "energy detector enforces attack and hang time") {
            let detector = EnergyDetector(configuration: EnergyDetectorConfiguration(
                absoluteThresholdDBFS: -90,
                relativeThresholdDB: 0,
                attackSeconds: 0.1,
                hangSeconds: 0.25
            ))
            let strong = sensingSlice([Float](repeating: -40, count: 8))
            let weak = sensingSlice([Float](repeating: -100, count: 8))

            let attacking = detector.process(strong, elapsedSeconds: 0.04)
            try expect(attacking.aboveThreshold)
            try expect(!attacking.active)
            try expectNear(attacking.remainingHangSeconds, 0, tolerance: 1e-9)

            let acquired = detector.process(strong, elapsedSeconds: 0.06)
            try expect(acquired.active)
            try expectNear(acquired.remainingHangSeconds, 0.25, tolerance: 1e-9)

            let firstHang = detector.process(weak, elapsedSeconds: 0.1)
            try expect(!firstHang.aboveThreshold)
            try expect(firstHang.active)
            try expectNear(firstHang.remainingHangSeconds, 0.15, tolerance: 1e-9)

            let secondHang = detector.process(weak, elapsedSeconds: 0.1)
            try expect(secondHang.active)
            try expectNear(secondHang.remainingHangSeconds, 0.05, tolerance: 1e-9)

            let expired = detector.process(weak, elapsedSeconds: 0.05)
            try expect(!expired.active)
            try expectNear(expired.remainingHangSeconds, 0, tolerance: 1e-9)
        },
        TestCase(name: "energy detector refreshes hang when a short pulse returns during a fade") {
            let detector = EnergyDetector(configuration: .init(
                absoluteThresholdDBFS: -90, relativeThresholdDB: 0, attackSeconds: 0.1, hangSeconds: 0.5
            ))
            let strong = sensingSlice([Float](repeating: -40, count: 8))
            let weak = sensingSlice([Float](repeating: -100, count: 8))
            try expect(detector.process(strong, elapsedSeconds: 0.1).active)
            try expect(detector.process(weak, elapsedSeconds: 0.4).active)
            let returned = detector.process(strong, elapsedSeconds: 0.01)
            try expect(returned.active && returned.aboveThreshold)
            try expectNear(returned.remainingHangSeconds, 0.5, tolerance: 1e-9)
            try expect(detector.process(weak, elapsedSeconds: 0.25).active)
            try expect(!detector.process(weak, elapsedSeconds: 0.25).active)
            try expect(!detector.process(strong, elapsedSeconds: 0.01).active)
        },
        TestCase(name: "energy detector restarts attack after a threshold interruption") {
            let detector = EnergyDetector(configuration: EnergyDetectorConfiguration(
                absoluteThresholdDBFS: -90,
                relativeThresholdDB: 0,
                attackSeconds: 0.1
            ))
            let strong = sensingSlice([Float](repeating: -40, count: 8))
            let weak = sensingSlice([Float](repeating: -100, count: 8))

            _ = detector.process(strong, elapsedSeconds: 0.04)
            _ = detector.process(weak, elapsedSeconds: 0.01)
            let interrupted = detector.process(strong, elapsedSeconds: 0.06)
            try expect(!interrupted.active)
        },
        TestCase(name: "energy detector reset clears hang and acquisition state") {
            let detector = EnergyDetector(configuration: EnergyDetectorConfiguration(
                absoluteThresholdDBFS: -90,
                relativeThresholdDB: 0,
                hangSeconds: 1
            ))
            let strong = sensingSlice([Float](repeating: -40, count: 8))
            let weak = sensingSlice([Float](repeating: -100, count: 8))

            try expect(detector.process(strong, elapsedSeconds: 1).active)
            detector.reset()
            let afterReset = detector.process(weak, elapsedSeconds: 0.1)
            try expect(!afterReset.active)
            try expectNear(afterReset.remainingHangSeconds, 0, tolerance: 1e-9)
            try expect(detector.process(strong, elapsedSeconds: 0.1).active)
        },
        TestCase(name: "energy detector rejects invalid slices and clears state") {
            let detector = EnergyDetector(configuration: EnergyDetectorConfiguration(
                absoluteThresholdDBFS: -90,
                relativeThresholdDB: 0,
                hangSeconds: 1
            ))
            let strong = sensingSlice([Float](repeating: -40, count: 8))
            let weak = sensingSlice([Float](repeating: -100, count: 8))
            _ = detector.process(strong, elapsedSeconds: 1)

            let empty = detector.process(sensingSlice([]), elapsedSeconds: 1)
            try expectEqual(empty.powerDBFS, -.infinity)
            try expect(!empty.active)
            try expect(!empty.aboveThreshold)
            try expectNear(empty.remainingHangSeconds, 0, tolerance: 0.001)
            try expect(!detector.process(weak, elapsedSeconds: 0.1).active)

            let nonfinite = detector.process(sensingSlice([-40, .nan]), elapsedSeconds: 1)
            try expectEqual(nonfinite.powerDBFS, -.infinity)
            try expect(!nonfinite.active)

            let invalidTime = detector.process(strong, elapsedSeconds: -1)
            try expectEqual(invalidTime.powerDBFS, -.infinity)
            try expect(!invalidTime.active)
        },
        TestCase(name: "interference detector groups narrowband affected ranges") {
            var bins = [Float](repeating: -100, count: 16)
            bins[2] = -50
            bins[3] = -55
            bins[10] = -45
            let report = InterferenceDetector().process(sensingSlice(bins))

            try expectEqual(report.kind, .narrowband)
            try expect(report.isValid)
            try expect(!report.referenceApplied)
            try expectEqual(report.affectedRanges.count, 2)
            try expectNear(report.affectedRanges[0].lowerFrequencyHz, -6_500, tolerance: 0.001)
            try expectNear(report.affectedRanges[0].upperFrequencyHz, -4_500, tolerance: 0.001)
            try expectNear(report.affectedRanges[1].lowerFrequencyHz, 1_500, tolerance: 0.001)
            try expectNear(report.affectedRanges[1].upperFrequencyHz, 2_500, tolerance: 0.001)
            try expect(report.confidence > 0 && report.confidence <= 1)
            try expectEqual(report.severity, .medium)
        },
        TestCase(name: "interference detector uses reference to reject unchanged carriers") {
            var referenceBins = [Float](repeating: -100, count: 16)
            referenceBins[4] = -50
            let reference = sensingSlice(referenceBins)
            let unchanged = InterferenceDetector().process(reference, reference: reference)
            try expectEqual(unchanged.kind, .none)
            try expect(unchanged.referenceApplied)

            var currentBins = referenceBins
            currentBins[9] = -50
            let report = InterferenceDetector().process(sensingSlice(currentBins), reference: reference)
            try expectEqual(report.kind, .narrowband)
            try expect(report.referenceApplied)
            try expectEqual(report.affectedRanges.count, 1)
            try expectNear(report.affectedRanges[0].lowerFrequencyHz, 500, tolerance: 0.001)
            try expectNear(report.affectedRanges[0].upperFrequencyHz, 1_500, tolerance: 0.001)
            try expectEqual(report.severity, .high)
        },
        TestCase(name: "interference detector ignores mismatched reference grids") {
            var currentBins = [Float](repeating: -100, count: 16)
            currentBins[4] = -50
            currentBins[9] = -50
            let mismatchedReferences = [
                sensingSlice([Float](repeating: -100, count: 15)),
                sensingSlice(currentBins, centerFrequency: 1_000),
                sensingSlice(currentBins, sampleRate: 16_001),
            ]
            for reference in mismatchedReferences {
                let report = InterferenceDetector().process(sensingSlice(currentBins), reference: reference)
                try expectEqual(report.kind, .narrowband)
                try expect(report.isValid)
                try expect(!report.referenceApplied)
                try expectEqual(report.affectedRanges.count, 2)
            }
        },
        TestCase(name: "interference detector classifies wideband noise-floor rise") {
            let reference = sensingSlice([Float](repeating: -100, count: 16))
            let moderate = InterferenceDetector().process(
                sensingSlice([Float](repeating: -90, count: 16)),
                reference: reference
            )
            try expectEqual(moderate.kind, .wideband)
            try expect(moderate.referenceApplied)
            try expectEqual(moderate.affectedRanges.count, 1)
            try expectNear(moderate.affectedRanges[0].lowerFrequencyHz, -8_000, tolerance: 0.001)
            try expectNear(moderate.affectedRanges[0].upperFrequencyHz, 8_000, tolerance: 0.001)
            try expectEqual(moderate.severity, .medium)

            let severe = InterferenceDetector().process(
                sensingSlice([Float](repeating: -80, count: 16)),
                reference: reference
            )
            try expectEqual(severe.kind, .wideband)
            try expectEqual(severe.severity, .high)
        },
        TestCase(name: "interference detector reports overload before other classes") {
            var bins = [Float](repeating: -100, count: 16)
            bins[5] = -2
            bins[6] = -1
            let report = InterferenceDetector().process(sensingSlice(bins))

            try expectEqual(report.kind, .overload)
            try expectEqual(report.severity, .high)
            try expectEqual(report.affectedRanges.count, 1)
            try expectNear(report.affectedRanges[0].lowerFrequencyHz, -3_500, tolerance: 0.001)
            try expectNear(report.affectedRanges[0].upperFrequencyHz, -1_500, tolerance: 0.001)
        },
        TestCase(name: "interference detector handles quiet and invalid spectra") {
            let detector = InterferenceDetector()
            let quiet = detector.process(sensingSlice([Float](repeating: -100, count: 16)))
            try expectEqual(quiet.kind, .none)
            try expect(quiet.isValid)
            try expectEqual(quiet.confidence, 0)

            let empty = detector.process(sensingSlice([]))
            try expectEqual(empty.kind, .none)
            try expect(!empty.isValid)
            try expect(empty.affectedRanges.isEmpty)

            let nonfinite = detector.process(sensingSlice([-40, .nan]))
            try expect(!nonfinite.isValid)
            try expectEqual(nonfinite.severity, .none)
        },
        TestCase(name: "channel occupancy assigns boundary bins to the right channel") {
            let analyzer = ChannelOccupancyAnalyzer(configuration: ChannelOccupancyConfiguration(
                startFrequencyHz: 0,
                endFrequencyHz: 4_000,
                channelWidthHz: 1_000,
                thresholdDBFS: -50
            ))
            let slice = sensingSlice(
                [-60, -40, -80, -30],
                centerFrequency: 2_000,
                sampleRate: 4_000
            )
            let report = analyzer.process(slice)

            try expect(report.isValid)
            try expectEqual(report.channels.count, 4)
            try expectEqual(report.occupiedChannelCount, 2)
            try expectNear(report.channels[0].startFrequencyHz, 0, tolerance: 0.001)
            try expectNear(report.channels[0].endFrequencyHz, 1_000, tolerance: 0.001)
            try expectNear(report.channels[0].peakDBFS, -60, tolerance: 0.001)
            try expectEqual(report.channels[0].occupancy, 0)
            try expectNear(report.channels[1].peakDBFS, -40, tolerance: 0.001)
            try expectEqual(report.channels[1].occupancy, 1)
            try expectNear(report.channels[2].peakDBFS, -80, tolerance: 0.001)
            try expectEqual(report.channels[2].occupancy, 0)
            try expectNear(report.channels[3].peakDBFS, -30, tolerance: 0.001)
            try expectEqual(report.channels[3].occupancy, 1)
        },
        TestCase(name: "channel occupancy reports linear mean power and bin fraction") {
            let analyzer = ChannelOccupancyAnalyzer(configuration: ChannelOccupancyConfiguration(
                startFrequencyHz: 0,
                endFrequencyHz: 2_000,
                channelWidthHz: 2_000,
                thresholdDBFS: -50
            ))
            let report = analyzer.process(sensingSlice(
                [-40, -70],
                centerFrequency: 1_000,
                sampleRate: 2_000
            ))

            try expectEqual(report.channels.count, 1)
            try expectEqual(report.occupiedChannelCount, 1)
            try expectNear(report.channels[0].peakDBFS, -40, tolerance: 0.001)
            try expectNear(
                report.channels[0].meanPowerDBFS,
                expectedMeanPowerDBFS([-40, -70]),
                tolerance: 0.001
            )
            try expectNear(report.channels[0].occupancy, 0.5, tolerance: 0.001)
        },
        TestCase(name: "channel occupancy omits incomplete trailing channel") {
            let analyzer = ChannelOccupancyAnalyzer(configuration: ChannelOccupancyConfiguration(
                startFrequencyHz: 0,
                endFrequencyHz: 2_500,
                channelWidthHz: 1_000,
                thresholdDBFS: -85
            ))
            let report = analyzer.process(sensingSlice(
                [-90, -80, -40],
                centerFrequency: 1_250,
                sampleRate: 2_500
            ))

            try expect(report.isValid)
            try expectEqual(report.channels.count, 2)
            try expectEqual(report.occupiedChannelCount, 1)
            try expectEqual(report.channels[0].occupancy, 0)
            try expectEqual(report.channels[1].occupancy, 1)
        },
        TestCase(name: "channel occupancy rejects invalid plans and spectra") {
            let validSlice = sensingSlice([-40, -70], centerFrequency: 1_000, sampleRate: 2_000)
            let invalidConfigurations = [
                ChannelOccupancyConfiguration(
                    startFrequencyHz: 0,
                    endFrequencyHz: 2_000,
                    channelWidthHz: 0
                ),
                ChannelOccupancyConfiguration(
                    startFrequencyHz: 2_000,
                    endFrequencyHz: 0,
                    channelWidthHz: 1_000
                ),
                ChannelOccupancyConfiguration(
                    startFrequencyHz: 0,
                    endFrequencyHz: 2_000,
                    channelWidthHz: 1_000,
                    thresholdDBFS: .nan
                ),
                ChannelOccupancyConfiguration(
                    startFrequencyHz: 0,
                    endFrequencyHz: 5_000,
                    channelWidthHz: 1
                ),
            ]
            for configuration in invalidConfigurations {
                let report = ChannelOccupancyAnalyzer(configuration: configuration).process(validSlice)
                try expect(!report.isValid)
                try expect(report.channels.isEmpty)
                try expectEqual(report.occupiedChannelCount, 0)
            }

            let analyzer = ChannelOccupancyAnalyzer(configuration: ChannelOccupancyConfiguration(
                startFrequencyHz: 0,
                endFrequencyHz: 2_000,
                channelWidthHz: 1_000
            ))
            try expect(!analyzer.process(sensingSlice([])).isValid)
            try expect(!analyzer.process(sensingSlice([-40, .infinity])).isValid)
        },
    ]
}
