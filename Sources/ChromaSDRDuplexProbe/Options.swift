import ChromaSDRCore

package struct DuplexProbeOptions: Sendable {
    package private(set) var uri = "usb:"
    package private(set) var serial: String?
    package private(set) var frequencyHz = 2_400_000_000.0
    private var autoOffset = false
    package private(set) var sampleRateHz = 2_097_152.0
    package private(set) var bandwidthHz = 2_097_152.0
    package private(set) var attenuationDB = -40.0
    package private(set) var externalAttenuationDB = 0.0
    package private(set) var durationSeconds = 0.1
    package private(set) var toneOffsetHz = 0.0
    package private(set) var peakDBFS = -20.0
    package private(set) var waveform = "silence"
    package private(set) var monitorRX = false
    package enum Action: String { case preflight, burst }
    package enum Setup: String { case cable, antenna }
    package private(set) var action = Action.preflight
    package private(set) var setup = Setup.cable

    package var policy: DuplexPolicy { setup == .antenna ? .antenna : .cable }

    // The Pluto LO takes whole Hz. Keep any fractional Hz in the generated tone.
    package var loHz: Double { frequencyHz.rounded() }
    package var targetHz: Double { waveform == "tone" ? frequencyHz + toneOffsetHz : loHz }
    package var basebandHz: Double { targetHz - loHz }

    /// Move the LO, not the requested carrier. Prefer an exact monitor bin and
    /// select the sign against the active TX port's range after discovery.
    package mutating func resolveTarget(in range: ClosedRange<Double>) throws {
        guard autoOffset else { return }
        let target = targetHz
        let separation = (min(sampleRateHz, bandwidthHz) / 16).rounded()
        let candidates = [(target - separation).rounded(), (target + separation).rounded()]
        guard let lo = candidates.first(where: { range.contains($0) }),
              abs(lo - target) < min(sampleRateHz, bandwidthHz) / 2 else {
            throw SDRError.invalidConfiguration("No offset LO fits the reported TX span. Specify --frequency and --tone-offset.")
        }
        frequencyHz = lo
        toneOffsetHz = target - lo
    }

    package func readbackToneHz(loHz: Double, sampleRateHz: Double) -> Double? {
        guard waveform == "tone" else { return nil }
        return loHz + basebandHz * (sampleRateHz / self.sampleRateHz)
    }

    package func validateFrequencies(in range: ClosedRange<Double>) throws {
        guard range.contains(frequencyHz), range.contains(loHz), range.contains(targetHz) else {
            throw SDRError.invalidConfiguration("The driver must be able to represent the LO and resulting tone.")
        }
    }

    package static let monitorFFTSize = 2_048

    package func rxCenterHz(in range: ClosedRange<Double>) -> Double {
        let binHz = sampleRateHz / Double(Self.monitorFFTSize)
        guard monitorRX, abs(basebandHz) < 2 * binHz || abs(basebandHz) > sampleRateHz / 2 - 2 * binHz else {
            return loHz
        }
        // Keep the target away from the RX DC notch and Nyquist edge, including at the tuning limits.
        let gapHz = sampleRateHz / 16
        let upper = (targetHz + gapHz).rounded()
        let lower = (targetHz - gapHz).rounded()
        if range.contains(upper) { return upper }
        if range.contains(lower) { return lower }
        return lower >= 1 ? lower : upper
    }

    package func monitorReading(in slice: SpectrumSlice) -> (levelDBFS: Float, frequencyHz: Double)? {
        guard let bin = slice.nearestBin(to: targetHz) else { return nil }
        return (slice.binsDBFS[bin], slice.hannPeakFrequencyHz(atBin: bin))
    }

    package static func parse(_ arguments: [String]) throws -> DuplexProbeOptions {
        var options = DuplexProbeOptions()
        var seen = Set<String>()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            guard seen.insert(argument).inserted else {
                throw SDRError.invalidConfiguration("Duplicate option: \(argument)")
            }
            switch argument {
            case "--preflight", "--burst":
                options.action = argument == "--burst" ? .burst : .preflight
                index += 1
            case "--cable", "--antenna":
                options.setup = argument == "--antenna" ? .antenna : .cable
                index += 1
            case "--monitor-rx":
                options.monitorRX = true
                index += 1
            case "--uri", "--serial", "--frequency", "--target-hz", "--rate", "--bandwidth", "--attenuation",
                 "--external-attenuation", "--duration", "--tone-offset", "--peak", "--waveform":
                guard index + 1 < arguments.count, !arguments[index + 1].isEmpty,
                      !arguments[index + 1].hasPrefix("--") else {
                    throw SDRError.invalidConfiguration("Missing value for \(argument).")
                }
                let value = arguments[index + 1]
                switch argument {
                case "--uri": options.uri = value
                case "--serial": options.serial = value
                case "--frequency": options.frequencyHz = try number(value, name: "frequency")
                case "--target-hz":
                    options.frequencyHz = try number(value, name: "target")
                    options.autoOffset = true
                case "--rate": options.sampleRateHz = try number(value, name: "rate")
                case "--bandwidth": options.bandwidthHz = try number(value, name: "bandwidth")
                case "--attenuation": options.attenuationDB = try number(value, name: "attenuation")
                case "--external-attenuation": options.externalAttenuationDB = try number(value, name: "external attenuation")
                case "--duration": options.durationSeconds = try number(value, name: "duration")
                case "--tone-offset": options.toneOffsetHz = try number(value, name: "tone offset")
                case "--peak": options.peakDBFS = try number(value, name: "peak")
                case "--waveform":
                    guard ["tone", "silence"].contains(value.lowercased()) else {
                        throw SDRError.invalidConfiguration("Waveform must be tone or silence.")
                    }
                    options.waveform = value.lowercased()
                default: break
                }
                index += 2
            default:
                throw SDRError.invalidConfiguration("Unknown argument: \(argument)")
            }
        }
        guard seen.contains("--preflight") != seen.contains("--burst") else {
            throw SDRError.invalidConfiguration("Choose exactly one of --preflight or --burst.")
        }
        guard options.action != .burst || seen.contains("--waveform") else {
            throw SDRError.invalidConfiguration("--burst requires an explicit --waveform tone or silence.")
        }
        if options.autoOffset && (options.waveform != "tone" || seen.contains("--frequency") || seen.contains("--tone-offset")) {
            throw SDRError.invalidConfiguration("--target-hz requires a tone and replaces --frequency and --tone-offset.")
        }
        guard seen.contains("--cable") != seen.contains("--antenna") else {
            throw SDRError.invalidConfiguration("Choose exactly one of --cable or --antenna.")
        }
        let minimum = options.policy.minimumExternalAttenuationDB
        guard (minimum...60).contains(options.externalAttenuationDB) else {
            throw SDRError.invalidConfiguration("--\(options.setup.rawValue) needs --external-attenuation between \(Int(minimum)) and 60 dB.")
        }
        let samples = (options.durationSeconds * options.sampleRateHz).rounded()
        guard (1...1_048_576).contains(samples) else {
            throw SDRError.invalidConfiguration("Choose a duration and sample rate yielding 1 to 1,048,576 complex samples.")
        }
        if options.waveform == "tone", abs(options.basebandHz) >= min(options.sampleRateHz, options.bandwidthHz) / 2 {
            throw SDRError.invalidConfiguration("Tone offset must be inside both the sample bandwidth and the TX bandwidth.")
        }
        return options
    }

    private static func number(_ text: String, name: String) throws -> Double {
        guard let value = Double(text), value.isFinite else {
            throw SDRError.invalidConfiguration("Invalid \(name): \(text)")
        }
        return value
    }
}
