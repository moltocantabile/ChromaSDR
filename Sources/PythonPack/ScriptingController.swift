import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRScripting
import Foundation
import SwiftUI

@MainActor
package final class ScriptingController: ObservableObject, ScriptConsole {
    package struct Example: Identifiable {
        package let id: String
        package let title: String
        package let source: String
    }

    @Published package var source: String
    @Published package private(set) var stdout = ""
    @Published package private(set) var stderr = ""
    @Published package private(set) var result = ""
    @Published package private(set) var commandLog = ""
    @Published package private(set) var isRunning = false
    @Published package private(set) var isStopping = false
    @Published package private(set) var status = "Ready. Scripts run locally with full Python privileges."

    private var model: ReceiverSession
    private let engine = PythonScriptEngine()
    private var executionTask: Task<Void, Never>?
    private var runGeneration: UUID?

    package init(model: ReceiverSession) {
        self.model = model
        source = Self.examples[0].source
    }

    package func sheet(summary: String, close: @escaping () -> Void) -> AnyView {
        AnyView(ScriptingSheet(controller: self, contextSummary: summary, onClose: close))
    }

    package func bind(to model: ReceiverSession) {
        if self.model !== model { stop() }
        self.model = model
    }

    package static let examples = [
        Example(id: "inspect", title: "Inspect Receiver", source: """
        import chromasdr

        print("Devices:", ", ".join(chromasdr.devices))
        print("Center: %.6f MHz" % (chromasdr.center_frequency_hz / 1e6))
        print("Sample rate: %.6f MHz" % (chromasdr.sample_rate_hz / 1e6))
        if chromasdr.spectrum:
            peak = max(range(len(chromasdr.spectrum)), key=chromasdr.spectrum.__getitem__)
            chromasdr.result({"peak_bin": peak, "peak_dbfs": chromasdr.spectrum[peak]})
        else:
            chromasdr.result("Start the receiver to collect spectrum data.")
        """),
        Example(id: "tune", title: "Tune and Set Rate", source: """
        import chromasdr

        chromasdr.submit({
            "op": "tune",
            "payload": {"center_frequency_hz": 100_100_000},
        })
        chromasdr.submit({
            "op": "set_sample_rate",
            "payload": {"sample_rate_hz": 1_024_000},
        })
        chromasdr.result("Requested 100.100 MHz at 1.024 MS/s.")
        """),
        Example(id: "capture", title: "Timed I/Q Capture", source: """
        import chromasdr

        chromasdr.submit({
            "op": "capture",
            "payload": {"duration_seconds": 0.5},
        })
        chromasdr.result("Requested a 0.5 second capture.")
        """),
    ] + transmitExamples

    package func run() {
        guard !isRunning else { return }
        let generation = UUID()
        runGeneration = generation
        isRunning = true
        stdout = ""
        stderr = ""
        result = "Waiting for Python…"
        commandLog = ""
        status = "Running trusted local Python…"
        let source = source
        let target = model
        let tx = target.scriptTransmitter
        let context = ScriptContext(
            devices: target.devices.map(\.name),
            centerFrequencyHz: tx?.scriptCenterHz ?? target.configuration.centerFrequency,
            sampleRateHz: tx?.scriptRateHz ?? target.configuration.sampleRate,
            spectrumBins: target.spectrum?.binsDBFS ?? [],
            captureDirectoryPath: target.captureDirectoryURL.path
        )
        executionTask = Task { [weak self] in
            guard let self else { return }
            defer { self.finish(generation, tx: tx) }
            let output: ScriptExecutionResult
            do {
                output = try await engine.execute(source, context: context)
            } catch {
                guard !Task.isCancelled else { return }
                self.stderr = String(describing: error)
                self.result = ""
                self.status = "Python failed."
                return
            }
            guard self.runGeneration == generation, !Task.isCancelled else { return }
            self.stdout = output.stdout
            self.stderr = output.stderr
            self.result = output.resultDescription ?? "No result value."
            do {
                guard tx === target.scriptTransmitter else {
                    self.status = "The selected transmitter changed. Commands cancelled."
                    return
                }
                let messages = try await target.applyScriptCommands(output.commands) { [weak self] message in
                    guard let self, self.runGeneration == generation, !self.isStopping else { return }
                    self.status = message
                }
                guard self.runGeneration == generation, !Task.isCancelled else { return }
                self.commandLog = messages.isEmpty ? "No radio commands." : messages.joined(separator: "\n")
                self.status = "Completed."
            } catch {
                guard !Task.isCancelled else { return }
                if error is CancellationError {
                    self.commandLog = "Radio sequence interrupted. Check the active pane and receiver settings."
                    self.status = "Radio sequence interrupted."
                } else {
                    self.commandLog = "Command failed: \(error.localizedDescription)"
                    self.status = "Python completed. A radio command failed."
                }
            }
        }
    }

    package func stop() {
        guard isRunning, !isStopping else { return }
        isStopping = true
        status = "Stopping…"
        executionTask?.cancel()
    }

    private func finish(_ generation: UUID, tx: DuplexController?) {
        guard runGeneration == generation else { return }
        if isStopping {
            result = ""
            if let report = tx?.txOffReport, !report.txOffVerified {
                status = "TX shutdown unverified."
                commandLog = report.summary
            } else {
                status = "Stopped."
            }
            isStopping = false
        }
        isRunning = false
        executionTask = nil
        runGeneration = nil
    }
}

extension ScriptingController {
    static let transmitExamples = [
        Example(id: "tx-sequence", title: "Transmit a Sequence", source: """
        import chromasdr

        # Run from Transmitter. Use its frequency, source and gain.
        # Commands execute in order once the script finishes.
        for seconds in (0.1, 0.2):
            if seconds > 0.1:
                chromasdr.submit({"op": "wait", "payload": {"duration_seconds": 0.5}})
            chromasdr.submit({"op": "transmit", "payload": {"duration_seconds": seconds}})
        """),
        Example(id: "tx-message", title: "Send Morse Once", source: """
        import chromasdr

        # Run from Transmitter. The selected radio sends this text once.
        chromasdr.submit({"op": "transmit", "payload": {
            "source": "cw", "mode": "once", "text": "TEST",
            "center_frequency_hz": chromasdr.center_frequency_hz,
        }})
        """)
    ]
}
