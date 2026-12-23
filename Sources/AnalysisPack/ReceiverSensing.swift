import ChromaSDRApp
import ChromaSDRCore
import Foundation

/// How the latest spectrum compares with the pane's saved reference trace.
enum ReferenceComparison: Sendable, Equatable {
    case none
    case applied
    case gridMismatch
    case bypassedByOverload
}

/// One bounded carrier cluster recovered by the experimental allocation probe.
struct RecoveredAllocationSummary: Identifiable, Sendable, Equatable {
    let id: Int
    let carrierRange: ClosedRange<Int>
    let lowerFrequencyHz: Double
    let upperFrequencyHz: Double
    let subcarrierCount: Int
    let modulation: OFDMModulation
    /// Power-derived allocation confidence (carrier width and SNR). The core
    /// `confidence` also folds in modulation-estimate confidence, which is not
    /// meaningful on the magnitude-only proxy used by the live receiver.
    let confidence: Double
    let averagePowerDBFS: Double
    let snrDB: Double
}

/// Experimental allocation-sensing result. `symbolAvailable` is false when the
/// current spectrum cannot supply a frequency-domain OFDM symbol, in which case
/// allocation recovery is skipped.
struct AllocationSensingSnapshot: Sendable, Equatable {
    let symbolAvailable: Bool
    let allocations: [RecoveredAllocationSummary]
    let totalAllocationCount: Int
    let fftSize: Int
    let subcarrierSpacingHz: Double
    let noiseFloorDBFS: Double?

    static let unavailable = AllocationSensingSnapshot(
        symbolAvailable: false,
        allocations: [],
        totalAllocationCount: 0,
        fftSize: 0,
        subcarrierSpacingHz: 0,
        noiseFloorDBFS: nil
    )
}

/// One throttled sensing pass over the current spectrum. Only the latest snapshot is retained.
struct SensingSnapshot: SensingResult, Equatable {
    let energy: EnergyReport
    let energyThresholdDBFS: Double?
    let energyFloorDBFS: Double
    let energyFloorMarginDB: Double
    let interference: InterferenceReport
    let referenceComparison: ReferenceComparison
    let occupancy: ChannelOccupancyReport?
    let occupancyThresholdDBFS: Double?
    let channelWidthHz: Double
    let allocation: AllocationSensingSnapshot
    let signalStatistics: SignalStatisticsReport

    var isValid: Bool { interference.isValid && energy.powerDBFS.isFinite }
}

enum SensingDefaults {
    static let energyConfiguration = EnergyDetectorConfiguration(
        absoluteThresholdDBFS: -90,
        relativeThresholdDB: 10,
        attackSeconds: 0.1,
        hangSeconds: 0.5
    )

    static let interferenceConfiguration = InterferenceConfiguration()

    // shortcut: fixed 25 kHz occupancy plan; add channel-width and threshold controls only if a measured use case needs narrower plans.
    static let channelWidthHz: Double = 25_000
    static let occupancyAbsoluteThresholdDBFS: Double = -85
    static let occupancyNoiseFloorMarginDB: Double = 10
    static let occupancyThresholdRebuildDB: Double = 1

    /// Experimental allocation sensing runs at 2 Hz, slower than the 10 Hz summary cards.
    static let allocationUpdateIntervalSeconds: Double = 0.5
    static let maximumDisplayedAllocations = 3
    static let minimumAllocationSNRDB: Double = 10

    // shortcut: display-FFT proxy thresholds tuned for ~1 kHz bins; revisit with measured OFDMA captures.
    static let allocationOptions = OFDMAAllocationRecoveryOptions(
        entryThresholdDB: 6,
        exitThresholdDB: 3,
        smoothingWidth: 3,
        minimumAllocationWidth: 2,
        mergeGapSubcarriers: 1
    )
}

/// Serial sensing state for one receiver pane. Runs off the main actor; the pane owns the reference trace.
actor ReceiverSensingMonitor: SensingMonitor {
    private struct SpectrumGrid: Equatable {
        let centerFrequency: Double
        let sampleRate: Double
        let binCount: Int
    }

    private let energyDetector = EnergyDetector(configuration: SensingDefaults.energyConfiguration)
    private let interferenceDetector = InterferenceDetector(configuration: SensingDefaults.interferenceConfiguration)
    private let signalStatisticsAnalyzer = SignalStatisticsAnalyzer()
    private var occupancyAnalyzer: ChannelOccupancyAnalyzer?
    private var occupancyGrid: SpectrumGrid?
    private var occupancyThresholdDBFS: Double?
    private var allocationSensing: AllocationSensingSnapshot?
    private var allocationGrid: SpectrumGrid?
    private var allocationElapsedSeconds: Double = 0

    /// Clears energy attack/hang state between receive sessions; occupancy and allocation plans rebuild on demand.
    func reset() {
        energyDetector.reset()
        signalStatisticsAnalyzer.reset()
        allocationSensing = nil
        allocationGrid = nil
        allocationElapsedSeconds = 0
    }

    func process(_ slice: SpectrumSlice, reference: SpectrumSlice?, elapsedSeconds: Double) -> any SensingResult {
        let energy = energyDetector.process(slice, elapsedSeconds: elapsedSeconds)
        let interference = interferenceDetector.process(slice, reference: reference)
        let noiseFloor = Double(slice.noiseFloorDBFS)
        let validSpectrum = energy.powerDBFS.isFinite && noiseFloor.isFinite
        let energyThresholdDBFS = validSpectrum
            ? max(
                SensingDefaults.energyConfiguration.absoluteThresholdDBFS,
                noiseFloor + SensingDefaults.energyConfiguration.relativeThresholdDB
            )
            : nil
        let occupancy = processOccupancy(for: slice, noiseFloor: noiseFloor, validSpectrum: validSpectrum)
        let allocation = processAllocations(for: slice, elapsedSeconds: elapsedSeconds, validSpectrum: validSpectrum)
        let signalStatistics = signalStatisticsAnalyzer.process(slice)

        return SensingSnapshot(
            energy: energy,
            energyThresholdDBFS: energyThresholdDBFS,
            energyFloorDBFS: SensingDefaults.energyConfiguration.absoluteThresholdDBFS,
            energyFloorMarginDB: SensingDefaults.energyConfiguration.relativeThresholdDB,
            interference: interference,
            referenceComparison: referenceComparison(for: interference, hasReference: reference != nil),
            occupancy: occupancy,
            occupancyThresholdDBFS: occupancy?.isValid == true ? occupancyThresholdDBFS : nil,
            channelWidthHz: SensingDefaults.channelWidthHz,
            allocation: allocation,
            signalStatistics: signalStatistics
        )
    }

    private func referenceComparison(for report: InterferenceReport, hasReference: Bool) -> ReferenceComparison {
        guard hasReference else { return .none }
        // Overload returns before the detector consults the reference; report that instead of calling it a mismatch.
        if report.kind == .overload { return .bypassedByOverload }
        return report.referenceApplied ? .applied : .gridMismatch
    }

    private func processOccupancy(
        for slice: SpectrumSlice,
        noiseFloor: Double,
        validSpectrum: Bool
    ) -> ChannelOccupancyReport? {
        guard validSpectrum,
              slice.startFrequency.isFinite,
              slice.endFrequency.isFinite else { return nil }
        // Same noise-floor-relative idea as the energy detector, so an uncalibrated noise floor does not mark every channel occupied.
        let thresholdDBFS = max(
            SensingDefaults.occupancyAbsoluteThresholdDBFS,
            noiseFloor + SensingDefaults.occupancyNoiseFloorMarginDB
        )
        let grid = SpectrumGrid(
            centerFrequency: slice.centerFrequency,
            sampleRate: slice.sampleRate,
            binCount: slice.binsDBFS.count
        )
        let thresholdChanged = occupancyThresholdDBFS.map {
            abs($0 - thresholdDBFS) >= SensingDefaults.occupancyThresholdRebuildDB
        } ?? true
        if occupancyAnalyzer == nil || occupancyGrid != grid || thresholdChanged {
            occupancyAnalyzer = ChannelOccupancyAnalyzer(configuration: ChannelOccupancyConfiguration(
                startFrequencyHz: slice.startFrequency,
                endFrequencyHz: slice.endFrequency,
                channelWidthHz: SensingDefaults.channelWidthHz,
                thresholdDBFS: thresholdDBFS
            ))
            occupancyGrid = grid
            occupancyThresholdDBFS = thresholdDBFS
        }
        return occupancyAnalyzer?.process(slice)
    }

    private func processAllocations(
        for slice: SpectrumSlice,
        elapsedSeconds: Double,
        validSpectrum: Bool
    ) -> AllocationSensingSnapshot {
        guard validSpectrum else {
            allocationSensing = .unavailable
            allocationGrid = nil
            allocationElapsedSeconds = 0
            return .unavailable
        }
        let grid = SpectrumGrid(
            centerFrequency: slice.centerFrequency,
            sampleRate: slice.sampleRate,
            binCount: slice.binsDBFS.count
        )
        let gridChanged = allocationGrid != grid
        let interval = SensingDefaults.allocationUpdateIntervalSeconds
        let due = gridChanged
            || allocationSensing == nil
            || allocationElapsedSeconds + elapsedSeconds >= interval
        guard due else {
            allocationElapsedSeconds += elapsedSeconds
            return allocationSensing ?? .unavailable
        }
        allocationElapsedSeconds = 0
        allocationGrid = grid
        let result = recoverAllocations(from: slice)
        allocationSensing = result
        return result
    }

    private func recoverAllocations(from slice: SpectrumSlice) -> AllocationSensingSnapshot {
        guard let proxy = Self.frequencyDomainProxy(from: slice) else { return .unavailable }
        let recovered: [RecoveredOFDMAAllocation]
        do {
            recovered = try OFDMAAllocationRecovery.recover(
                frequencyDomain: proxy.frequencyDomain,
                grid: proxy.grid,
                options: SensingDefaults.allocationOptions
            )
        } catch {
            return .unavailable
        }
        let spacing = proxy.configuration.subcarrierSpacingHz
        // Weak clusters are mostly noise or leakage skirts; require a clear SNR margin before showing them.
        let significant = recovered.filter {
            $0.snrDB.isFinite && $0.snrDB >= SensingDefaults.minimumAllocationSNRDB
        }
        let displayed = significant.prefix(SensingDefaults.maximumDisplayedAllocations).map {
            summarize($0, centerFrequencyHz: slice.centerFrequency, subcarrierSpacingHz: spacing)
        }
        return AllocationSensingSnapshot(
            symbolAvailable: true,
            allocations: Array(displayed),
            totalAllocationCount: significant.count,
            fftSize: slice.binsDBFS.count,
            subcarrierSpacingHz: spacing,
            noiseFloorDBFS: significant.first.flatMap { powerDBFS($0.noiseFloorPower) }
        )
    }

    private func summarize(
        _ allocation: RecoveredOFDMAAllocation,
        centerFrequencyHz: Double,
        subcarrierSpacingHz: Double
    ) -> RecoveredAllocationSummary {
        // Subcarrier k is centered at centerFrequency + k * spacing; the range covers whole bins.
        let lowerFrequencyHz = centerFrequencyHz + (Double(allocation.carrierRange.lowerBound) - 0.5) * subcarrierSpacingHz
        let upperFrequencyHz = centerFrequencyHz + (Double(allocation.carrierRange.upperBound) + 0.5) * subcarrierSpacingHz
        return RecoveredAllocationSummary(
            id: allocation.id,
            carrierRange: allocation.carrierRange,
            lowerFrequencyHz: lowerFrequencyHz,
            upperFrequencyHz: upperFrequencyHz,
            subcarrierCount: allocation.subcarriers.count,
            modulation: allocation.modulation,
            confidence: allocationConfidence(for: allocation, carrierCount: allocation.subcarriers.count),
            averagePowerDBFS: powerDBFS(allocation.averagePower) ?? -.infinity,
            snrDB: allocation.snrDB
        )
    }

    private func allocationConfidence(for allocation: RecoveredOFDMAAllocation, carrierCount: Int) -> Double {
        // Mirrors the power-derived factors of the core confidence formula.
        let carrierConfidence = min(1, Double(carrierCount) / 8)
        let occupancyConfidence = allocation.snrDB.isFinite ? min(1, max(0, allocation.snrDB / 6)) : 0
        return max(0, min(1, carrierConfidence * occupancyConfidence))
    }

    private func powerDBFS(_ power: Double) -> Double? {
        guard power.isFinite, power > 0 else { return nil }
        return 10 * log10(power)
    }

    /// Builds the frequency-domain input for allocation recovery from the display
    /// spectrum. The live receiver exposes a power spectrum rather than a
    /// synchronized complex OFDM symbol, so this is a magnitude-only proxy:
    /// carrier ranges, power and SNR come from measured bin power, while the
    /// modulation estimate is only the core heuristic applied to that proxy.
    /// Returns nil (skipping all recovery work) when no valid symbol can be formed.
    private static func frequencyDomainProxy(
        from slice: SpectrumSlice
    ) -> (frequencyDomain: [Float], grid: OFDMGrid, configuration: OFDMConfiguration)? {
        let binCount = slice.binsDBFS.count
        guard binCount >= 64,
              binCount <= 65_536,
              binCount & (binCount - 1) == 0,
              slice.sampleRate.isFinite,
              slice.sampleRate > 0,
              slice.centerFrequency.isFinite,
              slice.binsDBFS.allSatisfy({ $0.isFinite }) else { return nil }
        let configuration = OFDMConfiguration(
            fftSize: binCount,
            cyclicPrefixLength: 0,
            sampleRateHz: slice.sampleRate
        )
        let half = binCount / 2
        let grid = OFDMGrid(
            configuration: configuration,
            pilotSubcarriers: [0],
            dataSubcarriers: Array((-half)..<half).filter { $0 != 0 }
        )
        var frequencyDomain = [Float](repeating: 0, count: binCount * 2)
        for index in 0..<binCount {
            // Spectrum bins are FFT-shifted; the recovery API expects unshifted FFT order.
            let bin = (index + half) % binCount
            let amplitude = pow(10.0, Double(slice.binsDBFS[index]) / 20.0)
            guard amplitude.isFinite, amplitude <= Double(Float.greatestFiniteMagnitude) else { return nil }
            frequencyDomain[bin * 2] = Float(amplitude)
        }
        return (frequencyDomain, grid, configuration)
    }
}
