import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

// Downlinks 1 and 6 of mutability/dump978 sample-data.txt.gz. The check bytes were
// independently generated using a shortened GF(256) RS encoder, first root 120, primitive 0x187.
private let basic = "00A66EF135445D525A0C05191190212048006CB82BC4D53A5B2BB0A8EC6E"
private let extended = "08A66EF1353E2D525FD4050911882AA038101D06B85D440BE2A4C2A0000590000000D0E3C7CCB1FED50A5AFD9D6AA963"

private func uatPulse(_ hex: String, rate: Double = 2.4e6, errors: Int = 0, offset: Double = 18_000) -> [Float] {
    var bytes: [UInt8] = []
    let digits = hex.compactMap(\.hexDigitValue)
    for i in stride(from: 0, to: digits.count, by: 2) {
        let index = i / 2
        let mask = index % 3 == 0 && index / 3 < errors ? UInt8(index + 71) : 0
        bytes.append(UInt8(digits[i] * 16 + digits[i + 1]) ^ mask)
    }
    var symbols = (0..<36).reversed().map { (0xEACDDA4E2 >> $0) & 1 }
    for byte in bytes { symbols += (0..<8).reversed().map { Int((byte >> $0) & 1) } }
    let signs: [Double] = symbols.map { $0 == 1 ? 1.0 : -1.0 }
    let total = signs.reduce(into: [0.0]) { $0.append(($0.last ?? 0) + $1) }
    let bitRate = 25e6 / 24
    var iq = [Float](repeating: 0, count: 118)
    for sample in 0..<Int(ceil(Double(signs.count) * rate / bitRate - 0.4)) {
        let t = (Double(sample) + 0.4) * bitRate / rate
        let i = Int(t)
        let integral = total[i] + signs[i] * (t - Double(i))
        let phase = 2 * .pi * (integral * 312_500 + t * offset) / bitRate
        iq.append(Float(0.5 * cos(phase) + 0.025 * sin(t * 18.6)))
        iq.append(Float(0.5 * sin(phase) + 0.025 * cos(t * 21.3)))
    }
    return iq + [Float](repeating: 0, count: 1024)
}

private func uatBuffer(_ values: [Float], rate: Double = 2.4e6, first: UInt64? = nil) -> IQBuffer {
    IQBuffer(samples: values, sampleRate: rate, centerFrequency: UATReceiver.frequencyHz, firstSampleIndex: first)
}

func uatTests() -> [TestCase] {
    var tests = [
        TestCase(name: "aviation UAT recovers short and long formats across fractional sampling rates") {
            for rate in [2e6, 2.048e6, 25e6 / 12, 2.4e6, 3.2e6, 6.4e6] {
                let rx = UATReceiver()
                let first = rx.process(uatBuffer(uatPulse(basic, rate: rate), rate: rate))
                try expectEqual(first.frames, 1, "UAT basic at \(rate)")
                try expectEqual(first.aircraft.first?.altitudeFeet, 1000)
                let more = uatPulse(extended, rate: rate, offset: -33_000)
                var result = ADSBSnapshot()
                for i in stride(from: 0, to: more.count, by: 74) {
                    result = rx.process(uatBuffer(Array(more[i..<min(i + 74, more.count)]), rate: rate))
                }
                try expectEqual(result.frames, 2, "UAT long at \(rate)")
                guard let contact = result.aircraft.first else { throw TestFailure("Missing aircraft") }
                try expectEqual(contact.address, "A66EF1")
                try expectEqual(contact.uatType, 1)
                try expectEqual(contact.callsign, "N5130E")
                try expectEqual(contact.altitudeFeet, 975)
                try expectNear(contact.latitude ?? 0, 37.436385, tolerance: 0.000001)
                try expectNear(contact.longitude ?? 0, -122.08055, tolerance: 0.000001)
                try expectNear(contact.speedKnots ?? 0, 128.316, tolerance: 0.01)
                try expectNear(contact.trackDegrees ?? 0, 139.108, tolerance: 0.01)
                try expectEqual(contact.verticalFeetPerMinute, -128)
                try expect(result.csv.contains("A66EF1,N5130E"))
            }
        },
        TestCase(name: "aviation UAT corrects 6 or 7 damaged octets including the format byte") {
            for (word, limit) in [(basic, 6), (extended, 7)] {
                let fixed = UATReceiver().process(uatBuffer(uatPulse(word, errors: limit)))
                try expectEqual(fixed.aircraft.first?.correctedSymbols, limit)
                try expectEqual(fixed.aircraft.first?.address, "A66EF1")
                let broken = UATReceiver().process(uatBuffer(uatPulse(word, errors: limit + 1)))
                try expectEqual(broken.frames, 0)
            }
        },
        TestCase(name: "aviation UAT resets on sample gaps and validates the capture band") {
            let input = uatPulse(extended)
            let rx = UATReceiver()
            _ = rx.process(uatBuffer(Array(input.prefix(900)), first: 0))
            let partial = rx.process(uatBuffer(Array(input.dropFirst(900)), first: 451))
            try expectEqual(partial.frames, 0)
            try expect(rx.process(uatBuffer(input, rate: 1.024e6)).issue != nil)
            try expect(rx.process(IQBuffer(samples: input, sampleRate: 2.4e6, centerFrequency: 1090e6)).issue != nil)
            try expectEqual(rx.process(uatBuffer(input)).frames, 1)
            let processor = try ReceiverProcessor(fftSize: 2048, mode: .raw, squelchDBFS: 0)
            await processor.setTrafficDecoder(.uat)
            let snapshot = try await processor.process(uatBuffer(input + [Float](repeating: 0, count: 4096)))
            try expectEqual(snapshot.adsbSnapshot?.aircraft.first?.callsign, "N5130E")
        }
    ]
    if ProcessInfo.processInfo.environment["CHROMASDR_UI_SMOKE"] == "1" {
        tests.append(TestCase(name: "aviation UAT 978 playback opens the aircraft downlink automatically") {
            let input = uatPulse(extended) + [Float](repeating: 0, count: 4096)
            try await checkTrafficPlayback(uatBuffer(input), contact: "N5130E")
        })
    }
    if let path = ProcessInfo.processInfo.environment["CHROMASDR_UAT_IQ_TEST"] {
        tests.append(TestCase(name: "aviation UAT remodulated dump978 downlinks from SigMF") {
            let source = try IQPlaybackSource(dataFileURL: URL(fileURLWithPath: path), rateMultiplier: 100)
            let receiver = UATReceiver()
            var result = ADSBSnapshot()
            try await source.play()
            while let buffer = try await source.next() {
                result = receiver.process(buffer)
            }
            print("dump978 at \(source.metadata.sampleRate) Hz: \(result.frames) frames, \(result.aircraft.count) aircraft")
            try expectEqual(result.frames, 439)
            try expectEqual(result.aircraft.count, 23)
            try expect(result.aircraft.contains { $0.callsign == "N5130E" })
            // dump978 reports ED7233 far from the other 22 Bay Area positions.
            let plot = TrafficProjection(result.aircraft.compactMap { aircraft in
                TrafficPosition(aircraft.address, latitude: aircraft.latitude, longitude: aircraft.longitude,
                                ageSeconds: aircraft.lastPositionSeconds.map { result.sampleSeconds - $0 }, maximumAge: 30)
            })
            try expectEqual(plot.marks.count, 23)
            try expectEqual(plot.nearby?.marks.count, 22)
            try expectEqual(plot.nearby?.marks.contains { $0.id == "ED7233" }, false)
        })
    }
    return tests
}
