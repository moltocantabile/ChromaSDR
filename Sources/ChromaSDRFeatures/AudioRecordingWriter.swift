import ChromaSDRCore
import Foundation

/// Bounded handoff from the receiver actor to serial WAV disk writes.
public final class AudioRecordingWriter: @unchecked Sendable {
    private struct Pending: Sendable {
        let audio: ChromaSDRCore.AudioBuffer?
        let input: AudioRecorder.Input
        let frameCount: Int
    }

    private let recorder: AudioRecorder
    private let maximumPendingFrames: Int
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "ChromaSDR.AudioRecordingWriter", qos: .utility)
    private var pending: [Pending] = []
    private var pendingFrames = 0
    private var workerScheduled = false
    private var failure: Error?
    private var finishing = false

    public init(directoryURL: URL, configuration: ReceiverConfiguration, deviceID: String, volume: Double,
                maximumPendingFrames: Int = 48_000,
                selectedVFO: AudioRecorder.Metadata.SelectedVFO? = nil) throws {
        self.recorder = try AudioRecorder(directoryURL: directoryURL, configuration: configuration,
                                          deviceID: deviceID, volume: volume, selectedVFO: selectedVFO)
        self.maximumPendingFrames = max(1, maximumPendingFrames)
    }

    public var url: URL { recorder.url }

    public func append(_ audio: ChromaSDRCore.AudioBuffer?, input: IQBuffer) throws {
        try append(audio, input: AudioRecorder.Input(input))
    }

    public func append(_ audio: ChromaSDRCore.AudioBuffer?, input: AudioRecorder.Input) throws {
        lock.lock()
        defer { lock.unlock() }
        if let failure { throw failure }
        guard !finishing else { throw SDRError.io("The audio recording is finishing.") }
        let frames: Int
        if let audio {
            frames = audio.frameCount
        } else if input.sampleRate.isFinite, input.sampleRate > 0 {
            frames = estimatedSilenceFrames(input)
        } else {
            frames = 0
        }
        guard pending.count < 64, frames >= 0, frames <= maximumPendingFrames - pendingFrames else {
            throw SDRError.io("The audio recording queue is full; disk writes are not keeping up.")
        }
        pending.append(Pending(audio: audio, input: input, frameCount: frames))
        pendingFrames += frames
        if !workerScheduled {
            workerScheduled = true
            queue.async { [self] in drain() }
        }
    }

    public func finish() async throws -> URL? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                lock.lock()
                finishing = true
                lock.unlock()
                drain()
                let result = Result { try recorder.finish() }
                lock.lock()
                let writeFailure = failure
                pending.removeAll()
                pendingFrames = 0
                lock.unlock()
                if let writeFailure {
                    continuation.resume(throwing: writeFailure)
                } else {
                    continuation.resume(with: result.map { _ in recorder.url })
                }
            }
        }
    }

    private func drain() {
        while true {
            lock.lock()
            guard !pending.isEmpty else {
                workerScheduled = false
                lock.unlock()
                return
            }
            let next = pending.removeFirst()
            pendingFrames -= next.frameCount
            lock.unlock()
            do {
                try recorder.append(next.audio, input: next.input)
            } catch {
                lock.lock()
                failure = error
                pending.removeAll()
                pendingFrames = 0
                workerScheduled = false
                lock.unlock()
                return
            }
        }
    }

    private func estimatedSilenceFrames(_ input: AudioRecorder.Input) -> Int {
        guard input.sampleRate.isFinite, input.sampleRate > 0 else { return 0 }
        let frames = (Double(input.frameCount) * 48_000 / input.sampleRate).rounded()
        return Int(exactly: frames) ?? 0
    }
}
