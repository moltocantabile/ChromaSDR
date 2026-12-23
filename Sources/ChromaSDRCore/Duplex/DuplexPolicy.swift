import Foundation

public enum DuplexError: Error, Equatable, Sendable {
    case invalidConfiguration(String)
    case unsupportedDevice(String)
    case invalidTransition(String)
}

public struct DuplexPolicy: Sendable, Equatable {
    public static let cable = DuplexPolicy()
    public static let antenna = DuplexPolicy(
        maximumAttenuationDB: -30,
        maximumPeakDBFS: -20,
        maximumDurationSeconds: 0.25,
        minimumExternalAttenuationDB: 0
    )

    public let defaultAttenuationDB: Double
    public let minimumAttenuationDB: Double
    public let maximumAttenuationDB: Double
    public let attenuationStepDB: Double
    public let maximumPeakDBFS: Double
    public let maximumDurationSeconds: Double
    public let minimumExternalAttenuationDB: Double

    private init(
        defaultAttenuationDB: Double = -40,
        minimumAttenuationDB: Double = -89.75,
        maximumAttenuationDB: Double = -20,
        attenuationStepDB: Double = 0.25,
        maximumPeakDBFS: Double = -10,
        maximumDurationSeconds: Double = 1,
        minimumExternalAttenuationDB: Double = 30
    ) {
        self.defaultAttenuationDB = defaultAttenuationDB
        self.minimumAttenuationDB = minimumAttenuationDB
        self.maximumAttenuationDB = maximumAttenuationDB
        self.attenuationStepDB = attenuationStepDB
        self.maximumPeakDBFS = maximumPeakDBFS
        self.maximumDurationSeconds = maximumDurationSeconds
        self.minimumExternalAttenuationDB = minimumExternalAttenuationDB
    }

    public func gainRangeDB(for device: DeviceDescriptor) -> ClosedRange<Double> {
        guard let tx = device.transmit else { return minimumAttenuationDB...maximumAttenuationDB }
        guard let range = tx.gainRangeDB else { return 0...0 }
        let span = max(0, range.upperBound + maximumAttenuationDB - range.lowerBound)
        let step = tx.gainStepDB
        return range.lowerBound...(range.lowerBound + (step > 0 ? floor(span / step) * step : span))
    }

    /// Validation has no side effects and cannot enable a hardware transmit path.
    public func validate(_ configuration: TransmitConfiguration) throws {
        guard configuration.device.supportsTransmit
            || configuration.device.transport == .simulator else {
            throw DuplexError.unsupportedDevice("This radio does not support transmission")
        }
        guard !configuration.device.id.isEmpty else {
            throw DuplexError.invalidConfiguration("Device identity is empty")
        }
        guard configuration.loHz.isFinite,
              configuration.device.tuningLimitsHz.contains(configuration.loHz) else {
            throw DuplexError.invalidConfiguration("The driver cannot represent this TX oscillator frequency.")
        }
        guard configuration.sampleRate.isFinite, configuration.sampleRate > 0,
              configuration.device.transmitRates.isEmpty
                || configuration.device.transmitRates.contains(configuration.sampleRate) else {
            throw DuplexError.invalidConfiguration("Sample rate must be positive and supported")
        }
        guard configuration.bandwidthHz.isFinite, configuration.bandwidthHz > 0,
              configuration.bandwidthHz <= configuration.sampleRate else {
            throw DuplexError.invalidConfiguration("Bandwidth must be positive and no greater than sample rate")
        }
        if let antenna = configuration.antenna, configuration.device.transmit?.antennas.contains(antenna) != true {
            throw DuplexError.invalidConfiguration("Choose a TX antenna reported by the radio.")
        }
        let range = gainRangeDB(for: configuration.device)
        let step = configuration.device.transmit?.gainStepDB ?? attenuationStepDB
        let steps = step > 0 ? (configuration.attenuationDB - range.lowerBound) / step : 0
        guard configuration.attenuationDB.isFinite, range.contains(configuration.attenuationDB),
              abs(steps - steps.rounded()) < 1e-7 else {
            if configuration.device.transmit != nil {
                let spacing = step > 0 ? " in \(limitDescription(step)) dB steps" : ""
                throw DuplexError.invalidConfiguration("Set TX gain within \(limitDescription(range.lowerBound))…\(limitDescription(range.upperBound)) dB\(spacing).")
            }
            throw DuplexError.invalidConfiguration(
                "TX attenuation must be within \(limitDescription(minimumAttenuationDB))...\(limitDescription(maximumAttenuationDB)) dB in \(limitDescription(attenuationStepDB)) dB steps"
            )
        }
        guard let external = configuration.externalAttenuationDB,
              external.isFinite, external >= minimumExternalAttenuationDB else {
            throw DuplexError.invalidConfiguration("External attenuation must be at least \(limitDescription(minimumExternalAttenuationDB)) dB")
        }
        guard configuration.waveform.sampleRate == configuration.sampleRate else {
            throw DuplexError.invalidConfiguration("TX and waveform sample rates must be equal")
        }
        try validateWaveform(configuration.waveform)
    }

    package func validateWaveform(_ waveform: TXWaveform) throws {
        guard waveform.sampleRate.isFinite, waveform.sampleRate > 0 else {
            throw DuplexError.invalidConfiguration("Waveform sample rate must be finite and positive")
        }
        guard waveform.peakDBFS.isFinite, waveform.peakDBFS <= maximumPeakDBFS else {
            throw DuplexError.invalidConfiguration("Waveform peak is above the ceiling or non-finite")
        }
        guard waveform.durationSeconds.isFinite, waveform.durationSeconds > 0,
              waveform.durationSeconds <= maximumDurationSeconds else {
            let durationLimit = maximumDurationSeconds == 1
                ? "one second" : "\(limitDescription(maximumDurationSeconds)) seconds"
            throw DuplexError.invalidConfiguration("Burst duration must be finite, positive, and at most \(durationLimit)")
        }
    }

    private func limitDescription(_ value: Double) -> String {
        String(format: "%g", value)
    }
}
