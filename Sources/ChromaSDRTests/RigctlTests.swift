import ChromaSDRCore
import ChromaSDRFeatures
import Darwin
import Foundation
import Network

private actor FakeRigctlHandler: RigctlHandling {
    private var state: RigctlReceiverState
    private var commands: [RigctlCommand] = []
    private var failsNextCommand = false

    init(state: RigctlReceiverState) {
        self.state = state
    }

    func currentState() async throws -> RigctlReceiverState {
        state
    }

    func perform(_ command: RigctlCommand) async throws -> RigctlReceiverState {
        commands.append(command)
        if failsNextCommand {
            failsNextCommand = false
            throw TestFailure("Injected receiver failure")
        }
        switch command {
        case .setFrequencyHz(let frequencyHz):
            state.frequencyHz = frequencyHz
        case .setMode(let mode, let passbandHz):
            state.mode = mode
            if let passbandHz { state.passbandHz = passbandHz }
        case .setVFO(let vfo):
            if vfo == "VFOA" || vfo == "VFOB" { state.vfo = vfo }
        case .setSquelchDBFS(let squelchDBFS):
            state.squelchDBFS = squelchDBFS
        }
        return state
    }

    func recordedCommands() -> [RigctlCommand] {
        commands
    }

    func failNextCommand() {
        failsNextCommand = true
    }
}

private actor BlockingRigctlHandler: RigctlHandling {
    private let state: RigctlReceiverState
    private var entered = false
    private var cancelled = false

    init(state: RigctlReceiverState) {
        self.state = state
    }

    func currentState() async throws -> RigctlReceiverState {
        state
    }

    func perform(_ command: RigctlCommand) async throws -> RigctlReceiverState {
        entered = true
        do {
            try await Task.sleep(for: .seconds(60))
        } catch {
            cancelled = true
            throw error
        }
        return state
    }

    func hasEntered() -> Bool { entered }
    func wasCancelled() -> Bool { cancelled }
}

private func rigctlTestState() -> RigctlReceiverState {
    RigctlReceiverState(
        frequencyHz: 100_000_000,
        mode: .fm,
        passbandHz: 12_000,
        vfo: "VFOA",
        squelchDBFS: -85
    )
}

private func rigctlConnect(port: UInt16) throws -> Int32 {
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

private func rigctlWriteAll(_ data: Data, descriptor: Int32) throws {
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

private func rigctlReadLine(_ descriptor: Int32) throws -> String? {
    var bytes: [UInt8] = []
    while true {
        var byte: UInt8 = 0
        let count = read(descriptor, &byte, 1)
        if count == 1 {
            if byte == 0x0A { return String(decoding: bytes, as: UTF8.self) }
            bytes.append(byte)
            guard bytes.count <= RigctlLineParser.maximumReadBytes else {
                throw TestFailure("rigctld response line exceeded the test bound")
            }
        } else if count == 0 {
            guard bytes.isEmpty else { throw TestFailure("rigctld closed inside a response line") }
            return nil
        } else if errno == EINTR {
            continue
        } else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

private func rigctlReadLines(_ descriptor: Int32, count: Int) throws -> [String] {
    var lines: [String] = []
    for _ in 0..<count {
        guard let line = try rigctlReadLine(descriptor) else {
            throw TestFailure("rigctld closed after \(lines.count) of \(count) response lines")
        }
        lines.append(line)
    }
    return lines
}

private func rigctlReadThroughRPRT(_ descriptor: Int32) throws -> [String] {
    var lines: [String] = []
    for _ in 0..<100 {
        guard let line = try rigctlReadLine(descriptor) else {
            throw TestFailure("rigctld closed before RPRT")
        }
        lines.append(line)
        if line.hasPrefix("RPRT ") { return lines }
    }
    throw TestFailure("rigctld response had no RPRT terminator")
}

private func rigctlCommand(port: UInt16, command: String, responseLineCount: Int = 1) async throws -> [String] {
    let descriptor = try rigctlConnect(port: port)
    defer { close(descriptor) }
    try rigctlWriteAll(Data((command + "\n").utf8), descriptor: descriptor)
    return try rigctlReadLines(descriptor, count: responseLineCount)
}

private func rigctlWait(
    _ message: String,
    condition: @escaping @Sendable () -> Bool
) async throws {
    for _ in 0..<2_000 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(1))
    }
    throw TestFailure(message)
}

private func rigctlWaitAsync(
    _ message: String,
    condition: @escaping @Sendable () async -> Bool
) async throws {
    for _ in 0..<2_000 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(1))
    }
    throw TestFailure(message)
}

private func expectRigctlParserError(
    _ expected: RigctlProtocolError,
    maximumLineBytes: Int = RigctlLineParser.defaultMaximumLineBytes,
    maximumReadBytes: Int = RigctlLineParser.maximumReadBytes,
    endOfStream: Bool = false,
    data: Data
) throws {
    do {
        var parser = RigctlLineParser(
            maximumLineBytes: maximumLineBytes,
            maximumReadBytes: maximumReadBytes
        )
        _ = try parser.append(data, endOfStream: endOfStream)
        throw TestFailure("Expected rigctld parser error \(expected)")
    } catch let error as RigctlProtocolError {
        try expectEqual(error, expected)
    }
}

private func runHamlib(_ executable: String, port: UInt16, commands: [String]) async throws -> [String] {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = ["-m", "2", "-r", "127.0.0.1:\(port)"] + commands
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    process.standardInput = FileHandle.nullDevice
    try process.run()
    defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
    let deadline = ContinuousClock.now + .seconds(10)
    while process.isRunning {
        guard ContinuousClock.now < deadline else { throw TestFailure("Hamlib timed out") }
        try await Task.sleep(for: .milliseconds(10))
    }
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    try expectEqual(process.terminationStatus, 0, text)
    return text.split(whereSeparator: \.isNewline).map(String.init)
}

public func rigctlTests() -> [TestCase] {
    var tests = [
        TestCase(name: "rigctld line parser handles every fragmentation and CRLF") {
            let wire = Data("\n\\set_freq 145500000\r\n\\get_mode\nq\n".utf8)
            for split in 0...wire.count {
                var parser = RigctlLineParser()
                var lines: [String] = []
                lines += try parser.append(Data(wire.prefix(split)))
                lines += try parser.append(Data(wire.dropFirst(split)))
                try expectEqual(lines, ["\\set_freq 145500000", "\\get_mode", "q"], "split \(split)")
                try expectEqual(parser.bufferedByteCount, 0)
            }
            var parser = RigctlLineParser()
            let lines = try parser.append(Data("  \\get_level\tVFOA\tSQL  \r\n".utf8))
            try expectEqual(lines, ["\\get_level\tVFOA\tSQL"])
        },
        TestCase(name: "rigctld line parser enforces read line encoding and EOF limits") {
            try expectRigctlParserError(
                .lineTooLong,
                maximumLineBytes: 8,
                maximumReadBytes: 16,
                data: Data("123456789".utf8)
            )
            try expectRigctlParserError(
                .bufferLimit,
                maximumLineBytes: 8,
                maximumReadBytes: 16,
                data: Data(repeating: 0x61, count: 17)
            )
            try expectRigctlParserError(.invalidEncoding, data: Data([0x00, 0x0A]))
            try expectRigctlParserError(.invalidEncoding, data: Data([0xFF, 0x0A]))
            try expectRigctlParserError(
                .unterminatedLine,
                endOfStream: true,
                data: Data("\\get_freq".utf8)
            )
            var parser = RigctlLineParser(maximumLineBytes: 8, maximumReadBytes: 16)
            try expectEqual(try parser.append(Data("12345678\n".utf8)), ["12345678"])
        },
        TestCase(name: "rigctld loopback get and set commands update receiver state") {
            let handler = FakeRigctlHandler(state: rigctlTestState())
            let server = try RigctlServer(handler: handler, port: 0, idleTimeoutSeconds: 2)
            defer { server.stop() }
            try expectEqual(RigctlServer.defaultPort, 4_532)
            try expect(!server.snapshot.isRunning)
            try expectEqual(server.snapshot.port, 0)
            let port = try await server.start()
            try expect(port > 0)
            try expectEqual(server.snapshot.host, "127.0.0.1")
            try expectEqual(server.snapshot.port, port)
            try expect(server.snapshot.isRunning)

            try expectEqual(
                try await rigctlCommand(port: port, command: "\\set_freq 145500000"),
                ["RPRT 0"]
            )
            try expectEqual(
                try await rigctlCommand(port: port, command: "\\get_freq"),
                ["145500000"]
            )
            try expectEqual(
                try await rigctlCommand(port: port, command: "\\set_mode AM 12000"),
                ["RPRT 0"]
            )
            try expectEqual(
                try await rigctlCommand(port: port, command: "\\get_mode VFOA", responseLineCount: 2),
                ["AM", "12000"]
            )
            try expectEqual(
                try await rigctlCommand(port: port, command: "\\set_level VFOA SQL 0.5"),
                ["RPRT 0"]
            )
            try expectEqual(
                try await rigctlCommand(port: port, command: "\\get_level VFOA SQL"),
                ["0.5"]
            )
            try expectEqual(
                try await rigctlCommand(port: port, command: "\\set_vfo VFOB"),
                ["RPRT 0"]
            )
            try expectEqual(
                try await rigctlCommand(port: port, command: "\\get_vfo"),
                ["VFOB"]
            )

            let infoDescriptor = try rigctlConnect(port: port)
            defer { close(infoDescriptor) }
            try rigctlWriteAll(Data("+\\get_info\n".utf8), descriptor: infoDescriptor)
            let info = try rigctlReadThroughRPRT(infoDescriptor)
            try expectEqual(info, ["get_info:", "Info: ChromaSDR software receiver (receive-only)", "RPRT 0"])
            try rigctlWriteAll(Data("+\\dump_state\nq\n".utf8), descriptor: infoDescriptor)
            let dump = try rigctlReadThroughRPRT(infoDescriptor)
            try expectEqual(dump.first, "dump_state:")
            try expectEqual(Array(dump.suffix(2)), ["done", "RPRT 0"])
            try expectEqual(try rigctlReadLine(infoDescriptor), "RPRT 0")
            try expectEqual(try rigctlReadLine(infoDescriptor), nil)

            let commands = await handler.recordedCommands()
            try expectEqual(commands.count, 4)
            try expectEqual(commands[0], .setFrequencyHz(145_500_000))
            try expectEqual(commands[1], .setMode(.am, passbandHz: nil))
            try expectEqual(commands[2], .setSquelchDBFS(-55))
            try expectEqual(commands[3], .setVFO("VFOB"))
            try await rigctlWait("Loopback connection did not close") {
                server.snapshot.activeConnections == 0
            }
        },
        TestCase(name: "rigctld netrigctl handshake keeps pipelined default replies aligned") {
            let handler = FakeRigctlHandler(state: rigctlTestState())
            let server = try RigctlServer(handler: handler, port: 0)
            defer { server.stop() }
            let descriptor = try rigctlConnect(port: await server.start())
            defer { close(descriptor) }
            let wire = "\\get_powerstat\n\\chk_vfo\n\\dump_state\nv\nf\nm\nV VFOB\nf VFOA\nf VFOB\nq\n"
            try rigctlWriteAll(Data(wire.utf8), descriptor: descriptor)
            try expectEqual(try rigctlReadLines(descriptor, count: 5), ["1", "0", "1", "2", "0"])
            let ranges = try rigctlReadLines(descriptor, count: 3)
            try expect(ranges[0].contains("0x200009006f -1 -1 0x3"))
            try expectEqual(Array(ranges.dropFirst()), ["0 0 0 0 0 0 0", "0 0 0 0 0 0 0"])
            let fields = try rigctlReadLines(descriptor, count: 16)
            try expectEqual(Array(fields.prefix(4)), ["0x200009006f 1", "0 0", "0x200009006f 12000", "0 0"])
            try expectEqual(Array(fields.suffix(6)), ["0x0", "0x0", "0x20", "0x20", "0x0", "0x0"])
            var settings = [String]()
            while let line = try rigctlReadLine(descriptor), line != "done" {
                try expect(line.contains("=") && settings.count < 32, line)
                settings.append(line)
            }
            try expect(settings.contains("ptt_type=0x0"))
            try expectEqual(try rigctlReadLines(descriptor, count: 8),
                            ["VFOA", "100000000", "FM", "12000", "RPRT 0", "RPRT -12", "100000000", "RPRT 0"])
            try expectEqual(try rigctlReadLine(descriptor), nil)
        },
        TestCase(name: "rigctld single slice advertises VFOA and rejects missing VFOB") {
            var state = rigctlTestState()
            state.hasVFOB = false
            state.frequencyRangeHz = 99_994_000...100_006_000
            let handler = FakeRigctlHandler(state: state)
            let router = RigctlRouter()
            let dump = await router.handle("\\dump_state", handler: handler)
            try expect(dump?.contains("-1 -1 0x1 0x1\n") == true)
            try expect(dump?.contains("99994000.0 100006000.0") == true)
            try expectEqual(await router.handle("F 100006001", handler: handler), "RPRT -1\n")
            try expectEqual(await router.handle("V ?", handler: handler), "VFOA\nRPRT 0\n")
            try expectEqual(await router.handle("V VFOB", handler: handler), "RPRT -12\n")
            try expectEqual(await router.handle("v", handler: handler), "VFOA\n")
            try expectEqual(await handler.recordedCommands(), [])
        },
        TestCase(name: "rigctld extended commands echo arguments and isolate failures") {
            let handler = FakeRigctlHandler(state: rigctlTestState())
            let server = try RigctlServer(handler: handler, port: 0)
            defer { server.stop() }
            let descriptor = try rigctlConnect(port: await server.start())
            defer { close(descriptor) }
            let cases = [
                ("+M ?", ["set_mode: ?", "AM CW USB LSB FM WFM SAM DSB IQ", "RPRT 0"]),
                ("+V ?", ["set_vfo: ?", "VFOA VFOB", "RPRT 0"]),
                ("+L ?", ["set_level: ?", "SQL", "RPRT 0"]),
                ("+\\get_lock_mode", ["get_lock_mode:", "Locked: 0", "RPRT 0"]),
                ("+\\get_powerstat", ["get_powerstat:", "Power Status: 1", "RPRT 0"]),
                ("+F 123000000", ["set_freq: 123000000", "RPRT 0"]),
                ("+f", ["get_freq:", "Frequency: 123000000", "RPRT 0"]),
                ("+\\set_mode IQ 0", ["set_mode: IQ 0", "RPRT 0"]),
                ("+m", ["get_mode:", "Mode: IQ", "Passband: 12000", "RPRT 0"]),
                ("+v", ["get_vfo:", "VFO: VFOA", "RPRT 0"]),
                ("+L SQL 0.25", ["set_level: SQL 0.25", "RPRT 0"]),
                ("+l SQL", ["get_level: SQL", "0.25", "RPRT 0"]),
                ("+F NaN", ["set_freq: NaN", "RPRT -1"]),
                ("+f VFOB", ["get_freq: VFOB", "RPRT -12"]),
                ("+T 1", ["set_ptt: 1", "RPRT -11"]),
                ("+\\set_vfo TX", ["set_vfo: TX", "RPRT -11"]),
            ]
            for (command, expected) in cases {
                try rigctlWriteAll(Data((command + "\n").utf8), descriptor: descriptor)
                try expectEqual(try rigctlReadThroughRPRT(descriptor), expected, command)
            }
            try rigctlWriteAll(Data("f\nm\nv\n".utf8), descriptor: descriptor)
            try expectEqual(try rigctlReadLines(descriptor, count: 4), ["123000000", "IQ", "12000", "VFOA"])
        },
        TestCase(name: "rigctld loopback serves multiple clients with shared state") {
            let handler = FakeRigctlHandler(state: rigctlTestState())
            let server = try RigctlServer(handler: handler, port: 0, idleTimeoutSeconds: 2)
            defer { server.stop() }
            let port = try await server.start()
            let first = try rigctlConnect(port: port)
            let second = try rigctlConnect(port: port)
            defer { close(first); close(second) }

            try rigctlWriteAll(Data("\\set_freq 145500000\n".utf8), descriptor: first)
            try expectEqual(try rigctlReadLines(first, count: 1), ["RPRT 0"])
            try rigctlWriteAll(Data("\\get_freq\n".utf8), descriptor: second)
            try expectEqual(
                try rigctlReadLines(second, count: 1),
                ["145500000"]
            )
            try rigctlWriteAll(Data("\\set_mode USB\n".utf8), descriptor: second)
            try expectEqual(try rigctlReadLines(second, count: 1), ["RPRT 0"])
            try rigctlWriteAll(Data("\\get_mode\n".utf8), descriptor: first)
            try expectEqual(
                try rigctlReadLines(first, count: 2),
                ["USB", "12000"]
            )
        },
        TestCase(name: "rigctld mode round-trip preserves SAM and rejects AMS or unsupported passbands") {
            let handler = FakeRigctlHandler(state: rigctlTestState())
            let server = try RigctlServer(handler: handler, port: 0, idleTimeoutSeconds: 2)
            defer { server.stop() }
            let port = try await server.start()
            for command in ["\\set_mode FM 0", "\\set_mode FM -1"] {
                try expectEqual(try await rigctlCommand(port: port, command: command), ["RPRT 0"])
            }
            try expectEqual(
                try await rigctlCommand(port: port, command: "\\set_mode SAM 12000"),
                ["RPRT 0"]
            )
            try expectEqual(
                try await rigctlCommand(port: port, command: "\\get_mode", responseLineCount: 2),
                ["SAM", "12000"]
            )
            try expectEqual(
                try await rigctlCommand(port: port, command: "\\set_mode AMS 12000"),
                ["RPRT -1"]
            )
            try expectEqual(
                try await rigctlCommand(port: port, command: "\\set_mode AM 6000"),
                ["RPRT -11"]
            )
            try expectEqual(
                try await rigctlCommand(port: port, command: "\\get_mode", responseLineCount: 2),
                ["SAM", "12000"]
            )
            let commands = await handler.recordedCommands()
            try expectEqual(
                commands,
                [.setMode(.fm, passbandHz: nil), .setMode(.fm, passbandHz: nil), .setMode(.sam, passbandHz: nil)]
            )
        },
        TestCase(name: "rigctld quit commands close only their client") {
            let handler = FakeRigctlHandler(state: rigctlTestState())
            let server = try RigctlServer(handler: handler, port: 0, idleTimeoutSeconds: 2)
            defer { server.stop() }
            let port = try await server.start()
            for command in ["\\quit", "q", "Q", "+q"] {
                let descriptor = try rigctlConnect(port: port)
                defer { close(descriptor) }
                try rigctlWriteAll(Data((command + "\n").utf8), descriptor: descriptor)
                try expectEqual(try rigctlReadLine(descriptor), "RPRT 0", command)
                let eof = try rigctlReadLine(descriptor)
                try expect(eof == nil, command)
            }
            try expectEqual(
                try await rigctlCommand(port: port, command: "\\get_freq"),
                ["100000000"]
            )
        },
        TestCase(name: "rigctld loopback rejects malformed overlong and unterminated lines") {
            let handler = FakeRigctlHandler(state: rigctlTestState())
            let server = try RigctlServer(
                handler: handler,
                port: 0,
                maximumLineBytes: 32,
                idleTimeoutSeconds: 2
            )
            defer { server.stop() }
            let port = try await server.start()

            let malformed = try rigctlConnect(port: port)
            defer { close(malformed) }
            try rigctlWriteAll(Data("\\set_freq not-a-number\n".utf8), descriptor: malformed)
            try expectEqual(try rigctlReadLines(malformed, count: 1), ["RPRT -1"])
            try rigctlWriteAll(Data("\\get_freq\n".utf8), descriptor: malformed)
            try expectEqual(
                try rigctlReadLines(malformed, count: 1),
                ["100000000"]
            )

            let invalidEncoding = try rigctlConnect(port: port)
            defer { close(invalidEncoding) }
            try rigctlWriteAll(Data([0xFF, 0x0A]), descriptor: invalidEncoding)
            try expectEqual(
                try rigctlReadLines(invalidEncoding, count: 1),
                ["RPRT -1"]
            )
            let invalidEncodingEOF = try rigctlReadLine(invalidEncoding)
            try expect(invalidEncodingEOF == nil)

            let overlong = try rigctlConnect(port: port)
            defer { close(overlong) }
            try rigctlWriteAll(Data((String(repeating: "x", count: 33) + "\n").utf8), descriptor: overlong)
            try expectEqual(
                try rigctlReadLines(overlong, count: 1),
                ["RPRT -1"]
            )
            let overlongEOF = try rigctlReadLine(overlong)
            try expect(overlongEOF == nil)

            let unterminated = try rigctlConnect(port: port)
            defer { close(unterminated) }
            try rigctlWriteAll(Data("\\get_freq".utf8), descriptor: unterminated)
            shutdown(unterminated, SHUT_WR)
            try expectEqual(
                try rigctlReadLines(unterminated, count: 1),
                ["RPRT -1"]
            )
            let unterminatedEOF = try rigctlReadLine(unterminated)
            try expect(unterminatedEOF == nil)
        },
        TestCase(name: "rigctld loopback rejects every transmit command without mutating state") {
            let handler = FakeRigctlHandler(state: rigctlTestState())
            let server = try RigctlServer(handler: handler, port: 0, idleTimeoutSeconds: 2)
            defer { server.stop() }
            let port = try await server.start()
            let descriptor = try rigctlConnect(port: port)
            defer { close(descriptor) }
            let commands = [
                "\\set_ptt 1", "\\get_ptt", "\\set_split_freq 145000000",
                "\\set_split_vfo 1 VFOA", "\\set_split_mode FM 12000",
                "\\set_level VFOA RFPOWER 0.5", "\\get_level VFOA RFPOWER",
                "\\set_vfo TX", "\\send_cmd anything", "T 1",
            ]
            for command in commands {
                try rigctlWriteAll(Data((command + "\n").utf8), descriptor: descriptor)
                let response = try rigctlReadLines(descriptor, count: 1)
                try expectEqual(response, ["RPRT -11"], command)
            }
            try expectEqual(await handler.recordedCommands(), [])
            try rigctlWriteAll(Data("\\get_freq\n".utf8), descriptor: descriptor)
            try expectEqual(
                try rigctlReadLines(descriptor, count: 1),
                ["100000000"]
            )
        },
        TestCase(name: "rigctld loopback bounds concurrent clients") {
            let handler = FakeRigctlHandler(state: rigctlTestState())
            let server = try RigctlServer(handler: handler, port: 0, maximumConnections: 1, idleTimeoutSeconds: 2)
            defer { server.stop() }
            let port = try await server.start()
            let first = try rigctlConnect(port: port)
            defer { close(first) }
            try await rigctlWait("First rigctld connection was not accepted") {
                server.snapshot.activeConnections == 1
            }
            let rejected = try rigctlConnect(port: port)
            defer { close(rejected) }
            let rejectedEOF = try rigctlReadLine(rejected)
            try expect(rejectedEOF == nil)
            try await rigctlWait("Rejected rigctld connection was not counted") {
                server.snapshot.rejectedConnections == 1
            }
        },
        TestCase(name: "rigctld loopback times out idle clients") {
            let handler = FakeRigctlHandler(state: rigctlTestState())
            let server = try RigctlServer(handler: handler, port: 0, idleTimeoutSeconds: 0.05)
            defer { server.stop() }
            let port = try await server.start()
            let descriptor = try rigctlConnect(port: port)
            defer { close(descriptor) }
            try expectEqual(try rigctlReadLines(descriptor, count: 1), ["RPRT -5"])
            let timeoutEOF = try rigctlReadLine(descriptor)
            try expect(timeoutEOF == nil)
            try await rigctlWait("Idle timeout was not counted") {
                server.snapshot.timedOutConnections == 1
            }
        },
        TestCase(name: "rigctld timeout cancels an in-flight command task") {
            let handler = BlockingRigctlHandler(state: rigctlTestState())
            // Hold idle timers until the command is in flight, regardless of scheduling load.
            let timers = DispatchQueue(label: "ChromaSDRTests.RigctlTimers")
            timers.suspend()
            var suspended = true
            defer { if suspended { timers.resume() } }
            let server = try RigctlServer(handler: handler, port: 0) { timers.async(execute: $0) }
            defer { server.stop() }
            let port = try await server.start()
            let descriptor = try rigctlConnect(port: port)
            defer { close(descriptor) }
            try rigctlWriteAll(Data("\\set_freq 145500000\n".utf8), descriptor: descriptor)
            try await rigctlWaitAsync("Blocking rigctld handler was not entered") {
                await handler.hasEntered()
            }
            timers.resume()
            suspended = false
            try expectEqual(try rigctlReadLines(descriptor, count: 1), ["RPRT -5"])
            let eof = try rigctlReadLine(descriptor)
            try expect(eof == nil)
            try expectEqual(server.snapshot.timedOutConnections, 1)
            try await rigctlWaitAsync("Timed-out rigctld command task was not cancelled") {
                await handler.wasCancelled()
            }
        },
        TestCase(name: "rigctld stop cancels an in-flight command task") {
            let handler = BlockingRigctlHandler(state: rigctlTestState())
            let server = try RigctlServer(handler: handler, port: 0, idleTimeoutSeconds: 2)
            defer { server.stop() }
            let port = try await server.start()
            let descriptor = try rigctlConnect(port: port)
            defer { close(descriptor) }
            try rigctlWriteAll(Data("\\set_freq 145500000\n".utf8), descriptor: descriptor)
            try await rigctlWaitAsync("Blocking rigctld handler was not entered") {
                await handler.hasEntered()
            }
            server.stop()
            let eof = try rigctlReadLine(descriptor)
            try expect(eof == nil)
            try await rigctlWaitAsync("Stopped rigctld command task was not cancelled") {
                await handler.wasCancelled()
            }
        },
        TestCase(name: "rigctld loopback listens on the requested nonzero port") {
            let handler = FakeRigctlHandler(state: rigctlTestState())
            let probe = try RigctlServer(handler: handler, port: 0)
            let port = try await probe.start()
            probe.stop()
            let server = try RigctlServer(handler: handler, port: port)
            defer { server.stop() }
            // NWListener releases the probe port asynchronously after cancellation.
            let deadline = ContinuousClock.now + .seconds(1)
            while true {
                do {
                    try expectEqual(try await server.start(), port)
                    break
                } catch NWError.posix(.EADDRINUSE) where ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            try expectEqual(try await rigctlCommand(port: port, command: "\\get_freq"),
                            ["100000000"])
        },
        TestCase(name: "rigctld loopback reports port conflicts without disrupting the first server") {
            let handler = FakeRigctlHandler(state: rigctlTestState())
            let first = try RigctlServer(handler: handler, port: 0, idleTimeoutSeconds: 2)
            defer { first.stop() }
            let port = try await first.start()
            let conflicting = try RigctlServer(handler: handler, port: port, idleTimeoutSeconds: 2)
            defer { conflicting.stop() }
            do {
                _ = try await conflicting.start()
                throw TestFailure("A second rigctld listener bound the occupied port")
            } catch NWError.posix(.EADDRINUSE) {}
            try expectEqual(
                try await rigctlCommand(port: port, command: "\\get_freq"),
                ["100000000"]
            )
        },
        TestCase(name: "rigctld stop closes clients and supports a clean restart") {
            let handler = FakeRigctlHandler(state: rigctlTestState())
            let server = try RigctlServer(handler: handler, port: 0, idleTimeoutSeconds: 2)
            defer { server.stop() }
            let oldPort = try await server.start()
            let descriptor = try rigctlConnect(port: oldPort)
            defer { close(descriptor) }
            try await rigctlWait("rigctld connection was not active before stop") {
                server.snapshot.activeConnections == 1
            }
            server.stop()
            let stoppedEOF = try rigctlReadLine(descriptor)
            try expect(stoppedEOF == nil)
            try expect(!server.snapshot.isRunning)
            try expectEqual(server.snapshot.port, 0)
            try expectEqual(server.snapshot.activeConnections, 0)
            let newPort = try await server.start()
            try expect(newPort > 0)
            try expectEqual(
                try await rigctlCommand(port: newPort, command: "\\get_freq"),
                ["100000000"]
            )
        },
        TestCase(name: "rigctld maps injected async handler failures to RPRT errors") {
            let handler = FakeRigctlHandler(state: rigctlTestState())
            await handler.failNextCommand()
            let server = try RigctlServer(handler: handler, port: 0, idleTimeoutSeconds: 2)
            defer { server.stop() }
            let port = try await server.start()
            try expectEqual(
                try await rigctlCommand(port: port, command: "\\set_freq 145500000"),
                ["RPRT -6"]
            )
        },
    ]
    if let client = ProcessInfo.processInfo.environment["CHROMASDR_HAMLIB_RIGCTL"] {
        tests.append(TestCase(name: "rigctld external Hamlib client reads and retunes selected VFO") {
            let handler = FakeRigctlHandler(state: rigctlTestState())
            let server = try RigctlServer(handler: handler, port: 0)
            defer { server.stop() }
            let port = try await server.start()
            let read = ["f", "m", "v"]
            try expectEqual(try await runHamlib(client, port: port, commands: read),
                            ["100000000", "FM", "12000", "VFOA"])
            let write = ["V", "VFOB", "F", "145500000", "M", "USB", "0", "L", "SQL", "0.5"]
            try expectEqual(try await runHamlib(client, port: port, commands: write), [])
            let state = try await handler.currentState()
            try expectEqual(state, RigctlReceiverState(frequencyHz: 145_500_000, mode: .usb,
                                                       passbandHz: 12_000, vfo: "VFOB", squelchDBFS: -55))
            // A new client forces readback from the server rather than Hamlib's local cache.
            try expectEqual(try await runHamlib(client, port: port, commands: read + ["l", "SQL"]),
                            ["145500000", "USB", "12000", "VFOB", "0.5"])
            for mode in ["AM", "CW", "LSB", "WFM", "SAM", "DSB", "IQ"] {
                try expectEqual(try await runHamlib(client, port: port, commands: ["M", mode, "0"]), [])
                try expectEqual(try await runHamlib(client, port: port, commands: ["m"]), [mode, "12000"])
            }
        })
    }
    return tests
}
