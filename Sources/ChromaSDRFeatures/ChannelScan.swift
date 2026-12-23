import ChromaSDRCore
import Foundation

/// A private copy of the receiver's route. Skip lasts only for this run.
package struct ChannelScan: Sendable {
    package private(set) var channels: [Bookmark]
    package private(set) var index: Int
    package var current: Bookmark? { channels.indices.contains(index) ? channels[index] : nil }
    private var lastActivitySeconds: Double?

    package init(channels: [Bookmark], startAt index: Int = 0) {
        self.channels = channels
        self.index = channels.indices.contains(index) ? index : 0
    }

    package mutating func next(skipping: Bool) {
        guard current != nil else { return }
        if skipping { channels.remove(at: index) } else { index += 1 }
        if index >= channels.count { index = 0 }
        lastActivitySeconds = nil
    }

    package enum Decision { case dwell, hold, advance }

    /// Use monotonic time since tuning finished, independent of the receiver's frame rate.
    package mutating func observe(elapsedSeconds: Double, levelDB: Double?, dwellSeconds: Double,
                                  holdAboveDB: Double?) -> Decision {
        if let threshold = holdAboveDB {
            if let levelDB, levelDB >= threshold { lastActivitySeconds = elapsedSeconds }
            if let lastActivitySeconds, elapsedSeconds - lastActivitySeconds < 1 { return .hold }
        } else {
            lastActivitySeconds = nil
        }
        return elapsedSeconds >= dwellSeconds ? .advance : .dwell
    }

    /// Compare the selected channel alone against the passband floor. Exclude direct-conversion
    /// DC leakage, which would otherwise hold a scan on every stop even on an empty frequency.
    package static func levelDB(_ slice: SpectrumSlice, for channel: Bookmark) -> Double? {
        guard slice.centerFrequency == channel.frequency,
              let center = slice.nearestBin(to: channel.frequency) else { return nil }
        let bandwidthHz = channel.channelBandwidthHz ?? {
            switch channel.mode {
            case .wfm: 160_000.0
            case .fm: 12_500.0
            case .am, .sam, .dsb: 8_000.0
            default: 6_000.0
            }
        }()
        guard bandwidthHz.isFinite, bandwidthHz > 0 else { return nil }
        let bins = slice.binsDBFS
        let width = Int(min(bandwidthHz / slice.sampleRate, 1) * Double(bins.count) / 2)
        let radius = min(max(2, width), min(center, bins.count - center - 1))
        guard radius >= 2 else { return nil }
        let lower = bins[(center - radius)...(center - 2)].max() ?? -.infinity
        let upper = bins[(center + 2)...(center + radius)].max() ?? -.infinity
        let level = max(lower, upper) - slice.noiseFloorDBFS
        return level.isFinite ? Double(level) : nil
    }

    package static let presets: [FrequencyList] = {
        func broadcast(_ name: String, firstKHz: Int, lastKHz: Int, stepKHz: Int) -> FrequencyList {
            FrequencyList(name: name, bookmarks: stride(from: firstKHz, through: lastKHz, by: stepKHz).map {
                Bookmark(name: String(format: "%.1f FM", Double($0) / 1_000),
                         frequency: Double($0) * 1_000, mode: .wfm)
            })
        }
        // USCG US VHF channel table, selected voice channels only. NOAA in frequency order.
        let marine: [(String, Double)] = [
            ("16 · Distress & calling", 156_800_000), ("09 · Calling", 156_450_000),
            ("06 · Intership safety", 156_300_000), ("12 · Port", 156_600_000),
            ("13 · Bridge to bridge", 156_650_000), ("14 · Port", 156_700_000),
            ("22A · Coast Guard liaison", 157_100_000), ("68 · Noncommercial", 156_425_000),
            ("69 · Noncommercial", 156_475_000), ("71 · Noncommercial", 156_575_000),
            ("72 · Intership", 156_625_000), ("78A · Noncommercial", 156_925_000)
        ]
        return [
            broadcast("FM radio · 100 kHz grid", firstKHz: 87_500, lastKHz: 108_000, stepKHz: 100),
            broadcast("FM radio · US", firstKHz: 88_100, lastKHz: 107_900, stepKHz: 200),
            FrequencyList(name: "Marine VHF voice · US", bookmarks: marine.map {
                Bookmark(name: $0.0, frequency: $0.1, mode: .fm)
            }),
            FrequencyList(name: "NOAA weather · US", bookmarks: (0..<7).map {
                let hz = 162_400_000 + Double($0) * 25_000
                return Bookmark(name: String(format: "NOAA %.3f", hz / 1e6), frequency: hz, mode: .fm)
            })
        ]
    }()
}
