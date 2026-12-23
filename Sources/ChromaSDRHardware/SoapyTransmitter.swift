import ChromaSDRCore
import Foundation

public extension HardwareManager {
    static func openTransmitter(_ descriptor: DeviceDescriptor,
                                policy: DuplexPolicy) async throws -> any DuplexSDRDevice {
        try await DuplexRadio.open(descriptor, policy: policy)
    }
}

public extension DuplexRadio {
    static func open(_ descriptor: DeviceDescriptor, policy: DuplexPolicy = .cable) async throws -> any DuplexSDRDevice {
        if descriptor.transport == .pluto {
            return try await openPluto(descriptor, policy: policy)
        }
        guard descriptor.supportsTransmit, let source = descriptor.soapySource else {
            throw SDRError.unsupported("Choose a radio with a TX channel.")
        }
        return try DuplexRadio(backend: SoapyTXBackend(source: source), descriptor: descriptor,
                                     uri: descriptor.id, policy: policy)
    }
}

/// A single serial queue owns the driver. Queue at most one bounded write so Stop can get in
/// between writes. A driver which ignores its timeout keeps the handle until cleanup can run.
private final class SoapyTXBackend: DuplexBackend, @unchecked Sendable {
    private let source: SoapySource
    private let queue = DispatchQueue(label: "ChromaSDR.SoapyTX", qos: .userInitiated)
    private let cancelled = DispatchSemaphore(value: 0)
    private var handle: SoapyHandle?
    private var started: ContinuousClock.Instant?
    private var rate: Double = 0
    private var sent = 0
    private var report: TXOffReport?

    init(source: SoapySource) { self.source = source }

    func open(uri: String) throws {
        guard source.id == uri else { throw SDRError.deviceNotFound }
    }

    func preflight(_ configuration: TransmitConfiguration) throws -> TXReadback {
        try queue.sync {
            if handle == nil { handle = try SoapyHandle(source: source, output: true) }
            guard let handle else { throw SDRError.disconnected }
            return try handle.txReadback(configuration.device)
        }
    }

    func configure(_ configuration: TransmitConfiguration) throws -> TXReadback {
        try queue.sync {
            guard let handle else { throw SDRError.disconnected }
            let actual = try handle.configureTX(configuration)
            rate = actual.sampleRateHz
            return actual
        }
    }

    func startBurst(_ burst: TXIQBurst) throws {
        try write(burst.samples, final: true)
        // A driver can accept a whole burst before any RF has drained. Keep Stop available
        // during this wait instead of making it wait behind the full duration on the queue.
        let remaining = queue.sync { remainingSeconds }
        if remaining > 0 { _ = cancelled.wait(timeout: .now() + remaining) }
    }

    func pushStreamBlock(_ samples: [Int16]) throws {
        try write(samples, final: false)
    }

    private func write(_ samples: [Int16], final: Bool) throws {
        var offset = 0
        var progress = ContinuousClock.now
        while offset < samples.count / 2 {
            let accepted = try queue.sync {
                guard let handle else { throw SDRError.disconnected }
                let count = try handle.writeTX(samples, from: offset, final: final)
                if count > 0, started == nil { started = .now }
                sent += count
                return count
            }
            if accepted > 0 {
                offset += accepted
                progress = .now
            } else if progress.duration(to: .now) > .milliseconds(500) {
                throw SDRError.io("SoapySDR timed out writing TX samples.")
            } else {
                Thread.sleep(forTimeInterval: 0.001)
            }
        }
    }

    private var remainingSeconds: Double {
        guard let started, rate > 0 else { return 0 }
        let elapsed = started.duration(to: .now).components
        return min(1, Double(sent) / rate - Double(elapsed.seconds) - Double(elapsed.attoseconds) / 1e18)
    }

    func kill(_ reason: String, drain: Bool) -> TXOffReport {
        cancelled.signal()
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            var failures = [String]()
            if let handle, sent > 0, drain, reason == DuplexKillReason.streamComplete.rawValue {
                do {
                    // Signal EOF to drivers that accumulate a final partial USB packet.
                    if try handle.writeTX([0, 0], from: 0, final: true) == 0 { failures.append("TX drain timed out.") }
                } catch { failures.append(error.localizedDescription) }
                let remaining = remainingSeconds
                if remaining > 0 { Thread.sleep(forTimeInterval: remaining) }
            }
            let result = handle?.closeTX(reason: reason)
            handle = nil
            report = TXOffReport(steps: result?.steps ?? [],
                                      failures: failures + (result?.failures ?? []), reason: reason)
            done.signal()
        }
        if done.wait(timeout: .now() + 2) == .success, let report { return report }
        return TXOffReport(steps: [], failures: ["SoapySDR did not confirm TX shutdown within 2 s."], reason: reason)
    }
}
