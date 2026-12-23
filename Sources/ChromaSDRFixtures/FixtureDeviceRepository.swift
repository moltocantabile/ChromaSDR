import ChromaSDRCore
import ChromaSDRHardware

public extension DeviceDescriptor {
    static var simulator: DeviceDescriptor {
        DeviceDescriptor(
            id: "simulator",
            name: "Deterministic Simulator",
            transport: .simulator,
            frequencyRange: 1_000...6_000_000_000,
            sampleRates: [240_000, 1_024_000, 2_048_000, 3_200_000]
        )
    }
}

/// Explicitly injected by tests and development probes. Normal discovery uses HardwareManager.
public struct FixtureDeviceRepository: DeviceRepository {
    private let hardware: HardwareManager

    public init(discoverPhysicalDevices: Bool = false) {
        hardware = HardwareManager(discoverPhysicalDevices: discoverPhysicalDevices)
    }

    public var discoveryIssues: [String] {
        get async { await hardware.discoveryIssues }
    }

    public func discover() async throws -> [DeviceDescriptor] {
        let devices = try await hardware.discover()
        return [.simulator] + devices
    }

    public func open(_ descriptor: DeviceDescriptor) async throws -> any SDRDevice {
        if descriptor.transport == .simulator { return SimulatedSDR() }
        return try await hardware.open(descriptor)
    }
}
