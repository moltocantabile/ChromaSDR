import RTLOscillatorPack
import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRHardware
import Foundation

func fundamentalTextTests() -> [TestCase] {
    [
        TestCase(name: "fundamental text keeps 32 distinct PLL words across divider ranges") {
            for center in [50e6, 100e6, 145e6, 325e6, 433.92e6, 600e6, 915e6, 1.6e9] {
                let channel = try FundamentalChannel(centerHz: center)
                try expectEqual(Set(channel.programmedHz).count, 32)
                try expectEqual(try channel.targetsHz.map(RTLOscillatorDriver.predict), channel.programmedHz)
                try expectEqual(channel.receiverHz, center + 315_000)
                let plan = try RTLOscillatorPlan(fundamentalText: "DX", symbolSeconds: 0.03125, centerHz: center)
                try expectEqual(plan.centerHz, center)
                try expectEqual(plan.programmedHz, try FundamentalText.encode("DX").map { channel.programmedHz[$0] })
            }
            for hz in [Double.nan, -1, 325_000_000.1, 20e6, 442_500_000, 885_000_000, 1_760_000_000] {
                try expect((try? FundamentalChannel(centerHz: hz)) == nil)
            }
        },
        TestCase(name: "325 MHz keyed clock keeps the PLL grid and rejects incompatible modes") {
            let plan = try RTLOscillatorPlan(fundamentalText: "TX", symbolSeconds: 0.25, keyReference: true)
            let original = try RTLOscillatorPlan(fundamentalText: "TX", symbolSeconds: 0.25)
            try expectEqual(plan.programmedHz, original.programmedHz)
            try expect(plan.reference == .keyed && original.reference == .off)
            let pilot = try RTLOscillatorPlan(fundamentalText: "TX", symbolSeconds: 1.5)
            try expect(pilot.reference == .fixed)
            let frequencies = try FundamentalChannel(centerHz: 325e6).programmedHz
            let rates = try frequencies.map { try RTLOscillatorDriver.keyedRate(programmedHz: $0) }
            try expectEqual(Set(rates).count, 32)
            for (frequency, rate) in zip(frequencies, rates) {
                try expect(abs(316_800_000 + 4 * Double(rate) - 55 - frequency) <= 2)
            }
            for (freq, seconds) in [(915e6, 1.0), (325e6, 0.125)] {
                try expect((try? RTLOscillatorPlan(fundamentalText: "A", symbolSeconds: seconds,
                                                   centerHz: freq, keyReference: true)) == nil)
                try expect((try? FundamentalReceiver(symbolSeconds: seconds, centerHz: freq, keyReference: true)) == nil)
            }
            try expect((try? RTLOscillatorDriver.keyedRate(programmedHz: .nan)) == nil)
        },
        TestCase(name: "325 MHz keyed clock acquires consecutive frames with drift and no pilot") {
            let receiver = try FundamentalReceiver(symbolSeconds: 0.25, inputRateHz: 65_536,
                                                    inputCenterHz: 325e6, keyReference: true)
            var received = [String]()
            var index: UInt64 = 0
            func consume(_ data: [Float]) throws {
                let iq = IQBuffer(samples: data, sampleRate: 65_536, centerFrequency: 325e6, firstSampleIndex: index)
                index += UInt64(iq.count)
                received += try receiver.consume(iq)
            }
            try consume([Float](repeating: 0, count: 11_434))
            let messages = ["WAVE", "é"]
            var drift = -41.0
            for text in messages {
                let plan = try RTLOscillatorPlan(fundamentalText: text, symbolSeconds: 0.25,
                                                 compact: true, keyReference: true)
                for (i, hz) in plan.programmedHz.enumerated() {
                    let freq = hz - 325e6 + 634 + drift
                    var data = [Float](repeating: 0, count: 32_768)
                    for j in 0..<16_384 {
                        let angle = 2 * Double.pi * freq * Double(j) / 65_536 + Double(i)
                        data[2 * j] = Float(0.3 * cos(angle))
                        data[2 * j + 1] = Float(0.3 * sin(angle))
                    }
                    try consume(data)
                    drift += 0.61
                }
            }
            try consume([Float](repeating: 0, count: 32_768))
            try expectEqual(received, messages)
            try expect(!receiver.tracksPilot && !receiver.hasReference && receiver.gaps == 0)
        },
        TestCase(name: "fundamental text acquires direct 915 MHz tones in asynchronous I/Q with a strong stationary line") {
            let seconds = 1.0 / 128
            let plan = try RTLOscillatorPlan(fundamentalText: "RX", symbolSeconds: seconds, centerHz: 915e6)
            let decoder = try FundamentalReceiver(symbolSeconds: seconds, centerHz: plan.centerHz)
            var results: [String] = []
            var index: UInt64 = 0
            func receive(_ data: [Float]) throws {
                let input = IQBuffer(samples: data, sampleRate: 2_097_152, centerFrequency: 915_315_000,
                                     firstSampleIndex: index)
                index += UInt64(input.count)
                results += try decoder.consume(input)
            }
            try receive([Float](repeating: 0, count: 38_422))
            let jammer = decoder.channel.programmedHz[7] + 1830 - decoder.channel.receiverHz
            let fixed = 2 * Double.pi * jammer / 2_097_152
            for (i, tuned) in plan.programmedHz.enumerated() {
                let drift = 1800 + Double(i)
                let phase = 2 * Double.pi * (tuned + drift - 915_315_000) / 2_097_152
                var samples = [Float]()
                samples.reserveCapacity(32_768)
                for j in 0..<16_384 {
                    let angle = Double(j) * phase
                    let line = Double(j + i * 16_384) * fixed
                    samples.append(Float(0.2 * cos(angle) + 0.75 * cos(line)))
                    samples.append(Float(0.2 * sin(angle) + 0.75 * sin(line)))
                }
                try receive(samples)
            }
            try receive([Float](repeating: 0, count: 65_536))
            try expectEqual(results, ["RX"])
            try expect(!decoder.tracksPilot && decoder.gaps == 0)
        },
        TestCase(name: "fundamental listener selects supported rates, gain and tuning near a band edge") {
            try await MainActor.run {
                let channel = try FundamentalChannel(centerHz: 915e6)
                let radio = DeviceDescriptor(id: "remote", name: "Remote RX", transport: .remote,
                    frequencyRange: 800e6...915e6, sampleRates: [32_000, 225_001, 2_048_000], gainRange: 0...49.6)
                let plan = try FundamentalListener.configuration(radio, channel: channel)
                try expectEqual(plan.sampleRate, 2_048_000)
                try expectEqual(plan.centerFrequency, 914_685_000)
                try expectEqual(plan.gainDB, 49.6)
                try expect((try? FundamentalListener.configuration(radio, channel: channel, gain: "68")) == nil)
                let narrow = DeviceDescriptor(id: "narrow", name: "Narrow", transport: .soapy,
                    frequencyRange: 800e6...920e6, sampleRates: [48_000])
                try expect((try? FundamentalListener.configuration(narrow, channel: channel)) == nil)
            }
        },
        TestCase(name: "fundamental receiver decodes fractional sample intervals and configurable clock differences") {
            let plan = try RTLOscillatorPlan(fundamentalText: "RX", symbolSeconds: 1.0 / 128, centerHz: 915e6)
            for rate in [225_001.0, 2_048_000.0] {
                let tune = 915e6 - min(315_000, floor(rate / 5))
                let decoder = try FundamentalReceiver(symbolSeconds: plan.symbolSeconds, centerHz: plan.centerHz,
                    inputRateHz: rate, inputCenterHz: tune, relativePPM: -3)
                var index = 0
                var results = [String]()
                for (i, tuned) in plan.programmedHz.enumerated() {
                    let phase = 2 * Double.pi * (tuned - 2745 - tune) / rate
                    let end = Int((Double(i + 1) * rate / 128).rounded())
                    let input = (0..<(end - index)).flatMap { j -> [Float] in
                        let angle = Double(j) * phase
                        return [Float(cos(angle)), Float(sin(angle))]
                    }
                    results += try decoder.consume(IQBuffer(samples: input, sampleRate: rate, centerFrequency: tune,
                        firstSampleIndex: UInt64(index)))
                    index = end
                }
                results += try decoder.consume(IQBuffer(samples: [Float](repeating: 0, count: 65536), sampleRate: rate,
                    centerFrequency: tune, firstSampleIndex: UInt64(index)))
                try expectEqual(results, ["RX"])
            }
        },
        TestCase(name: "325 MHz text listener releases Pluto on Stop and readback mismatch") {
            try await checkListenerLifecycle()
        },
        TestCase(name: "325 MHz text uses CRC-16 CCITT-FALSE, distinct PLL words and bounded UTF-8") {
            try expectEqual(FundamentalText.crc(Array("123456789".utf8)), 0x29b1)
            let tones = try FundamentalText.offsetsHz.map { try RTLOscillatorDriver.predict(325_000_000 + $0) }
            try expectEqual(Set(tones).count, 32)
            for duration in FundamentalText.symbolSeconds {
                let plan = try RTLOscillatorPlan(fundamentalText: "脉冲脉冲", symbolSeconds: duration)
                try expectEqual(plan.durationSeconds, 138 * duration)
                try expectEqual(plan.toneCount, 32)
                try expectEqual(plan.programmedHz.prefix(4).map { $0 }, [7, 26, 11, 3].map { tones[$0] })
            }
            try expect((try? FundamentalText.encode("")) == nil)
            try expect((try? FundamentalText.encode("脉冲脉冲a")) == nil)
            try expect((try? FundamentalReceiver(symbolSeconds: .nan)) == nil)
            try expect((try? RTLOscillatorPlan(fundamentalText: "A", symbolSeconds: 0)) == nil)
        },
        TestCase(name: "325 MHz text tracks in-band phase and recovers consecutive unknown starts and lengths") {
            let first = try FundamentalText.encode("GO")
            let second = try FundamentalText.encode("π!")
            let receiver = try FundamentalReceiver(symbolSeconds: 1)
            var stream = ProjectionStream(receiver: receiver)
            stream.feed(nil, count: 187)
            for (index, tone) in first.enumerated() {
                stream.feed(index == 16 || index == 27 ? nil : tone)
            }
            stream.feed(nil, count: 347)
            for tone in second { stream.feed(tone) }
            stream.feed(nil, count: 512)
            try expectEqual(stream.results, ["GO", "π!"])
            try expectEqual(receiver.gaps, 0)
        },
        TestCase(name: "325 MHz text decodes packed and UTF-8 frames without a format hint") {
            let seconds = 0.5
            let receiver = try FundamentalReceiver(symbolSeconds: seconds)
            try expect(receiver.tracksPilot)
            var stream = ProjectionStream(receiver: receiver)
            stream.feed(nil, count: 283)
            let messages = ["ABCD", "COPY!", "TEST.?", "ONE,TWO", "ABCDEFGH", "GOOD COPY",
                            "NATIVE SDR", "HELLO WORLD", "HELLO WORLD!", "Aé!3", "123456", "OK"]
            for text in messages {
                let tones = try FundamentalText.encode(text, compact: true)
                let original = try FundamentalText.encode(text)
                if ["Aé!3", "123456", "OK"].contains(text) {
                    try expectEqual(tones, original)
                } else {
                    try expectEqual(tones.count, 42 + 8 * ((4 + 5 * text.utf8.count + 7) / 8))
                }
                for tone in tones { stream.feed(tone, count: 128) }
            }
            stream.feed(nil, count: 512)
            try expectEqual(stream.results, messages)
        },
        TestCase(name: "325 MHz text follows a verified boundary through a faded next preamble") {
            let seconds = 1.125
            let receiver = try FundamentalReceiver(symbolSeconds: seconds)
            var stream = ProjectionStream(receiver: receiver)
            stream.feed(nil, count: 321)
            for text in ["SYNC", "OK", "π"] {
                for (index, tone) in try FundamentalText.encode(text).enumerated() {
                    let faded = text == "OK" && (3..<12).contains(index)
                    stream.feed(faded ? nil : tone, count: 288)
                }
            }
            stream.feed(nil, count: 512)
            try expectEqual(stream.results, ["SYNC", "OK", "π"])
        },
        TestCase(name: "325 MHz text checks a close alternate path and rejects a dominant wrong CRC") {
            let frame = try FundamentalText.encode("SOS")
            for competing in [1.08, 8.0] {
                var stream = try ProjectionStream(receiver: FundamentalReceiver(symbolSeconds: 0.75))
                stream.feed(nil, count: 320)
                for tone in frame.dropLast(11) { stream.feed(tone, count: 192) }
                // Erase the last CRC bit and nine tail symbols. In the final
                // symbol a flipped CRC bit changes all five output bits.
                stream.feed(nil, count: 10 * 192)
                stream.feed(frame.last, count: 192, alternate: competing)
                stream.feed(nil, count: 512)
                try expectEqual(stream.results, competing < 2 ? ["SOS"] : [])
            }
        },
        TestCase(name: "325 MHz text rejects valid code with wrong CRC, missing pilot and split frames") {
            var stream = try ProjectionStream(receiver: FundamentalReceiver(symbolSeconds: 1))
            let original = try FundamentalText.encode("ABC")
            let other = try FundamentalText.encode("XBC")
            // The last ten payload bits match, so the second CRC and tail start in the same state.
            let invalid = original.dropLast(26) + other.suffix(26)
            stream.feed(nil, count: 291)
            for tone in invalid { stream.feed(tone) }
            stream.feed(nil, count: 512)
            for tone in original { stream.feed(tone, pilot: false) }
            for (index, tone) in original.enumerated() {
                if index == 22 {
                    let input = IQBuffer(samples: [0, 0], sampleRate: FundamentalText.sampleRateHz,
                                         centerFrequency: FundamentalText.receiverHz, discontinuity: true)
                    let output = try stream.receiver.consume(input)
                    try expect(output.isEmpty)
                    try expect(!stream.receiver.synchronized && !stream.receiver.hasReference)
                }
                stream.feed(tone)
            }
            stream.feed(nil, count: 512)
            try expectEqual(stream.receiver.gaps, 1)
            try expect(stream.results.isEmpty)
            let bad = IQBuffer(samples: [0, 0], sampleRate: 1e6, centerFrequency: 1.3e9)
            try expect((try? stream.receiver.consume(bad)) == nil)
        }
    ]
}

// Inject after tone projection. Phase accelerates across the whole stream,
// including silence, and frame boundaries need not align to 125 ms ticks.
private struct ProjectionStream {
    let receiver: FundamentalReceiver
    var results: [String] = []
    var time = 0.0

    mutating func feed(_ tone: Int?, count: Int = 256, pilot: Bool = true, alternate: Double = 0) {
        for _ in 0..<count {
            let angle = 2 * Double.pi * (7.3 * time + 0.03 * time * time)
            let wave = SIMD2(cos(angle), sin(angle))
            var row = [SIMD2<Double>](repeating: .zero, count: 33)
            if pilot { row[0] = wave }
            if let tone {
                row[tone + 1] = wave
                if alternate > 0 { row[(tone ^ 31) + 1] = wave * alternate }
            }
            if let message = receiver.appendProjection(row) { results.append(message) }
            time += 1 / 256.0
        }
    }
}

private actor TextRadio: SDRDevice, DeviceRepository {
    nonisolated let descriptor = DeviceDescriptor(
        id: "pluto:test-text", name: "Text test", transport: .pluto,
        frequencyRange: 325e6...3.8e9, sampleRates: [FundamentalText.sampleRateHz])
    private let valid: Bool
    private(set) var stops = 0
    nonisolated let stream = AsyncStream<IQBuffer>.makeStream()

    init(valid: Bool) { self.valid = valid }
    func discover() -> [DeviceDescriptor] { [descriptor] }
    func open(_ descriptor: DeviceDescriptor) -> any SDRDevice { self }
    func start(configuration: ReceiverConfiguration) {
        stream.continuation.yield(IQBuffer(samples: [0, 0], sampleRate: configuration.sampleRate,
                                          centerFrequency: configuration.centerFrequency))
    }
    func update(configuration: ReceiverConfiguration) {}
    func stop() { stops += 1; stream.continuation.finish() }
    nonisolated func samples() -> AsyncStream<IQBuffer> { stream.stream }
    func readback() -> ReceiverReadback? {
        ReceiverReadback(frequencyHz: valid ? 325_315_000 : 1_300_000_000,
                         sampleRateHz: 2_097_151, gainDB: 68, bandwidthHz: nil)
    }
}

@MainActor
private func checkListenerLifecycle() async throws {
    let listener = FundamentalListener()
    let valid = TextRadio(valid: true)
    listener.start(valid.descriptor, seconds: 2, hardware: valid)
    try await waitForWorkspace("No listener update") { listener.status.contains("Searching") }
    listener.stop()
    await listener.waitForCompletion()
    try expect(!listener.running && listener.messages.isEmpty)
    let stops = await valid.stops
    try expectEqual(stops, 1)
    let wrong = TextRadio(valid: false)
    listener.start(wrong.descriptor, seconds: 2, hardware: wrong)
    await listener.waitForCompletion()
    try expect(!listener.running && listener.status.contains("readback"))
    let releases = await wrong.stops
    try expectEqual(releases, 1)
}
