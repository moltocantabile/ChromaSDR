import Foundation

public struct OFDMAAllocationRecoveryOptions: Sendable, Equatable {
    public let noiseFloorPower: Double?
    public let entryThresholdDB: Double
    public let exitThresholdDB: Double
    public let smoothingWidth: Int
    public let minimumAllocationWidth: Int
    public let mergeGapSubcarriers: Int
    public let excludedSubcarriers: Set<Int>

    public init(
        noiseFloorPower: Double? = nil,
        entryThresholdDB: Double = 6,
        exitThresholdDB: Double = 3,
        smoothingWidth: Int = 3,
        minimumAllocationWidth: Int = 1,
        mergeGapSubcarriers: Int = 0,
        excludedSubcarriers: Set<Int> = []
    ) {
        self.noiseFloorPower = noiseFloorPower
        self.entryThresholdDB = entryThresholdDB
        self.exitThresholdDB = exitThresholdDB
        self.smoothingWidth = smoothingWidth
        self.minimumAllocationWidth = minimumAllocationWidth
        self.mergeGapSubcarriers = mergeGapSubcarriers
        self.excludedSubcarriers = excludedSubcarriers
    }
}

public struct RecoveredOFDMAAllocation: Sendable, Equatable {
    public let id: Int
    public let configuration: OFDMConfiguration
    public let carrierRange: ClosedRange<Int>
    public let subcarriers: [Int]
    public let modulation: OFDMModulation
    public let confidence: Double
    public let averagePower: Double
    public let noiseFloorPower: Double
    public let snrDB: Double

    /// Builds an input for the known-allocation demapper. Pilot carriers may be
    /// outside the recovered range; multiple allocations must use disjoint pilots.
    public func makeAllocation(
        pilotSubcarriers: [Int],
        pilotSymbols: [Float],
        noiseVariance: Float
    ) throws -> OFDMAAllocation {
        try configuration.validate()
        guard !pilotSubcarriers.isEmpty else {
            throw OFDMError.invalidGrid("an OFDMA allocation needs at least one known pilot")
        }
        for pilot in pilotSubcarriers where !configuration.isValidSubcarrier(pilot) {
            throw OFDMError.invalidGrid("pilot subcarrier \(pilot) is outside the FFT grid")
        }
        let pilots = Set(pilotSubcarriers)
        let data = subcarriers.filter { !pilots.contains($0) }
        let grid = OFDMGrid(
            configuration: configuration,
            pilotSubcarriers: pilotSubcarriers,
            dataSubcarriers: data
        )
        try grid.validate()
        guard pilotSymbols.count == pilotSubcarriers.count * 2,
              pilotSymbols.allSatisfy({ $0.isFinite }) else {
            throw OFDMError.invalidInput("pilot symbols must be finite and match the pilot count")
        }
        guard noiseVariance.isFinite, noiseVariance > 0 else {
            throw OFDMError.invalidInput("noise variance must be finite and positive")
        }
        return OFDMAAllocation(
            id: id,
            grid: grid,
            pilotSymbols: pilotSymbols,
            modulation: modulation,
            noiseVariance: noiseVariance
        )
    }
}

/// Sensing-level occupancy recovery. It does not infer a scheduler, control
/// channel, coding, or any LTE/NR/Wi-Fi resource-grid semantics.
public enum OFDMAAllocationRecovery {
    public static func recover(
        _ symbol: OFDMFFTSymbol,
        grid: OFDMGrid,
        options: OFDMAAllocationRecoveryOptions = .init()
    ) throws -> [RecoveredOFDMAAllocation] {
        try recover(frequencyDomain: symbol.frequencyDomain, grid: grid, options: options)
    }

    public static func recover(
        frequencyDomain: [Float],
        grid: OFDMGrid,
        options: OFDMAAllocationRecoveryOptions = .init()
    ) throws -> [RecoveredOFDMAAllocation] {
        try grid.validate()
        try validate(options, grid: grid)
        guard frequencyDomain.count == grid.configuration.fftSize * 2 else {
            throw OFDMError.invalidInput("frequency-domain input must contain exactly \(grid.configuration.fftSize) complex bins")
        }
        for value in frequencyDomain where !value.isFinite {
            throw OFDMError.invalidInput("frequency-domain input must be finite")
        }

        let fftSize = grid.configuration.fftSize
        let firstSubcarrier = -(fftSize / 2)
        var powers = [Double](repeating: 0, count: fftSize)
        var eligible = [Bool](repeating: true, count: fftSize)
        let pilots = Set(grid.pilotSubcarriers)
        var peakPower: Double = 0
        for index in 0..<fftSize {
            let subcarrier = firstSubcarrier + index
            let bin = subcarrier < 0 ? subcarrier + fftSize : subcarrier
            let real = Double(frequencyDomain[bin * 2])
            let imaginary = Double(frequencyDomain[bin * 2 + 1])
            powers[index] = real * real + imaginary * imaginary
            eligible[index] = !pilots.contains(subcarrier) && !options.excludedSubcarriers.contains(subcarrier)
            peakPower = max(peakPower, powers[index])
        }
        guard peakPower > 0 else { return [] }

        let eligiblePowers = powers.enumerated().compactMap { eligible[$0.offset] ? $0.element : nil }
        guard !eligiblePowers.isEmpty else { return [] }
        let sortedPowers = eligiblePowers.sorted()
        let percentileIndex = (sortedPowers.count - 1) / 4
        let estimatedFloor = options.noiseFloorPower ?? sortedPowers[percentileIndex]
        // A relative numerical floor keeps zero-noise fixtures finite.
        let noiseFloor = max(estimatedFloor, peakPower * 1e-12)
        let entryRatio = pow(10.0, options.entryThresholdDB / 10)
        guard entryRatio.isFinite else { return [] }
        let entryThreshold = noiseFloor * entryRatio
        let exitThreshold = noiseFloor * pow(10.0, options.exitThresholdDB / 10)
        let smoothed = smoothedPowers(powers, eligible: eligible, width: options.smoothingWidth)

        var runs: [(start: Int, end: Int)] = []
        var activeStart: Int?
        for index in 0..<fftSize {
            if !eligible[index] {
                if let start = activeStart {
                    runs.append((start, index - 1))
                    activeStart = nil
                }
                continue
            }
            if activeStart == nil, smoothed[index] > entryThreshold {
                activeStart = index
            } else if let start = activeStart, smoothed[index] <= exitThreshold {
                runs.append((start, index - 1))
                activeStart = nil
            }
        }
        if let start = activeStart {
            runs.append((start, fftSize - 1))
        }

        // Moving averages spread strong edges into quiet bins; trim that bleed
        // while retaining internal fades accepted by hysteresis.
        var trimmed: [(start: Int, end: Int)] = []
        for run in runs {
            var start = run.start
            var end = run.end
            while start <= end, powers[start] <= entryThreshold { start += 1 }
            while end >= start, powers[end] <= entryThreshold { end -= 1 }
            if start <= end {
                trimmed.append((firstSubcarrier + start, firstSubcarrier + end))
            }
        }

        var merged: [(start: Int, end: Int)] = []
        for run in trimmed {
            if var last = merged.last,
               run.start > last.end,
               run.start - last.end - 1 <= options.mergeGapSubcarriers,
               (last.end + 1..<run.start).allSatisfy({ eligible[$0 - firstSubcarrier] }) {
                last.end = run.end
                merged[merged.count - 1] = last
            } else {
                merged.append(run)
            }
        }

        var allocations: [RecoveredOFDMAAllocation] = []
        for run in merged where run.end - run.start + 1 >= options.minimumAllocationWidth {
            let subcarriers = Array(run.start...run.end)
            var values: [(real: Double, imaginary: Double)] = []
            values.reserveCapacity(subcarriers.count)
            var totalPower: Double = 0
            for subcarrier in subcarriers {
                let bin = subcarrier < 0 ? subcarrier + fftSize : subcarrier
                let value = (
                    real: Double(frequencyDomain[bin * 2]),
                    imaginary: Double(frequencyDomain[bin * 2 + 1])
                )
                values.append(value)
                totalPower += value.real * value.real + value.imaginary * value.imaginary
            }
            let averagePower = totalPower / Double(subcarriers.count)
            let snrDB = 10 * log10(averagePower / noiseFloor)
            let estimate = estimateModulation(values)
            let carrierConfidence = min(1.0, Double(subcarriers.count) / 8)
            let occupancyConfidence = min(1.0, max(0.0, snrDB / 6))
            let confidence = max(0.0, min(1.0, estimate.confidence * carrierConfidence * occupancyConfidence))
            allocations.append(RecoveredOFDMAAllocation(
                id: allocations.count,
                configuration: grid.configuration,
                carrierRange: run.start...run.end,
                subcarriers: subcarriers,
                modulation: estimate.modulation,
                confidence: confidence,
                averagePower: averagePower,
                noiseFloorPower: noiseFloor,
                snrDB: snrDB
            ))
        }
        return allocations
    }

    private static func validate(
        _ options: OFDMAAllocationRecoveryOptions,
        grid: OFDMGrid
    ) throws {
        if let noiseFloorPower = options.noiseFloorPower {
            guard noiseFloorPower.isFinite, noiseFloorPower >= 0 else {
                throw OFDMError.invalidInput("noise floor power must be finite and nonnegative")
            }
        }
        guard options.entryThresholdDB.isFinite, options.entryThresholdDB >= 0,
              options.exitThresholdDB.isFinite, options.exitThresholdDB >= 0,
              options.exitThresholdDB <= options.entryThresholdDB else {
            throw OFDMError.invalidInput("hysteresis thresholds must be finite, nonnegative, and exit must not exceed entry")
        }
        guard options.smoothingWidth > 0, options.smoothingWidth % 2 == 1 else {
            throw OFDMError.invalidInput("smoothing width must be a positive odd number")
        }
        guard options.minimumAllocationWidth > 0, options.mergeGapSubcarriers >= 0 else {
            throw OFDMError.invalidInput("minimum allocation width must be positive and merge gap must be nonnegative")
        }
        for subcarrier in options.excludedSubcarriers where !grid.configuration.isValidSubcarrier(subcarrier) {
            throw OFDMError.invalidInput("excluded subcarrier \(subcarrier) is outside the FFT grid")
        }
    }

    private static func smoothedPowers(
        _ powers: [Double],
        eligible: [Bool],
        width: Int
    ) -> [Double] {
        guard width > 1 else { return powers }
        let radius = width / 2
        return powers.indices.map { index in
            guard eligible[index] else { return 0.0 }
            let lower = max(0, index - radius)
            let upper = min(powers.count - 1, index + radius)
            var total: Double = 0
            var count = 0
            for neighbor in lower...upper where eligible[neighbor] {
                total += powers[neighbor]
                count += 1
            }
            return count > 0 ? total / Double(count) : 0
        }
    }

    private static func estimateModulation(
        _ values: [(real: Double, imaginary: Double)]
    ) -> (modulation: OFDMModulation, confidence: Double) {
        var power: Double = 0
        var fourthMoment: Double = 0
        var fourthReal: Double = 0
        var fourthImaginary: Double = 0
        var secondReal: Double = 0
        var secondImaginary: Double = 0
        for value in values {
            let magnitudeSquared = value.real * value.real + value.imaginary * value.imaginary
            power += magnitudeSquared
            fourthMoment += magnitudeSquared * magnitudeSquared
            fourthReal += pow(value.real, 4) - 6 * value.real * value.real * value.imaginary * value.imaginary
                + pow(value.imaginary, 4)
            fourthImaginary += 4 * value.real * value.imaginary
                * (value.real * value.real - value.imaginary * value.imaginary)
            secondReal += value.real * value.real - value.imaginary * value.imaginary
            secondImaginary += 2 * value.real * value.imaginary
        }
        guard power > 0 else { return (.bpsk, 0) }

        let secondMagnitude = sqrt(secondReal * secondReal + secondImaginary * secondImaginary)
        let secondCoherence = secondMagnitude / power
        let fourthMagnitude = sqrt(fourthReal * fourthReal + fourthImaginary * fourthImaginary)
        let fourthCoherence = fourthMoment > 0 ? fourthMagnitude / fourthMoment : 0
        let phase: Double
        if secondCoherence > 0.5 {
            phase = 0.5 * atan2(secondImaginary, secondReal)
        } else if fourthCoherence > 0.1 {
            // Square QAM has a negative fourth moment on its unrotated axes.
            phase = 0.25 * (atan2(fourthImaginary, fourthReal) - .pi)
        } else {
            phase = 0
        }
        let cosine = cos(phase)
        let sine = sin(phase)
        var imaginaryPower: Double = 0
        var sixthPower: Double = 0
        for value in values {
            let rotatedReal = value.real * cosine + value.imaginary * sine
            let rotatedImaginary = value.imaginary * cosine - value.real * sine
            imaginaryPower += rotatedImaginary * rotatedImaginary
            sixthPower += pow(rotatedReal, 6) + pow(rotatedImaginary, 6)
        }
        let imaginaryFraction = imaginaryPower / power
        let kurtosis = Double(values.count) * fourthMoment / (power * power)
        let axisSixthMoment = 4 * Double(values.count) * Double(values.count) * sixthPower
            / (power * power * power)

        let modulation: OFDMModulation
        let distance: Double
        if secondCoherence > 0.5, imaginaryFraction < 0.15 {
            modulation = .bpsk
            distance = max(imaginaryFraction / 0.25, abs(kurtosis - 1) / 0.5)
        } else if kurtosis < 1.18 {
            modulation = .qpsk
            distance = max(abs(imaginaryFraction - 0.5) / 0.25, abs(kurtosis - 1) / 0.5)
        } else if axisSixthMoment < 3.2 {
            modulation = .qam16
            distance = max(
                abs(imaginaryFraction - 0.5) / 0.25,
                abs(kurtosis - 1.32) / 0.12,
                abs(axisSixthMoment - 2.92) / 0.35
            )
        } else {
            modulation = .qam64
            distance = max(
                abs(imaginaryFraction - 0.5) / 0.25,
                abs(kurtosis - 1.380952381) / 0.12,
                abs(axisSixthMoment - 3.6174279236) / 0.5
            )
        }
        return (modulation, max(0, min(1, 1 - distance)))
    }
}
