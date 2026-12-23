import AppKit
import ChromaSDRHardware
import SwiftUI

@MainActor
package final class WorkspaceTerminationOwner {
    package static let shared = WorkspaceTerminationOwner()
    private let windows = NSHashTable<ReceiverWorkspace>.weakObjects()
    package var workspaces: [ReceiverWorkspace] { windows.allObjects }

    func register(_ workspace: ReceiverWorkspace) {
        windows.add(workspace)
    }
}

@MainActor
final class AppTerminationDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let workspaces = WorkspaceTerminationOwner.shared.workspaces
        // Quench every live window before waiting for any one workspace to drain.
        for workspace in workspaces { workspace.synchronousTXOff() }
        if FeaturePacks.shared.shutdownOscillators?() == false { NSLog("RTL oscillator shutdown could not be confirmed.") }
        guard !workspaces.isEmpty else { return .terminateNow }
        Task { @MainActor in
            await withTaskGroup(of: Void.self) { group in
                for workspace in workspaces { group.addTask { await workspace.shutdownAll() } }
            }
            NSApplication.shared.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

package struct ChromaSDRApp: App {
    @NSApplicationDelegateAdaptor(AppTerminationDelegate.self) private var terminationDelegate

    package init() {
        NSApplication.shared.setActivationPolicy(.regular)
        AppPreferences.shared.applyAppearance()
        DispatchQueue.main.async {
            NSRunningApplication.current.activate(options: [.activateAllWindows])
        }
    }

    package var body: some Scene {
        WindowGroup {
            ContentView()
                .frame(minWidth: 960, minHeight: 640)
        }
        .windowStyle(.titleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1_280, height: 820)
        .commands {
            WorkspaceCommands()
        }
        Settings { AppSettings() }
    }
}
