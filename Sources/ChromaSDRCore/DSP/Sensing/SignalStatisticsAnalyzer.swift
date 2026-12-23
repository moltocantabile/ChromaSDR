import Foundation

public struct SignalStatisticsConfiguration: Sendable, Equatable {
    public let noiseFloorMarginDB: Double

    public init(noiseFloorMarginDB: Double = 10) {
        self.noiseFloorMarginDB = noiseFloorMarginDB
    }

    public var isValid: Bool {
        noiseFloorMarginDB.isFinite && noiseFloorMarginDB >= 0
    }
}

public struct SignalTimeDomainStatistics: Sendable, Equatable {
    public let rmsDBFS: Double
    public let crestFactorDB: Double
    /// Fraction of complex power carried by the mean I/Q offset.
    public let dcFraction: Double
}

public struct SignalStatisticsReport: Sendable, Equatable {
    public let isValid: Bool
    /// True on the first valid slice and whenever center frequency, sample rate, bin count, or RBW changes.
    public let gridChanged: Bool
    public let normalizedSpectralEntropy: Double
    public let spectralFlatness: Double
    public let spectralCrestFactorDB: Double
    /// Contiguous bin span containing at least 99% of power; equal-power ties use ascending bin order.
    public let occupiedBandwidth99Hz: Double
    public let noiseFloorDBFS: Double
    /// Fraction of bins at least `noiseFloorMarginDB` above the upper-median noise floor.
    public let noiseFloorRelativeOccupancy: Double
    public let timeDomain: SignalTimeDomainStatistics?
}

/// Per-slice spectral statistics with explicit grid identity for sensing history.
/// Invalid input clears the remembered grid, so the next valid slice reports a change.
public final class SignalStatisticsAnalyzer {
    private struct Grid: Equatable {
        let centerFrequency: Double
        let sampleRate: Double
        let binCount: Int
        let resolutionBandwidthHz: Double
    }

    private let configuration: SignalStatisticsConfiguration
    private var previousGrid: Grid?

    public init(configuration: SignalStatisticsConfiguration = .init()) {
        self.configuration = configuration
    }

    public func reset() {
        previousGrid = nil
    }

    public func process(_ slice: SpectrumSlice) -> SignalStatisticsReport {
        process(slice, buffer: nil)
    }

    /// The IQ buffer must use the same center frequency and sample rate as the spectrum.
    public func process(_ buffer: IQBuffer, spectrum: SpectrumSlice) -> SignalStatisticsReport {
        process(spectrum, buffer: buffer)
    }

    private func process(_ slice: SpectrumSlice, buffer: IQBuffer?) -> SignalStatisticsReport {
        guard configuration.isValid, isValidSensingSpectrum(slice) else {
            reset()
            return invalidReport()
        }

        var timeDomain: SignalTimeDomainStatistics?
        if let buffer {
            guard let statistics = timeDomainStatistics(buffer, spectrum: slice) else {
                reset()
                return invalidReport()
            }
            timeDomain = statistics
        }

        let bins = slice.binsDBFS.map { Double($0) }
        var powers = [Double](repeating: 0, count: bins.count)
        var totalPower = 0.0
        var peakPower = 0.0
        var sumLogPower = 0.0
        var hasZeroPower = false

        for index in bins.indices {
            let power = pow(10.0, bins[index] / 10.0)
            guard power.isFinite else {
                reset()
                return invalidReport()
            }
            powers[index] = power
            totalPower += power
            peakPower = max(peakPower, power)
            if power > 0 {
                sumLogPower += log(power)
            } else {
                hasZeroPower = true
            }
        }
        guard totalPower.isFinite, totalPower > 0 else {
            reset()
            return invalidReport()
        }

        let binCount = Double(bins.count)
        var entropy = 0.0
        for power in powers where power > 0 {
            let probability = power / totalPower
            entropy -= probability * log(probability)
        }
        let normalizedEntropy = binCount > 1
            ? min(1, max(0, entropy / log(binCount)))
            : 0

        let flatness: Double
        if hasZeroPower {
            flatness = 0
        } else {
            let logGeometricMean = sumLogPower / binCount
            let logArithmeticMean = log(totalPower) - log(binCount)
            flatness = min(1, max(0, exp(logGeometricMean - logArithmeticMean)))
        }
        let crestFactorDB = max(0, 10 * (log10(peakPower) - log10(totalPower) + log10(binCount)))
        let noiseFloorDBFS = upperMedian(bins)
        var occupiedBinCount = 0
        for bin in bins where bin - noiseFloorDBFS >= configuration.noiseFloorMarginDB {
            occupiedBinCount += 1
        }

        let grid = Grid(
            centerFrequency: slice.centerFrequency,
            sampleRate: slice.sampleRate,
            binCount: slice.binsDBFS.count,
            resolutionBandwidthHz: slice.resolutionBandwidthHz
        )
        let gridChanged = previousGrid != grid
        previousGrid = grid

        return SignalStatisticsReport(
            isValid: true,
            gridChanged: gridChanged,
            normalizedSpectralEntropy: normalizedEntropy,
            spectralFlatness: flatness,
            spectralCrestFactorDB: crestFactorDB,
            occupiedBandwidth99Hz: occupiedBandwidth99Hz(
                binsDBFS: bins,
                powers: powers,
                totalPower: totalPower,
                sampleRate: slice.sampleRate
            ),
            noiseFloorDBFS: noiseFloorDBFS,
            noiseFloorRelativeOccupancy: Double(occupiedBinCount) / binCount,
            timeDomain: timeDomain
        )
    }

    private func invalidReport() -> SignalStatisticsReport {
        SignalStatisticsReport(
            isValid: false,
            gridChanged: false,
            normalizedSpectralEntropy: 0,
            spectralFlatness: 0,
            spectralCrestFactorDB: 0,
            occupiedBandwidth99Hz: 0,
            noiseFloorDBFS: -.infinity,
            noiseFloorRelativeOccupancy: 0,
            timeDomain: nil
        )
    }

    private func timeDomainStatistics(
        _ buffer: IQBuffer,
        spectrum: SpectrumSlice
    ) -> SignalTimeDomainStatistics? {
        guard buffer.count > 0,
              buffer.samples.count == buffer.count * 2,
              buffer.sampleRate.isFinite,
              buffer.sampleRate > 0,
              buffer.centerFrequency.isFinite,
              buffer.sampleRate == spectrum.sampleRate,
              buffer.centerFrequency == spectrum.centerFrequency else {
            return nil
        }

        var sumI = 0.0
        var sumQ = 0.0
        var sumPower = 0.0
        var peakPower = 0.0
        for index in 0..<buffer.count {
            let i = Double(buffer.real(index))
            let q = Double(buffer.imaginary(index))
            guard i.isFinite, q.isFinite else { return nil }
            sumI += i
            sumQ += q
            let power = i * i + q * q
            sumPower += power
            peakPower = max(peakPower, power)
        }

        guard sumPower.isFinite else { return nil }
        guard sumPower > 0 else {
            return SignalTimeDomainStatistics(rmsDBFS: -200, crestFactorDB: 0, dcFraction: 0)
        }

        let sampleCount = Double(buffer.count)
        let meanPower = sumPower / sampleCount
        let meanI = sumI / sampleCount
        let meanQ = sumQ / sampleCount
        let dcPower = meanI * meanI + meanQ * meanQ
        return SignalTimeDomainStatistics(
            rmsDBFS: 10 * log10(meanPower),
            crestFactorDB: max(0, 10 * (log10(peakPower) - log10(meanPower))),
            dcFraction: min(1, max(0, dcPower / meanPower))
        )
    }

    /// Binary-searches the 99% power cutoff in dB, then admits equal-power bins by ascending index.
    private func occupiedBandwidth99Hz(
        binsDBFS: [Double],
        powers: [Double],
        totalPower: Double,
        sampleRate: Double
    ) -> Double {
        guard let minimumDB = binsDBFS.min(), let maximumDB = binsDBFS.max() else { return 0 }
        let targetPower = totalPower * 0.99
        var lower = minimumDB
        var upper = maximumDB

        if lower != upper {
            for _ in 0..<64 {
                let midpoint = lower * 0.5 + upper * 0.5
                guard midpoint > lower, midpoint < upper else { break }
                var includedPower = 0.0
                for index in binsDBFS.indices where binsDBFS[index] >= midpoint {
                    includedPower += powers[index]
                }
                if includedPower >= targetPower {
                    lower = midpoint
                } else {
                    upper = midpoint
                }
            }
        }

        var cutoffDB = lower
        var snappedDB: Double?
        var includedPower = 0.0
        for index in binsDBFS.indices where binsDBFS[index] >= cutoffDB {
            includedPower += powers[index]
            snappedDB = snappedDB.map { min($0, binsDBFS[index]) } ?? binsDBFS[index]
        }
        if let snappedDB {
            cutoffDB = snappedDB
        }
        if includedPower < targetPower {
            cutoffDB = minimumDB
        }

        var greaterPower = 0.0
        var equalBinCount = 0
        var firstSelected = Int.max
        var lastSelected = -1
        for index in binsDBFS.indices {
            if binsDBFS[index] > cutoffDB {
                greaterPower += powers[index]
                firstSelected = min(firstSelected, index)
                lastSelected = max(lastSelected, index)
            } else if binsDBFS[index] == cutoffDB {
                equalBinCount += 1
            }
        }

        var neededEqualBins = 0
        let remainingPower = targetPower - greaterPower
        if remainingPower > 0, equalBinCount > 0 {
            let equalPower = pow(10.0, cutoffDB / 10.0)
            if equalPower.isFinite, equalPower > 0 {
                let rawCount = max(0, remainingPower / equalPower - 1e-12)
                let roundedCount = ceil(rawCount)
                neededEqualBins = roundedCount >= Double(equalBinCount)
                    ? equalBinCount
                    : Int(roundedCount)
            }
        }

        if neededEqualBins > 0 {
            var selectedEqualBins = 0
            for index in binsDBFS.indices where binsDBFS[index] == cutoffDB {
                firstSelected = min(firstSelected, index)
                lastSelected = max(lastSelected, index)
                selectedEqualBins += 1
                if selectedEqualBins == neededEqualBins { break }
            }
        }

        guard firstSelected <= lastSelected else { return sampleRate }
        let binWidthHz = sampleRate / Double(binsDBFS.count)
        return Double(lastSelected - firstSelected + 1) * binWidthHz
    }

    private func upperMedian(_ values: [Double]) -> Double {
        var copy = values
        return select(&copy, rank: copy.count / 2)
    }

    /// Deterministic three-way quickselect avoids sorting the full spectrum for the median.
    private func select(_ values: inout [Double], rank: Int) -> Double {
        var left = 0
        var right = values.count - 1
        while true {
            if left == right { return values[left] }
            let middle = left + (right - left) / 2
            let a = values[left]
            let b = values[middle]
            let c = values[right]
            let pivot = max(min(a, b), min(max(a, b), c))
            var lower = left
            var equal = left
            var upper = right

            while equal <= upper {
                if values[equal] < pivot {
                    values.swapAt(lower, equal)
                    lower += 1
                    equal += 1
                } else if values[equal] > pivot {
                    values.swapAt(equal, upper)
                    upper -= 1
                } else {
                    equal += 1
                }
            }

            if rank < lower {
                right = lower - 1
            } else if rank <= upper {
                return pivot
            } else {
                left = upper + 1
            }
        }
    }
}
