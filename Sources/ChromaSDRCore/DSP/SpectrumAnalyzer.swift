import Accelerate

/// Streaming radix-2 spectrum analyzer with configurable windowing, EMA, and detectors.
public final class SpectrumAnalyzer {
    public let fftSize: Int
    public private(set) var configuration: SpectrumAnalyzerConfiguration

    private let log2Size: vDSP_Length
    private let fftSetup: FFTSetup?
    private var window: [Float]
    private var windowSum: Float
    private var windowSumSquared: Float
    private var powerScale: Float
    private struct History {
        var centerFrequency: Double?
        var rate: Double?
        var averagedPower: [Float] = []
        var heldPower: [Float] = []
    }
    private var history = History()
    private var interiorHistory = History()
    private var real: [Float]
    private var imaginary: [Float]
    private var bins: [Float]
    private var blockSamples: [Float] = []
    private var blockPower: [Float] = []

    /// Non-power-of-two requests use the largest smaller supported power of two.
    public convenience init(fftSize: Int) {
        self.init(validatedConfiguration: .init(), fftSize: fftSize)
    }

    /// Creates an analyzer with validated controls and empty measurement history.
    public convenience init(fftSize: Int, configuration: SpectrumAnalyzerConfiguration) throws {
        try configuration.validate()
        self.init(validatedConfiguration: configuration, fftSize: fftSize)
    }

    private init(validatedConfiguration configuration: SpectrumAnalyzerConfiguration, fftSize: Int) {
        let clamped = min(max(fftSize, 64), 32_768)
        var size = 64
        while size <= clamped / 2 {
            size *= 2
        }
        self.fftSize = size
        self.log2Size = vDSP_Length(size.trailingZeroBitCount)
        self.fftSetup = vDSP_create_fftsetup(log2Size, FFTRadix(kFFTRadix2))

        self.configuration = configuration
        let coefficients = Self.windowCoefficients(configuration.window, size: size)
        self.window = coefficients.values
        self.windowSum = coefficients.sum
        self.windowSumSquared = coefficients.sumSquared
        self.powerScale = coefficients.powerScale
        self.real = [Float](repeating: 0, count: size)
        self.imaginary = [Float](repeating: 0, count: size)
        self.bins = [Float](repeating: 0, count: size)
    }

    deinit {
        if let fftSetup {
            vDSP_destroy_fftsetup(fftSetup)
        }
    }

    /// Applies a valid configuration and clears all averaging/detector history.
    public func setConfiguration(_ configuration: SpectrumAnalyzerConfiguration) throws {
        try configuration.validate()
        guard configuration != self.configuration else { return }
        let coefficients = Self.windowCoefficients(configuration.window, size: fftSize)
        window = coefficients.values
        windowSum = coefficients.sum
        windowSumSquared = coefficients.sumSquared
        powerScale = coefficients.powerScale
        self.configuration = configuration
        reset()
    }

    /// Clears averaging and hold state, including the remembered frequency grid.
    public func reset() {
        history = History()
        interiorHistory = History()
        blockSamples.removeAll(keepingCapacity: true)
    }

    private static func windowCoefficients(
        _ window: SpectrumWindow,
        size: Int
    ) -> (values: [Float], sum: Float, sumSquared: Float, powerScale: Float) {
        var values = [Float](repeating: 0, count: size)
        var sum: Float = 0
        var sumSquared: Float = 0
        for index in 0..<size {
            let phase = 2 * Double.pi * Double(index) / Double(size - 1)
            let cosine = Float(cos(phase))
            let value: Float
            switch window {
            case .hann: value = 0.5 - 0.5 * cosine
            case .hamming: value = 0.54 - 0.46 * cosine
            case .blackman: value = 0.42 - 0.5 * cosine + 0.08 * Float(cos(2 * phase))
            case .rectangular: value = 1
            }
            sum += value
            sumSquared += value * value
            values[index] = value
        }
        return (values, sum, sumSquared, 1 / (sum * sum))
    }

    /// Returns FFT-shifted bins from negative to positive frequency.
    /// DC is removed before windowing; zero power is reported as -200 dBFS.
    public func process(_ buffer: IQBuffer) -> SpectrumSlice {
        process(buffer, removingDC: true)
    }

    // TX baseband can intentionally contain a carrier at zero offset.
    package func process(_ buffer: IQBuffer, removingDC: Bool) -> SpectrumSlice {
        guard let fftSetup, buffer.count >= fftSize,
              buffer.sampleRate.isFinite, buffer.sampleRate > 0,
              transform(buffer, first: buffer.count - fftSize, setup: fftSetup, removingDC: removingDC) else {
            return emptySlice(for: buffer)
        }
        return spectrum(for: buffer, history: &history)
    }

    /// A dedicated analyzer for a contiguous stream. The caller resets it on gaps.
    /// Combine overlapping FFTs before advancing averaging and hold history once.
    /// Short inputs wait for a complete window, avoiding zero-padding transients.
    package func processBlockPeak(_ buffer: IQBuffer) -> (peak: SpectrumSlice, interior: SpectrumSlice)? {
        guard let fftSetup, buffer.count > 0,
              buffer.sampleRate.isFinite, buffer.sampleRate > 0 else {
            let empty = emptySlice(for: buffer)
            return (empty, empty)
        }
        blockSamples.append(contentsOf: buffer.samples)
        guard blockSamples.count >= 2 * fftSize else { return nil }
        let result = blockSpectrum(
            IQBuffer(samples: blockSamples, sampleRate: buffer.sampleRate, centerFrequency: buffer.centerFrequency),
            setup: fftSetup
        )
        // Retain half a window so a burst spanning two buffers is seen near the window center.
        blockSamples.removeFirst(blockSamples.count - fftSize)
        return result
    }

    private func blockSpectrum(_ buffer: IQBuffer, setup: FFTSetup) -> (SpectrumSlice, SpectrumSlice) {
        if blockPower.isEmpty { blockPower = [Float](repeating: 0, count: fftSize) }
        let last = buffer.count - fftSize
        // A boundary FFT catches bursts in the tapered edges of adjacent blocks.
        // Keep a separate interior history so its peaks cannot mask a change.
        let start = history.rate == nil ? 0 : min(last, fftSize / 2)
        var first = start
        while true {
            guard transform(buffer, first: first, setup: setup) else {
                let empty = emptySlice(for: buffer)
                return (empty, empty)
            }
            accumulatePower(reset: first == start)
            if first == last { break }
            first = min(last, first + fftSize / 2)
        }
        let interior = spectrum(for: buffer, history: &interiorHistory, peakPower: blockPower)
        if start > 0 {
            guard transform(buffer, first: 0, setup: setup) else {
                let empty = emptySlice(for: buffer)
                return (empty, empty)
            }
            accumulatePower(reset: false)
        }
        return (spectrum(for: buffer, history: &history, peakPower: blockPower), interior)
    }

    private func accumulatePower(reset: Bool) {
        let inPhase = real
        let quadrature = imaginary
        blockPower.withUnsafeMutableBufferPointer { peaks in
            for index in peaks.indices {
                let power = inPhase[index] * inPhase[index] + quadrature[index] * quadrature[index]
                peaks[index] = reset ? power : max(power, peaks[index])
            }
        }
    }

    private func transform(_ buffer: IQBuffer, first: Int, setup: FFTSetup, removingDC: Bool = true) -> Bool {
        var sumI: Float = 0
        var sumQ: Float = 0
        for index in first..<(first + fftSize) {
            let i = buffer.real(index)
            let q = buffer.imaginary(index)
            guard i.isFinite, q.isFinite else { return false }
            sumI += i
            sumQ += q
        }
        let meanI = removingDC ? sumI / Float(fftSize) : 0
        let meanQ = removingDC ? sumQ / Float(fftSize) : 0

        let taps = window
        real.withUnsafeMutableBufferPointer { realBuffer in
            imaginary.withUnsafeMutableBufferPointer { imaginaryBuffer in
                guard let realPointer = realBuffer.baseAddress,
                      let imaginaryPointer = imaginaryBuffer.baseAddress else {
                    return
                }
                let samples = buffer.samples
                for index in taps.indices {
                    realPointer[index] = (samples[(first + index) * 2] - meanI) * taps[index]
                    imaginaryPointer[index] = (samples[(first + index) * 2 + 1] - meanQ) * taps[index]
                }
                var forward = DSPSplitComplex(
                    realp: realPointer,
                    imagp: imaginaryPointer
                )
                vDSP_fft_zip(setup, &forward, 1, log2Size, FFTDirection(FFT_FORWARD))
            }
        }
        return true
    }

    package func resolutionBandwidthHz(sampleRate: Double) -> Double {
        let sum = Double(windowSum)
        return sampleRate * Double(windowSumSquared) / (sum * sum)
    }

    private func spectrum(for buffer: IQBuffer, history: inout History, peakPower: [Float]? = nil) -> SpectrumSlice {
        let half = fftSize / 2
        // Never carry averaging or hold state across frequency grids.
        let sameGrid = history.centerFrequency == buffer.centerFrequency && history.rate == buffer.sampleRate
        let blend = Float(1.0 / Double(configuration.averagingCount))
        history.centerFrequency = buffer.centerFrequency
        history.rate = buffer.sampleRate
        let holdsPeak = configuration.detector == .peakHold
        let holdsMinimum = configuration.detector == .minHold
        if history.averagedPower.isEmpty {
            history.averagedPower = [Float](repeating: 0, count: fftSize)
        }
        if (holdsPeak || holdsMinimum) && history.heldPower.isEmpty {
            history.heldPower = [Float](repeating: 0, count: fftSize)
        }
        for outputIndex in 0..<fftSize {
            let sourceIndex = (outputIndex + half) % fftSize
            let power = (peakPower?[sourceIndex] ?? (real[sourceIndex] * real[sourceIndex]
                + imaginary[sourceIndex] * imaginary[sourceIndex])) * powerScale
            if sameGrid && configuration.averagingCount > 1 {
                history.averagedPower[outputIndex] += blend * (power - history.averagedPower[outputIndex])
            } else {
                history.averagedPower[outputIndex] = power
            }
            let detectedPower: Float
            if holdsPeak || holdsMinimum {
                if sameGrid {
                    detectedPower = holdsPeak
                        ? max(history.averagedPower[outputIndex], history.heldPower[outputIndex])
                        : min(history.averagedPower[outputIndex], history.heldPower[outputIndex])
                } else {
                    detectedPower = history.averagedPower[outputIndex]
                }
                history.heldPower[outputIndex] = detectedPower
            } else {
                detectedPower = history.averagedPower[outputIndex]
            }
            let dBFS = detectedPower > 1e-20
                ? 10 * log10(detectedPower) : -200
            bins[outputIndex] = dBFS
        }

        return SpectrumSlice(
            binsDBFS: bins,
            centerFrequency: buffer.centerFrequency,
            sampleRate: buffer.sampleRate,
            resolutionBandwidthHz: resolutionBandwidthHz(sampleRate: buffer.sampleRate)
        )
    }

    private func emptySlice(for buffer: IQBuffer) -> SpectrumSlice {
        let valid = buffer.count >= fftSize && buffer.sampleRate.isFinite && buffer.sampleRate > 0
        return SpectrumSlice(
            binsDBFS: valid ? [Float](repeating: -.infinity, count: fftSize) : [],
            centerFrequency: buffer.centerFrequency,
            sampleRate: buffer.sampleRate.isFinite && buffer.sampleRate > 0 ? buffer.sampleRate : 0,
            resolutionBandwidthHz: 0
        )
    }
}
