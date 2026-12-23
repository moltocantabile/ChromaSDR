import Foundation

/// Offline legacy 20 MHz OFDM receiver. Synchronizes on the repeated long training field.
/// Carrier offset ambiguity is ± half the subcarrier spacing. No protected payloads are returned.
public final class LegacyWiFiDecoder {
    private typealias Coding = LegacyWiFiCoding
    private static let pilots = [-21, -7, 7, 21]
    private static let carriers = (-26...26).filter { $0 != 0 }
    static let training: [Float] = [
        1,1,-1,-1,1,1,-1,1,-1,1,1,1,1,1,1,-1,-1,1,1,-1,1,-1,1,1,1,1,0,
        1,-1,-1,1,1,-1,1,-1,1,-1,-1,-1,-1,-1,1,1,-1,-1,1,-1,1,-1,1,1,1,1
    ]
    private let fft: OFDMFFT
    private let demapper: OFDMSoftDemapper
    private var samples = [Float]()
    private var continuity = IQContinuity()
    private var center: Double?
    private var inputRate: Double?
    private var converter: PolyphaseComplexResampler?
    private var pending: Packet?

    private struct Packet {
        let rate: Coding.Rate
        let length: Int
        let channel: [Float]
        let radiansPerSample: Float
        let tracker: PilotTracker

        var bits: Int { 16 + 8 * length + 6 }
        var symbols: Int { (bits + rate.dataBits - 1) / rate.dataBits }
        var frames: Int { 208 + 80 * symbols }
    }

    public init() throws {
        fft = try OFDMFFT(fftSize: 64)
        let config = OFDMConfiguration(fftSize: 64, cyclicPrefixLength: 16, sampleRateHz: 20e6)
        let grid = OFDMGrid(configuration: config, pilotSubcarriers: Self.pilots,
                            dataSubcarriers: Self.carriers.filter { !Self.pilots.contains($0) })
        demapper = try OFDMSoftDemapper(grid: grid)
    }

    public func process(_ buffer: IQBuffer) throws -> [LegacyWiFiFrame] {
        let gap = continuity.observe(buffer)
        if gap || center != buffer.centerFrequency || inputRate != buffer.sampleRate {
            inputRate = buffer.sampleRate
            converter = buffer.sampleRate == 30_720_000
                ? PolyphaseComplexResampler(inputRate: buffer.sampleRate, outputRate: 20e6, band: .init(cutoffHz: 9e6))
                : nil
            pending = nil
            samples.removeAll(keepingCapacity: true)
            center = buffer.centerFrequency
        }
        guard buffer.sampleRate == 20e6 || buffer.sampleRate == 30_720_000, buffer.samples.count.isMultiple(of: 2),
              buffer.samples.allSatisfy({ $0.isFinite && abs($0) <= 16 }) else {
            pending = nil
            samples.removeAll()
            inputRate = nil
            throw OFDMError.invalidInput("Expected normalized I/Q at 20 or 30.72 MS/s")
        }
        if let converter {
            let converted = converter.process(buffer.samples)
            samples.reserveCapacity(samples.count + converted.real.count * 2)
            for i in converted.real.indices {
                samples.append(converted.real[i])
                samples.append(converted.imaginary[i])
            }
        } else {
            samples.append(contentsOf: buffer.samples)
        }
        var offset = 0
        var frames: [LegacyWiFiFrame] = []
        defer { if offset > 0 { samples.removeFirst(offset * 2) } }
        while offset + 208 <= samples.count / 2 {
            if pending == nil {
                guard repeatedTraining(at: offset) else { offset += 16; continue }
                // A short repeating section warrants checking the next 16 timing hypotheses.
                let end = min(offset + 16, samples.count / 2 - 207)
                while offset < end {
                    if let header = try header(at: offset) { pending = header; break }
                    offset += 1
                }
            }
            guard let packet = pending else { continue }
            guard offset + packet.frames <= samples.count / 2 else { break }
            var tracker = packet.tracker
            var coded = [Float]()
            coded.reserveCapacity(packet.symbols * 48 * packet.rate.modulation.bitsPerSubcarrier)
            for index in 0..<packet.symbols {
                let symbol = try transform(at: offset, start: 224 + index * 80, rotation: packet.radiansPerSample, prefix: 8)
                coded += try decodeSymbol(symbol, channel: packet.channel, mode: packet.rate.modulation, tracker: &tracker)
            }
            let bits = Coding.viterbi(coded, count: packet.bits, mask: packet.rate.mask)
            if let bytes = Coding.descramble(bits, length: packet.length),
               let frame = LegacyWiFiFrame(bytes: bytes, rateMbps: packet.rate.mbps,
                                           carrierOffsetHz: Double(packet.radiansPerSample) * 20e6 / (2 * .pi),
                                           sampleClockOffsetPPM: tracker.sampleClockOffsetPPM) {
                frames.append(frame)
            }
            offset += packet.frames
            pending = nil
        }
        return frames
    }

    private func repeatedTraining(at offset: Int) -> Bool {
        var re: Float = 0, im: Float = 0, a: Float = 0, b: Float = 0
        for n in stride(from: 16, to: 64, by: 3) {
            let i = 2 * (offset + n)
            let x = samples[i], y = samples[i+1], u = samples[i+128], v = samples[i+129]
            re += x*u + y*v
            im += x*v - y*u
            a += x*x + y*y
            b += u*u + v*v
        }
        return re*re + im*im > 0.75 * a*b
    }

    private func transform(at offset: Int, start: Int, rotation: Float, prefix: Int = 0) throws -> [Float] {
        var body = [Float]()
        body.reserveCapacity(128)
        // Read the final samples from the cyclic prefix. This centers the
        // window in the guard interval without changing FFT phase or bin order.
        for j in 0..<64 {
            let n = start + (j < 64 - prefix ? j : j - 64)
            let i = (offset + n) * 2
            let c = cos(Float(n) * rotation), s = sin(Float(n) * rotation)
            body.append(samples[i] * c + samples[i+1] * s)
            body.append(samples[i+1] * c - samples[i] * s)
        }
        return try fft.forward(body)
    }

    private func header(at offset: Int) throws -> Packet? {
        var re: Float = 0, im: Float = 0
        for n in 0..<64 {
            let i = 2 * (offset + n)
            re += samples[i] * samples[i+128] + samples[i+1] * samples[i+129]
            im += samples[i] * samples[i+129] - samples[i+1] * samples[i+128]
        }
        let rotation = atan2(im, re) / 64
        let first = try transform(at: offset, start: 0, rotation: rotation)
        let second = try transform(at: offset, start: 64, rotation: rotation)
        var channel = [Float](repeating: 0, count: 128)
        var power: Float = 0
        re = 0
        im = 0
        for k in Self.carriers {
            let i = 2 * ((k + 64) % 64)
            let sign = Self.training[k + 26]
            let r = (first[i] + second[i]) * sign / 2
            let q = (first[i+1] + second[i+1]) * sign / 2
            channel[i] = r
            channel[i+1] = q
            re += r
            im += q
            power += r*r + q*q
        }
        guard re*re + im*im > 0.55 * 52 * power else { return nil }
        let signal = try transform(at: offset, start: 144, rotation: rotation, prefix: 8)
        var tracker = PilotTracker()
        let llr = try decodeSymbol(signal, channel: channel, mode: .bpsk, tracker: &tracker)
        let bits = Coding.viterbi(llr, count: 24, mask: [true, true])
        let code = bits.prefix(4).reduce(0) { ($0 << 1) | Int($1) }
        let length = bits[5...16].reversed().reduce(0) { ($0 << 1) | Int($1) }
        guard let rate = Coding.Rate(code), bits[4] == 0, bits.prefix(18).reduce(0, +).isMultiple(of: 2),
              (28...4095).contains(length) else { return nil }
        return Packet(rate: rate, length: length, channel: channel, radiansPerSample: rotation, tracker: tracker)
    }

    private func decodeSymbol(_ symbol: [Float], channel: [Float], mode: OFDMModulation,
                              tracker: inout PilotTracker) throws -> [Float] {
        var result = [Float](repeating: 0, count: 128)
        for k in Self.carriers {
            let i = 2 * ((k + 64) % 64)
            let x = channel[i], y = channel[i+1]
            let power = max(1e-12, x*x + y*y)
            result[i] = (symbol[i]*x + symbol[i+1]*y) / power
            result[i+1] = (symbol[i+1]*x - symbol[i]*y) / power
        }
        tracker.correct(&result, channel: channel)
        var likelihoods = try demapper.likelihoods(equalized: result, modulation: mode, noiseVariance: 1)
        // Channel division amplifies noise in a fade. Restore relative
        // confidence before feeding the soft decoder.
        let width = mode.bitsPerSubcarrier
        for (index, k) in demapper.grid.dataSubcarriers.enumerated() {
            let i = 2 * ((k + 64) % 64)
            let power = channel[i]*channel[i] + channel[i+1]*channel[i+1]
            for bit in 0..<width { likelihoods[index * width + bit] *= power }
        }
        return Coding.deinterleave(likelihoods)
    }

    /// A timing error rotates each carrier in proportion to its signed FFT
    /// index. Fit this slope separately from the common residual carrier phase.
    private struct PilotTracker {
        private var phase = 0.0
        private var slope = 0.0
        private var count = 0
        private var meanSlope = 0.0
        private var covariance = 0.0
        private var variance = 0.0

        var sampleClockOffsetPPM: Double? {
            // Very short packets give little baseline for a clock estimate.
            guard count >= 16 else { return nil }
            return -(covariance / variance) * 64 / (2 * .pi * 80) * 1e6
        }

        mutating func correct(_ symbol: inout [Float], channel: [Float]) {
            var weight = 0.0, x = 0.0, y = 0.0, xx = 0.0, xy = 0.0
            for k in LegacyWiFiDecoder.pilots {
                let i = 2 * ((k + 64) % 64)
                let bin = Double(k)
                // Pilot signs can flip each symbol. Unwrap around the previous
                // fit modulo pi so cumulative drift can cross a quadrant.
                let angle = atan2(Double(symbol[i+1]), Double(symbol[i]))
                let error = (angle - phase - slope * bin).remainder(dividingBy: .pi)
                let w = Double(channel[i]*channel[i] + channel[i+1]*channel[i+1])
                weight += w
                x += w * bin
                y += w * error
                xx += w * bin * bin
                xy += w * bin * error
            }
            let determinant = weight * xx - x * x
            if determinant > 1e-8 * weight * xx {
                let correction = (weight * xy - x * y) / determinant
                phase += (y - x * correction) / weight

                // Regress phase slope against symbol number. Averaging
                // suppresses pilot jitter while retaining a linear clock drift.
                let delta = slope + correction - meanSlope
                let oldCount = Double(count)
                count += 1
                meanSlope += delta / Double(count)
                covariance += oldCount * 0.5 * delta
                variance += oldCount * Double(count) * 0.25
                slope = meanSlope + (variance > 0 ? covariance / variance * oldCount * 0.5 : 0)
            } else if weight > 0 {
                phase += y / weight
            }
            for k in LegacyWiFiDecoder.carriers {
                let i = 2 * ((k + 64) % 64)
                let angle = Float(phase + slope * Double(k))
                let c = cos(angle), s = sin(angle)
                let r = symbol[i], q = symbol[i+1]
                symbol[i] = r*c + q*s
                symbol[i+1] = q*c - r*s
            }
        }
    }
}
