import ChromaSDRCore
import ChromaSDRFeatures
import Darwin
import Foundation
import Network

private let controlAPITestToken = "control-api-test-token"
private let controlAPITestVFOID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
private struct ControlAPIPerformGate: Sendable {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let cancelled = DispatchSemaphore(value: 0)
}

private func controlAPITestState(
    recording: Bool = false, vfoOffsetHz: Double = 0,
    readback: ReceiverReadback? = nil, spectrum: ControlAPISpectrum? = nil,
    tuningLimitsHz: ControlAPIFrequencyRange? = nil
) -> ControlAPIState {
    ControlAPIState(
        centerFrequencyHz: 100_000_000,
        sampleRateHz: 2_048_000,
        demodulationMode: .fm,
        squelchDBFS: -85,
        frequencyRangeHz: ControlAPIFrequencyRange(minimumHz: 1_000_000, maximumHz: 2_000_000_000),
        supportedSampleRatesHz: [240_000, 2_048_000],
        vfoSlices: [ControlAPIVFOState(id: controlAPITestVFOID, centerFrequencyHz: 100_000_000 + vfoOffsetHz,
                                      mode: .fm, squelchDBFS: -85)],
        selectedVFOID: controlAPITestVFOID,
        isRecordingAudio: recording,
        isReceiving: true,
        deviceTransport: DeviceTransport.rtlSDR.rawValue,
        readback: readback,
        spectrum: spectrum,
        tuningLimitsHz: tuningLimitsHz
    )
}

private final class FakeControlAPIHandler: ControlAPIHandling, @unchecked Sendable {
    private let lock = NSLock()
    private var state: ControlAPIState
    private var commands: [ControlAPICommand] = []
    private var stateFailure: ControlAPIRequestError?
    private var performFailure: ControlAPIRequestError?
    private let performGate: ControlAPIPerformGate?

    init(state: ControlAPIState, performGate: ControlAPIPerformGate? = nil) {
        self.state = state
        self.performGate = performGate
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    func currentState() async throws -> ControlAPIState {
        try locked {
            if let stateFailure { throw stateFailure }
            return state
        }
    }

    func perform(_ command: ControlAPICommand) async throws -> ControlAPIState {
        if let gate = performGate {
            gate.entered.signal()
            let timedOut = await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(returning: gate.release.wait(timeout: .now() + 5) == .timedOut)
                }
            }
            if timedOut {
                throw ControlAPIRequestError(statusCode: 500, code: "test_gate_timeout", message: "Test gate timed out.")
            }
            if Task.isCancelled {
                gate.cancelled.signal()
                throw CancellationError()
            }
        }
        return try locked {
            commands.append(command)
            if let performFailure { throw performFailure }
            return state
        }
    }

    func recordedCommands() -> [ControlAPICommand] {
        locked { commands }
    }

    func failNextPerform(_ error: ControlAPIRequestError) {
        lock.lock()
        performFailure = error
        lock.unlock()
    }
}

private func controlAPIRequest(
    method: String,
    target: String,
    body: Data? = nil,
    token: String? = controlAPITestToken,
    contentType: String? = "application/json"
) -> ControlAPIHTTPRequest {
    var headers = ["Host": "127.0.0.1"]
    if let token { headers["Authorization"] = "Bearer \(token)" }
    if body != nil, let contentType { headers["Content-Type"] = contentType }
    return ControlAPIHTTPRequest(method: method, target: target, headers: headers, body: body ?? Data())
}

private func controlAPIErrorCode(_ response: ControlAPIHTTPResponse) throws -> String {
    let decoded = try JSONDecoder().decode(ControlAPIErrorResponse.self, from: response.body)
    return decoded.error.code
}

private func expectControlAPIParserError(
    statusCode: Int,
    code: String,
    data: Data
) throws {
    var parser = ControlAPIHTTPParser()
    do {
        _ = try parser.append(data)
        throw TestFailure("Expected control API parser error \(code)")
    } catch let error as ControlAPIRequestError {
        try expectEqual(error.statusCode, statusCode)
        try expectEqual(error.code, code)
    } catch {
        throw TestFailure("Unexpected parser error: \(error)")
    }
}

private func waitForControlAPI(
    _ message: String,
    condition: @escaping @Sendable () -> Bool
) async throws {
    for _ in 0..<2_000 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(1))
    }
    throw TestFailure(message)
}

private func waitForControlAPIGate(_ gate: DispatchSemaphore) async -> Bool {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(returning: gate.wait(timeout: .now() + 2) == .success)
        }
    }
}

private struct ControlAPITestHTTPResult: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let body: Data
}

private func controlAPIErrorCode(_ response: ControlAPITestHTTPResult) throws -> String {
    try controlAPIErrorCode(ControlAPIHTTPResponse(statusCode: response.statusCode, body: response.body))
}

private func controlAPIConnect(port: UInt16) throws -> Int32 {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw POSIXError(.EBADF) }
    var timeout = timeval(tv_sec: 3, tv_usec: 0)
    setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = UInt16(bigEndian: port)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let connected = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connected == 0 else {
        let error = errno
        close(descriptor)
        throw POSIXError(POSIXErrorCode(rawValue: error) ?? .ECONNREFUSED)
    }
    return descriptor
}

private func controlAPIWriteAll(_ data: Data, descriptor: Int32) throws {
    try data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
            let written = write(descriptor, bytes.baseAddress?.advanced(by: offset), bytes.count - offset)
            if written > 0 {
                offset += written
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }
}

private func controlAPIShutdown(_ descriptor: Int32) {
    shutdown(descriptor, SHUT_WR)
}

private func controlAPIReadResponse(_ descriptor: Int32) throws -> ControlAPITestHTTPResult {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4_096)
    while true {
        let count = read(descriptor, &buffer, buffer.count)
        if count > 0 {
            data.append(contentsOf: buffer.prefix(count))
        } else if count == 0 {
            break
        } else if errno == EINTR {
            continue
        } else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
    guard let separator = data.range(of: Data("\r\n\r\n".utf8)),
          let headerText = String(data: data[..<separator.lowerBound], encoding: .utf8) else {
        throw TestFailure("Control API returned a malformed HTTP response")
    }
    let lines = headerText.components(separatedBy: "\r\n")
    let statusParts = lines[0].split(separator: " ")
    guard statusParts.count >= 2, let statusCode = Int(statusParts[1]) else {
        throw TestFailure("Control API returned an invalid status line")
    }
    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
        guard let colon = line.firstIndex(of: ":") else { continue }
        headers[line[..<colon].lowercased()] = line[line.index(after: colon)...]
            .trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
    }
    return ControlAPITestHTTPResult(statusCode: statusCode, headers: headers,
                                    body: Data(data[separator.upperBound...]))
}

private func controlAPIRoundTrip(port: UInt16, request: ControlAPIHTTPRequest) async throws -> ControlAPITestHTTPResult {
    let descriptor = try controlAPIConnect(port: port)
    defer { close(descriptor) }
    var wire = "\(request.method) \(request.target) HTTP/1.1\r\nHost: 127.0.0.1\r\n"
    for key in request.headers.keys.sorted() where key.lowercased() != "host" {
        wire += "\(key): \(request.headers[key] ?? "")\r\n"
    }
    if !request.body.isEmpty {
        wire += "Content-Length: \(request.body.count)\r\n"
    }
    wire += "\r\n"
    try controlAPIWriteAll(Data(wire.utf8) + request.body, descriptor: descriptor)
    controlAPIShutdown(descriptor)
    return try controlAPIReadResponse(descriptor)
}

public func controlAPITests() -> [TestCase] {
    [
        TestCase(name: "control API HTTP parser handles every request fragmentation") {
            let body = Data("{\"frequencyHz\":145500000}".utf8)
            let wire = Data("POST /v1/tune HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(controlAPITestToken)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + body
            for split in 0...wire.count {
                var parser = ControlAPIHTTPParser()
                var requests: [ControlAPIHTTPRequest] = []
                if let request = try parser.append(Data(wire.prefix(split))) { requests.append(request) }
                if split < wire.count, let request = try parser.append(Data(wire.dropFirst(split))) {
                    requests.append(request)
                }
                try expectEqual(requests.count, 1, "split \(split)")
                try expectEqual(requests.first?.method, "POST")
                try expectEqual(requests.first?.target, "/v1/tune")
                try expectEqual(requests.first?.body, body)
                try expectEqual(requests.first?.headers["authorization"], "Bearer \(controlAPITestToken)")
            }
        },
        TestCase(name: "control API HTTP parser rejects malformed and unsupported framing") {
            try expectControlAPIParserError(statusCode: 505, code: "http_version_not_supported", data: Data(
                "GET /v1/status HTTP/1.0\r\nHost: localhost\r\n\r\n".utf8))
            try expectControlAPIParserError(statusCode: 400, code: "invalid_request", data: Data(
                "GET /v1/status HTTP/1.1\r\n\r\n".utf8))
            try expectControlAPIParserError(statusCode: 400, code: "invalid_request", data: Data(
                "GET /v1/status HTTP/1.1\r\nHost: localhost\r\nAuthorization: one\r\nAuthorization: two\r\n\r\n".utf8))
            try expectControlAPIParserError(statusCode: 501, code: "unsupported_transfer_encoding", data: Data(
                "POST /v1/tune HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))
            try expectControlAPIParserError(statusCode: 400, code: "invalid_request", data: Data(
                "POST /v1/tune HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1\r\n\r\n{}".utf8))
            var parser = ControlAPIHTTPParser()
            _ = try parser.append(Data("GET /v1/status HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8))
            do {
                _ = try parser.append(Data())
                throw TestFailure("Pipelined request was accepted")
            } catch let error as ControlAPIRequestError {
                try expectEqual(error.statusCode, 400)
            }
        },
        TestCase(name: "control API enforces header and 16 KiB body limits before buffering bodies") {
            try expectControlAPIParserError(statusCode: 431, code: "headers_too_large", data: Data(
                repeating: 0x61, count: ControlAPIHTTPResponse.maximumHeaderByteCount + 1))
            try expectControlAPIParserError(statusCode: 413, code: "payload_too_large", data: Data(
                "POST /v1/tune HTTP/1.1\r\nHost: localhost\r\nContent-Length: \(ControlAPIHTTPResponse.maximumBodyByteCount + 1)\r\n\r\n".utf8))
        },
        TestCase(name: "control API generates 256-bit tokens and compares them without early byte exits") {
            let first = ControlAPIToken.generate()
            let second = ControlAPIToken.generate()
            try expect(first != second)
            var base64 = first.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
            guard let bytes = Data(base64Encoded: base64) else { throw TestFailure("Generated token is not base64url") }
            try expectEqual(bytes.count, 32)
            try expect(ControlAPIToken.constantTimeEquals(Data("same".utf8), Data("same".utf8)))
            try expect(!ControlAPIToken.constantTimeEquals(Data("same".utf8), Data("diff".utf8)))
            try expect(!ControlAPIToken.constantTimeEquals(Data("short".utf8), Data("longer".utf8)))
            try expect(!ControlAPIToken.constantTimeEquals(Data(), Data(repeating: 0, count: 256)))
        },
        TestCase(name: "control API authenticates before routing and returns structured errors") {
            let handler = FakeControlAPIHandler(state: controlAPITestState())
            let router = try ControlAPIRouter(token: controlAPITestToken)
            for token in [nil, "wrong-token"] {
                let response = await router.handle(controlAPIRequest(method: "GET", target: "/v1/status", token: token),
                                                   handler: handler)
                try expectEqual(response.statusCode, 401)
                try expectEqual(try controlAPIErrorCode(response), "unauthorized")
                try expectEqual(response.headers["WWW-Authenticate"], "Bearer realm=\"ChromaSDR\"")
            }
            let success = await router.handle(controlAPIRequest(method: "GET", target: "/v1/status"), handler: handler)
            try expectEqual(success.statusCode, 200)
            try expectEqual(try JSONDecoder().decode(ControlAPIState.self, from: success.body), controlAPITestState())

            let wrongMethod = await router.handle(controlAPIRequest(method: "POST", target: "/v1/status"), handler: handler)
            try expectEqual(wrongMethod.statusCode, 405)
            try expectEqual(wrongMethod.headers["Allow"], "GET")
            let missing = await router.handle(controlAPIRequest(method: "GET", target: "/v1/missing"), handler: handler)
            try expectEqual(missing.statusCode, 404)
            for target in ["/v1/tx", "/v1/bias-tee", "/v1/script", "/v1/file", "/v1/recording/path"] {
                let response = await router.handle(controlAPIRequest(method: "POST", target: target, body: Data("{}".utf8)),
                                                   handler: handler)
                try expectEqual(response.statusCode, 404, target)
            }
            try expectEqual(handler.recordedCommands().count, 0)
        },
        TestCase(name: "control API status decodes earlier v1 responses without receiver diagnostics") {
            let legacy = """
            {"centerFrequencyHz":100000000,"sampleRateHz":2048000,"demodulationMode":"fm","squelchDBFS":-85,
             "frequencyRangeHz":{"minimumHz":1000000,"maximumHz":2000000000},
             "supportedSampleRatesHz":[2048000],"vfoSlices":[],"isRecordingAudio":false}
            """
            let status = try JSONDecoder().decode(ControlAPIState.self, from: Data(legacy.utf8))
            try expectEqual(status.centerFrequencyHz, 100_000_000)
            try expect(status.deviceTransport == nil && status.readback == nil && status.spectrum == nil)
        },
        TestCase(name: "control API status keeps dial, readback and bounded spectrum distinct") {
            var bins = [Float](repeating: -100, count: 65_536)
            bins[32_768] = -10.5
            bins[32_769] = -10.5
            let slice = SpectrumSlice(binsDBFS: bins, centerFrequency: 100_000_000,
                                      sampleRate: 2_048_000, resolutionBandwidthHz: 31.25)
            let readback = ReceiverReadback(frequencyHz: 100_001_000, sampleRateHz: 2_048_000,
                                            gainDB: -3, bandwidthHz: nil)
            let state = controlAPITestState(readback: readback, spectrum: ControlAPISpectrum(slice, sampleCount: 131_072))
            let router = try ControlAPIRouter(token: controlAPITestToken)
            let response = await router.handle(controlAPIRequest(method: "GET", target: "/v1/status"),
                                               handler: FakeControlAPIHandler(state: state))
            try expectEqual(response.statusCode, 200)
            try expect(response.body.count < ControlAPIClient.maximumResponseByteCount)
            let status = try JSONDecoder().decode(ControlAPIState.self, from: response.body)
            try expectEqual(status.deviceTransport, "rtlSDR")
            try expectEqual(status.centerFrequencyHz, 100_000_000)
            try expectEqual(status.readback, readback)
            try expectEqual(status.spectrum?.sampleCount, 131_072)
            try expectEqual(status.spectrum?.centerFrequencyHz, status.centerFrequencyHz)
            try expectEqual(status.spectrum?.sampleRateHz, status.sampleRateHz)
            try expectEqual(status.spectrum?.peakFrequencyHz, 100_000_000)
            try expectEqual(status.spectrum?.peakDBFS, -10.5)
        },
        TestCase(name: "control API preserves RF input telemetry and tunes past nominal coverage within driver limits") {
            let input = RFPath(id: "q", name: "Direct Q", frequencyRangeHz: 0...28.8e6)
            let observed = ReceiverReadback(frequencyHz: 100e6, sampleRateHz: 2_048_000, gainDB: nil, bandwidthHz: nil, input: input)
            let state = controlAPITestState(readback: observed, tuningLimitsHz: .init(minimumHz: 1, maximumHz: 4e9))
            let body = try ControlAPIHTTPResponse.json(state).body
            let status = try JSONDecoder().decode(ControlAPIState.self, from: body)
            try expectEqual(status.readback?.input, input)
            try expectEqual(status.tuningLimitsHz?.maximumHz, 4e9)
            try ControlAPICommand.tune(frequencyHz: 3e9).validate(against: status)
            do {
                try ControlAPICommand.tune(frequencyHz: 5e9).validate(against: status)
                throw TestFailure("Control API accepted a frequency the driver could not represent")
            } catch let error as ControlAPIRequestError {
                try expectEqual(error.statusCode, 422)
            }
        },
        TestCase(name: "control API status omits invalid readback fields without losing valid values") {
            let partial = ReceiverReadback(frequencyHz: .nan, sampleRateHz: 2_048_000,
                                           gainDB: -.infinity, bandwidthHz: 0)
            let body = try ControlAPIHTTPResponse.json(controlAPITestState(readback: partial)).body
            let status = try JSONDecoder().decode(ControlAPIState.self, from: body)
            try expectEqual(status.readback, ReceiverReadback(frequencyHz: nil, sampleRateHz: 2_048_000,
                                                              gainDB: nil, bandwidthHz: nil))
            let invalid = ReceiverReadback(frequencyHz: nil, sampleRateHz: -1, gainDB: nil, bandwidthHz: .infinity)
            try expect(controlAPITestState(readback: invalid).readback == nil)
        },
        TestCase(name: "control API status rejects invalid or empty spectra") {
            func summary(_ bins: [Float], center: Double = 100_000_000, rate: Double = 2_048_000,
                         count: Int = 2_048) -> ControlAPISpectrum? {
                let slice = SpectrumSlice(binsDBFS: bins, centerFrequency: center, sampleRate: rate,
                                          resolutionBandwidthHz: 1_000)
                return ControlAPISpectrum(slice, sampleCount: count)
            }
            try expect(summary([]) == nil)
            try expect(summary([-10, .nan]) == nil)
            try expect(summary([.infinity]) == nil)
            try expect(summary([-10], center: .nan) == nil)
            try expect(summary([-10], rate: 0) == nil)
            try expect(summary([-10], count: 0) == nil)
        },
        TestCase(name: "control API validates JSON media type, object shape, and direct body limits") {
            let handler = FakeControlAPIHandler(state: controlAPITestState())
            let router = try ControlAPIRouter(token: controlAPITestToken)
            let noType = controlAPIRequest(method: "POST", target: "/v1/tune",
                                           body: Data("{\"frequencyHz\":150000000}".utf8), contentType: nil)
            try expectEqual((await router.handle(noType, handler: handler)).statusCode, 415)
            let wrongType = controlAPIRequest(method: "POST", target: "/v1/tune",
                                              body: Data("{\"frequencyHz\":150000000}".utf8), contentType: "text/plain")
            try expectEqual((await router.handle(wrongType, handler: handler)).statusCode, 415)
            for body in ["not-json", "{}", "{\"frequencyHz\":150000000,\"extra\":1}"] {
                let response = await router.handle(controlAPIRequest(method: "POST", target: "/v1/tune", body: Data(body.utf8)),
                                                   handler: handler)
                try expectEqual(response.statusCode, 400, body)
            }
            let oversized = controlAPIRequest(method: "POST", target: "/v1/tune",
                                              body: Data(repeating: 0x20, count: ControlAPIHTTPResponse.maximumBodyByteCount + 1))
            try expectEqual((await router.handle(oversized, handler: handler)).statusCode, 413)
            try expectEqual(handler.recordedCommands().count, 0)
        },
        TestCase(name: "control API rejects non-finite, unsupported, and out-of-range commands before mutation") {
            let handler = FakeControlAPIHandler(state: controlAPITestState())
            let router = try ControlAPIRouter(token: controlAPITestToken)
            let invalid: [(String, String)] = [
                ("/v1/tune", "{\"frequencyHz\":0}"),
                ("/v1/tune", "{\"frequencyHz\":3000000000}"),
                ("/v1/tune", "{\"frequencyHz\":1e308}"),
                ("/v1/vfo/tune", "{\"frequencyHz\":101024001}"),
                ("/v1/vfo/tune", "{\"frequencyHz\":98975999}"),
                ("/v1/rate", "{\"sampleRateHz\":0}"),
                ("/v1/rate", "{\"sampleRateHz\":1}"),
                ("/v1/rate", "{\"sampleRateHz\":1e308}"),
                ("/v1/squelch", "{\"squelchDBFS\":-111}"),
                ("/v1/squelch", "{\"squelchDBFS\":1}"),
                ("/v1/squelch", "{\"squelchDBFS\":1e308}"),
                ("/v1/mode", "{\"mode\":\"not-a-mode\"}"),
                ("/v1/vfo/select", "{\"vfoID\":\"not-a-uuid\"}"),
                ("/v1/vfo/select", "{\"vfoID\":\"00000000-0000-0000-0000-000000000099\"}"),
            ]
            for (target, body) in invalid {
                let response = await router.handle(controlAPIRequest(method: "POST", target: target, body: Data(body.utf8)),
                                                   handler: handler)
                try expectEqual(response.statusCode, 422, "\(target) \(body)")
                try expectEqual(try controlAPIErrorCode(response), "validation_failed")
            }
            let overflow = await router.handle(controlAPIRequest(method: "POST", target: "/v1/tune",
                                                                 body: Data("{\"frequencyHz\":1e999}".utf8)), handler: handler)
            try expectEqual(overflow.statusCode, 400)

            let offsetHandler = FakeControlAPIHandler(state: controlAPITestState(vfoOffsetHz: 500_000))
            let narrowRate = await router.handle(controlAPIRequest(method: "POST", target: "/v1/rate",
                                                                   body: Data("{\"sampleRateHz\":240000}".utf8)),
                                                 handler: offsetHandler)
            try expectEqual(narrowRate.statusCode, 422)
            try expectEqual(handler.recordedCommands().count, 0)
            try expectEqual(offsetHandler.recordedCommands().count, 0)
        },
        TestCase(name: "control API rejects a supported device rate above two-slice capacity") {
            let initial = controlAPITestState()
            let second = ControlAPIVFOState(id: UUID(), centerFrequencyHz: 100_050_000, mode: .am, squelchDBFS: -90)
            let handler = FakeControlAPIHandler(state: ControlAPIState(
                centerFrequencyHz: initial.centerFrequencyHz, sampleRateHz: initial.sampleRateHz,
                demodulationMode: initial.demodulationMode, squelchDBFS: initial.squelchDBFS,
                frequencyRangeHz: initial.frequencyRangeHz, supportedSampleRatesHz: [2_048_000, 30_720_000],
                vfoSlices: initial.vfoSlices + [second], selectedVFOID: initial.selectedVFOID, isRecordingAudio: false
            ))
            let router = try ControlAPIRouter(token: controlAPITestToken)
            let request = controlAPIRequest(method: "POST", target: "/v1/rate", body: Data("{\"sampleRateHz\":30720000}".utf8))
            let response = await router.handle(request, handler: handler)
            try expectEqual(response.statusCode, 422)
            try expectEqual(try controlAPIErrorCode(response), "validation_failed")
            try expect(handler.recordedCommands().isEmpty)
        },
        TestCase(name: "control API routes every allowed command and enforces recording state") {
            let router = try ControlAPIRouter(token: controlAPITestToken)
            let cases: [(String, String, Bool, ControlAPICommand)] = [
                ("/v1/tune", "{\"frequencyHz\":150000000}", false, .tune(frequencyHz: 150_000_000)),
                ("/v1/vfo/tune", "{\"frequencyHz\":100050000}", false, .tuneVFO(frequencyHz: 100_050_000)),
                ("/v1/mode", "{\"mode\":\"am\"}", false, .mode(.am)),
                ("/v1/rate", "{\"sampleRateHz\":240000}", false, .rate(sampleRateHz: 240_000)),
                ("/v1/squelch", "{\"squelchDBFS\":-110}", false, .squelch(dBFS: -110)),
                ("/v1/vfo/select", "{\"vfoID\":\"\(controlAPITestVFOID.uuidString)\"}", false, .selectVFO(id: controlAPITestVFOID)),
                ("/v1/recording/start", "{}", false, .startRecording),
                ("/v1/recording/stop", "{}", true, .stopRecording),
            ]
            for (target, body, recording, command) in cases {
                let handler = FakeControlAPIHandler(state: controlAPITestState(recording: recording))
                let response = await router.handle(controlAPIRequest(method: "POST", target: target, body: Data(body.utf8)),
                                                   handler: handler)
                try expectEqual(response.statusCode, 200, target)
                try expectEqual(handler.recordedCommands(), [command], target)
            }
            let alreadyRecording = FakeControlAPIHandler(state: controlAPITestState(recording: true))
            let start = await router.handle(controlAPIRequest(method: "POST", target: "/v1/recording/start", body: Data("{}".utf8)),
                                            handler: alreadyRecording)
            try expectEqual(start.statusCode, 409)
            let notRecording = FakeControlAPIHandler(state: controlAPITestState(recording: false))
            let stop = await router.handle(controlAPIRequest(method: "POST", target: "/v1/recording/stop", body: Data("{}".utf8)),
                                           handler: notRecording)
            try expectEqual(stop.statusCode, 409)
        },
        TestCase(name: "control API server is disabled by default and serves authenticated status on loopback") {
            let handler = FakeControlAPIHandler(state: controlAPITestState())
            let server = try ControlAPIServer(handler: handler, port: 0, bearerToken: controlAPITestToken,
                                              requestTimeoutSeconds: 2)
            defer { server.stop() }
            try expect(!server.snapshot.isRunning)
            try expectEqual(server.snapshot.activeConnections, 0)
            let port = try await server.start()
            try expect(port > 0)
            try expectEqual(server.snapshot.host, "127.0.0.1")
            try expectEqual(server.snapshot.port, port)
            try expect(server.snapshot.isRunning)

            let response = try await controlAPIRoundTrip(port: port, request: controlAPIRequest(method: "GET", target: "/v1/status"))
            try expectEqual(response.statusCode, 200)
            try expectEqual(response.headers["content-type"], "application/json; charset=utf-8")
            try expectEqual(try JSONDecoder().decode(ControlAPIState.self, from: response.body), controlAPITestState())
            try await waitForControlAPI("Loopback connection did not close") { server.snapshot.activeConnections == 0 }
            try expect(server.snapshot.completedRequests >= 1)
        },
        TestCase(name: "control API server reports an occupied fixed port and keeps the first listener reachable") {
            let handler = FakeControlAPIHandler(state: controlAPITestState())
            let first = try ControlAPIServer(handler: handler, port: 0, bearerToken: controlAPITestToken)
            defer { first.stop() }
            let port = try await first.start()
            let other = try ControlAPIServer(handler: handler, port: port)
            defer { other.stop() }
            do {
                _ = try await other.start()
                throw TestFailure("Second Control API listener accepted an occupied port")
            } catch NWError.posix(.EADDRINUSE) {}
            try expect(!other.snapshot.isRunning)
            let response = try await controlAPIRoundTrip(port: port, request: controlAPIRequest(method: "GET", target: "/v1/status"))
            try expectEqual(response.statusCode, 200)
        },
        TestCase(name: "control API server bounds concurrent connections and rejects excess work") {
            let handler = FakeControlAPIHandler(state: controlAPITestState())
            let server = try ControlAPIServer(handler: handler, port: 0, bearerToken: controlAPITestToken,
                                              maximumConnections: 1, requestTimeoutSeconds: 3)
            defer { server.stop() }
            let port = try await server.start()
            let silent = try controlAPIConnect(port: port)
            defer { close(silent) }
            try await waitForControlAPI("First connection was not accepted") { server.snapshot.activeConnections == 1 }

            let rejected = try controlAPIConnect(port: port)
            defer { close(rejected) }
            var byte: UInt8 = 0
            try expectEqual(read(rejected, &byte, 1), 0)
            try await waitForControlAPI("Rejected connection was not counted") { server.snapshot.rejectedConnections == 1 }

            close(silent)
            try await waitForControlAPI("Closed connection was not released") { server.snapshot.activeConnections == 0 }
            let accepted = try await controlAPIRoundTrip(port: port, request: controlAPIRequest(method: "GET", target: "/v1/status"))
            try expectEqual(accepted.statusCode, 200)
        },
        TestCase(name: "control API server times out incomplete requests with a structured response") {
            let handler = FakeControlAPIHandler(state: controlAPITestState())
            let server = try ControlAPIServer(handler: handler, port: 0, bearerToken: controlAPITestToken,
                                              requestTimeoutSeconds: 0.1)
            defer { server.stop() }
            let port = try await server.start()
            let descriptor = try controlAPIConnect(port: port)
            defer { close(descriptor) }
            let response = try await Task.detached { try controlAPIReadResponse(descriptor) }.value
            try expectEqual(response.statusCode, 408)
            try expectEqual(try controlAPIErrorCode(response), "request_timeout")
            try await waitForControlAPI("Timeout was not counted") { server.snapshot.timedOutRequests == 1 }
        },
        TestCase(name: "control API server cancels a queued command before returning a timeout") {
            let gate = ControlAPIPerformGate()
            let handler = FakeControlAPIHandler(state: controlAPITestState(), performGate: gate)
            let server = try ControlAPIServer(handler: handler, port: 0, bearerToken: controlAPITestToken,
                                              requestTimeoutSeconds: 0.25)
            defer { server.stop(); gate.release.signal() }
            let port = try await server.start()
            let tune = controlAPIRequest(method: "POST", target: "/v1/tune", body: Data("{\"frequencyHz\":150000000}".utf8))
            let response = try await controlAPIRoundTrip(port: port, request: tune)
            try expectEqual(response.statusCode, 408)
            try expectEqual(try controlAPIErrorCode(response), "request_timeout")
            gate.release.signal()
            try expectEqual(await waitForControlAPIGate(gate.cancelled), true)
            try expect(handler.recordedCommands().isEmpty)
        },
        TestCase(name: "control API server shutdown invalidates stale generations across restart") {
            let gate = ControlAPIPerformGate()
            let handler = FakeControlAPIHandler(state: controlAPITestState(), performGate: gate)
            let server = try ControlAPIServer(handler: handler, port: 0, bearerToken: controlAPITestToken,
                                              requestTimeoutSeconds: 3)
            defer { server.stop(); gate.release.signal() }
            let oldPort = try await server.start()
            let oldConnection = try controlAPIConnect(port: oldPort)
            defer { close(oldConnection) }
            let tune = controlAPIRequest(method: "POST", target: "/v1/tune", body: Data("{\"frequencyHz\":150000000}".utf8))
            try controlAPIWriteAll(Data("POST /v1/tune HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(controlAPITestToken)\r\nContent-Type: application/json\r\nContent-Length: \(tune.body.count)\r\n\r\n".utf8) + tune.body,
                                   descriptor: oldConnection)
            let entered = await waitForControlAPIGate(gate.entered)
            try expect(entered)

            server.stop()
            var byte: UInt8 = 0
            try expectEqual(read(oldConnection, &byte, 1), 0)
            let newPort = try await server.start()
            gate.release.signal()
            try expectEqual(await waitForControlAPIGate(gate.cancelled), true)
            let response = try await controlAPIRoundTrip(port: newPort, request: controlAPIRequest(method: "GET", target: "/v1/status"))
            try expectEqual(response.statusCode, 200)
            try expect(handler.recordedCommands().isEmpty)
        },
    ]
}
