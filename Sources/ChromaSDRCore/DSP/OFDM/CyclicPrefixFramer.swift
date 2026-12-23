import Foundation

/// One CP-removed OFDM symbol and its position in the framed sample stream.
public struct OFDMSymbolFrame: Sendable, Equatable {
    public let samples: [Float]
    public let symbolIndex: UInt64
    public let cyclicPrefixStartSampleIndex: UInt64
    public let bodyStartSampleIndex: UInt64
    public let discontinuity: Bool
}

public struct OFDMFrameBatch: Sendable, Equatable {
    public let symbols: [OFDMSymbolFrame]
    public let discontinuity: Bool
    public let discardedBufferedSampleCount: Int
}

/// Locks framing to the first sample after init/reset and carries partial symbols
/// across chunks. A discontinuity discards only the incomplete trailing symbol.
public final class OFDMCyclicPrefixFramer {
    public let configuration: OFDMConfiguration

    private var ring: [Float]
    private var writeIndex = 0
    private var bufferedSampleCount = 0
    private var bufferedStartSampleIndex: UInt64 = 0
    private var nextSampleIndex: UInt64 = 0
    private var symbolIndex: UInt64 = 0
    private var pendingDiscontinuity = false

    public init(configuration: OFDMConfiguration) throws {
        try configuration.validate()
        self.configuration = configuration
        self.ring = [Float](
            repeating: 0,
            count: configuration.symbolSampleCount * 2
        )
    }

    public func reset(discontinuity: Bool = false) {
        writeIndex = 0
        bufferedSampleCount = 0
        bufferedStartSampleIndex = 0
        nextSampleIndex = 0
        symbolIndex = 0
        pendingDiscontinuity = discontinuity
    }

    public func process(
        _ samples: [Float],
        discontinuity: Bool = false
    ) throws -> OFDMFrameBatch {
        guard samples.count.isMultiple(of: 2) else {
            reset(discontinuity: true)
            throw OFDMError.invalidInput("interleaved I/Q sample count must be even")
        }
        for sample in samples where !sample.isFinite {
            reset(discontinuity: true)
            throw OFDMError.invalidInput("I/Q samples must be finite")
        }

        var discardedSampleCount = 0
        if discontinuity {
            discardedSampleCount = bufferedSampleCount
            bufferedSampleCount = 0
            pendingDiscontinuity = true
        }
        let batchDiscontinuity = discontinuity || pendingDiscontinuity

        var symbols: [OFDMSymbolFrame] = []
        symbols.reserveCapacity(samples.count / 2 / configuration.symbolSampleCount + 1)
        let prefix = configuration.cyclicPrefixLength
        let symbolLength = configuration.symbolSampleCount

        var offset = 0
        while offset < samples.count {
            if bufferedSampleCount == 0 {
                bufferedStartSampleIndex = nextSampleIndex
            }
            ring[writeIndex * 2] = samples[offset]
            ring[writeIndex * 2 + 1] = samples[offset + 1]
            writeIndex += 1
            if writeIndex == symbolLength {
                writeIndex = 0
            }
            bufferedSampleCount += 1
            nextSampleIndex &+= 1
            offset += 2

            guard bufferedSampleCount == symbolLength else { continue }
            var body = [Float](repeating: 0, count: configuration.fftSize * 2)
            for bodyIndex in 0..<configuration.fftSize {
                let sourceIndex = (writeIndex + prefix + bodyIndex) % symbolLength
                body[bodyIndex * 2] = ring[sourceIndex * 2]
                body[bodyIndex * 2 + 1] = ring[sourceIndex * 2 + 1]
            }
            let start = bufferedStartSampleIndex
            symbols.append(OFDMSymbolFrame(
                samples: body,
                symbolIndex: symbolIndex,
                cyclicPrefixStartSampleIndex: start,
                bodyStartSampleIndex: start + UInt64(prefix),
                discontinuity: pendingDiscontinuity
            ))
            symbolIndex &+= 1
            bufferedSampleCount = 0
            pendingDiscontinuity = false
        }

        return OFDMFrameBatch(
            symbols: symbols,
            discontinuity: batchDiscontinuity,
            discardedBufferedSampleCount: discardedSampleCount
        )
    }
}
