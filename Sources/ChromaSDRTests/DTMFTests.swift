import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

package enum DTMFFixture {
    static let sampleRate = 48_000.0
    static let keypad = ["123A", "456B", "789C", "*0#D"]

    static func frequencies(for digit: Character) -> (row: Double, column: Double)? {
        guard let row = keypad.firstIndex(where: { $0.contains(digit) }),
              let columnIndex = keypad[row].firstIndex(of: digit) else { return nil }
        let column = keypad[row].distance(from: keypad[row].startIndex, to: columnIndex)
        return ([697.0, 770.0, 852.0, 941.0][row], [1_209.0, 1_336.0, 1_477.0, 1_633.0][column])
    }

    // Independent dual-sine encoder; it shares no detection table with the decoder.
    static func audio(
        _ text: String,
        toneSeconds: Double = 0.07,
        gapSeconds: Double = 0.07,
        rowAmplitude: Double = 0.35,
        columnAmplitude: Double = 0.35,
        rowOffsetHz: Double = 0,
        columnOffsetHz: Double = 0,
        clockScale: Double = 1,
        noise: Double = 0,
        leadingSamples: Int = 960,
        trailingSamples: Int = 16_800,
        includeFinalGap: Bool = true,
        phase: Double = 0.37
    ) -> [Float] {
        let characters = Array(text)
        let toneSamples = Int((toneSeconds * sampleRate * clockScale).rounded())
        let gapSamples = Int((gapSeconds * sampleRate * clockScale).rounded())
        var samples = [Float](repeating: 0, count: leadingSamples)
        samples.reserveCapacity(
            leadingSamples + trailingSamples + characters.count * (toneSamples + gapSamples)
        )
        var rowPhase = phase
        var columnPhase = phase * 0.61
        for (index, character) in characters.enumerated() {
            guard let frequencies = frequencies(for: character) else { continue }
            let rowStep = 2 * Double.pi * (frequencies.row + rowOffsetHz) / sampleRate
            let columnStep = 2 * Double.pi * (frequencies.column + columnOffsetHz) / sampleRate
            for _ in 0..<toneSamples {
                samples.append(Float(
                    rowAmplitude * sin(rowPhase) + columnAmplitude * sin(columnPhase)
                ))
                rowPhase += rowStep
                columnPhase += columnStep
            }
            if index < characters.count - 1 || includeFinalGap {
                for _ in 0..<gapSamples {
                    samples.append(0)
                    rowPhase += rowStep
                    columnPhase += columnStep
                }
            }
        }
        samples.append(contentsOf: [Float](repeating: 0, count: trailingSamples))
        guard noise > 0 else { return samples }
        var state: UInt64 = 0x1234_5678_9abc_def0
        return samples.map { sample in
            state = state &* 6_364_136_223_846_793_005 &+ 1
            let value = Double(state >> 40) / 8_388_608 - 1
            return sample + Float(noise * value)
        }
    }

    static func singleTone(frequencyHz: Double, seconds: Double = 0.2, amplitude: Double = 0.5) -> [Float] {
        let step = 2 * Double.pi * frequencyHz / sampleRate
        var phase = 0.29
        return (0..<Int(seconds * sampleRate)).map { _ in
            let sample = Float(amplitude * sin(phase))
            phase += step
            return sample
        }
    }

    static func noiseSamples(count: Int = 48_000, amplitude: Double = 0.5) -> [Float] {
        var state: UInt64 = 0x9e37_79b9_7f4a_7c15
        return (0..<count).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return Float((Double(state >> 40) / 8_388_608 - 1) * amplitude)
        }
    }

    static func stereo(_ mono: [Float], signalOnRight: Bool = false) -> [Float] {
        var samples = [Float]()
        samples.reserveCapacity(mono.count * 2)
        for sample in mono {
            samples.append(signalOnRight ? 0 : sample)
            samples.append(signalOnRight ? sample : 0)
        }
        return samples
    }

    static func decode(
        _ samples: [Float],
        configuration: DTMFConfiguration = DTMFConfiguration(),
        chunkSize: Int? = nil,
        channelLayout: AudioChannelLayout = .mono
    ) throws -> (messages: [DTMFMessage], statistics: DTMFStatistics) {
        let decoder = try DTMFDecoder(configuration: configuration)
        var messages: [DTMFMessage] = []
        let channelCount = channelLayout.channelCount
        let size = max(1, chunkSize ?? max(1, samples.count / channelCount))
        for start in stride(from: 0, to: samples.count, by: size * channelCount) {
            let end = min(start + size * channelCount, samples.count)
            messages += decoder.process(AudioBuffer(
                samples: Array(samples[start..<end]),
                sampleRate: sampleRate,
                channelLayout: channelLayout
            ))
        }
        messages += decoder.finish()
        return (messages, decoder.statistics)
    }
}

public func dtmfTests() -> [TestCase] {
    var tests: [TestCase] = [
        TestCase(name: "DTMF decodes all sixteen symbols with bounded sequence timing") {
            let text = "123A456B789C*0#D"
            let samples = DTMFFixture.audio(text)
            let result = try DTMFFixture.decode(samples, chunkSize: 4_093)
            try expectEqual(result.messages.map(\.digits).joined(), text, "statistics=\(result.statistics)")
            try expectEqual(result.messages.count, 1)
            guard let message = result.messages.first else { throw TestFailure("Missing DTMF message") }
            try expectEqual(message.digitTimings.map(\.digit), Array(text))
            try expectEqual(message.sampleRange, message.digitTimings.first!.sampleRange.lowerBound...message.digitTimings.last!.sampleRange.upperBound)
            for (index, timing) in message.digitTimings.enumerated() {
                try expectNear(timing.durationSeconds, 0.07, tolerance: 0.012, "digit=\(timing.digit)")
                if index > 0 {
                    let previous = message.digitTimings[index - 1]
                    try expect(timing.sampleRange.lowerBound > previous.sampleRange.upperBound)
                    let gap = Double(timing.sampleRange.lowerBound - previous.sampleRange.upperBound - 1) / 48_000
                    try expect(gap >= 0.025, "digit=\(timing.digit), gap=\(gap)")
                }
            }
            try expectEqual(result.statistics.samplesProcessed, UInt64(samples.count))
            try expectEqual(result.statistics.windowsProcessed, UInt64(max(0, samples.count - 479)))
            try expectEqual(result.statistics.tonesDetected, 16)
            try expectEqual(result.statistics.digitsDecoded, 16)
            try expectEqual(result.statistics.messages, 1)
        },
        TestCase(name: "DTMF fourth column decodes A B C D") {
            let result = try DTMFFixture.decode(DTMFFixture.audio("ABCD"), chunkSize: 733)
            try expectEqual(result.messages.map(\.digits), ["ABCD"], "statistics=\(result.statistics)")
        },
        TestCase(name: "DTMF rejects silence noise single tones and off-frequency pairs") {
            var fixtures: [[Float]] = [
                [Float](repeating: 0, count: 48_000),
                DTMFFixture.noiseSamples(),
            ]
            for frequency in [697.0, 770.0, 852.0, 941.0, 1_209.0, 1_336.0, 1_477.0, 1_633.0] {
                fixtures.append(DTMFFixture.singleTone(frequencyHz: frequency))
            }
            for (rowOffset, columnOffset) in [(-40.0, 40.0), (40.0, -40.0), (-60.0, 80.0), (60.0, -80.0)] {
                fixtures.append(DTMFFixture.audio(
                    "1", toneSeconds: 0.1, rowOffsetHz: rowOffset, columnOffsetHz: columnOffset
                ))
            }
            for samples in fixtures {
                let result = try DTMFFixture.decode(samples, chunkSize: 997)
                try expect(result.messages.isEmpty, "unexpected=\(result.messages), statistics=\(result.statistics)")
                try expectEqual(result.statistics.digitsDecoded, 0)
            }
        },
        TestCase(name: "DTMF validates forward and reverse twist limits") {
            for twistDB in [-6.0, 6.0] {
                let scale = pow(10, abs(twistDB) / 20)
                let samples = DTMFFixture.audio(
                    "123",
                    rowAmplitude: twistDB < 0 ? 0.2 * scale : 0.2,
                    columnAmplitude: twistDB > 0 ? 0.2 * scale : 0.2,
                    noise: 0.005
                )
                let result = try DTMFFixture.decode(samples, chunkSize: 887)
                try expectEqual(result.messages.map(\.digits).joined(), "123", "twist=\(twistDB), statistics=\(result.statistics)")
            }
            for twistDB in [-10.0, 10.0] {
                let scale = pow(10, abs(twistDB) / 20)
                let samples = DTMFFixture.audio(
                    "123",
                    rowAmplitude: twistDB < 0 ? 0.2 * scale : 0.2,
                    columnAmplitude: twistDB > 0 ? 0.2 * scale : 0.2
                )
                let result = try DTMFFixture.decode(samples, chunkSize: 887)
                try expect(result.messages.isEmpty, "twist=\(twistDB), messages=\(result.messages)")
            }
        },
        TestCase(name: "DTMF rejects incidental frequency pairs and retains clipped noisy digits") {
            let pair = DTMFFixture.audio("A", rowAmplitude: 0.2, columnAmplitude: 0.2)
            let interferer = DTMFFixture.singleTone(frequencyHz: 2_800, seconds: 0.16, amplitude: 0.6)
            let dominated = try DTMFFixture.decode(zip(pair, interferer).map(+), chunkSize: 193)
            try expect(dominated.messages.isEmpty)

            let clipped = DTMFFixture.audio("1A5C0#", noise: 0.05).map { max(-0.28, min(0.28, $0)) }
            let result = try DTMFFixture.decode(clipped, chunkSize: 191)
            try expectEqual(result.messages.map(\.digits).joined(), "1A5C0#")
        },
        TestCase(name: "DTMF timing recovery tolerates plus and minus 1.5 percent drift") {
            for scale in [0.985, 1.015] {
                let samples = DTMFFixture.audio(
                    "1234567890",
                    rowOffsetHz: scale < 1 ? -8 : 8,
                    columnOffsetHz: scale < 1 ? 12 : -12,
                    clockScale: scale,
                    noise: 0.008
                )
                let result = try DTMFFixture.decode(samples, chunkSize: 503)
                try expectEqual(
                    result.messages.map(\.digits).joined(), "1234567890",
                    "scale=\(scale), statistics=\(result.statistics)"
                )
            }
        },
        TestCase(name: "DTMF output and statistics are invariant to one-sample and uneven chunks") {
            let samples = DTMFFixture.audio("123A", noise: 0.005)
            let reference = try DTMFFixture.decode(samples)
            try expectEqual(reference.messages.map(\.digits).joined(), "123A")
            for size in [1, 7, 31, 127, 479, 480, 481, 997, 4_096] {
                let split = try DTMFFixture.decode(samples, chunkSize: size)
                try expectEqual(split.messages, reference.messages, "chunkSize=\(size)")
                try expectEqual(split.statistics, reference.statistics, "chunkSize=\(size)")
            }
        },
        TestCase(name: "DTMF stereo downmix preserves digits timing and frame accounting") {
            let mono = DTMFFixture.audio("0123456789")
            let reference = try DTMFFixture.decode(mono)
            let stereo = DTMFFixture.stereo(mono)
            let result = try DTMFFixture.decode(stereo, chunkSize: 1_027, channelLayout: .stereo)
            try expectEqual(result.messages, reference.messages, "statistics=\(result.statistics)")
            try expectEqual(result.statistics, reference.statistics)
            try expectEqual(result.statistics.samplesProcessed, UInt64(mono.count))
            let rightOnly = try DTMFFixture.decode(
                DTMFFixture.stereo(mono, signalOnRight: true),
                chunkSize: 509,
                channelLayout: .stereo
            )
            try expectEqual(rightOnly.messages, reference.messages)
        },
        TestCase(name: "DTMF finish flushes an active final sequence once without trailing silence") {
            let samples = DTMFFixture.audio("12", trailingSamples: 0, includeFinalGap: false)
            let decoder = try DTMFDecoder()
            var messages = decoder.process(AudioBuffer(samples: samples, sampleRate: 48_000))
            try expect(messages.isEmpty)
            messages += decoder.finish()
            try expectEqual(messages.map(\.digits), ["12"], "statistics=\(decoder.statistics)")
            let count = messages.count
            messages += decoder.finish()
            try expectEqual(messages.count, count)
            try expectEqual(decoder.statistics.messages, UInt64(count))
        },
        TestCase(name: "DTMF reset clears partial state statistics and sample accounting") {
            let decoder = try DTMFDecoder()
            let partial = DTMFFixture.audio("123456", leadingSamples: 0)
            _ = decoder.process(AudioBuffer(samples: Array(partial.prefix(12_337)), sampleRate: 48_000))
            decoder.reset()
            try expectEqual(decoder.statistics, DTMFStatistics())
            let valid = DTMFFixture.audio("9876", leadingSamples: 0)
            var messages = decoder.process(AudioBuffer(samples: valid, sampleRate: 48_000))
            messages += decoder.finish()
            try expectEqual(messages.map(\.digits), ["9876"], "statistics=\(decoder.statistics)")
            try expect((messages.first?.sampleRange.lowerBound ?? UInt64.max) <= 200)
        },
        TestCase(name: "DTMF invalid audio resets cleanly and later audio decodes") {
            let decoder = try DTMFDecoder()
            let invalid = [
                AudioBuffer(samples: [0, 1], sampleRate: 44_100),
                AudioBuffer(samples: [0, .nan], sampleRate: 48_000),
                AudioBuffer(samples: [0, .infinity], sampleRate: 48_000),
                AudioBuffer(samples: [0, 1, 2], sampleRate: 48_000, channelLayout: .stereo),
            ]
            for audio in invalid {
                _ = decoder.process(audio)
                try expectEqual(decoder.statistics, DTMFStatistics())
            }
            let samples = DTMFFixture.audio("4321")
            var messages = decoder.process(AudioBuffer(samples: samples, sampleRate: 48_000))
            messages += decoder.finish()
            try expectEqual(messages.map(\.digits), ["4321"])
        },
        TestCase(name: "DTMF rejects invalid thresholds twist timing and sequence configuration") {
            func rejects(_ body: () throws -> Void) throws {
                do {
                    try body()
                    throw TestFailure("Expected DTMF configuration rejection")
                } catch is DTMFConfigurationError {}
            }
            for power in [0.0, 1.0001, .nan, .infinity] {
                try rejects { _ = try DTMFDecoder(configuration: DTMFConfiguration(minimumWindowPower: power)) }
            }
            for threshold in [0.0, 0.5001, .nan, .infinity] {
                try rejects { _ = try DTMFDecoder(configuration: DTMFConfiguration(tonePowerThreshold: threshold)) }
            }
            for ratio in [0.0, 1.0001, .nan, .infinity] {
                try rejects { _ = try DTMFDecoder(configuration: DTMFConfiguration(secondToneRatio: ratio)) }
            }
            for twist in [-0.1, 20.1, .nan, .infinity] {
                try rejects { _ = try DTMFDecoder(configuration: DTMFConfiguration(maximumTwistDB: twist)) }
            }
            for seconds in [0.0, 0.5001, .nan, .infinity] {
                try rejects { _ = try DTMFDecoder(configuration: DTMFConfiguration(minimumToneSeconds: seconds)) }
                try rejects { _ = try DTMFDecoder(configuration: DTMFConfiguration(minimumGapSeconds: seconds)) }
            }
            for limit in [0, -1, 257] {
                try rejects { _ = try DTMFDecoder(configuration: DTMFConfiguration(maximumSequenceDigits: limit)) }
            }
            _ = try DTMFDecoder(configuration: DTMFConfiguration(
                minimumWindowPower: 1e-12,
                tonePowerThreshold: 0.001,
                secondToneRatio: 0.01,
                maximumTwistDB: 0,
                minimumToneSeconds: 0.02,
                minimumGapSeconds: 0.02,
                maximumSequenceDigits: 1
            ))
        },
        TestCase(name: "DTMF bounds emitted digit sequences without dropping digits") {
            let text = "1234567890*#"
            let result = try DTMFFixture.decode(
                DTMFFixture.audio(text),
                configuration: DTMFConfiguration(maximumSequenceDigits: 5),
                chunkSize: 1_001
            )
            try expectEqual(result.messages.map(\.digits), ["12345", "67890", "*#"])
            try expectEqual(result.messages.map(\.digits).joined(), text)
            try expect(result.messages.allSatisfy { $0.digits.count <= 5 && !$0.digits.isEmpty })
            try expectEqual(result.statistics.messages, UInt64(result.messages.count))
            try expectEqual(result.statistics.digitsDecoded, UInt64(text.count))
            for (previous, next) in zip(result.messages, result.messages.dropFirst()) {
                try expect(previous.sampleRange.upperBound < next.sampleRange.lowerBound)
            }
        },
        TestCase(name: "DTMF minimum tone and gap durations reject short events") {
            let shortTone = try DTMFFixture.decode(DTMFFixture.audio("1", toneSeconds: 0.015))
            try expect(shortTone.messages.isEmpty, "statistics=\(shortTone.statistics)")
            try expectEqual(shortTone.statistics.rejectedShortTones, 1)

            let shortGap = try DTMFFixture.decode(DTMFFixture.audio("12", gapSeconds: 0.015))
            try expectEqual(shortGap.messages.map(\.digits), ["1"], "statistics=\(shortGap.statistics)")
            try expectEqual(shortGap.statistics.rejectedShortGaps, 1)

            let minimum = try DTMFFixture.decode(DTMFFixture.audio(
                "1", toneSeconds: 0.055, gapSeconds: 0.05
            ))
            try expectEqual(minimum.messages.map(\.digits), ["1"], "statistics=\(minimum.statistics)")
        },
        TestCase(name: "DTMF suppresses short dropouts but preserves deliberately repeated digits") {
            let dropout = try DTMFFixture.decode(DTMFFixture.audio("11", gapSeconds: 0.03))
            try expectEqual(dropout.messages.map(\.digits), ["1"], "statistics=\(dropout.statistics)")
            try expectEqual(dropout.statistics.suppressedRepeats, 1)
            let repeated = try DTMFFixture.decode(DTMFFixture.audio("11", gapSeconds: 0.07))
            try expectEqual(repeated.messages.map(\.digits), ["11"], "statistics=\(repeated.statistics)")
            try expectEqual(repeated.statistics.suppressedRepeats, 0)
        },
        TestCase(name: "DTMF energy threshold rejects weak pairs and accepts normal audio") {
            let weak = try DTMFFixture.decode(DTMFFixture.audio(
                "1", rowAmplitude: 0.001, columnAmplitude: 0.001
            ))
            try expect(weak.messages.isEmpty, "statistics=\(weak.statistics)")
            let normal = try DTMFFixture.decode(DTMFFixture.audio(
                "1", rowAmplitude: 0.05, columnAmplitude: 0.05
            ))
            try expectEqual(normal.messages.map(\.digits), ["1"], "statistics=\(normal.statistics)")
        },
        TestCase(name: "DTMF progress is bounded monotonic and reaches completion") {
            let decoder = try DTMFDecoder()
            var values: [Double] = []
            _ = decoder.process(AudioBuffer(samples: DTMFFixture.audio("123456"), sampleRate: 48_000)) {
                values.append($0)
            }
            _ = decoder.finish()
            try expectEqual(values.first, 0)
            try expectEqual(values.last, 1)
            try expect(zip(values, values.dropFirst()).allSatisfy { $0 <= $1 })
            try expect(values.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 })
            var emptyProgress: [Double] = []
            _ = decoder.process(AudioBuffer(samples: [], sampleRate: 48_000)) { emptyProgress.append($0) }
            try expectEqual(emptyProgress, [0, 1])
        },
    ]
    if let directory = ProcessInfo.processInfo.environment["CHROMASDR_AX25_AUDIO_DIR"] {
        tests.append(TestCase(name: "DTMF WA8LMF calibration cues exclude spoken track introductions") {
            // Track 3 has no closing cue in this edition despite the disc notes.
            let cues = [("1", "6"), ("2", "7"), ("3", ""), ("4", "9"), ("5", "0")]
            for (index, pair) in cues.enumerated() {
                let url = URL(fileURLWithPath: directory).appendingPathComponent("\(index + 1).wav")
                let reader = try WAVPlaybackReader(url: url)
                let duration = reader.metadata.durationSeconds
                for (start, digits) in [(0.0, pair.0), (duration - 10, pair.1)] {
                    await reader.seek(seconds: start)
                    let decoder = try DTMFDecoder()
                    var timings: [DTMFDigitTiming] = []
                    while decoder.statistics.samplesProcessed < 480_000, let audio = try await reader.nextChunk() {
                        timings += decoder.process(audio).flatMap(\.digitTimings)
                    }
                    timings += decoder.finish().flatMap(\.digitTimings)
                    try expect(decoder.statistics.samplesProcessed >= 480_000)
                    try expectEqual(String(timings.map(\.digit)), digits, "track \(index + 1), start \(start)")
                    for timing in timings {
                        try expectNear(timing.durationSeconds, 0.1, tolerance: 0.01)
                    }
                }
            }
        })
    }
    return tests
}
