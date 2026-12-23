import ChromaSDRCore
import Foundation

public struct DetectedSignal: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let frequencyHz: Double
    public let powerDBFS: Float
    public let prominenceDB: Float
    public let binIndex: Int

    public init(
        id: UUID = UUID(),
        frequencyHz: Double,
        powerDBFS: Float,
        prominenceDB: Float,
        binIndex: Int
    ) {
        self.id = id
        self.frequencyHz = frequencyHz
        self.powerDBFS = powerDBFS
        self.prominenceDB = prominenceDB
        self.binIndex = binIndex
    }
}

public enum SignalDetector {
    /// Merge overlapping scan stops, keeping the strongest observation per resolution interval.
    public static func mergedScanPeaks(
        _ existing: [DetectedSignal], adding new: [DetectedSignal],
        resolutionHz: Double, in range: ClosedRange<Double>
    ) -> [DetectedSignal] {
        let ranked = (existing + new).filter { range.contains($0.frequencyHz) }.sorted {
            $0.powerDBFS == $1.powerDBFS ? $0.frequencyHz < $1.frequencyHz : $0.powerDBFS > $1.powerDBFS
        }
        var peaks: [DetectedSignal] = []
        for signal in ranked where !peaks.contains(where: { abs($0.frequencyHz - signal.frequencyHz) <= resolutionHz }) {
            peaks.append(signal)
        }
        return peaks
    }

    public static func signals(
        in slice: SpectrumSlice,
        thresholdAboveFloor: Float,
        minimumProminenceDB: Float,
        maxCount: Int
    ) -> [DetectedSignal] {
        let bins = slice.binsDBFS
        guard maxCount > 0, bins.count >= 3 else { return [] }
        let floor = slice.noiseFloorDBFS
        guard floor.isFinite else { return [] }

        var signals: [DetectedSignal] = []
        for index in 1..<(bins.count - 1) {
            let peak = bins[index]
            guard peak.isFinite,
                  bins[index - 1].isFinite,
                  bins[index + 1].isFinite,
                  peak > bins[index - 1],
                  peak >= bins[index + 1],
                  peak - floor >= thresholdAboveFloor else { continue }
            let prominence = prominence(in: bins, at: index)
            guard prominence >= minimumProminenceDB else { continue }
            signals.append(DetectedSignal(
                frequencyHz: slice.frequency(atBin: index),
                powerDBFS: peak,
                prominenceDB: prominence,
                binIndex: index
            ))
        }

        return signals.sorted { lhs, rhs in
            if lhs.powerDBFS == rhs.powerDBFS {
                return lhs.frequencyHz < rhs.frequencyHz
            }
            return lhs.powerDBFS > rhs.powerDBFS
        }
        .prefix(maxCount)
        .map { $0 }
    }

    private static func prominence(in bins: [Float], at index: Int) -> Float {
        let peak = bins[index]
        var leftMinimum = peak
        var cursor = index - 1
        while cursor >= 0 {
            if bins[cursor].isFinite {
                leftMinimum = min(leftMinimum, bins[cursor])
                if bins[cursor] > peak { break }
            }
            cursor -= 1
        }

        var rightMinimum = peak
        cursor = index + 1
        while cursor < bins.count {
            if bins[cursor].isFinite {
                rightMinimum = min(rightMinimum, bins[cursor])
                if bins[cursor] > peak { break }
            }
            cursor += 1
        }
        return peak - max(leftMinimum, rightMinimum)
    }
}
