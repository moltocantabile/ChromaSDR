import AVFoundation
import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private final class AudioOutputRateTestRenderer: AudioOutputRendering, @unchecked Sendable {
    private struct Pending {
        let buffer: ChromaSDRCore.AudioBuffer
        let completion: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var running = false
    private var startCount = 0
    private var startSampleRates: [Double] = []
    private var pending: [Pending] = []
    private var abandoned: [Pending] = []
    private var scheduled: [ChromaSDRCore.AudioBuffer] = []

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    var starts: Int {
        lock.lock()
        defer { lock.unlock() }
        return startCount
    }

    var sampleRates: [Double] {
        lock.lock()
        defer { lock.unlock() }
        return startSampleRates
    }

    var buffers: [ChromaSDRCore.AudioBuffer] {
        lock.lock()
        defer { lock.unlock() }
        return pending.map(\.buffer)
    }

    var scheduledBuffers: [ChromaSDRCore.AudioBuffer] {
        lock.lock()
        defer { lock.unlock() }
        return scheduled
    }

    func setVolume(_ volume: Float) {}

    func start() throws { try start(channelLayout: .mono, sampleRateHz: AudioOutput.sampleRateHz) }

    func start(channelLayout: ChromaSDRCore.AudioChannelLayout) throws {
        try start(channelLayout: channelLayout, sampleRateHz: AudioOutput.sampleRateHz)
    }

    func start(channelLayout: ChromaSDRCore.AudioChannelLayout, sampleRateHz: Double) throws {
        lock.lock()
        defer { lock.unlock() }
        startCount += 1
        startSampleRates.append(sampleRateHz)
        running = true
    }

    func schedule(_ buffer: ChromaSDRCore.AudioBuffer, completion: @escaping @Sendable () -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        pending.append(Pending(buffer: buffer, completion: completion))
        scheduled.append(buffer)
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        running = false
        abandoned.append(contentsOf: pending)
        pending.removeAll()
    }

    func completeAbandoned() {
        lock.lock()
        let callbacks = abandoned.map(\.completion)
        abandoned.removeAll()
        lock.unlock()
        for callback in callbacks { callback() }
    }
}

private let audioOutputRateReceiverHz = 100_500_000.0
private let audioOutputRateIQSampleRateHz = 192_000.0

private func audioOutputRateSlice(
    _ id: UUID,
    offsetHz: Double,
    mode: DemodulationMode = .am
) -> VFOSliceConfiguration {
    VFOSliceConfiguration(
        id: id,
        centerFrequencyHz: audioOutputRateReceiverHz + offsetHz,
        mode: mode,
        squelchDBFS: -85
    )
}

private func audioOutputRateSet(_ slices: [VFOSliceConfiguration], selectedSliceID: UUID) throws -> VFOSet {
    try VFOSet(
        slices: slices,
        selectedSliceID: selectedSliceID,
        receiverCenterFrequencyHz: audioOutputRateReceiverHz,
        sampleRateHz: audioOutputRateIQSampleRateHz
    )
}

private func audioOutputRateAM(count: Int, carrierOffsetHz: Double = 20_000) -> IQBuffer {
    var samples = [Float](repeating: 0, count: count * 2)
    for index in 0..<count {
        let time = Double(index) / audioOutputRateIQSampleRateHz
        let envelope = 0.5 * (1 + 0.4 * cos(2 * Double.pi * 700 * time))
        let phase = 2 * Double.pi * carrierOffsetHz * time
        samples[index * 2] = Float(envelope * cos(phase))
        samples[index * 2 + 1] = Float(envelope * sin(phase))
    }
    return IQBuffer(
        samples: samples,
        sampleRate: audioOutputRateIQSampleRateHz,
        centerFrequency: audioOutputRateReceiverHz
    )
}

private func audioOutputRateChunk(_ input: IQBuffer, start: Int, count: Int) -> IQBuffer {
    IQBuffer(
        samples: Array(input.samples[(start * 2)..<((start + count) * 2)]),
        sampleRate: input.sampleRate,
        centerFrequency: input.centerFrequency,
        firstSampleIndex: UInt64(start)
    )
}

private func audioOutputRateDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("ChromaSDR-AudioOutputRateTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

public func audioOutputRateIntegrationTests() -> [TestCase] {
    let firstID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
    let secondID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2))
    return [
        TestCase(name: "audio output rate integration defaults to 48 kHz and configures every supported rate") {
            let slice = audioOutputRateSlice(firstID, offsetHz: 20_000)
            let set = try audioOutputRateSet([slice], selectedSliceID: firstID)
            let defaultRenderer = AudioOutputRateTestRenderer()
            let defaultProcessor = try ReceiverProcessor(set, fftSize: 512, renderer: defaultRenderer)
            let initial = await defaultProcessor.audioSnapshot()
            try expectEqual(initial.outputSampleRateHz, 48_000)
            _ = await defaultProcessor.configure(mode: .am, squelchDBFS: -85, audioEnabled: true, volume: 1)
            let defaultSnapshot = try await defaultProcessor.process(audioOutputRateAM(count: 9_600))
            try expectEqual(defaultSnapshot.audioOutputSampleRateHz, 48_000)
            try expectEqual(defaultRenderer.sampleRates, [48_000])
            try expect(defaultRenderer.scheduledBuffers.allSatisfy { $0.sampleRate == 48_000 })

            for rate in [44_100.0, 48_000.0, 96_000.0] {
                let renderer = AudioOutputRateTestRenderer()
                let processor = try ReceiverProcessor(set, fftSize: 512, renderer: renderer)
                let configured = await processor.configure(
                    mode: .am,
                    squelchDBFS: -85,
                    audioEnabled: true,
                    volume: 1,
                    outputSampleRateHz: rate
                )
                try expectEqual(configured.outputSampleRateHz, rate)
                let snapshot = try await processor.process(audioOutputRateAM(count: 9_600))
                try expectEqual(snapshot.audioOutputSampleRateHz, rate)
                try expectEqual(renderer.sampleRates, [rate])
                try expectEqual(renderer.scheduledBuffers.count, 1)
                try expectEqual(renderer.scheduledBuffers.first?.sampleRate, rate)
            }
        },
        TestCase(name: "audio output rate integration flushes pending audio and ignores stale completions") {
            let slice = audioOutputRateSlice(firstID, offsetHz: 20_000)
            let set = try audioOutputRateSet([slice], selectedSliceID: firstID)
            let renderer = AudioOutputRateTestRenderer()
            let processor = try ReceiverProcessor(set, fftSize: 512, renderer: renderer, maximumPendingFrames: 48_000)
            _ = await processor.configure(
                mode: .am,
                squelchDBFS: -85,
                audioEnabled: true,
                volume: 1,
                outputSampleRateHz: 44_100
            )
            let input = audioOutputRateAM(count: 19_200)
            _ = try await processor.process(audioOutputRateChunk(input, start: 0, count: 9_600))
            let before = await processor.audioSnapshot()
            try expect(before.pendingFrames > 0)

            let changed = try await processor.setAudioOutputSampleRate(96_000)
            try expectEqual(changed.outputSampleRateHz, 96_000)
            try expectEqual(changed.pendingFrames, 0)
            try expectEqual(changed.state, .on)
            try expectEqual(renderer.sampleRates, [44_100, 96_000])

            let snapshot = try await processor.process(audioOutputRateChunk(input, start: 9_600, count: 9_600))
            try expectEqual(snapshot.audioOutputSampleRateHz, 96_000)
            let newPendingFrames = renderer.buffers.reduce(0) { $0 + $1.frameCount }
            try expect(newPendingFrames > 0)
            try expectEqual(renderer.scheduledBuffers.last?.sampleRate, 96_000)

            renderer.completeAbandoned()
            try await Task.sleep(for: .milliseconds(5))
            let afterStaleCompletion = await processor.audioSnapshot()
            try expectEqual(afterStaleCompletion.pendingFrames, newPendingFrames)
            try expectEqual(afterStaleCompletion.completedFrames, 0)
        },
        TestCase(name: "audio output rate integration rejects invalid rates without changing applied state") {
            let slice = audioOutputRateSlice(firstID, offsetHz: 20_000)
            let set = try audioOutputRateSet([slice], selectedSliceID: firstID)
            let renderer = AudioOutputRateTestRenderer()
            let processor = try ReceiverProcessor(set, fftSize: 512, renderer: renderer)
            _ = await processor.configure(
                mode: .am,
                squelchDBFS: -85,
                audioEnabled: true,
                volume: 1,
                outputSampleRateHz: 44_100
            )
            _ = try await processor.process(audioOutputRateAM(count: 9_600))
            let before = await processor.audioSnapshot()
            try expect(before.pendingFrames > 0)

            for invalidRate in [0.0, -44_100, 22_050, 192_000, Double.nan, Double.infinity] {
                var rejected = false
                do {
                    _ = try await processor.setAudioOutputSampleRate(invalidRate)
                } catch AudioOutputError.invalidOutputSampleRate {
                    rejected = true
                }
                try expect(rejected, "Accepted invalid output rate \(invalidRate)")
                let after = await processor.audioSnapshot()
                try expectEqual(after.outputSampleRateHz, before.outputSampleRateHz)
                try expectEqual(after.state, before.state)
                try expectEqual(after.pendingFrames, before.pendingFrames)
                try expectEqual(after.submittedFrames, before.submittedFrames)
                try expectEqual(renderer.sampleRates, [44_100])
                try expectEqual(renderer.starts, 1)
            }

            let recovered = try await processor.setAudioOutputSampleRate(96_000)
            try expectEqual(recovered.outputSampleRateHz, 96_000)
            try expectEqual(recovered.pendingFrames, 0)
            try expectEqual(renderer.sampleRates, [44_100, 96_000])
        },
        TestCase(name: "audio output rate integration preserves the selected rate across VFO changes") {
            let first = audioOutputRateSlice(firstID, offsetHz: 20_000)
            let second = audioOutputRateSlice(secondID, offsetHz: -25_000)
            var set = try audioOutputRateSet([first, second], selectedSliceID: firstID)
            let renderer = AudioOutputRateTestRenderer()
            let processor = try ReceiverProcessor(set, fftSize: 512, renderer: renderer)
            _ = await processor.configure(
                mode: .am,
                squelchDBFS: -85,
                audioEnabled: true,
                volume: 1,
                outputSampleRateHz: 96_000
            )
            _ = try await processor.process(audioOutputRateAM(count: 9_600))
            try set.select(id: secondID)
            _ = try await processor.applyVFOSet(set, audioEnabled: true, volume: 1)
            let snapshot = try await processor.process(audioOutputRateAM(count: 9_600, carrierOffsetHz: -25_000))
            try expectEqual(snapshot.audioOutputSampleRateHz, 96_000)
            try expect(renderer.sampleRates.allSatisfy { $0 == 96_000 })
            try expectEqual(renderer.scheduledBuffers.last?.sampleRate, 96_000)
        },
        TestCase(name: "audio output rate integration leaves WAV recording at 48 kHz") {
            let directory = try audioOutputRateDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let slice = audioOutputRateSlice(firstID, offsetHz: 20_000)
            let set = try audioOutputRateSet([slice], selectedSliceID: firstID)
            let renderer = AudioOutputRateTestRenderer()
            let processor = try ReceiverProcessor(set, fftSize: 512, renderer: renderer)
            _ = await processor.configure(
                mode: .am,
                squelchDBFS: -85,
                audioEnabled: true,
                volume: 0.5,
                outputSampleRateHz: 96_000
            )
            let configuration = ReceiverConfiguration(
                centerFrequency: audioOutputRateReceiverHz,
                sampleRate: audioOutputRateIQSampleRateHz,
                demodulationMode: .am
            )
            try await processor.startAudioRecording(
                directory: directory,
                configuration: configuration,
                deviceID: "simulation",
                volume: 0.5,
                slice: slice
            )
            _ = try await processor.process(audioOutputRateAM(count: 9_600))
            guard let url = try await processor.endAudioRecording() else {
                throw TestFailure("WAV recording did not produce a file")
            }
            try expectEqual(renderer.scheduledBuffers.last?.sampleRate, 96_000)
            let file = try AVAudioFile(forReading: url)
            try expectEqual(file.processingFormat.sampleRate, 48_000)
            try expectEqual(file.length, 2_400)
            let metadataURL = url.deletingPathExtension().appendingPathExtension("json")
            let metadata = try JSONDecoder().decode(AudioRecorder.Metadata.self, from: Data(contentsOf: metadataURL))
            try expectEqual(metadata.audioSampleRateHz, 48_000)
            try expectEqual(metadata.frameCount, 2_400)
        },
    ]
}
