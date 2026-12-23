import Foundation

/// User-selectable I/Q impairment correction. The default configuration is an
/// exact passthrough so receivers only pay for correction when it is enabled.
public struct IQCorrectionConfiguration: Sendable, Hashable, Codable {
    public var swapIQ: Bool
    public var invertSpectrum: Bool
    /// Gain applied to Q relative to I. Positive values boost Q; zero dB is unity.
    public var amplitudeBalanceDB: Double
    /// Positive values remove phase lead from Q. Valid range is (-90, 90) degrees.
    public var phaseDegrees: Double
    public var removeDC: Bool

    public init(
        swapIQ: Bool = false,
        invertSpectrum: Bool = false,
        amplitudeBalanceDB: Double = 0,
        phaseDegrees: Double = 0,
        removeDC: Bool = false
    ) {
        self.swapIQ = swapIQ
        self.invertSpectrum = invertSpectrum
        self.amplitudeBalanceDB = amplitudeBalanceDB
        self.phaseDegrees = phaseDegrees
        self.removeDC = removeDC
    }

    public var isIdentity: Bool {
        !swapIQ && !invertSpectrum && amplitudeBalanceDB == 0
            && phaseDegrees.truncatingRemainder(dividingBy: 360) == 0 && !removeDC
    }

    public func validated() throws -> IQCorrectionConfiguration {
        guard amplitudeBalanceDB.isFinite, phaseDegrees.isFinite else {
            throw SDRError.invalidConfiguration("I/Q balance and phase must be finite.")
        }
        let normalizedPhase = phaseDegrees.truncatingRemainder(dividingBy: 360)
        guard abs(normalizedPhase) < 90 else {
            throw SDRError.invalidConfiguration("I/Q phase correction must be between -90 and 90 degrees, exclusive.")
        }
        let linearGain = pow(10, amplitudeBalanceDB / 20)
        guard linearGain.isFinite, linearGain > 0 else {
            throw SDRError.invalidConfiguration("I/Q amplitude balance is outside the supported gain range.")
        }
        let qGain = Float(linearGain)
        guard qGain.isFinite, qGain > 0 else {
            throw SDRError.invalidConfiguration("I/Q amplitude balance is outside the supported gain range.")
        }
        return self
    }
}

public struct IQProcessingRoute: Sendable, Equatable {
    public let raw: IQBuffer
    public let corrected: IQBuffer
}

/// Stateful I/Q correction for one serial receiver DSP path. Instances are not
/// Sendable; create one per receiver and invoke it from that receiver's queue.
public final class IQCorrector {
    private static let dcCutoffHz = 20.0

    public private(set) var configuration: IQCorrectionConfiguration

    private var previousSampleRate: Double?
    private var previousCenterFrequency: Double?
    private var nextSampleIndex: UInt64?
    private var dcPreviousI: Float = 0
    private var dcPreviousQ: Float = 0
    private var dcOutputI: Float = 0
    private var dcOutputQ: Float = 0

    public init(configuration: IQCorrectionConfiguration = .init()) throws {
        self.configuration = try configuration.validated()
    }

    public func update(configuration: IQCorrectionConfiguration) throws {
        let validated = try configuration.validated()
        guard validated != self.configuration else { return }
        self.configuration = validated
        reset()
    }

    /// Clears filter history and stream tracking.
    public func reset() {
        previousSampleRate = nil
        previousCenterFrequency = nil
        nextSampleIndex = nil
        resetDCState()
    }

    /// Applies orientation, balance, phase, and DC correction in that order.
    /// Output retains the input's sample index and discontinuity metadata.
    public func process(_ buffer: IQBuffer) throws -> IQBuffer {
        try validate(buffer)
        guard buffer.count > 0 else {
            if buffer.discontinuity { resetDCState() }
            return buffer
        }

        if needsReset(for: buffer) { resetDCState() }
        previousSampleRate = buffer.sampleRate
        previousCenterFrequency = buffer.centerFrequency
        nextSampleIndex = buffer.firstSampleIndex.map { $0 &+ UInt64(buffer.count) }

        let correction = configuration
        guard !correction.isIdentity else { return buffer }

        var samples = buffer.samples
        let qGain = Float(pow(10, correction.amplitudeBalanceDB / 20))
        let phaseDegrees = correction.phaseDegrees.truncatingRemainder(dividingBy: 360)
        let phaseRadians = phaseDegrees * Double.pi / 180
        let phaseCosine = Float(cos(phaseRadians))
        let phaseSine = Float(sin(phaseRadians))
        let dcFeedback = correction.removeDC
            ? Float(exp(-2 * Double.pi * Self.dcCutoffHz / buffer.sampleRate)) : 0

        var offset = 0
        while offset < samples.count {
            var i = samples[offset]
            var q = samples[offset + 1]
            if correction.swapIQ {
                let previousI = i
                i = q
                q = previousI
            }
            if correction.invertSpectrum { q = -q }
            q *= qGain
            if phaseDegrees != 0 {
                q = (q - i * phaseSine) / phaseCosine
            }
            if correction.removeDC {
                let blockedI = i - dcPreviousI + dcFeedback * dcOutputI
                let blockedQ = q - dcPreviousQ + dcFeedback * dcOutputQ
                dcPreviousI = i
                dcPreviousQ = q
                dcOutputI = blockedI
                dcOutputQ = blockedQ
                i = blockedI
                q = blockedQ
            }
            samples[offset] = i
            samples[offset + 1] = q
            offset += 2
        }

        return IQBuffer(
            samples: samples,
            sampleRate: buffer.sampleRate,
            centerFrequency: buffer.centerFrequency,
            firstSampleIndex: buffer.firstSampleIndex,
            discontinuity: buffer.discontinuity
        )
    }

    /// Returns both streams explicitly so callers can keep raw capture upstream of correction.
    public func processPreservingRaw(_ buffer: IQBuffer) throws -> IQProcessingRoute {
        IQProcessingRoute(raw: buffer, corrected: try process(buffer))
    }

    private func validate(_ buffer: IQBuffer) throws {
        guard buffer.samples.count.isMultiple(of: 2),
              buffer.sampleRate.isFinite, buffer.sampleRate > 0,
              buffer.centerFrequency.isFinite else {
            throw SDRError.invalidConfiguration("I/Q correction requires paired samples and finite stream metadata.")
        }
        for sample in buffer.samples where !sample.isFinite {
            throw SDRError.invalidConfiguration("I/Q correction requires finite samples.")
        }
    }

    private func needsReset(for buffer: IQBuffer) -> Bool {
        if buffer.discontinuity { return true }
        if let previousSampleRate, previousSampleRate != buffer.sampleRate { return true }
        if let previousCenterFrequency, previousCenterFrequency != buffer.centerFrequency { return true }
        if let first = buffer.firstSampleIndex, let expected = nextSampleIndex, first != expected {
            return true
        }
        if buffer.firstSampleIndex == nil, nextSampleIndex != nil { return true }
        return false
    }

    private func resetDCState() {
        dcPreviousI = 0
        dcPreviousQ = 0
        dcOutputI = 0
        dcOutputQ = 0
    }
}
