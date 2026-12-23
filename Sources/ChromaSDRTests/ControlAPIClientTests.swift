import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import Foundation
import Network

private let controlAPIClientTestToken = "control-api-client-secret"
private let controlAPIClientTestVFOID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

private func controlAPIClientTestState(recording: Bool = false) -> ControlAPIState {
    ControlAPIState(
        centerFrequencyHz: 100_000_000,
        sampleRateHz: 2_048_000,
        demodulationMode: .fm,
        squelchDBFS: -85,
        frequencyRangeHz: ControlAPIFrequencyRange(minimumHz: 1_000_000, maximumHz: 2_000_000_000),
        supportedSampleRatesHz: [240_000, 2_048_000],
        vfoSlices: [ControlAPIVFOState(id: controlAPIClientTestVFOID, centerFrequencyHz: 100_000_000,
                                      mode: .fm, squelchDBFS: -85)],
        selectedVFOID: controlAPIClientTestVFOID,
        isRecordingAudio: recording
    )
}

private actor RecordingControlAPITransport: ControlAPITransport {
    private var requests: [URLRequest] = []
    private var response: ControlAPITransportResponse
    private var failure: Error?

    init(response: ControlAPITransportResponse) {
        self.response = response
    }

    func send(_ request: URLRequest) async throws -> ControlAPITransportResponse {
        requests.append(request)
        if let failure { throw failure }
        return response
    }

    func setResponse(_ response: ControlAPITransportResponse) {
        self.response = response
    }

    func setFailure(_ failure: Error?) {
        self.failure = failure
    }

    func recordedRequests() -> [URLRequest] {
        requests
    }
}

private func expectControlAPIClientError<T>(
    _ expected: ControlAPIClientError,
    operation: () async throws -> T
) async throws {
    do {
        _ = try await operation()
        throw TestFailure("Expected control API client error \(expected)")
    } catch let error as ControlAPIClientError {
        try expectEqual(error, expected)
    }
}

private actor LoopbackControlAPIClientHandler: ControlAPIHandling {
    private var state: ControlAPIState

    init(state: ControlAPIState) {
        self.state = state
    }

    func currentState() async throws -> ControlAPIState {
        state
    }

    func perform(_ command: ControlAPICommand) async throws -> ControlAPIState {
        switch command {
        case .tune(let frequencyHz):
            state = ControlAPIState(
                centerFrequencyHz: frequencyHz,
                sampleRateHz: state.sampleRateHz,
                demodulationMode: state.demodulationMode,
                squelchDBFS: state.squelchDBFS,
                frequencyRangeHz: state.frequencyRangeHz,
                supportedSampleRatesHz: state.supportedSampleRatesHz,
                vfoSlices: state.vfoSlices.map {
                    ControlAPIVFOState(id: $0.id, centerFrequencyHz: frequencyHz,
                                       mode: $0.mode, squelchDBFS: $0.squelchDBFS)
                },
                selectedVFOID: state.selectedVFOID,
                isRecordingAudio: state.isRecordingAudio
            )
        case .startRecording:
            state = ControlAPIState(
                centerFrequencyHz: state.centerFrequencyHz,
                sampleRateHz: state.sampleRateHz,
                demodulationMode: state.demodulationMode,
                squelchDBFS: state.squelchDBFS,
                frequencyRangeHz: state.frequencyRangeHz,
                supportedSampleRatesHz: state.supportedSampleRatesHz,
                vfoSlices: state.vfoSlices,
                selectedVFOID: state.selectedVFOID,
                isRecordingAudio: true
            )
        case .stopRecording:
            state = ControlAPIState(
                centerFrequencyHz: state.centerFrequencyHz,
                sampleRateHz: state.sampleRateHz,
                demodulationMode: state.demodulationMode,
                squelchDBFS: state.squelchDBFS,
                frequencyRangeHz: state.frequencyRangeHz,
                supportedSampleRatesHz: state.supportedSampleRatesHz,
                vfoSlices: state.vfoSlices,
                selectedVFOID: state.selectedVFOID,
                isRecordingAudio: false
            )
        case .mode, .rate, .squelch, .selectVFO, .tuneVFO:
            break
        }
        return state
    }
}

private final class OneShotControlAPIHTTPResponseServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ChromaSDRTests.ControlAPIClientHTTPResponse")

    init(response: Data, closeDelaySeconds: TimeInterval = 0) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: 0)
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters, on: 0)
        let queue = self.queue
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.send(content: response, completion: .contentProcessed { _ in
                if closeDelaySeconds == 0 {
                    connection.cancel()
                } else {
                    queue.asyncAfter(deadline: .now() + closeDelaySeconds) { connection.cancel() }
                }
            })
        }
    }

    deinit {
        listener.cancel()
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.listener.stateUpdateHandler = nil
                    if let port = self?.listener.port {
                        continuation.resume(returning: port.rawValue)
                    } else {
                        continuation.resume(throwing: TestFailure("Loopback HTTP response server has no port."))
                    }
                case .failed(let error):
                    self?.listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                case .cancelled:
                    self?.listener.stateUpdateHandler = nil
                    continuation.resume(throwing: CancellationError())
                case .setup, .waiting:
                    break
                @unknown default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.stateUpdateHandler = nil
        listener.cancel()
    }
}

public func controlAPIClientTests() -> [TestCase] {
    [
        TestCase(name: "control API adapter keeps pending UI tuning coherent and drops cancelled commands") {
            try await withControlWorkspace { workspace, session in
                let adapter = ReceiverControlAPIAdapter(workspace: workspace)
                adapter.setAcceptsCommands(true)
                workspace.start(session)
                try await waitForWorkspace("No simulator spectrum") { session.spectrum != nil }
                let initial = try await adapter.currentState()
                try expect(initial.readback != nil && initial.spectrum != nil)
                session.tune(to: 101_000_000)
                let pending = try await adapter.currentState()
                try expectEqual(pending.centerFrequencyHz, pending.vfoSlices.first?.centerFrequencyHz)
                if pending.centerFrequencyHz == initial.centerFrequencyHz {
                    try expect(pending.readback == nil && pending.spectrum == nil)
                }

                // The command must wait for the debounced retune. Cancel it before it can set the mode.
                let command = Task { @MainActor in try await adapter.perform(.mode(.cw)) }
                await Task.yield()
                command.cancel()
                do {
                    _ = try await command.value
                    throw TestFailure("Cancelled mode command succeeded")
                } catch is CancellationError { }
                // The next operation waits for the DSP commit even if the new RF spectrum arrives first.
                let final = try await adapter.perform(.squelch(dBFS: -90))
                try expectEqual(final.centerFrequencyHz, 101_000_000)
                try expectEqual(final.vfoSlices.first?.centerFrequencyHz, final.centerFrequencyHz)
                try expectEqual(final.demodulationMode, initial.demodulationMode)
                try expectEqual(final.squelchDBFS, -90)
            }
        },
        TestCase(name: "control API adapter retains pending rate and tune when the receiver stops") {
            try await withControlWorkspace { workspace, session in
                let adapter = ReceiverControlAPIAdapter(workspace: workspace)
                adapter.setAcceptsCommands(true)
                workspace.start(session)
                try await waitForWorkspace("No simulator spectrum") { session.spectrum != nil }
                let rate = Task { @MainActor in try await adapter.perform(.rate(sampleRateHz: 1_024_000)) }
                try await waitForWorkspace("Rate change did not begin") { session.isApplyingConfiguration }
                session.tune(to: 101_000_000)
                session.stop()
                let stopped = try await rate.value
                try expectEqual(stopped.isReceiving, false)
                try expect(stopped.readback == nil && stopped.spectrum == nil)
                try expectEqual(stopped.sampleRateHz, 1_024_000)
                try expectEqual(stopped.centerFrequencyHz, 101_000_000)
                try expectEqual(stopped.vfoSlices.first?.centerFrequencyHz, stopped.centerFrequencyHz)
                try expectEqual(try await adapter.currentState(), stopped)
            }
        },
        TestCase(name: "control API adapter cannot restart a WAV when a retune finishes it before record-stop") {
            try await withControlWorkspace { workspace, session in
                let adapter = ReceiverControlAPIAdapter(workspace: workspace)
                adapter.setAcceptsCommands(true)
                workspace.start(session)
                try await waitForWorkspace("No simulator spectrum") { session.spectrum != nil }
                try expectEqual(try await adapter.perform(.startRecording).isRecordingAudio, true)
                session.tune(to: 101_000_000)
                do {
                    _ = try await adapter.perform(.stopRecording)
                    throw TestFailure("Retune should have finalized the WAV before record-stop")
                } catch let error as ControlAPIRequestError {
                    try expectEqual(error.code, "recording_not_running")
                }
                try expectEqual(try await adapter.currentState().isRecordingAudio, false)
                try expect(session.lastAudioURL != nil)
            }
        },
        TestCase(name: "control API client builds authenticated requests for status and every command") {
            let state = controlAPIClientTestState()
            let transport = RecordingControlAPITransport(
                response: ControlAPITransportResponse(statusCode: 200, body: try JSONEncoder().encode(state))
            )
            let client = try ControlAPIClient(
                endpoint: URL(string: "http://127.0.0.1:8765")!,
                token: controlAPIClientTestToken,
                timeoutSeconds: 1.25,
                transport: transport
            )
            try expectEqual(try await client.status(), state)
            try expectEqual(try await client.perform(.tune(frequencyHz: 150_000_000)), state)
            try expectEqual(try await client.perform(.tuneVFO(frequencyHz: 100_050_000)), state)
            try expectEqual(try await client.perform(.mode(.am)), state)
            try expectEqual(try await client.perform(.rate(sampleRateHz: 240_000)), state)
            try expectEqual(try await client.perform(.squelch(dBFS: -90.5)), state)
            try expectEqual(try await client.perform(.selectVFO(id: controlAPIClientTestVFOID)), state)
            try expectEqual(try await client.perform(.startRecording), state)
            try expectEqual(try await client.perform(.stopRecording), state)

            let requests = await transport.recordedRequests()
            let expected: [(method: String, path: String, body: Data?)] = [
                ("GET", "/v1/status", nil),
                ("POST", "/v1/tune", Data("{\"frequencyHz\":150000000}".utf8)),
                ("POST", "/v1/vfo/tune", Data("{\"frequencyHz\":100050000}".utf8)),
                ("POST", "/v1/mode", Data("{\"mode\":\"am\"}".utf8)),
                ("POST", "/v1/rate", Data("{\"sampleRateHz\":240000}".utf8)),
                ("POST", "/v1/squelch", Data("{\"squelchDBFS\":-90.5}".utf8)),
                ("POST", "/v1/vfo/select", Data("{\"vfoID\":\"00000000-0000-0000-0000-000000000001\"}".utf8)),
                ("POST", "/v1/recording/start", nil),
                ("POST", "/v1/recording/stop", nil),
            ]
            try expectEqual(requests.count, expected.count)
            for (request, expected) in zip(requests, expected) {
                try expectEqual(request.httpMethod, expected.method, expected.path)
                try expectEqual(request.url?.path, expected.path)
                try expectEqual(request.url?.host, "127.0.0.1")
                try expectEqual(request.url?.port, 8765)
                try expectEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(controlAPIClientTestToken)")
                try expectEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
                try expectEqual(request.value(forHTTPHeaderField: "Content-Type"),
                                expected.body == nil ? nil : "application/json")
                try expectEqual(request.httpBody, expected.body, expected.path)
                try expectEqual(request.timeoutInterval, 1.25)
                try expectEqual(request.httpShouldHandleCookies, false)
                try expect(!request.url!.absoluteString.contains(controlAPIClientTestToken))
            }
        },
        TestCase(name: "control API client decodes state and structured server errors") {
            let state = controlAPIClientTestState()
            let transport = RecordingControlAPITransport(
                response: ControlAPITransportResponse(statusCode: 200, body: try JSONEncoder().encode(state))
            )
            let client = try ControlAPIClient(
                endpoint: URL(string: "http://localhost:8765")!, token: controlAPIClientTestToken, transport: transport
            )
            try expectEqual(try await client.status(), state)

            let errorBody = try JSONEncoder().encode(ControlAPIErrorResponse(
                code: "validation_failed", message: "Frequency is outside the receiver range."
            ))
            await transport.setResponse(.init(statusCode: 422, body: errorBody))
            try await expectControlAPIClientError(
                .server(statusCode: 422, code: "validation_failed", message: "Frequency is outside the receiver range.")
            ) {
                try await client.perform(.tune(frequencyHz: 3_000_000_000))
            }

            await transport.setResponse(.init(statusCode: 503, body: Data("not-json".utf8)))
            try await expectControlAPIClientError(
                .server(statusCode: 503, code: "invalid_error_response",
                        message: "The control API returned an invalid JSON error response.")
            ) {
                try await client.status()
            }

            await transport.setResponse(.init(statusCode: 200, body: Data("{}".utf8)))
            try await expectControlAPIClientError(.invalidResponse) {
                try await client.status()
            }
        },
        TestCase(name: "control API client redacts tokens from transport and server errors") {
            let transport = RecordingControlAPITransport(
                response: ControlAPITransportResponse(statusCode: 200, body: Data())
            )
            let client = try ControlAPIClient(
                endpoint: URL(string: "http://127.0.0.1:8765")!, token: controlAPIClientTestToken, transport: transport
            )
            await transport.setFailure(NSError(
                domain: "ControlAPIClientTests", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Transport echoed \(controlAPIClientTestToken)"]
            ))
            do {
                _ = try await client.status()
                throw TestFailure("Expected transport failure")
            } catch let error as ControlAPIClientError {
                try expectEqual(error, .transport(message: "Transport echoed [redacted]"))
                try expect(!error.localizedDescription.contains(controlAPIClientTestToken))
                try expect(!String(describing: error).contains(controlAPIClientTestToken))
            }

            await transport.setFailure(nil)
            let body = try JSONEncoder().encode(ControlAPIErrorResponse(
                code: "unauthorized", message: "Rejected token \(controlAPIClientTestToken)"
            ))
            await transport.setResponse(.init(statusCode: 401, body: body))
            do {
                _ = try await client.status()
                throw TestFailure("Expected server failure")
            } catch let error as ControlAPIClientError {
                try expectEqual(error, .server(statusCode: 401, code: "unauthorized", message: "Rejected token [redacted]"))
                try expect(!error.localizedDescription.contains(controlAPIClientTestToken))
                try expect(!String(describing: error).contains(controlAPIClientTestToken))
            }

            let credentialedURL = URL(string: "http://user:\(controlAPIClientTestToken)@127.0.0.1:8765")!
            do {
                _ = try ControlAPIClient(endpoint: credentialedURL, token: controlAPIClientTestToken, transport: transport)
                throw TestFailure("Expected endpoint rejection")
            } catch let error as ControlAPIClientError {
                try expectEqual(error, .invalidEndpoint)
                try expect(!error.localizedDescription.contains(controlAPIClientTestToken))
            }
        },
        TestCase(name: "control API client rejects non-loopback endpoints and unsafe configuration") {
            let transport = RecordingControlAPITransport(
                response: ControlAPITransportResponse(statusCode: 200, body: Data())
            )
            for rawEndpoint in ["http://127.0.0.1:8765", "http://localhost:8765/", "HTTP://LOCALHOST:8765"] {
                guard let endpoint = URL(string: rawEndpoint) else { throw TestFailure("Invalid test endpoint") }
                _ = try ControlAPIClient(endpoint: endpoint, token: controlAPIClientTestToken, transport: transport)
            }
            let invalidEndpoints = [
                "https://127.0.0.1:8765",
                "http://example.com:8765",
                "http://127.0.0.1.example.com:8765",
                "http://127.0.0.2:8765",
                "http://[::1]:8765",
                "http://user:password@127.0.0.1:8765",
                "http://127.0.0.1:8765/v1",
                "http://127.0.0.1:8765?token=value",
                "http://127.0.0.1:8765#fragment",
                "http://127.0.0.1:0",
                "http://127.0.0.1:65536",
                "http://127.0.0.1:70000",
            ]
            for rawEndpoint in invalidEndpoints {
                guard let endpoint = URL(string: rawEndpoint) else { throw TestFailure("Invalid test endpoint") }
                try await expectControlAPIClientError(.invalidEndpoint) {
                    try ControlAPIClient(endpoint: endpoint, token: controlAPIClientTestToken, transport: transport)
                }
            }
            let endpoint = URL(string: "http://127.0.0.1:8765")!
            for token in ["", "has space", "line\nbreak", "tab\t"] {
                try await expectControlAPIClientError(.invalidToken) {
                    try ControlAPIClient(endpoint: endpoint, token: token, transport: transport)
                }
            }
            for timeout in [0.0, -1.0, Double.infinity, Double.nan] {
                try await expectControlAPIClientError(.invalidTimeout) {
                    try ControlAPIClient(endpoint: endpoint, token: controlAPIClientTestToken,
                                         timeoutSeconds: timeout, transport: transport)
                }
            }
        },
        TestCase(name: "control API client maps timeouts and rejects non-finite command encoding") {
            let transport = RecordingControlAPITransport(
                response: ControlAPITransportResponse(statusCode: 200, body: Data())
            )
            let client = try ControlAPIClient(
                endpoint: URL(string: "http://127.0.0.1:8765")!, token: controlAPIClientTestToken,
                timeoutSeconds: 0.25, transport: transport
            )
            await transport.setFailure(URLError(.timedOut))
            try await expectControlAPIClientError(.timedOut) {
                try await client.status()
            }
            let requests = await transport.recordedRequests()
            try expectEqual(requests.count, 1)
            try expectEqual(requests.first?.timeoutInterval, 0.25)

            await transport.setFailure(URLError(.cancelled))
            do {
                _ = try await client.status()
                throw TestFailure("Expected cancellation")
            } catch is CancellationError {
                // Cancellation must remain cancellation rather than a transport failure.
            }

            await transport.setFailure(nil)
            try await expectControlAPIClientError(.encodingFailed) {
                try await client.perform(.tune(frequencyHz: .infinity))
            }
            let recordedRequests = await transport.recordedRequests()
            try expectEqual(recordedRequests.count, 2)
        },
        TestCase(name: "control API client rejects oversized responses before JSON decoding") {
            let transport = RecordingControlAPITransport(
                response: ControlAPITransportResponse(
                    statusCode: 200,
                    body: Data(repeating: 0x20, count: ControlAPIClient.maximumResponseByteCount + 1)
                )
            )
            let client = try ControlAPIClient(
                endpoint: URL(string: "http://127.0.0.1:8765")!, token: controlAPIClientTestToken, transport: transport
            )
            try await expectControlAPIClientError(.responseTooLarge) {
                try await client.status()
            }

            await transport.setResponse(.init(
                statusCode: 200,
                body: Data(repeating: 0x20, count: ControlAPIClient.maximumResponseByteCount)
            ))
            try await expectControlAPIClientError(.invalidResponse) {
                try await client.status()
            }
        },
        TestCase(name: "control API client URLSession transport caps Content-Length and streamed bodies") {
            let responses: [(data: Data, closeDelaySeconds: TimeInterval)] = [
                (Data("HTTP/1.1 200 OK\r\nContent-Length: 16385\r\nConnection: close\r\n\r\n".utf8)
                    + Data(repeating: 0x20, count: 4_096), 1),
                (Data("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n".utf8)
                    + Data(repeating: 0x20, count: ControlAPIClient.maximumResponseByteCount + 1), 0),
            ]
            for response in responses {
                let server = try OneShotControlAPIHTTPResponseServer(
                    response: response.data, closeDelaySeconds: response.closeDelaySeconds
                )
                defer { server.stop() }
                let port = try await server.start()
                let client = try ControlAPIClient(
                    endpoint: URL(string: "http://127.0.0.1:\(port)")!,
                    token: controlAPIClientTestToken,
                    timeoutSeconds: 2
                )
                try await expectControlAPIClientError(.responseTooLarge) {
                    try await client.status()
                }
            }
        },
        TestCase(name: "control API client round-trips through a real loopback server") {
            let handler = LoopbackControlAPIClientHandler(state: controlAPIClientTestState())
            let server = try ControlAPIServer(handler: handler, port: 0, bearerToken: controlAPIClientTestToken,
                                              requestTimeoutSeconds: 2)
            defer { server.stop() }
            let port = try await server.start()
            let endpoint = URL(string: "http://127.0.0.1:\(port)")!
            let client = try ControlAPIClient(endpoint: endpoint, token: controlAPIClientTestToken, timeoutSeconds: 2)

            let initial = try await client.status()
            try expectEqual(initial.centerFrequencyHz, 100_000_000)
            let tuned = try await client.perform(.tune(frequencyHz: 145_500_000))
            try expectEqual(tuned.centerFrequencyHz, 145_500_000)
            try expectEqual(tuned.vfoSlices.first?.centerFrequencyHz, 145_500_000)
            let recording = try await client.perform(.startRecording)
            try expectEqual(recording.isRecordingAudio, true)
            let stopped = try await client.perform(.stopRecording)
            try expectEqual(stopped.isRecordingAudio, false)

            let unauthorized = try ControlAPIClient(endpoint: endpoint, token: "wrong-token", timeoutSeconds: 2)
            try await expectControlAPIClientError(
                .server(statusCode: 401, code: "unauthorized", message: "A valid bearer token is required.")
            ) {
                try await unauthorized.status()
            }
        },
    ]
}
