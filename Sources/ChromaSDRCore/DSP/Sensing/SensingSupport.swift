import Foundation

internal struct SensingPowerAccumulator {
    private(set) var peakDBFS: Double = -.infinity
    private var scaledPower: Double = 0
    private(set) var count: Int = 0

    mutating func append(_ valueDBFS: Double) {
        guard valueDBFS.isFinite else { return }
        if valueDBFS > peakDBFS {
            scaledPower = scaledPower * pow(10, (peakDBFS - valueDBFS) / 10) + 1
            peakDBFS = valueDBFS
        } else {
            scaledPower += pow(10, (valueDBFS - peakDBFS) / 10)
        }
        count += 1
    }

    var meanPowerDBFS: Double {
        guard count > 0 else { return -.infinity }
        return peakDBFS + 10 * log10(scaledPower / Double(count))
    }
}

internal struct SensingSpectrumSummary {
    let peakDBFS: Double
    let noiseFloorDBFS: Double
    let meanPowerDBFS: Double
}

internal func isValidSensingSpectrum(_ slice: SpectrumSlice) -> Bool {
    let binWidthHz = slice.sampleRate / Double(slice.binsDBFS.count)
    return !slice.binsDBFS.isEmpty
        && slice.centerFrequency.isFinite
        && slice.sampleRate.isFinite
        && slice.sampleRate > 0
        && binWidthHz.isFinite
        && binWidthHz > 0
        && slice.startFrequency.isFinite
        && slice.endFrequency.isFinite
        && slice.resolutionBandwidthHz.isFinite
        && slice.resolutionBandwidthHz >= 0
        && slice.binsDBFS.allSatisfy { $0.isFinite }
}

internal func sensingSpectrumSummary(_ slice: SpectrumSlice) -> SensingSpectrumSummary? {
    guard isValidSensingSpectrum(slice) else { return nil }
    var power = SensingPowerAccumulator()
    for bin in slice.binsDBFS {
        power.append(Double(bin))
    }
    let sorted = slice.binsDBFS.sorted()
    return SensingSpectrumSummary(
        peakDBFS: power.peakDBFS,
        noiseFloorDBFS: Double(sorted[sorted.count / 2]),
        meanPowerDBFS: power.meanPowerDBFS
    )
}

internal func sensingReferenceMatches(
    _ reference: SpectrumSlice,
    _ current: SpectrumSlice
) -> Bool {
    guard isValidSensingSpectrum(reference),
          reference.binsDBFS.count == current.binsDBFS.count else { return false }
    let frequencyToleranceHz = max(
        1e-6,
        max(abs(current.centerFrequency), current.sampleRate) * 1e-12
    )
    let rbwToleranceHz = max(1e-6, current.resolutionBandwidthHz * 1e-9)
    return abs(reference.centerFrequency - current.centerFrequency) <= frequencyToleranceHz
        && abs(reference.sampleRate - current.sampleRate) <= frequencyToleranceHz
        && abs(reference.resolutionBandwidthHz - current.resolutionBandwidthHz) <= rbwToleranceHz
}
