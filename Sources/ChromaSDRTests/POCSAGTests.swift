import ChromaSDRCore
import Foundation

package enum POCSAGFixture {
    static let sampleRate = 48_000.0
    static let syncWord: UInt32 = 0x7cd2_15d8
    static let idleWord: UInt32 = 0x7a89_c197
    static let numericAlphabet = Array("0123456789*U -)(")

    static func wordBits(_ word: UInt32) -> [UInt8] {
        (0..<32).map { UInt8((word >> (31 - $0)) & 1) }
    }

    static func preamble(_ count: Int = 576) -> [UInt8] {
        (0..<count).map { UInt8($0 % 2 == 0 ? 1 : 0) }
    }

    // Independent systematic BCH(31,21) encoder followed by the even parity bit.
    static func codeword(data: UInt32) -> UInt32 {
        let shifted = (data & 0x001f_ffff) << 10
        var remainder = shifted
        for bit in stride(from: 30, through: 10, by: -1) {
            if (remainder & (UInt32(1) << bit)) != 0 {
                remainder ^= UInt32(0x769) << (bit - 10)
            }
        }
        let protected = shifted | (remainder & 0x3ff)
        return (protected << 1) | UInt32(protected.nonzeroBitCount & 1)
    }

    static func address(_ ric: UInt32, function: UInt8) -> UInt32 {
        let data = ((ric >> 3) & 0x0003_ffff) << 2 | UInt32(function & 3)
        return codeword(data: data)
    }

    static func message(_ payload: UInt32) -> UInt32 {
        codeword(data: 0x0010_0000 | (payload & 0x000f_ffff))
    }

    static func alphanumeric(_ text: String) -> [UInt32] {
        var bits: [UInt8] = []
        for scalar in text.unicodeScalars {
            let value = UInt8(scalar.value)
            for shift in stride(from: 6, through: 0, by: -1) {
                bits.append((value >> shift) & 1)
            }
        }
        while !bits.count.isMultiple(of: 20) { bits.append(0) }
        return stride(from: 0, to: bits.count, by: 20).map { start in
            var payload: UInt32 = 0
            for bit in bits[start..<start + 20] { payload = (payload << 1) | UInt32(bit) }
            return message(payload)
        }
    }

    static func numeric(_ text: String) -> [UInt32] {
        var bits: [UInt8] = []
        for character in text {
            let value = UInt8(numericAlphabet.firstIndex(of: character) ?? 12)
            for shift in stride(from: 3, through: 0, by: -1) {
                bits.append((value >> shift) & 1)
            }
        }
        while !bits.count.isMultiple(of: 20) {
            for shift in stride(from: 3, through: 0, by: -1) {
                bits.append((UInt8(0x0c) >> shift) & 1)
            }
        }
        return stride(from: 0, to: bits.count, by: 20).map { start in
            var payload: UInt32 = 0
            for bit in bits[start..<start + 20] { payload = (payload << 1) | UInt32(bit) }
            return message(payload)
        }
    }

    static func batch(_ words: [UInt32], preambleBits: Int = 576) -> [UInt8] {
        var bits = preamble(preambleBits)
        bits += wordBits(syncWord)
        for word in words.prefix(8) { bits += wordBits(word) }
        for _ in 0..<max(0, 8 - words.count) { bits += wordBits(idleWord) }
        return bits
    }

    static func transmission(_ batches: [[UInt32]]) -> [UInt8] {
        var bits: [UInt8] = []
        for (index, words) in batches.enumerated() {
            if index == 0 { bits += preamble() }
            bits += wordBits(syncWord)
            for word in words.prefix(8) { bits += wordBits(word) }
            for _ in 0..<max(0, 8 - words.count) { bits += wordBits(idleWord) }
        }
        return bits
    }

    static func alphaBatch(_ text: String, ric: UInt32 = 0x12345, function: UInt8 = 2) -> [UInt32] {
        [address(ric, function: function)] + alphanumeric(text)
    }

    // Two 16-word radio batches. These fixed codewords use LSB-first characters
    // and an independent polynomial long-division BCH encoder. The final call
    // starts in frame 7 and its message straddles the second sync word.
    static func radioBits(corruptWord: Int? = nil) -> [UInt8] {
        var words = [UInt32](repeating: idleWord, count: 34)
        words[0] = syncWord
        words[1] = 0x061a_9662
        words[7] = 0x061a_8514
        words[8] = 0xc261_572c
        words[15] = 0x061a_98b1
        words[16] = 0xe112_93ac
        words[17] = syncWord
        words[18] = 0xfcd9_847a
        words[19] = 0xa0b2_97ec
        words[20] = 0x94b8_030b
        if let corruptWord { words[corruptWord] ^= 0x80 }
        return preamble() + words.flatMap(wordBits) + preamble(16)
    }

    static let radioMessages = [
        POCSAGMessage(address: 100_000, function: 2, format: .toneOnly, text: "", codewordCount: 0),
        POCSAGMessage(address: 100_003, function: 0, format: .numeric, text: "12345", codewordCount: 1),
        POCSAGMessage(address: 100_007, function: 3, format: .alphanumeric, text: "CHROMA SDR", codewordCount: 4)
    ]

    static func discriminator(_ bits: [UInt8], baud: Double, inverted: Bool = false) -> [Float] {
        let period = sampleRate / baud
        let sign: Float = inverted ? -1 : 1
        var samples = [Float](repeating: 0, count: 37)
        for index in 0..<Int(Double(bits.count) * period) {
            let level: Float = bits[Int(Double(index) / period)] == 0 ? 0.55 : -0.55
            let ripple = 0.04 * sin(2 * Double.pi * 2_983 * Double(index) / sampleRate)
            samples.append(level * sign + 0.08 + Float(ripple))
        }
        return samples
    }

    static func audio(
        bits: [UInt8],
        baud: Double,
        markFrequencyHz: Double = 1_200,
        spaceFrequencyHz: Double = 2_200,
        toneOffsetHz: Double = 0,
        amplitude: Double = 0.6,
        noise: Double = 0,
        phase: Double = 0.73,
        leadingSamples: Int = 0,
        trailingSamples: Int = 128
    ) -> [Float] {
        var phase = phase
        var samples = [Float](repeating: 0, count: leadingSamples)
        let samplesPerBit = sampleRate / baud
        for (index, bit) in bits.enumerated() {
            let start = Int((Double(index) * samplesPerBit).rounded())
            let end = Int((Double(index + 1) * samplesPerBit).rounded())
            let frequency = (bit == 1 ? markFrequencyHz : spaceFrequencyHz) + toneOffsetHz
            for _ in start..<end {
                samples.append(Float(amplitude * sin(phase)))
                phase += 2 * Double.pi * frequency / sampleRate
            }
        }
        // Carrier tail gives the streaming discriminator time to drain the final symbol.
        let tailStep = 2 * Double.pi * (markFrequencyHz + toneOffsetHz) / sampleRate
        for _ in 0..<trailingSamples {
            samples.append(Float(amplitude * sin(phase)))
            phase += tailStep
        }
        guard noise > 0 else { return samples }
        var state: UInt64 = 0x9e37_79b9_7f4a_7c15
        return samples.map { sample in
            state = state &* 6_364_136_223_846_793_005 &+ 1
            let value = Double(Int64(state >> 40)) / Double(Int64.max)
            return sample + Float(noise * value)
        }
    }

    static func decodeAudio(
        _ samples: [Float],
        baud: POCSAGBaudRate = .baud1200,
        markFrequencyHz: Double = 1_200,
        spaceFrequencyHz: Double = 2_200,
        chunkSize: Int? = nil
    ) throws -> (messages: [POCSAGMessage], statistics: POCSAGStatistics) {
        let decoder = try POCSAGDecoder(
            baudRate: baud,
            markFrequencyHz: markFrequencyHz,
            spaceFrequencyHz: spaceFrequencyHz
        )
        var messages: [POCSAGMessage] = []
        let size = chunkSize ?? max(1, samples.count)
        for start in stride(from: 0, to: samples.count, by: size) {
            let end = min(start + size, samples.count)
            messages += decoder.process(AudioBuffer(samples: Array(samples[start..<end]), sampleRate: sampleRate))
        }
        decoder.finish()
        return (messages, decoder.statistics)
    }
}

public func pocsagTests() -> [TestCase] {
    [
        TestCase(name: "POCSAG direct FM levels track both polarities, baud drift and two radio batches") {
            let bits = POCSAGFixture.radioBits()
            for baud in POCSAGBaudRate.allCases {
                for drift in [0.985, 1.015] {
                    let audio = POCSAGFixture.discriminator(bits, baud: baud.rawValue * drift, inverted: drift < 1)
                    let result = try POCSAGFixture.decodeAudio(audio, baud: baud, chunkSize: 773)
                    try expectEqual(result.messages, POCSAGFixture.radioMessages)
                    try expectEqual(result.statistics.batchesDecoded, 2)
                    try expectEqual(result.statistics.syncWords, 2)
                    try expectEqual(result.statistics.validCodewords, 32)
                    try expectEqual(result.statistics.bchFailures, 0)
                }
            }
        },
        TestCase(name: "POCSAG direct FM discards damaged message and lost batch sync, then reacquires audio FSK") {
            for damaged in [17, 18] {
                let radio = POCSAGFixture.discriminator(POCSAGFixture.radioBits(corruptWord: damaged), baud: 1_200)
                let legacy = POCSAGFixture.audio(bits: POCSAGFixture.batch(POCSAGFixture.alphaBatch("RECOVER")), baud: 1_200)
                let result = try POCSAGFixture.decodeAudio(radio + [Float](repeating: 0, count: 480) + legacy, chunkSize: 913)
                try expectEqual(result.messages.map(\.text), ["", "12345", "RECOVER"])
                try expectEqual(result.statistics.droppedMessages, 1)
                try expectEqual(result.statistics.bchFailures, damaged == 18 ? 1 : 0)
            }
        },
        TestCase(name: "POCSAG direct FM requires a preamble and drops partial messages across silence") {
            let bits = POCSAGFixture.radioBits()
            let clipped = POCSAGFixture.discriminator(Array(bits.dropFirst(576)), baud: 1_200)
            let unframed = try POCSAGFixture.decodeAudio(clipped)
            try expect(unframed.messages.isEmpty)
            let start = POCSAGFixture.discriminator(Array(bits.prefix(576 + 17 * 32)), baud: 1_200)
            let end = POCSAGFixture.discriminator(Array(bits.dropFirst(576 + 17 * 32)), baud: 1_200)
            let result = try POCSAGFixture.decodeAudio(start + [Float](repeating: 0, count: 4_800) + end)
            try expectEqual(result.messages, Array(POCSAGFixture.radioMessages.prefix(2)))
        },
        TestCase(name: "POCSAG BCH and parity codewords extract RIC function and frame address") {
            let words = [POCSAGFixture.idleWord, POCSAGFixture.idleWord,
                         POCSAGFixture.address(0x12341, function: 1), POCSAGFixture.numeric("12345").first!,
                         POCSAGFixture.idleWord, POCSAGFixture.idleWord,
                         POCSAGFixture.idleWord, POCSAGFixture.idleWord]
            let decoder = try POCSAGDecoder()
            let messages = decoder.process(bits: POCSAGFixture.batch(words))
            decoder.finish()
            try expectEqual(messages.count, 1, "statistics=\(decoder.statistics)")
            guard let message = messages.first else { return }
            try expectEqual(message.address, 0x12341)
            try expectEqual(message.function, 1)
            try expectEqual(message.format, .numeric)
            try expectEqual(message.text, "12345")
            try expectEqual(message.codewordCount, 1)
            try expectEqual(decoder.statistics.validCodewords, 8)
            try expectEqual(decoder.statistics.batchesDecoded, 1)
            try expectEqual(decoder.statistics.bchFailures, 0)
            try expectEqual(decoder.statistics.parityFailures, 0)
        },
        TestCase(name: "POCSAG alphanumeric payload assembles across codewords and trims padding only") {
            let text = "  HELLO  WORLD  "
            let decoder = try POCSAGDecoder()
            let messages = decoder.process(bits: POCSAGFixture.batch(POCSAGFixture.alphaBatch(text)))
            decoder.finish()
            try expectEqual(messages.count, 1, "statistics=\(decoder.statistics)")
            guard let message = messages.first else { return }
            try expectEqual(message.format, .alphanumeric)
            try expectEqual(message.text, "  HELLO  WORLD")
            try expect(message.codewordCount >= 6)
        },
        TestCase(name: "POCSAG numeric payload spans codewords and preserves special symbols") {
            let text = "1234567890*U -)("
            let decoder = try POCSAGDecoder()
            let messages = decoder.process(bits: POCSAGFixture.batch(
                [POCSAGFixture.address(0x22222, function: 1)] + POCSAGFixture.numeric(text)
            ))
            decoder.finish()
            try expectEqual(messages.count, 1, "statistics=\(decoder.statistics)")
            try expectEqual(messages.first?.text, text)
            try expectEqual(messages.first?.codewordCount, 4)
        },
        TestCase(name: "POCSAG next address idle and batch end terminate messages exactly once") {
            var batches: [UInt32] = [POCSAGFixture.address(0x10000, function: 2)]
            batches += POCSAGFixture.alphanumeric("ONE")
            batches.append(POCSAGFixture.address(0x10001, function: 1))
            batches += POCSAGFixture.numeric("222")
            batches.append(POCSAGFixture.idleWord)
            batches.append(POCSAGFixture.address(0x10003, function: 2))
            batches += POCSAGFixture.alphanumeric("T")
            let decoder = try POCSAGDecoder()
            let messages = decoder.process(bits: POCSAGFixture.batch(batches))
            decoder.finish()
            decoder.finish()
            try expectEqual(messages.map(\.text), ["ONE", "222", "T"], "statistics=\(decoder.statistics)")
            try expectEqual(messages.map(\.address), [0x10000, 0x10001, 0x10003])
            try expectEqual(decoder.statistics.messages, 3)
            try expectEqual(decoder.statistics.incompleteBatches, 0)
        },
        TestCase(name: "POCSAG tone-only functions zero and three emit without payload") {
            let decoder = try POCSAGDecoder()
            let messages = decoder.process(bits: POCSAGFixture.batch([
                POCSAGFixture.address(0x30000, function: 0),
                POCSAGFixture.address(0x30003, function: 3),
            ]))
            decoder.finish()
            try expectEqual(messages.count, 2)
            try expectEqual(messages.map(\.format), [.toneOnly, .toneOnly])
            try expectEqual(messages.map(\.function), [0, 3])
            try expect(messages.allSatisfy { $0.text.isEmpty && $0.codewordCount == 0 })
        },
        TestCase(name: "POCSAG preamble detection requires 576 bits and tolerates sync without preamble") {
            for count in [0, 575, 576, 640] {
                let decoder = try POCSAGDecoder()
                let messages = decoder.process(bits: POCSAGFixture.batch(
                    POCSAGFixture.alphaBatch("PRE"), preambleBits: count
                ))
                decoder.finish()
                try expectEqual(messages.count, 1, "preamble=\(count), statistics=\(decoder.statistics)")
                try expectEqual(decoder.statistics.preamblesDetected, count >= 576 ? 1 : 0)
            }
        },
        TestCase(name: "POCSAG rejects every single-bit BCH or parity error") {
            let valid = POCSAGFixture.alphanumeric("ERROR CHECK").first!
            for bit in 0..<32 {
                let damaged = valid ^ (UInt32(1) << bit)
                let decoder = try POCSAGDecoder()
                let messages = decoder.process(bits: POCSAGFixture.batch([
                    POCSAGFixture.address(0x40004, function: 2), damaged,
                ]))
                decoder.finish()
                try expect(messages.isEmpty, "bit=\(bit), messages=\(messages)")
                try expectEqual(
                    decoder.statistics.bchFailures + decoder.statistics.parityFailures,
                    1,
                    "bit=\(bit), statistics=\(decoder.statistics)"
                )
            }
        },
        TestCase(name: "POCSAG a bad codeword drops its message and the next address recovers") {
            var damaged = POCSAGFixture.alphanumeric("BAD").first!
            damaged ^= 1 << 17
            let decoder = try POCSAGDecoder()
            let messages = decoder.process(bits: POCSAGFixture.batch([
                POCSAGFixture.address(0x50005, function: 2),
            ] + POCSAGFixture.alphanumeric("PARTIAL") + [damaged,
                POCSAGFixture.address(0x50006, function: 2),
            ] + POCSAGFixture.alphanumeric("FOUND")))
            decoder.finish()
            try expectEqual(messages.map(\.text), ["FOUND"], "statistics=\(decoder.statistics)")
            try expectEqual(decoder.statistics.bchFailures, 1)
            try expectEqual(decoder.statistics.droppedMessages, 1)
        },
        TestCase(name: "POCSAG truncated batches emit nothing and finish accounts once") {
            let full = POCSAGFixture.batch(POCSAGFixture.alphaBatch("TRUNCATED"))
            let prefixes = [576 + 32 + 13, 576 + 32 + 32 + 32 + 11, full.count - 96]
            for count in prefixes {
                let decoder = try POCSAGDecoder()
                let messages = decoder.process(bits: Array(full.prefix(count)))
                decoder.finish()
                decoder.finish()
                try expect(messages.isEmpty, "count=\(count), messages=\(messages)")
                try expectEqual(decoder.statistics.incompleteBatches, 1)
                try expectEqual(decoder.statistics.messages, 0)
            }
        },
        TestCase(name: "POCSAG synchronized batches decode back to back across garbage") {
            let first = POCSAGFixture.alphaBatch("FIRST", ric: 0x60001)
            let second = POCSAGFixture.alphaBatch("SECOND", ric: 0x60002)
            var bits = POCSAGFixture.transmission([first])
            bits += [1, 0, 1, 1, 0, 0, 1, 0, 1, 0, 0, 1, 0, 1, 1, 0, 0, 1, 0]
            bits += POCSAGFixture.transmission([second]).dropFirst(POCSAGFixture.preamble().count)
            let decoder = try POCSAGDecoder()
            let messages = decoder.process(bits: bits)
            decoder.finish()
            try expectEqual(messages.map(\.text), ["FIRST", "SECOND"])
            try expectEqual(decoder.statistics.batchesDecoded, 2)
            try expectEqual(decoder.statistics.syncWords, 2)
        },
        TestCase(name: "POCSAG a sync word inside a partial batch resynchronizes word boundaries") {
            var bits = POCSAGFixture.preamble() + POCSAGFixture.wordBits(POCSAGFixture.syncWord)
            bits += POCSAGFixture.wordBits(POCSAGFixture.address(0x70007, function: 2))
            bits += POCSAGFixture.wordBits(POCSAGFixture.alphanumeric("LOST").first!)
            bits += POCSAGFixture.transmission([POCSAGFixture.alphaBatch("FOUND", ric: 0x70008)])
                .dropFirst(POCSAGFixture.preamble().count)
            let decoder = try POCSAGDecoder()
            let messages = decoder.process(bits: bits)
            decoder.finish()
            try expectEqual(messages.map(\.text), ["FOUND"])
            try expectEqual(decoder.statistics.batchResyncs, 1)
            try expectEqual(decoder.statistics.incompleteBatches, 1)
        },
        TestCase(name: "POCSAG idle preamble and orphan payloads do not invent messages") {
            let decoder = try POCSAGDecoder()
            let messages = decoder.process(bits: POCSAGFixture.batch([
                POCSAGFixture.idleWord,
                POCSAGFixture.message(0x12345),
                POCSAGFixture.idleWord,
            ]))
            decoder.finish()
            try expect(messages.isEmpty)
            try expectEqual(decoder.statistics.idleCodewords, 7)
            try expectEqual(decoder.statistics.orphanMessageCodewords, 1)
        },
        TestCase(name: "POCSAG overlong messages are dropped within the configured bound") {
            let decoder = try POCSAGDecoder(maximumMessageCodewords: 2)
            let long = POCSAGFixture.alphanumeric("THIS MESSAGE IS TOO LONG")
            try expect(long.count > 2)
            let messages = decoder.process(bits: POCSAGFixture.transmission([
                [POCSAGFixture.address(0x90009, function: 2)] + long,
                POCSAGFixture.alphaBatch("OK", ric: 0x9000a),
            ]))
            decoder.finish()
            try expectEqual(messages.map(\.text), ["OK"])
            try expectEqual(decoder.statistics.overlongMessages, 1)
            try expectEqual(decoder.statistics.droppedMessages, 1)
        },
        TestCase(name: "POCSAG decodes 512 1200 and 2400 baud from 48 kHz mono audio") {
            for baud in POCSAGBaudRate.allCases {
                let bits = POCSAGFixture.batch(POCSAGFixture.alphaBatch("BAUD \(Int(baud.rawValue))"))
                let samples = POCSAGFixture.audio(bits: bits, baud: baud.rawValue, leadingSamples: 37)
                let result = try POCSAGFixture.decodeAudio(samples, baud: baud, chunkSize: 997)
                try expectEqual(result.messages.count, 1, "baud=\(baud), statistics=\(result.statistics)")
                try expectEqual(result.messages.first?.text, "BAUD \(Int(baud.rawValue))")
                try expectEqual(result.statistics.bchFailures, 0)
                try expectEqual(result.statistics.parityFailures, 0)
            }
        },
        TestCase(name: "POCSAG audio tolerates tone offsets and deterministic noise at every baud rate") {
            for baud in POCSAGBaudRate.allCases {
                for offset in [-35.0, 35.0] {
                    let bits = POCSAGFixture.batch(POCSAGFixture.alphaBatch("NOISY \(Int(baud.rawValue))"))
                    let samples = POCSAGFixture.audio(
                        bits: bits, baud: baud.rawValue, toneOffsetHz: offset, noise: 0.015
                    )
                    let result = try POCSAGFixture.decodeAudio(samples, baud: baud, chunkSize: 733)
                    try expectEqual(result.messages.count, 1, "baud=\(baud), offset=\(offset), statistics=\(result.statistics)")
                    try expectEqual(result.messages.first?.text, "NOISY \(Int(baud.rawValue))")
                }
            }
        },
        TestCase(name: "POCSAG audio clock recovery tracks plus and minus 1.5 percent drift") {
            for baud in POCSAGBaudRate.allCases {
                for scale in [0.985, 1.015] {
                    let bits = POCSAGFixture.batch(POCSAGFixture.alphaBatch("DRIFT \(Int(baud.rawValue))"))
                    let samples = POCSAGFixture.audio(
                        bits: bits,
                        baud: baud.rawValue * scale,
                        toneOffsetHz: scale < 1 ? -12 : 12,
                        noise: 0.005
                    )
                    let result = try POCSAGFixture.decodeAudio(samples, baud: baud, chunkSize: 509)
                    try expectEqual(result.messages.count, 1, "baud=\(baud), scale=\(scale), statistics=\(result.statistics)")
                    try expectEqual(result.messages.first?.text, "DRIFT \(Int(baud.rawValue))")
                }
            }
        },
        TestCase(name: "POCSAG configurable mark and space tones decode numeric audio") {
            let bits = POCSAGFixture.batch([
                POCSAGFixture.address(0xa0001, function: 1),
            ] + POCSAGFixture.numeric("8675309"))
            let samples = POCSAGFixture.audio(
                bits: bits, baud: 1_200, markFrequencyHz: 1_800, spaceFrequencyHz: 3_000
            )
            let result = try POCSAGFixture.decodeAudio(
                samples, markFrequencyHz: 1_800, spaceFrequencyHz: 3_000, chunkSize: 1_003
            )
            try expectEqual(result.messages.count, 1, "statistics=\(result.statistics)")
            try expectEqual(result.messages.first?.text, "8675309")
        },
        TestCase(name: "POCSAG audio output is invariant to one-sample and uneven chunks") {
            let samples = POCSAGFixture.audio(
                bits: POCSAGFixture.batch(POCSAGFixture.alphaBatch("CHUNKS")), baud: 1_200
            )
            let reference = try POCSAGFixture.decodeAudio(samples, chunkSize: samples.count)
            try expectEqual(reference.messages.count, 1)
            for size in [1, 7, 31, 39, 40, 41, 997, 4_096] {
                let split = try POCSAGFixture.decodeAudio(samples, chunkSize: size)
                try expectEqual(split.messages, reference.messages, "chunkSize=\(size)")
                try expectEqual(split.statistics.bchFailures, reference.statistics.bchFailures)
                try expectEqual(split.statistics.parityFailures, reference.statistics.parityFailures)
                try expectEqual(split.statistics.batchesDecoded, reference.statistics.batchesDecoded)
            }
        },
        TestCase(name: "POCSAG statistics count audio-derived bits once and invariantly across chunks") {
            let samples = POCSAGFixture.audio(
                bits: POCSAGFixture.batch(POCSAGFixture.alphaBatch("BIT COUNT")), baud: 1_200
            )
            let whole = try POCSAGFixture.decodeAudio(samples, chunkSize: samples.count)
            let split = try POCSAGFixture.decodeAudio(samples, chunkSize: 997)
            try expect(whole.statistics.bitsProcessed >= 64)
            try expectEqual(whole.statistics.bitsProcessed, split.statistics.bitsProcessed)
            try expectEqual(whole.statistics.samplesProcessed, UInt64(samples.count))
            try expect(whole.statistics.bitsProcessed <= UInt64(samples.count))

            let rawBits = POCSAGFixture.batch(POCSAGFixture.alphaBatch("RAW COUNT"))
            let decoder = try POCSAGDecoder()
            _ = decoder.process(bits: rawBits)
            try expectEqual(decoder.statistics.bitsProcessed, UInt64(rawBits.count))
        },
        TestCase(name: "POCSAG carrier loss discards a partial batch and reacquires the next burst") {
            let first = POCSAGFixture.batch(POCSAGFixture.alphaBatch("LOST"))
            let second = POCSAGFixture.batch(POCSAGFixture.alphaBatch("FOUND", ric: 0xb0002))
            var samples = POCSAGFixture.audio(
                bits: Array(first.prefix(700)), baud: 1_200, trailingSamples: 0
            )
            samples += [Float](repeating: 0, count: 4_000)
            samples += POCSAGFixture.audio(bits: second, baud: 1_200)
            let result = try POCSAGFixture.decodeAudio(samples, chunkSize: 811)
            try expectEqual(result.messages.map(\.text), ["FOUND"], "statistics=\(result.statistics)")
            try expectEqual(result.statistics.incompleteBatches, 1)
        },
        TestCase(name: "POCSAG silence and deterministic noise produce no messages") {
            let silence = try POCSAGFixture.decodeAudio([Float](repeating: 0, count: 48_000), chunkSize: 4_096)
            var state: UInt64 = 0x1234_5678_9abc_def0
            let noise = (0..<48_000).map { _ -> Float in
                state = state &* 6_364_136_223_846_793_005 &+ 1
                return Float(Int64(state >> 40)) / Float(Int64.max) * 0.7
            }
            let noisy = try POCSAGFixture.decodeAudio(noise, chunkSize: 4_096)
            try expect(silence.messages.isEmpty && noisy.messages.isEmpty)
            try expectEqual(noisy.statistics.messages, 0)
        },
        TestCase(name: "POCSAG reset clears statistics and partial state before a valid burst") {
            let decoder = try POCSAGDecoder()
            _ = decoder.process(bits: Array(POCSAGFixture.batch(POCSAGFixture.alphaBatch("RESET")).prefix(800)))
            decoder.reset()
            try expectEqual(decoder.statistics, POCSAGStatistics())
            let messages = decoder.process(bits: POCSAGFixture.batch(POCSAGFixture.alphaBatch("AFTER")))
            decoder.finish()
            try expectEqual(messages.map(\.text), ["AFTER"])
            try expectEqual(decoder.statistics.incompleteBatches, 0)
        },
        TestCase(name: "POCSAG invalid audio and raw bits reset cleanly and later audio decodes") {
            let decoder = try POCSAGDecoder()
            _ = decoder.process(AudioBuffer(samples: [0, 1], sampleRate: 44_100))
            _ = decoder.process(AudioBuffer(samples: [0, .nan], sampleRate: 48_000))
            _ = decoder.process(AudioBuffer(samples: [0, .infinity], sampleRate: 48_000))
            _ = decoder.process(AudioBuffer(samples: [0, 1], sampleRate: 48_000, channelLayout: .stereo))
            _ = decoder.process(bits: [0, 1, 2])
            try expectEqual(decoder.statistics, POCSAGStatistics())
            let samples = POCSAGFixture.audio(
                bits: POCSAGFixture.batch(POCSAGFixture.alphaBatch("VALID")), baud: 1_200
            )
            let messages = decoder.process(AudioBuffer(samples: samples, sampleRate: 48_000))
            decoder.finish()
            try expectEqual(messages.map(\.text), ["VALID"])
        },
        TestCase(name: "POCSAG rejects invalid tone and message-bound configuration") {
            for frequency in [0.0, -1.0, 24_000.0, .nan, .infinity] {
                do {
                    _ = try POCSAGDecoder(markFrequencyHz: frequency)
                    throw TestFailure("Expected invalid mark frequency \(frequency)")
                } catch is POCSAGConfigurationError {}
                do {
                    _ = try POCSAGDecoder(spaceFrequencyHz: frequency)
                    throw TestFailure("Expected invalid space frequency \(frequency)")
                } catch is POCSAGConfigurationError {}
            }
            do {
                _ = try POCSAGDecoder(markFrequencyHz: 1_200, spaceFrequencyHz: 1_200)
                throw TestFailure("Expected identical-tone rejection")
            } catch is POCSAGConfigurationError {}
            for (mark, space) in [(1.0, 3.0), (Double.leastNonzeroMagnitude, 1.0)] {
                do {
                    _ = try POCSAGDecoder(markFrequencyHz: mark, spaceFrequencyHz: space)
                    throw TestFailure("Expected impractical-tone rejection for \(mark)/\(space)")
                } catch let error as POCSAGConfigurationError {
                    guard case .impracticalTonePair = error else {
                        throw TestFailure("Expected impracticalTonePair, got \(error)")
                    }
                }
            }
            for limit in [0, -1, 4_097] {
                do {
                    _ = try POCSAGDecoder(maximumMessageCodewords: limit)
                    throw TestFailure("Expected invalid message limit \(limit)")
                } catch is POCSAGConfigurationError {}
            }
        },
        TestCase(name: "POCSAG progress is bounded monotonic and reaches completion") {
            let decoder = try POCSAGDecoder()
            var values: [Double] = []
            let samples = POCSAGFixture.audio(
                bits: POCSAGFixture.batch(POCSAGFixture.alphaBatch("PROGRESS")), baud: 1_200
            )
            _ = decoder.process(AudioBuffer(samples: samples, sampleRate: 48_000)) { values.append($0) }
            decoder.finish()
            try expectEqual(values.first, 0)
            try expectEqual(values.last, 1)
            try expect(zip(values, values.dropFirst()).allSatisfy { $0 <= $1 })
            try expect(values.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 })
            var emptyProgress: [Double] = []
            _ = decoder.process(AudioBuffer(samples: [], sampleRate: 48_000)) { emptyProgress.append($0) }
            try expectEqual(emptyProgress, [0, 1])
        }
    ]
}
