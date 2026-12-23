import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private final class ProcessorTestRenderer: AudioOutputRendering, @unchecked Sendable {
    private struct Pending {
        let buffer: ChromaSDRCore.AudioBuffer
        let completion: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var running = false
    private var startCount = 0
    private var stopCount = 0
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

    var stops: Int {
        lock.lock()
        defer { lock.unlock() }
        return stopCount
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

    func start() throws { try start(channelLayout: .mono) }

    func start(channelLayout: ChromaSDRCore.AudioChannelLayout) throws {
        lock.lock()
        defer { lock.unlock() }
        startCount += 1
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
        stopCount += 1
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

private let processorTestReceiverHz = 100_500_000.0
private let processorTestRateHz = 192_000.0

private func processorTestID(_ lastByte: UInt8) -> UUID {
    UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, lastByte))
}

private func processorTestSlice(
    _ id: UUID,
    offsetHz: Double,
    mode: DemodulationMode = .am,
    squelchDBFS: Double = -85
) -> VFOSliceConfiguration {
    VFOSliceConfiguration(
        id: id,
        centerFrequencyHz: processorTestReceiverHz + offsetHz,
        mode: mode,
        squelchDBFS: squelchDBFS
    )
}

private func processorTestSet(_ slices: [VFOSliceConfiguration], selectedSliceID: UUID) throws -> VFOSet {
    try VFOSet(
        slices: slices,
        selectedSliceID: selectedSliceID,
        receiverCenterFrequencyHz: processorTestReceiverHz,
        sampleRateHz: processorTestRateHz
    )
}

private func processorTestAM(
    count: Int,
    carrierOffsetHz: Double,
    modulationHz: Double,
    amplitude: Double = 0.5
) -> IQBuffer {
    var samples = [Float](repeating: 0, count: count * 2)
    for index in 0..<count {
        let time = Double(index) / processorTestRateHz
        let envelope = amplitude * (1 + 0.4 * cos(2 * Double.pi * modulationHz * time))
        let phase = 2 * Double.pi * carrierOffsetHz * time
        samples[index * 2] = Float(envelope * cos(phase))
        samples[index * 2 + 1] = Float(envelope * sin(phase))
    }
    return IQBuffer(samples: samples, sampleRate: processorTestRateHz, centerFrequency: processorTestReceiverHz)
}

private func processorTestMix(_ signals: [IQBuffer]) -> IQBuffer {
    guard let first = signals.first else { return IQBuffer(samples: [], sampleRate: processorTestRateHz, centerFrequency: processorTestReceiverHz) }
    var samples = [Float](repeating: 0, count: first.samples.count)
    for signal in signals {
        for index in samples.indices { samples[index] += signal.samples[index] }
    }
    return IQBuffer(samples: samples, sampleRate: processorTestRateHz, centerFrequency: processorTestReceiverHz)
}

private func processorTestChunk(_ input: IQBuffer, start: Int, count: Int) -> IQBuffer {
    IQBuffer(
        samples: Array(input.samples[(start * 2)..<((start + count) * 2)]),
        sampleRate: input.sampleRate,
        centerFrequency: input.centerFrequency,
        firstSampleIndex: UInt64(start)
    )
}

private func processorTestToneAmplitude(_ samples: [Float], frequencyHz: Double) -> Double {
    guard !samples.isEmpty else { return 0 }
    let coefficient = 2 * cos(2 * Double.pi * frequencyHz / 48_000)
    var previous = 0.0
    var previousPrevious = 0.0
    for sample in samples {
        let current = Double(sample) + coefficient * previous - previousPrevious
        previousPrevious = previous
        previous = current
    }
    let power = previous * previous + previousPrevious * previousPrevious - coefficient * previous * previousPrevious
    return 2 * sqrt(max(power, 0)) / Double(samples.count)
}

private func processorTestDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("ChromaSDR-ReceiverProcessorTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

public func receiverProcessorTests() -> [TestCase] {
    let firstID = processorTestID(1)
    let secondID = processorTestID(2)
    return [
        TestCase(name: "receiver processor routes only the selected slice through one renderer") {
            let first = processorTestSlice(firstID, offsetHz: 20_000)
            let second = processorTestSlice(secondID, offsetHz: -25_000)
            var set = try processorTestSet([first, second], selectedSliceID: firstID)
            let renderer = ProcessorTestRenderer()
            let processor = try ReceiverProcessor(set, fftSize: 512, renderer: renderer, maximumPendingFrames: 48_000)
            await processor.configure(mode: .am, squelchDBFS: -85, audioEnabled: true, volume: 1)
            let input = processorTestMix([
                processorTestAM(count: 96_000, carrierOffsetHz: 20_000, modulationHz: 700),
                processorTestAM(count: 96_000, carrierOffsetHz: -25_000, modulationHz: 1_200)
            ])
            let firstSnapshot = try await processor.process(input)
            try expectEqual(firstSnapshot.selectedSliceID, firstID)
            try expectEqual(renderer.starts, 1, "The two-slice bank created more than one renderer")
            try expectEqual(renderer.scheduledBuffers.count, 1, "A nonselected slice reached the renderer")
            let firstAudio = try requireProcessorAudio(renderer.buffers)
            try expect(processorTestToneAmplitude(Array(firstAudio.samples.dropFirst(9_600)), frequencyHz: 700) > 0.1)
            try expect(processorTestToneAmplitude(Array(firstAudio.samples.dropFirst(9_600)), frequencyHz: 1_200) < 0.01)

            try set.select(id: secondID)
            _ = try await processor.applyVFOSet(set, audioEnabled: true, volume: 1)
            let secondSnapshot = try await processor.process(input)
            try expectEqual(secondSnapshot.selectedSliceID, secondID)
            try expectEqual(renderer.scheduledBuffers.count, 2)
            let secondAudio = try requireProcessorAudio(renderer.buffers)
            try expect(processorTestToneAmplitude(Array(secondAudio.samples.dropFirst(9_600)), frequencyHz: 1_200) > 0.1)
            try expect(processorTestToneAmplitude(Array(secondAudio.samples.dropFirst(9_600)), frequencyHz: 700) < 0.01)
        },
        TestCase(name: "receiver processor selection finalizes WAV and flushes stale audio completions") {
            let first = processorTestSlice(firstID, offsetHz: 20_000)
            let second = processorTestSlice(secondID, offsetHz: -25_000)
            var set = try processorTestSet([first, second], selectedSliceID: firstID)
            let directory = try processorTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let renderer = ProcessorTestRenderer()
            let processor = try ReceiverProcessor(set, fftSize: 512, renderer: renderer, maximumPendingFrames: 48_000)
            await processor.configure(mode: .am, squelchDBFS: -85, audioEnabled: true, volume: 1)
            let configuration = ReceiverConfiguration(centerFrequency: processorTestReceiverHz,
                                                      sampleRate: processorTestRateHz, demodulationMode: .am)
            try await processor.startAudioRecording(directory: directory, configuration: configuration,
                                                    deviceID: "simulation", volume: 1, slice: first)
            let input = processorTestMix([
                processorTestAM(count: 48_000, carrierOffsetHz: 20_000, modulationHz: 700),
                processorTestAM(count: 48_000, carrierOffsetHz: -25_000, modulationHz: 1_200)
            ])
            _ = try await processor.process(input)
            let oldPendingFrames = renderer.buffers.reduce(0) { $0 + $1.frameCount }
            try expect(oldPendingFrames > 0)

            try set.select(id: secondID)
            guard let url = try await processor.applyVFOSet(set, audioEnabled: true, volume: 1) else {
                throw TestFailure("Selection did not finalize the old WAV")
            }
            let metadataURL = url.deletingPathExtension().appendingPathExtension("json")
            let metadata = try JSONDecoder().decode(AudioRecorder.Metadata.self, from: Data(contentsOf: metadataURL))
            try expectEqual(metadata.selectedVFO?.sliceID, firstID)
            try expectEqual(metadata.selectedVFO?.tunedFrequencyHz, first.centerFrequencyHz)
            try expectEqual(metadata.selectedVFO?.mode, .am)
            try expectEqual(metadata.selectedVFO?.squelchDBFS, first.squelchDBFS)
            try expect(renderer.buffers.isEmpty, "Selection left the old slice queued")

            renderer.completeAbandoned()
            try await Task.sleep(for: .milliseconds(5))
            _ = try await processor.process(input)
            let newPendingFrames = renderer.buffers.reduce(0) { $0 + $1.frameCount }
            try expect(newPendingFrames > 0)
            let snapshot = await processor.audioSnapshot()
            try expectEqual(snapshot.pendingFrames, newPendingFrames, "A stale completion reduced the new generation")
        },
        TestCase(name: "receiver processor nonselected retune leaves selected audio bit-identical") {
            let first = processorTestSlice(firstID, offsetHz: 20_000)
            let second = processorTestSlice(secondID, offsetHz: -25_000, mode: .fm)
            var set = try processorTestSet([first, second], selectedSliceID: firstID)
            let renderer = ProcessorTestRenderer()
            let controlRenderer = ProcessorTestRenderer()
            let processor = try ReceiverProcessor(set, fftSize: 512, renderer: renderer, maximumPendingFrames: 48_000)
            let control = try ReceiverProcessor(set, fftSize: 512, renderer: controlRenderer, maximumPendingFrames: 48_000)
            await processor.configure(mode: .am, squelchDBFS: -85, audioEnabled: true, volume: 1)
            await control.configure(mode: .am, squelchDBFS: -85, audioEnabled: true, volume: 1)
            let input = processorTestMix([
                processorTestAM(count: 96_000, carrierOffsetHz: 20_000, modulationHz: 700),
                processorTestAM(count: 96_000, carrierOffsetHz: -25_000, modulationHz: 1_200)
            ])
            _ = try await processor.process(processorTestChunk(input, start: 0, count: 48_000))
            _ = try await control.process(processorTestChunk(input, start: 0, count: 48_000))
            var retuned = second
            retuned.centerFrequencyHz = processorTestReceiverHz - 20_000
            try set.update(retuned)
            _ = try await processor.applyVFOSet(set, audioEnabled: true, volume: 1)
            _ = try await processor.process(processorTestChunk(input, start: 48_000, count: 48_000))
            _ = try await control.process(processorTestChunk(input, start: 48_000, count: 48_000))
            try expectEqual(renderer.stops, 0, "Nonselected retune interrupted selected playback")
            try expectEqual(renderer.buffers.count, 2)
            try expectEqual(renderer.buffers[1].samples, controlRenderer.buffers[1].samples)
        },
        TestCase(name: "receiver processor raw slice stays silent while FFT video and clips run once") {
            let raw = processorTestSlice(firstID, offsetHz: 0, mode: .raw)
            let fm = processorTestSlice(secondID, offsetHz: -25_000, mode: .fm)
            let set = try processorTestSet([raw, fm], selectedSliceID: firstID)
            let renderer = ProcessorTestRenderer()
            let processor = try ReceiverProcessor(set, fftSize: 512, renderer: renderer)
            await processor.configure(mode: .raw, squelchDBFS: -85, audioEnabled: true, volume: 1)
            await processor.setClipThreshold(-100)
            let (stream, continuation) = AsyncStream<IQBuffer>.makeStream(bufferingPolicy: .bufferingNewest(4))
            await processor.setVideoOutput(continuation)
            let input = processorTestMix([
                processorTestAM(count: 48_000, carrierOffsetHz: 20_000, modulationHz: 700),
                processorTestAM(count: 48_000, carrierOffsetHz: -25_000, modulationHz: 1_200)
            ])
            let first = try await processor.process(input)
            let second = try await processor.process(input)
            continuation.finish()
            var iterator = stream.makeAsyncIterator()
            let firstVideo = await iterator.next()
            let secondVideo = await iterator.next()
            let endOfVideo = await iterator.next()
            try expectEqual(firstVideo?.samples, input.samples)
            try expectEqual(secondVideo?.samples, input.samples)
            try expect(endOfVideo == nil, "Raw input was fanned out to video more than once per buffer")
            try expectEqual(first.spectrum.binsDBFS.count, 512)
            try expectEqual(second.spectrum.binsDBFS.count, 512)
            try expectEqual(first.audioStatus, "Raw I/Q · audio off")
            try expectEqual(first.audioRMSDBFS, -.infinity)
            try expectEqual(renderer.starts, 0)
            try expect(renderer.scheduledBuffers.isEmpty)
            guard case .success(let clips)? = second.clip else { throw TestFailure("Raw clip trigger did not fire once") }
            try expectEqual(clips.map(\.count), [9_600, 38_400])
        },
        TestCase(name: "receiver processor selected VFO metadata preserves legacy sidecar decoding") {
            let directory = try processorTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let slice = processorTestSlice(firstID, offsetHz: 20_000, squelchDBFS: -91)
            let set = try processorTestSet([slice], selectedSliceID: firstID)
            let processor = try ReceiverProcessor(set, fftSize: 512, renderer: ProcessorTestRenderer())
            let configuration = ReceiverConfiguration(centerFrequency: processorTestReceiverHz,
                                                      sampleRate: processorTestRateHz, demodulationMode: .am)
            try await processor.startAudioRecording(directory: directory, configuration: configuration,
                                                    deviceID: "simulation", volume: 0, slice: slice)
            let input = processorTestAM(count: 48_000, carrierOffsetHz: 20_000, modulationHz: 700)
            _ = try await processor.process(input)
            guard let url = try await processor.endAudioRecording() else { throw TestFailure("WAV URL missing") }
            let metadataURL = url.deletingPathExtension().appendingPathExtension("json")
            var json = try JSONSerialization.jsonObject(with: Data(contentsOf: metadataURL)) as? [String: Any]
            try expect(json?.removeValue(forKey: "selectedVFO") != nil)
            let legacyData = try JSONSerialization.data(withJSONObject: json ?? [:])
            let legacy = try JSONDecoder().decode(AudioRecorder.Metadata.self, from: legacyData)
            try expect(legacy.selectedVFO == nil)
            try expectEqual(legacy.mode, .am)
            try expectEqual(legacy.squelchDBFS, -91)
            try expectEqual(legacy.centerFrequencyHz, processorTestReceiverHz)
        },
        TestCase(name: "receiver processor applies live audio DSP without replacing its slice bank") {
            let slice = processorTestSlice(firstID, offsetHz: 20_000)
            let set = try processorTestSet([slice], selectedSliceID: firstID)
            let renderer = ProcessorTestRenderer()
            let processor = try ReceiverProcessor(set, fftSize: 512, renderer: renderer, maximumPendingFrames: 48_000)
            await processor.configure(mode: .am, squelchDBFS: -85, audioEnabled: true, volume: 1)
            let input = processorTestAM(count: 48_000, carrierOffsetHz: 20_000, modulationHz: 5_000)
            _ = try await processor.process(processorTestChunk(input, start: 0, count: 24_000))
            let before = try requireProcessorAudio(renderer.buffers)
            try await processor.applyDSPConfiguration(
                audioDSPConfiguration: .init(lowPassHz: 1_000),
                iqCorrectionConfiguration: .init(),
                spectrumAnalyzerConfiguration: .init(),
                fftSize: 512,
                generation: 1
            )
            _ = try await processor.process(processorTestChunk(input, start: 24_000, count: 24_000))
            let after = try requireProcessorAudio(renderer.buffers)
            let beforeAmplitude = processorTestToneAmplitude(Array(before.samples.dropFirst(4_800)), frequencyHz: 5_000)
            let afterAmplitude = processorTestToneAmplitude(Array(after.samples.dropFirst(4_800)), frequencyHz: 5_000)
            try expect(beforeAmplitude > 0.05)
            try expect(afterAmplitude < beforeAmplitude * 0.2, "Live audio DSP configuration did not reach the bank")
            try expectEqual(renderer.stops, 0, "Audio DSP update reset playback")
        },
        TestCase(name: "receiver processor one-slice compatibility follows the input center and mode") {
            let processor = try ReceiverProcessor(fftSize: 512, mode: .am, squelchDBFS: -85)
            await processor.configure(mode: .am, squelchDBFS: -85, audioEnabled: false, volume: 0)
            let input = IQBuffer(
                samples: processorTestAM(count: 48_000, carrierOffsetHz: 0, modulationHz: 700).samples,
                sampleRate: processorTestRateHz,
                centerFrequency: 145_500_000
            )
            let snapshot = try await processor.process(input)
            try expect(snapshot.audioRMSDBFS > -40, "Compatibility initializer retained the default 100 MHz VFO")
            await processor.configure(mode: .raw, squelchDBFS: -85, audioEnabled: false, volume: 0)
            let raw = try await processor.process(input)
            try expectEqual(raw.audioStatus, "Raw I/Q · audio off")
            try expectEqual(raw.audioRMSDBFS, -.infinity)
        }
    ]
}

private func requireProcessorAudio(_ buffers: [ChromaSDRCore.AudioBuffer]) throws -> ChromaSDRCore.AudioBuffer {
    guard let buffer = buffers.last else { throw TestFailure("Selected slice did not reach the renderer") }
    return buffer
}
