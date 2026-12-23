import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private final class DTMFIntegrationRenderer: AudioOutputRendering, @unchecked Sendable {
    var isRunning = false
    func setVolume(_ volume: Float) {}
    func start() throws { isRunning = true }
    func schedule(_ buffer: ChromaSDRCore.AudioBuffer, completion: @escaping @Sendable () -> Void) throws {
        completion()
    }
    func stop() { isRunning = false }
}

private final class DTMFIntegrationGate: @unchecked Sendable {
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
        for _ in 0..<4_000 {
            if entryCount > 0 { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw TestFailure("DTMF decoder did not enter its gate")
    }

    func open() {
        lock.lock()
        opened = true
        lock.unlock()
        release.signal()
    }
}

private final class DTMFIntegrationTrace: @unchecked Sendable {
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

private final class DTMFIntegrationAudioTrace: @unchecked Sendable {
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

private struct DTMFIntegrationGatedTask: DecoderTask {
    let id = "dtmf"
    let gate: DTMFIntegrationGate
    let trace: DTMFIntegrationTrace
    let receiver: DTMFReceiver

    init(gate: DTMFIntegrationGate, trace: DTMFIntegrationTrace) throws {
        self.gate = gate
        self.trace = trace
        receiver = try DTMFReceiver()
    }

    func inputByteCount(_ input: AudioBuffer) -> Int {
        input.samples.count * MemoryLayout<Float>.stride
    }

    func decode(_ input: AudioBuffer, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> [DTMFMessage] {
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

private struct DTMFIntegrationGatedAX25Task: DecoderTask {
    let id = "ax25"
    let gate: DTMFIntegrationGate
    let trace: DTMFIntegrationTrace
    let audioTrace: DTMFIntegrationAudioTrace?
    let receiver = AX25Receiver()

    init(gate: DTMFIntegrationGate, trace: DTMFIntegrationTrace, audioTrace: DTMFIntegrationAudioTrace? = nil) {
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

private struct DTMFIntegrationRecordingTask: DecoderTask {
    let id: String
    let trace: DTMFIntegrationAudioTrace
    let receiver: DTMFReceiver

    init(id: String, trace: DTMFIntegrationAudioTrace) throws {
        self.id = id
        self.trace = trace
        receiver = try DTMFReceiver()
    }

    func inputByteCount(_ input: AudioBuffer) -> Int {
        input.samples.count * MemoryLayout<Float>.stride
    }

    func decode(_ input: AudioBuffer, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> [DTMFMessage] {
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

private struct DTMFIntegrationRecordingPOCSAGTask: DecoderTask {
    let id = "pocsag"
    let trace: DTMFIntegrationAudioTrace
    let receiver: POCSAGReceiver

    init(trace: DTMFIntegrationAudioTrace) throws {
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

private struct DTMFIntegrationBurstTask: DecoderTask {
    let id = "dtmf"

    func inputByteCount(_ input: AudioBuffer) -> Int {
        input.samples.count * MemoryLayout<Float>.stride
    }

    func decode(_ input: AudioBuffer, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> [DTMFMessage] {
        progress(DecoderProgress(fraction: 0))
        var messages: [DTMFMessage] = []
        for index in 0..<80 {
            let range = UInt64(index)...UInt64(index)
            messages.append(DTMFMessage(
                digits: String(index),
                sampleRange: range,
                digitTimings: [DTMFDigitTiming(
                    digit: String(index).first ?? "?",
                    sampleRange: range,
                    durationSeconds: 0.07
                )]
            ))
        }
        progress(DecoderProgress(fraction: 1))
        return messages
    }
}

private enum DTMFIntegrationFixture {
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

    static func audio(_ text: String, leadingSamples: Int = 960, trailingSamples: Int = 16_800) -> [Float] {
        DTMFFixture.audio(text, leadingSamples: leadingSamples, trailingSamples: trailingSamples)
    }

    static func amIQ(
        _ audio: [Float],
        carrierOffsetHz: Double = 0,
        inputRateHz: Double = 192_000
    ) -> IQBuffer {
        let samplesPerAudioSample = Int(inputRateHz / DTMFFixture.sampleRate)
        var samples = [Float](repeating: 0, count: audio.count * samplesPerAudioSample * 2)
        for index in 0..<(audio.count * samplesPerAudioSample) {
            let envelope = 0.5 + 0.35 * Double(audio[index / samplesPerAudioSample])
            let phase = 2 * Double.pi * carrierOffsetHz * Double(index) / inputRateHz
            samples[index * 2] = Float(envelope * cos(phase))
            samples[index * 2 + 1] = Float(envelope * sin(phase))
        }
        return IQBuffer(samples: samples, sampleRate: inputRateHz, centerFrequency: receiverHz)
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

private func dtmfIntegrationJob(_ registry: DecoderRegistry, _ id: String) throws -> DecoderJobSnapshot {
    guard let job = registry.snapshot().jobs.first(where: { $0.decoderID == id }) else {
        throw TestFailure("Missing decoder snapshot for \(id)")
    }
    return job
}

private func dtmfIntegrationWaitForIdle(_ processor: ReceiverProcessor) async throws -> ReceiverDTMFSnapshot {
    for _ in 0..<8_000 {
        let snapshot = await processor.dtmfSnapshot()
        if let job = snapshot.job {
            if job.activeJobID == nil, job.queuedJobID == nil, job.state != .queued, job.state != .running {
                return snapshot
            }
        } else {
            return snapshot
        }
        try await Task.sleep(for: .milliseconds(1))
    }
    throw TestFailure("DTMF decoder registry did not become idle")
}

private func dtmfIntegrationProcess(
    _ processor: ReceiverProcessor,
    _ input: IQBuffer,
    chunkSize: Int = 16_384
) async throws -> ReceiverDTMFSnapshot {
    for start in stride(from: 0, to: input.count, by: chunkSize) {
        let count = min(chunkSize, input.count - start)
        _ = try await processor.process(DTMFIntegrationFixture.chunk(input, start: start, count: count))
        _ = try await dtmfIntegrationWaitForIdle(processor)
    }
    return await processor.dtmfSnapshot()
}

public func dtmfIntegrationTests() -> [TestCase] {
    [
        TestCase(name: "DTMF integration registry routes audio through a typed serial receiver snapshot") {
            let receiver = try DTMFReceiver()
            let task = try DTMFDecoderTask(receiver: receiver)
            try expectEqual(task.id, "dtmf")
            let audio = DTMFFixture.audio("123A")
            let input = AudioBuffer(samples: audio, sampleRate: DTMFDecoder.sampleRateHz)
            try expectEqual(task.inputByteCount(input), audio.count * MemoryLayout<Float>.stride)

            let registry = DecoderRegistry()
            try registry.register(task)
            _ = try registry.submit(input, decoderID: "dtmf")
            await registry.waitUntilIdle()
            let job = try dtmfIntegrationJob(registry, "dtmf")
            try expectEqual(job.state, .completed)
            try expectEqual(job.completedJobs, 1)
            guard let messages = job.output as? [DTMFMessage] else {
                throw TestFailure("Missing typed DTMF registry output")
            }
            try expectEqual(messages.map(\.digits), ["123A"])
            try expectEqual(messages.first?.digitTimings.count, 4)
            try expect(messages.allSatisfy { $0.sampleRange.lowerBound <= $0.sampleRange.upperBound })
            try expect(messages.allSatisfy { $0.digitTimings.allSatisfy { $0.durationSeconds > 0 } })

            registry.reset(decoderID: "dtmf")
            await registry.waitUntilIdle()
            let reset = try dtmfIntegrationJob(registry, "dtmf")
            try expectEqual(reset.state, .idle)
            try expect(reset.output == nil)
        },
        TestCase(name: "DTMF integration submits only selected slice audio to the registered decoder") {
            let firstID = UUID()
            let secondID = UUID()
            var set = try DTMFIntegrationFixture.set(
                [DTMFIntegrationFixture.slice(firstID, offsetHz: 20_000),
                 DTMFIntegrationFixture.slice(secondID, offsetHz: -25_000)],
                selectedSliceID: firstID
            )
            let audioTrace = DTMFIntegrationAudioTrace()
            let registry = DecoderRegistry()
            try registry.register(AX25DecoderTask())
            try registry.register(DTMFIntegrationRecordingTask(id: "dtmf", trace: audioTrace))
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: DTMFIntegrationRenderer(),
                maximumPendingFrames: 48_000,
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            let disabled = try await dtmfIntegrationProcess(
                processor,
                DTMFIntegrationFixture.amIQ(DTMFIntegrationFixture.audio("FIRST"), carrierOffsetHz: 20_000)
            )
            try expect(!disabled.enabled)
            try expect(disabled.messages.isEmpty)
            try expectEqual(disabled.job?.completedJobs, 0)
            try expect(audioTrace.recorded.isEmpty)

            try await processor.setDTMFEnabled(true)
            let input = DTMFIntegrationFixture.mix([
                DTMFIntegrationFixture.amIQ(DTMFIntegrationFixture.audio("123"), carrierOffsetHz: 20_000),
                DTMFIntegrationFixture.amIQ(DTMFIntegrationFixture.audio("ABC"), carrierOffsetHz: -25_000)
            ])
            let first = try await dtmfIntegrationProcess(processor, input)
            let recorded = audioTrace.recorded
            try expect(recorded.allSatisfy { $0.sampleRate == 48_000 && $0.channelLayout == .mono })
            let replay = try DTMFFixture.decode(recorded.flatMap(\.samples), chunkSize: 4_096)
            try expectEqual(replay.messages.map(\.digits).joined(), "123")
            try expectEqual(
                first.messages.map(\.digits).joined(),
                "123",
                "status=\(first.status) completed=\(first.job?.completedJobs ?? 0) error=\(first.error ?? "none")"
            )

            try set.select(id: secondID)
            _ = try await processor.applyVFOSet(set, audioEnabled: false, volume: 0)
            let cleared = await processor.dtmfSnapshot()
            try expect(cleared.messages.isEmpty)
            let second = try await dtmfIntegrationProcess(processor, input)
            try expectEqual(second.messages.map(\.digits).joined(), "ABC")
        },
        TestCase(name: "DTMF integration applies validated threshold twist and timing configuration changes") {
            let slice = DTMFIntegrationFixture.slice(UUID())
            let set = try DTMFIntegrationFixture.set([slice], selectedSliceID: slice.id)
            let processor = try ReceiverProcessor(set, fftSize: 512, renderer: DTMFIntegrationRenderer())
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            let initialSnapshot = await processor.dtmfSnapshot()
            try expectEqual(initialSnapshot.configuration, DTMFConfiguration())
            try expectEqual(initialSnapshot.job?.decoderID, "dtmf")
            try expectEqual((await processor.decoderSnapshot()).job?.decoderID, "ax25")
            try expectEqual((await processor.pocsagSnapshot()).job?.decoderID, "pocsag")
            try expectEqual((await processor.morseSnapshot()).job?.decoderID, "morse")
            try await processor.setDTMFEnabled(true)
            let initial = try await dtmfIntegrationProcess(processor, DTMFIntegrationFixture.amIQ(DTMFIntegrationFixture.audio("12345678")))
            try expectEqual(initial.messages.map(\.digits), ["12345678"])

            let configuration = DTMFConfiguration(
                               minimumWindowPower: 1e-5,
                               maximumTwistDB: 6,
                               minimumToneSeconds: 0.05,
                               minimumGapSeconds: 0.05,
                               maximumSequenceDigits: 2
            )
            try await processor.setDTMFConfiguration(configuration)
            let configured = await processor.dtmfSnapshot()
            try expectEqual(configured.configuration, configuration)
            try expect(configured.messages.isEmpty)
            let decoded = try await dtmfIntegrationProcess(processor, DTMFIntegrationFixture.amIQ(DTMFIntegrationFixture.audio("1234")))
            try expectEqual(decoded.messages.map(\.digits), ["12", "34"])
            try expectEqual(decoded.messages.flatMap(\.digitTimings).count, 4)

            do {
                try await processor.setDTMFConfiguration(DTMFConfiguration(maximumTwistDB: .nan))
                throw TestFailure("Expected invalid DTMF configuration rejection")
            } catch is DTMFConfigurationError {}
            let rejected = await processor.dtmfSnapshot()
            try expectEqual(rejected.configuration, configuration)
            try expectEqual(rejected.messages.map(\.digits), ["12", "34"])
        },
        TestCase(name: "DTMF integration disable cancels in-flight work and rejects stale messages") {
            let slice = DTMFIntegrationFixture.slice(UUID())
            let set = try DTMFIntegrationFixture.set([slice], selectedSliceID: slice.id)
            let gate = DTMFIntegrationGate()
            defer { gate.open() }
            let trace = DTMFIntegrationTrace()
            let registry = DecoderRegistry()
            try registry.register(DTMFIntegrationGatedTask(gate: gate, trace: trace))
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: DTMFIntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setDTMFEnabled(true)
            _ = try await processor.process(DTMFIntegrationFixture.constantIQ())
            try await gate.waitUntilEntered()

            try await processor.setDTMFEnabled(false)
            let disabled = await processor.dtmfSnapshot()
            try expect(!disabled.enabled)
            try expect(disabled.messages.isEmpty)
            try expectEqual(disabled.job?.state, .cancelled)
            try expect(disabled.job?.output == nil)

            gate.open()
            await registry.waitUntilIdle()
            let stale = await processor.dtmfSnapshot()
            try expect(stale.messages.isEmpty)
            try expectEqual(stale.job?.state, .idle)
            try expect(stale.job?.output == nil)
            let entries = gate.entryCount
            _ = try await processor.process(DTMFIntegrationFixture.constantIQ())
            try expectEqual(gate.entryCount, entries)
            try expectEqual(trace.snapshot.maximumActive, 1)
        },
        TestCase(name: "DTMF integration bounds sequence history and strips registry output from published jobs") {
            let slice = DTMFIntegrationFixture.slice(UUID())
            let set = try DTMFIntegrationFixture.set([slice], selectedSliceID: slice.id)
            let registry = DecoderRegistry()
            try registry.register(DTMFIntegrationBurstTask())
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: DTMFIntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setDTMFEnabled(true)
            let snapshot = try await dtmfIntegrationProcess(processor, DTMFIntegrationFixture.constantIQ())
            try expectEqual(snapshot.messages.count, 64)
            try expectEqual(snapshot.messages.first?.digits, "16")
            try expectEqual(snapshot.messages.last?.digits, "79")
            try expectEqual(snapshot.messages.last?.sampleRange.lowerBound, 79)
            try expect(snapshot.job?.output == nil)
        },
        TestCase(name: "DTMF integration squelch gaps reset streaming state and preserve sequence history") {
            let slice = DTMFIntegrationFixture.slice(UUID())
            let set = try DTMFIntegrationFixture.set([slice], selectedSliceID: slice.id)
            let gate = DTMFIntegrationGate()
            gate.open()
            let trace = DTMFIntegrationTrace()
            let registry = DecoderRegistry()
            try registry.register(DTMFIntegrationGatedTask(gate: gate, trace: trace))
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: DTMFIntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setDTMFEnabled(true)
            let beforeGap = try await dtmfIntegrationProcess(
                processor,
                DTMFIntegrationFixture.amIQ(DTMFIntegrationFixture.audio("123 456"))
            )
            try expectEqual(beforeGap.messages.map(\.digits).joined(), "123456")

            var squelched = set
            var squelchedSlice = squelched.slices[0]
            squelchedSlice.squelchDBFS = 20
            try squelched.update(squelchedSlice)
            _ = try await processor.applyVFOSet(squelched, audioEnabled: false, volume: 0)
            _ = try await processor.process(DTMFIntegrationFixture.constantIQ())
            await registry.waitUntilIdle()
            try expectEqual(trace.snapshot.resets, 1)

            var restored = squelched
            var restoredSlice = restored.slices[0]
            restoredSlice.squelchDBFS = -100
            try restored.update(restoredSlice)
            _ = try await processor.applyVFOSet(restored, audioEnabled: false, volume: 0)
            let afterGap = try await dtmfIntegrationProcess(
                processor,
                DTMFIntegrationFixture.amIQ(DTMFIntegrationFixture.audio("789"))
            )
            try expectEqual(afterGap.messages.map(\.digits).joined(), "123456789")
            try expectEqual(trace.snapshot.maximumActive, 1)
        },
        TestCase(name: "DTMF integration configuration resets coalesce on one serial worker") {
            let slice = DTMFIntegrationFixture.slice(UUID())
            let set = try DTMFIntegrationFixture.set([slice], selectedSliceID: slice.id)
            let gate = DTMFIntegrationGate()
            defer { gate.open() }
            let trace = DTMFIntegrationTrace()
            let registry = DecoderRegistry()
            try registry.register(DTMFIntegrationGatedTask(gate: gate, trace: trace))
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: DTMFIntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setDTMFEnabled(true)
            _ = try await processor.process(DTMFIntegrationFixture.constantIQ())
            try await gate.waitUntilEntered()

            await processor.configure(mode: .raw, squelchDBFS: -100, audioEnabled: false, volume: 0)
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            var retuned = set
            var retunedSlice = retuned.slices[0]
            retunedSlice.centerFrequencyHz += 1_000
            try retuned.update(retunedSlice)
            _ = try await processor.applyVFOSet(retuned, audioEnabled: false, volume: 0)
            _ = try await processor.applyVFOSet(set, audioEnabled: false, volume: 0)
            try await processor.setDTMFConfiguration(DTMFConfiguration(maximumSequenceDigits: 2))
            await processor.reset()

            try expectEqual(trace.snapshot.active, 1)
            try expectEqual(trace.snapshot.maximumActive, 1)
            try expectEqual(trace.snapshot.resets, 0)
            gate.open()
            await registry.waitUntilIdle()
            try expectEqual(trace.snapshot.maximumActive, 1)
            try expectEqual(trace.snapshot.resets, 1)
            try expectEqual(trace.snapshot.sampleCounts.count, 1)
            let reset = await processor.dtmfSnapshot()
            try expect(reset.enabled)
            try expect(reset.messages.isEmpty)
        },
        TestCase(name: "DTMF integration supersession resets only lagging decoders alongside AX.25 POCSAG and Morse") {
            let slice = DTMFIntegrationFixture.slice(UUID())
            let set = try DTMFIntegrationFixture.set([slice], selectedSliceID: slice.id)
            let ax25Gate = DTMFIntegrationGate()
            defer { ax25Gate.open() }
            let ax25Trace = DTMFIntegrationTrace()
            let morseTrace = DTMFIntegrationTrace()
            let ax25Audio = DTMFIntegrationAudioTrace()
            let pocsagAudio = DTMFIntegrationAudioTrace()
            let morseAudio = DTMFIntegrationAudioTrace()
            let dtmfAudio = DTMFIntegrationAudioTrace()
            let registry = DecoderRegistry()
            try registry.register(DTMFIntegrationGatedAX25Task(gate: ax25Gate, trace: ax25Trace, audioTrace: ax25Audio))
            try registry.register(DTMFIntegrationRecordingPOCSAGTask(trace: pocsagAudio))
            try registry.register(DTMFIntegrationRecordingTask(id: "morse", trace: morseAudio))
            try registry.register(DTMFIntegrationRecordingTask(id: "dtmf", trace: dtmfAudio))
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: DTMFIntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setDecoderEnabled(true)
            try await processor.setPOCSAGEnabled(true)
            try await processor.setMorseEnabled(true)
            try await processor.setDTMFEnabled(true)
            let input = DTMFIntegrationFixture.constantIQ()

            _ = try await processor.process(input)
            try await ax25Gate.waitUntilEntered()
            _ = try await processor.process(input)
            try expectEqual(morseTrace.snapshot.resets, 0)
            try expectEqual(try dtmfIntegrationJob(registry, "ax25").supersededInputs, 0)
            try expectEqual(try dtmfIntegrationJob(registry, "pocsag").supersededInputs, 1)
            try expectEqual(try dtmfIntegrationJob(registry, "morse").supersededInputs, 1)
            try expectEqual(try dtmfIntegrationJob(registry, "dtmf").supersededInputs, 1)

            ax25Gate.open()
            await registry.waitUntilIdle()
            try expectEqual(ax25Trace.snapshot.sampleCounts, [4_800, 4_800])
            try expectEqual(ax25Trace.snapshot.resets, 0)
            try expectEqual(pocsagAudio.recorded.count, 1)
            try expectEqual(morseAudio.recorded.count, 1)
            try expectEqual(morseAudio.recorded.first?.samples.count, 4_800)
            try expectEqual(dtmfAudio.recorded.count, 1)
            try expect(dtmfAudio.recorded.allSatisfy { $0.sampleRate == 48_000 && $0.channelLayout == .mono })
            try expectEqual(ax25Trace.snapshot.maximumActive, 1)
            try expectEqual((await processor.dtmfSnapshot()).enabled, true)
        },
        TestCase(name: "DTMF integration invalid mode rate and retune discard partial streaming state") {
            let slice = DTMFIntegrationFixture.slice(UUID())
            let set = try DTMFIntegrationFixture.set([slice], selectedSliceID: slice.id)
            let processor = try ReceiverProcessor(set, fftSize: 512, renderer: DTMFIntegrationRenderer())
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setDTMFEnabled(true)
            let partial = DTMFIntegrationFixture.amIQ(DTMFIntegrationFixture.audio("123", leadingSamples: 0))
            _ = try await processor.process(DTMFIntegrationFixture.chunk(partial, start: 0, count: 8_000))

            var rawSet = set
            var rawSlice = rawSet.slices[0]
            rawSlice.mode = .raw
            try rawSet.update(rawSlice)
            _ = try await processor.applyVFOSet(rawSet, audioEnabled: false, volume: 0)
            _ = try await processor.process(DTMFIntegrationFixture.constantIQ())
            let raw = await processor.dtmfSnapshot()
            try expect(raw.messages.isEmpty, "raw messages=\(raw.messages.map(\.digits)) status=\(raw.status)")
            try expectEqual(raw.status, "DTMF needs a demodulated VFO", "actual=\(raw.status)")

            _ = try await processor.applyVFOSet(set, audioEnabled: false, volume: 0)
            let retuned = try await dtmfIntegrationProcess(
                processor,
                DTMFIntegrationFixture.amIQ(DTMFIntegrationFixture.audio("9876"))
            )
            try expectEqual(retuned.messages.map(\.digits), ["9876"], "retuned=\(retuned.messages.map(\.digits)) status=\(retuned.status)")
            guard let retunedStart = retuned.messages.first?.sampleRange.lowerBound else {
                throw TestFailure("Missing retuned DTMF sample range")
            }
            // Leading fixture silence (960 samples) plus detector edge correction.
            try expect((950..<1_200).contains(retunedStart), "retuned start=\(retunedStart)")

            var faster = set
            faster = try VFOSet(
                slices: faster.slices,
                selectedSliceID: slice.id,
                receiverCenterFrequencyHz: DTMFIntegrationFixture.receiverHz,
                sampleRateHz: DTMFIntegrationFixture.rateHz * 2
            )
            _ = try await processor.applyVFOSet(faster, audioEnabled: false, volume: 0)
            let afterRateChange = try await dtmfIntegrationProcess(
                processor,
                DTMFIntegrationFixture.amIQ(
                    DTMFIntegrationFixture.audio("55"),
                    inputRateHz: DTMFIntegrationFixture.rateHz * 2
                )
            )
            try expectEqual(afterRateChange.messages.map(\.digits), ["55"], "afterRate=\(afterRateChange.messages.map(\.digits)) status=\(afterRateChange.status)")
            guard let rateStart = afterRateChange.messages.first?.sampleRange.lowerBound else {
                throw TestFailure("Missing rate-change DTMF sample range")
            }
            try expect((950..<1_200).contains(rateStart), "rate-change start=\(rateStart)")
            // Decimation filters differ by input rate, but both must restart near the fixture's first tone.
            try expect(abs(Int(rateStart) - Int(retunedStart)) <= 100, "retuned=\(retunedStart), rate-change=\(rateStart)")
        }
    ]
}
