import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import ChromaSDRHardware
import Foundation
import os

private let fixtureName = "SoapySDR TX plugin handles channels, streams, bursts, failed writes and shutdown"

// Isolate the test driver. Soapy's runtime is process-global, including plugin registration.
private func runPluginFixture() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let library = folder.appending(path: "test.dylib")
    let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Tests/ChromaSDRHardwareTests/SoapyFixture.c")
    let compiler = Process()
    compiler.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
    compiler.arguments = ["-dynamiclib", source.path, "-o", library.path]
    try compiler.run()
    compiler.waitUntilExit()
    try expectEqual(compiler.terminationStatus, 0, "SoapySDR fixture compilation")
    let child = Process()
    let output = Pipe()
    child.standardOutput = output
    guard let runner = Bundle.main.executableURL else { throw TestFailure("Cannot locate the test executable") }
    child.executableURL = runner
    child.environment = ProcessInfo.processInfo.environment.merging([
        "CHROMASDR_TEST_FILTER": fixtureName, "CHROMASDR_SOAPY_LIBRARY": library.path,
        "CHROMASDR_TEST_SOAPY_LOG": folder.appending(path: "events.log").path
    ]) { _, new in new }
    try child.run()
    let log = output.fileHandleForReading.readDataToEndOfFile()
    child.waitUntilExit()
    try expectEqual(child.terminationStatus, 0, "SoapySDR fixture process \(String(decoding: log, as: UTF8.self))")
}

private func checkPlugin(_ log: String) async throws {
    func events() throws -> String { try String(contentsOfFile: log, encoding: .utf8) }
    do {
        _ = try await SoapySource(arguments: "driver=chromasdrtest,case=badGain").inspect()
        throw TestFailure("Invalid gain range accepted for transmission")
    } catch SDRError.unsupported(let detail) { try expect(detail.contains("TX gain")) }
    let rx = try await SoapySource(arguments: "driver=chromasdrtest,case=badGainDuplex").inspect()
    try expect(rx.supportsReceive && !rx.supportsTransmit)
    let fixed = try await SoapySource(arguments: "driver=chromasdrtest,case=fixedGain").inspect()
    try expectEqual(fixed.transmit?.gainRangeDB, 0...0)
    do {
        _ = try await SoapySource(arguments: "driver=chromasdrtest,case=badScale").inspect()
        throw TestFailure("Invalid CS8 full scale accepted for transmission")
    } catch SDRError.unsupported { }
    for mode in ["float", "signed8", "signed12"] {
        let device = try await SoapySource(arguments: "driver=chromasdrtest,case=\(mode)").inspect()
        let radio = SoapyReceiver(descriptor: device)
        try await radio.start(configuration: ReceiverConfiguration(centerFrequency: 97.4e6, sampleRate: 2_048_000))
        var stream = radio.samples().makeAsyncIterator()
        let frame = await stream.next()
        await radio.stop()
        try expectEqual(frame?.samples, [-1, 0.5, 0.25, 0], "Incorrect \(mode) RX scale")
    }
    let count = 8192
    let validModes = ["integer", "both", "signed8", "signed12"]
    for mode in validModes + ["mismatch", "writeFailure", "timeout", "gainFailure", "deactivateFailure"] {
        let source = try SoapySource(arguments: "driver=chromasdrtest,case=\(mode)", transmitChannel: 1)
        let device = try await source.inspect()
        guard let tx = device.transmit else { throw TestFailure("Missing TX capabilities") }
        try expectEqual(device.serialNumber, "test-001")
        try expectEqual(tx.channel, 1)
        try expectEqual(tx.channelCount, 2)
        try expectEqual(device.supportsReceive, mode != "integer" && validModes.contains(mode))
        try expectEqual(device.sampleRates, mode != "integer" && validModes.contains(mode) ? [2_048_000] : [])
        try expectEqual(device.transmitRates, [2_097_152])
        try expectEqual(tx.antennas, ["A", "B"])
        try expectEqual(device.output?.frequencyRangeHz, 325e6...3800e6)
        try expectEqual(DuplexPolicy.antenna.gainRangeDB(for: device), 0...59)
        try expectEqual(DuplexPolicy.cable.gainRangeDB(for: device), 0...69)
        let radio = try await HardwareManager.openTransmitter(device, policy: .antenna)
        let wave = TXWaveform(sampleRate: 2_097_152, peakDBFS: -20, durationSeconds: Double(count) / 2_097_152)
        let config = TransmitConfiguration(device: device, loHz: 325.1e6, sampleRate: wave.sampleRate,
            bandwidthHz: 1e6, attenuationDB: 59, externalAttenuationDB: 0, waveform: wave, antenna: "B")
        let samples = [Int16](repeating: 100, count: 2 * count)
        var failure: Error?
        do {
            let actual = try await radio.configureTransmit(config)
            try expectEqual(actual.loHz, config.loHz - 2)
            try expectEqual(actual.sampleRateHz, config.sampleRate - 1)
            let before = try events()
            try expect(!before.contains("\(mode) activate 59.00"), "Preflight started TX")
            if mode == "signed8" { try expectEqual(actual.sampleSize, 2) }
            if mode == "signed12" { try expectEqual(actual.sampleSize, 4) }
            if mode == "both" {
                let first = OSAllocatedUnfairLock(initialState: true)
                let report = try await radio.streamTransmit(configuration: config, source: { _ in
                    first.withLock { value in defer { value = false }; return value ? samples : [] }
                }, progress: { _ in })
                try expect(report.txOffVerified)
            } else {
                let burst = try TXIQBurst(waveform: wave, samples: samples, policy: .antenna)
                _ = try await radio.transmit(burst, configuration: config)
            }
        } catch let error as TestFailure { throw error }
        catch { failure = error }
        let off = await radio.stopTransmit()
        await radio.disconnect()
        let trace = try events()
        try expectEqual(failure == nil, validModes.contains(mode), "\(mode) \(String(describing: failure))")
        try expectEqual(off.txOffVerified, !["gainFailure", "deactivateFailure"].contains(mode), mode)
        if mode == "mismatch" {
            try expect(!trace.contains("mismatch activate"), "TX started with a mismatched LO")
        } else if mode != "gainFailure" {
            try expect(trace.contains("\(mode) deactivate 0.00"), "Gain must be minimal before deactivate in \(mode)")
        }
        if mode == "both" { try expect(trace.contains("both end 59.00 8193")) }
        if validModes.contains(mode), mode != "both" { try expect(trace.contains("\(mode) end 59.00 8192")) }
        try expect(trace.contains("\(mode) close"), "Stream leaked on \(mode)")
    }

    try await withControlWorkspace { workspace, session in
        workspace.applyDeviceDiscovery([])
        let state = ConsoleViewState()
        state.showTransmitter(session, in: workspace)
        guard let tx = state.transmitters[session.id] else { throw TestFailure("Missing empty transmitter") }
        try expect(tx.canConnectRadio && tx.radios.isEmpty && !tx.canTransmit)
        state.connectRadio(session, in: workspace)
        try expect(state.radioConnection === session)
        let form = RemoteSourceForm()
        form.restore(session, forTransmission: true)
        try expectEqual(form.remoteProtocol, .soapy)
        form.arguments = "driver=chromasdrtest,case=idle"
        form.txChannel = 1
        await form.inspect(workspace)
        form.connect(workspace: workspace, session: session, receive: false, transmitter: tx)
        try expect(form.error == nil, form.error ?? "")
        try expect(session.selectedDevice?.supportsReceive == false && tx.canTransmit && !tx.canStop)
        try expect(!session.canTunePreset)
        let control = ReceiverControlAPIAdapter(workspace: workspace)
        control.setAcceptsCommands(true)
        let before = session.configuration.centerFrequency
        do {
            _ = try await control.perform(.tune(frequencyHz: 434e6))
            throw TestFailure("Control API tried tuning a TX-only device.")
        } catch let error as ControlAPIRequestError {
            try expectEqual(error.code, "no_active_receiver")
        }
        try expectEqual(session.configuration.centerFrequency, before)
        try expectEqual(tx.form.sampleRateHz, 2_097_152)
        try expectEqual(tx.form.gainDB, "0")
        let trace = try events()
        try expect(!trace.contains("idle activate"))
        state.radioConnection = nil
        await state.showReceiver(session)
    }

    try await withControlWorkspace { workspace, session in
        let form = RemoteSourceForm()
        form.remoteProtocol = .soapy
        form.arguments = "driver=chromasdrtest,case=pane"
        form.txChannel = 1
        await form.inspect(workspace)
        try expect(form.soapyDevice?.supportsTransmit == true, form.error ?? "TX unavailable")
        form.connect(workspace: workspace, session: session, receive: false)
        try expect(form.error == nil, form.error ?? "")
        let state = ConsoleViewState()
        state.showTransmitter(session, in: workspace)
        guard let tx = state.transmitters[session.id] else { throw TestFailure("Transmitter did not open.") }
        try expect(!tx.canStop && tx.canTransmit)
        tx.form.antenna = "B"
        tx.form.txMHz = "325.2"
        tx.form.gainDB = "59.5"
        try expect(!tx.canTransmit)
        tx.form.gainDB = "58.5"
        try expect(!tx.canTransmit)
        tx.form.gainDB = "59"
        tx.form.mode = .burst
        tx.form.durationMS = "20"
        try expect(tx.canTransmit)
        let before = try events()
        try expect(!before.contains("pane activate"), "Selecting Transmitter started the stream")
        await tx.transmit()
        try expect(tx.txOffReport?.txOffVerified == true, tx.error ?? "Missing stop report")
        tx.form.mode = .continuous
        let task = Task { await tx.transmit() }
        defer { task.cancel() }
        try await waitForWorkspace("Missing TX progress") { (tx.progress?.sampleCount ?? 0) > 0 }
        state.connectRadio(session, in: workspace)
        try expect(!tx.canConnectRadio && state.radioConnection == nil && tx.canStop)
        await state.showReceiver(session)
        await task.value
        try expect(tx.txOffReport?.txOffVerified == true && SessionSnapshot(session).stateTitle != "Receiving")
        let log = try events()
        try expectEqual(log.components(separatedBy: "pane deactivate 0.00").count, 3)
    }
}

func soapyTXTests() -> [TestCase] {
    [
        TestCase(name: fixtureName) {
            if let log = ProcessInfo.processInfo.environment["CHROMASDR_TEST_SOAPY_LOG"] {
                try await checkPlugin(log)
            } else {
                try runPluginFixture()
            }
        },
        TestCase(name: "TX WFM monitor integrates 200 kHz, corrects the Hann window and compares nearby power") {
            let rate = 2_097_152.0
            let monitor = try DuplexToneMonitor(targetHz: 325e6, wfm: true)
            var samples = [Float]()
            for i in 0..<2048 {
                let a = 2 * Double.pi * 32 * Double(i) / 2048
                let b = 2 * Double.pi * 160 * Double(i) / 2048
                samples.append(Float(0.1 * cos(a) + 0.01 * cos(b)))
                samples.append(Float(0.1 * sin(a) + 0.01 * sin(b)))
            }
            await monitor.observe(IQBuffer(samples: samples, sampleRate: rate, centerFrequency: 325e6))
            let band = await monitor.beginBurst().band
            try expectNear(band.dBFS ?? 0, -20, tolerance: 0.05)
            try expectNear(band.contrastDB ?? 0, 20, tolerance: 0.1)
            try expectEqual(await monitor.peak.band.frames, 0)
        }
    ]
}
