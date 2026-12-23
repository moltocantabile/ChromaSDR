import RTLOscillatorPack
import AppKit
import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRHardware
import SwiftUI
import ChromaSDRScripting

func rtlOscillatorUITests() -> [TestCase] {
    var tests = [
        TestCase(name: "RTL oscillator builds frequency-keyed transmitter sources and validates scripts and files") {
            try await MainActor.run { try oscillatorSources() }
        },
        TestCase(name: "RTL oscillator transmitter handles selection, holds, timed sends and script cancellation") {
            try await oscillatorTransmitter()
        },
        TestCase(name: "RTL oscillator form previews steps and validates UTF-8 text and center") {
            try await MainActor.run {
                let form = RTLOscillatorForm()
                let preview = try form.makePlan()
                try expectEqual(preview.positionsHz, [324_997_100, 325_000_000, 325_003_700])
                try expectEqual(preview.durationSeconds, 0.75)
                form.source = .fsk
                try expect((try? form.makePlan()) == nil)
                form.message = "OK"
                form.seconds = 0.5
                let message = try form.makePlan()
                try expectEqual(message.message, "OK")
                try expectEqual(message.durationSeconds, 20)
                try expectEqual(Set(message.positionsHz), [324_997_100, 325_003_700])
                for rate in RTLOscillatorPlan.symbolRatesHz {
                    form.seconds = 1 / Double(rate)
                    let faster = try form.makePlan()
                    try expectEqual(faster.positionsHz, message.positionsHz)
                    try expect(abs(faster.durationSeconds - 40 / Double(rate)) < 1e-12)
                }
                form.toneCount = 8
                try expectEqual(try form.makePlan().positionsHz.count, 19)
                form.message = "ééééééé"
                try expect((try? form.makePlan()) == nil)
                form.source = .pattern
                form.center = "325000 kHz"
                let restored = try form.makePlan()
                try expectEqual(restored.centerHz, 325_000_000)
                try expectEqual(restored.toneCount, 2)
                form.center = "invalid"
                try expect((try? form.makePlan()) == nil)
                form.source = .direct
                form.message = "RX"
                try expect((try? form.makePlan()) == nil)
                form.center = "325"
                try expectEqual(form.directSeconds, 0.25)
                try expectEqual(try form.makePlan().reference, .keyed)
                form.directSeconds = 0.1875
                try expectEqual(try form.makePlan().reference, .keyed)
                form.center = "915.000000"
                form.directSeconds = 1.0 / 32
                let direct = try form.makePlan()
                try expectEqual(direct.centerHz, 915_000_000)
                try expectEqual(direct.durationSeconds, 58.0 / 32)
                try expect(direct.isFundamentalText && direct.reference == .off)
                form.center = "325"
                form.directSeconds = 1.25
                form.message = "HELLO WORLD!"
                try expectEqual(try form.makePlan().positionsHz.count, 138)
                form.compactText = true
                let packed = try form.makePlan()
                try expectEqual(packed.durationSeconds, 132.5)
                try expectEqual(packed.message, form.message)
            }
        },
        TestCase(name: "RTL oscillator controller blocks concurrent use and drains on Stop and workspace exit") {
            try await exerciseOscillator()
        }
    ]
    if ProcessInfo.processInfo.environment["CHROMASDR_UI_SMOKE"] == "1" {
        tests.append(TestCase(name: "RTL oscillator UI stays modeless and stops on mode, radio, panel and owner changes") {
            try await exerciseOscillatorPanel()
        })
    }
    return tests
}

private let oscillatorFixture = DeviceDescriptor(
    id: "rtlsdr:test-oscillator", name: "RTL test", transport: .rtlSDR, serialNumber: "test-oscillator",
    frequencyRange: 24_000_000...1_766_000_000, sampleRates: [2_048_000]
)

private final class OscillatorSheetDriver: RTLOscillatorIO {
    func prepare() throws {}
    func tune(targetHz: Double) throws -> Double { try RTLOscillatorDriver.predict(targetHz) }
    func confirm(programmedHz: Double) throws {}
    func standby() -> Bool { true }
    func close() -> Bool { true }
}

@MainActor
private func exerciseOscillator() async throws {
    let workspace = ReceiverWorkspace(discoverDevices: false)
    let other = ReceiverWorkspace(discoverDevices: false)
    workspace.applyDeviceDiscovery([oscillatorFixture])
    other.applyDeviceDiscovery([oscillatorFixture])
    guard let session = workspace.activeSession, let peer = other.activeSession else {
        throw TestFailure("Missing RTL fixture session")
    }
    let coordinator = RTLOscillatorCoordinator(clock: symbolClock(paced: true))
    let run: RTLOscillatorController.Run = { _, plan, progress in
        try await coordinator.run(serial: "test-oscillator", plan: plan, progress: progress) {
            OscillatorSheetDriver()
        }
    }
    guard let ctl = session.oscillator as? RTLOscillatorController,
          let otherController = peer.oscillator as? RTLOscillatorController else { throw TestFailure("Missing RTL pack") }
    let before = session.configuration
    let plan = try RTLOscillatorPlan(message: "OK")
    ctl.start(plan, device: oscillatorFixture, session: session, workspace: workspace, run: run)
    try await waitForWorkspace("No oscillator activity: \(ctl.status)") { ctl.progress != nil }
    try expect(ctl.isRunning)
    other.start(peer)
    try expect(!peer.isActive && peer.errorMessage?.contains("oscillator") == true)
    try expect(otherController.issue(for: oscillatorFixture, session: peer, workspace: other) != nil)
    ctl.stop()
    await ctl.waitForCompletion()
    try expect(!ctl.isRunning && ctl.status.contains("Stopped") && ctl.status.contains("Device closed"), ctl.status)
    try expect(otherController.issue(for: oscillatorFixture, session: peer, workspace: other) == nil)
    try expectEqual(session.configuration.centerFrequency, before.centerFrequency)
    ctl.start(try RTLOscillatorPlan(), device: oscillatorFixture, session: session, workspace: workspace, run: run)
    await ctl.waitForCompletion()
    try expect(ctl.status.hasPrefix("Last run · Completed · 3 symbols"), ctl.status)
    ctl.start(plan, device: oscillatorFixture, session: session, workspace: workspace) { _, _, _ in
        throw SDRError.io("Standby failed")
    }
    await ctl.waitForCompletion()
    try expect(!ctl.isRunning && ctl.status.contains("Standby failed"), ctl.status)
    ctl.start(plan, device: oscillatorFixture, session: session, workspace: workspace, run: run)
    try await waitForWorkspace("Cannot restart the oscillator") { ctl.progress != nil }
    await workspace.shutdownAll()
    try expect(!ctl.isRunning && ctl.status.contains("Stopped"), ctl.status)
    try expect(ctl.issue(for: oscillatorFixture, session: session, workspace: workspace) != nil)
    await other.shutdownAll()
}

@MainActor
private func exerciseOscillatorPanel() async throws {
    _ = NSApplication.shared
    let workspace = ReceiverWorkspace(discoverDevices: false)
    workspace.applyDeviceDiscovery([oscillatorFixture])
    guard let session = workspace.activeSession else { throw TestFailure("Missing RTL fixture") }
    let center = session.configuration.centerFrequency
    let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1200, height: 800),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.alphaValue = 0
    window.orderFront(nil)
    guard let controller = session.oscillator as? RTLOscillatorController else { throw TestFailure("Missing RTL pack") }
    func present() -> NSPanel {
        let panel = controller.present(oscillatorFixture, session: session, workspace: workspace, in: window)
        panel.alphaValue = 0
        return panel
    }
    let panel = present()
    guard let host = panel.contentViewController?.view else { throw TestFailure("Missing RTL panel") }
    try expect(panel.parent === window && panel.sheetParent == nil && window.attachedSheet == nil)
    try expect(present() === panel)
    host.layoutSubtreeIfNeeded()
    func find(_ title: String, in node: NSObject) -> NSObject? {
        for key in ["accessibilityLabel", "accessibilityTitle", "accessibilityValue", "accessibilityDescription", "accessibilityIdentifier"] {
            if node.responds(to: NSSelectorFromString(key)), node.value(forKey: key) as? String == title {
                return node
            }
        }
        guard node.responds(to: NSSelectorFromString("accessibilityChildren")),
              let children = node.value(forKey: "accessibilityChildren") as? [NSObject] else { return nil }
        for child in children {
            if let match = find(title, in: child) { return match }
        }
        return nil
    }
    try await waitForWorkspace("Missing receiver listener") { find("Start Listening", in: host) != nil }
    try expect(find("Send", in: host) == nil)
    try expect(!controller.isRunning && controller.status.isEmpty)
    try expectEqual(session.configuration.centerFrequency, center)
    try expect(host.fittingSize.width <= 600 && host.fittingSize.height <= 720)
    try await waitForWorkspace("Panel clipped listener") { host.bounds.height >= host.fittingSize.height - 1 }
    let coordinator = RTLOscillatorCoordinator(clock: symbolClock(paced: true))
    func begin(_ at: Int = #line) async throws {
        controller.start(try RTLOscillatorPlan(message: "OK"), device: oscillatorFixture, session: session,
                         workspace: workspace) { _, plan, progress in
            try await coordinator.run(serial: "test-oscillator", plan: plan, progress: progress) {
                OscillatorSheetDriver()
            }
        }
        do { try await waitForWorkspace("No RTL activity") { controller.progress != nil } }
        catch { throw TestFailure("Missing activity at \(at) on \(panel.title) · \(controller.status) · \(session.selectedDeviceID ?? "nil") · \(session.isActive)") }
    }
    func verifyStop(_ panel: NSPanel) async throws {
        await controller.waitForCompletion()
        try expect(!controller.isRunning && controller.status.contains("Stopped") &&
                   controller.status.contains("Standby accepted · Device closed"), controller.status)
        try expect(panel.parent == nil && !panel.isVisible)
    }
    try await begin()
    workspace.addSession()
    guard let peer = workspace.activeSession, peer !== session else { throw TestFailure("Missing peer pane") }
    try expect(panel.isVisible && controller.isRunning)
    workspace.start(session)
    try expect(session.errorMessage?.contains("Stop the RTL oscillator") == true && controller.isRunning)
    await workspace.removeSession(peer.id)
    try expect(panel.isVisible && controller.isRunning)
    panel.performClose(nil)
    try await verifyStop(panel)
    let second = present()
    try expect(second !== panel)
    try await begin()
    let state = ConsoleViewState()
    state.showTransmitter(session, in: workspace)
    try await verifyStop(second)
    guard let tx = state.transmitters[session.id] else { throw TestFailure("Missing transmitter") }
    let view = NSHostingView(rootView: DuplexPane(session: session, workspace: workspace, controller: tx) {}.environment(\.accessibilityEnabled, true))
    view.frame = window.contentLayoutRect
    window.contentView = view
    view.layoutSubtreeIfNeeded()
    try await waitForWorkspace("Missing RTL transmitter controls") { find("Send", in: view) != nil }
    let press = NSSelectorFromString("accessibilityPerformPress")
    controller.runner = { _, plan, progress in
        try await coordinator.run(serial: "fixture", plan: plan, progress: progress) { OscillatorSheetDriver() }
    }
    guard let send = find("Send", in: view), send.responds(to: press) else { throw TestFailure("Missing send action") }
    _ = send.perform(press)
    try await waitForWorkspace("Missing stop during transmission") {
        controller.progress != nil && find("Stop", in: view) != nil
    }
    guard let stop = find("Stop", in: view), stop.responds(to: press) else { throw TestFailure("Missing stop action") }
    _ = stop.perform(press)
    await controller.waitForCompletion()
    try expect(controller.status.contains("Stopped") && !tx.canStop && tx.canTransmit, controller.status)
    await state.showReceiver(session)
    window.contentView = nil
    let replacement = DeviceDescriptor(
        id: "rtlsdr:next", name: "RTL test 2", transport: .rtlSDR, serialNumber: "next",
        frequencyRange: oscillatorFixture.frequencyRange, sampleRates: oscillatorFixture.sampleRates
    )
    workspace.applyDeviceDiscovery([oscillatorFixture, replacement])
    let third = present()
    try await begin()
    try expect(workspace.selectDevice(replacement.id, for: session))
    try await verifyStop(third)
    try expect(workspace.selectDevice(oscillatorFixture.id, for: session))
    let fourth = present()
    try await begin()
    window.close()
    try await verifyStop(fourth)
    await workspace.shutdownAll()
}

@MainActor
private func oscillatorSources() throws {
    let form = RTLOscillatorForm()
    form.seconds = 1 / 32
    form.source = .carrier
    try expectEqual(try form.makePlan().positionsHz, [325e6])
    form.source = .alternate
    let pair = try form.makePlan().positionsHz
    try expectEqual(pair, [324_998_800, 325_001_200])
    form.source = .sweep
    let sweep = try form.makePlan()
    try expectEqual(sweep.positionsHz.count, 8)
    try expectEqual(sweep.positionsHz, sweep.positionsHz.sorted())
    form.source = .binary
    form.message = "101"
    try expectEqual(try form.makePlan().positionsHz, [pair[1], pair[0], pair[1]])
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    try Data([0xa5, 0x00]).write(to: path)
    form.message = try RTLOscillatorForm.fileHex(path)
    form.format = .hex
    try expectEqual(form.message, "A5 00")
    try expectEqual(try form.makePlan().positionsHz.count, 16)
    try Data(repeating: 1, count: 513).write(to: path)
    try expect((try? RTLOscillatorForm.fileHex(path)) == nil)
    form.source = .morse
    form.message = "ET"
    try expectEqual(try form.makePlan().positionsHz, [pair[1], pair[0], pair[0], pair[0], pair[1], pair[1], pair[1]])
    form.source = .rtty
    let rtty = try form.makePlan()
    try expectEqual(rtty.positionsHz.count, 16 + 15 * 5)
    try expectNear(rtty.symbolSeconds, 0.5 / 45.45, tolerance: 1e-10)
    form.source = .packet
    form.callsign = "N0CALL"
    let frame = try form.makePlan()
    try expect(frame.positionsHz.count > 36 * 8)
    try expectEqual(Set(frame.positionsHz), Set(pair))
    form.shiftHz = "10"
    try expect((try? form.makePlan()) == nil)
    for payload in [ScriptPayload(mode: "once", source: "wfm"), ScriptPayload(mode: "once", gainDB: 1),
                    ScriptPayload(durationSeconds: 0.001, source: "carrier"),
                    ScriptPayload(mode: "once", source: "carrier", text: "RX")] {
        try expect((try? form.makePlan(payload)) == nil)
    }
}

@MainActor
private func oscillatorTransmitter() async throws {
    let workspace = ReceiverWorkspace(discoverDevices: false)
    workspace.applyDeviceDiscovery([oscillatorFixture])
    guard let session = workspace.activeSession, let ctl = session.oscillator as? RTLOscillatorController else {
        throw TestFailure("Missing RTL pack")
    }
    let coordinator = RTLOscillatorCoordinator(clock: symbolClock(paced: true))
    ctl.runner = { _, plan, progress in
        try await coordinator.run(serial: "fixture", plan: plan, progress: progress) { OscillatorSheetDriver() }
    }
    let state = ConsoleViewState()
    state.showTransmitter(session, in: workspace)
    guard let tx = state.transmitters[session.id] else { throw TestFailure("Missing TX") }
    try expectEqual(tx.radios, [oscillatorFixture])
    try expect(!oscillatorFixture.supportsTransmit && tx.canTransmit && !tx.canStop && !ctl.isRunning)
    let command = ScriptCommand(op: .transmit, payload: ScriptPayload(centerFrequencyHz: 915e6, durationSeconds: 0.065, source: "carrier"))
    let wait = ScriptCommand(op: .wait, payload: ScriptPayload(durationSeconds: 5))
    do {
        _ = try await session.applyScriptCommands([command, ScriptCommand(op: .transmit, payload: .init(mode: "once", source: "am"))])
        throw TestFailure("Accepted an unsupported waveform")
    } catch SDRError.invalidConfiguration { }
    try expect(ctl.status.isEmpty)
    let messages = try await session.applyScriptCommands([command])
    try expect(messages.first?.contains("915.000000 MHz") == true && ctl.status.contains("Completed"))
    let sequence = Task { try await session.applyScriptCommands([wait, command]) }
    try await waitForWorkspace("Script did not start waiting") { tx.canStop }
    tx.cancel()
    do { _ = try await sequence.value; throw TestFailure("Wait was not cancelled") }
    catch is CancellationError {}
    let continuous = ScriptCommand(op: .transmit, payload: ScriptPayload(mode: "continuous", source: "carrier"))
    let send = Task { try await session.applyScriptCommands([continuous]) }
    try await waitForWorkspace("Script did not start sending") { ctl.isRunning && ctl.progress != nil }
    send.cancel()
    do { _ = try await send.value; throw TestFailure("Send was not cancelled") }
    catch is CancellationError {}
    try expect(ctl.status.contains("Device closed") && !tx.canStop)
    ctl.form.source = .carrier
    tx.beginPushToTalk()
    try await waitForWorkspace("Hold did not start") { tx.isHoldingToTalk && ctl.progress != nil }
    tx.releasePushToTalk()
    await ctl.waitForCompletion()
    try expect(!tx.isHoldingToTalk && !tx.canStop)
    tx.sendOscillator()
    try await waitForWorkspace("Send did not start") { ctl.progress != nil }
    await state.showReceiver(session)
    try expect(!ctl.isRunning && ctl.status.contains("Stopped") && !tx.canTransmit)
    await workspace.shutdownAll()
}
