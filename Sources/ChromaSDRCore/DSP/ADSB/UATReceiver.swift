import Foundation

/// 978 MHz UAT ADS-B downlink. Two half-symbol timing phases share one FM discriminator.
package final class UATReceiver {
    package static let frequencyHz = 978_000_000.0
    package static let ratesHz = 2_000_000.0...6_400_000.0
    private static let bitRate = 25e6 / 24
    private var rate = 0.0, center = 0.0
    private var samples: UInt64 = 0
    private var continuity = IQContinuity()
    private var previous = SIMD2<Float>.zero
    private var lastHz = Float.zero
    private var phase = 0.0
    private var tick = 0
    private var lastMessageTick = -10
    private var lanes = [Timing(), Timing()]
    private var aircraft: [Int: ADSBAircraft] = [:]
    private var snapshot = ADSBSnapshot()
    package init() {}

    package func process(_ buffer: IQBuffer) -> ADSBSnapshot {
        let retune = buffer.sampleRate != rate || buffer.centerFrequency != center || rate == 0
        if continuity.observe(buffer) || retune {
            lanes = [Timing(), Timing()]
            previous = .zero
            lastHz = 0
            phase = 0
            tick = 0
            lastMessageTick = -10
        }
        if retune {
            rate = buffer.sampleRate
            center = buffer.centerFrequency
            samples = 0
            aircraft.removeAll()
            snapshot = ADSBSnapshot()
            if !Self.ratesHz.contains(rate) {
                snapshot.issue = "Select a sample rate from 2 to 6.4 MS/s."
            } else if !(abs(center - Self.frequencyHz) <= min(100_000, rate / 2 - 900_000)) {
                snapshot.issue = "Center the receiver at 978 MHz."
            }
        }
        guard snapshot.issue == nil else { return snapshot }
        let original = snapshot.frames
        let step = rate / (2 * Self.bitRate)
        let offset = Float(Self.frequencyHz - center)
        let hz = Float(rate / (2 * .pi))
        for i in 0..<buffer.count {
            let point = SIMD2(buffer.real(i), buffer.imaginary(i))
            let x = previous.x * point.x + previous.y * point.y
            let y = previous.x * point.y - previous.y * point.x
            previous = point
            let delta = atan2(y, x) * hz - offset
            let value = delta.isFinite ? delta : 0
            while phase < 1 {
                let interpolated = lastHz + Float(phase) * (value - lastHz)
                let power = point.x * point.x + point.y * point.y
                if let (frame, dbfs) = lanes[tick & 1].receive(interpolated, power: power.isFinite ? power : 0),
                   tick - lastMessageTick > 4 {
                    record(frame, at: Double(samples + UInt64(i)) / rate, dbfs: dbfs)
                    lastMessageTick = tick
                }
                phase += step
                tick += 1
            }
            phase -= 1
            lastHz = value
        }
        samples += UInt64(buffer.count)
        let now = Double(samples) / rate
        if original != snapshot.frames || now - snapshot.sampleSeconds >= 0.5 {
            aircraft = aircraft.filter { now - $0.value.lastSeenSeconds < 60 }
            snapshot.aircraft = aircraft.values.sorted { $0.lastSeenSeconds > $1.lastSeenSeconds }
            snapshot.sampleSeconds = now
        }
        return snapshot
    }

    private func record(_ report: UATMessage, at seconds: Double, dbfs: Double) {
        let id = report.trackID
        if aircraft[id] == nil, aircraft.count >= 256,
           let oldest = aircraft.values.min(by: { $0.lastSeenSeconds < $1.lastSeenSeconds }) {
            aircraft.removeValue(forKey: oldest.id)
        }
        var track = aircraft[id] ?? ADSBAircraft(id: id)
        track.update(report, seconds: seconds, levelDBFS: dbfs)
        aircraft[id] = track
        snapshot.frames += 1
    }

    private struct Timing {
        private static let sync: UInt64 = 0xEACDDA4E2
        private var shift: UInt64 = 0
        private var history = [Float](repeating: 0, count: 36)
        private var cursor = 0
        private var threshold: Float = 0
        private var bitIndex = -1
        private var word = [UInt8](repeating: 0, count: 48)
        private var totalPower: Float = 0

        mutating func receive(_ frequency: Float, power: Float) -> (UATMessage, Double)? {
            if bitIndex < 0 {
                history[cursor] = frequency
                cursor = (cursor + 1) % 36
                shift = ((shift << 1) | (frequency > 0 ? 1 : 0)) & 0xFFFFFFFFF
                guard (shift ^ Self.sync).nonzeroBitCount <= 3 else { return nil }
                var high: Float = 0, low: Float = 0
                for i in 0..<36 {
                    let f = history[(cursor + i) % 36]
                    if Self.sync & (1 << (35 - i)) != 0 { high += f }
                    else { low += f }
                }
                high /= Float(Self.sync.nonzeroBitCount)
                low /= Float(36 - Self.sync.nonzeroBitCount)
                guard high - low > 180_000 else { return nil }
                threshold = (high + low) * 0.5
                totalPower = 0
                bitIndex = 0
                return nil
            }
            totalPower += power
            let index = bitIndex / 8
            word[index] = (word[index] << 1) | (frequency > threshold ? 1 : 0)
            bitIndex += 1
            // Payload length itself can be damaged. Validate the short word independently.
            guard bitIndex == 240 || bitIndex == 384 else { return nil }
            if let message = UATMessage(Array(word.prefix(bitIndex / 8))) {
                let dbfs = 10 * log10(max(1e-16, Double(totalPower) / Double(bitIndex)))
                bitIndex = -1
                shift = 0
                return (message, dbfs)
            }
            if bitIndex == 384 { bitIndex = -1; shift = 0 }
            return nil
        }
    }
}
