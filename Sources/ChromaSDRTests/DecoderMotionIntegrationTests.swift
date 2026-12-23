import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private final class IntegrationRenderer: AudioOutputRendering, @unchecked Sendable {
    var isRunning = false
    func setVolume(_ volume: Float) {}
    func start() throws {}
    func schedule(_ buffer: ChromaSDRCore.AudioBuffer, completion: @escaping @Sendable () -> Void) throws {
        completion()
    }
    func stop() {}
}

private final class IntegrationDecoderGate: @unchecked Sendable {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var opened = false
    private var entryCount = 0

    func block() {
        lock.lock()
        let shouldWait = !opened
        if shouldWait { entryCount += 1 }
        lock.unlock()
        if shouldWait { release.wait() }
    }

    var entries: Int {
        lock.lock()
        defer { lock.unlock() }
        return entryCount
    }

    func waitUntilEntered() async throws {
        for _ in 0..<2_000 {
            if entries > 0 { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw TestFailure("Decoder did not enter its gate")
    }

    func open() {
        lock.lock()
        opened = true
        lock.unlock()
        release.signal()
    }
}

private final class IntegrationDecoderTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var sampleCounts: [Int] = []
    private var resetCount = 0
    private var activeDecodes = 0
    private var maximumActiveDecodes = 0

    func beginDecode() {
        lock.lock()
        activeDecodes += 1
        maximumActiveDecodes = max(maximumActiveDecodes, activeDecodes)
        lock.unlock()
    }

    func endDecode() {
        lock.lock()
        activeDecodes -= 1
        lock.unlock()
    }

    func recordReset() {
        lock.lock()
        resetCount += 1
        lock.unlock()
    }

    func record(_ count: Int) {
        lock.lock()
        sampleCounts.append(count)
        lock.unlock()
    }

    var counts: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return sampleCounts
    }

    var resets: Int {
        lock.lock()
        defer { lock.unlock() }
        return resetCount
    }

    var active: Int {
        lock.lock()
        defer { lock.unlock() }
        return activeDecodes
    }

    var maximumActive: Int {
        lock.lock()
        defer { lock.unlock() }
        return maximumActiveDecodes
    }
}

private struct IntegrationGatedAX25Task: DecoderTask {
    let id = "ax25"
    let gate: IntegrationDecoderGate

    func inputByteCount(_ input: AudioBuffer) -> Int {
        input.samples.count * MemoryLayout<Float>.stride
    }

    func decode(_ input: AudioBuffer, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> [AX25Packet] {
        progress(DecoderProgress(fraction: 0))
        gate.block()
        progress(DecoderProgress(fraction: 1))
        return [try AX25Packet.parse(IntegrationAX25Fixture.frame(text: "gated"))]
    }
}

private struct IntegrationBurstAX25Task: DecoderTask {
    let id = "ax25"

    func inputByteCount(_ input: AudioBuffer) -> Int {
        input.samples.count * MemoryLayout<Float>.stride
    }

    func decode(_ input: AudioBuffer, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> [AX25Packet] {
        let packet = try AX25Packet.parse(IntegrationAX25Fixture.frame(text: "bounded"))
        progress(DecoderProgress(fraction: 1))
        return Array(repeating: packet, count: 80)
    }
}

private struct IntegrationStreamingGatedAX25Task: DecoderTask {
    let id = "ax25"
    let gate: IntegrationDecoderGate
    let trace: IntegrationDecoderTrace
    let receiver = AX25Receiver()

    init(gate: IntegrationDecoderGate, trace: IntegrationDecoderTrace) {
        self.gate = gate
        self.trace = trace
    }

    func inputByteCount(_ input: AudioBuffer) -> Int {
        input.samples.count * MemoryLayout<Float>.stride
    }

    func decode(_ input: AudioBuffer, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> [AX25Packet] {
        trace.beginDecode()
        defer { trace.endDecode() }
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

private enum IntegrationAX25Fixture {
    static let receiverHz = 100_500_000.0
    static let rateHz = 192_000.0

    static func address(_ text: String, repeated: Bool = false) -> [UInt8] {
        let parts = text.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let call = String(parts[0]).uppercased()
        let ssid = parts.count == 2 ? Int(parts[1]) ?? 0 : 0
        var bytes = Array(call.utf8.prefix(6)).map { $0 << 1 }
        while bytes.count < 6 { bytes.append(0x40) }
        bytes.append(UInt8((ssid & 0x0f) << 1 | 0x60 | (repeated ? 0x80 : 0)))
        return bytes
    }

    static func crc(_ bytes: [UInt8]) -> UInt16 {
        var value: UInt16 = 0xffff
        for byte in bytes {
            value ^= UInt16(byte)
            for _ in 0..<8 {
                let low = value & 1
                value >>= 1
                if low != 0 { value ^= 0x8408 }
            }
        }
        return ~value
    }

    static func frame(text: String) -> Data {
        var bytes: [UInt8] = address("APRS")
        bytes += address("N0CALL-9")
        bytes += address("WIDE1-1", repeated: true)
        bytes[bytes.count - 1] |= 1
        bytes.append(0x03)
        bytes.append(0xf0)
        bytes += Array(Data(">\(text)".utf8)) + [0xff, 0xff]
        let checksum = crc(bytes)
        bytes.append(UInt8(truncatingIfNeeded: checksum))
        bytes.append(UInt8(truncatingIfNeeded: checksum >> 8))
        return Data(bytes)
    }

    static func audio(_ frame: Data, leadingSamples: Int = 4_800) -> [Float] {
        var dataBits: [UInt8] = []
        for byte in frame {
            for bit in 0..<8 { dataBits.append(UInt8((byte >> bit) & 1)) }
        }
        var stuffed: [UInt8] = []
        var ones = 0
        for bit in dataBits {
            stuffed.append(bit)
            ones = bit == 1 ? ones + 1 : 0
            if ones == 5 {
                stuffed.append(0)
                ones = 0
            }
        }
        let flag: [UInt8] = [0, 1, 1, 1, 1, 1, 1, 0]
        let bits = Array(repeating: flag, count: 8).flatMap { $0 } + stuffed + flag + flag
        var level = true
        let levels = bits.map { bit -> Bool in
            if bit == 0 { level.toggle() }
            return level
        }
        var phase = 0.73
        var samples = [Float](repeating: 0, count: leadingSamples)
        for mark in levels {
            let frequency = mark ? 1_200.0 : 2_200.0
            for _ in 0..<40 {
                samples.append(Float(0.6 * sin(phase)))
                phase += 2 * Double.pi * frequency / 48_000
            }
        }
        return samples
    }

    static func amIQ(_ audio: [Float], carrierOffsetHz: Double) -> IQBuffer {
        let samplesPerAudioSample = Int(rateHz / 48_000)
        var samples = [Float](repeating: 0, count: audio.count * samplesPerAudioSample * 2)
        for index in 0..<(audio.count * samplesPerAudioSample) {
            let envelope = 0.5 + 0.35 * Double(audio[index / samplesPerAudioSample])
            let phase = 2 * Double.pi * carrierOffsetHz * Double(index) / rateHz
            samples[index * 2] = Float(envelope * cos(phase))
            samples[index * 2 + 1] = Float(envelope * sin(phase))
        }
        return IQBuffer(samples: samples, sampleRate: rateHz, centerFrequency: receiverHz)
    }

    static func mix(_ signals: [IQBuffer]) -> IQBuffer {
        let sampleCount = signals.map(\.samples.count).max() ?? 0
        var samples = [Float](repeating: 0, count: sampleCount)
        for signal in signals {
            for index in signal.samples.indices { samples[index] += signal.samples[index] }
        }
        guard let first = signals.first else {
            return IQBuffer(samples: samples, sampleRate: rateHz, centerFrequency: receiverHz)
        }
        return IQBuffer(samples: samples, sampleRate: first.sampleRate, centerFrequency: first.centerFrequency)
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

private func integrationSlice(
    _ id: UUID,
    offsetHz: Double = 0,
    mode: DemodulationMode = .am
) -> VFOSliceConfiguration {
    VFOSliceConfiguration(
        id: id,
        centerFrequencyHz: IntegrationAX25Fixture.receiverHz + offsetHz,
        mode: mode,
        squelchDBFS: -100
    )
}

private func integrationSet(_ slices: [VFOSliceConfiguration], selectedSliceID: UUID) throws -> VFOSet {
    try VFOSet(
        slices: slices,
        selectedSliceID: selectedSliceID,
        receiverCenterFrequencyHz: IntegrationAX25Fixture.receiverHz,
        sampleRateHz: IntegrationAX25Fixture.rateHz
    )
}

private func integrationWaitForDecoderIdle(_ processor: ReceiverProcessor) async throws -> ReceiverDecoderSnapshot {
    for _ in 0..<4_000 {
        let snapshot = await processor.decoderSnapshot()
        if let job = snapshot.job {
            if job.activeJobID == nil, job.queuedJobID == nil, job.state != .queued, job.state != .running {
                return snapshot
            }
        } else {
            return snapshot
        }
        try await Task.sleep(for: .milliseconds(1))
    }
    throw TestFailure("Decoder registry did not become idle")
}

private func integrationProcessDecoderInput(
    _ processor: ReceiverProcessor,
    _ input: IQBuffer,
    chunkSize: Int = 16_384
) async throws -> ReceiverDecoderSnapshot {
    for start in stride(from: 0, to: input.count, by: chunkSize) {
        let count = min(chunkSize, input.count - start)
        _ = try await processor.process(IntegrationAX25Fixture.chunk(input, start: start, count: count))
        _ = try await integrationWaitForDecoderIdle(processor)
    }
    return await processor.decoderSnapshot()
}

private func integrationMotionBuffer(index: Int, tone: Bool = false, dc: Bool = false) -> IQBuffer {
    let count = 16_384
    var samples = [Float](repeating: 0, count: count * 2)
    if tone {
        let frequencyHz = IntegrationAX25Fixture.rateHz / 512 * 64
        for sampleIndex in 0..<count {
            let phase = 2 * Double.pi * frequencyHz * Double(sampleIndex) / IntegrationAX25Fixture.rateHz
            samples[sampleIndex * 2] = Float(0.5 * cos(phase))
            samples[sampleIndex * 2 + 1] = Float(0.5 * sin(phase))
        }
    } else if dc {
        for sampleIndex in 0..<count {
            samples[sampleIndex * 2] = 0.1
            samples[sampleIndex * 2 + 1] = -0.2
        }
    }
    return IQBuffer(
        samples: samples,
        sampleRate: IntegrationAX25Fixture.rateHz,
        centerFrequency: IntegrationAX25Fixture.receiverHz,
        firstSampleIndex: UInt64(index * count)
    )
}

private func integrationCaptureMotionClip(_ processor: ReceiverProcessor) async throws -> [IQBuffer] {
    let baseline = integrationMotionBuffer(index: 0, dc: true)
    for index in 0..<20 {
        let buffer: IQBuffer
        switch index {
        case 0: buffer = baseline
        case 1: buffer = integrationMotionBuffer(index: index, tone: true)
        default: buffer = integrationMotionBuffer(index: index)
        }
        let snapshot = try await processor.process(buffer)
        if let clip = snapshot.clip {
            return try clip.get()
        }
    }
    throw TestFailure("Motion clip did not complete")
}

private func verifyMotionBurst(
    blockSize: Int, rateHz: Double, fftSize: Int, offset: Int, detector: SpectrumDetectorMode
) async throws {
    let slice = integrationSlice(UUID(), mode: .raw)
    let set = try VFOSet(slices: [slice], selectedSliceID: slice.id,
                         receiverCenterFrequencyHz: IntegrationAX25Fixture.receiverHz, sampleRateHz: rateHz)
    let controls = SpectrumAnalyzerConfiguration(detector: detector)
    let display = try SpectrumAnalyzer(fftSize: fftSize, configuration: controls)
    let processor = try ReceiverProcessor(set, fftSize: fftSize, spectrumAnalyzerConfiguration: controls,
                                          renderer: IntegrationRenderer())
    try await processor.configureMotionClip(enabled: true, thresholdDB: 6)
    await processor.setMotionClipArmed(true)
    let baseline = [Float](repeating: 0, count: blockSize * 2)
    var burst = baseline
    for index in offset..<(offset + 512) {
        let phase = 2 * Double.pi * Double(index) / 8
        burst[2 * index] = Float(0.25 * cos(phase))
        burst[2 * index + 1] = Float(0.25 * sin(phase))
    }
    let preRoll = Int((0.1 * rateHz).rounded(.up))
    let trigger = preRoll / blockSize + 1
    for index in 0..<(trigger + 80) {
        let input = IQBuffer(samples: index == trigger ? burst : baseline, sampleRate: rateHz,
                             centerFrequency: slice.centerFrequencyHz, firstSampleIndex: UInt64(index * blockSize))
        let snapshot = try await processor.process(input)
        try expectEqual(snapshot.spectrum, display.process(input), "Motion changed the display FFT")
        if index <= trigger {
            let state = snapshot.motionSnapshot?.recorder
            try expectEqual(state?.isRecording, index == trigger, "Burst at \(offset), block \(blockSize)")
            if index == trigger {
                try expectEqual(state?.activeSamples, preRoll + blockSize)
            }
        }
        if let buffers = try snapshot.clip?.get() {
            let first = trigger * blockSize - preRoll
            var cursor = first
            for buffer in buffers {
                try expectEqual(buffer.firstSampleIndex, UInt64(cursor))
                if cursor == trigger * blockSize { try expectEqual(buffer.samples, burst) }
                cursor += buffer.count
            }
            try expect(cursor >= (trigger + 1) * blockSize + Int(rateHz / 2))
            try expectEqual(snapshot.motionSnapshot?.recorder?.streamResetCount, 0)
            return
        }
    }
    throw TestFailure("Short motion burst did not complete a recording")
}

public func decoderMotionIntegrationTests() -> [TestCase] {
    [
        TestCase(name: "decoder motion integration routes only selected slice audio into AX.25") {
            let firstID = UUID()
            let secondID = UUID()
            let firstFrame = IntegrationAX25Fixture.frame(text: "first selected")
            let secondFrame = IntegrationAX25Fixture.frame(text: "second selected")
            let set = try integrationSet(
                [integrationSlice(firstID, offsetHz: 20_000), integrationSlice(secondID, offsetHz: -25_000)],
                selectedSliceID: firstID
            )
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: IntegrationRenderer(),
                maximumPendingFrames: 48_000
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setDecoderEnabled(true)
            let input = IntegrationAX25Fixture.mix([
                IntegrationAX25Fixture.amIQ(IntegrationAX25Fixture.audio(firstFrame), carrierOffsetHz: 20_000),
                IntegrationAX25Fixture.amIQ(IntegrationAX25Fixture.audio(secondFrame), carrierOffsetHz: -25_000)
            ])
            let first = try await integrationProcessDecoderInput(processor, input)
            try expectEqual(first.packets.count, 1)
            try expectEqual(first.packets.first?.packet.frame, firstFrame)

            var selectedSecond = set
            try selectedSecond.select(id: secondID)
            _ = try await processor.applyVFOSet(selectedSecond, audioEnabled: false, volume: 0)
            let cleared = await processor.decoderSnapshot()
            try expect(cleared.packets.isEmpty)

            let secondProcessor = try ReceiverProcessor(
                selectedSecond,
                fftSize: 512,
                renderer: IntegrationRenderer(),
                maximumPendingFrames: 48_000
            )
            await secondProcessor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await secondProcessor.setDecoderEnabled(true)
            let second = try await integrationProcessDecoderInput(secondProcessor, input)
            try expectEqual(second.packets.count, 1)
            try expectEqual(second.packets.first?.packet.frame, secondFrame)
        },
        TestCase(name: "decoder motion integration disable cancels in-flight output and blocks stale packets") {
            let slice = integrationSlice(UUID())
            let set = try integrationSet([slice], selectedSliceID: slice.id)
            let gate = IntegrationDecoderGate()
            defer { gate.open() }
            let registry = DecoderRegistry()
            try registry.register(IntegrationGatedAX25Task(gate: gate))
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: IntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setDecoderEnabled(true)
            let input = IntegrationAX25Fixture.amIQ(
                IntegrationAX25Fixture.audio(IntegrationAX25Fixture.frame(text: "cancel")),
                carrierOffsetHz: 0
            )
            _ = try await processor.process(input)
            try await gate.waitUntilEntered()
            try await processor.setDecoderEnabled(false)
            let disabled = await processor.decoderSnapshot()
            try expect(!disabled.enabled)
            try expect(disabled.packets.isEmpty)
            try expectEqual(disabled.job?.state, .cancelled)

            gate.open()
            for _ in 0..<2_000 {
                if registry.snapshot().isIdle { break }
                try await Task.sleep(for: .milliseconds(1))
            }
            try expect(registry.snapshot().isIdle)
            let stale = await processor.decoderSnapshot()
            try expect(stale.packets.isEmpty)
            try expectEqual(stale.job?.state, .cancelled)
            let entries = gate.entries
            _ = try await processor.process(input)
            try expectEqual(gate.entries, entries)
        },
        TestCase(name: "decoder motion integration bounds published packet history") {
            let slice = integrationSlice(UUID())
            let set = try integrationSet([slice], selectedSliceID: slice.id)
            let registry = DecoderRegistry()
            try registry.register(IntegrationBurstAX25Task())
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: IntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setDecoderEnabled(true)
            let input = IntegrationAX25Fixture.amIQ(
                IntegrationAX25Fixture.audio(IntegrationAX25Fixture.frame(text: "bounded")),
                carrierOffsetHz: 0
            )
            let snapshot = try await integrationProcessDecoderInput(processor, input, chunkSize: input.count)
            try expectEqual(snapshot.packets.count, 64)
            try expectEqual(Set(snapshot.packets.map(\.id)).count, 64)
        },
        TestCase(name: "decoder motion integration squelch gap resets streaming state and preserves packet history") {
            let slice = integrationSlice(UUID())
            let set = try integrationSet([slice], selectedSliceID: slice.id)
            let gate = IntegrationDecoderGate()
            gate.open()
            let trace = IntegrationDecoderTrace()
            let registry = DecoderRegistry()
            try registry.register(IntegrationStreamingGatedAX25Task(gate: gate, trace: trace))
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: IntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setDecoderEnabled(true)

            let firstFrame = IntegrationAX25Fixture.frame(text: "before squelch")
            let firstInput = IntegrationAX25Fixture.amIQ(
                IntegrationAX25Fixture.audio(firstFrame),
                carrierOffsetHz: 0
            )
            let beforeGap = try await integrationProcessDecoderInput(processor, firstInput)
            try expectEqual(beforeGap.packets.count, 1)

            let frame = IntegrationAX25Fixture.frame(text: "across squelch")
            let input = IntegrationAX25Fixture.amIQ(IntegrationAX25Fixture.audio(frame), carrierOffsetHz: 0)
            let splitSample = 12_000 * 4
            guard splitSample < input.count else { throw TestFailure("AX.25 fixture is too short") }
            let firstHalf = IntegrationAX25Fixture.chunk(input, start: 0, count: splitSample)
            let secondHalf = IntegrationAX25Fixture.chunk(input, start: splitSample, count: input.count - splitSample)

            let control = try ReceiverProcessor(set, fftSize: 512, renderer: IntegrationRenderer())
            await control.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await control.setDecoderEnabled(true)
            _ = try await integrationProcessDecoderInput(control, firstHalf)
            let contiguous = try await integrationProcessDecoderInput(control, secondHalf)
            try expectEqual(contiguous.packets.count, 1)
            try expectEqual(contiguous.packets.first?.packet.frame, frame)

            let traceBeforeFirstHalf = trace.counts.count
            _ = try await integrationProcessDecoderInput(processor, firstHalf)
            let traceAfterFirstHalf = trace.counts.count
            try expect(traceAfterFirstHalf > traceBeforeFirstHalf)
            var squelched = set
            var squelchedSlice = squelched.slices[0]
            squelchedSlice.squelchDBFS = 20
            try squelched.update(squelchedSlice)
            _ = try await processor.applyVFOSet(squelched, audioEnabled: false, volume: 0)
            let gap = IQBuffer(
                samples: [Float](repeating: 0, count: 16_384 * 2),
                sampleRate: IntegrationAX25Fixture.rateHz,
                centerFrequency: IntegrationAX25Fixture.receiverHz,
                firstSampleIndex: UInt64(splitSample)
            )
            let gapSnapshot = try await processor.process(gap)
            try expectEqual(gapSnapshot.audioRMSDBFS, -.infinity)
            var restored = squelched
            var restoredSlice = restored.slices[0]
            restoredSlice.squelchDBFS = -100
            try restored.update(restoredSlice)
            _ = try await processor.applyVFOSet(restored, audioEnabled: false, volume: 0)
            let afterGap = try await integrationProcessDecoderInput(processor, secondHalf)
            try expect(afterGap.enabled)
            try expectEqual(afterGap.packets.count, 1)
            try expectEqual(afterGap.packets.first?.packet.frame, firstFrame)
            try expectEqual(trace.resets, 1)
            try expect(trace.counts.count > traceAfterFirstHalf)
        },
        TestCase(name: "decoder motion integration superseded input resets streaming state across the gap") {
            let slice = integrationSlice(UUID())
            let set = try integrationSet([slice], selectedSliceID: slice.id)
            let gate = IntegrationDecoderGate()
            let trace = IntegrationDecoderTrace()
            defer { gate.open() }
            let registry = DecoderRegistry()
            try registry.register(IntegrationStreamingGatedAX25Task(gate: gate, trace: trace))
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: IntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setDecoderEnabled(true)

            let frame = IntegrationAX25Fixture.frame(text: "across superseded input")
            let input = IntegrationAX25Fixture.amIQ(IntegrationAX25Fixture.audio(frame), carrierOffsetHz: 0)
            let splitSample = 12_000 * 4
            guard splitSample < input.count else { throw TestFailure("AX.25 fixture is too short") }
            let firstHalf = IntegrationAX25Fixture.chunk(input, start: 0, count: splitSample)
            let secondHalf = IntegrationAX25Fixture.chunk(input, start: splitSample, count: input.count - splitSample)
            let silent = IntegrationAX25Fixture.amIQ(
                [Float](repeating: 0, count: 4_800),
                carrierOffsetHz: 0
            )

            _ = try await processor.process(firstHalf)
            try await gate.waitUntilEntered()
            _ = try await processor.process(silent)
            _ = try await processor.process(secondHalf)
            gate.open()
            for _ in 0..<2_000 {
                if registry.snapshot().isIdle { break }
                try await Task.sleep(for: .milliseconds(1))
            }
            try expect(registry.snapshot().isIdle)
            try expectEqual(trace.counts, [12_000, 12_560])
            try expectEqual(trace.resets, 1)

            let afterGap = try await integrationWaitForDecoderIdle(processor)
            try expect(afterGap.enabled)
            try expect(afterGap.packets.isEmpty)
            let recovered = try await integrationProcessDecoderInput(processor, input)
            try expectEqual(recovered.packets.count, 1)
            try expectEqual(recovered.packets.first?.packet.frame, frame)
        },
        TestCase(name: "decoder motion integration repeated audio gaps keep one serial decoder worker") {
            let slice = integrationSlice(UUID())
            var set = try integrationSet([slice], selectedSliceID: slice.id)
            let gate = IntegrationDecoderGate()
            defer { gate.open() }
            let trace = IntegrationDecoderTrace()
            let registry = DecoderRegistry()
            try registry.register(IntegrationStreamingGatedAX25Task(gate: gate, trace: trace))
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: IntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setDecoderEnabled(true)

            let frame = IntegrationAX25Fixture.frame(text: "repeated gaps")
            let input = IntegrationAX25Fixture.amIQ(IntegrationAX25Fixture.audio(frame), carrierOffsetHz: 0)
            let splitSample = 12_000 * 4
            guard splitSample < input.count else { throw TestFailure("AX.25 fixture is too short") }
            let first = IntegrationAX25Fixture.chunk(input, start: 0, count: splitSample)
            let second = IntegrationAX25Fixture.chunk(input, start: splitSample, count: input.count - splitSample)
            let gap = IQBuffer(
                samples: [Float](repeating: 0, count: 16_384 * 2),
                sampleRate: IntegrationAX25Fixture.rateHz,
                centerFrequency: IntegrationAX25Fixture.receiverHz
            )

            _ = try await processor.process(first)
            try await gate.waitUntilEntered()
            var squelched = set
            var squelchedSlice = squelched.slices[0]
            squelchedSlice.squelchDBFS = 20
            try squelched.update(squelchedSlice)
            _ = try await processor.applyVFOSet(squelched, audioEnabled: false, volume: 0)
            _ = try await processor.process(gap)
            set = squelched

            var restored = set
            var restoredSlice = restored.slices[0]
            restoredSlice.squelchDBFS = -100
            try restored.update(restoredSlice)
            _ = try await processor.applyVFOSet(restored, audioEnabled: false, volume: 0)
            _ = try await processor.process(second)

            squelched = restored
            squelchedSlice = squelched.slices[0]
            squelchedSlice.squelchDBFS = 20
            try squelched.update(squelchedSlice)
            _ = try await processor.applyVFOSet(squelched, audioEnabled: false, volume: 0)
            _ = try await processor.process(gap)
            _ = try await processor.applyVFOSet(restored, audioEnabled: false, volume: 0)
            _ = try await processor.process(second)

            try expectEqual(trace.active, 1)
            try expectEqual(trace.maximumActive, 1)
            try expect(trace.counts.isEmpty)
            try expectEqual(trace.resets, 0)

            gate.open()
            await registry.waitUntilIdle()
            try expectEqual(trace.maximumActive, 1)
            try expectEqual(trace.resets, 1)
            try expectEqual(trace.counts.count, 2)
            try expectEqual(trace.counts.first, 12_000)
            try expect((trace.counts.last ?? 0) > 0)
            let snapshot = await processor.decoderSnapshot()
            try expect(snapshot.enabled)
            try expect(snapshot.packets.isEmpty)
        },
        TestCase(name: "decoder motion integration repeated configuration resets keep one serial decoder worker") {
            let slice = integrationSlice(UUID())
            let set = try integrationSet([slice], selectedSliceID: slice.id)
            let gate = IntegrationDecoderGate()
            defer { gate.open() }
            let trace = IntegrationDecoderTrace()
            let registry = DecoderRegistry()
            try registry.register(IntegrationStreamingGatedAX25Task(gate: gate, trace: trace))
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: IntegrationRenderer(),
                injectedDecoderRegistry: registry
            )
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setDecoderEnabled(true)

            let frame = IntegrationAX25Fixture.frame(text: "configuration resets")
            let input = IntegrationAX25Fixture.amIQ(IntegrationAX25Fixture.audio(frame), carrierOffsetHz: 0)
            let splitSample = 12_000 * 4
            guard splitSample < input.count else { throw TestFailure("AX.25 fixture is too short") }
            let first = IntegrationAX25Fixture.chunk(input, start: 0, count: splitSample)

            _ = try await processor.process(first)
            try await gate.waitUntilEntered()
            await processor.configure(mode: .raw, squelchDBFS: -100, audioEnabled: false, volume: 0)
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            var retuned = set
            var retunedSlice = retuned.slices[0]
            retunedSlice.centerFrequencyHz += 1_000
            try retuned.update(retunedSlice)
            _ = try await processor.applyVFOSet(retuned, audioEnabled: false, volume: 0)
            _ = try await processor.applyVFOSet(set, audioEnabled: false, volume: 0)
            await processor.reset()

            try expectEqual(trace.active, 1)
            try expectEqual(trace.maximumActive, 1)
            try expect(trace.counts.isEmpty)
            try expectEqual(trace.resets, 0)

            gate.open()
            await registry.waitUntilIdle()
            try expectEqual(trace.maximumActive, 1)
            try expectEqual(trace.resets, 1)
            try expectEqual(trace.counts, [12_000])

            let recovered = try await integrationProcessDecoderInput(processor, input)
            try expectEqual(recovered.packets.count, 1)
            try expectEqual(recovered.packets.first?.packet.frame, frame)
            try expectEqual(trace.maximumActive, 1)
            try expect(trace.counts.count > 1)
        },
        TestCase(name: "motion receiver captures short bursts anywhere in RTL and Pluto blocks without changing display") {
            for offset in [0, 16_128, 32_256] {
                try await verifyMotionBurst(blockSize: 32_768, rateHz: 2_048_000, fftSize: 2_048,
                                            offset: offset, detector: .average)
            }
            try await verifyMotionBurst(blockSize: 16_384, rateHz: 2_097_152, fftSize: 32_768,
                                        offset: 0, detector: .peakHold)
            try await verifyMotionBurst(blockSize: 16_897, rateHz: 2_097_152, fftSize: 2_048,
                                        offset: 16_385, detector: .minHold)
        },
        TestCase(name: "decoder motion integration clears partial FFTs only on marked empty input") {
            let slice = integrationSlice(UUID(), mode: .raw)
            let set = try integrationSet([slice], selectedSliceID: slice.id)
            let processor = try ReceiverProcessor(set, fftSize: 64, renderer: IntegrationRenderer())
            try await processor.configureMotionClip(enabled: true, thresholdDB: 6)
            await processor.setMotionClipArmed(true)
            let tone = integrationMotionBuffer(index: 0, tone: true)
            func frame(_ samples: [Float], _ index: UInt64, gap: Bool = false) -> IQBuffer {
                IQBuffer(samples: samples, sampleRate: tone.sampleRate, centerFrequency: tone.centerFrequency,
                         firstSampleIndex: index, discontinuity: gap)
            }
            let initial = try await processor.process(frame(Array(repeating: 0, count: 126), 0))
            try expectEqual(initial.motionSnapshot?.recorder?.preRollSamples, 63)
            let empty = try await processor.process(frame([], 63))
            try expectEqual(empty.motionSnapshot?.recorder, initial.motionSnapshot?.recorder)
            let marked = try await processor.process(frame([], 63, gap: true))
            try expectEqual(marked.motionSnapshot?.recorder?.streamResetCount, 1)
            try expectEqual(marked.motionSnapshot?.recorder?.bufferedBytes, 0)
            _ = try await processor.process(frame(Array(tone.samples.prefix(2)), 63))
            let fresh = try await processor.process(frame(Array(tone.samples[2..<128]), 64))
            try expectEqual(fresh.motionSnapshot?.recorder?.preRollSamples, 64)
            try expectEqual(fresh.motionSnapshot?.recorder?.phase, .idle)
            try expectEqual(fresh.motionSnapshot?.armed, true)
        },
        TestCase(name: "decoder motion integration routes raw IQ motion clips through receiver snapshot") {
            let slice = integrationSlice(UUID(), mode: .raw)
            let set = try integrationSet([slice], selectedSliceID: slice.id)
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                iqCorrectionConfiguration: IQCorrectionConfiguration(swapIQ: true),
                renderer: IntegrationRenderer()
            )
            await processor.configure(mode: .raw, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.configureMotionClip(enabled: true, thresholdDB: 6)
            await processor.setMotionClipArmed(true)
            let baseline = integrationMotionBuffer(index: 0, dc: true)
            let buffers = try await integrationCaptureMotionClip(processor)
            try expectEqual(buffers.first?.samples, baseline.samples)
            try expect(buffers.count >= 2)
            let motion = await processor.motionSnapshot()
            try expect(motion.enabled)
            try expect(motion.armed)
            try expectEqual(motion.thresholdDB, 6)
            try expectEqual(motion.completedClipCount, 1)
            try expectEqual(motion.recorder?.preRollSamples, 0)
        },
        TestCase(name: "decoder motion integration disarm during recording releases retained buffers") {
            let slice = integrationSlice(UUID(), mode: .raw)
            let set = try integrationSet([slice], selectedSliceID: slice.id)
            let processor = try ReceiverProcessor(set, fftSize: 512, renderer: IntegrationRenderer())
            await processor.configure(mode: .raw, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.configureMotionClip(enabled: true, thresholdDB: 6)
            await processor.setMotionClipArmed(true)
            _ = try await processor.process(integrationMotionBuffer(index: 0, dc: true))
            _ = try await processor.process(integrationMotionBuffer(index: 1, tone: true))
            let recording = await processor.motionSnapshot()
            try expectEqual(recording.recorder?.isRecording, true)
            try expect((recording.recorder?.bufferedBytes ?? 0) > 0)

            await processor.setMotionClipArmed(false)
            let disarmed = await processor.motionSnapshot()
            try expect(!disarmed.armed)
            try expectEqual(disarmed.status, "Motion clips ready")
            try expectEqual(disarmed.recorder?.isRecording, false)
            try expectEqual(disarmed.recorder?.bufferedBytes, 0)
            try expectEqual(disarmed.recorder?.activeSamples, 0)
            try expectEqual(disarmed.recorder?.preRollSamples, 0)

            _ = try await processor.process(integrationMotionBuffer(index: 2))
            let idle = await processor.motionSnapshot()
            try expectEqual(idle.recorder?.bufferedBytes, 0)
            await processor.setMotionClipArmed(true)
            let rearmed = await processor.motionSnapshot()
            try expect(rearmed.armed)
            try expectEqual(rearmed.recorder?.isExhausted, false)
        },
        TestCase(name: "decoder motion integration reset clears decoder packets and motion budget") {
            let slice = integrationSlice(UUID())
            let set = try integrationSet([slice], selectedSliceID: slice.id)
            let processor = try ReceiverProcessor(set, fftSize: 512, renderer: IntegrationRenderer())
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await processor.setDecoderEnabled(true)
            let frame = IntegrationAX25Fixture.frame(text: "reset")
            let input = IntegrationAX25Fixture.amIQ(IntegrationAX25Fixture.audio(frame), carrierOffsetHz: 0)
            let decoded = try await integrationProcessDecoderInput(processor, input)
            try expectEqual(decoded.packets.count, 1)

            await processor.configure(mode: .raw, squelchDBFS: -100, audioEnabled: false, volume: 0)
            let modeReset = await processor.decoderSnapshot()
            try expect(modeReset.enabled)
            try expect(modeReset.packets.isEmpty)
            try expectEqual(modeReset.job?.state, .idle)
            await processor.configure(mode: .am, squelchDBFS: -100, audioEnabled: false, volume: 0)
            let decodedAgain = try await integrationProcessDecoderInput(processor, input)
            try expectEqual(decodedAgain.packets.count, 1)
            await processor.reset()
            let reset = await processor.decoderSnapshot()
            try expect(reset.enabled)
            try expect(reset.packets.isEmpty)
            try expectEqual(reset.job?.state, .idle)

            let rawSlice = integrationSlice(UUID(), mode: .raw)
            let rawSet = try integrationSet([rawSlice], selectedSliceID: rawSlice.id)
            let motionProcessor = try ReceiverProcessor(rawSet, fftSize: 512, renderer: IntegrationRenderer())
            await motionProcessor.configure(mode: .raw, squelchDBFS: -100, audioEnabled: false, volume: 0)
            try await motionProcessor.configureMotionClip(enabled: true, thresholdDB: 6)
            await motionProcessor.setMotionClipArmed(true)
            _ = try await integrationCaptureMotionClip(motionProcessor)
            let beforeReset = await motionProcessor.motionSnapshot()
            try expectEqual(beforeReset.completedClipCount, 1)
            await motionProcessor.reset()
            let motionReset = await motionProcessor.motionSnapshot()
            try expect(motionReset.enabled)
            try expect(motionReset.armed)
            try expectEqual(motionReset.completedClipCount, 0)
            try expectEqual(motionReset.recorder?.bufferedBytes, 0)
            try expectEqual(motionReset.recorder?.activeSamples, 0)
            try expectEqual(motionReset.recorder?.isExhausted, false)
        }
    ]
}
