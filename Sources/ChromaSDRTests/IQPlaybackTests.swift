import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private struct PlaybackFixture {
    let directoryURL: URL
    let dataFileURL: URL

    func cleanUp() {
        try? FileManager.default.removeItem(at: directoryURL)
    }
}

private func playbackMetadata(
    frameCount: Int,
    sampleRate: Double = 64,
    centerFrequency: Double = 100_000_000
) -> IQRecordingMetadata {
    IQRecordingMetadata(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000001") ?? UUID(),
        sampleRate: sampleRate,
        centerFrequency: centerFrequency,
        frameCount: frameCount,
        durationSeconds: Double(frameCount) / sampleRate,
        createdAt: Date(timeIntervalSince1970: 0)
    )
}

private func playbackSamples(frameCount: Int) -> [Float] {
    (0..<frameCount).flatMap { frame in
        [Float(frame * 3 + 1) / 100, -Float(frame * 5 + 2) / 100]
    }
}

private func playbackSampleData(_ samples: [Float]) -> Data {
    samples.withUnsafeBytes { Data($0) }
}

private func makePlaybackFixture(
    samples: [Float] = playbackSamples(frameCount: 8),
    sampleRate: Double = 64,
    data: Data? = nil,
    metadataJSON: String? = nil
) throws -> PlaybackFixture {
    let directoryURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("ChromaSDRIQPlaybackTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    let dataFileURL = directoryURL.appendingPathComponent("capture.iq")
    let metadataURL = directoryURL.appendingPathComponent("capture.json")
    do {
        try (data ?? playbackSampleData(samples)).write(to: dataFileURL)
        let json: Data
        if let metadataJSON {
            json = Data(metadataJSON.utf8)
        } else {
            json = try JSONEncoder().encode(playbackMetadata(
                frameCount: samples.count / 2,
                sampleRate: sampleRate
            ))
        }
        try json.write(to: metadataURL)
        return PlaybackFixture(directoryURL: directoryURL, dataFileURL: dataFileURL)
    } catch {
        try? FileManager.default.removeItem(at: directoryURL)
        throw error
    }
}

private func expectPlaybackError<T>(
    _ body: () async throws -> T,
    _ predicate: (IQPlaybackError) -> Bool = { _ in true }
) async throws {
    do {
        _ = try await body()
        throw TestFailure("Expected IQ playback to fail")
    } catch let error as IQPlaybackError {
        try expect(predicate(error), "Unexpected IQ playback error: \(error)")
    }
}

private func expectNextError(
    _ source: IQPlaybackSource,
    _ predicate: (IQPlaybackError) -> Bool = { _ in true }
) async throws {
    do {
        _ = try await source.next()
        throw TestFailure("Expected the next I/Q chunk to fail")
    } catch let error as IQPlaybackError {
        try expect(predicate(error), "Unexpected IQ playback error: \(error)")
    }
}

private func readAllPlayback(_ source: IQPlaybackSource) async throws -> [IQBuffer] {
    var buffers: [IQBuffer] = []
    while let buffer = try await source.next() {
        buffers.append(buffer)
    }
    return buffers
}

private func rawPlaybackMetadata(
    sampleRate: String = "64",
    centerFrequency: String = "100000000",
    frameCount: String = "2",
    durationSeconds: String = "0.03125"
) -> String {
    """
    {
      "id": "00000000-0000-0000-0000-000000000001",
      "sampleRate": \(sampleRate),
      "centerFrequency": \(centerFrequency),
      "frameCount": \(frameCount),
      "durationSeconds": \(durationSeconds),
      "createdAt": 0
    }
    """
}

public func iqPlaybackTests() -> [TestCase] {
    [
        TestCase(name: "playback splits buffers at recorded sample gaps, including after seek") {
            let fixture = try makePlaybackFixture()
            defer { fixture.cleanUp() }
            let recorder = IQRecorder(directoryURL: fixture.directoryURL)
            let file = try await recorder.start()
            for index: UInt64 in [100, 102, 107, 110] {
                try await recorder.append(IQBuffer(samples: [1, 0, 0, 1], sampleRate: 48e3, centerFrequency: 100e6,
                                                   firstSampleIndex: index))
            }
            let metadata = try await recorder.stop()
            try expectEqual(metadata.gapOffsets, [4,6])
            let source = try IQPlaybackSource(dataFileURL: file)
            try await source.play()
            let chunks = try await readAllPlayback(source)
            try expectEqual(chunks.map(\.count), [4,2,2])
            try expectEqual(chunks.map(\.discontinuity), [false,true,true])
            try await source.seek(frameOffset: 4)
            try await source.play()
            try expectEqual(try await source.next()?.discontinuity, true)
        },
        TestCase(name: "whole-file and streaming playback reject same-size sample corruption") {
            let fixture = try makePlaybackFixture()
            defer { fixture.cleanUp() }
            let recorder = IQRecorder(directoryURL: fixture.directoryURL)
            let file = try await recorder.start()
            try await recorder.append(IQBuffer(samples: [1, 0, 0, 1], sampleRate: 48e3, centerFrequency: 100e6))
            _ = try await recorder.stop()
            try Data(count: 16).write(to: file)
            do {
                _ = try IQRecorder.load(from: file)
                throw TestFailure("Changed I/Q data was accepted")
            } catch IQRecorderError.invalidMetadata { }
            let source = try IQPlaybackSource(dataFileURL: file)
            try await source.play()
            try await expectNextError(source) {
                if case .corruptRecording = $0 { return true }
                return false
            }
            try expectEqual(await source.state, .failed)
        },
        TestCase(name: "IQ playback round-trips recorder samples in bounded chunk order") {
            let directoryURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("ChromaSDRIQPlaybackRecorder-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directoryURL) }
            let recorder = IQRecorder(directoryURL: directoryURL)
            let fileURL = try await recorder.start()
            let samples = playbackSamples(frameCount: 11)
            try await recorder.append(IQBuffer(
                samples: Array(samples.prefix(10)),
                sampleRate: 64_000,
                centerFrequency: 100_000_000
            ))
            try await recorder.append(IQBuffer(
                samples: Array(samples.suffix(12)),
                sampleRate: 64_000,
                centerFrequency: 100_000_000
            ))
            let metadata = try await recorder.stop()
            let source = try IQPlaybackSource(dataFileURL: fileURL, chunkFrameCount: 4)

            try expectEqual(source.metadata, metadata)
            try expectEqual(await source.state, .paused)
            try await expectNextError(source) { $0 == .notPlaying }
            try await source.play()
            var buffers: [IQBuffer] = []
            while let buffer = try await source.next() {
                buffers.append(buffer)
                if buffers.count == 1 {
                    try expectEqual(await source.progress, IQPlaybackProgress(frameOffset: 4, frameCount: 11))
                }
            }

            try expectEqual(buffers.map(\.count), [4, 4, 3])
            try expectEqual(buffers.flatMap(\.samples), samples)
            try expect(buffers.allSatisfy { $0.sampleRate == 64_000 && $0.centerFrequency == 100_000_000 })
            try expectEqual(await source.state, .finished)
            try expectEqual(await source.progress, IQPlaybackProgress(frameOffset: 11, frameCount: 11))
            try expectEqual(await source.progress.fractionComplete, 1)
            let afterEOF = try await source.next()
            try expect(afterEOF == nil)
        },
        TestCase(name: "IQ playback seeks by complex frame and recovers from EOF") {
            let samples = playbackSamples(frameCount: 10)
            let fixture = try makePlaybackFixture(samples: samples, sampleRate: 1_024)
            defer { fixture.cleanUp() }
            let source = try IQPlaybackSource(dataFileURL: fixture.dataFileURL, chunkFrameCount: 5)
            try await source.seek(frameOffset: 3)
            try await source.play()
            let seeked = try await readAllPlayback(source)

            try expectEqual(seeked.map(\.count), [5, 2])
            try expectEqual(seeked.flatMap(\.samples), Array(samples.dropFirst(6)))
            try expectEqual(await source.progress.frameOffset, 10)

            try await source.seek(frameOffset: 10)
            try expectEqual(await source.state, .paused)
            try await source.play()
            let atEOF = try await source.next()
            try expect(atEOF == nil)
            try await source.seek(frameOffset: 0)
            try await source.play()
            let replayed = try await readAllPlayback(source)
            try expectEqual(replayed.flatMap(\.samples), samples)

            try await expectPlaybackError({ try await source.seek(frameOffset: -1) }) {
                $0 == .invalidSeekOffset(-1)
            }
            try await expectPlaybackError({ try await source.seek(frameOffset: 11) }) {
                $0 == .invalidSeekOffset(11)
            }
            try expectEqual(await source.progress.frameOffset, 10)
        },
        TestCase(name: "IQ playback pacing includes processing time between pulls") {
            let samples = playbackSamples(frameCount: 100)
            let fixture = try makePlaybackFixture(samples: samples, sampleRate: 100)
            defer { fixture.cleanUp() }
            let source = try IQPlaybackSource(dataFileURL: fixture.dataFileURL, chunkFrameCount: 10)
            try await source.play()
            let chunkDuration = Duration.seconds(await source.playbackDelaySeconds(frameCount: 10))
            let start = ContinuousClock.now
            var subsequentPulls = [Duration]()
            var played = [Float]()
            for index in 0..<10 {
                // The player passes the selected speed again as it pulls the next group of chunks.
                try await source.setRateMultiplier(1)
                let pullStart = ContinuousClock.now
                guard let buffer = try await source.next() else { throw TestFailure("Missing chunk \(index)") }
                if index > 0 { subsequentPulls.append(ContinuousClock.now - pullStart) }
                played += buffer.samples
                if index != 9 { try await Task.sleep(for: .milliseconds(60)) }
            }
            let elapsed = ContinuousClock.now - start
            try expectEqual(played, samples)
            // A fresh delay on every pull would wait at least a full block each time.
            // Exclude caller work and use the median so isolated scheduler stalls do not
            // fail the run. Still catch a player that skips pacing altogether.
            let medianPull = subsequentPulls.sorted()[subsequentPulls.count / 2]
            try expect(elapsed >= .milliseconds(940), "One second of I/Q played too fast in \(elapsed)")
            try expect(medianPull < chunkDuration,
                       "Median pull \(medianPull) did not account for 60 ms of processing per \(chunkDuration) block")
        },
        TestCase(name: "IQ playback rate changes pacing without changing samples") {
            let samples = playbackSamples(frameCount: 8)
            let fixture = try makePlaybackFixture(samples: samples, sampleRate: 40)
            defer { fixture.cleanUp() }
            let source = try IQPlaybackSource(dataFileURL: fixture.dataFileURL, chunkFrameCount: 4)

            for (rate, expectedDelay) in [(0.5, 0.2), (1.0, 0.1), (2.0, 0.05), (4.0, 0.025)] {
                try await source.setRateMultiplier(rate)
                try expectEqual(await source.rateMultiplier, rate)
                try expectNear(await source.playbackDelaySeconds(frameCount: 4), expectedDelay, tolerance: 1e-12)
            }
            for invalidRate in [0.0, -1.0, Double.nan, Double.infinity] {
                try await expectPlaybackError({ try await source.setRateMultiplier(invalidRate) }) {
                    $0 == .invalidRateMultiplier
                }
                try expectEqual(await source.rateMultiplier, 4)
            }

            try await source.play()
            let buffers = try await readAllPlayback(source)
            try expectEqual(buffers.map(\.count), [4, 4])
            try expectEqual(buffers.flatMap(\.samples), samples)
            try await expectPlaybackError({
                try IQPlaybackSource(dataFileURL: fixture.dataFileURL, chunkFrameCount: 0)
            }) {
                $0 == .invalidChunkSize
            }
            try await expectPlaybackError({
                try IQPlaybackSource(dataFileURL: fixture.dataFileURL, rateMultiplier: 0)
            }) {
                $0 == .invalidRateMultiplier
            }
        },
        TestCase(name: "IQ playback pauses resumes and cancels without skipping") {
            let samples = playbackSamples(frameCount: 6)
            let fixture = try makePlaybackFixture(samples: samples, sampleRate: 40)
            defer { fixture.cleanUp() }
            let source = try IQPlaybackSource(dataFileURL: fixture.dataFileURL, chunkFrameCount: 2)

            try await expectNextError(source) { $0 == .notPlaying }
            try await source.play()
            let first = try await source.next()
            try expectEqual(first?.samples, Array(samples.prefix(4)))
            await source.pause()
            await source.pause()
            try expectEqual(await source.state, .paused)
            try expectEqual(await source.progress.frameOffset, 2)
            try await expectNextError(source) { $0 == .notPlaying }

            try await source.resume()
            let rest = try await readAllPlayback(source)
            try expectEqual(rest.map(\.count), [2, 2])
            try expectEqual(rest.flatMap(\.samples), Array(samples.dropFirst(4)))
            await source.cancel()
            await source.cancel()
            try expectEqual(await source.state, .cancelled)
            try await expectNextError(source) { $0 == .cancelled }
            try await expectPlaybackError({ try await source.seek(frameOffset: 0) }) { $0 == .cancelled }
        },
        TestCase(name: "IQ playback cancellation interrupts a long paced read") {
            let fixture = try makePlaybackFixture(samples: playbackSamples(frameCount: 1_000), sampleRate: 1)
            defer { fixture.cleanUp() }
            let source = try IQPlaybackSource(dataFileURL: fixture.dataFileURL, chunkFrameCount: 1_000)
            try await source.play()
            let pending = Task { try await source.next() }
            while !(await source.isReading) {
                await Task.yield()
            }
            await source.cancel()

            do {
                _ = try await pending.value
                throw TestFailure("Expected the pending I/Q read to cancel")
            } catch is CancellationError {
                // Expected task cancellation.
            } catch let error as IQPlaybackError {
                try expectEqual(error, .cancelled)
            }
            try expectEqual(await source.state, .cancelled)
        },
        TestCase(name: "IQ playback finishes empty recordings and at exact EOF") {
            let fixture = try makePlaybackFixture(samples: [], sampleRate: 48_000)
            defer { fixture.cleanUp() }
            let source = try IQPlaybackSource(dataFileURL: fixture.dataFileURL, chunkFrameCount: 4)
            try expectEqual(await source.progress, IQPlaybackProgress(frameOffset: 0, frameCount: 0))
            try await source.seek(frameOffset: 0)
            try await source.play()
            let buffer = try await source.next()
            try expect(buffer == nil)
            try expectEqual(await source.state, .finished)
            let afterEOF = try await source.next()
            try expect(afterEOF == nil)
        },
        TestCase(name: "IQ playback rejects corrupt metadata and exact size mismatches") {
            let invalidJSON = ["not json", "{}"]
                + [
                    rawPlaybackMetadata(sampleRate: "0"),
                    rawPlaybackMetadata(centerFrequency: "-1"),
                    rawPlaybackMetadata(frameCount: "-1"),
                    rawPlaybackMetadata(durationSeconds: "1"),
                ]
            for json in invalidJSON {
                let fixture = try makePlaybackFixture(metadataJSON: json)
                defer { fixture.cleanUp() }
                try await expectPlaybackError({
                    try IQPlaybackSource(dataFileURL: fixture.dataFileURL)
                }) {
                    if case .invalidMetadata = $0 { return true }
                    return false
                }
            }

            let short = try makePlaybackFixture(samples: playbackSamples(frameCount: 2), data: Data(count: 12))
            defer { short.cleanUp() }
            try await expectPlaybackError({ try IQPlaybackSource(dataFileURL: short.dataFileURL) }) {
                $0 == .fileSizeMismatch(expectedBytes: 16, actualBytes: 12)
            }
            let long = try makePlaybackFixture(samples: playbackSamples(frameCount: 2), data: Data(count: 20))
            defer { long.cleanUp() }
            try await expectPlaybackError({ try IQPlaybackSource(dataFileURL: long.dataFileURL) }) {
                $0 == .fileSizeMismatch(expectedBytes: 16, actualBytes: 20)
            }

            let missing = try makePlaybackFixture(samples: playbackSamples(frameCount: 2))
            defer { missing.cleanUp() }
            try FileManager.default.removeItem(at: missing.dataFileURL.deletingPathExtension().appendingPathExtension("json"))
            try await expectPlaybackError({ try IQPlaybackSource(dataFileURL: missing.dataFileURL) }) {
                if case .invalidMetadata = $0 { return true }
                return false
            }
        },
        TestCase(name: "IQ playback bounds chunks and detects truncation after opening") {
            let samples = playbackSamples(frameCount: 8)
            let fixture = try makePlaybackFixture(samples: samples, sampleRate: 800)
            defer { fixture.cleanUp() }
            let source = try IQPlaybackSource(dataFileURL: fixture.dataFileURL, chunkFrameCount: 3)
            try await source.play()
            let buffers = try await readAllPlayback(source)

            try expectEqual(buffers.map(\.count), [3, 3, 2])
            try expect(buffers.allSatisfy { $0.samples.count <= 3 * 2 })
            try expectEqual(buffers.flatMap(\.samples), samples)

            let truncated = try IQPlaybackSource(dataFileURL: fixture.dataFileURL, chunkFrameCount: 3)
            try await truncated.play()
            let first = try await truncated.next()
            try expectEqual(first?.count, 3)
            try playbackSampleData(Array(samples.prefix(8))).write(to: fixture.dataFileURL)
            try await expectNextError(truncated) {
                if case .corruptRecording = $0 { return true }
                return false
            }
            try expectEqual(await truncated.state, .failed)
            try expectEqual(await truncated.progress.frameOffset, 3)
        },
    ]
}
