import ChromaSDRFixtures
import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRHardware
import Foundation

private let plutoStart = ReceiverConfiguration(centerFrequency: 2_400_000_000, sampleRate: 2_097_152)
private let plutoRetune = ReceiverConfiguration(centerFrequency: 2_401_000_000, sampleRate: 3_072_000)

private final class TestSoapyHandle: SoapyRXHandle {
    var active = ReceiverConfiguration()
    var ready = false

    func start(_ config: ReceiverConfiguration, descriptor: DeviceDescriptor) throws {
        if config.centerFrequency == 300e6 { throw SDRError.io("LO failed") }
        active = config
        ready = true
    }

    func readback() throws -> ReceiverReadback {
        ReceiverReadback(frequencyHz: active.centerFrequency, sampleRateHz: active.sampleRate, gainDB: active.gainDB,
                         bandwidthHz: nil, input: RFPath(id: active.rfInputID ?? "A", name: "Test"))
    }

    func read(_ config: ReceiverConfiguration, gap: inout Bool) throws -> IQBuffer? {
        guard ready else { Thread.sleep(forTimeInterval: 0.001); return nil }
        ready = false
        defer { gap = false }
        return IQBuffer(samples: [1, 0, 0, -1], sampleRate: active.sampleRate,
                        centerFrequency: active.centerFrequency, discontinuity: gap)
    }
}

private final class GatedPlutoSource: PlutoRXSource, @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private let access = PlutoRXStreamAccess()
    private let frame: IQBuffer
    private var reads = 0
    private var cancelled = false

    init(configuration: ReceiverConfiguration, marker: Float) {
        frame = IQBuffer(samples: Array(repeating: marker, count: PlutoDevice.samplesPerBlock * 2),
                         sampleRate: configuration.sampleRate, centerFrequency: configuration.centerFrequency)
    }

    func release(_ count: Int = 1) { for _ in 0..<count { gate.signal() } }

    func nextFrame() throws -> IQBuffer {
        try access.read {
            lock.withLock { reads += 1 }
            guard gate.wait(timeout: .now() + 3) == .success else { throw TestFailure("Pluto read timed out") }
            guard !lock.withLock({ cancelled }) else { throw SDRError.io("Native read cancelled") }
            return frame
        }
    }

    func waitForRead(_ count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while lock.withLock({ reads < count }) {
            guard ContinuousClock.now < deadline else { throw TestFailure("Pluto producer stalled") }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    func cancel() {
        access.close(cancel: {
            lock.withLock { cancelled = true }
            gate.signal()
        }, destroy: {})
    }
}

func makeGatedPlutoRX(rateOffsetHz: Double = 0) -> any PlutoRXHandle {
    GatedPlutoHandle(rateOffsetHz: rateOffsetHz)
}

private final class GatedPlutoHandle: PlutoRXHandle, @unchecked Sendable {
    static let descriptor = DeviceDescriptor(id: "pluto:test", name: "Test Pluto", transport: .pluto,
                                             frequencyRange: 325_000_000...3_800_000_000,
                                             sampleRates: [plutoStart.sampleRate, plutoRetune.sampleRate],
                                             gainRange: -3...73)
    private let lock = NSLock()
    private var active: GatedPlutoSource?
    private var configured: ReceiverConfiguration?
    private let failRetune: Bool
    private let rateOffsetHz: Double
    private var opened = [GatedPlutoSource]()

    init(failRetune: Bool = false, rateOffsetHz: Double = 0) {
        self.failRetune = failRetune
        self.rateOffsetHz = rateOffsetHz
    }

    func configure(_ configuration: ReceiverConfiguration) throws {
        try lock.withLock {
            guard active == nil else { throw TestFailure("Reconfigured with native blocks in flight") }
            if failRetune && configuration == plutoRetune { throw SDRError.io("Retune failed") }
            configured = configuration
        }
    }

    func makeStream(_ configuration: ReceiverConfiguration) throws -> any PlutoRXSource {
        try lock.withLock {
            guard active == nil, configured?.centerFrequency == configuration.centerFrequency,
                  configured?.sampleRate == configuration.sampleRate else { throw TestFailure("Wrong Pluto tune") }
            let stream = GatedPlutoSource(configuration: configuration, marker: Float(opened.count + 1) / 4)
            opened.append(stream)
            active = stream
            return stream
        }
    }

    func source(_ index: Int) async throws -> GatedPlutoSource {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if let source = lock.withLock({ opened.indices.contains(index) ? opened[index] : nil }) { return source }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw TestFailure("Missing native Pluto stream")
    }

    var isCancelled: Bool { lock.withLock { configured == nil } }
    func receiveGainDB() -> Double? { isCancelled ? nil : 23.5 }
    func readback() -> ReceiverReadback? {
        lock.withLock {
            configured.map { ReceiverReadback(frequencyHz: $0.centerFrequency, sampleRateHz: $0.sampleRate + rateOffsetHz,
                                              gainDB: nil, bandwidthHz: $0.sampleRate) }
        }
    }

    func cancel() {
        lock.withLock {
            active?.cancel()
            active = nil
            configured = nil
        }
    }
}

public func hardwareTests() -> [TestCase] {
    soapyTXTests() + [
        TestCase(name: "TX WFM pane shows real-time local RX gain and channel power and retains them after Stop") {
            try await withControlWorkspace { workspace, session in
                let descriptor = GatedPlutoHandle.descriptor
                session.updateAvailableDevices([descriptor])
                let controller = DuplexController(session: session, workspace: workspace)
                controller.form.mode = .continuous
                controller.form.kind = .wfm
                controller.form.txMHz = "325.2"
                let plan = try controller.form.plan(device: descriptor, sessionID: session.id)
                let handle = GatedPlutoHandle()
                let backend = FakePlutoBackend(plan.configuration)
                session.duplexDeviceFactory = { device, policy in
                    let receiver = PlutoDevice(descriptor: device, handle: handle)
                    return try DuplexRadio(backend: backend, descriptor: device, uri: device.id,
                                                 receiver: receiver, policy: policy)
                }
                let task = Task { await controller.transmit() }
                defer { task.cancel() }
                let rx = try await handle.source(0)
                try await waitForWorkspace("Missing WFM output") { (controller.progress?.sampleCount ?? 0) > 0 }
                rx.release(6)
                try await waitForWorkspace("Missing local gain") { controller.observation?.contains("23.5 dB") == true }
                try expect(controller.observation?.contains("200 kHz") == true)
                controller.cancel()
                await task.value
                try await waitForWorkspace("WFM shutdown") { controller.canTransmit }
                try expect(controller.txOffReport?.txOffVerified == true)
                try expect(controller.observation?.contains("23.5 dB") == true)
            }
        },
        TestCase(name: "native radios use absolute overrides and portable install prefixes") {
            let explicit = ["LIBIIO_PATH": "/custom/iio", "LIBRTLSDR_PATH": "/custom/rtl"]
            try expectEqual(PlutoSDR.libraryPaths(environment: explicit), ["/custom/iio"])
            try expectEqual(RTLSDR.libraryPaths(environment: explicit), ["/custom/rtl"])
            let env = ["HOMEBREW_PREFIX": "/brew", "LIBIIO_PATH": "iio", "LIBRTLSDR_PATH": "rtl"]
            let rtl = RTLSDR.libraryPaths(environment: env)
            let iio = PlutoSDR.libraryPaths(environment: env)
            try expect(rtl.contains("/brew/lib/librtlsdr.dylib") && iio.contains("/brew/lib/libiio.1.dylib"))
            try expect((rtl + iio).allSatisfy { $0.hasPrefix("/") })
        },
        TestCase(name: "SoapySDR searches absolute runtime paths and respects custom prefixes") {
            try expectEqual(SoapySource.libraryPaths(environment: ["CHROMASDR_SOAPY_LIBRARY": "/custom/radio.dylib"]),
                            ["/custom/radio.dylib"])
            let paths = SoapySource.libraryPaths(environment: [
                "CHROMASDR_SOAPY_LIBRARY": "radio.dylib", "HOMEBREW_PREFIX": "/custom"
            ])
            try expectEqual(paths.first, "/custom/lib/libSoapySDR.0.8.dylib")
            try expect(paths.allSatisfy { $0.hasPrefix("/") })
        },
        TestCase(name: "SoapySDR matches wildcard and discovered serials for arbitrary drivers") {
            let generic = try SoapySource(arguments: "driver=fixture")
            let addressed = try SoapySource(arguments: "driver=fixture,addr=unit")
            let bySerial = try SoapySource(arguments: "driver=fixture,serial=first")
            let other = try SoapySource(arguments: "driver=fixture,serial=second")
            var active = DeviceDescriptor(id: addressed.id, name: "Fixture", transport: .soapy, serialNumber: "first",
                                          frequencyRange: 1...1e9, sampleRates: [1_000_000])
            active.driverArguments = addressed.arguments
            try expect(generic.mayUse(active) && bySerial.mayUse(active))
            try expect(!other.mayUse(active))
            active.driverArguments = generic.arguments
            try expect(addressed.mayUse(active))
            active.driverArguments = "driver=different"
            try expect(!generic.mayUse(active))
        },
        TestCase(name: "SoapySDR requires an explicit driver and distinguishes channels and serial selectors") {
            let source = try SoapySource(arguments: "serial=abcd, driver=rtlsdr")
            try expectEqual(source.id, try SoapySource(arguments: "driver=rtlsdr,serial=abcd").id)
            let other = try SoapySource(arguments: source.arguments, channel: 1)
            try expect(source.id != other.id && !source.id.contains("serial="))
            let native = DeviceDescriptor(id: "rtl:1", name: "RTL", transport: .rtlSDR, serialNumber: "wxyz",
                                          frequencyRange: 1...1e9, sampleRates: [2_048_000])
            let unspecified = try SoapySource(arguments: "driver=rtlsdr")
            try expect(unspecified.mayUse(native))
            try expect(!source.mayUse(native))
            var soapy = DeviceDescriptor(id: other.id, name: "RTL", transport: .soapy,
                                         frequencyRange: 1...1e9, sampleRates: [2_048_000])
            soapy.driverArguments = other.arguments
            soapy.receiveChannel = 1
            try expectEqual(soapy.soapySource?.id, other.id)
            try expect(source.mayUse(soapy) && unspecified.mayUse(soapy))
            let distinct = try SoapySource(arguments: "driver=rtlsdr,serial=second")
            try expect(!distinct.mayUse(soapy))
            for invalid in ["", " ", "serial=1", "driver=", "driver=remote", "driver=foo,driver=bar",
                            "driver=foo,", "driver=foo,=a", "driver=bad\0value"] {
                do {
                    _ = try SoapySource(arguments: invalid)
                    throw TestFailure("Invalid SoapySDR source accepted")
                } catch SDRError.invalidConfiguration { }
            }
        },
        TestCase(name: "SoapySDR sample-rate menus preserve gaps and step size and antenna bands are advisory") {
            let rates = SoapySource.sampleRates([(225_001...300_000, 0), (900_001...3_200_000, 0)],
                                                discrete: [300_000, .nan], current: 700_000)
            try expect(rates.contains(2_048_000) && rates.contains(225_001) && rates.contains(3_200_000))
            try expect(!rates.contains(700_000))
            try expect(rates.contains(256_000) && rates.contains(960_000))
            try expectEqual(SoapySource.sampleRates([(120_000...350_000, 60_000)], discrete: [], current: 0),
                            [120_000, 180_000, 240_000, 300_000])
            try expectEqual(SoapySource.sampleRates([(1_000_000...2_500_000, 500_000)], discrete: [], current: 1_500_000),
                            [1_000_000, 1_500_000, 2_000_000, 2_500_000])
            var antenna = RFPath(id: "ant", name: "A", frequencyRangeHz: 10e6...100e6)
            antenna.bandsHz = [10e6...30e6, 80e6...100e6]
            try expect(antenna.warning(at: 45e6) != nil && antenna.warning(at: 90e6) == nil)
        },
        TestCase(name: "SoapySDR stream reports input changes, retune discontinuity, tune failure and restart") {
            var radio = DeviceDescriptor(id: "test", name: "Soapy", transport: .soapy, tuningLimitsHz: 1...5e9,
                                         input: RFPath(id: "A", name: "A", frequencyRangeHz: 80e6...125e6),
                                         receiveInputs: [RFPath(id: "B", name: "B")], sampleRates: [2_048_000])
            radio.driverArguments = "driver=fixture"
            let device = SoapyReceiver(descriptor: radio, makeHandle: { _ in TestSoapyHandle() })
            let first = ReceiverConfiguration(centerFrequency: 100e6, sampleRate: 2_048_000)
            try await device.start(configuration: first)
            var stream = device.samples().makeAsyncIterator()
            let start = await stream.next()
            try expectEqual(start?.firstSampleIndex, 0)
            var next = first
            next.rfInputID = "B"
            next.centerFrequency = 145e6
            try await device.update(configuration: next)
            let frame = await stream.next()
            let readback = await device.readback()
            try expectEqual(frame?.firstSampleIndex, 2)
            try expectEqual(frame?.centerFrequency, 145e6)
            try expectEqual(frame?.discontinuity, true)
            try expectEqual(readback?.input?.id, "B")
            next.centerFrequency = 300e6
            do {
                try await device.update(configuration: next)
                throw TestFailure("Accepted failed retune")
            } catch SDRError.io { }
            let last = await stream.next()
            let error = await device.lastError
            try expect(last == nil && error != nil)
            await device.stop()
            try await device.start(configuration: first)
            var restarted = device.samples().makeAsyncIterator()
            let fresh = await restarted.next()
            try expectEqual(fresh?.firstSampleIndex, 0)
            await device.stop()
        },
        TestCase(name: "RF input preserves the dial and VFO when switching to a radio with different nominal coverage") {
            try await withControlWorkspace { workspace, session in
                let pluto = DeviceDescriptor(id: "pluto:switch", name: "Pluto", transport: .pluto,
                    tuningLimitsHz: 1...9e9, input: RFPath(id: "in", name: "RX A", frequencyRangeHz: 325e6...3.8e9),
                    sampleRates: [2_097_152])
                workspace.applyDeviceDiscovery([.simulator, pluto])
                workspace.tune(session, to: 97.4e6)
                try expect(workspace.selectDevice(pluto.id, for: session))
                try expectEqual(session.configuration.centerFrequency, 97.4e6)
                try expectEqual(session.vfoSet?.receiverCenterFrequencyHz, 97.4e6)
                try expectEqual(session.configuration.sampleRate, 2_097_152)
                try expect(pluto.input.warning(at: session.configuration.centerFrequency) != nil)
                try expect(workspace.selectDevice(DeviceDescriptor.simulator.id, for: session))
                try expectEqual(session.configuration.centerFrequency, 97.4e6)
                workspace.addSession()
                guard let fresh = workspace.activeSession else { throw TestFailure("No new pane") }
                try expectEqual(fresh.selectedDevice?.id, pluto.id)
                try expectEqual(fresh.configuration.centerFrequency, 325e6)
            }
        },
        TestCase(name: "RF input parses independent IIO frequency ranges and ignores malformed metadata") {
            try expectEqual(IIOLibrary.frequencyRangeHz("3.25e+08 1 3.8e+09"), 325e6...3_800e6)
            try expectEqual(IIOLibrary.frequencyRangeHz("[70000000 1 6000000000]\n"), 70e6...6e9)
            for text in ["", "1 2", "0 nan 4", "-1 1 5", "1 1 inf", "10 5 1", "1 0 10", "1 2 3 4"] {
                try expectEqual(IIOLibrary.frequencyRangeHz(text), nil)
            }
        },
        TestCase(name: "RF input restores the tuner from HF after librtlsdr rejects the previous direct frequency") {
            for direct: Int32 in [1, 2] {
                var path = direct
                var frequencyHz = 7e6
                var attempts: [Double] = []
                try RTLSDR.switchInput(to: 0, read: { path }, write: { new in
                    path = new
                    attempts.append(frequencyHz)
                    return frequencyHz == 7e6 ? -1 : 0
                }, tuneTarget: { frequencyHz = 97.4e6 })
                try expectEqual(attempts, [7e6, 97.4e6])
                try expectEqual(path, 0)
                try RTLSDR.switchInput(to: 0, read: { path }, write: { _ in -1 },
                                       tuneTarget: { throw TestFailure("Unneeded tuner retry") })
            }
        },
        TestCase(name: "RF input retry is bounded and requires positive readback of the tuner path") {
            for didSwitch in [false, true] {
                var path: Int32 = 2
                var writes = 0, tunes = 0
                do {
                    try RTLSDR.switchInput(to: 0, read: { path }, write: { new in
                        writes += 1
                        if didSwitch { path = new }
                        return -1
                    }, tuneTarget: { tunes += 1 })
                    throw TestFailure("Persistent input failure was ignored")
                } catch SDRError.io { }
                try expectEqual(writes, didSwitch ? 2 : 1)
                try expectEqual(tunes, didSwitch ? 1 : 0)
            }
            var path: Int32 = 1
            do {
                try RTLSDR.switchInput(to: 0, read: { path }, write: { path = $0; return -1 },
                                       tuneTarget: { throw SDRError.invalidConfiguration("Target rejected") })
                throw TestFailure("Target frequency rejection was ignored")
            } catch SDRError.invalidConfiguration { }
        },
        TestCase(name: "RF input reads tuner lock and derives direct I/Q coverage from each ADC clock") {
            try expectEqual(try RTLSDR.directSelection("auto-q", frequencyHz: 27e6, clockHz: 28_800_000), 2)
            try expectEqual(try RTLSDR.directSelection("auto-q", frequencyHz: 27e6, clockHz: 26_000_000), 0)
            try expectEqual(try RTLSDR.directSelection("auto-i", frequencyHz: 10e6, clockHz: 26_000_000), 1)
            try expectEqual(try RTLSDR.directSelection("i", frequencyHz: 100e6, clockHz: nil), 1)
            try expectEqual(try RTLSDR.directSelection(nil, frequencyHz: 100e6, clockHz: nil), nil)
            do {
                _ = try RTLSDR.directSelection("auto-q", frequencyHz: 10e6, clockHz: nil)
                throw TestFailure("Used an arbitrary crossover on an unknown clock")
            } catch SDRError.unsupported { }
            let tuner = RTLSDR.input(tuner: 5, direct: 0, clockHz: 28_800_000, pllStatus: 0)
            try expectEqual(tuner.name, "R820T/2")
            try expectEqual(tuner.frequencyRangeHz, nil)
            try expectEqual(tuner.pllLocked, true)
            try expectEqual(tuner.warning(at: 107.5e6), nil)
            let actual = ReceiverReadback(frequencyHz: 107.5e6, sampleRateHz: nil, gainDB: nil, bandwidthHz: nil, input: tuner)
            try expectEqual(actual.tuningWarning(requestedLOHz: 107.5e6 + 1), nil)
            try expect(actual.tuningWarning(requestedLOHz: 107.6e6)?.contains("107500000") == true)
            let unlocked = RTLSDR.input(tuner: 6, direct: 0, clockHz: nil, pllStatus: 1)
            try expect(unlocked.warning(at: 4e6) != nil)
            let i = RTLSDR.input(tuner: 5, direct: 1, clockHz: 28_800_000, pllStatus: 1)
            let q = RTLSDR.input(tuner: 5, direct: 2, clockHz: 26_000_000, pllStatus: 0)
            try expectEqual(i.id, "i")
            try expectEqual(q.id, "q")
            try expectEqual(i.warning(at: 27e6), nil)
            try expect(q.warning(at: 27e6) != nil)
            try expectEqual(RTLSDR.input(tuner: nil, direct: nil, clockHz: nil, pllStatus: nil).id, "unknown")
            try expectEqual(RTLSDR.input(tuner: 1, direct: 0, clockHz: nil, pllStatus: -2).pllLocked, nil)
            let descriptor = DeviceDescriptor(id: "test", name: "RTL", transport: .rtlSDR,
                                              tuningLimitsHz: 1...Double(UInt32.max), input: tuner,
                                              receiveInputs: [tuner, i, q], sampleRates: [2_048_000])
            var config = ReceiverConfiguration(centerFrequency: 27e6)
            config.rfInputID = q.id
            try HardwareConfiguration.validate(config, for: descriptor)
            config.rfInputID = "missing"
            do {
                try HardwareConfiguration.validate(config, for: descriptor)
                throw TestFailure("Accepted missing input")
            } catch SDRError.invalidConfiguration { }
        },
        TestCase(name: "RF input warns outside nominal RX and TX ranges without clipping the user's frequency") {
            let descriptor = DeviceDescriptor(id: "wide", name: "Wide", transport: .pluto,
                tuningLimitsHz: 1...Double(UInt32.max), input: RFPath(id: "rx", name: "RX A", frequencyRangeHz: 80e6...1e9),
                output: RFPath(id: "tx", name: "TX B", frequencyRangeHz: 350e6...2e9), sampleRates: [2_097_152])
            try HardwareConfiguration.validate(.init(centerFrequency: 1.2e9), for: descriptor)
            try expect(descriptor.input.warning(at: 1.2e9) != nil)
            var form = DuplexLabForm(centerFrequencyHz: 325e6, sampleRateHz: 2_097_152)
            form.rxMHz = "1200"
            let plan = try form.plan(device: descriptor, sessionID: UUID())
            try expectEqual(plan.targetHz, 325e6)
            try expectEqual(plan.rxHz, 1.2e9)
            try expectEqual(plan.tuningWarnings.count, 2)
            form.rxMHz = "99"
            form.txMHz = "350"
            try expectEqual(try form.plan(device: descriptor, sessionID: UUID()).configuration.loHz, 350.1e6)
            form.kind = .wfm
            try expectEqual(try form.plan(device: descriptor, sessionID: UUID()).tuningWarnings.count, 1)
            form.txMHz = "360"
            try expectEqual(try form.plan(device: descriptor, sessionID: UUID()).tuningWarnings, [])
            form.txMHz = "5000"
            do {
                _ = try form.plan(device: descriptor, sessionID: UUID())
                throw TestFailure("Accepted unrepresentable frequency")
            } catch DuplexError.invalidConfiguration { }
        },
        TestCase(name: "Pluto queue delivers immediately and exposes overflow beyond the RTL sample budget") {
            let count = PlutoDevice.samplesPerBlock
            let depth = PlutoDevice.queuedBlocks
            try expectEqual(count * depth * 2 * MemoryLayout<Float>.stride, 8 * 1_024 * 1_024)
            let handle = GatedPlutoHandle()
            let device = PlutoDevice(descriptor: GatedPlutoHandle.descriptor, handle: handle)
            try await device.start(configuration: plutoStart)
            var iterator = device.samples().makeAsyncIterator()
            let original = try await handle.source(0)
            original.release()
            try expectEqual(await iterator.next()?.firstSampleIndex, 0)
            original.release(depth + 1)
            try await original.waitForRead(depth + 3)
            await device.stop()
            var tracker = IQContinuity(expectedFirstIndex: UInt64(count))
            var retained = 0
            while let buffer = await iterator.next() { tracker.observe(buffer); retained += 1 }
            try expectEqual(retained, depth)
            try expectEqual(tracker.discontinuities, 1)
            try expectEqual(tracker.droppedSamples, UInt64(count))
        },
        TestCase(name: "Pluto retune replaces native blocks and continues the original iterator") {
            let handle = GatedPlutoHandle()
            let device = PlutoDevice(descriptor: GatedPlutoHandle.descriptor, handle: handle)
            try await device.start(configuration: plutoStart)
            var iterator = device.samples().makeAsyncIterator()
            let original = try await handle.source(0)
            original.release()
            try await original.waitForRead(2)
            try await device.update(configuration: plutoStart)
            var dspOnly = plutoStart
            dspOnly.fftSize = 4_096
            try await device.update(configuration: dspOnly)
            original.release()
            try await original.waitForRead(3)
            try await device.update(configuration: plutoRetune)
            let replacement = try await handle.source(1)
            replacement.release()
            try await replacement.waitForRead(2)
            var manual = plutoRetune
            manual.gainDB = 15
            try await device.update(configuration: manual)
            let gainChange = try await handle.source(2)
            gainChange.release(2)
            try await gainChange.waitForRead(3)
            let markers: [Float] = [0.25, 0.25, 0.5, 0.75, 0.75]
            for (index, marker) in markers.enumerated() {
                let expected = index >= 2 ? plutoRetune : plutoStart
                let frame = await iterator.next()
                try expectEqual(frame?.centerFrequency, expected.centerFrequency)
                try expectEqual(frame?.sampleRate, expected.sampleRate)
                try expectEqual(frame?.samples.first, marker)
                try expectEqual(frame?.firstSampleIndex, UInt64(index * PlutoDevice.samplesPerBlock))
                try expectEqual(frame?.discontinuity, index == 2 || index == 3)
            }
            try expectEqual(await device.lastError, nil)
            async let stop: Void = device.stop()
            do { try await device.update(configuration: plutoStart) }
            catch SDRError.invalidConfiguration { /* Stop won the race. */ }
            await stop
            try expectEqual(await iterator.next(), nil)
            try expectEqual(await device.readback(), nil)
            try expectEqual(await device.lastError, nil)
        },
        TestCase(name: "Pluto reconfiguration failure ends a blocked reader without relabeling samples") {
            let handle = GatedPlutoHandle(failRetune: true)
            let device = PlutoDevice(descriptor: GatedPlutoHandle.descriptor, handle: handle)
            try await device.start(configuration: plutoStart)
            var iterator = device.samples().makeAsyncIterator()
            try await handle.source(0).waitForRead(1)
            do {
                try await device.update(configuration: plutoRetune)
                throw TestFailure("Failed retune succeeded")
            } catch SDRError.io("Retune failed") {}
            try expectEqual(await iterator.next(), nil)
            try expectEqual(await device.readback(), nil)
            try expectEqual(await device.lastError, .io("Retune failed"))
            await device.stop()
        },
        TestCase(name: "bounded streams count evicted frames and reset on backwards indices") {
            let (stream, continuation) = AsyncStream<IQBuffer>.makeStream(bufferingPolicy: .bufferingNewest(2))
            var writer = IndexedIQWriter(continuation)
            for count in [2, 3, 4, 5] {
                _ = writer.yield(IQBuffer(samples: Array(repeating: 0, count: count * 2),
                                          sampleRate: 20e6, centerFrequency: 2.4e9))
            }
            continuation.finish()
            var tracker = IQContinuity(expectedFirstIndex: 0)
            var gaps = [Bool]()
            for await frame in stream { gaps.append(tracker.observe(frame)) }
            try expectEqual(gaps, [true, false])
            try expectEqual(tracker.droppedSamples, 5)
            try expect(tracker.observe(IQBuffer(samples: [0,0], sampleRate: 20e6,
                                               centerFrequency: 2.4e9, firstSampleIndex: 0)))
            try expectEqual(tracker.discontinuities, 2)
            try expectEqual(tracker.droppedSamples, 5)
        },
        TestCase(name: "LO trim is applied to hardware only and respects device bounds") {
            let sim = SimulatedSDR()
            var config = ReceiverConfiguration(centerFrequency: 100e6, correctionPPM: 12.5)
            try await sim.start(configuration: config)
            try expectEqual(await sim.readback()?.frequencyHz, 100_001_250)
            var iterator = sim.samples().makeAsyncIterator()
            try expectEqual(await iterator.next()?.centerFrequency, 100e6)
            config.correctionPPM = -10
            try await sim.update(configuration: config)
            try expectEqual(await sim.readback()?.frequencyHz, 99_999_000)
            config.centerFrequency = 6e9
            config.correctionPPM = 1
            do {
                try await sim.update(configuration: config)
                throw TestFailure("Corrected LO exceeded range")
            } catch SDRError.invalidConfiguration { }
            await sim.stop()
            try expectEqual(await sim.readback(), nil)
        },
        TestCase(name: "hardware discovery does not supply a generated source") {
            let repository = HardwareManager(discoverPhysicalDevices: false)
            let devices = try await repository.discover()
            try expect(devices.isEmpty)
            do {
                _ = try await repository.open(.simulator)
                throw TestFailure("Production hardware opened a simulated device")
            } catch SDRError.deviceNotFound { }
        },
        TestCase(name: "fixture discovery supplies a simulator without library probing") {
            let repository = FixtureDeviceRepository()
            let descriptors = try await repository.discover()
            try expectEqual(descriptors, [.simulator])
            let issues = await repository.discoveryIssues
            try expectEqual(issues, [])
            try expectEqual(DeviceDescriptor.simulator.id, "simulator")
            try expect(DeviceDescriptor.simulator.sampleRates.contains(2_048_000))

            let device = try await repository.open(.simulator)
            try expectEqual(device.descriptor, .simulator)
            try expect(device is SimulatedSDR)
        },
        TestCase(name: "simulator emits deterministic paced-sized multi-carrier frames") {
            let configuration = ReceiverConfiguration(
                centerFrequency: 146_520_000,
                sampleRate: 240_000,
                fftSize: 2_048
            )
            let firstDevice = SimulatedSDR()
            let secondDevice = SimulatedSDR()
            try await firstDevice.start(configuration: configuration)
            try await secondDevice.start(configuration: configuration)
            var firstIterator = firstDevice.samples().makeAsyncIterator()
            var secondIterator = secondDevice.samples().makeAsyncIterator()

            guard let first = await firstIterator.next(), let second = await secondIterator.next() else {
                throw TestFailure("Simulator ended before producing a frame")
            }
            try expectEqual(first, second)
            try expectEqual(first.sampleRate, 240_000)
            try expectEqual(first.centerFrequency, 146_520_000)
            try expect(first.count >= configuration.fftSize)
            try expect(first.samples.allSatisfy { $0.isFinite && abs($0) <= 1 })
            try expect(first.samples.contains { abs($0) > 0.1 })
            guard let next = await firstIterator.next() else {
                throw TestFailure("Simulator ended before producing a second frame")
            }
            try expect(next.samples != first.samples)
            await firstDevice.stop()
            await secondDevice.stop()
        },
        TestCase(name: "simulator update keeps stream alive and stop finishes promptly") {
            let device = SimulatedSDR()
            var configuration = ReceiverConfiguration(centerFrequency: 100_000_000, sampleRate: 240_000)
            try await device.start(configuration: configuration)
            var iterator = device.samples().makeAsyncIterator()
            guard let first = await iterator.next() else {
                throw TestFailure("Simulator ended before producing a frame")
            }
            try expectEqual(first.centerFrequency, 100_000_000)

            configuration.centerFrequency = 435_000_000
            configuration.sampleRate = 1_024_000
            try await device.update(configuration: configuration)
            _ = device.samples()
            guard let updated = await iterator.next() else {
                throw TestFailure("Update unexpectedly finished the simulator stream")
            }
            try expectEqual(updated.centerFrequency, 435_000_000)
            try expectEqual(updated.sampleRate, 1_024_000)

            await device.stop()
            let afterStop = await iterator.next()
            try expectEqual(afterStop, nil)
        },
        TestCase(name: "simulator pacing duration follows frame size and sample rate") {
            let configuration = ReceiverConfiguration(sampleRate: 48_000, fftSize: 4_096)
            let duration = HardwareConfiguration.frameDurationNanoseconds(configuration: configuration)
            try expectEqual(duration, 85_333_334)
            let count = HardwareConfiguration.frameSampleCount(configuration: configuration)
            try expectEqual(count, 4_096)
            try expectNear(Double(duration) / 1_000_000_000, Double(count) / configuration.sampleRate, tolerance: 1e-9)
        },
        TestCase(name: "simulator restart resets deterministic waveform") {
            let device = SimulatedSDR()
            let configuration = ReceiverConfiguration(centerFrequency: 100_000_000, sampleRate: 240_000)
            try await device.start(configuration: configuration)
            var firstIterator = device.samples().makeAsyncIterator()
            guard let original = await firstIterator.next() else {
                throw TestFailure("Simulator ended before producing a frame")
            }
            await device.stop()

            try await device.start(configuration: configuration)
            var restartedIterator = device.samples().makeAsyncIterator()
            guard let restarted = await restartedIterator.next() else {
                throw TestFailure("Simulator ended before producing a restarted frame")
            }
            try expectEqual(restarted, original)
            await device.stop()
        },
        TestCase(name: "simulator rejects invalid configuration and updates before start") {
            let device = SimulatedSDR()
            var invalidRate = ReceiverConfiguration()
            invalidRate.sampleRate = 0
            do {
                try await device.start(configuration: invalidRate)
                throw TestFailure("Zero sample rate was accepted")
            } catch SDRError.invalidConfiguration(_) {
                // Expected.
            }
            var invalidFrequency = ReceiverConfiguration()
            invalidFrequency.centerFrequency = 7_000_000_000
            do {
                try await device.start(configuration: invalidFrequency)
                throw TestFailure("Out-of-range frequency was accepted")
            } catch SDRError.invalidConfiguration(_) {
                // Expected.
            }
            do {
                try await device.update(configuration: ReceiverConfiguration())
                throw TestFailure("Update before start was accepted")
            } catch SDRError.invalidConfiguration(_) {
                // Expected.
            }
            var invalidFFT = ReceiverConfiguration()
            invalidFFT.fftSize = Int.max
            do {
                try await device.start(configuration: invalidFFT)
                throw TestFailure("An overflowing FFT size was accepted")
            } catch SDRError.invalidConfiguration(_) {
                // Expected.
            }
            var iterator = device.samples().makeAsyncIterator()
            let frame = await iterator.next()
            try expectEqual(frame, nil)
        },
        TestCase(name: "unsigned byte normalization maps the full signed range") {
            let frame = IQConversion.unsigned8(
                [0, 255, 128, 128, 127, 129, 1],
                centerFrequency: 100_000_000,
                sampleRate: 2_048_000
            )
            try expectEqual(frame.count, 3)
            try expectNear(Double(frame.samples[0]), -127.5 / 128, tolerance: 0)
            try expectNear(Double(frame.samples[1]), 127.5 / 128, tolerance: 0)
            try expectNear(Double(frame.samples[2]), 0.5 / 128, tolerance: 0)
            try expectNear(Double(frame.samples[3]), 0.5 / 128, tolerance: 0)
            try expectNear(Double(frame.samples[4]), -0.5 / 128, tolerance: 0)
            try expectNear(Double(frame.samples[5]), 1.5 / 128, tolerance: 0)
        },
        TestCase(name: "Pluto RX normalizes the reported ADC width and shift independently of TX containers") {
            func layout(bits: UInt32, shift: UInt32 = 0, flags: UInt32 = 0x0101) throws -> IIOInputFormat {
                try [16, bits, shift, flags].withUnsafeBytes { bytes in
                    guard let address = bytes.baseAddress else { throw TestFailure("Missing IIO metadata") }
                    return try IIOInputFormat(address)
                }
            }
            func normalized(_ codes: [Int16], _ format: IIOInputFormat) -> IQBuffer {
                codes.withUnsafeBytes { IQConversion.normalizeSigned16LittleEndian(
                    $0, centerFrequency: 325e6, sampleRate: 2_097_152, format: format
                ) }
            }
            let adc = try layout(bits: 12)
            let extrema: [Float] = [-1, 2047 / 2048, -1 / 2048, 0]
            try expectEqual(normalized([-2048, 2047, -1, 0], adc).samples, extrema)
            let raw = try layout(bits: 12, flags: 1)
            try expectEqual(normalized([0x800, 0x7ff, 0xfff, 0], raw).samples, extrema)
            let shifted = try layout(bits: 12, shift: 4)
            try expectEqual(normalized([-32768, 32752, -16, 0], shifted).samples, extrema)
            let full = try layout(bits: 16)
            try expectEqual(normalized([-32768, 32767], full).samples, [-1, 32767 / 32768])
            for (bits, shift, flags) in [(12, 5, 1), (17, 0, 1), (12, 0, 0), (12, 0, 0x10001)] {
                do {
                    _ = try layout(bits: UInt32(bits), shift: UInt32(shift), flags: UInt32(flags))
                    throw TestFailure("Unsupported Pluto IIO layout accepted")
                } catch SDRError.unsupported { }
            }
            let period: [Int16] = [1024, 0, 0, 1024, -1024, 0, 0, -1024]
            let tone = Array(repeating: period, count: 512).flatMap { $0 }
            let fft = SpectrumAnalyzer(fftSize: 2_048)
            let input = normalized(tone, adc)
            let peak = fft.process(input).binsDBFS.max() ?? -200
            try expectNear(Double(peak), -6.0206, tolerance: 0.01)
            let oldPeak = SpectrumAnalyzer(fftSize: 2_048).process(normalized(tone, full)).binsDBFS.max() ?? -200
            try expectNear(Double(peak - oldPeak), 24.0824, tolerance: 0.01)
            try expectNear(Double(input.samples[0]), 0.5, tolerance: 0)
            func opensSquelch(_ format: IIOInputFormat, at threshold: Double) -> Bool {
                let frame = normalized(tone + tone + tone + tone, format)
                return Demodulator().process(frame, mode: .wfm, squelchDBFS: threshold,
                                             tunedFrequencyHz: frame.centerFrequency + frame.sampleRate / 4) != nil
            }
            try expect(opensSquelch(adc, at: -10))
            try expect(!opensSquelch(adc, at: -3))
            try expect(!opensSquelch(full, at: -10))
        },
        TestCase(name: "signed little-endian conversion is interleaved and unclipped") {
            let frame = IQConversion.signed16LittleEndian(
                [0, 128, 0, 0, 255, 127, 255, 255, 1],
                centerFrequency: 100_000_000,
                sampleRate: 2_048_000
            )
            try expectEqual(frame.count, 2)
            try expectNear(Double(frame.samples[0]), -1, tolerance: 0)
            try expectEqual(frame.samples[1], 0)
            try expectNear(Double(frame.samples[2]), 32_767.0 / 32_768, tolerance: 0)
            try expectNear(Double(frame.samples[3]), -1.0 / 32_768, tolerance: 0)
        },
        TestCase(name: "missing dynamic library produces SDRError") {
            do {
                _ = try DynamicLibrary(paths: ["/chromasdr/no-such-library.dylib"], name: "TestSDR")
                throw TestFailure("A nonexistent library was loaded")
            } catch let error as SDRError {
                guard case .libraryMissing = error else {
                    throw TestFailure("Unexpected SDR error: \(error)")
                }
            }
        },
    ]
}
