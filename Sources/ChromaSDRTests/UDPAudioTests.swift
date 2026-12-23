import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private final class FakeUDPAudioSender: UDPAudioSending, @unchecked Sendable {
    private let lock = NSLock()
    private let autoComplete: Bool
    private var starts: [(host: String, port: UInt16)] = []
    private var stopCount = 0
    private var payloads: [Data] = []
    private var completions: [@Sendable (Error?) -> Void] = []
    private var startError: Error?
    private var sendError: Error?
    private var startGate: (entered: DispatchSemaphore, release: DispatchSemaphore)?

    init(autoComplete: Bool = true) {
        self.autoComplete = autoComplete
    }

    var startCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return starts.count
    }

    var lastHost: String? {
        lock.lock()
        defer { lock.unlock() }
        return starts.last?.host
    }

    var lastPort: UInt16? {
        lock.lock()
        defer { lock.unlock() }
        return starts.last?.port
    }

    var stops: Int {
        lock.lock()
        defer { lock.unlock() }
        return stopCount
    }

    var sentPayloads: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return payloads
    }

    func start(host: String, port: UInt16) throws {
        lock.lock()
        starts.append((host, port))
        let error = startError
        startError = nil
        let gate = startGate
        startGate = nil
        lock.unlock()
        if let error { throw error }
        gate?.entered.signal()
        gate?.release.wait()
    }

    func send(_ payload: Data, completion: @escaping @Sendable (Error?) -> Void) {
        lock.lock()
        payloads.append(payload)
        let error = sendError
        sendError = nil
        if error == nil, !autoComplete {
            completions.append(completion)
        }
        lock.unlock()
        if error != nil || autoComplete {
            completion(error)
        }
    }

    func stop() {
        lock.lock()
        stopCount += 1
        lock.unlock()
    }

    func failNextStart(_ error: Error) {
        lock.lock()
        startError = error
        lock.unlock()
    }

    func failNextSend(_ error: Error) {
        lock.lock()
        sendError = error
        lock.unlock()
    }

    func blockNextStart() -> (DispatchSemaphore, DispatchSemaphore) {
        let gate = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        lock.lock()
        startGate = gate
        lock.unlock()
        return gate
    }

    @discardableResult
    func completeNext() -> Bool {
        lock.lock()
        let completion = completions.isEmpty ? nil : completions.removeFirst()
        lock.unlock()
        guard let completion else { return false }
        completion(nil)
        return true
    }
}

private func udpMono(_ samples: [Float], sampleRate: Double = 48_000) -> ChromaSDRCore.AudioBuffer {
    ChromaSDRCore.AudioBuffer(samples: samples, sampleRate: sampleRate)
}

private func udpStereo(_ samples: [Float], sampleRate: Double = 48_000) -> ChromaSDRCore.AudioBuffer {
    ChromaSDRCore.AudioBuffer(samples: samples, sampleRate: sampleRate, channelLayout: .stereo)
}

private func waitForUDP(
    _ message: String,
    condition: @escaping @Sendable () -> Bool
) async throws {
    for _ in 0..<2_000 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(1))
    }
    throw TestFailure(message)
}

private func waitForUDPGate(_ gate: DispatchSemaphore) async -> Bool {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(returning: gate.wait(timeout: .now() + 1) == .success)
        }
    }
}

public func udpAudioTests() -> [TestCase] {
    [
        TestCase(name: "udp audio is disabled by default and ignores audio until explicitly started") {
            let sender = FakeUDPAudioSender()
            let sink = UDPAudioSink(sender: sender)
            let initial = sink.snapshot()
            try expect(!initial.isEnabled)
            try expect(!initial.isRunning)
            try expectEqual(initial.status, "UDP audio off")
            try expectEqual(initial.host, "")
            try expectEqual(initial.port, 0)

            sink.append(udpMono([0.5, -0.5]))
            await Task.yield()
            try expectEqual(sender.startCount, 0)
            try expectEqual(sender.sentPayloads.count, 0)
            try expectEqual(sink.snapshot().submittedFrames, 0)
            try sink.configure(enabled: false, host: "", port: 0)
        },
        TestCase(name: "udp audio mono packets are bounded little-endian S16LE with clamped samples") {
            let sender = FakeUDPAudioSender()
            let sink = UDPAudioSink(sender: sender)
            defer { sink.stop() }
            try sink.start(host: "127.0.0.1", port: 7_355)
            sink.append(udpMono([1, -1, 0.5, -0.5, 0.25, -0.25, .nan, .infinity]))
            try await waitForUDP("Mono packet was not sent") {
                sink.snapshot().sentPackets == 1
            }

            let payloads = sender.sentPayloads
            try expectEqual(payloads.count, 1)
            try expectEqual(payloads[0].count, 16)
            try expectEqual(Array(payloads[0]), [
                0xff, 0x7f, 0x00, 0x80,
                0x00, 0x40, 0x00, 0xc0,
                0x00, 0x20, 0x00, 0xe0,
                0x00, 0x00, 0x00, 0x00,
            ])
            let snapshot = sink.snapshot()
            try expectEqual(snapshot.sentFrames, 8)
            try expectEqual(snapshot.pendingFrames, 0)
            try expectEqual(snapshot.droppedFrames, 0)
        },
        TestCase(name: "udp audio splits oversized mono input into 1024-byte packets and a short tail") {
            let sender = FakeUDPAudioSender()
            let sink = UDPAudioSink(sender: sender)
            defer { sink.stop() }
            try sink.start(host: "127.0.0.1", port: 7_355)
            let samples: [Float] = (0..<513).map { $0.isMultiple(of: 2) ? 1 : -1 }
            sink.append(udpMono(samples))
            try await waitForUDP("Oversized mono input was not packetized") {
                sink.snapshot().sentPackets == 2
            }

            let payloads = sender.sentPayloads
            try expectEqual(payloads.map(\.count), [1_024, 2])
            let fullPacket = Array(repeating: [UInt8]([0xff, 0x7f, 0x00, 0x80]), count: 256).flatMap { $0 }
            try expectEqual(Array(payloads[0]), fullPacket)
            try expectEqual(Array(payloads[1]), [0xff, 0x7f])
            try expectEqual(sink.snapshot().sentFrames, 513)
        },
        TestCase(name: "udp audio preserves interleaved stereo frame order across packet boundaries") {
            let sender = FakeUDPAudioSender()
            let sink = UDPAudioSink(sender: sender)
            defer { sink.stop() }
            try sink.start(host: "127.0.0.1", port: 7_355, channelLayout: .stereo)
            let samples = Array(repeating: [Float]([0.5, -0.5]), count: 257).flatMap { $0 }
            sink.append(udpStereo(samples))
            try await waitForUDP("Stereo input was not packetized") {
                sink.snapshot().sentPackets == 2
            }

            let payloads = sender.sentPayloads
            try expectEqual(payloads.map(\.count), [1_024, 4])
            let frame = [UInt8]([0x00, 0x40, 0x00, 0xc0])
            try expectEqual(Array(payloads[0]), Array(repeating: frame, count: 256).flatMap { $0 })
            try expectEqual(Array(payloads[1]), frame)
            try expectEqual(sink.snapshot().sentFrames, 257)
            try expectEqual(sink.snapshot().channelLayout, .stereo)
        },
        TestCase(name: "udp audio keeps producer order across uneven AudioBuffer boundaries") {
            let sender = FakeUDPAudioSender()
            let sink = UDPAudioSink(sender: sender)
            defer { sink.stop() }
            try sink.start(host: "127.0.0.1", port: 7_355)
            sink.append(udpMono([1, -1, 0.5]))
            sink.append(udpMono([-0.5, 0.25, -0.25]))
            try await waitForUDP("Ordered mono packets were not sent") {
                sink.snapshot().sentPackets == 2
            }
            try expectEqual(
                sender.sentPayloads.flatMap { Array($0) },
                [0xff, 0x7f, 0x00, 0x80, 0x00, 0x40,
                 0x00, 0xc0, 0x00, 0x20, 0x00, 0xe0]
            )
            try expectEqual(sink.snapshot().submittedFrames, 6)
            try expectEqual(sink.snapshot().sentFrames, 6)
        },
        TestCase(name: "udp audio queue is frame bounded and sends serially while completion is withheld") {
            let sender = FakeUDPAudioSender(autoComplete: false)
            let sink = UDPAudioSink(
                sender: sender,
                maximumPendingFrames: 4,
                maximumPendingBuffers: 8
            )
            defer { sink.stop() }
            try sink.start(host: "127.0.0.1", port: 7_355)
            sink.append(udpMono([0.25, -0.25, 0.5, -0.5]))
            try await waitForUDP("First packet did not enter the sender") {
                sender.sentPayloads.count == 1
            }
            sink.append(udpMono([0.125]))
            let blocked = sink.snapshot()
            try expectEqual(blocked.pendingFrames, 4)
            try expectEqual(blocked.pendingBuffers, 1)
            try expectEqual(blocked.droppedFrames, 1)
            try expectEqual(blocked.submittedFrames, 4)
            try expectEqual(sender.sentPayloads.count, 1)

            try expect(sender.completeNext())
            try await waitForUDP("Completed packet did not release frame capacity") {
                sink.snapshot().pendingFrames == 0
            }
            sink.append(udpMono([0.25, -0.25, 0.5, -0.5]))
            try await waitForUDP("Second packet did not enter the sender") {
                sender.sentPayloads.count == 2
            }
            try expectEqual(sender.sentPayloads.count, 2)
            try expect(sender.completeNext())
            try await waitForUDP("Second packet did not complete") {
                sink.snapshot().sentFrames == 8
            }
            let snapshot = sink.snapshot()
            try expectEqual(snapshot.droppedFrames, 1)
            try expectEqual(snapshot.pendingFrames, 0)
            try expectEqual(snapshot.pendingBuffers, 0)
        },
        TestCase(name: "udp audio append does not wait for a stalled sender startup") {
            let sender = FakeUDPAudioSender()
            let sink = UDPAudioSink(sender: sender)
            defer { sink.stop() }
            let (entered, release) = sender.blockNextStart()
            defer { release.signal() }
            try sink.start(host: "127.0.0.1", port: 7_355)
            let startEntered = await waitForUDPGate(entered)
            try expect(startEntered)

            let appendReturned = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                sink.append(udpMono([0.5, -0.5]))
                appendReturned.signal()
            }
            let returnedBeforeStart = await waitForUDPGate(appendReturned)
            release.signal()
            try expect(returnedBeforeStart, "Audio append blocked behind sender startup")
            try await waitForUDP("Packet did not send after sender startup resumed") {
                sink.snapshot().sentFrames == 2
            }
        },
        TestCase(name: "udp audio bounds pending buffer count and rejects oversized input") {
            let sender = FakeUDPAudioSender(autoComplete: false)
            let sink = UDPAudioSink(
                sender: sender,
                maximumPendingFrames: 100,
                maximumPendingBuffers: 1
            )
            defer { sink.stop() }
            try sink.start(host: "127.0.0.1", port: 7_355)
            sink.append(udpMono([0.25]))
            try await waitForUDP("First tiny packet did not enter the sender") {
                sender.sentPayloads.count == 1
            }
            sink.append(udpMono([-0.25]))
            try expectEqual(sink.snapshot().droppedFrames, 1)
            try expectEqual(sink.snapshot().pendingBuffers, 1)
            try expectEqual(sender.sentPayloads.count, 1)
            try expect(sender.completeNext())
            try await waitForUDP("Tiny packet did not release buffer capacity") {
                sink.snapshot().pendingBuffers == 0
            }

            let oversizedSender = FakeUDPAudioSender()
            let oversized = UDPAudioSink(sender: oversizedSender, maximumPendingFrames: 4)
            defer { oversized.stop() }
            try oversized.start(host: "127.0.0.1", port: 7_356)
            oversized.append(udpMono([0, 0, 0, 0, 0]))
            let snapshot = oversized.snapshot()
            try expectEqual(snapshot.droppedFrames, 5)
            try expectEqual(snapshot.submittedFrames, 0)
            try expectEqual(snapshot.invalidBuffers, 0)
        },
        TestCase(name: "udp audio rejects invalid rate layout and incomplete frames without disabling the sink") {
            let sender = FakeUDPAudioSender()
            let sink = UDPAudioSink(sender: sender)
            defer { sink.stop() }
            try sink.start(host: "127.0.0.1", port: 7_355, channelLayout: .stereo)
            sink.append(udpStereo([0.25, -0.25], sampleRate: 44_100))
            sink.append(udpStereo([0.25, -0.25, 0.5]))
            sink.append(udpMono([0.25, -0.25]))
            sink.append(udpStereo([0.5, -0.5]))
            try await waitForUDP("Valid stereo packet was not sent after invalid input") {
                sink.snapshot().sentFrames == 1
            }

            let snapshot = sink.snapshot()
            try expect(snapshot.isRunning)
            try expectEqual(snapshot.invalidBuffers, 3)
            try expectEqual(snapshot.droppedFrames, 4)
            try expectEqual(snapshot.submittedFrames, 1)
            try expectEqual(snapshot.sentPackets, 1)
            try expectEqual(snapshot.errorCount, 0)
            try expectEqual(sender.sentPayloads.count, 1)
        },
        TestCase(name: "udp audio validates explicit host and port before enabling transport") {
            let sender = FakeUDPAudioSender()
            let sink = UDPAudioSink(sender: sender)
            for host in ["", "   ", "udp://127.0.0.1", "user@host", "host/path", "host name"] {
                do {
                    try sink.start(host: host, port: 7_355)
                    throw TestFailure("Expected invalid UDP host '\(host)' to be rejected")
                } catch is UDPAudioSinkError {
                    // Expected validation failure.
                }
            }
            do {
                try sink.start(host: "127.0.0.1", port: 0)
                throw TestFailure("Expected port zero to be rejected")
            } catch is UDPAudioSinkError {
                // Expected validation failure.
            }
            try expectEqual(sender.startCount, 0)
            try expect(!sink.snapshot().isEnabled)

            try sink.start(host: " [::1] ", port: 7_355)
            try await waitForUDP("Valid bracketed IPv6 host did not start") {
                sink.snapshot().isRunning
            }
            try expectEqual(sender.lastHost, "::1")
            try expectEqual(sender.lastPort, 7_355)
            sink.stop()
        },
        TestCase(name: "udp audio lifecycle stops transport and restarts with a fresh generation") {
            let sender = FakeUDPAudioSender()
            let sink = UDPAudioSink(sender: sender)
            defer { sink.stop() }
            try sink.start(host: " 127.0.0.1 ", port: 7_355, channelLayout: .stereo)
            try await waitForUDP("UDP sender did not start") {
                sink.snapshot().isRunning
            }
            try expectEqual(sender.lastHost, "127.0.0.1")
            try expectEqual(sender.lastPort, 7_355)
            sink.append(udpStereo([0.5, -0.5]))
            try await waitForUDP("Lifecycle packet did not send") {
                sink.snapshot().sentFrames == 1
            }

            sink.stop()
            try expect(!sink.snapshot().isEnabled)
            try await waitForUDP("UDP sender did not stop") {
                sender.stops >= 1
            }
            sink.append(udpStereo([0.25, -0.25]))
            await Task.yield()
            try expectEqual(sender.sentPayloads.count, 1)
            try expectEqual(sink.snapshot().submittedFrames, 1)

            try sink.start(host: "127.0.0.1", port: 7_355, channelLayout: .stereo)
            try await waitForUDP("UDP sender did not restart") {
                sender.startCount == 2 && sink.snapshot().isRunning
            }
            sink.append(udpStereo([0.25, -0.25]))
            try await waitForUDP("Restarted UDP sender did not send") {
                sink.snapshot().sentFrames == 2
            }
            try expectEqual(sender.sentPayloads.count, 2)
        },
        TestCase(name: "udp audio ignores completions from a stopped generation") {
            let sender = FakeUDPAudioSender(autoComplete: false)
            let sink = UDPAudioSink(sender: sender)
            defer { sink.stop() }
            try sink.start(host: "127.0.0.1", port: 7_355)
            sink.append(udpMono([0.5]))
            try await waitForUDP("First generation packet did not send") {
                sender.sentPayloads.count == 1
            }
            sink.stop()
            try sink.start(host: "127.0.0.1", port: 7_355)
            sink.append(udpMono([-0.5]))
            try await waitForUDP("Second generation packet did not send") {
                sender.sentPayloads.count == 2
            }

            try expect(sender.completeNext())
            try expect(sender.completeNext())
            try await waitForUDP("Current generation completion was not counted") {
                sink.snapshot().sentPackets == 1
            }
            let snapshot = sink.snapshot()
            try expectEqual(snapshot.sentFrames, 1)
            try expectEqual(snapshot.pendingFrames, 0)
            try expectEqual(snapshot.pendingBuffers, 0)
        },
        TestCase(name: "udp audio surfaces start failures and permits explicit retry") {
            let sender = FakeUDPAudioSender()
            let sink = UDPAudioSink(sender: sender)
            defer { sink.stop() }
            sender.failNextStart(NSError(
                domain: "UDPAudioTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "start failed"]
            ))
            try sink.start(host: "127.0.0.1", port: 7_355)
            try await waitForUDP("Start failure was not reported") {
                sink.snapshot().errorCount == 1
            }
            let failed = sink.snapshot()
            try expect(!failed.isEnabled)
            try expect(!failed.isRunning)
            try expectEqual(failed.lastError, "start failed")
            try expectEqual(failed.failedPackets, 0)

            try sink.start(host: "127.0.0.1", port: 7_355)
            try await waitForUDP("Explicit retry did not start") {
                sink.snapshot().isRunning
            }
            let recovered = sink.snapshot()
            try expectEqual(sender.startCount, 2)
            try expectEqual(recovered.errorCount, 1)
            try expect(recovered.lastError == nil)
        },
        TestCase(name: "udp audio counts packet failures clears pending work and retries explicitly") {
            let sender = FakeUDPAudioSender()
            let sink = UDPAudioSink(sender: sender)
            defer { sink.stop() }
            try sink.start(host: "127.0.0.1", port: 7_355)
            sender.failNextSend(NSError(
                domain: "UDPAudioTests",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "send failed"]
            ))
            sink.append(udpMono([0.5, -0.5]))
            try await waitForUDP("Send failure was not reported") {
                sink.snapshot().errorCount == 1
            }
            let failed = sink.snapshot()
            try expect(!failed.isEnabled)
            try expect(!failed.isRunning)
            try expectEqual(failed.failedPackets, 1)
            try expectEqual(failed.sentPackets, 0)
            try expectEqual(failed.pendingFrames, 0)
            try expectEqual(failed.pendingBuffers, 0)
            try expectEqual(failed.lastError, "send failed")

            try sink.start(host: "127.0.0.1", port: 7_355)
            sink.append(udpMono([0.25, -0.25]))
            try await waitForUDP("Retry after packet failure did not send") {
                sink.snapshot().sentPackets == 1
            }
            try expectEqual(sink.snapshot().errorCount, 1)
            try expectEqual(sink.snapshot().sentFrames, 2)
        },
    ]
}
