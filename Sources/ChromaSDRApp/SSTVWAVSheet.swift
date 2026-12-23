import ChromaSDRCore
import ChromaSDRFeatures
import SwiftUI

/// Keep one independent WAV cursor. A long recording can be scanned image by image.
package actor SSTVWAVScanner {
    private let url: URL
    private let receiver = SSTVReceiver()
    private var reader: WAVPlaybackReader?
    private var framesRead = 0
    package private(set) var lastComplete: SSTVSnapshot?

    package init(url: URL) {
        self.url = url
    }

    package func nextImage(
        report: @Sendable (SSTVSnapshot, Double) async -> Void = { _, _ in }
    ) async throws -> SSTVSnapshot? {
        try Task.checkCancellation()
        let source: WAVPlaybackReader
        if let reader {
            source = reader
        } else {
            source = try WAVPlaybackReader(url: url)
            reader = source
        }
        var snapshot = lastComplete ?? SSTVSnapshot()
        var nextReport = ContinuousClock.now
        while let buffer = try await source.nextChunk() {
            try Task.checkCancellation()
            framesRead += buffer.frameCount
            let frame = receiver.processAudio(buffer)
            guard frame != nil || ContinuousClock.now >= nextReport else { continue }
            snapshot.update(from: receiver, frame: frame)
            if frame != nil { lastComplete = snapshot }
            let fraction = min(1, Double(framesRead) / Double(max(1, source.metadata.frameCount)))
            await report(snapshot, fraction)
            if frame != nil { return snapshot }
            nextReport = ContinuousClock.now.advanced(by: .milliseconds(100))
        }
        return nil
    }
}

struct SSTVWAVSheet: View {
    @MainActor
    private final class State: ObservableObject {
        let scanner: SSTVWAVScanner
        @Published var generation = 0
        @Published var progress = 0.0
        @Published var snapshot = SSTVSnapshot()
        @Published var scanning = true
        @Published var notice: String?

        init(url: URL) { scanner = SSTVWAVScanner(url: url) }

        func scan() async {
            scanning = true
            notice = nil
            defer { scanning = false }
            do {
                let result = try await scanner.nextImage { [weak self] snapshot, fraction in
                    await self?.update(snapshot, fraction: fraction)
                }
                if result == nil {
                    progress = 1
                    if let last = await scanner.lastComplete {
                        snapshot = last
                        notice = "No more complete images."
                    } else {
                        notice = "No complete Robot 36 or PD120 image found."
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                notice = error.localizedDescription
            }
        }

        private func update(_ value: SSTVSnapshot, fraction: Double) {
            snapshot = value
            progress = fraction
        }
    }

    let url: URL
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: State

    init(url: URL) {
        self.url = url
        _model = StateObject(wrappedValue: State(url: url))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button(model.scanning ? "Cancel" : "Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            Divider()
            if model.notice == nil || model.snapshot.frame != nil {
                SSTVPanel(snapshot: model.snapshot)
            }
            Spacer(minLength: 0)
            if let notice = model.notice {
                Label(notice, systemImage: "info.circle").foregroundStyle(.secondary)
            } else if model.scanning {
                ProgressView("Scanning WAV", value: model.progress)
            } else if model.progress < 1 {
                Button("Next Image") { model.generation += 1 }
            }
        }
        .padding(20)
        .frame(width: 420, height: 468)
        .task(id: model.generation) { await model.scan() }
    }
}
