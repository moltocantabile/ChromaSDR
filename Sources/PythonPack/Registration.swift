import ChromaSDRApp
import SwiftUI

@MainActor
package func makePythonPack() -> FeaturePack {
    FeaturePack(.python { ScriptingController(model: $0) })
}

@_cdecl("ChromaSDR_Python_v1")
@MainActor
public func loadPythonPack() -> UnsafeMutableRawPointer {
    Unmanaged.passRetained(makePythonPack()).toOpaque()
}
