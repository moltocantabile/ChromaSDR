import ChromaSDRCore
import Foundation

package struct StressOptionsError: LocalizedError, Sendable, Equatable {
    let message: String

    package var errorDescription: String? { message }
}

package enum StressDevice: String, Sendable, Equatable {
    case simulator
    case rtlsdr
    case pluto
    case both
}

/// Track delivery at the consumer. Hardware sample indices alone cannot reveal
/// an undersupplied USB stream. Exclude setup, the first block and file replay.
package struct StressWindow: Sendable {
    private var first: ContinuousClock.Instant?
    private var last: ContinuousClock.Instant?
    private var subsequentSamples = 0

    package init() {}

    package mutating func observe(_ count: Int, at time: ContinuousClock.Instant) {
        if first == nil { first = time } else { subsequentSamples += count }
        last = time
    }

    package var samplesPerSecond: Double? {
        guard let first, let last, last > first else { return nil }
        return Double(subsequentSamples) / ((last - first) / .seconds(1))
    }

    package func overlapSeconds(with other: Self) -> Double {
        guard let first, let last, let start = other.first, let end = other.last else { return 0 }
        return max(0, (min(last, end) - max(first, start)) / .seconds(1))
    }
}

package struct StressOptions: Sendable {
    package static let maximumSessions = 32
    package static let maximumFFTSize = 32_768
    package static let maximumDurationSeconds = 3_600.0
    static let primarySliceID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
    static let secondarySliceID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2))

    package var device = StressDevice.simulator
    package var frequencyHz = 100_000_000.0
    package var seconds = 2.0
    package var sampleRateHz = 2_048_000.0
    package var fftSize = 2_048
    package var sessions = 1
    package var slices = 1
    package var cycles = 1
    package var recordDirectoryURL: URL?
    var requestedTimeoutSeconds: Double?
    private var plutoFrequencyHz = 2_400_000_000.0
    private var plutoRateHz = 2_097_152.0
    private var rtlSerial: String?
    private var rtlGainDB: Double?

    package func forSession(_ session: Int) -> StressOptions {
        guard device == .both else { return self }
        var result = self
        result.sessions = 1
        result.device = session == 0 ? .rtlsdr : .pluto
        if result.device == .pluto {
            result.frequencyHz = plutoFrequencyHz
            result.sampleRateHz = plutoRateHz
        }
        return result
    }

    package func selectReceiver(in devices: [DeviceDescriptor]) throws -> DeviceDescriptor {
        let expected: DeviceTransport
        switch device {
        case .rtlsdr: expected = .rtlSDR
        case .pluto: expected = .pluto
        default: throw StressOptionsError(message: "Select one physical radio for this session.")
        }
        let matching = devices.filter {
            $0.transport == expected && (device != .rtlsdr || rtlSerial == nil || rtlSerial == $0.serialNumber)
        }
        guard matching.count == 1, let descriptor = matching.first else {
            throw StressOptionsError(message: "Expected one \(device.rawValue) receiver, found \(matching.count).")
        }
        return descriptor
    }

    package func matchesReadback(frequencyHz: Double?, rateHz: Double?) -> Bool {
        guard frequencyHz == configuration.hardwareFrequencyHz, let rateHz else { return false }
        // AD9363 clock quantization can report 3,071,999 Hz for 3.072 MS/s.
        return abs(rateHz - sampleRateHz) <= (device == .pluto ? 1 : 0)
    }

    package var timeoutSeconds: Double {
        min(Self.maximumDurationSeconds, requestedTimeoutSeconds ?? max(10, 1.5 * seconds * Double(cycles) + 5))
    }

    package var configuration: ReceiverConfiguration {
        var config = ReceiverConfiguration(centerFrequency: frequencyHz, sampleRate: sampleRateHz, fftSize: fftSize)
        if device == .rtlsdr { config.gainDB = rtlGainDB }
        return config
    }

    package var sliceConfigurations: [VFOSliceConfiguration] {
        let primaryOffsetHz = slices == 1 ? 0 : -0.183 * sampleRateHz
        let primary = VFOSliceConfiguration(
            id: Self.primarySliceID,
            centerFrequencyHz: configuration.centerFrequency + primaryOffsetHz,
            mode: .fm,
            squelchDBFS: configuration.squelchDBFS,
            nfmConfiguration: NFMConfiguration()
        )
        guard slices == 2 else { return [primary] }
        let secondary = VFOSliceConfiguration(
            id: Self.secondarySliceID,
            centerFrequencyHz: configuration.centerFrequency + 0.271 * sampleRateHz,
            mode: .wfm,
            squelchDBFS: configuration.squelchDBFS
        )
        return [primary, secondary]
    }

    package func makeVFOSet() throws -> VFOSet {
        try VFOSet(
            slices: sliceConfigurations,
            selectedSliceID: Self.primarySliceID,
            receiverCenterFrequencyHz: configuration.centerFrequency,
            sampleRateHz: sampleRateHz,
            capacity: MultiSliceCapacity(workspacePaneCount: 1)
        )
    }

    package static let help = """
    Usage: ChromaSDRStress [options]

    Receiver and recording stress with indexed gap accounting.

    Options:
      --device NAME        simulator, rtlsdr, pluto, or both (default: simulator)
      --frequency HZ       Receiver center, or RTL center with both (default: 100000000, Pluto: 2400000000)
      --seconds N          Active receive time per cycle, 0<N<=3600 (default: 2)
      --rate HZ            Receiver rate, or RTL rate with both (default: 2048000, Pluto: 2097152)
      --pluto-frequency HZ Pluto center with both (default: 2400000000)
      --pluto-rate HZ      Pluto rate with both (default: 2097152)
      --rtl-serial SERIAL  Select the RTL-SDR that reports this serial
      --rtl-gain DB        Manual gain on the RTL-SDR only (default: AGC)
      --fft-size N         Power-of-two FFT size, 64...32768 (default: 2048)
      --sessions N         Simulator sessions, 1...32 (default: 1). Hardware uses one per radio.
      --slices 1|2         1 keeps legacy FFT/recording stress; 2 adds a VFO bank
      --cycles N           Start/stop cycles per session (default: 1)
      --record-dir PATH    Record and reopen one .iq/.json pair per session/cycle
      --timeout N          Overall wall-clock limit, 0<N<=3600; default min(3600, max(10, 1.5*seconds*cycles+5))
      --help, -h           Show this help

    Each simulator session reuses one SimulatedSDR and IQRecorder across all cycles.
    Hardware modes require exactly one radio of each selected kind. A cycle
    starts the receiver, consumes indexed IQBuffer values through SpectrumAnalyzer,
    stops the receiver, and validates any finalized recording with bounded playback.
    Playback verifies metadata, file size, sample count, continuity, and SHA-256.
    With --slices 2, each radio runs its own offset NFM and WFM channels at up
    to 3.2 MS/s. Simulator runs with two slices use one session. Output includes
    per-session bank timing and per-slice audio and status metrics.

    Output is one JSON object on stdout. Exit status is 0 for a clean run, 1 for
    gaps, restart/finalization/metadata failures or timeout, and 2 for invalid usage.
    Hardware needs the corresponding USB radios and their native libraries.
    Both mode requires concurrent sample delivery in every cycle. For physical
    runs of at least 2 seconds, a pace below 95% of nominal also fails.

    Example:
      ChromaSDRStress --seconds 5 --rate 2048000 --fft-size 2048 \\
        --sessions 2 --cycles 3 --record-dir /tmp/ChromaSDR-stress
      ChromaSDRStress --seconds 1 --slices 2 --rate 3200000
      ChromaSDRStress --device rtlsdr --frequency 103717500 --slices 2 \\
        --rate 2048000 --seconds 3 --record-dir /tmp/ChromaSDR-live
      ChromaSDRStress --device both --slices 2 --seconds 5 --cycles 2 --record-dir /tmp/ChromaSDR-pair
    """

    package static func parse(_ arguments: [String]) throws -> StressOptions? {
        var options = StressOptions()
        var supplied = Set<String>()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--help", "-h":
                print(help)
                return nil
            case "--device", "--frequency", "--seconds", "--rate", "--pluto-frequency", "--pluto-rate",
                 "--rtl-gain", "--rtl-serial", "--fft-size", "--sessions", "--slices", "--cycles", "--record-dir", "--timeout":
                supplied.insert(argument)
                guard index + 1 < arguments.count else {
                    throw StressOptionsError(message: "Missing value for \(argument).")
                }
                let value = arguments[index + 1]
                switch argument {
                case "--device":
                    guard let parsed = StressDevice(rawValue: value.lowercased()) else {
                        throw StressOptionsError(message: "--device must be simulator, rtlsdr, pluto, or both.")
                    }
                    options.device = parsed
                case "--frequency":
                    options.frequencyHz = try positiveDouble(value, name: argument)
                case "--rtl-serial":
                    guard !value.isEmpty, !value.hasPrefix("--") else {
                        throw StressOptionsError(message: "Missing value for --rtl-serial.")
                    }
                    options.rtlSerial = value
                case "--rtl-gain":
                    guard let gain = Double(value), Int32(exactly: (gain * 10).rounded()) != nil else {
                        throw StressOptionsError(message: "--rtl-gain must be representable in tenths of a dB.")
                    }
                    options.rtlGainDB = gain
                case "--pluto-frequency":
                    options.plutoFrequencyHz = try positiveDouble(value, name: argument)
                case "--pluto-rate":
                    options.plutoRateHz = try positiveDouble(value, name: argument)
                case "--seconds":
                    options.seconds = try durationSeconds(value, name: argument)
                case "--rate":
                    options.sampleRateHz = try positiveDouble(value, name: argument)
                    guard options.sampleRateHz <= Double(UInt32.max) else {
                        throw StressOptionsError(message: "--rate must not exceed \(UInt32.max) Hz.")
                    }
                case "--fft-size":
                    guard let parsed = Int(value), (64...maximumFFTSize).contains(parsed),
                           parsed.nonzeroBitCount == 1 else {
                        throw StressOptionsError(message: "--fft-size must be a power of two from 64 through \(maximumFFTSize).")
                    }
                    options.fftSize = parsed
                case "--sessions":
                    guard let parsed = Int(value), (1...maximumSessions).contains(parsed) else {
                        throw StressOptionsError(message: "--sessions must be between 1 and \(maximumSessions).")
                    }
                    options.sessions = parsed
                case "--slices":
                    guard let parsed = Int(value), (1...2).contains(parsed) else {
                        throw StressOptionsError(message: "--slices must be 1 or 2.")
                    }
                    options.slices = parsed
                case "--cycles":
                    guard let parsed = Int(value), parsed > 0 else {
                        throw StressOptionsError(message: "--cycles must be positive.")
                    }
                    options.cycles = parsed
                case "--record-dir":
                    guard !value.isEmpty else {
                        throw StressOptionsError(message: "--record-dir must not be empty.")
                    }
                    options.recordDirectoryURL = URL(fileURLWithPath: value, isDirectory: true).standardizedFileURL
                case "--timeout":
                    options.requestedTimeoutSeconds = try durationSeconds(value, name: argument)
                default:
                    break
                }
                index += 2
            default:
                throw StressOptionsError(message: "Unknown argument: \(argument). Use --help for usage.")
            }
        }
        if options.device != .both && options.device != .rtlsdr && (options.rtlSerial != nil || options.rtlGainDB != nil) {
            throw StressOptionsError(message: "--rtl-serial and --rtl-gain require --device rtlsdr or both.")
        }
        if options.device != .both && !supplied.isDisjoint(with: ["--pluto-frequency", "--pluto-rate"]) {
            throw StressOptionsError(message: "--pluto-frequency and --pluto-rate require --device both.")
        }
        if options.device == .pluto {
            if !supplied.contains("--frequency") { options.frequencyHz = options.plutoFrequencyHz }
            if !supplied.contains("--rate") { options.sampleRateHz = options.plutoRateHz }
        }
        if options.device != .simulator {
            let required = options.device == .both ? 2 : 1
            if supplied.contains("--sessions"), options.sessions != required {
                throw StressOptionsError(message: "--device \(options.device.rawValue) requires --sessions \(required).")
            }
            options.sessions = required
        }
        if options.slices == 2 {
            guard options.device != .simulator || options.sessions == 1 else {
                throw StressOptionsError(message: "--slices 2 requires --sessions 1 in simulator mode.")
            }
            for session in 0..<options.sessions {
                let radio = options.forSession(session)
                do {
                    _ = try radio.makeVFOSet()
                } catch {
                    throw StressOptionsError(message: "\(radio.device.rawValue): \(error.localizedDescription)")
                }
            }
        }
        if options.device == .rtlsdr || options.device == .both {
            guard options.sampleRateHz.rounded() == options.sampleRateHz else {
                throw StressOptionsError(message: "--rate must be an integer number of Hz for RTL-SDR.")
            }
            guard options.frequencyHz <= Double(UInt32.max) else {
                throw StressOptionsError(message: "--frequency must not exceed \(UInt32.max) Hz for RTL-SDR.")
            }
        }
        guard options.timeoutSeconds.isFinite else {
            throw StressOptionsError(message: "The requested duration and cycle count exceed the supported timeout range.")
        }
        return options
    }

    private static func positiveDouble(_ value: String, name: String) throws -> Double {
        guard let parsed = Double(value), parsed.isFinite, parsed > 0 else {
            throw StressOptionsError(message: "\(name) must be a finite positive number.")
        }
        return parsed
    }

    private static func durationSeconds(_ value: String, name: String) throws -> Double {
        let parsed = try positiveDouble(value, name: name)
        guard parsed <= maximumDurationSeconds else {
            throw StressOptionsError(message: "\(name) must not exceed \(Int(maximumDurationSeconds)) seconds.")
        }
        return parsed
    }
}
