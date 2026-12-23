import ChromaSDRCore
import Foundation

private typealias Phasor = SIMD2<Double>

private func wave(_ cycles: Double) -> Phasor {
    let phase = 2 * Double.pi * cycles
    return Phasor(cos(phase), sin(phase))
}

private func multiply(_ a: Phasor, _ b: Phasor) -> Phasor {
    Phasor(a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x)
}

private func power(_ a: Phasor) -> Double { a.x * a.x + a.y * a.y }

/// Single-consumer streaming receiver. Reads only receiver I/Q. No TX events,
/// clock, message length, start time or tuner readback enter the detector.
package final class FundamentalReceiver {
    private let inputRateHz: Double
    private let inputCenterHz: Double
    private let rotation: Phasor
    private var oscillator = Phasor(1, 0)
    private var accumulator = 0.0
    private static let pilotHz = -7407.0
    private static let frequencies: [Double] = [pilotHz] + FundamentalText.offsetsHz.map { offset in
        let step = 7_200_000.0 / 65536
        let programmed = ((FundamentalText.centerHz + offset) / step).rounded() * step
        // Empirical spacing from the common drifting line on the tested pair.
        return programmed - FundamentalText.centerHz + 8054.95 + pilotHz
    }
    private static let bank = frequencies.map { hz in
        (0..<256).map { wave(-Double($0) * hz / 65536) }
    }
    private static let increments = frequencies.map { wave(-$0 / 256) }
    private static let reference = (-52...52).map { hz in
        (-192..<192).map { wave(-Double($0 * hz) / 256) }
    }
    private static let window: [Double] = (0..<384).map { 0.5 - 0.5 * cos(2 * .pi * Double($0) / 383) }

    private let ticks: Int
    package let channel: FundamentalChannel
    private let direct: DirectToneBank?
    package var tracksPilot: Bool { direct == nil }
    private var continuity = IQContinuity()
    private var mixerIndex = 0
    private var baseband: Phasor = .zero
    private var block = [Phasor](repeating: .zero, count: 256)
    private var fill = 0
    private var phase = [Phasor](repeating: Phasor(1, 0), count: 33)
    private var projected: [[Phasor]] = []
    private var slices: [[Phasor]] = []
    private var strengths: [Double] = []
    private var search: [TextFrameSearch]
    private var tick = 0
    private var lastFrame = -1000
    private var lastSync = -10000
    package private(set) var gaps = 0
    package private(set) var hasReference = false
    package var synchronized: Bool { tick - lastSync < ticks * 126 && lastSync > lastFrame }

    package init(symbolSeconds: Double, centerHz: Double = FundamentalText.centerHz,
                 inputRateHz: Double = FundamentalText.sampleRateHz, inputCenterHz: Double? = nil,
                 relativePPM: Double = 2, keyReference: Bool = false) throws {
        guard FundamentalText.symbolSeconds.contains(symbolSeconds) else {
            throw SDRError.invalidConfiguration("Choose a supported fundamental symbol duration.")
        }
        let channel = try FundamentalChannel(centerHz: centerHz)
        self.channel = channel
        let tunedHz = inputCenterHz ?? channel.receiverHz
        guard (65_536...Double(UInt32.max)).contains(inputRateHz), (-200...200).contains(relativePPM),
              abs(tunedHz - centerHz) + 20_000 <= inputRateHz / 2 else {
            throw SDRError.invalidConfiguration("Choose a receiver with room for the fundamental tones and check the clock offset.")
        }
        self.inputRateHz = inputRateHz
        self.inputCenterHz = tunedHz
        // Keep the detector's +8 Hz residual and nominal +2 ppm reference.
        rotation = wave((tunedHz - centerHz + 8 - (relativePPM - 2) * centerHz * 1e-6) / inputRateHz)
        if try channel.reference(symbolSeconds: symbolSeconds, keyed: keyReference) == .fixed {
            direct = nil
            ticks = Int(symbolSeconds * 8)
        } else {
            let bank = DirectToneBank(channel: channel, seconds: symbolSeconds, keyed: keyReference)
            direct = bank
            ticks = bank.phases
        }
        search = Array(repeating: TextFrameSearch(inBand: direct == nil), count: ticks)
    }

    package func consume(_ input: IQBuffer) throws -> [String] {
        guard input.sampleRate == inputRateHz, input.centerFrequency == inputCenterHz,
              input.samples.count.isMultiple(of: 2) else {
            throw SDRError.invalidConfiguration("Receiver center or sample rate changed during fundamental text reception.")
        }
        if continuity.observe(input) {
            gaps += 1
            direct?.reset()
            search = Array(repeating: TextFrameSearch(inBand: direct == nil), count: ticks)
            projected.removeAll()
            slices.removeAll()
            strengths.removeAll()
            mixerIndex = 0
            oscillator = Phasor(1, 0)
            accumulator = 0
            baseband = .zero
            fill = 0
            lastSync = -10000
            lastFrame = -1000
            hasReference = false
        }
        var result: [String] = []
        // Integrate to 65,536 S/s, splitting boundary samples across adjacent
        // intervals. Preserve oscillator phase and fractional time across buffers.
        for i in stride(from: 0, to: input.samples.count, by: 2) {
            let x = multiply(Phasor(Double(input.samples[i]), Double(input.samples[i + 1])), oscillator)
            oscillator = multiply(oscillator, rotation)
            mixerIndex += 1
            if mixerIndex == 4096 {
                oscillator /= sqrt(power(oscillator))
                mixerIndex = 0
            }
            accumulator += 65_536
            if accumulator >= inputRateHz {
                accumulator -= inputRateHz
                let carry = x * (accumulator / 65_536)
                if let message = appendBaseband(baseband + x - carry) { result.append(message) }
                baseband = carry
            } else { baseband += x }
        }
        return result
    }

    // Each 1/256 second projection retains common phase across every tone.
    private func appendBaseband(_ sample: Phasor) -> String? {
        if let direct {
            guard let metrics = direct.append(sample) else { return nil }
            return accept(metrics, referenceOK: true)
        }
        block[fill] = sample
        fill += 1
        guard fill == block.count else { return nil }
        fill = 0
        var row = [Phasor](repeating: .zero, count: 33)
        for i in row.indices {
            let coefficients = Self.bank[i]
            var sum = Phasor.zero
            for j in block.indices { sum += multiply(block[j], coefficients[j]) }
            row[i] = multiply(sum, phase[i])
            phase[i] = multiply(phase[i], Self.increments[i])
        }
        return appendProjection(row)
    }

    // Overlapping 1.5 s pilot estimates. The center 125 ms is corrected
    // with the strongest local frequency and phase, even during oscillator warmup.
    package func appendProjection(_ row: [SIMD2<Double>]) -> String? {
        precondition(row.count == 33)
        projected.append(row)
        guard projected.count == Self.window.count else { return nil }
        let pilot = projected.indices.map { projected[$0][0] * Self.window[$0] }
        let energy = pilot.reduce(0) { $0 + power($1) }
        var best = Phasor.zero
        var index = 0
        for (i, basis) in Self.reference.enumerated() {
            var sum = Phasor.zero
            for j in pilot.indices { sum += multiply(pilot[j], basis[j]) }
            if power(sum) > power(best) { best = sum; index = i }
        }
        let gain = Phasor(best.x, -best.y) / max(1e-24, sqrt(power(best)))
        var slice = [Phasor](repeating: .zero, count: 32)
        for j in 176..<208 {
            let correction = multiply(gain, Self.reference[index][j])
            let tones = projected[j]
            for i in slice.indices { slice[i] += multiply(tones[i + 1], correction) }
        }
        projected.removeFirst(32)
        slices.append(slice)
        strengths.append(power(best) / max(1e-24, energy))
        if slices.count > ticks { slices.removeFirst(); strengths.removeFirst() }
        guard slices.count == ticks else { return nil }
        hasReference = strengths.filter { $0 >= 9 }.count * 2 >= ticks
        var integrated = [Phasor](repeating: .zero, count: 32)
        for part in slices {
            for i in integrated.indices { integrated[i] += part[i] }
        }
        let powers = integrated.map(power)
        let mean = max(1e-24, powers.reduce(0, +) / 32)
        let metrics = powers.map { Float(sqrt($0 / mean + 0.1)) }
        return accept(metrics, referenceOK: hasReference)
    }

    private func accept(_ metrics: [Float], referenceOK: Bool) -> String? {
        tick += 1
        let offset = tick % ticks
        // A CRC-confirmed boundary predicts the next preamble within one
        // timing bin. Continue the regular asynchronous search in parallel.
        let elapsed = tick - lastFrame
        let symbols = (elapsed + ticks / 2) / ticks
        let adjacent = tracksPilot && abs(elapsed - symbols * ticks) <= 1
        let message = search[offset].append(metrics, pilot: referenceOK, following: adjacent ? symbols : nil)
        if search[offset].syncSeen { lastSync = tick }
        // Adjacent phases can decode the same high-SNR frame across both symbol edges.
        guard let message, tick - lastFrame > 3 * ticks else { return nil }
        lastFrame = tick
        return message
    }
}

/// Short integrations tolerate oscillator drift without a separate pilot.
/// Accumulate power over each symbol and search up to eight timing phases.
private final class DirectToneBank {
    private let coefficients: [[Phasor]]
    private let increment: [Phasor]
    private var phase = [Phasor](repeating: .init(1, 0), count: 32)
    private var block = [Phasor](repeating: .zero, count: 128)
    private var fill = 0
    private let coherent: Int
    private let tracker: ClockTracker?
    private let length: Int
    let phases: Int
    private var projections: [[Phasor]] = []
    private var powerRows: [[Double]]
    private var accum = [Double](repeating: 0, count: 32)
    private var count = 0

    init(channel: FundamentalChannel, seconds: Double, keyed: Bool) {
        // The input mixer leaves +8 Hz. The measured relative crystal
        // error on this pair is about +2 ppm, including the receiver clock.
        // Center the keyed search 16 Hz below the nominal LO, near the
        // middle of the measured clock line drift during warmup.
        let offset = 8 + channel.centerHz * 2e-6 - (keyed ? 16 : 0)
        let frequencies = channel.programmedHz.map { $0 - channel.centerHz + offset }
        coefficients = frequencies.map { hz in (0..<128).map { wave(-Double($0) * hz / 65_536) } }
        increment = frequencies.map { wave(-$0 / 512) }
        length = Int(seconds * 512)
        phases = min(8, length)
        coherent = min(length, 6)
        tracker = keyed ? ClockTracker(length: length) : nil
        powerRows = keyed ? [] : Array(repeating: Array(repeating: 0, count: 32), count: length - coherent + 1)
    }

    func reset() {
        fill = 0
        count = 0
        tracker?.reset()
        projections.removeAll(keepingCapacity: true)
        accum = Array(repeating: 0, count: 32)
    }

    func append(_ sample: Phasor) -> [Float]? {
        block[fill] = sample
        fill += 1
        guard fill == block.count else { return nil }
        fill = 0
        var row = [Phasor](repeating: .zero, count: 32)
        for i in row.indices {
            let basis = coefficients[i]
            var sum = Phasor.zero
            for j in block.indices { sum += multiply(block[j], basis[j]) }
            row[i] = multiply(sum, phase[i])
            phase[i] = multiply(phase[i], increment[i])
        }
        if let tracker { return tracker.append(row).map(Self.metrics) }
        projections.append(row)
        guard projections.count == coherent else { return nil }
        let index = count % powerRows.count
        for i in row.indices {
            var sum = Phasor.zero
            for part in projections { sum += part[i] }
            if count >= powerRows.count { accum[i] -= powerRows[index][i] }
            let energy = power(sum)
            powerRows[index][i] = energy
            accum[i] += energy
        }
        projections.removeFirst()
        count += 1
        guard count >= powerRows.count, (count - powerRows.count).isMultiple(of: length / phases) else { return nil }
        return Self.metrics(accum)
    }

    private static func metrics(_ accum: [Double]) -> [Float] {
        // Leave room for both the keyed tone and a strong stationary line.
        // Bound their influence on the noise estimate and on each branch.
        let sorted = accum.sorted()
        let background = sorted.dropLast(2).reduce(0, +) / 30
        let mean = max(1e-24, min(accum.reduce(0, +) / 32, background * 1.5))
        return accum.map { Float(min(3.5, sqrt(max(0, $0) / mean + 0.1))) }
    }
}

/// Estimate a common frequency offset from the received tone grid alone.
/// Overlapping 125 ms coherent sections resolve tones during warmup.
/// Longer symbols add section powers so phase can drift between sections.
private final class ClockTracker {
    private let length: Int
    private let span = 64
    private let bins = 25
    private let step: Int
    private let decay: Double
    private let weights: [[Phasor]]
    private var rows: [[Phasor]] = []
    private var history: [[Double]] = []
    private var scores: [Double]
    private var total: [Double]

    init(length: Int) {
        self.length = length
        // Share overlapping sections across all eight symbol phases. Every
        // supported duration has an integral phase step on the 512 Hz grid.
        step = min(1 << (length / 8).trailingZeroBitCount, span)
        decay = pow(0.96, Double(length) / 128)
        scores = Array(repeating: 0, count: bins)
        total = Array(repeating: 0, count: bins * 32)
        // Half-bin steps cover ±48 Hz without crossing the next PLL word.
        weights = (-12...12).map { bin in (0..<64).map { wave(Double(bin * $0) / 128) } }
    }

    func reset() {
        rows.removeAll(keepingCapacity: true)
        history.removeAll(keepingCapacity: true)
        scores = Array(repeating: 0, count: bins)
        total = Array(repeating: 0, count: bins * 32)
    }

    func append(_ row: [Phasor]) -> [Double]? {
        rows.append(row)
        guard rows.count == span else { return nil }
        var energies = Array(repeating: 0.0, count: total.count)
        var sums = Array(repeating: Phasor.zero, count: 32)
        for b in 0..<bins {
            for j in rows.indices {
                let w = weights[b][j]
                let part = rows[j]
                for i in 0..<32 { sums[i] += multiply(part[i], w) }
            }
            for i in 0..<32 {
                energies[32 * b + i] = power(sums[i])
                sums[i] = .zero
            }
        }
        rows.removeFirst(step)
        history.append(energies)
        for i in energies.indices { total[i] += energies[i] }
        guard (history.count - 1) * step + span == length else { return nil }
        // The keyed tone changes each symbol, but the clock offset is common.
        // Follow the strongest normalized peaks across recent windows.
        var best = 0
        for b in scores.indices {
            let band = total[(32 * b)..<(32 * b + 32)]
            let level = (band.max() ?? 0) / max(1e-24, band.reduce(0, +) / 32)
            scores[b] = scores[b] * decay + level
            if scores[b] > scores[best] { best = b }
        }
        var powers = Array(repeating: 0.0, count: 32)
        for b in max(0, best - 1)...min(bins - 1, best + 1) {
            for i in powers.indices { powers[i] = max(powers[i], total[32 * b + i]) }
        }
        for _ in 0..<(length / 8 / step) {
            let first = history.removeFirst()
            for i in first.indices { total[i] -= first[i] }
        }
        return powers
    }
}
