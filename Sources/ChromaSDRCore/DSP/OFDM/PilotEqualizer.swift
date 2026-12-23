import Foundation

public struct OFDMChannelEstimate: Sendable, Equatable {
    public let fftSize: Int
    public let values: [Float]
    public let validPilotCount: Int
}

public struct OFDMEqualizedSymbol: Sendable, Equatable {
    public let values: [Float]
    public let commonPhaseRadians: Float
    public let validPilotCount: Int
}

/// Estimates a full-grid channel from known pilots, then equalizes with a stored
/// estimate and removes phase noise measured on the current symbol's pilots.
public struct OFDMPilotEqualizer: Sendable {
    public let grid: OFDMGrid

    public init(grid: OFDMGrid) throws {
        try grid.validate()
        self.grid = grid
    }

    public func estimateChannel(
        received: [Float],
        pilotSymbols: [Float]
    ) throws -> OFDMChannelEstimate {
        try validateFrequencyInput(received)
        try validatePilotSymbols(pilotSymbols)

        var estimates: [(subcarrier: Int, real: Double, imaginary: Double)] = []
        estimates.reserveCapacity(grid.pilotSubcarriers.count)
        var receivedPilotPower: Double = 0

        for (pilotIndex, subcarrier) in grid.pilotSubcarriers.enumerated() {
            let pilotReal = Double(pilotSymbols[pilotIndex * 2])
            let pilotImaginary = Double(pilotSymbols[pilotIndex * 2 + 1])
            let pilotPower = pilotReal * pilotReal + pilotImaginary * pilotImaginary
            guard pilotPower > 0 else { continue }

            let receivedReal = Double(received[fftBin(subcarrier) * 2])
            let receivedImaginary = Double(received[fftBin(subcarrier) * 2 + 1])
            receivedPilotPower += receivedReal * receivedReal
                + receivedImaginary * receivedImaginary
            let channelReal = (receivedReal * pilotReal + receivedImaginary * pilotImaginary) / pilotPower
            let channelImaginary = (receivedImaginary * pilotReal - receivedReal * pilotImaginary) / pilotPower
            guard channelReal.isFinite, channelImaginary.isFinite else {
                throw OFDMError.unusablePilots("pilot division produced a non-finite channel estimate")
            }
            estimates.append((
                subcarrier: subcarrier,
                real: channelReal,
                imaginary: channelImaginary
            ))
        }

        guard !estimates.isEmpty else {
            throw OFDMError.unusablePilots("all known pilot symbols are zero")
        }
        guard receivedPilotPower > 0 else {
            throw OFDMError.unusablePilots("all received pilot symbols are zero")
        }
        estimates.sort { $0.subcarrier < $1.subcarrier }

        var channel = [Float](repeating: 0, count: grid.configuration.fftSize * 2)
        // Visit signed bins in frequency order so each pilot interval is
        // located once, even on wide grids with thousands of pilots.
        let half = grid.configuration.fftSize / 2
        var upper = 0
        for k in -half..<half {
            while upper + 1 < estimates.count && k > estimates[upper].subcarrier { upper += 1 }
            let right = estimates[upper]
            let left = estimates[max(0, upper - 1)]
            let span = right.subcarrier - left.subcarrier
            let fraction = span > 0 ? min(1, Double(k - left.subcarrier) / Double(span)) : 0
            let i = fftBin(k) * 2
            channel[i] = Float(left.real + fraction * (right.real - left.real))
            channel[i + 1] = Float(left.imaginary + fraction * (right.imaginary - left.imaginary))
        }
        guard channel.allSatisfy({ $0.isFinite }) else {
            throw OFDMError.unusablePilots("interpolated channel estimate is non-finite")
        }
        return OFDMChannelEstimate(
            fftSize: grid.configuration.fftSize,
            values: channel,
            validPilotCount: estimates.count
        )
    }

    public func equalize(
        received: [Float],
        channel: OFDMChannelEstimate,
        pilotSymbols: [Float],
        regularization: Float = 1e-6
    ) throws -> OFDMEqualizedSymbol {
        try validateFrequencyInput(received)
        try validatePilotSymbols(pilotSymbols)
        guard regularization.isFinite, regularization >= 0 else {
            throw OFDMError.invalidInput("regularization must be finite and nonnegative")
        }
        guard channel.fftSize == grid.configuration.fftSize,
              channel.values.count == grid.configuration.fftSize * 2,
              channel.validPilotCount > 0,
              channel.values.allSatisfy({ $0.isFinite }) else {
            throw OFDMError.invalidInput("channel estimate does not match this grid")
        }

        let lambda = Double(regularization)
        var equalized = [Float](repeating: 0, count: grid.configuration.fftSize * 2)
        for bin in 0..<grid.configuration.fftSize {
            let receivedReal = Double(received[bin * 2])
            let receivedImaginary = Double(received[bin * 2 + 1])
            let channelReal = Double(channel.values[bin * 2])
            let channelImaginary = Double(channel.values[bin * 2 + 1])
            let denominator = channelReal * channelReal
                + channelImaginary * channelImaginary + lambda
            if denominator > 0 {
                equalized[bin * 2] = Float(
                    (receivedReal * channelReal + receivedImaginary * channelImaginary) / denominator
                )
                equalized[bin * 2 + 1] = Float(
                    (receivedImaginary * channelReal - receivedReal * channelImaginary) / denominator
                )
            }
        }

        var phaseReal = 0.0
        var phaseImaginary = 0.0
        var validPilotCount = 0
        for (pilotIndex, subcarrier) in grid.pilotSubcarriers.enumerated() {
            let pilotReal = Double(pilotSymbols[pilotIndex * 2])
            let pilotImaginary = Double(pilotSymbols[pilotIndex * 2 + 1])
            guard pilotReal * pilotReal + pilotImaginary * pilotImaginary > 0 else { continue }
            let bin = fftBin(subcarrier)
            let valueReal = Double(equalized[bin * 2])
            let valueImaginary = Double(equalized[bin * 2 + 1])
            guard valueReal != 0 || valueImaginary != 0 else { continue }
            phaseReal += valueReal * pilotReal + valueImaginary * pilotImaginary
            phaseImaginary += valueImaginary * pilotReal - valueReal * pilotImaginary
            validPilotCount += 1
        }
        guard validPilotCount > 0, phaseReal != 0 || phaseImaginary != 0 else {
            throw OFDMError.unusablePilots("current pilots provide no phase reference")
        }
        let phase = atan2(phaseImaginary, phaseReal)
        let phaseCosine = cos(phase)
        let phaseSine = sin(phase)
        for bin in 0..<grid.configuration.fftSize {
            let real = Double(equalized[bin * 2])
            let imaginary = Double(equalized[bin * 2 + 1])
            equalized[bin * 2] = Float(real * phaseCosine + imaginary * phaseSine)
            equalized[bin * 2 + 1] = Float(imaginary * phaseCosine - real * phaseSine)
        }
        guard equalized.allSatisfy({ $0.isFinite }) else {
            throw OFDMError.unusablePilots("equalization produced non-finite samples")
        }
        return OFDMEqualizedSymbol(
            values: equalized,
            commonPhaseRadians: Float(phase),
            validPilotCount: validPilotCount
        )
    }

    private func fftBin(_ subcarrier: Int) -> Int {
        subcarrier < 0 ? subcarrier + grid.configuration.fftSize : subcarrier
    }

    private func validateFrequencyInput(_ values: [Float]) throws {
        guard values.count == grid.configuration.fftSize * 2 else {
            throw OFDMError.invalidInput("frequency-domain input must contain exactly \(grid.configuration.fftSize) complex bins")
        }
        for value in values where !value.isFinite {
            throw OFDMError.invalidInput("frequency-domain input must be finite")
        }
    }

    private func validatePilotSymbols(_ pilots: [Float]) throws {
        guard pilots.count == grid.pilotSubcarriers.count * 2 else {
            throw OFDMError.invalidInput("pilot values must match the grid's pilot count")
        }
        for pilot in pilots where !pilot.isFinite {
            throw OFDMError.invalidInput("pilot values must be finite")
        }
    }
}
