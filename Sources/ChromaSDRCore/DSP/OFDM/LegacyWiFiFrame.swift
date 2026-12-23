import Foundation

/// Only unprotected beacon and probe frames with a valid MAC checksum are returned.
public struct LegacyWiFiFrame: Sendable, Equatable {
    public let subtype: UInt8
    public let ssid: String?
    public let bssid: String
    public let channel: UInt8?
    public let rateMbps: Int
    public let carrierOffsetHz: Double
    /// Estimated receiver clock relative to the transmitted symbol rate.
    /// Positive values mean the recorder sampled faster than nominal.
    public let sampleClockOffsetPPM: Double?
    public let bytes: [UInt8]

    init?(bytes: [UInt8], rateMbps: Int, carrierOffsetHz: Double, sampleClockOffsetPPM: Double?) {
        guard bytes.count >= 28, [0x80, 0x50, 0x40].contains(bytes[0]), bytes[1] & 0x43 == 0 else { return nil }
        let end = bytes.count - 4
        var crc: UInt32 = .max
        for byte in bytes.prefix(end) {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 1 ? 0xedb88320 : 0) }
        }
        guard (0..<4).allSatisfy({ bytes[end + $0] == UInt8(truncatingIfNeeded: ~crc >> ($0 * 8)) }) else { return nil }
        var offset = bytes[0] == 0x40 ? 24 : 36
        guard offset <= end else { return nil }
        var name: String?
        var channel: UInt8?
        while offset < end {
            guard offset + 2 <= end else { return nil }
            let tag = bytes[offset]
            let length = Int(bytes[offset + 1])
            offset += 2
            guard offset + length <= end else { return nil }
            if tag == 0 {
                guard length <= 32 else { return nil }
                name = String(decoding: bytes[offset..<(offset + length)], as: UTF8.self)
            } else if tag == 3, length == 1 {
                channel = bytes[offset]
            }
            offset += length
        }
        self.bytes = bytes
        self.rateMbps = rateMbps
        self.carrierOffsetHz = carrierOffsetHz
        self.sampleClockOffsetPPM = sampleClockOffsetPPM
        self.subtype = bytes[0] >> 4
        self.ssid = name
        self.channel = channel
        self.bssid = bytes[16..<22].map { String(format: "%02x", $0) }.joined(separator: ":")
    }
}

enum LegacyWiFiCoding {
    // SIGNAL bits in transmission order. Mask positions consume transmitted A/B code bits.
    struct Rate {
        let mbps: Int
        let modulation: OFDMModulation
        let mask: [Bool]
        var dataBits: Int { mbps * 4 }

        init?(_ code: Int) {
            switch code {
            case 0b1101: (mbps, modulation) = (6, .bpsk)
            case 0b1111: (mbps, modulation) = (9, .bpsk)
            case 0b0101: (mbps, modulation) = (12, .qpsk)
            case 0b0111: (mbps, modulation) = (18, .qpsk)
            case 0b1001: (mbps, modulation) = (24, .qam16)
            case 0b1011: (mbps, modulation) = (36, .qam16)
            case 0b0001: (mbps, modulation) = (48, .qam64)
            case 0b0011: (mbps, modulation) = (54, .qam64)
            default: return nil
            }
            switch mbps {
            case 6, 12, 24: mask = [true, true]
            case 48: mask = [true, true, true, false]
            default: mask = [true, true, true, false, false, true]
            }
        }
    }

    static func deinterleave(_ bits: [Float]) -> [Float] {
        let n = bits.count
        let s = max(n / 96, 1)
        return (0..<n).map { k in
            let i = (n / 16) * (k % 16) + k / 16
            return bits[s * (i / s) + (i + n - 16 * i / n) % s]
        }
    }

    /// Constraint length seven, rate 1/2 mother code. One predecessor bit per state per step.
    static func viterbi(_ llr: [Float], count: Int, mask: [Bool]) -> [UInt8] {
        var scores = [Float](repeating: -.infinity, count: 64)
        scores[0] = 0
        var history = [UInt64](repeating: 0, count: count)
        var cursor = 0
        var next = [Float](repeating: 0, count: 64)
        for step in 0..<count {
            var a: Float = 0
            var b: Float = 0
            if mask[2 * step % mask.count] { a = llr[cursor]; cursor += 1 }
            if mask[(2 * step + 1) % mask.count] { b = llr[cursor]; cursor += 1 }
            // Both generators include the high and low register bits.
            // The two input choices and the two predecessors therefore
            // share one branch metric up to sign.
            var decisions: UInt64 = 0
            for from in 0..<32 {
                let to = from * 2
                let branch = ((to & 0o155).nonzeroBitCount.isMultiple(of: 2) ? a : -a)
                    + ((to & 0o117).nonzeroBitCount.isMultiple(of: 2) ? b : -b)
                let low = scores[from], high = scores[from + 32]
                let evenLow = low + branch, evenHigh = high - branch
                let oddLow = low - branch, oddHigh = high + branch
                next[to] = max(evenLow, evenHigh)
                next[to + 1] = max(oddLow, oddHigh)
                if evenHigh > evenLow { decisions |= 1 << to }
                if oddHigh > oddLow { decisions |= 2 << to }
            }
            history[step] = decisions
            swap(&scores, &next)
        }
        var state = 0 // Six zero tail bits terminate both SIGNAL and DATA.
        var bits = [UInt8](repeating: 0, count: count)
        for step in history.indices.reversed() {
            bits[step] = UInt8(state & 1)
            state = (state >> 1) | (Int((history[step] >> state) & 1) << 5)
        }
        return bits
    }

    static func descramble(_ bits: [UInt8], length: Int) -> [UInt8]? {
        var state = bits.prefix(7).reduce(0) { ($0 << 1) | Int($1) }
        guard state != 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: length)
        for i in 7..<(16 + 8 * length) {
            let feedback = ((state >> 6) ^ (state >> 3)) & 1
            state = ((state << 1) | feedback) & 127
            let bit = bits[i] ^ UInt8(feedback)
            if i < 16 {
                if bit != 0 { return nil }
            } else {
                bytes[(i - 16) / 8] |= bit << (i % 8)
            }
        }
        return bytes
    }
}
