import Foundation

package extension DeviceTransport {
    // AD936x tuning can differ by two hertz at the LO and one sample per second
    // at the converter. Preserve the requested DSP grid across that rounding.
    var loToleranceHz: Double { self == .pluto || self == .soapy ? 2 : 0 }
    var sampleRateToleranceHz: Double { self == .pluto || self == .soapy ? 1 : 0 }
}

public struct ReceiverReadback: Codable, Sendable, Equatable {
    public let frequencyHz: Double?
    public let sampleRateHz: Double?
    public let gainDB: Double?
    public let bandwidthHz: Double?
    public let input: RFPath?

    public init(frequencyHz: Double?, sampleRateHz: Double?, gainDB: Double?, bandwidthHz: Double?, input: RFPath? = nil) {
        self.frequencyHz = frequencyHz
        self.sampleRateHz = sampleRateHz
        self.gainDB = gainDB
        self.bandwidthHz = bandwidthHz
        self.input = input
    }

    public var summary: String {
        func value(_ number: Double?, _ unit: String) -> String {
            guard let number, number.isFinite else { return "unavailable" }
            return String(format: "%.12g", number) + " " + unit
        }
        return "LO \(value(frequencyHz, "Hz")) · Rate \(value(sampleRateHz, "Hz"))\nGain \(value(gainDB, "dB")) · Bandwidth \(value(bandwidthHz, "Hz"))"
            + (input.map { "\nRF input · \($0.summary)" } ?? "")
    }

    package func matches(_ requested: ReceiverConfiguration, transport: DeviceTransport) -> Bool {
        guard let frequencyHz, let sampleRateHz else { return false }
        return abs(frequencyHz - requested.hardwareFrequencyHz) <= transport.loToleranceHz
            && abs(sampleRateHz - requested.sampleRate) <= transport.sampleRateToleranceHz
    }

    public func tuningWarning(requestedLOHz: Double, transport: DeviceTransport? = nil) -> String? {
        if let frequencyHz, frequencyHz.isFinite, frequencyHz > 0,
           abs(frequencyHz - requestedLOHz) > (transport?.loToleranceHz ?? 1) {
            return String(format: "Radio reports %.0f Hz for the requested %.0f Hz LO.", frequencyHz, requestedLOHz)
        }
        return input?.warning(at: requestedLOHz)
    }
}

public enum BiasTeeState: Sendable, Equatable {
    case off
    case on
    case unsupported(String)
}

/// Receive-side antenna-power control. State is the last applied setting, not a hardware getter.
public protocol BiasTeeControl: SDRDevice {
    var biasTeeState: BiasTeeState { get async }
    func setBiasTee(enabled: Bool) async throws
}

public protocol SDRDevice: AnyObject, Sendable {
    var descriptor: DeviceDescriptor { get }
    var lastError: SDRError? { get async }

    func start(configuration: ReceiverConfiguration) async throws
    func update(configuration: ReceiverConfiguration) async throws
    func stop() async
    func samples() -> AsyncStream<IQBuffer>
    func readback() async -> ReceiverReadback?
}

public extension SDRDevice {
    var lastError: SDRError? { nil }
    func readback() async -> ReceiverReadback? { nil }
}

public protocol DeviceRepository: Sendable {
    func discover() async throws -> [DeviceDescriptor]
    func open(_ descriptor: DeviceDescriptor) async throws -> any SDRDevice
}
