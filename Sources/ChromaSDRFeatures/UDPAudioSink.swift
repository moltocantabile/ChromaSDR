import ChromaSDRCore
import Foundation
import Network

public enum UDPAudioSinkError: LocalizedError, Equatable {
    case invalidHost(String)
    case invalidPort(UInt16)
    case notRunning
    case stopped

    public var errorDescription: String? {
        switch self {
        case let .invalidHost(host):
            "Invalid UDP audio host '\(host)'. Use a hostname or IP address without a scheme."
        case let .invalidPort(port):
            "Invalid UDP audio port \(port). Use a port from 1 to 65535."
        case .notRunning:
            "The UDP audio sender is not running."
        case .stopped:
            "The UDP audio sender stopped."
        }
    }
}

public struct UDPAudioSinkSnapshot: Sendable, Equatable {
    public let isEnabled: Bool
    public let isRunning: Bool
    public let host: String
    public let port: UInt16
    public let channelLayout: ChromaSDRCore.AudioChannelLayout
    public let pendingFrames: Int
    public let pendingBuffers: Int
    public let pendingMilliseconds: Double
    public let droppedFrames: UInt64
    public let invalidBuffers: UInt64
    public let submittedFrames: UInt64
    public let sentFrames: UInt64
    public let sentPackets: UInt64
    public let failedPackets: UInt64
    public let errorCount: UInt64
    public let lastError: String?

    public var status: String {
        if let lastError {
            return "UDP audio unavailable: \(lastError)"
        }
        guard isEnabled else { return "UDP audio off" }
        guard isRunning else { return "UDP audio starting" }
        return "UDP audio \(host):\(port)"
    }
}

/// Sender calls are serialized by the sink; at most one datagram is awaiting completion.
public protocol UDPAudioSending: Sendable {
    func start(host: String, port: UInt16) throws
    func send(_ payload: Data, completion: @escaping @Sendable (Error?) -> Void)
    func stop()
}

/// Bounded, non-blocking handoff for raw 48 kHz S16LE UDP audio.
/// The receive thread only validates and retains AudioBuffers. Encoding and network I/O
/// run on a serial utility queue, so a stalled receiver cannot block DSP progress.
public final class UDPAudioSink: @unchecked Sendable {
    public static let sampleRateHz = 48_000.0
    public static let payloadByteCount = 1_024

    public enum QueueLimits {
        public static let maximumPendingFrames = 48_000
        public static let maximumPendingBuffers = 64
    }

    private struct ActiveSend {
        let generation: UInt64
        let packets: [Data]
        let packetFrameCounts: [Int]
        var nextPacket: Int = 0
    }

    private let sender: any UDPAudioSending
    private let maximumPendingFrames: Int
    private let maximumPendingBuffers: Int
    private let lock = NSLock()
    private let worker = DispatchQueue(label: "ChromaSDR.UDPAudioSink", qos: .utility)
    private var pending: [ChromaSDRCore.AudioBuffer] = []
    private var pendingFrames = 0
    private var pendingBuffers = 0
    private var workerScheduled = false
    private var enabled = false
    private var running = false
    private var host = ""
    private var port: UInt16 = 0
    private var channelLayout: ChromaSDRCore.AudioChannelLayout = .mono
    private var generation: UInt64 = 0
    private var droppedFrames: UInt64 = 0
    private var invalidBuffers: UInt64 = 0
    private var submittedFrames: UInt64 = 0
    private var sentFrames: UInt64 = 0
    private var sentPackets: UInt64 = 0
    private var failedPackets: UInt64 = 0
    private var errorCount: UInt64 = 0
    private var lastError: String?

    // Worker-only state. The generation check abandons sends from stopped sessions.
    private var senderGeneration: UInt64?
    private var senderStarted = false
    private var sending = false
    private var activeSend: ActiveSend?

    public init(
        sender: any UDPAudioSending = UDPAudioNetworkSender(),
        maximumPendingFrames: Int = QueueLimits.maximumPendingFrames,
        maximumPendingBuffers: Int = QueueLimits.maximumPendingBuffers
    ) {
        self.sender = sender
        self.maximumPendingFrames = max(1, maximumPendingFrames)
        self.maximumPendingBuffers = max(1, maximumPendingBuffers)
    }

    deinit {
        sender.stop()
    }

    public func start(
        host: String,
        port: UInt16,
        channelLayout: ChromaSDRCore.AudioChannelLayout = .mono
    ) throws {
        let validatedHost = try Self.validateHost(host)
        guard port > 0 else { throw UDPAudioSinkError.invalidPort(port) }

        lock.lock()
        defer { lock.unlock() }
        if enabled, self.host == validatedHost, self.port == port, self.channelLayout == channelLayout {
            return
        }
        generation &+= 1
        enabled = true
        running = false
        self.host = validatedHost
        self.port = port
        self.channelLayout = channelLayout
        pending.removeAll(keepingCapacity: true)
        pendingFrames = 0
        pendingBuffers = 0
        lastError = nil
        scheduleWorkerLocked()
    }

    public func configure(
        enabled: Bool,
        host: String,
        port: UInt16,
        channelLayout: ChromaSDRCore.AudioChannelLayout = .mono
    ) throws {
        if enabled {
            try start(host: host, port: port, channelLayout: channelLayout)
        } else {
            stop()
        }
    }

    public func stop() {
        lock.lock()
        let wasActive = enabled || running || pendingFrames > 0 || workerScheduled
        generation &+= 1
        enabled = false
        running = false
        pending.removeAll(keepingCapacity: true)
        pendingFrames = 0
        pendingBuffers = 0
        lastError = nil
        if wasActive { scheduleWorkerLocked() }
        lock.unlock()
    }

    public func append(_ buffer: ChromaSDRCore.AudioBuffer) {
        guard !buffer.samples.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard enabled else { return }
        let frameCount = buffer.frameCount
        guard buffer.sampleRate == Self.sampleRateHz,
              buffer.samples.count % buffer.channelLayout.channelCount == 0,
              buffer.channelLayout == channelLayout else {
            invalidBuffers += 1
            droppedFrames += UInt64(frameCount)
            return
        }
        guard pendingBuffers < maximumPendingBuffers,
              frameCount <= maximumPendingFrames - pendingFrames else {
            droppedFrames += UInt64(frameCount)
            return
        }
        pending.append(buffer)
        pendingFrames += frameCount
        pendingBuffers += 1
        submittedFrames += UInt64(frameCount)
        scheduleWorkerLocked()
    }

    public func snapshot() -> UDPAudioSinkSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return UDPAudioSinkSnapshot(
            isEnabled: enabled,
            isRunning: running,
            host: host,
            port: port,
            channelLayout: channelLayout,
            pendingFrames: pendingFrames,
            pendingBuffers: pendingBuffers,
            pendingMilliseconds: Double(pendingFrames) * 1_000 / Self.sampleRateHz,
            droppedFrames: droppedFrames,
            invalidBuffers: invalidBuffers,
            submittedFrames: submittedFrames,
            sentFrames: sentFrames,
            sentPackets: sentPackets,
            failedPackets: failedPackets,
            errorCount: errorCount,
            lastError: lastError
        )
    }

    private func scheduleWorkerLocked() {
        guard !workerScheduled else { return }
        workerScheduled = true
        worker.async { [weak self] in self?.drain() }
    }

    private func drain() {
        lock.lock()
        let currentGeneration = generation
        if senderGeneration != currentGeneration {
            let stopPrevious = senderStarted
            senderStarted = false
            senderGeneration = nil
            sending = false
            activeSend = nil
            let shouldStart = enabled
            let startHost = host
            let startPort = port
            lock.unlock()
            if stopPrevious { sender.stop() }

            lock.lock()
            guard generation == currentGeneration, shouldStart, enabled else {
                finishDrainLocked()
                lock.unlock()
                return
            }
            lock.unlock()
            do {
                try sender.start(host: startHost, port: startPort)
            } catch {
                lock.lock()
                if generation == currentGeneration {
                    failLocked(error)
                }
                finishDrainLocked()
                lock.unlock()
                return
            }
            lock.lock()
            guard generation == currentGeneration, enabled else {
                finishDrainLocked()
                lock.unlock()
                sender.stop()
                return
            }
            senderStarted = true
            senderGeneration = currentGeneration
            running = true
        }
        guard enabled, !sending, let buffer = pending.first else {
            workerScheduled = false
            lock.unlock()
            return
        }
        pending.removeFirst()
        lock.unlock()

        let packets = Self.packetize(buffer)
        activeSend = ActiveSend(
            generation: currentGeneration,
            packets: packets,
            packetFrameCounts: packets.map { $0.count / (2 * buffer.channelLayout.channelCount) }
        )
        sendActivePacket()
    }

    private func finishDrainLocked() {
        workerScheduled = false
        if enabled { scheduleWorkerLocked() }
    }

    private func sendActivePacket() {
        guard let active = activeSend else { return }
        let packetIndex = active.nextPacket
        let packet = active.packets[packetIndex]
        let frameCount = active.packetFrameCounts[packetIndex]
        let isLast = packetIndex == active.packets.count - 1
        let completedGeneration = active.generation
        lock.lock()
        guard completedGeneration == generation, enabled else {
            activeSend = nil
            sending = false
            finishDrainLocked()
            lock.unlock()
            return
        }
        sending = true
        workerScheduled = false
        lock.unlock()
        sender.send(packet) { [weak self] error in
            guard let self else { return }
            self.worker.async {
                self.finishSend(
                    generation: completedGeneration,
                    packetIndex: packetIndex,
                    frameCount: frameCount,
                    isLast: isLast,
                    error: error
                )
            }
        }
    }

    private func finishSend(
        generation completedGeneration: UInt64,
        packetIndex: Int,
        frameCount: Int,
        isLast: Bool,
        error: Error?
    ) {
        lock.lock()
        guard completedGeneration == generation, enabled, sending else {
            lock.unlock()
            return
        }
        if let error {
            failedPackets += 1
            failLocked(error)
            generation &+= 1
            scheduleWorkerLocked()
            lock.unlock()
            return
        }
        guard var active = activeSend, active.generation == completedGeneration,
              active.nextPacket == packetIndex else {
            lock.unlock()
            return
        }
        sentPackets += 1
        sentFrames += UInt64(frameCount)
        pendingFrames -= frameCount
        sending = false
        if isLast {
            pendingBuffers -= 1
            activeSend = nil
            lock.unlock()
            drain()
        } else {
            active.nextPacket += 1
            activeSend = active
            lock.unlock()
            sendActivePacket()
        }
    }

    private func failLocked(_ error: Error) {
        enabled = false
        running = false
        lastError = error.localizedDescription
        errorCount += 1
        pending.removeAll(keepingCapacity: true)
        pendingFrames = 0
        pendingBuffers = 0
    }

    private static func packetize(_ buffer: ChromaSDRCore.AudioBuffer) -> [Data] {
        var bytes = [UInt8]()
        bytes.reserveCapacity(buffer.samples.count * 2)
        for sample in buffer.samples {
            let clamped = sample.isFinite ? min(max(sample, -1), 1) : 0
            let scale = clamped < 0 ? 32_768.0 : 32_767.0
            let word = UInt16(bitPattern: Int16((Double(clamped) * scale).rounded()))
            bytes.append(UInt8(word & 0xff))
            bytes.append(UInt8(word >> 8))
        }
        var packets = [Data]()
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + payloadByteCount, bytes.count)
            packets.append(Data(bytes[offset..<end]))
            offset = end
        }
        return packets
    }

    private static func validateHost(_ host: String) throws -> String {
        var trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            trimmed = String(trimmed.dropFirst().dropLast())
        }
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !trimmed.contains("/"), !trimmed.contains("\\"),
              !trimmed.contains("@"), !trimmed.contains("?"), !trimmed.contains("#") else {
            throw UDPAudioSinkError.invalidHost(host)
        }
        return trimmed
    }
}

/// Network.framework sender. A payload waiting for the UDP path to become ready is
/// retained here, which keeps the sink's one-in-flight bound intact.
public final class UDPAudioNetworkSender: UDPAudioSending, @unchecked Sendable {
    private struct PendingSend {
        let payload: Data
        let completion: @Sendable (Error?) -> Void
    }

    private let lock = NSLock()
    private var connection: NWConnection?
    private var pending: PendingSend?

    public init() {}

    public func start(host: String, port: UInt16) throws {
        guard let port = NWEndpoint.Port(rawValue: port) else {
            throw UDPAudioSinkError.invalidPort(port)
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .udp)
        lock.lock()
        let previous = self.connection
        let abandoned = pending
        self.connection = connection
        pending = nil
        lock.unlock()
        previous?.stateUpdateHandler = nil
        previous?.cancel()
        abandoned?.completion(UDPAudioSinkError.stopped)
        connection.stateUpdateHandler = { [weak self] state in
            self?.handleStateUpdate(state, for: connection)
        }
        connection.start(queue: .global(qos: .utility))
    }

    public func send(_ payload: Data, completion: @escaping @Sendable (Error?) -> Void) {
        lock.lock()
        guard let connection else {
            lock.unlock()
            completion(UDPAudioSinkError.notRunning)
            return
        }
        guard pending == nil else {
            lock.unlock()
            completion(UDPAudioSinkError.notRunning)
            return
        }
        pending = PendingSend(payload: payload, completion: completion)
        lock.unlock()
        sendIfReady(connection)
    }

    public func stop() {
        lock.lock()
        let connection = self.connection
        let abandoned = pending
        self.connection = nil
        pending = nil
        lock.unlock()
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        abandoned?.completion(UDPAudioSinkError.stopped)
    }

    private func handleStateUpdate(_ state: NWConnection.State, for connection: NWConnection) {
        switch state {
        case .ready:
            sendIfReady(connection)
        case let .failed(error), let .waiting(error):
            fail(connection, error: error)
        case .cancelled:
            fail(connection, error: UDPAudioSinkError.stopped)
        default:
            break
        }
    }

    private func sendIfReady(_ connection: NWConnection) {
        lock.lock()
        guard self.connection === connection, connection.state == .ready, let pending else {
            lock.unlock()
            return
        }
        self.pending = nil
        lock.unlock()
        connection.send(content: pending.payload, completion: .contentProcessed { error in
            pending.completion(error)
        })
    }

    private func fail(_ connection: NWConnection, error: Error) {
        lock.lock()
        guard self.connection === connection else {
            lock.unlock()
            return
        }
        let abandoned = pending
        pending = nil
        lock.unlock()
        connection.cancel()
        abandoned?.completion(error)
    }
}
