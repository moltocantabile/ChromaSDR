import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private final class DecoderGate: @unchecked Sendable {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var opened = false
    private var hasEntered = false

    func block() {
        lock.lock()
        let shouldWait = !opened
        if shouldWait { hasEntered = true }
        lock.unlock()
        if shouldWait { release.wait() }
    }

    var didEnter: Bool {
        lock.lock()
        defer { lock.unlock() }
        return hasEntered
    }

    func waitUntilEntered() async throws {
        for _ in 0..<2_000 {
            if didEnter { return }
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

private final class SerialTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private var maximumActive = 0
    private var starts: [String] = []
    private var resets: [String] = []
    private var events: [String] = []

    func start(_ id: String) {
        lock.lock()
        starts.append(id)
        events.append("decode:\(id)")
        active += 1
        maximumActive = max(maximumActive, active)
        lock.unlock()
    }

    func reset(_ id: String) {
        lock.lock()
        resets.append(id)
        events.append("reset:\(id)")
        active += 1
        maximumActive = max(maximumActive, active)
        lock.unlock()
    }

    func end() {
        lock.lock()
        active -= 1
        lock.unlock()
    }

    var snapshot: (maximumActive: Int, starts: [String], resets: [String], events: [String]) {
        lock.lock()
        defer { lock.unlock() }
        return (maximumActive, starts, resets, events)
    }
}

private struct FakeDecoder: DecoderTask {
    let id: String
    var gate: DecoderGate?
    var tracker: SerialTracker?
    var failurePrefix: Data?

    func inputByteCount(_ input: Data) -> Int { input.count }

    func decode(_ input: Data, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> Data {
        tracker?.start(id)
        defer { tracker?.end() }
        progress(DecoderProgress(fraction: 0.25))
        gate?.block()
        progress(DecoderProgress(fraction: 0.75))
        if let failurePrefix, input.starts(with: failurePrefix) {
            throw NSError(domain: "DecoderRegistryTests", code: 7,
                          userInfo: [NSLocalizedDescriptionKey: "Synthetic decoder failure"])
        }
        return input
    }

    func reset() {
        defer { tracker?.end() }
        tracker?.reset(id)
    }
}

private func registryJob(_ snapshot: DecoderRegistrySnapshot, _ id: String) throws -> DecoderJobSnapshot {
    guard let job = snapshot.jobs.first(where: { $0.decoderID == id }) else {
        throw TestFailure("Missing decoder snapshot for \(id)")
    }
    return job
}

private func waitForIdle(_ registry: DecoderRegistry) async {
    await registry.waitUntilIdle()
}

private enum RegistryAX25Fixture {
    static let frame = Data([
        0x82, 0xa0, 0xa4, 0xa6, 0x40, 0x40, 0x60, 0x9c, 0x60, 0x86, 0x82, 0x98, 0x98, 0x72,
        0xae, 0x92, 0x88, 0x8a, 0x62, 0x40, 0xe2, 0xae, 0x92, 0x88, 0x8a, 0x64, 0x40, 0x65,
        0x03, 0xf0, 0x3e, 0x46, 0x69, 0x78, 0x74, 0x75, 0x72, 0x65, 0x20, 0x70, 0x61, 0x63,
        0x6b, 0x65, 0x74, 0xff, 0xff, 0x7e, 0x00, 0x32, 0xb4
    ])

    static func audio() -> [Float] {
        var dataBits: [UInt8] = []
        for byte in frame {
            for bit in 0..<8 { dataBits.append(UInt8((byte >> bit) & 1)) }
        }
        var stuffed: [UInt8] = []
        var ones = 0
        for bit in dataBits {
            stuffed.append(bit)
            ones = bit == 1 ? ones + 1 : 0
            if ones == 5 { stuffed.append(0); ones = 0 }
        }
        let flag: [UInt8] = [0, 1, 1, 1, 1, 1, 1, 0]
        let bits = Array(repeating: flag, count: 8).flatMap { $0 } + stuffed + flag + flag
        var level = true
        let levels = bits.map { bit -> Bool in
            if bit == 0 { level.toggle() }
            return level
        }
        var phase = 0.73
        var samples: [Float] = []
        for mark in levels {
            let frequency = mark ? 1_200.0 : 2_200.0
            for _ in 0..<40 {
                samples.append(Float(0.6 * sin(phase)))
                phase += 2 * .pi * frequency / 48_000
            }
        }
        return samples
    }
}

public func decoderRegistryTests() -> [TestCase] {
    [
        TestCase(name: "decoder registry explicit registration routes inputs and publishes completion snapshots") {
            let registry = DecoderRegistry()
            try registry.register(FakeDecoder(id: "alpha"))
            try registry.register(FakeDecoder(id: "beta"))
            let initial = registry.snapshot()
            try expect(initial.isIdle)
            try expectEqual(initial.jobs.map(\.decoderID), ["alpha", "beta"])
            try expect(initial.jobs.allSatisfy { $0.state == .idle && $0.output == nil })

            let alphaID = try registry.submit(Data("alpha-input".utf8), decoderID: "alpha")
            await waitForIdle(registry)
            let alpha = try registryJob(registry.snapshot(), "alpha")
            try expectEqual(alpha.state, .completed)
            try expectEqual(alpha.activeJobID, nil)
            try expectEqual(alpha.lastCompletedJobID, alphaID)
            try expectEqual(alpha.output as? Data, Data("alpha-input".utf8))
            try expectEqual(alpha.progress?.fraction, 1)
            try expectEqual(alpha.completedJobs, 1)

            let betaID = try registry.submit(Data("beta-input".utf8), decoderID: "beta")
            await waitForIdle(registry)
            let beta = try registryJob(registry.snapshot(), "beta")
            try expectEqual(beta.lastCompletedJobID, betaID)
            try expectEqual(beta.output as? Data, Data("beta-input".utf8))
            try expectEqual(alpha.output as? Data, Data("alpha-input".utf8))
            await registry.waitUntilIdle()
        },
        TestCase(name: "decoder registry rejects duplicate unknown oversized and mistyped inputs within bounds") {
            let registry = DecoderRegistry(maximumInputBytes: 4, maximumRegisteredDecoders: 1)
            try registry.register(FakeDecoder(id: "bounded"))
            do {
                try registry.register(FakeDecoder(id: "bounded"))
                throw TestFailure("Expected duplicate registration rejection")
            } catch is DecoderRegistryError {
                // Expected duplicate rejection.
            }
            do {
                try registry.register(FakeDecoder(id: "extra"))
                throw TestFailure("Expected registry capacity rejection")
            } catch is DecoderRegistryError {
                // Expected capacity rejection.
            }
            do {
                _ = try registry.submit(Data([1]), decoderID: "missing")
                throw TestFailure("Expected unknown decoder rejection")
            } catch is DecoderRegistryError {
                // Expected unknown decoder rejection.
            }
            do {
                _ = try registry.submit(Data([1, 2, 3, 4, 5]), decoderID: "bounded")
                throw TestFailure("Expected oversized input rejection")
            } catch is DecoderRegistryError {
                // Expected size rejection.
            }
            do {
                _ = try registry.submit("wrong type", decoderID: "bounded")
                throw TestFailure("Expected input type rejection")
            } catch is DecoderRegistryError {
                // Expected type rejection.
            }
            let snapshot = registry.snapshot()
            try expect(snapshot.isIdle)
            let job = try registryJob(snapshot, "bounded")
            try expectEqual(job.rejectedInputs, 2)
            try expectEqual(job.completedJobs, 0)
            try expectEqual(job.pendingInputBytes, 0)
        },
        TestCase(name: "decoder registry keeps only the latest pending input and discards stale active results") {
            let gate = DecoderGate()
            let registry = DecoderRegistry()
            try registry.register(FakeDecoder(id: "latest", gate: gate))
            let activeID = try registry.submit(Data("active".utf8), decoderID: "latest")
            try await gate.waitUntilEntered()
            try expectEqual(try registryJob(registry.snapshot(), "latest").progress?.fraction, 0.25)
            let oldPendingID = try registry.submit(Data("old-pending".utf8), decoderID: "latest")
            let latestID = try registry.submit(Data("latest".utf8), decoderID: "latest")
            try expect(latestID > oldPendingID && oldPendingID > activeID)
            let queued = try registryJob(registry.snapshot(), "latest")
            try expectEqual(queued.state, .queued)
            try expectEqual(queued.queuedJobID, latestID)
            try expectEqual(queued.pendingInputBytes, 6)
            try expect(queued.progress == nil)
            try expectEqual(queued.supersededInputs, 1)

            gate.open()
            await waitForIdle(registry)
            let completed = try registryJob(registry.snapshot(), "latest")
            try expectEqual(completed.state, .completed)
            try expectEqual(completed.lastCompletedJobID, latestID)
            try expectEqual(completed.output as? Data, Data("latest".utf8))
            try expectEqual(completed.completedJobs, 1)
            try expectEqual(completed.progress?.fraction, 1)
        },
        TestCase(name: "decoder registry cancellation invalidates in-flight output and permits later work") {
            let gate = DecoderGate()
            let registry = DecoderRegistry()
            try registry.register(FakeDecoder(id: "cancel", gate: gate))
            let staleID = try registry.submit(Data("stale".utf8), decoderID: "cancel")
            try await gate.waitUntilEntered()
            registry.cancel(decoderID: "cancel")
            let cancelled = try registryJob(registry.snapshot(), "cancel")
            try expectEqual(cancelled.state, .cancelled)
            try expectEqual(cancelled.lastCancelledJobID, staleID)
            try expectEqual(cancelled.cancelledJobs, 1)
            try expect(cancelled.output == nil)
            try expect(!registry.snapshot().isIdle)

            let freshID = try registry.submit(Data("fresh".utf8), decoderID: "cancel")
            gate.open()
            await waitForIdle(registry)
            let completed = try registryJob(registry.snapshot(), "cancel")
            try expectEqual(completed.state, .completed)
            try expectEqual(completed.lastCompletedJobID, freshID)
            try expectEqual(completed.output as? Data, Data("fresh".utf8))
            try expectEqual(completed.cancelledJobs, 1)
        },
        TestCase(name: "decoder registry cancel all drops pending work and reports idle after the worker exits") {
            let gate = DecoderGate()
            let registry = DecoderRegistry()
            try registry.register(FakeDecoder(id: "a", gate: gate))
            try registry.register(FakeDecoder(id: "b"))
            _ = try registry.submit(Data("active".utf8), decoderID: "a")
            try await gate.waitUntilEntered()
            _ = try registry.submit(Data("pending-a".utf8), decoderID: "a")
            _ = try registry.submit(Data("pending-b".utf8), decoderID: "b")
            registry.cancelAll()
            let stopped = registry.snapshot()
            try expect(!stopped.isIdle)
            try expectEqual(try registryJob(stopped, "a").cancelledJobs, 2)
            try expectEqual(try registryJob(stopped, "b").state, .cancelled)
            gate.open()
            await waitForIdle(registry)
            let idle = registry.snapshot()
            try expect(idle.isIdle)
            try expect(idle.jobs.allSatisfy { $0.output == nil && $0.queuedJobID == nil })
        },
        TestCase(name: "decoder registry captures progress errors and recovers on the next input") {
            let gate = DecoderGate()
            let registry = DecoderRegistry()
            try registry.register(FakeDecoder(id: "errors", gate: gate, failurePrefix: Data("fail".utf8)))
            _ = try registry.submit(Data("fail".utf8), decoderID: "errors")
            try await gate.waitUntilEntered()
            gate.open()
            await waitForIdle(registry)
            let failed = try registryJob(registry.snapshot(), "errors")
            try expectEqual(failed.state, .failed)
            try expectEqual(failed.lastError, "Synthetic decoder failure")
            try expectEqual(failed.failedJobs, 1)
            try expect(failed.output == nil)

            _ = try registry.submit(Data("recover".utf8), decoderID: "errors")
            await waitForIdle(registry)
            let recovered = try registryJob(registry.snapshot(), "errors")
            try expectEqual(recovered.state, .completed)
            try expect(recovered.lastError == nil)
            try expectEqual(recovered.output as? Data, Data("recover".utf8))
        },
        TestCase(name: "decoder registry serializes different decoders in submission order") {
            let gate = DecoderGate()
            let tracker = SerialTracker()
            let registry = DecoderRegistry()
            try registry.register(FakeDecoder(id: "first", gate: gate, tracker: tracker))
            try registry.register(FakeDecoder(id: "second", tracker: tracker))
            _ = try registry.submit(Data("one".utf8), decoderID: "first")
            try await gate.waitUntilEntered()
            _ = try registry.submit(Data("two".utf8), decoderID: "second")
            try expectEqual(tracker.snapshot.starts, ["first"])
            gate.open()
            await waitForIdle(registry)
            let observed = tracker.snapshot
            try expectEqual(observed.maximumActive, 1)
            try expectEqual(observed.starts, ["first", "second"])
        },
        TestCase(name: "decoder registry reset cancels active and queued jobs before later work") {
            let gate = DecoderGate()
            let tracker = SerialTracker()
            let registry = DecoderRegistry()
            try registry.register(FakeDecoder(id: "reset", gate: gate, tracker: tracker))
            _ = try registry.submit(Data("active".utf8), decoderID: "reset")
            try await gate.waitUntilEntered()
            _ = try registry.submit(Data("queued".utf8), decoderID: "reset")
            registry.reset(decoderID: "reset")
            let cancelled = try registryJob(registry.snapshot(), "reset")
            try expectEqual(cancelled.state, .cancelled)
            try expectEqual(cancelled.cancelledJobs, 2)
            try expect(cancelled.queuedJobID == nil)
            try expect(cancelled.output == nil)
            try expect(!registry.snapshot().isIdle)
            try expectEqual(tracker.snapshot.events, ["decode:reset"])

            _ = try registry.submit(Data("fresh".utf8), decoderID: "reset")
            gate.open()
            await waitForIdle(registry)
            let observed = tracker.snapshot
            try expectEqual(observed.events, ["decode:reset", "reset:reset", "decode:reset"])
            try expectEqual(observed.resets, ["reset"])
            try expectEqual(observed.maximumActive, 1)
            let completed = try registryJob(registry.snapshot(), "reset")
            try expectEqual(completed.state, .completed)
            try expectEqual(completed.cancelledJobs, 2)
            try expectEqual(completed.completedJobs, 1)
            try expectEqual(completed.output as? Data, Data("fresh".utf8))
        },
        TestCase(name: "decoder registry reset is a coalesced barrier before later jobs") {
            let tracker = SerialTracker()
            let registry = DecoderRegistry()
            try registry.register(FakeDecoder(id: "barrier", tracker: tracker))
            registry.reset(decoderID: "barrier")
            registry.reset(decoderID: "barrier")
            try expect(!registry.snapshot().isIdle)
            _ = try registry.submit(Data("later".utf8), decoderID: "barrier")
            await waitForIdle(registry)
            let observed = tracker.snapshot
            try expectEqual(observed.events, ["reset:barrier", "decode:barrier"])
            try expectEqual(observed.resets, ["barrier"])
            try expectEqual(observed.maximumActive, 1)
            let completed = try registryJob(registry.snapshot(), "barrier")
            try expectEqual(completed.output as? Data, Data("later".utf8))
        },
        TestCase(name: "decoder registry AX.25 reset clears partial decoder state") {
            let registry = DecoderRegistry()
            try registry.register(AX25DecoderTask())
            let audio = RegistryAX25Fixture.audio()
            let midpoint = audio.count / 2
            _ = try registry.submit(AudioBuffer(samples: Array(audio.prefix(midpoint)), sampleRate: 48_000), decoderID: "ax25")
            await waitForIdle(registry)
            try expectEqual(try registryJob(registry.snapshot(), "ax25").output as? [AX25Packet], [])

            registry.reset(decoderID: "ax25")
            await waitForIdle(registry)
            let reset = try registryJob(registry.snapshot(), "ax25")
            try expectEqual(reset.state, .idle)
            try expect(reset.output == nil)

            _ = try registry.submit(AudioBuffer(samples: Array(audio.suffix(audio.count - midpoint)), sampleRate: 48_000), decoderID: "ax25")
            await waitForIdle(registry)
            try expectEqual(try registryJob(registry.snapshot(), "ax25").output as? [AX25Packet], [])

            _ = try registry.submit(AudioBuffer(samples: audio, sampleRate: 48_000), decoderID: "ax25")
            await waitForIdle(registry)
            let packets = try registryJob(registry.snapshot(), "ax25").output as? [AX25Packet]
            try expectEqual(packets?.count, 1)
        },
        TestCase(name: "decoder registry AX.25 adapter routes audio to a typed packet snapshot") {
            let registry = DecoderRegistry()
            try registry.register(AX25DecoderTask())
            let audio = RegistryAX25Fixture.audio()
            _ = try registry.submit(AudioBuffer(samples: audio, sampleRate: 48_000), decoderID: "ax25")
            await waitForIdle(registry)
            let job = try registryJob(registry.snapshot(), "ax25")
            try expectEqual(job.state, .completed)
            guard let packets = job.output as? [AX25Packet] else { throw TestFailure("Missing typed AX.25 output") }
            try expectEqual(packets.count, 1)
            try expectEqual(packets.first?.frame, RegistryAX25Fixture.frame)
            try expectEqual(packets.first?.source.display, "N0CALL-9")
            try expectEqual(packets.first?.repeaters.map(\.display), ["WIDE1-1*", "WIDE2-2"])
        }
    ]
}
