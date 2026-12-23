import ChromaSDRCore
import Foundation

private func toneIQ(
    sampleRate: Double,
    count: Int,
    frequency: Double,
    amplitude: Float,
    dc: Float = 0
) -> IQBuffer {
    var samples = [Float](repeating: 0, count: count * 2)
    for index in 0..<count {
        let phase = 2 * Double.pi * frequency * Double(index) / sampleRate
        samples[index * 2] = amplitude * Float(cos(phase)) + dc
        samples[index * 2 + 1] = amplitude * Float(sin(phase))
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: 100_000_000)
}

private func fmIQ(
    sampleRate: Double,
    count: Int,
    toneHz: Double,
    deviationHz: Double,
    dc: Float = 0
) -> IQBuffer {
    var samples = [Float](repeating: 0, count: count * 2)
    var phase = 0.0
    for index in 0..<count {
        let time = Double(index) / sampleRate
        phase += 2 * Double.pi * deviationHz * cos(2 * Double.pi * toneHz * time) / sampleRate
        samples[index * 2] = 0.5 * Float(cos(phase)) + dc
        samples[index * 2 + 1] = 0.5 * Float(sin(phase))
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: 100_000_000)
}

private func amIQ(sampleRate: Double, count: Int, toneHz: Double) -> IQBuffer {
    var samples = [Float](repeating: 0, count: count * 2)
    for index in 0..<count {
        let time = Double(index) / sampleRate
        let envelope = 0.5 + 0.4 * cos(2 * Double.pi * toneHz * time)
        let phase = 2 * Double.pi * 10_000 * time
        samples[index * 2] = Float(envelope * cos(phase))
        samples[index * 2 + 1] = Float(envelope * sin(phase))
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: 100_000_000)
}

private func noiseIQ(sampleRate: Double, count: Int, scale: Float) -> IQBuffer {
    var state: UInt64 = 0x1234_5678_9abc_def0
    var samples = [Float](repeating: 0, count: count * 2)
    for index in samples.indices {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        samples[index] = (Float(state >> 40) / Float(UInt64(1) << 24) - 0.5) * scale
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: 100_000_000)
}

private func toneAmplitude(_ samples: [Float], frequency: Double, sampleRate: Double) -> Double {
    guard !samples.isEmpty else { return 0 }
    let coefficient = 2 * cos(2 * Double.pi * frequency / sampleRate)
    var previous = 0.0
    var previousPrevious = 0.0
    for sample in samples {
        let current = Double(sample) + coefficient * previous - previousPrevious
        previousPrevious = previous
        previous = current
    }
    let power = previous * previous + previousPrevious * previousPrevious
        - coefficient * previous * previousPrevious
    return 2 * sqrt(max(power, 0)) / Double(samples.count)
}

private func hannSumSquared(fftSize: Int) -> Double {
    (0..<fftSize).reduce(0.0) { sum, index in
        let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(index) / Double(fftSize - 1))
        return sum + window * window
    }
}

public func coreTests() -> [TestCase] {
    [
        TestCase(name: "spectrum frequency mapping uses FFT bin centers") {
            let spectrum = SpectrumSlice(
                binsDBFS: [-100, -80, -60],
                centerFrequency: 100_000_000,
                sampleRate: 2_000_000,
                resolutionBandwidthHz: 1_000_000
            )

            try expectEqual(spectrum.startFrequency, 99_000_000)
            try expectEqual(spectrum.endFrequency, 101_000_000)
            try expectNear(spectrum.frequency(atBin: 0), 99_333_333.333_333_33, tolerance: 0.001)
            try expectNear(spectrum.frequency(atBin: 2), 100_666_666.666_666_67, tolerance: 0.001)
            try expectEqual(spectrum.peakIndex, 2)
            try expectEqual(spectrum.peakDBFS, -60)
        },
        TestCase(name: "audio RMS uses full-scale decibels") {
            let silence = AudioBuffer(samples: [0, 0, 0, 0])
            let fullScale = AudioBuffer(samples: [1, -1, 1, -1])

            try expect(silence.rmsDBFS.isFinite)
            try expect(abs(fullScale.rmsDBFS) < 0.001)
        },
        TestCase(name: "spectrum locates a known tone with calibrated dBFS") {
            let analyzer = SpectrumAnalyzer(fftSize: 1_024)
            var slice = analyzer.process(toneIQ(
                sampleRate: 48_000,
                count: 2_048,
                frequency: 48_000 * 107 / 1_024,
                amplitude: 0.5
            ))
            for _ in 0..<64 {
                slice = analyzer.process(toneIQ(
                    sampleRate: 48_000,
                    count: 2_048,
                    frequency: 48_000 * 107 / 1_024,
                    amplitude: 0.5
                ))
            }

            try expectEqual(slice.binsDBFS.count, 1_024)
            let expectedBin = 512 + Int((5_000.0 * 1_024 / 48_000).rounded())
            try expectEqual(slice.peakIndex, expectedBin)
            try expectEqual(slice.frequency(atBin: expectedBin), 100_000_000 + 48_000 * 107.0 / 1_024)
            try expectNear(Double(slice.peakDBFS), 10 * log10(0.25), tolerance: 0.15)
            try expect(slice.binsDBFS[512] < -80, "DC should be removed")
        },
        TestCase(name: "spectrum maps FFT DC and signed tones to their actual frequencies") {
            let rate = 2_097_152.0
            let size = 4_096
            let analyzer = try SpectrumAnalyzer(fftSize: size, configuration: .init(averagingCount: 1))
            for offsetHz in [-102_400.0, -100_000, -0.1, 0, 0.1, 100_000, 102_400] {
                let input = toneIQ(sampleRate: rate, count: size, frequency: offsetHz, amplitude: 0.125)
                let slice = analyzer.process(input, removingDC: false)
                let expectedHz = input.centerFrequency + offsetHz
                let peak = slice.peakIndex
                try expectEqual(slice.frequency(atBin: size / 2), input.centerFrequency)
                try expectEqual(slice.nearestBin(to: expectedHz), peak)
                try expectEqual(slice.frequency(atBin: peak), input.centerFrequency + (offsetHz / 512).rounded() * 512)
                try expectNear(slice.hannPeakFrequencyHz(atBin: peak), expectedHz, tolerance: 0.05)
            }
        },
        TestCase(name: "spectrum peak estimation keeps band edges and invalid neighbors on their bins") {
            let slice = SpectrumSlice(binsDBFS: [-10, -60, -40, .nan, -60, -10], centerFrequency: 0,
                                      sampleRate: 6_000, resolutionBandwidthHz: 1_500)
            try expectEqual(slice.hannPeakFrequencyHz(atBin: 0), -3_000)
            try expectEqual(slice.hannPeakFrequencyHz(atBin: 5), 2_000)
            try expectEqual(slice.hannPeakFrequencyHz(atBin: 2), -1_000)
            try expectEqual(slice.hannPeakFrequencyHz(atBin: 1), -2_000)
            try expectEqual(slice.nearestBin(to: 3_000), 5)
            try expect(slice.nearestBin(to: .nan) == nil)
            try expect(slice.nearestBin(to: -3_001) == nil)
        },
        TestCase(name: "spectrum reports Hann equivalent noise bandwidth") {
            let analyzer = SpectrumAnalyzer(fftSize: 1_024)
            let slice = analyzer.process(toneIQ(
                sampleRate: 48_000,
                count: 1_024,
                frequency: 5_000,
                amplitude: 0.5
            ))
            let windowSum = (0..<1_024).reduce(0.0) { sum, index in
                sum + 0.5 - 0.5 * cos(2 * Double.pi * Double(index) / 1_023)
            }
            let expected = 48_000 * hannSumSquared(fftSize: 1_024) / (windowSum * windowSum)
            try expectNear(slice.resolutionBandwidthHz, expected, tolerance: 1e-4)
            try expectNear(slice.resolutionBandwidthHz, 70.381, tolerance: 0.02)
        },
        TestCase(name: "retunes and sample rate changes discard the previous spectrum") {
            let analyzer = SpectrumAnalyzer(fftSize: 1_024)
            let tone = toneIQ(sampleRate: 48_000, count: 1_024, frequency: 6_000, amplitude: 0.5)
            try expectNear(Double(analyzer.process(tone).peakDBFS), -6.02, tolerance: 0.1)
            for (hz, rate) in [(101e6, 48_000.0), (100e6, 96_000.0)] {
                _ = analyzer.process(tone)
                let quiet = IQBuffer(samples: Array(repeating: 0, count: 2_048), sampleRate: rate, centerFrequency: hz)
                try expectEqual(analyzer.process(quiet).peakDBFS, -200)
            }
        },
        TestCase(name: "spectrum averages power across buffers") {
            let firstAnalyzer = SpectrumAnalyzer(fftSize: 1_024)
            let averagedAnalyzer = SpectrumAnalyzer(fftSize: 1_024)
            let silence = toneIQ(sampleRate: 48_000, count: 1_024, frequency: 0, amplitude: 0)
            let tone = toneIQ(sampleRate: 48_000, count: 1_024, frequency: 5_000, amplitude: 0.5)
            _ = firstAnalyzer.process(silence)
            _ = averagedAnalyzer.process(silence)
            let first = firstAnalyzer.process(tone)
            var averaged = first
            for _ in 0..<64 {
                averaged = averagedAnalyzer.process(tone)
            }
            try expect(averaged.peakDBFS > first.peakDBFS + 4)
        },
        TestCase(name: "spectrum rejects DC and places noise at the expected floor") {
            let analyzer = SpectrumAnalyzer(fftSize: 4_096)
            let dcAndTone = toneIQ(
                sampleRate: 48_000,
                count: 4_096,
                frequency: 48_000 * 427 / 4_096,
                amplitude: 0.2,
                dc: 0.7
            )
            var toneSlice = analyzer.process(dcAndTone)
            for _ in 0..<64 {
                toneSlice = analyzer.process(dcAndTone)
            }
            try expect(toneSlice.binsDBFS[2_048] < -100, "DC leakage should be negligible")
            try expectNear(Double(toneSlice.peakDBFS), 10 * log10(0.04), tolerance: 0.15)

            let noise = noiseIQ(sampleRate: 48_000, count: 4_096, scale: 0.035)
            var noiseSlice = analyzer.process(noise)
            for _ in 0..<8 {
                noiseSlice = analyzer.process(noise)
            }
            let realVariance = 0.035 * 0.035 / 12
            let windowSum = (0..<4_096).reduce(0.0) { sum, index in
                sum + 0.5 - 0.5 * cos(2 * Double.pi * Double(index) / 4_095)
            }
            let expectedFloor = 10 * log10(
                realVariance * hannSumSquared(fftSize: 4_096) / (windowSum * windowSum)
            )
            try expectNear(Double(noiseSlice.noiseFloorDBFS), expectedFloor, tolerance: 2.5)
        },
        TestCase(name: "spectrum safely clamps FFT sizes and rejects invalid buffers") {
            try expectEqual(SpectrumAnalyzer(fftSize: 1).fftSize, 64)
            try expectEqual(SpectrumAnalyzer(fftSize: 1_000).fftSize, 512)
            try expectEqual(SpectrumAnalyzer(fftSize: 40_000).fftSize, 32_768)
            let analyzer = SpectrumAnalyzer(fftSize: 64)
            let valid = toneIQ(sampleRate: 48_000, count: 64, frequency: 1_000, amplitude: 0.5)
            try expectEqual(analyzer.process(valid).binsDBFS.count, 64)
            let empty = analyzer.process(IQBuffer(samples: [], sampleRate: 48_000, centerFrequency: 0))
            try expect(empty.binsDBFS.isEmpty)
            let invalid = analyzer.process(IQBuffer(
                samples: valid.samples,
                sampleRate: .nan,
                centerFrequency: 0
            ))
            try expect(invalid.binsDBFS.isEmpty)
            try expectEqual(invalid.sampleRate, 0)
            let nonfiniteSamples = IQBuffer(
                samples: [Float](repeating: .nan, count: 128),
                sampleRate: 48_000,
                centerFrequency: 0
            )
            try expect(analyzer.process(nonfiniteSamples).binsDBFS.allSatisfy { !$0.isFinite })
        },
        TestCase(name: "FM recovers a tone at 48 kHz") {
            let demodulator = Demodulator()
            let audio = demodulator.process(
                fmIQ(sampleRate: 192_000, count: 38_400, toneHz: 500, deviationHz: 1_000),
                mode: .fm,
                squelchDBFS: -85
            )
            guard let audio else { throw TestFailure("FM returned no audio") }
            try expectEqual(audio.sampleRate, 48_000)
            let captured = Array(audio.samples.dropFirst(4_096).prefix(1_920))
            try expectNear(toneAmplitude(captured, frequency: 500, sampleRate: 48_000), 0.2, tolerance: 0.03)
            try expect(toneAmplitude(captured, frequency: 1_000, sampleRate: 48_000) < 0.02)
        },
        TestCase(name: "AM recovers the envelope without the carrier") {
            let audio = Demodulator().process(
                amIQ(sampleRate: 192_000, count: 38_400, toneHz: 500),
                mode: .am,
                squelchDBFS: -85
            )
            guard let audio else { throw TestFailure("AM returned no audio") }
            let captured = Array(audio.samples.dropFirst(4_096).prefix(1_920))
            try expectNear(toneAmplitude(captured, frequency: 500, sampleRate: 48_000), 0.4, tolerance: 0.05)
            try expect(abs(captured.reduce(0.0) { $0 + Double($1) } / Double(captured.count)) < 0.02)
        },
        TestCase(name: "SSB selects USB and LSB and rejects the image") {
            let usbAudio = Demodulator().process(
                toneIQ(sampleRate: 192_000, count: 38_400, frequency: 500, amplitude: 0.5),
                mode: .usb,
                squelchDBFS: -85
            )
            let lsbAudio = Demodulator().process(
                toneIQ(sampleRate: 192_000, count: 38_400, frequency: -500, amplitude: 0.5),
                mode: .lsb,
                squelchDBFS: -85
            )
            let usbImage = Demodulator().process(
                toneIQ(sampleRate: 192_000, count: 38_400, frequency: -500, amplitude: 0.5),
                mode: .usb,
                squelchDBFS: -85
            )
            guard let usbAudio, let lsbAudio, let usbImage else {
                throw TestFailure("SSB returned no audio")
            }
            let usb = Array(usbAudio.samples.dropFirst(4_096).prefix(1_920))
            let lsb = Array(lsbAudio.samples.dropFirst(4_096).prefix(1_920))
            let image = Array(usbImage.samples.dropFirst(4_096).prefix(1_920))
            try expectNear(toneAmplitude(usb, frequency: 500, sampleRate: 48_000), 0.5, tolerance: 0.08, "USB desired tone")
            try expectNear(toneAmplitude(lsb, frequency: 500, sampleRate: 48_000), 0.5, tolerance: 0.08, "LSB desired tone")
            let imageAmplitude = toneAmplitude(image, frequency: 500, sampleRate: 48_000)
            try expect(imageAmplitude < 0.01, "USB image rejection: \(imageAmplitude)")
        },
        TestCase(name: "CW recovers a tone in its audio band") {
            let audio = Demodulator().process(
                toneIQ(sampleRate: 192_000, count: 38_400, frequency: 700, amplitude: 0.5),
                mode: .cw,
                squelchDBFS: -85
            )
            guard let audio else { throw TestFailure("CW returned no audio") }
            let captured = Array(audio.samples.dropFirst(4_096).prefix(1_920))
            try expectNear(toneAmplitude(captured, frequency: 700, sampleRate: 48_000), 0.5, tolerance: 0.08)
            try expectEqual(audio.sampleRate, 48_000)
        },
        TestCase(name: "WFM recovers a de-emphasized tone at 48 kHz") {
            let audio = Demodulator().process(
                fmIQ(sampleRate: 192_000, count: 38_400, toneHz: 500, deviationHz: 1_500),
                mode: .wfm,
                squelchDBFS: -85
            )
            guard let audio else { throw TestFailure("WFM returned no audio") }
            try expectEqual(audio.channelLayout, .stereo)
            let left = stride(from: 0, to: audio.samples.count, by: 2).map { audio.samples[$0] }
            let captured = Array(left.dropFirst(2_048).prefix(1_920))
            try expectNear(toneAmplitude(captured, frequency: 500, sampleRate: 48_000), 0.02, tolerance: 0.004)
            try expectEqual(audio.sampleRate, 48_000)
        },
        TestCase(name: "demodulator accepts 30.72 MS/s Pluto input") {
            let audio = Demodulator().process(
                fmIQ(sampleRate: 30_720_000, count: 307_200, toneHz: 500, deviationHz: 1_000, dc: 0.2),
                mode: .fm,
                squelchDBFS: -85
            )
            guard let audio else { throw TestFailure("High-rate FM returned no audio") }
            try expectEqual(audio.sampleRate, 48_000)
            try expect(audio.samples.count >= 448)
            let captured = Array(audio.samples.dropFirst(256).prefix(192))
            try expectNear(toneAmplitude(captured, frequency: 500, sampleRate: 48_000), 0.2, tolerance: 0.04)
        },
        TestCase(name: "demodulator squelches weak carriers and raw returns no audio") {
            let demodulator = Demodulator()
            let strong = amIQ(sampleRate: 192_000, count: 38_400, toneHz: 500)
            let weak = toneIQ(sampleRate: 192_000, count: 38_400, frequency: 0, amplitude: 0.01)
            let strongAudio = demodulator.process(strong, mode: .am, squelchDBFS: -30)
            try expect(strongAudio != nil)
            try expect(demodulator.process(weak, mode: .am, squelchDBFS: -30) == nil)
            try expect(demodulator.process(weak, mode: .am, squelchDBFS: -120) != nil)
            try expect(demodulator.process(strong, mode: .raw, squelchDBFS: -120) == nil)
            try expect(demodulator.process(
                IQBuffer(samples: [1, 2, 3], sampleRate: 48_000, centerFrequency: 0),
                mode: .fm,
                squelchDBFS: -120
            ) == nil)
            try expect(demodulator.process(
                IQBuffer(samples: [1, 2], sampleRate: 0, centerFrequency: 0),
                mode: .fm,
                squelchDBFS: -120
            ) == nil)
        },
        TestCase(name: "demodulator preserves channel and output FIR impulse delay across blocks") {
            // The 129-tap audio FIR contributes 32 output frames. The channel
            // filter contributes another 16, 8 or 4 frames at these input rates.
            for (rate, delay) in [(96_000, 48), (192_000, 40), (3_200_000, 36)] {
                let count = rate / 10
                var samples = [Float](repeating: 0, count: count * 2)
                samples[count] = 1
                let input = IQBuffer(samples: samples, sampleRate: Double(rate), centerFrequency: 100e6)
                guard let audio = Demodulator().process(input, mode: .dsb, squelchDBFS: -200),
                      let peak = audio.samples.indices.max(by: { abs(audio.samples[$0]) < abs(audio.samples[$1]) })
                else { throw TestFailure("Missing DSB impulse at \(rate) S/s") }
                try expectEqual(audio.frameCount, 4_800)
                try expectEqual(peak, 2_400 + delay)
                try expect(audio.samples[peak] > 0)
            }
        },
        TestCase(name: "demodulator preserves offset FIRs across tiny and large fractional-rate blocks") {
            for (mode, hz) in [(DemodulationMode.usb, 1_000.0), (.lsb, -1_000.0), (.cw, 700.0)] {
                let lengths = [1_003, 1, 11, 33, 65_537, 3_977, 127]
                let input = toneIQ(sampleRate: 225_001, count: lengths.reduce(0, +), frequency: hz, amplitude: 0.4)
                guard let whole = Demodulator().process(input, mode: mode, squelchDBFS: -110) else {
                    throw TestFailure("Missing \(mode) tone")
                }
                let split = Demodulator()
                var samples: [Float] = []
                var start = 0
                for length in lengths {
                    let end = start + length
                    let chunk = IQBuffer(samples: Array(input.samples[(start * 2)..<(end * 2)]),
                                         sampleRate: input.sampleRate, centerFrequency: input.centerFrequency)
                    if let audio = split.process(chunk, mode: mode, squelchDBFS: -110) {
                        samples.append(contentsOf: audio.samples)
                    }
                    start = end
                }
                try expectEqual(samples.count, whole.samples.count)
                try expect(samples.contains { abs($0) > 0.1 })
                try expect(zip(samples, whole.samples).allSatisfy { abs($0 - $1) < 1e-6 })
            }
        },
        TestCase(name: "demodulator state is identical across split buffers") {
            let input = fmIQ(sampleRate: 2_048_000, count: 65_536, toneHz: 500, deviationHz: 1_000)
            let whole = Demodulator().process(input, mode: .fm, squelchDBFS: -85)
            let splitDemodulator = Demodulator()
            var splitSamples: [Float] = []
            var start = 0
            for length in [1_003, 7_777, 20_001, 36_755] {
                let end = min(start + length, input.count)
                let chunk = IQBuffer(
                    samples: Array(input.samples[(start * 2)..<(end * 2)]),
                    sampleRate: input.sampleRate,
                    centerFrequency: input.centerFrequency
                )
                if let audio = splitDemodulator.process(chunk, mode: .fm, squelchDBFS: -85) {
                    splitSamples.append(contentsOf: audio.samples)
                }
                start = end
            }
            guard let whole else { throw TestFailure("Whole FM buffer returned no audio") }
            try expectEqual(splitSamples.count, whole.samples.count)
            var maximumError = 0.0
            for (split, reference) in zip(splitSamples, whole.samples) {
                maximumError = max(maximumError, abs(Double(split - reference)))
            }
            try expect(maximumError < 1e-6, "Split output error: \(maximumError)")
            try expectEqual(whole.sampleRate, 48_000)
        },
    ]
}
