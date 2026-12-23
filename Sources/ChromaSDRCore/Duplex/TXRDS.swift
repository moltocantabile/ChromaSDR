import Foundation

/// Radio Data System stream 0. The station identity and text are fixed for one transmission.
package struct TXRDSMetadata {
    private let pi: UInt16
    private let service: [UInt8]
    private let text: [UInt8]

    package init(pi: UInt16, programmeService: String, radioText: String) throws {
        guard pi != 0, (1...8).contains(programmeService.count),
              !programmeService.allSatisfy(\.isWhitespace), radioText.count <= 64 else {
            throw DuplexError.invalidConfiguration("Use a nonzero PI, a 1–8 character station name and up to 64 RadioText characters.")
        }
        self.pi = pi
        let name = try Self.encode(programmeService)
        service = name + repeatElement(0x20, count: 8 - name.count)
        var bytes = try Self.encode(radioText)
        if !bytes.isEmpty, bytes.count < 64 { bytes.append(0x0D) }
        while !bytes.count.isMultiple(of: 4) { bytes.append(0x20) }
        text = bytes
    }

    private static let alphabet: [Character: UInt8] = {
        var codes = [Character: UInt8]()
        for code in UInt8(0x20)...0xFE {
            let character = RDSDecoder.character(code)
            if character != "\u{FFFD}" { codes[character] = code }
        }
        return codes
    }()

    private static func encode(_ string: String) throws -> [UInt8] {
        try string.map { character in
            guard let code = alphabet[character] else {
                throw DuplexError.invalidConfiguration("The RDS alphabet does not contain “\(character)”.")
            }
            return code
        }
    }

    /// Interleave 0A station-name pairs and 2A RadioText quartets. Each group is 104 bits, MSB first.
    fileprivate func differentialSymbols() -> [Double] {
        var symbols = [Double]()
        var polarity = 1.0
        func pair(_ bytes: [UInt8], _ index: Int) -> UInt16 {
            (UInt16(bytes[index]) << 8) | UInt16(bytes[index + 1])
        }
        func block(_ information: UInt16, _ offset: RDSBlockOffset) {
            let payload = UInt32(information) << 10
            let word = payload | UInt32(RDSBlock.syndrome(payload) ^ offset.rawValue)
            for bit in stride(from: 25, through: 0, by: -1) {
                if word & (1 << bit) != 0 { polarity = -polarity }
                symbols.append(polarity)
            }
        }

        let segments = text.count / 4
        let cycle = max(4, (segments + 3) / 4 * 4)
        for index in 0..<cycle {
            let address = index % 4
            block(pi, .a)
            block(0x0008 | UInt16(address) | (address == 3 ? 4 : 0), .b)
            block(0xE0CD, .c) // No alternative frequencies.
            block(pair(service, address * 2), .d)
            if index < segments {
                block(pi, .a)
                block(0x2000 | UInt16(index), .b)
                block(pair(text, index * 4), .c)
                block(pair(text, index * 4 + 2), .d)
            }
        }
        // An odd parity cycle needs one inverted copy before the differential state repeats.
        if polarity < 0 { symbols += symbols.map { -$0 } }
        return symbols
    }
}

/// IEC 62106-1 biphase pulse shaping and suppressed-carrier modulation.
/// One fractional clock drives the data, 19 kHz pilot and 57 kHz subcarrier.
package final class TXRDSMultiplex {
    private let data: [Double]
    private let step: Double
    private let injection: Double
    private let audioLevel: Double
    private var position = 0.0

    package init(metadata: TXRDSMetadata, sampleRateHz: Double, deviationHz: Double) {
        let waveform = Self.shape(metadata.differentialSymbols())
        data = waveform
        step = RDSDecoder.symbolRate * 32 / sampleRateHz
        injection = 2_000 / deviationHz
        audioLevel = 1 - 0.09 - injection * waveform.reduce(0) { max($0, abs($1)) }
    }

    func mix(_ audio: Double) -> Double {
        let index = Int(position)
        let fraction = position - Double(index)
        let level = data[index] + fraction * (data[index + 1] - data[index])
        // At 32 samples per data bit one pilot cycle spans exactly two table entries.
        let pilot = sin(.pi * position)
        let carrier = pilot * (3 - 4 * pilot * pilot)
        position += step
        if position >= Double(data.count - 1) { position -= Double(data.count - 1) }
        return audioLevel * audio + 0.09 * pilot + injection * level * carrier
    }

    // Inverse transform of the cosine shaping response out to twice the bit rate.
    // The opposite impulse half a bit later gives biphase coding. Normalize the
    // all-zero data stream to a unit-peak sine, i.e. 2 kHz nominal RDS deviation.
    private static let pulse: [[Double]] = {
        func sinc(_ x: Double) -> Double { x == 0 ? 1 : sin(.pi * x) / (.pi * x) }
        func impulse(_ t: Double) -> Double { (sinc(4 * t + 0.5) + sinc(4 * t - 0.5)) / sqrt(2) }
        return (-5...5).map { lag in
            (0..<32).map { phase in
                let t = Double(lag) + Double(phase) / 32
                return impulse(t) - impulse(t - 0.5)
            }
        }
    }()

    private static func shape(_ symbols: [Double]) -> [Double] {
        var samples = [Double](repeating: 0, count: symbols.count * 32 + 1)
        for symbol in symbols.indices {
            let start = symbol * 32
            for (i, taps) in pulse.enumerated() {
                let sign = symbols[(symbol + 5 - i + symbols.count) % symbols.count]
                for phase in 0..<32 { samples[start + phase] += sign * taps[phase] }
            }
        }
        samples[samples.count - 1] = samples[0]
        return samples
    }
}
