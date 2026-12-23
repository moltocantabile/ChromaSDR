import ChromaSDRCore
import ChromaSDRHardware

package extension DuplexProbeOptions {
    func selectPluto(from devices: [DeviceDescriptor]) throws -> DeviceDescriptor {
        let matches = devices.filter {
            $0.transport == .pluto && (uri == "usb:" || $0.id == "pluto:\(uri)")
                && (serial == nil || $0.serialNumber == serial)
        }
        guard let device = matches.first else { throw SDRError.deviceNotFound }
        guard matches.count == 1 else {
            throw SDRError.invalidConfiguration("Multiple matching Plutos. Specify a unique --serial or --uri.")
        }
        return device
    }

    func verifyIdentity(_ readback: TXReadback, for device: DeviceDescriptor) throws {
        guard readback.uri == device.id, !readback.serialNumber.isEmpty,
              device.serialNumber == nil || device.serialNumber == readback.serialNumber,
              serial == nil || serial == readback.serialNumber else {
            throw SDRError.io("Pluto identity changed between discovery and TX configuration.")
        }
    }
}

package func finishDuplexProbe(_ device: any DuplexSDRDevice, monitor: Task<Void, Never>?) async throws -> TXOffReport {
    // stopTransmit returns the first shutdown report, including any failed hardware readbacks.
    let report = await device.stopTransmit()
    monitor?.cancel()
    await monitor?.value
    guard report.txOffVerified else { throw SDRError.io(report.summary) }
    return report
}
