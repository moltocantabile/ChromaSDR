import ChromaSDRApp
import ChromaSDRCore
import Foundation
import ChromaSDRFeatures
import ImageIO

private enum SSTVFixture {
    static let sampleRate = 48_000.0

    static func tone(_ frequency: Double, samples: Int, phase: inout Double) -> [Float] {
        let step = 2 * Double.pi * frequency / sampleRate
        return (0..<samples).map { _ in
            let value = Float(sin(phase))
            phase += step
            return value
        }
    }

    static func variableTone(_ values: [Double], phase: inout Double) -> [Float] {
        values.flatMap { value in
            tone(1_500 + 800 * value, samples: 1, phase: &phase)
        }
    }

    static func visBits(_ code: UInt8, badParity: Bool = false) -> [UInt8] {
        let data = (0..<7).map { UInt8((code >> $0) & 1) }
        let parity = (data.reduce(0, +) + (badParity ? 1 : 0)) % 2
        return data + [parity]
    }

    static func header(code: UInt8 = 0x08, badParity: Bool = false, offsetHz: Double = 0) -> [Float] {
        var phase = 0.0
        var samples = tone(1_900 + offsetHz, samples: 14_400, phase: &phase)
        samples += tone(1_200 + offsetHz, samples: 480, phase: &phase)
        samples += tone(1_900 + offsetHz, samples: 14_400, phase: &phase)
        samples += tone(1_200 + offsetHz, samples: 1_440, phase: &phase)
        for bit in visBits(code, badParity: badParity) {
            samples += tone((bit == 0 ? 1_300 : 1_100) + offsetHz, samples: 1_440, phase: &phase)
        }
        samples += tone(1_200 + offsetHz, samples: 1_440, phase: &phase)
        return samples
    }

    static func colorBars(index: Int, offsetHz: Double = 0, mirror: Bool = false) -> [Float] {
        // Red, green, blue, white. Constant-tone interiors provide independent pixel checks.
        var phase = 0.0
        var samples = tone(1_200 + offsetHz, samples: 432, phase: &phase)
        samples += tone(1_900 + offsetHz, samples: 144, phase: &phase)
        var levels = [0.299, 0.587, 0.114, 1.0]
        if mirror { levels.reverse() }
        for y in levels {
            samples += tone(1_500 + 800 * y + offsetHz, samples: 1_056, phase: &phase)
        }
        let redLine = index.isMultiple(of: 2)
        samples += tone((redLine ? 1_500 : 2_300) + offsetHz, samples: 216, phase: &phase)
        samples += tone(1_900 + offsetHz, samples: 72, phase: &phase)
        levels = redLine ? [1.0, 0.0813, 0.4187, 0.5] : [0.3313, 0.1687, 1.0, 0.5]
        if mirror { levels.reverse() }
        for chroma in levels {
            samples += tone(1_500 + 800 * chroma + offsetHz, samples: 528, phase: &phase)
        }
        return samples
    }

    static func bars(rows: Int = 240, mirror: Bool = false) -> [Float] {
        let pair = [colorBars(index: 0, mirror: mirror), colorBars(index: 1, mirror: mirror)]
        var samples = header()
        for row in 0..<rows { samples += pair[row % 2] }
        return samples
    }

    // PD120 VIS 95. Two 640-pixel lines share horizontal chroma at 190 µs per pixel.
    static func pd120Pair(offsetHz: Double = 0) -> [Float] {
        var phase = 0.0
        var samples = tone(1_200 + offsetHz, samples: 960, phase: &phase)
        samples += tone(1_500 + offsetHz, samples: 100, phase: &phase)
        // Studio-range red, green, blue and black. Only the second row ends in white.
        let planes: [[Double]] = [[81, 145, 41, 16], [240, 34, 110, 128],
                                  [90, 54, 240, 128], [81, 145, 41, 235]]
        for (index, value) in planes.joined().enumerated() {
            let boundary = Int(((22.08 + Double(index + 1) * 30.4) * 48).rounded())
            samples += tone(1_500 + 800 * value / 255 + offsetHz, samples: boundary - samples.count, phase: &phase)
        }
        return samples
    }

    static func noise(_ state: inout UInt64) -> Float {
        state = state &* 6_364_136_223_846_793_005 &+ 1
        return Float(Int32(truncatingIfNeeded: state >> 32)) / Float(Int32.max)
    }

    static func impairedBars(offsetHz: Double, clockPPM: Double) -> [Float] {
        var clean = header(offsetHz: offsetHz)
        for row in 0..<240 {
            let driftingHz = offsetHz * (1 - 1.2 * Double(row) / 239)
            var line = colorBars(index: row, offsetHz: driftingHz, mirror: row % 4 >= 2)
            if row == 34 || row == 35 || row == 158 {
                line.replaceSubrange(0..<432, with: repeatElement(0, count: 432))
            }
            clean += line
        }
        let step = 1 + clockPPM / 1_000_000
        var state: UInt64 = 0x1234_5678
        return (0..<Int(Double(clean.count - 1) / step)).map { index in
            let position = Double(index) * step
            let i = Int(position)
            let sample = clean[i] + (clean[i + 1] - clean[i]) * Float(position - Double(i))
            let strength: Float = (500_000..<560_000).contains(i) ? 0.35 : 0.8
            return strength * sample + 0.16 * noise(&state)
        }
    }

    static func line(index: Int) -> [Float] {
        var phase = 0.0
        var samples = tone(1_200, samples: 432, phase: &phase)
        samples += tone(1_900, samples: 144, phase: &phase)
        let luma = (0..<4_224).map { sample in
            0.5 + 0.35 * sin(Double(min(319, sample * 320 / 4_224) + index * 3) * 0.031)
        }
        let chroma = (0..<2_112).map { sample -> Double in
            let x = min(159, sample * 160 / 2_112)
            return index.isMultiple(of: 2)
                ? 0.5 + 0.4 * sin(Double(x) * 0.07)
                : 0.5 + 0.4 * cos(Double(x) * 0.07)
        }
        samples += variableTone(luma, phase: &phase)
        samples += tone(index.isMultiple(of: 2) ? 1_500 : 2_300, samples: 216, phase: &phase)
        samples += tone(1_900, samples: 72, phase: &phase)
        samples += variableTone(chroma, phase: &phase)
        return samples
    }

    static func frame(lines: Int = 240, badParity: Bool = false, omitLine: Int? = nil) -> [Float] {
        var samples = header(badParity: badParity)
        for index in 0..<lines where index != omitLine {
            samples += line(index: index)
        }
        var phase = 0.0
        samples += tone(1_200, samples: 432, phase: &phase)
        // A following non-sync tone closes the final sync pulse, as in a live stream.
        samples += tone(1_900, samples: 768, phase: &phase)
        return samples
    }

    static func buffer(_ samples: [Float], chunkSize: Int) -> [AudioBuffer] {
        stride(from: 0, to: samples.count, by: chunkSize).map {
            AudioBuffer(samples: Array(samples[$0..<min($0 + chunkSize, samples.count)]), sampleRate: sampleRate)
        }
    }

    static func fm(_ samples: [Float]) -> IQBuffer {
        var iq = [Float]()
        var phase = 0.0
        for sample in samples {
            phase += 2 * .pi * 5_000 * Double(sample) / sampleRate
            iq.append(Float(cos(phase)))
            iq.append(Float(sin(phase)))
        }
        return IQBuffer(samples: iq, sampleRate: sampleRate, centerFrequency: 145.8e6)
    }

    static func decode(_ samples: [Float], chunkSize: Int = 48_000) -> (frames: [SSTVFrame], progress: [SSTVProgress]) {
        let decoder = SSTVDecoder()
        var frames: [SSTVFrame] = []
        var progress: [SSTVProgress] = []
        decoder.onProgress = { progress.append($0) }
        for buffer in buffer(samples, chunkSize: chunkSize) {
            if let frame = decoder.process(buffer) { frames.append(frame) }
        }
        return (frames, progress)
    }
}

public func sstvTests() -> [TestCase] {
    [
        TestCase(name: "SSTV preview copies complete color pairs at low cadence and clears on a gap") {
            for mode in SSTVMode.allCases {
                let pair = mode == .pd120 ? SSTVFixture.pd120Pair()
                    : SSTVFixture.colorBars(index: 0) + SSTVFixture.colorBars(index: 1)
                let header = SSTVFixture.header(code: mode == .pd120 ? 95 : 8)
                let receiver = SSTVReceiver()
                var snapshot = SSTVSnapshot()
                let lookahead = 1_800
                var chunk = header + pair + pair.prefix(lookahead)
                for rows in stride(from: 2, through: 8, by: 2) {
                    let frame = receiver.process(SSTVFixture.fm(chunk))
                    snapshot.update(from: receiver, frame: frame)
                    try expect(snapshot.frame == nil)
                    try expectEqual(snapshot.progress.decodedLines, rows)
                    let visible = mode == .pd120 ? (rows >= 6 ? 6 : 2) : (rows >= 8 ? 8 : 2)
                    try expectEqual(snapshot.preview?.height, visible)
                    try expectEqual(snapshot.preview?.width, mode.width)
                    guard let data = snapshot.preview?.dataProvider?.data else { throw TestFailure("No preview") }
                    try expectEqual(data as Data, Data(receiver.previewPixels.prefix(visible * mode.width * 3)))
                    chunk = Array(pair.dropFirst(lookahead)) + pair.prefix(lookahead)
                }
                let gap = IQBuffer(samples: [1, 0], sampleRate: 48_000, centerFrequency: 145.8e6, discontinuity: true)
                snapshot.update(from: receiver, frame: receiver.process(gap))
                try expect(snapshot.preview == nil && snapshot.frame == nil)
                try expectEqual(snapshot.resets, 1)
            }
        },
        TestCase(name: "SSTV PD120 reads VIS 95, shares chroma, keeps both luma lines and exports full resolution") {
            let pair = SSTVFixture.pd120Pair(offsetHz: 42)
            var samples = SSTVFixture.header(code: 95, offsetHz: 42)
            for _ in 0..<248 { samples += pair }
            let result = SSTVFixture.decode(samples, chunkSize: 9_773)
            try expectEqual(result.progress.last, SSTVProgress(phase: .completed, decodedLines: 496, mode: .pd120))
            try expectEqual(result.frames.count, 1)
            let frame = result.frames[0]
            try expectEqual(frame.mode, .pd120)
            let image = try frame.makeImage()
            try expectEqual(image.width, 640)
            try expectEqual(image.height, 496)
            for y in [0, 1, 248, 249, 494, 495] {
                for bar in 0..<4 {
                    let pixel = (y * 640 + bar * 160 + 80) * 3
                    for channel in 0..<3 {
                        let on = bar == channel || (bar == 3 && !y.isMultiple(of: 2))
                        try expectNear(Double(frame.rgbPixels[pixel + channel]), on ? 255 : 0, tolerance: 13)
                    }
                }
            }
        },
        TestCase(name: "SSTV PD120 rejects bad parity and incomplete pairs and reacquires Robot 36") {
            let pair = SSTVFixture.pd120Pair()
            let bad = SSTVFixture.decode(SSTVFixture.header(code: 95, badParity: true) + pair + pair)
            try expect(!bad.progress.contains { $0.phase == .receiving })
            let samples = SSTVFixture.header(code: 95) + pair + pair + pair.prefix(8_000)
            let partial = SSTVFixture.decode(Array(samples), chunkSize: 997)
            try expect(partial.frames.isEmpty)
            try expectEqual(partial.progress.last, SSTVProgress(phase: .receiving, decodedLines: 4, mode: .pd120))
            let reset = SSTVFixture.decode(Array(samples) + SSTVFixture.frame(lines: 3))
            try expect(reset.frames.isEmpty)
            try expectEqual(reset.progress.last?.mode, .robot36)
        },
        TestCase(name: "Robot 36 receives FM IQ, recovers 240 lines without trailer and resets on gaps") {
            let receiver = SSTVReceiver()
            let audio = SSTVFixture.bars()
            var phase = 0.0
            var frame: SSTVFrame?
            for start in stride(from: 0, to: audio.count, by: 4_099) {
                var iq = [Float]()
                for value in audio[start..<min(audio.count, start + 4_099)] {
                    phase += 2 * .pi * 5_000 * Double(value) / 48_000
                    iq.append(Float(cos(phase)))
                    iq.append(Float(sin(phase)))
                }
                frame = receiver.process(IQBuffer(samples: iq, sampleRate: 48_000,
                    centerFrequency: 100e6, firstSampleIndex: UInt64(start))) ?? frame
            }
            try expectEqual(frame?.rgbPixels.count, 320 * 240 * 3, "Last progress \(receiver.progress)")
            guard let frame else { throw TestFailure("Missing decoded image") }
            let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
            defer { try? FileManager.default.removeItem(at: url) }
            try frame.savePNG(to: url)
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let png = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let pixels = png.dataProvider?.data, let bytes = CFDataGetBytePtr(pixels) else {
                throw TestFailure("Could not read saved PNG")
            }
            try expectEqual(png.width, 320)
            try expectEqual(png.height, 240)
            let expected = [[255,0,0], [0,255,0], [0,0,255], [255,255,255]]
            for (bar, rgb) in expected.enumerated() {
                let offset = 120 * png.bytesPerRow + (40 + bar * 80) * (png.bitsPerPixel / 8)
                for channel in 0..<3 {
                    try expectNear(Double(bytes[offset + channel]), Double(rgb[channel]), tolerance: 6)
                }
            }
            try expectEqual(receiver.resets, 0)
            _ = receiver.process(IQBuffer(samples: [1, 0], sampleRate: 48_000, centerFrequency: 100e6,
                                         firstSampleIndex: UInt64(audio.count + 32)))
            try expectEqual(receiver.resets, 1)
            try expectEqual(receiver.progress.phase, .searching)
        },
        TestCase(name: "Robot 36 live decoder preserves the image while display updates are stalled") {
            let (stream, input) = AsyncStream<IQBuffer>.makeStream()
            let live = LiveSSTVDecoder(stream)
            let audio = SSTVFixture.bars()
            var phase = 0.0
            for start in stride(from: 0, to: audio.count, by: 4_096) {
                var iq = [Float]()
                for value in audio[start..<min(audio.count, start + 4_096)] {
                    phase += 2 * .pi * 4_500 * Double(value) / 48_000
                    iq.append(Float(cos(phase)))
                    iq.append(Float(sin(phase)))
                }
                input.yield(IQBuffer(samples: iq, sampleRate: 48_000,
                                     centerFrequency: 145.8e6, firstSampleIndex: UInt64(start)))
            }
            input.finish()
            // Do not consume a single display update until the entire image has arrived.
            await live.worker.value
            var delivered = 0
            for await snapshot in live.updates {
                delivered += 1
                try expectEqual(snapshot.resets, 0)
                try expectEqual(snapshot.progress.decodedLines, 240)
                try expectEqual(snapshot.frame?.rgbPixels.count, 320 * 240 * 3)
                try expect(snapshot.preview == nil)
                let (next, continuation) = AsyncStream<IQBuffer>.makeStream()
                let resumed = LiveSSTVDecoder(next, initial: snapshot)
                let pair = SSTVFixture.pd120Pair()
                continuation.yield(SSTVFixture.fm(SSTVFixture.header(code: 95) + pair + pair))
                continuation.finish()
                await resumed.worker.value
                var iterator = resumed.updates.makeAsyncIterator()
                let partial = await iterator.next()
                try expectEqual(partial?.preview?.height, 2)
                try expectEqual(partial?.progress.mode, .pd120)
                try expectEqual(partial?.frame, snapshot.frame)
            }
            try expectEqual(delivered, 1)
        },
        TestCase(name: "Robot 36 acquires a 2.048 MS/s FM recording across uneven chunks") {
            let audio = SSTVFixture.frame(lines: 3)
            let receiver = SSTVReceiver()
            var phase = 0.0
            let count = audio.count * 2_048 / 48
            for start in stride(from: 0, to: count, by: 16_381) {
                var iq = [Float]()
                for index in start..<min(start + 16_381, count) {
                    phase += 2 * .pi * 5_000 * Double(audio[index * 48 / 2_048]) / 2_048_000
                    iq.append(Float(cos(phase)))
                    iq.append(Float(sin(phase)))
                }
                _ = receiver.process(IQBuffer(samples: iq, sampleRate: 2_048_000,
                    centerFrequency: 100e6, firstSampleIndex: UInt64(start)))
            }
            try expectEqual(receiver.progress.decodedLines, 3)
            try expectEqual(receiver.resets, 0)
        },
        TestCase(name: "SSTV VIS accepts Robot 36 and even parity") {
            try expectEqual(SSTVVIS.parse([1,0,0,0,0,0,0,1]), 1)
            let bits = SSTVFixture.visBits(0x08)
            try expectEqual(SSTVVIS.parse(bits), 0x08)
            var bad = bits
            bad[7] ^= 1
            try expect(SSTVVIS.parse(bad) == nil)
            try expect(SSTVVIS.parse(Array(bits.prefix(7))) == nil)
        },
        TestCase(name: "SSTV color conversion produces primary colors and clamps") {
            let red = SSTVColor.rgb(luma: 0.5, u: 0.5, v: 1)
            let green = SSTVColor.rgb(luma: 0.5, u: 0, v: 0)
            let blue = SSTVColor.rgb(luma: 0.5, u: 1, v: 0.5)
            let white = SSTVColor.rgb(luma: 1, u: 0.5, v: 0.5)
            try expect(red.0 == 255 && red.1 == 36 && red.2 == 128, "red=\(red)")
            try expect(green.0 == 0 && green.1 == 255 && green.2 == 0, "green=\(green)")
            try expect(blue.0 == 128 && blue.1 == 84 && blue.2 == 255, "blue=\(blue)")
            try expect(white.0 == 255 && white.1 == 255 && white.2 == 255)
        },
        TestCase(name: "SSTV tone history distinguishes sync and data frequencies") {
            var history = SSTVSampleHistory()
            var phase = 0.0
            for sample in SSTVFixture.tone(1_200, samples: 1_000, phase: &phase) {
                history.append(sample)
            }
            for sample in SSTVFixture.tone(1_900, samples: 2_000, phase: &phase) {
                history.append(sample)
            }
            if let sync = history.toneFrequency(center: 500),
               let data = history.toneFrequency(center: 1_900) {
                try expectNear(sync, 1_200, tolerance: 5, "sync=\(sync)")
                try expectNear(data, 1_900, tolerance: 5, "data=\(data)")
            } else {
                throw TestFailure("Expected available tone windows")
            }
            for sample in SSTVFixture.tone(2_300, samples: 72_000, phase: &phase) {
                history.append(sample)
            }
            try expect(history.toneFrequency(center: 500) == nil)
            try expect(history.toneFrequency(center: 75_000) == nil)
            try expect(history.toneFrequency(center: 74_000, window: -4) == nil)
            try expectNear(history.toneFrequency(center: 74_000) ?? 0, 2_300, tolerance: 5)
        },
        TestCase(name: "SSTV parses synthetic Robot 36 VIS across chunks") {
            let decoder = SSTVDecoder()
            var progress: [SSTVProgress] = []
            decoder.onProgress = { progress.append($0) }
            for buffer in SSTVFixture.buffer(SSTVFixture.header(), chunkSize: 997) {
                _ = decoder.process(buffer)
            }
            try expect(progress.contains { $0.phase == .decodingVIS })
            try expectEqual(progress.last?.phase, .searching)
        },
        TestCase(name: "SSTV sync detector recognizes a short header pulse") {
            var history = SSTVSampleHistory()
            var runs: [Int] = []
            var run = 0
            for (index, sample) in SSTVFixture.header().enumerated() {
                history.append(sample)
                let hz = history.toneFrequency(center: index - 96, window: 96) ?? 0
                let active = abs(hz - 1_200) < 50
                if active { run += 1 } else if run > 0 { runs.append(run); run = 0 }
            }
            try expect(runs.contains { $0 >= 240 && $0 <= 624 }, "runs=\(runs)")
        },
        TestCase(name: "SSTV rejects wrong VIS mode, parity, invalid data tones and missing stop") {
            var badBit = SSTVFixture.header()
            var phase = 0.0
            badBit.replaceSubrange(30_720..<32_160, with: SSTVFixture.tone(2_000, samples: 1_440, phase: &phase))
            var badStop = SSTVFixture.header()
            badStop.replaceSubrange(42_240..<43_680, with: SSTVFixture.tone(1_900, samples: 1_440, phase: &phase))
            let payload = SSTVFixture.colorBars(index: 0) + SSTVFixture.colorBars(index: 1)
            for header in [SSTVFixture.header(code: 0x0C), SSTVFixture.header(badParity: true), badBit, badStop] {
                let result = SSTVFixture.decode(header + payload, chunkSize: 113)
                try expect(result.frames.isEmpty)
                try expect(result.progress.contains { $0.phase == .decodingVIS })
                try expect(!result.progress.contains { $0.phase == .receiving })
            }
            let noImage = SSTVFixture.decode(SSTVFixture.header() + [Float](repeating: 0, count: 48_000))
            try expect(!noImage.progress.contains { $0.phase == .receiving })
        },
        TestCase(name: "SSTV tracks frequency offset, clock error, fading, noise and lost syncs") {
            let colors = [[255, 0, 0], [0, 255, 0], [0, 0, 255], [255, 255, 255]]
            for (offset, ppm) in [(75.0, 1_750.0), (-65.0, -1_450.0)] {
                let samples = SSTVFixture.impairedBars(offsetHz: offset, clockPPM: ppm)
                let result = SSTVFixture.decode(samples, chunkSize: 997)
                try expectEqual(result.frames.count, 1, "Offset \(offset), ppm \(ppm), last \(String(describing: result.progress.last))")
                try expectEqual(result.progress.filter { $0.phase == .receiving }.map(\.decodedLines), Array(0...240))
                guard let frame = result.frames.first else { throw TestFailure("Missing impaired frame") }
                var error = 0.0
                for y in 0..<240 {
                    for bar in 0..<4 {
                        let color = colors[y % 4 < 2 ? bar : 3 - bar]
                        for x in [6, 40, 73] {
                            let pixel = (y * 320 + bar * 80 + x) * 3
                            for c in 0..<3 {
                                error += abs(Double(frame.rgbPixels[pixel + c]) - Double(color[c]))
                            }
                        }
                    }
                }
                let mean = error / (240 * 4 * 3 * 3)
                try expect(mean < 12, "Impaired RGB mean absolute error \(mean)")
            }
        },
        TestCase(name: "SSTV rejects wrong chroma separators and missing final payload") {
            var bars = SSTVFixture.header()
            let first = SSTVFixture.colorBars(index: 0)
            let second = SSTVFixture.colorBars(index: 1)
            for _ in 0..<120 { bars += second + first }
            try expect(SSTVFixture.decode(bars).frames.isEmpty)
            bars = SSTVFixture.bars(rows: 239)
            var phase = 0.0
            let leader = SSTVFixture.tone(1_900, samples: 14_400, phase: &phase)
            try expect(SSTVFixture.decode(bars + leader).frames.isEmpty)
            let truncated = bars + second.prefix(5_088) + [Float](repeating: 0, count: 48_000)
            try expect(SSTVFixture.decode(truncated).frames.isEmpty)
        },
        TestCase(name: "SSTV replacement VIS recovers after a cut directly into the next header") {
            let second = SSTVFixture.bars(mirror: true)
            let expected = SSTVFixture.decode(second).frames
            try expectEqual(expected.count, 1)
            // At 235 rows, the prior frame reaches its deadline during the next VIS.
            for rows in [5, 233, 235] {
                let result = SSTVFixture.decode(SSTVFixture.bars(rows: rows) + second, chunkSize: 4_099)
                try expect(result.frames == expected, "Wrong replacement image after \(rows) rows")
                try expectEqual(result.progress.filter { $0.phase == .completed }.count, 1)
            }
        },
        TestCase(name: "SSTV preserves back-to-back images despite an invalid in-frame VIS candidate") {
            var first = SSTVFixture.bars()
            // Simulate a leader and shifted start bit in one damaged row. There
            // are no valid data bits, so neither tuning nor reception may reset.
            let start = SSTVFixture.header().count + 150 * 7_200 + 576
            var phase = 0.0
            let leader = SSTVFixture.tone(1_900, samples: 5_280, phase: &phase)
            let candidate = SSTVFixture.tone(1_280, samples: 1_344, phase: &phase)
            first.replaceSubrange(start..<(start + 6_624), with: leader + candidate)
            let result = SSTVFixture.decode(first + SSTVFixture.bars(mirror: true), chunkSize: 997)
            try expectEqual(result.frames.count, 2)
            try expectEqual(result.progress.filter { $0.phase == .decodingVIS }.count, 2)
            try expectEqual(result.progress.filter { $0.phase == .completed }.count, 2)
            let pixel = (155 * 320 + 40) * 3
            try expect(result.frames[0].rgbPixels[pixel] > 249)
            try expect(result.frames[0].rgbPixels[pixel + 1] < 6)
            try expect(result.frames[1].rgbPixels[pixel + 1] > 249)
        },
        TestCase(name: "SSTV loses lock on prolonged sync loss then reacquires") {
            var samples = SSTVFixture.frame(lines: 5)
            samples += [Float](repeating: 0, count: 48_000)
            samples += SSTVFixture.frame(lines: 3)
            let result = SSTVFixture.decode(samples, chunkSize: 281)
            try expect(result.frames.isEmpty)
            try expectEqual(result.progress.last?.decodedLines, 3)
            try expectEqual(result.progress.filter { $0.phase == .receiving && $0.decodedLines == 0 }.count, 2)
        },
        TestCase(name: "SSTV full synthetic color frame decodes once") {
            let result = SSTVFixture.decode(SSTVFixture.frame())
            try expectEqual(result.frames.count, 1)
            guard let frame = result.frames.first else { return }
            try expectEqual(frame.width, 320)
            try expectEqual(frame.height, 240)
            try expectEqual(frame.rgbPixels.count, 320 * 240 * 3)
            try expect(result.progress.filter { $0.phase == .completed }.count == 1)
            try expect(result.progress.contains { $0.decodedLines == 240 })
            let center = (120 * 320 + 160) * 3
            let red = frame.rgbPixels[center]
            let green = frame.rgbPixels[center + 1]
            let blue = frame.rgbPixels[center + 2]
            try expect(red != green || green != blue, "Center pixel is grayscale: \(red), \(green), \(blue)")
        },
        TestCase(name: "SSTV line progress is invariant to uneven chunk boundaries") {
            let samples = SSTVFixture.frame(lines: 12)
            let coarse = SSTVFixture.decode(samples, chunkSize: 48_000)
            let fine = SSTVFixture.decode(samples, chunkSize: 997)
            try expect(coarse.frames.isEmpty && fine.frames.isEmpty)
            try expectEqual(coarse.progress.last?.decodedLines, 12)
            try expectEqual(coarse.progress.last?.decodedLines, fine.progress.last?.decodedLines)
        },
        TestCase(name: "SSTV full frame is invariant to tiny chunks") {
            let samples = SSTVFixture.frame(lines: 240)
            let coarse = SSTVFixture.decode(samples, chunkSize: 48_000)
            let fine = SSTVFixture.decode(samples, chunkSize: 13_109)
            try expectEqual(coarse.frames, fine.frames)
        },
        TestCase(name: "SSTV missing line resynchronizes instead of completing") {
            let result = SSTVFixture.decode(SSTVFixture.frame(omitLine: 40))
            try expect(result.frames.isEmpty)
            try expect(result.progress.contains { $0.decodedLines == 199 })
        },
        TestCase(name: "SSTV incomplete frame emits no completed frame") {
            let result = SSTVFixture.decode(SSTVFixture.frame(lines: 100))
            try expect(result.frames.isEmpty)
            try expectEqual(result.progress.last?.decodedLines, 100)
        },
        TestCase(name: "SSTV invalid rate and nonfinite samples reset cleanly") {
            let decoder = SSTVDecoder()
            var invalidCount = 0
            decoder.onProgress = { if $0.phase == .invalidInput { invalidCount += 1 } }
            _ = decoder.process(AudioBuffer(samples: [0], sampleRate: 0))
            _ = decoder.process(AudioBuffer(samples: [0, .nan, 0], sampleRate: 48_000))
            _ = decoder.process(AudioBuffer(samples: [0, .infinity], sampleRate: 48_000))
            _ = decoder.process(AudioBuffer(samples: [0, 0], sampleRate: 48_000, channelLayout: .stereo))
            try expectEqual(invalidCount, 4)
            let silence = SSTVFixture.decode([Float](repeating: 0, count: 48_000))
            try expect(silence.frames.isEmpty)
        },
        TestCase(name: "SSTV silence and noise do not produce frames") {
            try expect(SSTVFixture.decode([Float](repeating: 0, count: 48_000 * 3)).frames.isEmpty)
            var state: UInt64 = 0x1234_5678
            let noise = (0..<(48_000 * 3)).map { _ in SSTVFixture.noise(&state) * 0.5 }
            let result = SSTVFixture.decode(noise, chunkSize: 4_096)
            try expect(result.frames.isEmpty && !result.progress.contains { $0.phase == .receiving })
        }
    ] + sstvReplayTests() + pd120ReplayTests()
}

private func pd120ReplayTests() -> [TestCase] {
    guard let path = ProcessInfo.processInfo.environment["CHROMASDR_PD120_AUDIO_DIR"] else { return [] }
    let directory = URL(fileURLWithPath: path, isDirectory: true)
    // KG4AKV's July 23, 2017 ISS recordings, converted to 48 kHz mono PCM, and the published MMSSTV decodes.
    return [1, 2].map { index in
        TestCase(name: "SSTV PD120 replay ARISS 20th anniversary image \(index)") {
            guard let frame = try await replaySSTV(directory, "iss\(index)", centerHz: 145_800_000,
                endSeconds: index == 1 ? 132.13 : 129.60, mode: .pd120) else {
                throw TestFailure("Missing ISS PD120 image")
            }
            try compareSSTV(frame, directory.appendingPathComponent("ref\(index).png"),
                            minimumCorrelation: 0.93, maximumError: 16)
            try frame.savePNG(to: directory.appendingPathComponent("decoded-\(index).png"))
        }
    }
}

private func sstvReplayTests() -> [TestCase] {
    guard let path = ProcessInfo.processInfo.environment["CHROMASDR_SSTV_AUDIO_DIR"] else { return [] }
    let directory = URL(fileURLWithPath: path, isDirectory: true)
    return [
        TestCase(name: "SSTV replay ISS downlink and truncated capture") {
            let partial = try await replaySSTV(directory, "partial", centerHz: 145_800_000)
            try expect(partial == nil)
            guard let frame = try await replaySSTV(directory, "iss", centerHz: 145_800_000, endSeconds: 37.94) else {
                throw TestFailure("Missing ISS image")
            }
            let reference = directory.appendingPathComponent("ISS_2009-08-04_13-35UTC_DD1US_no2.jpg")
            try compareSSTV(frame, reference, minimumCorrelation: 0.60, maximumError: 42)
            try compareSSTV(frame, reference, minimumCorrelation: 0.91, maximumError: 18, clearRegion: true)
            try frame.savePNG(to: directory.appendingPathComponent("iss.png"))
        },
        TestCase(name: "SSTV replay ARISSat-1 downlink") {
            guard let frame = try await replaySSTV(directory, "arissat", centerHz: 145_950_000, endSeconds: 126.67) else {
                throw TestFailure("Missing ARISSat-1 image")
            }
            try compareSSTV(frame, directory.appendingPathComponent("arissat_sstv_no1.jpg"),
                            minimumCorrelation: 0.83, maximumError: 40)
            try frame.savePNG(to: directory.appendingPathComponent("arissat.png"))
        },
        TestCase(name: "SSTV replay independently generated Robot 36 test card") {
            guard let frame = try await replaySSTV(directory, "card", centerHz: 0, endSeconds: 37.70) else {
                throw TestFailure("Missing test card")
            }
            try compareSSTV(frame, directory.appendingPathComponent("test-card.png"),
                            minimumCorrelation: 0.92, maximumError: 15)
        }
    ]
}

// The archive contains receiver audio. Remodulate it locally to exercise
// the app's centered FM I/Q path and stream to EOF to catch false duplicates.
private func replaySSTV(_ directory: URL, _ name: String, centerHz: Double,
                        endSeconds: Double? = nil, mode: SSTVMode = .robot36) async throws -> SSTVFrame? {
    let reader = try WAVPlaybackReader(url: directory.appendingPathComponent(name + ".wav"))
    try expectEqual(reader.metadata.channelCount, 1)
    try expectEqual(reader.metadata.sampleRateHz, 48_000)
    try expect(reader.metadata.durationSeconds < 300)
    let receiver = SSTVReceiver()
    var phase = 0.0
    var count = 0
    var result: SSTVFrame?
    var sawVIS = false
    var snapshot = SSTVSnapshot()
    var previewCount = 0
    var iq = [Float]()
    while let buffer = try await reader.nextChunk() {
        iq.removeAll(keepingCapacity: true)
        for sample in buffer.samples {
            phase += 2 * .pi * 5_000 * Double(sample) / 48_000
            iq.append(Float(cos(phase)))
            iq.append(Float(sin(phase)))
        }
        let frame = receiver.process(IQBuffer(samples: iq, sampleRate: 48_000,
            centerFrequency: centerHz, firstSampleIndex: UInt64(count)))
        let previousRows = snapshot.preview?.height
        snapshot.update(from: receiver, frame: frame)
        if let preview = snapshot.preview, preview.height != previousRows {
            previewCount += 1
            try expect(snapshot.frame == nil)
        }
        count += buffer.samples.count
        if receiver.progress.phase == .decodingVIS { sawVIS = true }
        if let frame {
            let seconds = Double(count) / 48_000
            print(String(format: "%@ completed at %.4f s", name, seconds))
            guard let endSeconds, result == nil else { throw TestFailure("Unexpected frame from \(name)") }
            try expectNear(seconds, endSeconds, tolerance: 0.06)
            try expect(sawVIS)
            try expect(snapshot.preview == nil)
            try expectEqual(snapshot.frame, frame)
            try expectEqual(previewCount, mode == .pd120 ? 124 : 40)
            try expectEqual(receiver.progress, SSTVProgress(phase: .completed, decodedLines: mode.height, mode: mode))
            try expectEqual(frame.width, mode.width)
            try expectEqual(frame.height, mode.height)
            try expectEqual(frame.rgbPixels.count, mode.width * mode.height * 3)
            result = frame
        }
    }
    try expectEqual(count, reader.metadata.frameCount)
    try expectEqual(receiver.resets, 0)
    return result
}

private func compareSSTV(_ frame: SSTVFrame, _ url: URL, minimumCorrelation: Double,
                         maximumError: Double, clearRegion: Bool = false) throws {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let context = CGContext(data: nil, width: image.width, height: image.height,
              bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
          let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else {
        throw TestFailure("Unreadable SSTV reference image")
    }
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    defer { withExtendedLifetime(context) {} }
    if frame.mode == .pd120 {
        try expectEqual(image.width, frame.width)
        try expectEqual(image.height, frame.height)
    }
    var n = 0.0, sx = 0.0, sy = 0.0, sxx = 0.0, syy = 0.0, sxy = 0.0, error = 0.0
    for row in (clearRegion ? 110..<230 : 0..<frame.height) {
        // DD1US published a 340×256 JPEG with the scan on rows 1 through 240.
        let y = image.width == 340 && image.height == 256 && frame.mode == .robot36
            ? row + 1 : row * image.height / frame.height
        for col in (clearRegion ? 24..<300 : 0..<frame.width) {
            let x = col * image.width / frame.width
            for channel in 0..<3 {
                let a = Double(frame.rgbPixels[(row * frame.width + col) * 3 + channel])
                let b = Double(bytes[(y * image.width + x) * 4 + channel])
                n += 1
                sx += a
                sy += b
                sxx += a * a
                syy += b * b
                sxy += a * b
                error += abs(a - b)
            }
        }
    }
    let correlation = (n * sxy - sx * sy) / sqrt((n * sxx - sx * sx) * (n * syy - sy * sy))
    print(String(format: "%@ %@ RGB correlation %.4f, mean absolute error %.2f/255",
                 url.lastPathComponent, clearRegion ? "lower region" : "full", correlation, error / n))
    try expect(correlation >= minimumCorrelation && error / n <= maximumError)
}
