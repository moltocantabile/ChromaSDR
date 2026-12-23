import PythonPack
import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRHardware
import ChromaSDRScripting
import Combine
import Foundation

@MainActor
private func withScriptTransmitter(
    _ body: @MainActor (ReceiverSession, DuplexController, FakePlutoBackend, ConsoleViewState) async throws -> Void
) async throws {
    try await withControlWorkspace { workspace, session in
        let device = DeviceDescriptor(id: "script-fixture", name: "Test Pluto", transport: .pluto,
                                      serialNumber: "fake-serial", frequencyRange: 325_000_000...3_800_000_000,
                                      sampleRates: [2_097_152, 3_072_000])
        session.updateAvailableDevices([device])
        let state = ConsoleViewState()
        state.showTransmitter(session, in: workspace)
        guard let tx = state.transmitters[session.id] else { throw TestFailure("Missing TX pane") }
        tx.form = DuplexLabForm(centerFrequencyHz: 1_500_000_000, sampleRateHz: 2_097_152)
        let plan = try tx.form.plan(device: device, sessionID: session.id)
        let backend = FakePlutoBackend(plan.configuration)
        session.duplexDeviceFactory = { descriptor, policy in
            guard descriptor == device, policy == .antenna else { throw TestFailure("Wrong TX radio") }
            let rx = PlutoDevice(descriptor: descriptor, handle: makeGatedPlutoRX())
            return try DuplexRadio(backend: backend, descriptor: descriptor, uri: descriptor.id,
                                         receiver: rx, policy: policy)
        }
        try await body(session, tx, backend, state)
    }
}

private let shortTX = ScriptCommand(op: .transmit, payload: ScriptPayload(durationSeconds: 0.025))
private let pauseTX = ScriptCommand(op: .wait, payload: ScriptPayload(durationSeconds: 15))

func scriptedTXTests() -> [TestCase] {
    [
        TestCase(name: "scripted TX decodes Python overrides and rejects malformed timing and unknown fields") {
            let valid = #"{"op":"transmit","payload":{"source":"cw","center_frequency_hz":325000000,"text":"TEST","gain_db":-60,"peak_dbfs":-30,"mode":"once"}}"#
            let command = try JSONDecoder().decode(ScriptCommand.self, from: Data(valid.utf8))
            try expectEqual(command, ScriptCommand(op: .transmit, payload: ScriptPayload(
                centerFrequencyHz: 325_000_000, mode: "once", source: "cw", gainDB: -60, peakDBFS: -30, text: "TEST"
            )))
            for json in [
                #"{"op":"transmit","payload":{"duration_seconds":0}}"#,
                #"{"op":"transmit","payload":{"duration_seconds":0.1,"mode":"continuous"}}"#,
                #"{"op":"transmit","payload":{"mode":"once","gain_dbm":3}}"#,
                #"{"op":"wait","payload":{"duration_seconds":-1}}"#,
                #"{"op":"wait","payload":{"duration_seconds":1,"source":"cw"}}"#
            ] {
                try expect((try? JSONDecoder().decode(ScriptCommand.self, from: Data(json.utf8))) == nil, json)
            }
        },
        TestCase(name: "scripted TX sends Python commands in order with per-step overrides and verified shutdown") {
            let engine = PythonScriptEngine()
            let commandList = try await engine.execute("""
            import chromasdr
            chromasdr.submit({"op":"transmit","payload":{"duration_seconds":0.025}})
            chromasdr.submit({"op":"wait","payload":{"duration_seconds":0.03}})
            chromasdr.submit({"op":"transmit","payload":{"duration_seconds":0.04,
                "source":"nfm","center_frequency_hz":430000000,"gain_db":-60,"tone_hz":750}})
            """, context: ScriptContext(devices: [], centerFrequencyHz: 1_500_000_000,
                                         sampleRateHz: 2_097_152, spectrumBins: [], captureDirectoryPath: "/tmp"))
            await engine.shutdown()
            try await withScriptTransmitter { session, tx, backend, _ in
                let before = tx.form
                var updates = [String]()
                let log = try await session.applyScriptCommands(commandList.commands) { updates.append($0) }
                try expectEqual(updates.count, 3)
                try expect(updates[1].contains("Waiting"))
                try expectEqual(log.count, 2)
                try expect(log[0].contains("Carrier") && log[1].contains("NFM"))
                try expect(log.allSatisfy { $0.contains("TX off verified") })
                try expectEqual(backend.bursts.count, 2)
                try expectEqual(backend.readbackValue.loHz, 430_000_000)
                try expectEqual(backend.readbackValue.attenuationDB, -60)
                try expectEqual(backend.recordedKillCount, 2)
                try expect(tx.txOffReport?.txOffVerified == true && !tx.canStop && tx.canTransmit)
                try expectEqual(tx.form, before)
            }
        },
        TestCase(name: "scripted TX survives receiver shutdown notifications between 325 MHz bursts") {
            try await withScriptTransmitter { session, tx, backend, _ in
                // Mirror the TX pane's onChange callbacks while shutdown publishes
                // the receiver phase and restores its previous configuration.
                let observation = session.objectWillChange.sink { tx.receiverChanged() }
                defer { observation.cancel() }
                let signal = ScriptCommand(op: .transmit, payload: ScriptPayload(
                    centerFrequencyHz: 325_000_000, durationSeconds: 0.2, source: "carrier",
                    gainDB: -30, peakDBFS: -20
                ))
                let wait = ScriptCommand(op: .wait, payload: ScriptPayload(durationSeconds: 0.7))
                let result = try await session.applyScriptCommands([signal, wait, signal])
                try expectEqual(result.count, 2)
                try expectEqual(backend.bursts.count, 2)
                try expectEqual(backend.recordedKillCount, 2)
                try expect(tx.txOffReport?.txOffVerified == true)
            }
        },
        TestCase(name: "scripted TX budgets long streams by sample count and ends messages at EOF") {
            try await withScriptTransmitter { session, tx, backend, _ in
                let signal = ScriptCommand(op: .transmit, payload: ScriptPayload(durationSeconds: 0.6251))
                let log = try await session.applyScriptCommands([signal])
                try expect(log.first?.contains("0.6251 s") == true)
                try expectEqual(tx.progress?.sampleCount, 41 * 32_768)
                try expectEqual(tx.txOffReport?.reason, DuplexKillReason.streamComplete.rawValue)
                let message = ScriptCommand(op: .transmit, payload: ScriptPayload(mode: "once", source: "cw", text: "E"))
                let result = try await session.applyScriptCommands([message])
                try expect(result.first?.contains("Once") == true)
                try expect((tx.progress?.sampleCount ?? 0) > 0)
                try expectEqual(backend.recordedKillCount, 2)
            }
        },
        TestCase(name: "scripted TX validates the whole sequence and never sends from a receiver") {
            try await withScriptTransmitter { session, _, backend, state in
                for invalid in [
                    ScriptPayload(durationSeconds: 0.1, gainDB: 0),
                    ScriptPayload(durationSeconds: 0.1, source: "bogus"),
                    ScriptPayload(durationSeconds: 0.1, peakDBFS: 0),
                    ScriptPayload(durationSeconds: 0.1, toneHz: 1000),
                    ScriptPayload(mode: "once", source: "carrier"),
                    ScriptPayload(durationSeconds: 0.1, text: "ignored"),
                    ScriptPayload(durationSeconds: 0.1, path: "/bad/path.wav"),
                    ScriptPayload(durationSeconds: .infinity)
                ] {
                    let command = ScriptCommand(op: .transmit, payload: invalid)
                    let log = try? await session.applyScriptCommands([shortTX, command])
                    try expect(log == nil, "Accepted \(invalid)")
                }
                let forever = ScriptCommand(op: .transmit, payload: ScriptPayload(mode: "continuous"))
                let unreachable = try? await session.applyScriptCommands([forever, shortTX])
                try expect(unreachable == nil)
                await state.showReceiver(session)
                let rx = try? await session.applyScriptCommands([shortTX])
                try expect(rx == nil && backend.recordedCalls.isEmpty)
            }
        },
        TestCase(name: "scripted TX cancellation in delay blocks every future send") {
            for action in ["console", "pane", "switch"] {
                try await withScriptTransmitter { session, tx, backend, state in
                    let task = Task { try await session.applyScriptCommands([pauseTX, shortTX]) }
                    defer { task.cancel() }
                    try await waitForWorkspace("Script did not start") { tx.canStop }
                    switch action {
                    case "console": task.cancel()
                    case "pane": tx.cancel()
                    default: await state.showReceiver(session)
                    }
                    let result = try? await task.value
                    try expect(result == nil && !tx.canStop && backend.recordedCalls.isEmpty)
                }
            }
        },
        TestCase(name: "scripted TX Stop interrupts a blocked stream and aborts remaining commands") {
            try await withScriptTransmitter { session, tx, backend, _ in
                backend.blockPush = true
                let signal = ScriptCommand(op: .transmit, payload: ScriptPayload(durationSeconds: 60))
                let task = Task { try await session.applyScriptCommands([signal, shortTX]) }
                defer { task.cancel() }
                try await waitForWorkspace("Script failed to start") { backend.recordedCalls.contains("start") }
                let concurrent = try? await session.applyScriptCommands([shortTX])
                try expect(concurrent == nil)
                task.cancel()
                let result = try? await task.value
                try expect(result == nil && tx.txOffReport?.txOffVerified == true && !tx.canStop)
                try expectEqual(backend.recordedKillCount, 1)
                try expect(backend.bursts.isEmpty)
            }
        },
        TestCase(name: "scripted TX console Stop reports failed shutdown while aborting pending sends") {
            for fails in [false, true] {
                try await withScriptTransmitter { session, tx, backend, _ in
                    backend.blockPush = true
                    backend.killFailure = fails
                    let console = ScriptingController(model: session)
                    console.source = """
                    import chromasdr
                    for duration in (60, 0.1):
                        chromasdr.submit({"op": "transmit", "payload": {"duration_seconds": duration}})
                    """
                    console.run()
                    defer { console.stop() }
                    try await waitForWorkspace("Script failed to start") { backend.recordedCalls.contains("start") }
                    console.stop()
                    try await waitForWorkspace("Console stop did not finish") { !console.isRunning }
                    try expectEqual(console.status, fails ? "TX shutdown unverified." : "Stopped.")
                    try expectEqual(console.commandLog.contains("TX-OFF UNVERIFIED"), fails)
                    try expect(tx.txOffReport?.txOffVerified == !fails && !tx.canStop)
                    try expectEqual(backend.recordedKillCount, 1)
                    try expect(backend.bursts.isEmpty)
                }
            }
        },
        TestCase(name: "scripted TX stops sequence on missed TX off verification") {
            try await withScriptTransmitter { session, tx, backend, _ in
                backend.killFailure = true
                let result = try? await session.applyScriptCommands([shortTX, shortTX])
                try expect(result == nil && tx.txOffReport?.txOffVerified == false)
                try expectEqual(backend.recordedKillCount, 1)
                try expectEqual(backend.bursts.count, 1)
                try expect(!tx.canTransmit)
            }
        }
    ]
}
