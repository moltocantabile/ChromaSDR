import ChromaSDRHardware
import ChromaSDRCore
import ChromaSDRDuplexProbeKit
import Foundation

final class FakePlutoBackend: DuplexBackend, @unchecked Sendable {
    let lock = NSLock()
    let started = DispatchSemaphore(value: 0)
    let startReturned = DispatchSemaphore(value: 0)
    var calls = [String]()
    var bursts = [PlutoIQBurst]()
    var readbackValue: PlutoTXReadback
    var rateOffsetHz = 0.0
    var loOffsetHz = 0.0
    var failPreflight = false
    var blockPreflight = false
    let checkingSettings = DispatchSemaphore(value: 0)
    let resumePreflight = DispatchSemaphore(value: 0)
    var failConfigure = false
    var failStart = false
    var killFailure = false
    var stopEBADF = false
    var blockStart = false
    var blockPush = false
    var failPush = false
    var failDrain = false
    var blockKill = false
    private let releaseStart = DispatchSemaphore(value: 0)
    private let releaseKill = DispatchSemaphore(value: 0)
    private let killEntered = DispatchSemaphore(value: 0)
    private var killCount = 0

    init(_ configuration: TransmitConfiguration, model: String = "ADALM-PLUTO", firmware: String = "v0.38",
         rfPort: String = "A") {
        readbackValue = PlutoTXReadback(
            serialNumber: "fake-serial", uri: configuration.device.id, model: model, firmware: firmware,
            loHz: configuration.loHz, sampleRateHz: configuration.sampleRate,
            bandwidthHz: configuration.bandwidthHz, attenuationDB: configuration.attenuationDB,
            rfPort: rfPort, ensmMode: "FDD", ddsRaw: ["0", "0", "0", "0"],
            sampleSize: 4, sampleFormat: "le:s12/16<<4", outputBuffer: true
        )
    }

    func open(uri: String) throws { record("open:\(uri)") }
    func preflight(_ configuration: TransmitConfiguration) throws -> PlutoTXReadback {
        record("preflight")
        if blockPreflight {
            checkingSettings.signal()
            resumePreflight.wait()
        }
        if failPreflight { throw SDRError.io("injected preflight failure") }
        return readbackValue
    }
    func configure(_ configuration: TransmitConfiguration) throws -> PlutoTXReadback {
        record("configure")
        if failConfigure { throw SDRError.io("injected configure failure") }
        readbackValue = PlutoTXReadback(
            serialNumber: readbackValue.serialNumber, uri: readbackValue.uri, model: readbackValue.model,
            firmware: readbackValue.firmware, loHz: configuration.loHz + loOffsetHz,
            sampleRateHz: configuration.sampleRate + rateOffsetHz,
            bandwidthHz: configuration.bandwidthHz, attenuationDB: configuration.attenuationDB,
            rfPort: readbackValue.rfPort, ensmMode: readbackValue.ensmMode, ddsRaw: readbackValue.ddsRaw,
            sampleSize: readbackValue.sampleSize, sampleFormat: readbackValue.sampleFormat,
            outputBuffer: readbackValue.outputBuffer
        )
        return readbackValue
    }
    func startBurst(_ burst: PlutoIQBurst) throws {
        record("start")
        started.signal()
        defer { startReturned.signal() }
        if blockStart { releaseStart.wait() }
        if failStart { throw SDRError.io("injected start failure") }
        bursts.append(burst)
    }
    func unblockStart() { releaseStart.signal() }
    func pushStreamBlock(_ samples: [Int16]) throws {
        record("start")
        started.signal()
        defer { startReturned.signal() }
        if blockPush { releaseStart.wait() }
        if failPush || blockPush { throw SDRError.io("injected stream failure") }
    }
    func waitForKill() -> Bool { killEntered.wait(timeout: .now() + 2) == .success }
    func unblockKill() { releaseKill.signal() }
    func kill(_ reason: String, drain: Bool) -> PlutoTXOffReport {
        lock.lock(); killCount += 1; lock.unlock()
        if drain { record("drain") }
        record("kill:\(reason)")
        for step in ["cancelAndStopBuffers", "destroyBlocksAndStream", "disableDDS", "applyMaximumAttenuation", "destroyContext"] {
            record(step)
        }
        killEntered.signal()
        if blockPush { releaseStart.signal() }
        if blockKill { releaseKill.wait() }
        var failures = killFailure ? ["injected quench failure"] : (stopEBADF ? ["cancelAndStopBuffers failed (-9)"] : [])
        if drain && failDrain { failures.append("injected drain failure") }
        return PlutoTXOffReport(steps: [.cancelAndStopBuffers, .destroyBlocksAndStream, .disableDDS,
                                        .applyMaximumAttenuation, .destroyContext], failures: failures, reason: reason)
    }
    var recordedCalls: [String] { lock.lock(); defer { lock.unlock() }; return calls }
    var recordedKillCount: Int { lock.lock(); defer { lock.unlock() }; return killCount }
    private func record(_ call: String) { lock.lock(); calls.append(call); lock.unlock() }
}

private final class ManualPlutoScheduler: @unchecked Sendable {
    private let lock = NSLock()
    private var actions = [(Double, @Sendable () -> Void)]()
    private let ready = DispatchSemaphore(value: 0)
    let waitEntered = DispatchSemaphore(value: 0)
    func after(_ action: @escaping @Sendable () -> Void, _ delay: Double) {
        lock.lock(); actions.append((delay, action)); lock.unlock()
        ready.signal()
    }
    func wait(_ semaphore: DispatchSemaphore, _ timeout: TimeInterval) -> Bool {
        waitEntered.signal()
        return semaphore.wait(timeout: .now() + timeout) == .success
    }
    func fireFirst() throws {
        _ = ready.wait(timeout: .now() + 1)
        lock.lock()
        guard !actions.isEmpty else { lock.unlock(); throw TestFailure("TX completion was not scheduled") }
        let first = actions.removeFirst()
        lock.unlock()
        first.1()
    }
    func fireWatchdog() throws {
        _ = ready.wait(timeout: .now() + 1)
        _ = ready.wait(timeout: .now() + 1)
        lock.lock()
        guard !actions.isEmpty else { lock.unlock(); throw TestFailure("TX watchdog was not scheduled") }
        let last = actions.removeLast()
        lock.unlock()
        last.1()
    }
}

private let plutoBurstWaveform = TXWaveform(sampleRate: 4, peakDBFS: -10, durationSeconds: 0.25)
private let plutoBurstConfiguration = TransmitConfiguration(
    device: DeviceDescriptor(id: "pluto:ip:192.0.2.1", name: "Fake Pluto", transport: .pluto,
                             serialNumber: "fake-serial", frequencyRange: 325_000_000...3_800_000_000,
                             sampleRates: [4]),
    sessionID: UUID(uuidString: "11111111-1111-1111-1111-111111111111") ?? UUID(),
    loHz: 435_000_000, sampleRate: 4, bandwidthHz: 4, attenuationDB: -40,
    externalAttenuationDB: 30, waveform: plutoBurstWaveform
)

private let plutoLabWaveform = TXWaveform(sampleRate: 4, peakDBFS: -20, durationSeconds: 0.25)
private let plutoLabConfiguration = TransmitConfiguration(
    device: plutoBurstConfiguration.device, sessionID: plutoBurstConfiguration.sessionID,
    loHz: plutoBurstConfiguration.loHz, sampleRate: 4, bandwidthHz: 4,
    attenuationDB: -30, externalAttenuationDB: 0, waveform: plutoLabWaveform
)

private func plutoTestBurst(
    waveform: TXWaveform = plutoBurstWaveform,
    samples: [Int16] = [0, 0],
    policy: DuplexPolicy = .cable
) throws -> PlutoIQBurst {
    try PlutoIQBurst(waveform: waveform, samples: samples, policy: policy)
}

private func configuredRuntime(_ backend: FakePlutoBackend,
                               scheduler: ManualPlutoScheduler = ManualPlutoScheduler(),
                               configuration: TransmitConfiguration = plutoBurstConfiguration,
                               policy: DuplexPolicy = .cable) throws -> DuplexRuntime {
    let runtime = DuplexRuntime(backend: backend, policy: policy,
                                     scheduler: DuplexScheduler(after: scheduler.after, wait: scheduler.wait))
    try runtime.open(uri: "ip:192.0.2.1")
    _ = try runtime.configure(configuration)
    return runtime
}

private final class PlutoStreamProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0
    var count: Int { lock.withLock { total } }
    func update(_ count: Int) { lock.withLock { total = count } }
}

private func plutoLiveStreamTests() -> [TestCase] {
    guard ProcessInfo.processInfo.environment["CHROMASDR_PLUTO_STREAM_HARDWARE"] == "1" else { return [] }
    return [TestCase(name: "pluto live continuous zero IQ at maximum attenuation stops and verifies shutdown") {
        let duration = ProcessInfo.processInfo.environment["CHROMASDR_PLUTO_STREAM_SECONDS"] ?? "3"
        guard let seconds = Int(duration), (1...120).contains(seconds) else {
            throw TestFailure("Set CHROMASDR_PLUTO_STREAM_SECONDS to an integer from 1 to 120")
        }
        let radios = try await HardwareManager().discover().filter { $0.transport == .pluto }
        guard radios.count == 1, let radio = radios.first else {
            throw TestFailure("Connect exactly one Pluto for this hardware check")
        }
        let setting = ProcessInfo.processInfo.environment["CHROMASDR_PLUTO_STREAM_RATE_HZ"] ?? "2097152"
        guard let rate = Double(setting), radio.sampleRates.contains(rate) else {
            throw TestFailure("Choose a listed Pluto rate for CHROMASDR_PLUTO_STREAM_RATE_HZ")
        }
        let waveform = TXWaveform(sampleRate: rate, peakDBFS: -20, durationSeconds: 32_768 / rate)
        let config = TransmitConfiguration(
            device: radio, loHz: 2_440_000_000, sampleRate: rate, bandwidthHz: rate,
            attenuationDB: -89.75, externalAttenuationDB: 0, waveform: waveform
        )
        let device = try await PlutoDuplexDevice.open(radio, policy: .antenna)
        defer { _ = device.synchronousTXOff() }
        try await device.start(configuration: ReceiverConfiguration(centerFrequency: config.loHz, sampleRate: rate))
        guard let rxRate = await device.readback()?.sampleRateHz else { throw TestFailure("No RX rate readback") }
        let readback = try await device.configureTransmit(config)
        print("Requested \(rate) S/s, RX \(rxRate) S/s, TX \(readback.sampleRateHz) S/s at \(readback.loHz) Hz")
        try expectNear(rxRate, rate, tolerance: 1)
        try expectNear(readback.sampleRateHz, rate, tolerance: 1)
        try expectEqual(readback.attenuationDB, -89.75)
        let received = PlutoStreamProgress()
        let monitor = Task {
            var continuity = IQContinuity(expectedFirstIndex: 0)
            var samples = 0
            for await iq in device.samples() {
                guard iq.firstSampleIndex != nil, iq.count > 0, iq.sampleRate == rate,
                      iq.centerFrequency == config.loHz else { throw TestFailure("Unexpected Pluto RX block") }
                continuity.observe(iq)
                samples += iq.count
                received.update(samples)
            }
            return continuity
        }
        defer { monitor.cancel() }
        let rxDeadline = ContinuousClock.now + .seconds(5)
        while received.count == 0, ContinuousClock.now < rxDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try expect(received.count > 0, "No physical RX samples before TX")
        let progress = PlutoStreamProgress()
        let zeros = [Int16](repeating: 0, count: 65_536)
        let sending = Task {
            try await device.streamTransmit(configuration: config, source: { _ in zeros }, progress: progress.update)
        }
        defer { sending.cancel() }
        let txDeadline = ContinuousClock.now + .seconds(5)
        while progress.count == 0, ContinuousClock.now < txDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        // Exclude RX startup and TX queue priming. Both counters cover the same wall-clock window.
        let started = ContinuousClock.now
        let initial = (tx: progress.count, rx: received.count)
        let deadline = started + .seconds(seconds)
        var last = initial
        var nextReport = started + .seconds(10)
        while initial.tx > 0, ContinuousClock.now < deadline {
            try await Task.sleep(until: min(deadline, ContinuousClock.now + .seconds(1)))
            let now = ContinuousClock.now
            let current = (tx: progress.count, rx: received.count)
            if now >= nextReport {
                print("Pluto elapsed=\(now - started) TX queued=\(current.tx - initial.tx) RX received=\(current.rx - initial.rx)")
                nextReport += .seconds(10)
            }
            if current.tx == last.tx || current.rx == last.rx { break }
            last = current
        }
        let stopping = ContinuousClock.now
        let elapsed = stopping - started
        let tx = progress.count - initial.tx
        let rx = received.count - initial.rx
        let stopped = await device.stopTransmit()
        let result = try await sending.value
        let stopDuration = ContinuousClock.now - stopping
        let continuity = try await monitor.value
        let measuredSeconds = elapsed / .seconds(1)
        print("Pluto \(readback.sampleFormat), elapsed=\(elapsed), stop=\(stopDuration), \(result.summary)")
        print("TX queued=\(tx) rate=\(Double(tx) / measuredSeconds) S/s, RX received=\(rx) rate=\(Double(rx) / measuredSeconds) S/s "
              + "gaps=\(continuity.discontinuities) dropped=\(continuity.droppedSamples)")
        try expectEqual(stopped, result)
        try expect(result.txOffVerified && result.reason == "stopped", result.summary)
        try expect(elapsed >= .seconds(seconds) && tx > 0 && rx > 0, "Simultaneous RX/TX stalled or ended early")
        try expectEqual(continuity.discontinuities, 0, "Pluto RX stream discontinuities")
        try expectEqual(continuity.droppedSamples, 0, "Pluto RX software queue drops")
        if seconds >= 5 {
            try expect(Double(tx) >= measuredSeconds * rate * 0.95, "Pluto TX queued below 95% of configured rate")
            try expect(Double(rx) >= measuredSeconds * rate * 0.95, "Pluto RX received below 95% of configured rate")
        }
        try expectEqual(result.steps, [.cancelProducerAndWatchdog, .cancelAndStopBuffers, .destroyBlocksAndStream,
                                       .disableDDS, .applyMaximumAttenuation, .destroyContext])
    }]
}

private func plutoStreamTests() -> [TestCase] {
    [
        TestCase(name: "pluto continuous streams beyond the burst limit, drains EOF, and counts accepted I/Q") {
            let backend = FakePlutoBackend(plutoLabConfiguration)
            let runtime = try configuredRuntime(backend, configuration: plutoLabConfiguration, policy: .antenna)
            let progress = PlutoStreamProgress()
            let result = try await runtime.streamTransmit(configuration: plutoLabConfiguration, source: { count in
                guard count == 1 else { throw TestFailure("Incorrect block length") }
                return progress.count >= 12 ? [] : [-144, 144]
            }, progress: progress.update)
            try expectEqual(progress.count, 12)
            try expectEqual(result.reason, "streamComplete")
            try expectEqual(backend.recordedCalls.filter { $0 == "start" }.count, 12)
            try expectEqual(backend.recordedCalls.filter { $0 == "configure" }.count, 1)
            try expect(backend.recordedCalls.contains("drain"))
            try expectEqual(backend.recordedKillCount, 1)
        },
        TestCase(name: "pluto continuous validates every block before queueing and rejects partial pairs") {
            for invalid: [Int16] in [[1], [0, 1, 2, 3], [0, 205], [-205, 0], [-145, 145], [.min, .max]] {
                let backend = FakePlutoBackend(plutoLabConfiguration)
                let runtime = try configuredRuntime(backend, configuration: plutoLabConfiguration, policy: .antenna)
                let progress = PlutoStreamProgress()
                do {
                    _ = try await runtime.streamTransmit(configuration: plutoLabConfiguration, source: { _ in
                        progress.count == 0 ? [0, 0] : (progress.count == 1 ? invalid : [])
                    }, progress: progress.update)
                    throw TestFailure("Invalid second block was accepted")
                } catch DuplexError.invalidConfiguration { }
                try expectEqual(progress.count, 1)
                try expectEqual(backend.recordedCalls.filter { $0 == "start" }.count, 1)
                try expectEqual(backend.recordedKillCount, 1)
            }
        },
        TestCase(name: "pluto continuous stops on input, push, drain and shutdown failures") {
            for failure in ["input", "push", "drain", "shutdown"] {
                let backend = FakePlutoBackend(plutoBurstConfiguration)
                backend.failPush = failure == "push"
                backend.failDrain = failure == "drain"
                backend.killFailure = failure == "shutdown"
                let runtime = try configuredRuntime(backend)
                let progress = PlutoStreamProgress()
                do {
                    _ = try await runtime.streamTransmit(configuration: plutoBurstConfiguration, source: { _ in
                        if failure == "input" { throw SDRError.io("source error") }
                        return progress.count == 0 ? [0, 0] : []
                    }, progress: progress.update)
                    throw TestFailure("Failed TX stream reported success")
                } catch SDRError.io(let message) {
                    if failure == "shutdown" || failure == "drain" { try expect(message.contains("TX-OFF UNVERIFIED")) }
                }
                try expectEqual(progress.count, ["drain", "shutdown"].contains(failure) ? 1 : 0)
                try expectEqual(backend.recordedKillCount, 1)
            }
        },
        TestCase(name: "pluto continuous Stop during EOF waits for one drain and the same shutdown report") {
            let backend = FakePlutoBackend(plutoBurstConfiguration)
            backend.blockKill = true
            defer { backend.unblockKill() }
            let runtime = try configuredRuntime(backend)
            let progress = PlutoStreamProgress()
            let sending = Task {
                try await runtime.streamTransmit(configuration: plutoBurstConfiguration, source: { _ in
                    progress.count == 0 ? [1, -1] : []
                }, progress: progress.update)
            }
            try expect(backend.waitForKill())
            let stopping = DispatchSemaphore(value: 0)
            let stop = Task {
                stopping.signal()
                return runtime.stop()
            }
            try expect(stopping.wait(timeout: .now() + 1) == .success)
            try expect(runtime.offReport == nil)
            backend.unblockKill()
            let result = try await sending.value
            try expectEqual(await stop.value, result)
            try expectEqual(result.reason, "streamComplete")
            try expectEqual(backend.recordedCalls.filter { $0 == "drain" }.count, 1)
            try expectEqual(backend.recordedKillCount, 1)
        },
        TestCase(name: "pluto continuous watchdog follows progress and interrupts a stuck input") {
            let backend = FakePlutoBackend(plutoBurstConfiguration)
            let scheduler = ManualPlutoScheduler()
            let runtime = try configuredRuntime(backend, scheduler: scheduler)
            let progress = PlutoStreamProgress()
            let blocked = DispatchSemaphore(value: 0)
            let resume = DispatchSemaphore(value: 0)
            defer { resume.signal() }
            let sending = Task {
                try await runtime.streamTransmit(configuration: plutoBurstConfiguration, source: { _ in
                    if progress.count > 0 { blocked.signal(); resume.wait() }
                    return [0, 0]
                }, progress: progress.update)
            }
            try expect(blocked.wait(timeout: .now() + 2) == .success)
            try scheduler.fireFirst()
            try expectEqual(runtime.currentState, .transmitting)
            try scheduler.fireFirst()
            do {
                _ = try await sending.value
                throw TestFailure("Stalled stream reported success")
            } catch SDRError.io { }
            try expectEqual(runtime.offReport?.reason, "watchdogExpired")
            try expectEqual(backend.recordedKillCount, 1)
            try expectEqual(progress.count, 1)
        },
        TestCase(name: "pluto continuous Stop, cancellation and disconnect interrupt a blocked push") {
            for action in ["stop", "cancel", "disconnect"] {
                let backend = FakePlutoBackend(plutoBurstConfiguration)
                backend.blockPush = true
                let device = try PlutoDuplexDevice(backend: backend, descriptor: plutoBurstConfiguration.device, uri: "fake")
                let progress = PlutoStreamProgress()
                let sending = Task {
                    try await device.streamTransmit(configuration: plutoBurstConfiguration,
                                                    source: { _ in [0, 0] }, progress: progress.update)
                }
                try expect(backend.started.wait(timeout: .now() + 2) == .success)
                if action == "cancel" {
                    sending.cancel()
                    do { _ = try await sending.value; throw TestFailure("Cancelled stream returned success") }
                    catch is CancellationError { }
                } else if action == "disconnect" {
                    await device.disconnect()
                    do { _ = try await sending.value; throw TestFailure("Disconnected stream returned success") }
                    catch DuplexError.invalidTransition { }
                } else {
                    let report = await device.stopTransmit()
                    let result = try await sending.value
                    try expectEqual(report, result)
                    try expect(report.txOffVerified && report.reason == "stopped")
                }
                try expect(backend.startReturned.wait(timeout: .now() + 2) == .success)
                try expectEqual(backend.recordedCalls.filter { $0 == "drain" }.count, 1)
                try expectEqual(backend.recordedKillCount, 1)
                try expectEqual(progress.count, 0)
            }
        },
    ]
}

private func libiioBindingTest() -> TestCase {
    let paths = PlutoSDR.libraryPaths
    let explicit = ProcessInfo.processInfo.environment["LIBIIO_PATH"]?.hasPrefix("/") == true
    if explicit || paths.contains(where: { FileManager.default.fileExists(atPath: $0) }) {
        return TestCase(name: "installed libiio binds low-level TX symbols without opening hardware") {
            let library = try DynamicLibrary(paths: paths, name: "libiio")
            _ = try IIOLibrary(library: library)
        }
    }
    return TestCase(name: "absent libiio reports the searched driver paths without opening hardware") {
        do {
            _ = try DynamicLibrary(paths: paths, name: "libiio")
            throw TestFailure("Loaded libiio without an installed driver")
        } catch SDRError.libraryMissing(let message) {
            try expect(message.contains("libiio"))
            for path in paths { try expect(message.contains(path)) }
        }
    }
}

public func plutoDuplexTests() -> [TestCase] {
    plutoLiveStreamTests() + plutoStreamTests() + [
        TestCase(name: "duplex probe verifies identity and checked shutdown without sending") {
            let args = ["--preflight", "--cable", "--external-attenuation", "30"]
            let options = try DuplexProbeOptions.parse(args + ["--serial", "fake-serial"])
            let mismatch = try DuplexProbeOptions.parse(args + ["--serial", "another-serial"])
            let burst = try plutoTestBurst()
            let config = burst.configuration(plutoBurstConfiguration)
            for failCleanup in [false, true] {
                let backend = FakePlutoBackend(config)
                backend.killFailure = failCleanup
                let device = try PlutoDuplexDevice(backend: backend, descriptor: config.device, uri: "fake")
                let readback = try await device.configureTransmit(config)
                do {
                    try mismatch.verifyIdentity(readback, for: config.device)
                    throw TestFailure("Accepted the wrong serial")
                } catch SDRError.io { }
                try options.verifyIdentity(readback, for: config.device)
                let monitor = Task<Void, Never> { try? await Task.sleep(for: .seconds(2)) }
                do {
                    let report = try await finishDuplexProbe(device, monitor: monitor)
                    try expect(!failCleanup && report.txOffVerified && report.reason == "stopped")
                } catch SDRError.io(let reason) {
                    try expect(failCleanup && reason.contains("TX-OFF UNVERIFIED") && reason.contains("injected quench failure"))
                }
                try expect(monitor.isCancelled)
                try expectEqual(backend.recordedKillCount, 1)
                try expect(backend.bursts.isEmpty)
            }
        },
        TestCase(name: "pluto TX codec encodes signed 12-bit left-justified little-endian I/Q") {
            let waveform = TXWaveform(sampleRate: 4, peakDBFS: -10, durationSeconds: 0.5)
            try expectEqual(PlutoDuplexCodec.encodedSamples([-2_048, 2_047, 1, -1]),
                            [0x00, 0x80, 0xf0, 0x7f, 0x10, 0x00, 0xf0, 0xff])
            let burst = try PlutoIQBurst(waveform: waveform, samples: [0, 0, 1, -1])
            try expectEqual(burst.encoded, [0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0xf0, 0xff])
            try expectEqual(burst.sampleCount, 2)
        },
        TestCase(name: "pluto TX bounds the magnitude of each complex pair including diagonal peaks") {
            _ = try plutoTestBurst(waveform: plutoLabWaveform, samples: [204, -18])
            for pair: [Int16] in [[204, -19], [145, 145], [-204, -204]] {
                do {
                    _ = try plutoTestBurst(waveform: plutoLabWaveform, samples: pair)
                    throw TestFailure("Accepted I/Q magnitude above -20 dBFS")
                } catch DuplexError.invalidConfiguration { }
            }
        },
        TestCase(name: "pluto TX codec rejects clipping odd pairs wrong count non-finite metadata and peak lies") {
            let invalid: [([Int16], TXWaveform)] = [
                ([2_048, 0], plutoBurstWaveform), ([-2_049, 0], plutoBurstWaveform),
                ([0], plutoBurstWaveform), ([0, 0, 0, 0], plutoBurstWaveform),
                ([2_047, 0], TXWaveform(sampleRate: 4, peakDBFS: -20, durationSeconds: 0.25)),
                ([0, 0], TXWaveform(sampleRate: 4, peakDBFS: .nan, durationSeconds: 0.25)),
                ([0, 0], TXWaveform(sampleRate: 4, peakDBFS: -10, durationSeconds: .infinity)),
                ([0, 0], TXWaveform(sampleRate: 8, peakDBFS: -10, durationSeconds: 0.25)),
            ]
            for (samples, waveform) in invalid {
                do {
                    _ = try PlutoIQBurst(waveform: waveform, samples: samples)
                    throw TestFailure("Invalid burst accepted")
                } catch is DuplexError {}
            }
        },
        TestCase(name: "pluto TX attenuation codec enforces hardware boundaries and quarter-dB steps") {
            try expectEqual(try PlutoDuplexCodec.attenuationValue(-89.75), "-89.75")
            try expectEqual(try PlutoDuplexCodec.attenuationValue(-20), "-20.00")
            for value in [-89.76, -19.99, -20.1, .nan, .infinity] {
                do { _ = try PlutoDuplexCodec.attenuationValue(value); throw TestFailure("Unsafe attenuation accepted") }
                catch is DuplexError {}
            }
        },
        TestCase(name: "pluto antenna burst and attenuation codec enforce selected policy") {
            try expectEqual(try PlutoDuplexCodec.attenuationValue(-30, policy: .antenna), "-30.00")
            try expectEqual(try PlutoDuplexCodec.attenuationValue(-20), "-20.00")
            for attenuation in [-20, -29.99] {
                do {
                    _ = try PlutoDuplexCodec.attenuationValue(attenuation, policy: .antenna)
                    throw TestFailure("Antenna profile accepted attenuation above -30 dB")
                } catch is DuplexError {}
            }
            let louder = TXWaveform(sampleRate: 4, peakDBFS: -10, durationSeconds: 0.25)
            _ = try PlutoIQBurst(waveform: louder, samples: [0, 0])
            do {
                _ = try PlutoIQBurst(waveform: louder, samples: [0, 0], policy: .antenna)
                throw TestFailure("Antenna profile accepted a peak above -20 dBFS")
            } catch is DuplexError {}
            let longer = TXWaveform(sampleRate: 4, peakDBFS: -20, durationSeconds: 0.5)
            _ = try PlutoIQBurst(waveform: longer, samples: [0, 0, 0, 0])
            do {
                _ = try PlutoIQBurst(waveform: longer, samples: [0, 0, 0, 0], policy: .antenna)
                throw TestFailure("Antenna profile accepted a burst above 0.25 seconds")
            } catch is DuplexError {}
            let labBurst = try plutoTestBurst(waveform: plutoLabWaveform, policy: .antenna)
            try expectEqual(labBurst.sampleCount, 1)
        },
        TestCase(name: "pluto cable runtime rejects antenna configuration before preflight") {
            let backend = FakePlutoBackend(plutoLabConfiguration)
            let runtime = DuplexRuntime(backend: backend)
            try runtime.open(uri: "ip:192.0.2.1")
            do {
                _ = try runtime.configure(plutoLabConfiguration)
                throw TestFailure("Cable runtime accepted zero external attenuation")
            } catch is DuplexError {}
            try expectEqual(runtime.currentState, .stopped)
            try expect(!backend.recordedCalls.contains("preflight"))
            try expectEqual(backend.recordedKillCount, 0)
        },
        TestCase(name: "pluto sends one finite antenna burst directly without a separate preflight call") {
            let backend = FakePlutoBackend(plutoLabConfiguration)
            let scheduler = ManualPlutoScheduler()
            let device = try PlutoDuplexDevice(backend: backend, descriptor: plutoLabConfiguration.device,
                                               uri: "ip:192.0.2.1",
                                               scheduler: DuplexScheduler(after: scheduler.after, wait: scheduler.wait),
                                               policy: .antenna)
            let burst = try plutoTestBurst(waveform: plutoLabWaveform, samples: [32, -16], policy: .antenna)
            let task = Task { try await device.transmit(burst, configuration: plutoLabConfiguration) }
            try expect(scheduler.waitEntered.wait(timeout: .now() + 1) == .success)
            try scheduler.fireFirst()
            let report = try await task.value
            try expect(report.txOffVerified)
            try expectEqual(report.reason, "burstComplete")
            try expectEqual(Array(backend.recordedCalls.prefix(5)),
                            ["open:ip:192.0.2.1", "preflight", "configure", "preflight", "start"])
            try expectEqual(backend.bursts, [burst])
            try expectEqual(backend.recordedKillCount, 1)
        },
        TestCase(name: "pluto refuses a different device and serial before writing TX settings") {
            let config = plutoBurstConfiguration
            for wrongDescriptor in [false, true] {
                let wrong = DeviceDescriptor(id: config.device.id, name: "Wrong Pluto", transport: .pluto,
                                             serialNumber: "changed", frequencyRange: config.device.frequencyRange,
                                             sampleRates: config.device.sampleRates)
                let changed = TransmitConfiguration(device: wrong, loHz: config.loHz, sampleRate: config.sampleRate,
                                                    bandwidthHz: config.bandwidthHz, externalAttenuationDB: 30,
                                                    waveform: config.waveform)
                let backend = FakePlutoBackend(config)
                let device = try PlutoDuplexDevice(backend: backend, descriptor: wrongDescriptor ? config.device : wrong,
                                                   uri: "ip:192.0.2.1")
                do {
                    _ = try await device.transmit(try plutoTestBurst(), configuration: changed)
                    throw TestFailure("Sent on a different radio")
                } catch is SDRError {}
                try expect(!backend.recordedCalls.contains("configure") && !backend.recordedCalls.contains("start"))
            }
        },
        TestCase(name: "pluto normal completion performs one ordered kill and closes the session") {
            let backend = FakePlutoBackend(plutoBurstConfiguration)
            let scheduler = ManualPlutoScheduler()
            let runtime = try configuredRuntime(backend, scheduler: scheduler)
            let burst = try plutoTestBurst()
            let task = Task { try runtime.transmit(burst, configuration: plutoBurstConfiguration) }
            try expect(backend.started.wait(timeout: .now() + 1) == .success)
            try expect(backend.startReturned.wait(timeout: .now() + 1) == .success)
            try expect(scheduler.waitEntered.wait(timeout: .now() + 1) == .success)
            try scheduler.fireFirst()
            let report = try await task.value
            try expect(report.txOffVerified)
            try expectEqual(report.steps, [.cancelProducerAndWatchdog, .cancelAndStopBuffers,
                                           .destroyBlocksAndStream, .disableDDS, .applyMaximumAttenuation, .destroyContext])
            try expectEqual(backend.recordedKillCount, 1)
            _ = runtime.stop()
            _ = runtime.kill(.watchdogExpired)
            try expectEqual(backend.recordedKillCount, 1)
            do { _ = try runtime.transmit(burst, configuration: plutoBurstConfiguration); throw TestFailure("Closed TX session sent again") }
            catch is DuplexError {}
            try expectEqual(backend.bursts.count, 1)
        },
        TestCase(name: "pluto watchdog uses the same synchronous kill path") {
            let backend = FakePlutoBackend(plutoBurstConfiguration)
            let scheduler = ManualPlutoScheduler()
            let runtime = try configuredRuntime(backend, scheduler: scheduler)
            let task = Task { try runtime.transmit(try plutoTestBurst(), configuration: plutoBurstConfiguration) }
            try expect(backend.started.wait(timeout: .now() + 1) == .success)
            try scheduler.fireWatchdog()
            let report = try await task.value
            try expectEqual(report.reason, "watchdogExpired")
            try expectEqual(backend.recordedKillCount, 1)
        },
        TestCase(name: "pluto reports stop EBADF except after explicit cancellation and verified cleanup") {
            try expectEqual(PlutoDuplexCodec.bufferStopFailures(code: -9, subsequentFailures: []),
                            ["iio_buffer_stream_stop failed (-9)"])
            try expectEqual(PlutoDuplexCodec.bufferStopFailures(code: -9, subsequentFailures: [], cancelled: true), [])
            try expectEqual(PlutoDuplexCodec.bufferStopFailures(code: -9, subsequentFailures: ["DDS failed"], cancelled: true),
                            ["iio_buffer_stream_stop failed (-9)"])
            try expectEqual(PlutoDuplexCodec.bufferStopFailures(code: -5, subsequentFailures: []),
                            ["iio_buffer_stream_stop failed (-5)"])
            let backend = FakePlutoBackend(plutoBurstConfiguration)
            backend.stopEBADF = true
            let scheduler = ManualPlutoScheduler()
            let runtime = try configuredRuntime(backend, scheduler: scheduler)
            let task = Task { try runtime.transmit(try plutoTestBurst(), configuration: plutoBurstConfiguration) }
            try expect(backend.started.wait(timeout: .now() + 1) == .success)
            try expect(backend.startReturned.wait(timeout: .now() + 1) == .success)
            try expect(scheduler.waitEntered.wait(timeout: .now() + 1) == .success)
            try scheduler.fireFirst()
            do { _ = try await task.value; throw TestFailure("Incomplete quench reported success") }
            catch is DuplexError {}
            try expectEqual(runtime.offReport?.reason, "burstComplete")
            try expect(!(runtime.offReport?.txOffVerified ?? true))
        },
        TestCase(name: "pluto preflight accepts Pluto Rev.B AD9363A with v0.39-dirty firmware") {
            let backend = FakePlutoBackend(plutoBurstConfiguration,
                                           model: "Analog Devices PlutoSDR Rev.B / AD9363A",
                                           firmware: "v0.39-dirty")
            let runtime = try configuredRuntime(backend)
            try expectEqual(runtime.currentState, .configured)
            try expectEqual(backend.readbackValue.firmware, "v0.39-dirty")
        },
        TestCase(name: "pluto Rev.B empty scan format relies on four-byte I/Q but rejects explicit mismatches") {
            try expect(PlutoDuplexCodec.isSupportedSampleFormat(nil))
            try expect(PlutoDuplexCodec.isSupportedSampleFormat(""))
            try expect(PlutoDuplexCodec.isSupportedSampleFormat("\0"))
            try expect(PlutoDuplexCodec.isSupportedSampleFormat("le:s12/16<<4\0"))
            try expect(PlutoDuplexCodec.isSupportedSampleFormat(" \0\n"))
            try expect(PlutoDuplexCodec.isSupportedSampleFormat("le:s12/16<<4"))
            try expect(!PlutoDuplexCodec.isSupportedSampleFormat("le:s16/16"))
            let backend = FakePlutoBackend(plutoBurstConfiguration,
                                           model: "Analog Devices PlutoSDR Rev.B (Z7010-AD9363A)",
                                           firmware: "v0.39-dirty")
            backend.readbackValue = PlutoTXReadback(
                serialNumber: "fake-serial", uri: plutoBurstConfiguration.device.id,
                model: "Analog Devices PlutoSDR Rev.B (Z7010-AD9363A)", firmware: "v0.39-dirty",
                loHz: plutoBurstConfiguration.loHz, sampleRateHz: 4, bandwidthHz: 4,
                attenuationDB: -40, rfPort: "A", ensmMode: "FDD", ddsRaw: ["0", "0", "0", "0"],
                sampleSize: 4, sampleFormat: "", outputBuffer: true
            )
            let runtime = try configuredRuntime(backend)
            try expectEqual(runtime.currentState, .configured)
        },
        TestCase(name: "pluto preflight keeps the selected TX port and rejects a change before sending") {
            let backend = FakePlutoBackend(plutoBurstConfiguration, rfPort: "B")
            let runtime = try configuredRuntime(backend)
            try expectEqual(runtime.currentState, .configured)
            backend.readbackValue = FakePlutoBackend(plutoBurstConfiguration, rfPort: "A").readbackValue
            do {
                _ = try runtime.transmit(plutoTestBurst(), configuration: plutoBurstConfiguration)
                throw TestFailure("Sent after the output port changed")
            } catch SDRError.unsupported { }
            try expect(!backend.recordedCalls.contains("start"))
            try expectEqual(backend.recordedKillCount, 1)
            try expectEqual(runtime.offReport?.txOffVerified, true)
        },
        TestCase(name: "pluto preflight accepts AD9363A frontend identity with full capability readback") {
            let backend = FakePlutoBackend(plutoBurstConfiguration, model: "ad9363a", firmware: "v0.39-dirty")
            let runtime = try configuredRuntime(backend)
            try expectEqual(runtime.currentState, .configured)
            try expect(!PlutoDuplexCodec.isSupportedModel("unknown-frontend"))
        },
        TestCase(name: "pluto stop error and disconnect each quench exactly once") {
            for action in 0..<3 {
                let backend = FakePlutoBackend(plutoBurstConfiguration)
                let runtime = try configuredRuntime(backend)
                if action == 0 { _ = runtime.stop() }
                else if action == 1 { _ = runtime.stop(error: SDRError.io("injected")) }
                else { runtime.disconnect() }
                _ = runtime.stop()
                try expectEqual(backend.recordedKillCount, 1)
                try expectEqual(backend.recordedCalls.filter { $0 == "destroyContext" }.count, 1)
                do {
                    _ = try runtime.transmit(try plutoTestBurst(), configuration: plutoBurstConfiguration)
                    throw TestFailure("Stopped device accepted another transmission")
                } catch is DuplexError {}
                try expect(!backend.recordedCalls.contains("start"))
            }
        },
        TestCase(name: "pluto start fault still runs every quench stage and reports unverified cleanup") {
            let backend = FakePlutoBackend(plutoBurstConfiguration)
            backend.failStart = true
            backend.killFailure = true
            let scheduler = ManualPlutoScheduler()
            let runtime = try configuredRuntime(backend, scheduler: scheduler)
            do { _ = try runtime.transmit(try plutoTestBurst(), configuration: plutoBurstConfiguration); throw TestFailure("Fault was hidden") }
            catch is SDRError {}
            let calls = backend.recordedCalls
            for stage in ["cancelAndStopBuffers", "destroyBlocksAndStream", "disableDDS", "applyMaximumAttenuation", "destroyContext"] {
                try expect(calls.contains(stage), "Missing \(stage)")
            }
            try expect(!(runtime.offReport?.txOffVerified ?? true))
            try expectEqual(backend.recordedKillCount, 1)
        },
        TestCase(name: "pluto duplex accepts one Hz rate and two Hz LO quantization while rejecting larger offsets") {
            let rate = 3_072_000.0
            let radio = DeviceDescriptor(id: "pluto:test", name: "Test Pluto", transport: .pluto,
                                         frequencyRange: 325_000_000...3_800_000_000, sampleRates: [rate])
            let config = TransmitConfiguration(
                device: radio, loHz: 2_440_000_000, sampleRate: rate, bandwidthHz: 2_097_152,
                externalAttenuationDB: 30, waveform: TXWaveform(sampleRate: rate, durationSeconds: 32_768 / rate)
            )
            let offsets: [(rx: Double, tx: Double, lo: Double, accepted: Bool)] = [
                (-1, -1, -2, true), (1, 1, 2, true), (-2, 0, 0, false), (0, 2, 0, false), (0, 0, -3, false)
            ]
            for offset in offsets {
                let backend = FakePlutoBackend(config)
                backend.rateOffsetHz = offset.tx
                backend.loOffsetHz = offset.lo
                let receiver = PlutoDevice(descriptor: radio, handle: makeGatedPlutoRX(rateOffsetHz: offset.rx))
                let device = try PlutoDuplexDevice(backend: backend, descriptor: radio, uri: "fake", receiver: receiver)
                try await device.start(configuration: ReceiverConfiguration(centerFrequency: config.loHz, sampleRate: rate))
                do {
                    let applied = try await device.configureTransmit(config)
                    try expect(offset.accepted, "Accepted out-of-range readback \(offset)")
                    try expectEqual(applied.sampleRateHz, rate + offset.tx)
                    let progress = PlutoStreamProgress()
                    _ = try await device.streamTransmit(configuration: config, source: { count in
                        progress.count == 0 ? [Int16](repeating: 0, count: count * 2) : []
                    }, progress: progress.update)
                    try expectEqual(progress.count, 32_768)
                } catch is SDRError {
                    try expect(!offset.accepted, "Rejected quantized readback \(offset)")
                    try expect(!backend.recordedCalls.contains("start"))
                }
                await device.disconnect()
            }
        },
        TestCase(name: "pluto preflight readback mismatch fails before start and after DDS-off configuration") {
            let backend = FakePlutoBackend(plutoBurstConfiguration)
            let runtime = try configuredRuntime(backend)
            backend.readbackValue = PlutoTXReadback(
                serialNumber: "fake-serial", uri: plutoBurstConfiguration.device.id, model: "ADALM-PLUTO", firmware: "v0.38",
                loHz: 1, sampleRateHz: 4, bandwidthHz: 4, attenuationDB: -40,
                rfPort: "A", ensmMode: "FDD", ddsRaw: ["0", "0", "0", "0"],
                sampleSize: 4, sampleFormat: "le:s12/16<<4", outputBuffer: true
            )
            do {
                _ = try runtime.transmit(try plutoTestBurst(), configuration: plutoBurstConfiguration)
                throw TestFailure("Mismatched readback accepted")
            } catch is SDRError {}
            try expectEqual(backend.recordedKillCount, 1)
            try expect(!backend.recordedCalls.contains("start"))
        },
        TestCase(name: "pluto partial configuration failure runs the full kill sequence") {
            let backend = FakePlutoBackend(plutoBurstConfiguration)
            backend.failConfigure = true
            let runtime = DuplexRuntime(backend: backend)
            try runtime.open(uri: "ip:192.0.2.1")
            do { _ = try runtime.configure(plutoBurstConfiguration); throw TestFailure("Fault hidden") }
            catch is SDRError {}
            try expectEqual(runtime.currentState, .stopped)
            try expectEqual(backend.recordedKillCount, 1)
        },
        TestCase(name: "pluto watchdog runs before blocked startup and quenches before producer join") {
            let backend = FakePlutoBackend(plutoBurstConfiguration)
            backend.blockStart = true
            let scheduler = ManualPlutoScheduler()
            let runtime = try configuredRuntime(backend, scheduler: scheduler)
            let task = Task { try runtime.transmit(try plutoTestBurst(), configuration: plutoBurstConfiguration) }
            try expect(backend.started.wait(timeout: .now() + 1) == .success)
            // Startup has not returned; the pre-start watchdog must already be available.
            try scheduler.fireWatchdog()
            backend.unblockStart()
            do { _ = try await task.value; throw TestFailure("Blocked producer reported success") }
            catch is SDRError {}
            try expectEqual(runtime.offReport?.reason, "watchdogExpired")
            try expectEqual(backend.recordedKillCount, 1)
        },
        TestCase(name: "pluto rejects stale settings or a mismatched waveform after preflight") {
            let tx = plutoBurstConfiguration
            let changed = TransmitConfiguration(device: tx.device, sessionID: UUID(), loHz: tx.loHz + 100_000,
                                                sampleRate: tx.sampleRate, bandwidthHz: tx.bandwidthHz,
                                                externalAttenuationDB: 30, waveform: tx.waveform)
            for changeSettings in [false, true] {
                let backend = FakePlutoBackend(tx)
                let runtime = try configuredRuntime(backend)
                let burst = try plutoTestBurst(waveform: changeSettings ? tx.waveform : plutoLabWaveform)
                do {
                    _ = try runtime.transmit(burst, configuration: changeSettings ? changed : tx)
                    throw TestFailure("Changed settings or waveform reached the radio")
                } catch is DuplexError {}
                try expect(!backend.recordedCalls.contains("start"))
                try expectEqual(backend.recordedKillCount, 1)
            }
        },
        TestCase(name: "pluto rejects overlapping send calls and stops the active stream once") {
            let backend = FakePlutoBackend(plutoBurstConfiguration)
            let scheduler = ManualPlutoScheduler()
            let runtime = try configuredRuntime(backend, scheduler: scheduler)
            let burst = try plutoTestBurst()
            let running = Task { try runtime.transmit(burst, configuration: plutoBurstConfiguration) }
            try expect(scheduler.waitEntered.wait(timeout: .now() + 1) == .success)
            do {
                _ = try runtime.transmit(burst, configuration: plutoBurstConfiguration)
                throw TestFailure("Second burst started")
            } catch is DuplexError {}
            let report = try await running.value
            try expect(report.txOffVerified && report.reason == "error")
            try expectEqual(backend.recordedCalls.filter { $0 == "start" }.count, 1)
            try expectEqual(backend.recordedKillCount, 1)
        },
        TestCase(name: "pluto stop during final preflight prevents stale startup") {
            let backend = FakePlutoBackend(plutoBurstConfiguration)
            let runtime = try configuredRuntime(backend)
            backend.blockPreflight = true
            defer { backend.resumePreflight.signal() }
            let sending = Task { try runtime.transmit(try plutoTestBurst(), configuration: plutoBurstConfiguration) }
            try expect(backend.checkingSettings.wait(timeout: .now() + 1) == .success)
            let stop = Task { runtime.stop() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(1))
            while runtime.currentState != .stopped, ContinuousClock.now < deadline { await Task.yield() }
            try expectEqual(runtime.currentState, .stopped)
            backend.resumePreflight.signal()
            do {
                _ = try await sending.value
                throw TestFailure("Started after Stop during preflight")
            } catch is DuplexError {}
            let report = await stop.value
            try expectEqual(report?.reason, "stopped")
            try expect(!backend.recordedCalls.contains("start"))
            try expectEqual(backend.recordedKillCount, 1)
        },
        TestCase(name: "pluto stop interrupts a direct call before the completion timer") {
            let backend = FakePlutoBackend(plutoBurstConfiguration)
            let scheduler = ManualPlutoScheduler()
            let device = try PlutoDuplexDevice(backend: backend, descriptor: plutoBurstConfiguration.device,
                                               uri: "ip:192.0.2.1",
                                               scheduler: DuplexScheduler(after: scheduler.after, wait: scheduler.wait))
            let running = Task { try await device.transmit(try plutoTestBurst(), configuration: plutoBurstConfiguration) }
            try expect(scheduler.waitEntered.wait(timeout: .now() + 1) == .success)
            let stopped = await device.stopTransmit()
            let result = try await running.value
            try expectEqual(stopped.reason, "stopped")
            try expectEqual(result, stopped)
            try expectEqual(backend.recordedKillCount, 1)
        },
        TestCase(name: "pluto RX close cancels a blocked read and waits for the borrowed block copy") {
            let access = PlutoRXStreamAccess()
            let reading = DispatchSemaphore(value: 0)
            let cancelled = DispatchSemaphore(value: 0)
            let finishCopy = DispatchSemaphore(value: 0)
            let copied = DispatchSemaphore(value: 0)
            let destroyed = DispatchSemaphore(value: 0)
            defer { finishCopy.signal() }
            DispatchQueue.global().async {
                let result = try? access.read {
                    reading.signal()
                    return finishCopy.wait(timeout: .now() + 2)
                }
                if result == .success { copied.signal() }
            }
            try expect(reading.wait(timeout: .now() + 1) == .success)
            DispatchQueue.global().async {
                access.close(cancel: { cancelled.signal() }, destroy: { destroyed.signal() })
            }
            try expect(cancelled.wait(timeout: .now() + 1) == .success)
            try expect(destroyed.wait(timeout: .now() + 0.02) == .timedOut, "Freed a borrowed RX block")
            finishCopy.signal()
            try expect(copied.wait(timeout: .now() + 1) == .success)
            try expect(destroyed.wait(timeout: .now() + 1) == .success)
            access.close(cancel: { cancelled.signal() }, destroy: { destroyed.signal() })
            try expect(cancelled.wait(timeout: .now()) == .timedOut)
            try expect(destroyed.wait(timeout: .now()) == .timedOut)
            do {
                try access.read { throw TestFailure("Read a destroyed stream") }
            } catch is CancellationError { }
        },
        TestCase(name: "pluto concurrent kill callers wait for the actual in-flight quench report") {
            let backend = FakePlutoBackend(plutoBurstConfiguration)
            backend.blockKill = true
            let runtime = try configuredRuntime(backend)
            let started = DispatchSemaphore(value: 0)
            let finished = DispatchSemaphore(value: 0)
            // Don't occupy Swift's cooperative executor with several blocking waits.
            let stop: @Sendable () -> Void = {
                if let report = runtime.stop(), report == runtime.offReport { finished.signal() }
            }
            DispatchQueue.global().async(execute: stop)
            defer { backend.unblockKill() }
            try expect(backend.waitForKill(), "Did not enter TX shutdown")
            let waiterCount = 3
            for _ in 0..<waiterCount {
                DispatchQueue.global().async {
                    started.signal()
                    stop()
                }
            }
            for _ in 0..<waiterCount {
                try expect(started.wait(timeout: .now() + 1) == .success)
            }
            try expect(finished.wait(timeout: .now() + 0.02) == .timedOut)
            backend.unblockKill()
            for _ in 0...waiterCount {
                try expect(finished.wait(timeout: .now() + 1) == .success, "Missing or mismatched TX-off report")
            }
            try expect(runtime.offReport?.txOffVerified == true)
            try expectEqual(backend.recordedKillCount, 1)
        },
        TestCase(name: "pluto synchronous emergency TX-off returns the real cleanup report") {
            let backend = FakePlutoBackend(plutoBurstConfiguration)
            let device = try PlutoDuplexDevice(backend: backend, descriptor: plutoBurstConfiguration.device,
                                               uri: "ip:192.0.2.1")
            _ = try await device.configureTransmit(plutoBurstConfiguration)
            let report = device.synchronousTXOff()
            try expect(report?.txOffVerified == true)
            try expectEqual(backend.recordedKillCount, 1)
            _ = device.synchronousTXOff()
            try expectEqual(backend.recordedKillCount, 1)
        },
        TestCase(name: "pluto task cancellation synchronously quenches an active burst") {
            let backend = FakePlutoBackend(plutoBurstConfiguration)
            backend.blockStart = true
            let scheduler = ManualPlutoScheduler()
            let device = try PlutoDuplexDevice(backend: backend, descriptor: plutoBurstConfiguration.device,
                                               uri: "ip:192.0.2.1",
                                               scheduler: DuplexScheduler(after: scheduler.after, wait: scheduler.wait))
            _ = try await device.configureTransmit(plutoBurstConfiguration)
            let task = Task { try await device.transmit(try plutoTestBurst(), configuration: plutoBurstConfiguration) }
            try expect(backend.started.wait(timeout: .now() + 1) == .success)
            task.cancel()
            backend.unblockStart()
            do { _ = try await task.value; throw TestFailure("Cancelled TX reported success") }
            catch is CancellationError {}
            catch is DuplexError {}
            try expectEqual(backend.recordedKillCount, 1)
            _ = await device.stopTransmit()
            try expectEqual(backend.recordedKillCount, 1)
        },
        TestCase(name: "pluto runtime deinit is a terminal synchronous kill path") {
            let backend = FakePlutoBackend(plutoBurstConfiguration)
            var runtime: DuplexRuntime? = try configuredRuntime(backend)
            try expectEqual(runtime?.currentState, .configured)
            runtime = nil
            try expectEqual(backend.recordedKillCount, 1)
            try expect(backend.recordedCalls.contains("destroyContext"))
        },
        libiioBindingTest(),
        TestCase(name: "pluto process lease rejects duplicate URI and serial owners") {
            let uri = "ip:192.0.2.\(UUID().hashValue % 200 + 1)"
            let serial = UUID().uuidString
            var first: PlutoLease? = try PlutoLease(uri: uri, serial: serial)
            do { _ = try PlutoLease(uri: uri, serial: nil); throw TestFailure("Duplicate URI accepted") }
            catch is SDRError {}
            do { _ = try PlutoLease(uri: "ip:192.0.3.1", serial: serial); throw TestFailure("Duplicate serial accepted") }
            catch is SDRError {}
            withExtendedLifetime(first) {}
            first = nil
            let replacement = try PlutoLease(uri: uri, serial: "lease-serial")
            withExtendedLifetime(replacement) {}
        },
    ]
}
