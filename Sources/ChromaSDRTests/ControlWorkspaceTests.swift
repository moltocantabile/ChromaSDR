import ChromaSDRFixtures
import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import ChromaSDRScripting
import Foundation

// Run each client outside the test process while the workspace uses the main actor.
struct ControlEndpoint: Sendable {
    let port: UInt16
    let token: String

    func run(_ arguments: String...) async throws -> ControlAPIState {
        let data = try await invoke(arguments, expectedExit: 0)
        return try JSONDecoder().decode(ControlAPIState.self, from: data)
    }

    func expectError(_ code: String, _ arguments: String...) async throws {
        let data = try await invoke(arguments, expectedExit: 1)
        let error = try JSONDecoder().decode(ControlAPIErrorResponse.self, from: data)
        try expectEqual(error.error.code, code)
    }

    func tuneWithCurl() async throws -> ControlAPIState {
        let curl = Process()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.environment = [:]
        curl.arguments = [
            "--disable", "--noproxy", "*", "--max-time", "5", "--silent", "--show-error", "--fail",
            "--config", "-", "--header", "Content-Type: application/json",
            "--data", #"{"frequencyHz":101250000}"#, "http://127.0.0.1:\(port)/v1/tune"
        ]
        let input = Pipe()
        curl.standardInput = input
        try input.fileHandleForWriting.write(contentsOf: Data("header = \"Authorization: Bearer \(token)\"\n".utf8))
        try input.fileHandleForWriting.close()
        let data = try await execute(curl, name: "curl", expectedExit: 0)
        return try JSONDecoder().decode(ControlAPIState.self, from: data)
    }

    private func invoke(_ arguments: [String], expectedExit: Int32) async throws -> Data {
        guard let runner = Bundle.main.executableURL else { throw TestFailure("Cannot locate the test executable") }
        let process = Process()
        process.executableURL = runner.deletingLastPathComponent().appending(path: "ChromaSDRControlCLI")
        process.arguments = ["--port", String(port)] + arguments
        process.environment = ["CHROMASDR_TOKEN": token]
        return try await execute(process, name: arguments.joined(separator: " "), expectedExit: expectedExit)
    }

    private func execute(_ process: Process, name: String, expectedExit: Int32) async throws -> Data {
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let deadline = ContinuousClock.now + .seconds(15)
        defer { if process.isRunning { process.terminate() } }
        while process.isRunning {
            guard ContinuousClock.now < deadline else { throw TestFailure("\(name) timed out") }
            try await Task.sleep(for: .milliseconds(10))
        }
        let stdout = output.fileHandleForReading.readDataToEndOfFile()
        let stderr = errors.fileHandleForReading.readDataToEndOfFile()
        try expect(stdout.range(of: Data(token.utf8)) == nil && stderr.range(of: Data(token.utf8)) == nil,
                   "Client output contained the bearer token")
        if process.terminationStatus != expectedExit,
           let response = try? JSONSerialization.jsonObject(with: stderr) as? [String: [String: Any]],
           let error = response["error"], let code = error["code"] as? String {
            let status = (error["statusCode"] as? Int).map { " (HTTP \($0))" } ?? ""
            let detail = (error["message"] as? String).map { " · \($0)" } ?? ""
            throw TestFailure("\(name) failed with \(code)\(status)\(detail)")
        }
        try expectEqual(process.terminationStatus, expectedExit, name)
        try expect(expectedExit == 0 ? stderr.isEmpty : stdout.isEmpty, "Unexpected output stream for \(name)")
        return expectedExit == 0 ? stdout : stderr
    }
}

@MainActor
func withControlWorkspace(hardware: any DeviceRepository = FixtureDeviceRepository(),
                          _ body: @MainActor (ReceiverWorkspace, ReceiverSession) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let workspace = ReceiverWorkspace(discoverDevices: false, storageDirectory: directory, hardware: hardware)
    await workspace.refreshDevices()
    guard let first = workspace.activeSession else { throw TestFailure("Missing first pane") }
    do {
        try await body(workspace, first)
    } catch {
        await workspace.shutdownAll()
        throw error
    }
    await workspace.shutdownAll()
    try expect(!workspace.isControlAPIEnabled && workspace.controlAPIToken == nil)
}

@MainActor
func waitForWorkspace(_ message: String, until ready: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !ready() {
        guard ContinuousClock.now < deadline else { throw TestFailure(message) }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor
func startAPI(_ workspace: ReceiverWorkspace, port: UInt16 = 0) async throws -> ControlEndpoint {
    workspace.controlAPIPortText = String(port)
    workspace.setControlAPIEnabled(true)
    try await waitForWorkspace("Control API did not start") {
        workspace.controlAPIBoundPort != nil || workspace.controlAPIError != nil
    }
    guard let bound = workspace.controlAPIBoundPort, bound > 0, let token = workspace.controlAPIToken else {
        throw TestFailure(workspace.controlAPIError ?? "Missing bound port or token")
    }
    if port != 0 { try expectEqual(bound, port) }
    return ControlEndpoint(port: bound, token: token)
}

public func controlWorkspaceTests() -> [TestCase] {
    [
        TestCase(name: "workspace layout creates a split explicitly and restores it after closing an empty pane") {
            try await withControlWorkspace { workspace, first in
                workspace.applyDeviceDiscovery([])
                try expectEqual(workspace.layout, .single)
                workspace.addSession()
                guard let second = workspace.activeSession, second !== first else { throw TestFailure("Missing pane 2") }
                try expectEqual(workspace.layout, .columns)
                await workspace.removeSession(second.id)
                try expectEqual(workspace.layout, .single)
                let state = ConsoleViewState()
                state.showTransmitter(first, in: workspace)
                try expectEqual(workspace.layout, .single)
                try expect(workspace.activeSession === first)
                await state.showReceiver(first)
                workspace.selectLayout(.rows)
                guard let added = workspace.activeSession, added !== first else { throw TestFailure("Dual Rows needs two panes") }
                try expectEqual(workspace.layout, .rows)
                try expect(first.selectedDevice == nil && added.selectedDevice == nil)
                workspace.selectLayout(.single)
                try expect(workspace.activeSession === added)
                workspace.selectLayout(.rows)
                try expect(workspace.activeSession === added)
                await state.closePane(first, in: workspace)
                try expectEqual(workspace.layout, .single)
                workspace.addSession()
                try expectEqual(workspace.layout, .rows)
                try expect(workspace.activeSession !== added)
            }
        },
        TestCase(name: "workspace layout keeps both VFOs and preserves reception in Single") {
            try await withControlWorkspace { workspace, first in
                workspace.addVFOSlice(to: first)
                workspace.selectLayout(.rows)
                try expectEqual(workspace.layout, .rows)
                try expectEqual(first.vfoSet?.slices.count, 2)
                try expect(workspace.activeSession !== first)
                workspace.activate(first)
                workspace.selectLayout(.single)
                try expectEqual(first.vfoSet?.slices.count, 2)
            }
            try await withControlWorkspace { workspace, first in
                workspace.start(first)
                try await waitForWorkspace("Missing reception") { first.spectrum != nil }
                workspace.selectLayout(.columns)
                guard let second = workspace.activeSession, second !== first else { throw TestFailure("Missing pane 2") }
                workspace.selectLayout(.single)
                try expectEqual(workspace.layout, .single)
                let prior = first.spectrum
                try await waitForWorkspace("Hidden receiver stopped") { first.spectrum != nil && first.spectrum != prior }
                workspace.selectLayout(.rows)
                try expect(workspace.activeSession === second)
                await workspace.removeSession(second.id)
                try expect(workspace.activeSession === first)
                try expectEqual(workspace.layout, .single)
            }
        },
        TestCase(name: "workspace runs three independent receiver pipelines and preserves the layout on close") {
            try await withControlWorkspace { workspace, first in
                workspace.selectLayout(.grid)
                guard let second = workspace.activeSession, second !== first else { throw TestFailure("Missing second receiver") }
                workspace.addSession()
                guard let third = workspace.activeSession, third !== second else { throw TestFailure("Missing third receiver") }
                let receivers = [first, second, third]
                for (index, receiver) in receivers.enumerated() {
                    receiver.configuration.sampleRate = 240_000
                    workspace.tune(receiver, to: 100_000_000 + 2_000_000 * Double(index))
                    workspace.addVFOSlice(to: receiver)
                    workspace.start(receiver)
                }
                try await waitForWorkspace("Missing independent spectra") {
                    receivers.allSatisfy { $0.spectrum?.centerFrequency == $0.configuration.centerFrequency }
                }
                try expect(receivers.allSatisfy { $0.vfoSet?.slices.count == 2 })
                workspace.addSession()
                guard let fourth = workspace.activeSession, fourth !== third else { throw TestFailure("Missing fourth receiver") }
                workspace.addVFOSlice(to: fourth)
                try expectEqual(fourth.vfoSet?.slices.count, 2)
                workspace.activate(third)
                await workspace.removeSession(second.id)
                try expectEqual(workspace.layout, .grid)
                try expect(workspace.activeSession === third)
                let before = third.spectrum
                try await waitForWorkspace("Remaining pipeline stalled") { third.spectrum != before }
                await workspace.removeSession(fourth.id)
                try expectEqual(workspace.layout, .grid)
                await workspace.removeSession(third.id)
                try expectEqual(workspace.layout, .single)
                try expect(workspace.activeSession === first)
            }
        },
        TestCase(name: "workspace grid sizes retain usable panes with overflow only on the necessary axes") {
            let regular = CGSize(width: 1016, height: 744)
            let cols = WorkspacePaneLayout(mode: .columns, size: regular, count: 3)
            try expect(cols.axes.isEmpty && cols.columns == 3 && cols.rows == 1)
            let rows = WorkspacePaneLayout(mode: .rows, size: regular, count: 5)
            try expect(rows.axes == .vertical && rows.rows == 5)
            let grid = WorkspacePaneLayout(mode: .grid, size: regular, count: 4)
            try expect(grid.columns == 2 && grid.rows == 2 && grid.axes.isEmpty)
            let narrow = WorkspacePaneLayout(mode: .columns, size: regular, count: 7)
            try expect(narrow.axes == .horizontal)
        },
        TestCase(name: "workspace starts empty and assigns each available USB radio once") {
            try await MainActor.run {
                let workspace = ReceiverWorkspace(discoverDevices: false)
                guard let first = workspace.activeSession else { throw TestFailure("Missing first pane") }
                try expect(workspace.devices.isEmpty && first.selectedDevice == nil)
                try expectEqual(SessionSnapshot(first).stateTitle, "No receiver")
                let rtl = DeviceDescriptor(id: "rtl", name: "RTL", transport: .rtlSDR,
                                           frequencyRange: 24_000_000...1_766_000_000, sampleRates: [2_048_000])
                let pluto = DeviceDescriptor(id: "pluto", name: "Pluto", transport: .pluto,
                                             frequencyRange: 325_000_000...3_800_000_000, sampleRates: [2_097_152])
                workspace.applyDeviceDiscovery([rtl])
                try expectEqual(first.selectedDevice, rtl)
                workspace.addSession()
                guard let second = workspace.activeSession else { throw TestFailure("Missing second pane") }
                try expect(second.selectedDevice == nil)
                workspace.applyDeviceDiscovery([rtl, pluto])
                try expectEqual(first.selectedDevice, rtl)
                try expectEqual(second.selectedDevice, pluto)
                try expectEqual(second.configuration.sampleRate, 2_097_152)
                try expectEqual(second.configuration.centerFrequency, 325_000_000)
                try expect(SessionSnapshot(second).settings.contains("2.097152 MS/s"))
                workspace.applyDeviceDiscovery([pluto])
                try expect(first.selectedDevice == nil)
                try expectEqual(second.selectedDevice, pluto)
                workspace.applyDeviceDiscovery([pluto, rtl])
                try expectEqual(first.selectedDevice, rtl)
            }
        },
        TestCase(name: "workspace footer follows the selected VFO, running receiver and scan") {
            try await withControlWorkspace { workspace, session in
                let initial = SessionSnapshot(session)
                try expectEqual(initial.stateTitle, "Stopped")
                try expectEqual(initial.audio, "Audio off")
                try expect(initial.capture == nil)
                try expect(initial.notice == nil)
                workspace.addVFOSlice(to: session)
                guard let second = session.vfoSet?.slices.last else { throw TestFailure("Missing second VFO") }
                session.selectVFOSlice(id: second.id)
                session.setSelectedVFOMode(.am)
                let selected = SessionSnapshot(session)
                try expectEqual(selected.channel, "VFO 2/2 · 100.100000 MHz · AM")
                try expectEqual(session.configuration.centerFrequency, 100_000_000)
                workspace.start(session)
                try await waitForWorkspace("No receiver footer update") {
                    SessionSnapshot(session).stateTitle == "Receiving"
                }
                try expect(SessionSnapshot(session).notice == nil)
                session.stop()
                try expect(SessionSnapshot(session).notice == nil)
                session.startScan()
                try expect(SessionSnapshot(session).stateTitle.hasPrefix("Scanning"))
                try expect(SessionSnapshot(session).notice == nil)
            }
        },
        TestCase(name: "workspace linked tuning clears only its own warning on recovery or unlink") {
            try await withControlWorkspace { workspace, first in
                let rtl = DeviceDescriptor(id: "rtl-test", name: "RTL", transport: .rtlSDR,
                                           frequencyRange: 24_000_000...1_766_000_000, sampleRates: [2_048_000])
                let pluto = DeviceDescriptor(id: "pluto-test", name: "Pluto", transport: .pluto,
                                             frequencyRange: 325_000_000...3_800_000_000, sampleRates: [2_097_152])
                workspace.applyDeviceDiscovery(workspace.devices + [rtl, pluto])
                try expect(workspace.selectDevice(rtl.id, for: first))
                try expect(SessionSnapshot(first).notice == nil)
                workspace.addSession()
                guard let second = workspace.activeSession, second.selectedDevice?.id == pluto.id else {
                    throw TestFailure("Missing second receiver")
                }
                workspace.linkedTuning = true
                workspace.tune(first, to: 107_292_500)
                try expect(second.errorMessage?.contains("107.292500") == true)
                workspace.tune(first, to: 1_500_100_000)
                try expectEqual(second.configuration.centerFrequency, 1_500_100_000)
                try expect(second.errorMessage == nil)
                workspace.tune(first, to: 107_292_500)
                try expect(second.errorMessage != nil)
                workspace.linkedTuning = false
                try expect(second.errorMessage == nil)
                workspace.linkedTuning = true
                workspace.tune(first, to: 107_292_500)
                try expect(!workspace.selectDevice(rtl.id, for: second))
                let conflict = second.errorMessage
                try expect(conflict?.contains("already selected") == true)
                workspace.tune(first, to: 1_500_100_000)
                workspace.tune(first, to: 107_292_500)
                workspace.linkedTuning = false
                try expectEqual(second.errorMessage, conflict)
            }
        },
        TestCase(name: "control API workspace validates ports and recovers from an occupied port") {
            try await withControlWorkspace { workspace, _ in
                try expect(!workspace.isControlAPIEnabled)
                try expectEqual(workspace.controlAPIPortText, "8765")
                for invalid in ["", "-1", "+1", "65536", "80.5", "12 34"] {
                    workspace.controlAPIPortText = invalid
                    workspace.setControlAPIEnabled(true)
                    try expect(!workspace.isControlAPIEnabled && workspace.controlAPIError != nil)
                    try expect(workspace.controlAPIToken == nil && workspace.controlAPIBoundPort == nil)
                }
                try await withControlWorkspace { other, _ in
                    let occupied = try await startAPI(other)
                    workspace.controlAPIPortText = String(occupied.port)
                    workspace.setControlAPIEnabled(true)
                    try await waitForWorkspace("Expected a bind error") { workspace.controlAPIError != nil }
                    try expect(!workspace.isControlAPIEnabled && workspace.controlAPIToken == nil)
                    let client = try await startAPI(workspace)
                    try expect(client.port != occupied.port)
                    try expectEqual(try await client.run("status").paneNumber, 1)
                }
            }
        },
        TestCase(name: "control API workspace rotates credentials and cancels startup on disable") {
            try await withControlWorkspace { workspace, _ in
                let client = try await startAPI(workspace)
                try expectEqual(try await client.run("status").paneNumber, 1)
                workspace.setControlAPIEnabled(false)
                try expect(!workspace.isControlAPIEnabled && workspace.controlAPIToken == nil)
                workspace.controlAPIPortText = String(client.port)
                workspace.setControlAPIEnabled(true)
                workspace.setControlAPIEnabled(false)
                let restarted = try await startAPI(workspace, port: client.port)
                try expect(restarted.token != client.token)
                try await client.expectError("unauthorized", "tune", "101000000")
                try expectEqual(try await restarted.run("status").centerFrequencyHz, 100_000_000)
            }
        },
        TestCase(name: "control API curl and CLI share authenticated workspace state") {
            try await withControlWorkspace { workspace, _ in
                let cli = try await startAPI(workspace)
                let tuned = try await cli.tuneWithCurl()
                try expectEqual(tuned.centerFrequencyHz, 101_250_000)
                try expectEqual(try await cli.run("status"), tuned)
            }
        },
        TestCase(name: "control API CLI tracks scripted frequency and rate changes while idle") {
            try await withControlWorkspace { workspace, session in
                let cli = try await startAPI(workspace)
                _ = try await session.applyScriptCommands([
                    ScriptCommand(op: .tune, payload: ScriptPayload(centerFrequencyHz: 104_000_000)),
                    ScriptCommand(op: .setSampleRate, payload: ScriptPayload(sampleRateHz: 240_000))
                ])
                let state = try await cli.run("status")
                try expectEqual(state.centerFrequencyHz, 104_000_000)
                try expectEqual(state.sampleRateHz, 240_000)
                try expectEqual(state.vfoSlices.first?.centerFrequencyHz, 104_000_000)
                try await cli.expectError("validation_failed", "vfo-tune", "104130000")
                try expectEqual(try await cli.run("status"), state)
            }
        },
        TestCase(name: "control API CLI follows the active simulator pane and keeps idle VFO state aligned") {
            try await withControlWorkspace { workspace, first in
                let cli = try await startAPI(workspace)
                let tuned = try await cli.run("tune", "101000000")
                try expectEqual(tuned.centerFrequencyHz, 101_000_000)
                try expectEqual(tuned.vfoSlices.first?.centerFrequencyHz, 101_000_000)
                try expectEqual(tuned.isReceiving, false)
                try await cli.expectError("receiver_not_running", "record-start")
                workspace.addSession()
                let second = try await cli.run("mode", "am")
                try expectEqual(second.paneNumber, 2)
                try expectEqual(second.centerFrequencyHz, 100_000_000)
                try expectEqual(second.demodulationMode, .am)
                workspace.activate(first)
                try expectEqual(try await cli.run("status"), tuned)
            }
        },
        TestCase(name: "control API CLI separates receiver tuning from selected VFO tuning") {
            try await withControlWorkspace { workspace, session in
                let cli = try await startAPI(workspace)
                workspace.addVFOSlice(to: session)
                let initial = try await cli.run("status")
                try expectEqual(initial.vfoSlices.count, 2)
                let second = initial.vfoSlices[1].id
                try expectEqual(try await cli.run("select", second.uuidString).selectedVFOID, second)
                let adjusted = try await cli.run("vfo-tune", "100300000")
                try expectEqual(adjusted.centerFrequencyHz, initial.centerFrequencyHz)
                try expectEqual(adjusted.vfoSlices[0], initial.vfoSlices[0])
                try expectEqual(adjusted.vfoSlices[1].centerFrequencyHz, 100_300_000)
                try await cli.expectError("validation_failed", "rate", "240000")
                try await cli.expectError("validation_failed", "vfo-tune", "120000000")
                try expectEqual(try await cli.run("status"), adjusted)
                let moved = try await cli.run("tune", "102000000")
                try expectEqual(moved.vfoSlices.map(\.centerFrequencyHz), [102_000_000, 102_300_000])
                try expectEqual(moved.selectedVFOID, second)
            }
        },
        TestCase(name: "control API CLI drives live simulator DSP and finalizes a readable WAV") {
            try await withControlWorkspace { workspace, session in
                let cli = try await startAPI(workspace)
                workspace.start(session)
                try await waitForWorkspace("No simulator spectrum") { session.spectrum != nil }
                let rate = try await cli.run("rate", "1024000")
                try expectEqual(rate.isReceiving, true)
                try expectEqual(rate.sampleRateHz, 1_024_000)
                let moved = try await cli.run("tune", "101000000")
                try await waitForWorkspace("Spectrum did not follow CLI changes") {
                    session.spectrum?.sampleRate == rate.sampleRateHz &&
                        session.spectrum?.centerFrequency == moved.centerFrequencyHz
                }
                try expectEqual(try await cli.run("mode", "am").demodulationMode, .am)
                try expectEqual(try await cli.run("squelch", "-110").squelchDBFS, -110)
                try expectEqual(try await cli.run("record-start").isRecordingAudio, true)
                try expectEqual(SessionSnapshot(session).capture, "WAV")
                try await cli.expectError("recording_already_started", "record-start")
                let previous = session.spectrum
                try await waitForWorkspace("No spectrum during recording") { session.spectrum != previous }
                try expectEqual(try await cli.run("record-stop").isRecordingAudio, false)
                try expect(SessionSnapshot(session).capture == nil)
                try expectEqual(SessionSnapshot(session).notice, "WAV recording saved.")
                try await cli.expectError("recording_not_running", "record-stop")
                guard let url = session.lastAudioURL else { throw TestFailure("Missing WAV") }
                let reader = try WAVPlaybackReader(url: url)
                try expectEqual(reader.metadata.sampleRateHz, 48_000)
                let chunk = try await reader.nextChunk()
                try expect(chunk?.samples.contains { $0 != 0 } == true, "Expected demodulated audio")
            }
        },
        TestCase(name: "control API CLI retunes a live VFO and finalizes its WAV before acknowledging") {
            try await withControlWorkspace { workspace, session in
                let cli = try await startAPI(workspace)
                let initial = try await cli.run("rate", "240000")
                workspace.addVFOSlice(to: session)
                workspace.start(session)
                try await waitForWorkspace("No two-slice spectrum") { session.spectrum != nil }
                try expectEqual(try await cli.run("record-start").isRecordingAudio, true)
                let previous = session.spectrum
                try await waitForWorkspace("No spectrum during recording") { session.spectrum != previous }
                let retuned = try await cli.run("vfo-tune", "99950000")
                try expect(!retuned.isRecordingAudio)
                try expectEqual(retuned.vfoSlices.map(\.centerFrequencyHz), [99_950_000, 100_030_000])
                try expectEqual(retuned.centerFrequencyHz, initial.centerFrequencyHz)
                try expectEqual(session.spectrum?.centerFrequency, initial.centerFrequencyHz)
                guard let url = session.lastAudioURL else { throw TestFailure("Missing WAV after retune") }
                let reader = try WAVPlaybackReader(url: url)
                try expect(reader.metadata.frameCount > 0)
            }
        }
    ]
}
