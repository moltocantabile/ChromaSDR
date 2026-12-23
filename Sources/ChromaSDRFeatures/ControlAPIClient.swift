import ChromaSDRCore
import Foundation

public struct ControlAPITransportResponse: Sendable, Equatable {
    public let statusCode: Int
    public let body: Data

    public init(statusCode: Int, body: Data) {
        self.statusCode = statusCode
        self.body = body
    }
}

public protocol ControlAPITransport: Sendable {
    func send(_ request: URLRequest) async throws -> ControlAPITransportResponse
}

public final class URLSessionControlAPITransport: ControlAPITransport, @unchecked Sendable {
    private let session: URLSession
    private let delegate: ControlAPISessionDelegate

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // The API has no redirects; never forward bearer credentials to another endpoint.
        let delegate = ControlAPISessionDelegate()
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        self.delegate = delegate
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func send(_ request: URLRequest) async throws -> ControlAPITransportResponse {
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(task: task, continuation: continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }
}

private enum ControlAPITransportFailure: Error, Equatable {
    case responseTooLarge
}

private final class ControlAPISessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class RequestState {
        let continuation: CheckedContinuation<ControlAPITransportResponse, Error>
        var statusCode: Int?
        var body = Data()

        init(continuation: CheckedContinuation<ControlAPITransportResponse, Error>) {
            self.continuation = continuation
        }
    }

    private let lock = NSLock()
    private var states: [Int: RequestState] = [:]

    func start(
        task: URLSessionDataTask,
        continuation: CheckedContinuation<ControlAPITransportResponse, Error>
    ) {
        lock.lock()
        states[task.taskIdentifier] = RequestState(continuation: continuation)
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let response = response as? HTTPURLResponse else {
            finish(task: dataTask, .failure(URLError(.badServerResponse)))
            completionHandler(.cancel)
            dataTask.cancel()
            return
        }
        lock.lock()
        states[dataTask.taskIdentifier]?.statusCode = response.statusCode
        lock.unlock()
        if response.expectedContentLength >= 0,
           response.expectedContentLength > Int64(ControlAPIClient.maximumResponseByteCount) {
            finish(task: dataTask, .failure(ControlAPITransportFailure.responseTooLarge))
            completionHandler(.cancel)
            dataTask.cancel()
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard let state = states[dataTask.taskIdentifier] else {
            lock.unlock()
            return
        }
        let tooLarge = state.body.count + data.count > ControlAPIClient.maximumResponseByteCount
        if !tooLarge {
            state.body.append(data)
            states[dataTask.taskIdentifier] = state
        }
        lock.unlock()
        if tooLarge {
            finish(task: dataTask, .failure(ControlAPITransportFailure.responseTooLarge))
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let state = takeState(for: task) else { return }
        if let error {
            state.continuation.resume(throwing: error)
        } else if let statusCode = state.statusCode {
            state.continuation.resume(returning: .init(statusCode: statusCode, body: state.body))
        } else {
            state.continuation.resume(throwing: URLError(.badServerResponse))
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    private func takeState(for task: URLSessionTask) -> RequestState? {
        lock.lock()
        defer { lock.unlock() }
        return states.removeValue(forKey: task.taskIdentifier)
    }

    private func finish(task: URLSessionTask, _ result: Result<ControlAPITransportResponse, Error>) {
        guard let state = takeState(for: task) else { return }
        switch result {
        case .success(let response):
            state.continuation.resume(returning: response)
        case .failure(let error):
            state.continuation.resume(throwing: error)
        }
    }
}

public enum ControlAPIClientError: Error, LocalizedError, Equatable, Sendable {
    case invalidEndpoint
    case invalidToken
    case invalidTimeout
    case encodingFailed
    case server(statusCode: Int, code: String, message: String)
    case transport(message: String)
    case timedOut
    case invalidResponse
    case responseTooLarge

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            "Use an http://127.0.0.1:port or http://localhost:port endpoint without credentials, a path, a query, or a fragment."
        case .invalidToken:
            "The control API bearer token must be non-empty printable ASCII without whitespace."
        case .invalidTimeout:
            "The control API timeout must be finite and positive."
        case .encodingFailed:
            "The control API command could not be encoded as JSON."
        case .server(let statusCode, let code, let message):
            "Control API returned HTTP \(statusCode) (\(code)): \(message)"
        case .transport(let message):
            "Control API transport failed: \(message)"
        case .timedOut:
            "The control API request timed out."
        case .invalidResponse:
            "The control API returned an invalid JSON response."
        case .responseTooLarge:
            "The control API response exceeds the 16 KiB limit."
        }
    }
}

/// Client for ChromaSDR's authenticated, loopback-only HTTP control API.
public struct ControlAPIClient: Sendable, CustomStringConvertible {
    public static let maximumResponseByteCount = 16 * 1_024

    public let endpoint: URL

    private let token: String
    private let timeoutSeconds: TimeInterval
    private let transport: any ControlAPITransport

    public init(
        endpoint: URL,
        token: String,
        timeoutSeconds: TimeInterval = 5,
        transport: any ControlAPITransport = URLSessionControlAPITransport()
    ) throws {
        guard Self.isValidEndpoint(endpoint) else { throw ControlAPIClientError.invalidEndpoint }
        guard !token.isEmpty, token.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7e }) else {
            throw ControlAPIClientError.invalidToken
        }
        guard timeoutSeconds.isFinite, timeoutSeconds > 0 else {
            throw ControlAPIClientError.invalidTimeout
        }
        self.endpoint = endpoint
        self.token = token
        self.timeoutSeconds = timeoutSeconds
        self.transport = transport
    }

    public var description: String {
        "ControlAPIClient(endpoint: \(endpoint.absoluteString))"
    }

    public func status() async throws -> ControlAPIState {
        try await send(method: "GET", path: "/v1/status", body: nil)
    }

    public func perform(_ command: ControlAPICommand) async throws -> ControlAPIState {
        let (path, body) = try Self.payload(for: command)
        return try await send(method: "POST", path: path, body: body)
    }

    private static func isValidEndpoint(_ endpoint: URL) -> Bool {
        guard let components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "http",
              let host = components.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost",
              components.user == nil,
              components.password == nil,
              components.path.isEmpty || components.path == "/",
              components.query == nil,
              components.fragment == nil else {
            return false
        }
        if let port = components.port {
            return (1...65_535).contains(port)
        }
        return true
    }

    private static func payload(for command: ControlAPICommand) throws -> (path: String, body: Data?) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            switch command {
            case .tune(let frequencyHz):
                return ("/v1/tune", try encoder.encode(TunePayload(frequencyHz: frequencyHz)))
            case .tuneVFO(let frequencyHz):
                return ("/v1/vfo/tune", try encoder.encode(TunePayload(frequencyHz: frequencyHz)))
            case .mode(let mode):
                return ("/v1/mode", try encoder.encode(ModePayload(mode: mode)))
            case .rate(let sampleRateHz):
                return ("/v1/rate", try encoder.encode(RatePayload(sampleRateHz: sampleRateHz)))
            case .squelch(let dBFS):
                return ("/v1/squelch", try encoder.encode(SquelchPayload(squelchDBFS: dBFS)))
            case .selectVFO(let id):
                return ("/v1/vfo/select", try encoder.encode(SelectVFOPayload(vfoID: id.uuidString)))
            case .startRecording:
                return ("/v1/recording/start", nil)
            case .stopRecording:
                return ("/v1/recording/stop", nil)
            }
        } catch {
            throw ControlAPIClientError.encodingFailed
        }
    }

    private func send(method: String, path: String, body: Data?) async throws -> ControlAPIState {
        let request = try makeRequest(method: method, path: path, body: body)
        let response: ControlAPITransportResponse
        do {
            response = try await transport.send(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            throw ControlAPIClientError.timedOut
        } catch let error as ControlAPITransportFailure where error == .responseTooLarge {
            throw ControlAPIClientError.responseTooLarge
        } catch {
            throw ControlAPIClientError.transport(message: redacted(error.localizedDescription))
        }

        guard response.body.count <= Self.maximumResponseByteCount else {
            throw ControlAPIClientError.responseTooLarge
        }
        guard (200..<300).contains(response.statusCode) else {
            throw serverError(response)
        }
        do {
            return try JSONDecoder().decode(ControlAPIState.self, from: response.body)
        } catch {
            throw ControlAPIClientError.invalidResponse
        }
    }

    private func makeRequest(method: String, path: String, body: Data?) throws -> URLRequest {
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw ControlAPIClientError.invalidEndpoint
        }
        components.path = path
        guard let url = components.url else { throw ControlAPIClientError.invalidEndpoint }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeoutSeconds
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func serverError(_ response: ControlAPITransportResponse) -> ControlAPIClientError {
        guard let payload = try? JSONDecoder().decode(ControlAPIErrorResponse.self, from: response.body) else {
            return .server(statusCode: response.statusCode, code: "invalid_error_response",
                           message: "The control API returned an invalid JSON error response.")
        }
        return .server(statusCode: response.statusCode, code: redacted(payload.error.code),
                       message: redacted(payload.error.message))
    }

    private func redacted(_ text: String) -> String {
        text.replacingOccurrences(of: token, with: "[redacted]")
    }

    private struct TunePayload: Encodable { let frequencyHz: Double }
    private struct ModePayload: Encodable { let mode: DemodulationMode }
    private struct RatePayload: Encodable { let sampleRateHz: Double }
    private struct SquelchPayload: Encodable { let squelchDBFS: Double }
    private struct SelectVFOPayload: Encodable { let vfoID: String }
}
