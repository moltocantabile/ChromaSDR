import ChromaSDRCore
import ChromaSDRFeatures
import ChromaSDRHardware
import Foundation
import os

package struct DuplexLabForm: Equatable, Sendable {
    package enum Path: String, CaseIterable, Sendable {
        case cable = "Cable + pad", antenna = "Antenna"

        var policy: DuplexPolicy { self == .cable ? .cable : .antenna }
    }

    package enum Mode: String, CaseIterable, Sendable {
        case continuous = "Continuous", burst = "Burst"
    }

    package enum AudioInput: String, CaseIterable, Sendable {
        case tone = "Test tone", file = "Audio file", microphone = "Microphone"
    }

    package var mode: Mode = .continuous
    package var path: Path = .antenna {
        didSet {
            guard path != oldValue else { return }
            externalAttenuationDB = path == .cable ? "30" : "0"
            gainDB = defaultGainDB
            peakDBFS = "-20"
            durationMS = "100"
        }
    }
    package var rxMHz = ""
    package var txMHz: String
    package var sampleRateHz: Double
    package var bandwidthMHz = "1.0"
    package var gainDB = "-89.75"
    var defaultGainDB = "-89.75"
    package var antenna: String?
    package var externalAttenuationDB = "0"
    package var kind: TXSignalKind = .tone {
        didSet {
            guard oldValue != kind else { return }
            if kind == .wfm { deviationHz = "75000" }
            if kind == .nfm { deviationHz = "2500" }
            if kind == .ax25 || kind.sstvMode != nil {
                mode = .continuous
                deviationHz = kind == .ax25 ? "2500" : "5000"
                loop = false
            }
        }
    }
    package var audioInput: AudioInput = .tone
    package var audioURL: URL?
    package var iqURL: URL?
    package var imageURL: URL?
    package var packetSource = ""
    package var packetDestination = "CQ"
    package var packetMessage = "Hello"
    package var loop = true
    package var message = "CQ"
    package var wordsPerMinute = "18"
    package var baud = "45.45"
    package var shiftHz = "170"
    package var spacingKHz = "10"
    package var binaryModulation: TXBinarySettings.Modulation = .fsk
    package var binaryFormat: TXBinarySettings.Format = .bits
    package var binaryPayload = TXBinarySettings().payload
    package var binaryRate = "1200"
    package var binaryShiftHz = "2400"
    package var binaryMarkHz = "1200"
    package var binarySpaceHz = "2200"
    package var binaryDeviationHz = "2500"
    package var audioHz = "1000"
    package var audioGainDB = "0"
    package var depthPercent = "75"
    package var deviationHz = "2500"
    package var rdsEnabled = false
    package var rdsPI = "CAFE"
    package var rdsPS = "CHROMA"
    package var radioText = "ChromaSDR"
    package var iqShiftKHz = ""
    package var peakDBFS = "-20"
    package var durationMS = "100"

    private static let sampleLimit = 1_048_576

    package var maximumDurationMS: Double {
        // Round down to a value the operator can enter without exceeding the sample limit.
        let limitUS = (Double(Self.sampleLimit) * 1_000_000 / sampleRateHz).rounded(.down)
        return min(path.policy.maximumDurationSeconds * 1_000, limitUS / 1_000)
    }

    package init(centerFrequencyHz: Double, sampleRateHz: Double) {
        txMHz = formattedFrequency(centerFrequencyHz)
        self.sampleRateHz = sampleRateHz
    }

    package mutating func fillPreset(tone: Bool) {
        rxMHz = ""
        txMHz = tone ? "1500.1" : "2400"
        sampleRateHz = 2_097_152
        bandwidthMHz = "2.097152"
        kind = tone ? .tone : .silence
        iqShiftKHz = ""
        peakDBFS = "-20"
        gainDB = tone ? "-30" : "-89.75"
        durationMS = tone ? "250" : "100"
    }

    package func plan(device: DeviceDescriptor, sessionID: UUID) throws -> DuplexLabPlan {
        guard let target = FrequencyParser.parse(txMHz), device.tuningLimitsHz.contains(target),
              let bandwidth = FrequencyParser.parse(bandwidthMHz) else {
            throw DuplexError.invalidConfiguration("Enter a valid TX frequency and bandwidth in MHz.")
        }
        // Prefer a full shift either side of DC within the carrier's own reported band.
        // A narrow band can still use a smaller shift. Outside reported bands, keep
        // their limits advisory and enforce the driver's numeric limits as usual.
        func nearbyCenter(distanceHz: Double, path: RFPath?) -> Double {
            let limits = device.tuningLimitsHz
            let band = path?.bandsHz?.first { $0.contains(target) } ?? path?.frequencyRangeHz
            let usable = band.flatMap { $0.contains(target) ? $0.clamped(to: limits) : nil } ?? limits
            let lower = (target - distanceHz).rounded()
            let upper = (target + distanceHz).rounded()
            if usable.contains(lower) { return lower }
            if usable.contains(upper) { return upper }
            let low = usable.lowerBound.rounded(.up)
            let high = usable.upperBound.rounded(.down)
            guard low <= high else { return target.rounded() }
            return target - low >= high - target ? low : high
        }
        let rx: Double
        if device.supportsDuplexMonitor {
            let autoRX = kind == .tone ? nearbyCenter(distanceHz: min(100_000, sampleRateHz / 4), path: device.input) : target.rounded()
            guard let center = rxMHz.isEmpty ? autoRX : FrequencyParser.parse(rxMHz), device.tuningLimitsHz.contains(center) else {
                throw DuplexError.invalidConfiguration("Enter a valid RX center or clear the field for Auto.")
            }
            rx = center
        } else {
            rx = target
        }
        let lo: Double
        if !usesIQShift {
            lo = target.rounded()
        } else if iqShiftKHz.isEmpty {
            lo = kind == .tone ? nearbyCenter(distanceHz: min(100_000, bandwidth / 4), path: device.output) : target.rounded()
        } else {
            guard let shift = Double(iqShiftKHz), shift.isFinite else {
                throw DuplexError.invalidConfiguration("Enter an I/Q shift in kHz or clear the field for Auto.")
            }
            lo = (target - shift * 1_000).rounded()
            guard device.tuningLimitsHz.contains(lo) else {
                throw DuplexError.invalidConfiguration("The I/Q shift puts the TX LO outside the radio range. Change the shift or clear it for Auto.")
            }
        }
        let policy = path.policy
        guard let gain = Double(gainDB), let pad = Double(externalAttenuationDB),
              pad.isFinite, pad >= policy.minimumExternalAttenuationDB else {
            throw DuplexError.invalidConfiguration("Enter TX gain and the installed external attenuation (minimum \(Int(policy.minimumExternalAttenuationDB)) dB).")
        }
        guard let peak = Double(peakDBFS), (-60...policy.maximumPeakDBFS).contains(peak) else {
            throw DuplexError.invalidConfiguration("Set the peak from −60 to \(Int(policy.maximumPeakDBFS)) dBFS.")
        }
        let duration: Double
        if mode == .burst {
            guard let ms = Double(durationMS), ms >= 10, ms <= maximumDurationMS else {
                throw DuplexError.invalidConfiguration(String(format: "Set the duration from 10 to %g ms at this rate.", maximumDurationMS))
            }
            duration = ms / 1_000
        } else {
            // A streaming waveform describes one non-cyclic transport buffer.
            duration = min(32_768 / sampleRateHz, policy.maximumDurationSeconds)
        }
        let waveform = TXWaveform(sampleRate: sampleRateHz, peakDBFS: peak, durationSeconds: duration)
        let config = TransmitConfiguration(device: device, sessionID: sessionID, loHz: lo, sampleRate: sampleRateHz,
                                           bandwidthHz: bandwidth, attenuationDB: gain, externalAttenuationDB: pad,
                                           waveform: waveform, antenna: antenna)
        try policy.validate(config)
        // Match the hardware's half-sample tolerance and keep allocations bounded.
        let count = (waveform.durationSeconds * sampleRateHz).rounded()
        guard (1...Double(Self.sampleLimit)).contains(count) else {
            throw DuplexError.invalidConfiguration(String(format: "Use at most %g ms at this rate or select a lower sample rate.", maximumDurationMS))
        }
        var signal = try signalSettings()
        // Include any fractional hertz left after setting the oscillator in the synthesized I/Q.
        if usesIQShift { signal.offsetHz = target - lo }
        let txWarning = try signal.validateAndDescribeTuning(configuration: config)
        let warnings = [txWarning, device.supportsDuplexMonitor ? device.input.warning(at: rx) : nil].compactMap { $0 }
        return DuplexLabPlan(path: path, mode: mode, rxHz: rx, configuration: config, signal: signal,
                             sampleCount: Int(count), tuningWarnings: warnings)
    }

    var usesAudio: Bool { kind == .am || kind == .nfm || kind == .wfm || kind.isSideband }
    var usesIQShift: Bool { kind != .silence && kind != .iqFile }

    private func signalSettings() throws -> TXSignalSettings {
        func number(_ text: String, _ name: String) throws -> Double {
            guard let value = Double(text), value.isFinite else {
                throw DuplexError.invalidConfiguration("Enter a valid \(name).")
            }
            return value
        }
        var signal = TXSignalSettings()
        signal.kind = kind
        signal.loop = loop
        if kind == .twoTone { signal.spacingHz = try number(spacingKHz, "tone spacing in kHz") * 1_000 }
        if kind == .binary {
            signal.binary.modulation = binaryModulation
            signal.binary.format = binaryFormat
            signal.binary.payload = binaryPayload
            signal.binary.bitsPerSecond = try number(binaryRate, "data rate in bit/s")
            if binaryModulation == .fsk {
                signal.binary.shiftHz = try number(binaryShiftHz, "FSK shift in Hz")
            } else if binaryModulation == .afsk {
                signal.binary.markHz = try number(binaryMarkHz, "mark tone in Hz")
                signal.binary.spaceHz = try number(binarySpaceHz, "space tone in Hz")
                signal.binary.deviationHz = try number(binaryDeviationHz, "FM deviation in Hz")
            }
        }
        if kind == .iqFile { signal.iqURL = iqURL }
        if kind == .ax25 {
            guard mode == .continuous else {
                throw DuplexError.invalidConfiguration("Select Continuous to send a complete AX.25 packet.")
            }
            signal.packetSource = packetSource
            signal.packetDestination = packetDestination
            signal.packetMessage = packetMessage
            signal.deviationHz = try number(deviationHz, "FM deviation in Hz")
        }
        if let format = kind.sstvMode {
            guard mode == .continuous else {
                throw DuplexError.invalidConfiguration("Select Continuous to send a complete \(format.rawValue) image.")
            }
            signal.imageURL = imageURL
            signal.deviationHz = try number(deviationHz, "FM deviation in Hz")
        }
        if kind == .cw {
            signal.message = message
            signal.wordsPerMinute = try number(wordsPerMinute, "Morse speed")
        }
        if kind == .rtty {
            signal.message = message
            signal.baud = try number(baud, "RTTY baud rate")
            signal.shiftHz = try number(shiftHz, "RTTY shift in Hz")
        }
        if kind == .wfm, rdsEnabled {
            guard rdsPI.count == 4, rdsPI.allSatisfy(\.isHexDigit), let pi = UInt16(rdsPI, radix: 16) else {
                throw DuplexError.invalidConfiguration("Enter the four hexadecimal digits of the RDS PI code.")
            }
            signal.rdsEnabled = true
            signal.rdsPI = pi
            signal.rdsPS = rdsPS
            signal.radioText = radioText
        }
        if usesAudio {
            switch audioInput {
            case .tone: signal.audioHz = try number(audioHz, "audio frequency in Hz")
            case .file:
                guard let audioURL else { throw DuplexError.invalidConfiguration("Choose an audio file.") }
                signal.audioURL = audioURL
            case .microphone:
                guard mode == .continuous else {
                    throw DuplexError.invalidConfiguration("Select Continuous to transmit live microphone audio.")
                }
                signal.useMicrophone = true
            }
            if audioInput != .tone { signal.audioGainDB = try number(audioGainDB, "audio gain in dB") }
            if kind == .am { signal.depth = try number(depthPercent, "modulation depth") / 100 }
            else if kind == .nfm || kind == .wfm { signal.deviationHz = try number(deviationHz, "deviation in Hz") }
        }
        return signal
    }
}

package struct DuplexLabPlan: Sendable {
    package let path: DuplexLabForm.Path
    package let mode: DuplexLabForm.Mode
    package let rxHz: Double
    package let configuration: TransmitConfiguration
    package let signal: TXSignalSettings
    package let sampleCount: Int
    package let tuningWarnings: [String]
    var streamSampleLimit: Int?

    package var targetHz: Double? {
        switch signal.kind {
        case .iqFile, .silence: nil
        default: configuration.loHz + signal.offsetHz
        }
    }

    package var monitorTargetHz: Double? {
        // The ±2-bin comparison assumes one stationary tone and rejects the RX DC notch.
        guard configuration.device.supportsDuplexMonitor, signal.kind == .tone, let targetHz else { return nil }
        let offset = abs(rxHz - targetHz)
        let margin = 3 * configuration.sampleRate / 2_048
        guard offset >= margin, offset < configuration.sampleRate / 2 - margin else { return nil }
        return targetHz
    }

    package var wfmMonitorHz: Double? {
        guard configuration.device.supportsDuplexMonitor, signal.kind == .wfm, let targetHz,
              abs(targetHz - rxHz) + 100_000 < configuration.sampleRate / 2 else { return nil }
        return targetHz
    }

    var repeats: Bool {
        signal.kind == .binary || signal.kind == .cw || signal.kind == .rtty || signal.kind == .ax25 || signal.kind.sstvMode != nil ||
        signal.kind == .iqFile || signal.audioURL != nil
    }

    var durationLabel: String {
        if mode == .burst { return String(format: "%g ms", configuration.waveform.durationSeconds * 1_000) }
        if let streamSampleLimit { return String(format: "%g s", Double(streamSampleLimit) / configuration.sampleRate) }
        return repeats && !signal.loop ? "Once" : "Until stopped"
    }

    package func verifyIdentity(uri: String, serialNumber: String) throws {
        let selected = configuration.device
        guard uri == selected.id, selected.transport == .soapy || !serialNumber.isEmpty,
              selected.serialNumber == nil || serialNumber == selected.serialNumber else {
            throw SDRError.io("Radio identity changed. Refresh the device list before transmitting.")
        }
    }

    var frequencyLabel: String {
        guard let targetHz else { return "LO \(formattedFrequency(configuration.loHz)) MHz" }
        let decimals = abs(targetHz - targetHz.rounded()) < 0.0005 ? 6 : 9
        return String(format: "%.*f MHz", decimals, targetHz / 1e6)
    }

    package var summary: String {
        let c = configuration
        let tuning = targetHz == nil ? "" : String(format: "TX LO %.6f MHz · I/Q %+.9g kHz\n", c.loHz / 1e6, signal.offsetHz / 1_000)
        return "\(signal.kind.rawValue) · \(frequencyLabel) · \(durationLabel)\n" + tuning
            + String(format: "TX gain %.2f dB · peak limit %g dBFS · pad %g dB",
                     c.attenuationDB, c.waveform.peakDBFS, c.externalAttenuationDB ?? 0)
    }

    package func makeSource(liveAudio: TXLiveAudio? = nil, readback: TXReadback? = nil) throws -> TXSignalSource {
        guard signal.kind == .tone, let targetHz, let readback else {
            return try TXSignalSource(settings: signal, configuration: configuration, liveAudio: liveAudio)
        }
        // Use the accepted LO and sample clock for oscillator phase only. The transport
        // keeps its original waveform identity, sample count and deadline.
        var carrier = signal
        carrier.offsetHz = targetHz - readback.loHz
        let rate = readback.sampleRateHz
        let clock = TransmitConfiguration(
            device: configuration.device, loHz: readback.loHz, sampleRate: rate,
            bandwidthHz: min(readback.bandwidthHz > 0 ? readback.bandwidthHz : configuration.bandwidthHz, rate),
            waveform: TXWaveform(sampleRate: rate, peakDBFS: configuration.waveform.peakDBFS)
        )
        return try TXSignalSource(settings: carrier, configuration: clock)
    }

    package func makeBurst(readback: TXReadback? = nil) throws -> TXIQBurst {
        guard mode == .burst else { throw DuplexError.invalidConfiguration("Select Burst for finite playback.") }
        let source = try makeSource(readback: readback)
        return try TXIQBurst(waveform: configuration.waveform, samples: source.read(sampleCount), policy: path.policy)
    }

    func prepareTransmission(liveAudio: TXLiveAudio? = nil, readback: TXReadback? = nil) async throws -> DuplexTransmission {
        try await Task.detached(priority: .userInitiated) { [self] in
            if mode == .burst { return .burst(try makeBurst(readback: readback)) }
            let source = try makeSource(liveAudio: liveAudio, readback: readback)
            return .stream(source, TXStreamMeter(sampleRateHz: configuration.sampleRate, microphone: liveAudio,
                                                 sampleLimit: streamSampleLimit))
        }.value
    }

    package func preview() throws -> SpectrumSlice {
        guard !signal.useMicrophone else { throw DuplexError.invalidConfiguration("Choose a file or tone to preview.") }
        let source = try makeSource()
        let fftSize = 4_096
        if signal.kind == .cw {
            // Move past the key's 5 ms raised-cosine attack to measure a settled mark.
            _ = try source.read(Int((configuration.sampleRate * 0.005).rounded()))
        }
        let samples = try source.read(fftSize).map { Float($0) / 2_048 }
        let buffer = IQBuffer(samples: samples, sampleRate: configuration.sampleRate, centerFrequency: configuration.loHz)
        return try SpectrumAnalyzer(fftSize: fftSize, configuration: .init(window: .hann, averagingCount: 1))
            .process(buffer, removingDC: false)
    }
}

// Use raw RX buffers so peak hold, averaging and delayed display updates cannot contaminate the comparison.
package actor DuplexToneMonitor {
    /// Estimate channel power by integrating Hann bins, correcting for their equivalent noise
    /// bandwidth. Compare equal widths away from the channel with a 25 kHz guard on each side.
    package struct WFMBand: Sendable {
        private var channel = 0.0
        private var adjacent: Double?
        package private(set) var frames = 0
        package var dBFS: Double? { channel > 0 ? 10 * log10(channel) : nil }
        package var contrastDB: Double? {
            guard channel > 0, let adjacent, adjacent > 0 else { return nil }
            return 10 * log10(channel / adjacent)
        }

        mutating func observe(_ slice: SpectrumSlice, targetHz: Double) {
            let bins = slice.binsDBFS
            guard !bins.isEmpty, slice.resolutionBandwidthHz > 0,
                  let low = slice.nearestBin(to: targetHz - 100_000),
                  let high = slice.nearestBin(to: targetHz + 100_000) else { return }
            let binHz = slice.sampleRate / Double(bins.count)
            func power(_ range: ClosedRange<Int>) -> Double {
                var sum = 0.0
                for i in range { sum += pow(10, Double(bins[i]) / 10) }
                return sum * binHz / slice.resolutionBandwidthHz
            }
            frames += 1
            let weight = 1 / Double(min(frames, 16))
            channel += weight * (power(low...high) - channel)
            if let a = slice.nearestBin(to: targetHz - 225_000),
               let b = slice.nearestBin(to: targetHz - 125_000),
               let c = slice.nearestBin(to: targetHz + 125_000),
               let d = slice.nearestBin(to: targetHz + 225_000) {
                let normalized = (power(a...b) + power(c...d)) * Double(high - low + 1) / Double(b - a + d - c + 2)
                adjacent = (1 - weight) * (adjacent ?? 0) + weight * normalized
            }
        }

        func summary(before: WFMBand, gainDB: Double?, automatic: Bool) -> String? {
            guard let dBFS else { return nil }
            var text = String(format: "Local RX · 200 kHz · %.1f dBFS", dBFS)
            if let contrastDB { text += String(format: " · %+.1f dB vs nearby", contrastDB) }
            if let gainDB, gainDB.isFinite {
                text += String(format: "\nRX gain %.1f dB", gainDB) + (automatic ? " (AGC)" : "")
            }
            if let baseline = before.dBFS { text += String(format: " · before TX %.1f dBFS", baseline) }
            return text
        }
    }

    package struct Peak: Sendable {
        package var band = WFMBand()
        package private(set) var frames = 0
        package private(set) var dBFS: Float = -.infinity
        package private(set) var frequencyHz: Double = 0

        mutating func observe(_ slice: SpectrumSlice, targetHz: Double) {
            let count = slice.binsDBFS.count
            guard let bin = slice.nearestBin(to: targetHz) else { return }
            let range = max(0, bin - 2)...min(count - 1, bin + 2)
            guard let best = range.max(by: { slice.binsDBFS[$0] < slice.binsDBFS[$1] }),
                  slice.binsDBFS[best].isFinite else { return }
            frames += 1
            if slice.binsDBFS[best] > dBFS {
                dBFS = slice.binsDBFS[best]
                frequencyHz = slice.hannPeakFrequencyHz(atBin: best)
            }
        }
    }

    private let targetHz: Double
    let wfm: Bool
    private let analyzer: SpectrumAnalyzer
    package private(set) var peak = Peak()

    package init(targetHz: Double, wfm: Bool = false) throws {
        self.targetHz = targetHz
        self.wfm = wfm
        analyzer = try SpectrumAnalyzer(fftSize: 2_048, configuration: .init(window: .hann, averagingCount: 1))
    }

    package func observe(_ buffer: IQBuffer) {
        guard buffer.count >= 2_048 else { return }
        let slice = analyzer.process(buffer)
        if wfm { peak.band.observe(slice, targetHz: targetHz) }
        else { peak.observe(slice, targetHz: targetHz) }
    }

    package func beginBurst() -> Peak {
        defer { peak = Peak() }
        return peak
    }
}

enum DuplexTransmission: Sendable {
    case burst(TXIQBurst)
    case stream(TXSignalSource, TXStreamMeter)
}

// Publish progress at display cadence without dispatching a task for every USB write.
final class TXStreamMeter: Sendable {
    private struct State {
        var start = ContinuousClock.now
        var samples = 0
        var levelDBFS = -Double.infinity
        var nextLevel = ContinuousClock.now
        var rate = TXFeedRate()
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let sampleRateHz: Double
    private let microphone: TXLiveAudio?
    private let sampleLimit: Int?

    init(sampleRateHz: Double, microphone: TXLiveAudio?, sampleLimit: Int? = nil) {
        self.sampleRateHz = sampleRateHz
        self.microphone = microphone
        self.sampleLimit = sampleLimit
    }

    func read(_ source: TXSignalSource, count: Int) throws -> [Int16] {
        let requested = sampleLimit.map { limit in state.withLock { min(count, limit - $0.samples) } } ?? count
        guard requested > 0 else { return [] }
        var block = try source.read(requested)
        // Both transmit transports expect a full block or EOF. Never repeat the tail.
        if !block.isEmpty && requested < count {
            block.append(contentsOf: repeatElement(0, count: 2 * (count - requested)))
        }
        observe(block)
        return block
    }

    func startTracking() {
        state.withLock { $0.start = .now }
    }

    func observe(_ block: [Int16]) {
        guard !block.isEmpty, state.withLock({ ContinuousClock.now >= $0.nextLevel }) else { return }
        var maximum = 0
        for i in stride(from: 0, to: min(8_192, block.count), by: 2) {
            let re = Int(block[i]), im = Int(block[i + 1])
            maximum = max(maximum, re * re + im * im)
        }
        let peak = maximum > 0 ? 10 * log10(Double(maximum) / (2_048 * 2_048)) : -Double.infinity
        state.withLock {
            $0.levelDBFS = peak
            $0.nextLevel = .now.advanced(by: .milliseconds(150))
        }
    }

    func pushed(_ count: Int) {
        state.withLock { $0.samples = count }
    }

    var progress: TXStreamProgress {
        let input = microphone?.readMeter()
        return state.withLock { values in
            let elapsed = values.start.duration(to: .now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            values.rate.observe(samples: values.samples, elapsedSeconds: seconds, requestedHz: sampleRateHz)
            return TXStreamProgress(sampleCount: values.samples, elapsedSeconds: seconds,
                                    peakDBFS: values.levelDBFS, requestedHz: sampleRateHz,
                                    feed: values.rate, input: input)
        }
    }
}

package struct TXFeedRate {
    private var lastSampleCount = 0
    private var lastSeconds = 0.0
    private var slowIntervals = 0
    package private(set) var measuredHz: Double?
    package var isSlow: Bool { slowIntervals >= 2 }

    package init() {}

    package mutating func observe(samples: Int, elapsedSeconds: Double, requestedHz: Double) {
        let duration = elapsedSeconds - lastSeconds
        guard duration >= 1 else { return }
        let measured = Double(samples - lastSampleCount) / duration
        measuredHz = measured
        slowIntervals = measured < 0.95 * requestedHz ? slowIntervals + 1 : 0
        lastSampleCount = samples
        lastSeconds = elapsedSeconds
    }
}

package struct TXStreamProgress {
    package let sampleCount: Int
    package let elapsedSeconds: Double
    package let peakDBFS: Double
    let requestedHz: Double
    let feed: TXFeedRate
    let input: TXLiveAudio.Meter?

    package static func timer(_ elapsedSeconds: Double) -> String {
        let tenths = Int((elapsedSeconds * 10).rounded())
        let seconds = tenths / 10
        return String(format: "%02d:%02d:%02d.%d", seconds / 3_600, seconds / 60 % 60, seconds % 60, tenths % 10)
    }

    func summary(live: Bool) -> String {
        let hz = live ? feed.measuredHz : (elapsedSeconds > 0 ? Double(sampleCount) / elapsedSeconds : nil)
        let rate = hz.map { String(format: "%.3f", $0 / 1e6) } ?? "…"
        let target = String(format: "%.3f MS/s", requestedHz / 1e6)
        func level(_ db: Double) -> String { db.isFinite ? String(format: "%.1f dBFS", db) : "−∞ dBFS" }
        var text = "\(Self.timer(elapsedSeconds)) · \(sampleCount.formatted()) samples"
        text += "\nUSB \(live ? "feed" : "average") \(rate) / \(target) · I/Q peak \(level(peakDBFS))"
        if let input {
            text += "\nMicrophone \(level(input.peakDBFS)) · \(input.shortReads) short reads"
        }
        return text
    }
}
