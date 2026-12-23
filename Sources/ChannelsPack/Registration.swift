import ChromaSDRApp
import SwiftUI

@MainActor
package func makeChannelsPack() -> FeaturePack {
    FeaturePack(.channels(
        { AnyView(ChannelScanButton(session: $0, workspace: $1, compact: $2)) },
        { AnyView(ChannelScanStatus(scanner: $0.channelScanner)) }
    ))
}

@_cdecl("ChromaSDR_Channels_v1")
@MainActor
public func loadChannelsPack() -> UnsafeMutableRawPointer {
    Unmanaged.passRetained(makeChannelsPack()).toOpaque()
}
