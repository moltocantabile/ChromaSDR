import ChromaSDRCore
import ChromaSDRFeatures
import Darwin
import SwiftUI

package protocol SensingResult: Sendable {
    var signalStatistics: SignalStatisticsReport { get }
}

package protocol SensingMonitor: Actor {
    func reset()
    func process(_ slice: SpectrumSlice, reference: SpectrumSlice?, elapsedSeconds: Double) -> any SensingResult
}

@MainActor
package protocol ScriptConsole: AnyObject {
    func bind(to model: ReceiverSession)
    func sheet(summary: String, close: @escaping () -> Void) -> AnyView
}

// Pack factories use the host's Swift types. Build both sides together and
// change the entry point version when the contract changes.
package enum PackID: String, CaseIterable, Identifiable {
    case channels = "Channels", satellite = "Satellite", analysis = "Analysis"
    case traffic = "Traffic", python = "Python", control = "Control"

    case rtlOscillator = "RTLOscillator"

    var title: String { self == .rtlOscillator ? "RTL Oscillator" : id }
    package var id: String { rawValue }
    var summary: String {
        switch self {
        case .channels: "Saved channel lists, range scans and schedules"
        case .satellite: "Orbit predictions and Doppler tracking"
        case .analysis: "RF sensing, signal metrics and Activity Atlas"
        case .traffic: "Live ADS-B, UAT, AIS and airband controls"
        case .python: "Python console and radio automation"
        case .rtlOscillator: "R820T/2 oscillator transmitter and 32-FSK text reception"
        case .control: "Local Control API settings and access token"
        }
    }
}

@MainActor
package final class FeaturePack {
    package typealias ButtonFactory = @MainActor (ReceiverSession, ReceiverWorkspace, Bool) -> AnyView
    package typealias PanelFactory = @MainActor (ReceiverSession) -> AnyView
    package typealias ConsoleFactory = @MainActor (ReceiverSession) -> any ScriptConsole
    package typealias MonitorFactory = @MainActor () -> any SensingMonitor
    package typealias ControlFactory = @MainActor (ReceiverWorkspace, @escaping () -> Void) -> AnyView
    package typealias TrafficFactory = @MainActor (ReceiverSession, ReceiverWorkspace, TrafficDecoder?) -> AnyView

    package enum Content {
        case channels(ButtonFactory, PanelFactory)
        case satellite(ButtonFactory, PanelFactory)
        case analysis(PanelFactory, PanelFactory, MonitorFactory)
        case traffic(TrafficFactory)
        case python(ConsoleFactory)
        case control(ControlFactory)
        case rtlOscillator(@MainActor () -> any OscillatorSession, () -> Bool)

        var id: PackID {
            switch self {
            case .channels: .channels
            case .satellite: .satellite
            case .analysis: .analysis
            case .traffic: .traffic
            case .python: .python
            case .control: .control
            case .rtlOscillator: .rtlOscillator
            }
        }
    }
    let content: Content
    package init(_ content: Content) { self.content = content }
}

@MainActor
package final class FeaturePacks: ObservableObject {
    package static let shared = FeaturePacks()
    private let defaults: UserDefaults
    private static let key = "disabledFeaturePacks"
    private static let removedKey = "removedFeaturePacks"
    @Published package private(set) var removed: Set<String>
    @Published package private(set) var disabled: Set<String>
    package private(set) var failures: [PackID: String] = [:]
    package private(set) var loaded: Set<PackID> = []

    private(set) var channels, satellite: FeaturePack.ButtonFactory?
    private(set) var channelStatus, satelliteStatus, analysis, history: FeaturePack.PanelFactory?
    package private(set) var monitor: FeaturePack.MonitorFactory?
    private(set) var traffic: FeaturePack.TrafficFactory?
    private(set) var python: FeaturePack.ConsoleFactory?
    private(set) var control: FeaturePack.ControlFactory?

    package private(set) var oscillator: (@MainActor () -> any OscillatorSession)?
    private(set) var shutdownOscillators: (() -> Bool)?

    package init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        removed = Set(defaults.stringArray(forKey: Self.removedKey) ?? [])
        disabled = Set(defaults.stringArray(forKey: Self.key) ?? [])
    }

    // Original modules stay sealed in the app so an operator can restore them.
    package func setInstalled(_ id: PackID, _ installed: Bool) {
        if installed { removed.remove(id.id) } else { removed.insert(id.id) }
        defaults.set(removed.sorted(), forKey: Self.removedKey)
        enable(id, installed)
    }

    package func enable(_ id: PackID, _ enabled: Bool) {
        if enabled { disabled.remove(id.id) } else { disabled.insert(id.id) }
        defaults.set(disabled.sorted(), forKey: Self.key)
    }

    package func load(_ factory: (PackID) throws -> FeaturePack) {
        for id in PackID.allCases where !removed.contains(id.id) && !disabled.contains(id.id) && !loaded.contains(id) {
            do {
                let pack = try factory(id)
                guard pack.content.id == id else { throw PackError("Unexpected pack identity") }
                switch pack.content {
                case .channels(let button, let status): channels = button; channelStatus = status
                case .satellite(let button, let status): satellite = button; satelliteStatus = status
                case .analysis(let panel, let sheet, let factory):
                    analysis = panel
                    history = sheet
                    monitor = factory
                case .traffic(let panel): traffic = panel
                case .python(let sheet): python = sheet
                case .control(let sheet): control = sheet
                case .rtlOscillator(let create, let shutdown):
                    oscillator = create
                    shutdownOscillators = shutdown
                }
                loaded.insert(id)
                failures[id] = nil
            } catch {
                failures[id] = error.localizedDescription
            }
        }
    }

    private struct PackError: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    package func loadBundled(from directory: URL?) {
        load { id in
            guard let url = directory?.appendingPathComponent(id.id + ".bundle"),
                  FileManager.default.fileExists(atPath: url.path) else { throw PackError("Pack missing") }
            // Only resolve known first-party modules inside the application.
            // Swift type metadata and outstanding views require process lifetime.
            guard let handle = dlopen(url.path, RTLD_NOW | RTLD_LOCAL | RTLD_FIRST) else {
                throw PackError(dlerror().map { String(cString: $0) } ?? "Cannot load pack")
            }
            guard let symbol = dlsym(handle, "ChromaSDR_\(id.id)_v1") else {
                throw PackError("Incompatible pack version")
            }
            typealias Entry = @convention(c) () -> UnsafeMutableRawPointer
            let entry = unsafeBitCast(symbol, to: Entry.self)
            return Unmanaged<FeaturePack>.fromOpaque(entry()).takeRetainedValue()
        }
    }
}
