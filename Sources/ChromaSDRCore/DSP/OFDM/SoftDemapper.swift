import Foundation

public enum OFDMModulation: String, CaseIterable, Sendable {
    case bpsk
    case qpsk
    case qam16
    case qam64

    public var bitsPerSubcarrier: Int {
        switch self {
        case .bpsk: 1
        case .qpsk: 2
        case .qam16: 4
        case .qam64: 6
        }
    }

    fileprivate var bitsPerAxis: Int {
        switch self {
        case .bpsk, .qpsk: 1
        case .qam16: 2
        case .qam64: 3
        }
    }

    fileprivate var axisLevels: [Float] {
        switch self {
        case .bpsk:
            return [-1, 1]
        case .qpsk:
            let scale = Float(1 / sqrt(2.0))
            return [-scale, scale]
        case .qam16:
            let scale = Float(1 / sqrt(10.0))
            return [-3 * scale, -scale, scale, 3 * scale]
        case .qam64:
            let scale = Float(1 / sqrt(42.0))
            return [
                -7 * scale, -5 * scale, -3 * scale, -scale,
                scale, 3 * scale, 5 * scale, 7 * scale,
            ]
        }
    }

    fileprivate var axisGrayCodes: [Int] {
        switch self {
        case .bpsk, .qpsk:
            return [0, 1]
        case .qam16:
            return [0, 1, 3, 2]
        case .qam64:
            return [0, 1, 3, 2, 6, 7, 5, 4]
        }
    }
}

public struct OFDMCarrierSoftBits: Sendable, Equatable {
    public let subcarrier: Int
    public let logLikelihoodRatios: [Float]
    public let noiseVariance: Float
    public let snrDB: Float
    public let evmPercent: Float
}

public struct OFDMDemappingResult: Sendable, Equatable {
    public let logLikelihoodRatios: [Float]
    public let carriers: [OFDMCarrierSoftBits]
}

/// Max-log Gray demapper. LLRs are positive for bit zero; bits are emitted
/// most-significant first on I, then Q. Noise variance is complex noise power.
public struct OFDMSoftDemapper: Sendable {
    public let grid: OFDMGrid

    public init(grid: OFDMGrid) throws {
        try grid.validate()
        self.grid = grid
    }

    public func demap(
        equalized: [Float],
        modulation: OFDMModulation,
        noiseVariance: Float
    ) throws -> OFDMDemappingResult {
        let softBits = try likelihoods(equalized: equalized, modulation: modulation, noiseVariance: noiseVariance)
        let levels = modulation.axisLevels
        let width = modulation.bitsPerSubcarrier
        var carriers: [OFDMCarrierSoftBits] = []
        carriers.reserveCapacity(grid.dataSubcarriers.count)

        for (index, subcarrier) in grid.dataSubcarriers.enumerated() {
            let bin = subcarrier < 0
                ? subcarrier + grid.configuration.fftSize : subcarrier
            let real = equalized[bin * 2]
            let imaginary = equalized[bin * 2 + 1]
            let llrs = Array(softBits[(index * width)..<((index + 1) * width)])
            let nearestReal = nearestLevel(to: real, levels: levels)
            let nearestImaginary: Float = modulation == .bpsk
                ? 0 : nearestLevel(to: imaginary, levels: levels)
            let signalPower = Double(real) * Double(real) + Double(imaginary) * Double(imaginary)
            let realError = Double(real - nearestReal)
            let imaginaryError = Double(imaginary - nearestImaginary)
            let errorPower = realError * realError + imaginaryError * imaginaryError
            let snrDB = signalPower > 0
                ? Float(10 * log10(signalPower / Double(noiseVariance))) : -.infinity
            let evmPercent = signalPower > 0
                ? Float(100 * sqrt(errorPower / signalPower))
                : (errorPower > 0 ? .infinity : 0)
            carriers.append(OFDMCarrierSoftBits(
                subcarrier: subcarrier,
                logLikelihoodRatios: llrs,
                noiseVariance: noiseVariance,
                snrDB: snrDB,
                evmPercent: evmPercent
            ))
        }
        return OFDMDemappingResult(logLikelihoodRatios: softBits, carriers: carriers)
    }

    // The streaming frame decoder only needs LLRs. Keep diagnostics and
    // per-carrier arrays out of that path.
    func likelihoods(
        equalized: [Float],
        modulation: OFDMModulation,
        noiseVariance: Float
    ) throws -> [Float] {
        guard equalized.count == grid.configuration.fftSize * 2 else {
            throw OFDMError.invalidInput("equalized input must contain exactly \(grid.configuration.fftSize) complex bins")
        }
        for value in equalized where !value.isFinite {
            throw OFDMError.invalidInput("equalized input must be finite")
        }
        guard noiseVariance.isFinite, noiseVariance > 0 else {
            throw OFDMError.invalidInput("noise variance must be finite and positive")
        }

        let levels = modulation.axisLevels
        let grayCodes = modulation.axisGrayCodes
        var softBits: [Float] = []
        softBits.reserveCapacity(grid.dataSubcarriers.count * modulation.bitsPerSubcarrier)
        let axisCount = modulation == .bpsk ? 1 : 2
        let bits = modulation.bitsPerAxis
        let limit = Double(Float.greatestFiniteMagnitude)
        for subcarrier in grid.dataSubcarriers {
            let bin = subcarrier < 0 ? subcarrier + grid.configuration.fftSize : subcarrier
            for axis in 0..<axisCount {
                let value = Double(equalized[2 * bin + axis])
                if bits == 1 {
                    let llr = 4 * Double(levels[0]) * value / Double(noiseVariance)
                    softBits.append(Float(min(limit, max(-limit, llr))))
                    continue
                }
                for bitIndex in 0..<bits {
                    let mask = 1 << (bits - 1 - bitIndex)
                    var bestZero = -Double.infinity
                    var bestOne = -Double.infinity
                    for j in levels.indices {
                        let level = Double(levels[j])
                        // The common -value² term cancels in the difference.
                        let score = level * (2 * value - level)
                        if grayCodes[j] & mask == 0 {
                            bestZero = max(bestZero, score)
                        } else {
                            bestOne = max(bestOne, score)
                        }
                    }
                    let llr = (bestZero - bestOne) / Double(noiseVariance)
                    softBits.append(Float(min(limit, max(-limit, llr))))
                }
            }
        }
        return softBits
    }

    private func nearestLevel(to value: Float, levels: [Float]) -> Float {
        levels.min { abs(Double($0) - Double(value)) < abs(Double($1) - Double(value)) } ?? levels[0]
    }
}
