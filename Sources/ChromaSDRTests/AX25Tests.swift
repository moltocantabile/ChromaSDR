import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import CryptoKit
import Foundation

private enum AX25Fixture {
    static let sampleRate = 48_000.0

    static func address(_ text: String, repeated: Bool = false) -> [UInt8] {
        let parts = text.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let call = String(parts[0]).uppercased()
        let ssid = parts.count == 2 ? Int(parts[1]) ?? 0 : 0
        var bytes = Array(call.utf8.prefix(6)).map { $0 << 1 }
        while bytes.count < 6 { bytes.append(0x40) }
        bytes.append(UInt8((ssid & 0x0f) << 1 | 0x60 | (repeated ? 0x80 : 0)))
        return bytes
    }

    static func crc(_ bytes: [UInt8]) -> UInt16 {
        var value: UInt16 = 0xffff
        for byte in bytes {
            value ^= UInt16(byte)
            for _ in 0..<8 {
                let low = value & 1
                value >>= 1
                if low != 0 { value ^= 0x8408 }
            }
        }
        return ~value
    }

    static func frame(
        source: String = "N0CALL",
        destination: String = "APRS",
        repeaters: [String] = [],
        repeated: Set<String> = [],
        control: UInt8 = 0x03,
        pid: UInt8? = 0xf0,
        information: [UInt8]
    ) -> Data {
        var bytes: [UInt8] = address(destination)
        bytes += address(source)
        for repeater in repeaters {
            bytes += address(repeater, repeated: repeated.contains(repeater))
        }
        if repeaters.isEmpty { bytes[13] |= 1 } else { bytes[bytes.count - 1] |= 1 }
        bytes.append(control)
        if let pid { bytes.append(pid) }
        bytes += information
        let checksum = crc(bytes)
        bytes.append(UInt8(truncatingIfNeeded: checksum))
        bytes.append(UInt8(truncatingIfNeeded: checksum >> 8))
        return Data(bytes)
    }

    static func byteBits(_ byte: UInt8) -> [UInt8] {
        (0..<8).map { UInt8((byte >> $0) & 1) }
    }

    static func stuff(_ bits: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        var ones = 0
        for bit in bits {
            result.append(bit)
            ones = bit == 1 ? ones + 1 : 0
            if ones == 5 {
                result.append(0)
                ones = 0
            }
        }
        return result
    }

    static func flags(_ count: Int, sharedZero: Bool = false) -> [UInt8] {
        var bits: [UInt8] = []
        for index in 0..<count {
            let flag = byteBits(0x7e)
            bits += sharedZero && index > 0 ? Array(flag.dropFirst()) : flag
        }
        return bits
    }

    static func wireBits(_ frame: Data, flags sharedFlags: Bool = false) -> [UInt8] {
        let data = Array(frame).flatMap(byteBits)
        return flags(8, sharedZero: sharedFlags) + stuff(data) + flags(2)
    }

    static func nrzi(_ bits: [UInt8], initialLevel: Bool = true) -> [Bool] {
        var level = initialLevel
        return bits.map { bit in
            if bit == 0 { level.toggle() }
            return level
        }
    }

    static func audio(
        levels: [Bool],
        baud: Double = 1_200,
        toneOffsetHz: Double = 0,
        amplitude: Double = 0.6,
        phase: Double = 0.73,
        leadingSamples: Int = 0
    ) -> [Float] {
        var phase = phase
        var samples = [Float](repeating: 0, count: leadingSamples)
        let samplesPerBit = sampleRate / baud
        for (index, level) in levels.enumerated() {
            let start = Int((Double(index) * samplesPerBit).rounded())
            let end = Int((Double(index + 1) * samplesPerBit).rounded())
            let frequency = (level ? 1_200.0 : 2_200.0) + toneOffsetHz
            for _ in start..<end {
                samples.append(Float(amplitude * sin(phase)))
                phase += 2 * Double.pi * frequency / sampleRate
            }
        }
        return samples
    }

    static func packetAudio(
        _ frame: Data,
        baud: Double = 1_200,
        toneOffsetHz: Double = 0,
        leadingSamples: Int = 0,
        amplitude: Double = 0.6
    ) -> [Float] {
        audio(levels: nrzi(wireBits(frame)), baud: baud, toneOffsetHz: toneOffsetHz,
              amplitude: amplitude, leadingSamples: leadingSamples)
    }

    static func decodeAudio(_ samples: [Float], chunkSize: Int) -> (packets: [AX25Packet], statistics: AX25Statistics) {
        let decoder = AX25Decoder()
        var packets: [AX25Packet] = []
        for start in stride(from: 0, to: samples.count, by: chunkSize) {
            let end = min(start + chunkSize, samples.count)
            packets += decoder.process(AudioBuffer(samples: Array(samples[start..<end]), sampleRate: sampleRate))
        }
        decoder.finish()
        return (packets, decoder.statistics)
    }

    static func aprsFrame(text: String = ">Fixture packet") -> Data {
        frame(source: "N0CALL-9", repeaters: ["WIDE1-1", "WIDE2-2"],
              repeated: ["WIDE1-1"], information: Array(Data(text.utf8)) + [0xff, 0xff, 0x7e, 0x00])
    }
}

public func ax25Tests() -> [TestCase] {
    var tests: [TestCase] = [
        TestCase(name: "AX.25 CRC-16 X.25 matches the standard check vector") {
            let check: [UInt8] = Array("123456789".utf8)
            try expectEqual(AX25CRC.compute(check), 0x906e)
            let frame = AX25Fixture.aprsFrame()
            try expect(AX25CRC.isValid(frame))
            var corrupt = frame
            corrupt[corrupt.count - 3] ^= 0x20
            try expect(!AX25CRC.isValid(corrupt))
        },
        TestCase(name: "AX.25 accepts a Data slice and reserves H flags for digipeaters") {
            for endpoint in [6, 13] {
                var frame = AX25Fixture.frame(repeaters: ["WIDE1"], repeated: ["WIDE1"], information: [0x3e])
                frame[endpoint] |= 0x80
                let checksum = AX25Fixture.crc(Array(frame.dropLast(2)))
                frame[frame.endIndex - 2] = UInt8(truncatingIfNeeded: checksum)
                frame[frame.endIndex - 1] = UInt8(checksum >> 8)
                let slice = (Data([0, 1, 2]) + frame).dropFirst(3)
                try expect(AX25CRC.isValid(slice))
                let packet = try AX25Packet.parse(slice)
                try expectEqual(packet.summary, "N0CALL>APRS,WIDE1*:>")
                try expectEqual(packet.frame, frame)
            }
        },
        TestCase(name: "AX.25 explicit NRZI bits unstuff and parse addresses PID and APRS summary") {
            let frame = AX25Fixture.aprsFrame(text: ">Synthetic APRS")
            let decoder = AX25Decoder()
            let packets = decoder.process(nrziBits: AX25Fixture.wireBits(frame))
            try expectEqual(packets.count, 1)
            guard let packet = packets.first else { return }
            try expectEqual(packet.destination, AX25Address(callsign: "APRS", ssid: 0))
            try expectEqual(packet.source, AX25Address(callsign: "N0CALL", ssid: 9))
            try expectEqual(packet.repeaters, [
                AX25Address(callsign: "WIDE1", ssid: 1, hasBeenRepeated: true),
                AX25Address(callsign: "WIDE2", ssid: 2)
            ])
            try expectEqual(packet.control, 0x03)
            try expectEqual(packet.pid, 0xf0)
            try expectEqual(Array(packet.information), Array(Data(">Synthetic APRS".utf8)) + [0xff, 0xff, 0x7e, 0])
            try expect(packet.informationText?.hasPrefix(">Synthetic APRS") == true)
            try expectEqual(packet.summary, "N0CALL-9>APRS,WIDE1-1*,WIDE2-2:>Synthetic APRSÿÿ~\\x00")
            try expectEqual(decoder.statistics.validFrames, 1)
            try expectEqual(decoder.statistics.crcFailures, 0)
            try expectEqual(decoder.statistics.bitsProcessed, UInt64(AX25Fixture.wireBits(frame).count))
        },
        TestCase(name: "AX.25 and pager display escape control codes while preserving payload bytes") {
            let raw = "北京👩‍🚀\u{1e}\r\n\t\u{7f}\u{85}\u{2028}\u{2029}\u{202e}"
            let escaped = #"北京👩‍🚀\x1E\r\n\t\x7F\x85\u{2028}\u{2029}\u{202E}"#
            let frame = AX25Fixture.frame(information: Array(raw.utf8))
            let packet = try AX25Packet.parse(frame)
            try expectEqual(packet.summary, "N0CALL>APRS:" + escaped)
            try expectEqual(packet.informationText, raw)
            try expectEqual(packet.information, Data(raw.utf8))
            try expectEqual(packet.frame, frame)
            try expectEqual(packetDisplayText("ALERT\r\n123"), #"ALERT\r\n123"#)
        },
        TestCase(name: "AX.25 accepts shared-zero HDLC flags without empty-frame errors") {
            let frame = AX25Fixture.aprsFrame()
            let decoder = AX25Decoder()
            let packets = decoder.process(nrziBits: AX25Fixture.wireBits(frame, flags: true))
            try expectEqual(packets.count, 1, "statistics=\(decoder.statistics)")
            try expectEqual(decoder.statistics.malformedFrames, 0)
        },
        TestCase(name: "AX.25 requires a complete initial flag and ignores trailing idle flag fragments in audio") {
            let frame = AX25Fixture.frame(information: Array(">anchor".utf8))
            let data = AX25Fixture.stuff(Array(frame).flatMap(AX25Fixture.byteBits))
            let flag = AX25Fixture.flags(1)
            let partial = Array(flag.dropFirst()) + data + flag
            try expect(AX25Decoder().process(nrziBits: partial).isEmpty)
            for (flags, silence) in [(1, 4_800), (2, 0), (2, 4_800)] {
                let wire = AX25Fixture.flags(8) + data + AX25Fixture.flags(flags)
                let audio = AX25Fixture.audio(levels: AX25Fixture.nrzi(wire)) + [Float](repeating: 0, count: silence)
                let result = AX25Fixture.decodeAudio(audio, chunkSize: 127)
                try expectEqual(result.packets.map(\.frame), [frame])
                try expectEqual(result.statistics.incompleteFrames, 0)
            }
        },
        TestCase(name: "AX.25 AFSK 1200 and 2200 Hz decode from 48 kHz mono audio") {
            let frame = AX25Fixture.aprsFrame()
            let result = AX25Fixture.decodeAudio(AX25Fixture.packetAudio(frame, leadingSamples: 37), chunkSize: 997)
            try expectEqual(result.packets.count, 1, "statistics=\(result.statistics)")
            try expectEqual(result.packets.first?.frame, frame)
            try expectEqual(result.statistics.crcFailures, 0)
            try expectEqual(result.statistics.malformedFrames, 0)
        },
        TestCase(name: "AX.25 a bounded filter drain recovers a complete final flag but cannot supply a missing bit") {
            let frame = AX25Fixture.frame(information: Array(">anchor".utf8))
            let wire = AX25Fixture.wireBits(frame).dropLast(8)
            let drain = AudioBuffer(samples: [Float](repeating: 0, count: 40), sampleRate: 48_000)
            for phase in [0.1, 1.5, 3.0, 4.5] {
                let audio = AX25Fixture.audio(levels: AX25Fixture.nrzi(Array(wire)), phase: phase)
                for missing in [0, 1, 8] {
                    let decoder = AX25Decoder()
                    let captured = Array(audio.dropLast(40 * missing))
                    var packets = decoder.process(AudioBuffer(samples: captured, sampleRate: 48_000))
                    packets += decoder.process(drain)
                    decoder.finish()
                    try expectEqual(packets.map(\.frame), missing == 0 ? [frame] : [])
                    try expectEqual(decoder.statistics.incompleteFrames, missing == 0 ? 0 : 1)
                }
            }
        },
        TestCase(name: "AX.25 recovers attenuated space tones after receiver de-emphasis") {
            let frame = AX25Fixture.aprsFrame(text: ">de-emphasis recovery")
            let tones = AX25Fixture.nrzi(AX25Fixture.wireBits(frame))
            for phase in [0.1, 1.5, 3.0, 4.5] {
                let flat = AX25Fixture.audio(levels: tones, phase: phase)
                var lowpass: Float = 0
                let speaker = flat.enumerated().map { index, sample -> Float in
                    let input = tones[index / 40] ? sample : 0.4 * sample
                    lowpass += 0.04 * (input - lowpass)
                    return lowpass
                }
                let result = AX25Fixture.decodeAudio(speaker, chunkSize: 523)
                try expectEqual(result.packets.map(\.frame), [frame])
            }
        },
        TestCase(name: "AX.25 coalesces simultaneous decisions while preserving repeated frames") {
            let frame = AX25Fixture.aprsFrame()
            let packet = AX25Fixture.packetAudio(frame)
            let stream = packet + packet
            for chunkSize in [1, 2_048, stream.count] {
                let result = AX25Fixture.decodeAudio(stream, chunkSize: chunkSize)
                try expectEqual(result.packets.map(\.frame), [frame, frame])
                try expectEqual(result.statistics.validFrames, 2)
            }
            let decoder = AX25Decoder()
            let half = packet.count / 2
            _ = decoder.process(AudioBuffer(samples: Array(packet.prefix(half)), sampleRate: 48_000))
            decoder.finish()
            let tail = decoder.process(AudioBuffer(samples: Array(packet.dropFirst(half)), sampleRate: 48_000))
            try expect(tail.isEmpty)
        },
        TestCase(name: "AX.25 AFSK recovers bit clock at plus and minus 1.5 percent drift") {
            let frame = AX25Fixture.aprsFrame()
            for baud in [1_182.0, 1_218.0] {
                let samples = AX25Fixture.packetAudio(frame, baud: baud, toneOffsetHz: baud < 1_200 ? -8 : 8)
                let result = AX25Fixture.decodeAudio(samples, chunkSize: 733)
                try expectEqual(result.packets.count, 1, "baud=\(baud), statistics=\(result.statistics)")
                try expectEqual(result.packets.first?.frame, frame)
            }
        },
        TestCase(name: "AX.25 AFSK output is invariant to one-sample and uneven chunks") {
            let samples = AX25Fixture.packetAudio(AX25Fixture.aprsFrame())
            let reference = AX25Fixture.decodeAudio(samples, chunkSize: samples.count)
            try expectEqual(reference.packets.count, 1)
            for chunkSize in [1, 7, 39, 40, 41, 4_096] {
                let split = AX25Fixture.decodeAudio(samples, chunkSize: chunkSize)
                try expectEqual(split.packets, reference.packets, "chunkSize=\(chunkSize), statistics=\(split.statistics)")
            }
        },
        TestCase(name: "AX.25 reacquires after low-level demodulator noise and an idle gap") {
            let frame = AX25Fixture.aprsFrame()
            let packet = AX25Fixture.packetAudio(frame)
            var state: UInt64 = 0x1234_5678_9abc_def0
            let noise = (0..<4_096).map { _ -> Float in
                state = state &* 6_364_136_223_846_793_005 &+ 1
                return (Float(state >> 40) / 8_388_608 - 1) * 0.001
            }
            let samples = Array(packet.prefix(1_000)) + noise + packet
            let result = AX25Fixture.decodeAudio(samples, chunkSize: 997)
            try expectEqual(result.packets.count, 1, "statistics=\(result.statistics)")
            try expectEqual(result.packets.first?.frame, frame)
        },
        TestCase(name: "AX.25 rejects a missing stuffed zero without emitting a packet") {
            let frame = AX25Fixture.aprsFrame()
            let raw = Array(frame).flatMap(AX25Fixture.byteBits)
            let stuffed = AX25Fixture.stuff(raw)
            var damaged = stuffed
            // The payload's repeated 0xff bytes guarantee stuffed zeros.
            var seen = 0
            var removal: Int?
            for index in damaged.indices where damaged[index] == 0 {
                let preceding = damaged[..<index].suffix(5)
                if preceding.allSatisfy({ $0 == 1 }) {
                    seen += 1
                    if seen == 4 { removal = index; break }
                }
            }
            guard let removal else { throw TestFailure("Fixture did not contain stuffed bits") }
            damaged.remove(at: removal)
            let bits = AX25Fixture.flags(8) + damaged + AX25Fixture.flags(2)
            let decoder = AX25Decoder()
            let packets = decoder.process(nrziBits: bits)
            try expect(packets.isEmpty)
            try expectEqual(decoder.statistics.validFrames, 0)
        },
        TestCase(name: "AX.25 rejects CRC corruption and reports the failure") {
            let frame = AX25Fixture.aprsFrame()
            var damaged = frame
            damaged[damaged.count - 4] ^= 0x40
            let decoder = AX25Decoder()
            let packets = decoder.process(nrziBits: AX25Fixture.wireBits(damaged))
            try expect(packets.isEmpty)
            try expectEqual(decoder.statistics.crcFailures, 1, "statistics=\(decoder.statistics)")
            let audio = AX25Fixture.packetAudio(damaged)
            let result = AX25Fixture.decodeAudio(audio + audio, chunkSize: 131)
            try expect(result.packets.isEmpty)
            try expectEqual(result.statistics.crcFailures, 2)
            try expectEqual(result.statistics.bitsProcessed, 0)
            try expectEqual(result.statistics.samplesProcessed, UInt64(2 * audio.count))
        },
        TestCase(name: "AX.25 requires stuffing even when five ones end the FCS") {
            let frame = AX25Fixture.frame(information: Array(">frame96".utf8))
            let stuffed = AX25Fixture.stuff(Array(frame).flatMap(AX25Fixture.byteBits))
            try expectEqual(Array(stuffed.suffix(6)), [1, 1, 1, 1, 1, 0])
            let flag = AX25Fixture.flags(1)
            let decoder = AX25Decoder()
            let rejected = decoder.process(nrziBits: flag + stuffed.dropLast() + flag)
            try expect(rejected.isEmpty)
            try expectEqual(decoder.statistics.malformedFrames, 1)
            try expectEqual(decoder.process(nrziBits: stuffed + flag).map(\.frame), [frame])
        },
        TestCase(name: "AX.25 silence releases an interrupted audio frame once per gap") {
            let packet = AX25Fixture.packetAudio(AX25Fixture.aprsFrame())
            let cut = Array(packet.prefix(packet.count / 2))
            let quiet = [Float](repeating: 0, count: 12_000)
            let result = AX25Fixture.decodeAudio(cut + quiet + cut + quiet, chunkSize: 719)
            try expect(result.packets.isEmpty)
            try expectEqual(result.statistics.incompleteFrames, 2)
        },
        TestCase(name: "AX.25 truncated frames emit nothing and finish accounts for the partial frame once") {
            let bits = Array(AX25Fixture.wireBits(AX25Fixture.aprsFrame()).dropLast(9))
            let decoder = AX25Decoder()
            let packets = decoder.process(nrziBits: bits)
            try expect(packets.isEmpty)
            decoder.finish()
            decoder.finish()
            try expectEqual(decoder.statistics.incompleteFrames, 1)
        },
        TestCase(name: "AX.25 silence and deterministic noise do not produce packets") {
            let silence = AX25Fixture.decodeAudio([Float](repeating: 0, count: 48_000), chunkSize: 4_096)
            var state: UInt64 = 0x9e37_79b9_7f4a_7c15
            let noise = (0..<48_000).map { _ -> Float in
                state = state &* 6_364_136_223_846_793_005 &+ 1
                return (Float(state >> 40) / 8_388_608 - 1) * 0.7
            }
            let noisy = AX25Fixture.decodeAudio(noise, chunkSize: 4_096)
            try expect(silence.packets.isEmpty && noisy.packets.isEmpty)
            try expectEqual(noisy.statistics.validFrames, 0)
        },
        TestCase(name: "AX.25 rejects invalid callsigns and unterminated address fields") {
            var invalidCall = AX25Fixture.frame(information: Array("bad".utf8))
            invalidCall.replaceSubrange(0..<6, with: Array("n0call".utf8).map { $0 << 1 })
            invalidCall.replaceSubrange((invalidCall.count - 2)..<invalidCall.count, with: [
                UInt8(truncatingIfNeeded: AX25Fixture.crc(Array(invalidCall.dropLast(2)))),
                UInt8(truncatingIfNeeded: AX25Fixture.crc(Array(invalidCall.dropLast(2))) >> 8)
            ])
            do {
                _ = try AX25Packet.parse(invalidCall)
                throw TestFailure("Expected lowercase callsign rejection")
            } catch is AX25DecodeError {
                // Expected address rejection.
            }
            let frame = AX25Fixture.frame(information: Array("bad".utf8))
            var unterminated = frame
            unterminated[13] &= 0xfe
            let checksum = AX25Fixture.crc(Array(unterminated.dropLast(2)))
            unterminated.replaceSubrange((unterminated.count - 2)..<unterminated.count, with: [
                UInt8(truncatingIfNeeded: checksum), UInt8(truncatingIfNeeded: checksum >> 8)
            ])
            do {
                _ = try AX25Packet.parse(unterminated)
                throw TestFailure("Expected unterminated address rejection")
            } catch is AX25DecodeError {
                // Expected address rejection.
            }
        },
        TestCase(name: "AX.25 parses supervisory control frames without inventing a PID") {
            let frame = AX25Fixture.frame(control: 0x01, pid: nil, information: [])
            let packet = try AX25Packet.parse(frame)
            try expectEqual(packet.control, 0x01)
            try expect(packet.pid == nil)
            try expect(packet.information.isEmpty)
        },
        TestCase(name: "AX.25 recovers after an HDLC abort and decodes two packets once") {
            let first = AX25Fixture.aprsFrame(text: "one")
            let second = AX25Fixture.aprsFrame(text: "two")
            let abort: [UInt8] = [1, 1, 1, 1, 1, 1, 1, 1]
            let bits = AX25Fixture.wireBits(first) + abort + AX25Fixture.wireBits(second)
            let decoder = AX25Decoder()
            let packets = decoder.process(nrziBits: bits)
            try expectEqual(packets.count, 2, "statistics=\(decoder.statistics)")
            try expectEqual(packets.first?.informationText?.hasPrefix("one"), true)
            try expectEqual(packets.last?.informationText?.hasPrefix("two"), true)
            try expectEqual(decoder.statistics.validFrames, 2)
        },
        TestCase(name: "AX.25 invalid audio resets cleanly and later valid audio still decodes") {
            let decoder = AX25Decoder()
            _ = decoder.process(AudioBuffer(samples: [0, 1], sampleRate: 44_100))
            _ = decoder.process(AudioBuffer(samples: [0, .nan], sampleRate: 48_000))
            _ = decoder.process(AudioBuffer(samples: [0, 1], sampleRate: 48_000, channelLayout: .stereo))
            try expectEqual(decoder.statistics.samplesProcessed, 0)
            let packets = decoder.process(AudioBuffer(samples: AX25Fixture.packetAudio(AX25Fixture.aprsFrame()), sampleRate: 48_000))
            try expectEqual(packets.count, 1)
        },
        TestCase(name: "AX.25 progress is bounded monotonic and reaches completion") {
            let decoder = AX25Decoder()
            var values: [Double] = []
            _ = decoder.process(AudioBuffer(samples: AX25Fixture.packetAudio(AX25Fixture.aprsFrame()), sampleRate: 48_000)) {
                values.append($0)
            }
            try expectEqual(values.first, 0)
            try expectEqual(values.last, 1)
            try expect(zip(values, values.dropFirst()).allSatisfy({ $0 <= $1 }))
            try expect(values.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 })
        }
    ]
    if let directory = ProcessInfo.processInfo.environment["CHROMASDR_AX25_AUDIO_DIR"] {
        tests.append(contentsOf: packetRecordingTests(directory: URL(fileURLWithPath: directory)))
    }
    if let recording = ProcessInfo.processInfo.environment["CHROMASDR_NO84_IQ"] {
        tests.append(no84PacketTest(url: URL(fileURLWithPath: recording)))
    }
    return tests
}

// Offline replay must leave time for each registry job. A newer block otherwise
// replaces a pending one by design, creating an artificial gap in the bitstream.
private func processPacketIQ(_ buffer: IQBuffer, with processor: ReceiverProcessor) async throws {
    func idle(_ job: DecoderJobSnapshot?) -> Bool {
        guard let job else { return true }
        return job.activeJobID == nil && job.queuedJobID == nil && job.state != .running && job.state != .queued
    }
    _ = try await processor.process(buffer)
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    repeat {
        let ax25 = await processor.decoderSnapshot()
        let dtmf = await processor.dtmfSnapshot()
        if let error = ax25.error ?? dtmf.error { throw TestFailure(error) }
        if idle(ax25.job), idle(dtmf.job) { return }
        try await Task.sleep(for: .microseconds(200))
    } while ContinuousClock.now < deadline
    throw TestFailure("Packet decoders did not settle")
}

private func packetDigest(_ packet: AX25Packet) -> String {
    SHA256.hash(data: packet.frame.dropLast(2)).map { String(format: "%02x", $0) }.joined()
}

private func no84PacketTest(url: URL) -> TestCase {
    TestCase(name: "AX.25 NO-84 satellite WAV-IQ through FM and decoder registry matches Dire Wolf") {
        try expectEqual(await recordingUsesAudioPlayer(url), false)
        let source = try IQPlaybackSource(dataFileURL: url, chunkFrameCount: 2_048, rateMultiplier: 100_000)
        try expectEqual(source.metadata.sampleRate, 24_000)
        try expectEqual(source.metadata.centerFrequency, 145_825_000)
        try expectEqual(source.metadata.frameCount, 1_223_784)
        let processor = try ReceiverProcessor(fftSize: 2_048, mode: .fm, squelchDBFS: -85)
        try await processor.setDecoderEnabled(true)
        let playback = PlaybackPacketDecoder()
        try await source.play()
        while let iq = try await source.next() {
            try await processPacketIQ(iq, with: processor)
            let progress = await source.progress
            playback.process(iq, atEnd: progress.frameOffset == progress.frameCount)
        }
        let packets = await processor.decoderSnapshot().packets
        let reference = [
            "1d32cad88bcf7c136b4af9d56469a81d38a7dade9d3113dd2b83755a92f6d4b0",
            "e1675b069493995bf2d24d60a82f45ef293e7907457871b0fe8f0047b8fd7364",
            "735abd2819e1a9989a4f68f149f3e0b7234c87534ecaaa9fb6757a4fb963ad6b",
            "4646e595dd06de2e5a858bfb991ac5d877a2164baf10fafd348e95a180df4d8e",
            "e7511c81256c03f6f8b01b44388e0c5c32c7417d110ecc91d2995496cc42ee2e",
            "d8ef9fabcb9a4ca1065253936aa5b0036e928be708d6461e7c08a8035c3cd489",
            "4ee42e5e1ecf110711761ec278e800042705b18d28a90048825f9a46b22a82e1",
            "0ca7d651acdcece4d6fd5bd1b1d2d004abcfaf71e62b1575ba801553efbd4af5"
        ]
        try expectEqual(packets.map { packetDigest($0.packet) }, reference)
        try expectEqual(playback.count, reference.count)
        try expectEqual(playback.packets.map { packetDigest($0.packet) }, reference)
        try expectEqual(playback.packets.map(\.aprs), packets.map(\.aprs))
        guard case let .telemetry(report, nil) = packets[2].aprs else {
            throw TestFailure("Expected NO-84 telemetry")
        }
        try expectEqual(report.sequence, .number(23))
        try expectEqual(report.analogChannels, [810, 341, 667, 710, 385])
        try expectEqual(report.digitalBits, [false, false, false, true, true, false, false, false])
        for item in packets {
            try expect(AX25CRC.isValid(item.packet.frame))
            try expect(item.aprs != nil)
        }
        print("NO-84 IQ frames=\(source.metadata.frameCount) FCS-valid=\(packets.count) Dire Wolf matches=\(reference.count)")
    }
}

private func packetAudioBridgeTest(directory: URL, fingerprint: String) -> TestCase {
    TestCase(name: "AX.25 WA8LMF track 3 FM I/Q recovers Mic-E and DTMF on one VFO") {
        let reader = try WAVPlaybackReader(url: directory.appendingPathComponent("3.wav"))
        let processor = try ReceiverProcessor(fftSize: 2_048, mode: .fm, squelchDBFS: -85)
        try await processor.setDecoderEnabled(true)
        try await processor.setDTMFEnabled(true)
        // Generate continuous-phase FM independently from the recorded 48 kHz audio.
        var phase = 0.0
        var previous = 0.0
        var offset: UInt64 = 0
        while offset < 8 * 192_000, let audio = try await reader.nextChunk() {
            var samples = [Float]()
            samples.reserveCapacity(audio.frameCount * 8)
            for value in audio.samples {
                let step = (Double(value) - previous) / 4
                for _ in 0..<4 {
                    previous += step
                    phase += 2 * .pi * 5_000 / 192_000 * previous
                    samples.append(Float(cos(phase)))
                    samples.append(Float(sin(phase)))
                }
            }
            let iq = IQBuffer(samples: samples, sampleRate: 192_000, centerFrequency: 144_390_000, firstSampleIndex: offset)
            try await processPacketIQ(iq, with: processor)
            offset += UInt64(iq.count)
        }
        let packets = await processor.decoderSnapshot().packets
        try expectEqual(packets.map { packetDigest($0.packet) }, [fingerprint])
        guard let first = packets.first, case let .micE(report) = first.aprs else {
            throw TestFailure("Expected recorded Mic-E packet after FM demodulation")
        }
        try expectEqual(report.position.courseDegrees, 67)
        try expectEqual(report.altitudeMeters, 310)
        try expect(first.packet.information.contains(0x1e) && first.packet.information.last == 13)
        try expect(first.packet.summary.contains(#"\x1E"#) && first.packet.summary.hasSuffix(#"\r"#))
        try expectEqual(await processor.dtmfSnapshot().messages.map(\.digits).joined(), "3")
    }
}

// WA8LMF TNC Test 2.0. SHA-256 anchors cover independently decoded AX.25
// bytes without the FCS, so the recordings and packet contents stay external.
private func packetRecordingTests(directory: URL) -> [TestCase] {
    let status = "01e70317f068a3cfcf8aede18bf9be611ab8782bf2c244283e0bf7bb5f39f23a"
    let repeated = "0ac6c638af5759b018e7eeff753c36269f1afd8457c1e0226be6ff7cab13d00b"
    let mobile = "998b9f09c714bbaed3d98b34c25dcb32fa1ed3fbdc25f7090def835674b8e666"
    let tracks: [(frames: Int, minimum: Int, distinct: Int, reports: Int, gps: Int, anchor: String?)] = [
        (74_367_360, 970, 810, 795, 100, status),
        (74_396_160, 940, 780, 760, 90, status),
        (14_751_360, 100, 1, 100, 0, repeated),
        (28_834_560, 95, 95, 95, 0, mobile),
        (3_312_640, 0, 0, 0, 0, nil)
    ]
    return [packetAudioBridgeTest(directory: directory, fingerprint: repeated)] + tracks.enumerated().map { index, track in
        let number = index + 1
        return TestCase(name: "AX.25 WA8LMF track \(number) decodes 48 kHz audio") {
            let reader = try WAVPlaybackReader(url: directory.appendingPathComponent("\(number).wav"))
            try expectEqual(reader.metadata.channelCount, 1)
            try expectEqual(reader.metadata.sampleRateHz, 48_000)
            try expectEqual(reader.metadata.frameCount, track.frames)
            let task = AX25DecoderTask()
            var frames = 0
            var packets = 0
            var reports = 0
            var gps = 0
            var fingerprints = Set<String>()
            var matched = false
            while let audio = try await reader.nextChunk() {
                frames += audio.frameCount
                for packet in try task.decode(audio, progress: { _ in }) {
                    try expect(AX25CRC.isValid(packet.frame))
                    try expect(!packet.source.hasBeenRepeated && !packet.destination.hasBeenRepeated)
                    packets += 1
                    let digest = packetDigest(packet)
                    fingerprints.insert(digest)
                    guard let report = APRSInformation.parse(packet) else { continue }
                    if case .other = report { continue }
                    reports += 1
                    if case .position = report, packet.information.first == 0x24 { gps += 1 }
                    if number == 3 || number == 4 {
                        guard case .micE = report else { throw TestFailure("Expected a Mic-E report") }
                    }
                    if digest == track.anchor {
                        if number <= 2 {
                            guard case .status = report else { throw TestFailure("Expected an APRS status") }
                        }
                        matched = true
                    }
                }
            }
            print("WA8LMF track \(number) samples=\(frames) valid=\(packets) distinct=\(fingerprints.count) APRS=\(reports) NMEA=\(gps)")
            try expectEqual(frames, track.frames)
            try expect(packets >= track.minimum && fingerprints.count >= track.distinct && reports >= track.reports)
            try expect(gps >= track.gps)
            if track.anchor != nil { try expect(matched) }
            if number == 3 {
                try expectEqual(packets, 100)
                try expectEqual(fingerprints.count, 1)
            }
            if number == 5 { try expectEqual(packets, 0) }
        }
    }
}
