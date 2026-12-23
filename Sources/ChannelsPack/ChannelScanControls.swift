import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import SwiftUI

struct ChannelScanButton: View {
    let session: ReceiverSession
    let workspace: ReceiverWorkspace
    let compact: Bool
    private final class Popover: ObservableObject { @Published var visible = false }
    @StateObject private var popover = Popover()

    var body: some View {
        Button { popover.visible.toggle() } label: {
            if compact {
                Image(systemName: "list.bullet.rectangle")
            } else {
                Label("Channels", systemImage: "list.bullet.rectangle")
            }
        }
        .accessibilityLabel("Scan Channels")
        .recordingControl("scanChannels")
        .help("Scan channels in a saved group, FM radio, marine VHF or NOAA weather")
        .popover(isPresented: $popover.visible) {
            ChannelScanControls(scanner: session.channelScanner, session: session, workspace: workspace)
        }
    }
}

struct ChannelScanStatus: View {
    @ObservedObject var scanner: ChannelScanner

    @ViewBuilder var body: some View {
        if let channel = scanner.scan?.current {
            HStack(spacing: 8) {
                Text("\(scanner.status) · \(channel.name)").lineLimit(1).help(channel.name)
                Spacer(minLength: 0)
                Button("Next") { scanner.advance() }.recordingControl("channelScanNext")
                Button("Stop") { scanner.stop() }.accessibilityLabel("Stop Channel Scan")
                    .recordingControl("channelScanStop")
            }
            .font(.caption)
            .controlSize(.small)
        } else if let window = scanner.scheduled {
            HStack {
                Text("\(scanner.scheduledGroup) · \(window.start.formatted(date: .abbreviated, time: .shortened))")
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button("Cancel") { scanner.stop() }.accessibilityLabel("Cancel scheduled scan")
            }.font(.caption).controlSize(.small)
        }
    }
}

private struct ChannelScanControls: View {
    @ObservedObject var scanner: ChannelScanner
    @ObservedObject var session: ReceiverSession
    let workspace: ReceiverWorkspace

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Scan Channels").font(.headline)
                Spacer()
                Toggle("Speaker", isOn: Binding(
                    get: { session.audioEnabled },
                    set: { workspace.setAudioEnabled($0, for: session) }
                )).help("Route this receiver to the audio output")
            }
            if let error = scanner.loadError {
                Text(error).foregroundStyle(.orange).font(.caption)
            }
            if !scanner.busy { selection }
            if let window = scanner.scheduled {
                Text("\(scanner.scheduledGroup) · \(window.start.formatted(date: .abbreviated, time: .shortened)) – \(window.end.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let scan = scanner.scan, let channel = scan.current {
                Text("\(scan.index + 1)/\(scan.channels.count) · \(channel.name)").font(.headline)
                HStack {
                    Text(channelDescription(channel))
                    Spacer()
                    Text(scanner.status)
                    if let db = scanner.levelDB { Text("\(db, specifier: "%.0f") dB").monospacedDigit() }
                }
            }
            Divider()
            HStack {
                Stepper(value: $scanner.dwellSeconds, in: 0.5...30, step: 0.5) {
                    Text("Dwell \(scanner.dwellSeconds, specifier: "%.1f") s").monospacedDigit()
                }
                Spacer()
                Toggle("Hold on activity", isOn: $scanner.holdOnActivity)
            }
            if scanner.holdOnActivity {
                if session.spectrumAnalyzerConfiguration.detector == .average {
                    HStack {
                        Text("Threshold")
                        Slider(value: $scanner.thresholdDB, in: 3...40, step: 1)
                            .accessibilityLabel("Threshold above noise floor")
                        Text("\(Int(scanner.thresholdDB)) dB").monospacedDigit()
                    }
                    Text("Holds until the signal falls below threshold for one second.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Timed scan only. Select Average spectrum detection to hold on activity.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            HStack {
                if scanner.running {
                    Button("Skip") { scanner.advance(skipping: true) }
                        .help("Ignore this channel for the remainder of this scan")
                    Button("Next") { scanner.advance() }.help("Advance and keep this channel in the rotation")
                    Spacer()
                    Button("Stop Scan") { scanner.stop() }.help("Keep listening on this channel")
                } else if scanner.scheduled != nil {
                    Spacer()
                    Button("Cancel Schedule") { scanner.stop() }
                } else {
                    Text(scanner.issue(session) ?? scanner.status).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(scanner.form.useSchedule ? "Schedule Scan" : "Start Scan") {
                        scanner.startSelection(session, in: workspace)
                    }
                    .disabled(scanner.issue(session) != nil)
                    .buttonStyle(.borderedProminent)
                }
            }
            Text(scanner.form.useSchedule
                 ? "One-time local schedule. Keep the app open. At the end, a receiver started by this schedule stops. A previously active receiver stays on the last channel."
                 : "Uses Frequency Manager groups, built-in channels or a custom range. Keeps the receiver’s gain, sample rate and squelch.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16).frame(width: 376)
        .controlSize(.regular)
        .task { await scanner.refresh(session) }
    }

    @ViewBuilder private var selection: some View {
        Picker("Source", selection: $scanner.form.useRange) {
            Text("Channel group").tag(false)
            Text("Custom range").tag(true)
        }.pickerStyle(.segmented).labelsHidden()
        if scanner.form.useRange {
            HStack {
                TextField("From MHz", text: $scanner.form.lower)
                TextField("To MHz", text: $scanner.form.upper)
            }
            HStack {
                TextField("Step kHz", text: $scanner.form.step)
                Picker("Mode", selection: $scanner.form.mode) {
                    ForEach(DemodulationMode.allCases) { mode in Text(mode.title).tag(mode) }
                }
            }
        } else {
            Picker("Group", selection: Binding(get: { scanner.groupID }, set: {
                scanner.select($0, nearest: session.configuration.centerFrequency)
            })) {
                ForEach(scanner.groups) { group in
                    Text("\(group.name) (\(group.bookmarks.count))").tag(group.id)
                }
            }
            if let group = scanner.currentGroup {
                Picker("Start at", selection: $scanner.startIndex) {
                    ForEach(group.bookmarks.indices, id: \.self) { index in
                        let channel = group.bookmarks[index]
                        Text("\(channel.name) · \(channelDescription(channel))").tag(index)
                    }
                }
            }
        }
        Toggle("Schedule", isOn: $scanner.form.useSchedule)
            .onChange(of: scanner.form.useSchedule) { _, enabled in
                if enabled { scanner.form.resetExpiredTimes() }
            }
        if scanner.form.useSchedule {
            DatePicker("Start", selection: $scanner.form.start)
            DatePicker("End", selection: $scanner.form.end)
        }
    }

    private func channelDescription(_ channel: Bookmark) -> String {
        String(format: "%.9g MHz · %@", channel.frequency / 1e6, channel.mode.title)
    }
}
