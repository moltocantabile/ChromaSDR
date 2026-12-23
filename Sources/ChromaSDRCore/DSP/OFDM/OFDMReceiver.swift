import Foundation

public struct OFDMFFTSymbol: Sendable, Equatable {
    public let frame: OFDMSymbolFrame
    public let frequencyDomain: [Float]
}

/// Chunk-continuous cyclic-prefix removal and unwindowed FFT. Pilot estimation,
/// equalization, and demapping remain explicit per-symbol steps.
public final class OFDMReceiver {
    public let grid: OFDMGrid

    private var continuity = IQContinuity()
    private var lastCenter: Double?
    private let framer: OFDMCyclicPrefixFramer
    private let fft: OFDMFFT

    public init(grid: OFDMGrid) throws {
        try grid.validate()
        self.grid = grid
        self.framer = try OFDMCyclicPrefixFramer(configuration: grid.configuration)
        self.fft = try OFDMFFT(fftSize: grid.configuration.fftSize)
    }

    public func reset(discontinuity: Bool = false) {
        continuity = IQContinuity()
        lastCenter = nil
        framer.reset(discontinuity: discontinuity)
    }

    @discardableResult
    public func process(_ buffer: IQBuffer) throws -> [OFDMFFTSymbol] {
        guard buffer.sampleRate == grid.configuration.sampleRateHz else {
            reset(discontinuity: true)
            throw OFDMError.invalidInput("sample rate does not match the OFDM grid")
        }
        let retune = lastCenter != nil && lastCenter != buffer.centerFrequency
        lastCenter = buffer.centerFrequency
        return try process(buffer.samples, discontinuity: continuity.observe(buffer) || retune)
    }

    @discardableResult
    public func process(
        _ samples: [Float],
        discontinuity: Bool = false
    ) throws -> [OFDMFFTSymbol] {
        let batch = try framer.process(samples, discontinuity: discontinuity)
        var symbols: [OFDMFFTSymbol] = []
        symbols.reserveCapacity(batch.symbols.count)
        for frame in batch.symbols {
            symbols.append(OFDMFFTSymbol(
                frame: frame,
                frequencyDomain: try fft.forward(frame.samples)
            ))
        }
        return symbols
    }
}
