import SwiftUI
import UniformTypeIdentifiers

@MainActor
package final class AppPreferences: ObservableObject {
    static let shared = AppPreferences()
    private let defaults: UserDefaults
    @Published var tab = 0
    @Published var appearance: String {
        didSet { defaults.set(appearance, forKey: "appearance"); applyAppearance() }
    }
    @Published package var sidebar: Bool { didSet { defaults.set(sidebar, forKey: "startWithSidebar") } }
    @Published package var waterfall: Bool { didSet { defaults.set(waterfall, forKey: "startWithWaterfall") } }
    @Published package var volume: Double { didSet { defaults.set(volume, forKey: "initialVolume") } }

    package init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        appearance = defaults.string(forKey: "appearance") ?? "System"
        sidebar = defaults.object(forKey: "startWithSidebar") as? Bool ?? true
        waterfall = defaults.object(forKey: "startWithWaterfall") as? Bool ?? true
        volume = min(1, max(0, defaults.object(forKey: "initialVolume") as? Double ?? 0.7))
    }

    func applyAppearance() {
        switch appearance {
        case "Light": NSApp.appearance = NSAppearance(named: .aqua)
        case "Dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }
}

struct AppSettings: View {
    @ObservedObject private var prefs = AppPreferences.shared

    var body: some View {
        TabView(selection: $prefs.tab) {
            Form {
                Section("Appearance") {
                    Picker("Theme", selection: $prefs.appearance) {
                        ForEach(["System", "Light", "Dark"], id: \.self) { Text($0) }
                    }.pickerStyle(.segmented)
                }
                Section("New windows and receivers") {
                    Toggle("Show workspace sidebar", isOn: $prefs.sidebar)
                    Toggle("Show waterfall", isOn: $prefs.waterfall)
                    HStack(spacing: 12) {
                        Text("Speaker volume")
                        Slider(value: $prefs.volume, in: 0...1, step: 0.01).accessibilityLabel("Initial speaker volume")
                        Text(prefs.volume, format: .percent.precision(.fractionLength(0)))
                            .monospacedDigit().frame(width: 48, alignment: .trailing)
                    }.accessibilityElement(children: .contain)
                    Text("Audio stays off until you turn it on. Changes to receiver defaults apply to new panes.")
                        .foregroundStyle(.secondary).font(.callout)
                }
                Button("Restore General Defaults") {
                    prefs.appearance = "System"
                    prefs.sidebar = true
                    prefs.waterfall = true
                    prefs.volume = 0.7
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("General", systemImage: "gearshape") }.tag(0)
            PluginManager(packs: .shared, tools: .shared)
                .tabItem { Label("Plugins", systemImage: "puzzlepiece.extension") }.tag(1)
        }
        .frame(width: 568, height: prefs.tab == 0 ? 350 : 580)
    }
}

struct ManagePluginsButton: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("Manage Plugins…") {
            AppPreferences.shared.tab = 1
            openSettings()
        }
    }
}

@MainActor
enum PluginActions {
    static func install(in store: ToolStore) {
        let panel = NSOpenPanel()
        panel.title = "Install ChromaSDR Plugin"
        panel.allowedContentTypes = [.bundle]
        panel.prompt = "Choose"
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            confirm(url, in: store, window: window)
        }
    }

    private static func confirm(_ url: URL, in store: ToolStore, window: NSWindow) {
        do {
            let info = try ToolInfo.inspect(url)
            let alert = NSAlert()
            alert.messageText = "Install \(info.name) \(info.version)?"
            alert.informativeText = "\(info.id)\n\(url.path)\n\nThis native plugin runs with ChromaSDR’s access to your Mac and radios when opened. Install only code from a source you trust."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Install")
            alert.addButton(withTitle: "Cancel")
            confirm(alert, window: window) { try store.install(url, approved: info) }
        } catch { PluginActions.report(error) }
    }

    static func remove(_ name: String, bundled: Bool, action: @escaping () throws -> Void) {
        let alert = NSAlert()
        alert.messageText = "Remove \(name)?"
        alert.informativeText = bundled
            ? "The pack will leave your active installation after restart. You can reinstall it from the app at any time."
            : "This deletes the installed copy. The original file is kept. Already loaded code stays in memory until quit."
        alert.addButton(withTitle: "Remove").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        confirm(alert, window: window, action: action)
    }

    private static func confirm(_ alert: NSAlert, window: NSWindow, action: @escaping () throws -> Void) {
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            do { try action() } catch { report(error) }
        }
    }

    static func report(_ error: Error) {
        NSApp.presentError(error)
    }
}

struct PluginManager: View {
    @ObservedObject var packs: FeaturePacks
    @ObservedObject var tools: ToolStore

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Installed tools") {
                    if tools.tools.isEmpty {
                        Text("Install a native tool bundle, then open it from the Plugins menu.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(tools.tools) { tool in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tool.info.name).fontWeight(.medium)
                                Text("Version \(tool.info.version) · \(tool.info.id)").font(.callout).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Toggle(tool.info.name, isOn: Binding(get: { tool.enabled }, set: { enabled in
                                do { try tools.enable(tool.id, enabled) } catch { PluginActions.report(error) }
                            })).labelsHidden().toggleStyle(.switch)
                            removeButton(tool.info.name) {
                                PluginActions.remove(tool.info.name, bundled: false) { try tools.remove(tool.id) }
                            }
                        }.accessibilityElement(children: .contain)
                    }
                }
                Section("Included feature packs") {
                    ForEach(PackID.allCases) { id in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(id.title).fontWeight(.medium)
                                Text(packs.removed.contains(id.id) ? "Removed · Original included with ChromaSDR" : id.summary)
                                    .font(.callout).foregroundStyle(.secondary)
                                if let issue = packs.failures[id], !packs.removed.contains(id.id) {
                                    Text(issue).foregroundStyle(.orange).lineLimit(2).help(issue)
                                } else if packs.loaded.contains(id) == packs.disabled.contains(id.id) {
                                    Text(packs.loaded.contains(id) ? "Turns off after restart" : "Turns on after restart")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if packs.removed.contains(id.id) {
                                Button("Reinstall") { packs.setInstalled(id, true) }
                            } else {
                                Toggle(id.title, isOn: Binding(
                                    get: { !packs.disabled.contains(id.id) },
                                    set: { packs.enable(id, $0) }
                                )).labelsHidden().toggleStyle(.switch)
                                removeButton(id.title) {
                                    PluginActions.remove(id.title, bundled: true) { packs.setInstalled(id, false) }
                                }
                            }
                        }.accessibilityElement(children: .contain)
                    }
                }
            }.formStyle(.grouped)
            Divider()
            HStack {
                Button("Install Plugin…") { PluginActions.install(in: tools) }
                Spacer()
                Button("Enable All") { configure(true) }
                Button("Core Only") { configure(false) }
            }.padding(.horizontal, 16).padding(.top, 12)
            Text("Restart ChromaSDR to apply changes to included packs.")
                .font(.callout).foregroundStyle(.secondary).padding(.vertical, 8)
        }
    }

    private func removeButton(_ name: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "trash") }
            .buttonStyle(.borderless).accessibilityLabel("Remove \(name)").help("Remove \(name)")
    }

    private func configure(_ enabled: Bool) {
        for id in PackID.allCases where !packs.removed.contains(id.id) { packs.enable(id, enabled) }
        do { for tool in tools.tools { try tools.enable(tool.id, enabled) } }
        catch { PluginActions.report(error) }
    }
}
