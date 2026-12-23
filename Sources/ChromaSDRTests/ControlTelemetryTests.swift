import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures

private func simulatorSpectrum(
    _ cli: ControlEndpoint, centerHz: Double, rateHz: Double, after sampleCount: Int = 0
) async throws -> ControlAPISpectrum {
    let deadline = ContinuousClock.now + .seconds(5)
    repeat {
        let status = try await cli.run("status")
        try expectEqual(status.isReceiving, true)
        try expectEqual(status.readback?.frequencyHz, centerHz.rounded())
        try expectEqual(status.readback?.sampleRateHz, rateHz)
        if let spectrum = status.spectrum {
            try expectEqual(spectrum.centerFrequencyHz, centerHz)
            try expectEqual(spectrum.sampleRateHz, rateHz)
            if spectrum.sampleCount > sampleCount { return spectrum }
        }
        try await Task.sleep(for: .milliseconds(20))
    } while ContinuousClock.now < deadline
    throw TestFailure("No new simulator spectrum in the control response")
}

public func controlTelemetryTests() -> [TestCase] {
    [
        TestCase(name: "control API telemetry distinguishes the LO from the dial and follows live retunes") {
            try await withControlWorkspace { workspace, session in
                let cli = try await startAPI(workspace)
                let idle = try await cli.run("rate", "240000")
                try expectEqual(idle.deviceTransport, DeviceTransport.simulator.rawValue)
                try expect(idle.readback == nil && idle.spectrum == nil)
                workspace.start(session)
                try await waitForWorkspace("No simulator spectrum") { session.spectrum != nil }
                let initial = try await simulatorSpectrum(cli, centerHz: 100_000_000, rateHz: 240_000)
                // The simulator's strongest tone is 18.3% of the sample rate below center.
                try expectNear(initial.peakFrequencyHz, 100_000_000 - 0.183 * 240_000, tolerance: 240)
                try expect(initial.peakDBFS.isFinite && initial.peakDBFS < 0)

                let tuned = try await cli.run("tune", "101000000.25")
                try expectEqual(tuned.centerFrequencyHz, 101_000_000.25)
                try expectEqual(tuned.readback?.frequencyHz, 101_000_000)
                if let spectrum = tuned.spectrum { try expectEqual(spectrum.centerFrequencyHz, tuned.centerFrequencyHz) }
                let rate = try await cli.run("rate", "1024000")
                try expectEqual(rate.readback?.sampleRateHz, 1_024_000)
                if let spectrum = rate.spectrum { try expectEqual(spectrum.sampleRateHz, rate.sampleRateHz) }
                let moved = try await simulatorSpectrum(
                    cli, centerHz: tuned.centerFrequencyHz, rateHz: rate.sampleRateHz, after: initial.sampleCount
                )
                let vfo = try await cli.run("vfo-tune", "101050000")
                try expectEqual(vfo.readback, rate.readback)
                try expectEqual(vfo.spectrum?.centerFrequencyHz, tuned.centerFrequencyHz)
                try expectEqual(vfo.vfoSlices.first?.centerFrequencyHz, 101_050_000)
                _ = try await cli.run("tune", "100000000")
                _ = try await cli.run("rate", "240000")
                _ = try await simulatorSpectrum(cli, centerHz: 100_000_000, rateHz: 240_000, after: moved.sampleCount)
            }
        },
        TestCase(name: "control API telemetry recovers readback after a trimmed LO exceeds the device limit") {
            try await withControlWorkspace { workspace, session in
                let cli = try await startAPI(workspace)
                session.configuration.correctionPPM = 10
                workspace.start(session)
                try await waitForWorkspace("No simulator spectrum") { session.spectrum != nil }
                let before = try await cli.run("status")
                try expectEqual(before.readback?.frequencyHz, 100_001_000)
                // The dial accepts 6 GHz, but the corrected LO would exceed the simulator's range.
                try await cli.expectError("validation_failed", "tune", "6000000000")
                let previous = session.spectrum
                try await waitForWorkspace("No spectrum after rejected tune") { session.spectrum != previous }
                let after = try await cli.run("status")
                try expectEqual(after.isReceiving, true)
                try expectEqual(after.centerFrequencyHz, before.centerFrequencyHz)
                try expectEqual(after.readback, before.readback)
                try expectEqual(after.spectrum?.centerFrequencyHz, before.centerFrequencyHz)
                let recovered = try await cli.run("tune", "101000000")
                try expectEqual(recovered.readback?.frequencyHz, 101_001_010)
            }
        },
        TestCase(name: "control API telemetry clears on stop and scan and returns after restart") {
            try await withControlWorkspace { workspace, session in
                let adapter = ReceiverControlAPIAdapter(workspace: workspace)
                adapter.setAcceptsCommands(true)
                _ = try await adapter.perform(.rate(sampleRateHz: 240_000))
                for scanning in [false, true] {
                    workspace.start(session)
                    try await waitForWorkspace("No spectrum after starting") { session.spectrum != nil }
                    let live = try await adapter.currentState()
                    try expect(live.readback != nil && live.spectrum != nil)
                    if scanning { session.startScan() } else { session.stop() }
                    let idle = try await adapter.currentState()
                    try expectEqual(idle.isReceiving, false)
                    try expect(idle.readback == nil && idle.spectrum == nil)
                }
            }
        },
        TestCase(name: "control API telemetry rejects a pane change during a live command") {
            try await withControlWorkspace { workspace, first in
                let adapter = ReceiverControlAPIAdapter(workspace: workspace)
                adapter.setAcceptsCommands(true)
                _ = try await adapter.perform(.rate(sampleRateHz: 240_000))
                workspace.start(first)
                try await waitForWorkspace("No first-pane spectrum") { first.spectrum != nil }
                let tuning = Task { @MainActor in try await adapter.perform(.tune(frequencyHz: 102_000_000)) }
                try await waitForWorkspace("Retune did not begin") { first.isApplyingConfiguration }
                workspace.addSession()
                do {
                    _ = try await tuning.value
                    throw TestFailure("A pane switch returned the previous receiver's status")
                } catch let error as ControlAPIRequestError {
                    try expectEqual(error.statusCode, 409)
                    try expectEqual(error.code, "receiver_busy")
                }
                let second = try await adapter.currentState()
                try expectEqual(second.paneNumber, 2)
                try expect(second.readback == nil && second.spectrum == nil)
                workspace.activate(first)
                let previous = first.spectrum
                try await waitForWorkspace("Original pane did not retune") {
                    first.spectrum != previous && first.spectrum?.centerFrequency == 102_000_000
                }
                let restored = try await adapter.currentState()
                try expectEqual(restored.readback?.frequencyHz, 102_000_000)
                try expectEqual(restored.spectrum?.centerFrequencyHz, 102_000_000)
            }
        }
    ]
}
