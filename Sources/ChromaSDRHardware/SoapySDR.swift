import ChromaSDRCore
import CSoapyABI
import CryptoKit
import Foundation
import os

package extension DeviceDescriptor {
    var soapySource: SoapySource? {
        guard transport == .soapy, let driverArguments else { return nil }
        return try? SoapySource(arguments: driverArguments, channel: receiveChannel, transmitChannel: transmit?.channel ?? 0)
    }
}

/// A specific driver is required. Never enumerate local or network receivers on startup.
public struct SoapySource: Sendable {
    public let arguments: String
    public let channel: Int
    public let transmitChannel: Int
    public let driver: String
    public let id: String
    private let serial: String?
    private let driverOnly: Bool

    public init(arguments: String, channel: Int = 0, transmitChannel: Int = 0) throws {
        guard channel >= 0, transmitChannel >= 0, !arguments.contains("\0") else {
            throw SDRError.invalidConfiguration("Use a nonnegative SoapySDR channel and valid driver arguments.")
        }
        var fields = [String: String]()
        for item in arguments.split(separator: ",", omittingEmptySubsequences: false) {
            let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard pair.count == 2, !pair[0].isEmpty, !pair[1].isEmpty, fields[pair[0]] == nil else {
                throw SDRError.invalidConfiguration("Enter SoapySDR arguments as driver=name, key=value.")
            }
            fields[pair[0]] = pair[1]
        }
        guard let driver = fields["driver"], driver.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }),
              driver.lowercased() != "remote" || fields["remote"] != nil else {
            throw SDRError.invalidConfiguration("Specify driver=name and, for SoapyRemote, remote=host.")
        }
        self.driver = driver.lowercased()
        self.serial = fields["serial"]
        self.driverOnly = fields.count == 1
        self.arguments = fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
        self.channel = channel
        self.transmitChannel = transmitChannel
        // Keep arbitrary plugin arguments out of device IDs, telemetry and preference keys.
        let digest = SHA256.hash(data: Data(self.arguments.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        id = "soapy:\(self.driver):\(digest):\(channel)" + (transmitChannel == 0 ? "" : ":tx\(transmitChannel)")
    }

    package static func libraryPaths(environment: [String: String]) -> [String] {
        if let path = environment["CHROMASDR_SOAPY_LIBRARY"], path.hasPrefix("/") { return [path] }
        return DynamicLibrary.installed(["libSoapySDR.0.8.dylib", "libSoapySDR.dylib"], environment: environment)
    }

    public func inspect() async throws -> DeviceDescriptor {
        let handle = try SoapyHandle(source: self)
        return try handle.descriptor()
    }

    package func mayUse(_ radio: DeviceDescriptor) -> Bool {
        if let serial, let active = radio.serialNumber, serial != active { return false }
        switch radio.transport {
        case .rtlSDR: return driver == "rtlsdr"
        case .pluto: return driver == "plutosdr" || driver == "pluto"
        case .soapy:
            guard let other = radio.soapySource, driver == other.driver else { return false }
            // A driver-only selector may open any device served by that module.
            if driverOnly || other.driverOnly { return true }
            if let serial, let active = other.serial ?? radio.serialNumber { return serial == active }
            if driver == "rtlsdr" || driver == "plutosdr" || driver == "pluto" { return true }
            return arguments == other.arguments
        case .simulator, .remote: return false
        }
    }

    package static func sampleRates(_ ranges: [(band: ClosedRange<Double>, step: Double)], discrete: [Double], current: Double) -> [Double] {
        let menu = [48_000.0, 96_000, 192_000, 240_000, 250_000, 256_000, 384_000, 480_000, 500_000, 512_000,
                    768_000, 960_000, 1_000_000, 1_024_000, 1_536_000, 2_000_000, 2_048_000, 2_097_152, 2_400_000, 3_072_000,
                    3_200_000, 4_000_000, 5_000_000, 6_000_000, 8_000_000, 10_000_000, 20_000_000, 30_720_000]
        var rates = discrete
        for (band, step) in ranges {
            // Enumerate small stepped clocks exactly, including rates outside the common presets.
            let intervals = (band.upperBound - band.lowerBound) / step
            if step > 0, step.isFinite, (0..<64).contains(intervals) {
                rates += (0...Int(intervals)).map { band.lowerBound + Double($0) * step }
                continue
            }
            let candidates = menu + [current, band.lowerBound, band.upperBound]
            rates += candidates.filter { hz in
                guard band.contains(hz) else { return false }
                guard step > 0, step.isFinite else { return true }
                let steps = (hz - band.lowerBound) / step
                return abs(steps - steps.rounded()) < 1e-6
            }
        }
        let usable = rates.filter { $0.isFinite && (1...Double(UInt32.max)).contains($0) }
        if usable.isEmpty, (1...Double(UInt32.max)).contains(current) { return [current] }
        return Set(usable).sorted()
    }
}

private typealias Pointer = UnsafeMutableRawPointer
private typealias ReadStream = @convention(c) (Pointer, Pointer, UnsafePointer<Pointer?>, Int, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int64>, Int) -> Int32
private typealias GetValue = @convention(c) (Pointer, Int32, Int) -> Double
private typealias SetValue = @convention(c) (Pointer, Int32, Int, Double) -> Int32
private typealias GetRanges = @convention(c) (Pointer, Int32, Int, UnsafeMutablePointer<Int>) -> UnsafeMutablePointer<ChromaSoapyRange>?

// The runtime registers plugins globally. Keep it loaded while the process is using SoapySDR.
private final class SoapyAPI: @unchecked Sendable {
    private static let loaded = OSAllocatedUnfairLock<SoapyAPI?>(initialState: nil)

    static func acquire() throws -> SoapyAPI {
        try loaded.withLock { api in
            if let api { return api }
            let instance = try SoapyAPI()
            api = instance
            return instance
        }
    }
    private let library: DynamicLibrary
    let release: @convention(c) (Pointer?) -> Void
    let unmake: @convention(c) (Pointer) -> Int32
    let lastError: @convention(c) () -> UnsafePointer<CChar>?
    let close: @convention(c) (Pointer, Pointer) -> Int32
    let deactivate: @convention(c) (Pointer, Pointer, Int32, Int64) -> Int32
    let read: ReadStream

    init() throws {
        let paths = SoapySource.libraryPaths(environment: ProcessInfo.processInfo.environment)
        // macOS plugins built with -undefined dynamic_lookup resolve their C++ API in the host.
        let lib = try DynamicLibrary(paths: paths, name: "SoapySDR 0.8", exportSymbols: true)
        let version = try lib.load("SoapySDR_getABIVersion", as: (@convention(c) () -> UnsafePointer<CChar>?).self)
        guard version().map({ String(cString: $0) }) == "0.8" else {
            throw SDRError.unsupported("This receiver requires the SoapySDR 0.8 ABI.")
        }
        library = lib
        release = try lib.load("SoapySDR_free", as: (@convention(c) (Pointer?) -> Void).self)
        unmake = try lib.load("SoapySDRDevice_unmake", as: (@convention(c) (Pointer) -> Int32).self)
        lastError = try lib.load("SoapySDRDevice_lastError", as: (@convention(c) () -> UnsafePointer<CChar>?).self)
        close = try lib.load("SoapySDRDevice_closeStream", as: (@convention(c) (Pointer, Pointer) -> Int32).self)
        deactivate = try lib.load("SoapySDRDevice_deactivateStream", as: (@convention(c) (Pointer, Pointer, Int32, Int64) -> Int32).self)
        read = try lib.load("SoapySDRDevice_readStream", as: ReadStream.self)
    }

    func extra<T>(_ name: String, _ type: T.Type) throws -> T {
        try library.load(name, as: type)
    }

    func symbol<T>(_ name: String, _ type: T.Type) throws -> T {
        try library.load("SoapySDRDevice_" + name, as: type)
    }

    func error(_ operation: String, _ status: Int32? = nil) -> SDRError {
        let detail = lastError().map { String(cString: $0) } ?? ""
        return .io("SoapySDR \(operation) failed" + (status.map { " (\($0))" } ?? "") + (detail.isEmpty ? "." : ": \(detail)"))
    }

    func check(_ result: Int32, _ operation: String) throws {
        guard result == 0 else { throw error(operation, result) }
    }
}

/// One handle belongs to one actor. Probe handles end before the receiver is opened.
package protocol SoapyRXHandle: AnyObject {
    func start(_ config: ReceiverConfiguration, descriptor: DeviceDescriptor) throws
    func readback() throws -> ReceiverReadback
    func read(_ config: ReceiverConfiguration, gap: inout Bool) throws -> IQBuffer?
}

final class SoapyHandle: SoapyRXHandle {
    private static let leased = OSAllocatedUnfairLock(initialState: Set<UInt>())
    private let api: SoapyAPI
    private let radio: Pointer
    private let source: SoapySource
    private var direction: Int32 = 1
    private var channel: Int { direction == 1 ? source.channel : source.transmitChannel }
    private var rxCount = 0
    private var txCount = 0
    private var released = false
    private typealias WriteStream = @convention(c) (Pointer, Pointer, UnsafePointer<UnsafeRawPointer?>, Int, UnsafeMutablePointer<Int32>, Int64, Int) -> Int32
    private var writer: WriteStream?
    private var activeTX = false
    private var minimumTXGain: Double?
    private var txFloats = [Float]()
    private var samples16 = [Int16]()
    private var samples8 = [Int8]()
    private var scale = Float(1)
    private var stream: Pointer?
    private var blockCount = 0
    private var initialAntenna: String?
    private var initialGain: Double?

    init(source: SoapySource, output: Bool = false) throws {
        let api = try SoapyAPI.acquire()
        let make = try api.symbol("makeStrArgs", (@convention(c) (UnsafePointer<CChar>) -> Pointer?).self)
        guard let radio = source.arguments.withCString({ make($0) }) else { throw api.error("open \(source.driver)") }
        // makeStrArgs may share a refcounted device even when the selection strings differ.
        let token = UInt(bitPattern: radio)
        guard Self.leased.withLock({ $0.insert(token).inserted }) else {
            _ = api.unmake(radio)
            throw SDRError.io("This SoapySDR device is already open in another pane.")
        }
        self.api = api
        self.radio = radio
        self.source = source
        let count = try api.symbol("getNumChannels", (@convention(c) (Pointer, Int32) -> Int).self)
        rxCount = count(radio, 1)
        txCount = count(radio, 0)
        guard rxCount > 0 || txCount > 0 else { throw api.error("channel discovery") }
        guard source.channel < max(rxCount, 1), source.transmitChannel < max(txCount, 1) else {
            throw SDRError.invalidConfiguration("SoapySDR reports \(rxCount) RX and \(txCount) TX channels. Channel numbers start at 0.")
        }
        if output {
            guard txCount > 0 else { throw SDRError.unsupported("This SoapySDR device has no TX channels.") }
            direction = 0
        } else if rxCount > 0 {
            initialAntenna = try antenna()
            initialGain = try value("getGain")
        }
    }

    deinit {
        stop()
        _ = releaseRadio()
    }

    private func releaseRadio() -> Int32 {
        guard !released else { return 0 }
        released = true
        let status = api.unmake(radio)
        let token = UInt(bitPattern: radio)
        Self.leased.withLock { _ = $0.remove(token) }
        return status
    }

    private func serialNumber() -> String? {
        guard let info = try? api.symbol("getHardwareInfo", (@convention(c) (Pointer) -> ChromaSoapyKwargs).self),
              let clear = try? api.extra("SoapySDRKwargs_clear", (@convention(c) (UnsafeMutablePointer<ChromaSoapyKwargs>) -> Void).self)
        else { return nil }
        var map = info(radio)
        defer { clear(&map) }
        guard let keys = map.keys, let vals = map.vals else { return nil }
        for index in 0..<map.size {
            if let key = keys[index], ["serial", "serialnumber", "hw_serial"].contains(String(cString: key).lowercased()),
               let val = vals[index], val.pointee != 0 { return String(cString: val) }
        }
        return nil
    }

    private func value(_ name: String) throws -> Double {
        try api.symbol(name, GetValue.self)(radio, direction, channel)
    }

    private func strings(_ name: String = "listAntennas") throws -> [String] {
        typealias Names = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
        let list = try api.symbol(name, (@convention(c) (Pointer, Int32, Int, UnsafeMutablePointer<Int>) -> Names?).self)
        var count = 0
        guard let names = list(radio, direction, channel, &count) else { return [] }
        defer { api.release(names) }
        return (0..<count).compactMap { index in
            guard let name = names[index] else { return nil }
            defer { api.release(name) }
            return String(cString: name)
        }
    }

    private func antenna() throws -> String? {
        let get = try api.symbol("getAntenna", (@convention(c) (Pointer, Int32, Int) -> UnsafeMutablePointer<CChar>?).self)
        guard let name = get(radio, direction, channel) else { return nil }
        defer { api.release(name) }
        let string = String(cString: name)
        return string.isEmpty ? nil : string
    }

    private func ranges(_ name: String) throws -> [(band: ClosedRange<Double>, step: Double)] {
        var count = 0
        guard let values = try api.symbol(name, GetRanges.self)(radio, direction, channel, &count) else { return [] }
        defer { api.release(values) }
        return (0..<count).compactMap {
            let range = values[$0]
            guard range.minimum.isFinite, range.maximum.isFinite, range.maximum >= max(1, range.minimum) else { return nil }
            return (band: max(0, range.minimum)...range.maximum, step: range.step)
        }.sorted { $0.band.lowerBound < $1.band.lowerBound }
    }

    private func currentInput() throws -> RFPath {
        let bands = try ranges("getFrequencyRange").map(\.band)
        let name = try antenna() ?? (direction == 1 ? "RX \(channel)" : "TX \(channel)")
        var span: ClosedRange<Double>?
        if let low = bands.first?.lowerBound, let high = bands.map(\.upperBound).max() { span = low...high }
        var path = RFPath(id: name, name: name, frequencyRangeHz: span)
        if bands.count > 1 { path.bandsHz = bands }
        return path
    }

    private func rates() throws -> [Double] {
        let list = try api.symbol("listSampleRates", (@convention(c) (Pointer, Int32, Int, UnsafeMutablePointer<Int>) -> UnsafeMutablePointer<Double>?).self)
        var count = 0
        var discrete = [Double]()
        if let pointer = list(radio, direction, channel, &count) {
            defer { api.release(pointer) }
            discrete = Array(UnsafeBufferPointer(start: pointer, count: count))
        }
        return try SoapySource.sampleRates(ranges("getSampleRateRange"), discrete: discrete, current: value("getSampleRate"))
    }

    // A CS16 container may hold a right-aligned ADC word. Only the native format
    // carries a driver-reported scale. Let the driver convert other formats to CF32.
    private func streamFormat() throws -> (name: String, scale: Float)? {
        let formats = try strings("getStreamFormats")
        let floats: (String, Float)? = formats.contains("CF32") ? ("CF32", 1) : nil
        if direction == 1, let floats { return floats }
        guard formats.contains("CS16") || formats.contains("CS8") else { return floats }
        let native = try api.symbol("getNativeStreamFormat", (@convention(c) (
            Pointer, Int32, Int, UnsafeMutablePointer<Double>
        ) -> UnsafeMutablePointer<CChar>?).self)
        var fullScale = 0.0
        guard let text = native(radio, direction, channel, &fullScale) else { return floats }
        defer { api.release(text) }
        let format = String(cString: text)
        guard formats.contains(format), format == "CS16" || format == "CS8",
              (1...(format == "CS16" ? 32_768.0 : 128.0)).contains(fullScale) else { return floats }
        if let floats, fullScale != 32_768 { return floats }
        return (format, Float(fullScale))
    }

    private func prepareSamples(format: String, fullScale: Float) {
        scale = fullScale
        samples8 = format == "CS8" ? [Int8](repeating: 0, count: blockCount * 2) : []
        samples16 = format == "CS16" ? [Int16](repeating: 0, count: blockCount * 2) : []
    }

    func descriptor() throws -> DeviceDescriptor {
        let getName = try api.symbol("getHardwareKey", (@convention(c) (Pointer) -> UnsafeMutablePointer<CChar>?).self)
        var name = source.driver
        if let key = getName(radio) {
            defer { api.release(key) }
            if key.pointee != 0 { name = String(cString: key) }
        }
        var output: RFPath?
        var tx: TransmitCapabilities?
        if txCount > 0 {
            direction = 0
            defer { direction = 1 }
            let supported = try rates()
            if let format = try streamFormat(), !supported.isEmpty {
                let gain = try gainSettings()
                // The C API returns NaN bounds on failure. A fixed 0 dB driver reports 0...0.
                if let range = gain.range {
                    output = try currentInput()
                    tx = try TransmitCapabilities(channel: channel, channelCount: txCount, sampleRates: supported,
                                                  antennas: strings(), gainRangeDB: range, gainStepDB: gain.step,
                                                  bandwidthsHz: ranges("getBandwidthRange").map(\.band),
                                                  format: format.name, fullScale: format.scale)
                } else if rxCount == 0 {
                    throw SDRError.unsupported("SoapySDR did not report a valid TX gain range.")
                }
            }
        }
        let rates = try rxCount > 0 && streamFormat() != nil ? rates() : []
        guard !rates.isEmpty || tx != nil else {
            throw SDRError.unsupported("The driver reported no usable sample rates or supported I/Q formats.")
        }
        let input = rxCount > 0 ? try currentInput() : RFPath(id: "none", name: "TX only")
        let choices = rxCount > 0 ? try strings().map { $0 == input.id ? input : RFPath(id: $0, name: $0) } : []
        let gain = rxCount > 0 ? try gainSettings().range : nil
        let modes = [rates.isEmpty ? nil : "RX \(source.channel)", tx.map { "TX \($0.channel)" }].compactMap { $0 }
        // SoapyRTLSDR narrows its frequency argument to a uint32_t before calling librtlsdr.
        let maximum = source.driver == "rtlsdr" ? Double(UInt32.max) : Double(1 << (Double.significandBitCount + 1))
        var descriptor = DeviceDescriptor(
            id: source.id, name: "SoapySDR · \(name) · " + modes.joined(separator: " + "), transport: .soapy,
            serialNumber: serialNumber(), tuningLimitsHz: 1...maximum, input: input, output: output,
            receiveInputs: choices, sampleRates: rates,
            gainRange: gain.flatMap { $0.lowerBound < $0.upperBound ? $0 : nil }
        )
        descriptor.driverArguments = source.arguments
        descriptor.receiveChannel = source.channel
        descriptor.receiveChannelCount = rates.isEmpty ? 0 : rxCount
        descriptor.transmit = tx
        descriptor.supportsAGC = try rxCount > 0 && api.symbol("hasGainMode", (@convention(c) (Pointer, Int32, Int) -> Bool).self)(radio, direction, channel)
        return descriptor
    }

    private func gainSettings() throws -> (range: ClosedRange<Double>?, step: Double) {
        let gain = try api.symbol("getGainRange", (@convention(c) (Pointer, Int32, Int) -> ChromaSoapyRange).self)(radio, direction, channel)
        guard gain.minimum.isFinite, gain.maximum.isFinite, gain.minimum <= gain.maximum else { return (nil, 0) }
        let step = gain.step.isFinite && gain.step > 0 ? gain.step : 0
        return (gain.minimum...gain.maximum, step)
    }

    func start(_ config: ReceiverConfiguration, descriptor: DeviceDescriptor) throws {
        guard rxCount > 0, direction == 1 else { throw SDRError.unsupported("This radio has no RX channels.") }
        stop()
        try api.check(api.symbol("setSampleRate", SetValue.self)(radio, direction, channel, config.sampleRate), "sample rate")
        if let name = config.rfInputID ?? initialAntenna, try antenna() != name {
            let set = try api.symbol("setAntenna", (@convention(c) (Pointer, Int32, Int, UnsafePointer<CChar>) -> Int32).self)
            try api.check(name.withCString { set(radio, direction, channel, $0) }, "antenna")
        }
        let setFrequency = try api.symbol("setFrequency", (@convention(c) (Pointer, Int32, Int, Double, Pointer?) -> Int32).self)
        try api.check(setFrequency(radio, direction, channel, config.hardwareFrequencyHz, nil), "frequency")
        if descriptor.supportsAGC {
            let setAuto = try api.symbol("setGainMode", (@convention(c) (Pointer, Int32, Int, Bool) -> Int32).self)
            try api.check(setAuto(radio, direction, channel, config.gainDB == nil), "gain mode")
        }
        if let gain = config.gainDB ?? (descriptor.supportsAGC ? nil : initialGain), descriptor.gainRange?.contains(gain) == true {
            try api.check(api.symbol("setGain", SetValue.self)(radio, direction, channel, gain), "gain")
        }
        let rate = try value("getSampleRate")
        guard abs(rate - config.sampleRate) <= max(1, config.sampleRate * 0.00001) else {
            throw SDRError.invalidConfiguration("SoapySDR applied \(rate) S/s. Choose a supported sample rate.")
        }
        let setup = try api.symbol("setupStream", (@convention(c) (Pointer, Int32, UnsafePointer<CChar>, UnsafePointer<Int>, Int, Pointer?) -> Pointer?).self)
        var index = channel
        guard let format = try streamFormat() else { throw SDRError.unsupported("The radio has no supported RX format.") }
        guard let stream = setup(radio, direction, format.name, &index, 1, nil) else { throw api.error("RX stream setup") }
        self.stream = stream
        let mtu = try api.symbol("getStreamMTU", (@convention(c) (Pointer, Pointer) -> Int).self)(radio, stream)
        blockCount = mtu > 0 ? min(mtu, 65_536) : 16_384
        prepareSamples(format: format.name, fullScale: format.scale)
        let activate = try api.symbol("activateStream", (@convention(c) (Pointer, Pointer, Int32, Int64, Int) -> Int32).self)
        try api.check(activate(radio, stream, 0, 0, 0), "start")
    }

    func readback() throws -> ReceiverReadback {
        let bandwidth = try value("getBandwidth")
        return try ReceiverReadback(frequencyHz: value("getFrequency"), sampleRateHz: value("getSampleRate"),
                                    gainDB: value("getGain"), bandwidthHz: bandwidth > 0 ? bandwidth : nil, input: currentInput())
    }

    func stop() {
        guard let stream else { return }
        self.stream = nil
        _ = api.deactivate(radio, stream, 0, 0)
        _ = api.close(radio, stream)
    }

    func read(_ config: ReceiverConfiguration, gap: inout Bool) throws -> IQBuffer? {
        guard let stream else { throw SDRError.disconnected }
        var samples = [Float](repeating: 0, count: 2 * blockCount)
        var flags: Int32 = 0
        var timeNs: Int64 = 0
        func receive(_ bytes: UnsafeMutableRawBufferPointer) -> Int32 {
            var pointer = bytes.baseAddress
            return api.read(radio, stream, &pointer, blockCount, &flags, &timeNs, 50_000)
        }
        let count: Int32
        if !samples16.isEmpty { count = samples16.withUnsafeMutableBytes(receive) }
        else if !samples8.isEmpty { count = samples8.withUnsafeMutableBytes(receive) }
        else { count = samples.withUnsafeMutableBytes(receive) }
        if count == -4 { gap = true; return nil }
        if count == -1 || count == 0 { return nil }
        guard count > 0, count <= blockCount else { throw api.error("read", count) }
        samples.removeLast(samples.count - 2 * Int(count))
        if !samples16.isEmpty {
            for i in samples.indices { samples[i] = Float(samples16[i]) / scale }
        } else if !samples8.isEmpty {
            for i in samples.indices { samples[i] = Float(samples8[i]) / scale }
        }
        let frame = IQBuffer(samples: samples, sampleRate: config.sampleRate, centerFrequency: config.centerFrequency, discontinuity: gap)
        gap = flags & (1 << 3) != 0
        return frame
    }
}

package actor SoapyReceiver: SDRDevice {
    package nonisolated let descriptor: DeviceDescriptor
    package private(set) var lastError: SDRError?
    private let state = DeviceStreamState()
    private let makeHandle: @Sendable (SoapySource) throws -> any SoapyRXHandle
    private var handle: (any SoapyRXHandle)?
    private var config: ReceiverConfiguration?
    private var gap = false
    private var lastSample = ContinuousClock.now

    package init(descriptor: DeviceDescriptor, makeHandle: (@Sendable (SoapySource) throws -> any SoapyRXHandle)? = nil) {
        self.descriptor = descriptor
        self.makeHandle = makeHandle ?? { try SoapyHandle(source: $0) }
    }

    package func start(configuration: ReceiverConfiguration) async throws {
        try HardwareConfiguration.validate(configuration, for: descriptor, requireListedSampleRate: true)
        guard handle == nil, let source = descriptor.soapySource else { throw SDRError.deviceNotFound }
        let radio = try makeHandle(source)
        try radio.start(configuration, descriptor: descriptor)
        handle = radio
        config = configuration
        gap = false
        lastError = nil
        lastSample = .now
        state.open()
    }

    package func update(configuration: ReceiverConfiguration) async throws {
        try HardwareConfiguration.validate(configuration, for: descriptor, requireListedSampleRate: true)
        guard let old = config, let handle else { throw SDRError.disconnected }
        if HardwareConfiguration.tuningChanged(from: old, to: configuration) {
            do {
                try handle.start(configuration, descriptor: descriptor)
                gap = true
                lastSample = .now
            } catch {
                fail(error)
                throw error
            }
        }
        config = configuration
    }

    private func fail(_ error: Error) {
        lastError = error as? SDRError ?? .io(error.localizedDescription)
        config = nil
        handle = nil
    }

    package func stop() async {
        config = nil
        handle = nil
        await state.stop()
    }

    package func readback() async -> ReceiverReadback? {
        try? handle?.readback()
    }

    private func next() throws -> IQBuffer? {
        guard let config, let handle else { throw lastError ?? SDRError.disconnected }
        if let frame = try handle.read(config, gap: &gap) {
            lastSample = .now
            return frame
        }
        if lastSample.duration(to: .now) > .seconds(5) { throw SDRError.io("SoapySDR stopped delivering I/Q.") }
        return nil
    }

    package nonisolated func samples() -> AsyncStream<IQBuffer> {
        state.beginIfNeeded { [weak self, state] continuation, generation in
            defer { state.finish(generation) }
            var writer = IndexedIQWriter(continuation)
            while let self, !Task.isCancelled {
                do {
                    if let buffer = try await self.next(), case .terminated = writer.yield(buffer) { break }
                } catch {
                    if !Task.isCancelled { await self.fail(error) }
                    break
                }
            }
        } ?? AsyncStream { $0.finish() }
    }
}

// The TX backend serializes all calls into this handle, including deactivation.
extension SoapyHandle {
    func txReadback(_ descriptor: DeviceDescriptor) throws -> TXReadback {
        guard direction == 0, let tx = descriptor.transmit, source.id == descriptor.id else {
            throw SDRError.deviceNotFound
        }
        let gain = try value("getGain")
        let bandwidth = try value("getBandwidth")
        return try TXReadback(serialNumber: serialNumber() ?? "", uri: source.id, model: descriptor.name,
            firmware: "SoapySDR 0.8", loHz: value("getFrequency"), sampleRateHz: value("getSampleRate"),
            bandwidthHz: bandwidth.isFinite && bandwidth > 0 ? bandwidth : 0,
            attenuationDB: gain, rfPort: antenna() ?? "TX \(channel)", ensmMode: tx.format, ddsRaw: [],
            sampleSize: tx.format == "CF32" ? 8 : tx.format == "CS16" ? 4 : 2, sampleFormat: tx.format, outputBuffer: stream != nil)
    }

    private func set(_ name: String, _ number: Double) throws {
        try api.check(api.symbol(name, SetValue.self)(radio, direction, channel, number), name)
    }

    private func setTXGain(_ number: Double) throws {
        try set("setGain", number)
        let actual = try value("getGain")
        guard actual.isFinite, abs(actual - number) <= 0.01 else {
            throw SDRError.io("SoapySDR reported TX gain \(actual) dB after requesting \(number) dB.")
        }
    }

    func configureTX(_ config: TransmitConfiguration) throws -> TXReadback {
        guard stream == nil, let tx = config.device.transmit, direction == 0 else { throw SDRError.deviceNotFound }
        guard let live = try gainSettings().range, live == tx.gainRangeDB,
              let format = try streamFormat(), format.name == tx.format, format.scale == tx.fullScale else {
            throw SDRError.io("The TX settings changed. Read capabilities again before transmitting.")
        }
        if live.lowerBound < live.upperBound {
            minimumTXGain = live.lowerBound
            try setTXGain(live.lowerBound)
        }
        try set("setSampleRate", config.sampleRate)
        if let name = config.antenna, try antenna() != name {
            let choose = try api.symbol("setAntenna", (@convention(c) (Pointer, Int32, Int, UnsafePointer<CChar>) -> Int32).self)
            try api.check(name.withCString { choose(radio, direction, channel, $0) }, "TX antenna")
        }
        if !tx.bandwidthsHz.isEmpty { try set("setBandwidth", config.bandwidthHz) }
        let tune = try api.symbol("setFrequency", (@convention(c) (Pointer, Int32, Int, Double, Pointer?) -> Int32).self)
        try api.check(tune(radio, direction, channel, config.loHz, nil), "TX frequency")
        let setup = try api.symbol("setupStream", (@convention(c) (Pointer, Int32, UnsafePointer<CChar>, UnsafePointer<Int>, Int, Pointer?) -> Pointer?).self)
        var index = channel
        guard let stream = setup(radio, direction, tx.format, &index, 1, nil) else { throw api.error("TX stream setup") }
        self.stream = stream
        let mtu = try api.symbol("getStreamMTU", (@convention(c) (Pointer, Pointer) -> Int).self)(radio, stream)
        blockCount = mtu > 0 ? min(mtu, 65_536) : 16_384
        writer = try api.symbol("writeStream", WriteStream.self)
        if tx.format == "CF32" { txFloats = [Float](repeating: 0, count: blockCount * 2) }
        else { prepareSamples(format: tx.format, fullScale: tx.fullScale) }
        if minimumTXGain != nil { try setTXGain(config.attenuationDB) }
        return try txReadback(config.device)
    }

    func writeTX(_ samples: [Int16], from offset: Int, final: Bool) throws -> Int {
        guard let stream, let writer, direction == 0 else { throw SDRError.disconnected }
        if !activeTX {
            let activate = try api.symbol("activateStream", (@convention(c) (Pointer, Pointer, Int32, Int64, Int) -> Int32).self)
            // Even a failed activation may have started part of the output path.
            activeTX = true
            try api.check(activate(radio, stream, 0, 0, 0), "TX activation")
        }
        let count = min(blockCount, samples.count / 2 - offset)
        var flags: Int32 = final && (offset + count) * 2 == samples.count ? 1 << 1 : 0 // SOAPY_SDR_END_BURST
        func push(_ bytes: UnsafeRawBufferPointer) -> Int32 {
            var address = bytes.baseAddress
            return writer(radio, stream, &address, count, &flags, 0, 50_000)
        }
        let sent: Int32
        if !txFloats.isEmpty {
            for i in 0..<(count * 2) { txFloats[i] = Float(samples[offset * 2 + i]) / 2048 }
            sent = txFloats.withUnsafeBytes(push)
        } else if !samples16.isEmpty {
            for i in 0..<(count * 2) { samples16[i] = Int16(Float(samples[offset * 2 + i]) * (scale / 2048)) }
            sent = samples16.withUnsafeBytes(push)
        } else {
            for i in 0..<(count * 2) { samples8[i] = Int8(Float(samples[offset * 2 + i]) * (scale / 2048)) }
            sent = samples8.withUnsafeBytes(push)
        }
        if sent == -1 || sent == 0 { return 0 } // SOAPY_SDR_TIMEOUT
        guard sent > 0, sent <= count else { throw api.error("TX write", sent) }
        return Int(sent)
    }

    func closeTX(reason: String) -> TXOffReport {
        var failures = [String]()
        var steps = [DuplexKillSwitchStep]()
        // Some output drivers flush queued I/Q on deactivate. Lower gain before that flush.
        if let minimumTXGain {
            do { try setTXGain(minimumTXGain); steps.append(.applyMaximumAttenuation) }
            catch { failures.append(error.localizedDescription) }
        }
        if let stream {
            self.stream = nil
            if activeTX {
                if api.deactivate(radio, stream, 0, 0) == 0 { steps.append(.cancelAndStopBuffers) }
                else { failures.append(api.error("TX deactivation").localizedDescription) }
            }
            if api.close(radio, stream) == 0 { steps.append(.destroyBlocksAndStream) }
            else { failures.append(api.error("TX stream close").localizedDescription) }
        }
        if releaseRadio() == 0 { steps.append(.destroyContext) }
        else { failures.append(api.error("device release").localizedDescription) }
        return TXOffReport(steps: steps, failures: failures, reason: reason)
    }
}
