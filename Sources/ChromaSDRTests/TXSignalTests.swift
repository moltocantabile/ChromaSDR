import AVFAudio
import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private func signalConfig(_ rate: Double = 2_097_152, peakDBFS: Double = -20) -> TransmitConfiguration {
    let device = DeviceDescriptor(id: "test", name: "test", transport: .pluto,
                                  frequencyRange: 325_000_000...3_800_000_000, sampleRates: [rate])
    return TransmitConfiguration(device: device, loHz: 1_500_000_000, sampleRate: rate, bandwidthHz: rate,
                                 waveform: TXWaveform(sampleRate: rate, peakDBFS: peakDBFS))
}

private func expectTXPeak(_ samples: [Int16], limitDBFS: Double) throws {
    let limit = 2_048 * pow(10, limitDBFS / 20)
    for index in stride(from: 0, to: samples.count, by: 2) {
        let i = Double(samples[index]), q = Double(samples[index + 1])
        if hypot(i, q) > limit {
            throw TestFailure("I/Q pair (\(i), \(q)) exceeds \(limitDBFS) dBFS")
        }
    }
}

private func mustRejectSignal(_ attempt: () throws -> Void) throws {
    do {
        try attempt()
    } catch { return }
    throw TestFailure("Invalid signal input accepted")
}

private func txAudioFixture(at url: URL, frames: Int) throws {
    guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2),
          let samples = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
          let data = samples.floatChannelData else { throw TestFailure("Could not allocate test audio") }
    samples.frameLength = AVAudioFrameCount(frames)
    for i in 0..<frames {
        data[0][i] = Float(sin(2 * Double.pi * Double(i) / 48))
        data[1][i] = 0
    }
    var settings = format.settings
    settings[AVLinearPCMIsNonInterleaved] = false
    let output = try AVAudioFile(forWriting: url, settings: settings)
    try output.write(from: samples)
}

private func txTestDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

// Recover pilot injection independently from the instantaneous frequency of the 12-bit I/Q.
private func txPilotAmplitude(_ samples: [Int16], rate: Double, deviation: Double) -> Double {
    let length = 3_200
    var sum = 0.0
    for frame in 0..<length {
        let i = 2 * frame
        let dot = Double(samples[i]) * Double(samples[i + 2]) + Double(samples[i + 1]) * Double(samples[i + 3])
        let cross = Double(samples[i]) * Double(samples[i + 3]) - Double(samples[i + 1]) * Double(samples[i + 2])
        let mpx = atan2(cross, dot) * rate / (2 * .pi * deviation)
        sum += mpx * sin(2 * .pi * 19_000 * Double(frame) / rate)
    }
    return 2 * sum / Double(length)
}

func txSignalTests() -> [TestCase] {
    txBinarySignalTests() + [
        TestCase(name: "TX signal validates bandwidth, sidebands, level, text, inputs and read limits") {
            let config = signalConfig()
            var settings = TXSignalSettings()
            try expectEqual(settings.offsetHz, 0)
            settings.kind = .tone
            for value in [Double.nan, .infinity, -1_048_576, 1_048_576] {
                settings.offsetHz = value
                try mustRejectSignal { try settings.validate(configuration: config) }
            }
            settings.offsetHz = -1_048_000
            try settings.validate(configuration: config)
            settings.kind = .usb
            try settings.validate(configuration: config)
            settings.kind = .lsb
            try mustRejectSignal { try settings.validate(configuration: config) }
            settings.kind = .twoTone
            try mustRejectSignal { try settings.validate(configuration: config) }
            settings.kind = .wfm
            settings.deviationHz = 75_000
            try mustRejectSignal { try settings.validate(configuration: config) }
            settings.offsetHz = 0
            try mustRejectSignal { try settings.validate(configuration: signalConfig(peakDBFS: .nan)) }
            settings.kind = .nfm
            try mustRejectSignal { try settings.validate(configuration: config) }
            settings.kind = .am
            settings.depth = 1.1
            try mustRejectSignal { try settings.validate(configuration: config) }
            settings.depth = 0.4
            settings.useMicrophone = true
            try mustRejectSignal { _ = try TXSignalSource(settings: settings, configuration: config) }
            try mustRejectSignal { _ = try TXLiveAudio(sampleRateHz: 0) }
            settings.kind = .cw
            for text in ["", "   ", "CQ 🛸", String(repeating: "a", count: 257)] {
                settings.message = text
                try mustRejectSignal { try settings.validate(configuration: config) }
            }
            settings.kind = .iqFile
            try mustRejectSignal { try settings.validate(configuration: config) }
            settings.kind = .silence
            let source = try TXSignalSource(settings: settings, configuration: config)
            try mustRejectSignal { _ = try source.read(0) }
            try mustRejectSignal { _ = try source.read(Int.max) }
            try expectEqual(try source.read(7), [Int16](repeating: 0, count: 14))
        },
        TestCase(name: "TX signal phase and bounded 12-bit peak survive arbitrary USB block boundaries") {
            for kind in TXSignalKind.allCases where kind != .iqFile && kind.sstvMode == nil && kind != .ax25 {
                var settings = TXSignalSettings()
                settings.kind = kind
                settings.offsetHz = -129_012
                if kind == .wfm { settings.deviationHz = 75_000 }
                let config = signalConfig()
                let source = try TXSignalSource(settings: settings, configuration: config)
                let single = try TXSignalSource(settings: settings, configuration: config)
                let chunks = try source.read(13) + source.read(32_768) + source.read(317)
                try expectEqual(chunks.count, 2 * (13 + 32_768 + 317))
                let expected = try single.read(chunks.count / 2)
                try expect(chunks == expected, "Phase reset for \(kind)")
                try expectTXPeak(chunks, limitDBFS: config.waveform.peakDBFS)
                if kind == .tone { try expect(chunks[3] < 0, "Negative offset must rotate clockwise") }
            }
        },
        TestCase(name: "TX signal keeps rounded carrier vectors inside the declared dBFS circle") {
            var settings = TXSignalSettings()
            settings.kind = .tone
            settings.offsetHz = 101_027
            for limit in [-60.0, -40, -30, -20, -10, 20 * log10(257.01 / 2_048)] {
                let source = try TXSignalSource(settings: settings, configuration: signalConfig(peakDBFS: limit))
                let samples = try source.read(32_768)
                try expectTXPeak(samples, limitDBFS: limit)
                try expectEqual(samples[0], Int16(floor(2_048 * pow(10, limit / 20))))
            }
        },
        TestCase(name: "TX signal replay limits full-scale diagonals and over-range pairs without rotating them") {
            let directory = try txTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appendingPathComponent("diagonals.cf32")
            let values: [Float] = [1, 1, -1, 1, -1, -1, 1, -1, 3, -4, 0.3, 0.4,
                                   .greatestFiniteMagnitude, -.greatestFiniteMagnitude]
            try values.withUnsafeBytes { try Data($0).write(to: url) }
            var settings = TXSignalSettings()
            settings.kind = .iqFile
            settings.iqURL = url
            let source = try TXSignalSource(settings: settings, configuration: signalConfig())
            let samples = try source.read(7)
            try expectTXPeak(samples, limitDBFS: -20)
            try expectEqual(samples, [144, 144, -144, 144, -144, -144, 144, -144, 122, -163, 61, 82, 144, -144])
        },
        TestCase(name: "TX signal two equal carriers sum to the correct beat envelope") {
            var settings = TXSignalSettings()
            settings.kind = .twoTone
            settings.offsetHz = 0
            settings.spacingHz = 4_000
            let source = try TXSignalSource(settings: settings, configuration: signalConfig(48_000))
            let samples = try source.read(24)
            try expectEqual([samples[0], samples[12], samples[24], samples[36]], [204, 0, -204, 0])
            try expect(stride(from: 1, to: 48, by: 2).allSatisfy { samples[$0] == 0 })
        },
        TestCase(name: "TX signal AM depth and FM deviations recover from the complex envelope") {
            var settings = TXSignalSettings()
            settings.kind = .am
            settings.depth = 1
            settings.offsetHz = 0
            let config = signalConfig(256_000)
            let am = try TXSignalSource(settings: settings, configuration: config).read(256)
            try expectEqual([am[0], am[128], am[384]], [102, 204, 0])
            for kind in [TXSignalKind.nfm, .wfm] {
                settings.kind = kind
                settings.deviationHz = kind == .wfm ? 75_000 : 2_500
                let iq = try TXSignalSource(settings: settings, configuration: config).read(256)
                for frame in [64, 192] {
                    let i = frame * 2
                    let dot = Double(iq[i]) * Double(iq[i + 2]) + Double(iq[i + 1]) * Double(iq[i + 3])
                    let cross = Double(iq[i]) * Double(iq[i + 3]) - Double(iq[i + 1]) * Double(iq[i + 2])
                    let hz = atan2(cross, dot) * config.sampleRate / (2 * .pi)
                    try expectNear(hz, frame == 64 ? settings.deviationHz : -settings.deviationHz, tolerance: 220)
                }
            }
        },
        TestCase(name: "TX signal WFM RDS validates station metadata, alphabet and occupied bandwidth only when enabled") {
            let config = signalConfig()
            var form = DuplexLabForm(centerFrequencyHz: config.loHz, sampleRateHz: config.sampleRate)
            form.kind = .wfm
            form.rdsPI = "xyz"
            let plain = try form.plan(device: config.device, sessionID: UUID())
            try expect(!plain.signal.rdsEnabled)
            form.rdsEnabled = true
            for invalid in ["xyz", "0", "0000", "0x10", "12345"] {
                form.rdsPI = invalid
                try mustRejectSignal { _ = try form.plan(device: config.device, sessionID: UUID()) }
            }
            form.rdsPI = "aC09"
            form.rdsPS = "ÉCHO"
            form.radioText = "Hello €"
            let plan = try form.plan(device: config.device, sessionID: UUID())
            try expect(plan.signal.rdsEnabled)
            try expectEqual(plan.signal.rdsPI, 0xAC09)
            try expectEqual(plan.signal.rdsPS, "ÉCHO")
            try expectEqual(plan.signal.radioText, "Hello €")
            var settings = plan.signal
            for invalid in ["", "       ", "NINECHARS", "📻"] {
                settings.rdsPS = invalid
                try mustRejectSignal { try settings.validate(configuration: config) }
            }
            settings.rdsPS = "12345678"
            settings.radioText = String(repeating: "Ä", count: 64)
            try settings.validate(configuration: config)
            settings.radioText += "!"
            try mustRejectSignal { try settings.validate(configuration: config) }
            settings.radioText = ""
            settings.offsetHz = 0
            try mustRejectSignal { try settings.validate(configuration: signalConfig(240_000)) }
            settings.rdsEnabled = false
            try settings.validate(configuration: signalConfig(240_000))
        },
        TestCase(name: "TX signal WFM pilot and CRC-protected 0A/2A data survive IQ quantization and the native RDS receiver") {
            // Deliberately use a non-integral number of samples per bit and uneven device reads.
            let config = signalConfig(320_000)
            var settings = TXSignalSettings()
            settings.kind = .wfm
            settings.offsetHz = 0
            settings.deviationHz = 75_000
            settings.rdsEnabled = true
            settings.rdsPI = 0xACE1
            settings.rdsPS = "ÉCHO FM"
            settings.radioText = "ChromaSDR signal"
            let source = try TXSignalSource(settings: settings, configuration: config)
            let demod = Demodulator()
            var first = 0
            var block = 0
            let lengths = [16_381, 32_768, 7_089]
            while first < 640_000 {
                let count = lengths[block % lengths.count]
                let samples = try source.read(count)
                if first == 0 {
                    let reference = try TXSignalSource(settings: settings, configuration: config)
                    let split = try reference.read(3_114) + reference.read(count - 3_114)
                    try expect(split == samples, "The RDS data clock depends on device block size")
                    let pilot = txPilotAmplitude(samples, rate: config.sampleRate, deviation: settings.deviationHz)
                    try expectNear(pilot, 0.09, tolerance: 0.001)
                    settings.rdsEnabled = false
                    let plain = try TXSignalSource(settings: settings, configuration: config).read(count)
                    try expectNear(txPilotAmplitude(plain, rate: config.sampleRate, deviation: settings.deviationHz),
                                   0, tolerance: 0.001)
                }
                let input = IQBuffer(samples: samples.map { Float($0) / 2_048 }, sampleRate: config.sampleRate,
                                     centerFrequency: config.loHz, firstSampleIndex: UInt64(first))
                _ = demod.process(input, mode: .wfm, squelchDBFS: -110)
                first += count
                block += 1
            }
            let state = demod.rdsState
            try expect(state.isSynchronized && state.validGroups >= 20)
            try expectEqual(state.crcErrors, 0)
            try expectEqual(state.offsetErrors, 0)
            try expectEqual(state.programmeIdentification, settings.rdsPI)
            try expectEqual(state.programmeService, settings.rdsPS)
            try expectEqual(state.radiotext, settings.radioText)
        },
        TestCase(name: "TX signal sidebands suppress the carrier and reject the opposite image for files, live PCM and tones") {
            let directory = try txTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appendingPathComponent("voice.wav")
            try txAudioFixture(at: url, frames: 4_800)
            let config = signalConfig(96_000)
            func spectralAmplitude(_ iq: [Int16], frequencyHz: Double) -> Double {
                let range = 960..<8_640
                var re = 0.0, im = 0.0
                for index in range {
                    let angle = 2 * Double.pi * Double(index) * frequencyHz / config.sampleRate
                    let i = Double(iq[2 * index]), q = Double(iq[2 * index + 1])
                    re += i * cos(angle) + q * sin(angle)
                    im += q * cos(angle) - i * sin(angle)
                }
                return hypot(re, im) / Double(range.count)
            }
            for kind in [TXSignalKind.usb, .lsb, .dsb] {
                for input in DuplexLabForm.AudioInput.allCases {
                    var settings = TXSignalSettings()
                    settings.kind = kind
                    settings.offsetHz = 10_000
                    settings.useMicrophone = input == .microphone
                    settings.audioURL = input == .file ? url : nil
                    let live = try TXLiveAudio(sampleRateHz: 48_000)
                    live.write((0..<12_000).map { Float(sin(2 * Double.pi * Double($0) / 48)) })
                    let source = try TXSignalSource(settings: settings, configuration: config, liveAudio: live)
                    let iq = try source.read(9_600)
                    let level = (input == .file ? 102.0 : 204.0) * (kind == .dsb ? 0.5 : 1)
                    let upper = spectralAmplitude(iq, frequencyHz: 11_000)
                    let lower = spectralAmplitude(iq, frequencyHz: 9_000)
                    let carrier = spectralAmplitude(iq, frequencyHz: 10_000)
                    try expectNear(upper, kind == .lsb ? 0 : level, tolerance: 0.5, "Upper \(kind) \(input)")
                    try expectNear(lower, kind == .usb ? 0 : level, tolerance: 0.5, "Lower \(kind) \(input)")
                    try expect(carrier < 0.1, "Unsuppressed carrier in \(kind) from \(input)")
                }
            }
        },
        TestCase(name: "TX signal RTTY decodes mark, space, start, data, 1.5 stop bits, figures and CR/LF from I/Q") {
            var settings = TXSignalSettings()
            settings.kind = .rtty
            settings.message = "r5?"
            settings.baud = 50
            settings.shiftHz = 170
            settings.offsetHz = 0
            settings.loop = false
            let config = signalConfig(48_000)
            let source = try TXSignalSource(settings: settings, configuration: config)
            let codes = [31, 10, 27, 16, 25, 31, 8, 2]
            let framesPerHalfBit = 480
            let length = (16 + codes.count * 15) * framesPerHalfBit
            let iq = try source.read(1_023) + source.read(length - 1_023 + 17)
            func check(_ halfBit: Int, mark: Bool) throws {
                let i = 2 * (halfBit * framesPerHalfBit + framesPerHalfBit / 2)
                let j = i + 96
                let dot = Double(iq[i]) * Double(iq[j]) + Double(iq[i + 1]) * Double(iq[j + 1])
                let cross = Double(iq[i]) * Double(iq[j + 1]) - Double(iq[i + 1]) * Double(iq[j])
                try expectNear(atan2(cross, dot) * 1_000 / (2 * .pi), mark ? 85 : -85, tolerance: 1.5)
            }
            for halfBit in 0..<16 { try check(halfBit, mark: true) }
            for (symbol, code) in codes.enumerated() {
                let start = 16 + 15 * symbol
                for i in 0..<2 { try check(start + i, mark: false) }
                for bit in 0..<5 {
                    let mark = (code >> bit) & 1 == 1
                    for i in 0..<2 { try check(start + 2 + 2 * bit + i, mark: mark) }
                }
                for i in 12..<15 { try check(start + i, mark: true) }
            }
            try expect(iq[(length * 2)...].allSatisfy { $0 == 0 })
            try expectEqual(try source.read(1), [])
            settings.loop = true
            let loop = try TXSignalSource(settings: settings, configuration: config)
            _ = try loop.read(length)
            let next = try loop.read(10)
            try expect(next.contains { $0 != 0 })
        },
        TestCase(name: "TX signal form binds sideband and RTTY fields and ignores hidden audio parameters") {
            let config = signalConfig()
            var form = DuplexLabForm(centerFrequencyHz: config.loHz, sampleRateHz: config.sampleRate)
            form.deviationHz = "invalid"
            form.depthPercent = "invalid"
            for mode in [TXSignalKind.usb, .lsb, .dsb] {
                form.kind = mode
                form.audioInput = .microphone
                let plan = try form.plan(device: config.device, sessionID: UUID())
                try expect(plan.signal.useMicrophone && plan.signal.kind == mode)
                form.audioInput = .tone
                form.audioHz = "150"
                try mustRejectSignal { _ = try form.plan(device: config.device, sessionID: UUID()) }
            }
            form.kind = .rtty
            form.baud = "75"
            form.shiftHz = "850"
            form.message = "RTTY TEST 1"
            form.loop = false
            let plan = try form.plan(device: config.device, sessionID: UUID())
            try expectEqual(plan.signal.message, form.message)
            try expectEqual(plan.signal.baud, 75)
            try expectEqual(plan.signal.shiftHz, 850)
            try expect(plan.summary.contains("Once"))
            form.message = "✨"
            try mustRejectSignal { _ = try form.plan(device: config.device, sessionID: UUID()) }
            form.message = "CQ"
            form.shiftHz = "-10"
            try mustRejectSignal { _ = try form.plan(device: config.device, sessionID: UUID()) }
            form.shiftHz = "170"
            form.baud = "0"
            try mustRejectSignal { _ = try form.plan(device: config.device, sessionID: UUID()) }
        },
        TestCase(name: "TX signal CW uses Morse timing, raised edges, loop spacing and finite EOF") {
            var settings = TXSignalSettings()
            settings.kind = .cw
            settings.offsetHz = 0
            settings.wordsPerMinute = 20
            settings.message = "et"
            settings.loop = false
            let config = signalConfig(48_000)
            let once = try TXSignalSource(settings: settings, configuration: config)
            let dot = 2_880
            let iq = try once.read(dot * 8)
            try expectEqual(iq[0], 0)
            try expectNear(Double(iq[240]), 102, tolerance: 1)
            try expectEqual(iq[dot], 204)
            try expect(iq[dot * 2..<dot * 8].allSatisfy { $0 == 0 })
            try expectEqual(iq[dot * 13], 204)
            try expect(iq[(dot * 14)...].allSatisfy { $0 == 0 })
            try expectEqual(try once.read(10), [])
            settings.loop = true
            let repeated = try TXSignalSource(settings: settings, configuration: config)
            let period = try repeated.read(dot * 14)
            let next = try repeated.read(dot * 14)
            try expect(next == period)
        },
        TestCase(name: "TX signal audio file downmix, gain, resampling, tail and repeat") {
            let directory = try txTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appendingPathComponent("tone.wav")
            try txAudioFixture(at: url, frames: 480)
            var settings = TXSignalSettings()
            settings.kind = .am
            settings.offsetHz = 0
            settings.depth = 1
            settings.audioURL = url
            settings.loop = false
            let config = signalConfig(96_000)
            let once = try TXSignalSource(settings: settings, configuration: config)
            let iq = try once.read(1_024)
            try expectNear(Double(iq[2 * 120]), 153, tolerance: 2)
            try expectNear(Double(iq[2 * 168]), 51, tolerance: 2)
            try expect(iq[1_920...].allSatisfy { $0 == 0 }, "AM carrier continued beyond EOF")
            try expectEqual(try once.read(32), [])
            settings.audioGainDB = 6.0206
            settings.loop = true
            let loop = try TXSignalSource(settings: settings, configuration: config)
            let longer = try loop.read(2_048)
            try expectNear(Double(longer[2 * (960 + 120)]), 204, tolerance: 2)
            try expectNear(Double(longer[2 * (960 + 168)]), 0, tolerance: 2)
        },
        TestCase(name: "TX signal noninteger resampling tracks the hardware clock across buffers and ends on the last frame") {
            let directory = try txTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appendingPathComponent("short.wav")
            try txAudioFixture(at: url, frames: 2_405)
            let config = signalConfig()
            let length = Int((2_405.0 * config.sampleRate / 48_000).rounded())
            var settings = TXSignalSettings()
            settings.kind = .usb
            settings.audioURL = url
            settings.loop = false
            let source = try TXSignalSource(settings: settings, configuration: config)
            let whole = try TXSignalSource(settings: settings, configuration: config)
            let expected = try whole.read(length)
            let first = try source.read(32_768)
            let middle = try source.read(length - 32_769)
            let tail = try source.read(32_768)
            try expect(expected == first + middle + Array(tail.prefix(2)))
            try expect(tail.dropFirst(2).allSatisfy { $0 == 0 })
            try expectEqual(try source.read(1), [])
        },
        TestCase(name: "TX signal live FIFO keeps newest samples, pads underrun and resumes") {
            let audio = try TXLiveAudio(sampleRateHz: 48_000)
            audio.write([Float](repeating: -1, count: 24_000))
            audio.write([Float](repeating: 1, count: 12_000))
            var settings = TXSignalSettings()
            settings.kind = .am
            settings.offsetHz = 0
            settings.depth = 1
            settings.useMicrophone = true
            let source = try TXSignalSource(settings: settings, configuration: signalConfig(96_000), liveAudio: audio)
            let first = try source.read(32_768)
            try expectEqual(first[512], 204)
            try expectEqual(first[60_000], 102)
            audio.write([Float](repeating: -1, count: 12_000))
            let next = try source.read(32_768)
            try expectEqual(next[40_000], 0)
            let bad = try TXLiveAudio(sampleRateHz: 48_000)
            bad.write([.nan])
            settings.kind = .lsb
            let invalid = try TXSignalSource(settings: settings, configuration: signalConfig(96_000), liveAudio: bad)
            try mustRejectSignal { _ = try invalid.read(1) }
        },
        TestCase(name: "TX signal raw signed C8 C16 CF32 byte order, loop, EOF and malformed inputs") {
            let directory = try txTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let config = signalConfig()
            var settings = TXSignalSettings()
            settings.kind = .iqFile
            let floating: [Float] = [1, -1, 0.5, -0.5]
            let fixtures: [(String, Data)] = [
                ("c8", Data([127, 128, 64, 192])),
                ("c16", Data([255, 127, 0, 128, 0, 64, 0, 192])),
                ("cf32", floating.withUnsafeBytes { Data($0) })
            ]
            for (ext, data) in fixtures {
                let url = directory.appendingPathComponent("test.\(ext)")
                try data.write(to: url)
                settings.iqURL = url
                settings.loop = false
                let source = try TXSignalSource(settings: settings, configuration: config)
                let expected: [Int16] = [144, ext == "c8" ? -145 : -144, 102, -102]
                try expectEqual(try source.read(3), expected + [0, 0])
                try expectEqual(try source.read(1), [])
                settings.loop = true
                let repeating = try TXSignalSource(settings: settings, configuration: config)
                try expectEqual(try repeating.read(4), expected + expected)
                try Data([0]).write(to: url)
                try mustRejectSignal { _ = try TXSignalSource(settings: settings, configuration: config) }
            }
            let url = directory.appendingPathComponent("bad.cf32")
            try [Float.nan, 0].withUnsafeBytes { try Data($0).write(to: url) }
            settings.iqURL = url
            try mustRejectSignal { _ = try TXSignalSource(settings: settings, configuration: config).read(1) }
        },
        TestCase(name: "TX signal native I/Q, SigMF and WAV-IQ preserve offset, complex orientation and duration") {
            let directory = try txTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let recorder = IQRecorder(directoryURL: directory)
            var data = [Float]()
            for index in 0..<480 {
                let angle = Double(index) * 2 * Double.pi / 48
                data.append(Float(cos(angle)))
                data.append(Float(sin(angle)))
            }
            let config = signalConfig(96_000)
            for format in [IQRecordingFormat.iq, .sigmf, .wavIQ] {
                let url = try await recorder.start(format: format)
                try await recorder.append(IQBuffer(samples: data, sampleRate: 48_000, centerFrequency: 450_000_000))
                _ = try await recorder.stop()
                var settings = TXSignalSettings()
                settings.kind = .iqFile
                settings.iqURL = url
                settings.loop = false
                let source = try TXSignalSource(settings: settings, configuration: config)
                let iq = try source.read(960)
                try expectTXPeak(iq, limitDBFS: config.waveform.peakDBFS)
                try expectNear(Double(iq[2 * 120]), 0, tolerance: 1)
                try expectNear(Double(iq[2 * 120 + 1]), 204, tolerance: 1)
                try expectNear(Double(iq[2 * 144]), -204, tolerance: 1)
                try expectEqual(try source.read(1), [])
            }
        }
    ]
}

private func txFrequencyHz(_ iq: [Int16], frame: Int, rate: Double) -> Double {
    let n = frame * 2
    let i = Double(iq[n]), q = Double(iq[n + 1])
    let nextI = Double(iq[n + 2]), nextQ = Double(iq[n + 3])
    return atan2(i * nextQ - q * nextI, i * nextI + q * nextQ) * rate / (2 * .pi)
}

private func txBinarySignalTests() -> [TestCase] {
    [
        TestCase(name: "TX signal binary FSK recovers hex bytes MSB first across bit edges and pads finite EOF") {
            var settings = TXSignalSettings()
            settings.kind = .binary
            settings.offsetHz = -5_000
            settings.loop = false
            settings.binary.format = .hex
            settings.binary.payload = "a5 4E"
            settings.binary.shiftHz = 2_200
            let config = signalConfig(96_000)
            let source = try TXSignalSource(settings: settings, configuration: config)
            let iq = try source.read(13) + source.read(790) + source.read(510)
            let expected = Array("1010010101001110")
            for frame in 0..<(16 * 80 - 1) {
                let frequency = txFrequencyHz(iq, frame: frame, rate: 96_000)
                try expectNear(frequency, expected[frame / 80] == "1" ? -3_900 : -6_100, tolerance: 120)
            }
            try expect(iq[(2 * 16 * 80)...].allSatisfy { $0 == 0 })
            try expectEqual(try source.read(1), [])
            settings.binary.format = .bits
            settings.binary.payload = "1010 0101 0100 1110"
            let raw = try TXSignalSource(settings: settings, configuration: config)
            let reference = try raw.read(1_313)
            try expect(iq == reference)
        },
        TestCase(name: "TX signal binary OOK recovers UTF-8 with fractional timing and coherent keying across loops") {
            var settings = TXSignalSettings()
            settings.kind = .binary
            settings.offsetHz = 2_275
            settings.binary.format = .text
            settings.binary.payload = "é"
            settings.binary.modulation = .ook
            settings.binary.bitsPerSecond = 1_300
            let config = signalConfig(44_100)
            let source = try TXSignalSource(settings: settings, configuration: config)
            let expected = Array("1100001110101001") // UTF-8 C3 A9
            let bits = 16 * 50
            let length = Int((Double(bits) * 44_100 / 1_300).rounded())
            let iq = try source.read(500) + source.read(length - 500)
            for index in 0..<bits {
                let start = Int((Double(index) * 44_100 / 1_300).rounded())
                let end = Int((Double(index + 1) * 44_100 / 1_300).rounded())
                let level = expected[index % 16] == "1" ? 204.0 : 0.0
                for frame in start..<end {
                    let angle = 2 * Double.pi * 2_275 * Double(frame) / 44_100
                    try expectNear(Double(iq[2 * frame]), level * cos(angle), tolerance: 0.51)
                    try expectNear(Double(iq[2 * frame + 1]), level * sin(angle), tolerance: 0.51)
                }
            }
        },
        TestCase(name: "TX signal binary AFSK over FM recovers both tones with continuous phase across repeats") {
            var settings = TXSignalSettings()
            settings.kind = .binary
            settings.offsetHz = 3_000
            settings.binary.modulation = .afsk
            settings.binary.payload = "1010"
            settings.binary.bitsPerSecond = 400
            settings.binary.markHz = 1_300
            settings.binary.spaceHz = 2_500
            settings.binary.deviationHz = 4_000
            let source = try TXSignalSource(settings: settings, configuration: signalConfig(96_000))
            let iq = try source.read(211) + source.read(1_800)
            var phase = 0.0
            for frame in 0..<1_920 {
                let instantaneous = txFrequencyHz(iq, frame: frame, rate: 96_000)
                try expectNear(instantaneous, 3_000 + 4_000 * sin(phase), tolerance: 120)
                let tone = (frame / 240).isMultiple(of: 2) ? 1_300.0 : 2_500.0
                phase += 2 * .pi * tone / 96_000
            }
            try expectTXPeak(iq, limitDBFS: -20)
        },
        TestCase(name: "TX signal binary form validates active fields, payload format and sidebands before preview") {
            let config = signalConfig()
            var form = DuplexLabForm(centerFrequencyHz: config.loHz, sampleRateHz: config.sampleRate)
            form.kind = .binary
            form.binaryPayload = "111"
            form.binaryShiftHz = "2400"
            form.binaryMarkHz = "invalid"
            form.loop = false
            let plan = try form.plan(device: config.device, sessionID: UUID())
            try expect(plan.summary.contains("Once"))
            let spectrum = try plan.preview()
            let binHz = spectrum.sampleRate / Double(spectrum.binsDBFS.count)
            let expectedMark = config.loHz + 1_200
            try expectEqual(spectrum.peakIndex, Int(((expectedMark - spectrum.startFrequency) / binHz).rounded()))
            form.binaryModulation = .afsk
            try mustRejectSignal { _ = try form.plan(device: config.device, sessionID: UUID()) }
            form.binaryMarkHz = "2200"
            try mustRejectSignal { _ = try form.plan(device: config.device, sessionID: UUID()) }
            form.binaryMarkHz = "1200"
            form.binaryDeviationHz = "3000"
            try expectEqual(try form.plan(device: config.device, sessionID: UUID()).signal.binary.deviationHz, 3_000)
            var signal = plan.signal
            for invalid in ["", "    ", "10X", String(repeating: "1", count: 4_097)] {
                signal.binary.payload = invalid
                try mustRejectSignal { try signal.validate(configuration: config) }
            }
            signal.binary.format = .hex
            for invalid in ["00A", "GG"] {
                signal.binary.payload = invalid
                try mustRejectSignal { try signal.validate(configuration: config) }
            }
            signal.binary.payload = "A5"
            for invalid in [Double.nan, 0, 100_001] {
                signal.binary.bitsPerSecond = invalid
                try mustRejectSignal { try signal.validate(configuration: config) }
            }
            signal.binary.bitsPerSecond = 1_200
            signal.binary.shiftHz = 0
            try mustRejectSignal { try signal.validate(configuration: config) }
            signal.binary.shiftHz = 2_400
            signal.offsetHz = config.bandwidthHz / 2 - 2_000
            try mustRejectSignal { try signal.validate(configuration: config) }
        }
    ]
}
