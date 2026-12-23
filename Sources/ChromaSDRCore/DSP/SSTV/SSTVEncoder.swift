import Foundation

/// A continuous-phase SSTV source. Only the two rows sharing chroma need a tone buffer.
package struct SSTVEncoder {
    package static let sampleRateHz = SSTVTiming.sampleRate
    private static let headerCount = 2 * 14_400 + 480 + 10 * SSTVTiming.visBitSamples
    private let frame: SSTVFrame
    private let mode: SSTVMode
    package let sampleCount: Int
    private var tonesHz: [Double]
    private var cursor = 0
    private var phase = 0.0

    package static func sampleCount(for mode: SSTVMode) -> Int {
        switch mode {
        case .robot36: headerCount + mode.height * SSTVTiming.lineSamples
        case .pd120: headerCount + Int((Double(mode.height / 2) * SSTVTiming.pd120Pair).rounded())
        }
    }

    package init(frame: SSTVFrame) throws {
        guard let mode = frame.mode, frame.rgbPixels.count == mode.width * mode.height * 3 else {
            throw DuplexError.invalidConfiguration("Choose a 320 × 240 Robot 36 or 640 × 496 PD120 RGB frame.")
        }
        self.mode = mode
        self.frame = frame
        sampleCount = Self.sampleCount(for: mode)
        tonesHz = [Double](repeating: 0, count: mode == .robot36 ? 960 : 2_560)
    }

    package mutating func read(_ count: Int) -> [Float] {
        var samples = [Float](repeating: 0, count: count)
        for i in samples.indices {
            let position = cursor - Self.headerCount
            let hz: Double
            if position < 0 {
                hz = headerTone()
            } else if mode == .pd120 {
                hz = pd120Tone(position)
            } else {
                hz = robotTone(position)
            }
            samples[i] = Float(sin(phase))
            phase += 2 * Double.pi / Self.sampleRateHz * hz
            if phase >= 2 * .pi { phase -= 2 * .pi }
            cursor += 1
            if cursor == sampleCount { cursor = 0 }
        }
        return samples
    }

    private func headerTone() -> Double {
        if cursor < 14_400 { return 1_900 }
        if cursor < 14_880 { return 1_200 }
        if cursor < 29_280 { return 1_900 }
        let symbol = (cursor - 29_280) / SSTVTiming.visBitSamples
        if symbol == 0 || symbol == 9 { return 1_200 }
        let code = mode == .pd120 ? SSTVVIS.pd120 : SSTVVIS.robot36
        let one = symbol == 8 ? !code.nonzeroBitCount.isMultiple(of: 2) : code & (1 << (symbol - 1)) != 0
        return one ? 1_100 : 1_300
    }

    private func components(_ pixel: Int) -> (y: Double, cr: Double, cb: Double) {
        let r = Double(frame.rgbPixels[3 * pixel]) / 255
        let g = Double(frame.rgbPixels[3 * pixel + 1]) / 255
        let b = Double(frame.rgbPixels[3 * pixel + 2]) / 255
        let y = 0.299 * r + 0.587 * g + 0.114 * b
        return (y, (r - y) / 1.402, (b - y) / 1.772)
    }

    // PD120 has 9.12 samples per pixel and 24,407.04 per pair. At 25 ticks per
    // sample both are integers, so the final scan stays aligned to the first.
    private static let pairTicks = Int((SSTVTiming.pd120Pair * 25).rounded())
    private static let porchEndTicks = Int((SSTVTiming.pd120LumaStart * 25).rounded())
    private static let pixelTicks = Int((SSTVTiming.pd120Plane * 25 / 640).rounded())

    private mutating func pd120Tone(_ position: Int) -> Double {
        let (pair, tick) = (position * 25).quotientAndRemainder(dividingBy: Self.pairTicks)
        if tick < 25 {
            // Studio-range BT.601. Each Cr/Cb value spans two vertically adjacent pixels.
            for x in 0..<640 {
                let top = components(pair * 1_280 + x)
                let bottom = components(pair * 1_280 + x + 640)
                let scale = 800.0 / 255
                tonesHz[x] = 1_500 + scale * (16 + 219 * top.y)
                tonesHz[x + 640] = 1_500 + scale * (128 + 112 * (top.cr + bottom.cr))
                tonesHz[x + 1_280] = 1_500 + scale * (128 + 112 * (top.cb + bottom.cb))
                tonesHz[x + 1_920] = 1_500 + scale * (16 + 219 * bottom.y)
            }
        }
        if tick < SSTVTiming.pd120Sync * 25 { return 1_200 }
        if tick < Self.porchEndTicks { return 1_500 }
        return tonesHz[(tick - Self.porchEndTicks) / Self.pixelTicks]
    }

    private mutating func robotTone(_ position: Int) -> Double {
        let row = position / SSTVTiming.lineSamples
        let sample = position % SSTVTiming.lineSamples
        if sample == 0 && row.isMultiple(of: 2) {
            for i in tonesHz.indices { tonesHz[i] = 0 }
            for i in 0..<640 {
                let pixel = components(row * 320 + i)
                let x = i % 320
                tonesHz[(i / 320) * 480 + x] = 1_500 + 800 * pixel.y
                // Robot 36 alternates Cr and Cb rows, averaging each 2 × 2 block.
                tonesHz[320 + x / 2] += 475 + 200 * pixel.cr
                tonesHz[800 + x / 2] += 475 + 200 * pixel.cb
            }
        }
        if sample < SSTVTiming.syncSamples { return 1_200 }
        if sample < SSTVTiming.lumaStart { return 1_500 }
        if sample < SSTVTiming.lumaEnd {
            let x = (sample - SSTVTiming.lumaStart) * 320 / (SSTVTiming.lumaEnd - SSTVTiming.lumaStart)
            return tonesHz[row % 2 * 480 + x]
        }
        if sample < SSTVTiming.lumaEnd + 216 { return row.isMultiple(of: 2) ? 1_500 : 2_300 }
        if sample < SSTVTiming.chromaStart { return 1_900 }
        let x = (sample - SSTVTiming.chromaStart) * 160 / (SSTVTiming.lineSamples - SSTVTiming.chromaStart)
        return tonesHz[row % 2 * 480 + 320 + x]
    }
}
