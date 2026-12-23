import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRHardware
import Foundation
import Network

private actor TestTCPDialer: RemoteTCPClient {
    var connection: NWConnection?
    private var failures: [NWError]
    private var sockets = [NWConnection]()
    var attempts: Int { sockets.count }

    init(_ failures: [NWError]) { self.failures = failures }

    nonisolated func startTCP(_ socket: NWConnection,
                              completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        Task { await resolve(socket, completion) }
    }

    private func resolve(_ socket: NWConnection, _ completion: @Sendable (Result<Void, Error>) -> Void) {
        guard !sockets.contains(where: { $0 === socket }) else {
            completion(.failure(TestFailure("Reused a failed TCP socket")))
            return
        }
        sockets.append(socket)
        if failures.isEmpty { completion(.success(())) }
        else { completion(.failure(failures.removeFirst())) }
    }

    func run(deadline: DispatchTime = .now() + 1) async throws {
        let connected = try await connectTCP(host: "127.0.0.1", port: 5555, name: "SpyServer",
                                             deadline: deadline.uptimeNanoseconds)
        connected.cancel()
    }
}

public func spyServerTests() -> [TestCase] {
    [
        TestCase(name: "SpyServer and rtl_tcp retry only local address collisions before the handshake and retain the deadline") {
            let collision = NWError.posix(.EADDRINUSE)
            let recovered = TestTCPDialer([collision])
            try await recovered.run()
            try expectEqual(await recovered.attempts, 2)
            for (errors, attempts) in [([collision, collision, collision], 3), ([.posix(.ECONNREFUSED)], 1)] {
                let client = TestTCPDialer(errors)
                do {
                    try await client.run()
                    throw TestFailure("Unexpected TCP success")
                } catch SDRError.io(let detail) { try expect(detail.contains("Could not connect to SpyServer")) }
                try expectEqual(await client.attempts, attempts)
                try expectEqual(await client.connection == nil, true)
            }
            let expired = TestTCPDialer([])
            do {
                try await expired.run(deadline: .now() - 1)
                throw TestFailure("Expired deadline accepted")
            } catch SDRError.io(let detail) { try expect(detail.contains("timed out")) }
            try expectEqual(await expired.attempts, 0)
        },
        TestCase(name: "SpyServer updates live RF coverage and the negotiated spectrum rate without an open pane") {
            let server = try LocalSpyServer()
            defer { server.cancel() }
            let lateSync = SpyServerClientSync(minimumIQCenterFrequency: 98_000_000, maximumIQCenterFrequency: 102_000_000)
            let iq = SpyServerMessage(messageType: 101, streamType: 1, sequenceNumber: 1,
                                      body: [UInt8](repeating: 0, count: 2_048 * 4))
            try await server.start(sessions: [.init(steps: [
                .init(commands: spyStartCommands(format: .signed16, decimation: 1, frequency: 100_000_000),
                      messages: [SpyServerMessage(messageType: 2)]),
                .init(commands: [spyEnableCommand(true)], messages: [iq]),
                .init(messages: [SpyServerMessage(messageType: 1, body: lateSync.encoded)], keepOpen: true,
                      delay: .milliseconds(100))
            ])])
            try await withControlWorkspace { workspace, session in
                let cli = try await startAPI(workspace)
                let form = RemoteSourceForm()
                form.remoteProtocol = .spyServer
                form.host = "127.0.0.1"
                form.port = String(server.port)
                form.sampleRate = 1_024_000
                form.connect(workspace: workspace, session: session)
                try await waitForWorkspace("Missing remote spectrum") { session.spectrum != nil }
                let deadline = ContinuousClock.now + .seconds(5)
                var status = try await cli.run("status")
                while status.frequencyRangeHz.minimumHz != 98e6, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(250))
                    status = try await cli.run("status")
                }
                try expectEqual(status.frequencyRangeHz.minimumHz, 98e6)
                try expectEqual(status.readback?.input?.frequencyRangeHz, 98e6...102e6)
                try expectEqual(status.readback?.sampleRateHz, 1_200_000)
                try expectEqual(status.spectrum?.sampleRateHz, 1_200_000)
                await form.disconnect(workspace: workspace, session: session)
            }
        },
        TestCase(name: "remote sheet recovers SpyServer after disconnect and retries the same endpoint") {
            let server = try LocalSpyServer()
            defer { server.cancel() }
            let sync = SpyServerClientSync(iqCenterFrequency: 100_000_000)
            func connection(closing: Bool) -> SpyMockSession {
                .init(info: SpyServerDeviceInfo(maximumSampleRate: 2_400_000, decimationStageCount: 5),
                      sync: sync, steps: [
                        .init(commands: spyStartCommands(format: .signed16, decimation: 1, frequency: 100_000_000),
                              messages: [SpyServerMessage(messageType: 1, body: sync.encoded), SpyServerMessage(messageType: 2)]),
                        .init(commands: [spyEnableCommand(true)],
                              messages: [SpyServerMessage(messageType: 101, streamType: 1, sequenceNumber: 1, body: [0, 128, 0, 0])],
                              closeAfterSending: closing, keepOpen: !closing),
                      ])
            }
            try await server.start(sessions: [connection(closing: true), connection(closing: false)])
            try await withControlWorkspace { workspace, session in
                let form = RemoteSourceForm()
                form.remoteProtocol = .spyServer
                form.host = "127.0.0.1"
                form.port = String(server.port)
                form.sampleRate = 1_024_000
                form.connect(workspace: workspace, session: session)
                try await waitForWorkspace("Dropped SpyServer did not become editable") {
                    form.state(for: session) == .configured && session.errorMessage != nil
                }
                try expect(session.display.diagnostics.hasPrefix("Receiver disconnected."), session.display.diagnostics)
                try expect(!session.display.diagnostics.contains("Stream active"))
                let reopened = RemoteSourceForm()
                reopened.restore(session)
                try expectEqual(reopened.remoteProtocol, .spyServer)
                try expectEqual(reopened.port, String(server.port))
                try expectEqual(reopened.sampleRate, 1_024_000)
                try expect(!reopened.state(for: session).locked)
                reopened.connect(workspace: workspace, session: session)
                try await waitForWorkspace("Reopened SpyServer did not restart") {
                    reopened.state(for: session) == .connected
                }
                try expectEqual(session.errorMessage, nil)
                try expectEqual(server.acceptedConnectionCount, 2)
                await reopened.disconnect(workspace: workspace, session: session)
                try expectEqual(reopened.state(for: session), .unconfigured)
                try expectEqual(workspace.devices.count, 1)
            }
        },
        TestCase(name: "SpyServer descriptor validates explicit endpoints and stays out of discovery") {
            let ipv4 = try DeviceDescriptor.spyServer(host: "radio.local", port: 5555)
            try expectEqual(ipv4.id, "spyserver://radio.local:5555")
            try expectEqual(ipv4.transport, .remote)
            try expectEqual(ipv4.name, "SpyServer (radio.local:5555)")
            try expectEqual(ipv4.gainRange, nil)
            let ipv6 = try DeviceDescriptor.spyServer(host: "::1", port: 5555, name: "Bench SpyServer")
            try expectEqual(ipv6.id, "spyserver://[::1]:5555")
            try expectEqual(try SpyServerEndpoint(id: ipv6.id), SpyServerEndpoint(host: "::1", port: 5555))
            for invalid in ["radio.local", "http://radio.local", "radio.local:", "radio.local:0",
                            "radio.local:65536", "radio.local:5555/path", "user@radio.local:5555",
                            "bad host:5555"] {
                do {
                    _ = try SpyServerEndpoint(id: invalid)
                    throw TestFailure("Accepted invalid SpyServer endpoint \(invalid)")
                } catch SDRError.invalidConfiguration { }
            }
            let descriptors = try await HardwareManager(discoverPhysicalDevices: false).discover()
            try expect(descriptors.isEmpty)
        },
        TestCase(name: "SpyServer codec and parser handle little-endian framing at every split") {
            let hello = SpyServerCodec.hello(appName: "Test")
            try expectEqual(hello, [0, 0, 0, 0, 8, 0, 0, 0, 164, 6, 0, 2] + Array("Test".utf8))
            try expectEqual(
                SpyServerCodec.setting(.iqDecimation, value: 2_048_000),
                [2, 0, 0, 0, 8, 0, 0, 0, 102, 0, 0, 0, 0, 64, 31, 0]
            )
            let info = SpyServerDeviceInfo()
            let sync = SpyServerClientSync()
            try expectEqual(info.encoded.count, 48)
            try expectEqual(sync.encoded.count, 36)
            let messages = [
                SpyServerMessage(messageType: 0, body: info.encoded),
                SpyServerMessage(messageType: 1, body: sync.encoded),
            ]
            let wire = messages.flatMap(\.encoded)
            for split in 0...wire.count {
                var parser = SpyServerParser()
                let first = try parser.append(Array(wire.prefix(split)))
                let second = try parser.append(Array(wire.dropFirst(split)))
                try expectEqual(first + second, messages, "split \(split)")
                try expectEqual(parser.bufferedByteCount, 0)
            }
            var partial = SpyServerParser()
            try expectEqual(try partial.append(Array(wire.prefix(25))), [])
            try expectEqual(partial.bufferedByteCount, 25)
            try expectEqual(try partial.append(Array(wire.dropFirst(25))), messages)
            try expectEqual(partial.bufferedByteCount, 0)
            do {
                var malformed = SpyServerParser()
                let header = SpyServerMessageHeader(rawMessageType: 100, bodySize: UInt32.max).encoded
                _ = try malformed.append(header)
                throw TestFailure("Oversized SpyServer body was accepted")
            } catch SDRError.io(let message) {
                try expect(message.contains("too large"))
            }
            do {
                _ = try SpyServerDeviceInfo(bytes: [0, 0, 0, 0])
                throw TestFailure("Short SpyServer device info was accepted")
            } catch SDRError.io(let message) {
                try expect(message.contains("device info"))
            }
            do {
                _ = try SpyServerClientSync(bytes: [0, 0, 0, 0])
                throw TestFailure("Short SpyServer client sync was accepted")
            } catch SDRError.io(let message) {
                try expect(message.contains("client sync"))
            }
        },
        TestCase(name: "SpyServer decimation and forced format selection honor server capabilities") {
            let info = SpyServerDeviceInfo(maximumSampleRate: 2_400_000, decimationStageCount: 5)
            let full = try SpyServerConfigurationSelector.decimation(for: info, requestedSampleRate: 2_400_000)
            try expectEqual(full.stage, 0)
            try expectEqual(full.sampleRate, 2_400_000)
            let narrow = try SpyServerConfigurationSelector.decimation(for: info, requestedSampleRate: 1_024_000)
            try expectEqual(narrow.stage, 1)
            try expectEqual(narrow.sampleRate, 1_200_000)
            let minimum = try SpyServerConfigurationSelector.decimation(for: info, requestedSampleRate: 150_000)
            try expectEqual(minimum.stage, 4)
            try expectEqual(minimum.sampleRate, 150_000)
            do {
                _ = try SpyServerConfigurationSelector.decimation(for: info, requestedSampleRate: 2_400_001)
                throw TestFailure("Impossible SpyServer rate was accepted")
            } catch SDRError.invalidConfiguration { }
            let restricted = SpyServerDeviceInfo(maximumSampleRate: 2_400_000, decimationStageCount: 5,
                                                 minimumIQDecimation: 2)
            do {
                _ = try SpyServerConfigurationSelector.decimation(for: restricted, requestedSampleRate: 1_000_000)
                throw TestFailure("Guest decimation floor was ignored")
            } catch SDRError.invalidConfiguration { }
            try expectEqual(try SpyServerConfigurationSelector.format(for: info), .signed16)
            try expectEqual(
                try SpyServerConfigurationSelector.format(for: SpyServerDeviceInfo(forcedIQFormat: 1)),
                .unsigned8
            )
            do {
                _ = try SpyServerConfigurationSelector.format(for: SpyServerDeviceInfo(forcedIQFormat: 3))
                throw TestFailure("Forced int24 format was accepted")
            } catch SDRError.unsupported { }
        },
        TestCase(name: "SpyServer IQ decoder converts uint8 int16 and float32 with gain metadata") {
            let uint8Frame = try SpyServerIQDecoder.decode(
                SpyServerMessage(messageType: 100, streamType: 1, body: [0, 255, 128, 128]),
                format: .unsigned8,
                centerFrequency: 100_000_000,
                sampleRate: 1_200_000
            )[0]
            try expectEqual(uint8Frame.count, 2)
            try expectNear(Double(uint8Frame.samples[0]), -127.5 / 128, tolerance: 0)
            try expectNear(Double(uint8Frame.samples[1]), 127.5 / 128, tolerance: 0)
            try expectNear(Double(uint8Frame.samples[2]), 0.5 / 128, tolerance: 0)
            try expectNear(Double(uint8Frame.samples[3]), 0.5 / 128, tolerance: 0)

            let int16Body = spyInt16Bytes([.min, 0, .max, -1])
            let int16Frame = try SpyServerIQDecoder.decode(
                SpyServerMessage(messageType: 101, streamType: 1, body: int16Body),
                format: .signed16,
                centerFrequency: 100_000_000,
                sampleRate: 1_200_000
            )[0]
            try expectEqual(int16Frame.samples[0], -1)
            try expectEqual(int16Frame.samples[1], 0)
            try expectNear(Double(int16Frame.samples[2]), 32_767.0 / 32_768, tolerance: 0)
            try expectNear(Double(int16Frame.samples[3]), -1.0 / 32_768, tolerance: 0)

            let floatBody = spyFloat32Bytes([0.5, -0.25])
            let floatFrame = try SpyServerIQDecoder.decode(
                SpyServerMessage(messageType: 103, streamType: 1, body: floatBody),
                format: .float32,
                centerFrequency: 100_000_000,
                sampleRate: 1_200_000
            )[0]
            try expectEqual(floatFrame.samples, [0.5, -0.25])

            let gained = try SpyServerIQDecoder.decode(
                SpyServerMessage(messageType: 100, streamType: 1, flags: 6, body: [255, 255]),
                format: .unsigned8,
                centerFrequency: 100_000_000,
                sampleRate: 1_200_000
            )[0]
            let expected = (127.5 / 128) / pow(10.0, 6.0 / 20.0)
            try expectNear(Double(gained.samples[0]), expected, tolerance: 1e-7)
            try expectNear(Double(gained.samples[1]), expected, tolerance: 1e-7)

            let largeBody = [UInt8](repeating: 128, count: (SpyServerIQDecoder.maximumSamplesPerBuffer + 1) * 2)
            let chunks = try SpyServerIQDecoder.decode(
                SpyServerMessage(messageType: 100, streamType: 1, body: largeBody),
                format: .unsigned8,
                centerFrequency: 100_000_000,
                sampleRate: 1_200_000
            )
            try expectEqual(chunks.map(\.count), [16_384, 1])

            do {
                _ = try SpyServerIQDecoder.decode(
                    SpyServerMessage(messageType: 101, streamType: 1, body: [0, 0, 0]),
                    format: .signed16,
                    centerFrequency: 100_000_000,
                    sampleRate: 1_200_000
                )
                throw TestFailure("Partial SpyServer I/Q sample was accepted")
            } catch SDRError.io(let message) {
                try expect(message.contains("incomplete"))
            }
            do {
                let nan = spyFloat32Bytes([.nan, 0])
                _ = try SpyServerIQDecoder.decode(
                    SpyServerMessage(messageType: 103, streamType: 1, body: nan),
                    format: .float32,
                    centerFrequency: 100_000_000,
                    sampleRate: 1_200_000
                )
                throw TestFailure("Non-finite SpyServer sample was accepted")
            } catch SDRError.io(let message) {
                try expect(message.contains("non-finite"))
            }
            do {
                _ = try SpyServerIQDecoder.decode(
                    SpyServerMessage(messageType: 100, streamType: 1, flags: .max, body: [128, 128]),
                    format: .unsigned8,
                    centerFrequency: 100_000_000,
                    sampleRate: 1_200_000
                )
                throw TestFailure("Overflowing SpyServer digital gain was accepted")
            } catch SDRError.io(let message) {
                try expect(message.contains("digital gain"))
            }
        },
        TestCase(name: "localhost SpyServer mock handshakes selects decimation and streams indexed IQ") {
            let server = try LocalSpyServer()
            defer { server.cancel() }
            let configuration = ReceiverConfiguration(centerFrequency: 100_000_000, sampleRate: 1_024_000,
                                                      correctionPPM: 10)
            let info = SpyServerDeviceInfo(maximumSampleRate: 2_400_000, decimationStageCount: 5,
                                           minimumFrequency: 90_000_000, maximumFrequency: 100_000_000)
            let sync = SpyServerClientSync(iqCenterFrequency: 100_000_000)
            let appliedSync = SpyServerClientSync(iqCenterFrequency: 100_001_000)
            let int16Body = spyInt16Bytes([-32_768, 0, 32_767, -1])
            try await server.start(sessions: [.init(
                info: info,
                sync: sync,
                steps: [
                    .init(
                        commands: spyStartCommands(format: .signed16, decimation: 1, frequency: 100_001_000),
                        messages: [SpyServerMessage(messageType: 1, body: appliedSync.encoded),
                                   SpyServerMessage(messageType: 2)]
                    ),
                    .init(
                        commands: [spyEnableCommand(true)],
                        messages: [SpyServerMessage(messageType: 101, streamType: 1, sequenceNumber: 7,
                                                    body: int16Body)],
                        closeAfterSending: true
                    ),
                ]
            )])
            let descriptor = try DeviceDescriptor.spyServer(host: "127.0.0.1", port: server.port)
            let device = try await spyTimeout(seconds: 5) {
                try await HardwareManager(discoverPhysicalDevices: false).open(descriptor)
            }
            try expect(device is SpyServerDevice)
            try await spyTimeout(seconds: 5) { try await device.start(configuration: configuration) }
            let readback = await device.readback()
            try expectEqual(readback?.frequencyHz, 100_001_000)
            try expectEqual(readback?.sampleRateHz, 1_200_000)
            try expectEqual(readback?.bandwidthHz, 1_200_000)
            try expectEqual(readback?.input?.frequencyRangeHz, Double(info.minimumFrequency)...Double(info.maximumFrequency))
            try expect(readback?.input?.warning(at: 100_001_000) != nil)
            let iterator = SpyIteratorBox(device.samples().makeAsyncIterator())
            let frame = try await spyTimeout(seconds: 5) { await iterator.value.next() }
            guard let frame else {
                throw TestFailure("SpyServer stream ended before I/Q: \(String(describing: await device.lastError)); server: \(String(describing: server.failure))")
            }
            try expectEqual(frame.count, 2)
            try expectEqual(frame.firstSampleIndex, 0)
            try expectEqual(frame.sampleRate, 1_200_000)
            try expectEqual(frame.centerFrequency, 100_000_000)
            try expectEqual(frame.samples[0], -1)
            try expectEqual(frame.samples[1], 0)
            try expectNear(Double(frame.samples[2]), 32_767.0 / 32_768, tolerance: 0)
            try expectNear(Double(frame.samples[3]), -1.0 / 32_768, tolerance: 0)
            await device.stop()
        },
        TestCase(name: "localhost SpyServer mock honors forced uint8 format and updates tuning") {
            let server = try LocalSpyServer()
            defer { server.cancel() }
            let configuration = ReceiverConfiguration(centerFrequency: 100_000_000, sampleRate: 2_400_000)
            var updated = configuration
            updated.centerFrequency = 145_000_000
            updated.sampleRate = 1_024_000
            let info = SpyServerDeviceInfo(maximumSampleRate: 2_400_000, decimationStageCount: 5,
                                           forcedIQFormat: 1)
            let initialSync = SpyServerClientSync(iqCenterFrequency: 100_000_000)
            let updatedSync = SpyServerClientSync(iqCenterFrequency: 145_000_000)
            try await server.start(sessions: [.init(
                info: info,
                sync: initialSync,
                steps: [
                    .init(
                        commands: spyStartCommands(format: .unsigned8, decimation: 0, frequency: 100_000_000),
                        messages: [SpyServerMessage(messageType: 1, body: initialSync.encoded),
                                   SpyServerMessage(messageType: 2)]
                    ),
                    .init(
                        commands: [spyEnableCommand(true)],
                        messages: [SpyServerMessage(messageType: 100, streamType: 1, sequenceNumber: 1,
                                                    body: [0, 255])]
                    ),
                    .init(
                        commands: [spyEnableCommand(false), SpyServerCodec.command(.ping)],
                        messages: [SpyServerMessage(messageType: 2)]
                    ),
                    .init(
                        commands: spyStartCommands(format: .unsigned8, decimation: 1, frequency: 145_000_000).dropLast()
                            + [spyEnableCommand(true)],
                        messages: [SpyServerMessage(messageType: 1, body: updatedSync.encoded),
                                   SpyServerMessage(messageType: 100, streamType: 1, sequenceNumber: 9,
                                                    body: [128, 128, 255, 0])],
                        closeAfterSending: true
                    ),
                ]
            )])
            let descriptor = try DeviceDescriptor.spyServer(host: "127.0.0.1", port: server.port)
            let device = try await HardwareManager(discoverPhysicalDevices: false).open(descriptor)
            try await device.start(configuration: configuration)
            let iterator = SpyIteratorBox(device.samples().makeAsyncIterator())
            let first = try await spyTimeout(seconds: 5) { await iterator.value.next() }
            try expectEqual(first?.count, 1)
            try expectEqual(first?.firstSampleIndex, 0)
            try expectNear(Double(first?.samples[0] ?? 0), -127.5 / 128, tolerance: 0)
            try await device.update(configuration: updated)
            let second = try await spyTimeout(seconds: 5) { await iterator.value.next() }
            try expectEqual(second?.count, 2)
            try expectEqual(second?.firstSampleIndex, 1)
            try expectEqual(second?.sampleRate, 1_200_000)
            try expectEqual(second?.centerFrequency, 145_000_000)
            try expectEqual(second?.discontinuity, true)
            try expectEqual(await device.readback()?.frequencyHz, 145_000_000)
            await device.stop()
        },
        TestCase(name: "SpyServer update drains queued IQ through a pong barrier before retuning") {
            let server = try LocalSpyServer()
            defer { server.cancel() }
            let configuration = ReceiverConfiguration(centerFrequency: 100_000_000, sampleRate: 2_400_000)
            var updated = configuration
            updated.centerFrequency = 145_000_000
            updated.sampleRate = 1_024_000
            let info = SpyServerDeviceInfo(maximumSampleRate: 2_400_000, decimationStageCount: 5,
                                           forcedIQFormat: 1)
            let initialSync = SpyServerClientSync(iqCenterFrequency: 100_000_000)
            let updatedSync = SpyServerClientSync(iqCenterFrequency: 145_000_000)
            try await server.start(sessions: [.init(
                info: info,
                sync: initialSync,
                steps: [
                    .init(
                        commands: spyStartCommands(format: .unsigned8, decimation: 0, frequency: 100_000_000),
                        messages: [SpyServerMessage(messageType: 1, body: initialSync.encoded),
                                   SpyServerMessage(messageType: 2)]
                    ),
                    .init(
                        commands: [spyEnableCommand(true)],
                        messages: [
                            SpyServerMessage(messageType: 100, streamType: 1, sequenceNumber: 1,
                                             body: [0, 255]),
                            SpyServerMessage(messageType: 100, streamType: 1, sequenceNumber: 2,
                                             body: [255, 0]),
                        ]
                    ),
                    .init(
                        commands: [spyEnableCommand(false), SpyServerCodec.command(.ping)],
                        messages: [SpyServerMessage(messageType: 2)]
                    ),
                    .init(
                        commands: spyStartCommands(format: .unsigned8, decimation: 1, frequency: 145_000_000).dropLast()
                            + [spyEnableCommand(true)],
                        messages: [SpyServerMessage(messageType: 1, body: updatedSync.encoded),
                                   SpyServerMessage(messageType: 100, streamType: 1, sequenceNumber: 3,
                                                    body: [128, 128, 255, 0])]
                    ),
                ]
            )])
            let descriptor = try DeviceDescriptor.spyServer(host: "127.0.0.1", port: server.port)
            let device = try await HardwareManager(discoverPhysicalDevices: false).open(descriptor)
            try await device.start(configuration: configuration)
            try await device.update(configuration: updated)
            let iterator = SpyIteratorBox(device.samples().makeAsyncIterator())
            let first = try await spyTimeout(seconds: 5) { await iterator.value.next() }
            try expectEqual(first?.count, 1)
            try expectEqual(first?.firstSampleIndex, 0)
            try expectEqual(first?.sampleRate, 2_400_000)
            try expectEqual(first?.centerFrequency, 100_000_000)
            try expectNear(Double(first?.samples[0] ?? 0), -127.5 / 128, tolerance: 0)
            try expectNear(Double(first?.samples[1] ?? 0), 127.5 / 128, tolerance: 0)
            let second = try await spyTimeout(seconds: 5) { await iterator.value.next() }
            try expectEqual(second?.count, 1)
            try expectEqual(second?.firstSampleIndex, 1)
            try expectEqual(second?.sampleRate, 2_400_000)
            try expectEqual(second?.centerFrequency, 100_000_000)
            try expectNear(Double(second?.samples[0] ?? 0), 127.5 / 128, tolerance: 0)
            try expectNear(Double(second?.samples[1] ?? 0), -127.5 / 128, tolerance: 0)
            let third = try await spyTimeout(seconds: 5) { await iterator.value.next() }
            try expectEqual(third?.count, 2)
            try expectEqual(third?.firstSampleIndex, 2)
            try expectEqual(third?.sampleRate, 1_200_000)
            try expectEqual(third?.centerFrequency, 145_000_000)
            try expectEqual(third?.discontinuity, false)
            try expectEqual(await device.readback()?.frequencyHz, 145_000_000)
            await device.stop()
        },
        TestCase(name: "SpyServer cancelled connect cancels an accepted silent socket") {
            let server = try LocalSpyServer()
            defer { server.cancel() }
            try await server.start(sessions: [.init(silent: true)])
            let descriptor = try DeviceDescriptor.spyServer(host: "127.0.0.1", port: server.port)
            let connect = Task {
                try await SpyServerDevice.open(descriptor, connectionTimeoutNanoseconds: 10_000_000_000)
            }
            try await spyTimeout(seconds: 3) { await server.waitForConnection() }
            connect.cancel()
            do {
                _ = try await spyTimeout(seconds: 2) { try await connect.value }
                throw TestFailure("Cancelled SpyServer connect succeeded")
            } catch is CancellationError { }
        },
        TestCase(name: "SpyServer stop finishes while a remote read is pending") {
            let server = try LocalSpyServer()
            defer { server.cancel() }
            let configuration = ReceiverConfiguration()
            let sync = SpyServerClientSync(iqCenterFrequency: 100_000_000)
            try await server.start(sessions: [.init(
                info: SpyServerDeviceInfo(maximumSampleRate: 2_400_000, decimationStageCount: 5),
                sync: sync,
                steps: [
                    .init(
                        commands: spyStartCommands(format: .signed16, decimation: 0, frequency: 100_000_000),
                        messages: [SpyServerMessage(messageType: 1, body: sync.encoded),
                                   SpyServerMessage(messageType: 2)]
                    ),
                    .init(
                        commands: [spyEnableCommand(true)],
                        messages: [SpyServerMessage(messageType: 101, streamType: 1,
                                                    body: [0, 128, 0, 0])],
                        keepOpen: true
                    ),
                ]
            )])
            let descriptor = try DeviceDescriptor.spyServer(host: "127.0.0.1", port: server.port)
            let device = try await SpyServerDevice.open(descriptor)
            try await device.start(configuration: configuration)
            let iterator = SpyIteratorBox(device.samples().makeAsyncIterator())
            let frame = try await spyTimeout(seconds: 3) { await iterator.value.next() }
            try expectEqual(frame?.count, 1)
            try await Task.sleep(nanoseconds: 50_000_000)
            try await spyTimeout(seconds: 2) { await device.stop() }
            let end = try await spyTimeout(seconds: 2) { await iterator.value.next() }
            try expectEqual(end, nil)
        },
        TestCase(name: "SpyServer malformed IQ fails explicitly and clears readback") {
            let server = try LocalSpyServer()
            defer { server.cancel() }
            let configuration = ReceiverConfiguration()
            let sync = SpyServerClientSync(iqCenterFrequency: 100_000_000)
            try await server.start(sessions: [.init(
                info: SpyServerDeviceInfo(maximumSampleRate: 2_400_000, decimationStageCount: 5),
                sync: sync,
                steps: [
                    .init(
                        commands: spyStartCommands(format: .signed16, decimation: 0, frequency: 100_000_000),
                        messages: [SpyServerMessage(messageType: 1, body: sync.encoded),
                                   SpyServerMessage(messageType: 2)]
                    ),
                    .init(
                        commands: [spyEnableCommand(true)],
                        messages: [SpyServerMessage(messageType: 101, streamType: 1, body: [0, 0, 0])],
                        closeAfterSending: true
                    ),
                ]
            )])
            let descriptor = try DeviceDescriptor.spyServer(host: "127.0.0.1", port: server.port)
            let device = try await SpyServerDevice.open(descriptor)
            try await device.start(configuration: configuration)
            let iterator = SpyIteratorBox(device.samples().makeAsyncIterator())
            let frame = try await spyTimeout(seconds: 3) { await iterator.value.next() }
            try expectEqual(frame, nil)
            let error = await device.lastError
            guard case .io(let message) = error else {
                throw TestFailure("Expected malformed I/Q error, got \(String(describing: error))")
            }
            try expect(message.contains("incomplete"))
            try expectEqual(await device.readback(), nil)
            await device.stop()
        },
        TestCase(name: "SpyServer restart reconnects and resets indexed output") {
            let server = try LocalSpyServer()
            defer { server.cancel() }
            let configuration = ReceiverConfiguration()
            let sync = SpyServerClientSync(iqCenterFrequency: 100_000_000)
            func session(firstByte: UInt8) -> SpyMockSession {
                .init(
                    info: SpyServerDeviceInfo(maximumSampleRate: 2_400_000, decimationStageCount: 5),
                    sync: sync,
                    steps: [
                        .init(
                            commands: spyStartCommands(format: .signed16, decimation: 0, frequency: 100_000_000),
                            messages: [SpyServerMessage(messageType: 1, body: sync.encoded),
                                       SpyServerMessage(messageType: 2)]
                        ),
                        .init(
                            commands: [spyEnableCommand(true)],
                            messages: [SpyServerMessage(messageType: 101, streamType: 1, sequenceNumber: 1,
                                                        body: [firstByte, 128, 0, 0])],
                            closeAfterSending: true
                        ),
                    ]
                )
            }
            try await server.start(sessions: [session(firstByte: 0), session(firstByte: 255)])
            let descriptor = try DeviceDescriptor.spyServer(host: "127.0.0.1", port: server.port)
            let device = try await SpyServerDevice.open(descriptor)
            try await device.start(configuration: configuration)
            let firstIterator = SpyIteratorBox(device.samples().makeAsyncIterator())
            let first = try await spyTimeout(seconds: 3) { await firstIterator.value.next() }
            try expectEqual(first?.firstSampleIndex, 0)
            let firstEnd = try await spyTimeout(seconds: 3) { await firstIterator.value.next() }
            try expectEqual(firstEnd, nil)
            try expectEqual(await device.lastError, .disconnected)
            try await device.start(configuration: configuration)
            try expectEqual(await device.lastError, nil)
            let secondIterator = SpyIteratorBox(device.samples().makeAsyncIterator())
            let second = try await spyTimeout(seconds: 3) { await secondIterator.value.next() }
            try expectEqual(second?.firstSampleIndex, 0)
            try expectNear(Double(second?.samples[0] ?? 0), -32_513.0 / 32_768, tolerance: 0)
            try expectEqual(server.acceptedConnectionCount, 2)
            await device.stop()
        },
        TestCase(name: "SpyServer connection refusal and silent handshake have clear errors") {
            let listener = try LocalSpyServer()
            try await listener.start(sessions: [])
            let port = listener.port
            listener.cancel()
            try await Task.sleep(nanoseconds: 50_000_000)
            let descriptor = try DeviceDescriptor.spyServer(host: "127.0.0.1", port: port)
            do {
                _ = try await spyTimeout(seconds: 5) {
                    try await SpyServerDevice.open(descriptor, connectionTimeoutNanoseconds: 1_000_000_000)
                }
                throw TestFailure("SpyServer connection refusal was accepted")
            } catch SDRError.io(let message) {
                try expect(message.contains("Could not connect to SpyServer"), "Unexpected connection error: \(message)")
            }

            let silent = try LocalSpyServer()
            defer { silent.cancel() }
            try await silent.start(sessions: [.init(silent: true)])
            let silentDescriptor = try DeviceDescriptor.spyServer(host: "127.0.0.1", port: silent.port)
            do {
                _ = try await spyTimeout(seconds: 3) {
                    try await SpyServerDevice.open(silentDescriptor, connectionTimeoutNanoseconds: 1_000_000_000)
                }
                throw TestFailure("Silent SpyServer socket was accepted")
            } catch SDRError.io(let message) {
                try expect(message.contains("handshake timed out"), "Unexpected silent-handshake error: \(message)")
            }
        },
    ]
}

private func spyStartCommands(format: SpyServerIQFormat, decimation: UInt32, frequency: UInt32) -> [[UInt8]] {
    [
        SpyServerCodec.setting(.streamingMode, value: 1),
        SpyServerCodec.setting(.iqFormat, value: format.rawValue),
        SpyServerCodec.setting(.iqDecimation, value: decimation),
        SpyServerCodec.setting(.iqFrequency, value: frequency),
        SpyServerCodec.command(.ping),
    ]
}

private func spyEnableCommand(_ enabled: Bool) -> [UInt8] {
    SpyServerCodec.setting(.streamingEnabled, value: enabled ? 1 : 0)
}

private func spyInt16Bytes(_ values: [Int16]) -> [UInt8] {
    values.flatMap { value -> [UInt8] in
        let bits = UInt16(bitPattern: value)
        return [UInt8(truncatingIfNeeded: bits), UInt8(truncatingIfNeeded: bits >> 8)]
    }
}

private func spyFloat32Bytes(_ values: [Float]) -> [UInt8] {
    values.flatMap { SpyServerCodec.littleEndian($0.bitPattern) }
}

private func spyTimeout<T: Sendable>(
    seconds: Double,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        let box = SpyTimeoutContinuation(continuation)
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

private final class SpyTimeoutContinuation<T>: @unchecked Sendable {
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

private final class SpyIteratorBox<Value>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
}

private struct SpyMockStep: Sendable {
    var commands = [[UInt8]]()
    var messages = [SpyServerMessage]()
    var closeAfterSending = false
    var keepOpen = false
    var delay: Duration?
}

private struct SpyMockSession: Sendable {
    var info = SpyServerDeviceInfo()
    var sync = SpyServerClientSync()
    var steps = [SpyMockStep]()
    var silent = false
}

private final class LocalSpyServer: @unchecked Sendable {
    private let listener: NWListener
    private var task: Task<Void, Never>?
    private let lock = NSLock()
    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var serverError: Error?
    private var receiveRemainder = [UInt8]()
    private var connectionContinuation: AsyncStream<NWConnection>.Continuation?
    private var acceptedContinuation: CheckedContinuation<Void, Never>?
    private var activeConnection: NWConnection?
    private var readyPort: UInt16 = 0
    private var acceptedConnections = 0

    private var portValue: UInt16 {
        lock.withLock { readyPort }
    }

    var port: UInt16 { portValue }

    var failure: Error? {
        lock.lock()
        defer { lock.unlock() }
        return serverError
    }

    var acceptedConnectionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return acceptedConnections
    }

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
    }

    func start(sessions: [SpyMockSession]) async throws {
        lock.withLock {
            readyContinuation = nil
            serverError = nil
            acceptedConnections = 0
        }
        let (connections, connectionStreamContinuation) = AsyncStream<NWConnection>.makeStream()
        connectionContinuation = connectionStreamContinuation
        try await withCheckedThrowingContinuation { readyContinuation in
            lock.withLock { self.readyContinuation = readyContinuation }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                if case .ready = state {
                    self.listener.stateUpdateHandler = nil
                    guard let port = self.listener.port else {
                        self.fail(SDRError.io("Mock SpyServer listener has no port."))
                        return
                    }
                    let ready = self.lock.withLock { () -> CheckedContinuation<Void, Error>? in
                        self.readyPort = port.rawValue
                        let continuation = self.readyContinuation
                        self.readyContinuation = nil
                        return continuation
                    }
                    ready?.resume()
                } else if case let .failed(error) = state {
                    self.fail(error)
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                self.lock.lock()
                self.acceptedConnections += 1
                self.activeConnection = connection
                let accepted = self.acceptedContinuation
                self.acceptedContinuation = nil
                self.lock.unlock()
                accepted?.resume()
                connectionStreamContinuation.yield(connection)
            }
            listener.start(queue: .global())
        }
        task = Task { await self.serve(connections, sessions: sessions) }
    }

    private func serve(_ connections: AsyncStream<NWConnection>, sessions: [SpyMockSession]) async {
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
                let hello = try await receive(connection, count: SpyServerCodec.hello().count)
                try expectEqual(hello, SpyServerCodec.hello(), "Mock SpyServer received wrong HELLO")
                let handshake = SpyServerMessage(messageType: 0, body: session.info.encoded).encoded
                    + SpyServerMessage(messageType: 1, body: session.sync.encoded).encoded
                for chunk in stride(from: 0, to: handshake.count, by: 7) {
                    try await send(connection, bytes: Array(handshake[chunk..<min(chunk + 7, handshake.count)]))
                }
                for step in session.steps {
                    if let delay = step.delay { try await Task.sleep(for: delay) }
                    for expected in step.commands {
                        let actual = try await receive(connection, count: expected.count)
                        try expectEqual(actual, expected, "Mock SpyServer received wrong command")
                    }
                    for message in step.messages {
                        try await send(connection, bytes: message.encoded)
                    }
                    if step.closeAfterSending {
                        try await close(connection)
                        connection.cancel()
                        break
                    }
                    if step.keepOpen {
                        try await Task.sleep(nanoseconds: 30_000_000_000)
                        break
                    }
                }
            } catch {
                let cocoa = error as NSError
                if (cocoa.domain == NSPOSIXErrorDomain && cocoa.code == Int(ECANCELED)) ||
                    (error as? POSIXError)?.code == .ECANCELED ||
                    (cocoa.domain == NSPOSIXErrorDomain && cocoa.code == Int(EPIPE)) {
                    connection.cancel()
                    sessionIndex += 1
                    continue
                }
                if error is CancellationError {
                    connection.cancel()
                    return
                }
                fail(error)
                connection.cancel()
                return
            }
            lock.withLock { activeConnection = nil }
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
        lock.lock()
        let connection = activeConnection
        activeConnection = nil
        lock.unlock()
        connection?.cancel()
    }
}
