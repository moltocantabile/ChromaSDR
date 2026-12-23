import ChromaSDRCore
import Foundation

/// Advisory only. RTLStreamGuard owns transport failures and protects recording.
package struct RTLSampleDiagnostics {
    package enum Finding: String, Sendable {
        case fewLevels = "RTL sample check · At most two levels per I/Q component. Check gain and antenna. Sensitivity unverified."
        case repeating = "RTL sample check · 1,880-pair pattern repeats. A periodic signal or stale data can cause this. Check after retuning."
    }

    private var finding: Finding?
    private var first: ContinuousClock.Instant?
    private var last: ContinuousClock.Instant?
    package private(set) var diagnostic: String?

    package init() {}

    /// Inspect a bounded prefix of the raw display block, before any I/Q correction.
    package static func inspect(_ buffer: IQBuffer) -> Finding? {
        guard !buffer.discontinuity, buffer.count >= 256 else { return nil }
        let period = 1_880 * 2 * MemoryLayout<Float>.stride
        let repeats = buffer.samples.withUnsafeBytes { bytes in
            guard bytes.count >= 4 * period, let start = bytes.baseAddress else { return false }
            // Four exact FIFO periods, as in verify-ota-iq.py. Exclude constant input.
            let pair = 2 * MemoryLayout<Float>.stride
            return memcmp(start, start + period, 3 * period) == 0 &&
                memcmp(start, start + pair, period - pair) != 0
        }
        if repeats { return .repeating }
        let samples = buffer.samples
        let firstI = samples[0], firstQ = samples[1]
        var secondI = firstI, secondQ = firstQ
        for index in 1..<min(buffer.count, 1_024) {
            let i = samples[index * 2], q = samples[index * 2 + 1]
            if i != firstI {
                if secondI != firstI && secondI != i { return nil }
                secondI = i
            }
            if q != firstQ {
                if secondQ != firstQ && secondQ != q { return nil }
                secondQ = q
            }
        }
        return .fewLevels
    }

    package mutating func observe(_ next: Finding?, at time: ContinuousClock.Instant) {
        defer { last = time }
        guard let next, next == finding, let first, let last, time >= last,
              time - last <= .milliseconds(500) else {
            finding = next
            first = time
            diagnostic = nil
            return
        }
        if time - first >= .seconds(2) { diagnostic = next.rawValue }
    }
}

/// Counts complex samples completed by the receiver pipeline. Device indices can
/// stay continuous even when less than one second of I/Q arrives per second.
package struct ReceiverPacing {
    package struct Reading {
        package let samplesPerSecond: Double
        package let fractionOfNominal: Double
        package let warningPercent: Int?
        package let diagnostic: String
    }

    private var start: ContinuousClock.Instant?
    private var initialSamples = 0
    private var nominalRateHz = 0.0
    private var warmingUp = true
    package private(set) var reading: Reading?

    package init() {}

    package mutating func observe(totalSamples: Int, rateHz: Double, transport: DeviceTransport,
                                  at time: ContinuousClock.Instant) {
        guard rateHz.isFinite, rateHz > 0, totalSamples >= 0 else {
            self = Self()
            return
        }
        guard let start, time >= start, rateHz == nominalRateHz, totalSamples >= initialSamples else {
            self = Self()
            self.start = time
            initialSamples = totalSamples
            nominalRateHz = rateHz
            return
        }
        let elapsed = start.duration(to: time)
        guard elapsed >= (warmingUp ? .milliseconds(500) : .seconds(2)) else { return }
        defer {
            self.start = time
            initialSamples = totalSamples
        }
        if warmingUp {
            warmingUp = false
            return
        }
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let measured = Double(totalSamples - initialSamples) / seconds
        let fraction = measured / rateHz
        // Hysteresis keeps a marginal radio link from flashing a warning on every window.
        let slow = fraction < (reading?.warningPercent == nil ? 0.80 : 0.90)
        let paced = transport != .simulator && transport != .remote
        reading = Reading(
            samplesPerSecond: measured, fractionOfNominal: fraction,
            warningPercent: paced && slow ? Int((fraction * 100).rounded()) : nil,
            diagnostic: String(format: "Processing pace · %.3f MS/s · %.1f%% of %.3f MS/s nominal over %.2f s",
                               measured / 1e6, fraction * 100, rateHz / 1e6, seconds)
        )
    }
}
