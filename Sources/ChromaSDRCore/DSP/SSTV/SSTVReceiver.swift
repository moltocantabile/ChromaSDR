import Foundation

/// A session-local, centered FM data path. Integrate complex input over each 48 kHz
/// interval, then discriminate without audio squelch, DC rejection or de-emphasis.
public final class SSTVReceiver {
    public private(set) var progress = SSTVProgress(phase: .searching, decodedLines: 0)
    public private(set) var resets = 0
    // RGB is available only after both rows in a chroma pair have been decoded.
    package var previewPixels: [UInt8] { progress.phase == .receiving ? decoder.pixels : [] }
    private var decoder = SSTVDecoder()
    private var continuity = IQContinuity()
    private var rate = 0.0
    private var center = 0.0
    private var phase = 0.0
    private var sumI: Float = 0
    private var sumQ: Float = 0
    private var lastI: Float = 0
    private var lastQ: Float = 0
    private var audio = [Float]()

    public init() {
        decoder.onProgress = { [weak self] in self?.progress = $0 }
    }

    public func process(_ buffer: IQBuffer) -> SSTVFrame? {
        let gap = continuity.observe(buffer)
        guard (48_000...61_440_000).contains(buffer.sampleRate), buffer.centerFrequency.isFinite,
              buffer.samples.count.isMultiple(of: 2) else {
            reset(invalid: true)
            return nil
        }
        if gap || (rate > 0 && (rate != buffer.sampleRate || center != buffer.centerFrequency)) {
            reset(invalid: false)
        }
        rate = buffer.sampleRate
        center = buffer.centerFrequency
        audio.removeAll(keepingCapacity: true)
        for index in 0..<buffer.count {
            let i = buffer.real(index)
            let q = buffer.imaginary(index)
            guard i.isFinite, q.isFinite else {
                reset(invalid: true)
                return nil
            }
            sumI += i
            sumQ += q
            phase += SSTVTiming.sampleRate
            if phase >= rate {
                phase -= rate
                let cross = sumQ * lastI - sumI * lastQ
                let dot = sumI * lastI + sumQ * lastQ
                audio.append(atan2(cross, dot) * (48_000 / (2 * Float.pi * 5_000)))
                lastI = sumI
                lastQ = sumQ
                sumI = 0
                sumQ = 0
            }
        }
        return decoder.process(AudioBuffer(samples: audio, sampleRate: SSTVTiming.sampleRate))
    }

    /// Decode an already demodulated WAV at the decoder clock, without an FM discriminator.
    package func processAudio(_ buffer: AudioBuffer) -> SSTVFrame? {
        if buffer.channelLayout == .mono { return decoder.process(buffer) }
        audio.removeAll(keepingCapacity: true)
        audio.reserveCapacity(buffer.frameCount)
        for frame in 0..<buffer.frameCount {
            audio.append((buffer.samples[2 * frame] + buffer.samples[2 * frame + 1]) * 0.5)
        }
        return decoder.process(AudioBuffer(samples: audio, sampleRate: buffer.sampleRate))
    }

    private func reset(invalid: Bool) {
        resets += 1
        decoder = SSTVDecoder()
        decoder.onProgress = { [weak self] in self?.progress = $0 }
        progress = SSTVProgress(phase: invalid ? .invalidInput : .searching, decodedLines: 0)
        phase = 0
        sumI = 0
        sumQ = 0
        lastI = 0
        lastQ = 0
        rate = 0
    }
}
