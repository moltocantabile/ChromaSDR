import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private final class POCSAGIntegrationRenderer: AudioOutputRendering, @unchecked Sendable {
    var isRunning = false
    func setVolume(_ volume: Float) {}
    func start() throws { isRunning = true }
    func schedule(_ buffer: ChromaSDRCore.AudioBuffer, completion: @escaping @Sendable () -> Void) throws {
        completion()
    }
    func stop() { isRunning = false }
}

private final class POCSAGIntegrationGate: @unchecked Sendable {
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
        throw TestFailure("POCSAG decoder did not enter its gate")
    }

    func open() {
        lock.lock()
        opened = true
        lock.unlock()
        release.signal()
    }
}

private final class POCSAGIntegrationTrace: @unchecked Sendable {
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

private final class POCSAGIntegrationAudioTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var buffers: [AudioBuffer] = []

    func record(_ buffer: AudioBuffer) {
        lock.lock()
        buffers.append(buffer)
        lock.unlock()
    }

    var samples: [Float] {
        lock.lock()
        defer { lock.unlock() }
        return buffers.flatMap(\.samples)
    }
}

private struct POCSAGIntegrationGatedTask: DecoderTask {
    let id = "pocsag"
    let gate: POCSAGIntegrationGate
    let trace: POCSAGIntegrationTrace
    let receiver: POCSAGReceiver

    init(gate: POCSAGIntegrationGate, trace: POCSAGIntegrationTrace) throws {
        self.gate = gate
        self.trace = trace
        receiver = try POCSAGReceiver()
    }

    func inputByteCount(_ input: AudioBuffer) -> Int {
        input.samples.count * MemoryLayout<Float>.stride
    }

    func decode(_ input: AudioBuffer, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> [POCSAGMessage] {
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

private struct POCSAGIntegrationGatedAX25Task: DecoderTask {
    let id = "ax25"
    let gate: POCSAGIntegrationGate
    let trace: POCSAGIntegrationTrace
    let receiver = AX25Receiver()

    func inputByteCount(_ input: AudioBuffer) -> Int {
        input.samples.count * MemoryLayout<Float>.stride
    }

    func decode(_ input: AudioBuffer, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> [AX25Packet] {
        trace.begin()
        defer { trace.end() }
        progress(DecoderProgress(fraction: 0))
        gate.block()
        trace.record(input.samples.count)
        let packets = receiver.process(input) { progress(DecoderProgress(fraction: $0)) }
        progress(DecoderProgress(fraction: 1))
        return packets
    }

    func reset() {
        trace.recordReset()
        receiver.reset()
    }
}

private struct POCSAGIntegrationBurstTask: DecoderTask {
    let id = "pocsag"

    func inputByteCount(_ input: AudioBuffer) -> Int {
        input.samples.count * MemoryLayout<Float>.stride
    }

    func decode(_ input: AudioBuffer, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> [POCSAGMessage] {
        progress(DecoderProgress(fraction: 0))
        let messages = (0..<80).map { index in
            POCSAGMessage(
                address: UInt32(index),
                function: 2,
                format: .alphanumeric,
                text: "message \(index)",
                codewordCount: 1
            )
        }
        progress(DecoderProgress(fraction: 1))
        return messages
    }
}

private struct POCSAGIntegrationRecordingTask: DecoderTask {
    let id = "pocsag"
    let trace: POCSAGIntegrationAudioTrace
    let receiver: POCSAGReceiver

    init(trace: POCSAGIntegrationAudioTrace) throws {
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

private enum POCSAGIntegrationFixture {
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

    static func audio(_ bits: [UInt8], baud: POCSAGBaudRate) -> [Float] {
        // The VFO resampler delays audio; leave a full idle tail after the final batch.
        POCSAGFixture.audio(bits: bits, baud: baud.rawValue, trailingSamples: 4_800)
    }

    static func amIQ(_ audio: [Float], carrierOffsetHz: Double) -> IQBuffer {
        let samplesPerAudioSample = Int(rateHz / POCSAGFixture.sampleRate)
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
        amIQ([Float](repeating: 0.2, count: 4_800), carrierOffsetHz: 0)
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

private func pocsagIntegrationWaitForIdle(_ processor: ReceiverProcessor) async throws -> ReceiverPOCSAGSnapshot {
    for _ in 0..<4_000 {
        let snapshot = await processor.pocsagSnapshot()
        if let job = snapshot.job {
            if job.activeJobID == nil, job.queuedJobID == nil, job.state != .queued, job.state != .running {
                return snapshot
            }
        } else {
            return snapshot
        }
        try await Task.sleep(for: .milliseconds(1))
    }
    throw TestFailure("POCSAG decoder registry did not become idle")
}

private func pocsagIntegrationProcess(
    _ processor: ReceiverProcessor,
    _ input: IQBuffer,
    chunkSize: Int = 16_384
) async throws -> ReceiverPOCSAGSnapshot {
    for start in stride(from: 0, to: input.count, by: chunkSize) {
        let count = min(chunkSize, input.count - start)
        _ = try await processor.process(POCSAGIntegrationFixture.chunk(input, start: start, count: count))
        _ = try await pocsagIntegrationWaitForIdle(processor)
    }
    return await processor.pocsagSnapshot()
}

public func pocsagIntegrationTests() -> [TestCase] {
    [
        TestCase(name: "POCSAG integration direct 4.5 kHz deviation I/Q through FM and registry at every baud") {
            let bits = POCSAGFixture.radioBits()
            for baud in POCSAGBaudRate.allCases {
                for polarity in [-1.0, 1.0] {
                    let rate = POCSAGIntegrationFixture.rateHz
                    let period = rate / (baud.rawValue * (1 + polarity * 0.015))
                    let count = Int(Double(bits.count) * period)
                    var samples = [Float](repeating: 0, count: count * 2)
                    var phase = 0.0
                    for index in 0..<count {
                        let bit = bits[Int(Double(index) / period)]
                        let deviation = (bit == 0 ? 4_500.0 : -4_500.0) * polarity
                        phase += 2 * Double.pi * (deviation + 230) / rate
                        samples[2 * index] = Float(cos(phase))
                        samples[2 * index + 1] = Float(sin(phase))
                    }
                    let iq = IQBuffer(samples: samples, sampleRate: rate, centerFrequency: 152_840_000, firstSampleIndex: 0)
                    let processor = try ReceiverProcessor(fftSize: 2_048, mode: .fm, squelchDBFS: -85)
                    try await processor.setPOCSAGBaudRate(baud)
                    try await processor.setPOCSAGEnabled(true)
                    let snapshot = try await pocsagIntegrationProcess(processor, iq, chunkSize: 8_191)
                    try expectEqual(snapshot.messages, POCSAGFixture.radioMessages, "baud=\(baud) polarity=\(polarity)")
                }
            }
        },
        TestCase(name: "POCSAG integration registry routes audio through a typed serial receiver snapshot") {
            let receiver = try POCSAGReceiver(baudRate: .baud1200)
            let task = try POCSAGDecoderTask(receiver: receiver)
            try expectEqual(task.id, "pocsag")
            let bits = POCSAGFixture.batch(POCSAGFixture.alphaBatch("REGISTRY"))
            let audio = POCSAGIntegrationFixture.audio(bits, baud: .baud1200)
            let input = AudioBuffer(samples: audio, sampleRate: POCSAGFixture.sampleRate)
            try expectEqual(task.inputByteCount(input), audio.count * MemoryLayout<Float>.stride)

            let registry = DecoderRegistry()
            try registry.register(task)
            _ = try registry.submit(input, decoderID: "pocsag")
            await registry.waitUntilIdle()
            let job = registry.snapshot().jobs.first
            try expectEqual(job?.state, .completed)
            try expectEqual(job?.completedJobs, 1)
            guard let messages = job?.output as? [POCSAGMessage] else {
                throw TestFailure("Missing typed POCSAG registry output")
            }
            try expectEqual(messages.count, 1)
            try expectEqual(messages.first?.text, "REGISTRY")

            registry.reset(decoderID: "pocsag")
            await registry.waitUntilIdle()
            let reset = registry.snapshot().jobs.first
            try expectEqual(reset?.state, .idle)
            try expect(reset?.output == nil)
        },
        TestCase(name: "POCSAG integration submits only selected slice audio to the registered decoder") {
            let firstID = UUID()
            let secondID = UUID()
            let firstBits = POCSAGFixture.batch(POCSAGFixture.alphaBatch("FIRST SELECTED"))
            let secondBits = POCSAGFixture.batch(POCSAGFixture.alphaBatch("SECOND SELECTED"))
            var set = try POCSAGIntegrationFixture.set(
                [POCSAGIntegrationFixture.slice(firstID, offsetHz: 20_000),
                 POCSAGIntegrationFixture.slice(secondID, offsetHz: -25_000)],
                selectedSliceID: firstID
            )
            let audioTrace = POCSAGIntegrationAudioTrace()
            let registry = DecoderRegistry()
            try registry.register(AX25DecoderTask())
            try registry.register(POCSAGIntegrationRecordingTask(trace: audioTrace))
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: POCSAGIntegrationRenderer(),
                maximumPendingFrames: 48_000,
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            let disabled = try await pocsagIntegrationProcess(
                processor,
                POCSAGIntegrationFixture.amIQ(POCSAGIntegrationFixture.audio(firstBits, baud: .baud1200), carrierOffsetHz: 20_000)
            )
            try expect(!disabled.enabled)
            try expect(disabled.messages.isEmpty)
            try expectEqual(disabled.job?.completedJobs, 0)
            try expectEqual(await processor.decoderSnapshot().job?.decoderID, "ax25")
            try expectEqual(disabled.job?.decoderID, "pocsag")

            try await processor.setPOCSAGEnabled(true)
            let input = POCSAGIntegrationFixture.mix([
                POCSAGIntegrationFixture.amIQ(POCSAGIntegrationFixture.audio(firstBits, baud: .baud1200), carrierOffsetHz: 20_000),
                POCSAGIntegrationFixture.amIQ(POCSAGIntegrationFixture.audio(secondBits, baud: .baud1200), carrierOffsetHz: -25_000)
            ])
            let first = try await pocsagIntegrationProcess(processor, input)
            let recorded = audioTrace.samples
            let replay = try POCSAGFixture.decodeAudio(recorded, baud: .baud1200, chunkSize: 4_096)
            try expectEqual(replay.messages.map(\.text), ["FIRST SELECTED"])
            try expectEqual(
                first.messages.map(\.text),
                ["FIRST SELECTED"],
                "status=\(first.status) completed=\(first.job?.completedJobs ?? 0) error=\(first.error ?? "none")"
            )

            try set.select(id: secondID)
            _ = try await processor.applyVFOSet(set, audioEnabled: false, volume: 0)
            let cleared = await processor.pocsagSnapshot()
            try expect(cleared.messages.isEmpty)
            let second = try await pocsagIntegrationProcess(processor, input)
            try expectEqual(second.messages.map(\.text), ["SECOND SELECTED"])
        },
        TestCase(name: "POCSAG integration disable cancels in-flight work and rejects stale messages") {
            let slice = POCSAGIntegrationFixture.slice(UUID())
            let set = try POCSAGIntegrationFixture.set([slice], selectedSliceID: slice.id)
            let gate = POCSAGIntegrationGate()
            defer { gate.open() }
            let trace = POCSAGIntegrationTrace()
            let registry = DecoderRegistry()
            try registry.register(POCSAGIntegrationGatedTask(gate: gate, trace: trace))
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: POCSAGIntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setPOCSAGEnabled(true)
            let bits = POCSAGFixture.batch(POCSAGFixture.alphaBatch("STALE"))
            let input = POCSAGIntegrationFixture.amIQ(POCSAGIntegrationFixture.audio(bits, baud: .baud1200), carrierOffsetHz: 0)
            _ = try await processor.process(input)
            try await gate.waitUntilEntered()

            try await processor.setPOCSAGEnabled(false)
            let disabled = await processor.pocsagSnapshot()
            try expect(!disabled.enabled)
            try expect(disabled.messages.isEmpty)
            try expectEqual(disabled.job?.state, .cancelled)
            try expect(disabled.job?.output == nil)

            gate.open()
            await registry.waitUntilIdle()
            let stale = await processor.pocsagSnapshot()
            try expect(stale.messages.isEmpty)
            try expectEqual(stale.job?.state, .idle)
            try expect(stale.job?.output == nil)
            let entries = gate.entryCount
            _ = try await processor.process(input)
            try expectEqual(gate.entryCount, entries)
            try expectEqual(trace.snapshot.maximumActive, 1)
        },
        TestCase(name: "POCSAG integration supersession resets only the lagging decoder when both are enabled") {
            let slice = POCSAGIntegrationFixture.slice(UUID())
            let set = try POCSAGIntegrationFixture.set([slice], selectedSliceID: slice.id)
            let ax25Gate = POCSAGIntegrationGate()
            defer { ax25Gate.open() }
            let pocsagGate = POCSAGIntegrationGate()
            pocsagGate.open()
            let ax25Trace = POCSAGIntegrationTrace()
            let pocsagTrace = POCSAGIntegrationTrace()
            let registry = DecoderRegistry()
            try registry.register(POCSAGIntegrationGatedAX25Task(gate: ax25Gate, trace: ax25Trace))
            try registry.register(POCSAGIntegrationGatedTask(gate: pocsagGate, trace: pocsagTrace))
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: POCSAGIntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setDecoderEnabled(true)
            try await processor.setPOCSAGEnabled(true)
            let input = POCSAGIntegrationFixture.constantIQ()

            _ = try await processor.process(input)
            try await ax25Gate.waitUntilEntered()
            _ = try await processor.process(input)
            try expectEqual(pocsagTrace.snapshot.resets, 0)
            try expectEqual(ax25Trace.snapshot.resets, 0)
            let jobs = registry.snapshot().jobs
            try expectEqual(jobs.first { $0.decoderID == "ax25" }?.supersededInputs, 0)
            try expectEqual(jobs.first { $0.decoderID == "pocsag" }?.supersededInputs, 1)

            ax25Gate.open()
            await registry.waitUntilIdle()
            try expectEqual(ax25Trace.snapshot.sampleCounts, [4_800, 4_800])
            try expectEqual(ax25Trace.snapshot.resets, 0)
            try expectEqual(pocsagTrace.snapshot.sampleCounts, [4_800])
            try expectEqual(pocsagTrace.snapshot.resets, 1)
            try expectEqual(ax25Trace.snapshot.maximumActive, 1)
            try expectEqual(pocsagTrace.snapshot.maximumActive, 1)
        },
        TestCase(name: "POCSAG integration applies 512 1200 and 2400 baud configuration") {
            let slice = POCSAGIntegrationFixture.slice(UUID())
            let set = try POCSAGIntegrationFixture.set([slice], selectedSliceID: slice.id)
            let processor = try ReceiverProcessor(set, fftSize: 512, renderer: POCSAGIntegrationRenderer())
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try expectEqual(await processor.decoderSnapshot().job?.decoderID, "ax25")
            try expectEqual(await processor.pocsagSnapshot().job?.decoderID, "pocsag")
            try await processor.setPOCSAGEnabled(true)

            for baudRate in POCSAGBaudRate.allCases {
                try await processor.setPOCSAGBaudRate(baudRate)
                let configured = await processor.pocsagSnapshot()
                try expectEqual(configured.baudRate, baudRate)
                try expect(configured.messages.isEmpty)
                let text = "BAUD \(Int(baudRate.rawValue))"
                let bits = POCSAGFixture.batch(POCSAGFixture.alphaBatch(text))
                let input = POCSAGIntegrationFixture.amIQ(
                    POCSAGIntegrationFixture.audio(bits, baud: baudRate),
                    carrierOffsetHz: 0
                )
                let decoded = try await pocsagIntegrationProcess(processor, input)
                try expectEqual(decoded.messages.map(\.text), [text])
            }
        },
        TestCase(name: "POCSAG integration bounds message history and strips registry output from published jobs") {
            let slice = POCSAGIntegrationFixture.slice(UUID())
            let set = try POCSAGIntegrationFixture.set([slice], selectedSliceID: slice.id)
            let registry = DecoderRegistry()
            try registry.register(POCSAGIntegrationBurstTask())
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: POCSAGIntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setPOCSAGEnabled(true)
            let input = POCSAGIntegrationFixture.constantIQ()
            let snapshot = try await pocsagIntegrationProcess(processor, input, chunkSize: input.count)
            try expectEqual(snapshot.messages.count, 64)
            try expectEqual(snapshot.messages.first?.address, 16)
            try expectEqual(snapshot.messages.last?.address, 79)
            try expectEqual(snapshot.messages.first?.text, "message 16")
            try expectEqual(snapshot.messages.last?.text, "message 79")
            try expect(snapshot.job?.output == nil)
        },
        TestCase(name: "POCSAG integration squelch gaps reset streaming state and preserve message history") {
            let slice = POCSAGIntegrationFixture.slice(UUID())
            let set = try POCSAGIntegrationFixture.set([slice], selectedSliceID: slice.id)
            let gate = POCSAGIntegrationGate()
            gate.open()
            let trace = POCSAGIntegrationTrace()
            let registry = DecoderRegistry()
            try registry.register(POCSAGIntegrationGatedTask(gate: gate, trace: trace))
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: POCSAGIntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setPOCSAGEnabled(true)
            let firstBits = POCSAGFixture.batch(POCSAGFixture.alphaBatch("BEFORE GAP"))
            let firstInput = POCSAGIntegrationFixture.amIQ(
                POCSAGIntegrationFixture.audio(firstBits, baud: .baud1200),
                carrierOffsetHz: 0
            )
            let beforeGap = try await pocsagIntegrationProcess(processor, firstInput)
            try expectEqual(beforeGap.messages.map(\.text), ["BEFORE GAP"])

            var squelched = set
            var squelchedSlice = squelched.slices[0]
            squelchedSlice.squelchDBFS = 20
            try squelched.update(squelchedSlice)
            _ = try await processor.applyVFOSet(squelched, audioEnabled: false, volume: 0)
            _ = try await processor.process(POCSAGIntegrationFixture.constantIQ())
            await registry.waitUntilIdle()
            try expectEqual(trace.snapshot.resets, 1)

            var restored = squelched
            var restoredSlice = restored.slices[0]
            restoredSlice.squelchDBFS = -100
            try restored.update(restoredSlice)
            _ = try await processor.applyVFOSet(restored, audioEnabled: false, volume: 0)
            let secondBits = POCSAGFixture.batch(POCSAGFixture.alphaBatch("AFTER GAP"))
            let secondInput = POCSAGIntegrationFixture.amIQ(
                POCSAGIntegrationFixture.audio(secondBits, baud: .baud1200),
                carrierOffsetHz: 0
            )
            let afterGap = try await pocsagIntegrationProcess(processor, secondInput)
            try expectEqual(afterGap.messages.map(\.text), ["BEFORE GAP", "AFTER GAP"])
            try expectEqual(trace.snapshot.maximumActive, 1)
        },
        TestCase(name: "POCSAG integration configuration resets coalesce on one serial worker") {
            let slice = POCSAGIntegrationFixture.slice(UUID())
            let set = try POCSAGIntegrationFixture.set([slice], selectedSliceID: slice.id)
            let gate = POCSAGIntegrationGate()
            defer { gate.open() }
            let trace = POCSAGIntegrationTrace()
            let registry = DecoderRegistry()
            try registry.register(POCSAGIntegrationGatedTask(gate: gate, trace: trace))
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: POCSAGIntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setPOCSAGEnabled(true)
            let bits = POCSAGFixture.batch(POCSAGFixture.alphaBatch("RESET"))
            let input = POCSAGIntegrationFixture.amIQ(POCSAGIntegrationFixture.audio(bits, baud: .baud1200), carrierOffsetHz: 0)
            _ = try await processor.process(input)
            try await gate.waitUntilEntered()

            await processor.configure(mode: .raw, squelchDBFS: -100, audioEnabled: false, volume: 0)
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            var retuned = set
            var retunedSlice = retuned.slices[0]
            retunedSlice.centerFrequencyHz += 1_000
            try retuned.update(retunedSlice)
            _ = try await processor.applyVFOSet(retuned, audioEnabled: false, volume: 0)
            _ = try await processor.applyVFOSet(set, audioEnabled: false, volume: 0)
            try await processor.setPOCSAGBaudRate(.baud512)
            await processor.reset()

            try expectEqual(trace.snapshot.active, 1)
            try expectEqual(trace.snapshot.maximumActive, 1)
            try expect(trace.snapshot.sampleCounts.isEmpty)
            try expectEqual(trace.snapshot.resets, 0)

            gate.open()
            await registry.waitUntilIdle()
            try expectEqual(trace.snapshot.maximumActive, 1)
            try expectEqual(trace.snapshot.resets, 1)
            try expectEqual(trace.snapshot.sampleCounts.count, 1)
            let reset = await processor.pocsagSnapshot()
            try expect(reset.enabled)
            try expect(reset.messages.isEmpty)
        }
    ]
}
