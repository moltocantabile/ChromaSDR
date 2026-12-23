import ChromaSDRCore
import Foundation

public enum TXSignalKind: String, CaseIterable, Sendable, Hashable {
    case silence = "Zero I/Q"
    case tone = "Carrier"
    case twoTone = "Two tones"
    case binary = "Binary data"
    case am = "AM"
    case dsb = "DSB"
    case usb = "USB"
    case lsb = "LSB"
    case nfm = "NFM"
    case wfm = "WFM"
    case cw = "CW Morse"
    case rtty = "RTTY"
    case ax25 = "AX.25 packet"
    case robot36 = "SSTV · Robot 36"
    case pd120 = "SSTV · PD120"
    case iqFile = "I/Q file"

    package var sstvMode: SSTVMode? {
        switch self {
        case .robot36: .robot36
        case .pd120: .pd120
        default: nil
        }
    }

    package var isSideband: Bool { self == .dsb || self == .usb || self == .lsb }
}

public struct TXSignalSettings: Sendable, Equatable {
    public var kind: TXSignalKind = .silence
    /// Signed baseband shift relative to the hardware LO.
    public var offsetHz: Double = 0
    public var spacingHz: Double = 10_000
    public var binary = TXBinarySettings()
    public var audioHz: Double = 1_000
    public var audioURL: URL?
    public var useMicrophone = false
    public var audioGainDB: Double = 0
    public var iqURL: URL?
    public var imageURL: URL?
    public var packetSource = ""
    public var packetDestination = "CQ"
    public var packetMessage = "Hello"
    public var loop = true
    public var message = "CQ"
    public var wordsPerMinute: Double = 18
    public var baud: Double = 45.45
    public var shiftHz: Double = 170
    public var depth: Double = 0.75
    public var deviationHz: Double = 2_500
    public var rdsEnabled = false
    public var rdsPI: UInt16 = 0xCAFE
    public var rdsPS = "CHROMA"
    public var radioText = "ChromaSDR"

    public init() {}

    /// Checks the selected signal without touching a file, the microphone or the radio.
    public func validate(configuration: TransmitConfiguration) throws {
        _ = try validateAndDescribeTuning(configuration: configuration)
    }

    package func validateAndDescribeTuning(configuration: TransmitConfiguration) throws -> String? {
        let rate = configuration.sampleRate
        guard (8_000...100_000_000).contains(rate), configuration.waveform.sampleRate == rate,
              configuration.bandwidthHz > 0, configuration.bandwidthHz <= rate,
              (-60...0).contains(configuration.waveform.peakDBFS),
              configuration.loHz.isFinite, configuration.device.tuningLimitsHz.contains(configuration.loHz) else {
            throw DuplexError.invalidConfiguration("Check the TX frequency, sample rate, bandwidth and peak level.")
        }
        let output = configuration.device.output
        let oscillatorWarning = output?.warning(at: configuration.loHz)
        let halfWidthHz: Double
        switch kind {
        case .silence:
            return oscillatorWarning
        case .iqFile:
            guard iqURL?.isFileURL == true else {
                throw DuplexError.invalidConfiguration("Choose an I/Q recording.")
            }
            return oscillatorWarning
        case .tone:
            halfWidthHz = 0
        case .twoTone:
            guard spacingHz > 0 else {
                throw DuplexError.invalidConfiguration("Set a positive separation between the two tones.")
            }
            halfWidthHz = spacingHz / 2
        case .binary:
            halfWidthHz = try TXBinaryEncoder(settings: binary, sampleRateHz: rate, loop: loop).halfWidthHz
        case .cw:
            _ = try makeKey(rate)
            halfWidthHz = 200
        case .ax25:
            _ = try makePacket(rate)
            halfWidthHz = 3_000 + deviationHz
        case .robot36, .pd120:
            guard imageURL?.isFileURL == true else {
                throw DuplexError.invalidConfiguration("Choose an SSTV image.")
            }
            guard (100...12_500).contains(deviationHz) else {
                throw DuplexError.invalidConfiguration("Set FM deviation from 100 to 12,500 Hz.")
            }
            halfWidthHz = 3_000 + deviationHz
        case .rtty:
            guard (10...2_000).contains(shiftHz) else {
                throw DuplexError.invalidConfiguration("Set RTTY shift between 10 and 2,000 Hz.")
            }
            _ = try makeRTTY(rate)
            halfWidthHz = shiftHz / 2 + baud
        case .am, .nfm, .wfm, .dsb, .usb, .lsb:
            let lowHz: Double = kind.isSideband ? 300 : 20
            let limitHz: Double = kind == .nfm || kind.isSideband ? 3_000 : 15_000
            let testTone = !useMicrophone && audioURL == nil
            guard !testTone || (lowHz...limitHz).contains(audioHz) else {
                throw DuplexError.invalidConfiguration("Set the audio tone between \(Int(lowHz)) and \(Int(limitHz)) Hz.")
            }
            guard testTone || ((-30...40).contains(audioGainDB) && (useMicrophone || audioURL?.isFileURL == true)) else {
                throw DuplexError.invalidConfiguration("Choose a local audio file or microphone and set gain from −30 to +40 dB.")
            }
            if kind == .am {
                guard (0...1).contains(depth) else {
                    throw DuplexError.invalidConfiguration("Set AM depth between 0% and 100%.")
                }
            } else if kind == .nfm || kind == .wfm {
                let range: ClosedRange<Double> = kind == .nfm ? 100...12_500 : 12_500...100_000
                guard range.contains(deviationHz) else {
                    throw DuplexError.invalidConfiguration("Set deviation from \(Int(range.lowerBound)) to \(Int(range.upperBound)) Hz.")
                }
            }
            if kind == .wfm, rdsEnabled {
                _ = try rdsMetadata()
                halfWidthHz = deviationHz + RDSTap.subcarrierFrequencyHz + 2 * RDSDecoder.symbolRate
            } else {
                halfWidthHz = (testTone ? audioHz : limitHz) + (kind == .nfm || kind == .wfm ? deviationHz : 0)
            }
        }
        let belowHz = kind == .usb ? 0 : halfWidthHz
        let aboveHz = kind == .lsb ? 0 : halfWidthHz
        guard offsetHz - belowHz > -configuration.bandwidthHz / 2, offsetHz + aboveHz < configuration.bandwidthHz / 2 else {
            throw DuplexError.invalidConfiguration("Reduce the I/Q shift or widen the TX bandwidth to fit the signal and its sidebands.")
        }
        let range = configuration.device.tuningLimitsHz
        let centerHz = configuration.loHz + offsetHz
        guard range.contains(centerHz - belowHz), range.contains(centerHz + aboveHz) else {
            let minimumHz = (range.lowerBound + belowHz).rounded(.up)
            let maximumHz = (range.upperBound - aboveHz).rounded(.down)
            throw DuplexError.invalidConfiguration(String(format: "Set TX frequency to %.6f–%.6f MHz to keep the full signal in the radio range.",
                                                          minimumHz / 1e6, maximumHz / 1e6))
        }
        return oscillatorWarning ?? output?.warning(at: centerHz - belowHz) ?? output?.warning(at: centerHz + aboveHz)
    }

    fileprivate func makePacket(_ rate: Double) throws -> AX25Encoder {
        try AX25Encoder(source: packetSource, destination: packetDestination, text: packetMessage,
                        sampleRateHz: rate, deviationHz: deviationHz, loop: loop)
    }

    fileprivate func rdsMetadata() throws -> TXRDSMetadata {
        try TXRDSMetadata(pi: rdsPI, programmeService: rdsPS, radioText: radioText)
    }

    fileprivate func makeRTTY(_ sampleRateHz: Double) throws -> TXRTTYKey {
        try TXRTTYKey(message: message, baud: baud, sampleRateHz: sampleRateHz, loop: loop)
    }

    fileprivate func makeKey(_ sampleRateHz: Double) throws -> TXMorseKey {
        try TXMorseKey(message: message, wordsPerMinute: wordsPerMinute, sampleRateHz: sampleRateHz, loop: loop)
    }
}

/// The radio pulls consecutive frames synchronously. One lock owns all file cursors and oscillator state.
public final class TXSignalSource: @unchecked Sendable {
    private let lock = NSLock()
    private let settings: TXSignalSettings
    private var modulator: TXModulator
    private var binary: TXBinaryEncoder?
    private var rds: TXRDSMultiplex?
    private var rtty: TXRTTYKey?
    private var packet: AX25Encoder?
    private var key: TXMorseKey?
    private var playback: TXPlayback?

    public init(settings: TXSignalSettings, configuration: TransmitConfiguration, liveAudio: TXLiveAudio? = nil) throws {
        try settings.validate(configuration: configuration)
        let rate = configuration.sampleRate
        self.settings = settings
        modulator = TXModulator(sampleRateHz: rate, offsetHz: settings.offsetHz, peakDBFS: configuration.waveform.peakDBFS)
        switch settings.kind {
        case .binary:
            binary = try TXBinaryEncoder(settings: settings.binary, sampleRateHz: rate, loop: settings.loop)
        case .cw:
            key = try settings.makeKey(rate)
        case .rtty:
            rtty = try settings.makeRTTY(rate)
        case .ax25:
            packet = try settings.makePacket(rate)
        case .robot36, .pd120:
            playback = try TXPlayback(audio: settings, outputRateHz: rate, live: nil)
        case .iqFile:
            if let url = settings.iqURL {
                playback = try TXPlayback(iq: url, outputRateHz: rate, loop: settings.loop)
            }
        case .am, .nfm, .wfm, .dsb, .usb, .lsb:
            if settings.kind == .wfm, settings.rdsEnabled {
                rds = try TXRDSMultiplex(metadata: settings.rdsMetadata(), sampleRateHz: rate, deviationHz: settings.deviationHz)
            }
            if settings.useMicrophone || settings.audioURL != nil {
                playback = try TXPlayback(audio: settings, outputRateHz: rate, live: liveAudio)
            }
        case .silence, .tone, .twoTone:
            break
        }
    }

    /// Returns exactly `count` complex frames in 12-bit codes. A finite source pads its final block
    /// with zeros and returns an empty array on every subsequent read.
    public func read(_ count: Int) throws -> [Int16] {
        guard (1...1_048_576).contains(count) else {
            throw DuplexError.invalidConfiguration("Request 1–1,048,576 complex samples per block.")
        }
        return try lock.withLock {
            switch settings.kind {
            case .silence:
                return [Int16](repeating: 0, count: count * 2)
            case .tone, .twoTone:
                return modulator.carrier(count: count, spacingHz: settings.kind == .twoTone ? settings.spacingHz : 0)
            case .binary:
                return binary?.read(count, modulator: &modulator) ?? []
            case .cw:
                return modulator.key(key?.envelope(count: count) ?? [])
            case .ax25:
                return packet?.read(count, modulator: &modulator) ?? []
            case .robot36, .pd120, .rtty, .iqFile, .am, .nfm, .wfm, .dsb, .usb, .lsb:
                let block = try playback?.read(count)
                let levels = rtty?.levels(count: count)
                let available = block?.real.count ?? levels?.count ?? count
                guard available > 0 else { return [] }
                var samples: [Int16]
                if settings.kind == .iqFile, let block {
                    samples = modulator.quantize(real: block.real, imaginary: block.imaginary)
                } else if settings.kind.isSideband {
                    let side: Double = settings.kind == .usb ? 1 : settings.kind == .lsb ? -1 : 0
                    samples = modulator.sideband(count: available, audio: block, toneHz: settings.audioHz, side: side)
                } else if let levels {
                    samples = modulator.modulate(count: available, audio: levels, toneHz: 0, amDepth: nil,
                                                 deviationHz: settings.shiftHz / 2)
                } else {
                    samples = modulator.modulate(count: available, audio: block?.real,
                                                 toneHz: settings.audioHz, amDepth: settings.kind == .am ? settings.depth : nil,
                                                 deviationHz: settings.deviationHz, rds: rds)
                }
                if available < count { samples.append(contentsOf: repeatElement(0, count: 2 * (count - available))) }
                return samples
            }
        }
    }
}
