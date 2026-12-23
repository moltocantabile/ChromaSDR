import Combine
import ChromaSDRCore
import ChromaSDRScripting
import SwiftUI

package typealias OscillatorStep = @MainActor () async throws -> String

@MainActor
package protocol OscillatorSession: AnyObject {
    var changes: ObservableObjectPublisher { get }
    var isRunning: Bool { get }
    var listeningDevice: DeviceDescriptor? { get }
    var holding: Bool { get }
    func ready(_ device: DeviceDescriptor, session: ReceiverSession, workspace: ReceiverWorkspace) -> Bool
    func send(_ device: DeviceDescriptor, session: ReceiverSession, workspace: ReceiverWorkspace, hold: Bool)
    func prepare(_ payload: ScriptPayload, device: DeviceDescriptor, session: ReceiverSession,
                 workspace: ReceiverWorkspace) throws -> OscillatorStep
    var status: String { get }
    var centerHz: Double? { get }
    func supports(_ device: DeviceDescriptor) -> Bool
    func transmitter(_ device: DeviceDescriptor, session: ReceiverSession, workspace: ReceiverWorkspace,
                     owner: DuplexController, dismiss: @escaping () -> Void) -> AnyView
    @discardableResult
    func present(_ device: DeviceDescriptor, session: ReceiverSession, workspace: ReceiverWorkspace,
                 in window: NSWindow) -> NSPanel
    func stop()
    func closePanel()
    func waitForCompletion() async
}

struct RTLOscillatorButton: View {
    @ObservedObject var session: ReceiverSession
    let workspace: ReceiverWorkspace

    let showTransmitter: (() -> Void)?

    var body: some View {
        if let oscillator = session.oscillator, let device = session.selectedDevice {
            if oscillator.supports(device), let showTransmitter {
                Button("RTL Oscillator…", systemImage: "waveform.path", action: showTransmitter)
                    .help("Open the transmitter with this RTL oscillator selected.")
            }
            if device.supportsReceive {
                Button("Fundamental Text…", systemImage: "text.bubble") {
                    guard let window = NSApp.mainWindow else { return }
                    workspace.activate(session)
                    oscillator.present(device, session: session, workspace: workspace, in: window)
                }
                .help("Listen for 32-FSK text on this receiver.")
            }
        }
    }
}
