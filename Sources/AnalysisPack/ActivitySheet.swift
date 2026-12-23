import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import SwiftUI

struct ActivitySheet: View {
    @ObservedObject var session: ReceiverSession
    @Environment(\.dismiss) private var dismiss
    @StateObject private var history = History()

    private final class History: ObservableObject {
        @Published var traces: [ActivityTrace] = []
        @Published var selection: UUID?
        @Published var error: String?
        @Published var loaded = false
    }

    private func message(_ title: String, icon: String, detail: String) -> some View {
        VStack(spacing: 8) {
            Label(title, systemImage: icon).font(.headline)
            Text(detail).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Label("Activity Atlas", systemImage: "clock.arrow.circlepath").font(.headline)
                Text(session.selectedDevice?.name ?? "").foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let error = history.error {
                message("Cannot Load History", icon: "exclamationmark.triangle", detail: error)
            } else if !history.loaded {
                ProgressView()
            } else if history.traces.isEmpty {
                message("No Traces", icon: "waveform",
                        detail: "Enable Save History while receiving to keep one spectrum per second.")
            } else {
                HStack(spacing: 16) {
                    List(history.traces, selection: $history.selection) { trace in
                        VStack(alignment: .leading) {
                            Text(trace.date.formatted(date: .abbreviated, time: .standard))
                            Text(formatHz(trace.spectrum.centerFrequency)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 200)
                    if let trace = history.traces.first(where: { $0.id == history.selection }) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Recorded spectrum · \(formatHz(trace.spectrum.sampleRate)) span")
                            SpectrumCanvasFallback(binsDBFS: trace.spectrum.binsDBFS)
                            if let current = session.spectrum, let delta = trace.peakChangeDB(comparedWith: current) {
                                Text(String(format: "Largest bin change · %+.1f dB", delta)).monospacedDigit()
                            } else {
                                Text("Match the center frequency and sample rate to compare.").foregroundStyle(.secondary)
                            }
                            Button("Use as Reference") {
                                session.useReference(trace.spectrum)
                                dismiss()
                            }
                            .keyboardShortcut(.defaultAction)
                        }
                    }
                }
            }
            Text("The latest 180 traces across all receivers are kept on this Mac.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(width: 760, height: 448)
        .task {
            do {
                history.traces = try await session.atlas.load(deviceID: session.selectedDeviceID ?? "")
                history.selection = history.traces.first?.id
                history.loaded = true
            } catch { history.error = error.localizedDescription }
        }
    }
}

struct SpectrumCanvasFallback: View {
    let binsDBFS: [Float]

    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(nsColor: .textBackgroundColor)))
            context.fill(Path(CGRect(x: 0, y: size.height * 0.64, width: size.width, height: size.height * 0.36)), with: .color(.accentColor.opacity(0.12)))
            guard !binsDBFS.isEmpty else { return }
            var path = Path()
            for pixel in 0..<Int(size.width) {
                let index = min(Int(Double(pixel) / max(size.width - 1, 1) * Double(binsDBFS.count - 1)), binsDBFS.count - 1)
                let normalized = min(max((binsDBFS[index] + 112) / 94, 0), 1)
                let point = CGPoint(x: CGFloat(pixel), y: size.height * 0.64 * (1 - CGFloat(normalized)))
                if pixel == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            context.stroke(path, with: .color(.accentColor), lineWidth: 1.5)
        }
        .accessibilityHidden(true)
    }
}
