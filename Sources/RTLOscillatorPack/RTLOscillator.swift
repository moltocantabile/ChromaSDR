import ChromaSDRHardware
import ChromaSDRCore
import Foundation
import os

/// One bounded pattern. Continuous and timed runs reuse the same positions.
public struct RTLOscillatorPlan: Sendable, Equatable {
    public static let maximumMessageBytes = 12
    public static let symbolRatesHz = [2, 4, 8, 16, 32, 64, 96, 128, 160, 192]
    public static let lowOffsetHz = -2_900.0
    public static let highOffsetHz = 3_700.0
    public let centerHz: Double
    public let message: String
    public let toneCount: Int
    public let symbolSeconds: Double
    public let positionsHz: [Double]
    public let programmedHz: [Double]
    package let isFundamentalText: Bool
    package private(set) var reference: RTLOscillatorDriver.Reference = .off
    public var durationSeconds: Double { Double(positionsHz.count) * symbolSeconds }

    package enum Playback: Sendable, Equatable {
        case once, timed(Double), continuous
    }
    package private(set) var playback: Playback = .once

    package func playing(_ playback: Playback) throws -> Self {
        if case .timed(let seconds) = playback, !(0.01...3600).contains(seconds) {
            throw SDRError.invalidConfiguration("Enter a duration from 10 ms to 3,600 s.")
        }
        var copy = self
        copy.playback = playback
        return copy
    }

    init(centerHz: Double, positionsHz: [Double], symbolSeconds: Double) throws {
        guard !positionsHz.isEmpty, (1.0 / 192...0.5).contains(symbolSeconds) else {
            throw SDRError.invalidConfiguration("Choose a rate from 2 to 192 steps per second.")
        }
        self.centerHz = centerHz
        self.positionsHz = positionsHz
        self.symbolSeconds = symbolSeconds
        message = ""
        toneCount = Set(positionsHz).count
        isFundamentalText = false
        programmedHz = try positionsHz.map(RTLOscillatorDriver.predict)
        guard Set(programmedHz).count == toneCount else {
            throw SDRError.invalidConfiguration("Increase the spacing to separate the PLL positions.")
        }
    }

    package init(fundamentalText: String, symbolSeconds: Double, centerHz: Double = FundamentalText.centerHz,
                 compact: Bool = false, keyReference: Bool = false) throws {
        guard FundamentalText.symbolSeconds.contains(symbolSeconds) else {
            throw SDRError.invalidConfiguration("Choose a supported fundamental symbol duration.")
        }
        let symbols = try FundamentalText.encode(fundamentalText, compact: compact)
        isFundamentalText = true
        let channel = try FundamentalChannel(centerHz: centerHz)
        reference = try channel.reference(symbolSeconds: symbolSeconds, keyed: keyReference)
        self.centerHz = centerHz
        message = fundamentalText
        toneCount = FundamentalText.offsetsHz.count
        self.symbolSeconds = symbolSeconds
        positionsHz = symbols.map { channel.targetsHz[$0] }
        programmedHz = symbols.map { channel.programmedHz[$0] }
    }

    public init(centerHz: Double = 325_000_000, message: String = "", symbolSeconds: Double = 0.25, toneCount: Int = 2) throws {
        isFundamentalText = false
        guard [2, 4, 8].contains(toneCount) else {
            throw SDRError.invalidConfiguration("Choose 2, 4 or 8 FSK tones.")
        }
        self.toneCount = toneCount
        guard Self.symbolRatesHz.contains(where: { 1 / Double($0) == symbolSeconds }) else {
            throw SDRError.invalidConfiguration("Choose a supported RTL symbol rate.")
        }
        guard message.utf8.count <= Self.maximumMessageBytes else {
            throw SDRError.invalidConfiguration("Use up to \(Self.maximumMessageBytes) UTF-8 bytes.")
        }
        self.centerHz = centerHz
        self.message = message
        self.symbolSeconds = symbolSeconds
        let low = centerHz + Self.lowOffsetHz, high = centerHz + Self.highOffsetHz
        if message.isEmpty {
            positionsHz = [low, centerHz, high]
        } else {
            let body = [UInt8(message.utf8.count)] + message.utf8
            // CRC-8/ATM, MSB first, over the byte count and payload.
            var crc: UInt8 = 0
            for byte in body {
                crc ^= byte
                for _ in 0..<8 { crc = (crc << 1) ^ (crc & 0x80 == 0 ? 0 : 0x07) }
            }
            let spanHz = Int(Self.highOffsetHz - Self.lowOffsetHz)
            // Leave a wider central gap in 4-FSK to clear the measured spur.
            let levels = toneCount == 4 ? 4 : toneCount - 1
            let steps = toneCount == 4 ? [0, 1, 3, 4] : Array(0..<toneCount)
            let tones = steps.map { low + Double(($0 * spanHz + levels / 2) / levels) }
            let bitsPerSymbol = toneCount.trailingZeroBitCount
            // Preserve the eight alternating sync symbols for all orders.
            var symbols = (0..<8).map { $0.isMultiple(of: 2) ? low : high }
            var word = 0
            var used = 0
            for byte in body + [crc] {
                for bit in (0..<8).reversed() {
                    word = (word << 1) | Int((byte >> bit) & 1)
                    used += 1
                    if used == bitsPerSymbol {
                        symbols.append(tones[word])
                        word = 0
                        used = 0
                    }
                }
            }
            if used > 0 { symbols.append(tones[word << (bitsPerSymbol - used)]) }
            positionsHz = symbols
        }
        programmedHz = try positionsHz.map(RTLOscillatorDriver.predict)
    }
}

public struct RTLOscillatorProgress: Sendable {
    public let index: Int
    public let count: Int
    public let targetHz: Double
    public let programmedHz: Double
    public let elapsedSeconds: Double
}

public struct RTLOscillatorReport: Sendable {
    public let completedSymbols: Int
    public let cancelled: Bool
    /// Acknowledged by the driver. RF silence requires a separate receiver.
    public let standbyAccepted: Bool
    public let closed: Bool
    public let lastProgrammedHz: Double?
}

public enum RTLOscillator {
    private static let coordinator = RTLOscillatorCoordinator()

    public static func supports(_ device: DeviceDescriptor) -> Bool {
        guard device.transport == .rtlSDR, let serial = device.serialNumber, !serial.isEmpty else { return false }
        return device.id == "rtlsdr:\(serial)"
    }

    public static func run(
        device: DeviceDescriptor, plan: RTLOscillatorPlan,
        progress: @escaping @Sendable (RTLOscillatorProgress) -> Void = { _ in }
    ) async throws -> RTLOscillatorReport {
        guard supports(device), let serial = device.serialNumber else {
            throw SDRError.unsupported("Select a local RTL-SDR with a unique USB serial number.")
        }
        return try await coordinator.run(serial: serial, plan: plan, progress: progress) {
            try RTLOscillatorDriver(serial: serial, fast: plan.symbolSeconds < 0.25,
                                    targetsHz: plan.positionsHz, fundamental: plan.isFundamentalText,
                                    reference: plan.reference)
        }
    }

    /// Process termination only. Cancel the task for a normal Stop.
    @discardableResult public static func shutdown() -> Bool { coordinator.shutdown() }
}

package struct RTLSymbolClock: Sendable {
    package let now: @Sendable () -> DispatchTime
    package let waitUntil: @Sendable (DispatchTime, DispatchSemaphore) -> Bool

    package init(now: @escaping @Sendable () -> DispatchTime,
                 waitUntil: @escaping @Sendable (DispatchTime, DispatchSemaphore) -> Bool) {
        self.now = now
        self.waitUntil = waitUntil
    }

    package static let realtime = Self(now: { .now() }) { deadline, stop in
        // Semaphore waits can coalesce by several ms. Limit the precise,
        // non-interruptible part of each wait to the final 5 ms.
        if stop.wait(timeout: deadline - 0.005) == .success { return false }
        mach_wait_until(deadline.rawValue)
        return stop.wait(timeout: .now()) != .success
    }
}

package final class RTLOscillatorCoordinator: Sendable {
    private final class Run: Sendable {
        let stop = DispatchSemaphore(value: 0)
        let finished = DispatchGroup()
        init() { finished.enter() }
    }
    private struct Registry {
        var terminating = false
        var active: [String: Run] = [:]
        var unconfirmed: Set<String> = []
    }
    private let runs = OSAllocatedUnfairLock(initialState: Registry())
    private let clock: RTLSymbolClock

    package init(clock: RTLSymbolClock = .realtime) {
        self.clock = clock
    }

    package func run(
        serial: String, plan: RTLOscillatorPlan,
        progress: @escaping @Sendable (RTLOscillatorProgress) -> Void = { _ in },
        open: @escaping @Sendable () throws -> any RTLOscillatorIO
    ) async throws -> RTLOscillatorReport {
        try Task.checkCancellation()
        let request = Run()
        try runs.withLock { registry in
            guard !registry.terminating else { throw CancellationError() }
            guard registry.active[serial] == nil else { throw SDRError.io("This RTL oscillator is already running.") }
            registry.active[serial] = request
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reply in
                DispatchQueue.global(qos: .userInitiated).async { [runs, clock] in
                    var cleanup: Bool?
                    let result = Result {
                        if request.stop.wait(timeout: .now()) == .success { throw CancellationError() }
                        let driver = try open()
                        let transmission = Result {
                            try driver.prepare()
                            return try Self.send(plan, driver: driver, clock: clock, stop: request.stop, progress: progress)
                        }
                        let standby = driver.standby()
                        let closed = driver.close()
                        cleanup = standby && closed
                        guard standby && closed else {
                            let cause = if case .failure(let error) = transmission { "\(error.localizedDescription) " } else { "" }
                            throw SDRError.io(cause + "RTL shutdown incomplete. Standby \(standby ? "accepted" : "unconfirmed"), USB close \(closed ? "succeeded" : "unconfirmed").")
                        }
                        return try transmission.get()
                    }
                    // Stop may finish before Quit snapshots the active runs.
                    runs.withLock { [cleanup] registry in
                        if let cleanup {
                            if cleanup { registry.unconfirmed.remove(serial) }
                            else { registry.unconfirmed.insert(serial) }
                        }
                        registry.active[serial] = nil
                    }
                    request.finished.leave()
                    reply.resume(with: result)
                }
            }
        } onCancel: { request.stop.signal() }
    }

    private static func send(
        _ plan: RTLOscillatorPlan, driver: any RTLOscillatorIO, clock: RTLSymbolClock, stop: DispatchSemaphore,
        progress: @Sendable (RTLOscillatorProgress) -> Void
    ) throws -> RTLOscillatorReport {
        var start = clock.now()
        var completed = 0
        var lastHz: Double?
        var lastTargetHz: Double?
        let count = plan.positionsHz.count
        let end: Double? = switch plan.playback {
        case .once: plan.durationSeconds
        case .timed(let seconds): seconds
        case .continuous: nil
        }
        let total = end.map { Int(ceil($0 / plan.symbolSeconds - 1e-9)) }
        var checked = start
        while completed < (total ?? Int.max) {
            let index = completed % count
            let target = plan.positionsHz[index]
            if stop.wait(timeout: .now()) == .success { break }
            // Acquire the first tone before starting the frame clock. The physical
            // edge precedes USB readback, so allow extra time for the lock check.
            let edge = start + Double(completed) * plan.symbolSeconds
            let startup = plan.reference == .off ? 0.125 : 0.4
            let settledBy = edge + (completed == 0 ? max(startup, plan.symbolSeconds / 2) : 0.85 * plan.symbolSeconds)
            if completed > 0 && clock.now() >= edge + plan.symbolSeconds / 2 {
                throw SDRError.io("Missed the next RTL symbol. Choose a slower rate.")
            }
            // Consecutive identical symbols hold the locked PLL without a retune.
            let programmed: Double
            if lastTargetHz == target, let lastHz {
                programmed = lastHz
                if clock.now() >= checked + 0.5 {
                    try driver.confirm(programmedHz: lastHz)
                    checked = clock.now()
                }
            } else {
                programmed = try driver.tune(targetHz: target)
                checked = clock.now()
            }
            let now = clock.now()
            guard now < settledBy else {
                let ms = Double(now.uptimeNanoseconds - edge.uptimeNanoseconds) / 1e6
                throw SDRError.io("RTL symbol \(index + 1) settled \(String(format: "%.2f", ms)) ms late. Choose a slower rate.")
            }
            guard programmed == plan.programmedHz[index] else {
                throw SDRError.io("The RTL oscillator divider differs from the preview.")
            }
            if completed == 0 { start = now }
            lastHz = programmed
            lastTargetHz = target
            progress(.init(index: completed, count: total ?? 0, targetHz: target,
                           programmedHz: programmed, elapsedSeconds: Double(now.uptimeNanoseconds - start.uptimeNanoseconds) / 1e9))
            let change = completed + 1 != total && plan.positionsHz[(index + 1) % count] != target
            let lead = change ? min(driver.writeSeconds, 0.35 * plan.symbolSeconds) : 0
            let deadline = start + (completed + 1 == total ? end ?? 0 : Double(completed + 1) * plan.symbolSeconds - lead)
            if !clock.waitUntil(deadline, stop) { break }
            completed += 1
        }
        if completed == total, let lastHz {
            try driver.confirm(programmedHz: lastHz)
        }
        return .init(completedSymbols: completed, cancelled: completed != total,
                     standbyAccepted: true, closed: true, lastProgrammedHz: lastHz)
    }

    package func shutdown() -> Bool {
        let active = runs.withLock { registry in
            registry.terminating = true
            return Array(registry.active.values)
        }
        for request in active { request.stop.signal() }
        let deadline = DispatchTime.now() + 3
        for request in active {
            guard request.finished.wait(timeout: deadline) == .success else { return false }
        }
        return runs.withLock { $0.unconfirmed.isEmpty }
    }
}
