import AVFAudio
import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("ChromaSDRFeaturesTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func clipInput(_ start: Int, _ count: Int, rate: Double = 1_000,
                       indexed: Bool = true, discontinuity: Bool = false) -> IQBuffer {
    var samples = [Float]()
    samples.reserveCapacity(2 * count)
    for frame in start..<(start + count) {
        let value = Float(frame) / 1_048_576
        samples.append(value)
        samples.append(-value)
    }
    return IQBuffer(samples: samples, sampleRate: rate, centerFrequency: 107_500_000,
                    firstSampleIndex: indexed ? UInt64(start) : nil, discontinuity: discontinuity)
}

private func parsedFrequency(
    _ text: String,
    defaultUnit: FrequencyUnit = .mhz
) throws -> Double {
    guard let value = FrequencyParser.parse(text, defaultUnit: defaultUnit) else {
        throw TestFailure("Could not parse frequency: \(text)")
    }
    return value
}

private actor TestSDRDevice: SDRDevice {
    nonisolated let descriptor: DeviceDescriptor
    private let emitsSamples: Bool
    private let stream: AsyncStream<IQBuffer>
    private let continuation: AsyncStream<IQBuffer>.Continuation
    private var configurations: [ReceiverConfiguration] = []

    init(emitsSamples: Bool) {
        descriptor = DeviceDescriptor(
            id: "test-sdr",
            name: "Test SDR",
            transport: .simulator,
            frequencyRange: 1_000_000...2_000_000_000,
            sampleRates: [2_048_000]
        )
        self.emitsSamples = emitsSamples
        (stream, continuation) = AsyncStream.makeStream()
    }

    func start(configuration: ReceiverConfiguration) async throws {
        try apply(configuration)
    }

    func update(configuration: ReceiverConfiguration) async throws {
        try apply(configuration)
    }

    func stop() async {
        continuation.finish()
    }

    nonisolated func samples() -> AsyncStream<IQBuffer> {
        stream
    }

    func appliedConfigurations() -> [ReceiverConfiguration] {
        configurations
    }

    private func apply(_ configuration: ReceiverConfiguration) throws {
        configurations.append(configuration)
        if emitsSamples {
            continuation.yield(IQBuffer(
                samples: [Float](repeating: 0, count: 64),
                sampleRate: configuration.sampleRate,
                centerFrequency: configuration.centerFrequency
            ))
        }
    }
}

public func featuresTests() -> [TestCase] {
    [
        TestCase(name: "frequency parser handles units and localized decimals") {
            try expectEqual(try parsedFrequency("100000000"), 100_000_000)
            try expectEqual(try parsedFrequency("145500000 Hz"), 145_500_000)
            try expectNear(try parsedFrequency("100"), 100_000_000, tolerance: 0.001)
            try expectNear(try parsedFrequency("100.5 MHz"), 100_500_000, tolerance: 0.001)
            try expectNear(try parsedFrequency("100,5MHz"), 100_500_000, tolerance: 0.001)
            try expectNear(try parsedFrequency("1.024GHz"), 1_024_000_000, tolerance: 0.001)
            try expectNear(try parsedFrequency("100M"), 100_000_000, tolerance: 0.001)
            try expectNear(try parsedFrequency("145.5m"), 145_500_000, tolerance: 0.001)
            try expectNear(try parsedFrequency("915k"), 915_000, tolerance: 0.001)
            try expectNear(try parsedFrequency("2.4G"), 2_400_000_000, tolerance: 0.001)
            try expectNear(try parsedFrequency("250 kHz"), 250_000, tolerance: 0.001)
            try expectNear(try parsedFrequency("1 000 000 Hz"), 1_000_000, tolerance: 0.001)
            try expectNear(try parsedFrequency("1,234.5 kHz"), 1_234_500, tolerance: 0.001)
            try expectNear(try parsedFrequency("1.234,5 MHz"), 1_234_500_000, tolerance: 0.001)
            try expectNear(try parsedFrequency("2.5", defaultUnit: .khz), 2_500, tolerance: 0.001)

            for invalid in ["", "abc", "12THz", "-1MHz", "NaN", "inf", "1.2.3MHz"] {
                try expect(FrequencyParser.parse(invalid) == nil, "Unexpected parse for \(invalid)")
            }
        },
        TestCase(name: "signal detector finds prominent local peaks") {
            let slice = SpectrumSlice(
                binsDBFS: [-100, -100, -40, -100, -100, -100, -70, -65, -100, -100, -100, -100],
                centerFrequency: 100_000_000,
                sampleRate: 11_000_000,
                resolutionBandwidthHz: 1_000_000
            )
            let signals = SignalDetector.signals(
                in: slice,
                thresholdAboveFloor: 12,
                minimumProminenceDB: 20,
                maxCount: 8
            )
            try expectEqual(signals.count, 2)
            try expectEqual(signals.map(\.binIndex), [2, 7])
            try expectNear(signals[0].frequencyHz, 96_333_333.333_333_33, tolerance: 0.001)
            try expectNear(signals[1].frequencyHz, 100_916_666.666_666_67, tolerance: 0.001)
            try expectEqual(signals.map(\.powerDBFS), [-40, -65])
            try expectEqual(signals.map(\.prominenceDB), [60, 35])

            let strongest = SignalDetector.signals(
                in: slice,
                thresholdAboveFloor: 12,
                minimumProminenceDB: 20,
                maxCount: 1
            )
            try expectEqual(strongest.map(\.binIndex), [2])
            try expect(
                SignalDetector.signals(
                    in: slice,
                    thresholdAboveFloor: 50,
                    minimumProminenceDB: 20,
                    maxCount: 8
                ).count == 1
            )
        },
        TestCase(name: "adaptive dwell extends active and changing bins") {
            let configuration = ScanConfiguration(
                startFrequency: 100_000_000,
                endFrequency: 101_000_000,
                stepHz: 25_000,
                dwellSeconds: 0.1,
                adaptive: true
            )
            let signal = DetectedSignal(
                frequencyHz: 100_100_000,
                powerDBFS: -50,
                prominenceDB: 30,
                binIndex: 4
            )
            let changed = DetectedSignal(
                frequencyHz: 100_200_000,
                powerDBFS: -55,
                prominenceDB: 25,
                binIndex: 8
            )
            try expectNear(
                ScanEngine.dwellSeconds(for: [signal], previousSignals: [], configuration: configuration),
                0.4,
                tolerance: 0.0001
            )
            try expectNear(
                ScanEngine.dwellSeconds(for: [signal], previousSignals: [signal], configuration: configuration),
                0.2,
                tolerance: 0.0001
            )
            try expectNear(
                ScanEngine.dwellSeconds(for: [changed], previousSignals: [signal], configuration: configuration),
                0.4,
                tolerance: 0.0001
            )
            try expectNear(
                ScanEngine.dwellSeconds(for: [], previousSignals: [signal], configuration: configuration),
                0.1,
                tolerance: 0.0001
            )
            var fixed = configuration
            fixed.adaptive = false
            try expectNear(
                ScanEngine.dwellSeconds(for: [signal], previousSignals: [], configuration: fixed),
                0.1,
                tolerance: 0.0001
            )
        },
        TestCase(name: "trigger clip retains pre-roll and post-roll and fires only once") {
            var window = IQClipWindow(thresholdDBFS: -40)
            var saved: [IQBuffer]?
            for index in 0..<11 {
                let buffer = IQBuffer(samples: Array(repeating: 0, count: 100), sampleRate: 1_000,
                                      centerFrequency: 100e6, firstSampleIndex: UInt64(index * 50))
                if let clip = try window.ingest(buffer, peakDBFS: index >= 3 ? -40 : -90) {
                    try expect(saved == nil)
                    saved = clip
                }
            }
            try expectEqual(saved?.compactMap(\.firstSampleIndex), [100, 150, 200, 250, 300])
            try expect(window.finished)
        },
        TestCase(name: "trigger clip records exactly 256000 continuous frames from 1.024 MS/s RTL blocks") {
            var window = IQClipWindow(thresholdDBFS: -74.5)
            var saved: [IQBuffer]?
            for block in 0..<10 {
                let input = clipInput(block * 32_768, 32_768, rate: 1_024_000)
                saved = try window.ingest(input, peakDBFS: block == 3 ? -74.5 : -90)
                if block < 9 { try expect(saved == nil) }
            }
            guard let saved else { throw TestFailure("Missing RTL clip") }
            let start = 3 * 32_768 - 51_200
            try expectEqual(saved.map(\.count), [18_432] + Array(repeating: 32_768, count: 7) + [8_192])
            try expectEqual(saved.first?.firstSampleIndex, UInt64(start))
            let directory = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let writer = IQRecorder(directoryURL: directory)
            let url = try await writer.start(deviceID: "rtl-fixture")
            for buffer in saved { try await writer.append(buffer) }
            let metadata = try await writer.stop()
            try expectEqual(metadata.frameCount, 256_000)
            try expectEqual(metadata.durationSeconds, 0.25)
            try expectEqual(metadata.centerFrequency, 107_500_000)
            try expectEqual(metadata.sampleRate, 1_024_000)
            try expectEqual(metadata.droppedSamples, 0)
            try expectEqual(metadata.discontinuities, 0)
            let recorded = try IQRecorder.load(from: url)
            try expect(recorded.samples == clipInput(start, 256_000, rate: 1_024_000).samples)
        },
        TestCase(name: "trigger clip rounds both spans up at 225001 S/s and trims an overlong trigger block") {
            var window = IQClipWindow(thresholdDBFS: -45)
            _ = try window.ingest(clipInput(0, 5_000, rate: 225_001), peakDBFS: -90)
            _ = try window.ingest(clipInput(5_000, 8_000, rate: 225_001), peakDBFS: -90)
            let result = try window.ingest(clipInput(13_000, 65_536, rate: 225_001), peakDBFS: -40)
            guard let result else { throw TestFailure("Missing one-block post-roll") }
            try expectEqual(result.map(\.count), [3_251, 8_000, 45_001])
            try expectEqual(result.compactMap(\.firstSampleIndex), [1_749, 5_000, 13_000])
            try expect(result.flatMap(\.samples) == clipInput(1_749, 56_252, rate: 225_001).samples)
            try expect(window.finished)
        },
        TestCase(name: "trigger clip keeps uneven unindexed I/Q aligned across trimmed boundaries") {
            var window = IQClipWindow(thresholdDBFS: -45)
            var start = 0
            var saved: [IQBuffer]?
            for count in [22, 23, 59, 12, 77, 18, 100] {
                saved = try window.ingest(clipInput(start, count, indexed: false), peakDBFS: start == 104 ? -40 : -90)
                start += count
            }
            guard let saved else { throw TestFailure("Missing uneven clip") }
            try expectEqual(saved.map(\.count), [50, 12, 77, 18, 93])
            try expect(saved.allSatisfy { $0.firstSampleIndex == nil && !$0.discontinuity })
            try expect(saved.flatMap(\.samples) == clipInput(54, 250).samples)
        },
        TestCase(name: "trigger clip rebuilds trimmed history after an indexed gap or explicit discontinuity") {
            for marked in [true, false] {
                var window = IQClipWindow(thresholdDBFS: -40)
                _ = try window.ingest(clipInput(0, 50), peakDBFS: -90)
                let start = marked ? 50 : 99
                _ = try window.ingest(clipInput(start, 67, discontinuity: marked), peakDBFS: -30)
                let saved = try window.ingest(clipInput(start + 67, 230), peakDBFS: -30)
                try expectEqual(saved, [clipInput(start + 17, 50), clipInput(start + 67, 200)])
            }
        },
        TestCase(name: "trigger clip rejects a discontinuity during post-roll") {
            var window = IQClipWindow(thresholdDBFS: -40)
            do {
                for index: UInt64 in [0, 50, 101] {
                    let input = IQBuffer(samples: Array(repeating: 0, count: 100), sampleRate: 1_000,
                                         centerFrequency: 100e6, firstSampleIndex: index)
                    _ = try window.ingest(input, peakDBFS: -20)
                }
                throw TestFailure("Clip accepted a gap")
            } catch SDRError.io { }
            try expect(window.finished)
        },
        TestCase(name: "activity traces survive reload, compare matching grids and expire across devices") {
            let directory = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let atlas = ActivityAtlas(directory: directory, capacity: 2)
            let slice = SpectrumSlice(binsDBFS: [-70, -50], centerFrequency: 100e6, sampleRate: 1e6, resolutionBandwidthHz: 500e3)
            for index in 1...3 {
                try await atlas.append(slice, deviceID: index == 2 ? "rtl" : "sim",
                                       date: Date(timeIntervalSince1970: Double(index)))
            }
            let reopened = ActivityAtlas(directory: directory)
            let entries = try await reopened.load(deviceID: "sim")
            try expectEqual(entries.count, 1)
            try expectEqual(entries.first?.date, Date(timeIntervalSince1970: 3))
            try expectEqual(try await reopened.load(deviceID: "rtl").count, 1)
            let changed = SpectrumSlice(binsDBFS: [-60, -52], centerFrequency: 100e6, sampleRate: 1e6, resolutionBandwidthHz: 500e3)
            try expectEqual(entries.first?.peakChangeDB(comparedWith: changed), 10)
            let faded = SpectrumSlice(binsDBFS: [-67, -75], centerFrequency: 100e6, sampleRate: 1e6, resolutionBandwidthHz: 500e3)
            try expectEqual(entries.first?.peakChangeDB(comparedWith: faded), -25)
            let other = SpectrumSlice(binsDBFS: [-60, -52], centerFrequency: 99e6, sampleRate: 1e6, resolutionBandwidthHz: 500e3)
            try expect(entries.first?.peakChangeDB(comparedWith: other) == nil)
        },
        TestCase(name: "bookmarks round-trip and mutate atomically") {
            let directory = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = BookmarkStore(directoryURL: directory)
            let first = Bookmark(
                name: "FM",
                frequency: 100_500_000,
                mode: .fm,
                sampleRate: 2_048_000
            )
            let second = Bookmark(
                name: "Air",
                frequency: 125_000_000,
                mode: .am,
                sampleRate: 1_024_000
            )

            try await store.add(first)
            try await store.add(second)
            try expectEqual(try await store.load(), [first, second])

            var updated = first
            updated.name = "FM Updated"
            updated.gainDB = 17
            updated.squelchDBFS = -71
            updated.frequency = 101_200_000
            try await store.update(updated)
            try expectEqual(try await store.load(), [updated, second])

            try await store.remove(id: second.id)
            try expectEqual(try await store.load(), [updated])

            let encoded = try JSONEncoder().encode(updated)
            try expectEqual(try JSONDecoder().decode(Bookmark.self, from: encoded), updated)
            try expectEqual(Set([updated, updated]).count, 1)
        },
        TestCase(name: "bookmark load rejects corrupt JSON without overwriting it") {
            let directory = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let fileURL = directory.appendingPathComponent("bookmarks.json")
            try Data("not json".utf8).write(to: fileURL)
            let store = BookmarkStore(directoryURL: directory)

            do {
                _ = try await store.load()
                throw TestFailure("Expected corrupt bookmark JSON to fail")
            } catch is TestFailure {
                throw TestFailure("Expected corrupt bookmark JSON to fail")
            } catch {
                // Expected decoding failure.
            }
            try expectEqual(String(decoding: try Data(contentsOf: fileURL), as: UTF8.self), "not json")
        },
        TestCase(name: "WAV accumulates fractions across short squelched buffers") {
            let directory = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let recorder = try AudioRecorder(directoryURL: directory, configuration: ReceiverConfiguration(),
                                             deviceID: "simulation", volume: 0)
            let input = IQBuffer(samples: Array(repeating: 0, count: 128), sampleRate: 2_048_000, centerFrequency: 100e6)
            for _ in 0..<32 { try recorder.append(nil, input: input) }
            try expectEqual(try recorder.finish().frameCount, 48)
        },
        TestCase(name: "WAV keeps squelched time and records pre-volume mono audio with provenance") {
            let directory = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let configuration = ReceiverConfiguration(sampleRate: 48_000, gainDB: 10)
            let recorder = try AudioRecorder(directoryURL: directory, configuration: configuration,
                                             deviceID: "simulation", volume: 0)
            let input = IQBuffer(samples: [1, 0, 0, 1], sampleRate: 48_000, centerFrequency: 100e6)
            try recorder.append(nil, input: input)
            try recorder.append(ChromaSDRCore.AudioBuffer(samples: [0.5, -0.5]), input: input)
            let metadata = try recorder.finish()
            let file = try AVAudioFile(forReading: recorder.url)
            try expectEqual(file.length, 4)
            try expectEqual(file.processingFormat.sampleRate, 48_000)
            try expectEqual(file.processingFormat.channelCount, 1)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4) else {
                throw TestFailure("Could not allocate audio buffer")
            }
            try file.read(into: buffer)
            try expectNear(Double(buffer.floatChannelData?[0][0] ?? 1), 0, tolerance: 0.001)
            try expectNear(Double(buffer.floatChannelData?[0][2] ?? 0), 0.5, tolerance: 0.001)
            let data = try Data(contentsOf: recorder.url.deletingPathExtension().appendingPathExtension("json"))
            let saved = try JSONDecoder().decode(AudioRecorder.Metadata.self, from: data)
            try expectEqual(saved.frameCount, metadata.frameCount)
            try expectEqual(saved.deviceID, "simulation")
            try expectEqual(saved.gainDB, 10)
            try expectEqual(saved.monitorVolumeAtStart, 0)
            try expectEqual(saved.channelCount, 1)
        },
        TestCase(name: "IQ recorder round-trips interleaved float samples") {
            let directory = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let recorder = IQRecorder(directoryURL: directory)
            let finalURL = try await recorder.start()
            let first = IQBuffer(
                samples: [0.25, -0.5, 1, 0],
                sampleRate: 48_000,
                centerFrequency: 100_000_000
            )
            let second = IQBuffer(
                samples: [0, 0, -1, 0.5],
                sampleRate: 48_000,
                centerFrequency: 100_000_000
            )

            do {
                try await recorder.append(IQBuffer(
                    samples: [1, 2, 3],
                    sampleRate: 48_000,
                    centerFrequency: 100_000_000
                ))
                throw TestFailure("Expected odd I/Q sample count to fail")
            } catch is TestFailure {
                throw TestFailure("Expected odd I/Q sample count to fail")
            } catch {
                // Expected invalid buffer failure.
            }

            try await recorder.append(first)
            do {
                try await recorder.append(IQBuffer(
                    samples: [0, 0],
                    sampleRate: 96_000,
                    centerFrequency: 100_000_000
                ))
                throw TestFailure("Expected sample-rate mismatch to fail")
            } catch is TestFailure {
                throw TestFailure("Expected sample-rate mismatch to fail")
            } catch {
                // Expected configuration mismatch failure.
            }
            try await recorder.append(second)
            let metadata = try await recorder.stop()
            let recording = try IQRecorder.load(from: finalURL)

            try expectEqual(recording.samples, first.samples + second.samples)
            try expectEqual(recording.metadata, metadata)
            try expectEqual(metadata.sampleRate, 48_000)
            try expectEqual(metadata.centerFrequency, 100_000_000)
            try expectEqual(metadata.frameCount, 4)
            try expectNear(metadata.durationSeconds, 4.0 / 48_000, tolerance: 1e-12)
            try expectEqual(try IQRecorder.loadMetadata(from: finalURL), metadata)
            try expect(FileManager.default.fileExists(atPath: finalURL.path))
        },
        TestCase(name: "scan merges overlapping peaks across quiet stops and rejects out-of-band results") {
            let weak = DetectedSignal(frequencyHz: 100_000, powerDBFS: -60, prominenceDB: 20, binIndex: 4)
            let strong = DetectedSignal(frequencyHz: 100_009, powerDBFS: -20, prominenceDB: 40, binIndex: 1)
            let other = DetectedSignal(frequencyHz: 101_000, powerDBFS: -50, prominenceDB: 10, binIndex: 5)
            let range = 99_000.0...101_000.0
            let peaks = SignalDetector.mergedScanPeaks([weak, other], adding: [strong], resolutionHz: 10, in: range)
            try expectEqual(peaks, [strong, other])
            try expectEqual(SignalDetector.mergedScanPeaks(peaks, adding: [], resolutionHz: 10, in: range), peaks)
            try expectEqual(SignalDetector.mergedScanPeaks([], adding: peaks, resolutionHz: 10, in: 99_000...100_500), [strong])
        },
        TestCase(name: "IQ capture records queue loss only within the recording") {
            let directory = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let recorder = IQRecorder(directoryURL: directory)
            let settings = ReceiverConfiguration(centerFrequency: 1e6, sampleRate: 48_000, gainDB: 23, correctionPPM: -4)
            let url = try await recorder.start(deviceID: "rtl", configuration: settings)
            for index: UInt64 in [500, 501, 507] {
                try await recorder.append(IQBuffer(samples: [0, 0], sampleRate: 48_000, centerFrequency: 1e6,
                                                   firstSampleIndex: index))
            }
            _ = try await recorder.stop()
            let metadata = try IQRecorder.loadMetadata(from: url)
            try expectEqual(metadata.configurationAtStart, settings)
            try expectEqual(metadata.deviceID, "rtl")
            try expectEqual(metadata.discontinuities, 1)
            try expectEqual(metadata.droppedSamples, 5)
            try expectEqual(metadata.frameCount, 3)
        },
        TestCase(name: "scan ranges clamp to hardware tuning limits") {
            let lower = ScanConfiguration(
                startFrequency: 22_976_000,
                endFrequency: 25_024_000,
                stepHz: 256_000,
                dwellSeconds: 0.1
            ).clamped(to: 24_000_000...1_766_000_000)
            try expectEqual(lower.startFrequency, 24_000_000)
            try expectEqual(lower.endFrequency, 25_024_000)

            let upper = ScanConfiguration(
                startFrequency: 1_764_976_000,
                endFrequency: 1_767_024_000,
                stepHz: 256_000,
                dwellSeconds: 0.1
            ).clamped(to: 24_000_000...1_766_000_000)
            try expectEqual(upper.startFrequency, 1_764_976_000)
            try expectEqual(upper.endFrequency, 1_766_000_000)
        },
        TestCase(name: "recorder preserves both existing sidecar and partial samples on collision") {
            let directory = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let recorder = IQRecorder(directoryURL: directory)
            let url = try await recorder.start()
            try await recorder.append(IQBuffer(samples: [1, 0], sampleRate: 48e3, centerFrequency: 100e6))
            let sidecar = url.deletingPathExtension().appendingPathExtension("json")
            let original = Data("existing".utf8)
            try original.write(to: sidecar)
            do {
                _ = try await recorder.stop()
                throw TestFailure("Existing sidecar was overwritten")
            } catch SDRError.io { }
            try expectEqual(try Data(contentsOf: sidecar), original)
            try expectEqual(try Data(contentsOf: url.appendingPathExtension("partial")).count, 8)
            _ = try await recorder.start()
            await recorder.cancel()
        },
        TestCase(name: "empty IQ recording stop cleans up partial state") {
            let directory = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let recorder = IQRecorder(directoryURL: directory)
            _ = try await recorder.start()
            do {
                _ = try await recorder.stop()
                throw TestFailure("Expected an empty recording to fail")
            } catch is TestFailure {
                throw TestFailure("Expected an empty recording to fail")
            } catch {
                // Expected missing-configuration failure.
            }
            _ = try await recorder.start()
            await recorder.cancel()
            try expectEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        },
        TestCase(name: "scan emits events and restores base configuration") {
            let device = TestSDRDevice(emitsSamples: true)
            let base = ReceiverConfiguration(centerFrequency: 100_000_000, sampleRate: 2_048_000, fftSize: 64)
            let engine = ScanEngine(device: device, analyzer: SpectrumAnalyzer(fftSize: 64))
            let configuration = ScanConfiguration(
                startFrequency: 101_000_000,
                endFrequency: 101_000_000,
                stepHz: 25_000,
                dwellSeconds: 0,
                adaptive: false
            )
            var events: [ScanEvent] = []
            let stream = await engine.scan(configuration, base: base)
            for await event in stream {
                events.append(event)
            }

            try expectEqual(events.count, 4)
            guard events.count == 4 else { return }
            if case let .started(actual) = events[0] {
                try expectEqual(actual, configuration)
            } else {
                throw TestFailure("Scan did not start")
            }
            if case let .tuned(frequency) = events[1] {
                try expectEqual(frequency, 101_000_000)
            } else {
                throw TestFailure("Scan did not tune")
            }
            if case let .detected(signals) = events[2] {
                try expectEqual(signals, [])
            } else {
                throw TestFailure("Scan did not report detection")
            }
            try expectEqual(events[3], .completed)
            let configurations = await device.appliedConfigurations()
            try expectEqual(configurations.last, base)
            try expect(configurations.contains { $0.centerFrequency == 101_000_000 })
        },
        TestCase(name: "scan stop completes promptly and restores base configuration") {
            let device = TestSDRDevice(emitsSamples: false)
            let base = ReceiverConfiguration(centerFrequency: 100_000_000, sampleRate: 2_048_000, fftSize: 64)
            let engine = ScanEngine(device: device, analyzer: SpectrumAnalyzer(fftSize: 64))
            let configuration = ScanConfiguration(
                startFrequency: 100_000_000,
                endFrequency: 100_000_000,
                stepHz: 25_000,
                dwellSeconds: 30,
                adaptive: false
            )
            let stream = await engine.scan(configuration, base: base)
            var iterator = stream.makeAsyncIterator()
            guard let started = await iterator.next(), let tuned = await iterator.next() else {
                throw TestFailure("Scan did not start and tune")
            }
            if case .started = started {} else { throw TestFailure("Missing started event") }
            if case .tuned = tuned {} else { throw TestFailure("Missing tuned event") }

            await engine.stop()
            guard let completed = await iterator.next() else {
                throw TestFailure("Scan did not complete after stop")
            }
            try expectEqual(completed, .completed)
            let eventAfterCompletion = await iterator.next()
            try expect(eventAfterCompletion == nil)
            let configurations = await device.appliedConfigurations()
            try expectEqual(configurations.last, base)
        },
    ]
}
