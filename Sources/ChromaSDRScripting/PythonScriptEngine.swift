import Darwin
import Foundation

public enum ScriptingError: Error, Codable, Equatable, CustomStringConvertible, Sendable {
    case libraryMissing(paths: [String])
    case symbolMissing(String)
    case initializationFailed
    case python(String)
    case invalidCommand(String)
    case shutdown

    public var description: String {
        switch self {
        case .libraryMissing(let paths):
            "Python runtime not found. Install Python 3.11–3.15 or set CHROMASDR_LIBPYTHON. Searched: \(paths.joined(separator: ", "))"
        case .symbolMissing(let symbol):
            "The selected Python runtime does not export \(symbol)."
        case .initializationFailed:
            "Python could not be initialized."
        case .python(let message):
            "Python error: \(message)"
        case .invalidCommand(let message):
            "Invalid chromasdr.submit command: \(message)"
        case .shutdown:
            "The Python scripting engine has been shut down."
        }
    }
}

public struct ScriptContext: Codable, Sendable {
    public let devices: [String]
    public let centerFrequencyHz: Double
    public let sampleRateHz: Double
    public let spectrumBins: [Float]
    public let captureDirectoryPath: String

    public init(
        devices: [String],
        centerFrequencyHz: Double,
        sampleRateHz: Double,
        spectrumBins: [Float],
        captureDirectoryPath: String
    ) {
        self.devices = devices
        self.centerFrequencyHz = centerFrequencyHz
        self.sampleRateHz = sampleRateHz
        self.spectrumBins = spectrumBins
        self.captureDirectoryPath = captureDirectoryPath
    }
}

public struct ScriptExecutionResult: Decodable, Sendable {
    public let stdout: String
    public let stderr: String
    public let resultDescription: String?
    public let commands: [ScriptCommand]
}

public actor PythonScriptEngine {
    public static let defaultPaths = runtimePaths(environment: ProcessInfo.processInfo.environment)

    package static func runtimePaths(environment: [String: String]) -> [String] {
        var paths = [String]()
        if let explicit = environment["CHROMASDR_LIBPYTHON"], explicit.hasPrefix("/") {
            paths.append(explicit)
        }
        let prefixes = [environment["HOMEBREW_PREFIX"], "/opt/homebrew", "/usr/local"]
        for prefix in prefixes.compactMap({ $0 }) where prefix.hasPrefix("/") {
            for version in ["3.15", "3.14", "3.13", "3.12", "3.11"] {
                let path = "\(prefix)/opt/python@\(version)/Frameworks/Python.framework/Versions/\(version)/Python"
                if !paths.contains(path) { paths.append(path) }
            }
        }
        let system = "/Library/Frameworks/Python.framework/Versions/Current/Python"
        if !paths.contains(system) { paths.append(system) }
        return paths
    }

    private let libraryPaths: [String]
    private var isShutdown = false
    private var runs: [UUID: Task<ScriptExecutionResult, Error>] = [:]

    public init(libraryPaths: [String] = PythonScriptEngine.defaultPaths) {
        self.libraryPaths = libraryPaths
    }

    public func execute(_ source: String, context: ScriptContext) async throws -> ScriptExecutionResult {
        guard !isShutdown else { throw ScriptingError.shutdown }
        try Task.checkCancellation()
        let id = UUID()
        let request = PythonRequest(source: source, context: context, paths: libraryPaths)
        let task = Task { try await PythonProcess().execute(request) }
        runs[id] = task
        defer { runs[id] = nil }
        return try await withTaskCancellationHandler {
            let output = try await task.value
            try Task.checkCancellation()
            return output
        } onCancel: {
            task.cancel()
        }
    }

    public func shutdown() async {
        isShutdown = true
        let active = runs.values
        for task in active { task.cancel() }
        for task in active { _ = await task.result }
    }
}

struct PythonRequest: Codable, Sendable {
    let source: String
    let context: ScriptContext
    let paths: [String]
}

// The worker reads and writes one private, unlinked descriptor. User output,
// including print(), os.write(1, ...) and native extensions, cannot frame a reply.
extension PythonScriptEngine {
    static let workerArgument = "--chromasdr-python-worker"

    /// Call before starting the host application, including in the test executable.
    public nonisolated static func runWorkerIfRequested() {
        guard CommandLine.arguments.dropFirst().first == workerArgument else { return }
        let owner = getppid()
        var channel = stat()
        guard owner > 1, getpgrp() == getpid(), fstat(3, &channel) == 0, channel.st_nlink == 0,
              channel.st_mode & S_IFMT == S_IFREG else { _exit(EX_USAGE) }
        // Cover an abrupt host exit even if AppKit never delivers willTerminate.
        let parent = DispatchSource.makeProcessSource(identifier: owner, eventMask: .exit, queue: .global())
        parent.setEventHandler { _ = kill(0, SIGKILL) }
        parent.activate()
        guard getppid() == owner else { _exit(EX_UNAVAILABLE) }
        let file = FileHandle(fileDescriptor: 3, closeOnDealloc: false)
        do {
            let input = try file.readToEnd() ?? Data()
            let request = try JSONDecoder().decode(PythonRequest.self, from: input)
            try file.seek(toOffset: 0)
            try withExtendedLifetime(parent) { try runPython(paths: request.paths) }
            _exit(0)
        } catch {
            let issue = error as? ScriptingError ?? .initializationFailed
            try? file.truncate(atOffset: 0)
            try? file.seek(toOffset: 0)
            if let bytes = try? JSONEncoder().encode(issue) { try? file.write(contentsOf: bytes) }
            _exit(EX_UNAVAILABLE)
        }
    }

    private nonisolated static func runPython(paths: [String]) throws {
        let library = paths.lazy.filter { $0.hasPrefix("/") }.compactMap { dlopen($0, RTLD_NOW | RTLD_GLOBAL) }.first
        guard let library else { throw ScriptingError.libraryMissing(paths: paths) }
        guard let initialize = dlsym(library, "Py_Initialize") else { throw ScriptingError.symbolMissing("Py_Initialize") }
        guard let run = dlsym(library, "PyRun_SimpleStringFlags") else { throw ScriptingError.symbolMissing("PyRun_SimpleStringFlags") }
        typealias Initialize = @convention(c) () -> Void
        typealias Run = @convention(c) (UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Int32

        unsafeBitCast(initialize, to: Initialize.self)()
        guard unsafeBitCast(run, to: Run.self)(bridge, nil) == 0 else { throw ScriptingError.initializationFailed }
    }

    private static let bridge = #"""
    import contextlib, io, json, os, sys, traceback, types

    def execute(request):
        context = request['context']
        radio = types.ModuleType("chromasdr")
        sys.modules["chromasdr"] = radio
        radio.version = "1.0"
        radio.devices = context["devices"]
        radio.center_frequency_hz = context["centerFrequencyHz"]
        radio.sample_rate_hz = context["sampleRateHz"]
        radio.spectrum = context["spectrumBins"]
        radio.capture_directory = context["captureDirectoryPath"]
        commands = []
        result_value = None
        def submit(payload):
            if not isinstance(payload, dict):
                raise TypeError("submit() requires a dict")
            commands.append(payload)
        def result(value):
            nonlocal result_value
            result_value = str(value)
        submit.__qualname__ = "submit"
        result.__qualname__ = "result"
        radio.submit = submit
        radio.result = result
        namespace = {"__name__": "_chromasdr_user_script", "chromasdr": radio}
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            try:
                exec(compile(request["source"], "<ChromaSDR>", "exec"), namespace)
            except BaseException:
                return {"pythonError": out.getvalue() + err.getvalue() + traceback.format_exc()}
        return {"stdout": out.getvalue(), "stderr": err.getvalue(),
                "resultDescription": result_value, "commands": commands}

    os.set_inheritable(3, False)
    with os.fdopen(3, "r+b", closefd=False) as stream:
        response = execute(json.load(stream))
        try:
            payload = json.dumps(response, allow_nan=False)
        except (ValueError, TypeError) as exc:
            payload = json.dumps({"commandError": str(exc)})
        stream.seek(0)
        stream.truncate()
        stream.write(payload.encode("utf-8"))
    """#
}
