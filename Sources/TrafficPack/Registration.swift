import ChromaSDRApp
import SwiftUI

@MainActor
package func makeTrafficPack() -> FeaturePack {
    FeaturePack(.traffic { session, workspace, decoder in
        if let decoder { return AnyView(TrafficControls(session: session, workspace: workspace, decoder: decoder)) }
        return AnyView(AirbandControls(session: session, workspace: workspace))
    })
}

@_cdecl("ChromaSDR_Traffic_v1")
@MainActor
public func loadTrafficPack() -> UnsafeMutableRawPointer {
    Unmanaged.passRetained(makeTrafficPack()).toOpaque()
}
