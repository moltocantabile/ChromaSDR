import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private final class AudioNetworkUDPSender: UDPAudioSending, @unchecked Sendable {
    private let lock = NSLock()
    private var starts: [(host: String, port: UInt16)] = []
    private var payloads: [Data] = []

    var sentPayloads: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return payloads
    }

    var startCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return starts.count
    }

    func start(host: String, port: UInt16) throws {
        lock.lock()
        starts.append((host, port))
        lock.unlock()
    }

    func send(_ payload: Data, completion: @escaping @Sendable (Error?) -> Void) {
        lock.lock()
        payloads.append(payload)
        lock.unlock()
        completion(nil)
    }

    func stop() {}
}

private final class AudioNetworkRenderer: AudioOutputRendering, @unchecked Sendable {
    private let lock = NSLock()
    private var running = false

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    func setVolume(_ volume: Float) {}

    func start() throws {
        lock.lock()
        running = true
        lock.unlock()
    }

    func schedule(_ buffer: ChromaSDRCore.AudioBuffer, completion: @escaping @Sendable () -> Void) {
        completion()
    }

    func stop() {
        lock.lock()
        running = false
        lock.unlock()
    }
}

private let audioNetworkReceiverHz = 100_500_000.0
private let audioNetworkRateHz = 192_000.0

private func audioNetworkSlice(
    _ id: UUID,
    offsetHz: Double,
    mode: DemodulationMode = .am
) -> VFOSliceConfiguration {
    VFOSliceConfiguration(
        id: id,
        centerFrequencyHz: audioNetworkReceiverHz + offsetHz,
        mode: mode,
        squelchDBFS: -85
    )
}

private func audioNetworkSet(
    _ slices: [VFOSliceConfiguration],
    selectedSliceID: UUID
) throws -> VFOSet {
    try VFOSet(
        slices: slices,
        selectedSliceID: selectedSliceID,
        receiverCenterFrequencyHz: audioNetworkReceiverHz,
        sampleRateHz: audioNetworkRateHz
    )
}

private func audioNetworkAM(
    count: Int,
    carrierOffsetHz: Double,
    modulationHz: Double
) -> IQBuffer {
    var samples = [Float](repeating: 0, count: count * 2)
    for index in 0..<count {
        let time = Double(index) / audioNetworkRateHz
        let envelope = 0.5 * (1 + 0.4 * cos(2 * Double.pi * modulationHz * time))
        let phase = 2 * Double.pi * carrierOffsetHz * time
        samples[index * 2] = Float(envelope * cos(phase))
        samples[index * 2 + 1] = Float(envelope * sin(phase))
    }
    return IQBuffer(
        samples: samples,
        sampleRate: audioNetworkRateHz,
        centerFrequency: audioNetworkReceiverHz
    )
}

private func audioNetworkMix(_ signals: [IQBuffer]) -> IQBuffer {
    guard let first = signals.first else {
        return IQBuffer(samples: [], sampleRate: audioNetworkRateHz, centerFrequency: audioNetworkReceiverHz)
    }
    var samples = [Float](repeating: 0, count: first.samples.count)
    for signal in signals {
        for index in samples.indices { samples[index] += signal.samples[index] }
    }
    return IQBuffer(
        samples: samples,
        sampleRate: audioNetworkRateHz,
        centerFrequency: audioNetworkReceiverHz
    )
}

private func audioNetworkDecode(_ payloads: [Data]) -> [Float] {
    payloads.flatMap { payload -> [Float] in
        var samples = [Float]()
        samples.reserveCapacity(payload.count / 2)
        var offset = 0
        while offset + 1 < payload.count {
            let word = UInt16(payload[offset]) | (UInt16(payload[offset + 1]) << 8)
            samples.append(Float(Int16(bitPattern: word)) / 32_768)
            offset += 2
        }
        return samples
    }
}

private func audioNetworkToneAmplitude(_ samples: [Float], frequencyHz: Double) -> Double {
    guard !samples.isEmpty else { return 0 }
    let coefficient = 2 * cos(2 * Double.pi * frequencyHz / 48_000)
    var previous = 0.0
    var previousPrevious = 0.0
    for sample in samples {
        let current = Double(sample) + coefficient * previous - previousPrevious
        previousPrevious = previous
        previous = current
    }
    let power = previous * previous + previousPrevious * previousPrevious
        - coefficient * previous * previousPrevious
    return 2 * sqrt(max(power, 0)) / Double(samples.count)
}

private func waitForAudioNetwork(
    _ message: String,
    condition: @escaping @Sendable () -> Bool
) async throws {
    for _ in 0..<2_000 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(1))
    }
    throw TestFailure(message)
}

public func audioNetworkIntegrationTests() -> [TestCase] {
    let firstID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
    let secondID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2))
    return [
        TestCase(name: "audio network integration routes only the selected slice to UDP audio") {
            let first = audioNetworkSlice(firstID, offsetHz: 20_000)
            let second = audioNetworkSlice(secondID, offsetHz: -25_000)
            var set = try audioNetworkSet([first, second], selectedSliceID: firstID)
            let sender = AudioNetworkUDPSender()
            let sink = UDPAudioSink(sender: sender)
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: AudioNetworkRenderer(),
                udpAudioSink: sink
            )
            await processor.configure(mode: .am, squelchDBFS: -85, audioEnabled: false, volume: 0)
            let input = audioNetworkMix([
                audioNetworkAM(count: 48_000, carrierOffsetHz: 20_000, modulationHz: 700),
                audioNetworkAM(count: 48_000, carrierOffsetHz: -25_000, modulationHz: 1_200),
            ])

            let disabled = try await processor.process(input)
            try expectEqual(disabled.udpAudioSnapshot?.isEnabled, false)
            try expectEqual(sender.sentPayloads.count, 0)

            try await processor.configureUDPAudio(enabled: true, host: "127.0.0.1", port: 7_355)
            let firstSnapshot = try await processor.process(input)
            try expectEqual(firstSnapshot.udpAudioSnapshot?.isEnabled, true)
            try expectEqual(firstSnapshot.udpAudioSnapshot?.channelLayout, .mono)
            try expect((firstSnapshot.udpAudioSnapshot?.submittedFrames ?? 0) > 0)
            try await waitForAudioNetwork("First selected slice did not reach UDP") {
                sink.snapshot().sentPackets > 0
            }
            let firstAudio = audioNetworkDecode(sender.sentPayloads).dropFirst(9_600)
            try expect(audioNetworkToneAmplitude(Array(firstAudio), frequencyHz: 700) > 0.1)
            try expect(audioNetworkToneAmplitude(Array(firstAudio), frequencyHz: 1_200) < 0.01)

            try set.select(id: secondID)
            _ = try await processor.applyVFOSet(set, audioEnabled: false, volume: 0)
            let previousPacketCount = sender.sentPayloads.count
            let secondSnapshot = try await processor.process(input)
            try expectEqual(secondSnapshot.selectedSliceID, secondID)
            try await waitForAudioNetwork("Second selected slice did not reach UDP") {
                sender.sentPayloads.count > previousPacketCount
            }
            let secondAudio = audioNetworkDecode(Array(sender.sentPayloads.dropFirst(previousPacketCount)))
                .dropFirst(9_600)
            try expect(audioNetworkToneAmplitude(Array(secondAudio), frequencyHz: 1_200) > 0.1)
            try expect(audioNetworkToneAmplitude(Array(secondAudio), frequencyHz: 700) < 0.01)
            try expectEqual(sink.snapshot().channelLayout, .mono)
        },
        TestCase(name: "audio network integration applies WFM stereo layout and disables UDP in raw mode") {
            let slice = audioNetworkSlice(firstID, offsetHz: 0, mode: .wfm)
            var set = try audioNetworkSet([slice], selectedSliceID: firstID)
            let sender = AudioNetworkUDPSender()
            let sink = UDPAudioSink(sender: sender)
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: AudioNetworkRenderer(),
                udpAudioSink: sink
            )
            await processor.configure(mode: .wfm, squelchDBFS: -85, audioEnabled: false, volume: 0)
            try await processor.configureUDPAudio(enabled: true, host: " [::1] ", port: 7_356)
            let started = await processor.udpAudioSnapshot()
            try expectEqual(started.host, "::1")
            try expectEqual(started.port, 7_356)
            try expectEqual(started.channelLayout, .stereo)

            let input = audioNetworkAM(count: 48_000, carrierOffsetHz: 0, modulationHz: 700)
            _ = try await processor.process(input)
            try await waitForAudioNetwork("WFM audio did not reach UDP") {
                sink.snapshot().sentPackets > 0
            }
            try expect(sender.sentPayloads.allSatisfy { $0.count.isMultiple(of: 4) })

            var amSlice = slice
            amSlice.mode = .am
            try set.update(amSlice)
            _ = try await processor.applyVFOSet(set, audioEnabled: false, volume: 0)
            let changedLayout = await processor.udpAudioSnapshot()
            try expect(changedLayout.isEnabled)
            try expectEqual(changedLayout.channelLayout, .mono)

            var rawSlice = amSlice
            rawSlice.mode = .raw
            try set.update(rawSlice)
            _ = try await processor.applyVFOSet(set, audioEnabled: false, volume: 0)
            let stopped = await processor.udpAudioSnapshot()
            try expect(!stopped.isEnabled)
            try expectEqual(stopped.status, "UDP audio off")
            let packetCount = sender.sentPayloads.count
            let rawSnapshot = try await processor.process(input)
            try expectEqual(rawSnapshot.udpAudioSnapshot?.isEnabled, false)
            await Task.yield()
            try expectEqual(sender.sentPayloads.count, packetCount)

            var restoredSlice = rawSlice
            restoredSlice.mode = .wfm
            try set.update(restoredSlice)
            _ = try await processor.applyVFOSet(set, audioEnabled: false, volume: 0)
            let restored = await processor.udpAudioSnapshot()
            try expect(!restored.isEnabled)
        },
        TestCase(name: "audio network integration validates destinations and stops only on explicit disable") {
            let slice = audioNetworkSlice(firstID, offsetHz: 20_000)
            let set = try audioNetworkSet([slice], selectedSliceID: firstID)
            let sender = AudioNetworkUDPSender()
            let sink = UDPAudioSink(sender: sender)
            let processor = try ReceiverProcessor(
                set,
                fftSize: 512,
                renderer: AudioNetworkRenderer(),
                udpAudioSink: sink
            )
            await processor.configure(mode: .am, squelchDBFS: -85, audioEnabled: false, volume: 0)
            for host in ["", "udp://127.0.0.1", "host name", "host/path"] {
                do {
                    try await processor.configureUDPAudio(enabled: true, host: host, port: 7_355)
                    throw TestFailure("Invalid UDP host '\(host)' was accepted")
                } catch is UDPAudioSinkError {}
            }
            do {
                try await processor.configureUDPAudio(enabled: true, host: "127.0.0.1", port: 0)
                throw TestFailure("UDP port zero was accepted")
            } catch is UDPAudioSinkError {}
            try expectEqual(sender.startCount, 0)
            let disabled = await processor.udpAudioSnapshot()
            try expect(!disabled.isEnabled)

            try await processor.configureUDPAudio(enabled: true, host: "127.0.0.1", port: 7_355)
            try await waitForAudioNetwork("UDP sender did not start") {
                sender.startCount == 1 && sink.snapshot().isRunning
            }
            do {
                try await processor.configureUDPAudio(enabled: true, host: "bad/host", port: 7_355)
                throw TestFailure("Invalid replacement host was accepted")
            } catch is UDPAudioSinkError {}
            let stillEnabled = await processor.udpAudioSnapshot()
            try expect(stillEnabled.isEnabled)

            try await processor.configureUDPAudio(enabled: false, host: "", port: 0)
            let stopped = await processor.udpAudioSnapshot()
            try expect(!stopped.isEnabled)
            _ = try await processor.process(
                audioNetworkAM(count: 48_000, carrierOffsetHz: 20_000, modulationHz: 700)
            )
            await Task.yield()
            try expectEqual(sender.sentPayloads.count, 0)
        },
    ]
}
