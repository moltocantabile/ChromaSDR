import AVFAudio
import ChromaSDRCore
import Foundation

/// Single-owner streaming writer for the demodulated channel, before speaker volume.
public final class AudioRecorder {
    public struct Input: Sendable {
        public let sampleRate: Double
        public let centerFrequencyHz: Double
        public let frameCount: Int
        public let firstSampleIndex: UInt64?
        public let discontinuity: Bool

        public init(sampleRate: Double, centerFrequencyHz: Double, frameCount: Int,
                    firstSampleIndex: UInt64?, discontinuity: Bool) {
            self.sampleRate = sampleRate
            self.centerFrequencyHz = centerFrequencyHz
            self.frameCount = frameCount
            self.firstSampleIndex = firstSampleIndex
            self.discontinuity = discontinuity
        }

        public init(_ buffer: IQBuffer) {
            self.init(sampleRate: buffer.sampleRate, centerFrequencyHz: buffer.centerFrequency,
                      frameCount: buffer.count, firstSampleIndex: buffer.firstSampleIndex,
                      discontinuity: buffer.discontinuity)
        }
    }

    public struct Metadata: Codable, Sendable {
        public struct SelectedVFO: Codable, Equatable, Sendable {
            public let sliceID: UUID
            public let tunedFrequencyHz: Double
            public let mode: DemodulationMode
            public let squelchDBFS: Double

            public init(sliceID: UUID, tunedFrequencyHz: Double, mode: DemodulationMode, squelchDBFS: Double) {
                self.sliceID = sliceID
                self.tunedFrequencyHz = tunedFrequencyHz
                self.mode = mode
                self.squelchDBFS = squelchDBFS
            }
        }

        public let createdAt: Date
        public let deviceID: String
        public let centerFrequencyHz: Double
        public let inputSampleRateHz: Double
        public let gainDB: Double?
        public let mode: DemodulationMode
        public let squelchDBFS: Double
        public let monitorVolumeAtStart: Double
        public let audioSampleRateHz: Double
        public let channelCount: Int
        public let frameCount: Int64
        public let droppedIQSamples: UInt64
        /// Nil for sidecars written before multi-slice metadata was introduced.
        public let selectedVFO: SelectedVFO?
    }

    public let url: URL
    public let channelLayout: ChromaSDRCore.AudioChannelLayout
    private let configuration: ReceiverConfiguration
    private let deviceID: String
    private let volume: Double
    private let selectedVFO: Metadata.SelectedVFO?
    private let createdAt = Date()
    private var file: AVAudioFile?
    private var continuity = IQContinuity()
    private var frames: Int64 = 0
    private var silenceRemainder = 0.0

    public init(
        directoryURL: URL,
        configuration: ReceiverConfiguration,
        deviceID: String,
        volume: Double,
        selectedVFO: Metadata.SelectedVFO? = nil
    ) throws {
        guard (selectedVFO?.mode ?? configuration.demodulationMode) != .raw else {
            throw SDRError.invalidConfiguration("Select an audio mode before recording.")
        }
        self.configuration = configuration
        self.deviceID = deviceID
        self.volume = volume
        self.selectedVFO = selectedVFO
        channelLayout = (selectedVFO?.mode ?? configuration.demodulationMode) == .wfm
            ? ChromaSDRCore.AudioChannelLayout.stereo : .mono
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        url = directoryURL.appendingPathComponent("Audio-\(UUID().uuidString).wav")
        file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: channelLayout.channelCount, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
        ])
    }

    /// Preserve elapsed sample time through squelch with silence.
    public func append(_ audio: ChromaSDRCore.AudioBuffer?, input: IQBuffer) throws {
        try append(audio, input: Input(input))
    }

    public func append(_ audio: ChromaSDRCore.AudioBuffer?, input: Input) throws {
        guard let file else { throw SDRError.io("Audio recording has ended.") }
        guard input.sampleRate == configuration.sampleRate, input.centerFrequencyHz == configuration.centerFrequency,
              input.sampleRate >= 1, audio == nil || audio?.sampleRate == 48_000 else {
            throw SDRError.invalidConfiguration("The recording format changed.")
        }
        if let audio {
            guard audio.channelLayout == channelLayout,
                  audio.samples.count == audio.frameCount * channelLayout.channelCount else {
                throw SDRError.invalidConfiguration("The recording channel layout changed.")
            }
        }
        continuity.observe(firstSampleIndex: input.firstSampleIndex, frameCount: input.frameCount,
                           discontinuity: input.discontinuity)
        let count: Int
        if let audio {
            count = audio.frameCount
        } else {
            let exact = Double(input.frameCount) * 48_000 / input.sampleRate + silenceRemainder
            guard let rounded = Int(exactly: exact.rounded()) else { throw SDRError.io("Invalid silence duration.") }
            count = rounded
            silenceRemainder = exact - Double(count)
        }
        guard count > 0 else { return }
        let maximumFrames = Int64(Int(UInt32.max) / (2 * channelLayout.channelCount)) - 2_048
        guard Int64(count) <= maximumFrames - frames,
              let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)),
              let channels = pcm.floatChannelData else {
            throw SDRError.io("WAV capacity reached. Start a new recording.")
        }
        pcm.frameLength = AVAudioFrameCount(count)
        if let audio {
            if file.processingFormat.isInterleaved {
                let channel = channels[0]
                for index in audio.samples.indices {
                    let value = audio.samples[index]
                    if value.isFinite {
                        channel[index] = min(1, max(-1, value))
                    } else {
                        channel[index] = 0
                    }
                }
            } else {
                for channelIndex in 0..<channelLayout.channelCount {
                    let channel = channels[channelIndex]
                    for frame in 0..<count {
                        let value = audio.samples[frame * channelLayout.channelCount + channelIndex]
                        if value.isFinite {
                            channel[frame] = min(1, max(-1, value))
                        } else {
                            channel[frame] = 0
                        }
                    }
                }
            }
        } else if file.processingFormat.isInterleaved {
            let channel = channels[0]
            channel.update(repeating: 0, count: count * channelLayout.channelCount)
        } else {
            for channelIndex in 0..<channelLayout.channelCount {
                let channel = channels[channelIndex]
                channel.update(repeating: 0, count: count)
            }
        }
        try file.write(from: pcm)
        frames += Int64(count)
    }

    @discardableResult
    public func finish() throws -> Metadata {
        guard file != nil else { throw SDRError.io("Audio recording has ended.") }
        file = nil
        let metadata = Metadata(createdAt: createdAt, deviceID: deviceID,
                                centerFrequencyHz: configuration.centerFrequency, inputSampleRateHz: configuration.sampleRate,
                                 gainDB: configuration.gainDB, mode: selectedVFO?.mode ?? configuration.demodulationMode,
                                 squelchDBFS: selectedVFO?.squelchDBFS ?? configuration.squelchDBFS, monitorVolumeAtStart: volume,
                                 audioSampleRateHz: 48_000, channelCount: channelLayout.channelCount,
                                 frameCount: frames, droppedIQSamples: continuity.droppedSamples,
                                 selectedVFO: selectedVFO)
        let sidecar = url.deletingPathExtension().appendingPathExtension("json")
        try JSONEncoder().encode(metadata).write(to: sidecar, options: .withoutOverwriting)
        return metadata
    }
}
