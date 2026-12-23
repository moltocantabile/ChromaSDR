import ChromaSDRApp
import ChromaSDRBuiltins
import Foundation

func featurePackTests() -> [TestCase] {
    var tests = [
        TestCase(name: "Dock icon follows the macOS interface style with a light fallback") {
            try expectEqual(AppIcon(systemStyle: "Dark").rawValue, "ChromaSDR-Dark")
            for style in [nil, "Light", "Unknown"] {
                try expectEqual(AppIcon(systemStyle: style).rawValue, "ChromaSDR-Light")
            }
        },
        TestCase(name: "feature packs enable all by default and persist a core-only launch") {
            try await MainActor.run {
                let key = "ChromaSDR.Tests.\(UUID())"
                guard let defaults = UserDefaults(suiteName: key) else { throw CocoaError(.fileWriteUnknown) }
                defer { defaults.removePersistentDomain(forName: key) }
                let packs = FeaturePacks(defaults: defaults)
                packs.load(bundledPack)
                try expectEqual(packs.loaded, Set(PackID.allCases))
                try expect(packs.monitor != nil && packs.oscillator != nil)
                for id in PackID.allCases { packs.enable(id, false) }
                try expectEqual(packs.loaded, Set(PackID.allCases))
                let core = FeaturePacks(defaults: defaults)
                var requests = [PackID]()
                core.load { requests.append($0); return bundledPack($0) }
                try expect(requests.isEmpty && core.loaded.isEmpty && core.monitor == nil && core.oscillator == nil)
                core.enable(.rtlOscillator, true)
                let isolated = FeaturePacks(defaults: defaults)
                isolated.load(bundledPack)
                try expectEqual(isolated.loaded, [.rtlOscillator])
                try expect(isolated.oscillator != nil && isolated.monitor == nil)
                core.enable(.rtlOscillator, false)
                core.enable(.analysis, true)
                let one = FeaturePacks(defaults: defaults)
                one.load(bundledPack)
                try expectEqual(one.loaded, [.analysis])
                try expect(one.monitor != nil)
                one.setInstalled(.analysis, false)
                let removed = FeaturePacks(defaults: defaults)
                removed.load(bundledPack)
                try expect(removed.loaded.isEmpty && removed.removed.contains("Analysis"))
                removed.setInstalled(.analysis, true)
                let restored = FeaturePacks(defaults: defaults)
                restored.load(bundledPack)
                try expectEqual(restored.loaded, [.analysis])
                try expect(restored.removed.isEmpty)
            }
        },
        TestCase(name: "feature packs and receiver preferences persist independently") {
            try await MainActor.run {
                let key = "ChromaSDR.Tests.\(UUID())"
                guard let defaults = UserDefaults(suiteName: key) else { throw CocoaError(.fileWriteUnknown) }
                defer { defaults.removePersistentDomain(forName: key) }
                let prefs = AppPreferences(defaults: defaults)
                try expect(prefs.sidebar && prefs.waterfall && prefs.volume == 0.7)
                prefs.waterfall = false
                prefs.sidebar = false
                prefs.volume = 0.35
                let again = AppPreferences(defaults: defaults)
                try expect(!again.sidebar && !again.waterfall && again.volume == 0.35)
                try expect(FeaturePacks(defaults: defaults).disabled.isEmpty)
                defaults.set(10, forKey: "initialVolume")
                try expectEqual(AppPreferences(defaults: defaults).volume, 1)
            }
        },
        TestCase(name: "feature packs reject non-tool files") {
            let file = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".bundle")
            defer { try? FileManager.default.removeItem(at: file) }
            try Data("invalid".utf8).write(to: file)
            try expect((try? ToolInfo.inspect(file)) == nil)
        },
        TestCase(name: "feature packs isolate missing and mismatched modules") {
            try await MainActor.run {
                let key = "ChromaSDR.Tests.\(UUID())"
                guard let defaults = UserDefaults(suiteName: key) else { throw CocoaError(.fileWriteUnknown) }
                defer { defaults.removePersistentDomain(forName: key) }
                let packs = FeaturePacks(defaults: defaults)
                packs.loadBundled(from: nil)
                try expectEqual(packs.failures.count, PackID.allCases.count)
                packs.load { bundledPack($0 == .python ? .traffic : $0) }
                try expectEqual(Set(packs.failures.keys), [.python])
                try expectEqual(packs.loaded, Set(PackID.allCases).subtracting([.python]))
                packs.load(bundledPack)
                try expect(packs.failures.isEmpty)
            }
        }
    ]
    if let fixture = ProcessInfo.processInfo.environment["CHROMASDR_TOOL_FIXTURE"] {
        tests.append(TestCase(name: "feature packs install, open and remove a signed native tool") {
            try await MainActor.run {
                let key = "ChromaSDR.Tests.\(UUID())"
                guard let defaults = UserDefaults(suiteName: key) else { throw CocoaError(.fileWriteUnknown) }
                let directory = URL.temporaryDirectory.appendingPathComponent(key)
                defer {
                    defaults.removePersistentDomain(forName: key)
                    try? FileManager.default.removeItem(at: directory)
                }
                let src = URL(fileURLWithPath: fixture)
                let info = try ToolInfo.inspect(src)
                let store = ToolStore(directory: directory, defaults: defaults)
                try store.install(src, approved: info)
                guard let tool = store.tools.first else { throw TestFailure("No installed tool") }
                try expect(tool.enabled)
                try expect((try? store.install(src, approved: info)) == nil)
                try store.enable(tool.id, false)
                let restored = ToolStore(directory: directory, defaults: defaults)
                try expect((try? restored.open(tool.id)) == nil)
                try restored.enable(tool.id, true)
                _ = try restored.open(tool.id)
                let copy = directory.appendingPathComponent(tool.id.uuidString + ".bundle")
                try Data("changed".utf8).write(to: copy, options: .atomic)
                try expect((try? restored.open(tool.id)) == nil)
                try restored.remove(tool.id)
                try expect(!FileManager.default.fileExists(atPath: copy.path))
                try expectEqual(try ToolInfo.inspect(src), info)
                try expect(ToolStore(directory: directory, defaults: defaults).tools.isEmpty)
            }
        })
    }
    return tests
}
