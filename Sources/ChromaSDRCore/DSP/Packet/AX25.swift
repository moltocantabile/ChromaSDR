import Foundation

public struct AX25Address: Sendable, Equatable {
    public let callsign: String
    public let ssid: UInt8
    public let hasBeenRepeated: Bool

    public init(callsign: String, ssid: UInt8, hasBeenRepeated: Bool = false) {
        self.callsign = callsign
        self.ssid = ssid
        self.hasBeenRepeated = hasBeenRepeated
    }

    public var display: String {
        var value = callsign
        if ssid != 0 { value += "-\(ssid)" }
        if hasBeenRepeated { value += "*" }
        return value
    }

    package static func parse(_ bytes: ArraySlice<UInt8>, isRepeater: Bool) -> AX25Address? {
        guard bytes.count == 7 else { return nil }
        var callsign = ""
        for byte in bytes.prefix(6) {
            let character = byte >> 1
            guard byte & 1 == 0, character >= 0x20, character <= 0x7e else { return nil }
            callsign.append(Character(UnicodeScalar(character)))
        }
        callsign = callsign.trimmingCharacters(in: .whitespaces)
        guard !callsign.isEmpty,
              callsign.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
              callsign == callsign.uppercased() else { return nil }
        let ssidByte = bytes[bytes.startIndex + 6]
        return AX25Address(
            callsign: callsign,
            ssid: (ssidByte >> 1) & 0x0f,
            // The same bit is command/response in the two endpoint addresses.
            hasBeenRepeated: isRepeater && ssidByte & 0x80 != 0
        )
    }
}

/// Keep control codes in received payloads visible in single-line labels and VoiceOver.
package func packetDisplayText(_ text: String) -> String {
    var output = ""
    for scalar in text.unicodeScalars {
        switch scalar.value {
        case 9: output += "\\t"
        case 10: output += "\\n"
        case 13: output += "\\r"
        case 0...31, 127...159:
            output += String(format: "\\x%02X", scalar.value)
        case 0x2028...0x202e, 0x2066...0x2069:
            // Unicode line separators, directional overrides and isolates.
            output += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
        default: output.unicodeScalars.append(scalar)
        }
    }
    return output
}

public struct AX25Packet: Sendable, Equatable {
    public let destination: AX25Address
    public let source: AX25Address
    public let repeaters: [AX25Address]
    public let control: UInt8
    public let pid: UInt8?
    public let information: Data
    public let frame: Data

    public var informationText: String? {
        guard !information.isEmpty else { return nil }
        return String(data: information, encoding: .utf8)
            ?? String(data: information, encoding: .isoLatin1)
    }

    public var isAPRS: Bool {
        guard control & 0xef == 0x03, let pid else { return false }
        return pid == 0xf0 && (information.first == 0x21 || information.first == 0x3c)
    }

    /// Compact APRS-style display, including the repeater path when present.
    public var summary: String {
        var value = source.display + ">" + destination.display
        if !repeaters.isEmpty {
            value += "," + repeaters.map(\.display).joined(separator: ",")
        }
        if let text = informationText, !text.isEmpty {
            return value + ":" + packetDisplayText(text)
        }
        if information.isEmpty { return value }
        return value + ":" + information.map { String(format: "%02X", $0) }.joined()
    }

    /// Validates the FCS before exposing addresses or payload bytes.
    public static func parse(_ frame: Data) throws -> AX25Packet {
        guard frame.count >= 17, frame.count <= Self.maximumFrameBytes,
              AX25CRC.isValid(frame) else {
            throw AX25DecodeError.invalidFrame
        }
        let bytes = Array(frame)
        var addresses: [AX25Address] = []
        var offset = 0
        while true {
            guard offset + 7 <= bytes.count - 3,
                  let address = AX25Address.parse(bytes[offset..<offset + 7], isRepeater: addresses.count >= 2) else {
                throw AX25DecodeError.invalidAddress
            }
            addresses.append(address)
            offset += 7
            if bytes[offset - 1] & 1 != 0 { break }
            guard addresses.count < 10 else { throw AX25DecodeError.invalidAddress }
        }
        guard addresses.count >= 2 else { throw AX25DecodeError.invalidAddress }
        let control = bytes[offset]
        offset += 1
        let carriesInformation = control & 1 == 0 || control & 0xef == 0x03
        var pid: UInt8?
        if carriesInformation {
            guard offset < bytes.count - 2 else { throw AX25DecodeError.missingPID }
            pid = bytes[offset]
            offset += 1
        }
        let information = Data(bytes[offset..<bytes.count - 2])
        guard information.count <= 256 else { throw AX25DecodeError.invalidFrame }
        return AX25Packet(
            destination: addresses[0],
            source: addresses[1],
            repeaters: Array(addresses.dropFirst(2)),
            control: control,
            pid: pid,
            information: information,
            frame: frame
        )
    }

    static let maximumFrameBytes = 512
}

public enum AX25DecodeError: Error, Sendable {
    case invalidFrame
    case invalidAddress
    case missingPID
}

package enum AX25CRC {
    package static func compute(_ bytes: some Sequence<UInt8>) -> UInt16 {
        var crc: UInt16 = 0xffff
        for byte in bytes {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                crc = crc & 1 == 0 ? crc >> 1 : (crc >> 1) ^ 0x8408
            }
        }
        return crc ^ 0xffff
    }

    package static func isValid(_ frame: Data) -> Bool {
        guard frame.count >= 3 else { return false }
        let fcs = UInt16(frame[frame.endIndex - 2]) | UInt16(frame[frame.endIndex - 1]) << 8
        return compute(frame.dropLast(2)) == fcs
    }
}

public struct AX25Statistics: Sendable, Equatable {
    public var validFrames = 0
    public var crcFailures = 0
    public var malformedFrames = 0
    public var incompleteFrames = 0
    public var samplesProcessed: UInt64 = 0
    /// Explicit NRZI input bits. Audio input is counted in samples.
    public var bitsProcessed: UInt64 = 0
    public init() {}
}

/// Serial AFSK/HDLC receiver. Use one instance per receiver and call it from one
/// DSP queue. Audio input must be mono 48 kHz; explicit input is NRZI-decoded bits.
public final class AX25Decoder {
    public static let sampleRateHz = 48_000.0
    public static let baudRate = 1_200.0
    public static let markFrequencyHz = 1_200.0
    public static let spaceFrequencyHz = 2_200.0

    public private(set) var statistics = AX25Statistics()

    private var limited = AFSKReceiver(profile: .limited)
    private var speaker = AFSKReceiver(profile: .speaker)
    private var previousInput = 0.0
    private var blocked = 0.0
    private var envelope = 0.0
    private let dcFeedback = exp(-2 * Double.pi * 20 / sampleRateHz)
    private var previousPacket: (frame: Data, end: UInt64)?
    private var previousRejection: (counter: WritableKeyPath<AX25Statistics, Int>, end: UInt64)?
    private var hdlc = HDLCParser()

    public init() {}

    public func process(_ audio: AudioBuffer, progress: ((Double) -> Void)? = nil) -> [AX25Packet] {
        guard audio.sampleRate == Self.sampleRateHz, audio.channelLayout == .mono,
              audio.samples.allSatisfy(\.isFinite) else {
            reset()
            return []
        }
        progress?(0)
        var packets: [AX25Packet] = []
        let reportStride = max(1, audio.samples.count / 16)
        for (offset, sample) in audio.samples.enumerated() {
            let difference = Double(sample) - previousInput
            previousInput = Double(sample)
            blocked = difference + dcFeedback * blocked
            envelope += 0.0025 * (abs(blocked) - envelope)
            let limit = 0.5 * envelope
            let index = statistics.samplesProcessed &+ UInt64(offset)

            // A limiter rejects short, loud noise bursts on a fading carrier.
            // Differentiation restores high tones lost to receiver de-emphasis.
            if let result = limited.process(min(max(blocked, -limit), limit) * 4, at: index) {
                receive(result, at: index, into: &packets)
            }
            if let result = speaker.process(difference * 4, at: index) {
                receive(result, at: index, into: &packets)
            }
            if offset % reportStride == 0 {
                progress?(Double(offset) / Double(audio.samples.count))
            }
        }
        statistics.samplesProcessed &+= UInt64(audio.samples.count)
        progress?(1)
        return packets
    }

    /// Feeds bits after NRZI decoding, before HDLC flag detection and unstuffing.
    public func process(nrziBits bits: [UInt8], progress: ((Double) -> Void)? = nil) -> [AX25Packet] {
        guard bits.allSatisfy({ $0 <= 1 }) else {
            reset()
            return []
        }
        progress?(0)
        var packets: [AX25Packet] = []
        let reportStride = max(1, bits.count / 16)
        for (index, bit) in bits.enumerated() {
            receive(hdlc.receive(bit), at: nil, into: &packets)
            if index % reportStride == 0 {
                progress?(bits.isEmpty ? 1 : Double(index) / Double(bits.count))
            }
        }
        statistics.bitsProcessed &+= UInt64(bits.count)
        progress?(1)
        return packets
    }

    /// Releases signal history and accounts for a partial frame just once.
    public func finish() {
        if hdlc.bufferedBits > 0 { statistics.incompleteFrames += 1 }
        if speaker.hasPartialFrame || limited.hasPartialFrame {
            reject(\.incompleteFrames, at: statistics.samplesProcessed)
        }
        hdlc = HDLCParser()
        limited = AFSKReceiver(profile: .limited)
        speaker = AFSKReceiver(profile: .speaker)
        previousPacket = nil
        previousRejection = nil
        previousInput = 0
        blocked = 0
        envelope = 0
    }

    public func reset() {
        finish()
        statistics = AX25Statistics()
    }

    private func receive(_ result: HDLCParser.Result, at index: UInt64?, into packets: inout [AX25Packet]) {
        switch result {
        case .none:
            break
        case let .frame(bytes):
            do {
                let packet = try AX25Packet.parse(Data(bytes))
                if let index {
                    // Both slicers can close on the same frame a few samples apart.
                    if let previousPacket, index &- previousPacket.end < 40,
                       packet.frame == previousPacket.frame { return }
                    previousPacket = (packet.frame, index)
                }
                packets.append(packet)
                statistics.validFrames += 1
            } catch {
                reject(\.malformedFrames, at: index)
            }
        case .crcFailure:
            reject(\.crcFailures, at: index)
        case .malformed:
            reject(\.malformedFrames, at: index)
        case .incomplete:
            reject(\.incompleteFrames, at: index)
        }
    }

    private func reject(_ counter: WritableKeyPath<AX25Statistics, Int>, at index: UInt64?) {
        if let index {
            // The slicers release at different points in a fade. A new HDLC
            // frame must have at least an opening flag before it can be lost.
            if let previousRejection, previousRejection.counter == counter,
               index &- previousRejection.end < 8 * 40 { return }
            previousRejection = (counter, index)
        }
        statistics[keyPath: counter] += 1
    }
}

private struct AFSKReceiver {
    enum Profile { case limited, speaker }
    let profile: Profile
    private var stride: Int { profile == .limited ? 4 : 2 }
    private static let window = 80

    // Two-symbol Hamming window. Evaluate both tones in quadrature at 12 or 24 kHz.
    private static let kernel: [SIMD4<Double>] = (0..<window).map { offset in
        let phase = 2 * Double.pi * (Double(offset) - Double(window - 1) / 2)
        let weight = 0.54 + 0.46 * cos(phase / Double(window))
        let mark = phase * AX25Decoder.markFrequencyHz / AX25Decoder.sampleRateHz
        let space = phase * AX25Decoder.spaceFrequencyHz / AX25Decoder.sampleRateHz
        return SIMD4(cos(mark), sin(mark), cos(space), sin(space)) * weight
    }
    private var ring = [Double](repeating: 0, count: window)
    private var nextIndex = 0
    private var count = 0
    private var markPeak = 0.0
    private var spacePeak = 0.0
    private var difference = 0.0

    private var hdlc = HDLCParser()
    private var nextSampleTime = 0.0
    private var samplesPerSymbol = AX25Decoder.sampleRateHz / AX25Decoder.baudRate
    private var previousDecision: Double?
    private var previousTransitionTime: Double?
    private var previousSampledMark: Bool?
    private var lowEnergySamples = 0
    // The last filter window may leave a fragment of an idle flag at carrier loss.
    var hasPartialFrame: Bool { hdlc.bufferedBits >= 8 }

    init(profile: Profile) { self.profile = profile }

    mutating func process(_ sample: Double, at index: UInt64) -> HDLCParser.Result? {
        ring[nextIndex] = sample
        nextIndex = (nextIndex + 1) % Self.window
        count += 1
        guard count >= Self.window, nextIndex.isMultiple(of: stride) else { return nil }
        var sum = SIMD4<Double>.zero
        for offset in 0..<Self.window {
            sum += Self.kernel[offset] * ring[(nextIndex + offset) % Self.window]
        }
        let mark = (sum.x * sum.x + sum.y * sum.y).squareRoot()
        let space = (sum.z * sum.z + sum.w * sum.w).squareRoot()
        guard mark * mark + space * space >= 1e-4 else {
            lowEnergySamples += stride
            if lowEnergySamples == Self.window {
                let interrupted = hasPartialFrame
                hdlc = HDLCParser()
                previousTransitionTime = nil
                previousSampledMark = nil
                previousDecision = nil
                samplesPerSymbol = AX25Decoder.sampleRateHz / AX25Decoder.baudRate
                markPeak = 0
                spacePeak = 0
                difference = 0
                if interrupted { return .incomplete }
            }
            return nil
        }
        lowEnergySamples = 0
        if profile == .speaker {
            // Balance the two envelopes without boosting a missing tone into noise.
            markPeak += (mark > markPeak ? 0.1 : 0.002) * (mark - markPeak)
            spacePeak += (space > spacePeak ? 0.1 : 0.002) * (space - spacePeak)
            let floor = 0.4 * max(markPeak, spacePeak)
            let level = mark * max(spacePeak, floor) - space * max(markPeak, floor)
            difference += 0.5 * (level - difference)
        } else {
            difference += 0.6 * (mark - space - difference)
        }
        return processToneDecision(difference, at: Double(index))
    }

    private mutating func processToneDecision(_ level: Double, at index: Double) -> HDLCParser.Result? {
        let decision = level > 0
        if let previous = previousDecision, (previous > 0) != decision {
            // Interpolate the zero crossing between successive tone estimates.
            let fraction = previous / (previous - level)
            recoverTiming(transition: index - Double(stride) * (1 - fraction))
        }
        previousDecision = level
        guard previousTransitionTime != nil, nextSampleTime <= index else { return nil }
        nextSampleTime += samplesPerSymbol
        defer { previousSampledMark = decision }
        guard let previousSampledMark else { return nil }
        return hdlc.receive(decision == previousSampledMark ? 1 : 0)
    }

    private mutating func recoverTiming(transition: Double) {
        defer { previousTransitionTime = transition }
        guard let previous = previousTransitionTime else {
            nextSampleTime = transition + samplesPerSymbol / 2
            return
        }
        let elapsed = transition - previous
        let symbols = max(1, (elapsed / samplesPerSymbol).rounded())
        if symbols <= 16 {
            let measured = elapsed / symbols
            if (36...44).contains(measured) {
                samplesPerSymbol += 0.002 * (measured - samplesPerSymbol)
            }
        }
        let boundary = nextSampleTime - samplesPerSymbol / 2
        let nearest = boundary + ((transition - boundary) / samplesPerSymbol).rounded() * samplesPerSymbol
        nextSampleTime += (profile == .limited ? 0.20 : 0.24) * (transition - nearest)
    }
}

struct HDLCParser {
    enum Result {
        case none
        case frame([UInt8])
        case crcFailure
        case malformed
        case incomplete
    }

    private static let maximumStuffedBits = 8_192
    // An initial seven-bit suffix of a flag is insufficient to synchronize.
    private var shift: UInt8 = 0xff
    private var ones = 0
    private var inFrame = false
    private var bits: [UInt8] = []

    var bufferedBits: Int { inFrame ? bits.count : 0 }

    mutating func receive(_ bit: UInt8) -> Result {
        shift = (shift >> 1) | (bit << 7)
        ones = bit == 1 ? ones + 1 : 0
        if ones >= 7 {
            inFrame = false
            bits.removeAll(keepingCapacity: true)
            ones = 0
            return .none
        }
        guard inFrame else {
            if shift == 0x7e {
                inFrame = true
                bits.removeAll(keepingCapacity: true)
            }
            return .none
        }
        bits.append(bit)
        guard bits.count <= Self.maximumStuffedBits else {
            inFrame = false
            bits.removeAll(keepingCapacity: true)
            return .malformed
        }
        if bit == 1 {
            return .none
        }
        guard shift == 0x7e else { return .none }
        let flagBits = bits.count >= 8 && bits[bits.count - 8] == 0 ? 8 : 7
        let frameBits = Array(bits.dropLast(flagBits))
        bits.removeAll(keepingCapacity: true)
        guard !frameBits.isEmpty else { return .none }
        return finishFrame(frameBits)
    }

    private mutating func finishFrame(_ stuffed: [UInt8]) -> Result {
        var bits: [UInt8] = []
        bits.reserveCapacity(stuffed.count)
        var ones = 0
        for bit in stuffed {
            if bit == 1 {
                bits.append(1)
                ones += 1
                guard ones <= 5 else { return .malformed }
            } else {
                if ones == 5 {
                    ones = 0
                    continue
                }
                bits.append(0)
                ones = 0
            }
        }
        // The opening zero of the closing flag cannot double as a stuffed zero.
        guard ones != 5, bits.count.isMultiple(of: 8) else { return .malformed }
        var bytes = [UInt8](repeating: 0, count: bits.count / 8)
        for index in bits.indices {
            bytes[index / 8] |= bits[index] << (index % 8)
        }
        let frame = Data(bytes)
        guard AX25CRC.isValid(frame) else { return .crcFailure }
        return .frame(bytes)
    }
}
