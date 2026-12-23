import ChromaSDRCore
import Foundation
import Network

final class RemoteTCPOperation<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var result: Result<Value, Error>?

    func wait() async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    @discardableResult
    func finish(_ result: sending Result<Value, Error>) -> Bool {
        lock.lock()
        guard self.result == nil else { lock.unlock(); return false }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
        return true
    }

    func cancel() { finish(.failure(CancellationError())) }
}

package protocol RemoteTCPClient: Actor {
    var connection: NWConnection? { get set }
    nonisolated func startTCP(_ socket: NWConnection,
                              completion: @escaping @Sendable (Result<Void, Error>) -> Void)
}

package extension RemoteTCPClient {
    nonisolated func startTCP(_ socket: NWConnection,
                              completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        socket.stateUpdateHandler = { state in
            switch state {
            case .ready:
                socket.stateUpdateHandler = nil
                completion(.success(()))
            case let .failed(error), let .waiting(error):
                socket.stateUpdateHandler = nil
                completion(.failure(error))
            case .cancelled:
                socket.stateUpdateHandler = nil
                completion(.failure(SDRError.disconnected))
            default: break
            }
        }
        socket.start(queue: .global(qos: .userInitiated))
    }

    func connectTCP(host: String, port number: UInt16, name: String, deadline: UInt64) async throws -> NWConnection {
        guard let port = NWEndpoint.Port(rawValue: number) else { throw SDRError.disconnected }
        let message = "Could not connect to \(name) \(host):\(number)"
        var retries = 2
        while true {
            try Task.checkCancellation()
            guard DispatchTime.now().uptimeNanoseconds < deadline else {
                throw SDRError.io("\(message): connection timed out.")
            }
            let socket = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
            connection = socket
            do {
                try await operation(socket, deadline: deadline, timeoutMessage: "\(message): connection timed out.") {
                    [self] (pending: RemoteTCPOperation<Void>) in
                    startTCP(socket) { pending.finish($0) }
                }
                try Task.checkCancellation()
                guard connection === socket else { throw SDRError.disconnected }
                return socket
            } catch {
                socket.cancel()
                guard connection === socket else { throw SDRError.disconnected }
                connection = nil
                try Task.checkCancellation()
                guard let reason = error as? NWError else { throw error }
                // A fresh socket gets a new ephemeral local port. Do this only before
                // the protocol handshake, within the original timeout.
                guard case .posix(.EADDRINUSE) = reason, retries > 0,
                      DispatchTime.now().uptimeNanoseconds < deadline else {
                    throw SDRError.io("\(message): \(reason.localizedDescription)")
                }
                retries -= 1
            }
        }
    }
}

extension RemoteTCPClient {
    func operation<Value: Sendable>(
        _ connection: NWConnection,
        deadline: UInt64? = nil,
        timeoutMessage: String = "",
        start: @escaping @Sendable (RemoteTCPOperation<Value>) -> Void
    ) async throws -> Value {
        let operation = RemoteTCPOperation<Value>()
        let now = DispatchTime.now().uptimeNanoseconds
        let timeoutNanoseconds = deadline.map { $0 > now ? $0 - now : 0 }
        let timeout: Task<Void, Never>? = timeoutNanoseconds.map { nanoseconds in
            Task {
                do {
                    try await Task.sleep(nanoseconds: nanoseconds)
                } catch {
                    return
                }
                if operation.finish(.failure(SDRError.io(timeoutMessage))) { connection.cancel() }
            }
        }
        start(operation)
        do {
            let value = try await withTaskCancellationHandler {
                try await operation.wait()
            } onCancel: {
                connection.cancel()
                operation.cancel()
            }
            timeout?.cancel()
            return value
        } catch {
            timeout?.cancel()
            connection.cancel()
            throw error
        }
    }
}
