import ChromaSDRApp
import AnalysisPack
import ChannelsPack
import ControlPack
import PythonPack
import SatellitePack
import TrafficPack
import RTLOscillatorPack

// SwiftPM launches and the test executable use the same pack factories.
@MainActor
package func bundledPack(_ id: PackID) -> FeaturePack {
    switch id {
    case .channels: makeChannelsPack()
    case .satellite: makeSatellitePack()
    case .analysis: makeAnalysisPack()
    case .traffic: makeTrafficPack()
    case .control: makeControlPack()
    case .python: makePythonPack()
    case .rtlOscillator: makeRTLOscillatorPack()
    }
}
