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

package enum AppIcon: String {
    case light = "ChromaSDR-Light"
    case dark = "ChromaSDR-Dark"

    package init(systemStyle: String?) {
        self = systemStyle == "Dark" ? .dark : .light
    }
}

@MainActor
final class AppTerminationDelegate: NSObject, NSApplicationDelegate {
    private var currentIcon: AppIcon = .light // CFBundleIconFile

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Icon Composer catalogs already follow the system's icon appearance.
        if #available(macOS 26, *), Bundle.main.object(forInfoDictionaryKey: "CFBundleIconName") != nil {
            return
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(refreshIcon(_:)),
            name: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil
        )
        refreshIcon(notification)
    }

    @objc private func refreshIcon(_ notification: Notification) {
        // A window theme override changes NSApp.effectiveAppearance. Read the
        // global style so the Dock continues to follow the rest of macOS.
        let system = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        let icon = AppIcon(systemStyle: system?["AppleInterfaceStyle"] as? String)
        guard icon != currentIcon else { return }
        if icon == .light {
            NSApp.applicationIconImage = nil
        } else {
            guard let url = Bundle.main.url(forResource: icon.rawValue, withExtension: "icns"),
                  let image = NSImage(contentsOf: url) else { return }
            NSApp.applicationIconImage = image
        }
        currentIcon = icon
    }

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
