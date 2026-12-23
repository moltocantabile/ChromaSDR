import ChromaSDRCore
import Foundation

/// Some RTL receivers keep returning a frozen 1,880-pair FIFO even across retunes.
/// Hold one suspect transfer so stale samples never reach a recorder on startup.
package struct RTLStreamGuard {
    private static let periodBytes = 1_880 * 2
    private var suspect: [UInt8]?

    package init() {}

    package mutating func write(_ bytes: UnsafeRawBufferPointer, configuration: ReceiverConfiguration,
                                to writer: inout IndexedIQWriter) throws(SDRError) -> Bool {
        func deliver(_ raw: UnsafeRawBufferPointer) -> Bool {
            let frame = IQConversion.normalizeUnsigned8(raw, centerFrequency: configuration.centerFrequency,
                                                       sampleRate: configuration.sampleRate)
            if case .terminated = writer.yield(frame) { return false }
            return true
        }

        let repeating = Self.repeatsFIFO(bytes)
        if let previous = suspect {
            suspect = nil
            if repeating && previous.suffix(Self.periodBytes).elementsEqual(bytes.prefix(Self.periodBytes)) {
                throw .io("RTL-SDR is replaying the same 1,880 I/Q samples. Unplug and reconnect only this RTL-SDR, then choose Refresh Devices and start again.")
            }
            guard previous.withUnsafeBytes(deliver) else { return false }
        }
        if repeating {
            suspect = Array(bytes)
            return true
        }
        return deliver(bytes)
    }

    private static func repeatsFIFO(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard bytes.count >= periodBytes * 2, let start = bytes.baseAddress,
              memcmp(start, start + periodBytes, bytes.count - periodBytes) == 0 else { return false }
        // A steady complex tone has constant distance between adjacent samples.
        // Rounding each I/Q coordinate can change that distance by at most √2 codes.
        var smallest = Int.max
        var largest = 0
        for i in stride(from: 2, through: periodBytes, by: 2) {
            let di = Int(bytes[i]) - Int(bytes[i - 2])
            let dq = Int(bytes[i + 1]) - Int(bytes[i - 1])
            let distanceSquared = di * di + dq * dq
            smallest = min(smallest, distanceSquared)
            largest = max(largest, distanceSquared)
        }
        return sqrt(Double(largest)) - sqrt(Double(smallest)) > 2 * sqrt(2.0)
    }
}

/// One native read at a fixed tuning. Only the cancellation request crosses
/// threads while librtlsdr owns the context. The actor joins before reusing the writer.
final class RTLAsyncTransfer: @unchecked Sendable {
    static let byteCount = 65_536
    private let handle: any RTLDeviceIO
    private let configuration: ReceiverConfiguration
    private let lock = NSLock()
    private var stopRequested = false
    private var cancelled = false
    private var failure: SDRError?
    private var integrity = RTLStreamGuard()
    private(set) var consumerEnded = false
    private(set) var nativeReadFailed = false
    private(set) var writer: IndexedIQWriter

    init(handle: any RTLDeviceIO, configuration: ReceiverConfiguration, writer: IndexedIQWriter) {
        self.handle = handle
        self.configuration = configuration
        self.writer = writer
    }

    func requestStop() {
        lock.withLock { stopRequested = true }
    }

    func run() async throws {
        // Despite its name, rtlsdr_read_async blocks until all transfers finish.
        let status: Int32 = await withCheckedContinuation { completion in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                if lock.withLock({ stopRequested }) {
                    cancelled = true
                    completion.resume(returning: 0)
                    return
                }
                let status = handle.readAsync({ bytes, count, context in
                    guard let context else { return }
                    let transfer = Unmanaged<RTLAsyncTransfer>.fromOpaque(context).takeUnretainedValue()
                    transfer.receive(bytes, count: Int(count))
                }, context: Unmanaged.passUnretained(self).toOpaque(), byteCount: UInt32(Self.byteCount))
                completion.resume(returning: status)
            }
        }
        // A failed USB drain can leave stale transfers. Never reconfigure that handle.
        nativeReadFailed = status < 0
        if let failure { throw failure }
        guard status == 0 || status == -1 else { throw SDRError.io("RTL-SDR async read failed (\(status)).") }
        // librtlsdr may also return zero on USB disconnect without our requesting a stop.
        guard cancelled, status == 0 else { throw SDRError.disconnected }
    }

    private func receive(_ bytes: UnsafeMutablePointer<UInt8>?, count: Int) {
        guard !cancelled else { return }
        if !lock.withLock({ stopRequested }) {
            if let bytes, count > 0, count <= Self.byteCount, count.isMultiple(of: 2) {
                do {
                    let raw = UnsafeRawBufferPointer(start: bytes, count: count)
                    if try integrity.write(raw, configuration: configuration, to: &writer) { return }
                    consumerEnded = true
                } catch {
                    failure = error
                }
            } else {
                failure = .io("RTL-SDR returned an invalid async sample block (\(count) bytes).")
            }
        }
        // librtlsdr specifies that cancellation runs on its callback thread.
        cancelled = true
        handle.cancelAsyncRead()
    }
}
