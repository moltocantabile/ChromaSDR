import ChromaSDRCore
import Foundation
import Network

public extension DeviceDescriptor {
    /// Creates an explicitly selected SpyServer source. No discovery or network scanning is performed.
    static func spyServer(
        host: String,
        port: UInt16,
        name: String? = nil,
        frequencyRange: ClosedRange<Double>? = nil,
        sampleRates: [Double] = []
    ) throws -> DeviceDescriptor {
        let endpoint = try SpyServerEndpoint(host: host, port: port)
        let displayName = name.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        return DeviceDescriptor(
            id: endpoint.id,
            name: displayName.isEmpty ? "SpyServer (\(endpoint.host):\(endpoint.port))" : displayName,
            transport: .remote,
            tuningLimitsHz: 1...Double(UInt32.max),
            input: RFPath(id: "spyserver", name: "SpyServer", frequencyRangeHz: frequencyRange),
            sampleRates: sampleRates
        )
    }
}

package struct SpyServerEndpoint: Sendable, Hashable {
    package let host: String
    package let port: UInt16

    package var id: String {
        host.contains(":") ? "spyserver://[\(host)]:\(port)" : "spyserver://\(host):\(port)"
    }

    package init(id: String) throws {
        guard id.hasPrefix("spyserver://") else {
            throw SDRError.invalidConfiguration("SpyServer device id must start with spyserver://.")
        }
        let authority = id.dropFirst("spyserver://".count)
        guard !authority.contains("/"), let colon = authority.lastIndex(of: ":") else {
            throw SDRError.invalidConfiguration("Invalid SpyServer address; use spyserver://host:port.")
        }
        guard let port = UInt16(authority[authority.index(after: colon)...]), port > 0 else {
            throw SDRError.invalidConfiguration("SpyServer port must be an integer from 1 to 65535.")
        }
        var host = String(authority[..<colon])
        if host.hasPrefix("[") {
            guard host.hasSuffix("]") else {
                throw SDRError.invalidConfiguration("Invalid bracketed IPv6 SpyServer address.")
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
            throw SDRError.invalidConfiguration("Invalid SpyServer host. Use a hostname or IP address without a scheme.")
        }
        guard port > 0 else {
            throw SDRError.invalidConfiguration("SpyServer port must be an integer from 1 to 65535.")
        }
        self.host = trimmed
        self.port = port
    }
}

package enum SpyServerCommand: UInt32, Sendable {
    case hello = 0
    case getSetting = 1
    case setSetting = 2
    case ping = 3
}

package enum SpyServerSetting: UInt32, Sendable {
    case streamingMode = 0
    case streamingEnabled = 1
    case gain = 2
    case iqFormat = 100
    case iqFrequency = 101
    case iqDecimation = 102
}

package enum SpyServerCodec {
    package static let protocolVersion: UInt32 = (2 << 24) | (0 << 16) | 1700
    package static let maximumMessageBodySize = 4 * 1024 * 1024

    package static func littleEndian(_ value: UInt32) -> [UInt8] {
        [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8),
         UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 24)]
    }

    package static func littleEndian(_ values: [UInt32]) -> [UInt8] {
        values.flatMap(littleEndian)
    }

    package static func uint32(_ bytes: [UInt8], offset: Int = 0) -> UInt32 {
        bytes.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
        }
    }

    package static func command(_ command: SpyServerCommand, body: [UInt8] = []) -> [UInt8] {
        littleEndian(command.rawValue) + littleEndian(UInt32(body.count)) + body
    }

    package static func hello(appName: String = "ChromaSDR") -> [UInt8] {
        command(.hello, body: littleEndian(protocolVersion) + Array(appName.utf8))
    }

    package static func setting(_ setting: SpyServerSetting, value: UInt32) -> [UInt8] {
        command(.setSetting, body: littleEndian(setting.rawValue) + littleEndian(value))
    }
}

package struct SpyServerMessageHeader: Sendable, Equatable {
    package let protocolID: UInt32
    package let rawMessageType: UInt32
    package let streamType: UInt32
    package let sequenceNumber: UInt32
    package let bodySize: UInt32

    package var messageType: UInt16 { UInt16(truncatingIfNeeded: rawMessageType) }
    package var flags: UInt16 { UInt16(truncatingIfNeeded: rawMessageType >> 16) }

    package init(
        protocolID: UInt32 = 0,
        rawMessageType: UInt32,
        streamType: UInt32 = 0,
        sequenceNumber: UInt32 = 0,
        bodySize: UInt32
    ) {
        self.protocolID = protocolID
        self.rawMessageType = rawMessageType
        self.streamType = streamType
        self.sequenceNumber = sequenceNumber
        self.bodySize = bodySize
    }

    package init(bytes: [UInt8]) throws {
        guard bytes.count == 20 else { throw SDRError.io("Incomplete SpyServer message header.") }
        protocolID = SpyServerCodec.uint32(bytes, offset: 0)
        rawMessageType = SpyServerCodec.uint32(bytes, offset: 4)
        streamType = SpyServerCodec.uint32(bytes, offset: 8)
        sequenceNumber = SpyServerCodec.uint32(bytes, offset: 12)
        bodySize = SpyServerCodec.uint32(bytes, offset: 16)
    }

    package var encoded: [UInt8] {
        SpyServerCodec.littleEndian(protocolID) + SpyServerCodec.littleEndian(rawMessageType)
            + SpyServerCodec.littleEndian(streamType) + SpyServerCodec.littleEndian(sequenceNumber)
            + SpyServerCodec.littleEndian(bodySize)
    }
}

package struct SpyServerMessage: Sendable, Equatable {
    package let header: SpyServerMessageHeader
    package let body: [UInt8]

    package init(header: SpyServerMessageHeader, body: [UInt8] = []) {
        self.header = header
        self.body = body
    }

    package init(messageType: UInt16, streamType: UInt32 = 0, sequenceNumber: UInt32 = 0,
                 flags: UInt16 = 0, body: [UInt8] = []) {
        self.init(header: SpyServerMessageHeader(
            rawMessageType: UInt32(flags) << 16 | UInt32(messageType),
            streamType: streamType,
            sequenceNumber: sequenceNumber,
            bodySize: UInt32(body.count)
        ), body: body)
    }

    package var encoded: [UInt8] { header.encoded + body }
}

package struct SpyServerParser: Sendable {
    package private(set) var bufferedByteCount = 0
    private var bytes = [UInt8]()

    package init() {}

    package mutating func append(_ bytes: [UInt8]) throws -> [SpyServerMessage] {
        self.bytes.append(contentsOf: bytes)
        bufferedByteCount = self.bytes.count
        var messages = [SpyServerMessage]()
        var offset = 0
        while self.bytes.count - offset >= 20 {
            let header = try SpyServerMessageHeader(bytes: Array(self.bytes[offset..<(offset + 20)]))
            guard header.bodySize <= SpyServerCodec.maximumMessageBodySize else {
                throw SDRError.io("SpyServer message body is too large (\(header.bodySize) bytes).")
            }
            let frameSize = 20 + Int(header.bodySize)
            if self.bytes.count - offset < frameSize { break }
            messages.append(SpyServerMessage(
                header: header,
                body: Array(self.bytes[(offset + 20)..<(offset + frameSize)])
            ))
            offset += frameSize
        }
        if offset > 0 {
            self.bytes.removeFirst(offset)
            bufferedByteCount = self.bytes.count
        }
        return messages
    }
}

package struct SpyServerDeviceInfo: Sendable, Equatable {
    package let deviceType: UInt32
    package let deviceSerial: UInt32
    package let maximumSampleRate: UInt32
    package let maximumBandwidth: UInt32
    package let decimationStageCount: UInt32
    package let gainStageCount: UInt32
    package let maximumGainIndex: UInt32
    package let minimumFrequency: UInt32
    package let maximumFrequency: UInt32
    package let resolutionBits: UInt32
    package let minimumIQDecimation: UInt32
    package let forcedIQFormat: UInt32

    package init(bytes: [UInt8]) throws {
        guard bytes.count == 48 else { throw SDRError.io("Malformed SpyServer device info.") }
        let values = stride(from: 0, to: bytes.count, by: 4).map { SpyServerCodec.uint32(bytes, offset: $0) }
        deviceType = values[0]
        deviceSerial = values[1]
        maximumSampleRate = values[2]
        maximumBandwidth = values[3]
        decimationStageCount = values[4]
        gainStageCount = values[5]
        maximumGainIndex = values[6]
        minimumFrequency = values[7]
        maximumFrequency = values[8]
        resolutionBits = values[9]
        minimumIQDecimation = values[10]
        forcedIQFormat = values[11]
        guard maximumSampleRate > 0, decimationStageCount > 0, decimationStageCount <= 31,
              minimumIQDecimation < decimationStageCount, minimumFrequency <= maximumFrequency else {
            throw SDRError.io("SpyServer reported invalid device capabilities.")
        }
    }

    package init(
        deviceType: UInt32 = 3,
        deviceSerial: UInt32 = 1,
        maximumSampleRate: UInt32 = 2_400_000,
        maximumBandwidth: UInt32 = 2_400_000,
        decimationStageCount: UInt32 = 5,
        gainStageCount: UInt32 = 1,
        maximumGainIndex: UInt32 = 0,
        minimumFrequency: UInt32 = 1,
        maximumFrequency: UInt32 = .max,
        resolutionBits: UInt32 = 8,
        minimumIQDecimation: UInt32 = 0,
        forcedIQFormat: UInt32 = 0
    ) {
        self.deviceType = deviceType
        self.deviceSerial = deviceSerial
        self.maximumSampleRate = maximumSampleRate
        self.maximumBandwidth = maximumBandwidth
        self.decimationStageCount = decimationStageCount
        self.gainStageCount = gainStageCount
        self.maximumGainIndex = maximumGainIndex
        self.minimumFrequency = minimumFrequency
        self.maximumFrequency = maximumFrequency
        self.resolutionBits = resolutionBits
        self.minimumIQDecimation = minimumIQDecimation
        self.forcedIQFormat = forcedIQFormat
    }

    package var encoded: [UInt8] {
        SpyServerCodec.littleEndian([
            deviceType, deviceSerial, maximumSampleRate, maximumBandwidth, decimationStageCount,
            gainStageCount, maximumGainIndex, minimumFrequency, maximumFrequency, resolutionBits,
            minimumIQDecimation, forcedIQFormat,
        ])
    }

    package func sampleRate(decimation: UInt32) -> Double? {
        guard decimation < 32 else { return nil }
        return Double(maximumSampleRate >> decimation)
    }
}

package struct SpyServerClientSync: Sendable, Equatable {
    package let canControl: Bool
    package let gain: UInt32
    package let deviceCenterFrequency: UInt32
    package let iqCenterFrequency: UInt32
    package let fftCenterFrequency: UInt32
    package let minimumIQCenterFrequency: UInt32
    package let maximumIQCenterFrequency: UInt32
    package let minimumFFTCenterFrequency: UInt32
    package let maximumFFTCenterFrequency: UInt32

    package init(bytes: [UInt8]) throws {
        guard bytes.count == 36 else {
            throw SDRError.io("Malformed SpyServer client sync (\(bytes.count) bytes).")
        }
        let values = stride(from: 0, to: bytes.count, by: 4).map { SpyServerCodec.uint32(bytes, offset: $0) }
        canControl = values[0] != 0
        gain = values[1]
        deviceCenterFrequency = values[2]
        iqCenterFrequency = values[3]
        fftCenterFrequency = values[4]
        minimumIQCenterFrequency = values[5]
        maximumIQCenterFrequency = values[6]
        minimumFFTCenterFrequency = values[7]
        maximumFFTCenterFrequency = values[8]
        guard minimumIQCenterFrequency <= maximumIQCenterFrequency,
              minimumFFTCenterFrequency <= maximumFFTCenterFrequency else {
            throw SDRError.io("SpyServer reported invalid tuning bounds.")
        }
    }

    package init(
        canControl: Bool = true,
        gain: UInt32 = 0,
        deviceCenterFrequency: UInt32 = 100_000_000,
        iqCenterFrequency: UInt32 = 100_000_000,
        fftCenterFrequency: UInt32 = 100_000_000,
        minimumIQCenterFrequency: UInt32 = 1,
        maximumIQCenterFrequency: UInt32 = .max,
        minimumFFTCenterFrequency: UInt32 = 1,
        maximumFFTCenterFrequency: UInt32 = .max
    ) {
        self.canControl = canControl
        self.gain = gain
        self.deviceCenterFrequency = deviceCenterFrequency
        self.iqCenterFrequency = iqCenterFrequency
        self.fftCenterFrequency = fftCenterFrequency
        self.minimumIQCenterFrequency = minimumIQCenterFrequency
        self.maximumIQCenterFrequency = maximumIQCenterFrequency
        self.minimumFFTCenterFrequency = minimumFFTCenterFrequency
        self.maximumFFTCenterFrequency = maximumFFTCenterFrequency
    }

    package var encoded: [UInt8] {
        SpyServerCodec.littleEndian([
            canControl ? 1 : 0, gain, deviceCenterFrequency, iqCenterFrequency, fftCenterFrequency,
            minimumIQCenterFrequency, maximumIQCenterFrequency, minimumFFTCenterFrequency,
            maximumFFTCenterFrequency,
        ])
    }
}

package enum SpyServerIQFormat: UInt32, Sendable, CaseIterable {
    case unsigned8 = 1
    case signed16 = 2
    case float32 = 4

    package var messageType: UInt16 {
        switch self {
        case .unsigned8: 100
        case .signed16: 101
        case .float32: 103
        }
    }

    package var bytesPerComplexSample: Int {
        switch self {
        case .unsigned8: 2
        case .signed16: 4
        case .float32: 8
        }
    }

    package init?(messageType: UInt16) {
        switch messageType {
        case 100: self = .unsigned8
        case 101: self = .signed16
        case 103: self = .float32
        default: return nil
        }
    }
}

package enum SpyServerConfigurationSelector {
    package static func format(for info: SpyServerDeviceInfo) throws -> SpyServerIQFormat {
        guard info.forcedIQFormat == 0 else {
            guard let format = SpyServerIQFormat(rawValue: info.forcedIQFormat) else {
                throw SDRError.unsupported("SpyServer forces unsupported I/Q format \(info.forcedIQFormat).")
            }
            return format
        }
        return .signed16
    }

    package static func decimation(
        for info: SpyServerDeviceInfo,
        requestedSampleRate: Double
    ) throws -> (stage: UInt32, sampleRate: Double) {
        guard requestedSampleRate.isFinite, requestedSampleRate > 0 else {
            throw SDRError.invalidConfiguration("Sample rate must be positive.")
        }
        let maximumStage = info.decimationStageCount - 1
        var stage = min(info.minimumIQDecimation, maximumStage)
        while stage < maximumStage {
            guard let nextRate = info.sampleRate(decimation: stage + 1), nextRate >= requestedSampleRate else { break }
            stage += 1
        }
        guard let sampleRate = info.sampleRate(decimation: stage), sampleRate >= requestedSampleRate else {
            throw SDRError.invalidConfiguration(
                "SpyServer cannot provide \(requestedSampleRate) Hz at its permitted decimation stages."
            )
        }
        return (stage, sampleRate)
    }
}

package enum SpyServerIQDecoder {
    package static let maximumSamplesPerBuffer = 16_384

    package static func decode(
        _ message: SpyServerMessage,
        format: SpyServerIQFormat,
        centerFrequency: Double,
        sampleRate: Double
    ) throws -> [IQBuffer] {
        guard message.header.messageType == format.messageType else {
            throw SDRError.io("SpyServer I/Q message does not match its selected format.")
        }
        guard message.body.count % format.bytesPerComplexSample == 0 else {
            throw SDRError.io("SpyServer sent an incomplete I/Q sample.")
        }
        let sampleCount = message.body.count / format.bytesPerComplexSample
        let digitalGain = pow(10.0, Double(message.header.flags) / 20.0)
        let digitalGainFloat = Float(digitalGain)
        guard digitalGain.isFinite, digitalGain > 0, digitalGainFloat.isFinite, digitalGainFloat > 0 else {
            throw SDRError.io("SpyServer sent invalid digital gain metadata.")
        }
        var frames = [IQBuffer]()
        var sampleOffset = 0
        while sampleOffset < sampleCount {
            let count = min(maximumSamplesPerBuffer, sampleCount - sampleOffset)
            var samples = [Float]()
            samples.reserveCapacity(count * 2)
            for index in sampleOffset..<(sampleOffset + count) {
                let byteOffset = index * format.bytesPerComplexSample
                switch format {
                case .unsigned8:
                    samples.append((Float(message.body[byteOffset]) - 127.5) / 128 / digitalGainFloat)
                    samples.append((Float(message.body[byteOffset + 1]) - 127.5) / 128 / digitalGainFloat)
                case .signed16:
                    let i = UInt16(message.body[byteOffset]) | UInt16(message.body[byteOffset + 1]) << 8
                    let q = UInt16(message.body[byteOffset + 2]) | UInt16(message.body[byteOffset + 3]) << 8
                    samples.append(Float(Int16(bitPattern: i)) / 32_768 / digitalGainFloat)
                    samples.append(Float(Int16(bitPattern: q)) / 32_768 / digitalGainFloat)
                case .float32:
                    let i = SpyServerCodec.uint32(message.body, offset: byteOffset)
                    let q = SpyServerCodec.uint32(message.body, offset: byteOffset + 4)
                    let real = Float(bitPattern: i)
                    let imaginary = Float(bitPattern: q)
                    guard real.isFinite, imaginary.isFinite else {
                        throw SDRError.io("SpyServer sent a non-finite floating-point I/Q sample.")
                    }
                    samples.append(real / digitalGainFloat)
                    samples.append(imaginary / digitalGainFloat)
                }
            }
            frames.append(IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: centerFrequency))
            sampleOffset += count
        }
        return frames
    }
}

public actor SpyServerDevice: SDRDevice, RemoteTCPClient {
    public nonisolated let descriptor: DeviceDescriptor
    private let endpoint: SpyServerEndpoint
    package var connection: NWConnection?
    private var parser = SpyServerParser()
    private var pendingMessages = [SpyServerMessage]()
    private var deferredMessages = [SpyServerMessage]()
    private var deviceInfo: SpyServerDeviceInfo?
    private var clientSync: SpyServerClientSync?
    private var activeConfiguration: ActiveConfiguration?
    private var streamBarrier: RemoteTCPOperation<Void>?
    private var updateInProgress = false
    private let streamState = DeviceStreamState()
    private let connectionTimeoutNanoseconds: UInt64
    public private(set) var lastError: SDRError?

    private struct ActiveConfiguration: Sendable {
        let centerFrequency: Double
        let hardwareFrequencyHz: Double
        let sampleRate: Double
        let format: SpyServerIQFormat
        let decimation: UInt32
    }

    private init(
        descriptor: DeviceDescriptor,
        endpoint: SpyServerEndpoint,
        connectionTimeoutNanoseconds: UInt64
    ) {
        self.descriptor = descriptor
        self.endpoint = endpoint
        self.connectionTimeoutNanoseconds = connectionTimeoutNanoseconds
    }

    public static func open(_ descriptor: DeviceDescriptor) async throws -> any SDRDevice {
        try await open(descriptor, connectionTimeoutNanoseconds: 10_000_000_000)
    }

    package static func open(
        _ descriptor: DeviceDescriptor,
        connectionTimeoutNanoseconds: UInt64
    ) async throws -> any SDRDevice {
        let endpoint = try SpyServerEndpoint(id: descriptor.id)
        let device = SpyServerDevice(
            descriptor: descriptor,
            endpoint: endpoint,
            connectionTimeoutNanoseconds: connectionTimeoutNanoseconds
        )
        try await device.connect()
        return device
    }

    private func connect() async throws {
        guard connection == nil else { return }
        parser = SpyServerParser()
        pendingMessages.removeAll()
        deferredMessages.removeAll()
        deviceInfo = nil
        clientSync = nil
        let deadline = DispatchTime.now().uptimeNanoseconds + connectionTimeoutNanoseconds
        let connection = try await connectTCP(host: endpoint.host, port: endpoint.port, name: "SpyServer", deadline: deadline)
        do {
            try await sendRaw(SpyServerCodec.hello(), deadline: deadline)
            while deviceInfo == nil || clientSync == nil {
                let message = try await receiveMessage(
                    deadline: deadline,
                    timeoutMessage: "SpyServer handshake timed out."
                )
                try handleControlMessage(message)
            }
        } catch {
            connection.cancel()
            if self.connection === connection { self.connection = nil }
            throw error
        }
    }

    private func receiveMessage(
        deadline: UInt64? = nil,
        timeoutMessage: String = "SpyServer receive timed out."
    ) async throws -> SpyServerMessage {
        if !pendingMessages.isEmpty { return pendingMessages.removeFirst() }
        guard let connection else { throw SDRError.disconnected }
        while true {
            let data = try await operation(connection, deadline: deadline, timeoutMessage: timeoutMessage) { (operation: RemoteTCPOperation<Data>) in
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
            let messages = try parser.append(Array(data))
            if let first = messages.first {
                pendingMessages.append(contentsOf: messages.dropFirst())
                return first
            }
        }
    }

    private func sendRaw(_ bytes: [UInt8], deadline: UInt64? = nil) async throws {
        guard let connection else { throw SDRError.disconnected }
        _ = try await operation(connection, deadline: deadline, timeoutMessage: "SpyServer handshake timed out.") {
            (operation: RemoteTCPOperation<Void>) in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                if let error {
                    operation.finish(.failure(SDRError.io("SpyServer command failed: \(error.localizedDescription)")))
                } else {
                    operation.finish(.success(()))
                }
            })
        }
    }

    private func send(_ command: SpyServerCommand, body: [UInt8] = []) async throws {
        try await sendRaw(SpyServerCodec.command(command, body: body))
    }

    private func send(_ setting: SpyServerSetting, value: UInt32) async throws {
        try await sendRaw(SpyServerCodec.setting(setting, value: value))
    }

    private func handleControlMessage(_ message: SpyServerMessage) throws {
        switch message.header.messageType {
        case 0:
            deviceInfo = try SpyServerDeviceInfo(bytes: message.body)
        case 1:
            clientSync = try SpyServerClientSync(bytes: message.body)
        default:
            break
        }
    }

    private func waitForPong(deadline: UInt64) async throws {
        while true {
            let message = try await receiveMessage(deadline: deadline, timeoutMessage: "SpyServer settings timed out.")
            if message.header.messageType == 2 { return }
            if message.header.streamType == 1 {
                if deferredMessages.count >= 32 { deferredMessages.removeFirst() }
                deferredMessages.append(message)
            } else {
                try handleControlMessage(message)
            }
        }
    }

    private func waitForStreamBarrier(_ barrier: RemoteTCPOperation<Void>) async throws {
        let timeout = Task {
            do {
                try await Task.sleep(nanoseconds: self.connectionTimeoutNanoseconds)
            } catch {
                return
            }
            barrier.finish(.failure(SDRError.io("SpyServer update barrier timed out.")))
        }
        defer { timeout.cancel() }
        try await withTaskCancellationHandler {
            try await barrier.wait()
        } onCancel: {
            barrier.cancel()
        }
    }

    private func completeStreamBarrier(_ error: Error?) {
        guard let barrier = streamBarrier else { return }
        streamBarrier = nil
        if let error {
            barrier.finish(.failure(error))
        } else {
            barrier.finish(.success(()))
        }
    }

    private func activeConfiguration(for configuration: ReceiverConfiguration) throws -> ActiveConfiguration {
        try HardwareConfiguration.validate(configuration, for: descriptor)
        guard configuration.gainDB == nil else {
            throw SDRError.unsupported("SpyServer gain indices cannot be represented as dB; leave gain unset.")
        }
        guard let info = deviceInfo, let sync = clientSync else { throw SDRError.disconnected }
        let selection = try SpyServerConfigurationSelector.decimation(
            for: info,
            requestedSampleRate: configuration.sampleRate
        )
        let format = try SpyServerConfigurationSelector.format(for: info)
        let frequency = configuration.hardwareFrequencyHz.rounded()
        guard let encodedFrequency = UInt32(exactly: frequency) else {
            throw SDRError.invalidConfiguration("SpyServer frequencies must fit in a 32-bit value.")
        }
        if !sync.canControl && !(sync.minimumIQCenterFrequency...sync.maximumIQCenterFrequency).contains(encodedFrequency) {
            throw SDRError.unsupported("This SpyServer session is locked to the shared receiver passband.")
        }
        return ActiveConfiguration(
            centerFrequency: configuration.centerFrequency,
            hardwareFrequencyHz: frequency,
            sampleRate: selection.sampleRate,
            format: format,
            decimation: selection.stage
        )
    }

    private func sendConfiguration(_ active: ActiveConfiguration) async throws {
        try await send(.streamingMode, value: 1)
        try await send(.iqFormat, value: active.format.rawValue)
        try await send(.iqDecimation, value: active.decimation)
        try await send(.iqFrequency, value: UInt32(active.hardwareFrequencyHz.rounded()))
    }

    public func start(configuration: ReceiverConfiguration) async throws {
        if activeConfiguration != nil { await stop() }
        do {
            try await connect()
            let active = try activeConfiguration(for: configuration)
            try await sendConfiguration(active)
            try await send(.ping)
            try await waitForPong(deadline: DispatchTime.now().uptimeNanoseconds + connectionTimeoutNanoseconds)
            activeConfiguration = active
            streamState.open()
            _ = beginProducing()
            try await send(.streamingEnabled, value: 1)
            lastError = nil
        } catch {
            fail(error)
            await streamState.stop()
            throw error
        }
    }

    public func update(configuration: ReceiverConfiguration) async throws {
        guard activeConfiguration != nil else {
            throw SDRError.invalidConfiguration("Start the receiver before updating it.")
        }
        guard !updateInProgress else {
            throw SDRError.invalidConfiguration("Another SpyServer update is already in progress.")
        }
        updateInProgress = true
        defer { updateInProgress = false }
        do {
            let active = try activeConfiguration(for: configuration)
            let barrier = RemoteTCPOperation<Void>()
            streamBarrier = barrier
            try await send(.streamingEnabled, value: 0)
            try await send(.ping)
            try await waitForStreamBarrier(barrier)
            try await sendConfiguration(active)
            activeConfiguration = active
            try await send(.streamingEnabled, value: 1)
            lastError = nil
        } catch {
            streamBarrier?.cancel()
            streamBarrier = nil
            fail(error)
            await streamState.stop()
            throw error
        }
        streamBarrier = nil
    }

    public func readback() async -> ReceiverReadback? {
        guard let active = activeConfiguration, let sync = clientSync, let deviceInfo else { return nil }
        let low = max(sync.minimumIQCenterFrequency, deviceInfo.minimumFrequency)
        let high = min(sync.maximumIQCenterFrequency, deviceInfo.maximumFrequency)
        return ReceiverReadback(
            frequencyHz: Double(sync.iqCenterFrequency),
            sampleRateHz: active.sampleRate,
            gainDB: nil,
            bandwidthHz: active.sampleRate,
            input: RFPath(id: "spyserver", name: "SpyServer",
                          frequencyRangeHz: low <= high ? Double(low)...Double(high) : nil)
        )
    }

    public func stop() async {
        completeStreamBarrier(SDRError.disconnected)
        activeConfiguration = nil
        connection?.cancel()
        connection = nil
        parser = SpyServerParser()
        pendingMessages.removeAll()
        deferredMessages.removeAll()
        await streamState.stop()
    }

    public nonisolated func samples() -> AsyncStream<IQBuffer> {
        beginProducing() ?? AsyncStream { $0.finish() }
    }

    private nonisolated func beginProducing() -> AsyncStream<IQBuffer>? {
        streamState.beginIfNeeded { [weak self] continuation, generation in
            guard let self else { return }
            await self.produceSamples(continuation, generation: generation)
        }
    }

    private func produceSamples(
        _ continuation: AsyncStream<IQBuffer>.Continuation,
        generation: UInt64
    ) async {
        var writer = IndexedIQWriter(continuation)
        var expectedSequence: UInt32?
        do {
            producer: while !Task.isCancelled {
                guard activeConfiguration != nil else { break }
                let message = try await nextMessage()
                if message.header.streamType == 1 {
                    guard let active = activeConfiguration else { break }
                    guard let format = SpyServerIQFormat(messageType: message.header.messageType) else {
                        throw SDRError.unsupported("SpyServer sent unsupported I/Q message type \(message.header.messageType).")
                    }
                    let discontinuity: Bool
                    if let expectedSequence {
                        discontinuity = message.header.sequenceNumber != expectedSequence
                    } else {
                        discontinuity = false
                    }
                    expectedSequence = message.header.sequenceNumber &+ 1
                    let frames = try SpyServerIQDecoder.decode(
                        message,
                        format: format,
                        centerFrequency: active.centerFrequency,
                        sampleRate: active.sampleRate
                    )
                    for (index, frame) in frames.enumerated() {
                        let output = IQBuffer(
                            samples: frame.samples,
                            sampleRate: frame.sampleRate,
                            centerFrequency: frame.centerFrequency,
                            firstSampleIndex: nil,
                            discontinuity: discontinuity && index == 0
                        )
                        if case .terminated = writer.yield(output) { break producer }
                    }
                } else {
                    try await handleStreamControlMessage(message)
                }
            }
        } catch {
            if !Task.isCancelled { fail(error) }
        }
        streamState.finish(generation)
    }

    private func nextMessage() async throws -> SpyServerMessage {
        if !deferredMessages.isEmpty { return deferredMessages.removeFirst() }
        return try await receiveMessage()
    }

    private func handleStreamControlMessage(_ message: SpyServerMessage) async throws {
        switch message.header.messageType {
        case 0:
            deviceInfo = try SpyServerDeviceInfo(bytes: message.body)
        case 1:
            clientSync = try SpyServerClientSync(bytes: message.body)
        case 2:
            completeStreamBarrier(nil)
        default:
            break
        }
    }

    private func fail(_ error: Error) {
        completeStreamBarrier(error)
        lastError = error as? SDRError ?? .io("\(error)")
        activeConfiguration = nil
        connection?.cancel()
        connection = nil
    }
}
