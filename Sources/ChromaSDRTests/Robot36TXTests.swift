import AVFAudio
import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private func sstvChart(_ mode: SSTVMode = .robot36) -> SSTVFrame {
    let colors: [[UInt8]] = [[255, 0, 0], [0, 255, 0], [0, 0, 255], [255, 255, 255]]
    var rgb = [UInt8]()
    for y in 0..<mode.height {
        for x in 0..<mode.width {
            rgb.append(contentsOf: colors[2 * (y / (mode.height / 2)) + x / (mode.width / 2)])
        }
    }
    return SSTVFrame(width: mode.width, height: mode.height, rgbPixels: rgb)
}

func robot36TXTests() -> [TestCase] {
    SSTVMode.allCases.map { mode in
        TestCase(name: "TX signal \(mode.rawValue) PNG to FM I/Q recovers a complete oriented image and stops at EOF") {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
            defer { try? FileManager.default.removeItem(at: url) }
            let chart = sstvChart(mode)
            try chart.savePNG(to: url)
            let rate = 96_000.0
            let device = DeviceDescriptor(id: "test", name: "test", transport: .pluto,
                                          frequencyRange: 325_000_000...3_800_000_000, sampleRates: [rate])
            let config = TransmitConfiguration(device: device, loHz: 1_500_000_000, sampleRate: rate,
                                               bandwidthHz: rate, waveform: TXWaveform(sampleRate: rate, peakDBFS: -20))
            var settings = TXSignalSettings()
            settings.kind = mode == .robot36 ? .robot36 : .pd120
            settings.offsetHz = 0
            settings.deviationHz = 5_000
            settings.imageURL = url
            settings.loop = false
            let source = try TXSignalSource(settings: settings, configuration: config)
            let receiver = SSTVReceiver()
            let count = 32_761
            let sampleCount = mode == .robot36 ? 3_543_360 : 12_193_252
            var recovered: SSTVFrame?
            for i in stride(from: 0, to: sampleCount, by: count) {
                let iq = try source.read(count)
                try expectEqual(iq.count, count * 2)
                if i + count > sampleCount {
                    try expect(iq.dropFirst(2 * (sampleCount - i)).allSatisfy { $0 == 0 })
                }
                let buffer = IQBuffer(samples: iq.map { Float($0) / 2_048 }, sampleRate: rate,
                                      centerFrequency: config.loHz, firstSampleIndex: UInt64(i))
                if let frame = receiver.process(buffer) { recovered = frame }
            }
            try expectEqual(try source.read(512), [])
            try expectEqual(receiver.resets, 0)
            guard let recovered else { throw TestFailure("Stopped at \(receiver.progress)") }
            try expectEqual(recovered.rgbPixels.count, chart.rgbPixels.count)
            try expectEqual(recovered.mode, mode)
            for y in [1, mode.height / 4, mode.height / 2 + 21, mode.height - 2] {
                for x in [60, mode.width - 80] {
                    let first = (y * mode.width + x) * 3
                    for i in first..<(first + 3) {
                        try expectNear(Double(recovered.rgbPixels[i]), Double(chart.rgbPixels[i]), tolerance: 10)
                    }
                }
            }
        }
    } + [
        TestCase(name: "TX signal Robot 36 UI validates image, previews offline and loops across frames") {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
            defer { try? FileManager.default.removeItem(at: url) }
            let rate = 2_097_152.0
            let device = DeviceDescriptor(id: "test", name: "test", transport: .pluto,
                                          frequencyRange: 325_000_000...3_800_000_000, sampleRates: [rate])
            var form = DuplexLabForm(centerFrequencyHz: 1_500_000_000, sampleRateHz: rate)
            form.kind = .robot36
            try expect(!form.loop && form.mode == .continuous)
            try expect((try? form.plan(device: device, sessionID: UUID())) == nil)
            form.imageURL = url
            form.mode = .burst
            try expect((try? form.plan(device: device, sessionID: UUID())) == nil)
            form.mode = .continuous
            form.loop = true
            let plan = try form.plan(device: device, sessionID: UUID())
            try expect(plan.signal.loop)
            try expectEqual(plan.signal.deviationHz, 5_000)
            try Data("broken".utf8).write(to: url)
            try expect((try? plan.preview()) == nil)
            let frame = sstvChart()
            try frame.savePNG(to: url)
            let spectrum = try plan.preview()
            try expectEqual(spectrum.binsDBFS.count, 4_096)
            try expectEqual(SSTVEncoder.sampleCount(for: .robot36), 1_771_680)
            var encoder = try SSTVEncoder(frame: frame)
            for _ in 0..<240 { _ = encoder.read(7_200) }
            let leader = encoder.read(43_680 + 4_800).suffix(4_800)
            let crossings = zip(leader, leader.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
            try expect((189...191).contains(crossings))
        },
        TestCase(name: "TX signal PD120 selection, offline preview and loop keep the image source") {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
            defer { try? FileManager.default.removeItem(at: url) }
            let rate = 2_097_152.0
            let device = DeviceDescriptor(id: "test", name: "test", transport: .pluto,
                                          frequencyRange: 325_000_000...3_800_000_000, sampleRates: [rate])
            var form = DuplexLabForm(centerFrequencyHz: 1_500_000_000, sampleRateHz: rate)
            form.kind = .pd120
            try expect(!form.loop && form.mode == .continuous)
            try expect((try? form.plan(device: device, sessionID: UUID())) == nil)
            form.imageURL = url
            form.mode = .burst
            try expect((try? form.plan(device: device, sessionID: UUID())) == nil)
            form.mode = .continuous
            form.loop = true
            let plan = try form.plan(device: device, sessionID: UUID())
            try expectEqual(plan.signal.kind, .pd120)
            try expect(plan.signal.loop)
            try expectEqual(plan.signal.deviationHz, 5_000)
            try expect((try? plan.preview()) == nil)
            try sstvChart(.pd120).savePNG(to: url)
            try expectEqual(try plan.preview().binsDBFS.count, 4_096)
        },
        TestCase(name: "TX signal PD120 exact scan clock, VIS and loop are independent of pull sizes") {
            let chart = sstvChart(.pd120)
            var full = try SSTVEncoder(frame: chart)
            var split = try SSTVEncoder(frame: chart)
            try expectEqual(full.sampleCount, 6_096_626)
            let leader = full.read(43_680)
            func crossings(_ samples: ArraySlice<Float>) -> Int {
                zip(samples, samples.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
            }
            // PD120 VIS is 95, seven least-significant bits first followed by even parity.
            for (index, hz) in [1200, 1100, 1100, 1100, 1100, 1100, 1300, 1100, 1300, 1200].enumerated() {
                let start = 29_280 + index * 1_440
                try expectNear(Double(crossings(leader[start..<start + 1440])), Double(hz) * 0.03, tolerance: 1)
            }
            try expectEqual(split.read(43_680), leader)
            var remaining = full.sampleCount - 43_680
            while remaining > 0 {
                let chunk = min(remaining, 32_769)
                let prefix = min(chunk, 497)
                try expectEqual(full.read(chunk), split.read(prefix) + split.read(chunk - prefix))
                remaining -= chunk
            }
            let next = full.read(14_400)
            try expectNear(Double(crossings(next[...])), 570, tolerance: 1)
            let malformed = SSTVFrame(width: 640, height: 496, rgbPixels: [])
            try expect((try? SSTVEncoder(frame: malformed)) == nil)
        },
        TestCase(name: "TX signal SSTV WAV export reopens as mono 48 kHz and decodes both full images") {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
            defer { try? FileManager.default.removeItem(at: url) }
            for mode in SSTVMode.allCases {
                let chart = sstvChart(mode)
                try chart.saveAudioWAV(to: url)
                let file = try AVAudioFile(forReading: url)
                try expectEqual(file.length, Int64(SSTVEncoder.sampleCount(for: mode)))
                try expectEqual(file.processingFormat.channelCount, 1)
                try expectEqual(file.processingFormat.sampleRate, 48_000)
                let scanner = SSTVWAVScanner(url: url)
                let recovered = try await scanner.nextImage()
                try expectEqual(recovered?.frame?.mode, mode)
                try expectEqual(recovered?.frame?.height, mode.height)
                try expectEqual(recovered?.progress.phase, .completed)
            }
        },
        TestCase(name: "SSTV WAV scanner converts stereo 44.1 kHz, continues to the next image and cancels") {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
            defer { try? FileManager.default.removeItem(at: url) }
            try writeStereoSSTV(to: url)
            let scanner = SSTVWAVScanner(url: url)
            for _ in 0..<2 {
                let result = try await scanner.nextImage()
                try expectEqual(result?.frame?.mode, .robot36)
                try expectEqual(result?.frame?.width, 320)
            }
            let end = try await scanner.nextImage()
            try expect(end == nil)
            let retained = await scanner.lastComplete
            try expectEqual(retained?.progress.phase, .completed)
            try expectEqual(retained?.frame?.mode, .robot36)
            try expect(retained?.preview == nil)
            let task = Task { try await SSTVWAVScanner(url: url).nextImage() }
            task.cancel()
            do {
                _ = try await task.value
                throw TestFailure("Cancelled WAV scan returned a frame")
            } catch is CancellationError {}
        }
    ]
}

/// Exercise the reader's rate converter independently with information on the right channel only.
private func writeStereoSSTV(to url: URL) throws {
    var encoder = try SSTVEncoder(frame: sstvChart())
    let input = encoder.read(encoder.sampleCount + 1)
    let file = try AVAudioFile(forWriting: url, settings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100,
        AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16
    ])
    let count = encoder.sampleCount * 147 / 160
    guard let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_096),
          let channels = pcm.floatChannelData else { throw TestFailure("No channels for the stereo WAV fixture") }
    // A truncated third frame must leave the second one available for PNG export.
    for duration in [count, count, count / 8] {
        for start in stride(from: 0, to: duration, by: 4_096) {
            let length = min(4_096, duration - start)
            pcm.frameLength = AVAudioFrameCount(length)
            for index in 0..<length {
                let (offset, fraction) = ((start + index) * 160).quotientAndRemainder(dividingBy: 147)
                channels[0][index] = 0
                channels[1][index] = input[offset] + Float(fraction) / 147 * (input[offset + 1] - input[offset])
            }
            try file.write(from: pcm)
        }
    }
}
