import ChromaSDRFixtures
import AppKit
import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRHardware
import ChromaSDRFeatures
import ChromaSDRScripting
import SwiftUI

// Deliberately lacks a pluto: URI. Tests use only in-memory settings and synthesized samples.
private let labDevice = DeviceDescriptor(id: "lab-fixture", name: "Test Pluto", transport: .pluto, serialNumber: "fake-serial",
                                         frequencyRange: 325_000_000...3_800_000_000,
                                         sampleRates: [2_097_152, 3_072_000, 30_720_000])

private struct PairedRadioFixtures: DeviceRepository {
    func discover() async throws -> [DeviceDescriptor] { [.simulator, labDevice] }
    func open(_ descriptor: DeviceDescriptor) async throws -> any SDRDevice {
        if descriptor == .simulator { return SimulatedSDR() }
        guard descriptor == labDevice else { throw TestFailure("Unexpected device") }
        return PlutoDevice(descriptor: descriptor, handle: makeGatedPlutoRX())
    }
}

private func labForm() -> DuplexLabForm {
    var form = DuplexLabForm(centerFrequencyHz: 1_500_000_000, sampleRateHz: 2_097_152)
    form.mode = .burst
    return form
}

private func makePlan(_ form: DuplexLabForm) throws -> DuplexLabPlan {
    try form.plan(device: labDevice, sessionID: UUID())
}

private func requireRejection(_ form: DuplexLabForm) throws {
    do {
        _ = try makePlan(form)
        throw TestFailure("Unsafe parameters accepted: \(form)")
    } catch is DuplexError {}
}

// Recover frequency from the actual 12-bit I/Q handed to Pluto, independently of the preview FFT.
private func carrierHz(_ samples: [Int16], loHz: Double, rateHz: Double) throws -> Double {
    let count = samples.count / 2
    guard count > 1 else { throw TestFailure("Missing carrier samples") }
    var phase = 0.0
    for index in 1..<count {
        let a = Double(samples[2 * index - 2])
        let b = Double(samples[2 * index - 1])
        let c = Double(samples[2 * index])
        let d = Double(samples[2 * index + 1])
        phase += atan2(a * d - b * c, a * c + b * d)
    }
    return loHz + phase * rateHz / (2 * .pi * Double(count - 1))
}

private func carrierTuningTests() -> [TestCase] {
    [
        TestCase(name: "duplex lab carrier auto tuning preserves 325 MHz, fractional Hz and upper band edge") {
            for (text, hz, lo) in [("325", 325_000_000.0, 325_100_000.0), ("325.0000001", 325_000_000.1, 325_100_000),
                                   ("433.92", 433_920_000, 433_820_000), ("3800", 3_800_000_000, 3_799_900_000)] {
                var form = DuplexLabForm(centerFrequencyHz: 325_000_000, sampleRateHz: 2_097_152)
                if text != "325" { form.txMHz = text }
                let plan = try makePlan(form)
                try expectEqual(plan.configuration.loHz, lo)
                try expectEqual(plan.monitorTargetHz, plan.targetHz)
                try expectEqual(plan.rxHz, lo)
                if text == "325.0000001" { try expect(plan.summary.contains("325.000000100 MHz")) }
                let source = try plan.makeSource()
                let iq = try source.read(32_768) + source.read(65_536)
                try expectNear(carrierHz(iq, loHz: lo, rateHz: form.sampleRateHz), hz, tolerance: 0.03)
                let preview = try plan.preview()
                try expectNear(preview.hannPeakFrequencyHz(atBin: preview.peakIndex), hz, tolerance: 1)
            }
        },
        TestCase(name: "duplex lab automatic carrier stays within the selected output band on generic TX devices") {
            let target = 434_000_000.0
            var form = DuplexLabForm(centerFrequencyHz: target, sampleRateHz: 2_000_000)
            form.rxMHz = "unused"
            form.gainDB = "0"
            for (band, expected) in [(target...target + 300_000, target + 100_000),
                                     (target - 20_000...target + 10_000, target - 20_000),
                                     (target...target, target)] {
                var output = RFPath(id: "B", name: "B", frequencyRangeHz: 423_000_000...435_000_000)
                output.bandsHz = [423_000_000...430_000_000, band]
                var radio = DeviceDescriptor(id: "tx", name: "Test", transport: .soapy, tuningLimitsHz: 1...1e9,
                                             input: RFPath(id: "none", name: "TX only"), output: output, sampleRates: [])
                radio.receiveChannelCount = 0
                radio.transmit = TransmitCapabilities(channel: 0, channelCount: 1, sampleRates: [2_000_000], antennas: ["B"],
                                                      gainRangeDB: 0...20, gainStepDB: 1, bandwidthsHz: [],
                                                      format: "CF32", fullScale: 1)
                let plan = try form.plan(device: radio, sessionID: UUID())
                try expectEqual(plan.configuration.loHz, expected)
                try expectEqual(plan.targetHz, target)
                try expect(plan.monitorTargetHz == nil && plan.tuningWarnings.isEmpty)
            }
        },
        TestCase(name: "duplex lab narrow bandwidth, signed shifts and preset transitions preserve channel center") {
            var form = labForm()
            form.bandwidthMHz = "0.1"
            try expectEqual(try makePlan(form).signal.offsetHz, 25_000)
            form.iqShiftKHz = "50"
            try requireRejection(form)
            form.bandwidthMHz = "1.0"
            for shift in [-100_000.0, 0, 100_000] {
                form.iqShiftKHz = String(shift / 1_000)
                let plan = try makePlan(form)
                try expectEqual(plan.signal.offsetHz, shift)
                try expectEqual(plan.targetHz, 1_500_000_000)
                let iq = try plan.makeBurst().samples
                try expectNear(carrierHz(iq, loHz: plan.configuration.loHz, rateHz: form.sampleRateHz),
                               1_500_000_000, tolerance: 0.03)
            }
            form.txMHz = "325"
            try requireRejection(form)
            form.fillPreset(tone: true)
            try expectEqual(form.txMHz, "1500.1")
            form.txMHz = "325"
            try expectEqual(try makePlan(form).targetHz, 325_000_000)
            form.kind = .wfm
            do {
                _ = try makePlan(form)
                throw TestFailure("Accepted sidebands below the radio range")
            } catch DuplexError.invalidConfiguration(let message) {
                try expect(message.contains("325.076000"))
            }
            form.txMHz = "325.076"
            try expectEqual(try makePlan(form).targetHz, 325_076_000)
            form.fillPreset(tone: false)
            form.iqShiftKHz = "-100"
            form.iqURL = URL(fileURLWithPath: "/tmp/capture.c16")
            for kind in [TXSignalKind.silence, .iqFile] {
                form.kind = kind
                let plan = try makePlan(form)
                try expectEqual(plan.configuration.loHz, 2_400_000_000)
                try expectEqual(plan.signal.offsetHz, 0)
            }
        },
        TestCase(name: "duplex lab continuous carrier compensates accepted LO and sample clock readback") {
            let form = DuplexLabForm(centerFrequencyHz: 325_000_000, sampleRateHz: 2_097_152)
            let plan = try makePlan(form)
            let backend = FakePlutoBackend(plan.configuration)
            backend.rateOffsetHz = -1
            backend.loOffsetHz = 2
            let applied = try backend.configure(plan.configuration)
            let samples = try plan.makeSource(readback: applied).read(131_072)
            try expectNear(carrierHz(samples, loHz: applied.loHz, rateHz: applied.sampleRateHz), 325_000_000, tolerance: 0.02)
        },
        TestCase(name: "duplex lab burst compensates a two Hz LO error and shuts down if correction exceeds bandwidth") {
            for rejected in [false, true] {
                try await withControlWorkspace { workspace, session in
                    let (lab, backend) = try simulatedLab(workspace, session)
                    lab.form = labForm()
                    lab.form.txMHz = "433.92"
                    if rejected { lab.form.iqShiftKHz = "499.999" }
                    backend.loOffsetHz = -2
                    backend.rateOffsetHz = 1
                    await lab.transmit()
                    try expect(lab.txOffReport?.txOffVerified == true && backend.recordedKillCount == 1)
                    if rejected {
                        try expect(lab.error?.contains("bandwidth") == true && backend.bursts.isEmpty)
                    } else {
                        guard let burst = backend.bursts.first else { throw TestFailure(lab.error ?? "Missing carrier burst") }
                        let applied = backend.readbackValue
                        try expectEqual(applied.loHz, 433_819_998)
                        try expectNear(carrierHz(burst.samples, loHz: applied.loHz, rateHz: applied.sampleRateHz),
                                       433_920_000, tolerance: 0.02)
                    }
                }
            }
        }
    ]
}

@MainActor
private func simulatedLab(_ workspace: ReceiverWorkspace, _ session: ReceiverSession) throws -> (DuplexController, FakePlutoBackend) {
    session.updateAvailableDevices([labDevice])
    let lab = DuplexController(session: session, workspace: workspace)
    lab.form.mode = .burst
    lab.form.fillPreset(tone: false)
    let backend = FakePlutoBackend(try makePlan(lab.form).configuration)
    session.duplexDeviceFactory = { descriptor, policy in
        guard descriptor == labDevice, policy == .antenna else { throw TestFailure("Wrong setup passed to device") }
        let rx = PlutoDevice(descriptor: descriptor, handle: makeGatedPlutoRX())
        return try DuplexRadio(backend: backend, descriptor: descriptor, uri: descriptor.id,
                                     receiver: rx, policy: policy)
    }
    return (lab, backend)
}

@MainActor
private func pauseDuringOpen(_ lab: DuplexController, session: ReceiverSession) async throws
    -> (Task<Void, Never>, AsyncStream<Void>.Continuation) {
    let factory = session.duplexDeviceFactory
    let gate = AsyncStream<Void>.makeStream()
    let opening = DispatchSemaphore(value: 0)
    session.duplexDeviceFactory = { device, policy in
        opening.signal()
        for await _ in gate.stream { break }
        return try await factory(device, policy)
    }
    let task = Task { await lab.transmit() }
    try await waitForWorkspace("Transmitter never opened") { opening.wait(timeout: .now()) == .success }
    return (task, gate.continuation)
}

private final class LabMicrophone: TXMicrophoneCapture {
    let audio: TXLiveAudio
    let stopped = DispatchSemaphore(value: 0)

    init() throws {
        audio = try TXLiveAudio(sampleRateHz: 48_000)
        audio.write([Float](repeating: 0.25, count: 9_600))
    }

    func stop() { stopped.signal() }
}

public func duplexLabTests() -> [TestCase] {
    var cases = [
        TestCase(name: "transmitter pane is reachable without a radio and accepts only compatible devices") {
            try await withControlWorkspace { workspace, session in
                let state = ConsoleViewState()
                let rtl = DeviceDescriptor(id: "test-rtl", name: "RTL", transport: .rtlSDR,
                                           frequencyRange: 24_000_000...1_766_000_000, sampleRates: [2_048_000])
                workspace.applyDeviceDiscovery([])
                try expect(state.transmitters.isEmpty)
                state.showTransmitter(session, in: workspace)
                guard let transmitter = state.transmitters[session.id] else { throw TestFailure("Missing transmitter pane") }
                try expect(transmitter.radios.isEmpty && !transmitter.canTransmit)
                try expect(transmitter.selectionGuidance?.contains("Connect a supported transmitter") == true)
                workspace.applyDeviceDiscovery([rtl, labDevice])
                try expectEqual(transmitter.radios, [labDevice])
                transmitter.selectRadio(labDevice.id)
                transmitter.selectRadio(rtl.id)
                try expectEqual(session.selectedDevice, labDevice)
                try expect(transmitter.selectionGuidance == nil)
                transmitter.form.path = .antenna
                transmitter.form.fillPreset(tone: true)
                try expect(transmitter.canTransmit && !transmitter.canStop)
                await state.refreshDevices(in: workspace)
                try expect(!transmitter.canTransmit)
                await state.showReceiver(session)
                try expect(state.transmitters.isEmpty)
            }
        },
        TestCase(name: "transmitter switches in place and restores a tuned receiver after rapid reselection") {
            try await withControlWorkspace { workspace, session in
                let state = ConsoleViewState()
                workspace.applyDeviceDiscovery([.simulator, labDevice])
                workspace.linkedTuning = true
                let api = try await startAPI(workspace)
                session.configuration.sampleRate = 1_024_000
                session.tune(to: 97_150_000)
                session.setSelectedVFOMode(.wfm)
                _ = try await api.run("vfo-tune", "97400000")
                workspace.start(session)
                try await waitForWorkspace("Missing receiver data") { session.spectrum != nil || session.errorMessage != nil }
                if let error = session.errorMessage { throw TestFailure(error) }
                let original = session.configuration
                let slices = session.vfoSet
                try expectEqual(slices?.selectedSlice?.centerFrequencyHz, 97_400_000)
                for _ in 0..<3 {
                    state.showTransmitter(session, in: workspace)
                    guard let transmitter = state.transmitters[session.id] else { throw TestFailure("Missing transmitter") }
                    state.showTransmitter(session, in: workspace)
                    try expect(state.transmitters[session.id] === transmitter)
                    try expect(workspace.activeSession === session)
                    try expectEqual(session.selectedDevice, labDevice)
                    try expectEqual(FrequencyParser.parse(transmitter.form.txMHz), labDevice.tuningLimitsHz.lowerBound)
                    try expectEqual(session.configuration.centerFrequency, original.centerFrequency)
                    try expect(!workspace.linkedTuning && transmitter.canTransmit && !transmitter.canStop)
                    await state.showReceiver(session)
                    try expect(!transmitter.canTransmit && state.transmitters.isEmpty)
                    try expect(workspace.activeSession === session)
                    try expectEqual(session.selectedDevice, .simulator)
                    try expectEqual(session.configuration, original)
                    try expectEqual(session.vfoSet, slices)
                }
                workspace.addSession()
                guard let second = workspace.activeSession, second !== session else {
                    throw TestFailure("Switching created an extra pane")
                }
                try expectEqual(second.selectedDevice, labDevice)
            }
        },
        TestCase(name: "transmitter leaves a recording running until Stop Receiver") {
            try await withControlWorkspace { workspace, session in
                let state = ConsoleViewState()
                workspace.applyDeviceDiscovery([.simulator, labDevice])
                let api = try await startAPI(workspace)
                workspace.start(session)
                try await waitForWorkspace("Missing receiver data") { session.spectrum != nil }
                try expectEqual(try await api.run("record-start").isRecordingAudio, true)
                state.showTransmitter(session, in: workspace)
                guard let transmitter = state.transmitters[session.id] else { throw TestFailure("Missing transmitter") }
                try expect(transmitter.selectionGuidance?.contains("recording") == true && !transmitter.canTransmit)
                try expectEqual(session.selectedDevice, .simulator)
                try expectEqual(try await api.run("status").isRecordingAudio, true)
                transmitter.stopReceiver()
                try expectEqual(session.selectedDevice, labDevice)
                try expect(transmitter.canTransmit && !transmitter.canStop)
                await state.showReceiver(session)
                try await waitForWorkspace("WAV did not finalize") { session.lastAudioURL != nil }
                try expectEqual(session.selectedDevice, .simulator)
            }
        },
        TestCase(name: "transmitter shares one receiver with a third pane and resumes both receivers on TX close") {
            try await withControlWorkspace(hardware: PairedRadioFixtures()) { workspace, first in
                try expect(workspace.selectDevice(DeviceDescriptor.simulator.id, for: first))
                workspace.start(first)
                workspace.addSession()
                guard let second = workspace.activeSession, second !== first else { throw TestFailure("Missing RX") }
                let (_, backend) = try simulatedLab(workspace, second)
                workspace.tune(second, to: 325_250_000)
                workspace.start(second)
                try await waitForWorkspace("Receiver startup failed") {
                    first.spectrum != nil && SessionSnapshot(second).stateTitle == "Receiving"
                }
                let initial = second.configuration
                let state = ConsoleViewState()
                state.addTransmitter(for: second, in: workspace)
                guard let third = workspace.activeSession, let tx = state.transmitters[third.id], third !== second else {
                    throw TestFailure("Missing shared TX")
                }
                try expect(third.selectedDevice == nil && tx.canTransmit)
                try expectEqual(SessionSnapshot(second).stateTitle, "Receiving")
                try expectEqual(tx.radios, [labDevice])
                try expect(backend.recordedCalls.isEmpty)
                tx.form.txMHz = "325"
                tx.form.rxMHz = "700"
                tx.form.sampleRateHz = 3_072_000
                let task = Task { await tx.transmit() }
                defer { task.cancel() }
                try await waitForWorkspace("No shared stream") { (tx.progress?.sampleCount ?? 0) > 32_768 }
                try expectEqual(second.configuration, initial)
                try expectEqual(SessionSnapshot(second).stateTitle, "Receiving")
                try expectEqual(backend.readbackValue.sampleRateHz, initial.sampleRate)
                try expectEqual(backend.readbackValue.loHz, 325_100_000)
                let prior = first.spectrum
                try await waitForWorkspace("Independent receiver stopped") { first.spectrum != prior }
                state.showTransmitter(second, in: workspace)
                try expect(workspace.activeSession === third && state.transmitters.count == 1)
                await state.closePane(third, in: workspace)
                await task.value
                try expect(tx.txOffReport?.txOffVerified == true && backend.recordedKillCount == 1)
                try await waitForWorkspace("Pluto RX did not resume") { SessionSnapshot(second).stateTitle == "Receiving" }
                try expectEqual(second.configuration, initial)
                try expectEqual(workspace.layout, .columns)
                try expectEqual(backend.recordedCalls.filter { $0.hasPrefix("open:") }.count, 1)
                try expect(state.transmitters.isEmpty)
            }
        },
        TestCase(name: "scripted TX companion sends consecutive bursts and restores the paired receiver") {
            try await withControlWorkspace(hardware: PairedRadioFixtures()) { workspace, receiver in
                let (_, backend) = try simulatedLab(workspace, receiver)
                workspace.tune(receiver, to: 325_250_000)
                workspace.start(receiver)
                try await waitForWorkspace("Receiver startup failed") { SessionSnapshot(receiver).stateTitle == "Receiving" }
                let initial = receiver.configuration
                let state = ConsoleViewState()
                state.addTransmitter(for: receiver, in: workspace)
                guard let pane = workspace.activeSession, let tx = state.transmitters[pane.id] else {
                    throw TestFailure("Missing paired transmitter")
                }
                tx.form.txMHz = "325"
                let signal = ScriptCommand(op: .transmit, payload: ScriptPayload(durationSeconds: 0.025))
                let log = try await pane.applyScriptCommands([signal, signal])
                try expectEqual(log.count, 2)
                try expectEqual(backend.bursts.count, 2)
                try expectEqual(backend.recordedKillCount, 2)
                try await waitForWorkspace("Receiver failed to resume") { SessionSnapshot(receiver).stateTitle == "Receiving" }
                try expectEqual(receiver.configuration, initial)
            }
        },
        TestCase(name: "transmitter companion restores RX after open or preflight failure but never after unverified shutdown") {
            for failure in ["open", "preflight", "shutdown"] {
                try await withControlWorkspace(hardware: PairedRadioFixtures()) { workspace, receiver in
                    let (_, backend) = try simulatedLab(workspace, receiver)
                    workspace.start(receiver)
                    try await waitForWorkspace("No listening receiver") { SessionSnapshot(receiver).stateTitle == "Receiving" }
                    let initial = receiver.configuration
                    let state = ConsoleViewState()
                    state.addTransmitter(for: receiver, in: workspace)
                    guard let tx = state.transmitters.values.first else { throw TestFailure("Missing paired transmitter") }
                    switch failure {
                    case "open": receiver.duplexDeviceFactory = { _, _ in throw SDRError.io("Injected open failure") }
                    case "preflight": backend.failPreflight = true
                    default: backend.failConfigure = true; backend.killFailure = true
                    }
                    await tx.transmit()
                    try expect(tx.error != nil && !backend.recordedCalls.contains("start"))
                    if failure == "shutdown" {
                        try expect(tx.txOffReport?.txOffVerified == false && !tx.canTransmit)
                        try expectEqual(SessionSnapshot(receiver).stateTitle, "Stopped")
                    } else {
                        try expect(tx.txOffReport == nil)
                        try await waitForWorkspace("RX not restored after " + failure) {
                            SessionSnapshot(receiver).stateTitle == "Receiving"
                        }
                        try expectEqual(receiver.configuration, initial)
                    }
                }
            }
        },
        TestCase(name: "transmitter companion drains a delayed radio open before restoring RX on cancel") {
            try await withControlWorkspace(hardware: PairedRadioFixtures()) { workspace, receiver in
                let (_, backend) = try simulatedLab(workspace, receiver)
                workspace.start(receiver)
                try await waitForWorkspace("No listening receiver") { SessionSnapshot(receiver).stateTitle == "Receiving" }
                let state = ConsoleViewState()
                state.addTransmitter(for: receiver, in: workspace)
                guard let pane = workspace.activeSession, let tx = state.transmitters[pane.id] else {
                    throw TestFailure("Missing paired transmitter")
                }
                let gate = AsyncStream<Void>.makeStream()
                defer { gate.continuation.finish() }
                // A native open may take time to return after its Swift task has been cancelled.
                let delayed = Task { for await _ in gate.stream { break } }
                let factory = receiver.duplexDeviceFactory
                let opening = DispatchSemaphore(value: 0)
                receiver.duplexDeviceFactory = { descriptor, policy in
                    opening.signal()
                    await delayed.value
                    return try await factory(descriptor, policy)
                }
                let task = Task { await tx.transmit() }
                try await waitForWorkspace("No pending radio open") { opening.wait(timeout: .now()) == .success }
                let close = Task { await state.closePane(pane, in: workspace) }
                try await waitForWorkspace("Close did not cancel transmission") { !tx.canStop }
                try await Task.sleep(for: .milliseconds(50))
                try expect(state.transmitters[pane.id] === tx)
                try expectEqual(SessionSnapshot(receiver).stateTitle, "Stopped")
                gate.continuation.finish()
                await close.value
                await task.value
                try expect(state.transmitters.isEmpty && !backend.recordedCalls.contains("start"))
                try await waitForWorkspace("RX not restored after cancelled open") {
                    SessionSnapshot(receiver).stateTitle == "Receiving"
                }
            }
        },
        TestCase(name: "transmitter in an empty third pane pairs with the assigned Pluto and stops when its receiver closes") {
            try await withControlWorkspace { workspace, first in
                let rtl = DeviceDescriptor(id: "rtl-fixture", name: "RTL", transport: .rtlSDR,
                                           frequencyRange: 24_000_000...1_766_000_000, sampleRates: [2_048_000])
                workspace.applyDeviceDiscovery([rtl, labDevice])
                try expectEqual(first.selectedDevice, rtl)
                workspace.addSession()
                guard let receiver = workspace.activeSession, receiver !== first else { throw TestFailure("Missing RX") }
                let (_, backend) = try simulatedLab(workspace, receiver)
                workspace.addSession()
                guard let third = workspace.activeSession, third.selectedDevice == nil else { throw TestFailure("Missing empty pane") }
                let state = ConsoleViewState()
                state.showTransmitter(third, in: workspace)
                guard let tx = state.transmitters[third.id] else { throw TestFailure("Missing TX") }
                try expect(tx.canTransmit && backend.recordedCalls.isEmpty)
                let extra = DeviceDescriptor(id: "extra-rtl", name: "More RTL", transport: .rtlSDR,
                                             frequencyRange: rtl.frequencyRange, sampleRates: rtl.sampleRates)
                workspace.applyDeviceDiscovery([rtl, labDevice, extra])
                try expect(third.selectedDevice == nil)
                try expect(!workspace.selectDevice(extra.id, for: third))
                workspace.addSession()
                try expectEqual(workspace.activeSession?.selectedDevice, extra)
                let task = Task { await tx.transmit() }
                defer { task.cancel() }
                try await waitForWorkspace("No paired stream") { backend.recordedCalls.contains("start") }
                await state.closePane(receiver, in: workspace)
                await task.value
                try expect(tx.txOffReport?.txOffVerified == true && backend.recordedKillCount == 1)
                try expect(!tx.canTransmit && state.transmitters.isEmpty)
                try expectEqual(SessionSnapshot(receiver).stateTitle, "Stopped")
                try expectEqual(first.selectedDevice, rtl)
                try expectEqual(workspace.layout, .columns)
            }
        },
        TestCase(name: "transmitter cannot take a radio assigned to another pane") {
            try await withControlWorkspace { workspace, session in
                let state = ConsoleViewState()
                workspace.applyDeviceDiscovery([.simulator, labDevice])
                workspace.addSession()
                guard let second = workspace.activeSession, second !== session else { throw TestFailure("Missing pane") }
                state.showTransmitter(second, in: workspace)
                try expectEqual(second.selectedDevice, labDevice)
                let original = second.configuration
                workspace.start(session)
                state.showTransmitter(session, in: workspace)
                try expect(workspace.activeSession === session)
                try expect(state.transmitters[session.id]?.radios.isEmpty == true)
                try expect(state.transmitters[session.id]?.selectionGuidance?.contains("pane 2") == true)
                try expectEqual(second.configuration, original)
                try expectEqual(second.selectedDevice, labDevice)
                try expectEqual(session.selectedDevice, .simulator)
                await state.showReceiver(session)
                try await waitForWorkspace("Reception was interrupted") { session.spectrum != nil }
                await state.closePane(second, in: workspace)
                try expect(state.transmitters.isEmpty && workspace.activeSession === session)
            }
        },
        TestCase(name: "transmitter leaves a newly assigned receiver and the user's focus alone") {
            try await withControlWorkspace { workspace, session in
                let rtl = DeviceDescriptor(id: "local-rtl", name: "RTL", transport: .rtlSDR,
                                           frequencyRange: 24_000_000...1_766_000_000, sampleRates: [2_048_000],
                                           gainRange: 0...49.6)
                workspace.applyDeviceDiscovery([rtl, labDevice])
                let state = ConsoleViewState()
                try expectEqual(session.selectedDevice, rtl)
                session.configuration.gainDB = 49.6
                state.showTransmitter(session, in: workspace)
                try expectEqual(session.configuration.gainDB, nil)
                await state.showReceiver(session)
                try expectEqual(session.configuration.gainDB, 49.6)
                state.showTransmitter(session, in: workspace)
                try expectEqual(session.selectedDevice, labDevice)
                workspace.addSession()
                guard let second = workspace.activeSession, second !== session else { throw TestFailure("Missing pane") }
                try expectEqual(second.selectedDevice, rtl)
                await state.showReceiver(session)
                try expect(state.transmitters.isEmpty && workspace.activeSession === second)
                try expectEqual(second.selectedDevice, rtl)
                try expectEqual(session.selectedDevice, labDevice)
                try expect(session.errorMessage?.contains("pane 2") == true)
            }
        },
        TestCase(name: "transmitter restores the scan base and keeps both VFOs when unavailable") {
            try await withControlWorkspace { workspace, session in
                let state = ConsoleViewState()
                workspace.applyDeviceDiscovery([.simulator, labDevice])
                let original = session.configuration
                session.startScan()
                state.showTransmitter(session, in: workspace)
                try expectEqual(session.selectedDevice, labDevice)
                await state.showReceiver(session)
                try expectEqual(session.configuration, original)
                workspace.addVFOSlice(to: session)
                let slices = session.vfoSet
                try expectEqual(slices?.slices.count, 2)
                state.showTransmitter(session, in: workspace)
                try expect(state.transmitters[session.id]?.selectionGuidance?.contains("VFO") == true)
                await state.showReceiver(session)
                try expectEqual(session.selectedDevice, .simulator)
                try expectEqual(session.vfoSet, slices)
            }
        },
        TestCase(name: "transmitter action focuses its pane and mode exit stops the burst") {
            for fail in [false, true] {
                try await withControlWorkspace { workspace, session in
                    let (fixture, backend) = try simulatedLab(workspace, session)
                    let state = ConsoleViewState()
                    state.showTransmitter(session, in: workspace)
                    guard let lab = state.transmitters[session.id] else { throw TestFailure("Missing transmitter") }
                    lab.form = fixture.form
                    workspace.addSession()
                    try expect(workspace.activeSession !== session)
                    backend.killFailure = fail
                    let task = Task { await lab.transmit() }
                    try await waitForWorkspace("No burst") { backend.recordedCalls.contains("start") }
                    try expect(workspace.activeSession === session, "Transmit must focus its pane without a tap")
                    if !fail { lab.cancel() }
                    await state.showReceiver(session)
                    await task.value
                    try expect(!lab.canStop)
                    try expectEqual(lab.txOffReport?.txOffVerified, !fail)
                    try expectEqual(state.transmitters.isEmpty, !fail)
                    try expectEqual(backend.recordedKillCount, 1)
                    if fail {
                        await state.showReceiver(session, acknowledgeFailure: true)
                        try expect(state.transmitters.isEmpty)
                    }
                }
            }
        },
        TestCase(name: "duplex lab preview preserves DC, measures settled Morse and compares only isolated carriers") {
            var form = labForm()
            form.iqShiftKHz = "0"
            form.rxMHz = "1500"
            let carrier = try makePlan(form)
            let dc = try carrier.preview()
            try expectNear(Double(dc.binsDBFS[2_048]), -20, tolerance: 0.2)
            try expect(carrier.monitorTargetHz == nil)
            form.txMHz = "1500.128"
            form.iqShiftKHz = "128"
            for kind in [TXSignalKind.twoTone, .cw, .rtty, .usb, .dsb, .wfm] {
                form.kind = kind
                let plan = try makePlan(form)
                try expect(plan.monitorTargetHz == nil)
                if kind == .cw {
                    let mark = try plan.preview()
                    try expectNear(Double(mark.binsDBFS.max() ?? -200), -20, tolerance: 0.2)
                }
            }
            form.kind = .tone
            let plan = try makePlan(form)
            try expectEqual(plan.monitorTargetHz, 1_500_128_000)
        },
        TestCase(name: "duplex lab drop targets accept only one local source of the selected type") {
            let audio = URL(fileURLWithPath: "/tmp/voice.WAV")
            let iq = URL(fileURLWithPath: "/tmp/capture.sigmf-meta")
            let image = URL(fileURLWithPath: "/tmp/still.png")
            try expect(TXFileKind.iq.accepts([audio]) && TXFileKind.audio.accepts([audio]))
            try expect(TXFileKind.iq.accepts([iq]) && !TXFileKind.audio.accepts([iq]))
            try expect(TXFileKind.image.accepts([image]) && !TXFileKind.iq.accepts([image]))
            try expect(!TXFileKind.audio.accepts([audio, audio]))
            try expect(!TXFileKind.iq.accepts([URL(fileURLWithPath: "/tmp/folder.iq", isDirectory: true)]))
            if let remote = URL(string: "https://example.com/capture.iq") {
                try expect(!TXFileKind.iq.accepts([remote]))
            }
        },
        TestCase(name: "duplex lab rate display rounds tenths and flags sustained slow feeds until recovery") {
            try expectEqual(TXStreamProgress.timer(3.996), "00:00:04.0")
            try expectEqual(TXStreamProgress.timer(3_599.97), "01:00:00.0")
            var feed = TXFeedRate()
            feed.observe(samples: 800_000, elapsedSeconds: 1, requestedHz: 1_000_000)
            feed.observe(samples: 900_000, elapsedSeconds: 1.1, requestedHz: 1_000_000)
            try expect(!feed.isSlow)
            feed.observe(samples: 1_650_000, elapsedSeconds: 2, requestedHz: 1_000_000)
            try expect(feed.isSlow)
            try expectEqual(feed.measuredHz, 850_000)
            feed.observe(samples: 2_650_000, elapsedSeconds: 3, requestedHz: 1_000_000)
            try expect(!feed.isSlow)
        },
        TestCase(name: "duplex lab push to talk cancels a queued press and stops an active microphone stream") {
            try await withControlWorkspace { workspace, session in
                let (lab, backend) = try simulatedLab(workspace, session)
                backend.blockPush = true
                let mic = try LabMicrophone()
                lab.openMicrophone = { mic }
                lab.form.kind = .nfm
                lab.beginPushToTalk()
                try expect(!lab.isHoldingToTalk)
                lab.form.audioInput = .microphone
                lab.beginPushToTalk()
                try expect(!lab.isHoldingToTalk)
                lab.form.mode = .continuous
                lab.beginPushToTalk()
                lab.releasePushToTalk()
                await Task.yield()
                try expect(backend.recordedCalls.isEmpty && lab.canTransmit && !lab.isHoldingToTalk)
                lab.beginPushToTalk()
                defer { lab.cancel() }
                try expect(lab.isHoldingToTalk && !lab.canTransmit)
                try await waitForWorkspace("Push to talk never started") { backend.recordedCalls.contains("start") }
                lab.releasePushToTalk()
                try await waitForWorkspace("Push to talk failed to stop") { lab.canTransmit }
                try expect(mic.stopped.wait(timeout: .now()) == .success)
                try expect(lab.txOffReport?.txOffVerified == true && lab.error == nil)
                try expectEqual(backend.recordedKillCount, 1)
            }
        },
        TestCase(name: "duplex lab release while waiting for microphone prevents a late transmission") {
            try await withControlWorkspace { workspace, session in
                let (lab, backend) = try simulatedLab(workspace, session)
                let mic = try LabMicrophone()
                let opening = DispatchSemaphore(value: 0)
                let gate = AsyncStream<Void>.makeStream()
                lab.openMicrophone = {
                    opening.signal()
                    for await _ in gate.stream { break }
                    return mic
                }
                lab.form.kind = .usb
                lab.form.mode = .continuous
                lab.form.audioInput = .microphone
                lab.beginPushToTalk()
                try await waitForWorkspace("The microphone did not open") { opening.wait(timeout: .now()) == .success }
                lab.releasePushToTalk()
                gate.continuation.finish()
                try await waitForWorkspace("Pending microphone was kept open") { mic.stopped.wait(timeout: .now()) == .success }
                try expect(backend.recordedCalls.isEmpty && !lab.isHoldingToTalk && lab.txOffReport == nil)
            }
        },
        TestCase(name: "duplex lab continuous starts from a low-gain antenna and previews without opening a radio") {
            try await withControlWorkspace { workspace, session in
                let (_, backend) = try simulatedLab(workspace, session)
                let lab = DuplexController(session: session, workspace: workspace)
                try expectEqual(lab.form.mode, .continuous)
                try expectEqual(lab.form.path, .antenna)
                try expectEqual(lab.form.externalAttenuationDB, "0")
                try expectEqual(lab.form.gainDB, "-89.75")
                try expectEqual(lab.form.kind, .tone)
                lab.form.fillPreset(tone: true)
                lab.form.durationMS = "invalid but hidden"
                lab.form.iqShiftKHz = "-100"
                let plan = try makePlan(lab.form)
                try expectEqual(plan.mode, .continuous)
                try expectEqual(plan.sampleCount, 32_768)
                try expectEqual(plan.configuration.loHz, 1_500_200_000)
                try expectEqual(plan.targetHz, 1_500_100_000)
                try expect(lab.canTransmit && lab.canPreview)
                await lab.preview()
                guard let slice = lab.previewSpectrum, let peak = slice.binsDBFS.indices.max(by: {
                    slice.binsDBFS[$0] < slice.binsDBFS[$1]
                }) else { throw TestFailure("Missing TX preview") }
                try expectNear(slice.hannPeakFrequencyHz(atBin: peak), 1_500_100_000, tolerance: 1)
                try expectNear(Double(slice.binsDBFS[peak]), -20, tolerance: 1)
                lab.form.kind = .wfm
                try expect(lab.previewSpectrum == nil)
                try expectEqual(try makePlan(lab.form).signal.deviationHz, 75_000)
                lab.form.kind = .nfm
                try expectEqual(try makePlan(lab.form).signal.deviationHz, 2_500)
                lab.form.audioInput = .microphone
                try expect(lab.canTransmit && !lab.canPreview)
                await lab.preview()
                lab.form.mode = .burst
                lab.form.durationMS = "100"
                try expect(!lab.canTransmit && !lab.canPreview)
                lab.form.audioInput = .file
                try expect(!lab.canTransmit && !lab.canPreview)
                lab.form.audioInput = .tone
                lab.form.kind = .am
                lab.form.depthPercent = "90"
                try expectEqual(try makePlan(lab.form).signal.depth, 0.9)
                let samples = try makePlan(lab.form).makeBurst().samples
                try expect(samples.contains(where: { $0 != 0 }))
                try expect(backend.recordedCalls.isEmpty && lab.txOffReport == nil)
            }
        },
        TestCase(name: "duplex lab continuous streams multiple blocks until Stop and restores the listening frequency") {
            try await withControlWorkspace { workspace, session in
                let (lab, backend) = try simulatedLab(workspace, session)
                lab.form.mode = .continuous
                lab.form.kind = .twoTone
                lab.form.spacingKHz = "50"
                session.tune(to: 1_500_000_000)
                let original = session.configuration
                let task = Task { await lab.transmit() }
                defer { task.cancel() }
                try await waitForWorkspace("Missing stream progress") { (lab.progress?.sampleCount ?? 0) > 32_768 }
                try expect(lab.canStop && !lab.canTransmit && !lab.canPreview)
                try expect((lab.progress?.elapsedSeconds ?? 0) > 0)
                try expect(lab.progress?.peakDBFS.isFinite == true)
                await lab.transmit()
                try expectEqual(backend.recordedCalls.filter { $0 == "configure" }.count, 1)
                lab.cancel()
                await task.value
                try await waitForWorkspace("Stop never completed") { lab.canTransmit }
                try expect(lab.txOffReport?.txOffVerified == true && lab.error == nil)
                try expectEqual(backend.recordedKillCount, 1)
                try expectEqual(session.configuration, original)
            }
        },
        TestCase(name: "duplex lab continuous I/Q stops at EOF and rejects missing recordings before RF") {
            try await withControlWorkspace { workspace, session in
                let (lab, backend) = try simulatedLab(workspace, session)
                lab.form.mode = .continuous
                lab.form.kind = .iqFile
                lab.form.loop = false
                try expect(!lab.canTransmit)
                let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".c16")
                lab.form.iqURL = file
                await lab.transmit()
                try expect(lab.error != nil && backend.recordedCalls.isEmpty && lab.txOffReport == nil)
                try Data(repeating: 0x40, count: 4 * 40_000).write(to: file)
                defer { try? FileManager.default.removeItem(at: file) }
                await lab.transmit()
                try expect(lab.error == nil, lab.error ?? "I/Q playback failed")
                try expectEqual(lab.txOffReport?.reason, DuplexKillReason.streamComplete.rawValue)
                try expectEqual(lab.progress?.sampleCount, 65_536)
                try expect(lab.txOffReport?.txOffVerified == true && !lab.canStop)
                try expectEqual(backend.recordedKillCount, 1)
                try expectEqual(backend.recordedCalls.filter { $0 == "drain" }.count, 1)
            }
        },
        TestCase(name: "duplex lab continuous quit, cancellation and mode switch interrupt a blocked stream") {
            for exit in ["quit", "cancel", "receiver", "edit"] {
                try await withControlWorkspace { workspace, session in
                    let (fixture, backend) = try simulatedLab(workspace, session)
                    let state = ConsoleViewState()
                    state.showTransmitter(session, in: workspace)
                    guard let lab = state.transmitters[session.id] else { throw TestFailure("Missing transmitter") }
                    lab.form = fixture.form
                    lab.form.mode = .continuous
                    backend.blockPush = true
                    let task = Task { await lab.transmit() }
                    defer { task.cancel() }
                    try await waitForWorkspace("Stream startup failed") { backend.recordedCalls.contains("start") }
                    switch exit {
                    case "quit": workspace.synchronousTXOff()
                    case "cancel": task.cancel()
                    case "receiver": await state.showReceiver(session)
                    default: lab.form.gainDB = "-60"
                    }
                    await task.value
                    try await waitForWorkspace("Missing off report after \\(exit)") { lab.txOffReport != nil }
                    try expect(!lab.canStop && lab.txOffReport?.txOffVerified == true)
                    try expectEqual(backend.recordedKillCount, 1)
                    if exit == "receiver" { try expect(state.transmitters.isEmpty) }
                }
            }
        },
        TestCase(name: "duplex lab stream write errors reach the pane with shutdown evidence") {
            try await withControlWorkspace { workspace, session in
                let (lab, backend) = try simulatedLab(workspace, session)
                lab.form.mode = .continuous
                backend.failPush = true
                await lab.transmit()
                try expect(lab.error?.contains("injected stream failure") == true, lab.error ?? "Missing stream error")
                try expect(lab.txOffReport?.txOffVerified == true && lab.canTransmit)
                try expectEqual(backend.recordedKillCount, 1)
            }
        },
        TestCase(name: "duplex lab USB re-enumeration keeps a unique serial and never starts a replacement") {
            try await withControlWorkspace { workspace, session in
                func usbDevice(_ uri: String, _ serial: String) -> DeviceDescriptor {
                    DeviceDescriptor(id: "pluto:\(uri)", name: "USB test fixture", transport: .pluto, serialNumber: serial,
                                     frequencyRange: labDevice.frequencyRange, sampleRates: labDevice.sampleRates)
                }
                let before = usbDevice("usb:1.3.5", "fixture")
                let after = usbDevice("usb:1.1.5", "fixture")
                let other = usbDevice("usb:1.3.5", "other")
                workspace.applyDeviceDiscovery([.simulator, before])
                try expect(workspace.selectDevice(before.id, for: session))
                session.configuration.centerFrequency = 1_500_000_000
                workspace.applyDeviceDiscovery([.simulator, after])
                try expectEqual(session.selectedDevice, after)
                try expectEqual(session.configuration.centerFrequency, 1_500_000_000)
                try expect(session.errorMessage?.contains(before.id) == true && session.errorMessage?.contains(after.id) == true)
                workspace.applyDeviceDiscovery([.simulator])
                try expect(session.selectedDevice == nil && session.errorMessage?.contains("Refresh Devices") == true)
                workspace.applyDeviceDiscovery([.simulator, other])
                try expect(session.selectedDevice == nil)
                workspace.applyDeviceDiscovery([.simulator, before, after])
                try expect(session.selectedDevice == nil, "Ambiguous serial must require manual selection")
                workspace.applyDeviceDiscovery([.simulator, before])
                try expectEqual(session.selectedDevice, before)
                workspace.applyDeviceDiscovery([.simulator, other])
                try expect(session.selectedDevice == nil, "A different radio reused the old address")
                try expect(workspace.selectDevice(DeviceDescriptor.simulator.id, for: session))
                try expect(session.errorMessage == nil)
                workspace.applyDeviceDiscovery([.simulator, before])
                try expectEqual(session.selectedDevice, .simulator)
            }
        },
        TestCase(name: "duplex lab USB discovery preserves a live transmitter and a double click sends once") {
            try await withControlWorkspace { workspace, session in
                let (lab, backend) = try simulatedLab(workspace, session)
                let task = Task { await lab.transmit() }
                try await waitForWorkspace("Missing transmission") { backend.recordedCalls.contains("start") }
                workspace.applyDeviceDiscovery([.simulator])
                try expectEqual(session.selectedDevice, labDevice)
                try expect(workspace.devices.contains(labDevice))
                try expect(lab.canStop && !lab.canTransmit)
                await lab.transmit()
                await task.value
                try expectEqual(backend.recordedCalls.filter { $0 == "start" }.count, 1)
                try expectEqual(backend.recordedKillCount, 1)
            }
        },
        TestCase(name: "duplex lab one explicit burst restores the original tuning and verifies shutdown") {
            try await withControlWorkspace { workspace, session in
                let (lab, backend) = try simulatedLab(workspace, session)
                session.configuration.sampleRate = 3_072_000
                session.tune(to: 1_500_000_000)
                session.setSelectedVFOMode(.usb)
                let configuration = session.configuration
                let slices = session.vfoSet
                try expect(lab.canTransmit && !lab.canStop && backend.recordedCalls.isEmpty)
                await lab.transmit()
                try expect(lab.txOffReport?.txOffVerified == true, lab.error ?? "Missing TX-off report")
                try expectEqual(lab.txOffReport?.reason, DuplexKillReason.burstComplete.rawValue)
                try expectEqual(session.configuration, configuration)
                try expectEqual(session.vfoSet, slices)
                try expect(lab.transmissionWarning == nil && lab.canTransmit && !lab.canStop)
                try expectEqual(backend.recordedCalls.filter { $0 == "start" }.count, 1)
                try expectEqual(backend.recordedKillCount, 1)
            }
        },
        TestCase(name: "duplex lab stopping during preparation prevents any burst") {
            try await withControlWorkspace { workspace, session in
                let (lab, backend) = try simulatedLab(workspace, session)
                let (task, gate) = try await pauseDuringOpen(lab, session: session)
                try expect(lab.canStop)
                lab.cancel()
                gate.finish()
                await task.value
                try await waitForWorkspace("Cancellation stalled") { lab.canTransmit }
                try expect(!backend.recordedCalls.contains("start") && !lab.canStop)
            }
        },
        TestCase(name: "duplex lab quit interrupts a delayed open and rejects queued bursts") {
            try await withControlWorkspace { workspace, session in
                let (lab, backend) = try simulatedLab(workspace, session)
                let (task, gate) = try await pauseDuringOpen(lab, session: session)
                workspace.synchronousTXOff()
                gate.finish()
                await task.value
                try expect(!backend.recordedCalls.contains("preflight") && !backend.recordedCalls.contains("start"))
                // A second task may finish generating samples while other windows are draining.
                await lab.transmit()
                try expectEqual(backend.recordedCalls.filter { $0.hasPrefix("open:") }.count, 1)
                try expect(!lab.canStop && !backend.recordedCalls.contains("start"))
            }
        },
        TestCase(name: "duplex lab shutdown preserves a newer tune") {
            try await withControlWorkspace { workspace, session in
                let (lab, backend) = try simulatedLab(workspace, session)
                let task = Task { await lab.transmit() }
                try await waitForWorkspace("No burst to stop") { backend.recordedCalls.contains("start") }
                lab.cancel()
                session.tune(to: 2_401_000_000)
                await task.value
                try await waitForWorkspace("No shutdown report after retune") { lab.txOffReport != nil }
                try expect(lab.txOffReport?.txOffVerified == true)
                try expectEqual(session.configuration.centerFrequency, 2_401_000_000)
                try expectEqual(session.vfoSet?.receiverCenterFrequencyHz, 2_401_000_000)
            }
        },
        TestCase(name: "duplex lab warns before interrupting a listening pane") {
            try await withControlWorkspace { workspace, session in
                let lab = DuplexController(session: session, workspace: workspace)
                try expect(lab.transmissionWarning == nil)
                workspace.start(session)
                try expect(lab.transmissionWarning?.contains("recordings") == true)
                session.stop()
                try expect(lab.transmissionWarning == nil)
            }
        },
        TestCase(name: "duplex lab stale settings stop a running burst") {
            try await withControlWorkspace { workspace, session in
                let (lab, backend) = try simulatedLab(workspace, session)
                let task = Task { await lab.transmit() }
                try await waitForWorkspace("No burst to interrupt") { backend.recordedCalls.contains("start") }
                lab.form.rxMHz = "2401"
                try expect(!lab.canStop && !lab.canTransmit)
                await task.value
                try await waitForWorkspace("No shutdown report after stale edit") { lab.txOffReport != nil }
                try expect(lab.txOffReport?.txOffVerified == true)
                try expectEqual(backend.recordedKillCount, 1)
            }
        },
        TestCase(name: "duplex lab simulated preflight refusal never claims hardware shutdown evidence") {
            try await withControlWorkspace { workspace, session in
                let (lab, backend) = try simulatedLab(workspace, session)
                backend.failPreflight = true
                await lab.transmit()
                try expect(!lab.canStop && lab.error != nil && !backend.recordedCalls.contains("start"))
                try expect(lab.txOffReport == nil)
                try expect(DuplexController(session: session, workspace: workspace).txOffReport == nil)
                try expectEqual(backend.recordedKillCount, 0)
            }
        },
        TestCase(name: "duplex lab simulated partial configure preserves a failed shutdown across reopen") {
            try await withControlWorkspace { workspace, session in
                let (lab, backend) = try simulatedLab(workspace, session)
                backend.failConfigure = true
                backend.killFailure = true
                await lab.transmit()
                try expect(lab.txOffReport?.txOffVerified == false && lab.error != nil)
                try expectEqual(session.configuration.centerFrequency, 2_400_000_000)
                let reopened = DuplexController(session: session, workspace: workspace)
                try expect(!reopened.canTransmit)
                try expect(reopened.txOffReport?.txOffVerified == false)
                try expect(!backend.recordedCalls.contains("start"))
                try expectEqual(backend.recordedKillCount, 1)
            }
        },
        TestCase(name: "duplex lab termination includes every live window") {
            try await withControlWorkspace { first, _ in
                try await withControlWorkspace { second, _ in
                    let windows = WorkspaceTerminationOwner.shared.workspaces
                    try expect(windows.contains { $0 === first }, "First window omitted from emergency TX-off")
                    try expect(windows.contains { $0 === second }, "New window omitted from emergency TX-off")
                }
                let kept = WorkspaceTerminationOwner.shared.workspaces
                try expect(kept.contains { $0 === first }, "Closing the newest window lost the first")
            }
        },
        TestCase(name: "duplex lab cable and antenna settings support finite zero IQ") {
            var form = labForm()
            form.kind = .silence
            form.path = .cable
            let plan = try makePlan(form)
            try expectEqual(plan.configuration.attenuationDB, -89.75)
            try expectEqual(plan.configuration.externalAttenuationDB, 30)
            try expectEqual(plan.configuration.waveform.durationSeconds, 0.1)
            let zero = try plan.makeBurst()
            try expect(zero.samples.allSatisfy { $0 == 0 })
            try expect(plan.targetHz == nil && plan.monitorTargetHz == nil)
            form.externalAttenuationDB = "0"
            try requireRejection(form)
            form.path = .antenna
            form.fillPreset(tone: false)
            let ota = try makePlan(form)
            try expectEqual(ota.configuration.loHz, 2_400_000_000)
            try expectEqual(ota.configuration.externalAttenuationDB, 0)
            try expect(ota.summary.contains("Zero I/Q"))
            form.rxMHz = "2440"
            form.txMHz = "2440"
            let edited = try makePlan(form)
            try expectEqual(edited.rxHz, 2_440_000_000)
            try expectEqual(edited.configuration.loHz, edited.rxHz)
            try expectEqual(edited.configuration.attenuationDB, -89.75)
            try expectEqual(edited.sampleCount, 209_715)
            try DuplexPolicy.antenna.validate(edited.configuration)
        },
        TestCase(name: "duplex lab setup changes reset level and external attenuation to the selected path") {
            var form = labForm()
            form.path = .antenna
            form.fillPreset(tone: true)
            try expectEqual(form.externalAttenuationDB, "0")
            form.externalAttenuationDB = "6.5"
            let plan = try makePlan(form)
            try expectEqual(plan.configuration.externalAttenuationDB, 6.5)
            form.path = .cable
            try expect(form.kind == .tone && form.gainDB == "-89.75" && form.externalAttenuationDB == "30")
            try DuplexPolicy.cable.validate(makePlan(form).configuration)
        },
        TestCase(name: "duplex lab refuses a different radio after discovery") {
            let plan = try makePlan(labForm())
            try plan.verifyIdentity(uri: labDevice.id, serialNumber: "fake-serial")
            for (uri, serial) in [("other", "fake-serial"), (labDevice.id, ""), (labDevice.id, "OTHER")] {
                do {
                    try plan.verifyIdentity(uri: uri, serialNumber: serial)
                    throw TestFailure("Unexpected Pluto accepted")
                } catch is SDRError {}
            }
        },
        TestCase(name: "duplex lab complex tone preserves positive offset, declared peak and exact antenna profile") {
            var form = labForm()
            form.path = .antenna
            form.fillPreset(tone: true)
            let plan = try makePlan(form)
            try expectEqual(plan.targetHz, 1_500_100_000)
            try expectEqual(plan.monitorTargetHz, plan.targetHz)
            try expectEqual(plan.configuration.attenuationDB, -30)
            try expectEqual(plan.configuration.bandwidthHz, 2_097_152)
            try expect(plan.summary.contains("1500.100000 MHz"))
            let burst = try plan.makeBurst()
            try expectEqual(burst.sampleCount, 524_288)
            try expectEqual(burst.configuration(plan.configuration), plan.configuration)
            try expectEqual(burst.samples[0], 204)
            try expectEqual(burst.samples[1], 0)
            try expect(burst.samples[3] > 0)
            try expectEqual(plan.configuration.loHz, 1_500_000_000)
            try expectNear(carrierHz(burst.samples, loHz: plan.configuration.loHz, rateHz: plan.configuration.sampleRate),
                           1_500_100_000, tolerance: 0.01)
            form.rxMHz = "2400"
            let remote = try makePlan(form)
            try expect(remote.monitorTargetHz == nil)
        },
        TestCase(name: "duplex lab rejects invalid limits and offsets before allocating samples") {
            var form = labForm()
            form.path = .antenna
            form.fillPreset(tone: true)
            let invalid: [(WritableKeyPath<DuplexLabForm, String>, String)] = [
                (\.durationMS, "250.01"), (\.durationMS, "nan"), (\.durationMS, "9.9"),
                (\.peakDBFS, "-19.5"), (\.peakDBFS, "-100"), (\.gainDB, "-29.75"),
                (\.gainDB, "-30.1"), (\.externalAttenuationDB, "-1"), (\.iqShiftKHz, "nan"),
                (\.iqShiftKHz, "-1048.576"), (\.iqShiftKHz, "1048.576"),
                (\.bandwidthMHz, "0"), (\.txMHz, "3800.000001"), (\.rxMHz, "1"), (\.txMHz, "inf")
            ]
            for (key, value) in invalid {
                var test = form
                test[keyPath: key] = value
                try requireRejection(test)
            }
            form.sampleRateHz = 30_720_000
            try requireRejection(form)
            form.sampleRateHz = .infinity
            try requireRejection(form)
        },
        TestCase(name: "duplex lab duration guidance fits both the rate and the setup") {
            var form = labForm()
            for (rate, cableMS, otaMS) in [(2_097_152.0, 500.0, 250.0), (3_072_000, 341.333, 250), (30_720_000, 34.133, 34.133)] {
                form.sampleRateHz = rate
                for (path, limit) in [(DuplexLabForm.Path.cable, cableMS), (.antenna, otaMS)] {
                    form.path = path
                    try expectEqual(form.maximumDurationMS, limit)
                    form.durationMS = String(limit)
                    let plan = try makePlan(form)
                    try expect(plan.sampleCount <= 1_048_576)
                    form.durationMS = String(limit + 0.001)
                    try requireRejection(form)
                }
            }
        },
        TestCase(name: "duplex lab estimates local RX change and excludes distant stronger interferers") {
            let monitor = try DuplexToneMonitor(targetHz: 1_500_100_000)
            func signal(level: Float) -> IQBuffer {
                var iq = [Float]()
                for index in 0..<2_048 {
                    let phase = Double(index) * .pi * 2 * 100_000 / 2_048_000
                    iq.append(level * Float(cos(phase)) + 0.75)
                    iq.append(level * Float(sin(phase)))
                }
                return IQBuffer(samples: iq, sampleRate: 2_048_000, centerFrequency: 1_500_000_000)
            }
            await monitor.observe(signal(level: 0.01))
            let before = await monitor.beginBurst()
            await monitor.observe(signal(level: 0.1))
            await monitor.observe(signal(level: 0.001))
            let during = await monitor.peak
            try expectEqual(before.frames, 1)
            try expectEqual(during.frames, 2)
            try expectNear(during.frequencyHz, 1_500_100_000, tolerance: 1_000)
            try expectNear(Double(during.dBFS), -20, tolerance: 0.1)
            try expectNear(Double(during.dBFS - before.dBFS), 20, tolerance: 0.1)
        },
        TestCase(name: "duplex lab invalid settings never open the transmitter") {
            try await withControlWorkspace { workspace, session in
                let (controller, backend) = try simulatedLab(workspace, session)
                try expect(controller.canTransmit)
                controller.form.durationMS = "251"
                try expect(!controller.canTransmit)
                await controller.transmit()
                try expect(backend.recordedCalls.isEmpty)
                controller.form.path = .cable
                try expect(controller.canTransmit && !controller.canStop)
                controller.form.externalAttenuationDB = "0"
                try expect(!controller.canTransmit)
            }
        }
    ]
    if ProcessInfo.processInfo.environment["CHROMASDR_UI_SMOKE"] == "1" {
        cases.append(TestCase(name: "duplex lab native push to talk releases on key up and key-window loss") {
            for loseFocus in [true, false] {
                try await withControlWorkspace { workspace, session in
                    _ = NSApplication.shared
                    let (lab, backend) = try simulatedLab(workspace, session)
                    let mic = try LabMicrophone()
                    lab.openMicrophone = { mic }
                    lab.form.kind = .am
                    lab.form.audioInput = .microphone
                    lab.form.mode = .continuous
                    backend.blockPush = true
                    let host = NSHostingView(rootView: DuplexPane(session: session, workspace: workspace, controller: lab) {})
                    let bounds = NSRect(x: 0, y: 0, width: 390, height: 480)
                    let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
                    window.contentView = host
                    host.frame = bounds
                    host.layoutSubtreeIfNeeded()
                    @MainActor func findButton(_ view: NSView) -> NSButton? {
                        if let button = view as? NSButton, button.title == "Hold to Talk" { return button }
                        return view.subviews.compactMap { findButton($0) }.first
                    }
                    guard let hold = findButton(host), hold.isEnabled else { throw TestFailure("Missing hold button") }
                    @MainActor func event(_ type: NSEvent.EventType) throws -> NSEvent {
                        guard let key = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                                                         windowNumber: window.windowNumber, context: nil, characters: " ",
                                                         charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)
                        else { throw TestFailure("Could not create Space event") }
                        return key
                    }
                    defer { lab.cancel() }
                    hold.keyDown(with: try event(.keyDown))
                    try await waitForWorkspace("Space did not start voice") { backend.recordedCalls.contains("start") }
                    if loseFocus { NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window) }
                    else { hold.keyUp(with: try event(.keyUp)) }
                    try await waitForWorkspace("Hold did not stop on release") { lab.canTransmit }
                    try expect(lab.txOffReport?.txOffVerified == true && lab.error == nil)
                    try expectEqual(backend.recordedKillCount, 1)
                }
            }
        })
        cases.append(TestCase(name: "duplex lab UI presents compact controls offscreen with TX off") {
            try await withControlWorkspace { workspace, session in
                _ = NSApplication.shared
                workspace.applyDeviceDiscovery([labDevice])
                let controller = DuplexController(session: session, workspace: workspace)
                let host = NSHostingView(rootView: DuplexPane(session: session, workspace: workspace, controller: controller) {})
                host.setFrameSize(NSSize(width: 910, height: 630))
                host.layoutSubtreeIfNeeded()
                try expect(host.frame.width <= 960 && host.frame.height <= 660)
                @MainActor func controls(in view: NSView) -> [NSControl] {
                    var result = view.subviews.flatMap { controls(in: $0) }
                    if let control = view as? NSControl { result.append(control) }
                    return result
                }
                let fields = controls(in: host).compactMap { $0 as? NSTextField }.filter(\.isEditable)
                try expect(fields.count >= 7, "Expected exact numeric controls, got \(fields.count)")
                try expect(fields.contains { $0.stringValue == "-89.75" })
                try expect(fields.contains { $0.stringValue == "0" })
            }
        })
    }
    return cases + carrierTuningTests()
}
