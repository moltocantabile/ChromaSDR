import ChromaSDRApp
import SwiftUI

struct ScriptingSheet: View {
    @ObservedObject var controller: ScriptingController
    let contextSummary: String
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "terminal.fill")
                    .font(.title2)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Python Console").font(.headline)
                    Text(contextSummary).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    ForEach(ScriptingController.examples) { example in
                        Button(example.title) { controller.source = example.source }
                    }
                } label: {
                    Label("Examples", systemImage: "chevron.left.forwardslash.chevron.right")
                }
                .fixedSize()
                .help("Load an example script")
                Button(action: controller.stop) {
                    Label("Stop", systemImage: "stop.fill")
                }
                .disabled(!controller.isRunning || controller.isStopping)
                .keyboardShortcut(".", modifiers: .command)
                Button(action: controller.run) {
                    Label("Run", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(controller.isRunning)
                .keyboardShortcut(.return, modifiers: .command)
                Button("Done", action: onClose)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)

            Label("Scripts have full local privileges. Radio commands run in order after Python finishes. Stop ends the run and cancels pending commands.", systemImage: "terminal")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)

            Divider()
            HSplitView {
                VStack(alignment: .leading, spacing: 8) {
                    sectionHeader("SOURCE")
                    TextEditor(text: $controller.source)
                        .font(.system(size: 13, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .padding(8)
                        .background(Color(nsColor: .textBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary, lineWidth: 0.5) }
                        .accessibilityLabel("Python source editor")
                }
                .padding(16)
                .frame(minWidth: 360, idealWidth: 500, maxWidth: .infinity)

                VStack(alignment: .leading, spacing: 8) {
                    sectionHeader("OUTPUT")
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            outputSection("STDOUT", text: controller.stdout)
                            outputSection("STDERR", text: controller.stderr, color: .orange)
                            outputSection("RESULT", text: controller.result)
                            outputSection("RADIO COMMANDS", text: controller.commandLog)
                        }
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .padding(4)
                    }
                    Text(controller.status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                }
                .padding(16)
                .frame(minWidth: 300, idealWidth: 380, maxWidth: .infinity)
            }
        }
        .frame(minWidth: 820, minHeight: 560)
        .background(Color(nsColor: .windowBackgroundColor))
        .onDisappear { controller.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            controller.stop()
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
    }

    private func outputSection(_ title: String, text: String, color: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            Text(text.isEmpty ? "—" : text)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(text.isEmpty ? Color.secondary : color)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
