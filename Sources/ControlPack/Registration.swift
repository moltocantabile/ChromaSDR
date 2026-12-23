import ChromaSDRApp
import SwiftUI

@MainActor
package func makeControlPack() -> FeaturePack {
    FeaturePack(.control { AnyView(ControlAPISheet(workspace: $0, onClose: $1)) })
}

@_cdecl("ChromaSDR_Control_v1")
@MainActor
public func loadControlPack() -> UnsafeMutableRawPointer {
    Unmanaged.passRetained(makeControlPack()).toOpaque()
}
