import Darwin
import Foundation

/// A worker owns a new process group. Keep its PID until waitpid under the same
/// lock as cancellation, so Stop cannot target a subsequently reused PID.
final class PythonProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t?
    private var cancelled = false

    func execute(_ request: PythonRequest) async throws -> ScriptExecutionResult {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try self.run(request) })
                }
            }
        } onCancel: {
            self.lock.withLock {
                self.cancelled = true
                if let pid = self.pid { _ = kill(-pid, SIGKILL) }
            }
        }
    }

    private func run(_ request: PythonRequest) throws -> ScriptExecutionResult {
        let file = try makeChannel()
        defer { try? file.close() }
        try file.write(contentsOf: JSONEncoder().encode(request))
        try file.seek(toOffset: 0)
        let child = try lock.withLock {
            if cancelled { throw CancellationError() }
            let child = try spawn(channel: file.fileDescriptor)
            pid = child
            return child
        }
        var info = siginfo_t()
        // Waiting outside the lock lets Stop interrupt blocked CPython code.
        while waitid(P_PID, id_t(child), &info, WEXITED | WNOWAIT) == -1 && errno == EINTR {}
        let status = try lock.withLock {
            defer { pid = nil }
            var status: Int32 = 0
            var result: pid_t
            repeat { result = waitpid(child, &status, 0) } while result == -1 && errno == EINTR
            if cancelled { throw CancellationError() }
            guard result == child else { throw ScriptingError.python("Could not reap Python worker.") }
            return status
        }
        try file.seek(toOffset: 0)
        let data = try file.readToEnd() ?? Data()
        if status == EX_UNAVAILABLE << 8, let error = try? JSONDecoder().decode(ScriptingError.self, from: data) {
            throw error
        }
        guard status == 0 else {
            let signal = status & 0x7f
            let reason = signal == 0 ? "exit code \(status >> 8)" : "signal \(signal)"
            throw ScriptingError.python("Python worker exited unexpectedly (\(reason)).")
        }
        struct Failure: Decodable {
            let pythonError: String?
            let commandError: String?
        }
        let failure = try JSONDecoder().decode(Failure.self, from: data)
        if let message = failure.pythonError { throw ScriptingError.python(message) }
        if let message = failure.commandError { throw ScriptingError.invalidCommand(message) }
        do {
            return try JSONDecoder().decode(ScriptExecutionResult.self, from: data)
        } catch DecodingError.keyNotFound(let key, _) where key.stringValue == "stdout" {
            throw ScriptingError.python("Python worker exited before returning a result.")
        } catch let DecodingError.dataCorrupted(context) {
            throw ScriptingError.invalidCommand(context.debugDescription)
        } catch {
            throw ScriptingError.invalidCommand(String(describing: error))
        }
    }

    private func makeChannel() throws -> FileHandle {
        var name = FileManager.default.temporaryDirectory.appendingPathComponent("chromasdr-python.XXXXXX").path.utf8CString
        let descriptor = name.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress) }
        guard descriptor >= 0 else { throw ScriptingError.initializationFailed }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard name.withUnsafeBufferPointer({ unlink($0.baseAddress) }) == 0 else { throw ScriptingError.initializationFailed }
        return file
    }

    private func spawn(channel: Int32) throws -> pid_t {
        guard CommandLine.arguments.dropFirst().first != PythonScriptEngine.workerArgument else {
            throw ScriptingError.python("Call PythonScriptEngine.runWorkerIfRequested() before starting the host.")
        }
        guard let executable = Bundle.main.executableURL else { throw ScriptingError.initializationFailed }
        func check(_ status: Int32) throws {
            if status != 0 { throw ScriptingError.python("Worker launch failed: \(String(cString: strerror(status)))") }
        }

        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        try check(posix_spawnattr_setpgroup(&attributes, 0))

        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawn_file_actions_adddup2(&actions, channel, 3))
        try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDWR, 0))
        try check(posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDERR_FILENO))

        var child: pid_t = 0
        try executable.path.withCString { path in
            try PythonScriptEngine.workerArgument.withCString { option in
                var args = [UnsafeMutablePointer(mutating: path), UnsafeMutablePointer(mutating: option), nil]
                try check(posix_spawn(&child, path, &actions, &attributes, &args, environ))
            }
        }
        return child
    }
}
