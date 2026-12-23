import ChromaSDRCore
import ChromaSDRFeatures
import SwiftUI

package struct ChannelScheduleForm {
    package var useRange = false
    package var lower = "87.5"
    package var upper = "108"
    package var step = "100"
    package var mode = DemodulationMode.wfm
    package var useSchedule = false
    package var start = Date.now
    package var end = Date.now

    package mutating func resetExpiredTimes() {
        guard end <= .now else { return }
        start = Calendar.current.dateInterval(of: .minute, for: .now)?.end ?? .now
        end = start.addingTimeInterval(900)
    }

    package func makeRange() throws -> FrequencyList {
        guard let first = FrequencyParser.parse(lower), let last = FrequencyParser.parse(upper),
              let increment = FrequencyParser.parse(step, defaultUnit: .khz) else {
            throw SDRError.invalidConfiguration("Check the frequencies and step.")
        }
        return try ChannelScan.range(from: first, through: last, stepHz: increment, mode: mode)
    }
}

@MainActor
package final class ChannelScanner: ObservableObject {
    @Published package private(set) var groups = ChannelScan.presets
    @Published package var groupID = ChannelScan.presets[0].id
    @Published package var startIndex = 0
    @Published package var dwellSeconds = 2.0
    @Published package var holdOnActivity = true
    @Published package var thresholdDB = 12.0
    @Published package private(set) var scan: ChannelScan?
    @Published package private(set) var scheduled: ChannelSchedule?
    @Published package private(set) var scheduledGroup = ""
    @Published package var form = ChannelScheduleForm()
    @Published package private(set) var status = ""
    @Published package private(set) var levelDB: Double?
    @Published package private(set) var loadError: String?
    @Published private var pending: Request?
    private enum Request { case next, skip }
    private var task: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    package var running: Bool { scan != nil }
    package var busy: Bool { running || scheduled != nil }
    package var currentGroup: FrequencyList? { groups.first { $0.id == groupID } }

    package func refresh(_ session: ReceiverSession) async {
        guard !busy else { return }
        do {
            let saved = try await session.savedChannelGroups()
            guard !busy, !Task.isCancelled else { return }
            groups = saved.filter { !$0.bookmarks.isEmpty } + ChannelScan.presets
            loadError = nil
        } catch {
            loadError = "Could not read saved groups. \(error.localizedDescription)"
            groups = ChannelScan.presets
        }
        select(groupID, nearest: session.configuration.centerFrequency)
    }

    package func select(_ id: UUID, nearest hz: Double) {
        guard !running else { return }
        groupID = groups.contains(where: { $0.id == id }) ? id : ChannelScan.presets[0].id
        let channels = currentGroup?.bookmarks ?? []
        startIndex = channels.indices.min { abs(channels[$0].frequency - hz) < abs(channels[$1].frequency - hz) } ?? 0
    }

    package func issue(_ session: ReceiverSession) -> String? {
        if session.selectedDevice == nil { return "Select a receiver." }
        if session.satelliteTracker.tracking { return "Stop Doppler correction first." }
        if session.isScanning { return "Finish the band scan first." }
        if session.isMultiSlice { return "Use one VFO to scan channels." }
        if session.isOpeningDuplex || session.isDuplexOpen { return "Stop duplex operation first." }
        if session.hasRecordingInProgress { return "Finish recording and disarm clips first." }
        if session.trafficDecoder != nil || session.sstvSelected { return "Turn off the traffic decoder or SSTV first." }
        if session.isApplyingScriptCommands || session.isApplyingConfiguration || session.phase == .connecting {
            return "Waiting for the receiver…"
        }
        return nil
    }

    package func startSelection(_ session: ReceiverSession, in workspace: ReceiverWorkspace) {
        do {
            guard let group = try form.useRange ? form.makeRange() : currentGroup else { return }
            let index = form.useRange ? 0 : startIndex
            if form.useSchedule {
                let window = try ChannelSchedule(start: form.start, end: form.end)
                schedule(session, in: workspace, group: group, startIndex: index, window: window)
            } else {
                start(session, in: workspace, group: group, startIndex: index)
            }
        } catch { status = error.localizedDescription }
    }

    package func schedule(_ session: ReceiverSession, in workspace: ReceiverWorkspace, group: FrequencyList,
                          startIndex: Int = 0, window: ChannelSchedule) {
        guard !busy, !group.bookmarks.isEmpty else { return }
        if let issue = issue(session) { status = issue; return }
        guard window.end > .now else { status = "Choose a future end time."; return }
        let deviceID = session.selectedDeviceID
        let base = session.configuration.centerFrequency
        let channel = session.selectedVFOSlice
        let idle = session.phase == .idle
        scheduled = window
        scheduledGroup = group.name
        status = "Scheduled"
        timer = Task {
            while !Task.isCancelled {
                guard deviceID == session.selectedDeviceID, session.configuration.centerFrequency == base,
                      session.selectedVFOSlice == channel, (session.phase == .idle) == idle, issue(session) == nil else {
                    finish("Schedule cancelled after a receiver change.")
                    return
                }
                if window.phase(at: .now) != .waiting { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard !Task.isCancelled else { return }
            guard window.phase(at: .now) == .scanning else { finish("Schedule expired."); return }
            begin(session, in: workspace, group: group, startIndex: startIndex)
            while !Task.isCancelled && window.phase(at: .now) == .scanning {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard !Task.isCancelled else { return }
            let ownsTuning = session.configuration.centerFrequency == scan?.current?.frequency
            finish("Scheduled scan complete")
            if idle, ownsTuning, deviceID == session.selectedDeviceID, !session.hasRecordingInProgress {
                session.stop()
            }
        }
    }

    package func start(_ session: ReceiverSession, in workspace: ReceiverWorkspace,
                       group: FrequencyList, startIndex: Int = 0) {
        guard !busy, !group.bookmarks.isEmpty else { return }
        if let issue = issue(session) { status = issue; return }
        begin(session, in: workspace, group: group, startIndex: startIndex)
    }

    private func begin(_ session: ReceiverSession, in workspace: ReceiverWorkspace,
                       group: FrequencyList, startIndex: Int) {
        scan = ChannelScan(channels: group.bookmarks, startAt: startIndex)
        status = "Tuning…"
        task = Task { await run(session, in: workspace) }
    }

    package func stop() {
        guard busy else { return }
        finish("Stopped")
    }

    private func finish(_ message: String) {
        timer?.cancel()
        timer = nil
        scheduled = nil
        task?.cancel()
        task = nil
        pending = nil
        scan = nil
        levelDB = nil
        status = message
    }

    package func advance(skipping: Bool = false) {
        guard running else { return }
        pending = skipping ? .skip : .next
    }

    private func run(_ session: ReceiverSession, in workspace: ReceiverWorkspace) async {
        while !Task.isCancelled, let channel = scan?.current {
            if let issue = issue(session) { finish(issue); return }
            levelDB = nil
            status = "Tuning…"
            var config = session.configuration
            config.demodulationMode = channel.mode
            session.errorMessage = nil
            session.tuneSelectedChannel(to: channel.frequency, using: config)
            await session.waitForConfigurationIdle()
            guard !Task.isCancelled else { return }
            if let error = session.errorMessage { finish(error); return }
            if session.phase == .idle { workspace.start(session) }
            while session.phase == .connecting, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled else { return }
            await listen(session, to: channel)
            guard !Task.isCancelled else { return }
            scan?.next(skipping: pending == .skip)
            pending = nil
        }
        if !Task.isCancelled { finish("All channels skipped") }
    }

    private func listen(_ session: ReceiverSession, to channel: Bookmark) async {
        let deadline = ContinuousClock.now + .seconds(5)
        var start: ContinuousClock.Instant?
        var lastFrame = session.display.frameNumber
        while !Task.isCancelled {
            guard session.phase == .receiving,
                  session.configuration.centerFrequency == channel.frequency,
                  session.selectedVFOSlice?.centerFrequencyHz == channel.frequency,
                  session.selectedVFOSlice?.mode == channel.mode else {
                finish(session.errorMessage ?? "Receiver tuning changed")
                return
            }
            if let issue = issue(session) { finish(issue); return }
            if pending != nil { return }
            var level: Double?
            if lastFrame != session.display.frameNumber, let slice = session.spectrum,
               slice.centerFrequency == channel.frequency {
                lastFrame = session.display.frameNumber
                if start == nil { start = .now }
                if session.spectrumAnalyzerConfiguration.detector == .average {
                    level = await Self.measure(slice, channel)
                    guard !Task.isCancelled else { return }
                    guard session.configuration.centerFrequency == channel.frequency, !session.isApplyingConfiguration else {
                        finish("Receiver tuning changed")
                        return
                    }
                }
                let rounded = level?.rounded()
                if rounded != levelDB { levelDB = rounded }
            }
            // Dwell is listening time. Hardware retunes and slow network startup don't count.
            guard let start else {
                if .now >= deadline { finish("No receiver samples on this channel"); return }
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }
            let time = start.duration(to: .now).components
            let elapsed = Double(time.seconds) + Double(time.attoseconds) / 1e18
            let decision = scan?.observe(elapsedSeconds: elapsed, levelDB: level, dwellSeconds: dwellSeconds,
                                         holdAboveDB: holdOnActivity ? thresholdDB : nil)
            if decision == .advance, scan?.channels.count != 1 { return }
            let caption = decision == .hold ? "Holding" : "Scanning"
            if status != caption { status = caption }
            try? await Task.sleep(for: .milliseconds(125))
        }
    }

    @concurrent
    private static func measure(_ slice: SpectrumSlice, _ channel: Bookmark) async -> Double? {
        ChannelScan.levelDB(slice, for: channel)
    }
}
