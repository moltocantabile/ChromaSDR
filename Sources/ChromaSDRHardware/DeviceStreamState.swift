import ChromaSDRCore
import Foundation

/// Locked bridge required because SDRDevice.samples() is synchronous and nonisolated.
package final class DeviceStreamState: @unchecked Sendable {
    private let lock = NSLock()
    private var stream: AsyncStream<IQBuffer>?
    private var continuation: AsyncStream<IQBuffer>.Continuation?
    private var producer: Task<Void, Never>?
    private var generation: UInt64 = 0

    package init() {}

    package func open(bufferedFrames: Int = 32) {
        lock.lock()
        defer { lock.unlock() }
        let (stream, continuation) = AsyncStream<IQBuffer>.makeStream(bufferingPolicy: .bufferingNewest(bufferedFrames))
        self.stream = stream
        self.continuation = continuation
        generation += 1
    }

    package func beginIfNeeded(
        _ body: @escaping @Sendable (AsyncStream<IQBuffer>.Continuation, UInt64) async -> Void
    ) -> AsyncStream<IQBuffer>? {
        lock.lock()
        defer { lock.unlock() }
        guard let stream, let continuation else { return nil }
        if producer == nil {
            let generation = generation
            producer = Task { await body(continuation, generation) }
        }
        return stream
    }

    package func finish(_ generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard generation == self.generation else { return }
        continuation?.finish()
        continuation = nil
        stream = nil
        producer = nil
    }

    private func prepareStop() -> (Task<Void, Never>?, AsyncStream<IQBuffer>.Continuation?) {
        let task: Task<Void, Never>?
        let continuation: AsyncStream<IQBuffer>.Continuation?
        lock.lock()
        task = producer
        producer = nil
        continuation = self.continuation
        self.continuation = nil
        stream = nil
        generation += 1
        lock.unlock()
        return (task, continuation)
    }

    package func stop() async {
        let (task, continuation) = prepareStop()
        task?.cancel()
        continuation?.finish()
        await task?.value
    }
}

/// Owned by a single producer. Count frames before bufferingNewest can evict an older frame.
package struct IndexedIQWriter {
    let continuation: AsyncStream<IQBuffer>.Continuation
    private var nextIndex: UInt64 = 0
    private var restarted = false

    package init(_ continuation: AsyncStream<IQBuffer>.Continuation) { self.continuation = continuation }

    /// A restarted radio has an unknown gap in acquisition. Keep the host index exact.
    mutating func markRestart() { restarted = nextIndex != 0 }

    package mutating func yield(_ buffer: IQBuffer) -> AsyncStream<IQBuffer>.Continuation.YieldResult {
        defer {
            nextIndex &+= UInt64(buffer.count)
            restarted = false
        }
        return continuation.yield(IQBuffer(samples: buffer.samples, sampleRate: buffer.sampleRate,
                                           centerFrequency: buffer.centerFrequency, firstSampleIndex: nextIndex,
                                           discontinuity: restarted || buffer.discontinuity))
    }
}
