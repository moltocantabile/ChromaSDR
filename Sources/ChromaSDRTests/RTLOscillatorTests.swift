import RTLOscillatorPack
import ChromaSDRCore
import ChromaSDRHardware
import Foundation
import os

func rtlOscillatorTests() -> [TestCase] {
    [
        TestCase(name: "RTL oscillator predicts the three measured PLL positions") {
            let plan = try RTLOscillatorPlan()
            try expectEqual(plan.positionsHz, [324_997_100, 325_000_000, 325_003_700])
            try expectEqual(plan.programmedHz, [324_997_119.140625, 324_999_975.5859375, 325_003_710.9375])
            try expectEqual(plan.durationSeconds, 0.75)
        },
        TestCase(name: "RTL oscillator encodes length, UTF-8 and CRC MSB first") {
            for (message, expected) in [
                ("A", [UInt8(0x55), 1, 65, 0xd5]),
                ("脉冲", [0x55, 6, 0xe8, 0x84, 0x89, 0xe5, 0x86, 0xb2, 0x7c])
            ] {
                let plan = try RTLOscillatorPlan(message: message)
                let frequencies = expected.flatMap { byte in
                    (0..<8).reversed().map { bit in byte & (1 << bit) == 0 ? 324_997_100.0 : 325_003_700.0 }
                }
                try expectEqual(plan.positionsHz, frequencies)
                try expectEqual(plan.durationSeconds, Double(expected.count) * 2)
            }
            let longest = try RTLOscillatorPlan(message: "123456789012", symbolSeconds: 0.5)
            try expectEqual(longest.durationSeconds, 60)
        },
        TestCase(name: "RTL oscillator multitone FSK keeps sync, groups bits across bytes and pads on the right") {
            let four = try RTLOscillatorPlan(message: "A", toneCount: 4)
            let eight = try RTLOscillatorPlan(message: "脉冲", toneCount: 8)
            let sync = Array(try RTLOscillatorPlan(message: "A").positionsHz.prefix(8))
            let tones4 = [324_997_100.0, 324_998_750, 325_002_050, 325_003_700]
            let tones8 = [324_997_100.0, 324_998_043, 324_998_986, 324_999_929,
                          325_000_871, 325_001_814, 325_002_757, 325_003_700]
            let groups4 = [0, 0, 0, 1, 1, 0, 0, 1, 3, 1, 1, 1]
            let groups8 = [0, 1, 5, 6, 4, 2, 0, 4, 4, 2, 3, 6, 2, 6, 0, 6, 5, 4, 4, 7, 6, 0]
            try expectEqual(four.positionsHz, sync + groups4.map { tones4[$0] })
            let allFour = try RTLOscillatorPlan(message: "Z", toneCount: 4)
            try expectEqual(Set(allFour.positionsHz), Set(tones4))
            try expectEqual(eight.positionsHz, sync + groups8.map { tones8[$0] })
            try expectEqual(Set(eight.programmedHz).count, 8)
            try expect((try? RTLOscillatorPlan(message: "A", toneCount: 3)) == nil)
        },
        TestCase(name: "RTL oscillator rejects impossible PLL, message and timing settings") {
            for hz in [Double.nan, .infinity, -1, 325_000_000.1, 1_760_000_000 - 3_699, 20e6] {
                do {
                    _ = try RTLOscillatorPlan(centerHz: hz)
                    throw TestFailure("Invalid LO \(hz) accepted")
                } catch SDRError.invalidConfiguration { }
            }
            _ = try RTLOscillatorPlan(centerHz: 1_760_000_000 - 3_700)
            do {
                _ = try RTLOscillatorPlan(message: "脉冲脉冲A")
                throw TestFailure("Accepted more than twelve bytes")
            } catch SDRError.invalidConfiguration { }
            do {
                _ = try RTLOscillatorPlan(symbolSeconds: .nan)
                throw TestFailure("Invalid period accepted")
            } catch SDRError.invalidConfiguration { }
        },
        TestCase(name: "RTL oscillator decodes cached PLL words and checks live lock") {
            var bytes = [UInt8](repeating: 0, count: 32)
            bytes[2] = 0x40
            bytes[0x10] = 0x40
            bytes[0x12] = 0x10
            bytes[0x14...0x16] = [8, 0x8e, 0x23]
            try expectEqual(try RTLOscillatorDriver.programmedFrequency(bytes), 324_999_975.5859375)
            try expectEqual(RTLOscillatorDriver.fractionByte(bytes, targetHz: 324_997_100), 0x74)
            try expectEqual(RTLOscillatorDriver.fractionByte(bytes, targetHz: 325_003_700), 0xb0)
            try expect(RTLOscillatorDriver.fractionByte(bytes, targetHz: 325_020_000) == nil)
            try expect(RTLOscillatorDriver.sameMux([324_997_100, 325_003_700]))
            try expect(!RTLOscillatorDriver.sameMux([449_999_999, 450_000_000]))
            for (offset, mask) in [(2, 0x40), (7, 0x80), (0x10, 0x10), (0x12, 0x10)] {
                var damaged = bytes
                damaged[offset] ^= UInt8(mask)
                try expect(RTLOscillatorDriver.fractionByte(damaged, targetHz: 325_003_700) == nil)
                do {
                    _ = try RTLOscillatorDriver.programmedFrequency(damaged)
                    throw TestFailure("Accepted bad status byte \(offset)")
                } catch SDRError.io { }
            }
        },
        TestCase(name: "RTL oscillator requires a local descriptor with matching serial") {
            func descriptor(_ transport: DeviceTransport, _ serial: String?) -> DeviceDescriptor {
                DeviceDescriptor(id: "rtlsdr:fixture", name: "Stub", transport: transport, serialNumber: serial,
                                 frequencyRange: 1...1e9, sampleRates: [])
            }
            try expect(RTLOscillator.supports(descriptor(.rtlSDR, "fixture")))
            try expect(!RTLOscillator.supports(descriptor(.rtlSDR, nil)))
            try expect(!RTLOscillator.supports(descriptor(.rtlSDR, "other")))
            try expect(!RTLOscillator.supports(descriptor(.pluto, "fixture")))
        },
        TestCase(name: "RTL oscillator finishes in symbol order and closes after standby") {
            let stub = OscillatorStub()
            let progress = OSAllocatedUnfairLock(initialState: [RTLOscillatorProgress]())
            let plan = try RTLOscillatorPlan()
            let result = try await RTLOscillatorCoordinator(clock: symbolClock()).run(
                serial: "fixture", plan: plan, progress: { value in progress.withLock { $0.append(value) } }
            ) { stub }
            let steps = progress.withLock { $0 }
            try expectEqual(steps.map(\.index), [0, 1, 2])
            try expectEqual(steps.map(\.programmedHz), plan.programmedHz)
            try expectEqual(steps.map(\.targetHz), plan.positionsHz)
            for (index, step) in steps.enumerated() {
                try expectNear(step.elapsedSeconds, Double(index) * plan.symbolSeconds, tolerance: 1e-6)
            }
            try expect(result.completedSymbols == 3 && !result.cancelled && result.standbyAccepted && result.closed)
            try expectEqual(stub.log, ["prepare", "tune", "tune", "tune", "confirm", "standby", "close"])
        },
        TestCase(name: "RTL oscillator holds repeated symbols and checks the final lock before close") {
            let plan = try RTLOscillatorPlan(message: "A", symbolSeconds: 1 / 32, toneCount: 8)
            let stub = OscillatorStub(.finalLock)
            let coordinator = RTLOscillatorCoordinator(clock: symbolClock())
            do {
                _ = try await coordinator.run(serial: "fixture", plan: plan) { stub }
                throw TestFailure("Missed final PLL loss")
            } catch SDRError.io(let message) { try expectEqual(message, "Lost terminal lock") }
            let transitions = zip(plan.positionsHz, plan.positionsHz.dropFirst()).filter { $0 != $1 }.count
            try expectEqual(stub.log.filter { $0 == "tune" }.count, transitions + 1)
            try expectEqual(Array(stub.log.suffix(3)), ["confirm", "standby", "close"])
        },
        TestCase(name: "RTL oscillator skips a late retune and closes at the half-symbol deadline") {
            let plan = try RTLOscillatorPlan(symbolSeconds: 1 / 32)
            let stub = OscillatorStub()
            let coordinator = RTLOscillatorCoordinator(clock: symbolClock(delay: plan.symbolSeconds / 2))
            do {
                _ = try await coordinator.run(serial: "fixture", plan: plan) { stub }
                throw TestFailure("Transmitted a late symbol")
            } catch SDRError.io(let message) {
                try expect(message.contains("Missed the next RTL symbol"))
            }
            try expectEqual(stub.log, ["prepare", "tune", "standby", "close"])
        },
        TestCase(name: "RTL oscillator handles startup, lock, tuning stall and shutdown failures") {
            for fault in [Fault.prepare, .tune, .mismatch, .stall, .standby, .close] {
                let stub = OscillatorStub(fault)
                let coordinator = RTLOscillatorCoordinator()
                do {
                    _ = try await coordinator.run(serial: "fixture", plan: RTLOscillatorPlan()) { stub }
                    throw TestFailure("Unexpected success with \(fault)")
                } catch SDRError.io(let message) {
                    if fault == .standby || fault == .close {
                        try expect(message.contains("shutdown incomplete"))
                    }
                }
                let expected = fault == .prepare ? ["prepare"] : ["prepare", "tune"]
                try expectEqual(stub.log, expected + ["standby", "close"])
                let clean = fault != .standby && fault != .close
                try expectEqual(coordinator.shutdown(), clean)
                try expectEqual(coordinator.shutdown(), clean)
            }
        },
        TestCase(name: "RTL oscillator Quit tracks a failed close until the same radio closes cleanly") {
            let plan = try RTLOscillatorPlan()
            for retrySerial in ["fixture", "other"] {
                let coordinator = RTLOscillatorCoordinator()
                for (serial, fault) in [("fixture", Fault.close), (retrySerial, .tune)] {
                    let stub = OscillatorStub(fault)
                    do {
                        _ = try await coordinator.run(serial: serial, plan: plan) { stub }
                        throw TestFailure("Unexpected success with \(fault)")
                    } catch SDRError.io { }
                    try expectEqual(stub.log, ["prepare", "tune", "standby", "close"])
                }
                try expectEqual(coordinator.shutdown(), retrySerial == "fixture")
            }
        },
        TestCase(name: "RTL oscillator Stop and shutdown interrupt a symbol and reject double-open") {
            for terminating in [false, true] {
                let coordinator = RTLOscillatorCoordinator()
                let stub = OscillatorStub()
                let plan = try RTLOscillatorPlan(message: "TEST", symbolSeconds: 0.5)
                let (began, notify) = AsyncStream<Void>.makeStream()
                let run = Task {
                    defer { notify.finish() }
                    return try await coordinator.run(serial: "fixture", plan: plan, progress: { _ in notify.yield(()) }) { stub }
                }
                for await _ in began { break }
                do {
                    _ = try await coordinator.run(serial: "fixture", plan: plan) { throw TestFailure("Opened twice") }
                    throw TestFailure("Duplicate run succeeded")
                } catch SDRError.io { }
                if terminating {
                    try expect(coordinator.shutdown())
                    try expectEqual(stub.log.last, "close")
                } else {
                    run.cancel()
                }
                let report = try await run.value
                try expect(report.cancelled && report.completedSymbols == 0 && report.closed && report.standbyAccepted)
                try expectEqual(stub.log, ["prepare", "tune", "standby", "close"])
                do {
                    _ = try await coordinator.run(serial: "fixture", plan: plan) { throw SDRError.deviceNotFound }
                    throw TestFailure("Open unexpectedly succeeded")
                } catch is CancellationError where terminating {
                } catch SDRError.deviceNotFound where !terminating { }
            }
        },
    ]
}

// UI fixtures wait for the requested duration so Stop can interrupt them.
// Scheduler jitter must not move a simulated PLL past its next symbol.
func symbolClock(delay: Double = 0, paced: Bool = false) -> RTLSymbolClock {
    let time = OSAllocatedUnfairLock(initialState: DispatchTime.now())
    return RTLSymbolClock(now: { time.withLock { $0 } }) { deadline, stop in
        let previous = time.withLock { $0 }
        let interval = paced ? previous.distance(to: deadline) : .nanoseconds(0)
        if stop.wait(timeout: .now() + interval) == .success { return false }
        time.withLock { $0 = deadline + delay }
        return true
    }
}

private enum Fault: Sendable { case prepare, tune, mismatch, stall, standby, close, finalLock }

private final class OscillatorStub: RTLOscillatorIO, Sendable {
    private let events = OSAllocatedUnfairLock(initialState: [String]())
    private let fault: Fault?
    var log: [String] { events.withLock { $0 } }
    init(_ fault: Fault? = nil) { self.fault = fault }

    func prepare() throws {
        events.withLock { $0.append("prepare") }
        if fault == .prepare { throw SDRError.io("Unsupported USB clock") }
    }
    func tune(targetHz: Double) throws -> Double {
        events.withLock { $0.append("tune") }
        if fault == .tune || fault == .standby || fault == .close { throw SDRError.io("Loss of lock") }
        if fault == .stall { Thread.sleep(forTimeInterval: 0.16) }
        return fault == .mismatch ? 0 : try RTLOscillatorDriver.predict(targetHz)
    }
    func confirm(programmedHz: Double) throws {
        events.withLock { $0.append("confirm") }
        if fault == .finalLock { throw SDRError.io("Lost terminal lock") }
    }
    func standby() -> Bool {
        events.withLock { $0.append("standby") }
        return fault != .standby
    }
    func close() -> Bool {
        events.withLock { $0.append("close") }
        return fault != .close
    }
}
