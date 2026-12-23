import ChromaSDRCore
import Foundation

private let rdsTestOffsetA: UInt16 = 0x0FC
private let rdsTestOffsetB: UInt16 = 0x198
private let rdsTestOffsetC: UInt16 = 0x168
private let rdsTestOffsetCPrime: UInt16 = 0x350
private let rdsTestOffsetD: UInt16 = 0x1B4
private let rdsTestPreamble: [UInt8] = [0, 1, 1, 0, 1, 0, 0, 1]
private let rdsTestTrailer: [UInt8] = [1, 0, 1]
// Group-0 B words: TP=1, PTY=5, TA=1, PS address 0...3.
// 0A has M/S=0; 0B has the version bit and M/S=1 set.
private let rdsTestPS0ABWords: [UInt16] = [0x04B4, 0x04B1, 0x04B2, 0x04B7]
private let rdsTestPS0BBWords: [UInt16] = [0x0CBC, 0x0CB9, 0x0CBA, 0x0CBB]

// Independent fixture encoder: shift-register CRC-10, not the production
// polynomial-division validator. The generator is x^10+x^8+x^7+x^5+x^4+x^3+1.
private func rdsTestCRC(_ information: UInt16) -> UInt16 {
    var crc: UInt16 = 0
    for bitIndex in stride(from: 15, through: 0, by: -1) {
        let bit = (information >> UInt16(bitIndex)) & 1
        let feedback = ((crc >> 9) & 1) ^ bit
        crc = (crc << 1) & 0x3FF
        if feedback != 0 { crc ^= 0x1B9 }
    }
    return crc
}

private func rdsTestBits(_ value: UInt32, count: Int) -> [UInt8] {
    (0..<count).map { UInt8((value >> UInt32(count - 1 - $0)) & 1) }
}

private func rdsTestBlock(
    _ information: UInt16,
    offset: UInt16,
    corruptInformationBit: Int? = nil,
    corruptCheckBit: Int? = nil
) -> [UInt8] {
    var payload = information
    var check = rdsTestCRC(information) ^ offset
    if let corruptInformationBit { payload ^= UInt16(1) << UInt16(corruptInformationBit) }
    if let corruptCheckBit { check ^= UInt16(1) << UInt16(corruptCheckBit) }
    return rdsTestBits(UInt32(payload), count: 16) + rdsTestBits(UInt32(check), count: 10)
}

private func rdsTestTextBytes(_ text: String, count: Int) -> [UInt8] {
    let bytes = Array(text.utf8.prefix(count))
    return bytes + [UInt8](repeating: 0x20, count: count - bytes.count)
}

private func rdsTestGroup(
    pi: UInt16,
    type: UInt16,
    versionB: Bool,
    b: UInt16,
    characters: [UInt8],
    corruptBlock: Int? = nil,
    corruptInformationBit: Int? = nil,
    corruptCheckBit: Int? = nil,
    overrideCOffset: UInt16? = nil
) -> [UInt8] {
    let a = pi
    let typedB = b | (type << 12) | (versionB ? 0x0800 : 0)
    let first = (UInt16(characters[0]) << 8) | UInt16(characters[1])
    let second = (UInt16(characters[2]) << 8) | UInt16(characters[3])
    let c = versionB ? pi : (type == 0 ? 0xE0CD : first)
    let d = type == 0 || versionB ? first : second
    let information = [a, typedB, c, d]
    let offsets = [rdsTestOffsetA, rdsTestOffsetB,
                   overrideCOffset ?? (versionB ? rdsTestOffsetCPrime : rdsTestOffsetC),
                   rdsTestOffsetD]
    var bits: [UInt8] = []
    for index in 0..<4 {
        bits.append(contentsOf: rdsTestBlock(
            information[index],
            offset: offsets[index],
            corruptInformationBit: index == corruptBlock ? corruptInformationBit : nil,
            corruptCheckBit: index == corruptBlock ? corruptCheckBit : nil
        ))
    }
    return bits
}

private func rdsTestGroup0(
    pi: UInt16 = 0x1234,
    b: UInt16 = rdsTestPS0ABWords[0],
    text: String,
    corruptBlock: Int? = nil,
    corruptInformationBit: Int? = nil,
    corruptCheckBit: Int? = nil,
    overrideCOffset: UInt16? = nil
) -> [UInt8] {
    let bytes = rdsTestTextBytes(text, count: 4)
    let versionB = b & 0x0800 != 0
    return rdsTestGroup(
        pi: pi, type: 0, versionB: versionB, b: b, characters: bytes,
        corruptBlock: corruptBlock, corruptInformationBit: corruptInformationBit,
        corruptCheckBit: corruptCheckBit, overrideCOffset: overrideCOffset
    )
}

private func rdsTestGroup2(
    pi: UInt16 = 0x1234,
    segment: Int,
    text: String,
    versionB: Bool = false,
    textAB: Bool = false
) -> [UInt8] {
    let bytes = rdsTestTextBytes(text, count: 4)
    let b: UInt16 = 0x04A0 | (textAB ? 0x0010 : 0) | UInt16(segment)
    return rdsTestGroup(pi: pi, type: 2, versionB: versionB, b: b, characters: bytes)
}

private func rdsTestGroup0Cycle(
    _ text: String,
    bWords: [UInt16] = rdsTestPS0ABWords
) -> [[UInt8]] {
    let bytes = rdsTestTextBytes(text, count: 8)
    return (0..<4).map { segment in
        rdsTestGroup0(
            b: bWords[segment],
            text: String(decoding: bytes[(segment * 2)..<(segment * 2 + 2)], as: UTF8.self),
        )
    }
}

private func rdsTestGroup2Cycle(_ text: String, versionB: Bool = false, textAB: Bool = false) -> [[UInt8]] {
    let bytes = rdsTestTextBytes(text, count: versionB ? 32 : 64)
    let width = versionB ? 2 : 4
    return (0..<16).map { segment in
        rdsTestGroup2(
            segment: segment,
            text: String(decoding: bytes[(segment * width)..<(segment * width + width)], as: UTF8.self),
            versionB: versionB,
            textAB: textAB
        )
    }
}

private func rdsTestStream(_ groups: [[UInt8]], repetitions: Int = 1) -> [UInt8] {
    var bits = rdsTestPreamble
    for _ in 0..<repetitions {
        for group in groups { bits.append(contentsOf: group) }
    }
    bits.append(contentsOf: rdsTestTrailer)
    return bits
}

private func rdsTestNoise(_ state: inout UInt64) -> Double {
    state ^= state << 13
    state ^= state >> 7
    state ^= state << 17
    return Double(state >> 40) / Double(UInt64(1) << 24) - 0.5
}

private func rdsTestWaveform(
    _ bits: [UInt8],
    sampleRate: Double = 4_750,
    clockScale: Double = 1,
    phaseOffset: Double = 0.37,
    inverted: Bool = false,
    noise: Double = 0,
    complexPhase: Double? = nil,
    offsetHz: Double = 0,
    seed: UInt64 = 0x1234_5678_9ABC_DEF0
) -> [Float] {
    var differentialState = 1
    var levels = [Int]()
    levels.reserveCapacity(bits.count * 2)
    for bit in bits {
        if bit == 1 { differentialState = -differentialState }
        levels.append(differentialState)
        levels.append(-differentialState)
    }

    let effectiveRate = RDSDecoder.symbolRate * clockScale
    let sampleCount = Int((Double(levels.count) * sampleRate / (2 * effectiveRate)).rounded(.down)) + 8
    var noiseState = seed
    var samples = [Float]()
    samples.reserveCapacity(sampleCount * (complexPhase == nil ? 1 : 2))
    for index in 0..<sampleCount {
        let position = Double(index) * 2 * effectiveRate / sampleRate + phaseOffset
        let halfIndex = min(levels.count - 1, max(0, Int(position.rounded(.down))))
        var value = Double(levels[halfIndex]) * (inverted ? -1 : 1)
        if noise != 0 { value += noise * rdsTestNoise(&noiseState) }
        if let complexPhase {
            let angle = complexPhase + 2 * .pi * offsetHz * Double(index) / sampleRate
            samples.append(Float(value * cos(angle)))
            samples.append(Float(value * sin(angle)))
        } else {
            samples.append(Float(value))
        }
    }
    return samples
}

private func rdsTestDecode(
    _ samples: [Float],
    sampleRate: Double = 4_750,
    complex: Bool = false,
    chunkLengths: [Int]? = nil
) throws -> RDSState {
    let decoder = RDSDecoder()
    var state = RDSState()
    if let chunkLengths {
        var start = 0
        var chunkIndex = 0
        while start < samples.count {
            let length = min(chunkLengths[chunkIndex % chunkLengths.count], samples.count - start)
            let chunk = Array(samples[start..<(start + length)])
            guard let next = complex
                ? decoder.process(complex: chunk, sampleRate: sampleRate)
                : decoder.process(baseband: chunk, sampleRate: sampleRate) else {
                throw TestFailure("RDS rejected a valid chunk")
            }
            state = next
            start += length
            chunkIndex += 1
        }
    } else {
        guard let next = complex
            ? decoder.process(complex: samples, sampleRate: sampleRate)
            : decoder.process(baseband: samples, sampleRate: sampleRate) else {
            throw TestFailure("RDS rejected a valid stream")
        }
        state = next
    }
    return state
}

public func rdsTests() -> [TestCase] {
    broadcastRecoveryTests() + [
        TestCase(name: "RDS broadcast words use the low two address bits and block D for PS") {
            // 0A groups 1, 3, 6 and 8 from the Cambridge 96 MHz recording,
            // independently recovered as 26-bit codewords including their CRCs.
            let words: [UInt32] = [
                0x3106AD2, 0x014B0AD, 0x38335E9, 0x10909AE,
                0x3106AD2, 0x014A649, 0x38335E9, 0x10C80F0,
                0x3106AD2, 0x014A882, 0x38335E9, 0x10D857E,
                0x3106AD2, 0x014BE66, 0x38335E9, 0x1B5898B
            ]
            let bits = words.flatMap { rdsTestBits($0, count: 26) }
            let state = try rdsTestDecode(rdsTestWaveform(rdsTestStream([bits])))
            try expectEqual(state.programmeIdentification, 0xC41A)
            try expectEqual(state.programmeService, "BBC Camb")
            try expectEqual(state.trafficProgramme, true)
            try expectEqual(state.trafficAnnouncement, false)
            try expectEqual(state.musicSpeech, true)
            try expectEqual(state.programmeTypeCode, 9)
            try expectEqual(state.validGroups, 4)
        },
        TestCase(name: "RDS block CRC and offset validation uses independent bit encoder") {
            let word: UInt32 = 0x48D06A
            let block = RDSBlock(word: word)
            try expectEqual(rdsTestCRC(0x1234), 0x096)
            try expectEqual(block?.information, 0x1234)
            try expectEqual(block?.offset, .a)
            try expect(RDSBlock.isValid(word))
            try expect(RDSBlock(word: word ^ 1) == nil)
            try expect(RDSBlock(word: word | 0x0400_0000) == nil)

            let group = rdsTestGroup0(b: rdsTestPS0BBWords[0], text: "ABCD")
            let words = stride(from: 0, to: group.count, by: 26).map { start -> UInt32 in
                group[start..<(start + 26)].reduce(0) { ($0 << 1) | UInt32($1) }
            }
            let blocks = words.compactMap(RDSBlock.init(word:))
            try expectEqual(blocks.count, 4)
            try expectEqual(blocks[2].offset, .cPrime)
            guard let parsed = RDSGroup(a: blocks[0], b: blocks[1], c: blocks[2], d: blocks[3]) else {
                throw TestFailure("Version-B group did not parse")
            }
            try expectEqual(parsed.groupType, 0)
            try expectEqual(parsed.isVersionB, true)
            try expectEqual(parsed.b.information, rdsTestPS0BBWords[0])
            try expectEqual(parsed.segmentIndex, 0)
            try expectEqual(parsed.programmeTypeCode, 5)
            try expectEqual(parsed.textBytes, [0x12, 0x34, 0x41, 0x42])
        },
        TestCase(name: "RDS decodes 0A PI PS TA TP and speech flag") {
            let groups = rdsTestGroup0Cycle("CHROMA  ")
            let waveform = rdsTestWaveform(rdsTestStream(groups, repetitions: 2))
            let state = try rdsTestDecode(waveform)
            try expectEqual(state.programmeIdentification, 0x1234)
            try expectEqual(state.programmeService, "CHROMA", "State: \(state)")
            try expect(state.validGroups >= 8, "Groups: \(state.validGroups)")
            try expect(state.validBlocks >= 32, "Blocks: \(state.validBlocks)")
            try expectEqual(state.blockErrors, 0)
            try expect(state.isSynchronized)
            try expectNear(state.updateAge.group ?? -1, 0, tolerance: 0.02)
            try expect(state.updateAge.programmeService != nil)

            let flagged = rdsTestGroup0(text: "FLAG")
            let flagState = try rdsTestDecode(rdsTestWaveform(rdsTestStream([flagged])))
            try expectEqual(flagState.trafficProgramme, true)
            try expectEqual(flagState.trafficAnnouncement, true)
            try expectEqual(flagState.musicSpeech, false)
            try expectEqual(flagState.programmeTypeCode, 5)
        },
        TestCase(name: "RDS decodes 0B PS with C prime offset and music flag") {
            let groups = rdsTestGroup0Cycle("RDS B", bWords: rdsTestPS0BBWords)
            let state = try rdsTestDecode(rdsTestWaveform(rdsTestStream(groups, repetitions: 2)))
            try expectEqual(state.programmeService, "RDS B")
            try expectEqual(state.musicSpeech, true)
            try expectEqual(state.programmeTypeCode, 5)
            try expectEqual(state.trafficAnnouncement, true)
            try expectEqual(state.validGroups, 8)
            try expectEqual(state.offsetErrors, 0)
        },
        TestCase(name: "RDS decodes 2A radiotext across all sixteen segments") {
            let text = String(repeating: "Clean-room RDS radiotext 0123456789", count: 3).prefix(64)
            let groups = rdsTestGroup2Cycle(String(text), versionB: false)
            let state = try rdsTestDecode(rdsTestWaveform(rdsTestStream(groups, repetitions: 2)))
            try expectEqual(state.radiotext, String(text))
            try expectEqual(state.validGroups, 32)
            try expectEqual(state.blockErrors, 0)
        },
        TestCase(name: "RDS decodes 2B radiotext and honors text AB changes") {
            let first = String(repeating: "B", count: 32)
            let second = "0123456789ABCDEFGHIJKLMNOPQRSTUV"
            var bits = rdsTestStream(rdsTestGroup2Cycle(first, versionB: true, textAB: false))
            bits.removeLast(rdsTestTrailer.count)
            bits.append(contentsOf: rdsTestStream(rdsTestGroup2Cycle(second, versionB: true, textAB: true)))
            let state = try rdsTestDecode(rdsTestWaveform(bits))
            try expectEqual(state.radiotext, second, "State: \(state)")
            try expectEqual(state.validGroups, 32)
        },
        TestCase(name: "RDS 2A text flag clears incomplete text and carriage return ends a short message") {
            let old = rdsTestGroup2(segment: 0, text: "OLD!")
            let end = rdsTestGroup2(segment: 1, text: "FM\r!", textAB: true)
            let start = rdsTestGroup2(segment: 0, text: "CITY", textAB: true)
            let partial = try rdsTestDecode(rdsTestWaveform(rdsTestStream([old, end])))
            try expect(partial.radiotext == nil)
            let complete = try rdsTestDecode(rdsTestWaveform(rdsTestStream([old, end, start])))
            try expectEqual(complete.radiotext, "CITYFM")
            let changed = try rdsTestDecode(rdsTestWaveform(rdsTestStream([end, start, old])))
            try expect(changed.radiotext == nil)
            try expect(changed.updateAge.radiotext == nil)
        },
        TestCase(name: "RDS accepts interleaved 0A and 0B without publishing partial PS changes") {
            let mixed = [rdsTestPS0ABWords[0], rdsTestPS0BBWords[1], rdsTestPS0ABWords[2], rdsTestPS0BBWords[3]]
            let first = rdsTestGroup0Cycle("STATION", bWords: mixed)
            let second = rdsTestGroup0Cycle("NEW NAME")
            let partial = try rdsTestDecode(rdsTestWaveform(rdsTestStream(first + second.prefix(3))))
            try expectEqual(partial.programmeService, "STATION")
            let complete = try rdsTestDecode(rdsTestWaveform(rdsTestStream(first + second)))
            try expectEqual(complete.programmeService, "NEW NAME")
        },
        TestCase(name: "RDS uses the standard G0 character set for PS and RT") {
            let groups = [[0x43, 0x61], [0x66, 0x82], [0x20, 0xA9], [0x20, 0x20]].enumerated().map { index, pair in
                rdsTestGroup(pi: 0x1234, type: 0, versionB: false, b: rdsTestPS0ABWords[index],
                             characters: pair.map(UInt8.init) + [0, 0])
            }
            let text = rdsTestGroup(pi: 0x1234, type: 2, versionB: false, b: 0x04A0,
                                    characters: [0x24, 0xFE, 0xFF, 0x0D])
            let state = try rdsTestDecode(rdsTestWaveform(rdsTestStream(groups + [text])))
            try expectEqual(state.programmeService, "Café €")
            try expectEqual(state.radiotext, "¤ŧ\u{FFFD}")
        },
        TestCase(name: "RDS 0A PS followed by 2B RT preserves PS and traffic programme") {
            let pi: UInt16 = 0x4A31
            let psBytes = rdsTestTextBytes("RDSTAP", count: 8)
            let ps = (0..<4).map { segment in
                rdsTestGroup0(
                    pi: pi,
                    b: rdsTestPS0ABWords[segment],
                    text: String(decoding: psBytes[(segment * 2)..<(segment * 2 + 2)], as: UTF8.self),
                )
            }
            let rtBytes = rdsTestTextBytes("Native 57 kHz RDS", count: 32)
            let rt = (0..<16).map { segment in
                rdsTestGroup2(
                    pi: pi,
                    segment: segment,
                    text: String(decoding: rtBytes[(segment * 2)..<(segment * 2 + 2)], as: UTF8.self),
                    versionB: true
                )
            }
            let state = try rdsTestDecode(rdsTestWaveform(rdsTestStream(ps + rt, repetitions: 3)))
            try expectEqual(state.programmeIdentification, pi)
            try expectEqual(state.programmeService, "RDSTAP")
            try expectEqual(state.radiotext, "Native 57 kHz RDS")
            try expectEqual(state.trafficProgramme, true)
            try expectEqual(state.musicSpeech, false)
            try expectEqual(state.programmeTypeCode, 5)
            try expectEqual(state.validGroups, 60)
            try expectEqual(state.blockErrors, 0)
        },
        TestCase(name: "RDS rejects CRC failures and payload bit errors") {
            let badCheck = rdsTestGroup0(text: "BAD!", corruptBlock: 3, corruptCheckBit: 0)
            let badPayload = rdsTestGroup0(text: "BAD!", corruptBlock: 1, corruptInformationBit: 7)
            for (groupIndex, group) in [badCheck, badPayload].enumerated() {
                let words = stride(from: 0, to: group.count, by: 26).map { start -> UInt32 in
                    group[start..<(start + 26)].reduce(0) { ($0 << 1) | UInt32($1) }
                }
                let validBlocks = words.compactMap(RDSBlock.init(word:))
                try expectEqual(validBlocks.count, 3)
                try expectEqual(validBlocks.map(\.offset), groupIndex == 0 ? [.a, .b, .c] : [.a, .c, .d])
                var bits = rdsTestStream([rdsTestGroup0(text: "WARM")])
                bits.removeLast(rdsTestTrailer.count)
                bits.append(contentsOf: rdsTestStream([group], repetitions: 2))
                bits.removeLast(rdsTestTrailer.count)
                bits.append(contentsOf: rdsTestStream(rdsTestGroup0Cycle("AFTER")))
                let state = try rdsTestDecode(rdsTestWaveform(bits))
                try expect(state.validGroups >= 4)
                try expect(state.crcErrors >= 1, "CRC errors: \(state.crcErrors), offset: \(state.offsetErrors), state: \(state)")
                try expect(state.blockErrors >= 1)
                try expectEqual(state.programmeService, "AFTER")
            }
        },
        TestCase(name: "RDS reports offset errors and resynchronizes to the next group") {
            let wrongCOffset = rdsTestGroup0(text: "NOPE", overrideCOffset: rdsTestOffsetCPrime)
            let good = rdsTestGroup0Cycle("RECOVER")
            var bits = rdsTestStream([wrongCOffset])
            bits.removeLast(rdsTestTrailer.count)
            bits.append(contentsOf: rdsTestStream(good))
            let state = try rdsTestDecode(rdsTestWaveform(bits))
            try expect(state.offsetErrors >= 1, "Offset errors: \(state.offsetErrors)")
            try expect(state.resynchronizations >= 1)
            try expectEqual(state.programmeService, "RECOVER")
            try expectEqual(state.validGroups, 4)
        },
        TestCase(name: "RDS rejects mismatched C prime PI and isolated A syndromes") {
            let blockA = rdsTestBlock(0x1234, offset: rdsTestOffsetA)
            let partial = try rdsTestDecode(rdsTestWaveform(rdsTestStream([blockA])))
            try expectEqual(partial.validBlocks, 1)
            try expect(!partial.isSynchronized)
            try expect(partial.programmeIdentification == nil)
            var group = rdsTestGroup0(b: rdsTestPS0BBWords[0], text: "AB")
            group.replaceSubrange(52..<78, with: rdsTestBlock(0xFF01, offset: rdsTestOffsetCPrime))
            let invalid = try rdsTestDecode(rdsTestWaveform(rdsTestStream([group])))
            try expectEqual(invalid.validGroups, 0)
            try expect(!invalid.isSynchronized)
            try expect(invalid.programmeIdentification == nil)
        },
        TestCase(name: "RDS finds a complete group that overlaps a false A candidate") {
            // These nine bits plus the first 17 bits of the PI block form
            // another valid A word, 0x1562468.
            let prefix = rdsTestBits(0xAB, count: 9)
            try expectEqual(RDSBlock(word: 0x1562468)?.offset, .a)
            let groups = [prefix] + rdsTestGroup0Cycle("OVERLAP")
            let state = try rdsTestDecode(rdsTestWaveform(rdsTestStream(groups)))
            try expectEqual(state.programmeService, "OVERLAP")
            try expectEqual(state.validGroups, 4)
        },
        TestCase(name: "RDS survives phase inversion and arbitrary sample phase") {
            let groups = rdsTestGroup0Cycle("INVERT")
            let state = try rdsTestDecode(rdsTestWaveform(
                rdsTestStream(groups), phaseOffset: 0.73, inverted: true
            ))
            try expectEqual(state.programmeService, "INVERT")
            try expectEqual(state.validGroups, 4)
            try expectEqual(state.blockErrors, 0)
        },
        TestCase(name: "RDS tracks positive and negative symbol clock drift") {
            let groups = rdsTestGroup0Cycle("DRIFT")
            for scale in [1.008, 0.992] {
                let state = try rdsTestDecode(rdsTestWaveform(
                    rdsTestStream(groups, repetitions: 2), clockScale: scale
                ))
                try expectEqual(state.programmeService, "DRIFT", "Clock scale \(scale)")
                try expect(state.validGroups >= 4, "Clock scale \(scale), groups: \(state.validGroups)")
                try expect(state.blockErrors < 8, "Clock scale \(scale), errors: \(state.blockErrors)")
            }
        },
        TestCase(name: "RDS truncated group is counted and never published") {
            let group = rdsTestGroup0(text: "TRUNC")
            var bits = rdsTestPreamble
            bits.append(contentsOf: group.prefix(3 * 26))
            let decoder = RDSDecoder()
            let waveform = rdsTestWaveform(bits)
            _ = decoder.process(baseband: waveform, sampleRate: 4_750)
            let state = decoder.finish()
            try expectEqual(state.validGroups, 0)
            try expectEqual(state.incompleteGroups, 1)
            try expect(state.programmeService == nil)
            try expect(!state.isSynchronized)
        },
        TestCase(name: "RDS keeps a valid incoming group when the previous lock expires") {
            let first = rdsTestGroup0(text: "AB")
            let next = rdsTestGroup0(pi: 0x5A16, text: "CD")
            // Four group periods are 416 bits. The timeout falls inside D,
            // C, B, A or the first few bits of a new sliding candidate.
            for count in [313, 339, 365, 391, 415] {
                let filler = (0..<count).map { rdsTestPreamble[$0 % rdsTestPreamble.count] }
                let waveform = rdsTestWaveform(rdsTestStream([first, filler, next]))
                let state = try rdsTestDecode(waveform, chunkLengths: [17, 1_001, 3, 56])
                try expectEqual(state.validGroups, 2, "Filler length \(count)")
                try expectEqual(state.programmeIdentification, 0x5A16)
                try expectEqual(state.incompleteGroups, 0)
                try expect(state.isSynchronized)
            }
        },
        TestCase(name: "RDS rejects repeated malformed groups and drops partial text across lock loss") {
            let stored = rdsTestGroup0Cycle("RADIO") + [rdsTestGroup2(segment: 0, text: "OLD\r")]
            let ps = rdsTestGroup0Cycle("LIVE FM")
            let prefix = [ps[0], rdsTestGroup2(segment: 0, text: "LIVE")]
            let suffix = Array(ps.dropFirst()) + [rdsTestGroup2(segment: 1, text: " FM\r")]
            let bad = rdsTestGroup0(pi: 0xFF01, text: "XX", corruptBlock: 3, corruptCheckBit: 0)
            let interrupted = stored + prefix + Array(repeating: bad, count: 6)
            let lost = try rdsTestDecode(rdsTestWaveform(rdsTestStream(interrupted)))
            try expect(!lost.isSynchronized)
            try expect(lost.crcErrors >= 6)
            try expectEqual(lost.validGroups, 7)
            try expectEqual(lost.programmeIdentification, 0x1234)
            try expect((lost.updateAge.group ?? 0) > 0.5)
            let resumed = try rdsTestDecode(rdsTestWaveform(rdsTestStream(interrupted + suffix)))
            try expect(resumed.isSynchronized)
            try expectEqual(resumed.programmeService, "RADIO")
            try expectEqual(resumed.radiotext, "OLD")
            let fresh = try rdsTestDecode(rdsTestWaveform(rdsTestStream(interrupted + suffix + prefix)))
            try expectEqual(fresh.programmeService, "LIVE FM")
            try expectEqual(fresh.radiotext, "LIVE FM")

            let decoder = RDSDecoder()
            _ = decoder.process(baseband: rdsTestWaveform(rdsTestStream(prefix)), sampleRate: 4_750)
            _ = decoder.finish()
            let restarted = decoder.process(baseband: rdsTestWaveform(rdsTestStream(suffix)), sampleRate: 4_750)
            try expectEqual(restarted?.validGroups, 6)
            try expect(restarted?.programmeService == nil)
            try expect(restarted?.radiotext == nil)
        },
        TestCase(name: "RDS PS and RT repetition is stable and refreshes update age") {
            let ps = rdsTestGroup0Cycle("REPEAT")
            let rt = rdsTestGroup2Cycle(String(repeating: "R", count: 64))
            let decoder = RDSDecoder()
            var bits = rdsTestStream(ps)
            bits.removeLast(rdsTestTrailer.count)
            bits.append(contentsOf: rdsTestStream(rt))
            guard var state = decoder.process(baseband: rdsTestWaveform(bits), sampleRate: 4_750) else {
                throw TestFailure("Initial RDS stream rejected")
            }
            try expectEqual(state.programmeService, "REPEAT")
            try expectEqual(state.radiotext, String(repeating: "R", count: 64))
            let initialPSAge = state.updateAge.programmeService
            let initialRTAge = state.updateAge.radiotext
            state = decoder.process(baseband: [Float](repeating: 0, count: 4_750), sampleRate: 4_750)
                ?? RDSState()
            try expect(!state.isSynchronized)
            try expectNear(state.updateAge.programmeService ?? -1, (initialPSAge ?? -1) + 1, tolerance: 0.02)
            try expectNear(state.updateAge.radiotext ?? -1, (initialRTAge ?? -1) + 1, tolerance: 0.02)
            state = decoder.process(baseband: rdsTestWaveform(rdsTestStream(ps)), sampleRate: 4_750)
                ?? RDSState()
            try expectEqual(state.programmeService, "REPEAT")
            try expect(state.isSynchronized)
            try expectNear(state.updateAge.programmeService ?? -1, 0, tolerance: 0.02)
            state = decoder.process(baseband: rdsTestWaveform(rdsTestStream(rt)), sampleRate: 4_750)
                ?? RDSState()
            try expectEqual(state.radiotext, String(repeating: "R", count: 64))
            try expectNear(state.updateAge.radiotext ?? -1, 0, tolerance: 0.02)
        },
        TestCase(name: "RDS decodes noisy real and complex baseband input") {
            let groups = rdsTestGroup0Cycle("NOISY")
            let realState = try rdsTestDecode(rdsTestWaveform(
                rdsTestStream(groups, repetitions: 3), noise: 0.5
            ))
            try expectEqual(realState.programmeService, "NOISY")
            try expect(realState.validGroups >= 8)

            let complexState = try rdsTestDecode(
                rdsTestWaveform(rdsTestStream(groups, repetitions: 2), noise: 0.3, complexPhase: 1.2),
                complex: true
            )
            try expectEqual(complexState.programmeService, "NOISY")
            try expectEqual(complexState.validGroups, 8)
            try expectEqual(complexState.blockErrors, 0)
        },
        TestCase(name: "RDS decodes constant-phase filtered complex BPSK") {
            let pi: UInt16 = 0x4A31
            let psBytes = rdsTestTextBytes("RDSTAP", count: 8)
            let ps = (0..<4).map { segment in
                rdsTestGroup0(
                    pi: pi, b: rdsTestPS0ABWords[segment],
                    text: String(decoding: psBytes[(segment * 2)..<(segment * 2 + 2)], as: UTF8.self),
                )
            }
            let rtBytes = rdsTestTextBytes("Native 57 kHz RDS", count: 32)
            let rt = (0..<16).map { segment in
                rdsTestGroup2(
                    pi: pi, segment: segment,
                    text: String(decoding: rtBytes[(segment * 2)..<(segment * 2 + 2)], as: UTF8.self),
                    versionB: true
                )
            }
            let groups = ps + rt
            let rate = 96_000.0
            let realWideband = rdsTestWaveform(rdsTestStream(groups, repetitions: 3), sampleRate: rate, phaseOffset: 0)
            let multiplex = realWideband.enumerated().map { index, sample -> Float in
                let time = Double(index) / rate
                let audio = 0.1 * cos(2 * Double.pi * 1_000 * time) + 0.06 * cos(2 * Double.pi * 3_000 * time)
                let pilot = 0.1 * cos(2 * Double.pi * 19_000 * time)
                let difference = 0.05 * cos(2 * Double.pi * 38_000 * time)
                let rds = 0.15 * Double(sample) * cos(2 * Double.pi * 57_000 * time + 0.4)
                return Float(audio + pilot + difference + rds)
            }
            let tap = RDSTap()
            tap.process(multiplex, sampleRate: rate)
            let state = tap.state
            try expectEqual(state.programmeService, "RDSTAP", "State: \(state)")
            try expectEqual(state.radiotext, "Native 57 kHz RDS", "State: \(state)")
            try expect(state.validGroups >= 30, "State: \(state)")
            try expectEqual(state.blockErrors, 0, "State: \(state)")
        },
        TestCase(name: "RDS state is invariant across uneven sample chunks") {
            let groups = rdsTestGroup0Cycle("CHUNK")
            let waveform = rdsTestWaveform(rdsTestStream(groups, repetitions: 2))
            let whole = try rdsTestDecode(waveform)
            let split = try rdsTestDecode(waveform, chunkLengths: [1, 7, 31, 1_003, 66, 8_191])
            try expectEqual(split, whole)
        },
        TestCase(name: "RDS tracks residual carrier with fractional samples per symbol") {
            let rate = 11_025.0
            let bits = rdsTestStream(rdsTestGroup0Cycle("OFFSET"), repetitions: 2)
            for offsetHz in [-17.0, 23.0] {
                let waveform = rdsTestWaveform(bits, sampleRate: rate, noise: 0.25,
                                                complexPhase: 1.56, offsetHz: offsetHz)
                let state = try rdsTestDecode(waveform, sampleRate: rate, complex: true,
                                              chunkLengths: [2, 48, 700, 6_222])
                try expectEqual(state.programmeService, "OFFSET")
                try expectEqual(state.validGroups, 8)
            }
        },
        TestCase(name: "RDS noise produces candidate blocks without lock or metadata") {
            var seed: UInt64 = 0xA5D7_E6B8
            let noise = (0..<95_000).map { _ in Float(rdsTestNoise(&seed)) }
            let state = try rdsTestDecode(noise, complex: true)
            try expect(state.validBlocks > 0)
            try expectEqual(state.validGroups, 0)
            try expect(!state.isSynchronized)
            try expect(state.programmeIdentification == nil)
            try expect(state.programmeService == nil)
            try expect(state.radiotext == nil)
        },
        TestCase(name: "RDS PI change clears previous station metadata") {
            let first = rdsTestGroup0Cycle("OLDPI")
            let second = rdsTestGroup2(pi: 0xABCD, segment: 0, text: "NEW")
            var bits = rdsTestStream(first)
            bits.removeLast(rdsTestTrailer.count)
            bits.append(contentsOf: rdsTestStream([second]))
            let state = try rdsTestDecode(rdsTestWaveform(bits))
            try expectEqual(state.programmeIdentification, 0xABCD)
            try expect(state.programmeService == nil)
            try expect(state.radiotext == nil)
            try expectEqual(state.programmeTypeCode, 5)
            try expect(state.musicSpeech == nil)
        },
        TestCase(name: "RDS invalid input reset and silence do not leave stale state") {
            let decoder = RDSDecoder()
            let groups = rdsTestGroup0Cycle("RESET")
            let waveform = rdsTestWaveform(rdsTestStream(groups))
            _ = decoder.process(baseband: waveform, sampleRate: 4_750)
            try expect(decoder.process(baseband: [.nan], sampleRate: 4_750) == nil)
            try expectEqual(decoder.finish(), RDSState())
            let fresh = decoder.process(baseband: waveform, sampleRate: 4_750)
            try expectEqual(fresh?.programmeService, "RESET")
            _ = decoder.process(baseband: waveform, sampleRate: 4_750)
            try expect(decoder.process(complex: [1, 2, 3], sampleRate: 4_750) == nil)
            try expect(decoder.process(baseband: waveform, sampleRate: 4_749) == nil)
            decoder.reset()
            try expectEqual(decoder.finish(), RDSState())
            let silence = try rdsTestDecode([Float](repeating: 0, count: 20_000))
            try expectEqual(silence.validGroups, 0)
            try expect(!silence.isSynchronized)
        }
    ]
}

private func broadcastRecoveryTests() -> [TestCase] {
    [
        TestCase(name: "RDS broadcast repairs low-confidence differential reversals with independent CRC words") {
            let bits = rdsTestStream(rdsTestGroup0Cycle("FADETEST"))
            let clean = rdsTestWaveform(bits)
            var faded = clean
            // One erroneous absolute symbol flips two adjacent differential bits.
            // Damage B and D, then a PI symbol on the next, already locked group.
            for symbol in [26 + 12, 78 + 7, 104 + 10] {
                let start = (rdsTestPreamble.count + symbol) * 4
                for index in start..<(start + 4) { faded[index] *= -0.08 }
            }
            let decoder = RDSDecoder(broadcast: true)
            let actual = decoder.process(baseband: faded, sampleRate: 4_750)
            try expectEqual(actual?.validGroups, 4)
            try expectEqual(actual?.correctedGroups, 2)
            try expectEqual(actual?.correctedBlocks, 3)
            try expectEqual(actual?.programmeIdentification, 0x1234)
            try expectEqual(actual?.programmeService, "FADETEST")
            decoder.reset()
            let original = decoder.process(baseband: clean, sampleRate: 4_750)
            try expectEqual(original?.correctedBlocks, 0)
            try expectEqual(original?.programmeService, actual?.programmeService)
            let strict = try rdsTestDecode(faded)
            try expectEqual(strict.validGroups, 2)
        },
        TestCase(name: "RDS broadcast rejects untrusted PI, strong errors and excessive weak repairs") {
            let bits = rdsTestStream([rdsTestGroup0(text: "AB")])
            for (symbols, amplitude) in [([8], -0.08), ([35], -1.0), ([35, 60, 90], -0.08)] {
                var corrupt = rdsTestWaveform(bits)
                for symbol in symbols {
                    let start = (rdsTestPreamble.count + symbol) * 4
                    for index in start..<(start + 4) { corrupt[index] *= Float(amplitude) }
                }
                let state = RDSDecoder(broadcast: true).process(baseband: corrupt, sampleRate: 4_750)
                try expectEqual(state?.validGroups, 0)
                try expectEqual(state?.programmeIdentification, nil)
            }
        },
        TestCase(name: "RDS broadcast repairs only a locked PI at the expected phase in noisy IQ") {
            let known = rdsTestGroup0Cycle("SAMECALL")
            // The other station transmits a valid group with the same PS segment
            // address. Its faded PI must not supply text or move the lock.
            let other = rdsTestGroup0(pi: 0x5678, b: rdsTestPS0ABWords[1], text: "XX")
            for (second, slip, accepted) in [(known[1], 0, true), (other, 0, false), (known[1], 1, false)] {
                let pad = [UInt8](repeating: 1, count: slip)
                let bits = rdsTestStream([known[0], pad + second, known[2], known[3]])
                var iq = rdsTestWaveform(bits, noise: 0.12, complexPhase: 0.7, offsetHz: 0.9)
                let start = (rdsTestPreamble.count + 104 + slip + 10) * 8
                for index in start..<(start + 8) { iq[index] *= -0.1 }
                let decoder = RDSDecoder(broadcast: true)
                let state = decoder.process(complex: iq, sampleRate: 4_750)
                try expectEqual(state?.validGroups, accepted ? 4 : 3)
                try expectEqual(state?.correctedGroups, accepted ? 1 : 0)
                try expectEqual(state?.programmeIdentification, 0x1234)
                try expectEqual(state?.programmeService, accepted ? "SAMECALL" : nil)
            }
        },
        TestCase(name: "RDS broadcast noise and changing station IDs never combine into station text") {
            let decoder = RDSDecoder(broadcast: true)
            var seed: UInt64 = 0x6C1DA7F3
            for _ in 0..<16 {
                let noise = (0..<47_500).map { _ in Float(rdsTestNoise(&seed)) }
                let state = decoder.process(complex: noise, sampleRate: 4_750)
                try expectEqual(state?.validGroups, 0)
                try expectEqual(state?.programmeIdentification, nil)
                try expectEqual(state?.programmeService, nil)
            }
            decoder.reset()
            let groups = (0..<64).map { index in
                rdsTestGroup0(pi: UInt16(0x1200 + index), b: rdsTestPS0ABWords[index % 4], text: "XX")
            }
            let samples = rdsTestWaveform(rdsTestStream(groups), complexPhase: 1.2, offsetHz: 1.5)
            let result = decoder.process(complex: samples, sampleRate: 4_750)
            try expectEqual(result?.validGroups, 64)
            try expectEqual(result?.programmeIdentification, 0x123F)
            try expectEqual(result?.programmeService, nil)
            try expectEqual(result?.radiotext, nil)
        }
    ]
}
