import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private actor CoverageTestDevice: SDRDevice {
    nonisolated let descriptor = DeviceDescriptor(
        id: "scan-coverage-test",
        name: "Scan Coverage Test SDR",
        transport: .simulator,
        frequencyRange: 1_000_000...2_000_000_000,
        sampleRates: [2_000_000]
    )

    private let stream: AsyncStream<IQBuffer>
    private let continuation: AsyncStream<IQBuffer>.Continuation
    private let failureFrequency: Double?
    private let negotiatedRate: Double?
    private var configurations: [ReceiverConfiguration] = []
    private var startCount = 0

    init(failureFrequency: Double? = nil, negotiatedRate: Double? = nil) {
        self.failureFrequency = failureFrequency
        self.negotiatedRate = negotiatedRate
        (stream, continuation) = AsyncStream.makeStream()
    }

    func start(configuration: ReceiverConfiguration) async throws {
        startCount += 1
        try apply(configuration)
    }

    func update(configuration: ReceiverConfiguration) async throws {
        try apply(configuration)
    }

    func stop() async {
        continuation.finish()
    }

    func readback() async -> ReceiverReadback? {
        ReceiverReadback(frequencyHz: configurations.last?.centerFrequency, sampleRateHz: negotiatedRate,
                         gainDB: nil, bandwidthHz: nil)
    }

    nonisolated func samples() -> AsyncStream<IQBuffer> {
        stream
    }

    func appliedConfigurations() -> [ReceiverConfiguration] {
        configurations
    }

    func starts() -> Int {
        startCount
    }

    private func apply(_ configuration: ReceiverConfiguration) throws {
        configurations.append(configuration)
        if configuration.centerFrequency == failureFrequency {
            throw SDRError.io("Injected scan update failure.")
        }
        continuation.yield(IQBuffer(
            samples: [Float](repeating: 0, count: 64),
            sampleRate: negotiatedRate ?? configuration.sampleRate,
            centerFrequency: configuration.centerFrequency
        ))
    }
}

private func scanEvents(
    engine: ScanEngine,
    configuration: ScanConfiguration,
    base: ReceiverConfiguration
) async -> [ScanEvent] {
    let stream = await engine.scan(configuration, base: base)
    var events: [ScanEvent] = []
    for await event in stream {
        events.append(event)
    }
    return events
}

private func tunedFrequencies(in events: [ScanEvent]) -> [Double] {
    events.compactMap { event in
        if case let .tuned(frequency) = event { return frequency }
        return nil
    }
}

public func scanCoverageTests() -> [TestCase] {
    let base = ReceiverConfiguration(
        centerFrequency: 100_000_000,
        sampleRate: 2_000_000,
        fftSize: 64
    )

    return [
        TestCase(name: "scan coverage follows a negotiated rate and flags gaps in the actual span") {
            for step in [1_000_000.0, 1_500_000] {
                let device = CoverageTestDevice(negotiatedRate: 1_200_000)
                let engine = ScanEngine(device: device, analyzer: SpectrumAnalyzer(fftSize: 64))
                let configuration = ScanConfiguration(startFrequency: 100e6, endFrequency: 102e6, stepHz: step,
                                                      dwellSeconds: 0, adaptive: false)
                let watchdog = Task {
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    await device.stop()
                }
                defer { watchdog.cancel() }
                let events = await scanEvents(engine: engine, configuration: configuration, base: base)
                if step == 1_000_000 {
                    try expectEqual(tunedFrequencies(in: events), [100e6, 101e6, 102e6])
                    try expectEqual(events.last, .completed)
                } else {
                    guard case let .failed(message) = events.last, message.contains("coverage gaps") else {
                        throw TestFailure("Scan missed a negotiated-rate coverage gap")
                    }
                }
                try expectEqual(await device.appliedConfigurations().last, base)
            }
        },
        TestCase(name: "scan coverage rejects a step wider than the receiver span") {
            let device = CoverageTestDevice()
            let engine = ScanEngine(device: device, analyzer: SpectrumAnalyzer(fftSize: 64))
            let configuration = ScanConfiguration(
                startFrequency: 100_000_000,
                endFrequency: 101_000_000,
                stepHz: 3_000_000,
                dwellSeconds: 0,
                adaptive: false
            )
            let events = await scanEvents(engine: engine, configuration: configuration, base: base)

            try expectEqual(events.count, 1)
            guard case let .failed(message) = events[0] else {
                throw TestFailure("Expected an excessive scan step to fail")
            }
            try expect(message.lowercased().contains("coverage gaps"))
            try expectEqual(tunedFrequencies(in: events), [])
            try expectEqual(await device.starts(), 0)
            try expectEqual(await device.appliedConfigurations(), [])
        },
        TestCase(name: "scan coverage includes the end when step exceeds the scan range") {
            let device = CoverageTestDevice()
            let engine = ScanEngine(device: device, analyzer: SpectrumAnalyzer(fftSize: 64))
            let configuration = ScanConfiguration(
                startFrequency: 100_000_000,
                endFrequency: 100_500_000,
                stepHz: 1_000_000,
                dwellSeconds: 0,
                adaptive: false
            )
            let events = await scanEvents(engine: engine, configuration: configuration, base: base)
            let frequencies = tunedFrequencies(in: events)

            try expectEqual(frequencies, [100_000_000, 100_500_000])
            try expectEqual(events.last, .completed)
            let configurations = await device.appliedConfigurations()
            try expectEqual(configurations.first?.centerFrequency, configuration.startFrequency)
            try expectEqual(configurations.last, base)
        },
        TestCase(name: "scan coverage keeps boundary tuning windows contiguous") {
            let device = CoverageTestDevice()
            let engine = ScanEngine(device: device, analyzer: SpectrumAnalyzer(fftSize: 64))
            let configuration = ScanConfiguration(
                startFrequency: 100_000_000,
                endFrequency: 106_000_000,
                stepHz: 2_000_000,
                dwellSeconds: 0,
                adaptive: false
            )
            let events = await scanEvents(engine: engine, configuration: configuration, base: base)
            let frequencies = tunedFrequencies(in: events)

            try expectEqual(frequencies, [100_000_000, 102_000_000, 104_000_000, 106_000_000])
            try expectEqual(events.last, .completed)
            for (lower, upper) in zip(frequencies, frequencies.dropFirst()) {
                try expect(upper - lower <= base.sampleRate)
                try expect(upper - base.sampleRate / 2 <= lower + base.sampleRate / 2)
            }
            try expectEqual(frequencies.first, configuration.startFrequency)
            try expectEqual(frequencies.last, configuration.endFrequency)
            try expectEqual(await device.appliedConfigurations().last, base)
        },
        TestCase(name: "scan coverage restores base after a mid-scan failure") {
            let device = CoverageTestDevice(failureFrequency: 102_000_000)
            let engine = ScanEngine(device: device, analyzer: SpectrumAnalyzer(fftSize: 64))
            let configuration = ScanConfiguration(
                startFrequency: 100_000_000,
                endFrequency: 106_000_000,
                stepHz: 2_000_000,
                dwellSeconds: 0,
                adaptive: false
            )
            let events = await scanEvents(engine: engine, configuration: configuration, base: base)

            try expectEqual(tunedFrequencies(in: events), [100_000_000])
            guard case .failed = events.last else {
                throw TestFailure("Expected the injected scan update failure")
            }
            let configurations = await device.appliedConfigurations()
            try expectEqual(configurations.last, base)
            try expect(configurations.contains { $0.centerFrequency == 102_000_000 })
        },
    ]
}
