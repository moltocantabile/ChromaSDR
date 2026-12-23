import ChromaSDRFeatures
import ChromaSDRCore
import ChromaSDRHardware
import ChromaSDRScripting
import Combine
import Foundation

@MainActor
package final class RTLOscillatorForm: ObservableObject {
    package enum Source: String, CaseIterable {
        case carrier = "Carrier", alternate = "Alternating tones", sweep = "Stepped sweep"
        case pattern = "Three positions", fsk = "FSK text", direct = "Fundamental text"
        case binary = "Binary data · FSK", morse = "Morse · FSK", rtty = "RTTY"
        case packet = "AX.25 frame · Slow FSK"

        var usesShift: Bool { [.alternate, .sweep, .binary, .morse, .rtty, .packet].contains(self) }
        var usesMessage: Bool { [.direct, .fsk, .morse, .rtty, .packet, .binary].contains(self) }
    }

    enum Mode: String, CaseIterable { case once = "Once", timed = "Timed burst", continuous = "Continuous" }
    package init() {}
    @Published package var source: Source = .pattern
    @Published var mode: Mode = .once
    @Published var durationMS = "1000"
    @Published package var center = "325.000000"
    @Published package var directSeconds = 0.25
    @Published package var keyReference = true

    func keysReference(at hz: Double) -> Bool {
        keyReference && FundamentalChannel.supportsKeying(centerHz: hz, symbolSeconds: directSeconds)
    }

    @Published package var compactText = false
    @Published package var message = ""
    @Published package var toneCount = 2
    @Published package var seconds = 0.25
    @Published package var showPreview = false
    @Published package var shiftHz = "2400"
    @Published package var steps = 8
    @Published package var baud = "45.45"
    @Published package var wordsPerMinute = "18"
    @Published package var format = TXBinarySettings.Format.bits
    @Published package var callsign = ""
    @Published package var destination = "CQ"
    @Published var fileError: String?

    var playback: RTLOscillatorPlan.Playback {
        switch mode {
        case .once: .once
        case .continuous: .continuous
        case .timed: .timed((Double(durationMS) ?? 0) / 1000)
        }
    }

    package func makePlan(_ payload: ScriptPayload? = nil) throws -> RTLOscillatorPlan {
        var kind = source
        var run = playback
        if let payload {
            if let issue = payload.timingError(for: .transmit) { throw SDRError.invalidConfiguration(issue) }
            guard payload.gainDB == nil, payload.peakDBFS == nil, payload.sampleRateHz == nil,
                  payload.toneHz == nil, payload.path == nil else {
                throw SDRError.invalidConfiguration("The RTL oscillator accepts frequency, source, text and timing. Load binary data in the transmitter or pass text.")
            }
            if let name = payload.source {
                let names: [String: Source] = [
                    "carrier": .carrier, "alternating": .alternate, "sweep": .sweep, "pattern": .pattern,
                    "fsk": .fsk, "fundamental": .direct, "binary": .binary, "cw": .morse,
                    "rtty": .rtty, "ax25": .packet
                ]
                guard let value = names[name.lowercased()] else {
                    throw SDRError.invalidConfiguration("Unsupported RTL oscillator source ‘\(name)’. Use carrier, alternating, sweep, pattern, fsk, fundamental, binary, cw, rtty or ax25.")
                }
                kind = value
            }
            guard payload.text == nil || kind.usesMessage else {
                throw SDRError.invalidConfiguration("Choose a message source to send text.")
            }
            if let duration = payload.durationSeconds { run = .timed(duration) }
            else { run = payload.mode == "once" ? .once : .continuous }
        }
        guard let hz = payload?.centerFrequencyHz ?? FrequencyParser.parse(center, defaultUnit: .mhz) else {
            throw SDRError.invalidConfiguration("Enter an oscillator frequency in MHz.")
        }
        let text = payload?.text ?? message
        let plan = try pattern(kind, hz: hz, text: text, repeatMorse: run != .once)
        return try plan.playing(run)
    }

    private func pattern(_ kind: Source, hz: Double, text: String, repeatMorse: Bool) throws -> RTLOscillatorPlan {
        switch kind {
        case .direct:
            return try RTLOscillatorPlan(fundamentalText: text, symbolSeconds: directSeconds, centerHz: hz,
                                         compact: compactText, keyReference: keysReference(at: hz))
        case .pattern:
            return try RTLOscillatorPlan(centerHz: hz, symbolSeconds: seconds)
        case .fsk:
            guard !text.isEmpty else { throw SDRError.invalidConfiguration("Enter a short FSK message.") }
            return try RTLOscillatorPlan(centerHz: hz, message: text, symbolSeconds: seconds, toneCount: toneCount)
        case .carrier:
            return try RTLOscillatorPlan(centerHz: hz, positionsHz: [hz], symbolSeconds: 0.25)
        default: break
        }
        guard let shift = Double(shiftHz), Int(exactly: shift) != nil, (10...1_000_000).contains(shift) else {
            throw SDRError.invalidConfiguration("Enter a spacing of 10–1,000,000 whole Hz.")
        }
        let low = hz - floor(shift / 2)
        let high = low + shift
        func keyed(_ levels: [Bool], at period: Double) throws -> RTLOscillatorPlan {
            let pair = try [low, high].map(RTLOscillatorDriver.predict)
            guard pair[0] != pair[1] else { throw SDRError.invalidConfiguration("Increase the shift to separate the two PLL positions.") }
            return try RTLOscillatorPlan(centerHz: hz, positionsHz: levels.map { $0 ? high : low }, symbolSeconds: period)
        }
        switch kind {
        case .alternate: return try keyed([false, true], at: seconds)
        case .sweep:
            guard (2...128).contains(steps), shift >= Double(steps - 1) else {
                throw SDRError.invalidConfiguration("Choose 2–128 steps with at least 1 Hz between them.")
            }
            let positions = (0..<steps).map { low + (shift * Double($0) / Double(steps - 1)).rounded() }
            return try RTLOscillatorPlan(centerHz: hz, positionsHz: positions, symbolSeconds: seconds)
        case .binary:
            var binary = TXBinarySettings()
            binary.format = format
            binary.payload = text
            return try keyed(binary.encodedBits(), at: seconds)
        case .packet:
            return try keyed(AX25Encoder.nrzi(source: callsign, destination: destination, text: text), at: seconds)
        case .rtty:
            guard let rate = Double(baud), (25...96).contains(rate) else {
                throw SDRError.invalidConfiguration("Enter an RTTY speed of 25–96 baud.")
            }
            let key = try TXRTTYKey(message: text, baud: rate, sampleRateHz: rate * 2, loop: false)
            return try keyed(key.levels.map { $0 > 0 }, at: 0.5 / rate)
        case .morse:
            guard let speed = Double(wordsPerMinute), (5...60).contains(speed) else {
                throw SDRError.invalidConfiguration("Enter a Morse speed of 5–60 WPM.")
            }
            // A frame here is one dot. Space parks on the lower frequency.
            let key = try TXMorseKey(message: text, wordsPerMinute: speed, sampleRateHz: speed / 1.2, loop: repeatMorse)
            return try keyed(key.segments.flatMap { Array(repeating: $0.on, count: $0.frames) }, at: 1.2 / speed)
        default: throw SDRError.invalidConfiguration("Choose an oscillator source.")
        }
    }

    nonisolated package static func fileHex(_ url: URL) throws -> String {
        guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw SDRError.invalidConfiguration("Choose a local binary file.")
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let bytes = try file.read(upToCount: 513), (1...512).contains(bytes.count) else {
            throw SDRError.invalidConfiguration("Choose a file containing 1–512 bytes.")
        }
        return bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}
