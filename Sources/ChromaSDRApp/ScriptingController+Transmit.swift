import ChromaSDRCore
import ChromaSDRFeatures
import ChromaSDRScripting
import Foundation

extension DuplexController {
    package var scriptCenterHz: Double? { oscillator?.centerHz ?? FrequencyParser.parse(form.txMHz) }
    package var scriptRateHz: Double { oscillator != nil ? 0 : isPaired ? session.configuration.sampleRate : form.sampleRateHz }
}

enum ScriptTXStep {
    case wait(Double)
    case send(DuplexLabPlan)
    case oscillator(DeviceDescriptor, OscillatorStep)
}

extension DuplexController {
    func prepareScript(_ commands: [ScriptCommand]) throws -> [ScriptTXStep] {
        try commands.enumerated().map { index, command in
            guard command.op == .transmit || command.op == .wait else {
                throw SDRError.invalidConfiguration("Use transmit and wait in Transmitter. Switch to Receiver for tuning and capture.")
            }
            let payload = command.payload
            if let issue = payload.timingError(for: command.op) { throw SDRError.invalidConfiguration(issue) }
            if command.op == .wait, let seconds = payload.durationSeconds { return .wait(seconds) }
            if payload.mode == "continuous", index + 1 != commands.count {
                throw SDRError.invalidConfiguration("Put continuous transmission last or specify duration_seconds.")
            }
            if let oscillator, let device = selectedRadio {
                return .oscillator(device, try oscillator.prepare(payload, device: device, session: session, workspace: workspace))
            }
            let settings = try form.applying(payload, pairedRateHz: isPaired ? scriptRateHz : nil)
            var plan = try makePlan(overriding: settings)
            if payload.mode == "once", !plan.repeats {
                throw SDRError.invalidConfiguration("Use a file, image, packet or message for one-shot transmission.")
            }
            if plan.mode == .continuous, let duration = payload.durationSeconds {
                guard let samples = Int(exactly: (duration * plan.configuration.sampleRate).rounded()), samples > 0 else {
                    throw SDRError.invalidConfiguration("TX duration cannot be represented at this sample rate.")
                }
                plan.streamSampleLimit = samples
            }
            return .send(plan)
        }
    }
}

private extension DuplexLabForm {
    func applying(_ payload: ScriptPayload, pairedRateHz: Double?) throws -> DuplexLabForm {
        var settings = self
        if let requested = payload.source {
            let kinds: [String: TXSignalKind] = [
                "carrier": .tone, "two_tone": .twoTone, "cw": .cw, "rtty": .rtty, "binary": .binary,
                "am": .am, "nfm": .nfm, "wfm": .wfm, "dsb": .dsb, "usb": .usb, "lsb": .lsb,
                "iq": .iqFile, "ax25": .ax25, "robot36": .robot36, "pd120": .pd120, "silence": .silence
            ]
            guard let kind = kinds[requested.lowercased()] else {
                throw SDRError.invalidConfiguration("Unknown transmit source '\(requested)'.")
            }
            settings.kind = kind
        }
        if let hz = payload.centerFrequencyHz { settings.txMHz = "\(hz) Hz" }
        if let gain = payload.gainDB { settings.gainDB = String(gain) }
        if let peak = payload.peakDBFS { settings.peakDBFS = String(peak) }
        if let rate = payload.sampleRateHz {
            guard rate.isFinite, rate > 0, pairedRateHz == nil || rate == pairedRateHz else {
                throw SDRError.invalidConfiguration("Use a valid TX sample rate matching the paired receiver.")
            }
            settings.sampleRateHz = rate
        }
        if let tone = payload.toneHz {
            guard settings.usesAudio, payload.path == nil else {
                throw SDRError.invalidConfiguration("Use tone_hz with a modulated audio source and no file.")
            }
            settings.audioInput = .tone
            settings.audioHz = String(tone)
        }
        if let path = payload.path {
            guard path.hasPrefix("/") else { throw SDRError.invalidConfiguration("Use an absolute input file path.") }
            let url = URL(fileURLWithPath: path)
            if settings.kind == .iqFile { settings.iqURL = url }
            else if settings.kind.sstvMode != nil { settings.imageURL = url }
            else if settings.usesAudio { settings.audioInput = .file; settings.audioURL = url }
            else { throw SDRError.invalidConfiguration("Use path with an audio, image or I/Q source.") }
        }
        if let text = payload.text {
            switch settings.kind {
            case .rtty, .cw: settings.message = text
            case .binary: settings.binaryPayload = text
            case .ax25: settings.packetMessage = text
            default: throw SDRError.invalidConfiguration("Use text with CW, RTTY, binary or AX.25.")
            }
        }
        settings.loop = payload.mode != "once"
        if let seconds = payload.durationSeconds, seconds <= settings.maximumDurationMS / 1_000,
           settings.kind != .ax25, settings.kind.sstvMode == nil,
           !settings.usesAudio || settings.audioInput != .microphone {
            settings.mode = .burst
            settings.durationMS = String(seconds * 1_000)
        } else {
            settings.mode = .continuous
        }
        return settings
    }
}
