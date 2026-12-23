import ChromaSDRCore
import Foundation
import Network

package enum TrafficWire {
    /// Mode-S Beast long frame, with a free-running 12 MHz sample clock.
    package static func beast(_ message: ADSBMessage, seconds: Double, signalDBFS: Double) -> Data {
        let clock = seconds.isFinite && seconds > 0 ? seconds.truncatingRemainder(dividingBy: 0x1p48 / 12e6) : 0
        let ticks = UInt64((clock * 12e6).rounded())
        let amplitude = signalDBFS.isFinite ? pow(10, min(0, signalDBFS) / 20) : 0
        var data = Data([0x1a, 0x33])
        func append(_ byte: UInt8) {
            data.append(byte)
            if byte == 0x1a { data.append(byte) }
        }
        for shift in stride(from: 40, through: 0, by: -8) {
            append(UInt8(truncatingIfNeeded: ticks >> shift))
        }
        append(UInt8(max(1, (amplitude * 255).rounded())))
        for byte in message.bytes { append(byte) }
        return data
    }

    /// AIVDM uses the message bytes in MSB order, without the HDLC flags and FCS.
    package static func nmea(_ payload: [UInt8], channelB: Bool, sequence: UInt8) -> [Data] {
        guard (5...126).contains(payload.count) else { return [] }
        var text = [UInt8]()
        let bits = payload.count * 8
        for start in stride(from: 0, to: bits, by: 6) {
            var value: UInt8 = 0
            for i in start..<(start + 6) {
                value <<= 1
                if i < bits { value |= (payload[i / 8] >> (7 - i % 8)) & 1 }
            }
            text.append(value + (value < 40 ? 48 : 56))
        }
        let count = (text.count + 59) / 60
        let id = count == 1 ? "" : String(sequence % 10)
        return (0..<count).map { index in
            let end = min(text.count, (index + 1) * 60)
            let fragment = String(decoding: text[(index * 60)..<end], as: UTF8.self)
            let fill = index == count - 1 ? text.count * 6 - bits : 0
            let body = "AIVDM,\(count),\(index + 1),\(id),\(channelB ? "B" : "A"),\(fragment),\(fill)"
            let checksum = body.utf8.reduce(UInt8(0), ^)
            return Data(("!" + body + String(format: "*%02X\r\n", checksum)).utf8)
        }
    }
}

/// One output per live receiver. Network state is confined to queue. Receiver callbacks
/// never wait on a slow reader. Both the ingress queue and per-client writes are bounded.
package final class TrafficOutput: @unchecked Sendable {
    package enum Destination: Sendable, Equatable {
        case beast(port: UInt16)
        case ais(host: String, port: UInt16)
    }

    package struct Status: Sendable {
        package var port: UInt16?
        package var clients = 0
        package var sent = 0
        package var dropped = 0
        package var error: String?
        package var stopped = false
    }

    private let queue = DispatchQueue(label: "ChromaSDR.TrafficOutput", qos: .utility)
    private let capacity = DispatchSemaphore(value: 128)
    private let lock = NSLock()
    private var status = Status()
    private var listener: NWListener?
    private var endpoints = [ObjectIdentifier: NWConnection]()
    private var pending = [ObjectIdentifier: Int]()
    private var sequence: UInt8 = 0
    package let destination: Destination
    package var snapshot: Status { lock.withLock { status } }

    package init(_ destination: Destination) {
        self.destination = destination
        queue.async { [self] in open() }
    }

    private func open() {
        guard !snapshot.stopped else { return }
        switch destination {
        case .beast(let number):
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .init(integerLiteral: number))
            do {
                let server = try NWListener(using: parameters)
                server.newConnectionHandler = { [weak self] client in
                    guard let self, !self.snapshot.stopped, self.endpoints.count < 6 else {
                        client.cancel()
                        return
                    }
                    self.attach(client)
                }
                server.stateUpdateHandler = { [weak self, weak server] state in
                    guard let self, let server, self.listener === server else { return }
                    switch state {
                    case .ready: self.lock.withLock { self.status.port = server.port?.rawValue }
                    case .failed(let error), .waiting(let error): self.close(error.localizedDescription)
                    default: break
                    }
                }
                listener = server
                server.start(queue: queue)
            } catch { close(error.localizedDescription) }
        case let .ais(host, port):
            let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
            guard port > 0, !host.isEmpty, !host.contains(where: \.isWhitespace) else {
                close("Enter a valid AIS host and UDP port.")
                return
            }
            attach(NWConnection(host: NWEndpoint.Host(host), port: .init(integerLiteral: port), using: .udp))
        }
    }

    private func attach(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        endpoints[id] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.endpoints[id] === connection else { return }
            switch state {
            case .ready:
                self.pending[id] = 0
                self.lock.withLock {
                    if case .ais(_, let port) = self.destination { self.status.port = port }
                    else { self.status.clients = self.pending.count }
                }
                if case .beast = self.destination { self.watchClient(connection) }
            case .failed(let error), .waiting(let error): self.remove(connection, error: error)
            case .cancelled: self.remove(connection)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private func watchClient(_ client: NWConnection) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self, weak client] _, _, eof, error in
            guard let self, let client, self.endpoints[ObjectIdentifier(client)] != nil else { return }
            if eof || error != nil { self.remove(client) }
            else { self.watchClient(client) }
        }
    }

    private func remove(_ client: NWConnection, error: Error? = nil) {
        let id = ObjectIdentifier(client)
        guard endpoints.removeValue(forKey: id) != nil else { return }
        pending[id] = nil
        lock.withLock { status.clients = pending.count }
        client.cancel()
        if case .ais = destination { close(error?.localizedDescription ?? "AIS connection closed.") }
    }

    package func publish(_ message: ADSBMessage, seconds: Double, signalDBFS: Double) {
        guard case .beast = destination, snapshot.clients > 0 else { return }
        enqueue { _ in [TrafficWire.beast(message, seconds: seconds, signalDBFS: signalDBFS)] }
    }

    package func publish(_ payload: [UInt8], channelB: Bool) {
        guard case .ais = destination else { return }
        enqueue { TrafficWire.nmea(payload, channelB: channelB, sequence: $0) }
    }

    private func enqueue(_ encode: @escaping @Sendable (UInt8) -> [Data]) {
        guard !snapshot.stopped else { return }
        guard capacity.wait(timeout: .now()) == .success else {
            lock.withLock { status.dropped += 1 }
            return
        }
        queue.async { [self] in
            defer { capacity.signal() }
            guard !snapshot.stopped else { return }
            let packets = encode(sequence)
            if packets.count > 1 { sequence = (sequence + 1) % 10 }
            if pending.isEmpty { lock.withLock { status.dropped += 1 } }
            for (id, connection) in endpoints {
                guard let count = pending[id] else { continue }
                guard count + packets.count <= 32 else {
                    lock.withLock { status.dropped += 1 }
                    continue
                }
                pending[id] = count + packets.count
                for data in packets {
                    connection.send(content: data, completion: .contentProcessed { [weak self, weak connection] error in
                        guard let self, let connection, self.endpoints[id] === connection else { return }
                        self.pending[id]? -= 1
                        if let error { self.remove(connection, error: error) }
                        else { self.lock.withLock { self.status.sent += 1 } }
                    })
                }
            }
        }
    }

    package func stop() {
        lock.withLock { status.stopped = true }
        queue.async { [self] in close(nil) }
    }

    private func close(_ failure: String?) {
        listener?.cancel()
        listener = nil
        for client in endpoints.values { client.cancel() }
        pending.removeAll()
        endpoints.removeAll()
        lock.withLock {
            status.stopped = true
            status.error = failure ?? status.error
            status.port = nil
            status.clients = 0
        }
    }

    deinit {
        listener?.cancel()
        for client in endpoints.values { client.cancel() }
    }
}
