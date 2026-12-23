import AppKit
import ChromaSDRFeatures
import SwiftUI

package struct RecordingBrowser: View {
    let directory: URL
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = BrowserState()

    package init(directory: URL) {
        self.directory = directory
    }

    package var body: some View {
        let visible = model.matchingRecordings
        let selected = visible.first { $0.id == model.selection }
        VStack(spacing: 16) {
            HStack {
                Label("Recordings", systemImage: "waveform.badge.magnifyingglass").font(.title2.weight(.semibold))
                Spacer()
                Button { model.refresh += 1 } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(model.loading)
                    .keyboardShortcut("r", modifiers: .command)
                    .help("Refresh recordings (⌘R)")
                    .accessibilityLabel("Refresh recordings")
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack(spacing: 16) {
                TextField("Filter by frequency, mode or filename", text: $model.query)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search recordings")
                    .onSubmit { model.openSearchResult() }
                Picker("Kind", selection: $model.filter) {
                    ForEach(BrowserState.Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            results(visible)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onChange(of: visible.map(\.id), initial: true) { _, urls in
                    if model.selection != urls.first && !urls.contains(where: { $0 == model.selection }) {
                        model.selection = urls.first
                    }
                }
            HStack(spacing: 12) {
                Text(visible.count == 1 ? "1 recording" : "\(visible.count) recordings").foregroundStyle(.secondary)
                Spacer()
                Button("Show in Finder") { if let selected { reveal(selected) } }
                    .disabled(selected == nil)
                Button("Open") { model.player = selected }
                    .disabled(selected == nil || selected?.issue != nil)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 620, idealWidth: 720, minHeight: 360, idealHeight: 500)
        .task(id: model.refresh) {
            model.loading = true
            model.failure = nil
            do {
                let files = try await RecordingFile.list(in: directory)
                try Task.checkCancellation()
                model.recordings = files
            } catch {
                if Task.isCancelled { return }
                model.failure = error.localizedDescription
                model.recordings = []
            }
            model.loading = false
        }
        .sheet(item: $model.player) { item in
            if item.kind == .audio {
                WAVPlayerSheet(url: item.id)
            } else {
                RecordingPlayer(url: item.id)
            }
        }
    }

    // Empty lists with a state overlay can cycle during SwiftUI accessibility traversal.
    @ViewBuilder
    private func results(_ visible: [RecordingFile]) -> some View {
        if model.loading {
            ProgressView("Loading recordings…")
        } else if let failure = model.failure {
            notice("Cannot Read Recordings", symbol: "exclamationmark.triangle", detail: failure)
        } else if model.recordings.isEmpty {
            notice("No Recordings Yet", symbol: "waveform",
                   detail: "Start a receiver, then record WAV audio or capture I/Q.")
        } else if visible.isEmpty {
            notice("No Matches", symbol: "magnifyingglass", detail: "Try a different search or recording type.")
        } else {
            List(visible, selection: $model.selection) { item in
                RecordingRow(item: item)
                    .tag(item.id)
                    .draggable(item.id)
            }
            .listStyle(.inset)
            .contextMenu(forSelectionType: URL.self) { urls in
                if let recording = visible.first(where: { urls.contains($0.id) }) {
                    Button("Open") { model.player = recording }.disabled(recording.issue != nil)
                    Button("Show in Finder") { reveal(recording) }
                }
            } primaryAction: { urls in
                if let recording = visible.first(where: { urls.contains($0.id) }), recording.issue == nil {
                    model.player = recording
                }
            }
        }
    }

    private func notice(_ title: String, symbol: String, detail: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.largeTitle).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(title).font(.headline)
            Text(detail).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(24)
    }

    private func reveal(_ item: RecordingFile) {
        NSWorkspace.shared.activateFileViewerSelecting([item.id])
    }
}

private struct RecordingRow: View {
    let item: RecordingFile
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: item.issue != nil ? "exclamationmark.triangle" :
                    item.kind == .audio ? "waveform" : "antenna.radiowaves.left.and.right")
                .font(.title2)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    if let frequency = item.frequencyHz { Text(formatHz(frequency)).monospacedDigit() }
                    if let mode = item.mode { Text(mode.title) }
                    Text(item.kind.rawValue)
                }
                .font(.body.weight(.medium))
                Text(item.issue ?? item.id.lastPathComponent)
                    .lineLimit(1).truncationMode(.middle)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text(item.date.formatted(date: .abbreviated, time: .shortened))
                HStack(spacing: 8) {
                    if let duration = item.durationSeconds {
                        Text("\(duration.formatted(.number.precision(.fractionLength(0...3)))) s")
                    }
                    Text(item.byteCount.formatted(.byteCount(style: .file)))
                }
                .monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.callout)
            .fixedSize()
        }
        .padding(.vertical, 5)
        .help(item.issue ?? item.id.lastPathComponent)
    }
}

@MainActor
private final class BrowserState: ObservableObject {
    @Published var recordings: [RecordingFile] = []
    @Published var selection: URL?
    @Published var player: RecordingFile?
    @Published var query = ""
    @Published var filter = Filter.all
    @Published var loading = true
    @Published var failure: String?
    @Published var refresh = 0

    var matchingRecordings: [RecordingFile] {
        recordings.filter { filter.matches($0) && $0.matches(query) }
    }

    func openSearchResult() {
        // Return can arrive before List applies a new selection after a query change.
        let results = matchingRecordings
        guard let item = results.first(where: { $0.id == selection }) ?? results.first, item.issue == nil else { return }
        selection = item.id
        player = item
    }

    enum Filter: String, CaseIterable {
        case all = "All"
        case audio = "Audio"
        case iq = "I/Q"

        func matches(_ recording: RecordingFile) -> Bool {
            if recording.kind == .unavailable { return self == .all }
            return self == .all || (recording.kind == .audio ? self == .audio : self == .iq)
        }
    }
}
