import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRHardware
import Foundation
import Network

public func remoteTests() -> [TestCase] {
    [
        TestCase(name: "SoapySDR connection requires capabilities, persists through refresh and disconnects") {
            try await withControlWorkspace { workspace, session in
                let form = RemoteSourceForm()
                form.remoteProtocol = .soapy
                form.arguments = "serial=unselected"
                await form.inspect(workspace)
                try expect(form.error != nil)
                form.arguments = "driver=fixture"
                form.connect(workspace: workspace, session: session)
                try expectEqual(session.selectedDevice?.transport, .simulator)
                try expect(form.error != nil)
                let source = try SoapySource(arguments: "driver=fixture", channel: 1)
                var radio = DeviceDescriptor(id: source.id, name: "Fixture", transport: .soapy,
                                             tuningLimitsHz: 1...9e9, input: RFPath(id: "X", name: "X"),
                                             sampleRates: [1_920_000], gainRange: 30...40)
                radio.driverArguments = source.arguments
                radio.receiveChannel = source.channel
                workspace.applyDeviceDiscovery([radio])
                try expect(workspace.selectDevice(radio.id, for: session))
                await workspace.refreshDevices()
                try expectEqual(session.selectedDevice?.id, radio.id)
                let restored = RemoteSourceForm()
                restored.restore(session)
                try expectEqual(restored.arguments, source.arguments)
                try expectEqual(restored.channel, 1)
                try expectEqual(restored.sampleRate, 1_920_000)
                try expectEqual(restored.gainDB, 30)
                try expectEqual(restored.state(for: session), .configured)
                restored.channel = 2
                try expect(restored.soapyDevice == nil)
                await restored.disconnect(workspace: workspace, session: session)
                try expectEqual(session.selectedDevice?.transport, .simulator)
                try expectEqual(workspace.devices.count, 1)
            }
        },
        TestCase(name: "remote sheet retries a refused rtl_tcp endpoint and restores settings after Stop") {
            let closed = try LocalRTLTCPServer()
            try await closed.start(sessions: [])
            let refusedPort = closed.port
            closed.cancel()
            let live = try LocalRTLTCPServer()
            defer { live.cancel() }
            let configuration = ReceiverConfiguration(centerFrequency: 107_500_000, sampleRate: 1_024_000, gainDB: 32.8)
            try await live.start(sessions: [
                .init(commands: RTLTCPTestSession.commands(for: configuration), keepOpenAfterPayload: true,
                      payload: [0, 255, 127, 128]),
            ])
            try await withControlWorkspace { workspace, session in
                let form = RemoteSourceForm()
                form.host = "127.0.0.1"
                form.port = String(refusedPort)
                form.frequency = "5000.000000" // rtl_tcp encodes frequencies as unsigned 32-bit Hz.
                form.connect(workspace: workspace, session: session)
                try expect(form.error != nil)
                try expectEqual(session.selectedDevice?.transport, .simulator)
                try expectEqual(workspace.devices.count, 1)
                form.frequency = "107.500000"
                form.sampleRate = configuration.sampleRate
                form.automaticGain = false
                form.gainDB = 32.8
                form.connect(workspace: workspace, session: session)
                try expectEqual(form.state(for: session), .connecting)
                try await waitForWorkspace("Refused rtl_tcp endpoint stayed connected") {
                    form.state(for: session) == .configured && session.errorMessage != nil
                }
                try expect(session.display.diagnostics.hasPrefix("Receiver could not start."))
                form.clearErrors(session)
                try expectEqual(session.errorMessage, nil)
                try expectEqual(form.state(for: session).rawValue, "Retry")
                try expect(!form.state(for: session).locked)
                form.port = String(live.port)
                form.connect(workspace: workspace, session: session)
                try await waitForWorkspace("Corrected rtl_tcp port did not reconnect") {
                    form.state(for: session) == .connected
                }
                try expect(form.state(for: session).locked)
                try expectEqual(workspace.devices.filter { $0.transport == .remote }.count, 1)
                try await waitForWorkspace("No active stream diagnostics") {
                    session.display.diagnostics.hasPrefix("Stream active")
                }
                session.stop()
                try expect(session.display.diagnostics.hasPrefix("Receiver stopped."))
                try expect(session.display.diagnostics.contains("Last received measurements"))
                try expect(!session.display.diagnostics.contains("Stream active"))
                let reopened = RemoteSourceForm()
                reopened.restore(session)
                try expectEqual(reopened.state(for: session), .configured)
                try expectEqual(reopened.port, String(live.port))
                try expectEqual(reopened.frequency, "107.500000")
                try expectEqual(reopened.sampleRate, 1_024_000)
                try expect(!reopened.automaticGain)
                try expectEqual(reopened.gainDB, 32.8)
                await reopened.disconnect(workspace: workspace, session: session)
                try expectEqual(reopened.state(for: session), .unconfigured)
                try expectEqual(session.selectedDevice?.transport, .simulator)
                try expectEqual(workspace.devices.count, 1)
            }
        },
        TestCase(name: "remote descriptor factory validates endpoints and stays out of discovery") {
            let ipv4 = try DeviceDescriptor.rtlTCP(host: "radio.local", port: 1234)
            try expectEqual(ipv4.id, "rtltcp://radio.local:1234")
            try expectEqual(ipv4.transport, .remote)
            try expectEqual(ipv4.name, "rtl_tcp (radio.local:1234)")
            try expectEqual(ipv4.tuningLimitsHz, 1...Double(UInt32.max))
            try expectEqual(ipv4.input.frequencyRangeHz, nil)
            try HardwareConfiguration.validate(.init(centerFrequency: 4_000_000), for: ipv4)
            try expect(ipv4.sampleRates.contains(2_048_000))
            try expectEqual(ipv4.gainRange, 0...49.6)
            let ipv6 = try DeviceDescriptor.rtlTCP(host: "::1", port: 1234, name: "Bench RTL")
            try expectEqual(ipv6.id, "rtltcp://[::1]:1234")
            try expectEqual(try RTLTCPEndpoint(id: ipv6.id), RTLTCPEndpoint(host: "::1", port: 1234))
            for invalid in ["radio.local", "http://radio.local", "radio.local:", "radio.local:0",
                            "radio.local:65536", "radio.local:1234/path", "user@radio.local:1234",
                            "bad host:1234"] {
                do {
                    _ = try RTLTCPEndpoint(id: invalid)
                    throw TestFailure("Accepted invalid remote endpoint \(invalid)")
                } catch SDRError.invalidConfiguration { }
            }
            let descriptors = try await HardwareManager(discoverPhysicalDevices: false).discover()
            try expect(descriptors.isEmpty)
        },
        TestCase(name: "rtl_tcp command codec is packed big-endian") {
            try expectEqual(RTLTCPCodec.command(.setFrequency, parameter: 0x0102_0304), [1, 1, 2, 3, 4])
            try expectEqual(RTLTCPCodec.command(.setSampleRate, parameter: 2_048_000),
                            [2, 0, 31, 64, 0])
            try expectEqual(RTLTCPCodec.command(.setGainMode, parameter: 1), [3, 0, 0, 0, 1])
            try expectEqual(RTLTCPCodec.command(.setGain, parameter: 496), [4, 0, 0, 1, 240])
            try expectEqual(RTLTCPCodec.command(.setAGCMode, parameter: 0), [8, 0, 0, 0, 0])
            try expectEqual(RTLTCPCodec.bytes(0), [0, 0, 0, 0])
            try expectEqual(RTLTCPCodec.bytes(UInt32.max), [255, 255, 255, 255])
        },
        TestCase(name: "rtl_tcp parser accepts every header split and streams raw IQ") {
            let header = RTLTCPFrameHeader(magic: "RTL0", tunerType: 4, gainCount: 22)
            let payload = [UInt8]([0, 255, 127, 128, 64, 192])
            let wire = header.encoded + payload
            for split in 0...wire.count {
                var parser = RTLTCPParser()
                let initial = try parser.append(Array(wire.prefix(split)))
                let firstPayloadOffset = max(12, split - max(0, (split - 12) % 2))
                try expectEqual(initial, firstPayloadOffset > 12 ? [Array(wire[12..<firstPayloadOffset])] : [])
                let frames = try parser.append(Array(wire.dropFirst(split)))
                try expectEqual(parser.dongleHeader, header)
                try expectEqual(frames, wire.count == firstPayloadOffset ? [] : [Array(wire[firstPayloadOffset...])], "split \(split)")
            }
            var parser = RTLTCPParser()
            _ = try parser.append(header.encoded)
            try expectEqual(try parser.append([1, 2]), [[1, 2]])
            try expectEqual(try parser.append([3]), [])
            try expectEqual(try parser.append([4]), [[3, 4]])
            do {
                var invalid = RTLTCPParser()
                _ = try invalid.append(Array("NOPE".utf8) + [UInt8](repeating: 0, count: 8))
                throw TestFailure("Invalid rtl_tcp magic was accepted")
            } catch SDRError.unsupported(let message) {
                try expect(message.contains("protocol mismatch"))
            }
        },
        TestCase(name: "localhost rtl_tcp mock configures streams updates and reconnects") {
            let server = try LocalRTLTCPServer()
            defer { server.cancel() }
            let configuration = ReceiverConfiguration(centerFrequency: 100_000_000, sampleRate: 2_048_000,
                                                      gainDB: 25.6, fftSize: 2_048)
            var updated = configuration
            updated.centerFrequency = 145_000_000
            updated.sampleRate = 1_024_000
            updated.gainDB = nil
            let updateConfiguration = updated
            try await server.start(sessions: [
                .init(commands: RTLTCPTestSession.commands(for: configuration),
                      payload: [0, 255, 127, 128, 64, 192]),
                .init(commands: RTLTCPTestSession.commands(for: updated), payload: [255, 0, 128, 127]),
            ])
            let descriptor = try DeviceDescriptor.rtlTCP(host: "127.0.0.1", port: server.port)
            let device = try await withTimeout(seconds: 5) {
                try await HardwareManager(discoverPhysicalDevices: false).open(descriptor)
            }
            try await withTimeout(seconds: 5) { try await device.start(configuration: configuration) }
            let readback = await device.readback()
            try expectEqual(readback?.frequencyHz, 100_000_000)
            try expectEqual(readback?.sampleRateHz, 2_048_000)
            try expectEqual(readback?.gainDB, 25.6)
            try expectEqual(readback?.input?.name, "rtl_tcp · FC2580")
            let iterator = SendableBox(device.samples().makeAsyncIterator())
            let first = try await withTimeout(seconds: 5) { await iterator.value.next() }
            guard let first else { throw TestFailure("Remote stream ended before I/Q: \(String(describing: await device.lastError)); server: \(String(describing: server.failure))") }
            try expectEqual(first.count, 3, "first count")
            try expectEqual(first.firstSampleIndex, 0)
            try expectNear(Double(first.samples[0]), -127.5 / 128, tolerance: 0)
            try expectNear(Double(first.samples[1]), 127.5 / 128, tolerance: 0)
            try await withTimeout(seconds: 5) { try await device.update(configuration: updateConfiguration) }
            try expectEqual(await device.readback()?.gainDB, nil)
            await device.stop()
            try await withTimeout(seconds: 5) { try await device.start(configuration: updateConfiguration) }
            let restartedIterator = SendableBox(device.samples().makeAsyncIterator())
            let third = try await withTimeout(seconds: 5) { await restartedIterator.value.next() }
            try expectEqual(third?.firstSampleIndex, 0, "restart index")
            try expectEqual(third?.count, 2, "restart excludes the new dongle header")
            await device.stop()
        },
        TestCase(name: "rtl_tcp protocol mismatch and remote disconnect are explicit") {
            let mismatchServer = try LocalRTLTCPServer()
            defer { mismatchServer.cancel() }
            try await mismatchServer.start(sessions: [.init(header: Array("NOPE".utf8) + [UInt8](repeating: 0, count: 8))])
            do {
                let descriptor = try DeviceDescriptor.rtlTCP(host: "127.0.0.1", port: mismatchServer.port)
                _ = try await HardwareManager(discoverPhysicalDevices: false).open(descriptor)
                throw TestFailure("Protocol mismatch was accepted")
            } catch SDRError.unsupported(let message) {
                try expect(message.contains("protocol mismatch"))
            }

            let disconnectServer = try LocalRTLTCPServer()
            defer { disconnectServer.cancel() }
            let configuration = ReceiverConfiguration()
            try await disconnectServer.start(sessions: [
                .init(commands: RTLTCPTestSession.commands(for: configuration), payload: [0, 255]),
            ])
            let descriptor = try DeviceDescriptor.rtlTCP(host: "127.0.0.1", port: disconnectServer.port)
            let device = try await HardwareManager(discoverPhysicalDevices: false).open(descriptor)
            try await device.start(configuration: configuration)
            let iterator = SendableBox(device.samples().makeAsyncIterator())
            var sampleCount = 0
            while true {
                let frame = try await withTimeout(seconds: 5) {
                    await iterator.value.next()
                }
                guard let frame else { break }
                sampleCount += frame.count
                try expect(sampleCount <= 1, "Disconnect stream repeated payload")
            }
            let error = await device.lastError
            try expectEqual(error, .disconnected)
            try expectEqual(await device.readback(), nil)
        },
        TestCase(name: "rtl_tcp preserves IQ received with the initial dongle header") {
            let server = try LocalRTLTCPServer()
            defer { server.cancel() }
            let configuration = ReceiverConfiguration()
            try await server.start(sessions: [
                .init(commands: RTLTCPTestSession.commands(for: configuration),
                      payloadBeforeCommands: true, payload: [0, 255]),
            ])
            let descriptor = try DeviceDescriptor.rtlTCP(host: "127.0.0.1", port: server.port)
            let device = try await withTimeout(seconds: 5) {
                try await HardwareManager(discoverPhysicalDevices: false).open(descriptor)
            }
            try await device.start(configuration: configuration)
            let iterator = SendableBox(device.samples().makeAsyncIterator())
            let frame = try await withTimeout(seconds: 5) { await iterator.value.next() }
            try expectEqual(frame?.count, 1)
            try expectEqual(frame?.firstSampleIndex, 0)
            await device.stop()
        },
        TestCase(name: "rtl_tcp connection refusal has a clear IO error") {
            // Reserve and release a loopback port so no external service is needed.
            let listener = try LocalRTLTCPServer()
            try await listener.start(sessions: [])
            let port = listener.port
            listener.cancel()
            try await Task.sleep(nanoseconds: 50_000_000)
            let descriptor = try DeviceDescriptor.rtlTCP(host: "127.0.0.1", port: port)
            do {
                _ = try await withTimeout(seconds: 15) {
                    try await HardwareManager(discoverPhysicalDevices: false).open(descriptor)
                }
                throw TestFailure("Connection refusal was accepted")
            } catch SDRError.io(let message) {
                try expect(message.contains("Could not connect to rtl_tcp"))
            }
        },
        TestCase(name: "rtl_tcp silent accepted socket misses the dongle-header deadline") {
            let server = try LocalRTLTCPServer()
            defer { server.cancel() }
            try await server.start(sessions: [.init(silent: true)])
            let descriptor = try DeviceDescriptor.rtlTCP(host: "127.0.0.1", port: server.port)
            do {
                _ = try await withTimeout(seconds: 3) {
                    try await RTLTCPDevice.open(descriptor, connectionTimeoutNanoseconds: 150_000_000)
                }
                throw TestFailure("Silent rtl_tcp socket was accepted")
            } catch SDRError.io(let message) {
                try expect(message.contains("dongle header timed out"))
            }
        },
        TestCase(name: "rtl_tcp cancelled connect cancels an accepted silent socket") {
            let server = try LocalRTLTCPServer()
            defer { server.cancel() }
            try await server.start(sessions: [.init(silent: true)])
            let descriptor = try DeviceDescriptor.rtlTCP(host: "127.0.0.1", port: server.port)
            let connect = Task {
                try await RTLTCPDevice.open(descriptor, connectionTimeoutNanoseconds: 10_000_000_000)
            }
            try await withTimeout(seconds: 3) { await server.waitForConnection() }
            connect.cancel()
            do {
                _ = try await withTimeout(seconds: 2) { try await connect.value }
                throw TestFailure("Cancelled rtl_tcp connect succeeded")
            } catch is CancellationError { }
        },
        TestCase(name: "rtl_tcp stop finishes while a remote read is pending") {
            let server = try LocalRTLTCPServer()
            defer { server.cancel() }
            let configuration = ReceiverConfiguration()
            try await server.start(sessions: [
                .init(commands: RTLTCPTestSession.commands(for: configuration),
                      keepOpenAfterPayload: true, payload: [0, 255]),
            ])
            let descriptor = try DeviceDescriptor.rtlTCP(host: "127.0.0.1", port: server.port)
            let device = try await RTLTCPDevice.open(descriptor)
            try await device.start(configuration: configuration)
            let iterator = SendableBox(device.samples().makeAsyncIterator())
            let frame = try await withTimeout(seconds: 3) { await iterator.value.next() }
            try expectEqual(frame?.count, 1)
            try await Task.sleep(nanoseconds: 50_000_000)
            try await withTimeout(seconds: 2) { await device.stop() }
            let end = try await withTimeout(seconds: 2) { await iterator.value.next() }
            try expectEqual(end, nil)
        },
    ]
}

private func withTimeout<T: Sendable>(seconds: Double, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        let box = TimeoutContinuation(continuation)
        let work = Task {
            do { box.resume(.success(try await operation())) }
            catch { box.resume(.failure(error)) }
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            work.cancel()
            box.resume(.failure(TestFailure("Timed out after \(seconds) seconds")))
        }
    }
}

private final class TimeoutContinuation<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var finished = false

    init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }

    func resume(_ result: sending Result<T, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

private final class SendableBox<Value>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
}

private struct RTLTCPTestSession: Sendable {
    var header = RTLTCPFrameHeader(magic: "RTL0", tunerType: 4, gainCount: 22).encoded
    var commands = [[UInt8]]()
    var payloadBeforeCommands = false
    var silent = false
    var keepOpenAfterPayload = false
    var payload = [UInt8]()

    static func commands(for configuration: ReceiverConfiguration) -> [[UInt8]] {
        var commands = [
            RTLTCPCodec.command(.setSampleRate, parameter: UInt32(configuration.sampleRate.rounded())),
            RTLTCPCodec.command(.setFrequency, parameter: UInt32(configuration.hardwareFrequencyHz.rounded())),
        ]
        if let gain = configuration.gainDB {
            commands += [RTLTCPCodec.command(.setGainMode, parameter: 1),
                         RTLTCPCodec.command(.setGain, parameter: UInt32((gain * 10).rounded())),
                         RTLTCPCodec.command(.setAGCMode, parameter: 0)]
        } else {
            commands += [RTLTCPCodec.command(.setGainMode, parameter: 0),
                         RTLTCPCodec.command(.setAGCMode, parameter: 1)]
        }
        return commands
    }
}

private final class LocalRTLTCPServer: @unchecked Sendable {
    private let listener: NWListener
    private var task: Task<Void, Never>?
    private let lock = NSLock()
    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var serverError: Error?
    private var receiveRemainder = [UInt8]()
    private var connectionContinuation: AsyncStream<NWConnection>.Continuation?
    private var acceptedContinuation: CheckedContinuation<Void, Never>?
    private var acceptedConnections = 0

    var port: UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return readyPort
    }
    private var readyPort: UInt16 = 0

    var failure: Error? {
        lock.lock()
        defer { lock.unlock() }
        return serverError
    }

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
    }

    func start(sessions: [RTLTCPTestSession]) async throws {
        lock.withLock {
            readyContinuation = nil
            serverError = nil
        }
        let (connections, connectionContinuation) = AsyncStream<NWConnection>.makeStream()
        self.connectionContinuation = connectionContinuation
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock { readyContinuation = continuation }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                if case .ready = state {
                    self.listener.stateUpdateHandler = nil
                    guard let port = self.listener.port else {
                        self.fail(SDRError.io("Mock listener has no port."))
                        return
                    }
                    let (readyPort, continuation) = self.lock.withLock { () -> (UInt16, CheckedContinuation<Void, Error>?) in
                        self.readyPort = port.rawValue
                        let continuation = self.readyContinuation
                        self.readyContinuation = nil
                        return (self.readyPort, continuation)
                    }
                    _ = readyPort
                    continuation?.resume()
                } else if case let .failed(error) = state {
                    self.fail(error)
                }
            }
            listener.newConnectionHandler = { connection in
                self.lock.lock()
                self.acceptedConnections += 1
                let continuation = self.acceptedContinuation
                self.acceptedContinuation = nil
                self.lock.unlock()
                continuation?.resume()
                connectionContinuation.yield(connection)
            }
            listener.start(queue: .global())
        }
        task = Task { await self.serve(connections, sessions: sessions) }
    }

    private func serve(_ connections: AsyncStream<NWConnection>, sessions: [RTLTCPTestSession]) async {
        var sessionIndex = 0
        for await connection in connections {
            guard sessionIndex < sessions.count, !Task.isCancelled else {
                connection.cancel()
                return
            }
            let session = sessions[sessionIndex]
            do {
                lock.withLock { receiveRemainder.removeAll(keepingCapacity: true) }
                connection.start(queue: .global())
                if session.silent {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                    continue
                }
                for chunk in [Array(session.header.prefix(3)), Array(session.header.dropFirst(3).prefix(4)),
                              Array(session.header.dropFirst(7))] {
                    try await self.send(connection, bytes: chunk)
                }
                if session.payloadBeforeCommands {
                    try await self.send(connection, bytes: session.payload)
                }
                for expected in session.commands {
                    let actual = try await self.receive(connection, count: expected.count)
                    try expectEqual(actual, expected, "Mock server received wrong rtl_tcp command")
                }
                if !session.payloadBeforeCommands {
                    try await self.send(connection, bytes: session.payload)
                }
                if session.keepOpenAfterPayload {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                    continue
                }
                try await self.close(connection)
                try await Task.sleep(nanoseconds: 50_000_000)
                connection.cancel()
            } catch {
                let cocoa = error as NSError
                if (cocoa.domain == NSPOSIXErrorDomain && cocoa.code == Int(ECANCELED)) ||
                    (error as? POSIXError)?.code == .ECANCELED {
                    connection.cancel()
                    sessionIndex += 1
                    continue
                }
                if cocoa.domain == NSPOSIXErrorDomain && cocoa.code == Int(EPIPE) {
                    connection.cancel()
                    sessionIndex += 1
                    continue
                }
                if error is CancellationError {
                    connection.cancel()
                    return
                }
                self.fail(error)
                connection.cancel()
                return
            }
            sessionIndex += 1
        }
    }

    private func send(_ connection: NWConnection, bytes: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    private func close(_ connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: nil, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    private func receive(_ connection: NWConnection, count: Int) async throws -> [UInt8] {
        while lock.withLock({ receiveRemainder.count }) < count {
            let data: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: data ?? Data()) }
                }
            }
            guard !data.isEmpty else { throw SDRError.disconnected }
            lock.withLock { receiveRemainder.append(contentsOf: data) }
        }
        return lock.withLock {
            let result = Array(receiveRemainder.prefix(count))
            receiveRemainder.removeFirst(count)
            return result
        }
    }

    private func fail(_ error: Error) {
        lock.lock()
        serverError = error
        let ready = readyContinuation
        readyContinuation = nil
        lock.unlock()
        ready?.resume(throwing: error)
    }

    func waitForConnection() async {
        let accepted = lock.withLock { acceptedConnections > 0 }
        if accepted { return }
        await withCheckedContinuation { continuation in
            lock.withLock {
                if acceptedConnections > 0 {
                    continuation.resume()
                } else {
                    acceptedContinuation = continuation
                }
            }
        }
    }

    func cancel() {
        listener.cancel()
        task?.cancel()
        connectionContinuation?.finish()
    }
}
