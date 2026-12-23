import Foundation

public struct EnergyDetectorConfiguration: Sendable, Equatable {
    public let absoluteThresholdDBFS: Double
    public let relativeThresholdDB: Double
    public let attackSeconds: Double
    public let hangSeconds: Double

    public init(
        absoluteThresholdDBFS: Double = -90,
        relativeThresholdDB: Double = 10,
        attackSeconds: Double = 0,
        hangSeconds: Double = 0
    ) {
        self.absoluteThresholdDBFS = absoluteThresholdDBFS
        self.relativeThresholdDB = relativeThresholdDB
        self.attackSeconds = attackSeconds
        self.hangSeconds = hangSeconds
    }

    public var isValid: Bool {
        absoluteThresholdDBFS.isFinite
            && relativeThresholdDB.isFinite
            && relativeThresholdDB >= 0
            && attackSeconds.isFinite
            && attackSeconds >= 0
            && hangSeconds.isFinite
            && hangSeconds >= 0
    }
}

public struct EnergyReport: Sendable, Equatable {
    public let powerDBFS: Double
    public let active: Bool
    public let aboveThreshold: Bool
    /// Hang time left after this slice; a sustained signal retains the full configured hang time.
    public let remainingHangSeconds: Double
}

/// Detects mean linear bin power above both an absolute and noise-floor-relative threshold.
public final class EnergyDetector {
    private let configuration: EnergyDetectorConfiguration
    private var attackElapsedSeconds: Double = 0
    private var hangRemainingSeconds: Double = 0
    private var active: Bool = false

    public init(configuration: EnergyDetectorConfiguration = .init()) {
        self.configuration = configuration
    }

    public func reset() {
        attackElapsedSeconds = 0
        hangRemainingSeconds = 0
        active = false
    }

    /// `elapsedSeconds` is the time represented by this slice. Invalid input clears detector state.
    public func process(_ slice: SpectrumSlice, elapsedSeconds: Double) -> EnergyReport {
        guard configuration.isValid,
              elapsedSeconds.isFinite,
              elapsedSeconds >= 0,
              let summary = sensingSpectrumSummary(slice) else {
            reset()
            return EnergyReport(
                powerDBFS: -.infinity,
                active: false,
                aboveThreshold: false,
                remainingHangSeconds: 0
            )
        }

        let thresholdDBFS = max(
            configuration.absoluteThresholdDBFS,
            summary.noiseFloorDBFS + configuration.relativeThresholdDB
        )
        let aboveThreshold = summary.meanPowerDBFS >= thresholdDBFS

        if aboveThreshold {
            attackElapsedSeconds = min(
                configuration.attackSeconds,
                attackElapsedSeconds + elapsedSeconds
            )
            active = active || attackElapsedSeconds >= configuration.attackSeconds
            hangRemainingSeconds = active ? configuration.hangSeconds : 0
        } else {
            attackElapsedSeconds = 0
            if active {
                hangRemainingSeconds = max(0, hangRemainingSeconds - elapsedSeconds)
                active = hangRemainingSeconds > 0
            } else {
                hangRemainingSeconds = 0
            }
        }

        return EnergyReport(
            powerDBFS: summary.meanPowerDBFS,
            active: active,
            aboveThreshold: aboveThreshold,
            remainingHangSeconds: hangRemainingSeconds
        )
    }
}
