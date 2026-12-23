import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

// GPSD AIVDM example 177KQJ5000G?tO`K>RA1wUbN0TKH, unarmored.
private let classA: [UInt8] = [
    0x04, 0x71, 0xdb, 0x85, 0xa1, 0x40, 0x00, 0x05, 0xcf, 0xf1, 0xfa,
    0x1b, 0x3a, 0x24, 0x41, 0xfe, 0x5a, 0x9e, 0x02, 0x46, 0xd8
]
private let classB: [UInt8] = [
    0x48, 0x3a, 0x35, 0xbb, 0xc0, 0x00, 0x7b, 0x82, 0x9c, 0x55, 0xc6,
    0x72, 0xe3, 0xd8, 0x45, 0x90, 0x00, 0x00, 0x00, 0x00, 0x00
]
private let staticA: [UInt8] = [
    0x60, 0x71, 0xdb, 0x85, 0xa0, 0x48, 0x12, 0x4e, 0x24, 0x54,
    0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
]

private func waveform(_ payload: [UInt8], carrier: Double, rate: Double, corrupt: Bool = false) -> [Float] {
    let fcs = AX25CRC.compute(payload) ^ (corrupt ? 1 : 0)
    let flag: [UInt8] = [0, 1, 1, 1, 1, 1, 1, 0]
    var bits = (0..<24).map { UInt8($0 % 2) } + flag
    var ones = 0
    for byte in payload + [UInt8(truncatingIfNeeded: fcs), UInt8(fcs >> 8)] {
        for i in 0..<8 {
            let b = (byte >> i) & 1
            bits.append(b)
            ones = b == 1 ? ones + 1 : 0
            if ones == 5 { bits.append(0); ones = 0 }
        }
    }
    var level = 1.0
    let levels = (bits + flag).map { bit in
        if bit == 0 { level = -level }
        return level
    }
    // GMSK BT = 0.4. Integrate Gaussian transitions from adjacent NRZI symbols.
    let scale = sqrt(2.0) * Double.pi * 0.4 / sqrt(log(2.0))
    var iq = [Float](repeating: 0, count: 2 * Int(rate * 0.03))
    var phase = 0.0
    for i in 0..<(iq.count / 2) {
        let t = (Double(i) + 0.33) * 9_600 / rate - 24.4
        let k = Int(floor(t))
        guard k >= 0 && k < levels.count else { continue }
        let u = t - Double(k)
        let early = (levels[max(0, k - 1)] - levels[k]) * erfc(scale * u) / 2
        let late = (levels[min(levels.count - 1, k + 1)] - levels[k]) * erfc(scale * (1 - u)) / 2
        phase += 2 * .pi * (carrier + (levels[k] + early + late) * 2400) / rate
        iq[i * 2] = Float(0.35 * cos(phase) + 0.025 * sin(t * 43.1))
        iq[i * 2 + 1] = Float(0.35 * sin(phase) - 0.025 * cos(t * 17.8))
    }
    return iq
}

private func radio(_ iq: [Float], _ rate: Double = 192_000, first: UInt64? = nil) -> IQBuffer {
    IQBuffer(samples: iq, sampleRate: rate, centerFrequency: AISReceiver.centerHz, firstSampleIndex: first)
}

func aisTests() -> [TestCase] {
    var tests = [
        TestCase(name: "traffic output AIS UDP reproduces the GPSD AIVDM vector from I/Q on loopback") {
            try await checkNMEAOutput(radio(waveform(classA, carrier: 25_000, rate: 192_000)))
        },
        TestCase(name: "AIS plot ignores missing, future and expired coordinates") {
            func position(_ age: Double?) -> TrafficPosition? {
                TrafficPosition("123456789", latitude: 60, longitude: 25, ageSeconds: age, maximumAge: 180)
            }
            try expect(position(0) != nil && position(179.99) != nil)
            try expect(position(180) == nil && position(-1) == nil)
            try expect(position(nil) == nil && position(.nan) == nil)
            try expect(TrafficPosition("123456789", latitude: nil, longitude: 0, ageSeconds: 1, maximumAge: 180) == nil)
        },
        TestCase(name: "AIS dual-channel GMSK, frequency error and arbitrary chunk boundaries") {
            for rate in [96_000.0, 192_000, 2_048_000] {
                let a = waveform(classA, carrier: -24_300, rate: rate)
                let b = waveform(classB, carrier: 23_800, rate: rate)
                let iq = zip(a, b).map(+)
                let receiver = AISReceiver()
                var result = AISSnapshot()
                for first in stride(from: 0, to: iq.count, by: 1994) {
                    let samples = Array(iq[first..<min(iq.count, first + 1994)])
                    result = receiver.process(radio(samples, rate, first: UInt64(first / 2)))
                }
                try expectEqual(result.framesA, 1, "A at \(rate)")
                try expectEqual(result.framesB, 1, "B at \(rate)")
                guard let shipA = result.vessels.first(where: { $0.channel == "A" }),
                      let shipB = result.vessels.first(where: { $0.channel == "B" }) else {
                    throw TestFailure("Missing AIS reports")
                }
                try expectEqual(shipA.mmsi, "477553000")
                try expectNear(shipA.latitude ?? 0, 47.582833, tolerance: 0.00001)
                try expectNear(shipA.longitude ?? 0, -122.345833, tolerance: 0.00001)
                try expectEqual(shipA.courseDegrees, 51)
                try expectEqual(shipB.mmsi, "244150000")
                try expectEqual(shipB.latitude, -43.375)
                try expectEqual(shipB.longitude, 9.125)
                try expectEqual(shipB.speedKnots, 12.3)
                try expectEqual(shipB.courseDegrees, 111.3)
            }
        },
        TestCase(name: "AIS rejects bad FCS, invalid message length, missing samples and mistunes") {
            let rx = AISReceiver()
            let good = waveform(classA, carrier: -25_000, rate: 192_000)
            let bad = waveform(classA, carrier: -25_000, rate: 192_000, corrupt: true)
            let short = waveform(Array(classA.dropLast()), carrier: 25_000, rate: 192_000)
            try expectEqual(rx.process(radio(bad + short)).frames, 0)
            _ = rx.process(radio(Array(good.prefix(5000)), first: 0))
            try expectEqual(rx.process(radio(Array(good.dropFirst(5000)), first: 8000)).frames, 0)
            try expect(rx.process(radio(good, 48_000)).issue != nil)
            try expect(rx.process(IQBuffer(samples: good, sampleRate: 192_000, centerFrequency: 160e6)).issue != nil)
            try expectEqual(rx.process(radio(good)).frames, 1)
        },
        TestCase(name: "AIS processor joins vessel names to positions and resets on decoder switch") {
            let processor = try ReceiverProcessor(fftSize: 2048, mode: .raw, squelchDBFS: 0)
            await processor.setTrafficDecoder(.ais, revision: 3)
            let position = waveform(classA, carrier: -25_000, rate: 192_000)
            let name = waveform(staticA, carrier: 25_000, rate: 192_000)
            let snapshot = try await processor.process(radio(position + name))
            try expectEqual(snapshot.trafficRevision, 3)
            try expectEqual(snapshot.aisSnapshot?.frames, 2)
            try expectEqual(snapshot.aisSnapshot?.vessels.count, 1)
            try expectEqual(snapshot.aisSnapshot?.vessels.first?.name, "RAINIER")
            try expect(snapshot.aisSnapshot?.vessels.first?.latitude != nil)
            try expect(snapshot.aisSnapshot?.csv.contains("477553000,\"RAINIER\"") == true)
            await processor.reset()
            let reset = try await processor.process(radio(position))
            try expectEqual(reset.aisSnapshot?.frames, 1)
            try expect(reset.aisSnapshot?.vessels.first?.name == nil)
            await processor.setTrafficDecoder(.adsb)
            let switched = try await processor.process(radio(position))
            try expect(switched.aisSnapshot == nil)
        }
    ]
    if ProcessInfo.processInfo.environment["CHROMASDR_UI_SMOKE"] == "1" {
        tests.append(TestCase(name: "AIS playback selects dual-channel AIS and exposes the verified MMSI at EOF") {
            let samples = waveform(classA, carrier: -25_000, rate: 192_000)
            try await checkTrafficPlayback(radio(samples), contact: "477553000")
        })
    }
    if let path = ProcessInfo.processInfo.environment["CHROMASDR_AIS_IQ_TEST"] {
        tests.append(TestCase(name: "AIS remodulated Helsinki harbor recording at 192 kS/s signed IQ") {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
            let receiver = AISReceiver()
            var result = AISSnapshot()
            for first in stride(from: 0, to: bytes.count, by: 32_768) {
                let iq = bytes[first..<min(first + 32_768, bytes.count)].map { Float(Int8(bitPattern: $0)) / 128 }
                result = receiver.process(radio(iq, first: UInt64(first / 2)))
            }
            print("Helsinki A \(result.framesA), B \(result.framesB), \(result.vessels.count) vessels")
            try expect(result.framesA >= 8 && result.framesB >= 6 && result.vessels.count >= 7)
            try expect(result.vessels.contains { $0.id == 230108590 })
        })
    }
    return tests
}
