import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import ChromaSDRHardware
import Foundation

public func controlHardwareTests() -> [TestCase] {
    guard let selection = ProcessInfo.processInfo.environment["CHROMASDR_CONTROL_HARDWARE"] else { return [] }
    switch selection.lowercased() {
    case "rtlsdr": return [hardwareTest(.rtlSDR)]
    case "pluto": return [hardwareTest(.pluto)]
    case "both":
        return [
            hardwareTest(.rtlSDR),
            hardwareTest(.pluto),
            TestCase(name: "control API hardware tracks two live panes independently") {
                try await withControlWorkspace(hardware: HardwareManager()) { workspace, first in
                    let cli = try await startAPI(workspace)
                    let rtl = try await startRadio(.rtlSDR, in: workspace, session: first, cli: cli)
                    workspace.addSession()
                    guard let second = workspace.activeSession, second !== first else {
                        throw TestFailure("Missing second pane")
                    }
                    var pluto = try await startRadio(.pluto, in: workspace, session: second, cli: cli)
                    let before = try await liveSamples(cli, .pluto, matching: pluto, pane: 2)
                    workspace.activate(first)
                    let rtlSamples = try await liveSamples(cli, .rtlSDR, matching: rtl)
                    workspace.activate(second)
                    // This target fits both tuners, so an unintended linked tune would move pane one.
                    pluto.centerFrequency = 915_000_000
                    _ = try await cli.run("tune", String(pluto.centerFrequency))
                    _ = try await liveSamples(cli, .pluto, matching: pluto, pane: 2, after: before.sampleCount)
                    workspace.activate(first)
                    let unchanged = try await liveSamples(cli, .rtlSDR, matching: rtl, after: rtlSamples.sampleCount)
                    try expectEqual(unchanged.loHz, rtlSamples.loHz)
                }
            }
        ]
    default:
        return [TestCase(name: "control API hardware selection") {
            throw TestFailure("Set CHROMASDR_CONTROL_HARDWARE to rtlsdr, pluto or both")
        }]
    }
}

private func hardwareTest(_ transport: DeviceTransport) -> TestCase {
    TestCase(name: "control API hardware CLI tunes live \(transport.rawValue) and keeps VFO tuning independent") {
        try await withControlWorkspace(hardware: HardwareManager()) { workspace, session in
            let cli = try await startAPI(workspace)
            var expected = try await startRadio(transport, in: workspace, session: session, cli: cli)
            let initial = try await liveSamples(cli, transport, matching: expected)

            expected.centerFrequency += 1_000_000
            _ = try await cli.run("tune", String(expected.centerFrequency))
            let tuned = try await liveSamples(cli, transport, matching: expected, after: initial.sampleCount)

            expected.sampleRate = transport == .rtlSDR ? 1_024_000 : 3_072_000
            _ = try await cli.run("rate", String(expected.sampleRate))
            let changedRate = try await liveSamples(cli, transport, matching: expected, after: tuned.sampleCount)

            _ = try await cli.run("vfo-tune", String(expected.centerFrequency + 50_000))
            let vfo = try await liveSamples(cli, transport, matching: expected, after: changedRate.sampleCount,
                                            vfoOffsetHz: 50_000)
            try expectEqual(vfo.loHz, changedRate.loHz, "VFO-only tuning changed the LO")

            try await cli.expectError("validation_failed", "rate", "123")
            let rejected = try await liveSamples(cli, transport, matching: expected, after: vfo.sampleCount,
                                                 vfoOffsetHz: 50_000)
            try expectEqual(rejected.loHz, vfo.loHz, "Rejected command changed the LO")

            session.stop()
            let stopped = try await cli.run("status")
            try expectEqual(stopped.isReceiving, false)
            try expect(stopped.readback == nil && stopped.spectrum == nil, "Stale measurements after stop")
        }
    }
}

@MainActor
private func startRadio(_ transport: DeviceTransport, in workspace: ReceiverWorkspace,
                        session: ReceiverSession, cli: ControlEndpoint) async throws -> ReceiverConfiguration {
    let matches = workspace.devices.filter { $0.transport == transport }
    guard matches.count == 1, let device = matches.first else {
        throw TestFailure("Expected one \(transport.rawValue) receiver, found \(matches.count)")
    }
    try expect(workspace.selectDevice(device.id, for: session), "Could not select \(transport.rawValue)")
    let expected = ReceiverConfiguration(centerFrequency: transport == .rtlSDR ? 100_000_000 : 2_400_000_000,
                                         sampleRate: transport == .rtlSDR ? 2_048_000 : 2_097_152,
                                         correctionPPM: session.configuration.correctionPPM)
    _ = try await cli.run("tune", String(expected.centerFrequency))
    _ = try await cli.run("rate", String(expected.sampleRate))
    workspace.start(session)
    try await waitForWorkspace("No \(transport.rawValue) spectrum") {
        session.spectrum != nil || session.errorMessage != nil
    }
    try expect(session.errorMessage == nil, "Could not start \(transport.rawValue). Check the device and driver.")
    return expected
}

// Require the stream to advance between two matching status polls after the command.
private func liveSamples(_ cli: ControlEndpoint, _ transport: DeviceTransport, matching expected: ReceiverConfiguration,
                         pane: Int = 1, after count: Int = 0, vfoOffsetHz: Double = 0) async throws
    -> (sampleCount: Int, loHz: Double) {
    let deadline = ContinuousClock.now + .seconds(5)
    var firstCount: Int?
    repeat {
        let state = try await cli.run("status")
        try expectEqual(state.paneNumber, pane)
        try expectEqual(state.deviceTransport, transport.rawValue)
        try expectEqual(state.isReceiving, true)
        try expectEqual(state.centerFrequencyHz, expected.centerFrequency)
        try expectEqual(state.sampleRateHz, expected.sampleRate)
        let selected = state.vfoSlices.first { $0.id == state.selectedVFOID }
        try expectEqual(selected?.centerFrequencyHz, expected.centerFrequency + vfoOffsetHz)
        guard let lo = state.readback?.frequencyHz, let rate = state.readback?.sampleRateHz else {
            throw TestFailure("Missing \(transport.rawValue) LO or sample-rate readback")
        }
        // On Rev.B Pluto, ±10 ppm probes showed up to 2 Hz LO rounding and 1 Hz rate rounding.
        try expectNear(lo, expected.hardwareFrequencyHz, tolerance: transport.loToleranceHz, "Programmed LO")
        try expectNear(rate, expected.sampleRate, tolerance: transport.sampleRateToleranceHz, "Applied rate")
        if let spectrum = state.spectrum {
            try expectEqual(spectrum.centerFrequencyHz, expected.centerFrequency)
            try expectEqual(spectrum.sampleRateHz, expected.sampleRate)
            try expect(abs(spectrum.peakFrequencyHz - expected.centerFrequency) <= expected.sampleRate / 2)
            try expect(spectrum.peakDBFS.isFinite)
            if firstCount == nil { firstCount = spectrum.sampleCount }
            if let firstCount, spectrum.sampleCount > max(count, firstCount) {
                print("\(transport.rawValue) pane \(pane) LO \(lo) Hz rate \(rate) Hz "
                      + "peak \(spectrum.peakFrequencyHz) Hz \(spectrum.peakDBFS) dBFS "
                      + "samples \(firstCount) → \(spectrum.sampleCount)")
                return (spectrum.sampleCount, lo)
            }
        }
        try await Task.sleep(for: .milliseconds(25))
    } while ContinuousClock.now < deadline
    throw TestFailure("No fresh \(transport.rawValue) spectrum after \(max(count, firstCount ?? 0)) samples")
}
