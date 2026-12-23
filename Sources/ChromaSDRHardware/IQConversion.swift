import Accelerate
import ChromaSDRCore
import Foundation

/// First fields of iio_data_format. The ADC width and its 16-bit USB container can differ.
package struct IIOInputFormat: Equatable, Sendable {
    let bits: Int
    let shift: Int
    let signExtended: Bool

    package init(_ raw: UnsafeRawPointer) throws {
        let width = raw.loadUnaligned(as: UInt32.self)
        bits = Int(raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
        shift = Int(raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
        let signed = raw.load(fromByteOffset: 12, as: UInt8.self) != 0
        signExtended = raw.load(fromByteOffset: 13, as: UInt8.self) != 0
        let bigEndian = raw.load(fromByteOffset: 14, as: UInt8.self) != 0
        guard width == 16, signed, !bigEndian, bits > 0, bits + shift <= 16 else {
            throw SDRError.unsupported("Pluto RX requires signed little-endian I/Q in 16-bit containers.")
        }
    }
}

public enum IQConversion {
    public static func unsigned8(
        _ bytes: [UInt8],
        centerFrequency: Double,
        sampleRate: Double
    ) -> IQBuffer {
        bytes.withUnsafeBytes { normalizeUnsigned8($0, centerFrequency: centerFrequency, sampleRate: sampleRate) }
    }

    public static func signed16LittleEndian(
        _ bytes: [UInt8],
        centerFrequency: Double,
        sampleRate: Double
    ) -> IQBuffer {
        bytes.withUnsafeBytes { normalizeSigned16LittleEndian($0, centerFrequency: centerFrequency, sampleRate: sampleRate) }
    }

    static func normalizeUnsigned8(
        _ bytes: UnsafeRawBufferPointer,
        centerFrequency: Double,
        sampleRate: Double
    ) -> IQBuffer {
        let sampleCount = bytes.count / 2
        var samples = [Float]()
        samples.reserveCapacity(sampleCount * 2)
        if let base = bytes.baseAddress {
            let base = base.assumingMemoryBound(to: UInt8.self)
            for index in 0..<sampleCount {
                samples.append((Float(base[index * 2]) - 127.5) / 128)
                samples.append((Float(base[index * 2 + 1]) - 127.5) / 128)
            }
        }
        return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: centerFrequency)
    }

    package static func normalizeSigned16LittleEndian(
        _ bytes: UnsafeRawBufferPointer,
        centerFrequency: Double,
        sampleRate: Double,
        format: IIOInputFormat? = nil
    ) -> IQBuffer {
        let count = bytes.count / 4 * 2
        let bits = format?.bits ?? 16
        let shift = format?.shift ?? 0
        var samples = [Float](repeating: 0, count: count)
        if count > 0, let base = bytes.baseAddress {
            if shift == 0, bits == 16 || format?.signExtended == true,
               Int(bitPattern: base).isMultiple(of: MemoryLayout<Int16>.alignment) {
                var scale = 1 / Float(1 << (bits - 1))
                samples.withUnsafeMutableBufferPointer { dst in
                    guard let output = dst.baseAddress else { return }
                    vDSP_vflt16(base.assumingMemoryBound(to: Int16.self), 1, output, 1, vDSP_Length(count))
                    vDSP_vsmul(output, 1, &scale, output, 1, vDSP_Length(count))
                }
            } else {
                for index in 0..<count {
                    let word = UInt16(littleEndian: base.loadUnaligned(fromByteOffset: index * 2, as: UInt16.self))
                    // Left-align the declared bits to sign-extend an unpadded ADC field.
                    let value = Int16(bitPattern: (word >> shift) << (16 - bits))
                    samples[index] = Float(value) / 32_768
                }
            }
        }
        return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: centerFrequency)
    }
}
