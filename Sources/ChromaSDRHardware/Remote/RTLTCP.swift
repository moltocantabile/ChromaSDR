import ChromaSDRCore
import Foundation
import Network

public extension DeviceDescriptor {
    /// Creates an explicitly selected remote source. No discovery or network scanning is performed.
    static func rtlTCP(
        host: String,
        port: UInt16,
        name: String? = nil,
        frequencyRange: ClosedRange<Double>? = nil,
        sampleRates: [Double] = [225_001, 900_001, 1_024_000, 2_048_000, 2_400_000, 3_200_000],
        gainRange: ClosedRange<Double>? = 0...49.6
    ) throws -> DeviceDescriptor {
        let endpoint = try RTLTCPEndpoint(host: host, port: port)
        let displayName = name.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        return DeviceDescriptor(
            id: endpoint.id,
            name: displayName.isEmpty ? "rtl_tcp (\(endpoint.host):\(endpoint.port))" : displayName,
            transport: .remote,
            tuningLimitsHz: 1...Double(UInt32.max),
            input: RFPath(id: "rtl_tcp", name: "rtl_tcp", frequencyRangeHz: frequencyRange),
            sampleRates: sampleRates,
            gainRange: gainRange
        )
    }
}

package struct RTLTCPEndpoint: Sendable, Hashable {
    package let host: String
    package let port: UInt16
    package var id: String {
        host.contains(":") ? "rtltcp://[\(host)]:\(port)" : "rtltcp://\(host):\(port)"
    }

    package init(id: String) throws {
        guard id.hasPrefix("rtltcp://") else {
            throw SDRError.invalidConfiguration("Remote device id must start with rtltcp://.")
        }
        let authority = id.dropFirst("rtltcp://".count)
        guard !authority.contains("/"), let colon = authority.lastIndex(of: ":") else {
            throw SDRError.invalidConfiguration("Invalid rtltcp device address; use rtltcp://host:port.")
        }
        let portText = String(authority[authority.index(after: colon)...])
        guard let port = UInt16(portText), port > 0 else {
            throw SDRError.invalidConfiguration("Remote port must be an integer from 1 to 65535.")
        }
        var host = String(authority[..<colon])
        if host.hasPrefix("[") {
            guard host.hasSuffix("]") else {
                throw SDRError.invalidConfiguration("Invalid bracketed IPv6 remote address.")
            }
            host = String(host.dropFirst().dropLast())
        }
        try self.init(host: host, port: port)
    }

    package init(host: String, port: UInt16) throws {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !trimmed.contains("/"), !trimmed.contains("@"), !trimmed.contains("?"),
              !trimmed.contains("#"), !trimmed.contains("\\"),
              (trimmed == "localhost" || trimmed.allSatisfy { $0.isLetter || $0.isNumber || ".-_:".contains($0) }) else {
            throw SDRError.invalidConfiguration("Invalid remote host. Use a hostname or IP address without a scheme.")
        }
        guard port > 0 else {
            throw SDRError.invalidConfiguration("Remote port must be an integer from 1 to 65535.")
        }
        self.host = trimmed
        self.port = port
    }
}

package enum RTLTCPCommand: UInt8, Sendable {
    case setFrequency = 0x01
    case setSampleRate = 0x02
    case setGainMode = 0x03
    case setGain = 0x04
    case setAGCMode = 0x08
}

package struct RTLTCPFrameHeader: Sendable, Equatable {
    package let magic: String
    package let tunerType: UInt32
    package let gainCount: UInt32

    package init(magic: String, tunerType: UInt32, gainCount: UInt32) {
        self.magic = magic
        self.tunerType = tunerType
        self.gainCount = gainCount
    }

    package init(bytes: [UInt8]) throws {
        guard bytes.count == 12 else {
            throw SDRError.io("Incomplete rtl_tcp dongle header.")
        }
        guard let magic = String(bytes: bytes.prefix(4), encoding: .ascii), magic == "RTL0" else {
            throw SDRError.unsupported("rtl_tcp protocol mismatch: expected the RTL0 dongle header.")
        }
        self.magic = magic
        tunerType = RTLTCPCodec.uint32(bytes, offset: 4)
        gainCount = RTLTCPCodec.uint32(bytes, offset: 8)
    }

    package var encoded: [UInt8] {
        Array("RTL0".utf8) + RTLTCPCodec.bytes(tunerType) + RTLTCPCodec.bytes(gainCount)
    }
}

package enum RTLTCPCodec {
    package static func bytes(_ value: UInt32) -> [UInt8] {
        [UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
         UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
    }

    package static func uint32(_ bytes: [UInt8], offset: Int = 0) -> UInt32 {
        bytes.withUnsafeBytes {
            UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
        }
    }

    /// Upstream's packed command is 5 bytes: one opcode followed by a big-endian uint32 parameter.
    /// https://github.com/osmocom/rtl-sdr/blob/master/src/rtl_tcp.c
    package static func command(_ command: RTLTCPCommand, parameter: UInt32) -> [UInt8] {
        [command.rawValue] + bytes(parameter)
    }
}

/// Consumes the one 12-byte server dongle header, then unsigned interleaved I/Q payloads.
package struct RTLTCPParser: Sendable {
    package private(set) var dongleHeader: RTLTCPFrameHeader?
    private var headerBytes = [UInt8]()
    private var pendingSampleByte: UInt8?

    package init() {}

    package mutating func append(_ bytes: [UInt8]) throws -> [[UInt8]] {
        headerBytes.append(contentsOf: bytes)
        if dongleHeader == nil {
            if headerBytes.count < 12 { return [] }
            dongleHeader = try RTLTCPFrameHeader(bytes: Array(headerBytes.prefix(12)))
            headerBytes.removeFirst(12)
        }
        // The server sends RTL0 once, immediately after accept; all following bytes are raw I/Q.
        let payload = headerBytes
        headerBytes.removeAll(keepingCapacity: true)
        return try completeSamples(payload)
    }

    private mutating func completeSamples(_ bytes: [UInt8]) throws -> [[UInt8]] {
        var combined = pendingSampleByte.map { [$0] } ?? []
        combined.append(contentsOf: bytes)
        pendingSampleByte = combined.count.isMultiple(of: 2) ? nil : combined.removeLast()
        return combined.isEmpty ? [] : [combined]
    }
}

public actor RTLTCPDevice: SDRDevice, RemoteTCPClient {
    public nonisolated let descriptor: DeviceDescriptor
    private let endpoint: RTLTCPEndpoint
    package var connection: NWConnection?
    private var parser = RTLTCPParser()
    private var bufferedPayloads = [[UInt8]]()
    private var configuration: ReceiverConfiguration?
    private let streamState = DeviceStreamState()
    public private(set) var lastError: SDRError?
    private let connectionTimeoutNanoseconds: UInt64

    private init(descriptor: DeviceDescriptor, endpoint: RTLTCPEndpoint, connectionTimeoutNanoseconds: UInt64) {
        self.descriptor = descriptor
        self.endpoint = endpoint
        self.connectionTimeoutNanoseconds = connectionTimeoutNanoseconds
    }

    public static func open(_ descriptor: DeviceDescriptor) async throws -> any SDRDevice {
        try await open(descriptor, connectionTimeoutNanoseconds: 10_000_000_000)
    }

    package static func open(
        _ descriptor: DeviceDescriptor, connectionTimeoutNanoseconds: UInt64
    ) async throws -> any SDRDevice {
        let endpoint = try RTLTCPEndpoint(id: descriptor.id)
        let device = RTLTCPDevice(descriptor: descriptor, endpoint: endpoint,
                                  connectionTimeoutNanoseconds: connectionTimeoutNanoseconds)
        try await device.connect()
        return device
    }

    private func connect() async throws {
        let deadline = DispatchTime.now().uptimeNanoseconds + connectionTimeoutNanoseconds
        parser = RTLTCPParser()
        bufferedPayloads.removeAll()
        let connection = try await connectTCP(host: endpoint.host, port: endpoint.port, name: "rtl_tcp", deadline: deadline)
        do {
            while parser.dongleHeader == nil {
                let received = try await operation(
                    connection, deadline: deadline, timeoutMessage: "rtl_tcp dongle header timed out."
                ) { (operation: RemoteTCPOperation<Data>) in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                        if isComplete && (data?.isEmpty ?? true) {
                            operation.finish(.failure(SDRError.disconnected))
                        } else if error != nil {
                            operation.finish(.failure(SDRError.disconnected))
                        } else {
                            operation.finish(.success(data ?? Data()))
                        }
                    }
                }
                bufferedPayloads += try parser.append(Array(received))
            }
        } catch {
            connection.cancel()
            if self.connection === connection { self.connection = nil }
            throw error
        }
    }

    private func receive() async throws -> Data {
        guard let connection else { throw SDRError.disconnected }
        return try await operation(connection) { operation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                if isComplete && (data?.isEmpty ?? true) {
                    operation.finish(.failure(SDRError.disconnected))
                } else if error != nil {
                    operation.finish(.failure(SDRError.disconnected))
                } else {
                    operation.finish(.success(data ?? Data()))
                }
            }
        }
    }

    private func send(_ command: RTLTCPCommand, parameter: UInt32) async throws {
        guard let connection else { throw SDRError.disconnected }
        _ = try await operation(connection) { (operation: RemoteTCPOperation<Void>) in
            connection.send(content: RTLTCPCodec.command(command, parameter: parameter), completion: .contentProcessed { error in
                if let error {
                    operation.finish(.failure(SDRError.io("rtl_tcp command failed: \(error.localizedDescription)")))
                } else {
                    operation.finish(.success(()))
                }
            })
        }
    }

    public func start(configuration: ReceiverConfiguration) async throws {
        try HardwareConfiguration.validate(configuration, for: descriptor)
        if self.configuration != nil { await stop() }
        if connection == nil { try await connect() }
        do {
            try await configure(configuration)
        } catch {
            connection?.cancel()
            connection = nil
            throw error
        }
        self.configuration = configuration
        lastError = nil
        streamState.open()
    }

    private func configure(_ configuration: ReceiverConfiguration) async throws {
        try await send(.setSampleRate, parameter: UInt32(configuration.sampleRate.rounded()))
        try await send(.setFrequency, parameter: UInt32(configuration.hardwareFrequencyHz.rounded()))
        if let gainDB = configuration.gainDB {
            try await send(.setGainMode, parameter: 1)
            try await send(.setGain, parameter: UInt32((gainDB * 10).rounded()))
            try await send(.setAGCMode, parameter: 0)
        } else {
            try await send(.setGainMode, parameter: 0)
            try await send(.setAGCMode, parameter: 1)
        }
    }

    public func update(configuration: ReceiverConfiguration) async throws {
        try HardwareConfiguration.validate(configuration, for: descriptor)
        guard self.configuration != nil else {
            throw SDRError.invalidConfiguration("Start the receiver before updating it.")
        }
        do {
            try await configure(configuration)
            self.configuration = configuration
            lastError = nil
        } catch {
            connection?.cancel()
            connection = nil
            self.configuration = nil
            throw error
        }
    }

    /// rtl_tcp has no readback command; these are the last successfully applied settings.
    public func readback() async -> ReceiverReadback? {
        guard let configuration else { return nil }
        return ReceiverReadback(frequencyHz: configuration.hardwareFrequencyHz,
                                sampleRateHz: configuration.sampleRate,
                                gainDB: configuration.gainDB.map { ($0 * 10).rounded() / 10 },
                                bandwidthHz: nil,
                                input: RFPath(id: "rtl_tcp", name: "rtl_tcp · " + RTLSDR.tunerName(parser.dongleHeader?.tunerType),
                                              frequencyRangeHz: descriptor.input.frequencyRangeHz))
    }

    public func stop() async {
        configuration = nil
        connection?.cancel()
        connection = nil
        await streamState.stop()
    }

    /// Returns the current long-lived stream. Use one iterator for the entire started session.
    public nonisolated func samples() -> AsyncStream<IQBuffer> {
        streamState.beginIfNeeded { [weak self] continuation, generation in
            guard let self else { return }
            var writer = IndexedIQWriter(continuation)
            do {
                var payloads = await self.takeBufferedPayloads()
                producer: while !Task.isCancelled {
                    guard let current = await self.currentConfiguration() else { break }
                    if payloads.isEmpty {
                        let data = try await self.receive()
                        payloads = try await self.decode(data)
                    }
                    let receivedPayloads = payloads
                    payloads.removeAll()
                    for payload in receivedPayloads {
                        let frame = IQConversion.unsigned8(
                            payload, centerFrequency: current.centerFrequency, sampleRate: current.sampleRate
                        )
                        if case .terminated = writer.yield(frame) { break producer }
                    }
                }
            } catch {
                if !Task.isCancelled {
                    await self.fail(error)
                }
            }
            self.streamState.finish(generation)
        } ?? AsyncStream { $0.finish() }
    }

    private func currentConfiguration() -> ReceiverConfiguration? { configuration }

    private func takeBufferedPayloads() -> [[UInt8]] {
        let payloads = bufferedPayloads
        bufferedPayloads.removeAll()
        return payloads
    }

    private func decode(_ data: Data) async throws -> [[UInt8]] {
        try parser.append(Array(data))
    }

    private func fail(_ error: Error) {
        lastError = error as? SDRError ?? .io("\(error)")
        configuration = nil
        connection?.cancel()
        connection = nil
    }
}
