import Foundation

/// Monotonic configuration generations shared by a UI producer and serial DSP consumer.
/// A newer generation invalidates older work; equal generations remain idempotent.
public struct DSPGenerationGate: Sendable, Equatable {
    private var latest: UInt64 = 0

    public init() {}

    public mutating func issue() -> UInt64 {
        latest &+= 1
        return latest
    }

    public func accepts(_ generation: UInt64) -> Bool {
        generation >= latest
    }

    public mutating func accept(_ generation: UInt64) -> Bool {
        guard accepts(generation) else { return false }
        latest = generation
        return true
    }
}
