import ChromaSDRScripting
import Foundation

public func scriptingTests() -> [TestCase] {
    [
        TestCase(name: "scripting runtime discovery accepts absolute overrides and both Homebrew layouts") {
            let paths = PythonScriptEngine.runtimePaths(environment: [
                "CHROMASDR_LIBPYTHON": "/custom/libpython.dylib", "HOMEBREW_PREFIX": "/usr/local"
            ])
            try expectEqual(paths.first, "/custom/libpython.dylib")
            try expect(paths[1].hasPrefix("/usr/local/opt/python@"))
            try expect(paths.contains { $0.hasPrefix("/opt/homebrew/opt/python@") })
            try expectEqual(Set(paths).count, paths.count)
            let relative = PythonScriptEngine.runtimePaths(environment: [
                "CHROMASDR_LIBPYTHON": "./libpython.dylib", "HOMEBREW_PREFIX": "brew"
            ])
            try expect(relative.allSatisfy { $0.hasPrefix("/") })
        },
        TestCase(name: "scripting shutdown is idempotent and terminal") {
            try await withEngine { engine in
                _ = try await engine.execute("import chromasdr\nchromasdr.result(1 + 1)", context: .test)
                await engine.shutdown()
                await engine.shutdown()
                do {
                    _ = try await engine.execute("import chromasdr\n1", context: .test)
                    throw TestFailure("Execution after shutdown was accepted")
                } catch let error as ScriptingError {
                    guard case .shutdown = error else { throw TestFailure("Unexpected error: \(error)") }
                }
            }
        },
        TestCase(name: "scripting captures arithmetic stdout and result") {
            try await withEngine { engine in
                let output = try await engine.execute(
                    "import chromasdr\nimport sys\nprint(6 * 7)\nprint('warning', file=sys.stderr)\nchromasdr.result({'answer': 42})",
                    context: .test
                )
                try expectEqual(output.stdout, "42\n")
                try expectEqual(output.stderr, "warning\n")
                try expectEqual(output.resultDescription, "{'answer': 42}")
                try expectEqual(output.commands, [])
            }
        },
        TestCase(name: "scripting injects context without mutating the environment") {
            try await withEngine { engine in
                let context = ScriptContext(
                    devices: ["simulator", "rtl-sdr"],
                    centerFrequencyHz: 146_520_000,
                    sampleRateHz: 2_048_000,
                    spectrumBins: [-90.5, -42.25, -3.5],
                    captureDirectoryPath: "/tmp/chromasdr captures"
                )
                let output = try await engine.execute(
                    """
                    import chromasdr\nassert chromasdr.version == "1.0"
                    assert chromasdr.devices == ["simulator", "rtl-sdr"]
                    assert chromasdr.center_frequency_hz == 146520000.0
                    assert chromasdr.sample_rate_hz == 2048000.0
                    assert chromasdr.spectrum == [-90.5, -42.25, -3.5]
                    assert chromasdr.capture_directory == "/tmp/chromasdr captures"
                    chromasdr.result(sum(chromasdr.spectrum))
                    """,
                    context: context
                )
                try expectEqual(output.resultDescription, "-136.25")
                let isolated = try await engine.execute(
                    "import chromasdr\nchromasdr.submit({'op': 'tune', 'payload': {'center_frequency_hz': 100000000}})\nchromasdr.result(None)",
                    context: context
                )
                try expectEqual(isolated.commands.count, 1)
                let next = try await engine.execute("chromasdr.result(chromasdr.submit)", context: context)
                try expect(next.resultDescription?.contains("function submit") == true)
            }
        },
        TestCase(name: "scripting converts exceptions with stderr and clears error state") {
            try await withEngine { engine in
                do {
                    _ = try await engine.execute("import chromasdr\nraise ValueError('bad frequency')", context: .test)
                    throw TestFailure("Python exception did not fail the execution")
                } catch let error as ScriptingError {
                    guard case .python(let message) = error else { throw TestFailure("Unexpected error: \(error)") }
                    try expect(message.contains("ValueError"), message)
                    try expect(message.contains("bad frequency"), message)
                }
                let output = try await engine.execute("import chromasdr\nimport sys\nprint('recovered')\nprint('note', file=sys.stderr)\nchromasdr.result(1)", context: .test)
                try expectEqual(output.stdout, "recovered\n")
                try expectEqual(output.stderr, "note\n")
                try expectEqual(output.resultDescription, "1")
                let traceback = try await engine.execute(
                    "import chromasdr\nimport traceback\ntry:\n    raise RuntimeError('captured')\nexcept RuntimeError:\n    traceback.print_exc()\nchromasdr.result('after traceback')",
                    context: .test
                )
                try expect(traceback.stderr.contains("RuntimeError: captured"), traceback.stderr)
                try expectEqual(traceback.resultDescription, "after traceback")
            }
        },
        TestCase(name: "scripting round-trips structured commands through Codable") {
            try await withEngine { engine in
                let output = try await engine.execute(
                    """
                    import chromasdr
                    chromasdr.submit({'op': 'tune', 'payload': {'center_frequency_hz': 435000000}})
                    chromasdr.submit({'op': 'set_sample_rate', 'payload': {'sample_rate_hz': 1024000}})
                    chromasdr.submit({'op': 'capture', 'payload': {'duration_seconds': 2.5, 'path': '/tmp/capture.iq'}})
                    """,
                    context: .test
                )
                let expected = [
                    ScriptCommand(op: .tune, payload: ScriptPayload(centerFrequencyHz: 435_000_000)),
                    ScriptCommand(op: .setSampleRate, payload: ScriptPayload(sampleRateHz: 1_024_000)),
                    ScriptCommand(op: .capture, payload: ScriptPayload(durationSeconds: 2.5, path: "/tmp/capture.iq")),
                ]
                try expectEqual(output.commands, expected)
                let data = try JSONEncoder().encode(output.commands)
                try expectEqual(try JSONDecoder().decode([ScriptCommand].self, from: data), expected)
            }
        },
        TestCase(name: "scripting rejects invalid source and invalid commands") {
            try await withEngine { engine in
                do {
                    _ = try await engine.execute("import chromasdr\nif True print('broken')", context: .test)
                    throw TestFailure("Invalid syntax was accepted")
                } catch let error as ScriptingError {
                    guard case .python(let message) = error else { throw TestFailure("Unexpected error: \(error)") }
                    try expect(message.contains("SyntaxError"), message)
                }
                do {
                    _ = try await engine.execute("import chromasdr\nchromasdr.submit({'op': 'unsupported', 'payload': {}})", context: .test)
                    throw TestFailure("Invalid command was accepted")
                } catch let error as ScriptingError {
                    guard case .invalidCommand(let message) = error else { throw TestFailure("Unexpected error: \(error)") }
                    try expect(message.contains("unsupported"), message)
                }
                let recovered = try await engine.execute("import chromasdr\nchromasdr.result('ok')", context: .test)
                try expectEqual(recovered.resultDescription, "ok")
            }
        },
        TestCase(name: "scripting missing library has actionable error") {
            let engine = PythonScriptEngine(libraryPaths: ["/chromasdr/no-such-python.dylib"])
            do {
                _ = try await engine.execute("1 + 1", context: .test)
                throw TestFailure("Missing Python library was accepted")
            } catch let error as ScriptingError {
                guard case .libraryMissing(let paths) = error else { throw TestFailure("Unexpected error: \(error)") }
                try expectEqual(paths, ["/chromasdr/no-such-python.dylib"])
                try expect(error.description.contains("CHROMASDR_LIBPYTHON"), error.description)
            }
            await engine.shutdown()
        },
        TestCase(name: "scripting cancellation reaps looping Python and discards pending commands before rerun") {
            try await withEngine { engine in
                try await checkWorkerStop(engine, shutdown: false)
                let next = try await engine.execute("chromasdr.result('immediate')", context: .test)
                try expectEqual(next.resultDescription, "immediate")
                try expect(next.commands.isEmpty)
            }
        },
        TestCase(name: "scripting shutdown interrupts blocking Python even when it ignores termination") {
            try await withEngine { engine in
                try await checkWorkerStop(engine, shutdown: true)
            }
        },
        TestCase(name: "scripting abnormal worker exit and raw descriptor output leave the app usable") {
            try await withEngine { engine in
                for code in [0, 27] {
                    do {
                        _ = try await engine.execute("import os; os._exit(\(code))", context: .test)
                        throw TestFailure("Worker exit was accepted as a reply")
                    } catch ScriptingError.python {}
                }
                let next = try await engine.execute("""
                    import os, sys
                    os.write(1, b'raw bytes')
                    print("ok")
                    print("unicode \u{03C0}", file=sys.stderr)
                    chromasdr.result("hello")
                    """, context: .test)
                try expectEqual(next.stdout, "ok\n")
                try expectEqual(next.stderr, "unicode \u{03C0}\n")
                try expectEqual(next.resultDescription, "hello")
            }
        },
        TestCase(name: "scripting concurrent executions have independent namespaces") {
            try await withEngine { engine in
                async let first = engine.execute("import chromasdr\nchromasdr.result(1)", context: .test)
                async let second = engine.execute("import chromasdr\nchromasdr.result(2)", context: .test)
                let results = try await [first, second]
                try expectEqual(results.map(\.resultDescription), ["1", "2"])
            }
        },
    ]
}

private func checkWorkerStop(_ engine: PythonScriptEngine, shutdown: Bool) async throws {
    let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: marker) }
    let context = ScriptContext(devices: [], centerFrequencyHz: 0, sampleRateHz: 0,
                                spectrumBins: [], captureDirectoryPath: marker.path)
    let source = """
    import os, signal, subprocess, time
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    child = subprocess.Popen(["/bin/sleep", "12"])
    chromasdr.submit({'op':'tune','payload':{'center_frequency_hz':123456}})
    with open(chromasdr.capture_directory, 'w') as f:
        print(os.getpid(), child.pid, file=f)
    deadline = time.monotonic() + 12
    while time.monotonic() < deadline:
        \(shutdown ? "time.sleep(12)" : "pass")
    """
    let task = Task { try await engine.execute(source, context: context) }
    defer { task.cancel() }
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    var pids: [pid_t] = []
    while pids.count != 2, ContinuousClock.now < deadline {
        if let content = try? String(contentsOf: marker, encoding: .utf8) {
            pids = content.split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
        }
        try await Task.sleep(for: .milliseconds(10))
    }
    guard pids.count == 2, pids.allSatisfy({ $0 > 1 && $0 != getpid() }) else {
        throw TestFailure("Expected an isolated Python worker and its child")
    }
    let start = ContinuousClock.now
    if shutdown { await engine.shutdown() } else { task.cancel() }
    do {
        _ = try await task.value
        throw TestFailure("Cancelled Python returned pending commands")
    } catch is CancellationError {}
    try expect(ContinuousClock.now - start < .seconds(2))
    try expect(kill(pids[0], 0) == -1 && errno == ESRCH, "Python worker was still running")
    // An orphaned child may briefly be visible before launchd reaps it.
    while kill(pids[1], 0) == 0, ContinuousClock.now - start < .seconds(2) {
        try await Task.sleep(for: .milliseconds(10))
    }
    try expect(kill(pids[1], 0) == -1 && errno == ESRCH, "Python subprocess was still running")
}

private func withEngine(_ body: (PythonScriptEngine) async throws -> Void) async throws {
    let engine = PythonScriptEngine()
    do {
        try await body(engine)
    } catch {
        await engine.shutdown()
        throw error
    }
    await engine.shutdown()
}

private extension ScriptContext {
    static let test = ScriptContext(
        devices: ["simulator"],
        centerFrequencyHz: 100_000_000,
        sampleRateHz: 2_048_000,
        spectrumBins: [-100, -50],
        captureDirectoryPath: "/tmp"
    )
}
