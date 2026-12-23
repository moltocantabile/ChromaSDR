import ChromaSDRCore
import Foundation
import CryptoKit

public protocol IQSource: Sendable {
    func next() async throws -> IQBuffer?
}

public enum IQPlaybackError: LocalizedError, Equatable, Sendable {
    case invalidMetadata(String)
    case fileSizeMismatch(expectedBytes: Int, actualBytes: UInt64)
    case invalidChunkSize
    case invalidRateMultiplier
    case invalidSeekOffset(Int)
    case notPlaying
    case playbackFinished
    case playbackFailed
    case readInProgress
    case corruptRecording(String)
    case io(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case let .invalidMetadata(message):
            "The recording metadata is invalid: \(message)"
        case let .fileSizeMismatch(expectedBytes, actualBytes):
            "The I/Q file size does not match its metadata: expected \(expectedBytes) bytes, found \(actualBytes)."
        case .invalidChunkSize:
            "The playback chunk size must be positive."
        case .invalidRateMultiplier:
            "The playback rate multiplier must be finite and greater than zero."
        case let .invalidSeekOffset(offset):
            "The seek offset \(offset) is outside the recording."
        case .notPlaying:
            "Playback is paused."
        case .playbackFinished:
            "Playback has finished; seek before playing again."
        case .playbackFailed:
            "Playback failed; seek before playing again."
        case .readInProgress:
            "A playback read is already in progress."
        case let .corruptRecording(message):
            "The I/Q recording is corrupt: \(message)"
        case let .io(message):
            message
        case .cancelled:
            "Playback was cancelled."
        }
    }
}

public enum IQPlaybackState: Sendable, Equatable {
    case paused
    case playing
    case finished
    case cancelled
    case failed
}

public struct IQPlaybackProgress: Sendable, Equatable {
    public let frameOffset: Int
    public let frameCount: Int
    public let fractionComplete: Double

    public init(frameOffset: Int, frameCount: Int) {
        self.frameOffset = frameOffset
        self.frameCount = frameCount
        self.fractionComplete = frameCount == 0 ? 1 : Double(frameOffset) / Double(frameCount)
    }
}

final class PlaybackFile {
    let handle: FileHandle?
    let reader: (any IQDatasetReading)?
    let bytesPerFrame: Int
    private let rawFormat: SigMFSampleFormat

    static func open(_ dataFileURL: URL) throws -> (IQRecordingMetadata, PlaybackFile) {
        do {
            if let reader = try IQRecorder.interchangeReader(from: dataFileURL) {
                return (reader.recordingMetadata, PlaybackFile(reader: reader))
            } else {
                let metadata = try IQRecorder.loadMetadata(from: dataFileURL)
                let (expectedBytes, overflow) = metadata.frameCount.multipliedReportingOverflow(by: MemoryLayout<Float>.size * 2)
                guard !overflow else {
                    throw IQPlaybackError.invalidMetadata("The frame count is too large.")
                }
                let attributes = try FileManager.default.attributesOfItem(atPath: dataFileURL.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular,
                      let size = attributes[.size] as? NSNumber else {
                    throw IQPlaybackError.invalidMetadata("The I/Q path is not a regular file.")
                }
                guard size.uint64Value == UInt64(expectedBytes) else {
                    throw IQPlaybackError.fileSizeMismatch(expectedBytes: expectedBytes, actualBytes: size.uint64Value)
                }
                return (metadata, try PlaybackFile(url: dataFileURL))
            }
        } catch let error as IQPlaybackError {
            throw error
        } catch {
            throw IQPlaybackError.invalidMetadata(error.localizedDescription)
        }
    }

    init(url: URL, rawFormat: SigMFSampleFormat = .cf32_le) throws {
        handle = try FileHandle(forReadingFrom: url)
        reader = nil
        self.rawFormat = rawFormat
        bytesPerFrame = rawFormat.bytesPerFrame
    }

    init(reader: any IQDatasetReading) {
        handle = nil
        self.reader = reader
        rawFormat = .cf32_le
        bytesPerFrame = reader.bytesPerFrame
    }

    deinit {
        if let reader {
            reader.close()
        } else {
            try? handle?.close()
        }
    }

    func seek(frameOffset: Int) throws {
        if let reader {
            try reader.seek(frameOffset: frameOffset)
        } else {
            try handle?.seek(toOffset: UInt64(frameOffset * bytesPerFrame))
        }
    }

    func read(frameCount: Int) throws -> (data: Data, samples: [Float]) {
        if let reader { return try reader.read(frameCount: frameCount) }
        guard let handle else { throw IQPlaybackError.corruptRecording("The playback file is closed.") }
        let byteCount = frameCount * bytesPerFrame
        var data = Data(capacity: byteCount)
        while data.count < byteCount {
            guard let bytes = try handle.read(upToCount: byteCount - data.count), !bytes.isEmpty else {
                throw IQPlaybackError.corruptRecording("The file ended before the expected number of samples.")
            }
            data.append(bytes)
        }
        if rawFormat != .cf32_le { return (data, IQSampleCodec.decode(data, as: rawFormat)) }
        return (data, data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) })
    }

    func close() {
        if let reader {
            reader.close()
        } else {
            try? handle?.close()
        }
    }
}

/// Pull-based playback of normalized float32 I/Q from raw, SigMF, or WAV-IQ recordings.
public actor IQPlaybackSource: IQSource {
    public nonisolated let metadata: IQRecordingMetadata
    public nonisolated let chunkFrameCount: Int
    public private(set) var state: IQPlaybackState = .paused
    public private(set) var rateMultiplier: Double

    private let file: PlaybackFile
    private var frameOffset = 0
    private var hash: SHA256? = SHA256()
    private var nextGap = 0
    private var readGeneration = 0
    private var readInProgress = false
    private var playbackDeadline: ContinuousClock.Instant?
    private static let maximumCatchUp = Duration.milliseconds(80)

    public init(
        dataFileURL: URL,
        chunkFrameCount: Int = 65_536,
        rateMultiplier: Double = 1
    ) throws {
        guard chunkFrameCount > 0 else { throw IQPlaybackError.invalidChunkSize }
        guard rateMultiplier.isFinite, rateMultiplier > 0 else {
            throw IQPlaybackError.invalidRateMultiplier
        }

        self.chunkFrameCount = chunkFrameCount
        self.rateMultiplier = rateMultiplier
        (metadata, file) = try PlaybackFile.open(dataFileURL)
    }

    public var progress: IQPlaybackProgress {
        IQPlaybackProgress(frameOffset: frameOffset, frameCount: metadata.frameCount)
    }

    public var isReading: Bool {
        readInProgress
    }

    public func play() throws {
        switch state {
        case .paused:
            state = .playing
        case .playing:
            break
        case .finished:
            throw IQPlaybackError.playbackFinished
        case .failed:
            throw IQPlaybackError.playbackFailed
        case .cancelled:
            throw IQPlaybackError.cancelled
        }
    }

    public func pause() {
        if state == .playing {
            state = .paused
            resetPacing()
        }
    }

    public func resume() throws {
        try play()
    }

    public func cancel() {
        state = .cancelled
        file.close()
    }

    public func seek(frameOffset: Int) throws {
        guard (0...metadata.frameCount).contains(frameOffset) else {
            throw IQPlaybackError.invalidSeekOffset(frameOffset)
        }
        guard state != .cancelled else { throw IQPlaybackError.cancelled }
        do {
            try file.seek(frameOffset: frameOffset)
        } catch {
            throw IQPlaybackError.io("Could not seek the I/Q file: \(error.localizedDescription)")
        }
        self.frameOffset = frameOffset
        hash = frameOffset == 0 ? SHA256() : nil
        let gaps = metadata.gapOffsets ?? []
        nextGap = gaps.firstIndex(where: { $0 >= frameOffset }) ?? gaps.count
        resetPacing()
        if state == .finished || state == .failed {
            state = .paused
        }
    }

    public func setRateMultiplier(_ multiplier: Double) throws {
        guard multiplier.isFinite, multiplier > 0 else {
            throw IQPlaybackError.invalidRateMultiplier
        }
        if rateMultiplier != multiplier {
            rateMultiplier = multiplier
            resetPacing()
        }
    }

    private func resetPacing() {
        readGeneration &+= 1
        playbackDeadline = nil
    }

    /// After the first renderer submission, let the player queue a short cushion for scheduling jitter.
    package func primeAudio() {
        playbackDeadline = ContinuousClock.now - Self.maximumCatchUp
    }

    public func playbackDelaySeconds(frameCount: Int) -> Double {
        guard frameCount > 0 else { return 0 }
        return Double(frameCount) / metadata.sampleRate / rateMultiplier
    }

    public func next() async throws -> IQBuffer? {
        if Task.isCancelled {
            state = .cancelled
            file.close()
            throw CancellationError()
        }
        if state == .finished {
            return nil
        }
        guard !readInProgress else { throw IQPlaybackError.readInProgress }
        readInProgress = true
        defer { readInProgress = false }
        do {
            while true {
                try Task.checkCancellation()
                guard state == .playing else { throw playbackStateError() }
                if frameOffset == metadata.frameCount {
                    if frameOffset == 0 { try verifyChecksum() }
                    state = .finished
                    return nil
                }

                let generation = readGeneration
                let gaps = metadata.gapOffsets ?? []
                let afterGap = nextGap < gaps.count && gaps[nextGap] == frameOffset
                let next = nextGap + (afterGap ? 1 : 0)
                let end = next < gaps.count ? gaps[next] : metadata.frameCount
                let frames = min(chunkFrameCount, end - frameOffset)
                try await sleep(seconds: playbackDelaySeconds(frameCount: frames), generation: generation)
                try Task.checkCancellation()
                guard readGeneration == generation else { continue }
                guard state == .playing else { throw playbackStateError() }

                let chunk: (data: Data, samples: [Float])
                do {
                    chunk = try file.read(frameCount: frames)
                    if metadata.sha256 != nil {
                        hash?.update(data: chunk.data)
                        if frameOffset + frames == metadata.frameCount { try verifyChecksum() }
                    }
                    nextGap = next
                } catch SigMFError.invalidDataset(let message) {
                    state = .failed
                    throw IQPlaybackError.corruptRecording(message)
                } catch {
                    state = .failed
                    throw error
                }
                try Task.checkCancellation()
                frameOffset += frames
                return IQBuffer(
                    samples: chunk.samples,
                    sampleRate: metadata.sampleRate,
                    centerFrequency: metadata.centerFrequency,
                    firstSampleIndex: (file.reader?.firstSampleIndex ?? 0) + UInt64(frameOffset - frames),
                    discontinuity: afterGap
                )
            }
        } catch is CancellationError {
            state = .cancelled
            file.close()
            throw CancellationError()
        }
    }

    private func verifyChecksum() throws {
        if let digest = metadata.sha256, let hash, Data(hash.finalize()) != digest {
            state = .failed
            throw IQPlaybackError.corruptRecording("SHA-256 checksum mismatch.")
        }
    }

    private func playbackStateError() -> IQPlaybackError {
        switch state {
        case .paused, .playing:
            .notPlaying
        case .finished:
            .playbackFinished
        case .failed:
            .playbackFailed
        case .cancelled:
            .cancelled
        }
    }

    private func sleep(seconds: Double, generation: Int) async throws {
        // Include file I/O and the caller's DSP time in the recording clock.
        var deadline = playbackDeadline ?? ContinuousClock.now
        var remaining = seconds
        while remaining > 0, readGeneration == generation {
            try Task.checkCancellation()
            guard state == .playing else { throw playbackStateError() }
            // Bounded intervals keep even very slow rates interruptible and representable.
            let step = min(remaining, 0.01)
            deadline += .seconds(step)
            if deadline > .now { try await Task.sleep(until: deadline, tolerance: .zero) }
            remaining -= step
        }
        // Bound lateness after accounting for the entire chunk, even when it exceeds the audio lead.
        if readGeneration == generation {
            playbackDeadline = max(deadline, ContinuousClock.now - Self.maximumCatchUp)
        }
    }
}
