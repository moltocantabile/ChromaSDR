import ChromaSDRCore
import Foundation

/// VHF COM channel names. The 8.33 kHz plan labels three carriers in every 25 kHz block.
package enum AirbandSpacing: String, CaseIterable, Sendable {
    case wide = "25 kHz"
    case narrow = "8.33 kHz"

    package var stepHz: Double { self == .wide ? 25_000 : 25_000 / 3 }
    package var count: Int { self == .wide ? 760 : 2_280 }

    package func carrierHz(_ index: Int) -> Double {
        118_000_000 + Double(index) * stepHz
    }

    package func channel(_ index: Int) -> String {
        let kHz: Int
        switch self {
        case .wide: kHz = 118_000 + index * 25
        case .narrow: kHz = 118_000 + index / 3 * 25 + (index % 3 + 1) * 5
        }
        return String(format: "%d.%03d", kHz / 1_000, kHz % 1_000)
    }

    package func index(channel: String) -> Int? {
        guard let hz = FrequencyParser.parse(channel), (118_000_000...136_995_000).contains(hz) else { return nil }
        let delta = (hz - 118_000_000) / 1_000
        guard abs(delta - delta.rounded()) < 1e-6 else { return nil }
        let kHz = Int(delta.rounded())
        let block = kHz / 25
        let remainder = kHz % 25
        switch self {
        case .wide: return remainder == 0 ? block : nil
        case .narrow: return [5, 10, 15].contains(remainder) ? block * 3 + remainder / 5 - 1 : nil
        }
    }

    package func nearestIndex(to frequencyHz: Double) -> Int {
        let index = ((frequencyHz - 118_000_000) / stepHz).rounded()
        return index.isFinite ? Int(min(max(index, 0), Double(count - 1))) : 0
    }

    package func scan(sampleRateHz: Double) -> ScanConfiguration {
        ScanConfiguration(startFrequency: carrierHz(0), endFrequency: carrierHz(count - 1),
                          stepHz: min(sampleRateHz * 0.65, 1_500_000), dwellSeconds: 0.12)
    }

    package func snap(_ signals: [DetectedSignal]) -> [DetectedSignal] {
        signals.compactMap { signal in
            guard signal.frequencyHz.isFinite else { return nil }
            let hz = carrierHz(nearestIndex(to: signal.frequencyHz))
            guard abs(hz - signal.frequencyHz) <= stepHz / 2 else { return nil }
            return DetectedSignal(id: signal.id, frequencyHz: hz, powerDBFS: signal.powerDBFS,
                                  prominenceDB: signal.prominenceDB, binIndex: signal.binIndex)
        }
    }
}
