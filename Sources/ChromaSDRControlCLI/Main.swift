import ChromaSDRCore
import ChromaSDRFeatures
import Darwin
import Foundation

@main
struct ChromaSDRControlCLI {
    private static let help = """
    Usage: ChromaSDRControlCLI [options] <command> [arguments]

    Control the active receiver through ChromaSDR's localhost Control API.

    Options:
      --host HOST           Loopback host: 127.0.0.1 or localhost (default: 127.0.0.1)
      --port PORT           Control API port (default: \(ControlAPIServer.defaultPort))
      --token-file PATH     Read the bearer token from a UTF-8 file
      --help, -h            Show this help

    The token comes from CHROMASDR_TOKEN or --token-file. A token file takes
    precedence; surrounding whitespace is ignored. There is no --token argument.
    Token files must be regular UTF-8 files of at most 4 KiB.

    Commands:
      status                         Read the active receiver state
      tune FREQUENCY_HZ              Retune the receiver, preserving slice offsets
      vfo-tune FREQUENCY_HZ          Tune only the selected slice within the current span
      mode MODE                      Set fm, wfm, am, sam, dsb, usb, lsb, cw, or raw
      rate SAMPLE_RATE_HZ            Set the receiver sample rate
      squelch DBFS                   Set squelch in dBFS
      select VFO_UUID                Select a VFO slice
      record-start                   Start audio WAV recording
      record-stop                    Stop audio WAV recording

    Successful commands print one JSON object on stdout. Errors are JSON on
    stderr. Exit status is 0 for success or help, 1 for request/runtime failures,
    and 2 for invalid usage or configuration.
    """

    static func main() async {
        do {
            guard let options = try parseArguments(Array(CommandLine.arguments.dropFirst())) else {
                print(help)
                exit(0)
            }
            guard let command = options.command else {
                throw CLIError(code: "missing_command", message: "A command is required. Use --help for usage.")
            }
            let token = try resolveToken(options.tokenFile)
            var components = URLComponents()
            components.scheme = "http"
            components.host = options.host
            components.port = options.port
            guard let endpoint = components.url else {
                throw ControlAPIClientError.invalidEndpoint
            }
            let client = try ControlAPIClient(endpoint: endpoint, token: token)
            let state = try await execute(command, arguments: options.arguments, client: client)
            try writeJSON(state, to: .standardOutput)
            exit(0)
        } catch let error as ControlAPIClientError {
            writeFailure(CLIError(error: error))
            exit(error.isUsageError ? 2 : 1)
        } catch let error as CLIError {
            writeFailure(error)
            exit(error.isUsageError ? 2 : 1)
        } catch {
            writeFailure(CLIError(code: "runtime_error", message: error.localizedDescription))
            exit(1)
        }
    }

    private struct Options {
        var host = ControlAPIServer.loopbackHost
        var port = Int(ControlAPIServer.defaultPort)
        var tokenFile: String?
        var command: Command?
        var arguments: [String] = []
    }

    private enum Command: String {
        case status, tune, mode, rate, squelch, select
        case tuneVFO = "vfo-tune"
        case recordStart = "record-start"
        case recordStop = "record-stop"
    }

    private struct CLIError: Error, LocalizedError {
        let code: String
        let message: String
        var statusCode: Int?
        var isUsageError = true

        init(code: String, message: String, isUsageError: Bool = true) {
            self.code = code
            self.message = message
            self.isUsageError = isUsageError
        }

        init(error: ControlAPIClientError) {
            switch error {
            case .invalidEndpoint:
                self.init(code: "invalid_endpoint", message: error.localizedDescription)
            case .invalidToken:
                self.init(code: "invalid_token", message: error.localizedDescription)
            case .invalidTimeout:
                self.init(code: "invalid_timeout", message: error.localizedDescription)
            case .encodingFailed:
                self.init(code: "encoding_failed", message: error.localizedDescription, isUsageError: false)
            case .server(let statusCode, let code, let message):
                self.init(code: code, message: message, isUsageError: false)
                self.statusCode = statusCode
            case .transport(let message):
                self.init(code: "transport_error", message: message, isUsageError: false)
            case .timedOut:
                self.init(code: "request_timeout", message: error.localizedDescription, isUsageError: false)
            case .invalidResponse:
                self.init(code: "invalid_response", message: error.localizedDescription, isUsageError: false)
            case .responseTooLarge:
                self.init(code: "response_too_large", message: error.localizedDescription, isUsageError: false)
            }
        }

        var errorDescription: String? { message }
    }

    private static func parseArguments(_ arguments: [String]) throws -> Options? {
        var options = Options()
        var positionals: [String] = []
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--help", "-h":
                return nil
            case "--host", "--port", "--token-file":
                guard index + 1 < arguments.count else {
                    throw CLIError(code: "missing_option_value", message: "Missing value for \(argument).")
                }
                let value = arguments[index + 1]
                switch argument {
                case "--host":
                    options.host = value
                case "--port":
                    guard let port = UInt16(value), port > 0 else {
                        throw CLIError(code: "invalid_port", message: "--port must be an integer from 1 through 65535.")
                    }
                    options.port = Int(port)
                case "--token-file":
                    guard !value.isEmpty else {
                        throw CLIError(code: "invalid_token_file", message: "--token-file requires a path.")
                    }
                    options.tokenFile = value
                default:
                    break
                }
                index += 2
            default:
                guard !argument.hasPrefix("--") else {
                    throw CLIError(code: "unknown_option", message: "Unknown option. Use --help for usage.")
                }
                positionals.append(argument)
                index += 1
            }
        }
        guard let rawCommand = positionals.first else {
            throw CLIError(code: "missing_command", message: "A command is required. Use --help for usage.")
        }
        guard let command = Command(rawValue: rawCommand) else {
            throw CLIError(code: "unknown_command", message: "Unknown command. Use --help for usage.")
        }
        options.command = command
        options.arguments = Array(positionals.dropFirst())
        return options
    }

    private static func resolveToken(_ tokenFile: String?) throws -> String {
        if let tokenFile {
            let data = try readTokenFile(tokenFile)
            guard let text = String(data: data, encoding: .utf8) else {
                throw CLIError(code: "token_file_error", message: "The token file is not valid UTF-8.")
            }
            let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else {
                throw CLIError(code: "empty_token_file", message: "The token file is empty.")
            }
            return token
        }
        guard let token = ProcessInfo.processInfo.environment["CHROMASDR_TOKEN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
            throw CLIError(code: "missing_token", message: "Set CHROMASDR_TOKEN or use --token-file.")
        }
        return token
    }

    private static let maximumTokenFileByteCount = 4 * 1_024

    private static func readTokenFile(_ path: String) throws -> Data {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw CLIError(code: "token_file_error", message: "Could not open the token file.")
        }
        defer { close(descriptor) }

        var information = stat()
        guard fstat(descriptor, &information) == 0, (information.st_mode & S_IFMT) == S_IFREG else {
            throw CLIError(code: "invalid_token_file", message: "The token path must be a regular file.")
        }
        guard information.st_size <= off_t(maximumTokenFileByteCount) else {
            throw CLIError(code: "token_file_too_large", message: "The token file must be 4 KiB or smaller.")
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_097)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count > 0 {
                data.append(contentsOf: buffer.prefix(count))
                guard data.count <= maximumTokenFileByteCount else {
                    throw CLIError(code: "token_file_too_large", message: "The token file must be 4 KiB or smaller.")
                }
            } else if count == 0 {
                return data
            } else if errno != EINTR {
                throw CLIError(code: "token_file_error", message: "Could not read the token file.")
            }
        }
    }

    private static func execute(
        _ command: Command,
        arguments: [String],
        client: ControlAPIClient
    ) async throws -> ControlAPIState {
        switch command {
        case .status:
            try requireArguments(arguments, count: 0, for: command)
            return try await client.status()
        case .tune, .tuneVFO:
            let values = try requireArguments(arguments, count: 1, for: command)
            let frequencyHz = try finiteDouble(values[0], name: "frequency")
            if command == .tuneVFO { return try await client.perform(.tuneVFO(frequencyHz: frequencyHz)) }
            return try await client.perform(.tune(frequencyHz: frequencyHz))
        case .mode:
            let values = try requireArguments(arguments, count: 1, for: command)
            guard let mode = DemodulationMode(rawValue: values[0].lowercased()) else {
                throw invalidValue("mode", for: command)
            }
            return try await client.perform(.mode(mode))
        case .rate:
            let values = try requireArguments(arguments, count: 1, for: command)
            let sampleRateHz = try finiteDouble(values[0], name: "sample rate")
            guard sampleRateHz > 0 else { throw invalidValue("sample rate", for: command) }
            return try await client.perform(.rate(sampleRateHz: sampleRateHz))
        case .squelch:
            let values = try requireArguments(arguments, count: 1, for: command)
            let squelchDBFS = try finiteDouble(values[0], name: "squelch")
            return try await client.perform(.squelch(dBFS: squelchDBFS))
        case .select:
            let values = try requireArguments(arguments, count: 1, for: command)
            guard let id = UUID(uuidString: values[0]) else { throw invalidValue("VFO UUID", for: command) }
            return try await client.perform(.selectVFO(id: id))
        case .recordStart:
            try requireArguments(arguments, count: 0, for: command)
            return try await client.perform(.startRecording)
        case .recordStop:
            try requireArguments(arguments, count: 0, for: command)
            return try await client.perform(.stopRecording)
        }
    }

    @discardableResult
    private static func requireArguments(_ arguments: [String], count: Int, for command: Command) throws -> [String] {
        guard arguments.count == count else {
            throw CLIError(code: "invalid_arguments",
                           message: "\(command.rawValue) expects \(count) argument\(count == 1 ? "" : "s").")
        }
        return arguments
    }

    private static func finiteDouble(_ value: String, name: String) throws -> Double {
        guard let number = Double(value), number.isFinite else {
            throw CLIError(code: "invalid_number", message: "The \(name) must be a finite number.")
        }
        return number
    }

    private static func invalidValue(_ name: String, for command: Command) -> CLIError {
        CLIError(code: "invalid_argument", message: "Invalid \(name) for \(command.rawValue).")
    }

    private static func writeJSON<T: Encodable>(_ value: T, to handle: FileHandle) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        handle.write(data)
    }

    private static func writeFailure(_ error: CLIError) {
        struct Failure: Encodable {
            struct Detail: Encodable {
                let code: String
                let message: String
                let statusCode: Int?
            }
            let error: Detail
        }
        let failure = Failure(error: .init(code: error.code, message: error.message, statusCode: error.statusCode))
        do {
            try writeJSON(failure, to: .standardError)
        } catch {
            fputs("ChromaSDRControlCLI: request failed\n", stderr)
        }
    }
}

private extension ControlAPIClientError {
    var isUsageError: Bool {
        switch self {
        case .invalidEndpoint, .invalidToken, .invalidTimeout: true
        case .encodingFailed, .server, .transport, .timedOut, .invalidResponse, .responseTooLarge: false
    }
}
}
