import ChromaSDRCore
import ChromaSDRHardware
import Foundation

private func replayedRTLBlock(_ index: Int) -> [UInt8] {
    let start = index * 65_536
    return (start..<(start + 65_536)).map { UInt8(truncatingIfNeeded: ($0 % 3_760) * 149 + 37) }
}

private final class TestRTLInput: RTLDeviceIO, @unchecked Sendable {
    enum Mode {
        case normal, legacy, badCount, missingBytes, disconnected, readFailure
        case failedRetune, failedLegacyRetune, failedReset, failedLegacyReset, holdCancellation
        case repeatedFIFO, legacyRepeatedFIFO, legacyOddCount
        case failedDrain, unsolicitedMissingTransfer
    }
    private let mode: Mode
    private let lock = NSLock()
    private var stopped = false
    private var reading = false
    private var stale = false
    private var tuning: ReceiverConfiguration?
    private var bias: BiasTeeState = .off
    private var history = [String]()
    private var legacyBlock = 0
    let allowReturn = DispatchSemaphore(value: 0)
    let cancellation = AsyncStream<Void>.makeStream()
    var events: [String] { lock.withLock { history } }
    var supportsAsyncRead: Bool {
        ![.legacy, .failedLegacyRetune, .failedLegacyReset, .legacyRepeatedFIFO, .legacyOddCount].contains(mode)
    }
    var biasTeeState: BiasTeeState { lock.withLock { bias } }

    init(_ mode: Mode) { self.mode = mode }

    func configure(_ configuration: ReceiverConfiguration) throws {
        try lock.withLock {
            if reading { throw TestFailure("Reconfigured before joining the reader") }
            if !history.isEmpty, mode == .failedRetune || mode == .failedLegacyRetune {
                throw SDRError.io("Tuner failed")
            }
            history.append("configure")
            tuning = configuration
            stale = true
        }
    }
    func resetBuffer() throws {
        try lock.withLock {
            if reading { throw TestFailure("Reset the FIFO during a native read") }
            if history.contains("reset"), mode == .failedReset || mode == .failedLegacyReset {
                throw SDRError.io("FIFO reset failed")
            }
            history.append("reset")
            stale = false
        }
    }
    func readback(manualGain: Bool) -> ReceiverReadback {
        lock.withLock {
            ReceiverReadback(frequencyHz: tuning?.hardwareFrequencyHz, sampleRateHz: tuning?.sampleRate,
                             gainDB: manualGain ? tuning?.gainDB : nil, bandwidthHz: nil)
        }
    }
    func setBiasTee(enabled: Bool) { lock.withLock { bias = enabled ? .on : .off } }
    func forceBiasTeeOff() { setBiasTee(enabled: false) }
    func cancelRead() { lock.withLock { stopped = true } }
    func read(into buffer: inout [UInt8], requestedCount: Int) throws -> Int {
        guard !supportsAsyncRead else { throw SDRError.io("Unexpected synchronous read") }
        let stale = lock.withLock { reading = true; return self.stale }
        defer { lock.withLock { reading = false } }
        if mode == .legacyOddCount { return 3 }
        if mode == .legacyRepeatedFIFO {
            let index = lock.withLock { defer { legacyBlock += 1 }; return legacyBlock }
            guard index < 3 else { throw TestFailure("Replayed legacy samples were never rejected") }
            buffer = replayedRTLBlock(index)
            return buffer.count
        }
        if mode == .failedLegacyRetune || mode == .failedLegacyReset {
            cancellation.continuation.yield()
            guard allowReturn.wait(timeout: .now() + 2) == .success else { throw TestFailure("Legacy read timeout") }
        }
        Thread.sleep(forTimeInterval: 0.002)
        buffer[0] = stale ? 255 : 0
        buffer[1] = 255
        return 2
    }

    func cancelAsyncRead() {
        lock.withLock {
            stopped = true
            history.append("cancel")
        }
        cancellation.continuation.yield()
    }

    func readAsync(_ callback: RTLSampleCallback, context: UnsafeMutableRawPointer, byteCount: UInt32) -> Int32 {
        guard byteCount == 65_536 else { return -2 }
        lock.withLock {
            stopped = false
            reading = true
            history.append("begin")
        }
        defer {
            lock.withLock {
                reading = false
                history.append("end")
            }
            cancellation.continuation.finish()
        }
        if mode == .disconnected { return 0 }
        if mode == .readFailure { return -3 }
        if mode == .unsolicitedMissingTransfer { return -5 }
        if mode == .missingBytes { callback(nil, 4, context); return 0 }
        if mode == .repeatedFIFO {
            for index in 0..<3 {
                var bytes = replayedRTLBlock(index)
                callback(&bytes, byteCount, context)
                if lock.withLock({ stopped }) { return 0 }
            }
            return -4
        }
        var block: [UInt8] = [lock.withLock { stale } ? 255 : 0, 255, 127, 128]
        for _ in 0..<1_000 {
            callback(&block, mode == .badCount ? 3 : 4, context)
            if lock.withLock({ stopped }) {
                // Drivers can drain more callbacks before the native call returns.
                callback(&block, 4, context)
                if mode == .holdCancellation { _ = allowReturn.wait(timeout: .now() + 2) }
                if mode == .failedDrain { return -5 }
                return 0
            }
            Thread.sleep(forTimeInterval: 0.002)
        }
        return -4
    }
}

private func startRTL(_ mode: TestRTLInput.Mode = .normal) async throws -> (TestRTLInput, RTLDevice) {
    let input = TestRTLInput(mode)
    let descriptor = DeviceDescriptor(
        id: "rtl-test", name: "RTL test", transport: .rtlSDR,
        frequencyRange: 24_000_000...1_766_000_000, sampleRates: [1_024_000, 2_048_000],
        gainRange: 0...49.6
    )
    let device = RTLDevice(descriptor: descriptor, handle: input)
    try await device.start(configuration: ReceiverConfiguration())
    return (input, device)
}

func rtlAsyncTests() -> [TestCase] {
    [
        TestCase(name: "RTL async uses serialized transfers for the affected 0.9 driver only") {
            try expect(RTLSDR.requiresSerializedReads(version: 9))
            try expect(!RTLSDR.requiresSerializedReads(version: nil))
            try expect(!RTLSDR.requiresSerializedReads(version: 10))
            try expect(!RTLSDR.requiresSerializedReads(version: 0x0001_0009))
        },
        TestCase(name: "RTL async and legacy readers reject exact FIFO replay before publishing invalid samples") {
            for mode in [TestRTLInput.Mode.repeatedFIFO, .legacyRepeatedFIFO, .legacyOddCount] {
                let (input, device) = try await startRTL(mode)
                try await device.setBiasTee(enabled: true)
                var iterator = device.samples().makeAsyncIterator()
                try expectEqual(await iterator.next(), nil)
                guard case let .io(message) = await device.lastError else { throw TestFailure("Missing RTL data failure") }
                if mode == .legacyOddCount {
                    try expect(message.contains("invalid sample block"))
                } else {
                    try expect(message.contains("1,880") && message.contains("Refresh Devices"))
                }
                try expectEqual(await device.biasTeeState, .off)
                try expectEqual(await device.readback(), nil)
                try expectEqual(input.events.contains("cancel"), mode == .repeatedFIFO)
                await device.stop()
            }
        },
        TestCase(name: "RTL async integrity accepts silence, quantized tones and isolated repeats without losing indices") {
            let config = ReceiverConfiguration()
            let output = AsyncStream<IQBuffer>.makeStream()
            var writer = IndexedIQWriter(output.continuation)
            var integrity = RTLStreamGuard()
            func feed(_ bytes: [UInt8]) throws {
                _ = try bytes.withUnsafeBytes { try integrity.write($0, configuration: config, to: &writer) }
            }
            let silence = [UInt8](repeating: 128, count: 65_536)
            var tone = [UInt8]()
            for i in 0..<65_536 {
                let phase = 2 * Double.pi * Double(i % 1_880) * 171 / 1_880
                tone.append(UInt8((127.5 + 90 * cos(phase)).rounded()))
                tone.append(UInt8((127.5 + 90 * sin(phase)).rounded()))
            }
            var changed = replayedRTLBlock(1)
            changed[changed.count - 1] ^= 1
            let blocks = [silence, silence, Array(tone.prefix(65_536)), Array(tone.suffix(65_536)),
                          replayedRTLBlock(0), changed, replayedRTLBlock(0), replayedRTLBlock(0), [127, 128]]
            for block in blocks { try feed(block) }
            output.continuation.finish()
            var frames = output.stream.makeAsyncIterator()
            var index: UInt64 = 0
            for block in blocks {
                guard let frame = await frames.next() else { throw TestFailure("Dropped valid RTL block") }
                try expectEqual(frame.firstSampleIndex, index)
                try expectEqual(frame.samples, IQConversion.unsigned8(block, centerFrequency: 0, sampleRate: 1).samples)
                index += UInt64(block.count / 2)
            }
            try expectEqual(await frames.next(), nil)
        },
        TestCase(name: "RTL async reader retunes between transfers and keeps stream indices") {
            let (input, device) = try await startRTL()
            var iterator = device.samples().makeAsyncIterator()
            guard let first = await iterator.next() else { throw TestFailure("No first frame") }
            try expectEqual(first.firstSampleIndex, 0)
            try expect(!first.discontinuity)
            try expectEqual(first.samples, IQConversion.unsigned8([0, 255, 127, 128], centerFrequency: 0, sampleRate: 1).samples)
            let next = ReceiverConfiguration(centerFrequency: 101_000_000, sampleRate: 1_024_000)
            try await device.update(configuration: next)
            var expected = UInt64(first.count)
            var received = false
            while let frame = await iterator.next() {
                try expectEqual(frame.firstSampleIndex, expected)
                expected += UInt64(frame.count)
                if frame.centerFrequency == next.centerFrequency {
                    try expectEqual(frame.sampleRate, next.sampleRate)
                    try expect(frame.discontinuity)
                    received = true
                    break
                }
                try expect(!frame.discontinuity)
                try expectEqual(frame.centerFrequency, first.centerFrequency)
                try expectEqual(frame.sampleRate, first.sampleRate)
            }
            await device.stop()
            try expect(received)
            try expectEqual(input.events, ["configure", "reset", "begin", "cancel", "end",
                                          "configure", "reset", "begin", "cancel", "end"])
            try expectEqual(await device.lastError, nil)
        },
        TestCase(name: "RTL async never reuses a handle after a failed USB drain during retune") {
            let (input, device) = try await startRTL(.failedDrain)
            var iterator = device.samples().makeAsyncIterator()
            try expectEqual(await iterator.next()?.firstSampleIndex, 0)
            do {
                try await device.update(configuration: ReceiverConfiguration(centerFrequency: 101_000_000))
                throw TestFailure("Failed transfer cancellation was ignored")
            } catch SDRError.io(let message) {
                try expect(message.contains("(-5)"))
            }
            try expectEqual(input.events, ["configure", "reset", "begin", "cancel", "end"])
            try expectEqual(await device.readback(), nil)
            do {
                try await device.start(configuration: ReceiverConfiguration())
                throw TestFailure("Restarted after failed cancellation without reopening")
            } catch SDRError.io(let message) { try expect(message.contains("Reopen")) }
            try expectEqual(input.events.filter { $0 == "configure" }.count, 1)
            await device.stop()
        },
        TestCase(name: "RTL async and legacy readers mark gain and trim changes once and ignore DSP edits") {
            for mode in [TestRTLInput.Mode.normal, .legacy] {
                let (input, device) = try await startRTL(mode)
                try await device.setBiasTee(enabled: true)
                var iterator = device.samples().makeAsyncIterator()
                var continuity = IQContinuity(expectedFirstIndex: 0)
                var configuration = ReceiverConfiguration()
                for fftSize in [2_048, 4_096] {
                    guard let frame = await iterator.next() else { throw TestFailure("No RTL frame") }
                    try expect(!continuity.observe(frame))
                    configuration.fftSize = fftSize
                    try await device.update(configuration: configuration)
                }
                try expectEqual(input.events.filter { $0 == "configure" }.count, 1)
                for stage in 1...2 {
                    if stage == 1 { configuration.gainDB = 32.8 }
                    else { configuration.correctionPPM = 12 }
                    try await device.update(configuration: configuration)
                    for _ in 0...32 {
                        guard let frame = await iterator.next() else { throw TestFailure("No retuned RTL frame") }
                        try expectEqual(frame.centerFrequency, configuration.centerFrequency)
                        try expectEqual(frame.sampleRate, configuration.sampleRate)
                        try expectEqual(frame.samples.first, -127.5 / Float(128))
                        if continuity.observe(frame) { break }
                    }
                    try expectEqual(continuity.discontinuities, stage)
                    try expectEqual(continuity.droppedSamples, 0)
                    let readback = await device.readback()
                    try expectEqual(readback?.gainDB, configuration.gainDB)
                    try expectEqual(readback?.frequencyHz, configuration.hardwareFrequencyHz)
                    guard let next = await iterator.next() else { throw TestFailure("RTL restart stopped early") }
                    try expect(!continuity.observe(next))
                }
                try expectEqual(await device.biasTeeState, .on)
                try expectEqual(input.events.filter { $0 == "reset" }.count, 3)
                await device.stop()
                try expectEqual(input.biasTeeState, .off)
            }
        },
        TestCase(name: "RTL async reader joins concurrent stops before restart and disables bias tee") {
            let (input, device) = try await startRTL()
            try await device.setBiasTee(enabled: true)
            var before = device.samples().makeAsyncIterator()
            try expectEqual(await before.next()?.firstSampleIndex, 0)
            async let one: Void = device.stop()
            async let two: Void = device.stop()
            _ = await (one, two)
            try expectEqual(input.events.last, "end")
            try expectEqual(await device.biasTeeState, .off)
            try await device.start(configuration: ReceiverConfiguration())
            var after = device.samples().makeAsyncIterator()
            try expectEqual(await after.next()?.firstSampleIndex, 0)
            await device.stop()
            try expectEqual(input.events.filter { $0 == "cancel" }.count, 2)
        },
        TestCase(name: "RTL async reader resolves queued retune on stop without restarting USB") {
            let (input, device) = try await startRTL(.holdCancellation)
            try await device.setBiasTee(enabled: true)
            var iterator = device.samples().makeAsyncIterator()
            try expectEqual(await iterator.next()?.firstSampleIndex, 0)
            let update = Task { try await device.update(configuration: ReceiverConfiguration(centerFrequency: 99_000_000)) }
            var signals = input.cancellation.stream.makeAsyncIterator()
            guard await signals.next() != nil else { throw TestFailure("Native cancellation was not requested") }
            let stop = Task { await device.stop() }
            let result = await update.result
            try expectEqual(input.biasTeeState, .off)
            try expectEqual(input.events.last, "cancel", "Reader should still be draining")
            do {
                try await device.setBiasTee(enabled: true)
                throw TestFailure("Enabled bias tee during shutdown")
            } catch SDRError.invalidConfiguration {}
            input.allowReturn.signal()
            await stop.value
            guard case let .failure(error) = result else { throw TestFailure("Stop applied a stale update") }
            try expectEqual(error as? SDRError, .disconnected)
            try expectEqual(input.events, ["configure", "reset", "begin", "cancel", "end"])
        },
        TestCase(name: "RTL async reader skips a cancelled retune and resumes the original tuning") {
            let (input, device) = try await startRTL(.holdCancellation)
            var iterator = device.samples().makeAsyncIterator()
            try expectEqual(await iterator.next()?.firstSampleIndex, 0)
            let update = Task { try await device.update(configuration: ReceiverConfiguration(centerFrequency: 99_000_000)) }
            var signals = input.cancellation.stream.makeAsyncIterator()
            guard await signals.next() != nil else { throw TestFailure("Native cancellation was not requested") }
            update.cancel()
            input.allowReturn.signal()
            do {
                try await update.value
                throw TestFailure("Cancelled retune unexpectedly succeeded")
            } catch is CancellationError {}
            repeat {
                try expectEqual(await iterator.next()?.centerFrequency, 100_000_000)
            } while input.events.last != "begin"
            input.allowReturn.signal()
            await device.stop()
            try expectEqual(input.events, ["configure", "reset", "begin", "cancel", "end", "begin", "cancel", "end"])
        },
        TestCase(name: "RTL async reader rejects invalid blocks and unexpected native exits") {
            for mode in [TestRTLInput.Mode.badCount, .missingBytes, .disconnected, .readFailure, .unsolicitedMissingTransfer] {
                let (input, device) = try await startRTL(mode)
                try await device.setBiasTee(enabled: true)
                var iterator = device.samples().makeAsyncIterator()
                try expectEqual(await iterator.next(), nil)
                let failure = await device.lastError
                if mode == .disconnected {
                    try expectEqual(failure, .disconnected)
                } else if case .io = failure {
                    try expectEqual(input.events.contains("cancel"), mode != .readFailure && mode != .unsolicitedMissingTransfer)
                } else {
                    throw TestFailure("Missing error for \(mode)")
                }
                try expectEqual(await device.readback(), nil)
                try expectEqual(await device.biasTeeState, .off)
                await device.stop()
            }
        },
        TestCase(name: "RTL async reader ends the stream on failed retune") {
            let (input, device) = try await startRTL(.failedRetune)
            var iterator = device.samples().makeAsyncIterator()
            try expectEqual(await iterator.next()?.firstSampleIndex, 0)
            do {
                try await device.update(configuration: ReceiverConfiguration(centerFrequency: 99_000_000))
                throw TestFailure("Retune unexpectedly succeeded")
            } catch SDRError.io("Tuner failed") {}
            while let old = await iterator.next() { try expectEqual(old.centerFrequency, 100_000_000) }
            try expectEqual(await device.lastError, .io("Tuner failed"))
            try expectEqual(input.events.last, "end")
            await device.stop()
        },
        TestCase(name: "RTL async reader falls back when the driver lacks the async API pair") {
            let (input, device) = try await startRTL(.legacy)
            var iterator = device.samples().makeAsyncIterator()
            try expectEqual(await iterator.next()?.count, 1)
            try expectEqual(await iterator.next()?.firstSampleIndex, 1)
            await device.stop()
            try expectEqual(input.events, ["configure", "reset"])
            try expectEqual(await device.lastError, nil)
        },
        TestCase(name: "RTL async fallback discards a blocked read after failed tuning or FIFO reset") {
            for mode in [TestRTLInput.Mode.failedLegacyRetune, .failedLegacyReset] {
                let (input, device) = try await startRTL(mode)
                try await device.setBiasTee(enabled: true)
                var iterator = device.samples().makeAsyncIterator()
                var signals = input.cancellation.stream.makeAsyncIterator()
                guard await signals.next() != nil else { throw TestFailure("Missing blocking legacy read") }
                let failure = SDRError.io(mode == .failedLegacyRetune ? "Tuner failed" : "FIFO reset failed")
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(50)) { input.allowReturn.signal() }
                do {
                    try await device.update(configuration: ReceiverConfiguration(centerFrequency: 99_000_000))
                    throw TestFailure("Legacy retune unexpectedly succeeded")
                } catch let error as SDRError { try expectEqual(error, failure) }
                try expectEqual(await iterator.next(), nil)
                try expectEqual(await device.lastError, failure)
                try expectEqual(await device.biasTeeState, .off)
                try expectEqual(await device.readback(), nil)
                await device.stop()
            }
        },
        TestCase(name: "RTL async and legacy updates flush stale bytes before the first transfer") {
            let configuration = ReceiverConfiguration(centerFrequency: 99_000_000)
            for mode in [TestRTLInput.Mode.normal, .legacy, .failedReset] {
                let (input, device) = try await startRTL(mode)
                if mode == .failedReset {
                    do {
                        try await device.update(configuration: configuration)
                        throw TestFailure("Missing FIFO reset failure")
                    } catch SDRError.io("FIFO reset failed") {}
                    try expectEqual(await device.readback(), nil)
                    try expectEqual(await device.lastError, .io("FIFO reset failed"))
                    var iterator = device.samples().makeAsyncIterator()
                    try expectEqual(await iterator.next(), nil)
                } else {
                    try await device.update(configuration: configuration)
                    try expectEqual(input.events, ["configure", "reset", "configure", "reset"])
                    var iterator = device.samples().makeAsyncIterator()
                    let first = await iterator.next()
                    try expectEqual(first?.samples.first, -127.5 / Float(128))
                    try expectEqual(first?.firstSampleIndex, 0)
                    try expectEqual(first?.discontinuity, false)
                    try expectEqual(first?.centerFrequency, configuration.centerFrequency)
                    try expectEqual(await device.readback()?.frequencyHz, configuration.centerFrequency)
                }
                await device.stop()
            }
        }
    ]
}
