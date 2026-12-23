import ChromaSDRCore

/// Linear time scaling for playback audio. Spectrum and video keep the source pacing.
public final class PlaybackAudioResampler {
    private struct ChannelState {
        var previousSample: Float?
        var pending: [Float] = []
    }

    private var rate: Double
    private var nextOutputFrame = 0.0
    private var nextInputFrame = 0
    private var channelLayout: AudioChannelLayout = .mono
    private var channels: [ChannelState]

    public init(rate: Double = 1) {
        self.rate = rate.isFinite && rate > 0 ? rate : 1
        channels = Array(repeating: ChannelState(), count: channelLayout.channelCount)
    }

    public func setRate(_ rate: Double) {
        guard rate.isFinite, rate > 0, rate != self.rate else { return }
        self.rate = rate
        reset()
    }

    public func reset(rate: Double? = nil) {
        if let rate, rate.isFinite, rate > 0 { self.rate = rate }
        nextOutputFrame = 0
        nextInputFrame = 0
        channels = Array(repeating: ChannelState(), count: channelLayout.channelCount)
    }

    public func outputFrameCount(inputFrameCount: Int) -> Int {
        guard inputFrameCount > 0 else { return 0 }
        let lastAvailableFrame = Double(nextInputFrame + inputFrameCount - 1)
        guard nextOutputFrame <= lastAvailableFrame else { return 0 }
        return Int(((lastAvailableFrame - nextOutputFrame) / rate).rounded(.down)) + 1
    }

    public func process(_ samples: [Float]) -> [Float] {
        process(samples, channelLayout: .mono)
    }

    public func process(_ buffer: AudioBuffer) -> [Float] {
        guard !buffer.samples.isEmpty,
              buffer.samples.count % buffer.channelLayout.channelCount == 0 else { return [] }
        return process(buffer.samples, channelLayout: buffer.channelLayout)
    }

    private func process(_ samples: [Float], channelLayout requestedLayout: AudioChannelLayout) -> [Float] {
        guard !samples.isEmpty else { return [] }
        if channelLayout != requestedLayout {
            channelLayout = requestedLayout
            channels = Array(repeating: ChannelState(), count: channelLayout.channelCount)
            nextOutputFrame = 0
            nextInputFrame = 0
        }
        let channelCount = channelLayout.channelCount
        let frameCount = samples.count / channelCount
        for channelIndex in 0..<channelCount {
            var pending = channels[channelIndex].pending
            pending.reserveCapacity(pending.count + frameCount)
            var sampleIndex = channelIndex
            for _ in 0..<frameCount {
                pending.append(samples[sampleIndex])
                sampleIndex += channelCount
            }
            channels[channelIndex].pending = pending
        }
        let lastAvailableFrame = Double(nextInputFrame + frameCount - 1)
        var outputByChannel = Array(repeating: [Float](), count: channelCount)
        let outputCount = outputFrameCount(inputFrameCount: frameCount)
        for channelIndex in outputByChannel.indices {
            outputByChannel[channelIndex].reserveCapacity(outputCount)
        }
        while nextOutputFrame <= lastAvailableFrame {
            let localFrame = nextOutputFrame - Double(nextInputFrame)
            for channelIndex in 0..<channelCount {
                let pending = channels[channelIndex].pending
                let left: Float
                let right: Float
                let fraction: Float
                if localFrame < 0 {
                    left = channels[channelIndex].previousSample ?? pending[0]
                    right = pending[0]
                    fraction = Float(localFrame + 1)
                } else {
                    let index = min(Int(localFrame.rounded(.down)), pending.count - 1)
                    left = pending[index]
                    right = index + 1 < pending.count ? pending[index + 1] : pending[index]
                    fraction = Float(min(max(localFrame - Double(index), 0), 1))
                }
                outputByChannel[channelIndex].append(left + (right - left) * fraction)
            }
            nextOutputFrame += rate
        }
        for channelIndex in channels.indices {
            channels[channelIndex].previousSample = channels[channelIndex].pending.removeLast()
            channels[channelIndex].pending.removeAll(keepingCapacity: true)
        }
        nextInputFrame += frameCount
        var output: [Float] = []
        output.reserveCapacity(outputByChannel[0].count * channelCount)
        for frame in outputByChannel[0].indices {
            for channelIndex in 0..<channelCount {
                output.append(outputByChannel[channelIndex][frame])
            }
        }
        return output
    }
}
