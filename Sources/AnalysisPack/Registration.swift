import ChromaSDRApp
import SwiftUI

@MainActor
package func makeAnalysisPack() -> FeaturePack {
    FeaturePack(.analysis(
        { AnyView(SensingPanel(session: $0, sensing: $0.sensing)) },
        { AnyView(ActivitySheet(session: $0)) },
        { ReceiverSensingMonitor() }
    ))
}

@_cdecl("ChromaSDR_Analysis_v1")
@MainActor
public func loadAnalysisPack() -> UnsafeMutableRawPointer {
    Unmanaged.passRetained(makeAnalysisPack()).toOpaque()
}
