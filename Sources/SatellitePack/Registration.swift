import ChromaSDRApp
import SwiftUI

@MainActor
package func makeSatellitePack() -> FeaturePack {
    FeaturePack(.satellite(
        { AnyView(SatelliteButton(tracker: $0.satelliteTracker, session: $0, workspace: $1, compact: $2)) },
        { AnyView(SatelliteStatus(tracker: $0.satelliteTracker)) }
    ))
}

@_cdecl("ChromaSDR_Satellite_v1")
@MainActor
public func loadSatellitePack() -> UnsafeMutableRawPointer {
    Unmanaged.passRetained(makeSatellitePack()).toOpaque()
}
