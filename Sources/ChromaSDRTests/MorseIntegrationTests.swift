import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private final class MorseIntegrationRenderer: AudioOutputRendering, @unchecked Sendable {
    var isRunning = false
    func setVolume(_ volume: Float) {}
    func start() throws { isRunning = true }
    func schedule(_ buffer: ChromaSDRCore.AudioBuffer, completion: @escaping @Sendable () -> Void) throws {
        completion()
    }
    func stop() { isRunning = false }
}

private final class MorseIntegrationGate: @unchecked Sendable {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var opened = false
    private var entries = 0

    func block() {
        lock.lock()
        let shouldWait = !opened
        if shouldWait { entries += 1 }
        lock.unlock()
        if shouldWait { release.wait() }
    }

    var entryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    func waitUntilEntered() async throws {
        for _ in 0..<2_000 {
            if entryCount > 0 { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw TestFailure("Morse decoder did not enter its gate")
    }

    func open() {
        lock.lock()
        opened = true
        lock.unlock()
        release.signal()
    }
}

private final class MorseIntegrationTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private var maximumActive = 0
    private var sampleCounts: [Int] = []
    private var resetCount = 0

    func begin() {
        lock.lock()
        active += 1
        maximumActive = max(maximumActive, active)
        lock.unlock()
    }

    func end() {
        lock.lock()
        active -= 1
        lock.unlock()
    }

    func record(_ count: Int) {
        lock.lock()
        sampleCounts.append(count)
        lock.unlock()
    }

    func recordReset() {
        lock.lock()
        resetCount += 1
        lock.unlock()
    }

    var snapshot: (active: Int, maximumActive: Int, sampleCounts: [Int], resets: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (active, maximumActive, sampleCounts, resetCount)
    }
}

private final class MorseIntegrationAudioTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var buffers: [AudioBuffer] = []

    func record(_ buffer: AudioBuffer) {
        lock.lock()
        buffers.append(buffer)
        lock.unlock()
    }

    var recorded: [AudioBuffer] {
        lock.lock()
        defer { lock.unlock() }
        return buffers
    }
}

private struct MorseIntegrationGatedTask: DecoderTask {
    let id = "morse"
    let gate: MorseIntegrationGate
    let trace: MorseIntegrationTrace
    let receiver: MorseReceiver

    init(gate: MorseIntegrationGate, trace: MorseIntegrationTrace) throws {
        self.gate = gate
        self.trace = trace
        receiver = try MorseReceiver()
    }

    func inputByteCount(_ input: AudioBuffer) -> Int {
        input.samples.count * MemoryLayout<Float>.stride
    }

    func decode(_ input: AudioBuffer, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> [MorseMessage] {
        trace.begin()
        defer { trace.end() }
        progress(DecoderProgress(fraction: 0))
        gate.block()
        trace.record(input.samples.count)
        let messages = receiver.process(input) { progress(DecoderProgress(fraction: $0)) }
        progress(DecoderProgress(fraction: 1))
        return messages
    }

    func reset() {
        trace.recordReset()
        receiver.reset()
    }
}

private struct MorseIntegrationGatedAX25Task: DecoderTask {
    let id = "ax25"
    let gate: MorseIntegrationGate
    let trace: MorseIntegrationTrace
    let audioTrace: MorseIntegrationAudioTrace?
    let receiver = AX25Receiver()

    init(gate: MorseIntegrationGate, trace: MorseIntegrationTrace, audioTrace: MorseIntegrationAudioTrace? = nil) {
        self.gate = gate
        self.trace = trace
        self.audioTrace = audioTrace
    }

    func inputByteCount(_ input: AudioBuffer) -> Int {
        input.samples.count * MemoryLayout<Float>.stride
    }

    func decode(_ input: AudioBuffer, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> [AX25Packet] {
        trace.begin()
        defer { trace.end() }
        progress(DecoderProgress(fraction: 0))
        gate.block()
        trace.record(input.samples.count)
        audioTrace?.record(input)
        let packets = receiver.process(input) { progress(DecoderProgress(fraction: $0)) }
        progress(DecoderProgress(fraction: 1))
        return packets
    }

    func reset() {
        trace.recordReset()
        receiver.reset()
    }
}

private struct MorseIntegrationRecordingTask: DecoderTask {
    let id: String
    let trace: MorseIntegrationAudioTrace
    let receiver: MorseReceiver

    init(id: String, trace: MorseIntegrationAudioTrace) throws {
        self.id = id
        self.trace = trace
        receiver = try MorseReceiver()
    }

    func inputByteCount(_ input: AudioBuffer) -> Int {
        input.samples.count * MemoryLayout<Float>.stride
    }

    func decode(_ input: AudioBuffer, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> [MorseMessage] {
        trace.record(input)
        progress(DecoderProgress(fraction: 0))
        let messages = receiver.process(input) { progress(DecoderProgress(fraction: $0)) }
        progress(DecoderProgress(fraction: 1))
        return messages
    }

    func reset() {
        receiver.reset()
    }
}

private struct MorseIntegrationRecordingPOCSAGTask: DecoderTask {
    let id = "pocsag"
    let trace: MorseIntegrationAudioTrace
    let receiver: POCSAGReceiver

    init(trace: MorseIntegrationAudioTrace) throws {
        self.trace = trace
        receiver = try POCSAGReceiver()
    }

    func inputByteCount(_ input: AudioBuffer) -> Int {
        input.samples.count * MemoryLayout<Float>.stride
    }

    func decode(_ input: AudioBuffer, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> [POCSAGMessage] {
        trace.record(input)
        progress(DecoderProgress(fraction: 0))
        let messages = receiver.process(input) { progress(DecoderProgress(fraction: $0)) }
        progress(DecoderProgress(fraction: 1))
        return messages
    }
}

private struct MorseIntegrationBurstTask: DecoderTask {
    let id = "morse"

    func inputByteCount(_ input: AudioBuffer) -> Int {
        input.samples.count * MemoryLayout<Float>.stride
    }

    func decode(_ input: AudioBuffer, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> [MorseMessage] {
        progress(DecoderProgress(fraction: 0))
        let messages = (0..<80).map { index in
            MorseMessage(
                text: "message \(index)",
                estimatedWordsPerMinute: 20,
                toneFrequencyHz: 600,
                sampleRange: UInt64(index)...UInt64(index)
            )
        }
        progress(DecoderProgress(fraction: 1))
        return messages
    }
}

private enum MorseIntegrationFixture {
    static let receiverHz = 100_500_000.0
    static let rateHz = 192_000.0

    static func slice(_ id: UUID, offsetHz: Double = 0, mode: DemodulationMode = .am) -> VFOSliceConfiguration {
        VFOSliceConfiguration(
            id: id,
            centerFrequencyHz: receiverHz + offsetHz,
            mode: mode,
            squelchDBFS: -100
        )
    }

    static func set(_ slices: [VFOSliceConfiguration], selectedSliceID: UUID) throws -> VFOSet {
        try VFOSet(
            slices: slices,
            selectedSliceID: selectedSliceID,
            receiverCenterFrequencyHz: receiverHz,
            sampleRateHz: rateHz
        )
    }

    static func audio(
               _ text: String,
        wordsPerMinute: Double = 20,
        toneFrequencyHz: Double = 600
    ) -> [Float] {
        MorseFixture.audio(
            text,
            wordsPerMinute: wordsPerMinute,
            toneFrequencyHz: toneFrequencyHz,
            trailingSamples: 4_800
        )
    }

    static func amIQ(_ audio: [Float], carrierOffsetHz: Double = 0) -> IQBuffer {
        let samplesPerAudioSample = Int(rateHz / MorseFixture.sampleRate)
        var samples = [Float](repeating: 0, count: audio.count * samplesPerAudioSample * 2)
        for index in 0..<(audio.count * samplesPerAudioSample) {
            let envelope = 0.5 + 0.35 * Double(audio[index / samplesPerAudioSample])
            let phase = 2 * Double.pi * carrierOffsetHz * Double(index) / rateHz
            samples[index * 2] = Float(envelope * cos(phase))
            samples[index * 2 + 1] = Float(envelope * sin(phase))
        }
        return IQBuffer(samples: samples, sampleRate: rateHz, centerFrequency: receiverHz)
    }

    static func constantIQ() -> IQBuffer {
        amIQ([Float](repeating: 0.2, count: 4_800))
    }

    static func mix(_ signals: [IQBuffer]) -> IQBuffer {
        let count = signals.map(\.samples.count).max() ?? 0
        var samples = [Float](repeating: 0, count: count)
        for signal in signals {
            for index in signal.samples.indices { samples[index] += signal.samples[index] }
        }
        return IQBuffer(samples: samples, sampleRate: rateHz, centerFrequency: receiverHz)
    }

    static func chunk(_ input: IQBuffer, start: Int, count: Int) -> IQBuffer {
        IQBuffer(
            samples: Array(input.samples[(start * 2)..<((start + count) * 2)]),
            sampleRate: input.sampleRate,
            centerFrequency: input.centerFrequency,
            firstSampleIndex: input.firstSampleIndex.map { $0 + UInt64(start) },
            discontinuity: start == 0 ? input.discontinuity : false
        )
    }
}

private func morseIntegrationJob(_ registry: DecoderRegistry, _ id: String) throws -> DecoderJobSnapshot {
    guard let job = registry.snapshot().jobs.first(where: { $0.decoderID == id }) else {
        throw TestFailure("Missing decoder snapshot for \(id)")
    }
    return job
}

private func morseIntegrationWaitForIdle(_ processor: ReceiverProcessor) async throws -> ReceiverMorseSnapshot {
    for _ in 0..<4_000 {
        let snapshot = await processor.morseSnapshot()
        if let job = snapshot.job {
            if job.activeJobID == nil, job.queuedJobID == nil, job.state != .queued, job.state != .running {
                return snapshot
            }
        } else {
            return snapshot
        }
        try await Task.sleep(for: .milliseconds(1))
    }
    throw TestFailure("Morse decoder registry did not become idle")
}

private func morseIntegrationProcess(
    _ processor: ReceiverProcessor,
    _ input: IQBuffer,
    chunkSize: Int = 16_384
) async throws -> ReceiverMorseSnapshot {
    for start in stride(from: 0, to: input.count, by: chunkSize) {
        let count = min(chunkSize, input.count - start)
        _ = try await processor.process(MorseIntegrationFixture.chunk(input, start: start, count: count))
        _ = try await morseIntegrationWaitForIdle(processor)
    }
    return await processor.morseSnapshot()
}

public func morseIntegrationTests() -> [TestCase] {
    [
        TestCase(name: "Morse integration registry routes audio through a typed serial receiver snapshot") {
            let receiver = try MorseReceiver()
            let task = try MorseDecoderTask(receiver: receiver)
            try expectEqual(task.id, "morse")
            let audio = MorseIntegrationFixture.audio("REGISTRY")
            let input = AudioBuffer(samples: audio, sampleRate: MorseDecoder.sampleRateHz)
            try expectEqual(task.inputByteCount(input), audio.count * MemoryLayout<Float>.stride)

            let registry = DecoderRegistry()
            try registry.register(task)
            _ = try registry.submit(input, decoderID: "morse")
            await registry.waitUntilIdle()
            let job = try morseIntegrationJob(registry, "morse")
            try expectEqual(job.state, .completed)
            try expectEqual(job.completedJobs, 1)
            guard let messages = job.output as? [MorseMessage] else {
                throw TestFailure("Missing typed Morse registry output")
            }
            try expectEqual(messages.map(\.text), ["REGISTRY"])
            try expectEqual(messages.first?.toneFrequencyHz, 600)
            try expect(messages.first?.sampleRange.lowerBound != nil)
            try expect(messages.allSatisfy { $0.sampleRange.lowerBound <= $0.sampleRange.upperBound })

            registry.reset(decoderID: "morse")
            await registry.waitUntilIdle()
            let reset = try morseIntegrationJob(registry, "morse")
            try expectEqual(reset.state, .idle)
            try expect(reset.output == nil)
        },
        TestCase(name: "Morse integration submits only selected slice audio to the registered decoder") {
            let firstID = UUID()
            let secondID = UUID()
            var set = try MorseIntegrationFixture.set(
                [MorseIntegrationFixture.slice(firstID, offsetHz: 20_000),
                 MorseIntegrationFixture.slice(secondID, offsetHz: -25_000)],
                selectedSliceID: firstID
            )
            let audioTrace = MorseIntegrationAudioTrace()
            let registry = DecoderRegistry()
            try registry.register(AX25DecoderTask())
            try registry.register(MorseIntegrationRecordingTask(id: "morse", trace: audioTrace))
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: MorseIntegrationRenderer(),
                maximumPendingFrames: 48_000,
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            let disabled = try await morseIntegrationProcess(
                processor,
                MorseIntegrationFixture.amIQ(MorseIntegrationFixture.audio("FIRST SELECTED"), carrierOffsetHz: 20_000)
            )
            try expect(!disabled.enabled)
            try expect(disabled.messages.isEmpty)
            try expectEqual(disabled.job?.completedJobs, 0)
            try expect(audioTrace.recorded.isEmpty)

            try await processor.setMorseEnabled(true)
            let input = MorseIntegrationFixture.mix([
                MorseIntegrationFixture.amIQ(MorseIntegrationFixture.audio("FIRST SELECTED"), carrierOffsetHz: 20_000),
                MorseIntegrationFixture.amIQ(MorseIntegrationFixture.audio("SECOND SELECTED"), carrierOffsetHz: -25_000)
            ])
            let first = try await morseIntegrationProcess(processor, input)
            let recorded = audioTrace.recorded
            try expect(recorded.allSatisfy { $0.sampleRate == 48_000 && $0.channelLayout == .mono })
            let replay = try MorseFixture.decode(recorded.flatMap(\.samples), chunkSize: 4_096)
            try expectEqual(replay.messages.map(\.text), ["FIRST SELECTED"])
            try expectEqual(
                first.messages.map(\.text),
                ["FIRST SELECTED"],
                "status=\(first.status) completed=\(first.job?.completedJobs ?? 0) error=\(first.error ?? "none")"
            )

            try set.select(id: secondID)
            _ = try await processor.applyVFOSet(set, audioEnabled: false, volume: 0)
            let cleared = await processor.morseSnapshot()
            try expect(cleared.messages.isEmpty)
            let second = try await morseIntegrationProcess(processor, input)
            try expectEqual(second.messages.map(\.text), ["SECOND SELECTED"])
        },
        TestCase(name: "Morse integration applies tone threshold and speed configuration changes") {
            let slice = MorseIntegrationFixture.slice(UUID())
            let set = try MorseIntegrationFixture.set([slice], selectedSliceID: slice.id)
            let processor = try ReceiverProcessor(set, fftSize: 512, renderer: MorseIntegrationRenderer())
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try expectEqual((await processor.morseSnapshot()).configuration, MorseConfiguration())
            try expectEqual((await processor.decoderSnapshot()).job?.decoderID, "ax25")
            try expectEqual((await processor.pocsagSnapshot()).job?.decoderID, "pocsag")
            try expectEqual((await processor.morseSnapshot()).job?.decoderID, "morse")
            try await processor.setMorseEnabled(true)

            let initial = try await morseIntegrationProcess(
                processor,
                MorseIntegrationFixture.amIQ(MorseIntegrationFixture.audio("DEFAULT"))
            )
            try expectEqual(initial.messages.map(\.text), ["DEFAULT"])

            let toneConfiguration = MorseConfiguration(
                toneFrequencyHz: 800,
                threshold: 0.04,
                minimumWordsPerMinute: 10,
                maximumWordsPerMinute: 30
            )
            try await processor.setMorseConfiguration(toneConfiguration)
            let configured = await processor.morseSnapshot()
            try expectEqual(configured.configuration, toneConfiguration)
            try expect(configured.messages.isEmpty)
            let directToneWhole = try MorseFixture.decode(
                MorseIntegrationFixture.audio("TONE 800", toneFrequencyHz: 800),
                configuration: toneConfiguration
            )
            try expectEqual(directToneWhole.messages.map(\.text), ["TONE 800"])
            let directTone = try MorseFixture.decode(
                MorseIntegrationFixture.audio("TONE 800", toneFrequencyHz: 800),
                configuration: toneConfiguration,
                chunkSize: 4_096
            )
            try expectEqual(directTone.messages.map(\.text), ["TONE 800"])
            let tone = try await morseIntegrationProcess(
                processor,
                MorseIntegrationFixture.amIQ(MorseIntegrationFixture.audio("TONE 800", toneFrequencyHz: 800))
            )
            try expectEqual(tone.messages.map(\.text), ["TONE 800"])

            let speedConfiguration = MorseConfiguration(
                toneFrequencyHz: 700,
                threshold: 0.08,
                minimumWordsPerMinute: 15,
                maximumWordsPerMinute: 35
            )
            try await processor.setMorseConfiguration(speedConfiguration)
            let speed = try await morseIntegrationProcess(
                processor,
                MorseIntegrationFixture.amIQ(MorseIntegrationFixture.audio("SPEED 25", wordsPerMinute: 25, toneFrequencyHz: 700))
            )
            try expectEqual(speed.messages.map(\.text), ["SPEED 25"])
            try expect(speed.messages.allSatisfy { $0.estimatedWordsPerMinute >= 15 && $0.estimatedWordsPerMinute <= 35 })

            do {
                try await processor.setMorseConfiguration(MorseConfiguration(toneFrequencyHz: 100))
                throw TestFailure("Expected invalid Morse tone rejection")
            } catch is MorseConfigurationError {}
            let rejected = await processor.morseSnapshot()
            try expectEqual(rejected.configuration, speedConfiguration)
            try expectEqual(rejected.messages.map(\.text), ["SPEED 25"])
        },
        TestCase(name: "Morse integration disable cancels in-flight work and rejects stale messages") {
            let slice = MorseIntegrationFixture.slice(UUID())
            let set = try MorseIntegrationFixture.set([slice], selectedSliceID: slice.id)
            let gate = MorseIntegrationGate()
            defer { gate.open() }
            let trace = MorseIntegrationTrace()
            let registry = DecoderRegistry()
            try registry.register(MorseIntegrationGatedTask(gate: gate, trace: trace))
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: MorseIntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setMorseEnabled(true)
            _ = try await processor.process(MorseIntegrationFixture.constantIQ())
            try await gate.waitUntilEntered()

            try await processor.setMorseEnabled(false)
            let disabled = await processor.morseSnapshot()
            try expect(!disabled.enabled)
            try expect(disabled.messages.isEmpty)
            try expectEqual(disabled.job?.state, .cancelled)
            try expect(disabled.job?.output == nil)

            gate.open()
            await registry.waitUntilIdle()
            let stale = await processor.morseSnapshot()
            try expect(stale.messages.isEmpty)
            try expectEqual(stale.job?.state, .idle)
            try expect(stale.job?.output == nil)
            let entries = gate.entryCount
            _ = try await processor.process(MorseIntegrationFixture.constantIQ())
            try expectEqual(gate.entryCount, entries)
            try expectEqual(trace.snapshot.maximumActive, 1)
        },
        TestCase(name: "Morse integration bounds message history and strips registry output from published jobs") {
            let slice = MorseIntegrationFixture.slice(UUID())
            let set = try MorseIntegrationFixture.set([slice], selectedSliceID: slice.id)
            let registry = DecoderRegistry()
            try registry.register(MorseIntegrationBurstTask())
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: MorseIntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setMorseEnabled(true)
            let snapshot = try await morseIntegrationProcess(processor, MorseIntegrationFixture.constantIQ())
            try expectEqual(snapshot.messages.count, 64)
            try expectEqual(snapshot.messages.first?.text, "message 16")
            try expectEqual(snapshot.messages.last?.text, "message 79")
            try expectEqual(snapshot.messages.last?.sampleRange.lowerBound, 79)
            try expect(snapshot.job?.output == nil)
        },
        TestCase(name: "Morse integration squelch gaps reset streaming state and preserve message history") {
            let slice = MorseIntegrationFixture.slice(UUID())
            let set = try MorseIntegrationFixture.set([slice], selectedSliceID: slice.id)
            let gate = MorseIntegrationGate()
            gate.open()
            let trace = MorseIntegrationTrace()
            let registry = DecoderRegistry()
            try registry.register(MorseIntegrationGatedTask(gate: gate, trace: trace))
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: MorseIntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setMorseEnabled(true)
            let beforeGap = try await morseIntegrationProcess(
                processor,
                MorseIntegrationFixture.amIQ(MorseIntegrationFixture.audio("BEFORE GAP"))
            )
            try expectEqual(beforeGap.messages.map(\.text), ["BEFORE GAP"])

            var squelched = set
            var squelchedSlice = squelched.slices[0]
            squelchedSlice.squelchDBFS = 20
            try squelched.update(squelchedSlice)
            _ = try await processor.applyVFOSet(squelched, audioEnabled: false, volume: 0)
            _ = try await processor.process(MorseIntegrationFixture.constantIQ())
            await registry.waitUntilIdle()
            try expectEqual(trace.snapshot.resets, 1)

            var restored = squelched
            var restoredSlice = restored.slices[0]
            restoredSlice.squelchDBFS = -100
            try restored.update(restoredSlice)
            _ = try await processor.applyVFOSet(restored, audioEnabled: false, volume: 0)
            let afterGap = try await morseIntegrationProcess(
                processor,
                MorseIntegrationFixture.amIQ(MorseIntegrationFixture.audio("AFTER GAP"))
            )
            try expectEqual(afterGap.messages.map(\.text), ["BEFORE GAP", "AFTER GAP"])
            try expectEqual(trace.snapshot.maximumActive, 1)
        },
        TestCase(name: "Morse integration configuration resets coalesce on one serial worker") {
            let slice = MorseIntegrationFixture.slice(UUID())
            let set = try MorseIntegrationFixture.set([slice], selectedSliceID: slice.id)
            let gate = MorseIntegrationGate()
            defer { gate.open() }
            let trace = MorseIntegrationTrace()
            let registry = DecoderRegistry()
            try registry.register(MorseIntegrationGatedTask(gate: gate, trace: trace))
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: MorseIntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setMorseEnabled(true)
            _ = try await processor.process(MorseIntegrationFixture.constantIQ())
            try await gate.waitUntilEntered()

            await processor.configure(mode: .raw, squelchDBFS: -100, audioEnabled: false, volume: 0)
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            var retuned = set
            var retunedSlice = retuned.slices[0]
            retunedSlice.centerFrequencyHz += 1_000
            try retuned.update(retunedSlice)
            _ = try await processor.applyVFOSet(retuned, audioEnabled: false, volume: 0)
            _ = try await processor.applyVFOSet(set, audioEnabled: false, volume: 0)
            try await processor.setMorseConfiguration(MorseConfiguration(toneFrequencyHz: 800))
            await processor.reset()

            try expectEqual(trace.snapshot.active, 1)
            try expectEqual(trace.snapshot.maximumActive, 1)
            try expectEqual(trace.snapshot.resets, 0)

            gate.open()
            await registry.waitUntilIdle()
            try expectEqual(trace.snapshot.maximumActive, 1)
            try expectEqual(trace.snapshot.resets, 1)
            try expectEqual(trace.snapshot.sampleCounts.count, 1)
            let reset = await processor.morseSnapshot()
            try expect(reset.enabled)
            try expect(reset.messages.isEmpty)
        },
        TestCase(name: "Morse integration supersession resets only lagging decoders alongside AX.25 and POCSAG") {
            let slice = MorseIntegrationFixture.slice(UUID())
            let set = try MorseIntegrationFixture.set([slice], selectedSliceID: slice.id)
            let ax25Gate = MorseIntegrationGate()
            defer { ax25Gate.open() }
            let ax25Trace = MorseIntegrationTrace()
            let pocsagTrace = MorseIntegrationTrace()
            let morseTrace = MorseIntegrationTrace()
            let ax25Audio = MorseIntegrationAudioTrace()
            let pocsagAudio = MorseIntegrationAudioTrace()
            let morseAudio = MorseIntegrationAudioTrace()
            let registry = DecoderRegistry()
            try registry.register(MorseIntegrationGatedAX25Task(gate: ax25Gate, trace: ax25Trace, audioTrace: ax25Audio))
            try registry.register(MorseIntegrationRecordingPOCSAGTask(trace: pocsagAudio))
            try registry.register(MorseIntegrationRecordingTask(id: "morse", trace: morseAudio))
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: MorseIntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setDecoderEnabled(true)
            try await processor.setPOCSAGEnabled(true)
            try await processor.setMorseEnabled(true)
            let input = MorseIntegrationFixture.constantIQ()

            _ = try await processor.process(input)
            try await ax25Gate.waitUntilEntered()
            _ = try await processor.process(input)
            try expectEqual(pocsagTrace.snapshot.resets, 0)
            try expectEqual(morseTrace.snapshot.resets, 0)
            try expectEqual(try morseIntegrationJob(registry, "ax25").supersededInputs, 0)
            try expectEqual(try morseIntegrationJob(registry, "pocsag").supersededInputs, 1)
            try expectEqual(try morseIntegrationJob(registry, "morse").supersededInputs, 1)

            ax25Gate.open()
            await registry.waitUntilIdle()
            try expectEqual(ax25Trace.snapshot.sampleCounts, [4_800, 4_800])
            try expectEqual(ax25Trace.snapshot.resets, 0)
            try expectEqual(pocsagAudio.recorded.count, 1)
            try expectEqual(morseAudio.recorded.count, 1)
            try expectEqual(morseAudio.recorded.first?.samples.count, 4_800)
            try expectEqual(ax25Audio.recorded.count, 2)
            try expect(ax25Audio.recorded.allSatisfy { $0.sampleRate == 48_000 && $0.channelLayout == .mono })
            try expectEqual(ax25Trace.snapshot.maximumActive, 1)
            try expectEqual((await processor.morseSnapshot()).enabled, true)
        }
    ]
}
