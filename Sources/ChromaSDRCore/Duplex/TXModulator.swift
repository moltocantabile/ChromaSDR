import Foundation

/// A single clock for the carrier, audio oscillator and modulating signal across all device buffers.
package struct TXModulator {
    private let sampleRateHz: Double
    private let carrierStep: Double
    private let amplitude: Double
    private let maximumPower: Int
    private var carrierPhase = 0.0
    private var audioPhase = 0.0

    package init(sampleRateHz: Double, offsetHz: Double, peakDBFS: Double) {
        self.sampleRateHz = sampleRateHz
        carrierStep = offsetHz / sampleRateHz
        let limit = min(2_048, 2_048 * pow(10, peakDBFS / 20))
        amplitude = min(2_047, floor(limit))
        maximumPower = Int(limit * limit)
    }

    package mutating func carrier(count: Int, spacingHz: Double = 0) -> [Int16] {
        // Two equal tones symmetrical about the carrier sum to a cosine envelope.
        let step = spacingHz / (2 * sampleRateHz)
        var phase = audioPhase
        let samples = synthesize(count: count) { _ in
            guard step != 0 else { return (1, 0, 0) }
            let envelope = cos(2 * .pi * phase)
            phase = wrapped(phase + step)
            return (envelope, 0, 0)
        }
        audioPhase = phase
        return samples
    }

    package mutating func modulate(
        count: Int, audio: [Float]?, toneHz: Double, amDepth: Double?, deviationHz: Double,
        rds: TXRDSMultiplex? = nil
    ) -> [Int16] {
        let audioStep = toneHz / sampleRateHz
        let fmStep = deviationHz / sampleRateHz
        var phase = audioPhase
        let samples = synthesize(count: count) { index in
            let value: Double
            if let audio {
                value = Double(max(-1, min(1, audio[index])))
            } else {
                value = sin(2 * .pi * phase)
                phase = wrapped(phase + audioStep)
            }
            if let amDepth {
                return ((1 + amDepth * value) / (1 + amDepth), 0, 0)
            }
            return (1, 0, fmStep * (rds?.mix(value) ?? value))
        }
        audioPhase = phase
        return samples
    }

    /// The analytic input contains positive audio frequencies. Conjugation selects LSB.
    package mutating func sideband(
        count: Int, audio: (real: [Float], imaginary: [Float])?, toneHz: Double, side: Double
    ) -> [Int16] {
        let step = toneHz / sampleRateHz
        var phase = audioPhase
        let samples = synthesize(count: count) { index in
            if let audio {
                return (Double(audio.real[index]), side * Double(audio.imaginary[index]), 0)
            }
            let angle = 2 * Double.pi * phase
            phase = wrapped(phase + step)
            return (cos(angle), side * sin(angle), 0)
        }
        audioPhase = phase
        return samples
    }

    package mutating func key(_ envelope: [Float]) -> [Int16] {
        synthesize(count: envelope.count) { (Double(envelope[$0]), 0, 0) }
    }

    mutating func synthesize(
        count: Int, modulation: (Int) -> (i: Double, q: Double, frequencyStep: Double)
    ) -> [Int16] {
        var output = [Int16](repeating: 0, count: count * 2)
        var phase = carrierPhase
        output.withUnsafeMutableBufferPointer { iq in
            for index in 0..<count {
                let (i, q, step) = modulation(index)
                let angle = phase * (2 * Double.pi)
                let cosine = cos(angle), sine = sin(angle)
                (iq[index * 2], iq[index * 2 + 1]) = codes(i * cosine - q * sine, i * sine + q * cosine)
                phase = wrapped(phase + carrierStep + step)
            }
        }
        carrierPhase = phase
        return output
    }

    package func quantize(real: [Float], imaginary: [Float]) -> [Int16] {
        var output = [Int16](repeating: 0, count: real.count * 2)
        for index in real.indices {
            (output[2 * index], output[2 * index + 1]) = codes(Double(real[index]), Double(imaginary[index]))
        }
        return output
    }

    @inline(__always)
    private func codes(_ i: Double, _ q: Double) -> (Int16, Int16) {
        // Limit the vector with a common gain so an over-range input keeps its phase.
        let power = i * i + q * q
        guard power.isFinite else { return (0, 0) }
        let gain = power > 1 ? amplitude / sqrt(power) : amplitude
        let x = i * gain, y = q * gain
        let re = lrint(x), im = lrint(y)
        // Nearest rounding can move the pair outside the permitted circle.
        if re * re + im * im > maximumPower { return (Int16(x), Int16(y)) }
        return (Int16(re), Int16(im))
    }
}

@inline(__always)
private func wrapped(_ phase: Double) -> Double {
    if phase >= 0.5 { return phase - 1 }
    if phase < -0.5 { return phase + 1 }
    return phase
}

/// Timed International Morse code. Marks use 5 ms raised-cosine edges to limit key clicks.
package struct TXMorseKey {
    private static let codes = Dictionary(uniqueKeysWithValues: MorseDecoder.alphabet.map { ($1, $0) })
    package private(set) var segments = [(on: Bool, frames: Int)]()
    private var segment = 0
    private var frame = 0
    private let riseFrames: Int
    private let loop: Bool

    package init(message: String, wordsPerMinute: Double, sampleRateHz: Double, loop: Bool) throws {
        let words = message.uppercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty, message.count <= 256, (5...60).contains(wordsPerMinute) else {
            throw DuplexError.invalidConfiguration("Enter 1–256 characters and a speed of 5–60 WPM.")
        }
        self.loop = loop
        riseFrames = max(1, Int((0.005 * sampleRateHz).rounded()))
        let dotFrames = 1.2 * sampleRateHz / wordsPerMinute
        var units = 0
        func append(_ on: Bool, _ length: Int) {
            let start = Int((Double(units) * dotFrames).rounded())
            units += length
            let end = Int((Double(units) * dotFrames).rounded())
            segments.append((on, end - start))
        }
        for (wordIndex, word) in words.enumerated() {
            if wordIndex > 0 { append(false, 7) }
            for (letterIndex, letter) in word.enumerated() {
                guard let code = Self.codes[letter] else {
                    throw DuplexError.invalidConfiguration("Unsupported Morse character “\(letter)”. Use A–Z, 0–9 and punctuation.")
                }
                if letterIndex > 0 { append(false, 3) }
                for (markIndex, mark) in code.enumerated() {
                    if markIndex > 0 { append(false, 1) }
                    append(true, mark == "." ? 1 : 3)
                }
            }
        }
        if loop { append(false, 7) }
    }

    package mutating func envelope(count: Int) -> [Float] {
        guard segment < segments.count else { return [] }
        var result = [Float](repeating: 0, count: count)
        var index = 0
        while index < count, segment < segments.count {
            let mark = segments[segment]
            let length = min(count - index, mark.frames - frame)
            if mark.on {
                for offset in 0..<length {
                    let edge = min(frame + offset, mark.frames - 1 - frame - offset)
                    result[index + offset] = edge < riseFrames
                        ? Float(0.5 - 0.5 * cos(.pi * Double(edge) / Double(riseFrames))) : 1
                }
            }
            index += length
            frame += length
            if frame == mark.frames {
                frame = 0
                segment += 1
                if loop, segment == segments.count { segment = 0 }
            }
        }
        return result
    }
}
