import ChromaSDRCore
import Foundation

package enum PlutoSDR {
    package static let libraryPaths = libraryPaths(environment: ProcessInfo.processInfo.environment)

    package static func libraryPaths(environment: [String: String]) -> [String] {
        if let path = environment["LIBIIO_PATH"], path.hasPrefix("/") { return [path] }
        return [
            "/Library/Frameworks/iio.framework/iio",
            "/Library/Frameworks/iio.framework/Versions/1.0.0/iio",
            "/Library/Frameworks/iio.framework/Versions/A/iio",
        ] + DynamicLibrary.installed(["libiio.1.dylib"], environment: environment)
    }

    static func discover() throws -> [DeviceDescriptor] {
        let library = try DynamicLibrary(paths: libraryPaths, name: "libiio")
        let api = try IIOLibrary(library: library)
        return try api.discover()
    }

    static func open(_ descriptor: DeviceDescriptor) async throws -> any SDRDevice {
        let library = try DynamicLibrary(paths: libraryPaths, name: "libiio")
        let api = try IIOLibrary(library: library)
        guard descriptor.id.hasPrefix("pluto:") else { throw SDRError.deviceNotFound }
        let uri = String(descriptor.id.dropFirst("pluto:".count))
        return try PlutoDevice(library: library, api: api, descriptor: descriptor, uri: uri)
    }
}

package final class IIOLibrary {
    let createContext: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> UnsafeMutableRawPointer?
    let setTimeout: @convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32
    let destroyContext: @convention(c) (UnsafeMutableRawPointer?) -> Void
    let findDevice: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> UnsafeMutableRawPointer?
    let findChannel: @convention(c) (
        UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Bool
    ) -> UnsafeMutableRawPointer?
    let findContextAttribute: @convention(c) (
        UnsafeMutableRawPointer?, UnsafePointer<CChar>?
    ) -> UnsafeMutableRawPointer?
    let findChannelAttribute: @convention(c) (
        UnsafeMutableRawPointer?, UnsafePointer<CChar>?
    ) -> UnsafeMutableRawPointer?
    let readAttribute: @convention(c) (
        UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int
    ) -> Int
    let writeAttribute: @convention(c) (
        UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Int
    ) -> Int
    let getChannelCount: @convention(c) (UnsafeMutableRawPointer?) -> UInt32
    let enableChannel: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void
    let getSampleSize: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Int
    let createMask: @convention(c) (UInt32) -> UnsafeMutableRawPointer?
    let destroyMask: @convention(c) (UnsafeMutableRawPointer?) -> Void
    let getBuffer: @convention(c) (UnsafeMutableRawPointer?, UInt32) -> UnsafeMutableRawPointer?
    let openBuffer: @convention(c) (
        UnsafeMutableRawPointer?, UnsafeMutableRawPointer?
    ) -> UnsafeMutableRawPointer?
    let createStream: @convention(c) (
        UnsafeMutableRawPointer?, Int, Int, UnsafeMutableRawPointer?
    ) -> UnsafeMutableRawPointer?
    let getNextBlock: @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    let destroyStream: @convention(c) (UnsafeMutableRawPointer?) -> Void
    let cancelStream: @convention(c) (UnsafeMutableRawPointer?) -> Void
    let blockStart: @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    let blockEnd: @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    let createBlock: @convention(c) (UnsafeMutableRawPointer?, UInt64) -> UnsafeMutableRawPointer?
    let enqueueBlock: @convention(c) (UnsafeMutableRawPointer?, UInt64, Bool) -> Int32
    let dequeueBlock: @convention(c) (UnsafeMutableRawPointer?, Bool) -> Int32
    let destroyBlock: @convention(c) (UnsafeMutableRawPointer?) -> Void
    let bufferCancel: @convention(c) (UnsafeMutableRawPointer?) -> Void
    let bufferStart: @convention(c) (UnsafeMutableRawPointer?) -> Int32
    let bufferStop: @convention(c) (UnsafeMutableRawPointer?) -> Int32
    let closeBuffer: @convention(c) (UnsafeMutableRawPointer?) -> Void
    let bufferIsOutput: @convention(c) (UnsafeMutableRawPointer?) -> Bool
    let channelFormat: @convention(c) (UnsafeMutableRawPointer?) -> UnsafeRawPointer?
    let findDeviceAttribute: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> UnsafeMutableRawPointer?
    let scan: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> UnsafeMutableRawPointer?
    let scanCount: @convention(c) (UnsafeMutableRawPointer?) -> Int
    let scanURI: @convention(c) (UnsafeMutableRawPointer?, Int) -> UnsafePointer<CChar>?
    let scanDescription: @convention(c) (UnsafeMutableRawPointer?, Int) -> UnsafePointer<CChar>?
    let destroyScan: @convention(c) (UnsafeMutableRawPointer?) -> Void
    let stringError: @convention(c) (Int32, UnsafeMutablePointer<CChar>?, Int) -> Void

    package init(library: DynamicLibrary) throws {
        createContext = try library.load(
            "iio_create_context", as: (@convention(c) (
                UnsafeMutableRawPointer?, UnsafePointer<CChar>?
            ) -> UnsafeMutableRawPointer?).self
        )
        setTimeout = try library.load(
            "iio_context_set_timeout", as: (@convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32).self
        )
        destroyContext = try library.load(
            "iio_context_destroy", as: (@convention(c) (UnsafeMutableRawPointer?) -> Void).self
        )
        findDevice = try library.load(
            "iio_context_find_device", as: (@convention(c) (
                UnsafeMutableRawPointer?, UnsafePointer<CChar>?
            ) -> UnsafeMutableRawPointer?).self
        )
        findChannel = try library.load(
            "iio_device_find_channel", as: (@convention(c) (
                UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Bool
            ) -> UnsafeMutableRawPointer?).self
        )
        findContextAttribute = try library.load(
            "iio_context_find_attr", as: (@convention(c) (
                UnsafeMutableRawPointer?, UnsafePointer<CChar>?
            ) -> UnsafeMutableRawPointer?).self
        )
        findChannelAttribute = try library.load(
            "iio_channel_find_attr", as: (@convention(c) (
                UnsafeMutableRawPointer?, UnsafePointer<CChar>?
            ) -> UnsafeMutableRawPointer?).self
        )
        findDeviceAttribute = try library.load(
            "iio_device_find_attr", as: (@convention(c) (
                UnsafeMutableRawPointer?, UnsafePointer<CChar>?
            ) -> UnsafeMutableRawPointer?).self
        )
        readAttribute = try library.load(
            "iio_attr_read_raw", as: (@convention(c) (
                UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int
            ) -> Int).self
        )
        writeAttribute = try library.load(
            "iio_attr_write_raw", as: (@convention(c) (
                UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Int
            ) -> Int).self
        )
        getChannelCount = try library.load(
            "iio_device_get_channels_count", as: (@convention(c) (UnsafeMutableRawPointer?) -> UInt32).self
        )
        enableChannel = try library.load(
            "iio_channel_enable", as: (@convention(c) (
                UnsafeMutableRawPointer?, UnsafeMutableRawPointer?
            ) -> Void).self
        )
        getSampleSize = try library.load(
            "iio_device_get_sample_size", as: (@convention(c) (
                UnsafeMutableRawPointer?, UnsafeMutableRawPointer?
            ) -> Int).self
        )
        createMask = try library.load(
            "iio_create_channels_mask", as: (@convention(c) (UInt32) -> UnsafeMutableRawPointer?).self
        )
        destroyMask = try library.load(
            "iio_channels_mask_destroy", as: (@convention(c) (UnsafeMutableRawPointer?) -> Void).self
        )
        getBuffer = try library.load(
            "iio_device_get_buffer", as: (@convention(c) (
                UnsafeMutableRawPointer?, UInt32
            ) -> UnsafeMutableRawPointer?).self
        )
        openBuffer = try library.load(
            "iio_buffer_open", as: (@convention(c) (
                UnsafeMutableRawPointer?, UnsafeMutableRawPointer?
            ) -> UnsafeMutableRawPointer?).self
        )
        createStream = try library.load(
            "iio_buffer_create_stream", as: (@convention(c) (
                UnsafeMutableRawPointer?, Int, Int, UnsafeMutableRawPointer?
            ) -> UnsafeMutableRawPointer?).self
        )
        getNextBlock = try library.load(
            "iio_stream_get_next_block", as: (@convention(c) (
                UnsafeMutableRawPointer?
            ) -> UnsafeMutableRawPointer?).self
        )
        destroyStream = try library.load(
            "iio_stream_destroy", as: (@convention(c) (UnsafeMutableRawPointer?) -> Void).self
        )
        cancelStream = try library.load(
            "iio_stream_cancel", as: (@convention(c) (UnsafeMutableRawPointer?) -> Void).self
        )
        blockStart = try library.load(
            "iio_block_start", as: (@convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?).self
        )
        blockEnd = try library.load(
            "iio_block_end", as: (@convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?).self
        )
        createBlock = try library.load(
            "iio_buffer_stream_create_block", as: (@convention(c) (
                UnsafeMutableRawPointer?, UInt64
            ) -> UnsafeMutableRawPointer?).self
        )
        enqueueBlock = try library.load(
            "iio_block_enqueue", as: (@convention(c) (
                UnsafeMutableRawPointer?, UInt64, Bool
            ) -> Int32).self
        )
        dequeueBlock = try library.load(
            "iio_block_dequeue", as: (@convention(c) (UnsafeMutableRawPointer?, Bool) -> Int32).self
        )
        destroyBlock = try library.load(
            "iio_block_destroy", as: (@convention(c) (UnsafeMutableRawPointer?) -> Void).self
        )
        bufferCancel = try library.load(
            "iio_buffer_stream_cancel", as: (@convention(c) (UnsafeMutableRawPointer?) -> Void).self
        )
        bufferStart = try library.load(
            "iio_buffer_stream_start", as: (@convention(c) (UnsafeMutableRawPointer?) -> Int32).self
        )
        bufferStop = try library.load(
            "iio_buffer_stream_stop", as: (@convention(c) (UnsafeMutableRawPointer?) -> Int32).self
        )
        closeBuffer = try library.load(
            "iio_buffer_close", as: (@convention(c) (UnsafeMutableRawPointer?) -> Void).self
        )
        bufferIsOutput = try library.load(
            "iio_buffer_is_output", as: (@convention(c) (UnsafeMutableRawPointer?) -> Bool).self
        )
        channelFormat = try library.load(
            "iio_channel_get_data_format", as: (@convention(c) (
                UnsafeMutableRawPointer?
            ) -> UnsafeRawPointer?).self
        )
        scan = try library.load(
            "iio_scan", as: (@convention(c) (
                UnsafeMutableRawPointer?, UnsafePointer<CChar>?
            ) -> UnsafeMutableRawPointer?).self
        )
        scanCount = try library.load(
            "iio_scan_get_results_count", as: (@convention(c) (UnsafeMutableRawPointer?) -> Int).self
        )
        scanURI = try library.load(
            "iio_scan_get_uri", as: (@convention(c) (
                UnsafeMutableRawPointer?, Int
            ) -> UnsafePointer<CChar>?).self
        )
        scanDescription = try library.load(
            "iio_scan_get_description", as: (@convention(c) (
                UnsafeMutableRawPointer?, Int
            ) -> UnsafePointer<CChar>?).self
        )
        destroyScan = try library.load(
            "iio_scan_destroy", as: (@convention(c) (UnsafeMutableRawPointer?) -> Void).self
        )
        stringError = try library.load(
            "iio_strerror", as: (@convention(c) (
                Int32, UnsafeMutablePointer<CChar>?, Int
            ) -> Void).self
        )
    }

    func check(_ pointer: UnsafeMutableRawPointer?, _ operation: String) throws -> UnsafeMutableRawPointer {
        guard let pointer else { throw SDRError.io("\(operation) returned no data.") }
        if let errno = IIOErrorPointer.errno(pointer) {
            var message = [CChar](repeating: 0, count: 256)
            stringError(errno, &message, message.count)
            let text = String(decoding: message.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            throw SDRError.io("\(operation) failed: \(text) (\(errno))")
        }
        return pointer
    }

    func context(uri: String) throws -> UnsafeMutableRawPointer {
        try check(createContext(nil, uri), "Opening libiio context \(uri)")
    }

    // IIO ranges are [minimum step maximum]. Firmware may use scientific notation.
    package static func frequencyRangeHz(_ attribute: String) -> ClosedRange<Double>? {
        let fields = attribute.split { $0.isWhitespace || $0 == "[" || $0 == "]" }
        guard fields.count == 3, let low = Double(fields[0]), let step = Double(fields[1]),
              let high = Double(fields[2]), low.isFinite, step.isFinite, high.isFinite,
              low >= 0, step > 0, high >= low, high <= Double(Int.max).nextDown else { return nil }
        return low...high
    }

    func rfPath(_ context: UnsafeMutableRawPointer, transmit: Bool) -> RFPath {
        let lo = transmit ? "altvoltage1" : "altvoltage0"
        let available = try? readChannelAttribute(context, device: "ad9361-phy", channel: lo,
                                                   output: true, name: "frequency_available")
        let port = (try? readChannelAttribute(context, device: "ad9361-phy", channel: "voltage0",
                                              output: transmit, name: "rf_port_select"))
            ?? (try? readChannelAttribute(context, device: "ad9361-phy", channel: "voltage0",
                                          output: transmit, name: transmit ? "out_voltage0_rf_port_select" : "in_voltage0_rf_port_select"))
        let direction = transmit ? "TX" : "RX"
        return RFPath(id: port ?? lo, name: port.map { "\(direction) \($0)" } ?? direction,
                      frequencyRangeHz: available.flatMap(Self.frequencyRangeHz))
    }

    func descriptor(context: UnsafeMutableRawPointer, uri: String, description: String?) throws -> DeviceDescriptor {
        guard let phyPointer = findDevice(context, "ad9361-phy"),
              let capturePointer = findDevice(context, "cf-ad9361-lpc") else {
            throw SDRError.deviceNotFound
        }
        _ = try check(phyPointer, "Finding Pluto PHY device")
        let capture = try check(capturePointer, "Finding Pluto capture device")
        for channel in ["voltage0", "voltage1"] {
            guard let receiveChannel = findChannel(capture, channel, false) else {
                throw SDRError.unsupported("Pluto is missing receive channel \(channel).")
            }
            _ = try check(receiveChannel, "Finding Pluto receive channel \(channel)")
        }
        let serial = readContextAttribute(context, name: "hw_serial")
        let model = readContextAttribute(context, name: "ad9361-phy,model")
        return DeviceDescriptor(
            id: "pluto:\(uri)",
            name: description ?? model ?? "PlutoSDR",
            transport: .pluto,
            serialNumber: serial,
            tuningLimitsHz: 1...Double(Int.max).nextDown,
            input: rfPath(context, transmit: false),
            output: rfPath(context, transmit: true),
            sampleRates: [2_097_152, 3_072_000, 30_720_000],
            gainRange: -3...73
        )
    }

    func discover() throws -> [DeviceDescriptor] {
        let scanContext = try check(scan(nil, "usb"), "Scanning USB libiio contexts")
        defer { destroyScan(scanContext) }
        var descriptors: [DeviceDescriptor] = []
        for index in 0..<scanCount(scanContext) {
            guard let uriPointer = scanURI(scanContext, index),
                  IIOErrorPointer.errno(uriPointer) == nil else { continue }
            let uri = String(cString: uriPointer)
            let description = scanDescription(scanContext, index).flatMap { pointer -> String? in
                guard IIOErrorPointer.errno(pointer) == nil else { return nil }
                return String(cString: pointer)
            }
            do {
                let lease = try PlutoLease(uri: uri, serial: nil)
                defer { withExtendedLifetime(lease) {} }
                let context = try context(uri: uri)
                defer { destroyContext(context) }
                descriptors.append(try descriptor(context: context, uri: uri, description: description))
            } catch {
                continue
            }
        }
        return descriptors
    }

    func resolveChannel(_ context: UnsafeMutableRawPointer, device: String, id: String, output: Bool) throws
        -> UnsafeMutableRawPointer
    {
        guard let devicePointer = findDevice(context, device) else {
            throw SDRError.unsupported("Pluto is missing the \(device) device.")
        }
        let resolvedDevice = try check(devicePointer, "Finding Pluto \(device) device")
        guard let channel = findChannel(resolvedDevice, id, output) else {
            throw SDRError.unsupported("Pluto is missing \(device)/\(id).")
        }
        return try check(channel, "Finding Pluto \(device)/\(id) channel")
    }

    func writeAttribute(
        _ context: UnsafeMutableRawPointer,
        device: String,
        channel: String,
        output: Bool,
        name: String,
        value: String
    ) throws {
        let channel = try resolveChannel(context, device: device, id: channel, output: output)
        guard let attributePointer = findChannelAttribute(channel, name) else {
            throw SDRError.unsupported("Pluto is missing attribute \(device)/\(channel)/\(name).")
        }
        let attribute = try check(attributePointer, "Finding Pluto attribute \(device)/\(channel)/\(name)")
        let result = writeAttribute(attribute, value)
        guard result >= 0 else {
            throw SDRError.io("Could not set \(device)/\(channel)/\(name) to \(value) (\(result)).")
        }
    }

    func writeAttribute(_ attribute: UnsafeMutableRawPointer, _ value: String) -> Int {
        value.withCString { writeAttribute(attribute, $0, Int(value.utf8.count)) }
    }

    func readAttribute(_ attribute: UnsafeMutableRawPointer) throws -> String {
        var bytes = [UInt8](repeating: 0, count: 256)
        let count = readAttribute(attribute, &bytes, bytes.count)
        guard count > 0, count <= bytes.count else {
            throw SDRError.io("Pluto attribute readback failed (\(count)).")
        }
        return String(decoding: bytes.prefix(count).prefix { $0 != 0 }, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func readChannelAttribute(
        _ context: UnsafeMutableRawPointer, device: String, channel: String,
        output: Bool, name: String
    ) throws -> String {
        let resolved = try resolveChannel(context, device: device, id: channel, output: output)
        guard let pointer = findChannelAttribute(resolved, name) else {
            throw SDRError.unsupported("Pluto is missing attribute \(device)/\(channel)/\(name).")
        }
        return try readAttribute(try check(pointer, "Finding Pluto attribute \(device)/\(channel)/\(name)"))
    }

    func writeDeviceAttribute(
        _ context: UnsafeMutableRawPointer, device: String, name: String, value: String
    ) throws {
        guard let pointer = findDevice(context, device) else {
            throw SDRError.unsupported("Pluto is missing the \(device) device.")
        }
        let resolved = try check(pointer, "Finding Pluto \(device) device")
        guard let attributePointer = findDeviceAttribute(resolved, name) else {
            throw SDRError.unsupported("Pluto is missing attribute \(device)/\(name).")
        }
        let result = writeAttribute(try check(attributePointer, "Finding Pluto attribute \(device)/\(name)"), value)
        guard result >= 0 else { throw SDRError.io("Could not set \(device)/\(name) (\(result)).") }
    }

    func readDeviceAttribute(
        _ context: UnsafeMutableRawPointer, device: String, name: String
    ) throws -> String {
        guard let pointer = findDevice(context, device) else {
            throw SDRError.unsupported("Pluto is missing the \(device) device.")
        }
        let resolved = try check(pointer, "Finding Pluto \(device) device")
        guard let attributePointer = findDeviceAttribute(resolved, name) else {
            throw SDRError.unsupported("Pluto is missing attribute \(device)/\(name).")
        }
        return try readAttribute(try check(attributePointer, "Finding Pluto attribute \(device)/\(name)"))
    }

    func readContextAttribute(_ context: UnsafeMutableRawPointer, name: String) -> String? {
        guard let attribute = try? check(
            findContextAttribute(context, name), "Finding Pluto context attribute \(name)"
        ) else { return nil }
        var bytes = [CChar](repeating: 0, count: 256)
        let count = readAttribute(attribute, &bytes, bytes.count)
        guard count > 0 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

/// A synchronous duplex stop may race the RX producer. Cancel first to wake a
/// blocked read, then wait until its final access to the borrowed block.
package final class PlutoRXStreamAccess: @unchecked Sendable {
    private let state = NSLock()
    private let reader = NSLock()
    private var closed = false

    package init() {}

    package func read<T>(_ body: () throws -> T) throws -> T {
        try state.withLock {
            guard !closed else { throw CancellationError() }
            guard reader.try() else { throw SDRError.io("Concurrent Pluto RX block reads") }
        }
        defer { reader.unlock() }
        return try body()
    }

    package func close(cancel: () -> Void, destroy: () -> Void) {
        state.withLock {
            guard !closed else { return }
            closed = true
            cancel()
            reader.withLock { destroy() }
        }
    }
}

package protocol PlutoRXSource: AnyObject, Sendable {
    func nextFrame() throws -> IQBuffer
}

package protocol PlutoRXHandle: Sendable {
    func configure(_ configuration: ReceiverConfiguration) throws
    func makeStream(_ configuration: ReceiverConfiguration) throws -> any PlutoRXSource
    func readback() -> ReceiverReadback?
    func receiveGainDB() -> Double?
    var isCancelled: Bool { get }
    func cancel()
}

package extension PlutoRXHandle {
    func receiveGainDB() -> Double? { readback()?.gainDB }
}

private final class IIOStream: PlutoRXSource, @unchecked Sendable {
    let pointer: UnsafeMutableRawPointer
    private let api: IIOLibrary
    private let mask: UnsafeMutableRawPointer
    private let access = PlutoRXStreamAccess()
    private let configuration: ReceiverConfiguration
    private let inputFormat: IIOInputFormat

    init(api: IIOLibrary, context: UnsafeMutableRawPointer, device: UnsafeMutableRawPointer,
         configuration: ReceiverConfiguration) throws {
        self.api = api
        self.configuration = configuration
        let channelCount = api.getChannelCount(device)
        let mask = try api.check(api.createMask(channelCount), "Allocating Pluto channel mask")
        self.mask = mask
        do {
            var format: IIOInputFormat?
            for id in ["voltage0", "voltage1"] {
                let channel = try api.resolveChannel(context, device: "cf-ad9361-lpc", id: id, output: false)
                guard let raw = api.channelFormat(channel), IIOErrorPointer.errno(raw) == nil else {
                    throw SDRError.unsupported("Missing IIO format for Pluto RX \(id).")
                }
                let reported = try IIOInputFormat(raw)
                guard format == nil || format == reported else {
                    throw SDRError.unsupported("Pluto RX reported different I and Q sample formats.")
                }
                format = reported
                api.enableChannel(channel, mask)
            }
            guard let format, api.getSampleSize(device, mask) == 4 else {
                throw SDRError.unsupported("Pluto RX must provide two interleaved 16-bit channels.")
            }
            inputFormat = format
            let buffer = try api.check(
                api.getBuffer(device, 0),
                "Opening the Pluto RX buffer; check its firmware"
            )
            pointer = try api.check(
                // One MiB of native RX blocks covers 125 ms at 2.097152 MS/s.
                api.createStream(buffer, 16, PlutoDevice.samplesPerBlock, mask),
                "Creating Pluto RX stream"
            )
        } catch {
            api.destroyMask(mask)
            throw error
        }
    }

    func nextFrame() throws -> IQBuffer {
        try access.read { try copyNextBlock() }
    }

    private func copyNextBlock() throws -> IQBuffer {
        let block = try api.check(api.getNextBlock(pointer), "Reading Pluto RX block")
        let start = try api.check(api.blockStart(block), "Accessing Pluto RX block")
        let end = try api.check(api.blockEnd(block), "Accessing Pluto RX block end")
        let startAddress = UInt(bitPattern: start)
        let endAddress = UInt(bitPattern: end)
        guard endAddress >= startAddress else { throw SDRError.io("Pluto returned an invalid block.") }
        guard let byteCount = Int(exactly: endAddress - startAddress) else {
            throw SDRError.io("Pluto returned an oversized block.")
        }
        let bytes = UnsafeRawBufferPointer(start: start, count: byteCount)
        guard bytes.count > 0, bytes.count % 4 == 0 else {
            throw SDRError.io("Pluto returned an incomplete I/Q block.")
        }
        return IQConversion.normalizeSigned16LittleEndian(
            bytes,
            centerFrequency: configuration.centerFrequency,
            sampleRate: configuration.sampleRate,
            format: inputFormat
        )
    }

    func close() {
        access.close(cancel: { api.cancelStream(pointer) }) {
            api.destroyStream(pointer)
            api.destroyMask(mask)
        }
    }

    deinit { close() }
}

final class PlutoHandle: PlutoRXHandle, @unchecked Sendable {
    private let library: DynamicLibrary
    private let api: IIOLibrary
    private let lease: PlutoLease?
    let context: UnsafeMutableRawPointer
    private let captureDevice: UnsafeMutableRawPointer
    private let lock = NSLock()
    private var activeStream: IIOStream?
    private var cancelled = false
    private var closed = false

    convenience init(library: DynamicLibrary, api: IIOLibrary, uri: String, descriptor: DeviceDescriptor) throws {
        try self.init(library: library, api: api, uri: uri, descriptor: descriptor, lease: nil, existingContext: nil)
    }

    init(library: DynamicLibrary, api: IIOLibrary, uri: String, descriptor: DeviceDescriptor,
         lease: PlutoLease?, existingContext: UnsafeMutableRawPointer?) throws {
        self.library = library
        self.api = api
        self.lease = try lease ?? (existingContext == nil ? PlutoLease(uri: uri, serial: descriptor.serialNumber) : nil)
        context = try existingContext ?? api.context(uri: uri)
        do {
            _ = try api.descriptor(context: context, uri: uri, description: descriptor.name)
            guard let captureDevicePointer = api.findDevice(context, "cf-ad9361-lpc") else {
                throw SDRError.deviceNotFound
            }
            self.captureDevice = try api.check(captureDevicePointer, "Finding Pluto capture device")
        } catch {
            // A borrowed context still belongs to the duplex opener on failure.
            if existingContext == nil { api.destroyContext(context) }
            throw error
        }
    }

    func configure(_ configuration: ReceiverConfiguration) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { throw SDRError.disconnected }
        cancelled = false
        try api.writeAttribute(
            context, device: "ad9361-phy", channel: "voltage0", output: false,
            name: "sampling_frequency", value: String(Int(configuration.sampleRate.rounded()))
        )
        try api.writeAttribute(
            context, device: "ad9361-phy", channel: "voltage0", output: false,
            name: "rf_bandwidth", value: String(Int(configuration.sampleRate.rounded()))
        )
        // The available RX gain range depends on the tuned band.
        try api.writeAttribute(
            context, device: "ad9361-phy", channel: "altvoltage0", output: true,
            name: "frequency", value: String(Int(configuration.hardwareFrequencyHz))
        )
        if let gainDB = configuration.gainDB {
            try api.writeAttribute(
                context, device: "ad9361-phy", channel: "voltage0", output: false,
                name: "gain_control_mode", value: "manual"
            )
            try api.writeAttribute(
                context, device: "ad9361-phy", channel: "voltage0", output: false,
                name: "hardwaregain", value: String(format: "%.2f", gainDB)
            )
        } else {
            try api.writeAttribute(
                context, device: "ad9361-phy", channel: "voltage0", output: false,
                name: "gain_control_mode", value: "slow_attack"
            )
        }
    }

    func receiveGainDB() -> Double? {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, let gain = try? api.readChannelAttribute(context, device: "ad9361-phy", channel: "voltage0",
                                                               output: false, name: "hardwaregain") else { return nil }
        return gain.split(whereSeparator: \.isWhitespace).first.flatMap { Double($0) }
    }

    func readback() -> ReceiverReadback? {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return nil }
        func number(_ name: String, lo: Bool = false) -> Double? {
            guard let channel = try? api.resolveChannel(context, device: "ad9361-phy",
                                                        id: lo ? "altvoltage0" : "voltage0", output: lo),
                  let attribute = try? api.check(
                    api.findChannelAttribute(channel, name), "Finding Pluto attribute \(name)"
                  ) else { return nil }
            var bytes = [UInt8](repeating: 0, count: 128)
            let count = api.readAttribute(attribute, &bytes, bytes.count)
            guard count > 0, count <= bytes.count else { return nil }
            let text = String(decoding: bytes.prefix(count).prefix { $0 != 0 }, as: UTF8.self)
            return text.split(whereSeparator: \.isWhitespace).first.flatMap { Double($0) }
        }
        return ReceiverReadback(frequencyHz: number("frequency", lo: true),
                                sampleRateHz: number("sampling_frequency"), gainDB: number("hardwaregain"),
                                bandwidthHz: number("rf_bandwidth"), input: api.rfPath(context, transmit: false))
    }

    func makeStream(_ configuration: ReceiverConfiguration) throws -> any PlutoRXSource {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, !cancelled else { throw CancellationError() }
        guard activeStream == nil else { throw SDRError.io("Pluto RX stream already open") }
        let stream = try IIOStream(api: api, context: context, device: captureDevice, configuration: configuration)
        activeStream = stream
        return stream
    }

    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() { lock.withLock { cancelLocked() } }

    private func cancelLocked() {
        cancelled = true
        activeStream?.close()
        activeStream = nil
    }

    /// The TX kill path owns context destruction; repeated close/drop is harmless.
    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        cancelLocked()
        api.destroyContext(context)
    }

    deinit { close() }
}

package actor PlutoDevice: SDRDevice {
    package static let samplesPerBlock = 16_384
    // Match RTL's 32 × 32,768 complex samples (8 MiB of Float I/Q) without waiting for prefill.
    package static let queuedBlocks = 1_048_576 / samplesPerBlock

    public nonisolated let descriptor: DeviceDescriptor
    private let handle: any PlutoRXHandle
    private var configuration: ReceiverConfiguration?
    private var source: (any PlutoRXSource)?
    private let streamState = DeviceStreamState()
    private let failureHandler: (@Sendable (any Error) -> Void)?
    public private(set) var lastError: SDRError?

    fileprivate init(library: DynamicLibrary, api: IIOLibrary, descriptor: DeviceDescriptor, uri: String) throws {
        self.descriptor = descriptor
        self.failureHandler = nil
        handle = try PlutoHandle(library: library, api: api, uri: uri, descriptor: descriptor)
    }

    package init(descriptor: DeviceDescriptor, handle: any PlutoRXHandle,
                 failureHandler: (@Sendable (any Error) -> Void)? = nil) {
        self.descriptor = descriptor
        self.handle = handle
        self.failureHandler = failureHandler
    }

    public func start(configuration: ReceiverConfiguration) async throws {
        try HardwareConfiguration.validate(
            configuration, for: descriptor, requireListedSampleRate: true
        )
        await stop()
        try handle.configure(configuration)
        self.configuration = configuration
        lastError = nil
        streamState.open(bufferedFrames: Self.queuedBlocks)
    }

    public func update(configuration: ReceiverConfiguration) async throws {
        try HardwareConfiguration.validate(
            configuration, for: descriptor, requireListedSampleRate: true
        )
        guard let previous = self.configuration else {
            throw SDRError.invalidConfiguration("Start the receiver before updating it.")
        }
        if HardwareConfiguration.tuningChanged(from: previous, to: configuration) {
            // Native blocks already in flight still belong to the former tune.
            // Retire that stream before changing the hardware, keeping the host iterator.
            handle.cancel()
            source = nil
            do {
                try handle.configure(configuration)
            } catch {
                self.configuration = nil
                lastError = error as? SDRError ?? .io("\(error)")
                throw error
            }
        }
        self.configuration = configuration
    }

    package func readback() async -> ReceiverReadback? {
        configuration == nil ? nil : handle.readback()
    }

    func receiveGainDB() -> Double? {
        configuration == nil ? nil : handle.receiveGainDB()
    }

    public func stop() async {
        configuration = nil
        source = nil
        handle.cancel()
        await streamState.stop()
    }

    /// Returns the current long-lived stream. Use one iterator for the entire started session.
    public nonisolated func samples() -> AsyncStream<IQBuffer> {
        streamState.beginIfNeeded { [weak self] continuation, generation in
            guard let self else { return }
            var writer = IndexedIQWriter(continuation)
            var previous: (any PlutoRXSource)?
            while !Task.isCancelled, let receiver = await self.currentSource() {
                do {
                    if receiver !== previous {
                        writer.markRestart()
                        previous = receiver
                    }
                    if case .terminated = writer.yield(try receiver.nextFrame()) { break }
                } catch {
                    if Task.isCancelled { break }
                    if await self.failedWhileCurrent(error, source: receiver) { break }
                }
            }
            self.streamState.finish(generation)
        } ?? AsyncStream { $0.finish() }
    }

    private func currentSource() -> (any PlutoRXSource)? {
        guard let configuration else { return nil }
        if let source { return source }
        do {
            let next = try handle.makeStream(configuration)
            source = next
            return next
        } catch {
            fail(error)
            return nil
        }
    }

    private func failedWhileCurrent(_ error: Error, source: any PlutoRXSource) -> Bool {
        // A blocked read cancelled by update can finish after a new tune is ready.
        guard self.source === source else { return false }
        fail(error)
        return true
    }

    private func fail(_ error: Error) {
        guard configuration != nil, !handle.isCancelled else { return }
        lastError = error as? SDRError ?? .io("\(error)")
        configuration = nil
        failureHandler?(error)
    }
}
