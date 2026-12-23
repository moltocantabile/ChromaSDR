import ChromaSDRCore
import ChromaSDRFeatures
import SwiftUI

package struct SatellitePrediction: Identifiable, Sendable {
    package let id = UUID()
    package let orbit: SatelliteOrbit
    package let site: GroundStation
    package let passes: [SatellitePass]
    package let start: Date

    @concurrent
    static func calculate(tle: String, station: GroundStation, at time: Date) async throws -> Self {
        let orbit = try SatelliteOrbit(tle: tle)
        return try Self(orbit: orbit, site: station, passes: orbit.passes(from: station, starting: time), start: time)
    }
}

@MainActor
package final class SatelliteTracker: ObservableObject {
    @Published package var tle = "" { didSet { invalidate() } }
    @Published package var latitude = "" { didSet { invalidate() } }
    @Published package var longitude = "" { didSet { invalidate() } }
    @Published package var meters = "0" { didSet { invalidate() } }
    @Published package var downlink = ""
    @Published package var passID: Date?
    @Published package var error: String?
    @Published package private(set) var prediction: SatellitePrediction?
    @Published package private(set) var predicting = false
    @Published package private(set) var tracking = false
    @Published package private(set) var look: SatelliteLook?
    @Published package private(set) var appliedHz = 0.0
    @Published package private(set) var status = ""
    private var calculation: Task<Void, Never>?
    private var task: Task<Void, Never>?

    private func invalidate() {
        calculation?.cancel()
        calculation = nil
        predicting = false
        prediction = nil
        look = nil
        error = nil
        status = ""
    }

    package func predict() {
        guard !tracking else { return }
        invalidate()
        func coordinate(_ field: String) -> Double? {
            Double(field.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
        }
        guard let lat = coordinate(latitude), let lon = coordinate(longitude), let height = coordinate(meters) else {
            error = "Enter latitude, longitude and antenna altitude in metres."
            return
        }
        predicting = true
        calculation = Task {
            do {
                let site = try GroundStation(latitude: lat, longitude: lon, altitudeMeters: height)
                let result = try await SatellitePrediction.calculate(tle: tle, station: site, at: .now)
                guard !Task.isCancelled else { return }
                prediction = result
                passID = result.passes.first?.id
                look = try result.orbit.look(from: site, at: .now)
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            predicting = false
        }
    }

    package func refreshWhileVisible() async {
        guard let prediction else { return }
        while !Task.isCancelled {
            if !tracking {
                look = try? prediction.orbit.look(from: prediction.site, at: .now)
                if Date.now.timeIntervalSince(prediction.start) >= 900 { predict(); return }
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    package func issue(_ session: ReceiverSession) -> String? {
        if session.selectedDevice == nil { return "Select a receiver to apply Doppler." }
        if session.isOpeningDuplex || session.isDuplexOpen { return "Stop duplex operation first." }
        if session.channelScanner.running || session.channelScanner.scheduled != nil || session.isScanning {
            return "Stop scanning first."
        }
        if session.configuration.demodulationMode == .raw || session.trafficDecoder != nil || session.sstvSelected {
            return "Select an audio demodulation mode first."
        }
        if session.isMultiSlice { return "Use a single VFO to track a downlink." }
        if session.isApplyingConfiguration || session.phase == .connecting || session.isApplyingScriptCommands {
            return "Waiting for receiver settings…"
        }
        if session.hasRecordingInProgress { return "Finish the current recording before tuning the downlink." }
        return nil
    }

    package func enable(_ session: ReceiverSession, in workspace: ReceiverWorkspace) {
        guard let prediction else { return }
        guard let hz = FrequencyParser.parse(downlink), hz >= 1 else {
            error = "Enter a valid receive frequency."
            return
        }
        start(session, in: workspace, orbit: prediction.orbit, site: prediction.site, frequencyHz: hz)
    }

    package func start(_ session: ReceiverSession, in workspace: ReceiverWorkspace, orbit: SatelliteOrbit,
                       site: GroundStation, frequencyHz: Double, now: @escaping @Sendable () -> Date = { .now }) {
        guard !tracking else { return }
        if let issue = issue(session) { error = issue; return }
        guard session.selectedDevice?.tuningLimitsHz.contains(frequencyHz) == true else {
            error = "The driver cannot represent this downlink."
            return
        }
        let device = session.selectedDeviceID
        let mode = session.configuration.demodulationMode
        error = nil
        session.errorMessage = nil
        status = "Tuning downlink…"
        tracking = true
        task = Task {
            defer {
                appliedHz = 0
                tracking = false
                task = nil
                status = "Doppler off"
            }
            guard !Task.isCancelled else { return }
            if session.selectedVFOSlice?.centerFrequencyHz != frequencyHz {
                session.tuneSelectedChannel(to: frequencyHz)
                await session.waitForConfigurationIdle()
            }
            guard !Task.isCancelled else { return }
            if let failure = session.errorMessage { error = failure; return }
            if session.phase == .idle { workspace.start(session) }
            while session.phase == .connecting, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled, let slice = session.selectedVFOSlice else { return }
            if let failure = session.errorMessage { error = failure; return }
            let center = session.configuration.centerFrequency
            let rate = session.configuration.sampleRate
            status = orbit.name
            while !Task.isCancelled, session.phase == .receiving, device == session.selectedDeviceID,
                  session.configuration.centerFrequency == center, session.configuration.sampleRate == rate,
                  session.selectedVFOSlice?.id == slice.id, session.selectedVFOSlice?.mode == mode,
                  session.selectedVFOSlice?.centerFrequencyHz == frequencyHz, !session.isMultiSlice,
                  !session.isOpeningDuplex, !session.isDuplexOpen, session.trafficDecoder == nil, !session.sstvSelected {
                do {
                    let point = try orbit.look(from: site, at: now())
                    let offsetHz = point.correctionHz(downlinkHz: frequencyHz)
                    guard await session.setDopplerOffsetHz(offsetHz, for: slice.id) else {
                        if !Task.isCancelled { error = "Corrected frequency is outside this receiver span." }
                        break
                    }
                    look = point
                    appliedHz = offsetHz
                } catch {
                    self.error = error.localizedDescription
                    break
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
            _ = await session.setDopplerOffsetHz(0, for: slice.id)
        }
    }

    package func stop() { task?.cancel() }
}
