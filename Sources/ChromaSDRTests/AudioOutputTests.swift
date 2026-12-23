import AVFoundation
import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private final class FakeAudioRenderer: AudioOutputRendering, @unchecked Sendable {
    private struct Pending {
        let buffer: ChromaSDRCore.AudioBuffer
        let completion: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var running = false
    private var volume: Float = 0
    private var startCount = 0
    private var startLayouts: [ChromaSDRCore.AudioChannelLayout] = []
    private var startSampleRates: [Double] = []
    private var stopCount = 0
    private var startError: Error?
    private var scheduleError: Error?
    private var pending: [Pending] = []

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

    var startCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return startCount
    }

    var stopCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return stopCount
    }

    var scheduledFrames: Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.reduce(0) { $0 + $1.buffer.frameCount }
    }

    var buffers: [ChromaSDRCore.AudioBuffer] {
        lock.lock()
        defer { lock.unlock() }
        return pending.map(\.buffer)
    }

    var channelLayouts: [ChromaSDRCore.AudioChannelLayout] {
        lock.lock()
        defer { lock.unlock() }
        return startLayouts
    }

    var sampleRates: [Double] {
        lock.lock()
        defer { lock.unlock() }
        return startSampleRates
    }

    func start() throws {
        try start(channelLayout: .mono, sampleRateHz: AudioOutput.sampleRateHz)
    }

    func setVolume(_ volume: Float) {
        lock.lock()
        defer { lock.unlock() }
        self.volume = volume
    }

    func start(channelLayout: ChromaSDRCore.AudioChannelLayout) throws {
        try start(channelLayout: channelLayout, sampleRateHz: AudioOutput.sampleRateHz)
    }

    func start(channelLayout: ChromaSDRCore.AudioChannelLayout, sampleRateHz: Double) throws {
        lock.lock()
        defer { lock.unlock() }
        startCount += 1
        startLayouts.append(channelLayout)
        startSampleRates.append(sampleRateHz)
        if let startError {
            self.startError = nil
            throw startError
        }
        running = true
    }

    func schedule(_ buffer: ChromaSDRCore.AudioBuffer, completion: @escaping @Sendable () -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        if let scheduleError {
            self.scheduleError = nil
            throw scheduleError
        }
        pending.append(Pending(buffer: buffer, completion: completion))
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        running = false
        stopCount += 1
    }

    func failNextStart(_ error: Error) {
        lock.lock()
        defer { lock.unlock() }
        startError = error
    }

    func failNextSchedule(_ error: Error) {
        lock.lock()
        defer { lock.unlock() }
        scheduleError = error
    }

    func setRunning(_ running: Bool) {
        lock.lock()
        defer { lock.unlock() }
        self.running = running
    }

    @discardableResult
    func completeNext() -> Bool {
        lock.lock()
        let next = pending.isEmpty ? nil : pending.removeFirst()
        lock.unlock()
        guard let next else { return false }
        next.completion()
        return true
    }
}

private func audioTone(count: Int = 960, amplitude: Float = 0.5) -> ChromaSDRCore.AudioBuffer {
    let samples = (0..<count).map { index in
        amplitude * Float(sin(2 * Double.pi * 1_000 * Double(index) / 48_000))
    }
    return ChromaSDRCore.AudioBuffer(samples: samples, sampleRate: 48_000)
}

private func stereoFixture(frameCount: Int) -> ChromaSDRCore.AudioBuffer {
    let samples = (0..<frameCount).flatMap { frame -> [Float] in
        [Float(frame) / 10, -Float(frame) / 10]
    }
    return ChromaSDRCore.AudioBuffer(samples: samples, sampleRate: 48_000, channelLayout: .stereo)
}

private func waitForPendingFrames(_ output: AudioOutput, expected: Int) async throws {
    for _ in 0..<500 {
        if await output.snapshot().pendingFrames == expected { return }
        try await Task.sleep(for: .milliseconds(1))
    }
    throw TestFailure("Audio pending frames did not become \(expected).")
}

private func rmsDBFS(_ samples: [Float]) -> Double {
    guard !samples.isEmpty else { return -.infinity }
    let power = samples.reduce(0.0) { $0 + Double($1 * $1) } / Double(samples.count)
    return 10 * log10(max(power, 1e-24))
}

private func audioTestDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ChromaSDR-AudioTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

public func audioOutputTests() -> [TestCase] {
    [
        TestCase(name: "audio output start mute volume and stop are observable") {
            let renderer = FakeAudioRenderer()
            let output = AudioOutput(renderer: renderer)
            let initial = await output.snapshot()
            try expectEqual(initial.state, .off)
            try expect(!initial.isRunning)
            try expectEqual(initial.outputSampleRateHz, 48_000)

            await output.start(volume: 0.7)
            let started = await output.snapshot()
            try expectEqual(started.state, .on)
            try expect(started.isRunning)
            try expectEqual(started.status, "Audio on")
            try expectEqual(renderer.lastVolume, 0.7)
            try expectEqual(renderer.startCalls, 1)
            try expectEqual(renderer.sampleRates, [48_000])

            await output.setVolume(.nan)
            try expectEqual(renderer.lastVolume, 0)
            await output.setVolume(2)
            try expectEqual(renderer.lastVolume, 1)
            await output.setVolume(-1)
            try expectEqual(renderer.lastVolume, 0)

            await output.setMuted(true)
            let muted = await output.snapshot()
            try expectEqual(muted.state, .muted)
            try expect(!muted.isRunning)
            try expect(renderer.stopCalls >= 1)

            await output.setMuted(false)
            let resumed = await output.snapshot()
            try expect(resumed.isRunning)
            await output.stop()
            let stopped = await output.snapshot()
            try expectEqual(stopped.state, .off)
            try expect(!stopped.isRunning)
        },
        TestCase(name: "audio output bounds pending frames and drops late buffers") {
            let renderer = FakeAudioRenderer()
            let output = AudioOutput(renderer: renderer, maximumPendingFrames: 4)
            await output.start()
            await output.append(audioTone(count: 4))
            await output.append(audioTone(count: 1))

            let snapshot = await output.snapshot()
            try expectEqual(snapshot.pendingFrames, 4)
            try expectEqual(snapshot.pendingMilliseconds, 4_000.0 / 48_000)
            try expectEqual(snapshot.droppedFrames, 1)
            try expectEqual(snapshot.submittedFrames, 4)
            try expectEqual(snapshot.completedFrames, 0)
            try expectEqual(renderer.scheduledFrames, 4)
        },
        TestCase(name: "audio output sustains low-rate IQ blocks with delayed playback callbacks") {
            for rate in AudioOutput.supportedOutputSampleRatesHz {
                for iqRate in [225_001.0, 240_000.0] {
                    let renderer = FakeAudioRenderer()
                    let output = AudioOutput(renderer: renderer)
                    await output.start(channelLayout: .stereo, outputSampleRateHz: rate)
                    var iqFrames = 0
                    var pcmFrames = 0
                    var completed = 0
                    for count in [32_768, 32_768, 16_384, 32_768, 31_987, 32_768, 32_768] {
                        // The new block arrives while the device still owes 35 ms of playback.
                        let due = Int(Double(pcmFrames) * rate / 48_000 - 0.035 * rate)
                        while let next = renderer.buffers.first, completed + next.frameCount <= due {
                            completed += next.frameCount
                            try expect(renderer.completeNext())
                        }
                        try await waitForPendingFrames(output, expected: renderer.scheduledFrames)
                        iqFrames += count
                        let nextPCMFrames = Int(ceil(Double(iqFrames) * 48_000 / iqRate))
                        let frames = nextPCMFrames - pcmFrames
                        let samples = (0..<frames).flatMap { _ in [Float(0.5), Float(-0.25)] }
                        await output.append(ChromaSDRCore.AudioBuffer(
                            samples: samples, sampleRate: 48_000, channelLayout: .stereo
                        ))
                        pcmFrames = nextPCMFrames
                        let snapshot = await output.snapshot()
                        try expectEqual(snapshot.droppedFrames, 0)
                        try expect(snapshot.pendingMilliseconds <= 250)
                        try expectEqual(snapshot.completedFrames, UInt64(completed))
                        try expectEqual(snapshot.pendingFrames, renderer.scheduledFrames)
                        try expectNear(Double(snapshot.submittedFrames), Double(pcmFrames) * rate / 48_000,
                                       tolerance: 1.01)
                        try expect(renderer.buffers.allSatisfy {
                            $0.channelLayout == .stereo && $0.samples.prefix(2).elementsEqual([0.5, -0.25])
                        })
                    }
                    while renderer.completeNext() {}
                    try await waitForPendingFrames(output, expected: 0)
                    let final = await output.snapshot()
                    try expectEqual(final.submittedFrames, final.completedFrames)
                }
            }
        },
        TestCase(name: "audio output live budget remains 250 ms when playback stalls") {
            for rate in AudioOutput.supportedOutputSampleRatesHz {
                let renderer = FakeAudioRenderer()
                let output = AudioOutput(renderer: renderer)
                await output.start(outputSampleRateHz: rate)
                await output.append(audioTone(count: 6_991))
                let first = await output.snapshot()
                try expect(first.submittedFrames > 0)
                try expect(renderer.buffers.allSatisfy { $0.frameCount <= Int(rate / 50) })
                await output.append(audioTone(count: 6_990))
                let stalled = await output.snapshot()
                try expectEqual(stalled.submittedFrames, first.submittedFrames)
                try expect(stalled.droppedFrames > 0)
                try expect(stalled.pendingMilliseconds <= 250)
                while renderer.completeNext() {}
                try await waitForPendingFrames(output, expected: 0)
                await output.append(audioTone(count: 6_991))
                let resumed = await output.snapshot()
                try expect(resumed.submittedFrames > first.submittedFrames)
                try expectEqual(resumed.droppedFrames, stalled.droppedFrames)
            }
        },
        TestCase(name: "audio output splits oversized buffers without dropping valid samples") {
            let renderer = FakeAudioRenderer()
            let output = AudioOutput(renderer: renderer, maximumPendingFrames: 4)
            await output.start()
            await output.append(audioTone(count: 10))
            let scheduled = await output.snapshot()
            try expectEqual(scheduled.pendingFrames, 10)
            try expectEqual(scheduled.submittedFrames, 10)
            try expectEqual(scheduled.droppedFrames, 0)
            try expectEqual(renderer.scheduledFrames, 10)
            for _ in 0..<3 { try expect(renderer.completeNext()) }
            try await waitForPendingFrames(output, expected: 0)
            let completed = await output.snapshot()
            try expectEqual(completed.completedFrames, 10)
        },
        TestCase(name: "audio output admits one long offline buffer at each speaker rate") {
            for rate in AudioOutput.supportedOutputSampleRatesHz {
                let renderer = FakeAudioRenderer()
                let output = AudioOutput(renderer: renderer)
                await output.start(outputSampleRateHz: rate)
                let buffer = audioTone(count: 19_200)
                await output.append(buffer)
                let first = await output.snapshot()
                try expectNear(first.pendingMilliseconds, 400, tolerance: 0.03)
                try expectEqual(first.droppedFrames, 0)
                try expectEqual(renderer.scheduledFrames, first.pendingFrames)
                try expect(renderer.buffers.allSatisfy { $0.frameCount <= Int(rate / 50) })
                await output.append(buffer)
                let held = await output.snapshot()
                try expectEqual(held.submittedFrames, first.submittedFrames)
                try expect(held.droppedFrames > 0)
                while renderer.completeNext() {}
                try await waitForPendingFrames(output, expected: 0)
                try expectEqual(await output.snapshot().completedFrames, first.submittedFrames)
            }
        },
        TestCase(name: "audio output splits and schedules stereo on frame boundaries") {
            let renderer = FakeAudioRenderer()
            let output = AudioOutput(renderer: renderer, maximumPendingFrames: 4)
            await output.start(volume: 1, channelLayout: .stereo)
            try expectEqual(renderer.channelLayouts, [.stereo])
            let buffer = stereoFixture(frameCount: 10)
            await output.append(buffer)

            let scheduled = await output.snapshot()
            try expectEqual(scheduled.channelLayout, .stereo)
            try expectEqual(scheduled.pendingFrames, 10)
            try expectEqual(scheduled.pendingMilliseconds, 10_000.0 / 48_000)
            try expectEqual(scheduled.submittedFrames, 10)
            try expectEqual(scheduled.droppedFrames, 0)
            let units = renderer.buffers
            try expectEqual(units.map(\.frameCount), [4, 4, 2])
            try expect(units.allSatisfy { $0.channelLayout == .stereo })
            try expectEqual(units.flatMap(\.samples), buffer.samples)
            for _ in 0..<3 { try expect(renderer.completeNext()) }
            try await waitForPendingFrames(output, expected: 0)
            let completed = await output.snapshot()
            try expectEqual(completed.completedFrames, 10)

            await output.append(ChromaSDRCore.AudioBuffer(samples: [0.25, -0.25], sampleRate: 48_000))
            try expectEqual(renderer.channelLayouts, [.stereo, .mono])
            let mono = await output.snapshot()
            try expectEqual(mono.channelLayout, .mono)
            try expectEqual(mono.pendingFrames, 2)
        },
        TestCase(name: "audio output rejects incomplete stereo frames") {
            let renderer = FakeAudioRenderer()
            let output = AudioOutput(renderer: renderer)
            await output.start()
            await output.append(ChromaSDRCore.AudioBuffer(samples: [0.1, 0.2, 0.3],
                                                         sampleRate: 48_000, channelLayout: .stereo))
            let snapshot = await output.snapshot()
            try expectEqual(snapshot.state, .unavailable)
            try expectEqual(snapshot.submittedFrames, 0)
            try expectEqual(snapshot.pendingFrames, 0)
            try expect(snapshot.lastError?.contains("complete mono or stereo frames") == true)
        },
        TestCase(name: "audio output queue admits high-rate IQ chunks within a separate memory budget") {
            try expect(AudioOutputQueueLimits.admitsIQFrames(65_536, pendingFrames: 0))
            try expect(AudioOutputQueueLimits.admitsIQFrames(65_536, pendingFrames: 196_608))
            try expect(AudioOutputQueueLimits.admitsIQFrames(1_048_576, pendingFrames: 0))
            try expect(!AudioOutputQueueLimits.admitsIQFrames(1_048_577, pendingFrames: 0))
            try expect(!AudioOutputQueueLimits.admitsIQFrames(1, pendingFrames: 1_048_576))
            try expectEqual(AudioOutputQueueLimits.maximumPendingPCMFrames, 48_000)
        },
        TestCase(name: "audio output completion releases capacity and updates counters") {
            let renderer = FakeAudioRenderer()
            let output = AudioOutput(renderer: renderer, maximumPendingFrames: 4)
            await output.start()
            await output.append(audioTone(count: 4))
            try expect(renderer.completeNext())
            try await waitForPendingFrames(output, expected: 0)

            await output.append(audioTone(count: 4))
            let snapshot = await output.snapshot()
            try expectEqual(snapshot.pendingFrames, 4)
            try expectEqual(snapshot.submittedFrames, 8)
            try expectEqual(snapshot.completedFrames, 4)
            try expectEqual(snapshot.droppedFrames, 0)
        },
        TestCase(name: "audio output ignores completions from stopped generations") {
            let renderer = FakeAudioRenderer()
            let output = AudioOutput(renderer: renderer)
            await output.start()
            await output.append(audioTone(count: 960))
            await output.stop()
            try expect(renderer.completeNext())
            try await Task.sleep(for: .milliseconds(5))
            let snapshot = await output.snapshot()
            try expectEqual(snapshot.pendingFrames, 0)
            try expectEqual(snapshot.completedFrames, 0)
        },
        TestCase(name: "audio output exposes start failures and retries after restart") {
            let renderer = FakeAudioRenderer()
            let output = AudioOutput(renderer: renderer)
            renderer.failNextStart(NSError(domain: "AudioOutputTests", code: 1,
                                           userInfo: [NSLocalizedDescriptionKey: "No output device"]))
            await output.start()
            let failed = await output.snapshot()
            try expectEqual(failed.state, .unavailable)
            try expectEqual(failed.lastError, "No output device")
            try expect(!failed.isRunning)

            await output.stop()
            await output.start()
            let recovered = await output.snapshot()
            try expectEqual(recovered.state, .on)
            try expect(recovered.lastError == nil)
            try expectEqual(renderer.startCalls, 2)
        },
        TestCase(name: "audio output restores capacity when scheduling fails") {
            let renderer = FakeAudioRenderer()
            let output = AudioOutput(renderer: renderer, maximumPendingFrames: 4)
            await output.start()
            renderer.failNextSchedule(NSError(domain: "AudioOutputTests", code: 2,
                                              userInfo: [NSLocalizedDescriptionKey: "Schedule failed"]))
            await output.append(audioTone(count: 4))
            let failed = await output.snapshot()
            try expectEqual(failed.state, .unavailable)
            try expectEqual(failed.lastError, "Schedule failed")
            try expectEqual(failed.pendingFrames, 0)
            try expectEqual(failed.submittedFrames, 0)
            try expect(!failed.isRunning)
        },
        TestCase(name: "audio output reports an unexpectedly stopped engine") {
            let renderer = FakeAudioRenderer()
            let output = AudioOutput(renderer: renderer)
            await output.start()
            renderer.setRunning(false)
            await output.append(audioTone())
            let snapshot = await output.snapshot()
            try expectEqual(snapshot.state, .unavailable)
            try expect(snapshot.lastError?.contains("engine stopped") == true)
            try expect(!snapshot.isRunning)
            try expectEqual(snapshot.submittedFrames, 0)
        },
        TestCase(name: "audio output rejects unsupported sample rates without throwing into the receiver") {
            let renderer = FakeAudioRenderer()
            let output = AudioOutput(renderer: renderer)
            await output.start()
            await output.append(ChromaSDRCore.AudioBuffer(samples: [0.1], sampleRate: 44_100))
            let snapshot = await output.snapshot()
            try expectEqual(snapshot.state, .unavailable)
            try expect(snapshot.lastError?.contains("48 kHz") == true)
            try expectEqual(snapshot.pendingFrames, 0)
        },
        TestCase(name: "audio output resamples and accounts frames at every supported rate and layout") {
            try expectEqual(AudioOutput.sampleRateHz, 48_000)
            try expectEqual(AudioOutput.supportedOutputSampleRatesHz, [44_100, 48_000, 96_000])
            let expectedFramesByRate: [Double: Int] = [44_100: 882, 48_000: 960, 96_000: 1_919]
            for sampleRateHz in AudioOutput.supportedOutputSampleRatesHz {
                for channelLayout in ChromaSDRCore.AudioChannelLayout.allCases {
                    guard let expectedFrames = expectedFramesByRate[sampleRateHz] else {
                        throw TestFailure("Missing output-frame expectation for \(sampleRateHz) Hz")
                    }
                    let renderer = FakeAudioRenderer()
                    let output = AudioOutput(renderer: renderer)
                    await output.start(volume: 1, channelLayout: channelLayout, outputSampleRateHz: sampleRateHz)
                    let samples: [Float] = (0..<960).flatMap { _ in
                        channelLayout == .mono ? [0.5] : [0.5, -0.25]
                    }
                    await output.append(ChromaSDRCore.AudioBuffer(
                        samples: samples,
                        sampleRate: 48_000,
                        channelLayout: channelLayout
                    ))

                    let scheduled = await output.snapshot()
                    try expectEqual(scheduled.outputSampleRateHz, sampleRateHz)
                    try expectEqual(scheduled.pendingFrames, expectedFrames)
                    try expectEqual(scheduled.pendingMilliseconds, Double(expectedFrames) * 1_000 / sampleRateHz)
                    try expectEqual(scheduled.submittedFrames, UInt64(expectedFrames))
                    try expectEqual(scheduled.completedFrames, 0)
                    try expectEqual(scheduled.droppedFrames, 0)
                    try expectEqual(renderer.sampleRates, [sampleRateHz])
                    guard let scheduledBuffer = renderer.buffers.first else {
                        throw TestFailure("No resampled buffer was scheduled")
                    }
                    try expectEqual(renderer.buffers.count, 1)
                    try expectEqual(scheduledBuffer.sampleRate, sampleRateHz)
                    try expectEqual(scheduledBuffer.channelLayout, channelLayout)
                    try expectEqual(scheduledBuffer.frameCount, expectedFrames)
                    for (index, sample) in scheduledBuffer.samples.enumerated() {
                        let expected: Float = channelLayout == .mono || index % 2 == 0 ? 0.5 : -0.25
                        try expectNear(Double(sample), Double(expected), tolerance: 1e-6)
                    }

                    try expect(renderer.completeNext())
                    try await waitForPendingFrames(output, expected: 0)
                    let completed = await output.snapshot()
                    try expectEqual(completed.completedFrames, UInt64(expectedFrames))
                    await output.stop()
                }
            }
        },
        TestCase(name: "audio output counts drops and pending milliseconds at the selected output rate") {
            let renderer = FakeAudioRenderer()
            let output = AudioOutput(renderer: renderer, maximumPendingFrames: 8)
            await output.start(outputSampleRateHz: 96_000)
            await output.append(audioTone(count: 4))
            await output.append(audioTone(count: 4))

            let snapshot = await output.snapshot()
            try expectEqual(snapshot.outputSampleRateHz, 96_000)
            try expectEqual(snapshot.pendingFrames, 7)
            try expectEqual(snapshot.pendingMilliseconds, 7_000.0 / 96_000)
            try expectEqual(snapshot.submittedFrames, 7)
            try expectEqual(snapshot.completedFrames, 0)
            try expectEqual(snapshot.droppedFrames, 8)
            try expectEqual(renderer.buffers.map(\.frameCount), [7])
            try expect(renderer.buffers.allSatisfy { $0.sampleRate == 96_000 })
            try expect(renderer.completeNext())
            try await waitForPendingFrames(output, expected: 0)
            try expectEqual(await output.snapshot().completedFrames, 7)
        },
        TestCase(name: "audio output rate changes reset resampling and invalidate old completions") {
            let renderer = FakeAudioRenderer()
            let output = AudioOutput(renderer: renderer)
            await output.start(outputSampleRateHz: 44_100)
            await output.append(ChromaSDRCore.AudioBuffer(samples: [0.25], sampleRate: 48_000))
            await output.configure(enabled: true, volume: 1, channelLayout: .mono, outputSampleRateHz: 96_000)

            let changed = await output.snapshot()
            try expectEqual(changed.outputSampleRateHz, 96_000)
            try expectEqual(changed.pendingFrames, 0)
            try expectEqual(changed.submittedFrames, 0)
            try expectEqual(changed.completedFrames, 0)
            try expectEqual(changed.droppedFrames, 0)
            try expectEqual(renderer.sampleRates, [44_100, 96_000])
            await output.append(ChromaSDRCore.AudioBuffer(samples: [0.75], sampleRate: 48_000))
            guard let restartedBuffer = renderer.buffers.last else {
                throw TestFailure("No buffer was scheduled after the rate change")
            }
            try expectEqual(restartedBuffer.sampleRate, 96_000)
            try expectEqual(restartedBuffer.samples, [0.75])

            try expect(renderer.completeNext())
            try await Task.sleep(for: .milliseconds(5))
            let staleCompletion = await output.snapshot()
            try expectEqual(staleCompletion.pendingFrames, 1)
            try expectEqual(staleCompletion.completedFrames, 0)
            try expect(renderer.completeNext())
            try await waitForPendingFrames(output, expected: 0)
            let completed = await output.snapshot()
            try expectEqual(completed.submittedFrames, 1)
            try expectEqual(completed.completedFrames, 1)
        },
        TestCase(name: "audio output rate changes reset cumulative frame counters") {
            let renderer = FakeAudioRenderer()
            let output = AudioOutput(renderer: renderer, maximumPendingFrames: 8)
            await output.start(outputSampleRateHz: 96_000)
            await output.append(audioTone(count: 4))
            await output.append(audioTone(count: 4))
            try expect(renderer.completeNext())
            try await waitForPendingFrames(output, expected: 0)
            let before = await output.snapshot()
            try expectEqual(before.submittedFrames, 7)
            try expectEqual(before.completedFrames, 7)
            try expectEqual(before.droppedFrames, 8)

            await output.configure(enabled: true, volume: 1, channelLayout: .mono, outputSampleRateHz: 44_100)
            let changed = await output.snapshot()
            try expectEqual(changed.outputSampleRateHz, 44_100)
            try expectEqual(changed.pendingFrames, 0)
            try expectEqual(changed.submittedFrames, 0)
            try expectEqual(changed.completedFrames, 0)
            try expectEqual(changed.droppedFrames, 0)

            await output.append(ChromaSDRCore.AudioBuffer(samples: [0.25], sampleRate: 48_000))
            let after = await output.snapshot()
            try expectEqual(after.submittedFrames, 1)
            try expectEqual(after.completedFrames, 0)
            try expectEqual(after.droppedFrames, 0)
        },
        TestCase(name: "audio output layout changes reset non-48 kHz resampling") {
            let renderer = FakeAudioRenderer()
            let output = AudioOutput(renderer: renderer)
            await output.start(channelLayout: .stereo, outputSampleRateHz: 44_100)
            await output.append(ChromaSDRCore.AudioBuffer(
                samples: [0.25, -0.5], sampleRate: 48_000, channelLayout: .stereo
            ))
            await output.append(ChromaSDRCore.AudioBuffer(samples: [0.75], sampleRate: 48_000))

            let snapshot = await output.snapshot()
            try expectEqual(snapshot.channelLayout, .mono)
            try expectEqual(snapshot.outputSampleRateHz, 44_100)
            try expectEqual(snapshot.pendingFrames, 1)
            try expectEqual(snapshot.submittedFrames, 2)
            try expectEqual(renderer.channelLayouts, [.stereo, .mono])
            try expectEqual(renderer.sampleRates, [44_100, 44_100])
            guard let restartedBuffer = renderer.buffers.last else {
                throw TestFailure("No mono buffer was scheduled after the layout change")
            }
            try expectEqual(restartedBuffer.channelLayout, .mono)
            try expectEqual(restartedBuffer.samples, [0.75])
        },
        TestCase(name: "audio output rejects invalid output rates and accepts a later valid configuration") {
            for sampleRateHz in [0.0, -44_100, 22_050, 192_000, Double.nan, Double.infinity] {
                let renderer = FakeAudioRenderer()
                let output = AudioOutput(renderer: renderer)
                await output.start(outputSampleRateHz: sampleRateHz)
                let failed = await output.snapshot()
                try expectEqual(failed.state, .unavailable)
                try expectEqual(failed.outputSampleRateHz, 48_000)
                try expectEqual(failed.pendingFrames, 0)
                try expectEqual(failed.submittedFrames, 0)
                try expect(failed.lastError?.contains("44.1, 48, or 96 kHz") == true)
                try expectEqual(renderer.startCalls, 0)

                await output.start(outputSampleRateHz: 96_000)
                let recovered = await output.snapshot()
                try expectEqual(recovered.state, .on)
                try expectEqual(recovered.outputSampleRateHz, 96_000)
                try expectEqual(renderer.sampleRates, [96_000])
            }
        },
        TestCase(name: "audio output retries a renderer start failure after valid reconfiguration") {
            let renderer = FakeAudioRenderer()
            let output = AudioOutput(renderer: renderer)
            renderer.failNextStart(NSError(domain: "AudioOutputTests", code: 3,
                                           userInfo: [NSLocalizedDescriptionKey: "Temporary start failure"]))
            await output.start(outputSampleRateHz: 44_100)
            let failed = await output.snapshot()
            try expectEqual(failed.state, .unavailable)
            try expectEqual(failed.lastError, "Temporary start failure")

            await output.start(outputSampleRateHz: 48_000)
            let recovered = await output.snapshot()
            try expectEqual(recovered.state, .on)
            try expectEqual(recovered.outputSampleRateHz, 48_000)
            try expect(recovered.lastError == nil)
            try expectEqual(renderer.startCalls, 2)
            try expectEqual(renderer.sampleRates, [44_100, 48_000])
        },
        TestCase(name: "audio output playback resampler maps duration and pitch across uneven chunks") {
            let samples = (0..<960).map { index in
                Float(0.5 * sin(2 * Double.pi * 1_000 * Double(index) / 48_000))
            }
            for (rate, expectedCount) in [(0.5, 1_919), (1.0, 960), (2.0, 480), (4.0, 240)] {
                let whole = PlaybackAudioResampler(rate: rate)
                try expectEqual(whole.outputFrameCount(inputFrameCount: samples.count), expectedCount)
                let wholeOutput = whole.process(samples)
                let split = PlaybackAudioResampler(rate: rate)
                var splitOutput: [Float] = []
                var start = 0
                for length in [1, 99, 260, 600] {
                    splitOutput.append(contentsOf: split.process(Array(samples[start..<(start + length)])))
                    start += length
                }
                try expectEqual(wholeOutput.count, expectedCount)
                try expectEqual(splitOutput.count, expectedCount)
                let maximumError = zip(wholeOutput, splitOutput).reduce(0.0) {
                    max($0, abs(Double($1.0 - $1.1)))
                }
                try expect(maximumError < 1e-6, "Chunk boundary error: \(maximumError)")
                var crossingFrames: [Int] = []
                for index in 1..<wholeOutput.count where wholeOutput[index - 1] < 0 && wholeOutput[index] >= 0 {
                    crossingFrames.append(index)
                }
                guard let firstCrossing = crossingFrames.first, let lastCrossing = crossingFrames.last else {
                    throw TestFailure("Tone crossings missing")
                }
                try expect(crossingFrames.count >= 10)
                let averageFramesPerCycle = Double(lastCrossing - firstCrossing)
                    / Double(crossingFrames.count - 1)
                try expectNear(averageFramesPerCycle, 48 / rate, tolerance: 0.001)
            }
        },
        TestCase(name: "audio output playback resampler preserves independent stereo channels") {
            let left = (0..<960).map { Float(0.5 * sin(2 * Double.pi * 1_000 * Double($0) / 48_000)) }
            let right = (0..<960).map { Float(0.25 * sin(2 * Double.pi * 500 * Double($0) / 48_000)) }
            let interleaved = zip(left, right).flatMap { [$0.0, $0.1] }
            for rate in [0.5, 1.0, 2.0, 4.0] {
                let whole = PlaybackAudioResampler(rate: rate)
                let wholeOutput = whole.process(ChromaSDRCore.AudioBuffer(
                    samples: interleaved, sampleRate: 48_000, channelLayout: .stereo
                ))
                let split = PlaybackAudioResampler(rate: rate)
                var splitOutput: [Float] = []
                var start = 0
                for frames in [1, 99, 260, 600] {
                    let end = start + frames
                    splitOutput.append(contentsOf: split.process(ChromaSDRCore.AudioBuffer(
                        samples: Array(interleaved[(start * 2)..<(end * 2)]),
                        sampleRate: 48_000, channelLayout: .stereo
                    )))
                    start = end
                }
                try expectEqual(wholeOutput.count % 2, 0)
                try expectEqual(splitOutput, wholeOutput)
                let wholeLeft = stride(from: 0, to: wholeOutput.count, by: 2).map { wholeOutput[$0] }
                let wholeRight = stride(from: 1, to: wholeOutput.count, by: 2).map { wholeOutput[$0] }
                try expectEqual(wholeLeft, PlaybackAudioResampler(rate: rate).process(left))
                try expectEqual(wholeRight, PlaybackAudioResampler(rate: rate).process(right))
            }
        },
        TestCase(name: "audio output recording worker drains ordered pre-volume PCM") {
            let directory = try audioTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let configuration = ReceiverConfiguration(sampleRate: 48_000)
            let writer = try AudioRecordingWriter(directoryURL: directory, configuration: configuration,
                                                  deviceID: "simulation", volume: 0)
            let first = IQBuffer(samples: [1, 0, 0, 1], sampleRate: 48_000,
                                 centerFrequency: 100e6, firstSampleIndex: 0)
            let second = IQBuffer(samples: [1, 0, 0, 1], sampleRate: 48_000,
                                  centerFrequency: 100e6, firstSampleIndex: 2)
            let third = IQBuffer(samples: [1, 0, 0, 1], sampleRate: 48_000,
                                 centerFrequency: 100e6, firstSampleIndex: 4)
            try writer.append(ChromaSDRCore.AudioBuffer(samples: [0.25, -0.25]), input: first)
            try writer.append(nil, input: second)
            try writer.append(ChromaSDRCore.AudioBuffer(samples: [0.5, -0.5]), input: third)
            guard let url = try await writer.finish() else { throw TestFailure("Recording URL missing") }
            let file = try AVAudioFile(forReading: url)
            try expectEqual(file.length, 6)
            guard let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 6) else {
                throw TestFailure("Cannot allocate WAV read buffer")
            }
            try file.read(into: pcm)
            let channel = pcm.floatChannelData?[0]
            try expectNear(Double(channel?[0] ?? 1), 0.25, tolerance: 0.001)
            try expectNear(Double(channel?[1] ?? 1), -0.25, tolerance: 0.001)
            try expectNear(Double(channel?[2] ?? 1), 0, tolerance: 0.001)
            try expectNear(Double(channel?[3] ?? 1), 0, tolerance: 0.001)
            try expectNear(Double(channel?[4] ?? 0), 0.5, tolerance: 0.001)
            try expectNear(Double(channel?[5] ?? 0), -0.5, tolerance: 0.001)
            let metadataURL = url.deletingPathExtension().appendingPathExtension("json")
            let metadata = try JSONDecoder().decode(AudioRecorder.Metadata.self, from: Data(contentsOf: metadataURL))
            try expectEqual(metadata.monitorVolumeAtStart, 0)
            try expectEqual(metadata.channelCount, 1)
            try expectEqual(metadata.frameCount, 6)
        },
        TestCase(name: "audio output recording worker writes stereo WFM frames and sidecar channels") {
            let directory = try audioTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let configuration = ReceiverConfiguration(sampleRate: 48_000, demodulationMode: .wfm)
            let writer = try AudioRecordingWriter(directoryURL: directory, configuration: configuration,
                                                  deviceID: "simulation", volume: 0, maximumPendingFrames: 6)
            let first = IQBuffer(samples: [1, 0, 0, 1], sampleRate: 48_000,
                                 centerFrequency: 100e6, firstSampleIndex: 0)
            let second = IQBuffer(samples: [1, 0, 0, 1], sampleRate: 48_000,
                                  centerFrequency: 100e6, firstSampleIndex: 2)
            let stereo = ChromaSDRCore.AudioBuffer(samples: [0.5, -0.25, -0.5, 0.25, 0.125, -0.125, 0, 0],
                                                   sampleRate: 48_000, channelLayout: .stereo)
            try writer.append(stereo, input: first)
            try writer.append(nil, input: second)
            guard let url = try await writer.finish() else { throw TestFailure("Recording URL missing") }
            let file = try AVAudioFile(forReading: url)
            try expectEqual(file.processingFormat.channelCount, 2)
            try expectEqual(file.length, 6)
            guard let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 6),
                  let channels = pcm.floatChannelData else { throw TestFailure("Cannot allocate WAV read buffer") }
            try file.read(into: pcm)
            for (frame, expected) in [(0, 0.5), (1, -0.5), (2, 0.125), (3, 0), (4, 0), (5, 0)] {
                try expectNear(Double(channels[0][frame]), expected, tolerance: 0.001)
            }
            for (frame, expected) in [(0, -0.25), (1, 0.25), (2, -0.125), (3, 0), (4, 0), (5, 0)] {
                try expectNear(Double(channels[1][frame]), expected, tolerance: 0.001)
            }
            let metadataURL = url.deletingPathExtension().appendingPathExtension("json")
            let metadata = try JSONDecoder().decode(AudioRecorder.Metadata.self, from: Data(contentsOf: metadataURL))
            try expectEqual(metadata.channelCount, 2)
            try expectEqual(metadata.frameCount, 6)
        },
        TestCase(name: "audio output recording worker rejects an oversized pending budget") {
            let directory = try audioTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let writer = try AudioRecordingWriter(directoryURL: directory, configuration: ReceiverConfiguration(sampleRate: 48_000),
                                                  deviceID: "simulation", volume: 0.5, maximumPendingFrames: 1)
            let input = IQBuffer(samples: [1, 0, 0, 1], sampleRate: 48_000, centerFrequency: 100e6)
            do {
                try writer.append(ChromaSDRCore.AudioBuffer(samples: [0.1, 0.2]), input: input)
                throw TestFailure("Expected the bounded recording queue to reject the buffer")
            } catch is TestFailure {
                throw TestFailure("Expected the bounded recording queue to reject the buffer")
            } catch {
                // Expected queue rejection.
            }
            _ = try await writer.finish()
        },
        TestCase(name: "audio output recording worker propagates disk format failures") {
            let directory = try audioTestDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let writer = try AudioRecordingWriter(directoryURL: directory, configuration: ReceiverConfiguration(sampleRate: 48_000),
                                                  deviceID: "simulation", volume: 0.5)
            let input = IQBuffer(samples: [1, 0], sampleRate: 96_000, centerFrequency: 100e6)
            try writer.append(nil, input: input)
            do {
                _ = try await writer.finish()
                throw TestFailure("Expected recording format failure")
            } catch is TestFailure {
                throw TestFailure("Expected recording format failure")
            } catch {
                // Expected worker failure.
            }
        },
        TestCase(name: "audio output offline engine graph renders nonzero PCM without hardware") {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1) else {
                throw TestFailure("Cannot create offline audio format")
            }
            let renderer = AVAudioEngineRenderer(manualRenderingFormat: format)
            let output = AudioOutput(renderer: renderer, maximumPendingFrames: 48_000)
            await output.start()
            await output.append(audioTone())
            let rendered = try renderer.renderOffline(frameCount: 4_096)
            await output.stop()
            try expect(rendered.contains { abs($0) > 0.1 },
                       "Offline graph rendered silence: frames=\(rendered.count) peak=\(rendered.map { abs($0) }.max() ?? -1) RMS=\(rmsDBFS(rendered))")
            try expect(rmsDBFS(Array(rendered.prefix(960))) > -20)
        },
        TestCase(name: "audio output offline engine graph renders interleaved stereo PCM") {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
                throw TestFailure("Cannot create offline stereo audio format")
            }
            let renderer = AVAudioEngineRenderer(manualRenderingFormat: format)
            let output = AudioOutput(renderer: renderer, maximumPendingFrames: 48_000)
            await output.start(volume: 1, channelLayout: .stereo)
            let samples = (0..<960).flatMap { _ in [Float(0.5), Float(-0.25)] }
            await output.append(ChromaSDRCore.AudioBuffer(samples: samples, sampleRate: 48_000, channelLayout: .stereo))
            let rendered = try renderer.renderOffline(frameCount: 960)
            await output.stop()
            try expectEqual(rendered.count, 1_920)
            for frame in 0..<960 {
                try expectNear(Double(rendered[frame * 2]), 0.5, tolerance: 0.001)
                try expectNear(Double(rendered[frame * 2 + 1]), -0.25, tolerance: 0.001)
            }
        },
        TestCase(name: "audio output offline engine renders every supported rate and layout") {
            let expectedFramesByRate: [Double: Int] = [44_100: 882, 48_000: 960, 96_000: 1_919]
            for sampleRateHz in AudioOutput.supportedOutputSampleRatesHz {
                for channelLayout in ChromaSDRCore.AudioChannelLayout.allCases {
                    guard let expectedFrames = expectedFramesByRate[sampleRateHz],
                          let format = AVAudioFormat(
                            standardFormatWithSampleRate: sampleRateHz,
                            channels: AVAudioChannelCount(channelLayout.channelCount)
                          ) else {
                        throw TestFailure("Cannot create \(sampleRateHz) Hz \(channelLayout) format")
                    }
                    let renderer = AVAudioEngineRenderer(manualRenderingFormat: format)
                    let output = AudioOutput(renderer: renderer, maximumPendingFrames: 48_000)
                    await output.start(volume: 1, channelLayout: channelLayout, outputSampleRateHz: sampleRateHz)
                    let samples: [Float] = (0..<960).flatMap { _ in
                        channelLayout == .mono ? [0.5] : [0.5, -0.25]
                    }
                    await output.append(ChromaSDRCore.AudioBuffer(
                        samples: samples,
                        sampleRate: 48_000,
                        channelLayout: channelLayout
                    ))
                    let scheduled = await output.snapshot()
                    try expectEqual(scheduled.outputSampleRateHz, sampleRateHz)
                    try expectEqual(scheduled.submittedFrames, UInt64(expectedFrames))
                    try expectEqual(renderer.outputSampleRateHz, sampleRateHz)

                    let rendered = try renderer.renderOffline(frameCount: expectedFrames)
                    try await waitForPendingFrames(output, expected: 0)
                    let completed = await output.snapshot()
                    try expectEqual(completed.completedFrames, UInt64(expectedFrames))
                    try expectEqual(rendered.count, expectedFrames * channelLayout.channelCount)
                    for (index, sample) in rendered.enumerated() {
                        let expected: Float = channelLayout == .mono || index % 2 == 0 ? 0.5 : -0.25
                        try expectNear(Double(sample), Double(expected), tolerance: 1e-5,
                                       "\(sampleRateHz) Hz \(channelLayout) sample \(index)")
                    }
                    await output.stop()
                }
            }
        },
        TestCase(name: "audio output manual rendering rejects a mismatched format rate and buffer rate") {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1) else {
                throw TestFailure("Cannot create offline audio format")
            }
            let renderer = AVAudioEngineRenderer(manualRenderingFormat: format)
            let output = AudioOutput(renderer: renderer)
            await output.start(outputSampleRateHz: 44_100)
            let failed = await output.snapshot()
            try expectEqual(failed.state, .unavailable)
            try expect(failed.lastError?.contains("sample rate") == true)
            try expect(!renderer.isRunning)
            try expectEqual(renderer.outputSampleRateHz, 48_000)
            await output.stop()

            guard let matchingFormat = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1) else {
                throw TestFailure("Cannot create 44.1 kHz offline audio format")
            }
            let matchingRenderer = AVAudioEngineRenderer(manualRenderingFormat: matchingFormat)
            try matchingRenderer.start(channelLayout: .mono, sampleRateHz: 44_100)
            var rejectedMismatchedBuffer = false
            do {
                try matchingRenderer.schedule(ChromaSDRCore.AudioBuffer(samples: [0.1], sampleRate: 48_000)) {}
            } catch {
                rejectedMismatchedBuffer = true
            }
            try expect(rejectedMismatchedBuffer)
            matchingRenderer.stop()
        },
        TestCase(name: "audio output completion waits for playback on hardware and rendering offline") {
            let hardware = AVAudioEngineRenderer(restorePersistedDevice: false)
            try expectEqual(hardware.bufferCompletionCallbackType, .dataPlayedBack)
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1) else {
                throw TestFailure("Cannot create offline audio format")
            }
            let offline = AVAudioEngineRenderer(restorePersistedDevice: false, manualRenderingFormat: format)
            try expectEqual(offline.bufferCompletionCallbackType, .dataRendered)
        },
    ]
}
