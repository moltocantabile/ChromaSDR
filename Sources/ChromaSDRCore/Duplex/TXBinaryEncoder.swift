import Foundation

/// Unframed bits. Hex and UTF-8 inputs send each byte most-significant bit first.
public struct TXBinarySettings: Sendable, Equatable {
    public enum Modulation: String, CaseIterable, Sendable {
        case fsk = "FSK", ook = "OOK", afsk = "AFSK over FM"
    }

    public enum Format: String, CaseIterable, Sendable {
        case bits = "Bits", hex = "Hex", text = "UTF-8"
    }

    public var modulation: Modulation = .fsk
    public var format: Format = .bits
    public var payload = "10101010 11001100"
    public var bitsPerSecond: Double = 1_200
    public var shiftHz: Double = 2_400
    public var markHz: Double = 1_200
    public var spaceHz: Double = 2_200
    public var deviationHz: Double = 2_500

    public init() {}

    package func encodedBits() throws -> [Bool] {
        let sizeError = DuplexError.invalidConfiguration("Enter 1–4,096 bits or up to 512 bytes.")
        guard payload.utf8.count <= 8_192 else { throw sizeError }
        var bits = [Bool]()
        func append(_ value: Int, width: Int) {
            for bit in (0..<width).reversed() { bits.append(value & (1 << bit) != 0) }
        }
        switch format {
        case .bits:
            for digit in payload where !digit.isWhitespace {
                guard digit == "1" || digit == "0" else {
                    throw DuplexError.invalidConfiguration("Enter only 0, 1 and spaces for binary data.")
                }
                bits.append(digit == "1")
            }
        case .hex:
            for digit in payload where !digit.isWhitespace {
                guard digit.isASCII, let value = digit.hexDigitValue else {
                    throw DuplexError.invalidConfiguration("Use hexadecimal byte pairs such as A5 0F.")
                }
                append(value, width: 4)
            }
            guard bits.count.isMultiple(of: 8) else {
                throw DuplexError.invalidConfiguration("Each hex byte needs two digits.")
            }
        case .text:
            for byte in payload.utf8 { append(Int(byte), width: 8) }
        }
        guard (1...4_096).contains(bits.count) else { throw sizeError }
        return bits
    }
}

package struct TXBinaryEncoder {
    package let halfWidthHz: Double
    private let settings: TXBinarySettings
    private let bits: [Bool]
    private let loop: Bool
    private let framesPerBit: Double
    private let sampleRateHz: Double
    private var index = 0
    private var remaining = 0
    private var fraction = 0.0
    private var audioPhase = 0.0

    package init(settings: TXBinarySettings, sampleRateHz: Double, loop: Bool) throws {
        let maximum = min(100_000, sampleRateHz / 8)
        guard settings.bitsPerSecond >= 1, settings.bitsPerSecond <= maximum else {
            throw DuplexError.invalidConfiguration("Set the data rate between 1 and \(Int(maximum)) bit/s.")
        }
        switch settings.modulation {
        case .fsk:
            guard settings.shiftHz > 0, settings.shiftHz.isFinite else {
                throw DuplexError.invalidConfiguration("Set a positive FSK frequency shift.")
            }
            halfWidthHz = settings.bitsPerSecond + settings.shiftHz / 2
        case .ook:
            halfWidthHz = settings.bitsPerSecond
        case .afsk:
            guard (100...15_000).contains(settings.markHz), (100...15_000).contains(settings.spaceHz),
                  settings.markHz != settings.spaceHz, (100...12_500).contains(settings.deviationHz) else {
                throw DuplexError.invalidConfiguration("Use distinct 100–15,000 Hz mark and space tones and 100–12,500 Hz FM deviation.")
            }
            halfWidthHz = settings.bitsPerSecond + max(settings.markHz, settings.spaceHz) + settings.deviationHz
        }
        self.settings = settings
        bits = try settings.encodedBits()
        self.loop = loop
        framesPerBit = sampleRateHz / settings.bitsPerSecond
        self.sampleRateHz = sampleRateHz
    }

    package mutating func read(_ count: Int, modulator: inout TXModulator) -> [Int16] {
        guard index < bits.count else { return [] }
        var levels = [Float](repeating: 0, count: count)
        var written = 0
        levels.withUnsafeMutableBufferPointer { output in
            while written < count, index < bits.count {
                if remaining == 0 {
                    // Carry sub-sample time through both device buffers and payload repetitions.
                    fraction += framesPerBit
                    remaining = Int(fraction.rounded())
                    fraction -= Double(remaining)
                }
                let length = min(count - written, remaining)
                let mark = bits[index]
                if settings.modulation == .afsk {
                    let step = (mark ? settings.markHz : settings.spaceHz) / sampleRateHz
                    for i in written..<(written + length) {
                        output[i] = Float(sin(2 * .pi * audioPhase))
                        audioPhase += step
                        if audioPhase >= 1 { audioPhase -= 1 }
                    }
                } else {
                    let value: Float = mark ? 1 : settings.modulation == .fsk ? -1 : 0
                    output.baseAddress?.advanced(by: written).update(repeating: value, count: length)
                }
                written += length
                remaining -= length
                if remaining == 0 {
                    index += 1
                    if index == bits.count, loop { index = 0 }
                }
            }
        }
        if settings.modulation == .ook { return modulator.key(levels) }
        let deviation = settings.modulation == .fsk ? settings.shiftHz / 2 : settings.deviationHz
        var samples = modulator.modulate(count: written, audio: levels, toneHz: 0, amDepth: nil, deviationHz: deviation)
        if written < count { samples.append(contentsOf: repeatElement(0, count: 2 * (count - written))) }
        return samples
    }
}
