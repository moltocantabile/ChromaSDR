import Foundation

public enum InterferenceKind: String, Sendable, Equatable {
    case none
    case narrowband
    case wideband
    case overload
}

public enum InterferenceSeverity: String, Sendable, Equatable {
    case none
    case medium
    case high
}

public struct AffectedFrequencyRange: Sendable, Equatable {
    public let lowerFrequencyHz: Double
    public let upperFrequencyHz: Double
}

public struct InterferenceConfiguration: Sendable, Equatable {
    public let narrowbandProminenceDB: Double
    public let referenceRiseDB: Double
    public let noiseFloorRiseDB: Double
    public let overloadDBFS: Double

    public init(
        narrowbandProminenceDB: Double = 15,
        referenceRiseDB: Double = 10,
        noiseFloorRiseDB: Double = 8,
        overloadDBFS: Double = -3
    ) {
        self.narrowbandProminenceDB = narrowbandProminenceDB
        self.referenceRiseDB = referenceRiseDB
        self.noiseFloorRiseDB = noiseFloorRiseDB
        self.overloadDBFS = overloadDBFS
    }

    public var isValid: Bool {
        narrowbandProminenceDB.isFinite
            && narrowbandProminenceDB > 0
            && referenceRiseDB.isFinite
            && referenceRiseDB > 0
            && noiseFloorRiseDB.isFinite
            && noiseFloorRiseDB > 0
            && overloadDBFS.isFinite
            && overloadDBFS <= 0
    }
}

public struct InterferenceReport: Sendable, Equatable {
    public let kind: InterferenceKind
    public let affectedRanges: [AffectedFrequencyRange]
    /// Heuristic confidence in [0, 1], not a calibrated probability.
    public let confidence: Double
    public let severity: InterferenceSeverity
    public let isValid: Bool
    public let referenceApplied: Bool
}

/// Classifies deterministic spectral anomalies. Without a reference, narrowband results are candidates.
public final class InterferenceDetector {
    private let configuration: InterferenceConfiguration

    public init(configuration: InterferenceConfiguration = .init()) {
        self.configuration = configuration
    }

    public func process(
        _ current: SpectrumSlice,
        reference: SpectrumSlice? = nil
    ) -> InterferenceReport {
        guard configuration.isValid,
              let summary = sensingSpectrumSummary(current) else {
            return invalidReport()
        }

        let overloadedIndices = current.binsDBFS.indices.filter {
            Double(current.binsDBFS[$0]) >= configuration.overloadDBFS
        }
        if !overloadedIndices.isEmpty {
            let confidence = min(1, 0.5 + max(0, summary.peakDBFS - configuration.overloadDBFS) / 12)
            return InterferenceReport(
                kind: .overload,
                affectedRanges: affectedRanges(for: overloadedIndices, in: current),
                confidence: confidence,
                severity: .high,
                isValid: true,
                referenceApplied: false
            )
        }

        var referenceBins: [Float]?
        var referenceSummary: SensingSpectrumSummary?
        if let reference, sensingReferenceMatches(reference, current) {
            referenceSummary = sensingSpectrumSummary(reference)
            referenceBins = referenceSummary == nil ? nil : reference.binsDBFS
        }

        if let referenceBins, let referenceSummary {
            let floorRiseDB = summary.noiseFloorDBFS - referenceSummary.noiseFloorDBFS
            var elevatedBinCount = 0
            for index in current.binsDBFS.indices {
                if Double(current.binsDBFS[index]) - Double(referenceBins[index]) >= configuration.noiseFloorRiseDB {
                    elevatedBinCount += 1
                }
            }
            let elevatedFraction = Double(elevatedBinCount) / Double(current.binsDBFS.count)
            if floorRiseDB >= configuration.noiseFloorRiseDB && elevatedFraction >= 0.5 {
                let excessDB = floorRiseDB - configuration.noiseFloorRiseDB
                let confidence = min(1, 0.5 + excessDB / max(2 * configuration.noiseFloorRiseDB, 1))
                return InterferenceReport(
                    kind: .wideband,
                    affectedRanges: [AffectedFrequencyRange(
                        lowerFrequencyHz: current.startFrequency,
                        upperFrequencyHz: current.endFrequency
                    )],
                    confidence: confidence,
                    severity: confidence >= 0.8 ? .high : .medium,
                    isValid: true,
                    referenceApplied: true
                )
            }
        }

        var narrowbandIndices: [Int] = []
        var maximumExcessDB: Double = 0
        for index in current.binsDBFS.indices {
            var thresholdDBFS = summary.noiseFloorDBFS + configuration.narrowbandProminenceDB
            if let referenceBins {
                thresholdDBFS = max(
                    thresholdDBFS,
                    Double(referenceBins[index]) + configuration.referenceRiseDB
                )
            }
            let excessDB = Double(current.binsDBFS[index]) - thresholdDBFS
            if excessDB >= 0 {
                narrowbandIndices.append(index)
                maximumExcessDB = max(maximumExcessDB, excessDB)
            }
        }

        guard !narrowbandIndices.isEmpty else {
            return InterferenceReport(
                kind: .none,
                affectedRanges: [],
                confidence: 0,
                severity: .none,
                isValid: true,
                referenceApplied: referenceBins != nil
            )
        }

        if narrowbandIndices.count * 2 >= current.binsDBFS.count {
            return InterferenceReport(
                kind: .wideband,
                affectedRanges: affectedRanges(for: narrowbandIndices, in: current),
                confidence: 0.5,
                severity: .medium,
                isValid: true,
                referenceApplied: referenceBins != nil
            )
        }

        let confidence = min(referenceBins == nil ? 0.75 : 1, 0.5 + maximumExcessDB / 60)
        return InterferenceReport(
            kind: .narrowband,
            affectedRanges: affectedRanges(for: narrowbandIndices, in: current),
            confidence: confidence,
            severity: confidence >= 0.8 ? .high : .medium,
            isValid: true,
            referenceApplied: referenceBins != nil
        )
    }

    private func invalidReport() -> InterferenceReport {
        InterferenceReport(
            kind: .none,
            affectedRanges: [],
            confidence: 0,
            severity: .none,
            isValid: false,
            referenceApplied: false
        )
    }

    private func affectedRanges(
        for indices: [Int],
        in slice: SpectrumSlice
    ) -> [AffectedFrequencyRange] {
        guard let first = indices.first else { return [] }
        let binWidthHz = slice.sampleRate / Double(slice.binsDBFS.count)
        var ranges: [AffectedFrequencyRange] = []
        var runStart = first
        var previous = first

        for index in indices.dropFirst() {
            if index != previous + 1 {
                ranges.append(range(from: runStart, through: previous, in: slice, binWidthHz: binWidthHz))
                runStart = index
            }
            previous = index
        }
        ranges.append(range(from: runStart, through: previous, in: slice, binWidthHz: binWidthHz))
        return ranges
    }

    private func range(
        from first: Int,
        through last: Int,
        in slice: SpectrumSlice,
        binWidthHz: Double
    ) -> AffectedFrequencyRange {
        AffectedFrequencyRange(
            lowerFrequencyHz: max(slice.startFrequency, slice.frequency(atBin: first) - binWidthHz / 2),
            upperFrequencyHz: min(slice.endFrequency, slice.frequency(atBin: last) + binWidthHz / 2)
        )
    }
}
