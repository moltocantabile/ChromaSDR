import ChromaSDRCore
import Foundation

private typealias RecoveryComplex = (real: Double, imaginary: Double)

private func recoveryGrid(fftSize: Int, pilots: [Int]) -> OFDMGrid {
    let data = (-(fftSize / 2)..<(fftSize / 2)).filter { !pilots.contains($0) }
    return OFDMGrid(
        configuration: OFDMConfiguration(
            fftSize: fftSize,
            cyclicPrefixLength: max(1, fftSize / 8),
            sampleRateHz: Double(fftSize) * 1_000_000
        ),
        pilotSubcarriers: pilots,
        dataSubcarriers: data
    )
}

private func blankFrequencyDomain(fftSize: Int) -> [Float] {
    [Float](repeating: 0, count: fftSize * 2)
}

private func setRecoveryBin(
    _ values: inout [Float],
    fftSize: Int,
    subcarrier: Int,
    _ value: RecoveryComplex
) {
    let bin = subcarrier < 0 ? subcarrier + fftSize : subcarrier
    values[bin * 2] = Float(value.real)
    values[bin * 2 + 1] = Float(value.imaginary)
}

private func fillRecoveryRange(
    _ values: inout [Float],
    fftSize: Int,
    _ range: ClosedRange<Int>,
    with constellation: [RecoveryComplex]
) {
    for (offset, subcarrier) in range.enumerated() {
        setRecoveryBin(
            &values,
            fftSize: fftSize,
            subcarrier: subcarrier,
            constellation[offset % constellation.count]
        )
    }
}

private func recoveryConstellation(
    _ modulation: OFDMModulation,
    count: Int,
    phase: Double = 0
) -> [RecoveryComplex] {
    let levels: [Double]
    let levelsPerAxis: Int
    switch modulation {
    case .bpsk:
        levels = [-1, 1]
        levelsPerAxis = 2
    case .qpsk:
        levels = [-1, 1]
        levelsPerAxis = 2
    case .qam16:
        levels = [-3, -1, 1, 3]
        levelsPerAxis = 4
    case .qam64:
        levels = [-7, -5, -3, -1, 1, 3, 5, 7]
        levelsPerAxis = 8
    }
    let cosine = cos(phase)
    let sine = sin(phase)
    return (0..<count).map { index in
        let real = levels[(index / levelsPerAxis) % levels.count]
        let imaginary = modulation == .bpsk ? 0 : levels[index % levels.count]
        return (
            real: real * cosine - imaginary * sine,
            imaginary: real * sine + imaginary * cosine
        )
    }
}

private func recoveryTimeDomain(
    _ frequencyDomain: [Float],
    fftSize: Int
) -> [Float] {
    var samples = [Float](repeating: 0, count: fftSize * 2)
    for sampleIndex in 0..<fftSize {
        var real: Double = 0
        var imaginary: Double = 0
        for bin in 0..<fftSize {
            let angle = 2 * Double.pi * Double(bin * sampleIndex) / Double(fftSize)
            let cosine = cos(angle)
            let sine = sin(angle)
            let valueReal = Double(frequencyDomain[bin * 2])
            let valueImaginary = Double(frequencyDomain[bin * 2 + 1])
            real += valueReal * cosine - valueImaginary * sine
            imaginary += valueReal * sine + valueImaginary * cosine
        }
        samples[sampleIndex * 2] = Float(real)
        samples[sampleIndex * 2 + 1] = Float(imaginary)
    }
    return samples
}

private func addRecoveryCyclicPrefix(_ body: [Float], length: Int) -> [Float] {
    let start = body.count - length * 2
    return Array(body[start..<body.count]) + body
}

private func expectRecoveryError(_ body: () throws -> Void) throws {
    do {
        try body()
    } catch is OFDMError {
        return
    }
    throw TestFailure("Expected an OFDMError")
}

public func ofdmaAllocationTests() -> [TestCase] {
    [
        TestCase(name: "OFDMA recovery finds disjoint allocations in deterministic order") {
            let grid = recoveryGrid(fftSize: 64, pilots: [-32])
            var frequencyDomain = blankFrequencyDomain(fftSize: 64)
            fillRecoveryRange(
                &frequencyDomain,
                fftSize: 64,
                -20...(-11),
                with: recoveryConstellation(.bpsk, count: 10)
            )
            fillRecoveryRange(
                &frequencyDomain,
                fftSize: 64,
                5...14,
                with: recoveryConstellation(.qpsk, count: 10)
            )
            let options = OFDMAAllocationRecoveryOptions(
                noiseFloorPower: 0.001,
                smoothingWidth: 1,
                minimumAllocationWidth: 4
            )
            let allocations = try OFDMAAllocationRecovery.recover(
                frequencyDomain: frequencyDomain,
                grid: grid,
                options: options
            )
            try expectEqual(allocations.count, 2)
            try expectEqual(allocations.map(\.id), [0, 1])
            try expectEqual(allocations.map(\.carrierRange), [-20...(-11), 5...14])
            try expectEqual(allocations.map(\.modulation), [.bpsk, .qpsk])
            try expectEqual(allocations[0].subcarriers, Array(-20...(-11)))
            try expectEqual(allocations[1].subcarriers, Array(5...14))
            try expect(
                Set(allocations[0].subcarriers).isDisjoint(with: allocations[1].subcarriers),
                "Recovered allocations overlap"
            )
            try expectNear(allocations[0].averagePower, 1, tolerance: 1e-6)
            try expectNear(allocations[1].averagePower, 2, tolerance: 1e-6)
            for allocation in allocations {
                try expectNear(allocation.noiseFloorPower, 0.001, tolerance: 1e-12)
                try expect(allocation.confidence > 0.99)
                try expectEqual(allocation.configuration, grid.configuration)
            }
            try expectNear(allocations[0].snrDB, 30, tolerance: 1e-6)
            try expectNear(allocations[1].snrDB, 10 * log10(2_000.0), tolerance: 1e-6)
        },
        TestCase(name: "OFDMA recovery rejects noise-only and zero-energy input") {
            let grid = recoveryGrid(fftSize: 16, pilots: [-8])
            var noise = blankFrequencyDomain(fftSize: 16)
            for subcarrier in -7...7 {
                setRecoveryBin(&noise, fftSize: 16, subcarrier: subcarrier, (real: 0.01, imaginary: 0.02))
            }
            try expectEqual(try OFDMAAllocationRecovery.recover(frequencyDomain: noise, grid: grid).count, 0)
            try expectEqual(
                try OFDMAAllocationRecovery.recover(
                    frequencyDomain: blankFrequencyDomain(fftSize: 16),
                    grid: grid
                ).count,
                0
            )
            var pilotOnly = blankFrequencyDomain(fftSize: 16)
            setRecoveryBin(&pilotOnly, fftSize: 16, subcarrier: -8, (real: 1, imaginary: 0))
            try expectEqual(
                try OFDMAAllocationRecovery.recover(frequencyDomain: pilotOnly, grid: grid).count,
                0
            )
        },
        TestCase(name: "OFDMA recovery applies adjacent merge and minimum-width policy") {
            let grid = recoveryGrid(fftSize: 32, pilots: [-16])
            var frequencyDomain = blankFrequencyDomain(fftSize: 32)
            fillRecoveryRange(
                &frequencyDomain,
                fftSize: 32,
                -8...(-5),
                with: recoveryConstellation(.bpsk, count: 4)
            )
            fillRecoveryRange(
                &frequencyDomain,
                fftSize: 32,
                -3...0,
                with: recoveryConstellation(.bpsk, count: 4)
            )
            let base = OFDMAAllocationRecoveryOptions(noiseFloorPower: 0.001, smoothingWidth: 1)
            let split = try OFDMAAllocationRecovery.recover(
                frequencyDomain: frequencyDomain,
                grid: grid,
                options: base
            )
            try expectEqual(split.map(\.carrierRange), [-8...(-5), -3...0])

            let merged = try OFDMAAllocationRecovery.recover(
                frequencyDomain: frequencyDomain,
                grid: grid,
                options: OFDMAAllocationRecoveryOptions(
                    noiseFloorPower: 0.001,
                    smoothingWidth: 1,
                    mergeGapSubcarriers: 1
                )
            )
            try expectEqual(merged.map(\.carrierRange), [-8...0])

            var contiguous = blankFrequencyDomain(fftSize: 32)
            fillRecoveryRange(
                &contiguous,
                fftSize: 32,
                -8...3,
                with: recoveryConstellation(.bpsk, count: 12)
            )
            let adjacent = try OFDMAAllocationRecovery.recover(
                frequencyDomain: contiguous,
                grid: grid,
                options: base
            )
            try expectEqual(adjacent.map(\.carrierRange), [-8...3])

            var narrow = blankFrequencyDomain(fftSize: 32)
            fillRecoveryRange(
                &narrow,
                fftSize: 32,
                -8...(-6),
                with: recoveryConstellation(.bpsk, count: 3)
            )
            fillRecoveryRange(
                &narrow,
                fftSize: 32,
                4...5,
                with: recoveryConstellation(.bpsk, count: 2)
            )
            let wideOnly = try OFDMAAllocationRecovery.recover(
                frequencyDomain: narrow,
                grid: grid,
                options: OFDMAAllocationRecoveryOptions(
                    noiseFloorPower: 0.001,
                    smoothingWidth: 1,
                    minimumAllocationWidth: 3
                )
            )
            try expectEqual(wideOnly.map(\.carrierRange), [-8...(-6)])
        },
        TestCase(name: "OFDMA recovery estimates BPSK QPSK 16-QAM and 64-QAM") {
            let grid = recoveryGrid(fftSize: 128, pilots: [-64])
            let cases: [(OFDMModulation, Double)] = [
                (.bpsk, 0.37), (.qpsk, 0.37), (.qam16, 0.37), (.qam64, 0.37),
            ]
            for (expected, phase) in cases {
                var frequencyDomain = blankFrequencyDomain(fftSize: 128)
                fillRecoveryRange(
                    &frequencyDomain,
                    fftSize: 128,
                    -32...31,
                    with: recoveryConstellation(expected, count: 64, phase: phase)
                )
                let allocations = try OFDMAAllocationRecovery.recover(
                    frequencyDomain: frequencyDomain,
                    grid: grid,
                    options: OFDMAAllocationRecoveryOptions(
                        noiseFloorPower: 1e-6,
                        smoothingWidth: 1,
                        minimumAllocationWidth: 8
                    )
                )
                try expectEqual(allocations.count, 1, "Modulation \(expected)")
                try expectEqual(allocations[0].carrierRange, -32...31)
                try expectEqual(allocations[0].modulation, expected)
                try expect(allocations[0].confidence > 0.99, "Low confidence for \(expected)")
                try expect(allocations[0].snrDB > 0)
            }
        },
        TestCase(name: "OFDMA recovery excludes supplied pilots and guard carriers") {
            let grid = recoveryGrid(fftSize: 32, pilots: [-16, 0])
            var frequencyDomain = blankFrequencyDomain(fftSize: 32)
            fillRecoveryRange(
                &frequencyDomain,
                fftSize: 32,
                -6...6,
                with: recoveryConstellation(.bpsk, count: 13)
            )
            let allocations = try OFDMAAllocationRecovery.recover(
                frequencyDomain: frequencyDomain,
                grid: grid,
                options: OFDMAAllocationRecoveryOptions(
                    noiseFloorPower: 0.001,
                    smoothingWidth: 1,
                    minimumAllocationWidth: 2,
                    excludedSubcarriers: [3]
                )
            )
            try expectEqual(allocations.map(\.id), [0, 1, 2])
            try expectEqual(allocations.map(\.carrierRange), [-6...(-1), 1...2, 4...6])
            let recovered = allocations.flatMap(\.subcarriers)
            try expect(!recovered.contains(0))
            try expect(!recovered.contains(3))
            try expect(!recovered.contains(-16))
        },
        TestCase(name: "OFDMA recovery rejects invalid input and options") {
            let grid = recoveryGrid(fftSize: 16, pilots: [-8])
            let valid = blankFrequencyDomain(fftSize: 16)
            for invalid in [[], [0], [Float](repeating: 0, count: 31)] {
                try expectRecoveryError {
                    _ = try OFDMAAllocationRecovery.recover(frequencyDomain: invalid, grid: grid)
                }
            }
            var nonfinite = valid
            nonfinite[0] = .nan
            try expectRecoveryError {
                _ = try OFDMAAllocationRecovery.recover(frequencyDomain: nonfinite, grid: grid)
            }
            nonfinite[0] = .infinity
            try expectRecoveryError {
                _ = try OFDMAAllocationRecovery.recover(frequencyDomain: nonfinite, grid: grid)
            }

            let invalidOptions = [
                OFDMAAllocationRecoveryOptions(entryThresholdDB: 3, exitThresholdDB: 6),
                OFDMAAllocationRecoveryOptions(entryThresholdDB: .nan),
                OFDMAAllocationRecoveryOptions(noiseFloorPower: -1),
                OFDMAAllocationRecoveryOptions(noiseFloorPower: .infinity),
                OFDMAAllocationRecoveryOptions(smoothingWidth: 0),
                OFDMAAllocationRecoveryOptions(smoothingWidth: 2),
                OFDMAAllocationRecoveryOptions(minimumAllocationWidth: 0),
                OFDMAAllocationRecoveryOptions(mergeGapSubcarriers: -1),
                OFDMAAllocationRecoveryOptions(excludedSubcarriers: [8]),
            ]
            for options in invalidOptions {
                try expectRecoveryError {
                    _ = try OFDMAAllocationRecovery.recover(frequencyDomain: valid, grid: grid, options: options)
                }
            }
        },
        TestCase(name: "OFDMA recovery smoothing suppresses spikes and hysteresis retains fades") {
            let grid = recoveryGrid(fftSize: 32, pilots: [-16])
            var frequencyDomain = blankFrequencyDomain(fftSize: 32)
            for subcarrier in -15...15 {
                setRecoveryBin(&frequencyDomain, fftSize: 32, subcarrier: subcarrier, (real: 0.1, imaginary: 0))
            }
            fillRecoveryRange(
                &frequencyDomain,
                fftSize: 32,
                -5...(-3),
                with: recoveryConstellation(.bpsk, count: 3)
            )
            setRecoveryBin(
                &frequencyDomain,
                fftSize: 32,
                subcarrier: -4,
                (real: sqrt(0.02), imaginary: 0)
            )
            setRecoveryBin(
                &frequencyDomain,
                fftSize: 32,
                subcarrier: 5,
                (real: sqrt(0.05), imaginary: 0)
            )
            let allocations = try OFDMAAllocationRecovery.recover(
                frequencyDomain: frequencyDomain,
                grid: grid,
                options: OFDMAAllocationRecoveryOptions(
                    noiseFloorPower: 0.01,
                    entryThresholdDB: 6,
                    exitThresholdDB: 3,
                    smoothingWidth: 3
                )
            )
            try expectEqual(allocations.map(\.carrierRange), [-5...(-3)])
        },
        TestCase(name: "OFDMA recovery is invariant across symbol chunks and call order") {
            let grid = recoveryGrid(fftSize: 32, pilots: [-16, 15])
            func frequencyDomain(phase: Double) -> [Float] {
                var values = blankFrequencyDomain(fftSize: 32)
                setRecoveryBin(&values, fftSize: 32, subcarrier: -16, (real: 1, imaginary: 0))
                setRecoveryBin(&values, fftSize: 32, subcarrier: 15, (real: 1, imaginary: 0))
                fillRecoveryRange(
                    &values,
                    fftSize: 32,
                    -10...(-6),
                    with: recoveryConstellation(.bpsk, count: 5, phase: phase)
                )
                fillRecoveryRange(
                    &values,
                    fftSize: 32,
                    2...7,
                    with: recoveryConstellation(.qpsk, count: 6, phase: phase)
                )
                return values
            }
            func inputSymbol(_ values: [Float]) -> [Float] {
                addRecoveryCyclicPrefix(
                    recoveryTimeDomain(values, fftSize: 32),
                    length: grid.configuration.cyclicPrefixLength
                )
            }
            let input = inputSymbol(frequencyDomain(phase: 0.2))
                + inputSymbol(frequencyDomain(phase: 0.4))
            let whole = try OFDMReceiver(grid: grid).process(input)
            let splitReceiver = try OFDMReceiver(grid: grid)
            var split: [OFDMFFTSymbol] = []
            var offset = 0
            for complexCount in [1, 2, 5, 3, 11, 7, 19, 1, 4, 6, 13] {
                let end = min(offset + complexCount, input.count / 2)
                split.append(contentsOf: try splitReceiver.process(
                    Array(input[(offset * 2)..<(end * 2)])
                ))
                offset = end
                if offset == input.count / 2 { break }
            }
            let options = OFDMAAllocationRecoveryOptions(
                noiseFloorPower: 1e-8,
                smoothingWidth: 1,
                minimumAllocationWidth: 3
            )
            let wholeAllocations = try whole.map {
                try OFDMAAllocationRecovery.recover($0, grid: grid, options: options)
            }
            let splitAllocations = try split.map {
                try OFDMAAllocationRecovery.recover($0, grid: grid, options: options)
            }
            try expectEqual(whole.count, 2)
            try expectEqual(splitAllocations, wholeAllocations)
            let reversed = try whole.reversed().map {
                try OFDMAAllocationRecovery.recover($0, grid: grid, options: options)
            }
            try expectEqual(reversed, Array(wholeAllocations.reversed()))
            try expectEqual(wholeAllocations.map { $0.map(\.carrierRange) }, [
                [-10...(-6), 2...7],
                [-10...(-6), 2...7],
            ])
        },
        TestCase(name: "OFDMA recovered allocation feeds the known-allocation demapper") {
            let grid = recoveryGrid(fftSize: 16, pilots: [-4])
            var frequencyDomain = blankFrequencyDomain(fftSize: 16)
            setRecoveryBin(&frequencyDomain, fftSize: 16, subcarrier: -4, (real: 1, imaginary: 0))
            let data = recoveryConstellation(.bpsk, count: 7)
            fillRecoveryRange(&frequencyDomain, fftSize: 16, -3...3, with: data)
            let receiver = try OFDMReceiver(grid: grid)
            let samples = addRecoveryCyclicPrefix(
                recoveryTimeDomain(frequencyDomain, fftSize: 16),
                length: grid.configuration.cyclicPrefixLength
            )
            guard let symbol = try receiver.process(samples).first else {
                throw TestFailure("Missing OFDM symbol")
            }
            let recovered = try OFDMAAllocationRecovery.recover(
                symbol,
                grid: grid,
                options: OFDMAAllocationRecoveryOptions(noiseFloorPower: 1e-8, smoothingWidth: 1)
            )
            try expectEqual(recovered.count, 1)
            try expectEqual(recovered[0].carrierRange, -3...3)
            let allocation = try recovered[0].makeAllocation(
                pilotSubcarriers: [-4],
                pilotSymbols: [1, 0],
                noiseVariance: 0.001
            )
            let demapped = try OFDMAReceiver.demap(symbol, allocations: [allocation])
            guard let result = demapped[allocation.id] else {
                throw TestFailure("Missing demapped allocation")
            }
            try expectEqual(result.logLikelihoodRatios.count, 7)
            for (llr, value) in zip(result.logLikelihoodRatios, data) {
                try expect(value.real < 0 ? llr > 0 : llr < 0)
            }
            try expectRecoveryError {
                _ = try recovered[0].makeAllocation(pilotSubcarriers: [], pilotSymbols: [], noiseVariance: 0.001)
            }
            try expectRecoveryError {
                _ = try recovered[0].makeAllocation(pilotSubcarriers: [-4], pilotSymbols: [1], noiseVariance: 0.001)
            }
            try expectRecoveryError {
                _ = try recovered[0].makeAllocation(pilotSubcarriers: [-4], pilotSymbols: [1, 0], noiseVariance: 0)
            }
        },
    ]
}
