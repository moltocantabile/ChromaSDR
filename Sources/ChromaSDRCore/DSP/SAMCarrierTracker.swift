import Foundation

/// Session-local complex PLL used to remove a residual AM carrier's phase and frequency error.
package final class SAMCarrierTracker {
    private static let loopBandwidthHz = 10.0
    private static let damping = 0.707
    private static let powerBandwidthHz = 5.0
    private static let minimumCarrierAmplitude = 1e-4
    private static let minimumCarrierPowerRatio = 0.04
    private static let maximumPhaseError = 0.75
    private static let lockSeconds = 0.01
    private static let unlockSeconds = 0.02

    private var sampleRate: Double?
    private var phaseGain = 0.0
    private var frequencyGain = 0.0
    private var carrierGain = 0.0
    private var powerGain = 0.0
    private var lockThreshold = 1
    private var unlockThreshold = 1

    private var phase = 0.0
    private var frequency = 0.0
    private var carrierI = 0.0
    private var carrierQ = 0.0
    private var signalPower = 0.0
    private var goodSamples = 0
    private var badSamples = 0
    private var locked = false

    package init() {}

    package func reset() {
        sampleRate = nil
        phaseGain = 0
        frequencyGain = 0
        carrierGain = 0
        powerGain = 0
        lockThreshold = 1
        unlockThreshold = 1
        clearLoop()
    }

    /// Returns the carrier-corrected real component and whether coherent detection is reliable.
    package func process(real: Float, imaginary: Float, sampleRate: Double) -> (real: Float, locked: Bool) {
        guard real.isFinite, imaginary.isFinite, sampleRate.isFinite, sampleRate > 0 else {
            reset()
            return (0, false)
        }
        if self.sampleRate != sampleRate {
            configure(sampleRate: sampleRate)
        }

        let cosine = cos(phase)
        let sine = sin(phase)
        let rotatedI = Double(real) * cosine + Double(imaginary) * sine
        let rotatedQ = Double(imaginary) * cosine - Double(real) * sine

        carrierI += carrierGain * (rotatedI - carrierI)
        carrierQ += carrierGain * (rotatedQ - carrierQ)
        signalPower += powerGain * (Double(real) * Double(real) + Double(imaginary) * Double(imaginary) - signalPower)

        let carrierAmplitude = hypot(carrierI, carrierQ)
        // AM changes amplitude, not phase, so the current rotated sample is the phase detector.
        let phaseError = atan2(rotatedQ, rotatedI)
        let carrierPowerRatio = carrierAmplitude * carrierAmplitude / max(signalPower, 1e-20)
        let good = carrierAmplitude > Self.minimumCarrierAmplitude
            && carrierPowerRatio > Self.minimumCarrierPowerRatio
            && abs(phaseError) < Self.maximumPhaseError

        if good {
            goodSamples = min(goodSamples + 1, lockThreshold)
            badSamples = 0
        } else {
            goodSamples = 0
            badSamples = min(badSamples + 1, unlockThreshold)
        }
        if !locked && goodSamples >= lockThreshold {
            locked = true
            badSamples = 0
        } else if badSamples >= unlockThreshold {
            if locked {
                locked = false
                clearLoop()
            }
            badSamples = 0
        }

        frequency += frequencyGain * phaseError
        phase += frequency + phaseGain * phaseError
        if phase > Double.pi {
            phase -= 2 * Double.pi
        } else if phase < -Double.pi {
            phase += 2 * Double.pi
        }
        return (Float(rotatedI), locked)
    }

    private func configure(sampleRate: Double) {
        self.sampleRate = sampleRate
        let bandwidthRadians = 2 * Double.pi * Self.loopBandwidthHz / sampleRate
        phaseGain = 2 * Self.damping * bandwidthRadians
        frequencyGain = bandwidthRadians * bandwidthRadians
        carrierGain = 1 - exp(-bandwidthRadians)
        powerGain = 1 - exp(-2 * Double.pi * Self.powerBandwidthHz / sampleRate)
        lockThreshold = max(1, Int((Self.lockSeconds * sampleRate).rounded()))
        unlockThreshold = max(1, Int((Self.unlockSeconds * sampleRate).rounded()))
        clearLoop()
    }

    private func clearLoop() {
        phase = 0
        frequency = 0
        carrierI = 0
        carrierQ = 0
        signalPower = 0
        goodSamples = 0
        badSamples = 0
        locked = false
    }
}
