import ChromaSDRApp
import ChromaSDRBuiltins
import ChromaSDRScripting
import Foundation

@main
struct ChromaSDRTests {
    static func main() async {
        PythonScriptEngine.runWorkerIfRequested()
        FeaturePacks.shared.load(bundledPack)
        let cases = featurePackTests() + recordingLibraryTests() + coreTests() + hardwareTests() + featuresTests() + scriptingTests() + scriptedTXTests() + sensingTests()
            + iqPlaybackTests() + ofdmTests() + ofdmaAllocationTests() + legacyWiFiTests() + duplexTests() + sstvTests() + remoteTests()
            + iioErrorPointerTests() + plutoDuplexTests() + duplexLabTests() + txSignalTests() + robot36TXTests()
            + signalStatisticsTests() + audioDSPTests() + aviationTests() + aisTests()
            + spectrumControlsTests() + iqCorrectionTests() + dspRoutingTests() + audioOutputTests() + audioDeviceTests()
            + amDemodulatorTests() + scanCoverageTests() + wavPlaybackTests() + samTests() + audioLimiterTests()
            + nfmTests() + spectrumInteractionTests() + waterfallTests() + spectrumEventTests() + frequencyManagerTests() + interchangeTests() + spyServerTests()
            + multiSliceTests() + wfmStereoTests() + rdsTests() + vfoDemodulatorTests() + receiverProcessorTests()
            + rdsTapTests() + multiSliceStressTests() + udpAudioTests() + dsbTests() + biasTeeTests() + rtlAsyncTests()
            + fundamentalTextTests() + rtlOscillatorTests() + rtlOscillatorUITests()
            + audioNetworkIntegrationTests() + ax25Tests() + ax25TXTests() + motionClipTests()
            + controlAPITests() + controlWorkspaceTests() + controlTelemetryTests() + controlUISmokeTests() + recordingUISmokeTests()
            + controlHardwareTests() + radioSoakTests() + duplexProbeTests()
            + decoderRegistryTests() + decoderMotionIntegrationTests() + controlAPIClientTests() + aprsTests()
            + aprsIntegrationTests() + pocsagTests() + pocsagIntegrationTests()
            + audioOutputRateIntegrationTests() + audioNoiseReductionTests() + morseTests()
            + morseIntegrationTests() + rigctlTests() + dtmfTests() + dtmfIntegrationTests()
            + trafficOutputTests() + satelliteTrackingTests() + channelScheduleTests()
        let filter = ProcessInfo.processInfo.environment["CHROMASDR_TEST_FILTER"]
        let selected = filter.map { needle in
            cases.filter { $0.name.localizedCaseInsensitiveContains(needle) }
        } ?? cases
        guard !selected.isEmpty else {
            fputs("No tests matched CHROMASDR_TEST_FILTER=\(filter ?? "")\n", stderr)
            exit(2)
        }
        let failures = await runTests(selected)
        exit(failures == 0 ? 0 : 1)
    }
}
