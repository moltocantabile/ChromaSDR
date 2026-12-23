import Accelerate

/// Unwindowed complex FFT with the forward sign convention and 1/N scaling.
public final class OFDMFFT {
    public let fftSize: Int

    private let log2Size: vDSP_Length
    private let fftSetup: FFTSetup?
    private var real: [Float]
    private var imaginary: [Float]

    public init(fftSize: Int) throws {
        guard fftSize >= 2, fftSize <= 65_536, fftSize & (fftSize - 1) == 0 else {
            throw OFDMError.invalidConfiguration("FFT size must be a power of two from 2 through 65,536")
        }
        self.fftSize = fftSize
        self.log2Size = vDSP_Length(fftSize.trailingZeroBitCount)
        guard let setup = vDSP_create_fftsetup(log2Size, FFTRadix(kFFTRadix2)) else {
            throw OFDMError.invalidConfiguration("Accelerate could not create the FFT setup")
        }
        self.fftSetup = setup
        self.real = [Float](repeating: 0, count: fftSize)
        self.imaginary = [Float](repeating: 0, count: fftSize)
    }

    deinit {
        if let fftSetup {
            vDSP_destroy_fftsetup(fftSetup)
        }
    }

    /// Accepts and returns interleaved I/Q. A positive-frequency complex tone
    /// `exp(+i*2*pi*k*n/N)` appears at FFT bin `k` with its original amplitude.
    public func forward(_ samples: [Float]) throws -> [Float] {
        guard samples.count == fftSize * 2 else {
            throw OFDMError.invalidInput("FFT input must contain exactly \(fftSize) complex samples")
        }
        for sample in samples where !sample.isFinite {
            throw OFDMError.invalidInput("FFT input samples must be finite")
        }
        guard let fftSetup else {
            throw OFDMError.invalidConfiguration("FFT setup is unavailable")
        }

        for index in 0..<fftSize {
            real[index] = samples[index * 2]
            imaginary[index] = samples[index * 2 + 1]
        }

        real.withUnsafeMutableBufferPointer { realBuffer in
            imaginary.withUnsafeMutableBufferPointer { imaginaryBuffer in
                guard let realPointer = realBuffer.baseAddress,
                      let imaginaryPointer = imaginaryBuffer.baseAddress else {
                    return
                }
                var split = DSPSplitComplex(realp: realPointer, imagp: imaginaryPointer)
                vDSP_fft_zip(fftSetup, &split, 1, log2Size, FFTDirection(FFT_FORWARD))
                var scale = Float(1) / Float(fftSize)
                vDSP_vsmul(realPointer, 1, &scale, realPointer, 1, vDSP_Length(fftSize))
                vDSP_vsmul(imaginaryPointer, 1, &scale, imaginaryPointer, 1, vDSP_Length(fftSize))
            }
        }

        var output = [Float](repeating: 0, count: fftSize * 2)
        for index in 0..<fftSize {
            output[index * 2] = real[index]
            output[index * 2 + 1] = imaginary[index]
        }
        return output
    }
}
