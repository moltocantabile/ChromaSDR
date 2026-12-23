import ChromaSDRApp
import AppKit
import ChromaSDRCore
import ChromaSDRFeatures
import Foundation
import SwiftUI

package struct ControlAPISheet: View {
    @ObservedObject var workspace: ReceiverWorkspace
    @StateObject private var viewState = ControlAPIViewState()
    let onClose: () -> Void

    package init(workspace: ReceiverWorkspace, onClose: @escaping () -> Void) {
        self.workspace = workspace
        self.onClose = onClose
    }

    package var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "server.rack")
                    .font(.title2)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Local Control API").font(.headline)
                    Text("Authenticated loopback control of the active receiver")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(20)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Toggle("Enable Local Control API", isOn: Binding(
                        get: { workspace.isControlAPIEnabled },
                        set: { workspace.setControlAPIEnabled($0) }
                    ))
                    .toggleStyle(.switch)
                    .accessibilityLabel("Enable local Control API")

                    LabeledContent("TCP port") {
                        TextField("Port", text: $workspace.controlAPIPortText)
                            .textFieldStyle(.roundedBorder)
                            .monospacedDigit()
                            .frame(width: 80)
                            .disabled(workspace.isControlAPIEnabled)
                            .accessibilityLabel("Control API TCP port")
                            .accessibilityHint("Use 0 for automatic assignment or a port from 1 to 65535.")
                        Text(workspace.isControlAPIEnabled ? "Turn off the API to change ports." : "Enter 0 for an available port.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    LabeledContent("Status") {
                        Label(statusDetail, systemImage: statusSymbol)
                            .foregroundStyle(statusColor)
                    }
                    if let error = workspace.controlAPIError {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let port = workspace.controlAPIBoundPort {
                        Text(verbatim: "http://\(ControlAPIServer.loopbackHost):\(port)/v1/status")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }

                    if let token = workspace.controlAPIToken {
                        GroupBox {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 8) {
                                    Text(viewState.revealsToken ? token : "••••••••••••••••••••••••")
                                        .font(.system(.callout, design: .monospaced))
                                        .fixedSize(horizontal: false, vertical: true)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .accessibilityLabel(viewState.revealsToken ? "Bearer token" : "Bearer token hidden")
                                    Button(viewState.revealsToken ? "Hide" : "Reveal") { viewState.revealsToken.toggle() }
                                    Button(viewState.copiedToken ? "Copied" : "Copy") { copyToken(token) }
                                        .disabled(viewState.copiedToken)
                                }
                                Text("Authorization: Bearer <token>")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        } label: {
                            Label("Bearer Token", systemImage: "key")
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Label("Localhost only", systemImage: "lock.shield")
                            .font(.callout.weight(.semibold))
                        Text("The listener binds only to 127.0.0.1. Any client on this Mac with the bearer token can control the active receiver. Transmit, bias-tee, and scripting commands are not exposed.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))

                    if let session = workspace.activeSession {
                        LabeledContent("Controls", value: "Pane \(workspace.paneNumber(for: session.id) ?? 1) · \(session.selectedDevice?.name ?? "No receiver")")
                        Text("Commands follow the active pane. Switching panes changes the API target.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(20)
            }

            Divider()
            HStack {
                Spacer()
                Button("Done", action: onClose).keyboardShortcut(.defaultAction)
            }
            .padding(20)
        }
        .frame(width: 560, height: 540)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: workspace.controlAPIToken) { _, _ in
            viewState.revealsToken = false
            viewState.copiedToken = false
        }
    }

    private var statusDetail: String {
        if workspace.isStartingControlAPI { return "Starting listener…" }
        if let port = workspace.controlAPIBoundPort { return "Listening on \(ControlAPIServer.loopbackHost):\(port)" }
        return workspace.controlAPIError == nil ? "Disabled" : "Unavailable"
    }

    private var statusSymbol: String {
        if workspace.isStartingControlAPI { return "hourglass" }
        if workspace.controlAPIBoundPort != nil { return "checkmark.circle.fill" }
        return workspace.controlAPIError == nil ? "pause.circle" : "exclamationmark.triangle.fill"
    }

    private var statusColor: Color {
        if workspace.controlAPIBoundPort != nil { return .green }
        if workspace.controlAPIError != nil { return .orange }
        return .secondary
    }

    private func copyToken(_ token: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(token, forType: .string)
        viewState.copiedToken = true
    }
}

@MainActor
private final class ControlAPIViewState: ObservableObject {
    @Published var revealsToken = false
    @Published var copiedToken = false
}
