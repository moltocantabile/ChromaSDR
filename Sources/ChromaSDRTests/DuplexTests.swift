import ChromaSDRFixtures
import ChromaSDRCore
import Foundation

private let duplexDevice = DeviceDescriptor(
    id: "pluto-test",
    name: "Test Pluto",
    transport: .pluto,
    serialNumber: "test-serial",
    frequencyRange: 70_000_000...6_000_000_000,
    sampleRates: [2_048_000]
)

private let duplexSimulatorDevice = DeviceDescriptor(
    id: "simulator-test",
    name: "Test Simulator",
    transport: .simulator,
    serialNumber: "simulator-serial",
    frequencyRange: duplexDevice.frequencyRange,
    sampleRates: duplexDevice.sampleRates
)

private func duplexWaveform(
    id: UUID = UUID(),
    peakDBFS: Double = -20,
    durationSeconds: Double = 0.1
) -> TXWaveform {
    TXWaveform(id: id, sampleRate: 2_048_000, peakDBFS: peakDBFS, durationSeconds: durationSeconds)
}

private func duplexConfiguration(
    device: DeviceDescriptor = duplexSimulatorDevice,
    waveform: TXWaveform? = nil,
    sessionID: UUID = UUID(uuidString: "11111111-1111-1111-1111-111111111111") ?? UUID(),
    attenuationDB: Double = -40,
    externalAttenuationDB: Double? = 30,
    loHz: Double = 100_000_000,
    sampleRate: Double = 2_048_000,
    bandwidthHz: Double = 1_024_000
) -> TransmitConfiguration {
    TransmitConfiguration(
        device: device,
        sessionID: sessionID,
        loHz: loHz,
        sampleRate: sampleRate,
        bandwidthHz: bandwidthHz,
        attenuationDB: attenuationDB,
        externalAttenuationDB: externalAttenuationDB,
        waveform: waveform ?? duplexWaveform()
    )
}

private func expectDuplexError(
    _ expected: DuplexError,
    _ body: () throws -> Void
) throws {
    do {
        try body()
        throw TestFailure("Expected \(expected)")
    } catch let error as DuplexError {
        try expectEqual(error, expected)
    }
}

public func duplexTests() -> [TestCase] {
    [
        TestCase(name: "duplex simulator completes one finite burst and shuts down once") {
            let tx = duplexConfiguration(waveform: duplexWaveform(durationSeconds: 0.004))
            let simulator = try DuplexSimulator(configuration: tx)
            try expectEqual(await simulator.state, .configured)
            try await simulator.transmit(tx.waveform, configuration: tx)
            try expectEqual(await simulator.state, .stopped)
            try expectEqual(await simulator.killSwitchSteps, [
                .cancelProducerAndWatchdog, .cancelAndStopBuffers, .destroyBlocksAndStream,
                .disableDDS, .applyMaximumAttenuation, .destroyContext,
            ])
            await simulator.stop()
            do {
                try await simulator.transmit(tx.waveform, configuration: tx)
                throw TestFailure("Stopped session transmitted again")
            } catch is DuplexError {}
            try expectEqual(await simulator.killSwitchInvocationCount, 1)
        },
        TestCase(name: "duplex simulator rejects changed settings and waveform") {
            let tx = duplexConfiguration()
            let changed = duplexConfiguration(waveform: tx.waveform, sessionID: UUID())
            for (waveform, settings) in [(tx.waveform, changed), (duplexWaveform(), tx)] {
                let simulator = try DuplexSimulator(configuration: tx)
                do {
                    try await simulator.transmit(waveform, configuration: settings)
                    throw TestFailure("Started a mismatched burst")
                } catch is DuplexError {}
                try expectEqual(await simulator.state, .stopped)
                try expectEqual(await simulator.killSwitchInvocationCount, 0)
            }
        },
        TestCase(name: "duplex simulator cancellation and disconnect force TX off") {
            for cancel in [true, false] {
                let tx = duplexConfiguration()
                let simulator = try DuplexSimulator(configuration: tx)
                let task = Task { try await simulator.transmit(tx.waveform, configuration: tx) }
                let deadline = ContinuousClock.now.advanced(by: .seconds(1))
                while await simulator.state == .configured, ContinuousClock.now < deadline { await Task.yield() }
                try expectEqual(await simulator.state, .transmitting)
                if cancel { task.cancel() } else { await simulator.disconnect() }
                do {
                    try await task.value
                    throw TestFailure("Interrupted burst completed")
                } catch is CancellationError where cancel {
                } catch is DuplexError where !cancel {}
                try expectEqual(await simulator.state, .stopped)
                try expectEqual(await simulator.killSwitchInvocationCount, 1)
            }
        },
        TestCase(name: "duplex antenna profile keeps stricter attenuation peak and duration limits") {
            try expectEqual(DuplexPolicy.cable.maximumAttenuationDB, -20)
            try expectEqual(DuplexPolicy.cable.maximumPeakDBFS, -10)
            try expectEqual(DuplexPolicy.cable.maximumDurationSeconds, 1)
            try expectEqual(DuplexPolicy.antenna.maximumAttenuationDB, -30)
            try expectEqual(DuplexPolicy.antenna.maximumPeakDBFS, -20)
            try expectEqual(DuplexPolicy.antenna.maximumDurationSeconds, 0.25)
            try DuplexPolicy.antenna.validate(duplexConfiguration(
                waveform: duplexWaveform(peakDBFS: -20, durationSeconds: 0.25),
                attenuationDB: -30,
                externalAttenuationDB: 0
            ))
            let cableOnly = [
                duplexConfiguration(attenuationDB: -20),
                duplexConfiguration(waveform: duplexWaveform(peakDBFS: -10)),
                duplexConfiguration(waveform: duplexWaveform(durationSeconds: 0.5)),
            ]
            for configuration in cableOnly {
                try DuplexPolicy.cable.validate(configuration)
                do {
                    try DuplexPolicy.antenna.validate(configuration)
                    throw TestFailure("Antenna profile accepted a cable-only limit")
                } catch is DuplexError {}
            }
            let invalidExternalAttenuation: [Double?] = [nil, -0.01]
            for externalAttenuationDB in invalidExternalAttenuation {
                do {
                    try DuplexPolicy.antenna.validate(duplexConfiguration(
                        waveform: duplexWaveform(peakDBFS: -20, durationSeconds: 0.25),
                        attenuationDB: -30,
                        externalAttenuationDB: externalAttenuationDB
                    ))
                    throw TestFailure("Antenna profile accepted missing or negative external attenuation")
                } catch is DuplexError {}
            }
        },
        TestCase(name: "duplex rejects unsafe policy values and non-finite inputs") {
            let unsafeConfigurations = [
                duplexConfiguration(waveform: duplexWaveform(peakDBFS: -9.99)),
                duplexConfiguration(waveform: duplexWaveform(peakDBFS: .nan)),
                duplexConfiguration(waveform: duplexWaveform(peakDBFS: .infinity)),
                duplexConfiguration(waveform: duplexWaveform(durationSeconds: 1.0001)),
                duplexConfiguration(waveform: duplexWaveform(durationSeconds: .infinity)),
                duplexConfiguration(waveform: duplexWaveform(durationSeconds: .nan)),
                duplexConfiguration(externalAttenuationDB: 29.99),
                duplexConfiguration(externalAttenuationDB: .nan),
                duplexConfiguration(externalAttenuationDB: .infinity),
            ]
            for configuration in unsafeConfigurations {
                do {
                    try DuplexPolicy.cable.validate(configuration)
                    throw TestFailure("Unsafe configuration accepted")
                } catch is DuplexError {}
            }
        },
        TestCase(name: "duplex attenuation enforces the full hardware range and quarter-dB steps") {
            for attenuation in [-20, -20.25, -40, -89.75] {
                try DuplexPolicy.cable.validate(duplexConfiguration(attenuationDB: attenuation))
            }
            for attenuation in [-19.99, -89.76, -20.1, -40.1, -89.6, .nan, .infinity, -.infinity] {
                do {
                    try DuplexPolicy.cable.validate(duplexConfiguration(attenuationDB: attenuation))
                    throw TestFailure("Unsafe attenuation accepted: \(attenuation)")
                } catch is DuplexError {}
            }
        },
        TestCase(name: "duplex accepts documented cable boundary values") {
            let configuration = duplexConfiguration(
                waveform: duplexWaveform(peakDBFS: -10, durationSeconds: 1),
                attenuationDB: -20,
                externalAttenuationDB: 30
            )
            try DuplexPolicy.cable.validate(configuration)
        },
        TestCase(name: "duplex rejects missing external attenuation and LO or rate mismatch") {
            let configurations = [
                duplexConfiguration(externalAttenuationDB: nil),
                duplexConfiguration(loHz: .nan),
                duplexConfiguration(loHz: 1),
                duplexConfiguration(sampleRate: 4_000_000),
                duplexConfiguration(bandwidthHz: 3_000_000),
            ]
            for configuration in configurations {
                do {
                    try DuplexPolicy.cable.validate(configuration)
                    throw TestFailure("Unsafe configuration accepted")
                } catch is DuplexError {}
            }
        },
        TestCase(name: "duplex policy rejects RTL-SDR and accepts Pluto and simulator descriptors") {
            let rtl = duplexConfiguration(device: DeviceDescriptor(
                id: "rtl-test", name: "RTL-SDR", transport: .rtlSDR,
                frequencyRange: duplexDevice.frequencyRange, sampleRates: duplexDevice.sampleRates
            ))
            try expectDuplexError(.unsupportedDevice("This radio does not support transmission")) {
                try DuplexPolicy.cable.validate(rtl)
            }
            try DuplexPolicy.cable.validate(duplexConfiguration(device: duplexDevice))
            try DuplexPolicy.cable.validate(duplexConfiguration())
        },
        TestCase(name: "duplex simulator rejects physical Pluto descriptors") {
            try expectDuplexError(.unsupportedDevice("DuplexSimulator requires a simulated device")) {
                _ = try DuplexSimulator(configuration: duplexConfiguration(device: duplexDevice))
            }
        },
    ]
}
