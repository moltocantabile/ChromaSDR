import ChromaSDRCore
import Foundation
import os

package enum RTLSDR {
    // librtlsdr and rtl_tcp use the same tuner IDs. Neither reports analog tuning endpoints.
    package static func tunerName(_ type: UInt32?) -> String {
        switch type {
        case 1: "E4000"
        case 2: "FC0012"
        case 3: "FC0013"
        case 4: "FC2580"
        case 5: "R820T/2"
        case 6: "R828D"
        default: "Tuner"
        }
    }

    package static func input(tuner: UInt32?, direct: Int32?, clockHz: UInt32?, pllStatus: Int32?) -> RFPath {
        switch direct {
        case 1, 2:
            let range = clockHz.flatMap { $0 > 0 ? 0...Double($0) : nil }
            return RFPath(id: direct == 1 ? "i" : "q", name: direct == 1 ? "Direct I" : "Direct Q", frequencyRangeHz: range)
        case 0:
            // rtlsdr_is_tuner_PLL_locked returns 0 on lock, 1 on loss, negative when unsupported.
            let locked = pllStatus.flatMap { value in value == 0 || value == 1 ? value == 0 : nil }
            return RFPath(id: "tuner", name: tunerName(tuner), pllLocked: locked)
        default:
            return RFPath(id: "unknown", name: "\(tunerName(tuner)) · Input unreported")
        }
    }

    package static func directSelection(_ id: String?, frequencyHz: Double, clockHz: UInt32?) throws -> Int32? {
        switch id {
        case nil: return nil
        case "tuner": return 0
        case "i": return 1
        case "q": return 2
        case "auto-i", "auto-q":
            guard let clockHz, clockHz > 0 else {
                throw SDRError.unsupported("Automatic input switching requires the device ADC clock.")
            }
            guard frequencyHz < Double(clockHz) else { return 0 }
            return id == "auto-i" ? 1 : 2
        default: throw SDRError.invalidConfiguration("Unknown RTL-SDR RF input.")
        }
    }

    package static func switchInput(to requested: Int32, read: () -> Int32, write: (Int32) -> Int32,
                                    tuneTarget: () throws -> Void) throws {
        let previous = read()
        guard previous != requested else { return }
        var result = write(requested)
        // librtlsdr restores the old direct-sampling frequency after enabling the tuner.
        // An HF tuning error can therefore follow a successful path change.
        if result != 0, requested == 0, (1...2).contains(previous), read() == 0 {
            try tuneTarget()
            result = write(requested)
        }
        guard result == 0, read() == requested else {
            throw SDRError.io("RTL-SDR could not switch the RF input (\(result)).")
        }
    }

    // rtlsdr_get_version packs the major and minor into the high and low 16 bits.
    // The 0.9 driver frees in-flight libusb transfers on macOS during async cancel,
    // even with two buffers. Reconfigure only between complete synchronous reads.
    package static func requiresSerializedReads(version: UInt32?) -> Bool {
        version == 0x0000_0009
    }

    static let libraryPaths = libraryPaths(environment: ProcessInfo.processInfo.environment)

    package static func libraryPaths(environment: [String: String]) -> [String] {
        if let path = environment["LIBRTLSDR_PATH"], path.hasPrefix("/") {
            return [path]
        }
        var paths = [String]()
        if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            paths.append(support.appendingPathComponent("ChromaSDR/Drivers/librtlsdr.dylib").path)
        }
        return paths + DynamicLibrary.installed(["librtlsdr.dylib", "librtlsdr.so"], environment: environment)
    }

    static func discover() throws -> [DeviceDescriptor] {
        let library = try DynamicLibrary(paths: libraryPaths, name: "librtlsdr")
        let api = try RTLLibrary(library: library)
        return api.descriptors()
    }

    static func open(_ descriptor: DeviceDescriptor) async throws -> any SDRDevice {
        let library = try DynamicLibrary(paths: libraryPaths, name: "librtlsdr")
        let api = try RTLLibrary(library: library)
        let devices = api.descriptors()
        guard let match = devices.first(where: { $0.id == descriptor.id }) else {
            throw SDRError.deviceNotFound
        }
        let handle = try RTLHandle(library: library, api: api, descriptor: match)
        return RTLDevice(descriptor: match, handle: handle)
    }
}

package enum RTLBiasTeeModel {
    package static func unsupportedReason(manufacturer: String?, product: String?) -> String? {
        let normalizedManufacturer = manufacturer?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let normalizedProduct = product?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let supportedProducts = ["blog v3", "blog v4", "blog v4l"]
        guard normalizedManufacturer == "rtlsdrblog",
              let normalizedProduct,
              supportedProducts.contains(normalizedProduct) else {
            let identity = [manufacturer, product]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " / ")
            return "Bias tee control is unavailable for \(identity.isEmpty ? "this RTL-SDR" : identity). Only RTL-SDR Blog V3, V4, and V4L are supported."
        }
        return nil
    }
}

package final class RTLBiasTee: @unchecked Sendable {
    private let lock = NSLock()
    private let write: ((Bool) -> Int32)?
    private let closeAction: () -> Void
    private var state: BiasTeeState
    private var closed = false

    package init(
        write: ((Bool) -> Int32)?,
        unsupportedReason: String?,
        close: @escaping () -> Void
    ) {
        self.write = unsupportedReason == nil ? write : nil
        closeAction = close
        if let unsupportedReason {
            state = .unsupported(unsupportedReason)
        } else if let write {
            let result = write(false)
            state = result == 0
                ? .off
                : .unsupported("Could not set RTL-SDR bias tee off on open (\(result)); bias tee state is unknown.")
        } else {
            state = .unsupported("Bias tee control is unavailable.")
        }
    }

    package var currentState: BiasTeeState {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    package func setEnabled(_ enabled: Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else {
            throw SDRError.io("Cannot change bias tee on a closed RTL-SDR.")
        }
        guard let write else {
            if case let .unsupported(reason) = state {
                throw SDRError.unsupported(reason)
            }
            throw SDRError.unsupported("Bias tee control is unavailable.")
        }
        let result = write(enabled)
        guard result == 0 else {
            let action = enabled ? "enable" : "disable"
            let message = "RTL-SDR rejected bias tee \(action) (\(result)); bias tee state is unknown."
            state = .unsupported(message)
            throw SDRError.io(message)
        }
        state = enabled ? .on : .off
    }

    package func forceOff() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        forceOffLocked()
    }

    package func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        forceOffLocked()
        closed = true
        closeAction()
    }

    private func forceOffLocked() {
        guard let write else { return }
        let result = write(false)
        if result == 0 {
            state = .off
        } else {
            state = .unsupported("Could not force RTL-SDR bias tee off (\(result)); bias tee state is unknown.")
        }
    }
}

final class RTLLibrary {
    typealias ReadAsync = @convention(c) (
        UnsafeMutableRawPointer?, RTLSampleCallback, UnsafeMutableRawPointer?, UInt32, UInt32
    ) -> Int32
    typealias CancelAsync = @convention(c) (UnsafeMutableRawPointer?) -> Int32
    typealias SetBiasTee = @convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32
    typealias ReadUInt32 = @convention(c) (UnsafeMutableRawPointer?) -> UInt32
    typealias ReadUInt64 = @convention(c) (UnsafeMutableRawPointer?) -> UInt64
    typealias WriteFrequency64 = @convention(c) (UnsafeMutableRawPointer?, UInt64) -> Int32
    typealias WriteDirect = @convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32
    typealias ReadClock = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>?) -> Int32
    typealias ReadUInt32Version = @convention(c) () -> UInt32
    typealias ReadInt32 = @convention(c) (UnsafeMutableRawPointer?) -> Int32
    let readFrequency: ReadUInt32?
    let readFrequency64: ReadUInt64?
    let writeFrequency64: WriteFrequency64?
    let readTuner: ReadUInt32?
    let readDirect: ReadInt32?
    let writeDirect: WriteDirect?
    let readClock: ReadClock?
    let pllStatus: ReadInt32?
    let readRate: ReadUInt32?
    let readGain: ReadInt32?
    let getDeviceCount: @convention(c) () -> UInt32
    let getDeviceName: @convention(c) (UInt32) -> UnsafePointer<CChar>?
    let getUSBStrings: @convention(c) (
        UInt32, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<CChar>?
    ) -> Int32
    let open: @convention(c) (
        UnsafeMutablePointer<UnsafeMutableRawPointer?>?, UInt32
    ) -> Int32
    let close: @convention(c) (UnsafeMutableRawPointer?) -> Int32
    let setCenterFrequency: @convention(c) (UnsafeMutableRawPointer?, UInt32) -> Int32
    let setSampleRate: @convention(c) (UnsafeMutableRawPointer?, UInt32) -> Int32
    let setGainMode: @convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32
    let setGain: @convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32
    let resetBuffer: @convention(c) (UnsafeMutableRawPointer?) -> Int32
    let read: @convention(c) (
        UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, UnsafeMutablePointer<Int32>?
    ) -> Int32
    let cancel: (@convention(c) (UnsafeMutableRawPointer?) -> Int32)?
    let readAsync: ReadAsync?
    let cancelAsync: CancelAsync?
    let setBiasTee: SetBiasTee?

    init(library: DynamicLibrary) throws {
        readFrequency = library.loadIfPresent("rtlsdr_get_center_freq", as: ReadUInt32.self)
        readFrequency64 = library.loadIfPresent("rtlsdr_get_center_freq64", as: ReadUInt64.self)
        writeFrequency64 = library.loadIfPresent("rtlsdr_set_center_freq64", as: WriteFrequency64.self)
        readTuner = library.loadIfPresent("rtlsdr_get_tuner_type", as: ReadUInt32.self)
        readDirect = library.loadIfPresent("rtlsdr_get_direct_sampling", as: ReadInt32.self)
        writeDirect = library.loadIfPresent("rtlsdr_set_direct_sampling", as: WriteDirect.self)
        readClock = library.loadIfPresent("rtlsdr_get_xtal_freq", as: ReadClock.self)
        pllStatus = library.loadIfPresent("rtlsdr_is_tuner_PLL_locked", as: ReadInt32.self)
        readRate = library.loadIfPresent("rtlsdr_get_sample_rate", as: ReadUInt32.self)
        readGain = library.loadIfPresent("rtlsdr_get_tuner_gain", as: ReadInt32.self)
        getDeviceCount = try library.load("rtlsdr_get_device_count", as: (@convention(c) () -> UInt32).self)
        getDeviceName = try library.load("rtlsdr_get_device_name", as: (@convention(c) (UInt32) -> UnsafePointer<CChar>?).self)
        getUSBStrings = try library.load(
            "rtlsdr_get_device_usb_strings",
            as: (@convention(c) (
                UInt32, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<CChar>?
            ) -> Int32).self
        )
        open = try library.load(
            "rtlsdr_open",
            as: (@convention(c) (UnsafeMutablePointer<UnsafeMutableRawPointer?>?, UInt32) -> Int32).self
        )
        close = try library.load("rtlsdr_close", as: (@convention(c) (UnsafeMutableRawPointer?) -> Int32).self)
        setCenterFrequency = try library.load(
            "rtlsdr_set_center_freq", as: (@convention(c) (UnsafeMutableRawPointer?, UInt32) -> Int32).self
        )
        setSampleRate = try library.load(
            "rtlsdr_set_sample_rate", as: (@convention(c) (UnsafeMutableRawPointer?, UInt32) -> Int32).self
        )
        setGainMode = try library.load(
            "rtlsdr_set_tuner_gain_mode", as: (@convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32).self
        )
        let modernGain = library.loadIfPresent(
            "rtlsdr_set_gain", as: (@convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32).self
        )
        if let modernGain {
            setGain = modernGain
        } else {
            setGain = try library.load(
                "rtlsdr_set_tuner_gain", as: (@convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32).self
            )
        }
        resetBuffer = try library.load(
            "rtlsdr_reset_buffer", as: (@convention(c) (UnsafeMutableRawPointer?) -> Int32).self
        )
        read = try library.load(
            "rtlsdr_read_sync",
            as: (@convention(c) (
                UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, UnsafeMutablePointer<Int32>?
            ) -> Int32).self
        )
        cancel = library.loadIfPresent(
            "rtlsdr_cancel_usb", as: (@convention(c) (UnsafeMutableRawPointer?) -> Int32).self
        )
        let version = library.loadIfPresent("rtlsdr_get_version", as: ReadUInt32Version.self)
        readAsync = RTLSDR.requiresSerializedReads(version: version?()) ? nil :
            library.loadIfPresent("rtlsdr_read_async", as: ReadAsync.self)
        cancelAsync = library.loadIfPresent("rtlsdr_cancel_async", as: CancelAsync.self)
        setBiasTee = library.loadIfPresent("rtlsdr_set_bias_tee", as: SetBiasTee.self)
    }

    func usbStrings(index: UInt32) -> (manufacturer: String?, product: String?, serial: String?) {
        var manufacturer = [CChar](repeating: 0, count: 256)
        var product = [CChar](repeating: 0, count: 256)
        var serial = [CChar](repeating: 0, count: 256)
        let usbResult = getUSBStrings(index, &manufacturer, &product, &serial)
        guard usbResult == 0 else { return (nil, nil, nil) }
        func string(_ bytes: [CChar]) -> String? {
            String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        return (string(manufacturer), string(product), string(serial))
    }

    func descriptor(index: UInt32) -> DeviceDescriptor {
        let usb = usbStrings(index: index)
        let serialNumber = usb.serial
        let model = getDeviceName(index).map { String(cString: $0) } ?? "RTL-SDR"
        var inputs: [RFPath] = []
        if writeDirect != nil && readDirect != nil {
            inputs = [RFPath(id: "tuner", name: "Tuner"), RFPath(id: "i", name: "Direct I"), RFPath(id: "q", name: "Direct Q")]
            if readClock != nil {
                inputs += [RFPath(id: "auto-i", name: "Auto I"), RFPath(id: "auto-q", name: "Auto Q")]
            }
        }
        return DeviceDescriptor(
            id: "rtlsdr:\(serialNumber ?? String(index))",
            name: "\(model)\(serialNumber.map { " (\($0))" } ?? "")",
            transport: .rtlSDR,
            serialNumber: serialNumber,
            tuningLimitsHz: 1...(writeFrequency64 == nil || readFrequency64 == nil ? Double(UInt32.max) : Double(1 << (Double.significandBitCount + 1))),
            input: RFPath(id: "driver", name: "RTL-SDR"),
            receiveInputs: inputs,
            sampleRates: [225_001, 900_001, 1_024_000, 2_048_000, 2_400_000, 3_200_000],
            gainRange: 0...49.6
        )
    }

    func descriptors() -> [DeviceDescriptor] {
        (0..<getDeviceCount()).map { descriptor(index: $0) }
    }
}

package typealias RTLSampleCallback = @convention(c) (UnsafeMutablePointer<UInt8>?, UInt32, UnsafeMutableRawPointer?) -> Void

package protocol RTLDeviceIO: Sendable {
    func configure(_ configuration: ReceiverConfiguration) throws
    func resetBuffer() throws
    func readback(manualGain: Bool) -> ReceiverReadback
    var supportsAsyncRead: Bool { get }
    func readAsync(_ callback: RTLSampleCallback, context: UnsafeMutableRawPointer, byteCount: UInt32) -> Int32
    func cancelAsyncRead()
    func read(into buffer: inout [UInt8], requestedCount: Int) throws -> Int
    func cancelRead()
    var biasTeeState: BiasTeeState { get }
    func setBiasTee(enabled: Bool) throws
    func forceBiasTeeOff()
}

private final class RTLHandle: RTLDeviceIO, @unchecked Sendable {
    private let library: DynamicLibrary
    private let api: RTLLibrary
    let device: UnsafeMutableRawPointer
    private let biasTee: RTLBiasTee
    private let initialInput: Int32?
    private var forcedInput = false
    private var lockStatus: Int32?

    fileprivate init(library: DynamicLibrary, api: RTLLibrary, descriptor: DeviceDescriptor) throws {
        let devices = api.descriptors()
        guard let deviceIndex = devices.firstIndex(where: { $0.id == descriptor.id }) else {
            throw SDRError.deviceNotFound
        }
        var opened: UnsafeMutableRawPointer?
        let result = api.open(&opened, UInt32(deviceIndex))
        guard result == 0, let opened else {
            throw SDRError.io("Could not open RTL-SDR (\(result)). Check USB access and device permissions.")
        }
        self.library = library
        self.api = api
        device = opened
        initialInput = api.readDirect?(opened)
        let unsupportedReason: String?
        if api.setBiasTee == nil {
            unsupportedReason = "The installed librtlsdr does not provide rtlsdr_set_bias_tee; bias tee control is unavailable."
        } else {
            let usb = api.usbStrings(index: UInt32(deviceIndex))
            unsupportedReason = RTLBiasTeeModel.unsupportedReason(
                manufacturer: usb.manufacturer,
                product: usb.product
            )
        }
        let write: ((Bool) -> Int32)? = api.setBiasTee.map { function in
            { enabled in function(opened, enabled ? 1 : 0) }
        }
        biasTee = RTLBiasTee(
            write: unsupportedReason == nil ? write : nil,
            unsupportedReason: unsupportedReason,
            close: { _ = api.close(opened) }
        )
    }

    private var adcClockHz: UInt32? {
        var clock: UInt32 = 0
        guard api.readClock?(device, &clock, nil) == 0, clock > 0 else { return nil }
        return clock
    }

    private func tune(_ configuration: ReceiverConfiguration) throws {
        let frequencyResult: Int32
        if let frequency = UInt32(exactly: configuration.hardwareFrequencyHz) {
            frequencyResult = api.setCenterFrequency(device, frequency)
        } else if let frequency = UInt64(exactly: configuration.hardwareFrequencyHz), let write = api.writeFrequency64 {
            frequencyResult = write(device, frequency)
        } else {
            throw SDRError.invalidConfiguration("RTL-SDR cannot encode the requested frequency.")
        }
        guard frequencyResult == 0 else {
            throw SDRError.invalidConfiguration(
                "RTL-SDR rejected center frequency \(configuration.centerFrequency) Hz (\(frequencyResult))."
            )
        }
    }

    func configure(_ configuration: ReceiverConfiguration) throws {
        let requested = try RTLSDR.directSelection(configuration.rfInputID, frequencyHz: configuration.hardwareFrequencyHz,
                                                  clockHz: adcClockHz) ?? (forcedInput ? initialInput : nil)
        if let requested {
            guard let write = api.writeDirect, let read = api.readDirect, (0...2).contains(requested) else {
                throw SDRError.unsupported("This RTL-SDR driver cannot switch RF inputs.")
            }
            try RTLSDR.switchInput(to: requested, read: { read(device) }, write: { write(device, $0) },
                                   tuneTarget: { try tune(configuration) })
        }
        forcedInput = configuration.rfInputID != nil
        let rateResult = api.setSampleRate(device, UInt32(configuration.sampleRate.rounded()))
        guard rateResult == 0 else {
            throw SDRError.invalidConfiguration("RTL-SDR rejected sample rate \(configuration.sampleRate) Hz (\(rateResult)).")
        }
        try tune(configuration)
        lockStatus = nil
        if let direct = api.readDirect?(device), direct > 0 { return }
        if let gainDB = configuration.gainDB {
            let modeResult = api.setGainMode(device, 1)
            guard modeResult == 0 else {
                throw SDRError.io("Could not enable RTL-SDR manual gain mode (\(modeResult)).")
            }
            let gainResult = api.setGain(device, Int32((gainDB * 10).rounded()))
            guard gainResult == 0 else {
                throw SDRError.invalidConfiguration("RTL-SDR rejected gain \(gainDB) dB (\(gainResult)).")
            }
        } else {
            let modeResult = api.setGainMode(device, 0)
            guard modeResult == 0 else {
                throw SDRError.io("Could not enable RTL-SDR automatic gain mode (\(modeResult)).")
            }
        }
        // Read I²C lock status only between USB transfers.
        lockStatus = api.pllStatus?(device)
    }

    var supportsAsyncRead: Bool { api.readAsync != nil && api.cancelAsync != nil }

    func readAsync(_ callback: RTLSampleCallback, context: UnsafeMutableRawPointer, byteCount: UInt32) -> Int32 {
        // Zero requests the library's default number of parallel USB transfers.
        api.readAsync?(device, callback, context, 0, byteCount) ?? -1
    }

    func cancelAsyncRead() {
        _ = api.cancelAsync?(device)
    }

    func read(into buffer: inout [UInt8], requestedCount: Int) throws -> Int {
        var count: Int32 = 0
        let result = buffer.withUnsafeMutableBytes { bytes in
            api.read(device, bytes.baseAddress, Int32(requestedCount), &count)
        }
        guard result == 0 else {
            if result == -1 {
                throw SDRError.disconnected
            }
            if result == -7 {
                throw SDRError.io("RTL-SDR USB read timed out (-7). Reconnect the tuner, refresh devices and start again.")
            }
            throw SDRError.io("RTL-SDR read failed (\(result)).")
        }
        guard count >= 0, Int(count) <= buffer.count else {
            throw SDRError.io("RTL-SDR returned an invalid sample byte count (\(count)).")
        }
        return Int(count)
    }

    func readback(manualGain: Bool) -> ReceiverReadback {
        let frequency = api.readFrequency64?(device) ?? UInt64(api.readFrequency?(device) ?? 0)
        let rate = api.readRate?(device) ?? 0
        let direct = api.readDirect?(device)
        let input = RTLSDR.input(tuner: api.readTuner?(device), direct: direct, clockHz: adcClockHz, pllStatus: lockStatus)
        return ReceiverReadback(frequencyHz: frequency == 0 ? nil : Double(frequency),
                                sampleRateHz: rate == 0 ? nil : Double(rate),
                                gainDB: manualGain && (direct ?? 0) <= 0 ? (api.readGain?(device)).map { Double($0) / 10 } : nil,
                                bandwidthHz: nil, input: input)
    }

    func cancelRead() {
        // shortcut: legacy librtlsdr has no cancel_usb; a bounded sync read returns on the next USB transfer.
        _ = api.cancel?(device)
    }

    func resetBuffer() throws {
        let result = api.resetBuffer(device)
        guard result == 0 else {
            throw SDRError.io("Could not reset the RTL-SDR USB buffer (\(result)).")
        }
    }

    func setBiasTee(enabled: Bool) throws {
        try biasTee.setEnabled(enabled)
    }

    var biasTeeState: BiasTeeState {
        biasTee.currentState
    }

    func forceBiasTeeOff() {
        biasTee.forceOff()
    }

    deinit {
        biasTee.close()
    }
}

package actor RTLDevice: BiasTeeControl {
    public nonisolated let descriptor: DeviceDescriptor
    private let handle: any RTLDeviceIO
    private var configuration: ReceiverConfiguration?
    private let streamState = DeviceStreamState()
    private var transfer: RTLAsyncTransfer?
    private var needsReopen = false
    private struct Update {
        let configuration: ReceiverConfiguration
        let cancelled: OSAllocatedUnfairLock<Bool>
        let completion: CheckedContinuation<Void, Error>
    }
    private var updates: [Update] = []
    private var stopping: Task<Void, Never>?
    private var lifecycle: UInt64 = 0
    private var legacyReading = false
    private var tuningRevision: UInt64 = 0
    public private(set) var lastError: SDRError?

    package init(descriptor: DeviceDescriptor, handle: any RTLDeviceIO) {
        self.descriptor = descriptor
        self.handle = handle
    }

    public func start(configuration: ReceiverConfiguration) async throws {
        try HardwareConfiguration.validate(configuration, for: descriptor)
        guard await tearDown() else { throw CancellationError() }
        guard !needsReopen else { throw SDRError.io("Reopen the RTL-SDR after the failed USB transfer.") }
        try Task.checkCancellation()
        try applyTuning(configuration)
        lastError = nil
        streamState.open()
    }

    public func update(configuration: ReceiverConfiguration) async throws {
        try Task.checkCancellation()
        try HardwareConfiguration.validate(configuration, for: descriptor)
        guard let previous = self.configuration else {
            throw SDRError.invalidConfiguration("Start the receiver before updating it.")
        }
        if updates.isEmpty, !HardwareConfiguration.tuningChanged(from: previous, to: configuration) {
            self.configuration = configuration
            return
        }
        if transfer != nil || legacyReading {
            // Drain all transfers under the old tuning before reprogramming the tuner.
            let cancelled = OSAllocatedUnfairLock(initialState: false)
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { completion in
                    updates.append(Update(configuration: configuration, cancelled: cancelled, completion: completion))
                    transfer?.requestStop()
                }
            } onCancel: {
                cancelled.withLock { $0 = true }
            }
        }
        do {
            try applyTuning(configuration)
        } catch {
            // A failed write may have applied only part of the new tune.
            fail(error)
            throw error
        }
    }

    private func applyTuning(_ next: ReceiverConfiguration) throws {
        try handle.configure(next)
        try handle.resetBuffer()
        configuration = next
        tuningRevision &+= 1
    }

    private func applyPendingUpdates() throws {
        while let update = updates.first {
            if update.cancelled.withLock({ $0 }) {
                updates.removeFirst().completion.resume(throwing: CancellationError())
                continue
            }
            try applyTuning(update.configuration)
            updates.removeFirst().completion.resume()
        }
    }

    public func readback() async -> ReceiverReadback? {
        guard let configuration else { return nil }
        return handle.readback(manualGain: configuration.gainDB != nil)
    }

    public var biasTeeState: BiasTeeState {
        get async { handle.biasTeeState }
    }

    public func setBiasTee(enabled: Bool) async throws {
        guard !enabled || configuration != nil else {
            throw SDRError.invalidConfiguration("Start the RTL-SDR before enabling the bias tee.")
        }
        try handle.setBiasTee(enabled: enabled)
    }

    public func stop() async {
        _ = await tearDown()
    }

    /// Concurrent start/stop requests must join the same USB reader. Only the
    /// most recent request may reopen the device when that reader has returned.
    private func tearDown() async -> Bool {
        lifecycle &+= 1
        let request = lifecycle
        if stopping == nil {
            configuration = nil
            transfer?.requestStop()
            if !handle.supportsAsyncRead { handle.cancelRead() }
            handle.forceBiasTeeOff()
            rejectUpdates(.disconnected)
            stopping = Task { [streamState] in await streamState.stop() }
        }
        await stopping?.value
        guard request == lifecycle else { return false }
        stopping = nil
        return true
    }

    /// Returns the current long-lived stream. Use one iterator for the entire started session.
    public nonisolated func samples() -> AsyncStream<IQBuffer> {
        streamState.beginIfNeeded { [weak self] continuation, generation in
            guard let self else { return }
            if self.handle.supportsAsyncRead {
                await self.streamAsync(continuation)
            } else {
                do { try await self.streamSync(continuation) }
                catch { await self.fail(error) }
            }
            self.streamState.finish(generation)
        } ?? AsyncStream { $0.finish() }
    }

    private func streamAsync(_ continuation: AsyncStream<IQBuffer>.Continuation) async {
        var writer = IndexedIQWriter(continuation)
        defer { transfer = nil }
        while let current = configuration, !Task.isCancelled {
            let reader = RTLAsyncTransfer(handle: handle, configuration: current, writer: writer)
            transfer = reader
            do {
                try await reader.run()
                guard configuration != nil, !reader.consumerEnded else {
                    rejectUpdates(.disconnected)
                    return
                }
                writer = reader.writer
                writer.markRestart()
                try applyPendingUpdates()
            } catch {
                if reader.nativeReadFailed { needsReopen = true }
                fail(error)
                return
            }
        }
    }

    private func beginLegacyRead() -> (ReceiverConfiguration, UInt64)? {
        guard let configuration else { return nil }
        legacyReading = true
        return (configuration, tuningRevision)
    }

    private func finishLegacyRead() -> UInt64? {
        legacyReading = false
        guard configuration != nil else { return nil }
        // The USB FIFO can only be reset between blocking native reads.
        do {
            try applyPendingUpdates()
            return tuningRevision
        } catch {
            fail(error)
            return nil
        }
    }

    private nonisolated func streamSync(_ continuation: AsyncStream<IQBuffer>.Continuation) async throws {
        var writer = IndexedIQWriter(continuation)
        var integrity = RTLStreamGuard()
        var previousTune: UInt64?
        var buffer = [UInt8](repeating: 0, count: RTLAsyncTransfer.byteCount)
        while !Task.isCancelled, let (current, tune) = await beginLegacyRead() {
            let byteCount = try handle.read(into: &buffer, requestedCount: buffer.count)
            let deliveredTune = await finishLegacyRead()
            guard byteCount > 0, tune == deliveredTune else { continue }
            guard byteCount <= buffer.count, byteCount.isMultiple(of: 2) else {
                throw SDRError.io("RTL-SDR returned an invalid sample block (\(byteCount) bytes).")
            }
            if previousTune != tune {
                integrity = RTLStreamGuard()
                writer.markRestart()
                previousTune = tune
            }
            let keepReading = try buffer.withUnsafeBytes {
                try integrity.write(UnsafeRawBufferPointer(rebasing: $0[..<byteCount]), configuration: current, to: &writer)
            }
            if !keepReading { break }
        }
    }

    private func rejectUpdates(_ error: SDRError) {
        for update in updates { update.completion.resume(throwing: error) }
        updates.removeAll()
    }

    private func fail(_ error: Error) {
        legacyReading = false
        guard configuration != nil else { return }
        let failure = error as? SDRError ?? .io("\(error)")
        lastError = failure
        rejectUpdates(failure)
        configuration = nil
        handle.forceBiasTeeOff()
    }
}
