import Foundation

package struct ADSBSnapshot: Equatable, Sendable {
    package var aircraft: [ADSBAircraft] = []
    package var frames = 0
    package var sampleSeconds = 0.0
    package var issue: String?
    package init() {}
}

/// Single-owner streaming detector. Track time follows input samples so accelerated playback
/// pairs CPR reports and ages out aircraft on the same time scale as live reception.
package final class ADSBReceiver {
    package static let frequencyHz = 1_090_000_000.0
    package static let ratesHz = 2_000_000.0...6_400_000.0
    private var continuity = IQContinuity()
    private var rateHz = 0.0
    private var centerHz = 0.0
    private var samples: Int64 = 0
    private var tracks = [Int: ADSBAircraft]()
    private var positions = [Int: PositionCPR]()
    private let reference: ADSBReference?
    private var level: [Float] = []
    private var timings: [[Int]] = []
    private var fractional: [[Phase]] = []
    private var iqHistory: [Float] = []
    private var frameSize = 0
    private var frameTotal = 0
    private var nextRefresh = 0.0
    private var snapshot = ADSBSnapshot()
    package var onFrame: (@Sendable (ADSBMessage, Double, Double) -> Void)?
    package init(reference: ADSBReference? = nil) { self.reference = reference }

    /// Four half-microsecond pulses at chips 0, 2, 7, 9 precede 112 Manchester-coded bits.
    /// Compute sample offsets once per rate, avoiding a resampler and per-bit drift.
    private func configure(_ buffer: IQBuffer) {
        centerHz = buffer.centerFrequency
        rateHz = buffer.sampleRate
        frameTotal = 0
        samples = 0
        nextRefresh = 0
        tracks.removeAll()
        positions.removeAll()
        level.removeAll(keepingCapacity: true)
        iqHistory.removeAll(keepingCapacity: true)
        continuity = IQContinuity()
        snapshot = ADSBSnapshot()
        guard Self.ratesHz.contains(rateHz) else {
            snapshot.issue = "Select a sample rate from 2 to 6.4 MS/s."
            return
        }
        guard abs(centerHz - Self.frequencyHz) <= rateHz / 2 - 950_000 else {
            snapshot.issue = "Center the receiver at 1090 MHz to capture the pulses."
            return
        }
        let scale = rateHz / 2_000_000
        frameSize = Int((240 * scale).rounded())
        timings = []
        fractional = []
        for phase in [0.0, 0.25, -0.25, -0.49, 0.49] {
            let offsets = (0..<240).map { min(frameSize - 1, Int((Double($0) * scale + phase).rounded())) }
            if !timings.contains(offsets) {
                timings.append(offsets)
                if rateHz < 2_500_000 {
                    fractional.append((16..<240).map { Phase(Double($0) * scale + phase, count: frameSize) })
                }
            }
        }
    }

    package func process(_ iq: IQBuffer) -> ADSBSnapshot {
        if rateHz == 0 || iq.sampleRate != rateHz || iq.centerFrequency != centerHz { configure(iq) }
        guard snapshot.issue == nil else { return snapshot }
        if continuity.observe(iq) {
            positions.removeAll()
            level.removeAll(keepingCapacity: true)
            iqHistory.removeAll(keepingCapacity: true)
        }
        let startSeconds = Double(samples - Int64(level.count)) / rateHz
        samples += Int64(iq.count)
        if !fractional.isEmpty { iqHistory.append(contentsOf: iq.samples.prefix(2 * iq.count)) }
        level.reserveCapacity(level.count + iq.count)
        for index in 0..<iq.count {
            let i = iq.real(index)
            let q = iq.imaginary(index)
            level.append(i * i + q * q)
        }
        let previousTotal = frameTotal
        var cursor = 0
        let last = level.count - frameSize
        while cursor <= last {
            if level[cursor] > level[cursor + timings[0][1]], let message = decode(at: cursor) {
                let power = (level[cursor] + level[cursor + timings[0][2]]) * 0.5
                accept(message, seconds: startSeconds + Double(cursor) / rateHz, levelDBFS: 10 * log10(Double(max(power, 1e-16))))
                cursor += frameSize
            } else {
                cursor += 1
            }
        }
        if cursor > 0 {
            level.removeFirst(cursor)
            if !fractional.isEmpty { iqHistory.removeFirst(2 * cursor) }
        }
        let now = Double(samples) / rateHz
        if frameTotal != previousTotal || now >= nextRefresh {
            tracks = tracks.filter { now - $0.value.lastSeenSeconds < 60 }
            positions = positions.filter { now - $0.value.time <= $0.value.validitySeconds }
            snapshot.aircraft = tracks.values.sorted { $0.lastSeenSeconds > $1.lastSeenSeconds }
            snapshot.frames = frameTotal
            snapshot.sampleSeconds = now
            nextRefresh = now + 0.5
        }
        return snapshot
    }

    private func decode(at cursor: Int) -> ADSBMessage? {
        for (index, t) in timings.enumerated() {
            let p0 = level[cursor]
            let p1 = level[cursor + t[2]]
            let p2 = level[cursor + t[7]]
            let p3 = level[cursor + t[9]]
            guard p0 > level[cursor + t[1]], p1 > level[cursor + t[3]],
                  p2 > level[cursor + t[6]], p3 > level[cursor + t[10]] else { continue }
            let signal = p0 + p1 + p2 + p3
            let noise = level[cursor + t[4]] + level[cursor + t[5]] + level[cursor + t[12]] + level[cursor + t[14]]
            guard signal > 3 * noise, min(p0, p1, p2, p3) > signal * 0.025 else { continue }
            // DF17 and DF18 both begin with 100, followed by 01 or 10.
            guard level[cursor + t[16]] > level[cursor + t[17]],
                  level[cursor + t[18]] < level[cursor + t[19]],
                  level[cursor + t[20]] < level[cursor + t[21]],
                  (level[cursor + t[22]] > level[cursor + t[23]]) !=
                  (level[cursor + t[24]] > level[cursor + t[25]]) else { continue }
            var bytes = [UInt8](repeating: 0, count: 14)
            for bit in 0..<112 {
                let chip = 16 + 2 * bit
                if level[cursor + t[chip]] > level[cursor + t[chip + 1]] {
                    bytes[bit >> 3] |= 0x80 >> (bit & 7)
                }
            }
            if let message = ADSBMessage(bytes) { return message }
            if !fractional.isEmpty {
                let phases = fractional[index]
                for bit in 0..<112 {
                    let a = phases[bit * 2].power(iqHistory, at: cursor)
                    let b = phases[bit * 2 + 1].power(iqHistory, at: cursor)
                    if bit % 8 == 0 { bytes[bit >> 3] = 0 }
                    if a > b { bytes[bit >> 3] |= 0x80 >> (bit & 7) }
                }
                if let message = ADSBMessage(bytes) { return message }
            }
        }
        return nil
    }

    // At rates close to 2 MS/s chip centers drift across sampling instants. Only
    // interpolate plausible extended squitters that failed the cheaper hard decision.
    private struct Phase {
        let offset: Int
        let taps: SIMD8<Float>

        init(_ chip: Double, count: Int) {
            let first = min(Int(floor(chip)) - 3, count - 8)
            offset = 2 * first
            var weights = SIMD8<Float>.zero
            for i in 0..<8 {
                let x = Double(first + i) - chip
                guard abs(x) < 4 else { continue }
                let t = Double.pi * x
                weights[i] = t == 0 ? 1 : Float(sin(t) * sin(t / 4) * 4 / (t * t))
            }
            taps = weights
        }

        func power(_ iq: [Float], at index: Int) -> Float {
            var x: Float = 0
            var y: Float = 0
            let start = 2 * index + offset
            for k in 0..<8 {
                x += iq[start + 2 * k] * taps[k]
                y += iq[start + 2 * k + 1] * taps[k]
            }
            return x * x + y * y
        }
    }

    private func accept(_ message: ADSBMessage, seconds: Double, levelDBFS: Double) {
        let id = message.trackID
        if tracks[id] == nil, tracks.count >= 256,
           let oldest = tracks.min(by: { $0.value.lastSeenSeconds < $1.value.lastSeenSeconds })?.key {
            tracks.removeValue(forKey: oldest)
            positions.removeValue(forKey: oldest)
        }
        var aircraft = tracks[id] ?? ADSBAircraft(id: id)
        aircraft.update(message, seconds: seconds, levelDBFS: levelDBFS)
        if (5...18).contains(message.typeCode) || (20...22).contains(message.typeCode) {
            let current = PositionCPR(message, at: seconds)
            if let previous = positions[id], let point = current.position(pair: previous, reference: reference) {
                aircraft.locate(point)
            }
            positions[id] = current
        }
        tracks[id] = aircraft
        frameTotal += 1
        onFrame?(message, seconds, levelDBFS)
    }
}
