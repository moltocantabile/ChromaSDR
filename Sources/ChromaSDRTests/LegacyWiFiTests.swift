import ChromaSDRCore
import Foundation

// Fixed, synthetic broadcast beacon. FCS computed independently using zlib.crc32.
private let beacon: [UInt8] = [
    128,0,0,0,255,255,255,255,255,255,2,0,0,0,0,1,2,0,0,0,0,1,0,0,
    0,0,0,0,0,0,0,0,100,0,1,0,0,6,67,104,114,111,109,97,3,1,6,148,152,53,202
]

private func trainingBody(_ bins: [Int: (Double, Double)]) -> [Float] {
    var result = [Float]()
    for n in 0..<64 {
        var i = 0.0, q = 0.0
        for k in -26...26 {
            guard let (x,y) = bins[k] else { continue }
            let angle = Double(n * k) * .pi / 32
            i += x * cos(angle) - y * sin(angle)
            q += x * sin(angle) + y * cos(angle)
        }
        result += [Float(i / 64), Float(q / 64)]
    }
    return result
}

private func fixtureSymbols(_ bits: [Int], width: Int, mask: [Int]) -> [Float] {
    var state = 0
    var encoded = [Int]()
    var index = 0
    for bit in bits {
        state = (state >> 1) | (bit << 6)
        for polynomial in [0o133, 0o171] {
            if mask[index % mask.count] != 0 { encoded.append((state & polynomial).nonzeroBitCount % 2) }
            index += 1
        }
    }
    let count = width * 48
    var result = [Float]()
    for start in stride(from: 0, to: encoded.count, by: count) {
        var mapped = [Int](repeating: 0, count: count)
        let s = max(width / 2, 1)
        for j in 0..<count {
            let i = s * (j / s) + (j + 16 * j / count) % s
            let k = 16 * i - (count - 1) * (16 * i / count)
            mapped[j] = encoded[start + k]
        }
        var bins = [Int: (Double, Double)]()
        var cursor = 0
        func axis() -> Double {
            let sign = mapped[cursor] == 0 ? -1.0 : 1.0
            cursor += 1
            if width == 1 { return sign }
            if width == 2 { return sign / sqrt(2) }
            let high = mapped[cursor]
            cursor += 1
            if width == 4 { return sign * (high == 0 ? 3 : 1) / sqrt(10) }
            let low = mapped[cursor]
            cursor += 1
            return sign * [7.0,5.0,1.0,3.0][high * 2 + low] / sqrt(42)
        }
        for k in -26...26 where k != 0 {
            if [7,21].contains(abs(k)) {
                // Include common pilot polarity reversals in the fixtures.
                let sign = (start / count).isMultiple(of: 3) ? 1.0 : -1.0
                bins[k] = (k == 21 ? -sign : sign, 0)
            }
            else { bins[k] = (axis(), width == 1 ? 0 : axis()) }
        }
        let body = trainingBody(bins)
        result += body.suffix(32)
        result += body
    }
    return result
}

private func wifiFixture(_ payload: [UInt8], mbps: Int = 6, code: Int = 13, width: Int = 1) -> [Float] {
    let reference: [Double] = [
        1,1,-1,-1,1,1,-1,1,-1,1,1,1,1,1,1,-1,-1,1,1,-1,1,-1,1,1,1,1,0,
        1,-1,-1,1,1,-1,1,-1,1,-1,-1,-1,-1,-1,1,1,-1,-1,1,-1,1,-1,1,1,1,1
    ]
    let long = trainingBody(Dictionary(uniqueKeysWithValues: reference.enumerated().map { ($0.offset - 26, ($0.element, 0.0)) }))
    var iq = [Float](repeating: 0, count: 2 * 173)
    iq += long.suffix(64)
    iq += long + long
    var signal = (0..<4).map { (code >> (3 - $0)) & 1 } + [0]
    signal += (0..<12).map { (payload.count >> $0) & 1 }
    signal += [signal.reduce(0, +) % 2] + Array(repeating: 0, count: 6)
    iq += fixtureSymbols(signal, width: 1, mask: [1,1])
    var bits = [Int](repeating: 0, count: 16)
    for byte in payload { bits += (0..<8).map { Int(byte >> $0) & 1 } }
    let tail = bits.count
    bits += [Int](repeating: 0, count: 6)
    while !bits.count.isMultiple(of: 4 * mbps) { bits.append(0) }
    var scrambler = 93
    for i in bits.indices {
        let bit = ((scrambler >> 6) ^ (scrambler >> 3)) & 1
        scrambler = (scrambler * 2 + bit) % 128
        if !(tail..<(tail+6)).contains(i) { bits[i] ^= bit }
    }
    let mask = [6,12,24].contains(mbps) ? [1,1] : mbps == 48 ? [1,1,1,0] : [1,1,1,0,0,1]
    iq += fixtureSymbols(bits, width: width, mask: mask)
    for i in stride(from: 0, to: iq.count, by: 2) {
        let angle = Float(i / 2) * 2 * .pi * 17_500 / 20e6
        let x = iq[i], y = iq[i+1]
        iq[i] = x * cos(angle) - y * sin(angle)
        iq[i+1] = y * cos(angle) + x * sin(angle)
    }
    return iq
}

// Four vendor elements make a 939-byte beacon. FCS computed independently by zlib.crc32.
private let longBeacon: [UInt8] = {
    var payload = Array(beacon.dropLast(4))
    for _ in 0..<4 { payload += [221, 220] + (0..<220).map(UInt8.init) }
    return payload + [169, 85, 204, 182]
}()

// Resample the entire recording before chunking, independent of the FFT timing.
// Change the residual carrier after training and add deterministic I/Q noise.
private func impairedRecording(_ source: [Float], ppm: Double, driftHz: Double) -> [Float] {
    let ratio = 1 + ppm * 1e-6
    var result = [Float]()
    var seed: UInt64 = 0x614e
    func noise() -> Double {
        seed = 6364136223846793005 &* seed &+ 1442695040888963407
        return Double(seed >> 32) * (0.006 / 4294967296) - 0.003
    }
    for sample in 0..<(Int(Double(source.count / 2) * ratio) + 16) {
        let position = Double(sample) / ratio
        var i = 0.0, q = 0.0
        for index in (Int(position)-9)...(Int(position)+10) where index >= 0 && index < source.count / 2 {
            let x = (position - Double(index)) * .pi
            let sinc = x == 0 ? 1 : sin(x) / x
            let weight = sinc * (0.5 + 0.5 * cos(x / 10))
            i += Double(source[2 * index]) * weight
            q += Double(source[2 * index + 1]) * weight
        }
        let angle = 2 * .pi * driftHz * max(0, position - 333) / 20e6
        result.append(Float(i * cos(angle) - q * sin(angle) + noise()))
        result.append(Float(q * cos(angle) + i * sin(angle) + noise()))
    }
    return result
}

public func legacyWiFiTests() -> [TestCase] {
    [
        TestCase(name: "legacy OFDM beacon survives split I/Q at all eight rates") {
            for (rate, code, width) in [(6,13,1),(9,15,1),(12,5,2),(18,7,2),(24,9,4),(36,11,4),(48,1,6),(54,3,6)] {
                let iq = wifiFixture(beacon, mbps: rate, code: code, width: width)
                let decoder = try LegacyWiFiDecoder()
                var frames = [LegacyWiFiFrame]()
                for i in stride(from: 0, to: iq.count, by: 74) {
                    frames += try decoder.process(IQBuffer(samples: Array(iq[i..<min(i+74, iq.count)]),
                        sampleRate: 20e6, centerFrequency: 2.437e9, firstSampleIndex: UInt64(i/2)))
                }
                try expectEqual(frames.count, 1, "Rate \(rate)")
                guard let frame = frames.first else { throw TestFailure("Missing frame") }
                try expectEqual(frame.bytes, beacon)
                try expectEqual(frame.ssid, "Chroma")
                try expectEqual(frame.bssid, "02:00:00:00:00:01")
                try expectEqual(frame.channel, 6)
                try expectEqual(frame.rateMbps, rate)
                try expectNear(frame.carrierOffsetHz, 17_500, tolerance: 1)
                if rate == 54 { try expect(frame.sampleClockOffsetPPM == nil) }
            }
        },
        TestCase(name: "30.72 MS/s playback resamples a beacon across input chunks") {
            let base = wifiFixture(beacon) + Array(repeating: Float(0), count: 160)
            var iq = [Float]()
            for i in 0..<Int(Double(base.count / 2 - 1) * 1.536) {
                let t = Double(i) / 1.536
                let j = Int(t) * 2
                let f = Float(t - floor(t))
                iq.append(base[j] * (1-f) + base[j+2] * f)
                iq.append(base[j+1] * (1-f) + base[j+3] * f)
            }
            let decoder = try LegacyWiFiDecoder()
            var frames = [LegacyWiFiFrame]()
            for start in stride(from: 0, to: iq.count, by: 994) {
                let buffer = IQBuffer(samples: Array(iq[start..<min(start+994, iq.count)]),
                                      sampleRate: 30_720_000, centerFrequency: 2.437e9, firstSampleIndex: UInt64(start/2))
                frames += try decoder.process(buffer)
            }
            try expectEqual(frames.first?.bytes, beacon)
        },
        TestCase(name: "legacy OFDM handles both sample clock signs with noise and split I/Q") {
            let source = wifiFixture(longBeacon)
            for ppm in [-60.0, 60.0] {
                let iq = impairedRecording(source, ppm: ppm, driftHz: 0)
                let decoder = try LegacyWiFiDecoder()
                var frames = [LegacyWiFiFrame]()
                for i in stride(from: 0, to: iq.count, by: 926) {
                    frames += try decoder.process(IQBuffer(samples: Array(iq[i..<min(i+926, iq.count)]),
                        sampleRate: 20e6, centerFrequency: 2.437e9, firstSampleIndex: UInt64(i/2)))
                }
                try expectEqual(frames.count, 1, "Sample clock \(ppm)")
                try expectEqual(frames.first?.bytes, longBeacon)
                try expectNear(frames.first?.sampleClockOffsetPPM ?? .infinity, ppm, tolerance: 1)
            }
        },
        TestCase(name: "legacy OFDM unwraps accumulated carrier phase on noisy 64-QAM") {
            let source = wifiFixture(longBeacon, mbps: 54, code: 3, width: 6)
            let iq = impairedRecording(source, ppm: 40, driftHz: 3_000)
            let frames = try LegacyWiFiDecoder().process(IQBuffer(samples: iq, sampleRate: 20e6, centerFrequency: 2.437e9))
            try expectEqual(frames.count, 1)
            try expectEqual(frames.first?.bytes, longBeacon)
            try expectNear(frames.first?.sampleClockOffsetPPM ?? .infinity, 40, tolerance: 2)
        },
        TestCase(name: "legacy OFDM rejects corrupt FCS and resets on missing samples") {
            let decoder = try LegacyWiFiDecoder()
            var corrupt = beacon
            corrupt[38] ^= 1
            let bad = wifiFixture(corrupt)
            try expectEqual(try decoder.process(IQBuffer(samples: bad, sampleRate: 20e6, centerFrequency: 2.437e9)), [])
            let iq = wifiFixture(beacon)
            func chunk(_ samples: [Float], _ index: UInt64) -> IQBuffer {
                IQBuffer(samples: samples, sampleRate: 20e6, centerFrequency: 2.437e9, firstSampleIndex: index)
            }
            try expectEqual(try decoder.process(chunk(Array(iq.prefix(1_024)), 0)), [])
            try expectEqual(try decoder.process(chunk(Array(iq.dropFirst(1_024)), 513)), [])
            try expectEqual(try decoder.process(chunk(iq, 10_000)).first?.bytes, beacon)
        }
    ]
}
