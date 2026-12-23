import Foundation

public struct ChannelOccupancyConfiguration: Sendable, Equatable {
    public let startFrequencyHz: Double
    public let endFrequencyHz: Double
    public let channelWidthHz: Double
    public let thresholdDBFS: Double

    public init(
        startFrequencyHz: Double,
        endFrequencyHz: Double,
        channelWidthHz: Double,
        thresholdDBFS: Double = -85
    ) {
        self.startFrequencyHz = startFrequencyHz
        self.endFrequencyHz = endFrequencyHz
        self.channelWidthHz = channelWidthHz
        self.thresholdDBFS = thresholdDBFS
    }

    public var isValid: Bool {
        startFrequencyHz.isFinite
            && endFrequencyHz.isFinite
            && endFrequencyHz > startFrequencyHz
            && (endFrequencyHz - startFrequencyHz).isFinite
            && channelWidthHz.isFinite
            && channelWidthHz > 0
            && thresholdDBFS.isFinite
    }
}

public struct ChannelOccupancy: Sendable, Equatable {
    public let index: Int
    public let startFrequencyHz: Double
    public let endFrequencyHz: Double
    public let peakDBFS: Double
    public let meanPowerDBFS: Double
    /// Fraction of assigned spectrum bins at or above the configured threshold.
    public let occupancy: Double

    public var isOccupied: Bool { occupancy > 0 }
}

public struct ChannelOccupancyReport: Sendable, Equatable {
    public let channels: [ChannelOccupancy]
    public let occupiedChannelCount: Int
    public let isValid: Bool
}

/// Assigns FFT bin centers to half-open, equal-width channels; an incomplete trailing channel is omitted.
public final class ChannelOccupancyAnalyzer {
    private let configuration: ChannelOccupancyConfiguration
    private let channelCount: Int

    public init(configuration: ChannelOccupancyConfiguration) {
        self.configuration = configuration
        if configuration.isValid {
            let ratio = (configuration.endFrequencyHz - configuration.startFrequencyHz)
                / configuration.channelWidthHz
            let truncated = ratio.rounded(.down)
            // shortcut: cap plans at 4096 channels, raise only for a measured wideband use case.
            channelCount = truncated >= 1 && truncated <= 4_096 ? Int(truncated) : 0
        } else {
            channelCount = 0
        }
    }

    public func process(_ slice: SpectrumSlice) -> ChannelOccupancyReport {
        guard configuration.isValid,
              channelCount > 0,
              isValidSensingSpectrum(slice) else {
            return ChannelOccupancyReport(channels: [], occupiedChannelCount: 0, isValid: false)
        }

        var accumulators = [ChannelAccumulator](repeating: ChannelAccumulator(), count: channelCount)
        var channelIndex = 0

        for binIndex in slice.binsDBFS.indices {
            let centerFrequencyHz = slice.frequency(atBin: binIndex)
            while channelIndex < channelCount
                    && centerFrequencyHz >= configuration.startFrequencyHz
                        + Double(channelIndex + 1) * configuration.channelWidthHz {
                channelIndex += 1
            }
            guard channelIndex < channelCount else { break }
            guard centerFrequencyHz >= configuration.startFrequencyHz else { continue }
            accumulators[channelIndex].add(
                Double(slice.binsDBFS[binIndex]),
                thresholdDBFS: configuration.thresholdDBFS
            )
        }

        let channels = accumulators.enumerated().map { index, accumulator in
            ChannelOccupancy(
                index: index,
                startFrequencyHz: configuration.startFrequencyHz + Double(index) * configuration.channelWidthHz,
                endFrequencyHz: min(
                    configuration.endFrequencyHz,
                    configuration.startFrequencyHz + Double(index + 1) * configuration.channelWidthHz
                ),
                peakDBFS: accumulator.power.peakDBFS,
                meanPowerDBFS: accumulator.power.meanPowerDBFS,
                occupancy: accumulator.binCount == 0
                    ? 0
                    : Double(accumulator.aboveThresholdCount) / Double(accumulator.binCount)
            )
        }
        let occupiedChannelCount = channels.reduce(0) { $0 + ($1.isOccupied ? 1 : 0) }
        return ChannelOccupancyReport(
            channels: channels,
            occupiedChannelCount: occupiedChannelCount,
            isValid: true
        )
    }
}

private struct ChannelAccumulator {
    var power = SensingPowerAccumulator()
    var binCount = 0
    var aboveThresholdCount = 0

    mutating func add(_ binDBFS: Double, thresholdDBFS: Double) {
        power.append(binDBFS)
        binCount += 1
        if binDBFS >= thresholdDBFS {
            aboveThresholdCount += 1
        }
    }
}
