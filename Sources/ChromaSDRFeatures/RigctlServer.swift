import ChromaSDRCore
import Foundation
import Network

public struct RigctlReceiverState: Sendable, Equatable {
    public var frequencyHz: Double
    public var frequencyRangeHz: ClosedRange<Double>
    public var mode: DemodulationMode
    public var passbandHz: Int
    public var vfo: String
    public var hasVFOB: Bool
    public var squelchDBFS: Double

    public init(
        frequencyHz: Double,
        frequencyRangeHz: ClosedRange<Double> = 1...1_000_000_000_000,
        mode: DemodulationMode,
        passbandHz: Int,
        vfo: String,
        hasVFOB: Bool = true,
        squelchDBFS: Double
    ) {
        self.frequencyHz = frequencyHz
        self.frequencyRangeHz = frequencyRangeHz
        self.mode = mode
        self.passbandHz = passbandHz
        self.vfo = vfo
        self.hasVFOB = hasVFOB
        self.squelchDBFS = squelchDBFS
    }
}

public enum RigctlCommand: Sendable, Equatable {
    case setFrequencyHz(Double)
    case setMode(DemodulationMode, passbandHz: Int?)
    case setVFO(String)
    case setSquelchDBFS(Double)
}

/// The app adapter owns receiver state and serializes access to its main-actor session.
public protocol RigctlHandling: Sendable {
    func currentState() async throws -> RigctlReceiverState
    func perform(_ command: RigctlCommand) async throws -> RigctlReceiverState
}

public struct RigctlServerSnapshot: Sendable, Equatable {
    public var isRunning: Bool
    public let host: String
    public var port: UInt16
    public var activeConnections: Int
    public var acceptedConnections: Int
    public var rejectedConnections: Int
    public var completedCommands: Int
    public var timedOutConnections: Int
}

public enum RigctlServerError: LocalizedError, Equatable {
    case invalidConfiguration
    case alreadyStarting

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            "The rigctld limits must be positive and finite."
        case .alreadyStarting:
            "The rigctld listener is already starting."
        }
    }
}

package enum RigctlProtocolError: Error, Equatable, Sendable {
    case bufferLimit
    case lineTooLong
    case invalidEncoding
    case unterminatedLine

    package var response: String { "RPRT -1\n" }
}

/// Incremental LF/CRLF framing with bounded incomplete-line storage.
package struct RigctlLineParser: Sendable {
    package static let defaultMaximumLineBytes = 1_024
    package static let maximumReadBytes = 16 * 1_024

    private let maximumLineBytes: Int
    private let maximumReadBytes: Int
    private var buffer = Data()

    package init(maximumLineBytes: Int = defaultMaximumLineBytes, maximumReadBytes: Int = maximumReadBytes) {
        self.maximumLineBytes = maximumLineBytes
        self.maximumReadBytes = maximumReadBytes
    }

    package var bufferedByteCount: Int { buffer.count }

    package mutating func append(_ data: Data, endOfStream: Bool = false) throws -> [String] {
        guard data.count <= maximumReadBytes,
              buffer.count + data.count <= maximumLineBytes + maximumReadBytes else {
            throw RigctlProtocolError.bufferLimit
        }
        guard !data.isEmpty else {
            if endOfStream && !buffer.isEmpty { throw RigctlProtocolError.unterminatedLine }
            return []
        }
        buffer.append(data)
        let parts = buffer.split(separator: 0x0A, omittingEmptySubsequences: false)
        buffer = parts.last.map { Data($0) } ?? Data()
        var lines: [String] = []
        for part in parts.dropLast() {
            let lineData = part.last == 0x0D ? part.dropLast() : part[...]
            guard lineData.count <= maximumLineBytes else { throw RigctlProtocolError.lineTooLong }
            let line = try Self.decode(lineData)
            if !line.isEmpty { lines.append(line) }
        }
        guard buffer.count <= maximumLineBytes else { throw RigctlProtocolError.lineTooLong }
        if endOfStream && !buffer.isEmpty { throw RigctlProtocolError.unterminatedLine }
        return lines
    }

    private static func decode(_ data: Data.SubSequence) throws -> String {
        guard data.allSatisfy({ $0 == 0x09 || ($0 >= 0x20 && $0 != 0x7F) }),
              let line = String(data: Data(data), encoding: .utf8) else {
            throw RigctlProtocolError.invalidEncoding
        }
        return line.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
    }
}

/// Parses the supported rigctld command subset and maps it to receiver operations.
package struct RigctlRouter: Sendable {
    package init() {}

    package func handle(_ line: String, handler: any RigctlHandling) async -> String? {
        let extended = line.hasPrefix("+")
        let tokens = line.dropFirst(extended ? 1 : 0).split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard let first = tokens.first else { return "RPRT -1\n" }
        let name = first.hasPrefix("\\")
            ? first.dropFirst().lowercased()
            : Self.shortCommands[String(first)] ?? first.lowercased()
        let arguments = Array(tokens.dropFirst())
        if name == "quit" || name == "q" { return nil }
        // Hamlib handles this handshake outside its usual extended response framing.
        if name == "chk_vfo", arguments.isEmpty { return extended ? "ChkVFO: 0\n" : "0\n" }

        let header = extended ? name + ":" + arguments.map { " " + $0 }.joined() + "\n" : ""
        do {
            if Self.isTransmit(name, arguments) { throw RigctlRouteError.unavailable }
            let body = try await reply(name, arguments: arguments, extended: extended, handler: handler)
            // Extra status lines on default getters become the next command's reply.
            // Hamlib's lock-mode probe is an exception and always reads a trailing status.
            let needsStatus = extended || name.hasPrefix("set_") || name == "get_lock_mode"
            return header + body + (needsStatus ? Self.success : "")
        } catch let error as RigctlRouteError {
            return header + "RPRT \(error.rawValue)\n"
        } catch {
            return header + "RPRT -6\n"
        }
    }

    private func reply(
        _ name: String, arguments: [Substring], extended: Bool, handler: any RigctlHandling
    ) async throws -> String {
        func field(_ label: String, _ value: String) -> String {
            (extended ? label + ": " : "") + value + "\n"
        }
        if arguments == ["?"] {
            switch name {
            case "set_mode": return "AM CW USB LSB FM WFM SAM DSB IQ\n"
            case "set_level": return "SQL\n"
            default: break
            }
        }
        switch name {
        case "get_freq":
            let state = try await handler.currentState()
            _ = try Self.arguments(arguments, matchingVFO: state.vfo, maximum: 0)
            try Self.validate(state)
            return field("Frequency", Self.number(state.frequencyHz))
        case "set_freq":
            let state = try await handler.currentState()
            let values = try Self.arguments(arguments, matchingVFO: state.vfo, maximum: 1)
            guard values.count == 1, let frequencyHz = Double(String(values[0])),
                  frequencyHz.isFinite, frequencyHz > 0, state.frequencyRangeHz.contains(frequencyHz) else {
                throw RigctlRouteError.invalidParameter
            }
            _ = try await handler.perform(.setFrequencyHz(frequencyHz))
            return ""
        case "get_mode":
            let state = try await handler.currentState()
            _ = try Self.arguments(arguments, matchingVFO: state.vfo, maximum: 0)
            try Self.validate(state)
            return field("Mode", Self.modeToken(state.mode)) + field("Passband", String(state.passbandHz))
        case "set_mode":
            let state = try await handler.currentState()
            try Self.validate(state)
            let values = try Self.arguments(arguments, matchingVFO: state.vfo, maximum: 2)
            guard (1...2).contains(values.count),
                  let mode = Self.mode(values[0]) else {
                throw RigctlRouteError.invalidParameter
            }
            if values.count == 2 {
                guard let parsed = Int(values[1]), parsed >= -1, parsed <= Int(Int32.max) else {
                    throw RigctlRouteError.invalidParameter
                }
                if parsed > 0, parsed != state.passbandHz {
                    throw RigctlRouteError.unavailable
                }
            }
            _ = try await handler.perform(.setMode(mode, passbandHz: nil))
            return ""
        case "get_vfo":
            let state = try await handler.currentState()
            guard arguments.isEmpty else { throw RigctlRouteError.invalidParameter }
            try Self.validate(state)
            return field("VFO", state.vfo.uppercased())
        case "set_vfo":
            guard arguments.count == 1 else { throw RigctlRouteError.invalidParameter }
            let vfo = String(arguments[0]).uppercased()
            let state = try await handler.currentState()
            if vfo == "?" { return state.hasVFOB ? "VFOA VFOB\n" : "VFOA\n" }
            if vfo == "VFOB", !state.hasVFOB { throw RigctlRouteError.vfoNotTargetable }
            guard ["VFOA", "VFOB", "CURRVFO", "VFO", "RX"].contains(vfo) else {
                throw RigctlRouteError.invalidParameter
            }
            _ = try await handler.perform(.setVFO(vfo))
            return ""
        case "get_level":
            let state = try await handler.currentState()
            let values = try Self.arguments(arguments, matchingVFO: state.vfo, maximum: 1)
            guard values.count == 1 else { throw RigctlRouteError.invalidParameter }
            let level = String(values[0]).uppercased()
            if level == "?" { return "SQL\n\n" }
            guard level == "SQL" else { throw RigctlRouteError.unavailable }
            try Self.validate(state)
            let normalized = (state.squelchDBFS + 110) / 110
            return String(format: "%.6g\n", locale: Locale(identifier: "en_US_POSIX"), normalized)
        case "set_level":
            let state = try await handler.currentState()
            let values = try Self.arguments(arguments, matchingVFO: state.vfo, maximum: 2)
            guard values.count == 2, String(values[0]).uppercased() == "SQL",
                  let normalized = Double(String(values[1])), normalized.isFinite,
                  (0...1).contains(normalized) else {
                throw RigctlRouteError.invalidParameter
            }
            _ = try await handler.perform(.setSquelchDBFS(-110 + 110 * normalized))
            return ""
        case "get_info":
            guard arguments.isEmpty else { throw RigctlRouteError.invalidParameter }
            return field("Info", "ChromaSDR software receiver (receive-only)")
        case "get_lock_mode":
            guard arguments.isEmpty else { throw RigctlRouteError.invalidParameter }
            return field("Locked", "0")
        case "get_powerstat":
            guard arguments.isEmpty else { throw RigctlRouteError.invalidParameter }
            return field("Power Status", "1")
        case "dump_state":
            guard arguments.isEmpty else { throw RigctlRouteError.invalidParameter }
            let state = try await handler.currentState()
            try Self.validate(state)
            return Self.dumpState(state)
        default:
            throw RigctlRouteError.invalidParameter
        }
    }

    fileprivate static let success = "RPRT 0\n"

    private static let shortCommands: [String: String] = [
        "f": "get_freq", "F": "set_freq", "m": "get_mode", "M": "set_mode",
        "v": "get_vfo", "V": "set_vfo", "l": "get_level", "L": "set_level",
        "_": "get_info", "q": "quit",
        "T": "set_ptt", "t": "get_ptt", "S": "set_split_vfo", "s": "get_split_vfo",
        "I": "set_split_freq", "i": "get_split_freq", "X": "set_split_mode",
        "x": "get_split_mode", "b": "send_morse",
    ]

    private static func isTransmit(_ name: String, _ arguments: [Substring]) -> Bool {
        if ["set_ptt", "get_ptt", "set_split_vfo", "get_split_vfo", "set_split_freq",
            "get_split_freq", "set_split_freq_mode", "get_split_freq_mode", "set_split_mode",
            "get_split_mode", "set_rptr_shift", "get_rptr_shift", "set_rptr_offs", "get_rptr_offs",
            "set_ctcss_tone", "get_ctcss_tone", "set_dcs_code", "get_dcs_code", "set_ctcss_sql",
            "get_ctcss_sql", "set_dcs_sql", "get_dcs_sql", "send_morse", "stop_morse", "send_dtmf",
            "send_cmd", "send_cmd_rx", "send_raw", "send_voice_mem", "stop_voice_mem", "set_gpio",
            "get_gpio", "power2mw", "mw2power", "transmit", "tx", "ptt"].contains(name) {
            return true
        }
        let upper = arguments.map { String($0).uppercased() }
        if name == "set_vfo", upper.contains("TX") { return true }
        if name == "set_level" || name == "get_level" {
            return upper.contains(where: {
                ["RFPOWER", "RFPOWER_METER", "RFPOWER_METER_WATTS", "SWR", "ALC", "MICGAIN",
                 "COMP", "VOXGAIN", "VOXDELAY", "ANTIVOX", "ID_METER"].contains($0)
            })
        }
        if name == "set_func" || name == "get_func" {
            return upper.contains(where: {
                ["TONE", "TSQL", "VOX", "COMP", "SEND_MORSE", "SEND_VOICE_MEM", "TBURST", "MON"].contains($0)
            })
        }
        return false
    }

    private static func arguments(
        _ values: [Substring],
        matchingVFO vfo: String,
        maximum: Int
    ) throws -> [Substring] {
        var result = values
        if let first = result.first {
            let candidate = String(first).uppercased()
            if ["VFOA", "VFOB", "CURRVFO", "VFO", "RX"].contains(candidate) {
                guard candidate == vfo.uppercased() || ["CURRVFO", "VFO", "RX"].contains(candidate) else {
                    throw RigctlRouteError.vfoNotTargetable
                }
                result.removeFirst()
            }
        }
        guard result.count <= maximum else { throw RigctlRouteError.invalidParameter }
        return result
    }

    private static func validate(_ state: RigctlReceiverState) throws {
        guard state.frequencyHz.isFinite, state.frequencyHz > 0, state.frequencyRangeHz.contains(state.frequencyHz),
              state.frequencyRangeHz.lowerBound.isFinite, state.frequencyRangeHz.upperBound.isFinite,
              state.passbandHz > 0, state.squelchDBFS.isFinite,
              (-110...0).contains(state.squelchDBFS),
              state.vfo.uppercased() == "VFOA" || (state.hasVFOB && state.vfo.uppercased() == "VFOB") else {
            throw RigctlRouteError.invalidParameter
        }
    }

    private static func number(_ value: Double) -> String {
        String(format: "%.0f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private static func mode(_ token: Substring) -> DemodulationMode? {
        switch token.uppercased() {
        case "FM", "NFM": .fm
        case "WFM": .wfm
        case "AM": .am
        case "SAM": .sam
        case "DSB": .dsb
        case "USB": .usb
        case "LSB": .lsb
        case "CW": .cw
        case "RAW", "IQ": .raw
        default: nil
        }
    }

    private static func modeToken(_ mode: DemodulationMode) -> String {
        switch mode {
        case .fm: "FM"
        case .wfm: "WFM"
        case .am: "AM"
        case .sam: "SAM"
        case .dsb: "DSB"
        case .usb: "USB"
        case .lsb: "LSB"
        case .cw: "CW"
        case .raw: "IQ"
        }
    }

    private static func dumpState(_ state: RigctlReceiverState) -> String {
        // Hamlib protocol v1. RX modes AM/CW/USB/LSB/FM/WFM/SAM/DSB/IQ, A/B slices,
        // one fixed filter width, no TX ranges or PTT, and SQL as the only level.
        let modes = "0x200009006f"
        let vfos = state.hasVFOB ? "0x3" : "0x1"
        let low = max(1, state.frequencyRangeHz.lowerBound)
        let high = state.frequencyRangeHz.upperBound
        return [
            "1", "2", "0",
            "\(low) \(high) \(modes) -1 -1 \(vfos) 0x1",
            "0 0 0 0 0 0 0", "0 0 0 0 0 0 0",
            "\(modes) 1", "0 0",
            "\(modes) \(state.passbandHz)", "0 0",
            "0", "0", "0", "0", "", "",
            "0x0", "0x0", "0x20", "0x20", "0x0", "0x0",
            "vfo_ops=0x0", "ptt_type=0x0", "targetable_vfo=0x0",
            "has_set_vfo=1", "has_get_vfo=1", "has_set_freq=1", "has_get_freq=1",
            "has_set_conf=0", "has_get_conf=0", "has_power2mW=0", "has_mW2power=0",
            "has_get_ant=0", "has_set_ant=0", "done", "",
        ].joined(separator: "\n")
    }

    private enum RigctlRouteError: Int, Error {
        case invalidParameter = -1
        case unavailable = -11
        case vfoNotTargetable = -12
    }
}

/// Loopback-only, receive-only rigctld-compatible server. Construction does not start a listener.
public final class RigctlServer: @unchecked Sendable {
    public static let loopbackHost = "127.0.0.1"
    public static let defaultPort: UInt16 = 4_532

    private struct ConnectionState {
        let connection: NWConnection
        let generation: UInt64
        var parser: RigctlLineParser
        var timeout: DispatchWorkItem?
        var timeoutToken: UInt64 = 0
        var isClosing = false
        var isProcessing = false
        var commandTask: Task<Void, Never>?
    }

    private let handler: any RigctlHandling
    private let requestedPort: UInt16
    private let maximumConnections: Int
    private let maximumLineBytes: Int
    private var scheduleTimeout: @Sendable (DispatchWorkItem) -> Void
    private let queue = DispatchQueue(label: "ChromaSDR.RigctlServer", qos: .utility)
    private let lock = NSLock()

    // All lifecycle and connection state is confined to queue.
    private var generation: UInt64 = 0
    private var nextTimeoutToken: UInt64 = 0
    private var listener: NWListener?
    private var connections: [UUID: ConnectionState] = [:]
    private var running = false
    private var boundPort: UInt16 = 0
    private var startContinuation: CheckedContinuation<UInt16, Error>?
    private var snapshotValue = RigctlServerSnapshot(
        isRunning: false,
        host: RigctlServer.loopbackHost,
        port: 0,
        activeConnections: 0,
        acceptedConnections: 0,
        rejectedConnections: 0,
        completedCommands: 0,
        timedOutConnections: 0
    )

    public init(
        handler: any RigctlHandling,
        port: UInt16 = RigctlServer.defaultPort,
        maximumConnections: Int = 8,
        maximumLineBytes: Int = 1_024,
        idleTimeoutSeconds: TimeInterval = 30
    ) throws {
        guard maximumConnections > 0,
              maximumLineBytes > 0,
              maximumLineBytes <= RigctlLineParser.maximumReadBytes,
              idleTimeoutSeconds.isFinite,
              idleTimeoutSeconds > 0 else {
            throw RigctlServerError.invalidConfiguration
        }
        self.handler = handler
        self.requestedPort = port
        self.maximumConnections = maximumConnections
        self.maximumLineBytes = maximumLineBytes
        self.scheduleTimeout = { [queue] timeout in
            queue.asyncAfter(deadline: .now() + idleTimeoutSeconds, execute: timeout)
        }
    }

    package convenience init(handler: any RigctlHandling, port: UInt16,
                             scheduleTimeout: @escaping @Sendable (DispatchWorkItem) -> Void) throws {
        try self.init(handler: handler, port: port)
        self.scheduleTimeout = scheduleTimeout
    }

    deinit {
        let listener = listener
        let activeConnections = connections.values.map(\.connection)
        queue.async {
            listener?.cancel()
            for connection in activeConnections { connection.cancel() }
        }
    }

    public var snapshot: RigctlServerSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshotValue
    }

    public func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if self.running {
                    continuation.resume(returning: self.boundPort)
                    return
                }
                guard self.startContinuation == nil else {
                    continuation.resume(throwing: RigctlServerError.alreadyStarting)
                    return
                }
                self.startContinuation = continuation
                self.startListener(generation: self.nextGeneration())
            }
        }
    }

    public func stop() {
        queue.sync { stopOnQueue() }
    }

    private func nextGeneration() -> UInt64 {
        generation &+= 1
        return generation
    }

    private func startListener(generation: UInt64) {
        guard let port = NWEndpoint.Port(rawValue: requestedPort) else {
            failStart(RigctlServerError.invalidConfiguration)
            return
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        let listener: NWListener
        do {
            // requiredLocalEndpoint already includes the port. Passing it twice rejects fixed ports.
            listener = try NWListener(using: parameters)
        } catch {
            failStart(error)
            return
        }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection, generation: generation)
        }
        listener.stateUpdateHandler = { [weak self] state in
            self?.handleListenerState(state, generation: generation)
        }
        listener.start(queue: queue)
    }

    private func handleListenerState(_ state: NWListener.State, generation: UInt64) {
        guard generation == self.generation else { return }
        switch state {
        case .ready:
            guard let port = listener?.port else {
                failStart(RigctlServerError.invalidConfiguration)
                return
            }
            running = true
            boundPort = port.rawValue
            updateSnapshot { $0.isRunning = true; $0.port = port.rawValue }
            let continuation = startContinuation
            startContinuation = nil
            continuation?.resume(returning: port.rawValue)
        case .failed(let error):
            failStart(error)
        case .cancelled:
            failStart(CancellationError())
        case .setup, .waiting:
            break
        @unknown default:
            break
        }
    }

    private func failStart(_ error: Error) {
        generation &+= 1
        running = false
        boundPort = 0
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        cancelConnections()
        updateSnapshot {
            $0.isRunning = false
            $0.port = 0
            $0.activeConnections = 0
        }
        let continuation = startContinuation
        startContinuation = nil
        continuation?.resume(throwing: error)
    }

    private func stopOnQueue() {
        generation &+= 1
        running = false
        boundPort = 0
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        cancelConnections()
        updateSnapshot {
            $0.isRunning = false
            $0.port = 0
            $0.activeConnections = 0
        }
        let continuation = startContinuation
        startContinuation = nil
        continuation?.resume(throwing: CancellationError())
    }

    private func cancelConnections() {
        for state in connections.values {
            state.timeout?.cancel()
            state.commandTask?.cancel()
            state.connection.cancel()
        }
        connections.removeAll()
    }

    private func accept(_ connection: NWConnection, generation: UInt64) {
        guard generation == self.generation, running else {
            connection.cancel()
            return
        }
        guard connections.count < maximumConnections else {
            updateSnapshot { $0.rejectedConnections += 1 }
            connection.cancel()
            return
        }
        let id = UUID()
        connections[id] = ConnectionState(
            connection: connection,
            generation: generation,
            parser: RigctlLineParser(
                maximumLineBytes: maximumLineBytes,
                maximumReadBytes: RigctlLineParser.maximumReadBytes
            ),
            timeout: nil
        )
        updateSnapshot {
            $0.acceptedConnections += 1
            $0.activeConnections = self.connections.count
        }
        connection.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state {
                self?.queue.async { [weak self] in self?.closeConnection(id: id) }
            } else if case .failed = state {
                self?.queue.async { [weak self] in self?.closeConnection(id: id) }
            }
        }
        connection.start(queue: queue)
        resetIdleTimeout(id: id, generation: generation)
        scheduleReceive(id: id, generation: generation)
    }

    private func scheduleReceive(id: UUID, generation: UInt64) {
        guard let state = connections[id], state.generation == generation,
              !state.isProcessing, !state.isClosing else { return }
        state.connection.receive(minimumIncompleteLength: 1, maximumLength: RigctlLineParser.maximumReadBytes) {
            [weak self] data, _, isComplete, error in
            self?.queue.async { [weak self] in
                self?.handleReceive(id: id, generation: generation, data: data, isComplete: isComplete, error: error)
            }
        }
    }

    private func handleReceive(
        id: UUID,
        generation: UInt64,
        data: Data?,
        isComplete: Bool,
        error: Error?
    ) {
        guard generation == self.generation, connections[id]?.isClosing == false else { return }
        if error != nil {
            closeConnection(id: id)
            return
        }
        if let data, !data.isEmpty { resetIdleTimeout(id: id, generation: generation) }
        guard var state = connections[id] else { return }
        do {
            if let data, !data.isEmpty {
                let lines = try state.parser.append(data, endOfStream: isComplete)
                connections[id] = state
                if !lines.isEmpty {
                    state.isProcessing = true
                    connections[id] = state
                    process(lines, id: id, generation: generation, isComplete: isComplete)
                } else if isComplete {
                    closeConnection(id: id)
                } else {
                    scheduleReceive(id: id, generation: generation)
                }
            } else if isComplete {
                closeConnection(id: id)
            } else {
                scheduleReceive(id: id, generation: generation)
            }
        } catch let error as RigctlProtocolError {
            sendAndClose(error.response, id: id, generation: generation)
        } catch {
            closeConnection(id: id)
        }
    }

    private func process(_ lines: [String], id: UUID, generation: UInt64, isComplete: Bool) {
        let router = RigctlRouter()
        let task = Task { [weak self, handler] in
            for line in lines {
                guard await self?.isActive(id: id, generation: generation) == true else { return }
                guard let response = await router.handle(line, handler: handler) else {
                    self?.queue.async { [weak self] in
                        self?.sendAndClose(RigctlRouter.success, id: id, generation: generation)
                    }
                    return
                }
                guard await self?.send(response, id: id, generation: generation) == true else { return }
            }
            self?.queue.async { [weak self] in
                guard let self, self.generation == generation, var state = self.connections[id] else { return }
                state.isProcessing = false
                state.commandTask = nil
                self.connections[id] = state
                if isComplete {
                    self.closeConnection(id: id)
                } else {
                    self.resetIdleTimeout(id: id, generation: generation)
                    self.scheduleReceive(id: id, generation: generation)
                }
            }
        }
        connections[id]?.commandTask = task
    }

    private func isActive(id: UUID, generation: UInt64) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.generation == generation
                    && self.connections[id]?.isClosing == false)
            }
        }
    }

    private func send(_ response: String, id: UUID, generation: UInt64) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                guard self.generation == generation, let state = self.connections[id], !state.isClosing else {
                    continuation.resume(returning: false)
                    return
                }
                self.sendOnQueue(response, id: id, generation: generation, connection: state.connection) {
                    continuation.resume(returning: true)
                }
            }
        }
    }

    private func sendAndClose(_ response: String, id: UUID, generation: UInt64) {
        guard generation == self.generation, var state = connections[id], !state.isClosing else { return }
        state.isClosing = true
        connections[id] = state
        state.timeout?.cancel()
        state.commandTask?.cancel()
        sendOnQueue(response, id: id, generation: generation, connection: state.connection) { [weak self] in
            self?.closeConnection(id: id)
        }
        let hardClose = DispatchWorkItem { [weak self] in
            self?.queue.async { [weak self] in self?.closeConnection(id: id) }
        }
        queue.asyncAfter(deadline: .now() + 1, execute: hardClose)
    }

    private func sendOnQueue(
        _ response: String,
        id: UUID,
        generation: UInt64,
        connection: NWConnection,
        completion: @escaping @Sendable () -> Void
    ) {
        connection.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] error in
            self?.queue.async { [weak self] in
                guard let self, self.generation == generation, self.connections[id] != nil else {
                    completion()
                    return
                }
                if error == nil {
                    self.updateSnapshot { $0.completedCommands += 1 }
                    self.resetIdleTimeout(id: id, generation: generation)
                }
                completion()
            }
        })
    }

    private func resetIdleTimeout(id: UUID, generation: UInt64) {
        guard generation == self.generation, var state = connections[id], !state.isClosing else { return }
        state.timeout?.cancel()
        nextTimeoutToken &+= 1
        let token = nextTimeoutToken
        let timeout = DispatchWorkItem { [weak self] in
            self?.queue.async { [weak self] in
                self?.connectionTimedOut(id: id, generation: generation, timeoutToken: token)
            }
        }
        state.timeoutToken = token
        state.timeout = timeout
        connections[id] = state
        scheduleTimeout(timeout)
    }

    private func connectionTimedOut(id: UUID, generation: UInt64, timeoutToken: UInt64) {
        guard generation == self.generation, let state = connections[id],
              state.timeoutToken == timeoutToken, !state.isClosing else { return }
        updateSnapshot { $0.timedOutConnections += 1 }
        sendAndClose("RPRT -5\n", id: id, generation: generation)
    }

    private func closeConnection(id: UUID) {
        guard let state = connections.removeValue(forKey: id) else { return }
        state.timeout?.cancel()
        state.commandTask?.cancel()
        state.connection.stateUpdateHandler = nil
        state.connection.cancel()
        updateSnapshot { $0.activeConnections = self.connections.count }
    }

    private func updateSnapshot(_ update: (inout RigctlServerSnapshot) -> Void) {
        lock.lock()
        update(&snapshotValue)
        lock.unlock()
    }
}
