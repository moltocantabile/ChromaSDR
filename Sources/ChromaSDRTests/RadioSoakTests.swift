import ChromaSDRFixtures
import ChromaSDRCore
import ChromaSDRHardware
import Foundation

// Measure from the later first buffer. Both consumers must reach this deadline on fresh data.
private actor SoakWindow {
    let duration: Duration
    private var last: [String: ContinuousClock.Instant] = [:]
    private var start: ContinuousClock.Instant?
    private let opened = ContinuousClock.now

    init(duration: Duration) { self.duration = duration }

    func observe(_ name: String, at now: ContinuousClock.Instant = .now) throws -> Bool {
        try check(at: now)
        last[name] = now
        if last.count == 2, start == nil { start = last.values.max() }
        guard let start else { return false }
        return now - start >= duration
    }

    func check(at now: ContinuousClock.Instant = .now) throws {
        if start == nil, now - opened > .seconds(10) {
            throw TestFailure("Both streams must deliver data within 10 seconds")
        }
        for (name, time) in last where now - time > .seconds(5) {
            throw TestFailure("\(name) stopped delivering samples")
        }
    }

    func overlap() throws -> Duration {
        guard let start, let end = last.values.min(), end - start >= duration else {
            throw TestFailure("Incomplete simultaneous reception")
        }
        return end - start
    }
}

private struct SoakReceiver: Sendable {
    let name: String
    let device: any SDRDevice
    let config: ReceiverConfiguration

    func run(window: SoakWindow) async throws {
        do {
            try await device.start(configuration: config)
            let readback = await device.readback()
            guard readback?.matches(config, transport: device.descriptor.transport) == true else {
                throw TestFailure("\(name) expected LO \(config.hardwareFrequencyHz) Hz and rate \(config.sampleRate) S/s. Actual \(readback?.summary ?? "readback unavailable")")
            }
            try await consume(window: window)
            if let error = await device.lastError { throw error }
        } catch {
            await device.stop()
            throw error
        }
        await device.stop()
        guard await device.readback() == nil else { throw TestFailure("\(name) did not stop") }
    }

    private func consume(window: SoakWindow) async throws {
        let fft = SpectrumAnalyzer(fftSize: config.fftSize)
        let demodulator = Demodulator()
        var continuity = IQContinuity(expectedFirstIndex: 0)
        var buffers = 0
        var samples = 0
        var audioFrames = 0
        let mode = config.demodulationMode
        var pilots = 0
        var locked = 0
        var metadata = RDSState()
        let started = ContinuousClock.now
        var nextReport = started
        var previous = started
        var longestInterval = Duration.zero
        for await iq in device.samples() {
            try Task.checkCancellation()
            guard iq.firstSampleIndex != nil, iq.count > 0,
                  iq.centerFrequency == config.centerFrequency, iq.sampleRate == config.sampleRate else {
                throw TestFailure("\(name) invalid I/Q at sample \(samples)")
            }
            guard !continuity.observe(iq) else {
                throw TestFailure("\(name) discontinuity at \(samples), dropped=\(continuity.droppedSamples)")
            }
            let spectrum = fft.process(iq)
            guard !spectrum.binsDBFS.isEmpty, spectrum.binsDBFS.allSatisfy(\.isFinite),
                  let audio = demodulator.process(iq, mode: mode, squelchDBFS: -110),
                  audio.sampleRate == 48_000, audio.channelLayout == (mode == .wfm ? .stereo : .mono),
                  audio.frameCount > 0, audio.samples.allSatisfy(\.isFinite) else {
                throw TestFailure("\(name) missing or invalid FFT or \(mode.rawValue) output at sample \(samples)")
            }
            if mode == .wfm {
                if demodulator.wfmStereoStatus.pilotPresent { pilots += 1 }
                if demodulator.wfmStereoStatus.isLocked { locked += 1 }
                if demodulator.rdsState.programmeIdentification != nil { metadata = demodulator.rdsState }
            }
            buffers += 1
            samples += iq.count
            audioFrames += audio.frameCount
            let now = ContinuousClock.now
            longestInterval = max(longestInterval, now - previous)
            previous = now
            let done = try await window.observe(name, at: now)
            if now >= nextReport || done {
                let elapsed = now - started
                // Allow two frames for rounding across channel and stereo resampling.
                let expectedFrames = Double(samples) * 48_000 / iq.sampleRate
                guard abs(Double(audioFrames) - expectedFrames) <= 2 else {
                    throw TestFailure("\(name) produced \(audioFrames) frames, expected \(expectedFrames)")
                }
                print("\(name) elapsed=\(elapsed) center_hz=\(config.centerFrequency) rate_hz=\(iq.sampleRate) mode=\(mode.rawValue) "
                      + "buffers=\(buffers) samples=\(samples) audio_frames=\(audioFrames) peak_dbfs=\(spectrum.peakDBFS) "
                      + "max_interval=\(longestInterval) gaps=\(continuity.discontinuities) dropped=\(continuity.droppedSamples)")
                if mode == .wfm {
                    let pi = metadata.programmeIdentification.map { String(format: "%04X", $0) } ?? "-"
                    print("\(name) pilot_buffers=\(pilots) locked_buffers=\(locked) "
                          + "rds_groups=\(demodulator.rdsState.validGroups) pi=\(pi) "
                          + "ps=\(String(reflecting: metadata.programmeService ?? "")) "
                          + "rt=\(String(reflecting: metadata.radiotext ?? ""))")
                }
                nextReport += .seconds(60)
                if device.descriptor.transport != .simulator, elapsed >= .seconds(5),
                   .seconds(Double(samples) / iq.sampleRate) < elapsed * 0.95 {
                    throw TestFailure("\(name) sustained throughput below 95% of configured rate")
                }
            }
            if done { return }
        }
        try Task.checkCancellation()
        throw TestFailure("\(name) stream ended early: \(await device.lastError?.localizedDescription ?? "no driver error")")
    }
}

private func runSoak(_ first: SoakReceiver, _ second: SoakReceiver, duration: Duration) async throws {
    let window = SoakWindow(duration: duration)
    try await withThrowingTaskGroup(of: Void.self) { group in
        defer { group.cancelAll() }
        for radio in [first, second] {
            group.addTask(priority: .userInitiated) { try await radio.run(window: window) }
        }
        group.addTask {
            while true {
                try await Task.sleep(for: .seconds(1))
                try await window.check()
            }
        }
        // Only the two receivers can finish successfully. A stalled or failed peer cancels the other.
        try await group.next()
        try await group.next()
    }
    let overlap = try await window.overlap()
    print("simultaneous=\(overlap) requested=\(duration) stopped_both=true")
}

func radioSoakTests() -> [TestCase] {
    var tests = [
        TestCase(name: "radio soak accepts only the measured Pluto readback tolerance and retains exact RTL clocks") {
            let config = ReceiverConfiguration(centerFrequency: 325e6, sampleRate: 2_097_152)
            func actual(_ lo: Double, _ rate: Double) -> ReceiverReadback {
                ReceiverReadback(frequencyHz: config.hardwareFrequencyHz + lo, sampleRateHz: config.sampleRate + rate,
                                 gainDB: nil, bandwidthHz: nil)
            }
            for sign in [-1.0, 1.0] {
                try expect(actual(sign * 2, sign).matches(config, transport: .pluto))
                try expect(!actual(sign * 2.01, 0).matches(config, transport: .pluto))
                try expect(!actual(0, sign * 1.01).matches(config, transport: .pluto))
                try expect(!actual(sign, 0).matches(config, transport: .rtlSDR))
                try expect(!actual(0, sign).matches(config, transport: .rtlSDR))
                try expect(actual(sign * 2, sign).tuningWarning(requestedLOHz: config.hardwareFrequencyHz, transport: .pluto) == nil)
            }
            try expect(actual(0, 0).matches(config, transport: .rtlSDR))
            try expect(!actual(0, .nan).matches(config, transport: .pluto))
        },
        TestCase(name: "radio soak runs two independent simulators and stops them") {
            let first = SoakReceiver(name: "left", device: SimulatedSDR(),
                                     config: ReceiverConfiguration(centerFrequency: 100_000_000, sampleRate: 240_000))
            let second = SoakReceiver(name: "right", device: SimulatedSDR(),
                                      config: ReceiverConfiguration(centerFrequency: 101_000_000, sampleRate: 240_000,
                                                                    demodulationMode: .wfm))
            try await runSoak(first, second, duration: .milliseconds(100))
        },
        TestCase(name: "radio soak excludes staggered startup and detects a stalled peer") {
            let window = SoakWindow(duration: .seconds(2))
            let t = ContinuousClock.now
            try expectEqual(try await window.observe("a", at: t), false)
            try expectEqual(try await window.observe("b", at: t + .seconds(1)), false)
            try expectEqual(try await window.observe("a", at: t + .seconds(2)), false)
            try expectEqual(try await window.observe("b", at: t + .seconds(3)), true)
            try expectEqual(try? await window.overlap(), nil, "Only one stream reached the deadline")
            do { try await window.check(at: t + .seconds(8)) }
            catch is TestFailure { return }
            throw TestFailure("Missing stall detection")
        },
        TestCase(name: "radio soak stops its peer when one device fails to start") {
            let good = SoakReceiver(name: "good", device: SimulatedSDR(), config: ReceiverConfiguration())
            let bad = SoakReceiver(name: "bad", device: SimulatedSDR(), config: ReceiverConfiguration(sampleRate: 0))
            do {
                try await runSoak(good, bad, duration: .seconds(1))
                throw TestFailure("Invalid rate accepted")
            } catch SDRError.invalidConfiguration { }
            try expectEqual(await good.device.readback(), nil)
            try expectEqual(await bad.device.readback(), nil)
        }
    ]
    let env = ProcessInfo.processInfo.environment
    guard let raw = env["CHROMASDR_SOAK_SECONDS"] else { return tests }
    tests.append(TestCase(name: "radio soak hardware concurrent RTL-SDR and Pluto") {
        guard let seconds = Int(raw), (1...86_400).contains(seconds),
              let frequencyHz = Double(env["CHROMASDR_SOAK_RTL_HZ"] ?? "107500000"),
              frequencyHz.isFinite, frequencyHz == frequencyHz.rounded(),
              let mode = DemodulationMode(rawValue: env["CHROMASDR_SOAK_MODE"] ?? "fm"),
              mode == .fm || mode == .wfm else { throw TestFailure("Invalid soak duration, RTL frequency or mode") }
        let manager = HardwareManager()
        let devices = try await manager.discover()
        func receiver(_ transport: DeviceTransport, _ centerHz: Double, _ rateHz: Double) async throws -> SoakReceiver {
            let matches = devices.filter { $0.transport == transport }
            guard matches.count == 1, let descriptor = matches.first else {
                throw TestFailure("Expected one \(transport.rawValue), found \(matches.count)")
            }
            let config = ReceiverConfiguration(centerFrequency: centerHz, sampleRate: rateHz, demodulationMode: mode)
            return SoakReceiver(name: transport.rawValue, device: try await manager.open(descriptor), config: config)
        }
        let rtl = try await receiver(.rtlSDR, frequencyHz, 2_048_000)
        let pluto = try await receiver(.pluto, 2_400_000_000, 2_097_152)
        try await runSoak(rtl, pluto, duration: .seconds(seconds))
    })
    return tests
}
