import AVFAudio
import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private final class WAVTestRenderer: AudioOutputRendering, @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var volume: Float = 0
    private var scheduled = 0
    private var scheduledSamples: [Float] = []
    private var scheduledBuffers: [ChromaSDRCore.AudioBuffer] = []
    private var completesImmediately = false
    private var completions: [@Sendable () -> Void] = []

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    var lastVolume: Float {
        lock.lock()
        defer { lock.unlock() }
        return volume
    }

    var scheduledFrameCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return scheduled
    }

    var samples: [Float] {
        lock.lock()
        defer { lock.unlock() }
        return scheduledSamples
    }

    var buffers: [ChromaSDRCore.AudioBuffer] {
        lock.lock()
        defer { lock.unlock() }
        return scheduledBuffers
    }

    func setVolume(_ volume: Float) {
        lock.lock()
        defer { lock.unlock() }
        self.volume = volume
    }

    func start() throws {
        lock.lock()
        defer { lock.unlock() }
        running = true
    }

    func schedule(_ buffer: ChromaSDRCore.AudioBuffer, completion: @escaping @Sendable () -> Void) throws {
        lock.lock()
        scheduled += buffer.frameCount
        scheduledSamples.append(contentsOf: buffer.samples)
        scheduledBuffers.append(buffer)
        let completeNow = completesImmediately
        completions.append(completion)
        lock.unlock()
        if completeNow { completeNext() }
    }

    func completeImmediately() {
        lock.lock()
        defer { lock.unlock() }
        completesImmediately = true
    }

    @discardableResult
    func completeNext() -> Bool {
        lock.lock()
        let completion = completions.isEmpty ? nil : completions.removeFirst()
        lock.unlock()
        guard let completion else { return false }
        completion()
        return true
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        running = false
        completions.removeAll()
    }

    func stopExternally() { stop() }
}

private func wavTestDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ChromaSDR-WAVTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func writeTestWAV(
    in directory: URL,
    samples: [Float],
    sampleRate: Double = 48_000,
    channels: Int = 1,
    bits: Int = 16,
    floatingPoint: Bool = false
) throws -> URL {
    let url = directory.appendingPathComponent("\(UUID().uuidString).wav")
    let rate = UInt32(sampleRate)
    let channelCount = UInt16(channels)
    let bitCount = UInt16(bits)
    let blockAlign = channelCount * (bitCount / 8)
    let byteRate = rate * UInt32(blockAlign)
    var bytes = Data()
    func append<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { bytes.append(contentsOf: $0) }
    }
    bytes.append(contentsOf: "RIFF".utf8)
    append(UInt32(36 + UInt32(samples.count) * UInt32(bitCount / 8)))
    bytes.append(contentsOf: "WAVEfmt ".utf8)
    append(UInt32(16))
    append(UInt16(floatingPoint ? 3 : 1))
    append(channelCount)
    append(rate)
    append(byteRate)
    append(blockAlign)
    append(bitCount)
    bytes.append(contentsOf: "data".utf8)
    append(UInt32(samples.count) * UInt32(bitCount / 8))
    for sample in samples {
        let bounded = min(max(sample, -1), 1)
        if floatingPoint {
            if bits == 64 { append(bounded.bitPattern) } else { append(Float(bounded).bitPattern) }
        } else {
            if bits == 24 {
                let value = Int32((Double(bounded) * 8_388_607).rounded())
                append(UInt8(truncatingIfNeeded: value))
                append(UInt8(truncatingIfNeeded: value >> 8))
                append(UInt8(truncatingIfNeeded: value >> 16))
            } else if bits == 8 {
                append(UInt8((Double(bounded) * 127).rounded() + 128))
            } else {
                let scale = bits == 32 ? 2_147_483_647.0 : 32_767.0
                if bits == 32 {
                    append(Int32((Double(bounded) * scale).rounded()))
                } else {
                    append(Int16((Double(bounded) * scale).rounded()))
                }
            }
        }
    }
    try bytes.write(to: url)
    return url
}

private func readAllWAVBuffers(_ reader: WAVPlaybackReader) async throws -> [ChromaSDRCore.AudioBuffer] {
    var chunks: [ChromaSDRCore.AudioBuffer] = []
    while let chunk = try await reader.nextChunk() {
        try expect(!chunk.samples.isEmpty, "WAV reader returned an empty non-EOF chunk")
        try expect(chunk.frameCount <= WAVPlaybackReader.chunkFrameCapacity, "WAV chunk exceeded its bounded capacity")
        try expectEqual(chunk.channelLayout, reader.metadata.channelLayout)
        try expectEqual(chunk.samples.count, chunk.frameCount * chunk.channelLayout.channelCount)
        chunks.append(chunk)
    }
    return chunks
}

private func readAllWAV(_ reader: WAVPlaybackReader) async throws -> [Float] {
    try await readAllWAVBuffers(reader).flatMap(\.samples)
}

private func waitForWAVCondition(iterations: Int = 1_000, _ condition: @escaping () async -> Bool) async throws {
    for _ in 0..<iterations {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(2))
    }
    throw TestFailure("Timed out waiting for WAV playback state")
}

private actor GatedWAVSource: WAVPlaybackSource {
    nonisolated let metadata: WAVPlaybackMetadata
    private var continuations: [CheckedContinuation<ChromaSDRCore.AudioBuffer?, Never>] = []
    private(set) var readCount = 0

    init(metadata: WAVPlaybackMetadata) { self.metadata = metadata }

    var pendingReadCount: Int { continuations.count }

    func nextChunk() async throws -> ChromaSDRCore.AudioBuffer? {
        readCount += 1
        return await withCheckedContinuation { continuations.append($0) }
    }

    func release(_ samples: [Float]?) {
        release(buffer: samples.map { ChromaSDRCore.AudioBuffer(samples: $0, sampleRate: 48_000) })
    }

    func release(buffer: ChromaSDRCore.AudioBuffer?) {
        guard !continuations.isEmpty else { return }
        continuations.removeFirst().resume(returning: buffer)
    }

    func seek(seconds: Double) async {}
    func close() async {}
}

public func wavPlaybackTests() -> [TestCase] {
    [
        TestCase(name: "wav playback reads recorded PCM16 mono 48 kHz metadata and bounded chunks") {
            let directory = try wavTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let samples = (0..<50_000).map { Float($0 % 20_000) / 20_000 - 0.5 }
            let url = try writeTestWAV(in: directory, samples: samples)
            let reader = try WAVPlaybackReader(url: url)
            try expectEqual(reader.metadata.sampleRateHz, 48_000)
            try expectEqual(reader.metadata.channelCount, 1)
            try expectEqual(reader.metadata.bitsPerChannel, 16)
            try expect(!reader.metadata.isFloat)
            try expectEqual(reader.metadata.frameCount, samples.count)
            try expectNear(reader.metadata.durationSeconds, Double(samples.count) / 48_000, tolerance: 1e-9)
            try expectEqual(reader.metadata.formatDescription, "PCM16 · Mono · 48000 Hz")
            let read = try await readAllWAV(reader)
            try expectEqual(read.count, samples.count)
            for (actual, expected) in zip(read, samples) {
                try expectNear(Double(actual), Double(expected), tolerance: 1.0 / 32_767)
            }
            await reader.close()
            let atEnd = try await reader.nextChunk()
            try expect(atEnd == nil)
        },
        TestCase(name: "wav playback converts stereo float 44.1 kHz at stereo 48 kHz") {
            let directory = try wavTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let frames = 4_096
            let url = try writeTestWAV(in: directory, samples: (0..<frames).flatMap { _ in [Float(0.5), Float(-0.25)] },
                                       sampleRate: 44_100, channels: 2, bits: 32, floatingPoint: true)
            let reader = try WAVPlaybackReader(url: url)
            try expectEqual(reader.metadata.channelCount, 2)
            try expect(reader.metadata.isFloat)
            try expectEqual(reader.metadata.bitsPerChannel, 32)
            try expectEqual(reader.metadata.frameCount, Int((Double(frames) * 48_000 / 44_100).rounded()))
            try expectNear(reader.metadata.durationSeconds, Double(frames) / 44_100, tolerance: 1e-9)
            let read = try await readAllWAV(reader)
            try expect(abs(read.count / 2 - reader.metadata.frameCount) <= 1, "Unexpected resampled duration: \(read.count / 2)")
            // AVAudioConverter's interpolation filter has short edge transients on a DC fixture.
            for frame in 192..<(read.count / 2 - 192) {
                try expectNear(Double(read[frame * 2]), 0.5, tolerance: 0.01)
                try expectNear(Double(read[frame * 2 + 1]), -0.25, tolerance: 0.01)
            }
        },
        TestCase(name: "wav playback reads PCM24 and PCM32 variants") {
            let directory = try wavTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            for bits in [24, 32] {
                let url = try writeTestWAV(in: directory, samples: [0.5, -0.5, 0.25], bits: bits)
                let reader = try WAVPlaybackReader(url: url)
                try expectEqual(reader.metadata.bitsPerChannel, bits)
                try expect(!reader.metadata.isFloat)
                let read = try await readAllWAV(reader)
                try expectEqual(read.count, 3)
                for (actual, expected) in zip(read, [0.5, -0.5, 0.25]) {
                    try expectNear(Double(actual), expected, tolerance: 1.0 / 32_767)
                }
            }
        },
        TestCase(name: "wav playback preserves interleaved stereo samples instead of downmixing") {
            let directory = try wavTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = try writeTestWAV(in: directory, samples: [0.5, -0.25, -0.5, 1], channels: 2)
            let reader = try WAVPlaybackReader(url: url)
            let read = try await readAllWAV(reader)
            try expectEqual(read.count, 4)
            for (actual, expected) in zip(read, [0.5, -0.25, -0.5, 1.0] as [Double]) {
                try expectNear(Double(actual), expected, tolerance: 1.0 / 32_767)
            }
        },
        TestCase(name: "wav playback rejects invalid empty and unsupported files") {
            let directory = try wavTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let wrongExtension = directory.appendingPathComponent("audio.iq")
            try Data([0, 1, 2]).write(to: wrongExtension)
            do { _ = try WAVPlaybackReader(url: wrongExtension); throw TestFailure("Accepted a non-WAV extension") }
            catch is WAVPlaybackError {}
            catch is TestFailure { throw TestFailure("Accepted a non-WAV extension") }

            let invalid = directory.appendingPathComponent("invalid.wav")
            try Data("not a wav".utf8).write(to: invalid)
            do { _ = try WAVPlaybackReader(url: invalid); throw TestFailure("Accepted invalid WAV data") }
            catch is TestFailure { throw TestFailure("Accepted invalid WAV data") }
            catch {}

            let truncated = directory.appendingPathComponent("truncated.wav")
            let valid = try writeTestWAV(in: directory, samples: [0, 0.5, -0.5])
            let bytes = try Data(contentsOf: valid)
            try bytes.prefix(24).write(to: truncated)
            do { _ = try WAVPlaybackReader(url: truncated); throw TestFailure("Accepted a truncated WAV header") }
            catch is TestFailure { throw TestFailure("Accepted a truncated WAV header") }
            catch {}

            let empty = try writeTestWAV(in: directory, samples: [])
            do { _ = try WAVPlaybackReader(url: empty); throw TestFailure("Accepted empty WAV audio") }
            catch is WAVPlaybackError {}
            catch is TestFailure { throw TestFailure("Accepted empty WAV audio") }

            let surround = try writeTestWAV(in: directory, samples: [0, 0, 0], channels: 3)
            do { _ = try WAVPlaybackReader(url: surround); throw TestFailure("Accepted 3-channel WAV") }
            catch is WAVPlaybackError {}
            catch is TestFailure { throw TestFailure("Accepted 3-channel WAV") }

            let lowRate = try writeTestWAV(in: directory, samples: [0], sampleRate: 4_000)
            do { _ = try WAVPlaybackReader(url: lowRate); throw TestFailure("Accepted unsupported sample rate") }
            catch is WAVPlaybackError {}
            catch is TestFailure { throw TestFailure("Accepted unsupported sample rate") }

            let eightBit = try writeTestWAV(in: directory, samples: [0], bits: 8)
            do { _ = try WAVPlaybackReader(url: eightBit); throw TestFailure("Accepted unsupported 8-bit PCM") }
            catch is WAVPlaybackError {}
            catch is TestFailure { throw TestFailure("Accepted unsupported 8-bit PCM") }
        },
        TestCase(name: "wav playback seek clamps and crosses bounded chunk boundaries") {
            let directory = try wavTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let samples = (0..<100_000).map { Float(sin(Double($0) * 0.01)) }
            let url = try writeTestWAV(in: directory, samples: samples)
            let reader = try WAVPlaybackReader(url: url)
            await reader.seek(seconds: 0.01)
            try expectNear(await reader.positionSeconds, 0.01, tolerance: 1.0 / 48_000)
            let beginning = try await readAllWAV(reader)
            try expectEqual(beginning.count, samples.count - 480)

            await reader.seek(seconds: 1)
            var afterSeek: [Float] = []
            var chunks = 0
            while let chunk = try await reader.nextChunk() {
                chunks += 1
                afterSeek.append(contentsOf: chunk.samples)
            }
            try expect(chunks >= 3, "Seek fixture did not exercise multiple chunks")
            try expectEqual(afterSeek.count, samples.count - 48_000)
            try expectNear(Double(afterSeek[0]), Double(samples[48_000]), tolerance: 1.0 / 32_767)

            await reader.seek(seconds: -5)
            try expectNear(await reader.positionSeconds, 0, tolerance: 1e-9)
            let reset = try await reader.nextChunk()
            try expect(reset?.frameCount == WAVPlaybackReader.inputFrameCapacity)
            await reader.seek(seconds: 1_000)
            try expectNear(await reader.positionSeconds, reader.metadata.durationSeconds, tolerance: 1e-9)
            let atEnd = try await reader.nextChunk()
            try expect(atEnd == nil)
        },
        TestCase(name: "wav playback drains 8 kHz stereo conversion without losing frames") {
            let directory = try wavTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let frames = 50_000
            let samples: [Float] = (0..<frames).flatMap { _ in [Float(0.75), Float(-0.25)] }
            let url = try writeTestWAV(in: directory, samples: samples, sampleRate: 8_000, channels: 2,
                                       bits: 16, floatingPoint: false)
            let reader = try WAVPlaybackReader(url: url)
            try expectEqual(reader.metadata.frameCount, frames * 6)
            let read = try await readAllWAV(reader)
            try expectEqual(read.count, frames * 12)
            for frame in 192..<(frames * 6 - 192) {
                try expectNear(Double(read[frame * 2]), 0.75, tolerance: 0.002)
                try expectNear(Double(read[frame * 2 + 1]), -0.25, tolerance: 0.002)
            }
        },
        TestCase(name: "wav playback transport uses shared output and supports pause seek volume and mute") {
            let directory = try wavTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = try writeTestWAV(in: directory, samples: (0..<9_600).map { Float($0 % 100) / 100 })
            let renderer = WAVTestRenderer()
            let engine = WAVPlaybackEngine(renderer: renderer)
            try await engine.open(url: url)
            await engine.setVolume(0.35)
            await engine.play()
            try await waitForWAVCondition { renderer.scheduledFrameCount > 0 }
            try expect(renderer.isRunning)
            try expectNear(Double(renderer.lastVolume), 0.35, tolerance: 1e-6)
            await engine.pause()
            let paused = await engine.snapshot()
            try expect(paused?.isPlaying == false)
            try expect(!renderer.isRunning)

            await engine.seek(seconds: 0.05)
            let sought = await engine.snapshot()
            try expectNear(sought?.positionSeconds ?? -1, 0.05, tolerance: 1e-9)
            await engine.setMuted(true)
            await engine.play()
            try await waitForWAVCondition { (await engine.snapshot())?.positionSeconds ?? 0 > 0.08 }
            let muted = await engine.snapshot()
            try expect(muted?.isPlaying == true)
            try expect(muted?.isMuted == true)
            try expect(!renderer.isRunning)
            await engine.setMuted(false)
            let scheduledBeforeResume = renderer.scheduledFrameCount
            try await waitForWAVCondition { renderer.scheduledFrameCount > scheduledBeforeResume }
            try expect(renderer.isRunning)
            await engine.close()
            let closed = await engine.snapshot()
            try expect(closed == nil)
        },
        TestCase(name: "wav playback transport reaches EOF and reports read failures") {
            let directory = try wavTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = try writeTestWAV(in: directory, samples: [Float](repeating: 0.25, count: 4_800))
            let renderer = WAVTestRenderer()
            renderer.completeImmediately()
            let engine = WAVPlaybackEngine(renderer: renderer)
            try await engine.open(url: url)
            await engine.play()
            try await waitForWAVCondition { !renderer.isRunning }
            let ended = await engine.snapshot()
            try expectNear(ended?.positionSeconds ?? -1, 0.1, tolerance: 1e-9)
            try expectEqual(renderer.scheduledFrameCount, 4_800)
            try expect(ended?.audio.submittedFrames == 4_800)
            try expect(ended?.error == nil)
            try expect(ended?.audio.state == .off)
            await engine.play()
            try await waitForWAVCondition { !renderer.isRunning }
            let replayed = await engine.snapshot()
            try expectEqual(replayed?.audio.submittedFrames, 9_600)
            await engine.close()

            let missing = directory.appendingPathComponent("missing.wav")
            do { try await engine.open(url: missing); throw TestFailure("Opened missing WAV") }
            catch is TestFailure { throw TestFailure("Opened missing WAV") }
            catch {}
            let missingSnapshot = await engine.snapshot()
            try expect(missingSnapshot == nil)
        },
        TestCase(name: "wav playback transport schedules stereo frames through shared output") {
            let directory = try wavTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let frames = 4_800
            let samples = (0..<frames).flatMap { _ in [Float(0.5), Float(-0.25)] }
            let url = try writeTestWAV(in: directory, samples: samples, channels: 2)
            let renderer = WAVTestRenderer()
            renderer.completeImmediately()
            let engine = WAVPlaybackEngine(renderer: renderer)
            try await engine.open(url: url)
            await engine.play()
            try await waitForWAVCondition { renderer.scheduledFrameCount == frames && !renderer.isRunning }

            try expectEqual(renderer.scheduledFrameCount, frames)
            try expect(renderer.buffers.allSatisfy { $0.channelLayout == .stereo })
            try expectEqual(renderer.buffers.map(\.frameCount).reduce(0, +), frames)
            for frame in 0..<frames {
                try expectNear(Double(renderer.samples[frame * 2]), 0.5, tolerance: 1.0 / 32_767)
                try expectNear(Double(renderer.samples[frame * 2 + 1]), -0.25, tolerance: 1.0 / 32_767)
            }
            let ended = await engine.snapshot()
            try expectEqual(ended?.audio.channelLayout, .stereo)
            try expectEqual(ended?.audio.submittedFrames, UInt64(frames))
            try expectEqual(ended?.audio.completedFrames, UInt64(frames))
            try expectEqual(ended?.audio.pendingFrames, 0)
            try expect(ended?.error == nil)
            await engine.close()
        },
        TestCase(name: "wav playback discards a stale read after pause and seek restart") {
            let directory = try wavTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = try writeTestWAV(in: directory, samples: [Float](repeating: 0.5, count: 96_000))
            let metadata = try WAVPlaybackReader(url: url).metadata
            let source = GatedWAVSource(metadata: metadata)
            let renderer = WAVTestRenderer()
            renderer.completeImmediately()
            let engine = WAVPlaybackEngine(source: source, renderer: renderer)

            await engine.play()
            try await waitForWAVCondition { await source.pendingReadCount == 1 }
            await engine.pause()
            await engine.seek(seconds: 1)
            await engine.play()
            try await waitForWAVCondition { await source.pendingReadCount == 2 }

            await source.release([0.75])
            try await Task.sleep(for: .milliseconds(20))
            try expect(renderer.samples.isEmpty, "A stale pre-seek chunk reached the audio output")
            let afterStaleRead = await engine.snapshot()
            try expectNear(afterStaleRead?.positionSeconds ?? -1, 1, tolerance: 1e-9)

            await source.release([0.25])
            try await waitForWAVCondition { await source.readCount == 3 }
            await source.release(nil)
            try await waitForWAVCondition { !renderer.isRunning }
            try expectEqual(renderer.samples, [0.25])
            let ended = await engine.snapshot()
            try expectNear(ended?.positionSeconds ?? -1, 2, tolerance: 1e-9)
            await engine.close()
        },
        TestCase(name: "wav playback reports an engine stop while EOF audio is still pending") {
            let directory = try wavTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = try writeTestWAV(in: directory, samples: [Float](repeating: 0.5, count: 96_000))
            let source = GatedWAVSource(metadata: try WAVPlaybackReader(url: url).metadata)
            let renderer = WAVTestRenderer()
            let engine = WAVPlaybackEngine(source: source, renderer: renderer)

            await engine.play()
            try await waitForWAVCondition { await source.pendingReadCount == 1 }
            await source.release([Float](repeating: 0.25, count: 4_800))
            try await waitForWAVCondition { renderer.scheduledFrameCount == 4_800 }
            renderer.stopExternally()
            try await waitForWAVCondition { await source.readCount == 2 }
            await source.release(nil)
            try await waitForWAVCondition { (await engine.snapshot())?.audio.state == .off }

            let ended = await engine.snapshot()
            try expectEqual(ended?.error, AudioOutputError.engineStopped.localizedDescription)
            try expectEqual(ended?.audio.submittedFrames, 4_800)
            try expectEqual(ended?.audio.pendingFrames, 0)
            try expect(ended?.isPlaying == false)
            await engine.close()
        },
        TestCase(name: "wav playback EOF waits for delayed audio completion before stopping") {
            let directory = try wavTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = try writeTestWAV(in: directory, samples: [Float](repeating: 0.5, count: 96_000))
            let source = GatedWAVSource(metadata: try WAVPlaybackReader(url: url).metadata)
            let renderer = WAVTestRenderer()
            let engine = WAVPlaybackEngine(source: source, renderer: renderer)

            await engine.play()
            try await waitForWAVCondition { await source.pendingReadCount == 1 }
            await source.release([Float](repeating: 0.25, count: 4_800))
            try await waitForWAVCondition { renderer.scheduledFrameCount == 4_800 }
            try await waitForWAVCondition { await source.readCount == 2 }
            await source.release(nil)
            try await waitForWAVCondition { (await engine.snapshot())?.isPlaying == false }

            let draining = await engine.snapshot()
            try expect(renderer.isRunning, "EOF stopped the renderer before scheduled audio completed")
            try expectEqual(draining?.audio.pendingFrames, 4_800)
            try expectEqual(draining?.audio.completedFrames, 0)
            try expect(renderer.completeNext())
            try await waitForWAVCondition { (await engine.snapshot())?.audio.state == .off }

            let ended = await engine.snapshot()
            try expectEqual(ended?.audio.submittedFrames, 4_800)
            try expectEqual(ended?.audio.completedFrames, 4_800)
            try expectEqual(ended?.audio.pendingFrames, 0)
            try expect(ended?.error == nil)
            try expect(!renderer.isRunning)
            await engine.close()
        },
        TestCase(name: "wav playback reports a drain timeout when completion is withheld") {
            let directory = try wavTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = try writeTestWAV(in: directory, samples: [Float](repeating: 0.5, count: 96_000))
            let source = GatedWAVSource(metadata: try WAVPlaybackReader(url: url).metadata)
            let renderer = WAVTestRenderer()
            let engine = WAVPlaybackEngine(source: source, renderer: renderer)

            await engine.play()
            try await waitForWAVCondition { await source.pendingReadCount == 1 }
            await source.release([Float](repeating: 0.25, count: 4_800))
            try await waitForWAVCondition { renderer.scheduledFrameCount == 4_800 }
            try await waitForWAVCondition { await source.readCount == 2 }
            await source.release(nil)
            try await waitForWAVCondition(iterations: 2_000) { (await engine.snapshot())?.audio.state == .off }

            let ended = await engine.snapshot()
            try expectEqual(ended?.error, WAVPlaybackError.drainTimeout.localizedDescription)
            try expectEqual(ended?.audio.submittedFrames, 4_800)
            try expectEqual(ended?.audio.pendingFrames, 0)
            try expect(ended?.isPlaying == false)
            await engine.close()
        },
        TestCase(name: "wav playback renders decoded samples through the shared offline audio graph") {
            let directory = try wavTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = try writeTestWAV(in: directory, samples: [Float](repeating: 0.5, count: 4_800))
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1) else {
                throw TestFailure("Cannot create offline WAV audio format")
            }
            let renderer = AVAudioEngineRenderer(manualRenderingFormat: format)
            let engine = WAVPlaybackEngine(renderer: renderer)
            try await engine.open(url: url)
            await engine.play()
            try await waitForWAVCondition { (await engine.snapshot())?.isPlaying == false }
            let rendered = try renderer.renderOffline(frameCount: 960)
            try await waitForWAVCondition { !renderer.isRunning }
            await engine.close()
            try expectEqual(rendered.count, 960)
            try expect(rendered.allSatisfy { abs($0 - 0.35) < 0.001 }, "Offline WAV audio was not preserved: \(rendered.prefix(8))")
        },
        TestCase(name: "wav playback renders stereo through the shared offline audio graph") {
            let directory = try wavTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let samples = (0..<4_800).flatMap { _ in [Float(0.5), Float(-0.25)] }
            let url = try writeTestWAV(in: directory, samples: samples, channels: 2)
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
                throw TestFailure("Cannot create offline stereo WAV audio format")
            }
            let renderer = AVAudioEngineRenderer(manualRenderingFormat: format)
            let engine = WAVPlaybackEngine(renderer: renderer)
            try await engine.open(url: url)
            await engine.play()
            try await waitForWAVCondition { (await engine.snapshot())?.isPlaying == false }
            let rendered = try renderer.renderOffline(frameCount: 960)
            try await waitForWAVCondition { !renderer.isRunning }
            await engine.close()
            try expectEqual(rendered.count, 1_920)
            for frame in 0..<960 {
                try expectNear(Double(rendered[frame * 2]), 0.35, tolerance: 0.001)
                try expectNear(Double(rendered[frame * 2 + 1]), -0.175, tolerance: 0.001)
            }
        }
    ]
}
