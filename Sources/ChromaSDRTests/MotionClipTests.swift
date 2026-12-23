import ChromaSDRCore
import ChromaSDRFeatures
import CryptoKit
import Foundation

private let motionTestCenterHz = 100_000_000.0
private let motionTestRateHz = 1_000.0
private let motionTestRBWHz = 10.0

private func motionTestConfiguration(
    thresholdDB: Double = 6,
    hysteresisDB: Double = 2,
    attackFrameCount: Int = 1,
    hangFrameCount: Int = 0,
    cooldownFrameCount: Int = 0,
    noiseFloorAdaptation: Double = 0.001,
    noiseFloorMultiplier: Double = 1,
    initialNoiseFloorDB: Double = 0
) -> SpectrumMotionConfiguration {
    SpectrumMotionConfiguration(
        thresholdDB: thresholdDB,
        hysteresisDB: hysteresisDB,
        attackFrameCount: attackFrameCount,
        hangFrameCount: hangFrameCount,
        cooldownFrameCount: cooldownFrameCount,
        noiseFloorAdaptation: noiseFloorAdaptation,
        noiseFloorMultiplier: noiseFloorMultiplier,
        initialNoiseFloorDB: initialNoiseFloorDB
    )
}

private func motionTestSpectrum(
    _ bins: [Float],
    centerFrequencyHz: Double = motionTestCenterHz,
    sampleRateHz: Double = motionTestRateHz,
    resolutionBandwidthHz: Double = motionTestRBWHz
) -> SpectrumSlice {
    SpectrumSlice(
        binsDBFS: bins,
        centerFrequency: centerFrequencyHz,
        sampleRate: sampleRateHz,
        resolutionBandwidthHz: resolutionBandwidthHz
    )
}

private func motionTestFlatSpectrum(
    _ value: Float = -80,
    count: Int = 16,
    centerFrequencyHz: Double = motionTestCenterHz,
    sampleRateHz: Double = motionTestRateHz,
    resolutionBandwidthHz: Double = motionTestRBWHz
) -> SpectrumSlice {
    motionTestSpectrum(
        [Float](repeating: value, count: count),
        centerFrequencyHz: centerFrequencyHz,
        sampleRateHz: sampleRateHz,
        resolutionBandwidthHz: resolutionBandwidthHz
    )
}

private func motionTestChangedSpectrum(
    high: Bool,
    centerFrequencyHz: Double = motionTestCenterHz,
    sampleRateHz: Double = motionTestRateHz,
    resolutionBandwidthHz: Double = motionTestRBWHz
) -> SpectrumSlice {
    var bins = [Float](repeating: -80, count: 16)
    bins[3] = high ? -68 : -80
    return motionTestSpectrum(
        bins,
        centerFrequencyHz: centerFrequencyHz,
        sampleRateHz: sampleRateHz,
        resolutionBandwidthHz: resolutionBandwidthHz
    )
}

private func motionTestIQ(
    firstSampleIndex: UInt64?,
    count: Int = 100,
    sampleRateHz: Double = motionTestRateHz,
    centerFrequencyHz: Double = motionTestCenterHz,
    discontinuity: Bool = false
) -> IQBuffer {
    let first = Int(firstSampleIndex ?? 0)
    var samples = [Float](repeating: 0, count: count * 2)
    for index in 0..<count {
        let value = Float((first + index) % 2_000)
        samples[index * 2] = value
        samples[index * 2 + 1] = -value
    }
    return IQBuffer(
        samples: samples,
        sampleRate: sampleRateHz,
        centerFrequency: centerFrequencyHz,
        firstSampleIndex: firstSampleIndex,
        discontinuity: discontinuity
    )
}

private func motionTestRecorderConfiguration(
    motion: SpectrumMotionConfiguration = motionTestConfiguration(),
    preRollSeconds: Double = 0.2,
    postRollSeconds: Double = 0.2,
    maximumDurationSeconds: Double = 2,
    maximumClipCount: Int = 4,
    maximumBufferedBytes: Int = 1_000_000,
    maximumBufferedBufferCount: Int = 100
) -> MotionClipRecorderConfiguration {
    MotionClipRecorderConfiguration(
        motion: motion,
        preRollSeconds: preRollSeconds,
        postRollSeconds: postRollSeconds,
        maximumDurationSeconds: maximumDurationSeconds,
        maximumClipCount: maximumClipCount,
        maximumBufferedBytes: maximumBufferedBytes,
        maximumBufferedBufferCount: maximumBufferedBufferCount
    )
}

private func motionTestFlattenedSamples(_ clip: MotionClipRecorder.Clip?) -> [Float] {
    clip?.buffers.flatMap(\.samples) ?? []
}

private func motionChunk(first: Int, count: Int, tone: Bool) -> IQBuffer {
    var samples = [Float](repeating: 0, count: count * 2)
    if tone {
        for index in 0..<count {
            let phase = 2 * Double.pi * Double(first + index) / 8
            samples[index * 2] = Float(0.5 * cos(phase))
            samples[index * 2 + 1] = Float(0.5 * sin(phase))
        }
    }
    return IQBuffer(samples: samples, sampleRate: motionTestRateHz, centerFrequency: motionTestCenterHz,
                    firstSampleIndex: UInt64(first))
}

public func motionClipTests() -> [TestCase] {
    [
        TestCase(name: "motion block spectrum peaks overlapping FFTs and averages once including an odd tail") {
            let size = 64
            let analyzer = SpectrumAnalyzer(fftSize: size)
            let reference = try SpectrumAnalyzer(fftSize: size, configuration: .init(averagingCount: 1))
            let samples = (0..<(173 * 2)).map { Float(sin(Double($0 * $0) * 0.001)) }
            func buffer(_ values: [Float]) -> IQBuffer {
                IQBuffer(samples: values, sampleRate: motionTestRateHz, centerFrequency: motionTestCenterHz)
            }
            var expected = [Float](repeating: -200, count: size)
            for offset in [0, 32, 64, 96, 109] {
                let window = buffer(Array(samples[(2 * offset)..<(2 * (offset + size))]))
                let bins = reference.process(window).binsDBFS
                for index in expected.indices { expected[index] = max(expected[index], bins[index]) }
            }
            guard let first = analyzer.processBlockPeak(buffer(samples)),
                  let next = analyzer.processBlockPeak(buffer([Float](repeating: 0, count: 346))) else {
                throw TestFailure("Missing complete FFT")
            }
            try expectEqual(first.peak.binsDBFS, expected)
            try expectEqual(first.interior.binsDBFS, expected)
            let overlap = buffer(Array(samples.suffix(size)) + [Float](repeating: 0, count: size))
            let tail = reference.process(overlap).binsDBFS
            for index in expected.indices {
                let power = 0.875 * pow(10, Double(expected[index]) / 10) + 0.125 * pow(10, Double(tail[index]) / 10)
                try expectNear(Double(next.peak.binsDBFS[index]), 10 * log10(power), tolerance: 0.0001)
                try expectNear(Double(next.interior.binsDBFS[index]),
                               Double(expected[index]) + 10 * log10(0.875), tolerance: 0.0001)
            }
        },
        TestCase(name: "motion detects a burst across tapered FFT edges with exact and uneven blocks") {
            let size = 2_048
            var noise = [Float](repeating: 0, count: 12 * size * 2)
            var seed: UInt64 = 0x73A182
            for index in noise.indices {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1
                noise[index] = Float(Int16(truncatingIfNeeded: seed >> 48)) / 3_276_800
            }
            var burst = noise
            let boundary = 8 * size
            for index in (boundary - 128)..<(boundary + 128) {
                let phase = 2 * Double.pi * Double(index) / 8
                burst[index * 2] += Float(0.25 * cos(phase))
                burst[index * 2 + 1] += Float(0.25 * sin(phase))
            }
            for step in [size / 2, size - 1, size, size + 1, size * 2] {
                for (samples, hasBurst) in [(noise, false), (burst, true)] {
                    let receiver = try ReceiverProcessor(fftSize: size, mode: .raw, squelchDBFS: -100)
                    try await receiver.configureMotionClip(enabled: true, thresholdDB: 6)
                    await receiver.setMotionClipArmed(true)
                    for first in stride(from: 0, to: samples.count / 2, by: step) {
                        let end = min(first + step, samples.count / 2)
                        let input = IQBuffer(samples: Array(samples[(first * 2)..<(end * 2)]),
                                             sampleRate: 2_048_000, centerFrequency: motionTestCenterHz,
                                             firstSampleIndex: UInt64(first))
                        let snapshot = try await receiver.process(input)
                        try expectEqual(snapshot.motionSnapshot?.error, nil)
                        if !hasBurst || end <= boundary - 128 {
                            try expectEqual(snapshot.motionSnapshot?.recorder?.phase, .idle)
                        } else if end >= boundary + size {
                            try expectEqual(snapshot.motionSnapshot?.recorder?.isRecording, true, "chunk \(step)")
                        }
                    }
                }
            }
        },
        TestCase(name: "motion boundary and interior changes advance attack once per block") {
            let analyzer = SpectrumAnalyzer(fftSize: 64)
            var recorder = try MotionClipRecorder(configuration: .init(motion: .init(attackFrameCount: 2)))
            let baseline = motionChunk(first: 0, count: 64, tone: false)
            _ = try recorder.ingest(baseline, corrected: baseline, analyzer: analyzer)
            let tone = motionChunk(first: 64, count: 64, tone: true)
            _ = try recorder.ingest(tone, corrected: tone, analyzer: analyzer)
            try expectEqual(recorder.snapshot.phase, .attack)
            try expect(!recorder.snapshot.isRecording)
        },
        TestCase(name: "motion receiver resets both spectra on DSP changes even above the motion FFT cap") {
            let receiver = try ReceiverProcessor(fftSize: 2_048, mode: .raw, squelchDBFS: -100)
            try await receiver.configureMotionClip(enabled: true, thresholdDB: 6)
            await receiver.setMotionClipArmed(true)
            var cursor = 0
            func input(_ count: Int, tone: Bool) -> IQBuffer {
                defer { cursor += count }
                return IQBuffer(samples: motionChunk(first: cursor, count: count, tone: tone).samples,
                                sampleRate: 2_048_000, centerFrequency: motionTestCenterHz,
                                firstSampleIndex: UInt64(cursor))
            }
            let controls: [(Int, SpectrumAnalyzerConfiguration, IQCorrectionConfiguration)] = [
                (4_096, .init(), .init()),
                (4_096, .init(window: .hamming), .init()),
                (4_096, .init(window: .hamming, averagingCount: 1), .init()),
                (4_096, .init(window: .hamming, averagingCount: 1), .init(swapIQ: true))
            ]
            for (index, settings) in controls.enumerated() {
                _ = try await receiver.process(input(2_048, tone: true))
                _ = try await receiver.process(input(1_023, tone: true))
                try await receiver.applyDSPConfiguration(
                    audioDSPConfiguration: .init(), iqCorrectionConfiguration: settings.2,
                    spectrumAnalyzerConfiguration: settings.1, fftSize: settings.0, generation: UInt64(index + 1)
                )
                for count in [1, 2_047, 2_048] {
                    let step = try await receiver.process(input(count, tone: false))
                    try expectEqual(step.motionSnapshot?.recorder?.streamResetCount, index + 1)
                    try expectEqual(step.motionSnapshot?.recorder?.phase, .idle)
                }
                let event = try await receiver.process(input(2_048, tone: true))
                try expectEqual(event.motionSnapshot?.recorder?.isRecording, true)
            }
        },
        TestCase(name: "motion variable block lengths keep a stationary carrier and noise idle") {
            let analyzer = SpectrumAnalyzer(fftSize: 2_048)
            var recorder = try MotionClipRecorder()
            var seed: UInt64 = 0x73A182
            var cursor = 0
            for _ in 0..<4 {
                for count in [1, 3, 17, 257, 1_001, 2_048, 4_093, 32_768, 16_383, 1, 39, 60] {
                    var samples = [Float](repeating: 0, count: 2 * count)
                    for index in samples.indices {
                        seed = seed &* 6_364_136_223_846_793_005 &+ 1
                        let noise = Float(Int16(truncatingIfNeeded: seed >> 48)) / 327_680
                        let phase = 2 * Double.pi * Double(cursor + index / 2) / 7.997
                        samples[index] = noise + 0.5 * Float(index.isMultiple(of: 2) ? cos(phase) : sin(phase))
                    }
                    let input = IQBuffer(samples: samples, sampleRate: 2_048_000, centerFrequency: motionTestCenterHz,
                                         firstSampleIndex: UInt64(cursor))
                    _ = try recorder.ingest(input, corrected: input, analyzer: analyzer)
                    try expectEqual(recorder.snapshot.phase, .idle)
                    cursor += count
                }
            }
            try expectEqual(recorder.snapshot.streamResetCount, 0)
            try expectEqual(recorder.snapshot.preRollSamples, 204_800)
        },
        TestCase(name: "motion short chunks retain raw I/Q through pre-roll, hang and exact post-roll") {
            let analyzer = SpectrumAnalyzer(fftSize: 128)
            var recorder = try MotionClipRecorder(configuration: .init(preRollSeconds: 0.1, postRollSeconds: 0.05))
            var input: [Float] = []
            func ingest(_ count: Int, tone: Bool = false) throws -> MotionClipRecorder.Clip? {
                let buffer = motionChunk(first: input.count / 2, count: count, tone: tone)
                input += buffer.samples
                return try recorder.ingest(buffer, corrected: buffer, analyzer: analyzer)
            }
            for count in [1, 3, 60, 32, 32] { _ = try ingest(count) }
            try expectEqual(recorder.snapshot.preRollSamples, 100)
            _ = try ingest(64, tone: true)
            try expectEqual(recorder.snapshot.phase, .active)
            for _ in 0..<63 { _ = try ingest(1) }
            try expectEqual(recorder.snapshot.phase, .active)
            try expectEqual(recorder.snapshot.activeSamples, 227)
            for _ in 0..<10 where recorder.snapshot.phase != .cooldown { _ = try ingest(64) }
            try expectEqual(recorder.snapshot.phase, .cooldown)
            let release = input.count / 2
            for _ in 0..<49 { _ = try ingest(1) }
            let clip = try ingest(3)
            try expectEqual(clip?.firstSampleIndex, 28)
            try expectEqual(clip?.endReason, .postRoll)
            try expectEqual(clip?.sampleCount, release - 28 + 50)
            try expectEqual(motionTestFlattenedSamples(clip), Array(input[56..<(2 * (release + 50))]))
        },
        TestCase(name: "motion pending FFT and averaging history clear on indexed sample gaps") {
            let analyzer = SpectrumAnalyzer(fftSize: 128)
            var recorder = try MotionClipRecorder()
            func ingest(_ first: Int, _ count: Int, tone: Bool) throws {
                let buffer = motionChunk(first: first, count: count, tone: tone)
                _ = try recorder.ingest(buffer, corrected: buffer, analyzer: analyzer)
            }
            try ingest(0, 256, tone: true)
            try ingest(256, 63, tone: true)
            try ingest(320, 64, tone: false)
            try ingest(384, 64, tone: false)
            try expectEqual(recorder.snapshot.preRollSamples, 100)
            try expectEqual(recorder.snapshot.streamResetCount, 1)
            try ingest(448, 64, tone: true)
            try expect(recorder.snapshot.isRecording)
        },
        TestCase(name: "motion detector ignores isolated FFT fades and follows a one-bin carrier shift") {
            for size in [64, 512, 2_048, 32_768] {
                var detector = try SpectrumMotionDetector()
                let center = size / 2
                var bins = [Float](repeating: -80, count: size)
                _ = try detector.process(motionTestSpectrum(bins))
                bins[center] = -150
                let fade = try detector.process(motionTestSpectrum(bins))
                try expect(!fade.didTrigger)
                bins[center] = -45
                let carrier = try detector.process(motionTestSpectrum(bins))
                try expect(carrier.didTrigger)
                try expectEqual(carrier.peakBinIndex, center)
                bins[center] = -80
                bins[center + 1] = -45
                let shifted = try detector.process(motionTestSpectrum(bins))
                try expect(shifted.scoreDB >= 6)
                try expect(shifted.peakBinIndex == center || shifted.peakBinIndex == center + 1)
            }
        },
        TestCase(name: "motion detector rejects stationary FFT noise and captures a narrow carrier") {
            var seed: UInt64 = 0x73A182
            func noise() -> Float {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1
                return Float(Int16(truncatingIfNeeded: seed >> 48)) / 327_680
            }
            for size in [64, 512, 2_048, 8_192] {
                let analyzer = SpectrumAnalyzer(fftSize: size)
                var detector = try SpectrumMotionDetector()
                for frame in 0...63 {
                    var samples = (0..<(size * 2)).map { _ in noise() }
                    if frame == 63 {
                        for index in 0..<size {
                            let angle = 2 * Double.pi * Double(index) / 8
                            samples[2 * index] += 0.5 * Float(cos(angle))
                            samples[2 * index + 1] += 0.5 * Float(sin(angle))
                        }
                    }
                    let buffer = IQBuffer(samples: samples, sampleRate: 2_048_000, centerFrequency: motionTestCenterHz)
                    let event = try detector.process(analyzer.process(buffer))
                    try expectEqual(event.didTrigger, frame == 63, "FFT \(size) frame \(frame)")
                }
            }
        },
        TestCase(name: "motion clip retrigger keeps the new event and its complete post-roll") {
            var recorder = try MotionClipRecorder(configuration: motionTestRecorderConfiguration())
            for frame in 0..<9 {
                let buffer = motionTestIQ(firstSampleIndex: UInt64(frame * 100))
                let spectrum = motionTestChangedSpectrum(high: frame == 1 || frame == 4)
                let clip = try recorder.ingest(buffer, spectrum: spectrum)
                if frame < 8 {
                    try expect(clip == nil)
                } else {
                    try expectEqual(clip?.endReason, .postRoll)
                    try expectEqual(clip?.sampleCount, 900)
                    try expectEqual(motionTestFlattenedSamples(clip), motionTestIQ(firstSampleIndex: 0, count: 900).samples)
                }
            }
        },
        TestCase(name: "motion clip rejects a pre-roll byte count exceeding Int without overflow") {
            let limit = Double(Int.max / 8)
            var recorder = try MotionClipRecorder(configuration: motionTestRecorderConfiguration(
                preRollSeconds: limit, maximumDurationSeconds: limit + 1_024, maximumBufferedBytes: .max
            ))
            do {
                _ = try recorder.ingest(
                    motionTestIQ(firstSampleIndex: 0, sampleRateHz: 1),
                    spectrum: motionTestFlatSpectrum(sampleRateHz: 1)
                )
                throw TestFailure("Accepted unrepresentable I/Q byte count")
            } catch SDRError.invalidConfiguration { }
        },
        TestCase(name: "motion detector ignores stationary frames and uniform dB offsets") {
            var detector = try SpectrumMotionDetector(configuration: motionTestConfiguration(
                noiseFloorAdaptation: 0.1,
                noiseFloorMultiplier: 2,
                initialNoiseFloorDB: 1
            ))
            let baseline = motionTestFlatSpectrum(-80)
            _ = try detector.process(
                magnitudesDBFS: baseline.binsDBFS,
                centerFrequencyHz: baseline.centerFrequency,
                sampleRateHz: baseline.sampleRate,
                resolutionBandwidthHz: baseline.resolutionBandwidthHz
            )
            let stationary = try detector.process(baseline)
            try expectEqual(stationary.scoreDB, 0)
            try expect(!stationary.didTrigger)
            let offset = try detector.process(motionTestFlatSpectrum(-60))
            try expectEqual(offset.scoreDB, 0)
            try expect(!offset.didTrigger)
        },
        TestCase(name: "motion detector adapts to bounded noise and scores sparse motion") {
            var detector = try SpectrumMotionDetector(configuration: motionTestConfiguration(
                thresholdDB: 6,
                noiseFloorAdaptation: 0.1,
                noiseFloorMultiplier: 2,
                initialNoiseFloorDB: 1
            ))
            var bins = [Float](repeating: -80, count: 16)
            _ = try detector.process(motionTestSpectrum(bins))
            for frame in 0..<24 {
                for index in 0..<8 {
                    bins[index] = -80 + Float(((frame + index) % 3) - 1)
                }
                let detection = try detector.process(motionTestSpectrum(bins))
                try expect(!detection.didTrigger, "Bounded noise triggered on frame \(frame)")
                try expect(detection.scoreDB < 6)
            }
            bins[11] = -60
            let motion = try detector.process(motionTestSpectrum(bins))
            try expect(motion.didTrigger)
            try expect(motion.scoreDB > 6)
            try expectEqual(motion.peakBinIndex, 11)
        },
        TestCase(name: "motion scores are deterministic and invariant to uniform offsets") {
            func detections(offsetDB: Float) throws -> [MotionDetection] {
                var detector = try SpectrumMotionDetector(configuration: motionTestConfiguration())
                var frames: [[Float]] = [
                    [Float](repeating: -80, count: 16),
                    [Float](repeating: -79, count: 16),
                    [Float](repeating: -81, count: 16)
                ]
                var motion = [Float](repeating: -80, count: 16)
                motion[5] = -66
                frames.append(motion)
                frames.append([Float](repeating: -80, count: 16))
                return try frames.map { frame in
                    try detector.process(motionTestSpectrum(frame.map { $0 + offsetDB }))
                }
            }
            let baseline = try detections(offsetDB: 0)
            let offset = try detections(offsetDB: 30)
            try expectEqual(baseline, offset)
            try expectEqual(baseline, try detections(offsetDB: 0))
        },
        TestCase(name: "motion detector honors exact threshold and hysteresis edges") {
            var detector = try SpectrumMotionDetector(configuration: motionTestConfiguration(
                thresholdDB: 5.625,
                hysteresisDB: 1.875,
                noiseFloorAdaptation: 1,
                noiseFloorMultiplier: 1,
                initialNoiseFloorDB: 0
            ))
            var bins = [Float](repeating: -80, count: 16)
            _ = try detector.process(motionTestSpectrum(bins))
            bins[0] = -74
            let edge = try detector.process(motionTestSpectrum(bins))
            try expectEqual(edge.scoreDB, 5.625)
            try expect(edge.didTrigger)
            bins[0] = -84
            let releaseEdge = try detector.process(motionTestSpectrum(bins))
            try expectEqual(releaseEdge.scoreDB, 3.75)
            try expect(!releaseEdge.didStop, "Hysteresis released at its exact boundary")
            bins[0] = -97
            let belowRelease = try detector.process(motionTestSpectrum(bins))
            try expectEqual(belowRelease.scoreDB, 2.8125)
            try expect(belowRelease.didStop)
        },
        TestCase(name: "motion detector attack hang and cooldown are consecutive frame states") {
            var detector = try SpectrumMotionDetector(configuration: motionTestConfiguration(
                attackFrameCount: 2,
                hangFrameCount: 2,
                cooldownFrameCount: 2
            ))
            let flat = motionTestFlatSpectrum()
            let high = motionTestChangedSpectrum(high: true)
            _ = try detector.process(flat)
            let attack = try detector.process(high)
            try expectEqual(attack.phase, .attack)
            try expect(!attack.didTrigger)
            let trigger = try detector.process(flat)
            try expectEqual(trigger.phase, .active)
            try expect(trigger.didTrigger)
            let hang = try detector.process(flat)
            try expectEqual(hang.phase, .hang)
            try expect(!hang.didStop)
            let stop = try detector.process(flat)
            try expectEqual(stop.phase, .cooldown)
            try expect(stop.didStop)
            let cooldownOne = try detector.process(high)
            try expectEqual(cooldownOne.phase, .cooldown)
            try expect(!cooldownOne.didTrigger)
            let cooldownTwo = try detector.process(flat)
            try expectEqual(cooldownTwo.phase, .attack)
            let retrigger = try detector.process(high)
            try expect(retrigger.didTrigger)
        },
        TestCase(name: "motion detector validates input and resets on every grid change") {
            var detector = try SpectrumMotionDetector(configuration: motionTestConfiguration())
            let flat = motionTestFlatSpectrum(count: 8)
            _ = try detector.process(flat)
            var motion = [Float](repeating: -80, count: 8)
            motion[2] = -68
            let initialMotion = try detector.process(motionTestSpectrum(motion))
            try expect(initialMotion.didTrigger)

            let retuned = try detector.process(motionTestSpectrum(motion, centerFrequencyHz: 101_000_000))
            try expect(retuned.gridChanged)
            try expect(!retuned.didTrigger)
            try expectEqual(retuned.scoreDB, 0)
            let rerated = try detector.process(motionTestSpectrum(
                motion,
                centerFrequencyHz: 101_000_000,
                sampleRateHz: 2_000
            ))
            try expect(rerated.gridChanged)
            let rebinned = try detector.process(motionTestSpectrum(
                [Float](repeating: -80, count: 16),
                centerFrequencyHz: 101_000_000,
                sampleRateHz: 2_000
            ))
            try expect(rebinned.gridChanged)
            let rebw = try detector.process(motionTestFlatSpectrum(
                count: 16,
                centerFrequencyHz: 101_000_000,
                sampleRateHz: 2_000,
                resolutionBandwidthHz: 20
            ))
            try expect(rebw.gridChanged)

            var invalid = [Float](repeating: -80, count: 16)
            invalid[0] = .nan
            do {
                _ = try detector.process(motionTestSpectrum(
                    invalid,
                    centerFrequencyHz: 101_000_000,
                    sampleRateHz: 2_000,
                    resolutionBandwidthHz: 20
                ))
                throw TestFailure("Accepted a non-finite spectrum bin")
            } catch is TestFailure {
                throw TestFailure("Accepted a non-finite spectrum bin")
            } catch { }
        },
        TestCase(name: "motion clip retains exact pre-roll and post-roll around a trigger") {
            let configuration = motionTestRecorderConfiguration()
            var recorder = try MotionClipRecorder(configuration: configuration)
            let flat = motionTestFlatSpectrum()
            let high = motionTestChangedSpectrum(high: true)
            var clip: MotionClipRecorder.Clip?
            for index in 0..<7 {
                let spectrum = index == 2 ? high : flat
                clip = try recorder.ingest(motionTestIQ(firstSampleIndex: UInt64(index * 100)), spectrum: spectrum)
            }
            guard let clip else { throw TestFailure("Motion clip did not complete") }
            try expectEqual(clip.endReason, .postRoll)
            try expectEqual(clip.sampleCount, 700)
            try expectEqual(clip.firstSampleIndex, 0)
            try expectEqual(clip.lastSampleIndex, 699)
            try expectEqual(clip.buffers.compactMap(\.firstSampleIndex), [0, 100, 200, 300, 400, 500, 600])
            try expectNear(clip.durationSeconds, 0.7, tolerance: 1e-12)
            try expect(clip.triggerScoreDB >= 6)
            try expectEqual(recorder.completedClipCount, 1)
            try expect(!recorder.isExhausted)
        },
        TestCase(name: "motion clip output is invariant across uneven IQ buffer splits") {
            func run(chunkCounts: [Int], spectra: [SpectrumSlice]) throws -> MotionClipRecorder.Clip {
                var recorder = try MotionClipRecorder(configuration: motionTestRecorderConfiguration())
                var first: UInt64 = 0
                var result: MotionClipRecorder.Clip?
                for (index, count) in chunkCounts.enumerated() {
                    result = try recorder.ingest(motionTestIQ(firstSampleIndex: first, count: count), spectrum: spectra[index])
                    first += UInt64(count)
                }
                guard let result else { throw TestFailure("Split input did not produce a clip") }
                return result
            }

            let flat = motionTestFlatSpectrum()
            let high = motionTestChangedSpectrum(high: true)
            let coarse = try run(
                chunkCounts: [120, 120, 100, 100, 100, 100, 100],
                spectra: [flat, flat, high, flat, flat, flat, flat]
            )
            let fine = try run(
                chunkCounts: [60, 60, 60, 60, 100, 100, 100, 100, 100],
                spectra: [flat, flat, flat, flat, high, flat, flat, flat, flat]
            )
            try expectEqual(coarse.firstSampleIndex, 40)
            try expectEqual(fine.firstSampleIndex, coarse.firstSampleIndex)
            try expectEqual(fine.sampleCount, coarse.sampleCount)
            try expectEqual(fine.lastSampleIndex, coarse.lastSampleIndex)
            try expectEqual(fine.endReason, coarse.endReason)
            try expectEqual(motionTestFlattenedSamples(fine), motionTestFlattenedSamples(coarse))
        },
        TestCase(name: "motion clip discards active audio on gaps and discontinuity resets") {
            var recorder = try MotionClipRecorder(configuration: motionTestRecorderConfiguration())
            let flat = motionTestFlatSpectrum()
            let high = motionTestChangedSpectrum(high: true)
            _ = try recorder.ingest(motionTestIQ(firstSampleIndex: 0), spectrum: flat)
            _ = try recorder.ingest(motionTestIQ(firstSampleIndex: 100), spectrum: high)
            try expect(recorder.snapshot.isRecording)
            let gapClip = try recorder.ingest(motionTestIQ(firstSampleIndex: 301), spectrum: flat)
            try expect(gapClip == nil)
            try expect(!recorder.snapshot.isRecording)
            try expectEqual(recorder.snapshot.streamResetCount, 1)
            try expectEqual(recorder.snapshot.preRollSamples, 100)

            _ = try recorder.ingest(motionTestIQ(firstSampleIndex: 401), spectrum: high)
            _ = try recorder.ingest(motionTestIQ(firstSampleIndex: 501), spectrum: flat)
            _ = try recorder.ingest(motionTestIQ(firstSampleIndex: 601), spectrum: flat)
            _ = try recorder.ingest(motionTestIQ(firstSampleIndex: 701), spectrum: flat)
            guard let clip = try recorder.ingest(motionTestIQ(firstSampleIndex: 801), spectrum: flat) else {
                throw TestFailure("Clip after gap did not complete")
            }
            try expectEqual(clip.firstSampleIndex, 301)
            try expectEqual(clip.sampleCount, 600)

            _ = try recorder.ingest(motionTestIQ(firstSampleIndex: 901), spectrum: flat)
            _ = try recorder.ingest(motionTestIQ(firstSampleIndex: 1_001), spectrum: high)
            let discontinuous = try recorder.ingest(
                motionTestIQ(firstSampleIndex: 1_101, discontinuity: true),
                spectrum: flat
            )
            try expect(discontinuous == nil)
            try expect(!recorder.snapshot.isRecording)
            try expectEqual(recorder.snapshot.streamResetCount, 2)
        },
        TestCase(name: "motion clip resets active audio on tune rate and resolution changes") {
            let flat = motionTestFlatSpectrum()
            let high = motionTestChangedSpectrum(high: true)

            var tuned = try MotionClipRecorder(configuration: motionTestRecorderConfiguration())
            _ = try tuned.ingest(motionTestIQ(firstSampleIndex: 0), spectrum: flat)
            _ = try tuned.ingest(motionTestIQ(firstSampleIndex: 100), spectrum: high)
            let retuned = try tuned.ingest(
                motionTestIQ(firstSampleIndex: 200, centerFrequencyHz: 101_000_000),
                spectrum: motionTestFlatSpectrum(centerFrequencyHz: 101_000_000)
            )
            try expect(retuned == nil)
            try expect(!tuned.snapshot.isRecording)
            try expectEqual(tuned.snapshot.streamResetCount, 1)

            var rerated = try MotionClipRecorder(configuration: motionTestRecorderConfiguration())
            _ = try rerated.ingest(motionTestIQ(firstSampleIndex: 0), spectrum: flat)
            _ = try rerated.ingest(motionTestIQ(firstSampleIndex: 100), spectrum: high)
            let rateChanged = try rerated.ingest(
                motionTestIQ(firstSampleIndex: 200, sampleRateHz: 2_000),
                spectrum: motionTestFlatSpectrum(sampleRateHz: 2_000)
            )
            try expect(rateChanged == nil)
            try expect(!rerated.snapshot.isRecording)
            try expectEqual(rerated.snapshot.streamResetCount, 1)

            var rebw = try MotionClipRecorder(configuration: motionTestRecorderConfiguration())
            _ = try rebw.ingest(motionTestIQ(firstSampleIndex: 0), spectrum: flat)
            _ = try rebw.ingest(motionTestIQ(firstSampleIndex: 100), spectrum: high)
            let resolutionChanged = try rebw.ingest(
                motionTestIQ(firstSampleIndex: 200),
                spectrum: motionTestFlatSpectrum(resolutionBandwidthHz: 20)
            )
            try expect(resolutionChanged == nil)
            try expect(!rebw.snapshot.isRecording)
            try expectEqual(rebw.snapshot.streamResetCount, 1)
        },
        TestCase(name: "motion clip maximum duration truncates at an exact sample boundary") {
            let configuration = motionTestRecorderConfiguration(
                preRollSeconds: 0.1,
                postRollSeconds: 1,
                maximumDurationSeconds: 0.45
            )
            var recorder = try MotionClipRecorder(configuration: configuration)
            let flat = motionTestFlatSpectrum()
            let high = motionTestChangedSpectrum(high: true)
            _ = try recorder.ingest(motionTestIQ(firstSampleIndex: 0), spectrum: flat)
            _ = try recorder.ingest(motionTestIQ(firstSampleIndex: 100), spectrum: high)
            _ = try recorder.ingest(motionTestIQ(firstSampleIndex: 200), spectrum: flat)
            _ = try recorder.ingest(motionTestIQ(firstSampleIndex: 300), spectrum: high)
            guard let clip = try recorder.ingest(motionTestIQ(firstSampleIndex: 400), spectrum: flat) else {
                throw TestFailure("Duration bound did not emit a clip")
            }
            try expectEqual(clip.endReason, .durationLimit)
            try expectEqual(clip.sampleCount, 450)
            try expectEqual(clip.lastSampleIndex, 449)
            try expectEqual(clip.byteCount, 3_600)
        },
        TestCase(name: "motion clip memory and buffer-count bounds are enforced") {
            let memoryConfiguration = motionTestRecorderConfiguration(
                preRollSeconds: 0,
                postRollSeconds: 1,
                maximumBufferedBytes: 2_000
            )
            var memoryRecorder = try MotionClipRecorder(configuration: memoryConfiguration)
            let high = motionTestChangedSpectrum(high: true)
            let flat = motionTestFlatSpectrum()
            _ = try memoryRecorder.ingest(motionTestIQ(firstSampleIndex: 0), spectrum: flat)
            _ = try memoryRecorder.ingest(motionTestIQ(firstSampleIndex: 100), spectrum: high)
            _ = try memoryRecorder.ingest(motionTestIQ(firstSampleIndex: 200), spectrum: flat)
            guard let memoryClip = try memoryRecorder.ingest(motionTestIQ(firstSampleIndex: 300), spectrum: high) else {
                throw TestFailure("Memory bound did not emit a clip")
            }
            try expectEqual(memoryClip.endReason, .memoryLimit)
            try expectEqual(memoryClip.sampleCount, 250)
            try expect(memoryClip.byteCount <= memoryConfiguration.maximumBufferedBytes)

            let bufferConfiguration = motionTestRecorderConfiguration(
                preRollSeconds: 0,
                postRollSeconds: 0.2,
                maximumBufferedBufferCount: 3
            )
            var bufferRecorder = try MotionClipRecorder(configuration: bufferConfiguration)
            _ = try bufferRecorder.ingest(motionTestIQ(firstSampleIndex: 0), spectrum: flat)
            _ = try bufferRecorder.ingest(motionTestIQ(firstSampleIndex: 100), spectrum: high)
            _ = try bufferRecorder.ingest(motionTestIQ(firstSampleIndex: 200), spectrum: flat)
            _ = try bufferRecorder.ingest(motionTestIQ(firstSampleIndex: 300), spectrum: high)
            guard let bufferClip = try bufferRecorder.ingest(motionTestIQ(firstSampleIndex: 400), spectrum: flat) else {
                throw TestFailure("Buffer-count bound did not emit a clip")
            }
            try expectEqual(bufferClip.endReason, .bufferLimit)
            try expectEqual(bufferClip.buffers.count, 3)
        },
        TestCase(name: "motion clip count exhaustion stops recording until explicit reset") {
            var recorder = try MotionClipRecorder(configuration: motionTestRecorderConfiguration(
                preRollSeconds: 0,
                postRollSeconds: 0.1,
                maximumClipCount: 2
            ))
            var emitted = 0
            for index in 0..<30 {
                let spectrum = index % 5 == 1 ? motionTestChangedSpectrum(high: true) : motionTestFlatSpectrum()
                if try recorder.ingest(motionTestIQ(firstSampleIndex: UInt64(index * 100)), spectrum: spectrum) != nil {
                    emitted += 1
                }
            }
            try expectEqual(emitted, 2)
            try expectEqual(recorder.completedClipCount, 2)
            try expect(recorder.isExhausted)
            let afterExhaustion = try recorder.ingest(motionTestIQ(firstSampleIndex: 3_000), spectrum: motionTestChangedSpectrum(high: true))
            try expect(afterExhaustion == nil)
            recorder.reset()
            try expectEqual(recorder.completedClipCount, 0)
            try expect(!recorder.isExhausted)
            try expectEqual(recorder.snapshot.bufferedBytes, 0)
        },
        TestCase(name: "motion recorder rejects invalid settings and mismatched input atomically") {
            let invalidMotion = [
                SpectrumMotionConfiguration(thresholdDB: 0, hysteresisDB: 0),
                SpectrumMotionConfiguration(thresholdDB: -1),
                SpectrumMotionConfiguration(thresholdDB: 6, hysteresisDB: 7),
                SpectrumMotionConfiguration(thresholdDB: 6, hysteresisDB: 6),
                SpectrumMotionConfiguration(attackFrameCount: 0),
                SpectrumMotionConfiguration(noiseFloorAdaptation: 0),
                SpectrumMotionConfiguration(noiseFloorMultiplier: 0.5)
            ]
            for configuration in invalidMotion {
                do {
                    _ = try SpectrumMotionDetector(configuration: configuration)
                    throw TestFailure("Accepted invalid motion configuration")
                } catch is TestFailure {
                    throw TestFailure("Accepted invalid motion configuration")
                } catch { }
            }
            let invalidRecorders = [
                MotionClipRecorderConfiguration(preRollSeconds: -1),
                MotionClipRecorderConfiguration(preRollSeconds: 0.1, maximumDurationSeconds: 0.05),
                MotionClipRecorderConfiguration(maximumClipCount: 0),
                MotionClipRecorderConfiguration(maximumBufferedBytes: 32),
                MotionClipRecorderConfiguration(maximumBufferedBufferCount: 1)
            ]
            for configuration in invalidRecorders {
                do {
                    _ = try MotionClipRecorder(configuration: configuration)
                    throw TestFailure("Accepted invalid recorder configuration")
                } catch is TestFailure {
                    throw TestFailure("Accepted invalid recorder configuration")
                } catch { }
            }

            var recorder = try MotionClipRecorder(configuration: motionTestRecorderConfiguration())
            let validIQ = motionTestIQ(firstSampleIndex: 0)
            do {
                _ = try recorder.ingest(validIQ, spectrum: motionTestFlatSpectrum(centerFrequencyHz: 101_000_000))
                throw TestFailure("Accepted mismatched I/Q and spectrum tuning")
            } catch is TestFailure {
                throw TestFailure("Accepted mismatched I/Q and spectrum tuning")
            } catch { }
            let odd = IQBuffer(samples: [0, 0, 0], sampleRate: motionTestRateHz, centerFrequency: motionTestCenterHz)
            do {
                _ = try recorder.ingest(odd, spectrum: motionTestFlatSpectrum())
                throw TestFailure("Accepted an odd I/Q sample array")
            } catch is TestFailure {
                throw TestFailure("Accepted an odd I/Q sample array")
            } catch { }
            try expectEqual(recorder.snapshot.bufferedBytes, 0)
            try expectEqual(recorder.snapshot.streamResetCount, 0)
        },
        TestCase(name: "motion recorder bounds pre-roll during stationary and noise scenes") {
            var recorder = try MotionClipRecorder(configuration: motionTestRecorderConfiguration())
            var bins = [Float](repeating: -80, count: 16)
            for index in 0..<40 {
                if index > 0 {
                    bins[0] = -80 + Float((index % 3) - 1)
                }
                let clip = try recorder.ingest(
                    motionTestIQ(firstSampleIndex: UInt64(index * 100)),
                    spectrum: motionTestSpectrum(bins)
                )
                try expect(clip == nil)
                try expect(recorder.snapshot.preRollSamples <= 200)
                try expect(recorder.snapshot.bufferedBytes <= 1_600)
            }
            try expectEqual(recorder.snapshot.preRollSamples, 200)
        }
    ] + motionRadarTests()
}

private func motionRadarTests() -> [TestCase] {
    guard let directory = ProcessInfo.processInfo.environment["CHROMASDR_MOTION_RADAR_DIR"] else { return [] }
    let fixtures: [(name: String, bytes: Int, hash: String, opticalFrames: Int, rest: [Double], triggers: [Double])] = [
        ("DiagonalLong4", 497_679, "c52c6ac1845df7c092f430c8af95e8647e12f6015f9bcad2eec8597fe4356019",
         28_768, [0, 118.75], [8.25, 14.5, 33.25, 57]),
        ("DiagonalLong4Fast", 339_987, "9bd1ccbd9a871360cacd4c12ec3b611c73db9e2eb12045c5b1e0beaef24b8873",
         19_480, [0, 80], [12.25, 15.5, 23, 49.25, 61.75, 68, 75]),
        ("RandomWalk2", 1_245_154, "f0fb5a27ae11300d251b90bd93c64ab723b5fe23e23241d3cac5b17116615a6b",
         72_345, [], [35, 90, 162.75, 220.75, 269.75])
    ]
    return fixtures.map { fixture in
        TestCase(name: "motion radar replay \(fixture.name) with optical reference and I/Q file verification") {
            let url = URL(fileURLWithPath: directory).appendingPathComponent(fixture.name + ".csv")
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            guard let data = try file.read(upToCount: fixture.bytes + 1), data.count == fixture.bytes,
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == fixture.hash else {
                throw TestFailure("Unexpected size or SHA-256 for \(url.lastPathComponent)")
            }

            // v3 alignment uses a 50 ms radar startup delay (13 samples) and 240 Hz optical frames.
            let rows = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).dropFirst(1 + 13)
            let count = fixture.opticalFrames / 60 * 64
            var samples: [Float] = []
            samples.reserveCapacity(count * 2)
            for row in rows.prefix(count) {
                let columns = row.split(separator: ",")
                guard columns.count == 3, let i = Float(columns[1]), let q = Float(columns[2]) else {
                    throw TestFailure("Malformed radar I/Q row")
                }
                samples.append((i - 2_048) / 2_048)
                samples.append((q - 2_048) / 2_048)
            }
            try expectEqual(samples.count, count * 2)

            func buffer(at index: Int) -> IQBuffer {
                IQBuffer(samples: Array(samples[(2 * index)..<(2 * index + 128)]), sampleRate: 256,
                         centerFrequency: 5_800_000_000, firstSampleIndex: UInt64(index))
            }

            let analyzer = SpectrumAnalyzer(fftSize: 64)
            var recorder = try MotionClipRecorder(configuration: .init(maximumClipCount: fixture.triggers.count + 1))
            let receiver = try ReceiverProcessor(fftSize: 32_768, mode: .raw, squelchDBFS: -100)
            try await receiver.configureMotionClip(enabled: true, thresholdDB: 6)
            await receiver.setMotionClipArmed(true)
            let receiverLimit = MotionClipRecorderConfiguration().maximumClipCount
            var triggers: [Double] = []
            for index in stride(from: 0, to: count, by: 64) {
                let input = buffer(at: index)
                let wasRecording = recorder.snapshot.isRecording
                let withinBudget = recorder.completedClipCount < receiverLimit
                let clip = try recorder.ingest(input, corrected: input, analyzer: analyzer)
                let snapshot = try await receiver.process(input)
                try expectEqual(snapshot.motionSnapshot?.error, nil)
                let saved = try snapshot.clip?.get()
                // The live receiver stops at its standard lifetime budget.
                try expectEqual(saved, withinBudget ? clip?.buffers : nil)
                if !wasRecording && recorder.snapshot.isRecording { triggers.append(Double(index) / 256) }
                if let clip {
                    guard let first = clip.firstSampleIndex, let trigger = triggers.last else {
                        throw TestFailure("Missing radar clip index or trigger")
                    }
                    try expectEqual(clip.endReason, .postRoll)
                    try expectEqual(Int(first) + 26, Int(trigger * 256))
                    try expectEqual(Int(first) + clip.sampleCount, index + 64)
                    try expect(clip.sampleCount >= 26 + 64 + 128)
                    let range = (2 * Int(first))..<(2 * (index + 64))
                    try await verifyMotionFile(clip, expected: Array(samples[range]))
                }
            }
            try expectEqual(triggers, fixture.triggers)
            try expectEqual(recorder.completedClipCount, triggers.count)
            for seconds in fixture.rest {
                analyzer.reset()
                recorder.reset()
                let start = Int(seconds * 256)
                for index in stride(from: start, to: start + 256, by: 64) {
                    let input = buffer(at: index)
                    _ = try recorder.ingest(input, corrected: input, analyzer: analyzer)
                    try expectEqual(recorder.snapshot.phase, .idle, "Near-stationary optical reference")
                }
            }
            print("\(fixture.name) verified \(triggers.count) clips at \(triggers) s and \(fixture.rest.count) quiet windows")
        }
    }
}

private func verifyMotionFile(_ clip: MotionClipRecorder.Clip, expected: [Float]) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorder = IQRecorder(directoryURL: directory)
    let url = try await recorder.start()
    for buffer in clip.buffers { try await recorder.append(buffer) }
    let metadata = try await recorder.stop()
    try expectEqual(metadata.frameCount, clip.sampleCount)
    try expectEqual(metadata.centerFrequency, clip.centerFrequencyHz)
    try expectEqual(metadata.sampleRate, clip.sampleRateHz)
    try expectEqual(metadata.droppedSamples, 0)
    try expectEqual(metadata.discontinuities, 0)
    try expectEqual(metadata.sha256?.count, 32)
    let playback = try IQPlaybackSource(dataFileURL: url, chunkFrameCount: 43, rateMultiplier: 1_000)
    try await playback.play()
    var replayed: [Float] = []
    while let buffer = try await playback.next() {
        try expectEqual(buffer.firstSampleIndex, UInt64(replayed.count / 2))
        try expect(!buffer.discontinuity)
        replayed.append(contentsOf: buffer.samples)
    }
    try expect(replayed == expected, "Replayed I/Q differs from original radar samples")
}
