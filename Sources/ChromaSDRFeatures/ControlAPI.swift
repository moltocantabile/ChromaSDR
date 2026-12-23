import ChromaSDRCore
import Foundation

public struct ControlAPIFrequencyRange: Codable, Sendable, Equatable {
    public let minimumHz: Double
    public let maximumHz: Double

    public init(minimumHz: Double, maximumHz: Double) {
        self.minimumHz = minimumHz
        self.maximumHz = maximumHz
    }

    public func contains(_ frequencyHz: Double) -> Bool {
        frequencyHz >= minimumHz && frequencyHz <= maximumHz
    }
}

public struct ControlAPIVFOState: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let centerFrequencyHz: Double
    public let mode: DemodulationMode
    public let squelchDBFS: Double

    public init(id: UUID, centerFrequencyHz: Double, mode: DemodulationMode, squelchDBFS: Double) {
        self.id = id
        self.centerFrequencyHz = centerFrequencyHz
        self.mode = mode
        self.squelchDBFS = squelchDBFS
    }

    public init(_ slice: VFOSliceConfiguration) {
        self.init(id: slice.id, centerFrequencyHz: slice.centerFrequencyHz, mode: slice.mode,
                  squelchDBFS: slice.squelchDBFS)
    }
}

/// A fixed-size summary of the latest display spectrum in this receive session.
public struct ControlAPISpectrum: Codable, Sendable, Equatable {
    public let centerFrequencyHz: Double
    public let sampleRateHz: Double
    public let sampleCount: Int
    public let peakFrequencyHz: Double
    public let peakDBFS: Float

    public init?(_ slice: SpectrumSlice, sampleCount: Int) {
        guard sampleCount > 0, slice.centerFrequency.isFinite,
              slice.sampleRate.isFinite, slice.sampleRate > 0,
              slice.resolutionBandwidthHz.isFinite, slice.resolutionBandwidthHz > 0,
              !slice.binsDBFS.isEmpty else { return nil }
        var peak = 0
        for index in slice.binsDBFS.indices {
            let level = slice.binsDBFS[index]
            guard level.isFinite else { return nil }
            if level > slice.binsDBFS[peak] { peak = index }
        }
        let frequencyHz = slice.frequency(atBin: peak)
        guard frequencyHz.isFinite else { return nil }
        self.centerFrequencyHz = slice.centerFrequency
        self.sampleRateHz = slice.sampleRate
        self.sampleCount = sampleCount
        self.peakFrequencyHz = frequencyHz
        self.peakDBFS = slice.binsDBFS[peak]
    }
}

private extension ReceiverReadback {
    // A bad driver value must not prevent encoding the rest of the status response.
    var controlAPIValue: Self? {
        func validHz(_ value: Double?) -> Double? {
            guard let value, value.isFinite, value > 0 else { return nil }
            return value
        }
        let frequency = validHz(frequencyHz)
        let rate = validHz(sampleRateHz)
        let gain = gainDB.flatMap { $0.isFinite ? $0 : nil }
        let bandwidth = validHz(bandwidthHz)
        let activeInput = input.flatMap { path -> RFPath? in
            let ranges = (path.bandsHz ?? []) + (path.frequencyRangeHz.map { [$0] } ?? [])
            return ranges.allSatisfy { $0.lowerBound.isFinite && $0.upperBound.isFinite } ? path : nil
        }
        guard frequency != nil || rate != nil || gain != nil || bandwidth != nil || activeInput != nil else { return nil }
        return Self(frequencyHz: frequency, sampleRateHz: rate, gainDB: gain, bandwidthHz: bandwidth, input: activeInput)
    }
}

public struct ControlAPIState: Codable, Sendable, Equatable {
    public let centerFrequencyHz: Double
    public let sampleRateHz: Double
    public let demodulationMode: DemodulationMode
    public let squelchDBFS: Double
    public let frequencyRangeHz: ControlAPIFrequencyRange
    /// Numeric driver limits. The active input's reported RF coverage is advisory.
    public let tuningLimitsHz: ControlAPIFrequencyRange?
    public let supportedSampleRatesHz: [Double]
    public let vfoSlices: [ControlAPIVFOState]
    public let selectedVFOID: UUID?
    public let isRecordingAudio: Bool
    // These fields are absent on earlier v1 servers.
    public let paneNumber: Int?
    public let isReceiving: Bool?
    public let deviceTransport: String?
    public let readback: ReceiverReadback?
    public let spectrum: ControlAPISpectrum?

    public init(
        centerFrequencyHz: Double,
        sampleRateHz: Double,
        demodulationMode: DemodulationMode,
        squelchDBFS: Double,
        frequencyRangeHz: ControlAPIFrequencyRange,
        supportedSampleRatesHz: [Double],
        vfoSlices: [ControlAPIVFOState],
        selectedVFOID: UUID?,
        isRecordingAudio: Bool,
        paneNumber: Int? = nil,
        isReceiving: Bool? = nil,
        deviceTransport: String? = nil,
        readback: ReceiverReadback? = nil,
        spectrum: ControlAPISpectrum? = nil,
        tuningLimitsHz: ControlAPIFrequencyRange? = nil
    ) {
        self.centerFrequencyHz = centerFrequencyHz
        self.sampleRateHz = sampleRateHz
        self.demodulationMode = demodulationMode
        self.squelchDBFS = squelchDBFS
        self.frequencyRangeHz = frequencyRangeHz
        self.tuningLimitsHz = tuningLimitsHz
        self.supportedSampleRatesHz = supportedSampleRatesHz
        self.vfoSlices = vfoSlices
        self.selectedVFOID = selectedVFOID
        self.isRecordingAudio = isRecordingAudio
        self.paneNumber = paneNumber
        self.isReceiving = isReceiving
        self.deviceTransport = deviceTransport
        self.readback = readback?.controlAPIValue
        self.spectrum = spectrum
    }
}

public enum ControlAPICommand: Equatable, Sendable {
    case tune(frequencyHz: Double)
    case tuneVFO(frequencyHz: Double)
    case mode(DemodulationMode)
    case rate(sampleRateHz: Double)
    case squelch(dBFS: Double)
    case selectVFO(id: UUID)
    case startRecording
    case stopRecording
}

/// The app adapter owns receiver state. The router validates every command before calling it.
public protocol ControlAPIHandling: Sendable {
    func currentState() async throws -> ControlAPIState
    func perform(_ command: ControlAPICommand) async throws -> ControlAPIState
}

public struct ControlAPIRequestError: Error, Sendable, Equatable {
    public let statusCode: Int
    public let code: String
    public let message: String

    public init(statusCode: Int, code: String, message: String) {
        self.statusCode = statusCode
        self.code = code
        self.message = message
    }
}

public struct ControlAPIHTTPRequest: Sendable, Equatable {
    public let method: String
    public let target: String
    public let headers: [String: String]
    public let body: Data

    public init(method: String, target: String, headers: [String: String], body: Data = Data()) {
        self.method = method
        self.target = target
        self.headers = headers
        self.body = body
    }
}

public struct ControlAPIErrorResponse: Codable, Sendable, Equatable {
    public struct Detail: Codable, Sendable, Equatable {
        public let code: String
        public let message: String

        public init(code: String, message: String) {
            self.code = code
            self.message = message
        }
    }

    public let error: Detail

    public init(code: String, message: String) {
        error = Detail(code: code, message: message)
    }
}

public struct ControlAPIHTTPResponse: Sendable, Equatable {
    public static let maximumBodyByteCount = 16 * 1_024
    public static let maximumHeaderByteCount = 16 * 1_024

    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        var allHeaders = headers
        allHeaders["Content-Type"] = allHeaders["Content-Type"] ?? "application/json; charset=utf-8"
        allHeaders["Content-Length"] = String(body.count)
        allHeaders["Connection"] = "close"
        allHeaders["Cache-Control"] = "no-store"
        allHeaders["X-Content-Type-Options"] = "nosniff"
        self.headers = allHeaders
        self.body = body
    }

    public static func json<T: Encodable>(_ value: T, statusCode: Int = 200) throws -> ControlAPIHTTPResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return ControlAPIHTTPResponse(statusCode: statusCode, body: try encoder.encode(value))
    }

    public static func error(
        statusCode: Int,
        code: String,
        message: String,
        headers: [String: String] = [:]
    ) -> ControlAPIHTTPResponse {
        let body = (try? JSONEncoder().encode(ControlAPIErrorResponse(code: code, message: message))) ?? Data()
        return ControlAPIHTTPResponse(statusCode: statusCode, headers: headers, body: body)
    }

    public func encodedData() -> Data {
        var header = "HTTP/1.1 \(statusCode) \(Self.reasonPhrase(statusCode))\r\n"
        for key in headers.keys.sorted() {
            header += "\(key): \(headers[key] ?? "")\r\n"
        }
        header += "\r\n"
        return Data(header.utf8) + body
    }

    private static func reasonPhrase(_ statusCode: Int) -> String {
        switch statusCode {
        case 200: "OK"
        case 400: "Bad Request"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 408: "Request Timeout"
        case 409: "Conflict"
        case 415: "Unsupported Media Type"
        case 417: "Expectation Failed"
        case 422: "Unprocessable Entity"
        case 431: "Request Header Fields Too Large"
        case 500: "Internal Server Error"
        case 501: "Not Implemented"
        case 503: "Service Unavailable"
        case 505: "HTTP Version Not Supported"
        default: "Unknown"
        }
    }
}

public enum ControlAPIToken {
    public static func generate() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: UInt8.min...UInt8.max, using: &generator) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func constantTimeEquals(_ lhs: Data, _ rhs: Data) -> Bool {
        var difference: UInt8 = 0
        for offset in 0..<max(lhs.count, rhs.count) {
            let left: UInt8 = offset < lhs.count ? lhs[lhs.startIndex + offset] : 0
            let right: UInt8 = offset < rhs.count ? rhs[rhs.startIndex + offset] : 0
            difference |= left ^ right
        }
        return difference == 0 && lhs.count == rhs.count
    }
}

/// Strict incremental HTTP/1.1 parsing for one request per connection.
public struct ControlAPIHTTPParser: Sendable {
    public static let maximumHeaderLineCount = 100

    private var buffer = Data()
    private var finished = false

    public init() {}

    public mutating func append(_ data: Data) throws -> ControlAPIHTTPRequest? {
        guard !finished else {
            throw ControlAPIRequestError(statusCode: 400, code: "invalid_request",
                                         message: "Only one HTTP request per connection is supported.")
        }
        buffer.append(data)
        guard let separator = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            guard buffer.count <= ControlAPIHTTPResponse.maximumHeaderByteCount else {
                throw ControlAPIRequestError(statusCode: 431, code: "headers_too_large",
                                             message: "HTTP headers exceed the 16 KiB limit.")
            }
            return nil
        }
        guard separator.lowerBound <= ControlAPIHTTPResponse.maximumHeaderByteCount else {
            throw ControlAPIRequestError(statusCode: 431, code: "headers_too_large",
                                         message: "HTTP headers exceed the 16 KiB limit.")
        }

        let headerData = buffer[..<separator.lowerBound]
        let parsed = try Self.parseHeaders(headerData)
        let bodyLength = try Self.contentLength(from: parsed.headers)
        let bodyStart = separator.upperBound
        let requestEnd = bodyStart + bodyLength
        guard buffer.count >= requestEnd else { return nil }
        guard buffer.count == requestEnd else {
            throw ControlAPIRequestError(statusCode: 400, code: "invalid_request",
                                         message: "HTTP body length does not match Content-Length.")
        }

        let request = ControlAPIHTTPRequest(
            method: parsed.method,
            target: parsed.target,
            headers: parsed.headers,
            body: Data(buffer[bodyStart..<requestEnd])
        )
        buffer.removeAll(keepingCapacity: true)
        finished = true
        return request
    }

    private struct ParsedHeaders {
        let method: String
        let target: String
        let headers: [String: String]
    }

    private static func parseHeaders(_ data: Data) throws -> ParsedHeaders {
        guard let text = String(data: data, encoding: .utf8) else {
            throw invalid("HTTP headers must be valid UTF-8.")
        }
        let lines = text.components(separatedBy: "\r\n")
        let requestLine = lines[0].components(separatedBy: " ")
        guard requestLine.count == 3, requestLine.allSatisfy({ !$0.isEmpty }) else {
            throw invalid("Malformed HTTP request line.")
        }
        let method = requestLine[0]
        let target = requestLine[1]
        let version = requestLine[2]
        guard isToken(method) else { throw invalid("Invalid HTTP method.") }
        guard target.hasPrefix("/"), target.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7e && $0 != 0x23 }) else {
            throw invalid("Use an origin-form HTTP request target without a fragment.")
        }
        guard version == "HTTP/1.1" else {
            throw ControlAPIRequestError(statusCode: 505, code: "http_version_not_supported",
                                         message: "Only HTTP/1.1 is supported.")
        }
        guard lines.count <= ControlAPIHTTPParser.maximumHeaderLineCount else {
            throw ControlAPIRequestError(statusCode: 431, code: "headers_too_large",
                                         message: "Too many HTTP headers.")
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw invalid("Malformed HTTP header.") }
            let name = String(line[..<colon])
            let rawValue = String(line[line.index(after: colon)...])
            guard isToken(name) else { throw invalid("Invalid HTTP header name.") }
            guard rawValue.utf8.allSatisfy({ $0 == 0x09 || ($0 >= 0x20 && $0 != 0x7f) }) else {
                throw invalid("Invalid HTTP header value.")
            }
            let value = rawValue.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            let key = name.lowercased()
            if ["authorization", "content-length", "host"].contains(key), headers[key] != nil {
                throw invalid("Duplicate \(name) header.")
            }
            if let previous = headers[key] {
                headers[key] = previous + ", " + value
            } else {
                headers[key] = value
            }
        }
        guard let host = headers["host"], !host.isEmpty else {
            throw invalid("HTTP/1.1 requires a Host header.")
        }
        if headers["transfer-encoding"] != nil {
            throw ControlAPIRequestError(statusCode: 501, code: "unsupported_transfer_encoding",
                                         message: "Transfer-Encoding is not supported; send Content-Length.")
        }
        if headers["expect"] != nil {
            throw ControlAPIRequestError(statusCode: 417, code: "expectation_failed",
                                         message: "Expect headers are not supported.")
        }
        return ParsedHeaders(method: method, target: target, headers: headers)
    }

    private static func contentLength(from headers: [String: String]) throws -> Int {
        guard let text = headers["content-length"] else { return 0 }
        guard !text.isEmpty, text.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let length = Int(text) else {
            throw invalid("Content-Length must be a non-negative integer.")
        }
        guard length <= ControlAPIHTTPResponse.maximumBodyByteCount else {
            throw ControlAPIRequestError(statusCode: 413, code: "payload_too_large",
                                         message: "JSON bodies are limited to 16 KiB.")
        }
        return length
    }

    private static func isToken(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { byte in
            if (0x30...0x39).contains(byte) || (0x41...0x5a).contains(byte) || (0x61...0x7a).contains(byte) {
                return true
            }
            return "!#$%&'*+-.^_`|~".utf8.contains(byte)
        }
    }

    private static func invalid(_ message: String) -> ControlAPIRequestError {
        ControlAPIRequestError(statusCode: 400, code: "invalid_request", message: message)
    }
}

public struct ControlAPIRouter: Sendable {
    private let tokenBytes: Data

    public init(token: String) throws {
        guard !token.isEmpty else {
            throw ControlAPIRequestError(statusCode: 500, code: "server_configuration",
                                         message: "The control API bearer token is empty.")
        }
        tokenBytes = Data(token.utf8)
    }

    public func handle(_ request: ControlAPIHTTPRequest, handler: any ControlAPIHandling) async -> ControlAPIHTTPResponse {
        guard isAuthorized(request) else {
            return .error(statusCode: 401, code: "unauthorized", message: "A valid bearer token is required.",
                          headers: ["WWW-Authenticate": "Bearer realm=\"ChromaSDR\""])
        }
        guard let endpoint = Endpoint(target: request.target) else {
            return .error(statusCode: 404, code: "not_found", message: "Unknown control API endpoint.")
        }
        guard request.method == endpoint.method else {
            return .error(statusCode: 405, code: "method_not_allowed",
                          message: "Use \(endpoint.method) for \(endpoint.target).",
                          headers: ["Allow": endpoint.method])
        }

        do {
            if endpoint == .status {
                return try .json(await handler.currentState())
            }
            try validateContentType(request)
            let command = try parseCommand(endpoint, request: request)
            let state = try await handler.currentState()
            try Task.checkCancellation()
            try command.validate(against: state)
            return try .json(await handler.perform(command))
        } catch let error as ControlAPIRequestError {
            return .error(statusCode: error.statusCode, code: error.code, message: error.message)
        } catch is VFOError {
            return .error(statusCode: 422, code: "validation_failed",
                          message: "The command is invalid for the current receiver and VFO state.")
        } catch SDRError.invalidConfiguration(let message) {
            return .error(statusCode: 422, code: "validation_failed", message: message)
        } catch {
            return .error(statusCode: 500, code: "internal_error",
                          message: "The control API could not complete the request.")
        }
    }

    private func isAuthorized(_ request: ControlAPIHTTPRequest) -> Bool {
        guard let authorization = header("authorization", in: request) else { return false }
        let parts = authorization.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return false }
        return ControlAPIToken.constantTimeEquals(Data(parts[1].utf8), tokenBytes)
    }

    private func header(_ name: String, in request: ControlAPIHTTPRequest) -> String? {
        request.headers.first { $0.key.lowercased() == name }?.value
    }

    private enum Endpoint: Equatable {
        case status, tune, tuneVFO, mode, rate, squelch, selectVFO, startRecording, stopRecording

        var target: String {
            switch self {
            case .status: "/v1/status"
            case .tune: "/v1/tune"
            case .tuneVFO: "/v1/vfo/tune"
            case .mode: "/v1/mode"
            case .rate: "/v1/rate"
            case .squelch: "/v1/squelch"
            case .selectVFO: "/v1/vfo/select"
            case .startRecording: "/v1/recording/start"
            case .stopRecording: "/v1/recording/stop"
            }
        }

        var method: String { self == .status ? "GET" : "POST" }

        init?(target: String) {
            switch target {
            case "/v1/status": self = .status
            case "/v1/tune": self = .tune
            case "/v1/vfo/tune": self = .tuneVFO
            case "/v1/mode": self = .mode
            case "/v1/rate": self = .rate
            case "/v1/squelch": self = .squelch
            case "/v1/vfo/select": self = .selectVFO
            case "/v1/recording/start": self = .startRecording
            case "/v1/recording/stop": self = .stopRecording
            default: return nil
            }
        }
    }

    private struct TunePayload: Decodable { let frequencyHz: Double }
    private struct ModePayload: Decodable { let mode: String }
    private struct RatePayload: Decodable { let sampleRateHz: Double }
    private struct SquelchPayload: Decodable { let squelchDBFS: Double }
    private struct SelectVFOPayload: Decodable { let vfoID: String }
    private struct EmptyPayload: Decodable {}

    private func parseCommand(_ endpoint: Endpoint, request: ControlAPIHTTPRequest) throws -> ControlAPICommand {
        switch endpoint {
        case .tune, .tuneVFO:
            let payload: TunePayload = try decode(request, keys: ["frequencyHz"])
            if endpoint == .tuneVFO { return .tuneVFO(frequencyHz: payload.frequencyHz) }
            return .tune(frequencyHz: payload.frequencyHz)
        case .mode:
            let payload: ModePayload = try decode(request, keys: ["mode"])
            guard let mode = DemodulationMode(rawValue: payload.mode) else {
                throw ControlAPIRequestError(statusCode: 422, code: "validation_failed",
                                             message: "Unknown demodulation mode.")
            }
            return .mode(mode)
        case .rate:
            let payload: RatePayload = try decode(request, keys: ["sampleRateHz"])
            return .rate(sampleRateHz: payload.sampleRateHz)
        case .squelch:
            let payload: SquelchPayload = try decode(request, keys: ["squelchDBFS"])
            return .squelch(dBFS: payload.squelchDBFS)
        case .selectVFO:
            let payload: SelectVFOPayload = try decode(request, keys: ["vfoID"])
            guard let id = UUID(uuidString: payload.vfoID) else {
                throw ControlAPIRequestError(statusCode: 422, code: "validation_failed",
                                             message: "vfoID must be a UUID.")
            }
            return .selectVFO(id: id)
        case .startRecording:
            let _: EmptyPayload = try decode(request, keys: [], allowsEmptyBody: true)
            return .startRecording
        case .stopRecording:
            let _: EmptyPayload = try decode(request, keys: [], allowsEmptyBody: true)
            return .stopRecording
        case .status:
            throw ControlAPIRequestError(statusCode: 405, code: "method_not_allowed",
                                         message: "Status is read-only.")
        }
    }

    private func validateContentType(_ request: ControlAPIHTTPRequest) throws {
        guard !request.body.isEmpty else { return }
        guard let contentType = header("content-type", in: request) else {
            throw ControlAPIRequestError(statusCode: 415, code: "unsupported_media_type",
                                         message: "Send Content-Type: application/json.")
        }
        let mediaType = contentType.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespaces).lowercased()
        guard mediaType == "application/json" else {
            throw ControlAPIRequestError(statusCode: 415, code: "unsupported_media_type",
                                         message: "Only application/json request bodies are supported.")
        }
    }

    private func decode<T: Decodable>(
        _ request: ControlAPIHTTPRequest,
        keys: Set<String>,
        allowsEmptyBody: Bool = false
    ) throws -> T {
        let data = request.body.isEmpty ? Data("{}".utf8) : request.body
        guard (request.body.isEmpty ? allowsEmptyBody : true) else {
            throw ControlAPIRequestError(statusCode: 400, code: "invalid_json", message: "A JSON body is required.")
        }
        guard data.count <= ControlAPIHTTPResponse.maximumBodyByteCount else {
            throw ControlAPIRequestError(statusCode: 413, code: "payload_too_large",
                                         message: "JSON bodies are limited to 16 KiB.")
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == keys else {
            throw ControlAPIRequestError(statusCode: 400, code: "invalid_request",
                                         message: "Expected a JSON object with keys: \(keys.sorted().joined(separator: ", ")).")
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw ControlAPIRequestError(statusCode: 400, code: "invalid_json",
                                         message: "The JSON body has missing or invalid values.")
        }
    }
}

extension ControlAPICommand {
    // The adapter repeats this check against the live pane immediately before mutation.
    package func validate(against state: ControlAPIState, capacity: MultiSliceCapacity = MultiSliceCapacity()) throws {
        let limits = state.tuningLimitsHz ?? state.frequencyRangeHz
        switch self {
        case .tune(let frequencyHz):
            guard frequencyHz.isFinite, limits.contains(frequencyHz) else {
                throw validation("Tune frequency must be finite and within the receiver range.")
            }
            let deltaHz = frequencyHz - state.centerFrequencyHz
            for vfo in slices(state) {
                var slice = vfo
                slice.centerFrequencyHz += deltaHz
                try slice.validate(receiverCenterFrequencyHz: frequencyHz, sampleRateHz: state.sampleRateHz)
            }
        case .tuneVFO(let frequencyHz):
            guard frequencyHz.isFinite, limits.contains(frequencyHz) else {
                throw validation("VFO frequency must be finite and within the receiver range.")
            }
            var candidate = try selectedSlice(state)
            candidate.centerFrequencyHz = frequencyHz
            try candidate.validate(receiverCenterFrequencyHz: state.centerFrequencyHz, sampleRateHz: state.sampleRateHz)
        case .rate(let sampleRateHz):
            guard sampleRateHz.isFinite, sampleRateHz > 0, sampleRateHz <= Double(UInt32.max) else {
                throw validation("Sample rate must be finite, positive, and within the 32-bit rate limit.")
            }
            guard state.supportedSampleRatesHz.isEmpty || state.supportedSampleRatesHz.contains(sampleRateHz) else {
                throw validation("Sample rate is not supported by the selected receiver.")
            }
            let currentSlices = slices(state)
            try capacity.validate(sliceCount: currentSlices.count, sampleRateHz: sampleRateHz)
            for vfo in currentSlices {
                try vfo.validate(receiverCenterFrequencyHz: state.centerFrequencyHz, sampleRateHz: sampleRateHz)
            }
        case .mode(let mode):
            var candidate = try selectedSlice(state)
            candidate.mode = mode
            try candidate.validate(receiverCenterFrequencyHz: state.centerFrequencyHz, sampleRateHz: state.sampleRateHz)
        case .squelch(let dBFS):
            guard dBFS.isFinite, (-110...0).contains(dBFS) else {
                throw validation("Squelch must be finite and between -110 and 0 dBFS.")
            }
            var candidate = try selectedSlice(state)
            candidate.squelchDBFS = dBFS
            try candidate.validate(receiverCenterFrequencyHz: state.centerFrequencyHz, sampleRateHz: state.sampleRateHz)
        case .selectVFO(let id):
            let currentSlices = slices(state)
            guard !currentSlices.isEmpty, let selectedID = state.selectedVFOID ?? currentSlices.first?.id else {
                throw ControlAPIRequestError(statusCode: 409, code: "no_selected_vfo",
                                             message: "The receiver has no VFO slice to select.")
            }
            var set = try VFOSet(slices: currentSlices, selectedSliceID: selectedID,
                                 receiverCenterFrequencyHz: state.centerFrequencyHz, sampleRateHz: state.sampleRateHz,
                                 capacity: capacity)
            try set.select(id: id)
        case .startRecording:
            guard !state.isRecordingAudio else {
                throw ControlAPIRequestError(statusCode: 409, code: "recording_already_started",
                                             message: "Audio recording is already running.")
            }
        case .stopRecording:
            guard state.isRecordingAudio else {
                throw ControlAPIRequestError(statusCode: 409, code: "recording_not_running",
                                             message: "Audio recording is not running.")
            }
        }
    }

    private func slices(_ state: ControlAPIState) -> [VFOSliceConfiguration] {
        let slices = state.vfoSlices.map {
            VFOSliceConfiguration(id: $0.id, centerFrequencyHz: $0.centerFrequencyHz,
                                  mode: $0.mode, squelchDBFS: $0.squelchDBFS)
        }
        if slices.isEmpty {
            return [VFOSliceConfiguration(centerFrequencyHz: state.centerFrequencyHz,
                                          mode: state.demodulationMode, squelchDBFS: state.squelchDBFS)]
        }
        return slices
    }

    private func selectedSlice(_ state: ControlAPIState) throws -> VFOSliceConfiguration {
        guard let selectedID = state.selectedVFOID,
              let slice = slices(state).first(where: { $0.id == selectedID }) else {
            throw ControlAPIRequestError(statusCode: 409, code: "no_selected_vfo",
                                         message: "The receiver has no selected VFO slice.")
        }
        return slice
    }

    private func validation(_ message: String) -> ControlAPIRequestError {
        ControlAPIRequestError(statusCode: 422, code: "validation_failed", message: message)
    }
}
