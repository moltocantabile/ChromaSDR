import Accelerate
import AVFoundation
import Foundation

struct TXInputError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// A bounded quarter-second FIFO bridges the independent audio and radio clocks.
/// Overflow discards the oldest audio. Short underruns insert silence without stalling the radio.
public final class TXLiveAudio: @unchecked Sendable {
    public let sampleRateHz: Double
    private let lock = NSLock()
    private var ring: [Float]
    private var head = 0
    private var buffered = 0
    private var lastInput = ContinuousClock.now
    private var stopped = false
    private var peak: Float = 0
    private var shortReads = 0

    public init(sampleRateHz: Double) throws {
        guard (8_000...384_000).contains(sampleRateHz) else {
            throw TXInputError("Choose an audio input between 8 and 384 kHz.")
        }
        self.sampleRateHz = sampleRateHz
        ring = [Float](repeating: 0, count: Int(sampleRateHz / 4))
    }

    public func write(_ samples: [Float]) {
        samples.withUnsafeBufferPointer { write($0) }
    }

    fileprivate func write(_ samples: UnsafeBufferPointer<Float>) {
        guard !samples.isEmpty else { return }
        let magnitude = vDSP.maximumMagnitude(samples)
        lock.withLock {
            guard !stopped else { return }
            peak = max(peak, magnitude)
            lastInput = .now
            let count = min(ring.count, samples.count)
            let discarded = max(0, buffered + count - ring.count)
            head = (head + discarded) % ring.count
            buffered -= discarded
            let start = (head + buffered) % ring.count
            let first = min(count, ring.count - start)
            ring.withUnsafeMutableBufferPointer { buffer in
                guard let dst = buffer.baseAddress, let src = samples.baseAddress else { return }
                let input = src + (samples.count - count)
                (dst + start).update(from: input, count: first)
                if first < count { dst.update(from: input + first, count: count - first) }
            }
            buffered += count
        }
    }

    fileprivate var primed: Bool {
        lock.withLock { buffered >= Int(sampleRateHz * 0.06) }
    }

    package struct Meter: Sendable {
        package let peakDBFS: Double
        package let shortReads: Int
    }

    package func readMeter() -> Meter {
        lock.withLock {
            defer { peak = 0 }
            return Meter(peakDBFS: peak > 0 ? 20 * log10(Double(peak)) : -.infinity, shortReads: shortReads)
        }
    }

    fileprivate func stop() {
        lock.withLock { stopped = true }
    }

    func read(_ count: Int) throws -> [Float] {
        var result = [Float](repeating: 0, count: count)
        try lock.withLock {
            guard !stopped, lastInput.duration(to: .now) < .seconds(1) else {
                throw TXInputError("The microphone stopped delivering audio. Check the audio input and restart TX.")
            }
            let amount = min(buffered, count)
            if amount < count { shortReads += 1 }
            for i in 0..<amount { result[i] = ring[(head + i) % ring.count] }
            buffered -= amount
            head = (head + amount) % ring.count
        }
        return result
    }
}

/// A capture session is retained only for the duration of a microphone transmission.
/// After start returns, stop is the sole operation on the engine and is serialized by the lock.
public final class TXMicrophone: @unchecked Sendable {
    public let audio: TXLiveAudio
    private let lock = NSLock()
    private var engine: AVAudioEngine?

    private init() throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else {
            throw TXInputError("Choose a working default microphone in System Settings.")
        }
        let audio = try TXLiveAudio(sampleRateHz: format.sampleRate)
        self.audio = audio
        self.engine = engine
        input.installTap(onBus: 0, bufferSize: 1_024, format: format) { buffer, _ in
            guard let channel = buffer.floatChannelData?[0], buffer.format.sampleRate == audio.sampleRateHz else {
                audio.stop()
                return
            }
            audio.write(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
        do {
            try engine.start()
        } catch {
            stop()
            throw error
        }
    }

    public static func start() async throws -> TXMicrophone {
        guard Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil else {
            throw TXInputError("Launch ChromaSDR.app to use the microphone.")
        }
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw TXInputError("Allow ChromaSDR microphone access in System Settings → Privacy & Security → Microphone.")
        }
        try Task.checkCancellation()
        let mic = try TXMicrophone()
        do {
            let deadline = ContinuousClock.now + .seconds(2)
            while !mic.audio.primed {
                guard .now < deadline else {
                    throw TXInputError("The default microphone is silent or unavailable. Check the input in System Settings.")
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            return mic
        } catch {
            mic.stop()
            throw error
        }
    }

    public func stop() {
        let current = lock.withLock {
            defer { engine = nil }
            return engine
        }
        guard let current else { return }
        audio.stop()
        current.inputNode.removeTap(onBus: 0)
        current.stop()
    }

    deinit { stop() }
}
