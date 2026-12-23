import ChromaSDRCore
import Foundation

public actor HardwareManager: DeviceRepository {
    private let discoverPhysicalDevices: Bool
    public private(set) var discoveryIssues: [String] = []

    public init(discoverPhysicalDevices: Bool = true) {
        self.discoverPhysicalDevices = discoverPhysicalDevices
    }

    public func discover() async throws -> [DeviceDescriptor] {
        var descriptors: [DeviceDescriptor] = []
        discoveryIssues.removeAll()
        guard discoverPhysicalDevices else { return descriptors }

        let rtlSDR = await Task.detached { try RTLSDR.discover() }.result
        let pluto = await Task.detached { try PlutoSDR.discover() }.result
        if case let .success(devices) = rtlSDR {
            descriptors += devices
        } else if case let .failure(error) = rtlSDR {
            discoveryIssues.append("RTL-SDR: \(error.localizedDescription)")
        }
        if case let .success(devices) = pluto {
            descriptors += devices
        } else if case let .failure(error) = pluto {
            discoveryIssues.append("Pluto: \(error.localizedDescription)")
        }
        return descriptors
    }

    public func open(_ descriptor: DeviceDescriptor) async throws -> any SDRDevice {
        switch descriptor.transport {
        case .simulator:
            throw SDRError.deviceNotFound
        case .rtlSDR:
            return try await RTLSDR.open(descriptor)
        case .pluto:
            return try await PlutoSDR.open(descriptor)
        case .soapy:
            return SoapyReceiver(descriptor: descriptor)
        case .remote:
            if descriptor.id.hasPrefix("spyserver://") {
                return try await SpyServerDevice.open(descriptor)
            }
            return try await RTLTCPDevice.open(descriptor)
        }
    }
}

package enum HardwareConfiguration {
    /// The receiver bandwidth follows the sample rate. DSP-only edits leave the radio running.
    static func tuningChanged(from previous: ReceiverConfiguration, to next: ReceiverConfiguration) -> Bool {
        previous.centerFrequency != next.centerFrequency || previous.hardwareFrequencyHz != next.hardwareFrequencyHz ||
            previous.sampleRate != next.sampleRate || previous.gainDB != next.gainDB ||
            previous.rfInputID != next.rfInputID
    }

    package static func validate(
        _ configuration: ReceiverConfiguration,
        for descriptor: DeviceDescriptor,
        requireListedSampleRate: Bool = false
    ) throws {
        guard configuration.centerFrequency.isFinite,
              descriptor.tuningLimitsHz.contains(configuration.centerFrequency) else {
            throw SDRError.invalidConfiguration("This driver cannot represent the requested frequency.")
        }
        if let selection = configuration.rfInputID,
           !descriptor.receiveInputs.contains(where: { $0.id == selection }) {
            throw SDRError.invalidConfiguration("The selected RF input is unavailable.")
        }
        guard (-200...200).contains(configuration.correctionPPM),
              descriptor.tuningLimitsHz.contains(configuration.hardwareFrequencyHz) else {
            throw SDRError.invalidConfiguration("Check the LO correction (±200 ppm) and receiver tuning limits.")
        }
        guard configuration.sampleRate.isFinite,
              configuration.sampleRate >= 1,
              configuration.sampleRate <= Double(UInt32.max) else {
            throw SDRError.invalidConfiguration("Sample rate must be between 1 Hz and the 32-bit rate limit.")
        }
        guard (1...65_536).contains(configuration.fftSize) else {
            throw SDRError.invalidConfiguration("FFT size must be between 1 and 65,536 samples.")
        }
        if requireListedSampleRate && !descriptor.sampleRates.contains(configuration.sampleRate) {
            throw SDRError.invalidConfiguration("Select a supported sample rate: \(descriptor.sampleRates).")
        }
        if let gainDB = configuration.gainDB {
            guard gainDB.isFinite,
                  let range = descriptor.gainRange,
                  range.contains(gainDB) else {
                throw SDRError.invalidConfiguration("Gain is outside the receiver's supported range.")
            }
        }
    }
}
