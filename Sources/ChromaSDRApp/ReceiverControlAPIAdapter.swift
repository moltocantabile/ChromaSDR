import AppKit
import ChromaSDRCore
import ChromaSDRFeatures
import Foundation
import SwiftUI

@MainActor
package final class ReceiverControlAPIAdapter: ControlAPIHandling {
    private weak var workspace: ReceiverWorkspace?
    private var pending: Task<ControlAPIState, Error>?
    private var acceptsCommands = false

    package init(workspace: ReceiverWorkspace) {
        self.workspace = workspace
    }

    package func setAcceptsCommands(_ accepts: Bool) {
        acceptsCommands = accepts
    }

    func waitForPendingCommands() async {
        _ = await pending?.result
    }

    package func currentState() async throws -> ControlAPIState {
        try await enqueue {
            let (_, session) = try self.activeReceiver()
            return try self.state(for: session)
        }
    }

    package func perform(_ command: ControlAPICommand) async throws -> ControlAPIState {
        try await enqueue {
            let (workspace, session) = try self.activeReceiver()
            let deviceID = session.selectedDeviceID
            await session.waitForConfigurationIdle()
            try Task.checkCancellation()
            guard try self.activeReceiver().session === session, session.selectedDeviceID == deviceID,
                  session.phase != .connecting, !session.isApplyingScriptCommands else {
                throw ControlAPIRequestError(statusCode: 409, code: "receiver_busy",
                                             message: "Receiver changed or is busy. Check status and try again.")
            }

            // UI changes can finish a WAV while we wait. Recheck before toggling recording.
            let before = try self.state(for: session)
            try command.validate(against: before, capacity: session.vfoCapacity)
            switch command {
            case .startRecording, .stopRecording:
                guard session.phase == .receiving else {
                    throw ControlAPIRequestError(statusCode: 409, code: "receiver_not_running",
                                                 message: "Start the receiver before recording audio.")
                }
                guard !session.audioRecordingBusy else {
                    throw ControlAPIRequestError(statusCode: 409, code: "recording_busy",
                                                 message: "Wait for the current recording operation to finish.")
                }
            default:
                if session.isScanning { session.stopScan() }
            }

            let previousDSPError = session.dspErrorMessage
            session.errorMessage = nil
            let applied: () -> Bool
            switch command {
            case .tune(let frequencyHz):
                workspace.tune(session, to: frequencyHz)
                applied = { session.vfoSet?.receiverCenterFrequencyHz == frequencyHz }
            case .tuneVFO(let frequencyHz):
                workspace.tuneVFO(session, to: frequencyHz)
                applied = { session.selectedVFOSlice?.id == before.selectedVFOID &&
                            session.selectedVFOSlice?.centerFrequencyHz == frequencyHz }
            case .mode(let mode):
                workspace.setVFOMode(mode, in: session)
                applied = { session.selectedVFOSlice?.mode == mode }
            case .rate(let sampleRateHz):
                session.configuration.sampleRate = sampleRateHz
                session.updateConfiguration()
                applied = { session.vfoSet?.sampleRateHz == sampleRateHz }
            case .squelch(let dBFS):
                workspace.setVFOSquelch(dBFS, in: session)
                applied = { session.selectedVFOSlice?.squelchDBFS == dBFS }
            case .selectVFO(let id):
                workspace.selectVFOSlice(id: id, in: session)
                applied = { session.selectedVFOSlice?.id == id }
            case .startRecording, .stopRecording:
                guard session.isConfigurationApplied else {
                    throw SDRError.invalidConfiguration("Wait for receiver settings to apply before recording.")
                }
                await session.toggleAudioRecording()
                applied = { session.isRecordingAudio == (command == .startRecording) }
            }

            await session.waitForConfigurationIdle()
            try Task.checkCancellation()
            guard try self.activeReceiver().session === session, session.selectedDeviceID == deviceID else {
                throw ControlAPIRequestError(
                    statusCode: 409, code: "receiver_busy",
                    message: "The active receiver changed. The command may have applied to the original receiver. Check status before retrying."
                )
            }
            if let error = session.errorMessage { throw SDRError.invalidConfiguration(error) }
            if let error = session.dspErrorMessage, error != previousDSPError {
                throw SDRError.invalidConfiguration(error)
            }
            guard session.isConfigurationApplied, applied() else {
                throw SDRError.invalidConfiguration("The receiver could not apply the requested change.")
            }
            return try self.state(for: session)
        }
    }

    // A timed-out request must not take its turn later and change the receiver.
    private func enqueue(_ operation: @escaping @MainActor () async throws -> ControlAPIState) async throws -> ControlAPIState {
        try Task.checkCancellation()
        let previous = pending
        let task = Task { @MainActor in
            _ = await previous?.result
            try Task.checkCancellation()
            return try await operation()
        }
        pending = task
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func activeReceiver() throws -> (workspace: ReceiverWorkspace, session: ReceiverSession) {
        guard acceptsCommands else {
            throw ControlAPIRequestError(statusCode: 503, code: "control_api_disabled",
                                         message: "The local control API is disabled.")
        }
        guard let workspace, let session = workspace.activeSession,
              !workspace.closingSessionIDs.contains(session.id), session.selectedDevice?.supportsReceive != false else {
            throw ControlAPIRequestError(statusCode: 503, code: "no_active_receiver",
                                         message: "No active receiver is available.")
        }
        return (workspace, session)
    }

    private func state(for session: ReceiverSession) throws -> ControlAPIState {
        guard let device = session.selectedDevice else { throw SDRError.deviceNotFound }
        // During UI debounce and scans, configuration can temporarily describe a different grid.
        let set = session.vfoSet
        let telemetry = session.controlTelemetry
        let range = session.activeRFInput?.frequencyRangeHz ?? device.tuningLimitsHz
        return ControlAPIState(
            centerFrequencyHz: set?.receiverCenterFrequencyHz ?? session.configuration.centerFrequency,
            sampleRateHz: set?.sampleRateHz ?? session.configuration.sampleRate,
            demodulationMode: set?.selectedSlice?.mode ?? session.configuration.demodulationMode,
            squelchDBFS: set?.selectedSlice?.squelchDBFS ?? session.configuration.squelchDBFS,
            frequencyRangeHz: ControlAPIFrequencyRange(minimumHz: range.lowerBound, maximumHz: range.upperBound),
            supportedSampleRatesHz: device.sampleRates,
            vfoSlices: set?.slices.map(ControlAPIVFOState.init) ?? [],
            selectedVFOID: set?.selectedSliceID,
            isRecordingAudio: session.isRecordingAudio,
            paneNumber: workspace?.paneNumber(for: session.id),
            isReceiving: session.phase == .receiving,
            deviceTransport: device.transport.rawValue,
            readback: telemetry.readback,
            spectrum: telemetry.spectrum,
            tuningLimitsHz: ControlAPIFrequencyRange(minimumHz: device.tuningLimitsHz.lowerBound,
                                                     maximumHz: device.tuningLimitsHz.upperBound)
        )
    }
}
