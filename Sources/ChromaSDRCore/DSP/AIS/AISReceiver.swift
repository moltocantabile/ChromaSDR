import Foundation

package struct AISVessel: Identifiable, Equatable, Sendable {
    package let id: Int
    package var mmsi: String { String(format: "%09d", id) }
    package var name: String?
    package var callsign: String?
    package var speedKnots: Double?
    package var courseDegrees: Double?
    package var latitude: Double?
    package var longitude: Double?
    package var channel = ""
    package var messageType = 0
    package var messageCount = 0
    package var lastSeenSeconds = 0.0
    package var lastPositionSeconds: Double?
}

package struct AISSnapshot: Equatable, Sendable {
    package var vessels: [AISVessel] = []
    package var framesA = 0
    package var framesB = 0
    package var frames: Int { framesA + framesB }
    package var sampleSeconds = 0.0
    package var issue: String?
    package init() {}
}

/// Full-span, simultaneous AIS 1 and AIS 2 demodulation. All state belongs to one I/Q consumer.
package final class AISReceiver {
    package static let centerHz = 162_000_000.0
    package static let ratesHz = 96_000.0...6_400_000.0
    private var rate = 0.0
    private var center = 0.0
    private var seconds = 0.0
    private var continuity = IQContinuity()
    private var decimator: CICDecimator?
    private var receivers: [AISChannel] = []
    private var snapshot = AISSnapshot()
    package var onFrame: (@Sendable ([UInt8], Bool) -> Void)?
    private var vessels = [Int: AISVessel]()
    package init() {}

    private func configure(_ buffer: IQBuffer) {
        if buffer.sampleRate != rate || buffer.centerFrequency != center {
            vessels.removeAll()
            seconds = 0
            snapshot = AISSnapshot()
        }
        rate = buffer.sampleRate
        center = buffer.centerFrequency
        receivers.removeAll()
        decimator = nil
        guard Self.ratesHz.contains(rate) else {
            snapshot.issue = "Select a sample rate from 96 kS/s to 6.4 MS/s."
            return
        }
        let factor = max(1, Int(rate / 192_000))
        let channelRate = rate / Double(factor)
        let offsetHz = Self.centerHz - center
        guard abs(offsetHz) + 37_500 <= channelRate / 2 else {
            snapshot.issue = "Center the receiver at 162 MHz to cover both AIS channels."
            return
        }
        if factor > 1 { decimator = CICDecimator(factor: factor, inputRate: rate) }
        receivers = [-25_000.0, 25_000].map { AISChannel(rate: channelRate, offsetHz: offsetHz + $0) }
    }

    package func process(_ buffer: IQBuffer) -> AISSnapshot {
        let gap = continuity.observe(buffer)
        if gap || rate != buffer.sampleRate || center != buffer.centerFrequency || rate == 0 {
            configure(buffer)
        }
        guard snapshot.issue == nil, buffer.samples.count.isMultiple(of: 2) else { return snapshot }
        let input = decimator?.process(buffer.samples) ?? buffer.samples
        let before = snapshot.frames
        for (index, receiver) in receivers.enumerated() {
            for frame in receiver.process(input) {
                guard let report = AISReport(frame) else { continue }
                onFrame?(Array(frame.dropLast(2)), index == 1)
                if index == 0 { snapshot.framesA += 1 } else { snapshot.framesB += 1 }
                if vessels[report.id] == nil, vessels.count >= 256,
                   let oldest = vessels.min(by: { $0.value.lastSeenSeconds < $1.value.lastSeenSeconds })?.key {
                    vessels.removeValue(forKey: oldest)
                }
                var vessel = vessels[report.id] ?? AISVessel(id: report.id)
                report.apply(to: &vessel, seconds: seconds, channel: index == 0 ? "A" : "B")
                vessels[report.id] = vessel
            }
        }
        seconds += Double(buffer.count) / rate
        if snapshot.frames != before || seconds - snapshot.sampleSeconds >= 1 {
            snapshot.sampleSeconds = seconds
            vessels = vessels.filter { seconds - $0.value.lastSeenSeconds < 300 }
            snapshot.vessels = vessels.values.sorted { $0.lastSeenSeconds > $1.lastSeenSeconds }
        }
        return snapshot
    }
}

private final class AISChannel {
    private static let outputRate = 76_800.0
    private let filter: PolyphaseComplexResampler
    private let rotation: SIMD2<Float>
    private var previous = SIMD2<Float>.zero
    private var phase = 0
    private var window = [Float](repeating: 0, count: 8)
    private var sum: Float = 0
    private var symbolCount = 0
    private var lastFrame: [UInt8] = []
    private var lastFrameAt = -100
    private var candidates = [Slicer](repeating: Slicer(), count: 8 * 5)
    private static let thresholds: [Float] = [0, 1_100, -1_100, 2_200, -2_200]

    init(rate: Double, offsetHz: Double) {
        filter = PolyphaseComplexResampler(inputRate: rate, outputRate: Self.outputRate,
                                            band: .init(cutoffHz: 8_000, centerHz: offsetHz))
        let phase = 2 * Double.pi * offsetHz / Self.outputRate
        rotation = SIMD2(Float(cos(phase)), Float(sin(phase)))
    }

    func process(_ samples: [Float]) -> [[UInt8]] {
        let filtered = filter.process(samples)
        var frames = [[UInt8]]()
        for i in filtered.real.indices {
            let current = SIMD2(filtered.real[i], filtered.imaginary[i])
            let real = current.x * previous.x + current.y * previous.y
            let imaginary = current.y * previous.x - current.x * previous.y
            previous = current
            let delta = atan2(imaginary * rotation.x - real * rotation.y, real * rotation.x + imaginary * rotation.y)
            let hz = delta.isFinite ? delta * Float(Self.outputRate / (2 * .pi * 8)) : 0
            sum += hz - window[phase]
            window[phase] = hz
            // Eight parallel timing choices at 9,600 symbols/s. A small bank of
            // discriminator thresholds tolerates residual LO error on either channel.
            for (choice, threshold) in Self.thresholds.enumerated() {
                if let frame = candidates[phase * 5 + choice].receive(sum > threshold),
                   frame != lastFrame || symbolCount - lastFrameAt > 8 {
                    lastFrame = frame
                    lastFrameAt = symbolCount
                    frames.append(frame)
                }
            }
            phase = (phase + 1) % 8
            if phase == 0 { symbolCount += 1 }
        }
        return frames
    }

    private struct Slicer {
        var parser = HDLCParser()
        var last = false

        mutating func receive(_ level: Bool) -> [UInt8]? {
            let bit: UInt8 = level == last ? 1 : 0
            last = level
            if case .frame(let frame) = parser.receive(bit) { return frame }
            return nil
        }
    }
}
