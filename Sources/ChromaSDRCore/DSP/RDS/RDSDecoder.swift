import Foundation

public struct RDSUpdateAges: Sendable, Equatable {
    public var group: Double?
    public var programmeIdentification: Double?
    public var programmeService: Double?
    public var radiotext: Double?
    public var flags: Double?

    public init(
        group: Double? = nil,
        programmeIdentification: Double? = nil,
        programmeService: Double? = nil,
        radiotext: Double? = nil,
        flags: Double? = nil
    ) {
        self.group = group
        self.programmeIdentification = programmeIdentification
        self.programmeService = programmeService
        self.radiotext = radiotext
        self.flags = flags
    }
}

/// Value snapshot suitable for a throttled WFM UI. Ages use the decoded sample
/// clock, so they are deterministic and do not advance while no samples arrive.
public struct RDSState: Sendable, Equatable {
    public var isSynchronized: Bool = false
    public var programmeIdentification: UInt16?
    public var programmeService: String?
    public var radiotext: String?
    public var trafficAnnouncement: Bool?
    public var trafficProgramme: Bool?
    public var musicSpeech: Bool?
    public var programmeTypeCode: Int?
    public var validGroups: UInt64 = 0
    /// Subset of valid groups recovered by low-confidence symbol correction.
    public var correctedGroups: UInt64 = 0
    /// Repaired blocks in complete groups only.
    public var correctedBlocks: UInt64 = 0
    public var validBlocks: UInt64 = 0
    public var blockErrors: UInt64 = 0
    public var crcErrors: UInt64 = 0
    public var offsetErrors: UInt64 = 0
    public var incompleteGroups: UInt64 = 0
    public var resynchronizations: UInt64 = 0
    public var updateAge: RDSUpdateAges = RDSUpdateAges()

    public init() {}
}

/// Serial clean-room RDS receiver for real or complex baseband samples centered
/// on DC. Use one instance per receiver and call it from that receiver's DSP path.
/// A 48 kHz mono audio stream cannot contain the 57 kHz RDS subcarrier.
public final class RDSDecoder {
    public static let symbolRate = 1_187.5

    private static let blockBits = 26
    private static let groupBits = 104
    private static let lockTimeoutSeconds = Double(4 * groupBits) / symbolRate

    private var sampleRate: Double?
    private var sampleCount: UInt64 = 0
    private var elapsedSeconds = 0.0

    private typealias Sample = SIMD2<Double>
    private var quarterPeriod = 1.0
    private var quarterRemaining = 1.0
    private var integrated = Sample.zero
    private var lag1 = Sample.zero
    private var lag2 = Sample.zero
    private var lag3 = Sample.zero
    private var previousMatched = Sample.zero
    private var previousEnergy = 0.0
    private var olderEnergy = 0.0
    private var clock = Sample.zero
    private var smoothedClock = Sample.zero
    private var previousQuadrature = 0.0
    private var previousSymbol: Sample?
    private let broadcast: Bool
    private var carrierAxis = Sample.zero
    private var symbolPower = 0.0

    private struct Bit {
        let value: UInt8
        let uncertain: Bool
    }
    private var bitBuffer = [Bit]()
    private var bitHead = 0
    private var groupPhase = 0
    private var lockedPhase = 0
    private var repairs = 0
    private var groupBlocks = [RDSBlock]()
    private var nextOffset: RDSBlockOffset = .a
    private var synchronized = false

    private var programmeIdentification: UInt16?
    private var programmeService: String?
    private var radiotext: String?
    private var trafficAnnouncement: Bool?
    private var trafficProgramme: Bool?
    private var musicSpeech: Bool?
    private var programmeTypeCode: Int?
    private var lastGroupUpdate: Double?
    private var lastPIUpdate: Double?
    private var lastPSUpdate: Double?
    private var lastRTUpdate: Double?
    private var lastFlagsUpdate: Double?
    private var validGroups: UInt64 = 0
    private var correctedGroups: UInt64 = 0
    private var correctedBlocks: UInt64 = 0
    private var validBlocks: UInt64 = 0
    private var blockErrors: UInt64 = 0
    private var crcErrors: UInt64 = 0
    private var offsetErrors: UInt64 = 0
    private var incompleteGroups: UInt64 = 0
    private var resynchronizations: UInt64 = 0

    private var psSegments = [Character?](repeating: nil, count: 8)
    private var psMask: UInt8 = 0
    private var rtSegments = [Character?](repeating: nil, count: 64)
    private var rtVersionB: Bool?
    private var rtTextAB: Bool?

    /// Arbitrary baseband callers retain wide clock capture and strict CRC checks.
    public init() { broadcast = false }

    package init(broadcast: Bool) { self.broadcast = broadcast }

    /// Feeds real bipolar baseband samples at an explicit rate of at least 4.75 kHz.
    /// Invalid input or a rate change discards all reception history and returns nil.
    public func process(baseband samples: [Float], sampleRate: Double) -> RDSState? {
        guard Self.isValidRate(sampleRate), samples.allSatisfy(\.isFinite) else {
            reset()
            return nil
        }
        configure(sampleRate: sampleRate)
        for sample in samples {
            processSample(Double(sample), imaginary: 0)
        }
        return state()
    }

    /// Feeds interleaved I/Q complex baseband samples. The input must be centered
    /// on DC. Differential detection tolerates a small residual carrier offset.
    public func process(complex samples: [Float], sampleRate: Double) -> RDSState? {
        guard Self.isValidRate(sampleRate), samples.count.isMultiple(of: 2),
              samples.allSatisfy(\.isFinite) else {
            reset()
            return nil
        }
        configure(sampleRate: sampleRate)
        var index = 0
        while index < samples.count {
            processSample(Double(samples[index]), imaginary: Double(samples[index + 1]))
            index += 2
        }
        return state()
    }

    /// Accounts for a partial group at end-of-stream and releases synchronization.
    public func finish() -> RDSState {
        if !groupBlocks.isEmpty { incompleteGroups &+= 1 }
        clearGroupParser()
        discardPartialText()
        resetTiming()
        return state()
    }

    /// Discards all signal, group, metadata, counter, and age history.
    public func reset() {
        sampleRate = nil
        sampleCount = 0
        elapsedSeconds = 0
        resetTiming()
        clearGroupParser()
        programmeIdentification = nil
        programmeService = nil
        radiotext = nil
        trafficAnnouncement = nil
        trafficProgramme = nil
        musicSpeech = nil
        programmeTypeCode = nil
        lastGroupUpdate = nil
        lastPIUpdate = nil
        lastPSUpdate = nil
        lastRTUpdate = nil
        lastFlagsUpdate = nil
        validGroups = 0
        correctedGroups = 0
        correctedBlocks = 0
        validBlocks = 0
        blockErrors = 0
        crcErrors = 0
        offsetErrors = 0
        incompleteGroups = 0
        resynchronizations = 0
        clearProgrammeService()
        clearRadiotext()
    }

    private static func isValidRate(_ rate: Double) -> Bool {
        rate.isFinite && rate >= 2 * symbolRate * 2
    }

    private func configure(sampleRate: Double) {
        if self.sampleRate != sampleRate {
            reset()
            self.sampleRate = sampleRate
            quarterPeriod = sampleRate / (4 * Self.symbolRate)
            quarterRemaining = quarterPeriod
            bitBuffer.reserveCapacity(Self.groupBits + 64)
            groupBlocks.reserveCapacity(4)
        }
    }

    private func processSample(_ real: Double, imaginary: Double) {
        sampleCount &+= 1
        elapsedSeconds = Double(sampleCount) / (sampleRate ?? Self.symbolRate * 4)
        if synchronized, let lastGroupUpdate, elapsedSeconds - lastGroupUpdate > Self.lockTimeoutSeconds {
            resynchronizations &+= 1
            // Expiry can fall inside a valid new group. Its bits still need
            // all four CRCs, even though the old lock and text assembly lapse.
            synchronized = false
            discardPartialText()
        }

        // Integrate onto a four-samples-per-symbol grid, splitting the sample
        // that straddles a boundary when the input rate is not an exact multiple.
        let sample = Sample(real, imaginary)
        if quarterRemaining > 1 {
            integrated += sample
            quarterRemaining -= 1
        } else {
            processQuarter(integrated + sample * quarterRemaining)
            let remainder = 1 - quarterRemaining
            integrated = sample * remainder
            quarterRemaining = quarterPeriod - remainder
        }
    }

    private func processQuarter(_ sample: Sample) {
        // Match the opposite-polarity halves of a biphase symbol. Subtraction
        // rejects DC without a carrier estimate or a phase unwrap.
        let matched = broadcast
            ? 0.5 * (lag3 - sample) + lag2 - lag1
            : lag3 + lag2 - lag1 - sample
        lag3 = lag2
        lag2 = lag1
        lag1 = sample
        let energy = matched.x * matched.x + matched.y * matched.y

        // Track the symbol-rate component of matched-filter energy. Rotating
        // by -90° each tick brings the clock tone to DC. The half-symbol
        // difference suppresses DC and the second harmonic before averaging.
        // A broadcast clock moves slowly. Average about 170 symbols instead
        // of chasing noise in the energy of each biphase pulse.
        let alpha = broadcast ? 0.0015 : 0.015
        clock = (1 - alpha) * Sample(clock.y, -clock.x) + Sample(energy - olderEnergy, 0)
        olderEnergy = previousEnergy
        previousEnergy = energy

        // The phase change relative to a slower average estimates clock drift.
        // Lead the clock to avoid sampling the trailing symbol edge.
        smoothedClock = 0.992 * Sample(smoothedClock.y, -smoothedClock.x) + 0.008 * clock
        let power = clock.x * clock.x + clock.y * clock.y
        let cross = clock.y * smoothedClock.x - clock.x * smoothedClock.y
        let lead = !broadcast && power > 0 ? max(-1, min(1, 2 * cross / power)) : 0
        let quadrature = clock.y + lead * clock.x

        // A falling quadrature crossing locates the peak between ticks.
        if previousQuadrature >= 0, quadrature < 0 {
            let fraction = previousQuadrature / (previousQuadrature - quadrature)
            let current = previousMatched + (matched - previousMatched) * fraction
            // Squaring BPSK removes polarity. The mean double-angle vector
            // estimates the carrier axis without a phase ambiguity or pilot.
            let squared = Sample(current.x * current.x - current.y * current.y, 2 * current.x * current.y)
            if broadcast { carrierAxis += 0.03 * (squared - carrierAxis) }
            if let previousSymbol {
                // A one reverses the differential phase (EN 50067 §1.6).
                var decision = current.x * previousSymbol.x + current.y * previousSymbol.y
                var uncertain = false
                if broadcast {
                    let magnitude = hypot(carrierAxis.x, carrierAxis.y)
                    if magnitude > 1e-16 {
                        let axis = carrierAxis / magnitude
                        // Twice the product of the two projections onto that axis.
                        let product = Sample(current.x * previousSymbol.x - current.y * previousSymbol.y,
                                             current.y * previousSymbol.x + current.x * previousSymbol.y)
                        decision += axis.x * product.x + axis.y * product.y
                        let energy = current.x * current.x + current.y * current.y
                        let projected = (energy + axis.x * squared.x + axis.y * squared.y) / 2
                        symbolPower += 0.02 * (projected - symbolPower)
                        uncertain = projected < 0.16 * symbolPower
                    }
                }
                bitBuffer.append(Bit(value: decision < 0 ? 1 : 0, uncertain: uncertain))
                parseBits()
            }
            previousSymbol = current
        }
        previousQuadrature = quadrature
        previousMatched = matched
    }

    // A single inverted symbol changes two adjacent differential bits. There
    // are 25 distinct syndromes for such a pair wholly inside one block.
    private static let symbolErrors: [UInt16: (offset: Int, mask: UInt32)] = {
        var result = [UInt16: (Int, UInt32)]()
        for offset in 0..<(blockBits - 1) {
            let mask = UInt32(3) << (blockBits - 2 - offset)
            result[RDSBlock.syndrome(mask)] = (offset, mask)
        }
        return result
    }()

    private func recover(_ raw: UInt32, at index: Int) -> RDSBlock? {
        guard broadcast, repairs < 2,
              nextOffset != .a || (synchronized && groupPhase == lockedPhase),
              let error = Self.symbolErrors[RDSBlock.syndrome(raw) ^ nextOffset.rawValue],
              bitBuffer[index + error.offset].uncertain,
              let corrected = RDSBlock(word: raw ^ error.mask), corrected.offset == nextOffset,
              nextOffset != .a || corrected.information == programmeIdentification else { return nil }
        repairs += 1
        return corrected
    }

    private func parseBits() {
        while true {
            // A single matching A syndrome occurs in random data about once
            // per 1024 bits. Retain the candidate until all four offsets pass
            // so a false start cannot hide a real group a few bits later.
            let index = bitHead + groupBlocks.count * Self.blockBits
            guard bitBuffer.count - index >= Self.blockBits else { return }
            let raw = word(at: index)
            let block = RDSBlock(word: raw) ?? recover(raw, at: index)
            if nextOffset == .a {
                guard let block, block.offset == .a else {
                    consumeBits(1)
                    continue
                }
                groupBlocks.append(block)
                nextOffset = .b
                validBlocks &+= 1
                continue
            }

            guard let block else {
                crcErrors &+= 1
                blockErrors &+= 1
                failGroup()
                continue
            }
            guard block.offset == nextOffset else {
                offsetErrors &+= 1
                blockErrors &+= 1
                failGroup()
                continue
            }

            groupBlocks.append(block)
            validBlocks &+= 1
            if nextOffset == .d {
                completeGroup()
            } else if nextOffset == .b {
                nextOffset = groupBlocks[1].information & 0x0800 == 0 ? .c : .cPrime
            } else {
                nextOffset = .d
            }
        }
    }

    private func completeGroup() {
        guard groupBlocks.count == 4,
              let group = RDSGroup(
                a: groupBlocks[0], b: groupBlocks[1], c: groupBlocks[2], d: groupBlocks[3]
              ) else {
            failGroup()
            return
        }
        if repairs > 0 {
            correctedGroups &+= 1
            correctedBlocks &+= UInt64(repairs)
        }
        repairs = 0
        lockedPhase = groupPhase
        consumeBits(Self.groupBits)
        synchronized = true
        validGroups &+= 1
        lastGroupUpdate = elapsedSeconds
        decode(group)
        groupBlocks.removeAll(keepingCapacity: true)
        nextOffset = .a
    }

    private func failGroup() {
        repairs = 0
        resynchronizations &+= 1
        groupBlocks.removeAll(keepingCapacity: true)
        nextOffset = .a
        consumeBits(1)
    }

    private func word(at index: Int) -> UInt32 {
        var word: UInt32 = 0
        for offset in 0..<Self.blockBits {
            word = (word << 1) | UInt32(bitBuffer[index + offset].value)
        }
        return word
    }

    private func consumeBits(_ count: Int) {
        groupPhase = (groupPhase + count) % Self.groupBits
        bitHead += count
        if bitHead == bitBuffer.count {
            bitBuffer.removeAll(keepingCapacity: true)
            bitHead = 0
        } else if bitHead >= 64 {
            bitBuffer.removeFirst(bitHead)
            bitHead = 0
        }
    }

    private func decode(_ group: RDSGroup) {
        if programmeIdentification != group.programmeIdentification {
            programmeIdentification = group.programmeIdentification
            programmeService = nil
            radiotext = nil
            trafficAnnouncement = nil
            trafficProgramme = nil
            musicSpeech = nil
            programmeTypeCode = nil
            lastPSUpdate = nil
            lastRTUpdate = nil
            lastFlagsUpdate = nil
            clearProgrammeService()
            clearRadiotext()
        }
        lastPIUpdate = elapsedSeconds
        trafficProgramme = group.b.information & 0x0400 != 0
        programmeTypeCode = group.programmeTypeCode
        lastFlagsUpdate = elapsedSeconds

        switch group.groupType {
        case 0:
            decodeProgrammeService(group)
        case 2:
            decodeRadiotext(group)
        default:
            break
        }
    }

    private func decodeProgrammeService(_ group: RDSGroup) {
        trafficAnnouncement = group.b.information & 0x0010 != 0
        musicSpeech = group.b.information & 0x0008 != 0
        guard let segment = group.segmentIndex else { return }
        let bytes = group.textBytes
        psSegments[segment * 2] = Self.character(bytes[2])
        psSegments[segment * 2 + 1] = Self.character(bytes[3])
        psMask |= UInt8(1) << UInt8(segment)
        if psMask == 0x0F, let text = Self.joinedText(psSegments) {
            programmeService = text
            lastPSUpdate = elapsedSeconds
            psMask = 0
        }
    }

    private func decodeRadiotext(_ group: RDSGroup) {
        let textAB = group.b.information & 0x0010 != 0
        if rtVersionB != group.isVersionB || rtTextAB != textAB {
            clearRadiotext()
        }
        rtVersionB = group.isVersionB
        rtTextAB = textAB
        guard let segment = group.segmentIndex else { return }
        let width = group.isVersionB ? 2 : 4
        for (offset, byte) in group.textBytes.suffix(width).enumerated() {
            rtSegments[segment * width + offset] = Self.character(byte)
        }
        if let text = Self.joinedText(rtSegments, count: 16 * width) {
            radiotext = text
            lastRTUpdate = elapsedSeconds
            rtSegments = [Character?](repeating: nil, count: 64)
        }
    }

    private func discardPartialText() {
        psMask = 0
        rtSegments = [Character?](repeating: nil, count: 64)
    }

    private func clearProgrammeService() {
        psSegments = [Character?](repeating: nil, count: 8)
        psMask = 0
        programmeService = nil
        lastPSUpdate = nil
    }

    private func clearRadiotext() {
        rtSegments = [Character?](repeating: nil, count: 64)
        rtVersionB = nil
        rtTextAB = nil
        radiotext = nil
        lastRTUpdate = nil
    }

    // IEC 62106-4 table 5, the default RDS character set (G0).
    private static let extendedCharacters = Array(
        "áàéèíìóòúùÑÇŞß¡Ĳâäêëîïôöûüñçşğıĳ" +
        "ªα©‰Ğěňőπ€£$←↑→↓º¹²³±İńűµ¿÷°¼½¾§" +
        "ÁÀÉÈÍÌÓÒÚÙŘČŠŽÐĿÂÄÊËÎÏÔÖÛÜřčšžđŀ" +
        "ÃÅÆŒŷÝÕØÞŊŔĆŚŹŦðãåæœŵýõøþŋŕćśźŧ\u{FFFD}"
    )

    static func character(_ code: UInt8) -> Character {
        switch code {
        case 0x00, 0x20: return " "
        case 0x0A: return "\n"
        case 0x0D: return "\r"
        case 0x24: return "¤"
        case 0x5E: return "―"
        case 0x60: return "‖"
        case 0x7E: return "‾"
        case 0x20...0x7E: return Character(UnicodeScalar(code))
        case 0x80...0xFF: return extendedCharacters[Int(code) - 0x80]
        default: return "\u{FFFD}"
        }
    }

    private static func joinedText(_ segments: [Character?], count: Int? = nil) -> String? {
        let count = count ?? segments.count
        guard count <= segments.count else { return nil }
        var text = ""
        text.reserveCapacity(count)
        for index in 0..<count {
            guard let character = segments[index] else { return nil }
            if character == "\r" { break }
            text.append(character)
        }
        while text.last == " " { text.removeLast() }
        return text
    }

    private func state() -> RDSState {
        var state = RDSState()
        state.isSynchronized = synchronized
        state.programmeIdentification = programmeIdentification
        state.programmeService = programmeService
        state.radiotext = radiotext
        state.trafficAnnouncement = trafficAnnouncement
        state.trafficProgramme = trafficProgramme
        state.musicSpeech = musicSpeech
        state.programmeTypeCode = programmeTypeCode
        state.validGroups = validGroups
        state.correctedBlocks = correctedBlocks
        state.correctedGroups = correctedGroups
        state.validBlocks = validBlocks
        state.blockErrors = blockErrors
        state.crcErrors = crcErrors
        state.offsetErrors = offsetErrors
        state.incompleteGroups = incompleteGroups
        state.resynchronizations = resynchronizations
        state.updateAge = RDSUpdateAges(
            group: age(since: lastGroupUpdate),
            programmeIdentification: age(since: lastPIUpdate),
            programmeService: age(since: lastPSUpdate),
            radiotext: age(since: lastRTUpdate),
            flags: age(since: lastFlagsUpdate)
        )
        return state
    }

    private func age(since update: Double?) -> Double? {
        guard let update else { return nil }
        return max(0, elapsedSeconds - update)
    }

    private func resetTiming() {
        quarterRemaining = quarterPeriod
        integrated = .zero
        lag1 = .zero
        lag2 = .zero
        lag3 = .zero
        previousMatched = .zero
        previousEnergy = 0
        olderEnergy = 0
        clock = .zero
        smoothedClock = .zero
        previousQuadrature = 0
        previousSymbol = nil
        carrierAxis = .zero
        symbolPower = 0
    }

    private func clearGroupParser() {
        clearBits()
        groupPhase = 0
        lockedPhase = 0
        repairs = 0
        groupBlocks.removeAll(keepingCapacity: true)
        nextOffset = .a
        synchronized = false
    }

    private func clearBits() {
        bitBuffer.removeAll(keepingCapacity: true)
        bitHead = 0
    }
}
