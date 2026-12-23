import ChromaSDRCore
import ChromaSDRHardware
import Foundation

/// One independently synchronized 32-FSK frame. Length counts transmitted bytes.
package enum FundamentalText {
    package static let centerHz = 325_000_000.0
    package static let receiverHz = 325_315_000.0
    package static let sampleRateHz = 2_097_152.0
    package static let maximumBytes = 12
    package static let symbolSeconds: [Double] = [
        1.0/128, 1.0/64, 1.0/32, 1.0/16, 0.125, 0.1875, 0.25, 0.5, 0.75, 0.875, 1, 1.125, 1.25, 1.5, 2, 2.5, 3, 4
    ]
    // Separate fractional PLL words, clear of the observed in-band reference.
    package static let offsetsHz: [Double] = [
        -4060, -3840, -2960, -2740, -1750, -1530, -650, -430,
        450, 670, 1550, 1770, 2650, 2870, 3750, 3970,
        -3950, -3400, -3190, -2600, -2410, -1960, -1630, -1050,
        -550, -215, 185, 950, 1230, 2150, 3150, 3350
    ]
    static let sync = [7, 26, 11, 3, 13, 15, 5, 19, 30, 9, 24, 1]
    static let memory = 10
    static let states = 1 << memory
    static let outputs: [Int] = (0..<(2 * states)).map { word in
        var result = 0
        for (bit, polynomial) in [0x683, 0x5ed, 0x72b, 0x4d7, 0x63d].enumerated() {
            result |= ((word & polynomial).nonzeroBitCount & 1) << bit
        }
        return result
    }

    // Move long runs (including the termination bits) between physical tones.
    static func mask(_ index: Int) -> Int { (index * 13 + index / 5 * 7 + 19) & 31 }

    package static func crc(_ bytes: [UInt8]) -> UInt16 {
        var value: UInt16 = 0xffff
        for byte in bytes {
            value ^= UInt16(byte) << 8
            for _ in 0..<8 { value = (value << 1) ^ (value & 0x8000 == 0 ? 0 : 0x1021) }
        }
        return value
    }

    // A UTF-8 continuation byte cannot begin ordinary text. The leading B
    // nibble leaves room for twelve nonzero five-bit codes in one UInt64.
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ .,?!".utf8)

    private static func packed(_ bytes: [UInt8]) -> [UInt8]? {
        guard (4...maximumBytes).contains(bytes.count) else { return nil }
        var word: UInt64 = 0xb
        for byte in bytes {
            guard let index = alphabet.firstIndex(of: byte) else { return nil }
            word = (word << 5) | UInt64(index + 1)
        }
        let bits = 4 + 5 * bytes.count
        word <<= 64 - bits
        return (0..<((bits + 7) / 8)).map { UInt8(truncatingIfNeeded: word >> (56 - 8 * $0)) }
    }

    private static func text(_ payload: ArraySlice<UInt8>) -> String? {
        guard let first = payload.first, first >> 4 == 0xb else {
            return String(bytes: payload, encoding: .utf8)
        }
        guard (3...8).contains(payload.count) else { return nil }
        let word = payload.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        var bytes = [UInt8]()
        for shift in stride(from: payload.count * 8 - 9, through: 0, by: -5) {
            let code = Int((word >> shift) & 31)
            if code == 0 { break }
            bytes.append(alphabet[code - 1])
        }
        guard packed(bytes) == Array(payload) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    package static func encode(_ message: String, compact: Bool = false) throws -> [Int] {
        var bytes = Array(message.utf8)
        guard (1...maximumBytes).contains(bytes.count) else {
            throw SDRError.invalidConfiguration("Enter 1–12 UTF-8 bytes for a 32-FSK frame.")
        }
        if compact, let shorter = packed(bytes) { bytes = shorter }
        let body = [UInt8(bytes.count)] + bytes
        let check = crc(body)
        var symbols = sync
        var word = 0
        func push(_ bit: Int) {
            word = ((word << 1) | bit) & (2 * states - 1)
            symbols.append(outputs[word] ^ mask(symbols.count - sync.count))
        }
        for (i, byte) in (body + [UInt8(check >> 8), UInt8(truncatingIfNeeded: check)]).enumerated() {
            for bit in (0..<(i == 0 ? 4 : 8)).reversed() { push(Int(byte >> bit) & 1) }
        }
        for _ in 0..<memory { push(0) }
        return symbols
    }

    // Rate 1/5 convolutional code. Each branch selects one of the 32 measured
    // magnitudes. State zero at both ends protects the last CRC bits.
    static func decode(_ rows: ArraySlice<[Float]>, bytes: Int, inBand: Bool) -> String? {
        var score = [Float](repeating: -.infinity, count: states)
        score[0] = 0
        var next = score
        var parents = [UInt16](repeating: 0, count: rows.count * states)
        var loss = [Float](repeating: .infinity, count: inBand ? parents.count : 0)
        for (i, metrics) in rows.enumerated() {
            let flip = mask(i)
            for state in 0..<states {
                // Each length hypothesis fixes the first four input bits.
                if inBand && i < 4 && state != bytes >> (3 - i) {
                    next[state] = -.infinity
                    continue
                }
                let prior = state >> 1
                let a = score[prior] + metrics[outputs[state] ^ flip]
                let b = score[prior + states / 2] + metrics[outputs[state + states] ^ flip]
                parents[i * states + state] = UInt16(a >= b ? prior : prior + states / 2)
                if inBand { loss[i * states + state] = abs(a - b) }
                next[state] = max(a, b)
            }
            swap(&score, &next)
        }
        // Every candidate must clear the signal floor and stay within 1.5
        // total metric units of the best path, even on long frames.
        let budget = min(1.5, score[0] - Float(rows.count) * (inBand ? 1.40 : 1.45))
        guard budget >= 0 else { return nil }

        // Serial list Viterbi. A deviation takes the other predecessor. Its
        // loss is relative to the best path to that state, so losses add.
        var paths: [(cost: Float, flips: [Int])] = [(0, [])]
        for _ in 0..<(inBand ? 32 : 1) {
            guard let index = paths.indices.min(by: { paths[$0].cost < paths[$1].cost }) else { break }
            let candidate = paths.remove(at: index)
            var body = [UInt8](repeating: 0, count: bytes + 3)
            var state = 0
            for i in (0..<rows.count).reversed() {
                let bit = i + 4
                if bit < body.count * 8 { body[bit / 8] |= UInt8(state & 1) << (7 - bit % 8) }
                let offset = i * states + state
                state = Int(parents[offset])
                if candidate.flips.contains(i) {
                    state ^= states / 2
                } else if inBand && i < (candidate.flips.last ?? rows.count) {
                    let cost = candidate.cost + loss[offset]
                    if cost <= budget { paths.append((cost, candidate.flips + [i])) }
                }
            }
            let low = body.removeLast()
            let check = UInt16(body.removeLast()) << 8 | UInt16(low)
            if body[0] == bytes, crc(body) == check, let message = text(body.dropFirst()) {
                return message
            }
        }
        return nil
    }
}

/// Each phase sees successive full-symbol windows. A false acquisition cannot
/// block a later sync. Search all legal lengths and publish CRC-valid text only.
struct TextFrameSearch {
    private let inBand: Bool
    private var history: [[Float]] = []
    private var pilots: [Bool] = []
    private(set) var syncSeen = false

    init(inBand: Bool) { self.inBand = inBand }

    mutating func append(_ metrics: [Float], pilot: Bool, following: Int? = nil) -> String? {
        let sync = FundamentalText.sync
        let overhead = sync.count + 4 + 16 + FundamentalText.memory
        history.append(metrics)
        pilots.append(pilot)
        if history.count > overhead + FundamentalText.maximumBytes * 8 {
            history.removeFirst()
            pilots.removeFirst()
        }
        func matches(_ start: Int, predicted: Bool = false) -> Bool {
            var level: Float = 0
            var good = 0
            for i in sync.indices {
                level += min(3.5, history[start + i][sync[i]])
                if pilots[start + i] { good += 1 }
            }
            let threshold: Float = predicted ? 1.08 : (inBand ? 1.25 : 1.36)
            return good >= 8 && level >= Float(sync.count) * threshold
        }
        syncSeen = history.count >= sync.count && matches(history.count - sync.count)
        for length in 1...FundamentalText.maximumBytes {
            let start = history.count - overhead - length * 8
            if start < 0 { break }
            let count = history.count - start
            guard matches(start, predicted: following == count),
                  pilots[start...].filter({ $0 }).count * 4 >= count * 3 else { continue }
            if let message = FundamentalText.decode(history[(start + sync.count)...], bytes: length, inBand: inBand) { return message }
        }
        return nil
    }
}

/// Both ends derive the same tone grid from the requested center, without
/// exchanging readbacks. Retain the original 325 MHz on-air format.
package struct FundamentalChannel: Sendable {
    package let centerHz: Double
    package var receiverHz: Double { centerHz + 315_000 }
    package let targetsHz: [Double]
    package let programmedHz: [Double]

    package static func supportsKeying(centerHz: Double, symbolSeconds: Double) -> Bool {
        centerHz == FundamentalText.centerHz && symbolSeconds >= 0.1875
    }

    package func reference(symbolSeconds: Double, keyed: Bool) throws -> RTLOscillatorDriver.Reference {
        if keyed {
            guard Self.supportsKeying(centerHz: centerHz, symbolSeconds: symbolSeconds) else {
                throw SDRError.invalidConfiguration("Key the in-band clock at 325 MHz with symbols of at least 187.5 ms.")
            }
            return .keyed
        }
        return tracksPilot(symbolSeconds: symbolSeconds) ? .fixed : .off
    }

    package func tracksPilot(symbolSeconds: Double) -> Bool {
        centerHz == FundamentalText.centerHz && symbolSeconds >= 0.5
    }

    package init(centerHz: Double) throws {
        let step = try RTLOscillatorDriver.stepHz(at: centerHz)
        let base = FundamentalText.centerHz
        let baseStep = try RTLOscillatorDriver.stepHz(at: base)
        let targets = FundamentalText.offsetsHz.map { offset -> Double in
            if centerHz == base { return base + offset }
            let delta = ((base + offset) / baseStep).rounded() - (base / baseStep).rounded()
            return (((centerHz / step).rounded() + delta) * step).rounded()
        }
        let frequencies = try targets.map { hz -> Double in
            guard try RTLOscillatorDriver.stepHz(at: hz) == step else {
                throw SDRError.invalidConfiguration("The tone span crosses a PLL divider boundary. Move the center.")
            }
            return (hz / step).rounded() * step
        }
        guard Set(frequencies).count == 32 else {
            throw SDRError.invalidConfiguration("Choose a center with 32 distinct PLL positions.")
        }
        self.centerHz = centerHz
        self.targetsHz = targets
        self.programmedHz = frequencies
    }
}
