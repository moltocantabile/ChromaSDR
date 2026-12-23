import Accelerate

/// Streaming Wiener-style spectral subtraction for real audio.
///
/// Standard uses 50% overlap with square-root Hann windows. Music uses
/// 75% overlap with Hann windows to resolve close notes while following attacks.
/// Both reconstruct unity gain after startup with a one-frame delay.
package final class AudioNoiseReduction {
    package static let fftSize = 512
    package static let hopSize = 256
    package static let latencySamples = fftSize

    package static let musicLatencySamples = 2_048

    private let size: Int
    private let hop: Int
    private let music: Bool
    private let noiseShape: [Float]
    private let noiseFloorPower: Float
    private let adaptationCoefficient: Float
    private let minimumGain: Float
    private let overSubtraction: Float
    private let weakFM: Bool
    private let window: [Float]
    private let windowSum: Float
    private var channels: [Channel] = []
    private var scratch: [Float] = []

    /// One frame of delay plus the overlap needing earlier input windows.
    var warmupFrames: Int { size + (size - hop) }

    private final class Channel {
        var input: [Float]
        var real: [Float]
        var imaginary: [Float]
        var power: [Float]
        var powerScratch: [Float]
        var smoothedPower: [Float]
        var noise: [Float]
        var gain: [Float]
        var pending: [Float]
        var tail: [Float]
        var overlap: [Float]
        var floorEstimate: Float = 0
        var inputIndex = 0
        var outputIndex = 0
        var hasOutput = false
        var hasNoiseEstimate = false
        let fftSetup: FFTSetup?

        init(weakFM: Bool, size: Int, hop: Int) {
            input = [Float](repeating: 0, count: size)
            real = [Float](repeating: 0, count: size / 2)
            imaginary = [Float](repeating: 0, count: size / 2)
            power = [Float](repeating: 0, count: size / 2 + 1)
            noise = [Float](repeating: 0, count: size / 2 + 1)
            gain = [Float](repeating: 1, count: size / 2 + 1)
            pending = [Float](repeating: 0, count: hop)
            tail = [Float](repeating: 0, count: size - hop)
            overlap = [Float](repeating: 0, count: size - hop)
            // Estimate the floor inside the flat part of Weak FM's 5 kHz audio passband.
            let bins = weakFM ? 4_000 * size / 48_000 : size / 2 - 1
            powerScratch = [Float](repeating: 0, count: bins)
            smoothedPower = [Float](repeating: 0, count: weakFM ? size / 2 + 1 : 0)
            fftSetup = vDSP_create_fftsetup(
                vDSP_Length(size.trailingZeroBitCount),
                FFTRadix(kFFTRadix2)
            )
        }

        deinit {
            if let fftSetup { vDSP_destroy_fftsetup(fftSetup) }
        }

        func reset() {
            for index in input.indices { input[index] = 0 }
            for index in real.indices { real[index] = 0 }
            for index in imaginary.indices { imaginary[index] = 0 }
            for index in power.indices { power[index] = 0 }
            for index in smoothedPower.indices { smoothedPower[index] = 0 }
            for index in noise.indices { noise[index] = 0 }
            for index in gain.indices { gain[index] = 1 }
            for index in pending.indices { pending[index] = 0 }
            for index in tail.indices { tail[index] = 0 }
            for index in overlap.indices { overlap[index] = 0 }
            floorEstimate = 0
            inputIndex = 0
            outputIndex = 0
            hasOutput = false
            hasNoiseEstimate = false
        }
    }

    package init?(configuration: AudioDSPConfiguration.NoiseReduction, weakFM: Bool = false) {
        guard configuration.reductionDB.isFinite, (0...24).contains(configuration.reductionDB),
              configuration.noiseFloorDBFS.isFinite, (-120...0).contains(configuration.noiseFloorDBFS),
              configuration.adaptationSeconds.isFinite, (0.01...10).contains(configuration.adaptationSeconds) else {
            return nil
        }
        self.weakFM = weakFM
        let music = weakFM && configuration.profile == .music
        let size = music ? Self.musicLatencySamples : Self.fftSize
        self.music = music
        self.size = size
        hop = music ? size / 4 : Self.hopSize
        // Expected white discriminator noise after 75 µs FM de-emphasis.
        noiseShape = music ? (0...size / 2).map { bin in
            let ratio = Float(bin * 48_000) / Float(size) / 2_122
            return 1 / (1 + ratio * ratio)
        } : []
        noiseFloorPower = Float(pow(10, configuration.noiseFloorDBFS / 10))
        adaptationCoefficient = Float(1 - exp(-Double(hop) / (48_000 * configuration.adaptationSeconds)))
        minimumGain = Float(pow(10, -configuration.reductionDB / 20))
        // Over-subtract broadband noise while minimumGain caps attenuation.
        overSubtraction = max(0, 4 / minimumGain - 1)
        window = (0..<size).map { index in
            let hann = 0.5 - 0.5 * cos(2 * Double.pi * Double(index) / Double(size))
            return Float(music ? hann * sqrt(2.0 / 3) : sqrt(hann))
        }
        windowSum = window.reduce(0, +)
    }

    /// Discards the noise estimates, overlap state, and fixed startup delay.
    package func reset() {
        for channel in channels { channel.reset() }
    }

    package func process(_ samples: inout [Float], channelCount: Int, weakFMDepth: [Float] = []) {
        guard channelCount > 0, samples.count.isMultiple(of: channelCount) else { return }
        if channels.count != channelCount {
            channels = (0..<channelCount).map { _ in Channel(weakFM: weakFM, size: size, hop: hop) }
        }
        guard channels.allSatisfy({ $0.fftSetup != nil }) else { return }

        let frameCount = samples.count / channelCount
        if scratch.count != frameCount {
            scratch = [Float](repeating: 0, count: frameCount)
        }
        for channelIndex in channels.indices {
            for frame in 0..<frameCount {
                scratch[frame] = samples[frame * channelCount + channelIndex]
            }
            process(&scratch, channel: channels[channelIndex], weakFMDepth: weakFMDepth)
            for frame in 0..<frameCount {
                samples[frame * channelCount + channelIndex] = scratch[frame]
            }
        }
    }

    private func updateWeakFMGains(_ channel: Channel, depth: Float) {
        // A ~30 ms power average distinguishes sustained harmonics from isolated noise peaks.
        var total: Float = 0
        var peak: Float = 0
        let bins = channel.powerScratch.count
        for bin in channel.power.indices {
            let old = channel.smoothedPower[bin]
            let power = channel.hasNoiseEstimate ? old + 0.16 * (channel.power[bin] - old) : channel.power[bin]
            channel.smoothedPower[bin] = power
            if bin > 0 && bin <= bins {
                total += power
                peak = max(peak, power)
            }
        }
        // Apply uniform attenuation to flat hiss. Bring in frequency-selective gains as
        // the peak exceeds the mean by 7–9 dB, avoiding isolated whistles on static.
        let crest = peak * Float(bins) / max(total, 1e-20)
        let presence = min(1, max(0, (crest - 5) / 3))
        // A nearly constant RF envelope already gives clean FM. Fade in suppression
        // as the discriminator's weighting depth rises from 10% to 35%.
        let strength = min(1, max(0, (depth - 0.1) * 4))
        for bin in channel.power.indices {
            let left = max(0, bin - 1)
            let right = min(channel.power.count - 1, bin + 1)
            let power = 0.7 * channel.smoothedPower[bin] + 0.15 * (channel.smoothedPower[left] + channel.smoothedPower[right])
            let noise = 0.7 * channel.noise[bin] + 0.15 * (channel.noise[left] + channel.noise[right])
            let ratio = max(noise, noiseFloorPower) / max(power, noiseFloorPower)
            let selective = max(minimumGain, 1 - 2 * ratio * ratio)
            let gain = minimumGain + presence * (selective - minimumGain)
            let target = power <= noiseFloorPower ? 1 : gain + (1 - strength) * (1 - gain)
            // Open quickly on note attacks, then ease back over several overlapping frames.
            let old = channel.gain[bin]
            let speed: Float = target > old ? 0.45 : 0.12
            channel.gain[bin] = channel.hasNoiseEstimate ? old + speed * (target - old) : target
        }
    }

    private func updateStandardGains(_ channel: Channel, depth: Float) {
        let halfSize = size / 2
        for index in channel.powerScratch.indices {
            channel.powerScratch[index] = channel.power[index + 1]
        }
        channel.powerScratch.sort()
        let globalFloor = channel.powerScratch[channel.powerScratch.count / 4]

        for bin in 0...halfSize {
            // The lower-quarter floor excludes tones; headroom tracks broadband noise.
            let targetPower = min(channel.power[bin], globalFloor * 8)
            if channel.hasNoiseEstimate {
                let difference = targetPower - channel.noise[bin]
                channel.noise[bin] = max(0, channel.noise[bin] + adaptationCoefficient * difference)
            } else {
                channel.noise[bin] = targetPower
            }

            if weakFM { continue }
            let noisePower = max(channel.noise[bin], noiseFloorPower)
            if channel.power[bin] <= noiseFloorPower {
                channel.gain[bin] = 1
            } else {
                let ratio = noisePower / max(channel.power[bin], 1e-20)
                channel.gain[bin] = max(minimumGain, 1 - overSubtraction * ratio)
            }
        }
        if weakFM { updateWeakFMGains(channel, depth: depth) }
    }

    private func updateMusicGains(_ channel: Channel, depth: Float) {
        // Estimate broadband noise in the 4 kHz passband after compensating for
        // de-emphasis. For Gaussian noise, median bin power is ln(2) times the mean.
        for index in channel.powerScratch.indices {
            channel.powerScratch[index] = channel.power[index + 1] / noiseShape[index + 1]
        }
        vDSP_vsort(&channel.powerScratch, vDSP_Length(channel.powerScratch.count), 1)
        let estimate = channel.powerScratch[channel.powerScratch.count / 2] / 0.693147
        channel.floorEstimate += (channel.hasNoiseEstimate ? adaptationCoefficient : 1)
            * (estimate - channel.floorEstimate)
        let strength = min(1, max(0, (depth - 0.1) * 4))
        let lastBin = 5_000 * size / 48_000
        let attackBand = (1_500 * size / 48_000)...(4_000 * size / 48_000)
        var attackEnergy: Float = 0
        var peak: Float = 0
        for bin in 0...lastBin {
            let floor = max(noiseFloorPower, channel.floorEstimate * noiseShape[bin])
            let ratio = channel.power[bin] / floor
            if attackBand.contains(bin) { attackEnergy += ratio }
            channel.smoothedPower[bin] += 0.34 * (ratio - channel.smoothedPower[bin])
        }
        for bin in 0...lastBin {
            let left = max(0, bin - 1)
            let value = 0.60 * channel.smoothedPower[bin]
                + 0.20 * (channel.smoothedPower[left] + channel.smoothedPower[bin + 1])
            channel.noise[bin] = value
            peak = max(peak, value)
        }
        // Only open individual bins when a sustained peak clears the noise.
        let presence = min(1, max(0, (peak - 7) / 8))
        // Percussion can arrive before harmonic power builds. Preserve short
        // broadband attacks as their upper-band energy rises above the floor.
        let attack = min(1, max(0, (attackEnergy / Float(attackBand.count) - 1.6) / 3))
        for bin in channel.power.indices {
            let ratio = channel.noise[bin]
            let gain = max(minimumGain, 1 - 5.5 / max(1, ratio * ratio))
            let target = minimumGain + max(attack * (1 - minimumGain), presence * (gain - minimumGain))
            let desired = channel.power[bin] <= noiseFloorPower ? 1 : 1 - strength * (1 - target)
            let speed: Float = desired > channel.gain[bin] ? 0.8 : 0.38
            channel.gain[bin] += (channel.hasNoiseEstimate ? speed : 1) * (desired - channel.gain[bin])
        }
    }

    private func process(_ samples: inout [Float], channel: Channel, weakFMDepth: [Float]) {
        guard let fftSetup = channel.fftSetup else { return }
        let log2Size = vDSP_Length(size.trailingZeroBitCount)
        let halfSize = size / 2

        for frame in samples.indices {
            channel.input[channel.inputIndex] = samples[frame]
            channel.inputIndex += 1
            if channel.hasOutput {
                samples[frame] = channel.pending[channel.outputIndex]
                channel.outputIndex += 1
                if channel.outputIndex == hop { channel.outputIndex = 0 }
            } else {
                samples[frame] = 0
            }

            guard channel.inputIndex == size else { continue }
            for index in 0..<channel.overlap.count {
                channel.overlap[index] = channel.input[index + hop]
            }

            // zrip consumes even/odd samples as N/2 complex values and returns 2x spectrum.
            for index in 0..<halfSize {
                channel.real[index] = channel.input[index * 2] * window[index * 2] * 0.5
                channel.imaginary[index] = channel.input[index * 2 + 1] * window[index * 2 + 1] * 0.5
            }
            channel.real.withUnsafeMutableBufferPointer { realBuffer in
                channel.imaginary.withUnsafeMutableBufferPointer { imaginaryBuffer in
                    guard let realp = realBuffer.baseAddress, let imagp = imaginaryBuffer.baseAddress else { return }
                    var split = DSPSplitComplex(realp: realp, imagp: imagp)
                    vDSP_fft_zrip(fftSetup, &split, 1, log2Size, FFTDirection(FFT_FORWARD))
                }
            }

            for bin in 0...halfSize {
                let value: Float
                if bin == 0 {
                    value = channel.real[0] * channel.real[0]
                } else if bin == halfSize {
                    value = channel.imaginary[0] * channel.imaginary[0]
                } else {
                    value = channel.real[bin] * channel.real[bin]
                        + channel.imaginary[bin] * channel.imaginary[bin]
                }
                channel.power[bin] = value / windowSum
            }
            let depth = weakFMDepth.count == samples.count ? weakFMDepth[frame] : 1
            if music {
                updateMusicGains(channel, depth: depth)
            } else {
                updateStandardGains(channel, depth: depth)
            }
            channel.hasNoiseEstimate = true

            channel.real[0] *= channel.gain[0]
            channel.imaginary[0] *= channel.gain[halfSize]
            for bin in 1..<halfSize {
                channel.real[bin] *= channel.gain[bin]
                channel.imaginary[bin] *= channel.gain[bin]
            }
            channel.real.withUnsafeMutableBufferPointer { realBuffer in
                channel.imaginary.withUnsafeMutableBufferPointer { imaginaryBuffer in
                    guard let realp = realBuffer.baseAddress, let imagp = imaginaryBuffer.baseAddress else { return }
                    var split = DSPSplitComplex(realp: realp, imagp: imagp)
                    vDSP_fft_zrip(fftSetup, &split, 1, log2Size, FFTDirection(FFT_INVERSE))
                }
            }
            for index in 0..<halfSize {
                channel.input[index * 2] = channel.real[index] / Float(size)
                channel.input[index * 2 + 1] = channel.imaginary[index] / Float(size)
            }
            for index in 0..<size {
                // vDSP's packed real inverse transform is unscaled.
                channel.input[index] *= window[index]
            }
            for index in 0..<hop {
                channel.pending[index] = channel.input[index] + channel.tail[index]
            }
            for index in 0..<channel.tail.count {
                let prior = index + hop < channel.tail.count ? channel.tail[index + hop] : 0
                channel.tail[index] = channel.input[index + hop] + prior
            }
            for index in 0..<channel.overlap.count {
                channel.input[index] = channel.overlap[index]
            }
            channel.inputIndex = channel.overlap.count
            channel.hasOutput = true
        }
    }
}
