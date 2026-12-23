import ChromaSDRCore
import Foundation

/// Single-shot peak trigger anchored at the start of the first qualifying buffer.
public struct IQClipWindow: Sendable {
    private let thresholdDBFS: Float
    private var buffers: [IQBuffer] = []
    private var count = 0
    private var leadingTrim = 0
    private var remaining: Int?
    private var continuity = IQContinuity()
    public private(set) var finished = false

    public init(thresholdDBFS: Float) {
        self.thresholdDBFS = thresholdDBFS
    }

    public mutating func ingest(_ buffer: IQBuffer, peakDBFS: Float) throws -> [IQBuffer]? {
        guard !finished else { return nil }
        guard thresholdDBFS.isFinite, (1...30_720_000).contains(buffer.sampleRate),
              (1...65_536).contains(buffer.count), buffer.samples.count.isMultiple(of: 2) else {
            throw SDRError.invalidConfiguration("Unsupported clip buffer or trigger level.")
        }
        if let first = buffers.first, first.centerFrequency != buffer.centerFrequency || first.sampleRate != buffer.sampleRate {
            throw SDRError.invalidConfiguration("Clip stopped because tuning changed.")
        }
        if continuity.observe(buffer) {
            guard remaining == nil else {
                finished = true
                buffers = []
                throw SDRError.io("Clip interrupted by a sample gap. Arm again.")
            }
            buffers.removeAll(keepingCapacity: true)
            count = 0
        }

        let preRoll = Int((buffer.sampleRate * 0.05).rounded(.up))
        if remaining == nil, count >= preRoll, peakDBFS >= thresholdDBFS {
            leadingTrim = count - preRoll
            remaining = Int((buffer.sampleRate * 0.2).rounded(.up))
        }
        buffers.append(buffer)
        count += buffer.count
        if let remaining {
            self.remaining = remaining - buffer.count
            if buffer.count >= remaining {
                // Retain whole buffers until completion. Only the two edges can overhang.
                if leadingTrim > 0 {
                    let first = buffers[0]
                    buffers[0] = Self.slice(first, frames: leadingTrim..<first.count)
                }
                if remaining < buffer.count {
                    buffers[buffers.count - 1] = Self.slice(buffer, frames: 0..<remaining)
                }
                finished = true
                defer { buffers = [] }
                return buffers
            }
        } else {
            while let first = buffers.first, count - first.count >= preRoll {
                count -= buffers.removeFirst().count
            }
        }
        return nil
    }

    private static func slice(_ buffer: IQBuffer, frames: Range<Int>) -> IQBuffer {
        IQBuffer(samples: Array(buffer.samples[(2 * frames.lowerBound)..<(2 * frames.upperBound)]),
                 sampleRate: buffer.sampleRate, centerFrequency: buffer.centerFrequency,
                 firstSampleIndex: buffer.firstSampleIndex.map { $0 &+ UInt64(frames.lowerBound) },
                 discontinuity: frames.lowerBound == 0 && buffer.discontinuity)
    }
}
