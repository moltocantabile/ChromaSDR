import ChromaSDRApp

@MainActor
package func makeRTLOscillatorPack() -> FeaturePack {
    FeaturePack(.rtlOscillator({ RTLOscillatorController() }, RTLOscillator.shutdown))
}

@_cdecl("ChromaSDR_RTLOscillator_v1")
@MainActor
public func loadRTLOscillatorPack() -> UnsafeMutableRawPointer {
    Unmanaged.passRetained(makeRTLOscillatorPack()).toOpaque()
}
