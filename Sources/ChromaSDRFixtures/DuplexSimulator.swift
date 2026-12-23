import ChromaSDRCore
import Foundation

/// One finite transmission on a simulated device. No I/Q leaves the fixture.
public actor DuplexSimulator {
    public let configuration: TransmitConfiguration
    public private(set) var state: DuplexState = .configured
    public private(set) var lastError: (any Error)?
    public private(set) var killSwitchSteps: [DuplexKillSwitchStep] = []
    public private(set) var killSwitchInvocationCount = 0

    public init(configuration: TransmitConfiguration, policy: DuplexPolicy = .cable) throws {
        try policy.validate(configuration)
        guard configuration.device.transport == .simulator else {
            throw DuplexError.unsupportedDevice("DuplexSimulator requires a simulated device")
        }
        self.configuration = configuration
    }

    public func transmit(_ waveform: TXWaveform, configuration requested: TransmitConfiguration) async throws {
        guard state == .configured, configuration == requested, waveform == configuration.waveform else {
            let error = DuplexError.invalidTransition("The current session or waveform changed")
            fail(error)
            throw error
        }
        do {
            try Task.checkCancellation()
            state = .transmitting
            try await Task.sleep(for: .seconds(waveform.durationSeconds))
            if let lastError { throw lastError }
            stop()
        } catch {
            fail(error)
            throw error
        }
    }

    public func stop() {
        if state == .transmitting {
            killSwitchSteps = [
                .cancelProducerAndWatchdog, .cancelAndStopBuffers, .destroyBlocksAndStream,
                .disableDDS, .applyMaximumAttenuation, .destroyContext,
            ]
            killSwitchInvocationCount += 1
        }
        state = .stopped
    }

    public func fail(_ error: any Error) {
        stop()
        lastError = error
    }

    public func disconnect() {
        fail(DuplexError.invalidTransition("Device disconnected"))
    }
}
