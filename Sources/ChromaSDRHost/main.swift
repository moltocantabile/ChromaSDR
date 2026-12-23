import ChromaSDRApp
import ChromaSDRScripting
import SwiftUI

PythonScriptEngine.runWorkerIfRequested()
if CommandLine.arguments.contains("--check-packs") {
    let packs = FeaturePacks(defaults: UserDefaults(suiteName: UUID().uuidString) ?? .standard)
    packs.loadBundled(from: Bundle.main.builtInPlugInsURL)
    for id in PackID.allCases {
        print("\(id.id) · \(packs.failures[id] ?? "Loaded")")
    }
    exit(packs.loaded.count == PackID.allCases.count ? 0 : 1)
}
FeaturePacks.shared.loadBundled(from: Bundle.main.builtInPlugInsURL)
ChromaSDRApp.main()
