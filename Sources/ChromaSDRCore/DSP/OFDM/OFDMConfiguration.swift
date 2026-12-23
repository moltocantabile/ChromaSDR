import Foundation

public enum OFDMError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidConfiguration(String)
    case invalidGrid(String)
    case invalidInput(String)
    case unusablePilots(String)

    public var description: String {
        switch self {
        case let .invalidConfiguration(message):
            return "Invalid OFDM configuration: \(message)"
        case let .invalidGrid(message):
            return "Invalid OFDM grid: \(message)"
        case let .invalidInput(message):
            return "Invalid OFDM input: \(message)"
        case let .unusablePilots(message):
            return "Unusable OFDM pilots: \(message)"
        }
    }
}

/// Physical OFDM parameters. Subcarriers use signed FFT-bin indexes.
public struct OFDMConfiguration: Sendable, Equatable {
    public let fftSize: Int
    public let cyclicPrefixLength: Int
    public let sampleRateHz: Double

    public init(
        fftSize: Int = 64,
        cyclicPrefixLength: Int = 16,
        sampleRateHz: Double = 20_000_000
    ) {
        self.fftSize = fftSize
        self.cyclicPrefixLength = cyclicPrefixLength
        self.sampleRateHz = sampleRateHz
    }

    public var subcarrierSpacingHz: Double {
        fftSize > 0 ? sampleRateHz / Double(fftSize) : .nan
    }

    public var symbolSampleCount: Int {
        fftSize + cyclicPrefixLength
    }

    public var usefulSymbolDurationSeconds: Double {
        fftSize > 0 ? Double(fftSize) / sampleRateHz : .nan
    }

    public func isValidSubcarrier(_ subcarrier: Int) -> Bool {
        subcarrier >= -(fftSize / 2) && subcarrier < fftSize / 2
    }

    public func validate() throws {
        guard fftSize >= 2, fftSize <= 65_536, fftSize & (fftSize - 1) == 0 else {
            throw OFDMError.invalidConfiguration("FFT size must be a power of two from 2 through 65,536")
        }
        guard cyclicPrefixLength >= 0, cyclicPrefixLength < fftSize else {
            throw OFDMError.invalidConfiguration("cyclic prefix must be from zero through FFT size minus one")
        }
        guard sampleRateHz.isFinite, sampleRateHz > 0 else {
            throw OFDMError.invalidConfiguration("sample rate must be finite and positive")
        }
        guard subcarrierSpacingHz.isFinite, subcarrierSpacingHz > 0 else {
            throw OFDMError.invalidConfiguration("subcarrier spacing must be finite and positive")
        }
    }
}

/// Carrier roles for one OFDM grid. Pilot values are supplied separately per symbol.
public struct OFDMGrid: Sendable, Equatable {
    public let configuration: OFDMConfiguration
    public let pilotSubcarriers: [Int]
    public let dataSubcarriers: [Int]

    public init(
        configuration: OFDMConfiguration,
        pilotSubcarriers: [Int],
        dataSubcarriers: [Int]
    ) {
        self.configuration = configuration
        self.pilotSubcarriers = pilotSubcarriers
        self.dataSubcarriers = dataSubcarriers
    }

    public var subcarrierSpacingHz: Double {
        configuration.subcarrierSpacingHz
    }

    public func fftBin(for subcarrier: Int) -> Int? {
        guard configuration.isValidSubcarrier(subcarrier) else { return nil }
        return subcarrier < 0 ? subcarrier + configuration.fftSize : subcarrier
    }

    public func frequencyHz(for subcarrier: Int) -> Double? {
        guard configuration.isValidSubcarrier(subcarrier) else { return nil }
        return Double(subcarrier) * subcarrierSpacingHz
    }

    public func validate() throws {
        try configuration.validate()
        guard !pilotSubcarriers.isEmpty else {
            throw OFDMError.invalidGrid("at least one pilot subcarrier is required")
        }
        guard !dataSubcarriers.isEmpty else {
            throw OFDMError.invalidGrid("at least one data subcarrier is required")
        }

        let allSubcarriers = pilotSubcarriers + dataSubcarriers
        guard Set(allSubcarriers).count == allSubcarriers.count else {
            throw OFDMError.invalidGrid("pilot and data subcarriers must be unique and disjoint")
        }
        for subcarrier in allSubcarriers where !configuration.isValidSubcarrier(subcarrier) {
            throw OFDMError.invalidGrid("subcarrier \(subcarrier) is outside the FFT grid")
        }
    }
}
