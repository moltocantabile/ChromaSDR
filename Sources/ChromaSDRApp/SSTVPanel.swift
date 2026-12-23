import ChromaSDRCore
import ChromaSDRFeatures
import SwiftUI
import UniformTypeIdentifiers

package struct SSTVSnapshot: Sendable {
    package var progress = SSTVProgress(phase: .searching, decodedLines: 0)
    package var resets = 0
    package private(set) var frame: SSTVFrame?
    private(set) var completedImage: CGImage?
    package private(set) var preview: CGImage?

    package init() {}

    mutating func resetReception() {
        progress = SSTVProgress(phase: .searching, decodedLines: 0)
        resets = 0
        preview = nil
    }

    package mutating func update(from receiver: SSTVReceiver, frame: SSTVFrame?) {
        if let frame {
            self.frame = frame
            completedImage = try? frame.makeImage()
        }
        if receiver.resets != resets || receiver.progress.mode != progress.mode ||
            receiver.progress.decodedLines < progress.decodedLines || receiver.progress.phase != .receiving {
            preview = nil
        }
        progress = receiver.progress
        resets = receiver.resets
        guard progress.phase == .receiving, let mode = progress.mode else { return }
        // Show the first complete pair immediately, then copy only received rows about once a second.
        let interval = preview == nil ? 2 : (mode == .robot36 ? 6 : 4)
        if progress.decodedLines >= (preview?.height ?? 0) + interval {
            preview = receiver.makePreviewImage()
        }
    }

    var status: String {
        switch progress.phase {
        case .searching: "Waiting for Robot 36 or PD120"
        case .decodingVIS: "Reading mode header"
        case .receiving: "Preview · Line \(progress.decodedLines) of \(progress.mode?.height ?? 0)"
        case .completed: "Frame complete"
        case .invalidInput: "Requires valid FM I/Q at 48 kS/s to 61.44 MS/s"
        }
    }
}

/// A stalled main window may skip progress updates, but must not stall I/Q consumption.
package struct LiveSSTVDecoder {
    package let updates: AsyncStream<SSTVSnapshot>
    package let worker: Task<Void, Never>

    package init(_ input: AsyncStream<IQBuffer>, initial: SSTVSnapshot = SSTVSnapshot()) {
        let (stream, output) = AsyncStream<SSTVSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        updates = stream
        worker = Task.detached(priority: .userInitiated) {
            defer { output.finish() }
            let receiver = SSTVReceiver()
            var snapshot = initial
            var nextReport = ContinuousClock.now
            for await buffer in input {
                if Task.isCancelled { break }
                let frame = receiver.process(buffer)
                guard frame != nil || receiver.progress != snapshot.progress || receiver.resets != snapshot.resets else { continue }
                guard frame != nil || receiver.resets != snapshot.resets ||
                    receiver.progress.phase != snapshot.progress.phase || ContinuousClock.now >= nextReport else { continue }
                nextReport = ContinuousClock.now.advanced(by: .milliseconds(100))
                snapshot.update(from: receiver, frame: frame)
                output.yield(snapshot)
            }
        }
    }
}

struct SSTVPanel: View {
    let snapshot: SSTVSnapshot
    var waitingForStart = false
    var lastImageOnly = false
    var returnToFM: (() -> Void)?
    @StateObject private var export = ExportState()

    private final class ExportState: ObservableObject {
        @Published var error: String?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack { title.fixedSize(); Spacer(); actions.fixedSize() }
                VStack(alignment: .leading, spacing: 8) { title; actions }
            }
            if let preview = snapshot.preview, let mode = snapshot.progress.mode, !lastImageOnly, !waitingForStart {
                Rectangle().fill(.quaternary)
                    .aspectRatio(CGFloat(mode.width) / CGFloat(mode.height), contentMode: .fit)
                    .overlay(alignment: .top) {
                        Image(decorative: preview, scale: 1)
                            .resizable().interpolation(.none).aspectRatio(contentMode: .fit)
                    }
                    .frame(maxWidth: 320, maxHeight: 240)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(mode.rawValue) preview, \(preview.height) rows visible")
            } else if let frame = snapshot.frame, let image = snapshot.completedImage {
                if !lastImageOnly, waitingForStart || snapshot.progress.phase != .completed {
                    Text("Last received image").foregroundStyle(.secondary)
                }
                Image(decorative: image, scale: 1)
                    .resizable().interpolation(.none).aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 320, maxHeight: 240)
                    .accessibilityLabel("Last decoded \(frame.mode?.rawValue ?? "SSTV") frame")
            }
            if waitingForStart {
                Text("Press Start to receive Robot 36 or PD120 on the centered FM channel.").foregroundStyle(.secondary)
            } else if !lastImageOnly {
                ProgressView(value: Double(snapshot.progress.decodedLines), total: Double(snapshot.progress.mode?.height ?? 1))
                    .accessibilityLabel("Decoded scan lines")
                    .recordingControl("sstvProgress")
                Text(snapshot.status).monospacedDigit()
                if snapshot.resets > 0 {
                    Text("Decoder resets · \(snapshot.resets) after signal gaps or tuning changes")
                        .foregroundStyle(.secondary)
                }
            }
            if let exportError = export.error { Text(exportError).foregroundStyle(.red) }
        }
        .font(.caption)
    }

    private var title: some View {
        let mode = lastImageOnly ? snapshot.frame?.mode : snapshot.progress.mode
        let title = lastImageOnly ? "Last SSTV image" : "SSTV"
        return Label(title + (mode.map { " · \($0.rawValue)" } ?? ""), systemImage: "photo").font(.headline)
    }

    private var actions: some View {
        HStack {
            if let frame = snapshot.frame {
                Button(snapshot.preview == nil ? "Save PNG…" : "Save Last PNG…") { save(frame) }
                    .help("Save the last complete \(frame.mode?.rawValue ?? "SSTV") image")
            }
            if let returnToFM {
                Button("Return to FM", action: returnToFM).recordingControl("exitSSTV")
            }
        }
        .controlSize(.small)
    }

    private func save(_ frame: SSTVFrame) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = (frame.mode?.rawValue ?? "SSTV") + ".png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try frame.savePNG(to: url)
            export.error = nil
        } catch { export.error = error.localizedDescription }
    }
}
