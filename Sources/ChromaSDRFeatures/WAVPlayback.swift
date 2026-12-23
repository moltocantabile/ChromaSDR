import AVFAudio
import ChromaSDRCore
import Foundation

public enum WAVPlaybackError: LocalizedError, Sendable {
    case notWAV
    case baseband
    case empty
    case unsupportedFormat(String)
    case unsupportedChannels(Int)
    case unsupportedSampleRate(Double)
    case conversionFailed
    case drainTimeout

    public var errorDescription: String? {
        switch self {
        case .notWAV: "Select a .wav audio file."
        case .baseband: "This WAV contains SDR baseband data. Open it as an I/Q recording."
        case .empty: "The WAV file contains no audio."
        case let .unsupportedFormat(format): "Unsupported WAV encoding: \(format). Use integer PCM or floating-point PCM."
        case let .unsupportedChannels(count): "WAV playback supports mono or stereo audio; this file has \(count) channels."
        case let .unsupportedSampleRate(rate): "WAV playback supports 8–192 kHz audio; this file is \(rate) Hz."
        case .conversionFailed: "The WAV audio could not be converted to 48 kHz with its original channel layout."
        case .drainTimeout: "Audio playback did not finish before the output deadline."
        }
    }
}

public struct WAVPlaybackMetadata: Sendable, Equatable {
    public let url: URL
    public let sampleRateHz: Double
    public let channelCount: Int
    public let bitsPerChannel: Int
    public let isFloat: Bool
    public let frameCount: Int
    public let durationSeconds: Double

    public var channelLayout: ChromaSDRCore.AudioChannelLayout {
        channelCount == 2 ? ChromaSDRCore.AudioChannelLayout.stereo : .mono
    }

    public var formatDescription: String {
        "\(isFloat ? "Float" : "PCM")\(bitsPerChannel) · \(channelCount == 1 ? "Mono" : "Stereo") · \(Int(sampleRateHz.rounded())) Hz"
    }
}

package protocol WAVPlaybackSource: Sendable {
    var metadata: WAVPlaybackMetadata { get }
    func nextChunk() async throws -> ChromaSDRCore.AudioBuffer?
    func seek(seconds: Double) async
    func close() async
}

extension WAVPlaybackReader: WAVPlaybackSource {}

/// AVAudioFile performs format decoding; every read is converted into a bounded 48 kHz chunk with its source channels.
public actor WAVPlaybackReader {
    public static let chunkFrameCapacity = 16_384
    public static let inputFrameCapacity = 2_048

    public nonisolated let metadata: WAVPlaybackMetadata
    private let file: AVAudioFile
    private let converter: AVAudioConverter
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat

    public init(url: URL) throws {
        guard url.pathExtension.lowercased() == "wav" else { throw WAVPlaybackError.notWAV }
        guard try !WAVIQReader.hasAuxiliaryChunk(url) else { throw WAVPlaybackError.baseband }
        let file = try AVAudioFile(forReading: url)
        let source = file.fileFormat
        let description = source.streamDescription.pointee
        guard description.mFormatID == kAudioFormatLinearPCM else {
            throw WAVPlaybackError.unsupportedFormat(source.description)
        }
        let bits = Int(description.mBitsPerChannel)
        guard bits > 0, [16, 24, 32, 64].contains(bits),
              bits != 64 || (description.mFormatFlags & kAudioFormatFlagIsFloat) != 0 else {
            throw WAVPlaybackError.unsupportedFormat(source.description)
        }
        guard source.channelCount == 1 || source.channelCount == 2 else {
            throw WAVPlaybackError.unsupportedChannels(Int(source.channelCount))
        }
        guard source.sampleRate.isFinite, (8_000...192_000).contains(source.sampleRate) else {
            throw WAVPlaybackError.unsupportedSampleRate(source.sampleRate)
        }
        guard file.length > 0 else { throw WAVPlaybackError.empty }
        guard let outputFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: source.channelCount),
              let converter = AVAudioConverter(from: file.processingFormat, to: outputFormat) else {
            throw WAVPlaybackError.conversionFailed
        }
        metadata = WAVPlaybackMetadata(
            url: url,
            sampleRateHz: source.sampleRate,
            channelCount: Int(source.channelCount),
            bitsPerChannel: bits,
            isFloat: (description.mFormatFlags & kAudioFormatFlagIsFloat) != 0,
            frameCount: Int(min(Double(Int.max), (Double(file.length) * 48_000 / source.sampleRate).rounded())),
            durationSeconds: Double(file.length) / source.sampleRate
        )
        self.file = file
        self.converter = converter
        self.inputFormat = file.processingFormat
        self.outputFormat = outputFormat
    }

    public var positionSeconds: Double { Double(file.framePosition) / inputFormat.sampleRate }

    public func seek(seconds: Double) {
        let bounded = min(max(seconds.isFinite ? seconds : 0, 0), metadata.durationSeconds)
        let sourceFrame = min(file.length, AVAudioFramePosition((bounded * inputFormat.sampleRate).rounded()))
        file.framePosition = sourceFrame
        resetConverter()
    }

    /// Returns nil at EOF. A truncated final frame is ignored rather than padded with fabricated audio.
    public func nextChunk() throws -> ChromaSDRCore.AudioBuffer? {
        guard file.framePosition < file.length else { return nil }
        guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(Self.inputFrameCapacity)),
              let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(Self.chunkFrameCapacity)) else {
            throw AudioOutputError.bufferAllocation
        }
        try file.read(into: input)
        guard input.frameLength > 0 else { return nil }
        guard input.format == inputFormat else { throw WAVPlaybackError.conversionFailed }
        var suppliedInput = false
        var suppliedEndOfStream = false
        let atEnd = file.framePosition == file.length
        let status = converter.convert(to: output, error: nil) { _, outStatus in
            if suppliedInput {
                if atEnd && !suppliedEndOfStream {
                    suppliedEndOfStream = true
                    outStatus.pointee = .endOfStream
                } else {
                    outStatus.pointee = .noDataNow
                }
            } else {
                suppliedInput = true
                outStatus.pointee = .haveData
            }
            return input
        }
        guard status != .error, output.frameLength > 0, let channels = output.floatChannelData,
              output.format.channelCount == AVAudioChannelCount(metadata.channelCount) else {
            throw WAVPlaybackError.conversionFailed
        }
        let channelCount = metadata.channelLayout.channelCount
        var samples: [Float] = []
        samples.reserveCapacity(Int(output.frameLength) * channelCount)
        if output.format.isInterleaved {
            let channel = channels[0]
            let sampleCount = Int(output.frameLength) * channelCount
            for index in 0..<sampleCount {
                let sample = channel[index]
                samples.append(sample.isFinite ? min(max(sample, -1), 1) : 0)
            }
        } else {
            for frame in 0..<Int(output.frameLength) {
                for channelIndex in 0..<channelCount {
                    let channel = channels[channelIndex]
                    let sample = channel[frame]
                    samples.append(sample.isFinite ? min(max(sample, -1), 1) : 0)
                }
            }
        }
        return ChromaSDRCore.AudioBuffer(samples: samples, sampleRate: 48_000, channelLayout: metadata.channelLayout)
    }

    public func close() {
        file.framePosition = file.length
    }

    private func resetConverter() {
        converter.reset()
    }
}

public struct WAVPlaybackSnapshot: Sendable, Equatable {
    public let metadata: WAVPlaybackMetadata
    public let positionSeconds: Double
    public let isPlaying: Bool
    public let isMuted: Bool
    public let volume: Double
    public let audio: AudioOutputSnapshot
    public let error: String?
}

/// Direct WAV transport. It owns no DSP graph and feeds the same AudioOutput used by live receivers.
public actor WAVPlaybackEngine {
    private let output: AudioOutput
    private var reader: (any WAVPlaybackSource)?
    private var playTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var playing = false
    private var muted = false
    private var volume: Double = 0.7
    private var positionSeconds = 0.0
    private var failure: String?

    public init() {
        output = AudioOutput()
    }

    public init(renderer: any AudioOutputRendering) {
        output = AudioOutput(renderer: renderer)
    }

    package init(source: any WAVPlaybackSource, renderer: any AudioOutputRendering) {
        reader = source
        output = AudioOutput(renderer: renderer)
    }

    public func open(url: URL) async throws {
        await close()
        let opened = try await Task.detached { try WAVPlaybackReader(url: url) }.value
        reader = opened
        positionSeconds = 0
        failure = nil
        await output.configure(enabled: false, volume: volume, channelLayout: opened.metadata.channelLayout)
    }

    public func play() async {
        guard let reader, !playing else { return }
        if positionSeconds >= reader.metadata.durationSeconds {
            await reader.seek(seconds: 0)
            positionSeconds = 0
        }
        playing = true
        failure = nil
        await configureOutput()
        guard playing else { return }
        generation &+= 1
        let activeGeneration = generation
        playTask = Task { [weak self] in
            await self?.run(generation: activeGeneration)
        }
    }

    public func pause() async {
        await stopPlayback()
    }

    public func togglePlaying() async {
        if playing { await pause() } else { await play() }
    }

    /// Seeking pauses; the transport remains deterministic even while audio is still draining.
    public func seek(seconds: Double) async {
        await stopPlayback()
        guard let reader else { return }
        await reader.seek(seconds: seconds)
        positionSeconds = min(max(seconds.isFinite ? seconds : 0, 0), reader.metadata.durationSeconds)
    }

    public func setVolume(_ volume: Double) async {
        self.volume = volume.isFinite ? min(max(volume, 0), 1) : 0
        await output.setVolume(self.volume)
    }

    public func setMuted(_ muted: Bool) async {
        self.muted = muted
        await output.setMuted(muted)
        if playing && !muted { await configureOutput() }
    }

    public func selectOutputDevice(_ deviceID: AudioDeviceID?) async {
        await output.selectOutputDevice(deviceID)
        if playing { await configureOutput() }
    }

    public func reconcileOutputDevice() async {
        await output.reconcileOutputDevice()
        if playing && !muted { await configureOutput() }
    }

    public func close() async {
        await stopPlayback()
        await reader?.close()
        reader = nil
        await output.stop()
        positionSeconds = 0
        failure = nil
    }

    public func snapshot() async -> WAVPlaybackSnapshot? {
        guard let reader else { return nil }
        return WAVPlaybackSnapshot(
            metadata: reader.metadata,
            positionSeconds: min(positionSeconds, reader.metadata.durationSeconds),
            isPlaying: playing,
            isMuted: muted,
            volume: volume,
            audio: await output.snapshot(),
            error: failure
        )
    }

    private func configureOutput() async {
        await output.configure(enabled: !muted, volume: volume, channelLayout: reader?.metadata.channelLayout ?? .mono)
    }

    private func run(generation activeGeneration: UInt64) async {
        do {
            while !Task.isCancelled, generation == activeGeneration, let reader {
                let chunkStarted = ContinuousClock.now
                guard let chunk = try await reader.nextChunk() else {
                    guard !Task.isCancelled, generation == activeGeneration else { return }
                    positionSeconds = reader.metadata.durationSeconds
                    playing = false
                    await finishPlayback(generation: activeGeneration)
                    return
                }
                guard !Task.isCancelled, generation == activeGeneration else { return }
                positionSeconds += Double(chunk.frameCount) / 48_000
                if !muted {
                    await output.append(chunk)
                }
                let chunkSeconds = Double(chunk.frameCount) / 48_000
                let delay = Duration.seconds(chunkSeconds) - chunkStarted.duration(to: .now)
                if delay > .zero { try await Task.sleep(for: delay) }
            }
        } catch {
            guard !Task.isCancelled, generation == activeGeneration else { return }
            failure = error.localizedDescription
            await stopPlayback()
        }
    }

    private func finishPlayback(generation activeGeneration: UInt64) async {
        var pendingAtDeadline = 0
        if !muted {
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while ContinuousClock.now < deadline {
                let snapshot = await output.snapshot()
                guard generation == activeGeneration else { return }
                pendingAtDeadline = snapshot.pendingFrames
                if let error = snapshot.lastError {
                    failure = error
                    break
                }
                if snapshot.pendingFrames == 0 { break }
                if !snapshot.isRunning {
                    failure = AudioOutputError.engineStopped.localizedDescription
                    break
                }
                do { try await Task.sleep(for: .milliseconds(5)) } catch { break }
            }
        }
        guard generation == activeGeneration else { return }
        if failure == nil, pendingAtDeadline > 0 {
            failure = WAVPlaybackError.drainTimeout.localizedDescription
        }
        await output.stop()
    }

    private func stopPlayback() async {
        playing = false
        generation &+= 1
        playTask?.cancel()
        playTask = nil
        await output.stop()
    }
}
