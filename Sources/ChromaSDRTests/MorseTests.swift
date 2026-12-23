import ChromaSDRCore
import Foundation

package enum MorseFixture {
    static let sampleRate = 48_000.0

    // Independent International Morse encoder; deliberately shares no table with the decoder.
    static let codes: [Character: String] = [
        "A": ".-", "B": "-...", "C": "-.-.", "D": "-..", "E": ".", "F": "..-.",
        "G": "--.", "H": "....", "I": "..", "J": ".---", "K": "-.-", "L": ".-..",
        "M": "--", "N": "-.", "O": "---", "P": ".--.", "Q": "--.-", "R": ".-.",
        "S": "...", "T": "-", "U": "..-", "V": "...-", "W": ".--", "X": "-..-",
        "Y": "-.--", "Z": "--..",
        "0": "-----", "1": ".----", "2": "..---", "3": "...--", "4": "....-",
        "5": ".....", "6": "-....", "7": "--...", "8": "---..", "9": "----.",
        ".": ".-.-.-", ",": "--..--", "?": "..--..", "'": ".----.", "!": "-.-.--",
        "/": "-..-.", "(": "-.--.", ")": "-.--.-", "&": ".-...", ":": "---...",
        ";": "-.-.-.", "=": "-...-", "+": ".-.-.", "-": "-....-", "_": "..--.-",
        "\"": ".-..-.", "$": "...-..-", "@": ".--.-.",
    ]

    static func runs(
        _ text: String,
        dotSamples: Double,
        spacingDotSamples: Double? = nil,
        includeFinalGap: Bool = true
    ) -> [(on: Bool, samples: Int)] {
        let spacing = spacingDotSamples ?? dotSamples
        var result = [(on: Bool, samples: Int)]()
        let characters = Array(text)
        for (characterIndex, character) in characters.enumerated() {
            guard character != " ", let code = codes[character] else { continue }
            for (index, symbol) in code.enumerated() {
                result.append((true, Int((dotSamples * (symbol == "." ? 1 : 3)).rounded())))
                if index < code.count - 1 {
                    result.append((false, Int(dotSamples.rounded())))
                }
            }
            if characterIndex < characters.count - 1 {
                if characters[characterIndex + 1] == " " {
                    result.append((false, Int((3 * dotSamples + 4 * spacing).rounded())))
                } else {
                    result.append((false, Int((dotSamples + 2 * spacing).rounded())))
                }
            }
        }
        if includeFinalGap { result.append((false, Int((7 * dotSamples).rounded()))) }
        return result
    }

    static func audio(
        _ text: String,
        wordsPerMinute: Double = 20,
        toneFrequencyHz: Double = 600,
        toneOffsetHz: Double = 0,
        amplitude: Double = 0.55,
        noise: Double = 0,
        dcOffset: Double = 0,
        clockScale: Double = 1,
        farnsworthWordsPerMinute: Double? = nil,
        leadingSamples: Int = 240,
        trailingSamples: Int = 2_400,
        includeFinalGap: Bool = true,
        phase: Double = 0.37
    ) -> [Float] {
        let dot = sampleRate * 1.2 / wordsPerMinute * clockScale
        let spacing = farnsworthWordsPerMinute.map { sampleRate * 1.2 / $0 }
        let events = runs(
            text, dotSamples: dot, spacingDotSamples: spacing, includeFinalGap: includeFinalGap
        )
        var samples = [Float](repeating: 0, count: leadingSamples)
        samples.reserveCapacity(leadingSamples + trailingSamples + events.reduce(0) { $0 + $1.samples })
        var oscillatorPhase = phase
        let step = 2 * Double.pi * (toneFrequencyHz + toneOffsetHz) / sampleRate
        for event in events {
            for _ in 0..<event.samples {
                samples.append(Float(event.on ? amplitude * sin(oscillatorPhase) : 0))
                oscillatorPhase += step
            }
        }
        if trailingSamples > 0 {
            samples.append(contentsOf: [Float](repeating: 0, count: trailingSamples))
        }
        guard noise > 0 || dcOffset != 0 else { return samples }
        var state: UInt64 = 0x6a09_e667_f3bc_c909
        return samples.enumerated().map { index, sample in
            state = state &* 6_364_136_223_846_793_005 &+ 1
            let value = Double(Int64(state >> 40)) / Double(Int64.max)
            return sample + Float(dcOffset + noise * value)
        }
    }

    static func decode(
        _ samples: [Float],
        configuration: MorseConfiguration = MorseConfiguration(),
        chunkSize: Int? = nil,
        channelLayout: AudioChannelLayout = .mono
    ) throws -> (messages: [MorseMessage], statistics: MorseStatistics) {
        let decoder = try MorseDecoder(configuration: configuration)
        var messages = [MorseMessage]()
        let channelCount = channelLayout.channelCount
        let size = max(1, (chunkSize ?? max(1, samples.count)) / channelCount)
        for start in stride(from: 0, to: samples.count, by: size * channelCount) {
            let end = min(start + size * channelCount, samples.count)
            messages += decoder.process(AudioBuffer(
                samples: Array(samples[start..<end]), sampleRate: sampleRate, channelLayout: channelLayout
            ))
        }
        messages += decoder.finish()
        return (messages, decoder.statistics)
    }
}

public func morseTests() -> [TestCase] {
    [
        TestCase(name: "Morse decodes common letters numbers and punctuation from synthetic audio") {
            let text = "ABCDEFGHIJKLMNOPQRSTUVWXYZ 0123456789 .,?'!/()&:;=+-_\"$@"
            let samples = MorseFixture.audio(text, wordsPerMinute: 25)
            let result = try MorseFixture.decode(samples, chunkSize: 4_093)
            try expectEqual(result.messages.map(\.text).joined(), text, "statistics=\(result.statistics)")
            try expectEqual(result.messages.first?.toneFrequencyHz, 600)
            try expectNear(result.messages.first?.estimatedWordsPerMinute ?? 0, 25, tolerance: 0.6)
        },
        TestCase(name: "Morse decodes across the configured speed range") {
            for speed in [5.0, 8.0, 15.0, 25.0, 40.0] {
                let text = speed <= 8 ? "E" : "CQ 5"
                let samples = MorseFixture.audio(text, wordsPerMinute: speed)
                let result = try MorseFixture.decode(samples, chunkSize: 997)
                try expectEqual(result.messages.map(\.text).joined(), text, "wpm=\(speed), statistics=\(result.statistics)")
                try expectNear(result.messages.first?.estimatedWordsPerMinute ?? 0, speed, tolerance: 0.6)
            }
        },
        TestCase(name: "Morse literal lone dash and dot decode at slow normal and fast speeds") {
            for (speed, minimum, maximum) in [(10.0, 8.0, 12.0), (20.0, 18.0, 22.0), (30.0, 28.0, 32.0)] {
                let configuration = MorseConfiguration(
                    minimumWordsPerMinute: minimum, maximumWordsPerMinute: maximum
                )
                for includeGap in [false, true] {
                    for text in ["T", "E"] {
                        let samples = MorseFixture.audio(
                            text, wordsPerMinute: speed,
                            trailingSamples: includeGap ? 2_400 : 0,
                            includeFinalGap: includeGap
                        )
                        let result = try MorseFixture.decode(samples, configuration: configuration, chunkSize: 733)
                        try expectEqual(
                            result.messages.map(\.text), [text],
                            "text=\(text), wpm=\(speed), gap=\(includeGap), statistics=\(result.statistics)"
                        )
                    }
                }
            }
        },
        TestCase(name: "Morse suppresses ambiguous default-config lone dashes without trailing silence") {
            for speed in [15.0, 20.0, 30.0] {
                let samples = MorseFixture.audio(
                    "T", wordsPerMinute: speed, trailingSamples: 0, includeFinalGap: false
                )
                let result = try MorseFixture.decode(samples, chunkSize: 733)
                try expect(result.messages.isEmpty, "wpm=\(speed), messages=\(result.messages)")
                try expectEqual(result.statistics.suppressedAmbiguousMarks, 1)
                let withGap = MorseFixture.audio("T", wordsPerMinute: speed)
                let gapResult = try MorseFixture.decode(withGap, chunkSize: 733)
                try expectEqual(gapResult.messages.map(\.text), ["T"], "wpm=\(speed)")
            }
            let slow = try MorseFixture.decode(
                MorseFixture.audio("T", wordsPerMinute: 10, trailingSamples: 0, includeFinalGap: false)
            )
            try expectEqual(slow.messages.map(\.text), ["T"], "statistics=\(slow.statistics)")
        },
        TestCase(name: "Morse timing recovery tracks plus and minus 1.5 percent clock drift") {
            for scale in [0.985, 1.015] {
                let samples = MorseFixture.audio(
                    "DRIFT 5", wordsPerMinute: 22, toneOffsetHz: scale < 1 ? -9 : 9,
                    noise: 0.02, clockScale: scale
                )
                let result = try MorseFixture.decode(samples, chunkSize: 503)
                try expectEqual(result.messages.map(\.text).joined(), "DRIFT 5", "scale=\(scale), statistics=\(result.statistics)")
                try expectNear(result.messages.first?.estimatedWordsPerMinute ?? 0, 22 * scale, tolerance: 0.8)
            }
        },
        TestCase(name: "Morse supports configurable tone and Farnsworth spacing") {
            let samples = MorseFixture.audio(
                "FARNSWORTH 10", wordsPerMinute: 25, toneFrequencyHz: 720,
                farnsworthWordsPerMinute: 10
            )
            let configuration = MorseConfiguration(
                toneFrequencyHz: 720, threshold: 0.08,
                farnsworthWordsPerMinute: 10
            )
            let result = try MorseFixture.decode(samples, configuration: configuration, chunkSize: 887)
            try expectEqual(result.messages.map(\.text).joined(), "FARNSWORTH 10", "statistics=\(result.statistics)")
            try expectEqual(result.messages.first?.toneFrequencyHz, 720)
            try expectNear(result.messages.first?.estimatedWordsPerMinute ?? 0, 25, tolerance: 0.6)
            try expect(result.statistics.wordGaps >= 1)
            let tone800 = MorseFixture.audio("TONE 800", toneFrequencyHz: 800)
            let tone800Result = try MorseFixture.decode(
                tone800, configuration: MorseConfiguration(
                    toneFrequencyHz: 800, minimumWordsPerMinute: 10, maximumWordsPerMinute: 30
                ), chunkSize: 991
            )
            try expectEqual(tone800Result.messages.map(\.text), ["TONE 800"], "statistics=\(tone800Result.statistics)")
        },
        TestCase(name: "Morse noise wrong tones and short interference do not invent text") {
            var state: UInt64 = 0x1234_5678_9abc_def0
            let noise = (0..<48_000).map { _ -> Float in
                state = state &* 6_364_136_223_846_793_005 &+ 1
                return Float(Int64(state >> 40)) / Float(Int64.max) * 0.8
            }
            let wrongTone = MorseFixture.audio("FALSE", toneFrequencyHz: 1_800)
            var clicks = [Float](repeating: 0, count: 48_000)
            for start in stride(from: 0, to: clicks.count, by: 4_800) {
                for index in start..<min(start + 120, clicks.count) {
                    clicks[index] = Float(0.7 * sin(2 * Double.pi * 600 * Double(index) / 48_000))
                }
            }
            for samples in [noise, wrongTone, clicks] {
                let result = try MorseFixture.decode(samples, chunkSize: 733)
                try expect(result.messages.isEmpty, "unexpected=\(result.messages), statistics=\(result.statistics)")
            }
        },
        TestCase(name: "Morse rejects DC offsets without losing timing") {
            let samples = MorseFixture.audio("DC 5", dcOffset: 0.35)
            let result = try MorseFixture.decode(samples, chunkSize: 947)
            try expectEqual(result.messages.map(\.text).joined(), "DC 5", "statistics=\(result.statistics)")
        },
        TestCase(name: "Morse output is invariant to one-sample and uneven chunks") {
            let samples = MorseFixture.audio("CQ 5", wordsPerMinute: 40, noise: 0.01)
            let reference = try MorseFixture.decode(samples)
            try expectEqual(reference.messages.map(\.text).joined(), "CQ 5")
            for size in [1, 7, 31, 119, 120, 121, 997, 4_096] {
                let split = try MorseFixture.decode(samples, chunkSize: size)
                try expectEqual(split.messages, reference.messages, "chunkSize=\(size)")
                try expectEqual(split.statistics, reference.statistics, "chunkSize=\(size)")
            }
        },
        TestCase(name: "Morse stereo downmix preserves text and reports frame sample ranges") {
            let mono = MorseFixture.audio("STEREO 2", leadingSamples: 480)
            var stereo = [Float]()
            stereo.reserveCapacity(mono.count * 2)
            for sample in mono {
                stereo.append(sample)
                stereo.append(0)
            }
            let result = try MorseFixture.decode(stereo, chunkSize: 1_027, channelLayout: .stereo)
            try expectEqual(result.messages.map(\.text).joined(), "STEREO 2", "statistics=\(result.statistics)")
            try expectEqual(result.statistics.samplesProcessed, UInt64(mono.count))
            guard let range = result.messages.first?.sampleRange else { throw TestFailure("Missing sample range") }
            try expect(abs(Int(range.lowerBound) - 480) <= 16, "range=\(range)")
            try expect(range.upperBound < UInt64(mono.count))
        },
        TestCase(name: "Morse finish flushes an active final mark once without trailing silence") {
            let samples = MorseFixture.audio("SOS", trailingSamples: 0, includeFinalGap: false)
            let decoder = try MorseDecoder()
            var messages = decoder.process(AudioBuffer(samples: samples, sampleRate: 48_000))
            messages += decoder.finish()
            let count = messages.count
            messages += decoder.finish()
            try expectEqual(messages.map(\.text).joined(), "SOS", "statistics=\(decoder.statistics)")
            try expectEqual(messages.count, count)
            try expectEqual(decoder.statistics.messages, UInt64(count))
        },
        TestCase(name: "Morse reset clears partial state statistics and sample accounting") {
            let decoder = try MorseDecoder()
            let partial = MorseFixture.audio("RESET", wordsPerMinute: 20)
            _ = decoder.process(AudioBuffer(samples: Array(partial.prefix(12_337)), sampleRate: 48_000))
            decoder.reset()
            try expectEqual(decoder.statistics, MorseStatistics())
            let valid = MorseFixture.audio("AFTER", leadingSamples: 0)
            var messages = decoder.process(AudioBuffer(samples: valid, sampleRate: 48_000))
            messages += decoder.finish()
            try expectEqual(messages.map(\.text).joined(), "AFTER", "statistics=\(decoder.statistics)")
            try expect((messages.first?.sampleRange.lowerBound ?? UInt64.max) <= 120)
        },
        TestCase(name: "Morse invalid audio resets cleanly and later audio decodes") {
            let decoder = try MorseDecoder()
            let invalid = [
                AudioBuffer(samples: [0, 1], sampleRate: 44_100),
                AudioBuffer(samples: [0, .nan], sampleRate: 48_000),
                AudioBuffer(samples: [0, .infinity], sampleRate: 48_000),
                AudioBuffer(samples: [0, 1, 2], sampleRate: 48_000, channelLayout: .stereo),
            ]
            for audio in invalid {
                _ = decoder.process(audio)
                try expectEqual(decoder.statistics, MorseStatistics())
            }
            let samples = MorseFixture.audio("VALID")
            var messages = decoder.process(AudioBuffer(samples: samples, sampleRate: 48_000))
            messages += decoder.finish()
            try expectEqual(messages.map(\.text).joined(), "VALID")
        },
        TestCase(name: "Morse rejects invalid tone threshold speed Farnsworth and text configuration") {
            func rejects(_ body: () throws -> Void) throws {
                do {
                    try body()
                    throw TestFailure("Expected Morse configuration rejection")
                } catch is MorseConfigurationError {}
            }
            for frequency in [0.0, 199.0, 3_001.0, .nan, .infinity] {
                try rejects { _ = try MorseDecoder(configuration: MorseConfiguration(toneFrequencyHz: frequency)) }
            }
            for threshold in [0.0, 0.96, .nan, .infinity] {
                try rejects { _ = try MorseDecoder(configuration: MorseConfiguration(threshold: threshold)) }
            }
            for (minimum, maximum) in [(0.0, 20.0), (20.0, 20.0), (30.0, 20.0), (5.0, 81.0), (.nan, 20.0)] {
                try rejects {
                    _ = try MorseDecoder(configuration: MorseConfiguration(
                        minimumWordsPerMinute: minimum, maximumWordsPerMinute: maximum
                    ))
                }
            }
            for speed in [4.0, 40.0, .nan, .infinity] {
                try rejects {
                    _ = try MorseDecoder(configuration: MorseConfiguration(farnsworthWordsPerMinute: speed))
                }
            }
            for limit in [0, -1, 4_097] {
                try rejects { _ = try MorseDecoder(configuration: MorseConfiguration(maximumTextCharacters: limit)) }
            }
        },
        TestCase(name: "Morse bounds each emitted message while preserving all decoded text") {
            let text = "ABCDEFGHIJKL"
            let samples = MorseFixture.audio(text, wordsPerMinute: 25)
            let result = try MorseFixture.decode(
                samples, configuration: MorseConfiguration(maximumTextCharacters: 8), chunkSize: 1_001
            )
            try expectEqual(result.messages.map(\.text).joined(), text, "statistics=\(result.statistics)")
            try expect(result.messages.count >= 2)
            try expect(result.messages.allSatisfy { !$0.text.isEmpty && $0.text.count <= 8 })
            try expectEqual(result.statistics.messages, UInt64(result.messages.count))
            let spaced = try MorseFixture.decode(
                MorseFixture.audio("ABC DEF GHI", wordsPerMinute: 25),
                configuration: MorseConfiguration(maximumTextCharacters: 5), chunkSize: 1_001
            )
            try expectEqual(spaced.messages.map(\.text).joined(), "ABC DEF GHI")
            try expect(spaced.messages.allSatisfy { $0.text.count <= 5 })
        },
        TestCase(name: "Morse progress is bounded monotonic and reaches completion") {
            let decoder = try MorseDecoder()
            var values = [Double]()
            let samples = MorseFixture.audio("PROGRESS", wordsPerMinute: 30)
            _ = decoder.process(AudioBuffer(samples: samples, sampleRate: 48_000)) { values.append($0) }
            _ = decoder.finish()
            try expectEqual(values.first, 0)
            try expectEqual(values.last, 1)
            try expect(zip(values, values.dropFirst()).allSatisfy { $0 <= $1 })
            try expect(values.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 })
            var emptyProgress = [Double]()
            _ = decoder.process(AudioBuffer(samples: [], sampleRate: 48_000)) { emptyProgress.append($0) }
            try expectEqual(emptyProgress, [0, 1])
        },
    ]
}
