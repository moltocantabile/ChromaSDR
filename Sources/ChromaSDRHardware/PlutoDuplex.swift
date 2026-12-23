import ChromaSDRCore
import Foundation

// Keep the original names available to clients of the native Pluto interface.
public typealias PlutoIQBurst = TXIQBurst
public typealias PlutoTXReadback = TXReadback
public typealias PlutoTXOffReport = TXOffReport
public typealias PlutoDuplexDevice = DuplexRadio

public protocol DuplexSDRDevice: SDRDevice {
    func receiveGainDB() async -> Double?
    func configureTransmit(_ configuration: TransmitConfiguration) async throws -> TXReadback
    func transmit(_ burst: TXIQBurst, configuration: TransmitConfiguration) async throws -> TXOffReport
    /// The waveform duration describes a block. Supply exactly the requested I/Q pairs or [] at EOF.
    /// Progress reports the cumulative number of complex samples queued for transmission.
    func streamTransmit(configuration: TransmitConfiguration,
                        source: @escaping @Sendable (Int) throws -> [Int16],
                        progress: @escaping @Sendable (Int) -> Void) async throws -> TXOffReport
    func stopTransmit() async -> TXOffReport
    func disconnect() async
    func synchronousTXOff() -> TXOffReport?
}

public extension DuplexSDRDevice {
    func receiveGainDB() async -> Double? { await readback()?.gainDB }

    func streamTransmit(configuration: TransmitConfiguration,
                        source: @escaping @Sendable (Int) throws -> [Int16],
                        progress: @escaping @Sendable (Int) -> Void) async throws -> TXOffReport {
        throw SDRError.unsupported("This device does not support continuous transmission")
    }
}

/// Validated signed 12-bit I/Q codes, interleaved I then Q. Each backend converts
/// them to its own stream format at the point of transfer.
public struct TXIQBurst: Sendable, Equatable {
    public let waveform: TXWaveform
    public let samples: [Int16]
    /// Native Pluto representation for callers that need the raw bytes.
    public var encoded: [UInt8] { PlutoDuplexCodec.encodedSamples(samples) }
    public let sampleCount: Int

    public init(waveform: TXWaveform, samples: [Int16], policy: DuplexPolicy = .cable) throws {
        try policy.validateWaveform(waveform)
        guard !samples.isEmpty, samples.count % 2 == 0 else {
            throw DuplexError.invalidConfiguration("TX requires a nonempty, complete I/Q sample array")
        }
        let complexSamples = samples.count / 2
        let expected = waveform.durationSeconds * waveform.sampleRate
        guard expected.isFinite, expected <= Double(Int.max),
              abs(Double(complexSamples) - expected) <= 0.5 else {
            throw DuplexError.invalidConfiguration("TX sample count must equal duration × sample rate within half a complex sample")
        }
        try TXIQBurst.validatePeak(samples, limitDBFS: waveform.peakDBFS)
        self.waveform = waveform
        self.samples = samples
        self.sampleCount = complexSamples
    }

    static func validatePeak(_ samples: [Int16], limitDBFS: Double) throws {
        let limit = 2_048 * pow(10, limitDBFS / 20)
        let limitSquared = limit * limit
        try samples.withUnsafeBufferPointer { codes in
            var index = 0
            while index < codes.count {
                let i = Int(codes[index])
                let q = Int(codes[index + 1])
                guard i >= -2_048, i <= 2_047, q >= -2_048, q <= 2_047 else {
                    throw DuplexError.invalidConfiguration("TX samples must be signed 12-bit codes in -2048...2047")
                }
                guard Double(i * i + q * q) <= limitSquared else {
                    throw DuplexError.invalidConfiguration("TX I/Q magnitude exceeds the declared dBFS")
                }
                index += 2
            }
        }
    }

    public func configuration(_ configuration: TransmitConfiguration) -> TransmitConfiguration {
        TransmitConfiguration(
            id: configuration.id, device: configuration.device, sessionID: configuration.sessionID,
            loHz: configuration.loHz, sampleRate: configuration.sampleRate,
            bandwidthHz: configuration.bandwidthHz, attenuationDB: configuration.attenuationDB,
            externalAttenuationDB: configuration.externalAttenuationDB, waveform: waveform,
            antenna: configuration.antenna
        )
    }
}

public enum PlutoDuplexCodec {
    /// libiio 1.0 returns a pointer to struct iio_data_format. Pluto reports either
    /// a signed 16-bit container or the 12-bit field within it. We always clear the low nibble.
    package static func sampleFormat(_ raw: UnsafeRawPointer) -> String {
        let length = raw.load(as: UInt32.self)
        let bits = raw.load(fromByteOffset: 4, as: UInt32.self)
        let shift = raw.load(fromByteOffset: 8, as: UInt32.self)
        let sign = raw.load(fromByteOffset: 12, as: UInt8.self) == 1 ? "s" : "u"
        let endian = raw.load(fromByteOffset: 14, as: UInt8.self) == 1 ? "be" : "le"
        return "\(endian):\(sign)\(bits)/\(length)<<\(shift)"
    }

    public static func bufferStopFailures(code: Int?, subsequentFailures: [String],
                                          cancelled: Bool = false) -> [String] {
        guard let code, code < 0 else { return [] }
        // libiio cancellation can invalidate the descriptor before the explicit stop.
        if cancelled, code == -Int(EBADF), subsequentFailures.isEmpty { return [] }
        return ["iio_buffer_stream_stop failed (\(code))"]
    }

    public static func isSupportedModel(_ model: String) -> Bool {
        let normalized = model.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)).lowercased()
        return normalized.contains("pluto") || ["ad9361", "ad9363a", "ad9364"].contains(normalized)
    }

    /// Some Pluto firmware reports no scan-channel format; four-byte I/Q size still bounds the hardware mapping.
    public static func isSupportedSampleFormat(_ format: String?) -> Bool {
        guard let format else { return true }
        let normalized = format.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        if normalized.isEmpty { return true }
        return ["le:s12/16<<4", "le:s16/16<<0"].contains(normalized.lowercased())
    }

    public static func encodedSamples(_ samples: [Int16]) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: samples.count * 2)
        bytes.withUnsafeMutableBytes { raw in
            if let destination = raw.baseAddress { encode(samples, into: destination) }
        }
        return bytes
    }

    /// The destination must have at least two bytes per code, as checked by the driver.
    fileprivate static func encode(_ samples: [Int16], into destination: UnsafeMutableRawPointer) {
        samples.withUnsafeBufferPointer { source in
            for i in source.indices {
                let value = (source[i] << 4).littleEndian
                destination.storeBytes(of: value, toByteOffset: i * 2, as: Int16.self)
            }
        }
    }

    public static func boundConfiguration(_ configuration: TransmitConfiguration, burst: TXIQBurst) -> TransmitConfiguration {
        burst.configuration(configuration)
    }

    public static func attenuationValue(_ db: Double, policy: DuplexPolicy = .cable) throws -> String {
        guard db.isFinite, db >= policy.minimumAttenuationDB, db <= policy.maximumAttenuationDB,
              (db / policy.attenuationStepDB).rounded() == db / policy.attenuationStepDB else {
            throw DuplexError.invalidConfiguration(
                "TX attenuation must be within \(String(format: "%g", policy.minimumAttenuationDB))...\(String(format: "%g", policy.maximumAttenuationDB)) dB in \(String(format: "%g", policy.attenuationStepDB)) dB steps"
            )
        }
        return String(format: "%.2f", db)
    }
}

public struct TXReadback: Sendable, Equatable {
    public let serialNumber: String
    public let uri: String
    public let model: String
    public let firmware: String
    public let loHz: Double
    public let sampleRateHz: Double
    public let bandwidthHz: Double
    public let attenuationDB: Double
    public let rfPort: String
    public let ensmMode: String
    public let ddsRaw: [String]
    public let sampleSize: Int
    public let sampleFormat: String
    public let outputBuffer: Bool

    public init(serialNumber: String, uri: String, model: String, firmware: String,
                loHz: Double, sampleRateHz: Double, bandwidthHz: Double, attenuationDB: Double,
                rfPort: String, ensmMode: String, ddsRaw: [String], sampleSize: Int,
                sampleFormat: String, outputBuffer: Bool) {
        self.serialNumber = serialNumber
        self.uri = uri
        self.model = model
        self.firmware = firmware
        self.loHz = loHz
        self.sampleRateHz = sampleRateHz
        self.bandwidthHz = bandwidthHz
        self.attenuationDB = attenuationDB
        self.rfPort = rfPort
        self.ensmMode = ensmMode
        self.ddsRaw = ddsRaw
        self.sampleSize = sampleSize
        self.sampleFormat = sampleFormat
        self.outputBuffer = outputBuffer
    }
}

public struct TXOffReport: Sendable, Equatable {
    public let steps: [DuplexKillSwitchStep]
    public let failures: [String]
    public let reason: String

    public init(steps: [DuplexKillSwitchStep], failures: [String], reason: String) {
        self.steps = steps
        self.failures = failures
        self.reason = reason
    }
    public var txOffVerified: Bool { failures.isEmpty }
    public var summary: String {
        txOffVerified ? "TX software shutdown completed: \(reason)" : "TX-OFF UNVERIFIED: \(reason): \(failures.joined(separator: "; "))"
    }
}

package protocol DuplexBackend: Sendable {
    func open(uri: String) throws
    func preflight(_ configuration: TransmitConfiguration) throws -> TXReadback
    func configure(_ configuration: TransmitConfiguration) throws -> TXReadback
    func startBurst(_ burst: TXIQBurst) throws
    func pushStreamBlock(_ samples: [Int16]) throws
    func kill(_ reason: String, drain: Bool) -> TXOffReport
}

package struct DuplexScheduler {
    var after: (@escaping @Sendable () -> Void, Double) -> Void = { action, delay in
        DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: action)
    }
    var wait: (DispatchSemaphore, TimeInterval) -> Bool = { semaphore, timeout in
        semaphore.wait(timeout: .now() + timeout) == .success
    }

    package init(after: @escaping (@escaping @Sendable () -> Void, Double) -> Void = { action, delay in
        DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: action)
    }, wait: @escaping (DispatchSemaphore, TimeInterval) -> Bool = { semaphore, timeout in
        semaphore.wait(timeout: .now() + timeout) == .success
    }) {
        self.after = after
        self.wait = wait
    }
}

/// Shared by Stop, cancellation, errors and the independent watchdog. No actor hop occurs in kill.
package final class DuplexRuntime: @unchecked Sendable {
    private let backend: any DuplexBackend
    private let policy: DuplexPolicy
    private let scheduler: DuplexScheduler
    private let contextTimeoutSeconds: TimeInterval
    private let guardSeconds: TimeInterval
    // Stop changes the state immediately, then waits for any libiio settings I/O to finish.
    private let settingsLock = NSLock()
    private let lock = NSLock()
    private let signal = DispatchSemaphore(value: 0)
    private let killDone = DispatchGroup()
    private var state: DuplexState = .idle
    private var configuration: TransmitConfiguration?
    private var configuredSerial: String?
    private var configuredPort: String?
    private var killStarted = false
    private var hardwareTouched = false
    private var report: TXOffReport?
    private var streamCompletion: CheckedContinuation<TXOffReport, any Error>?
    private var queuedSamples = 0

    package init(backend: any DuplexBackend, policy: DuplexPolicy = .cable,
                 scheduler: DuplexScheduler = DuplexScheduler(),
                 contextTimeoutSeconds: TimeInterval = 2, guardSeconds: TimeInterval = 0.25) {
        self.backend = backend
        self.policy = policy
        self.scheduler = scheduler
        self.contextTimeoutSeconds = contextTimeoutSeconds
        self.guardSeconds = guardSeconds
    }

    package var currentState: DuplexState { lock.lock(); defer { lock.unlock() }; return state }
    package var offReport: TXOffReport? { lock.lock(); defer { lock.unlock() }; return report }

    package func open(uri: String) throws {
        lock.lock(); defer { lock.unlock() }
        try backend.open(uri: uri)
    }

    package func configure(_ requested: TransmitConfiguration) throws -> TXReadback {
        do {
            return try settingsLock.withLock { try configureLocked(requested) }
        } catch {
            _ = stop(error: error)
            throw error
        }
    }

    private func configureLocked(_ requested: TransmitConfiguration) throws -> TXReadback {
        guard currentState == .idle else {
            throw DuplexError.invalidTransition("Open a new TX session to configure this radio")
        }
        try Task.checkCancellation()
        try policy.validate(requested)
        if requested.device.transport == .soapy { hardwareTouched = true }
        let initial = try backend.preflight(requested)
        try verifyIdentity(initial, requested.device)
        guard !initial.rfPort.isEmpty else { throw SDRError.io("Pluto did not report its TX port.") }
        try Task.checkCancellation()
        guard currentState == .idle else { throw DuplexError.invalidTransition("TX stopped during preflight") }
        hardwareTouched = true
        let applied = try backend.configure(requested)
        configuredSerial = initial.serialNumber
        configuredPort = requested.antenna ?? initial.rfPort
        try verify(applied, requested)
        try Task.checkCancellation()
        configuration = requested
        try transition(from: .idle, to: .configured)
        return applied
    }

    private func transition(from previous: DuplexState, to next: DuplexState) throws {
        try lock.withLock {
            guard state == previous else { throw DuplexError.invalidTransition("TX stopped during setup") }
            state = next
        }
    }

    private func prepareTransmit(_ requested: TransmitConfiguration) throws {
        try settingsLock.withLock {
            if currentState == .idle { _ = try configureLocked(requested) }
            guard currentState == .configured, configuration == requested else {
                throw DuplexError.invalidTransition("The TX session ended or its settings changed")
            }
            try Task.checkCancellation()
            try verify(try backend.preflight(requested), requested)
            try Task.checkCancellation()
            try transition(from: .configured, to: .transmitting)
        }
    }

    package func transmit(_ burst: TXIQBurst, configuration requested: TransmitConfiguration) throws -> TXOffReport {
        do {
            guard burst.waveform == requested.waveform else {
                throw DuplexError.invalidConfiguration("Waveform does not match the TX settings")
            }
            try prepareTransmit(requested)
        } catch {
            _ = stop(error: error)
            throw error
        }
        let duration = burst.waveform.durationSeconds
        if requested.device.transport == .soapy {
            // writeStream sends finite noncyclic packets. Its final write can trail the RF
            // duration, so the producer signals completion and the watchdog bounds stalls.
            scheduler.after({ [weak self] in self?.kill(.watchdogExpired) },
                            duration + contextTimeoutSeconds + guardSeconds)
            do {
                try Task.checkCancellation()
                try backend.startBurst(burst)
                guard let final = kill(.burstComplete), final.txOffVerified else {
                    throw SDRError.io(offReport?.summary ?? "TX cleanup did not finish")
                }
                guard final.reason != DuplexKillReason.watchdogExpired.rawValue else {
                    throw SDRError.io("SoapySDR burst timed out.")
                }
                return final
            } catch {
                _ = stop(error: error)
                throw error
            }
        }
        let waitSeconds = min(duration + guardSeconds, contextTimeoutSeconds + guardSeconds)
        // The watchdog must already cover a producer blocked inside libiio startup.
        scheduler.after({ [weak self] in self?.kill(.burstComplete) }, duration)
        scheduler.after({ [weak self] in self?.kill(.watchdogExpired) }, duration + guardSeconds)
        do {
            try Task.checkCancellation()
            guard currentState == .transmitting else { throw SDRError.io("TX stopped before startup") }
            try backend.startBurst(burst)
            guard currentState == .transmitting else { throw SDRError.io("TX stopped during startup") }
        } catch {
            _ = stop(error: error)
            throw error
        }
        let finished = scheduler.wait(signal, waitSeconds)
        let final = stop(error: finished ? nil : DuplexError.invalidTransition("TX cleanup deadline expired; TX-OFF UNVERIFIED"))
        guard let final, final.txOffVerified else {
            throw DuplexError.invalidTransition(final?.summary ?? "TX cleanup did not finish")
        }
        return final
    }

    package func streamTransmit(configuration requested: TransmitConfiguration,
                                source: @escaping @Sendable (Int) throws -> [Int16],
                                progress: @escaping @Sendable (Int) -> Void) async throws -> TXOffReport {
        let size = (requested.waveform.durationSeconds * requested.sampleRate).rounded()
        do {
            guard let count = Int(exactly: size), count > 0, count <= Int.max / 4 else {
                throw DuplexError.invalidConfiguration("Invalid TX block sample count")
            }
            try prepareTransmit(requested)
            return try await withCheckedThrowingContinuation { completion in
                let active = lock.withLock {
                    guard state == .transmitting else { return false }
                    streamCompletion = completion
                    return true
                }
                guard active else {
                    completion.resume(throwing: DuplexError.invalidTransition("TX stopped before startup"))
                    return
                }
                watchStream(since: 0)
                // Stop can finish even if the input callback stalls. Only backend I/O borrows
                // the stream resources and shutdown joins that I/O before freeing them.
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    do {
                        while currentState == .transmitting {
                            let samples = try source(count)
                            guard currentState == .transmitting else { return }
                            if samples.isEmpty {
                                kill(.streamComplete)
                                return
                            }
                            guard samples.count == count * 2 else {
                                throw DuplexError.invalidConfiguration("Incomplete TX I/Q block")
                            }
                            try TXIQBurst.validatePeak(samples, limitDBFS: requested.waveform.peakDBFS)
                            try backend.pushStreamBlock(samples)
                            let total = lock.withLock {
                                guard state == .transmitting else { return 0 }
                                queuedSamples += count
                                return queuedSamples
                            }
                            guard total > 0 else { return }
                            progress(total)
                        }
                    } catch {
                        stop(error: error)
                    }
                }
            }
        } catch {
            stop(error: error)
            throw error
        }
    }

    // A single independent timer observes progress. No per-block timers or total airtime limit.
    private func watchStream(since previous: Int) {
        scheduler.after({ [weak self] in
            guard let self else { return }
            let latest = lock.withLock { state == .transmitting ? queuedSamples : nil }
            guard let latest else { return }
            if latest == previous {
                kill(.watchdogExpired, error: SDRError.io("TX stream stopped making progress"))
            } else {
                watchStream(since: latest)
            }
        }, contextTimeoutSeconds + guardSeconds)
    }

    @discardableResult
    package func stop(error: (any Error)? = nil) -> TXOffReport? {
        kill(error == nil ? .stopped : .error, error: error)
    }

    package func disconnect() {
        _ = stop(error: DuplexError.invalidTransition("Device disconnected"))
    }

    deinit { _ = kill(.error) }

    private func verifyIdentity(_ readback: TXReadback, _ device: DeviceDescriptor) throws {
        if device.transport == .soapy {
            guard readback.uri == device.id,
                  device.serialNumber == nil || device.serialNumber == readback.serialNumber,
                  configuredSerial == nil || configuredSerial == readback.serialNumber else {
                throw SDRError.io("SoapySDR device changed. Read capabilities again before transmitting.")
            }
            return
        }
        guard device.transport == .pluto, readback.uri == device.id, !readback.serialNumber.isEmpty,
              device.serialNumber == nil || device.serialNumber == readback.serialNumber,
              configuredSerial == nil || configuredSerial == readback.serialNumber else {
            throw SDRError.io("Pluto identity changed. Refresh the device list before transmitting.")
        }
    }

    private func verify(_ readback: TXReadback, _ configuration: TransmitConfiguration) throws {
        try verifyIdentity(readback, configuration.device)
        if let tx = configuration.device.transmit {
            guard readback.outputBuffer, readback.sampleFormat == tx.format,
                  readback.loHz > 0, abs(readback.loHz - configuration.loHz) <= configuration.device.transport.loToleranceHz,
                  readback.sampleRateHz > 0,
                  abs(readback.sampleRateHz - configuration.sampleRate) <= configuration.device.transport.sampleRateToleranceHz,
                  tx.bandwidthsHz.isEmpty || abs(readback.bandwidthHz - configuration.bandwidthHz) <= 1,
                  tx.gainRangeDB == nil || abs(readback.attenuationDB - configuration.attenuationDB) <= 0.01,
                  readback.rfPort == configuredPort else {
                throw SDRError.io("SoapySDR TX settings differ from the request. Radio returned \(readback.loHz) Hz, \(readback.sampleRateHz) S/s, \(readback.bandwidthHz) Hz bandwidth, \(readback.attenuationDB) dB, \(readback.rfPort).")
            }
            return
        }
        guard readback.outputBuffer, readback.sampleSize == 4,
              PlutoDuplexCodec.isSupportedSampleFormat(readback.sampleFormat),
              abs(readback.loHz - configuration.loHz) <= configuration.device.transport.loToleranceHz,
              abs(readback.sampleRateHz - configuration.sampleRate) <= configuration.device.transport.sampleRateToleranceHz,
              readback.bandwidthHz == configuration.bandwidthHz,
              readback.attenuationDB == configuration.attenuationDB,
              readback.rfPort == configuredPort, readback.ensmMode.lowercased() == "fdd",
              readback.ddsRaw.count == 4, readback.ddsRaw.allSatisfy({ Double($0) == 0 }),
              PlutoDuplexCodec.isSupportedModel(readback.model),
              ["v0.38", "v0.39"].contains(where: {
                  readback.firmware.lowercased() == $0 || readback.firmware.lowercased().hasPrefix($0 + "-")
              }) else {
            throw SDRError.unsupported("Pluto TX capability/readback preflight failed: \(readback)")
        }
    }

    @discardableResult
    package func kill(_ reason: DuplexKillReason, error: (any Error)? = nil) -> TXOffReport? {
        lock.lock()
        guard !killStarted else {
            let mustWait = report == nil
            lock.unlock()
            if mustWait { killDone.wait() }
            lock.lock(); let actual = report; lock.unlock()
            return actual
        }
        killStarted = true
        killDone.enter()
        state = .stopped
        let completion = streamCompletion
        streamCompletion = nil
        lock.unlock()

        let touched = settingsLock.withLock {
            configuration = nil
            return hardwareTouched
        }
        var steps = [DuplexKillSwitchStep.cancelProducerAndWatchdog]
        var failures: [String] = []
        if touched {
            // Stop and EOF compete for one bounded drain. A finite burst interrupted
            // before its deadline still needs immediate cancellation.
            let result = backend.kill(reason.rawValue, drain: completion != nil || reason == .burstComplete)
            steps += result.steps
            failures += result.failures
        }
        let report = TXOffReport(steps: steps, failures: failures, reason: reason.rawValue)
        lock.lock()
        self.report = report
        lock.unlock()
        killDone.leave()
        signal.signal()
        if !report.txOffVerified {
            completion?.resume(throwing: SDRError.io(report.summary))
        } else if let error {
            completion?.resume(throwing: error)
        } else {
            completion?.resume(returning: report)
        }
        return report
    }
}

package final class PlutoDuplexFailureRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (any Error) -> Void)?

    func set(_ handler: @escaping @Sendable (any Error) -> Void) {
        lock.lock(); self.handler = handler; lock.unlock()
    }

    func report(_ error: any Error) {
        lock.lock(); let handler = self.handler; lock.unlock()
        handler?(error)
    }
}

package enum DuplexKillReason: String {
    case stopped, burstComplete, streamComplete, watchdogExpired, error
}

/// Process-wide ownership covers discovery-created RX contexts and duplex contexts.
package final class PlutoLease {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var owners = [String: UUID]()
    private let key: String
    private let token = UUID()

    package init(uri: String, serial: String?) throws {
        let normalized = uri.lowercased()
        key = serial.map { "serial:\($0.lowercased())" } ?? "uri:\(normalized)"
        Self.lock.lock(); defer { Self.lock.unlock() }
        guard Self.owners[key] == nil, Self.owners["uri:\(normalized)"] == nil else {
            throw SDRError.io("Pluto \(normalized) is already leased by another ChromaSDR session")
        }
        Self.owners[key] = token
        Self.owners["uri:\(normalized)"] = token
    }

    deinit { Self.release(key: key, token: token) }

    private static func release(key: String, token: UUID) {
        lock.lock(); defer { lock.unlock() }
        guard owners[key] == token else { return }
        owners.removeValue(forKey: key)
        owners = owners.filter { $0.value != token }
    }
}

package final class IIODuplexBackend: DuplexBackend, @unchecked Sendable {
    private let library: DynamicLibrary
    private let api: IIOLibrary
    private let descriptor: DeviceDescriptor
    private let policy: DuplexPolicy
    private var lease: PlutoLease?
    private var handle: PlutoHandle?
    private var context: UnsafeMutableRawPointer?
    private var buffer: UnsafeMutableRawPointer?
    private var stream: UnsafeMutableRawPointer?
    private var blocks: [(pointer: UnsafeMutableRawPointer, queued: Bool)] = []
    private var nextBlock = 0
    private var streamStarted = false
    private var drainTimedOut = false
    private var mask: UnsafeMutableRawPointer?
    private var killed = false
    private var gainAttribute: String?
    private var rateAttribute: String?
    private var bandwidthAttribute: String?
    private var verifiedSampleFormat: String?
    private let operationLock = NSLock()
    private let resourceLock = NSLock()

    init(library: DynamicLibrary, api: IIOLibrary, descriptor: DeviceDescriptor,
         policy: DuplexPolicy = .cable) {
        self.library = library
        self.api = api
        self.descriptor = descriptor
        self.policy = policy
    }

    var rxHandle: PlutoHandle? { handle }

    deinit { _ = kill("stopped", drain: false) }

    package func open(uri: String) throws {
        lease = try PlutoLease(uri: uri, serial: descriptor.serialNumber)
        do {
            let context = try api.context(uri: uri)
            self.context = context
            let timeoutStatus = api.setTimeout(context, 2_000)
            guard timeoutStatus >= 0 else { throw SDRError.io("Pluto TX timeout setup failed (\(timeoutStatus))") }
            let handle = try PlutoHandle(library: library, api: api, uri: uri, descriptor: descriptor,
                                         lease: lease, existingContext: context)
            self.handle = handle
        } catch {
            if let handle { handle.close() }
            else if let context { api.destroyContext(context) }
            self.context = nil
            self.handle = nil
            lease = nil
            throw error
        }
    }

    private func readback(sampleFormat: String? = nil) throws -> TXReadback {
        guard let context else { throw SDRError.deviceNotFound }
        func number(_ device: String, _ channel: String, _ output: Bool, _ attribute: String) throws -> Double {
            let text = try api.readChannelAttribute(context, device: device, channel: channel,
                                                    output: output, name: attribute)
            guard let value = Double(text.split(whereSeparator: \.isWhitespace).first ?? "") else {
                throw SDRError.io("Pluto returned a non-numeric \(attribute)")
            }
            return value
        }
        let txDevice = "cf-ad9361-dds-core-lpc"
        let dds = try (0..<4).map {
            try api.readChannelAttribute(context, device: txDevice, channel: "altvoltage\($0)", output: true, name: "raw")
        }
        guard let serial = api.readContextAttribute(context, name: "hw_serial"),
              let model = api.readContextAttribute(context, name: "ad9361-phy,model"),
              let firmware = api.readContextAttribute(context, name: "fw_version") else {
            throw SDRError.unsupported("Pluto identity or firmware readback is unavailable")
        }
        let (gainName, gainText) = try txAttribute(context, names: ["hardwaregain", "out_voltage0_hardwaregain"])
        let (_, portText) = try txAttribute(context, names: ["rf_port_select", "out_voltage0_rf_port_select"])
        let (rateName, rateText) = try txAttribute(context, names: ["sampling_frequency", "out_voltage_sampling_frequency"])
        let (bandwidthName, bandwidthText) = try txAttribute(context, names: ["rf_bandwidth", "out_voltage_rf_bandwidth"])
        gainAttribute = gainName
        rateAttribute = rateName
        bandwidthAttribute = bandwidthName
        guard let attenuation = Double(gainText.split(whereSeparator: \.isWhitespace).first ?? "") else {
            throw SDRError.io("Pluto returned a non-numeric TX gain")
        }
        func parsed(_ text: String, _ name: String) throws -> Double {
            guard let value = Double(text.split(whereSeparator: \.isWhitespace).first ?? "") else {
                throw SDRError.io("Pluto returned a non-numeric \(name)")
            }
            return value
        }
        return TXReadback(
            serialNumber: serial, uri: descriptor.id, model: model, firmware: firmware,
            loHz: try number("ad9361-phy", "altvoltage1", true, "frequency"),
            sampleRateHz: try parsed(rateText, rateName),
            bandwidthHz: try parsed(bandwidthText, bandwidthName),
            attenuationDB: attenuation,
            rfPort: portText,
            ensmMode: try api.readDeviceAttribute(context, device: "ad9361-phy", name: "ensm_mode"),
            ddsRaw: dds, sampleSize: 4,
            sampleFormat: sampleFormat ?? verifiedSampleFormat ?? "le:s12/16<<4", outputBuffer: true
        )
    }

    private func txAttribute(_ context: UnsafeMutableRawPointer, names: [String]) throws -> (String, String) {
        var lastError: (any Error)?
        for name in names {
            do {
                return (name, try api.readChannelAttribute(context, device: "ad9361-phy", channel: "voltage0",
                                                           output: true, name: name))
            } catch { lastError = error }
        }
        throw lastError ?? SDRError.unsupported("Pluto TX gain/port attributes are unavailable")
    }

    private func writeTXAttribute(_ context: UnsafeMutableRawPointer, names: [String], value: String) throws {
        let name = [gainAttribute, rateAttribute, bandwidthAttribute]
            .compactMap { $0 }.first { names.contains($0) }
        if let name {
            try api.writeAttribute(context, device: "ad9361-phy", channel: "voltage0", output: true,
                                   name: name, value: value)
            return
        }
        var lastError: (any Error)?
        for name in names {
            do {
                try api.writeAttribute(context, device: "ad9361-phy", channel: "voltage0", output: true,
                                       name: name, value: value)
                return
            } catch { lastError = error }
        }
        throw lastError ?? SDRError.unsupported("Pluto TX gain/port attributes are unavailable")
    }

    package func preflight(_ configuration: TransmitConfiguration) throws -> TXReadback {
        guard let context else { throw SDRError.deviceNotFound }
        _ = configuration
        let txDevice = "cf-ad9361-dds-core-lpc"
        _ = try api.resolveChannel(context, device: "ad9361-phy", id: "voltage0", output: true)
        _ = try api.resolveChannel(context, device: "ad9361-phy", id: "altvoltage1", output: true)
        var dds = [String]()
        for index in 0..<4 {
            let channel = try api.resolveChannel(context, device: txDevice, id: "altvoltage\(index)", output: true)
            dds.append(try api.readChannelAttribute(context, device: txDevice, channel: "altvoltage\(index)",
                                                    output: true, name: "raw"))
            _ = channel
        }
        guard let tx = api.findDevice(context, txDevice), IIOErrorPointer.errno(tx) == nil else {
            throw SDRError.deviceNotFound
        }
        let txPointer = try api.check(tx, "Finding Pluto TX device")
        let count = api.getChannelCount(txPointer)
        let mask = try api.check(api.createMask(count), "Allocating Pluto TX mask")
        defer { api.destroyMask(mask) }
        var sampleFormat: String?
        for channel in ["voltage0", "voltage1"] {
            let resolved = try api.resolveChannel(context, device: txDevice, id: channel, output: true)
            api.enableChannel(resolved, mask)
            let format = api.channelFormat(resolved).map { PlutoDuplexCodec.sampleFormat($0) }
            guard PlutoDuplexCodec.isSupportedSampleFormat(format) else {
                throw SDRError.unsupported("Pluto TX \(channel) requires little-endian signed 16-bit storage, got \(format ?? "unknown")")
            }
            sampleFormat = format
        }
        guard api.getSampleSize(txPointer, mask) == 4 else { throw SDRError.unsupported("Pluto TX sample size must be four bytes") }
        guard let candidate = api.getBuffer(txPointer, 0), IIOErrorPointer.errno(candidate) == nil else {
            throw SDRError.unsupported("Pluto TX output buffer is unavailable")
        }
        let buffer = try api.check(candidate, "Opening Pluto TX buffer")
        guard api.bufferIsOutput(buffer) else { throw SDRError.unsupported("Pluto TX buffer is not an output buffer") }
        verifiedSampleFormat = sampleFormat
        return try readback(sampleFormat: sampleFormat)
    }

    package func configure(_ configuration: TransmitConfiguration) throws -> TXReadback {
        guard let context else { throw SDRError.deviceNotFound }
        for index in 0..<4 {
            try api.writeAttribute(context, device: "cf-ad9361-dds-core-lpc", channel: "altvoltage\(index)",
                                   output: true, name: "raw", value: "0")
        }
        try writeTXAttribute(context, names: ["hardwaregain", "out_voltage0_hardwaregain"],
                             value: try PlutoDuplexCodec.attenuationValue(-89.75, policy: policy))
        try api.writeDeviceAttribute(context, device: "ad9361-phy", name: "ensm_mode", value: "fdd")
        try writeTXAttribute(context, names: ["sampling_frequency", "out_voltage_sampling_frequency"],
                             value: String(Int(configuration.sampleRate.rounded())))
        try writeTXAttribute(context, names: ["rf_bandwidth", "out_voltage_rf_bandwidth"],
                             value: String(Int(configuration.bandwidthHz.rounded())))
        // Preserve the selected hardware port. Preflight verifies it again before starting TX.
        try api.writeAttribute(context, device: "ad9361-phy", channel: "altvoltage1", output: true,
                               name: "frequency", value: String(Int(configuration.loHz.rounded())))
        try writeTXAttribute(context, names: ["hardwaregain", "out_voltage0_hardwaregain"],
                             value: try PlutoDuplexCodec.attenuationValue(configuration.attenuationDB, policy: policy))
        return try readback()
    }

    package func startBurst(_ burst: TXIQBurst) throws {
        try pushSamples(burst.samples, depth: 1)
    }

    package func pushStreamBlock(_ samples: [Int16]) throws {
        // Keep USB transfers in flight while the next block is generated.
        try pushSamples(samples, depth: 3)
    }

    private func pushSamples(_ samples: [Int16], depth: Int) throws {
        try push(byteCount: samples.count * 2, depth: depth) { destination in
            PlutoDuplexCodec.encode(samples, into: destination)
        }
    }

    private func openTXStream(_ context: UnsafeMutableRawPointer, byteCount: Int, depth: Int) throws {
        let txDevice = "cf-ad9361-dds-core-lpc"
        guard let device = api.findDevice(context, txDevice), IIOErrorPointer.errno(device) == nil else { throw SDRError.deviceNotFound }
        let tx = try api.check(device, "Finding Pluto TX device")
        let mask = try api.check(api.createMask(api.getChannelCount(tx)), "Allocating Pluto TX mask")
        resourceLock.lock(); self.mask = mask; resourceLock.unlock()
        for channel in ["voltage0", "voltage1"] {
            api.enableChannel(try api.resolveChannel(context, device: txDevice, id: channel, output: true), mask)
        }
        guard let candidate = api.getBuffer(tx, 0), IIOErrorPointer.errno(candidate) == nil else { throw SDRError.deviceNotFound }
        let buffer = try api.check(candidate, "Opening Pluto TX buffer")
        resourceLock.lock(); self.buffer = buffer; resourceLock.unlock()
        guard api.bufferIsOutput(buffer) else { throw SDRError.unsupported("Pluto TX buffer is not an output buffer") }
        guard let streamCandidate = api.openBuffer(buffer, mask), IIOErrorPointer.errno(streamCandidate) == nil else {
            throw SDRError.io("Opening Pluto TX buffer stream failed")
        }
        let stream = try api.check(streamCandidate, "Opening Pluto TX buffer stream")
        resourceLock.withLock { self.stream = stream }
        for _ in 0..<depth {
            try checkActive()
            let block = try api.check(api.createBlock(stream, UInt64(byteCount)), "Creating Pluto TX block")
            blocks.append((block, false))
        }
    }

    private func checkActive() throws {
        if resourceLock.withLock({ killed }) { throw CancellationError() }
    }

    private func dequeue(_ index: Int) throws {
        guard blocks[index].queued else { return }
        let status = api.dequeueBlock(blocks[index].pointer, false)
        blocks[index].queued = false
        guard status >= 0 else { throw SDRError.io("Pluto TX dequeue failed (\(status))") }
    }

    private func push(byteCount: Int, depth: Int, fill: (UnsafeMutableRawPointer) -> Void) throws {
        operationLock.lock()
        defer { operationLock.unlock() }
        try checkActive()
        guard let context else { throw SDRError.deviceNotFound }
        if stream == nil { try openTXStream(context, byteCount: byteCount, depth: depth) }
        guard let stream else { throw SDRError.deviceNotFound }
        try dequeue(nextBlock)
        try checkActive()
        let block = blocks[nextBlock].pointer
        let start = try api.check(api.blockStart(block), "Accessing Pluto TX block start")
        let end = try api.check(api.blockEnd(block), "Accessing Pluto TX block end")
        guard start.distance(to: end) >= byteCount else { throw SDRError.io("Pluto TX block is too small") }
        fill(start)
        try checkActive()
        let enqueued = api.enqueueBlock(block, UInt64(byteCount), false)
        guard enqueued >= 0 else { throw SDRError.io("Pluto TX enqueue failed (\(enqueued))") }
        blocks[nextBlock].queued = true
        nextBlock = (nextBlock + 1) % blocks.count
        if !streamStarted {
            try checkActive()
            let started = api.bufferStart(stream)
            guard started >= 0 else { throw SDRError.io("Pluto TX start failed (\(started))") }
            streamStarted = true
        }
    }

    package func kill(_ reason: String, drain: Bool) -> TXOffReport {
        resourceLock.lock()
        guard !killed else { resourceLock.unlock(); return TXOffReport(steps: [], failures: [], reason: reason) }
        killed = true
        let activeStream = stream
        resourceLock.unlock()
        var steps = [DuplexKillSwitchStep]()
        var failures = [String]()
        var stopCode: Int?
        // Cancelling healthy USB transfers interrupts pending dequeues and invalidates
        // the stream before stop. At the slowest supported rate the three queued
        // blocks span 47 ms. The deadline also covers a borrowed block and USB latency.
        if drain {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
                guard let self else { return }
                resourceLock.withLock {
                    guard let stream else { return }
                    drainTimedOut = true
                    api.bufferCancel(stream)
                }
            }
        } else if let activeStream {
            api.bufferCancel(activeStream)
        }
        operationLock.lock()
        steps.append(.cancelAndStopBuffers)
        if drain, streamStarted {
            for offset in blocks.indices {
                do { try dequeue((nextBlock + offset) % blocks.count) }
                catch { failures.append("TX drain failed: \(error)") }
            }
        }
        if let stream { stopCode = Int(api.bufferStop(stream)) }
        // Disarm the fallback and join any cancel in progress before freeing pointers.
        let closingStream = resourceLock.withLock {
            defer { stream = nil }
            if drainTimedOut { failures.append("TX drain deadline expired") }
            return stream
        }
        for block in blocks {
            if block.queued {
                let status = api.dequeueBlock(block.pointer, false)
                if status < 0 && status != -ECANCELED {
                    failures.append("TX block dequeue failed (\(status))")
                }
            }
            api.destroyBlock(block.pointer)
        }
        blocks.removeAll()
        if let closingStream { api.closeBuffer(closingStream) }
        self.buffer = nil
        if let mask { api.destroyMask(mask); self.mask = nil }
        steps.append(.destroyBlocksAndStream)
        if let context {
            for index in 0..<4 {
                do {
                    try api.writeAttribute(context, device: "cf-ad9361-dds-core-lpc", channel: "altvoltage\(index)",
                                           output: true, name: "raw", value: "0")
                    let raw = try api.readChannelAttribute(context, device: "cf-ad9361-dds-core-lpc",
                                                           channel: "altvoltage\(index)", output: true, name: "raw")
                    if Double(raw) != 0 { failures.append("DDS\(index) readback was \(raw)") }
                } catch { failures.append("DDS\(index) off failed: \(error)") }
            }
        }
        steps.append(.disableDDS)
        if let context {
            do {
                let value = try PlutoDuplexCodec.attenuationValue(-89.75, policy: policy)
                try writeTXAttribute(context, names: ["hardwaregain", "out_voltage0_hardwaregain"], value: value)
                let (_, readback) = try txAttribute(context, names: ["hardwaregain", "out_voltage0_hardwaregain"])
                if Double(readback.split(whereSeparator: \.isWhitespace).first ?? "") != -89.75 {
                    failures.append("Maximum attenuation readback was \(readback)")
                }
            } catch { failures.append("Maximum attenuation failed: \(error)") }
        }
        steps.append(.applyMaximumAttenuation)
        handle?.close()
        handle = nil
        context = nil
        lease = nil
        operationLock.unlock()
        steps.append(.destroyContext)
        failures = PlutoDuplexCodec.bufferStopFailures(code: stopCode, subsequentFailures: failures,
                                                       cancelled: !drain && activeStream != nil) + failures
        return TXOffReport(steps: steps, failures: failures, reason: reason)
    }
}

public actor DuplexRadio: DuplexSDRDevice {
    public nonisolated let descriptor: DeviceDescriptor
    private let runtime: DuplexRuntime
    private let receiver: PlutoDevice?
    private let failureRelay: PlutoDuplexFailureRelay?
    private var disconnected = false
    public private(set) var lastError: SDRError?

    package init(backend: any DuplexBackend, descriptor: DeviceDescriptor, uri: String,
                 receiver: PlutoDevice? = nil, scheduler: DuplexScheduler = DuplexScheduler(),
                 backendIsOpen: Bool = false, failureRelay: PlutoDuplexFailureRelay? = nil,
                 policy: DuplexPolicy = .cable) throws {
        self.descriptor = descriptor
        self.receiver = receiver
        self.failureRelay = failureRelay
        runtime = DuplexRuntime(backend: backend, policy: policy, scheduler: scheduler)
        failureRelay?.set { [runtime] error in _ = runtime.stop(error: error) }
        if !backendIsOpen { try runtime.open(uri: uri) }
    }

    static func openPluto(_ descriptor: DeviceDescriptor, policy: DuplexPolicy) async throws -> any DuplexSDRDevice {
        guard descriptor.transport == .pluto, descriptor.id.hasPrefix("pluto:") else { throw SDRError.deviceNotFound }
        let library = try DynamicLibrary(paths: PlutoSDR.libraryPaths, name: "libiio")
        let api = try IIOLibrary(library: library)
        let uri = String(descriptor.id.dropFirst("pluto:".count))
        let backend = IIODuplexBackend(library: library, api: api, descriptor: descriptor, policy: policy)
        try backend.open(uri: uri)
        guard let handle = backend.rxHandle else { throw SDRError.deviceNotFound }
        let relay = PlutoDuplexFailureRelay()
        let receiver = PlutoDevice(descriptor: descriptor, handle: handle) { relay.report($0) }
        return try DuplexRadio(backend: backend, descriptor: descriptor, uri: uri,
                                     receiver: receiver, backendIsOpen: true, failureRelay: relay, policy: policy)
    }

    private func checkSession(_ requested: TransmitConfiguration) async throws {
        guard !disconnected, descriptor == requested.device else { throw SDRError.deviceNotFound }
        if let rate = await receiver?.readback()?.sampleRateHz,
           !(abs(rate - requested.sampleRate) <= descriptor.transport.sampleRateToleranceHz) {
            throw SDRError.invalidConfiguration("Choose the same sample rate for RX and TX.")
        }
        try Task.checkCancellation()
    }

    public func configureTransmit(_ requested: TransmitConfiguration) async throws -> TXReadback {
        do {
            try await checkSession(requested)
            return try runtime.configure(requested)
        } catch {
            recordFailure(error)
            throw error
        }
    }

    private func recordFailure(_ error: any Error) {
        let report = runtime.stop(error: error)
        lastError = error as? SDRError ?? .io("\(error)")
        if let report, !report.txOffVerified { lastError = .io(report.summary) }
    }

    // Keep the actor available for Stop and disconnect while the backend waits for completion.
    public nonisolated func transmit(_ burst: TXIQBurst, configuration: TransmitConfiguration) async throws -> TXOffReport {
        try await sending(configuration) { try runtime.transmit(burst, configuration: configuration) }
    }

    public nonisolated func streamTransmit(configuration: TransmitConfiguration,
                                           source: @escaping @Sendable (Int) throws -> [Int16],
                                           progress: @escaping @Sendable (Int) -> Void) async throws -> TXOffReport {
        try await sending(configuration) {
            try await runtime.streamTransmit(configuration: configuration, source: source, progress: progress)
        }
    }

    private nonisolated func sending(_ configuration: TransmitConfiguration,
                                      action: @Sendable () async throws -> TXOffReport) async throws -> TXOffReport {
        try await withTaskCancellationHandler {
            do {
                try await checkSession(configuration)
                let report = try await action()
                await receiver?.stop()
                try Task.checkCancellation()
                return report
            } catch {
                _ = runtime.stop(error: error)
                await receiver?.stop()
                await recordFailure(error)
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        } onCancel: {
            _ = runtime.stop(error: CancellationError())
        }
    }

    public func stopTransmit() async -> TXOffReport {
        let report = runtime.stop()
        await receiver?.stop()
        return report ?? TXOffReport(steps: [], failures: ["TX cleanup did not start"], reason: "not configured")
    }

    public nonisolated func synchronousTXOff() -> TXOffReport? { runtime.stop() }

    public func disconnect() async {
        disconnected = true
        runtime.disconnect()
        await receiver?.stop()
    }

    public func start(configuration: ReceiverConfiguration) async throws { try await receiver?.start(configuration: configuration) }
    public func update(configuration: ReceiverConfiguration) async throws {
        do { try await receiver?.update(configuration: configuration) }
        catch {
            _ = runtime.stop(error: error)
            lastError = error as? SDRError ?? .io("\(error)")
            throw error
        }
    }
    public func stop() async { _ = await stopTransmit() }
    public nonisolated func samples() -> AsyncStream<IQBuffer> { receiver?.samples() ?? AsyncStream { $0.finish() } }
    public func readback() async -> ReceiverReadback? { await receiver?.readback() }
    public func receiveGainDB() async -> Double? { await receiver?.receiveGainDB() }
}
