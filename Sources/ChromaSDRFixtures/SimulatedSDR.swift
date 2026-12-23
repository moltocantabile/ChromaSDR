import ChromaSDRCore
import ChromaSDRHardware
import Foundation

/// Deterministic receive-only waveform source; useful without any SDR libraries or USB devices.
public actor SimulatedSDR: SDRDevice {
    public nonisolated let descriptor = DeviceDescriptor.simulator

    private struct Generator {
        var sampleIndex: UInt64 = 0
        var noiseState: UInt64 = 0x9e37_79b9_7f4a_7c15

        mutating func noise() -> Float {
            noiseState ^= noiseState << 13
            noiseState ^= noiseState >> 7
            noiseState ^= noiseState << 17
            return Float(Double(noiseState & 0xffff_ffff) / 2_147_483_648 - 1) * 0.025
        }

        mutating func frame(sampleCount: Int, configuration: ReceiverConfiguration) -> [Float] {
            var samples = [Float]()
            samples.reserveCapacity(sampleCount * 2)
            let rate = configuration.sampleRate
            let omega = 2 * Double.pi / rate
            let amplitudeModulation = 1 + 0.18 * sin(Double(sampleIndex) * omega * 0.7)
            var tones: [(Double, Double, Double)] = [
                (-0.183 * rate, 0.42, 0),
                (0.271 * rate, 0.22, 0.7),
                (0.041 * rate, 0, 1.9),
            ]
            for _ in 0..<sampleCount {
                let time = Double(sampleIndex) / rate
                let drift = 900 * sin(time * 0.31)
                tones[2].0 += drift
                tones[2].1 = 0.08 * amplitudeModulation
                var i = noise()
                var q = noise()
                for (offset, amplitude, phase) in tones {
                    let angle = 2 * Double.pi * offset * time + phase
                    i += Float(amplitude * cos(angle))
                    q += Float(amplitude * sin(angle))
                }
                samples.append(i)
                samples.append(q)
                sampleIndex += 1
            }
            return samples
        }
    }

    private var configuration: ReceiverConfiguration?
    private let streamState = DeviceStreamState()
    private var generator = Generator()
    public private(set) var lastError: SDRError?

    public init() {}

    public func start(configuration: ReceiverConfiguration) async throws {
        try HardwareConfiguration.validate(configuration, for: descriptor)
        await stop()
        generator = Generator()
        self.configuration = configuration
        lastError = nil
        streamState.open()
    }

    public func update(configuration: ReceiverConfiguration) async throws {
        try HardwareConfiguration.validate(configuration, for: descriptor)
        guard self.configuration != nil else {
            throw SDRError.invalidConfiguration("Start the receiver before updating it.")
        }
        self.configuration = configuration
    }

    public func readback() async -> ReceiverReadback? {
        guard let configuration else { return nil }
        return ReceiverReadback(frequencyHz: configuration.hardwareFrequencyHz, sampleRateHz: configuration.sampleRate,
                                gainDB: nil, bandwidthHz: configuration.sampleRate)
    }

    public func stop() async {
        configuration = nil
        await streamState.stop()
    }

    /// Returns the current long-lived stream. Use one iterator for the entire started session.
    public nonisolated func samples() -> AsyncStream<IQBuffer> {
        streamState.beginIfNeeded { [weak self] continuation, generation in
            guard let self else { return }
            var writer = IndexedIQWriter(continuation)
            while !Task.isCancelled {
                guard let current = await self.currentConfiguration() else { break }
                let count = HardwareConfiguration.frameSampleCount(configuration: current)
                let frame = await self.makeFrame(sampleCount: count, configuration: current)
                if case .terminated = writer.yield(frame) { break }
                do {
                    try await Task.sleep(
                        nanoseconds: HardwareConfiguration.frameDurationNanoseconds(configuration: current)
                    )
                } catch {
                    break
                }
            }
            self.streamState.finish(generation)
        } ?? AsyncStream { $0.finish() }
    }

    private func currentConfiguration() -> ReceiverConfiguration? { configuration }

    private func makeFrame(sampleCount: Int, configuration: ReceiverConfiguration) -> IQBuffer {
        IQBuffer(
            samples: generator.frame(sampleCount: sampleCount, configuration: configuration),
            sampleRate: configuration.sampleRate,
            centerFrequency: configuration.centerFrequency
        )
    }

}

extension HardwareConfiguration {
    package static func frameSampleCount(configuration: ReceiverConfiguration) -> Int {
        max(2_048, configuration.fftSize)
    }

    package static func frameDurationNanoseconds(configuration: ReceiverConfiguration) -> UInt64 {
        let seconds = Double(frameSampleCount(configuration: configuration)) / configuration.sampleRate
        return max(1, UInt64((seconds * 1_000_000_000).rounded(.up)))
    }
}
