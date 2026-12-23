import Foundation

/// One direct AX.25 unnumbered information frame, with Bell 202 AFSK over FM.
package struct AX25Encoder {
    private let toneSteps: [Double]
    private let samplesPerSymbol: Double
    private let deviationStep: Double
    private let edgeSamples: Double
    private let loop: Bool
    package let frameSamples: Int
    private let cycleSamples: Int
    private var position = 0
    private var symbol = 0
    private var phase = 0.0

    private static func address(_ value: String, destination: Bool) throws -> [UInt8] {
        let parts = value.trimmingCharacters(in: .whitespaces).split(separator: "-", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), (1...6).contains(parts[0].count),
              parts[0].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
              let ssid = parts.count == 1 ? 0 : UInt8(parts[1]), ssid <= 15,
              parts.count == 1 || (parts[1].count <= 2 && parts[1].allSatisfy(\.isNumber)) else {
            let label = destination ? "destination" : "source"
            throw DuplexError.invalidConfiguration("Enter a \(label) callsign of 1–6 letters or digits, optionally followed by -0 to -15.")
        }
        var bytes = parts[0].uppercased().utf8.map { $0 << 1 }
        while bytes.count < 6 { bytes.append(0x40) }
        // The destination carries the command bit and the source ends the address field.
        bytes.append((destination ? 0xe0 : 0x61) | ssid << 1)
        return bytes
    }

    package init(source: String, destination: String, text: String, sampleRateHz: Double,
                 deviationHz: Double, loop: Bool) throws {
        guard (8_000...100_000_000).contains(sampleRateHz), (100...12_500).contains(deviationHz) else {
            throw DuplexError.invalidConfiguration("Check sample rate and set FM deviation from 100 to 12,500 Hz.")
        }
        let tones = try Self.nrzi(source: source, destination: destination, text: text)
        let mark = AX25Decoder.markFrequencyHz / sampleRateHz
        let space = AX25Decoder.spaceFrequencyHz / sampleRateHz
        toneSteps = tones.map { $0 ? mark : space }
        samplesPerSymbol = sampleRateHz / AX25Decoder.baudRate
        deviationStep = deviationHz / sampleRateHz
        edgeSamples = sampleRateHz * 0.0005
        frameSamples = Int((samplesPerSymbol * Double(tones.count)).rounded())
        cycleSamples = frameSamples + Int(sampleRateHz.rounded())
        self.loop = loop
    }

    // Share the frame, FCS, bit stuffing and NRZI levels with frequency-keyed radios.
    package static func nrzi(source: String, destination: String, text: String) throws -> [Bool] {
        var frame = try Self.address(destination, destination: true) + Self.address(source, destination: false)
        guard (1...256).contains(text.utf8.count), text.utf8.allSatisfy({ (32...126).contains($0) }),
              !text.allSatisfy(\.isWhitespace) else {
            throw DuplexError.invalidConfiguration("Enter 1–256 printable ASCII characters for the packet.")
        }
        frame += [0x03, 0xf0]
        frame += text.utf8
        let fcs = AX25CRC.compute(frame)
        frame += [UInt8(truncatingIfNeeded: fcs), UInt8(fcs >> 8)]

        var tones = [Bool]()
        var high = true
        var ones = 0
        func emit(_ byte: UInt8, stuff: Bool) {
            for bit in 0..<8 {
                if byte & (1 << bit) == 0 {
                    high.toggle()
                    ones = 0
                } else {
                    ones += 1
                }
                tones.append(high)
                if stuff && ones == 5 {
                    high.toggle()
                    tones.append(high)
                    ones = 0
                }
            }
        }
        // Allow 200 ms for receiver acquisition and 40 ms for the end of the decoder pipeline.
        for _ in 0..<30 { emit(0x7e, stuff: false) }
        for byte in frame { emit(byte, stuff: true) }
        for _ in 0..<6 { emit(0x7e, stuff: false) }
        return tones
    }

    package mutating func read(_ count: Int, modulator: inout TXModulator) -> [Int16] {
        guard loop || position < frameSamples else { return [] }
        return modulator.synthesize(count: count) { _ in
            if position == cycleSamples && loop { position = 0; symbol = 0 }
            guard position < frameSamples else {
                if loop { position += 1 }
                return (0, 0, 0)
            }
            // Round cumulative symbol boundaries so the 1,200 baud clock survives fractional rates.
            if position == Int((Double(symbol + 1) * samplesPerSymbol).rounded()) { symbol += 1 }
            let audio = sin(phase * 2 * .pi)
            phase += toneSteps[symbol]
            if phase >= 1 { phase -= 1 }
            let envelope = min(1, Double(min(position, frameSamples - 1 - position)) / edgeSamples)
            position += 1
            return (envelope, 0, deviationStep * audio)
        }
    }
}
