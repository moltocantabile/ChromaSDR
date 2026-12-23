import Foundation
import Network

public struct ControlAPIServerSnapshot: Sendable, Equatable {
    public var isRunning: Bool
    public let host: String
    public var port: UInt16
    public var activeConnections: Int
    public var acceptedConnections: Int
    public var rejectedConnections: Int
    public var completedRequests: Int
    public var timedOutRequests: Int
}

public enum ControlAPIServerError: LocalizedError, Equatable {
    case invalidPort
    case invalidConfiguration
    case alreadyStarting

    public var errorDescription: String? {
        switch self {
        case .invalidPort:
            "The control API listener port is invalid."
        case .invalidConfiguration:
            "The control API connection limit and request timeout must be positive."
        case .alreadyStarting:
            "The control API listener is already starting."
        }
    }
}

/// One-request-per-connection HTTP server. It does nothing until start() is explicitly called.
public final class ControlAPIServer: @unchecked Sendable {
    public static let loopbackHost = "127.0.0.1"
    public static let defaultPort: UInt16 = 8_765

    private struct ConnectionState {
        let connection: NWConnection
        let generation: UInt64
        var parser = ControlAPIHTTPParser()
        var timeout: DispatchWorkItem?
        var commandTask: Task<Void, Never>?
        var isResponding = false

        func cancel() {
            timeout?.cancel()
            commandTask?.cancel()
            connection.cancel()
        }
    }

    public let bearerToken: String
    private let router: ControlAPIRouter
    private let handler: any ControlAPIHandling
    private let requestedPort: UInt16
    private let maximumConnections: Int
    private let requestTimeoutSeconds: TimeInterval
    private let onListenerFailure: (@Sendable (ControlAPIServer, Error) async -> Void)?
    private let queue = DispatchQueue(label: "ChromaSDR.ControlAPIServer", qos: .utility)
    private let lock = NSLock()

    // Queue-confined lifecycle state. Generation checks reject callbacks from stopped listeners.
    private var generation: UInt64 = 0
    private var listener: NWListener?
    private var connections: [UUID: ConnectionState] = [:]
    private var running = false
    private var boundPort: UInt16 = 0
    private var startContinuation: CheckedContinuation<UInt16, Error>?
    private var snapshotValue = ControlAPIServerSnapshot(
        isRunning: false,
        host: "127.0.0.1",
        port: 0,
        activeConnections: 0,
        acceptedConnections: 0,
        rejectedConnections: 0,
        completedRequests: 0,
        timedOutRequests: 0
    )

    public init(
        handler: any ControlAPIHandling,
        port: UInt16 = ControlAPIServer.defaultPort,
        bearerToken: String? = nil,
        maximumConnections: Int = 8,
        requestTimeoutSeconds: TimeInterval = 5,
        onListenerFailure: (@Sendable (ControlAPIServer, Error) async -> Void)? = nil
    ) throws {
        guard maximumConnections > 0, requestTimeoutSeconds.isFinite, requestTimeoutSeconds > 0 else {
            throw ControlAPIServerError.invalidConfiguration
        }
        self.handler = handler
        self.requestedPort = port
        self.maximumConnections = maximumConnections
        self.requestTimeoutSeconds = requestTimeoutSeconds
        self.onListenerFailure = onListenerFailure
        let token = bearerToken ?? ControlAPIToken.generate()
        self.bearerToken = token
        self.router = try ControlAPIRouter(token: token)
    }

    deinit {
        listener?.cancel()
        for state in connections.values { state.cancel() }
    }

    public var snapshot: ControlAPIServerSnapshot {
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
                    continuation.resume(throwing: ControlAPIServerError.alreadyStarting)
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
            stopOnQueue(error: ControlAPIServerError.invalidPort)
            return
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        parameters.allowLocalEndpointReuse = true

        let listener: NWListener
        do {
            // requiredLocalEndpoint already includes the port. Passing it twice rejects fixed ports.
            listener = try NWListener(using: parameters)
        } catch {
            stopOnQueue(error: error)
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
                stopOnQueue(error: ControlAPIServerError.invalidPort)
                return
            }
            running = true
            boundPort = port.rawValue
            updateSnapshot { $0.isRunning = true; $0.port = port.rawValue }
            let continuation = startContinuation
            startContinuation = nil
            continuation?.resume(returning: port.rawValue)
        case .failed(let error), .waiting(let error):
            stopOnQueue(error: error)
        case .cancelled:
            stopOnQueue(error: CancellationError())
        case .setup:
            break
        @unknown default:
            break
        }
    }

    private func stopOnQueue(error: Error? = nil) {
        let wasRunning = running
        generation &+= 1
        running = false
        boundPort = 0
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        for state in connections.values { state.cancel() }
        connections.removeAll()
        updateSnapshot {
            $0.isRunning = false
            $0.port = 0
            $0.activeConnections = 0
        }
        let continuation = startContinuation
        startContinuation = nil
        continuation?.resume(throwing: error ?? CancellationError())
        if wasRunning, let error, let onListenerFailure {
            Task { await onListenerFailure(self, error) }
        }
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
        let timeout = DispatchWorkItem { [weak self] in
            self?.queue.async { [weak self] in self?.requestTimedOut(id: id, generation: generation) }
        }
        let state = ConnectionState(connection: connection, generation: generation, timeout: timeout)
        connections[id] = state
        updateSnapshot {
            $0.acceptedConnections += 1
            $0.activeConnections = self.connections.count
        }
        connection.stateUpdateHandler = { [weak self] connectionState in
            if case .cancelled = connectionState {
                self?.queue.async { [weak self] in self?.closeConnection(id: id) }
            } else if case .failed = connectionState {
                self?.queue.async { [weak self] in self?.closeConnection(id: id) }
            }
        }
        connection.start(queue: queue)
        scheduleReceive(id: id, generation: generation)
        queue.asyncAfter(deadline: .now() + requestTimeoutSeconds, execute: timeout)
    }

    private func scheduleReceive(id: UUID, generation: UInt64) {
        guard let state = connections[id], state.generation == generation, !state.isResponding else { return }
        state.connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1_024) {
            [weak self] data, _, isComplete, error in
            self?.queue.async { [weak self] in
                self?.handleReceive(id: id, generation: generation, data: data,
                                    isComplete: isComplete, error: error)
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
        // A final fragment may arrive while the timeout response is being written.
        guard generation == self.generation, var state = connections[id], !state.isResponding else { return }
        if error != nil {
            closeConnection(id: id)
            return
        }

        var request: ControlAPIHTTPRequest?
        do {
            if let data, !data.isEmpty {
                request = try state.parser.append(data)
            }
        } catch let error as ControlAPIRequestError {
            send(.error(statusCode: error.statusCode, code: error.code, message: error.message),
                 id: id, generation: generation)
            return
        } catch {
            closeConnection(id: id)
            return
        }
        connections[id] = state

        if let request {
            dispatch(request, id: id, generation: generation)
        } else if isComplete {
            send(.error(statusCode: 400, code: "invalid_request", message: "Incomplete HTTP request."),
                 id: id, generation: generation)
        } else {
            scheduleReceive(id: id, generation: generation)
        }
    }

    private func dispatch(_ request: ControlAPIHTTPRequest, id: UUID, generation: UInt64) {
        connections[id]?.commandTask = Task(priority: .userInitiated) { [weak self, handler, router] in
            guard !Task.isCancelled else { return }
            let response = await router.handle(request, handler: handler)
            guard !Task.isCancelled else { return }
            self?.queue.async { [weak self] in self?.send(response, id: id, generation: generation) }
        }
    }

    private func requestTimedOut(id: UUID, generation: UInt64) {
        guard generation == self.generation, let state = connections[id] else { return }
        if state.isResponding {
            closeConnection(id: id)
            return
        }
        state.commandTask?.cancel()
        updateSnapshot { $0.timedOutRequests += 1 }
        send(.error(statusCode: 408, code: "request_timeout", message: "The control API request timed out."),
             id: id, generation: generation)
    }

    private func send(_ response: ControlAPIHTTPResponse, id: UUID, generation: UInt64) {
        guard generation == self.generation, var state = connections[id], !state.isResponding else { return }
        state.isResponding = true
        connections[id] = state
        let hardClose = DispatchWorkItem { [weak self] in
            self?.queue.async { [weak self] in self?.closeConnection(id: id) }
        }
        queue.asyncAfter(deadline: .now() + 1, execute: hardClose)
        state.connection.send(content: response.encodedData(), completion: .contentProcessed { [weak self] error in
            self?.queue.async { [weak self] in
                if error == nil { self?.updateSnapshot { $0.completedRequests += 1 } }
                self?.closeConnection(id: id)
            }
        })
    }

    private func closeConnection(id: UUID) {
        guard let state = connections.removeValue(forKey: id) else { return }
        state.cancel()
        updateSnapshot { $0.activeConnections = self.connections.count }
    }

    private func updateSnapshot(_ update: (inout ControlAPIServerSnapshot) -> Void) {
        lock.lock()
        update(&snapshotValue)
        lock.unlock()
    }
}
