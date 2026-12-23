import Foundation

enum SSTVTiming {
    static let sampleRate = 48_000.0
    static let syncSamples = 432
    static let lineSamples = 7_200
    static let lumaStart = 576
    static let lumaEnd = 4_800
    static let chromaStart = 5_088
    static let visBitSamples = 1_440
    static let pd120Sync = 960
    static let pd120LumaStart = 0.02208 * sampleRate
    static let pd120Plane = 0.1216 * sampleRate
    static let pd120Pair = pd120LumaStart + 4 * pd120Plane
}

package enum SSTVColor {
    package static func rgb(luma: Double, u: Double, v: Double) -> (UInt8, UInt8, UInt8) {
        func channel(_ value: Double) -> UInt8 {
            UInt8(max(0.0, min(255.0, (value * 255).rounded())))
        }
        return (
            channel(luma + 1.402 * (v - 0.5)),
            channel(luma - 0.344136 * (u - 0.5) - 0.714136 * (v - 0.5)),
            channel(luma + 1.772 * (u - 0.5))
        )
    }
}

package enum SSTVVIS {
    static let robot36: UInt8 = 0x08
    static let pd120: UInt8 = 0x5F

    package static func parse(_ bits: [UInt8]) -> UInt8? {
        guard bits.count == 8, bits.allSatisfy({ $0 <= 1 }) else { return nil }
        guard bits.reduce(0, +) % 2 == 0 else { return nil }
        var value: UInt8 = 0
        for (index, bit) in bits.prefix(7).enumerated() {
            value |= bit << index
        }
        return value
    }
}

/// Quadrature bandpass at 1,900 Hz. All SSTV tones rotate less than π
/// every four samples, so adjacent phase differences need no unwrapping.
private struct SSTVDiscriminator {
    static let hop = 4
    private static let radius = 24
    static let delay = radius + hop / 2
    private static let taps: [SIMD2<Double>] = (0...radius).map { index in
        let t = Double(index)
        let phase = 2 * Double.pi * 1_900 * t / SSTVTiming.sampleRate
        let x = 2 * Double.pi * 1_200 * t / SSTVTiming.sampleRate
        let sinc = index == 0 ? 1 : sin(x) / x
        let window = 0.54 + 0.46 * cos(Double.pi * t / Double(radius))
        return SIMD2(cos(phase), sin(phase)) * (sinc * window)
    }
    private var samples = [Double](repeating: 0, count: 2 * radius + 1)
    private var next = 0
    private var prior = SIMD2<Double>.zero

    mutating func push(_ sample: Float, index: Int) -> Double? {
        samples[next] = Double(sample)
        next += 1
        if next == samples.count { next = 0 }
        guard index >= Self.delay, (index - Self.delay).isMultiple(of: Self.hop) else { return nil }

        let center = (next + Self.radius) % samples.count
        var phasor = SIMD2(samples[center], 0.0)
        var left = center
        var right = center
        for tap in 1...Self.radius {
            left = left == 0 ? samples.count - 1 : left - 1
            right = right == samples.count - 1 ? 0 : right + 1
            let pair = SIMD2(samples[left] + samples[right], samples[left] - samples[right])
            phasor += Self.taps[tap] * pair
        }
        let cross = phasor.y * prior.x - phasor.x * prior.y
        let dot = phasor.x * prior.x + phasor.y * prior.y
        prior = phasor
        guard abs(cross) + abs(dot) > 1e-10 else { return 0 }
        return atan2(cross, dot) * (SSTVTiming.sampleRate / (2 * .pi * Double(Self.hop)))
    }
}

package struct SSTVSampleHistory {
    // 0.68 s holds a VIS word or the longest supported scan pair, including sync lookahead.
    private var storage = [Double](repeating: 0, count: 8_192)
    private var discriminator = SSTVDiscriminator()
    private var totalAppended = 0
    private static let hop = SSTVDiscriminator.hop
    static let latency = SSTVDiscriminator.delay + hop
    private(set) var latest = -SSTVDiscriminator.hop

    package init() {}

    @discardableResult
    package mutating func append(_ sample: Float) -> Bool {
        let index = totalAppended
        totalAppended += 1
        guard let hz = discriminator.push(sample, index: index) else { return false }
        latest += Self.hop
        storage[(latest / Self.hop) % storage.count] = hz
        return true
    }

    package func toneFrequency(center: Int, window: Int = 384) -> Double? {
        guard window >= Self.hop, window <= storage.count * Self.hop,
              window.isMultiple(of: Self.hop), center >= window / 2, center <= latest else { return nil }
        let first = (center - window / 2 + Self.hop / 2) / Self.hop
        let count = window / Self.hop
        let end = latest / Self.hop + 1
        guard first >= end - storage.count, first + count <= end else { return nil }
        var total = 0.0
        for index in first..<(first + count) {
            total += storage[index % storage.count]
        }
        return total / Double(count)
    }

    // Match the sync plateau in 1 ms bins. A trailing porch distinguishes
    // the first pulse from the adjoining 1,200 Hz VIS stop.
    func lineSync(near predicted: Int, radius: Int, correctionHz: Double, syncSamples: Int) -> Int? {
        func confidence(_ center: Int) -> Double {
            guard let hz = toneFrequency(center: center, window: 48) else { return 0 }
            return min(1, max(0, (220 - abs(hz - correctionHz - 1_200)) / 140))
        }
        var best = 0.5
        var result: Int?
        for start in stride(from: predicted - radius, through: predicted + radius, by: Self.hop) {
            let end = start + syncSamples
            var sum = 0.0
            for center in stride(from: start + 24, to: end, by: 48) {
                sum += confidence(center)
            }
            let score = sum / Double(syncSamples / 48) - 0.08 * confidence(end + 48)
                - 0.04 * Double(abs(predicted - start)) / Double(radius)
            if score > best {
                result = start
                best = score
            }
        }
        return result
    }
}
