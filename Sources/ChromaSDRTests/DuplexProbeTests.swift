import ChromaSDRFixtures
import ChromaSDRCore
import ChromaSDRDuplexProbeKit
import ChromaSDRHardware
import Foundation

private func rejectProbeArguments(_ args: [String], containing message: String) throws {
    do {
        _ = try DuplexProbeOptions.parse(args)
        throw TestFailure("Accepted invalid probe arguments \(args)")
    } catch SDRError.invalidConfiguration(let reason) {
        try expect(reason.contains(message), "Unexpected failure for \(args): \(reason)")
    }
}

func duplexProbeTests() -> [TestCase] {
    let cable = ["--cable", "--external-attenuation", "30"]
    let preflight = ["--preflight"] + cable
    let rangeHz = 325_000_000.0...3_800_000_000.0
    return [
        TestCase(name: "duplex probe automatic LO stays inside either band edge without moving the target") {
            let args = ["--antenna", "--burst", "--waveform", "tone", "--monitor-rx", "--target-hz"]
            for target in [325_000_000.0, 325_000_000.1, 433_000_000, 3_800_000_000] {
                var options = try DuplexProbeOptions.parse(args + [String(target)])
                try options.resolveTarget(in: rangeHz)
                try expect(rangeHz.contains(options.loHz))
                try expectNear(options.loHz + options.basebandHz, target, tolerance: 0.000001)
                try expect(abs(options.basebandHz) > 100_000)
                try expectEqual(options.rxCenterHz(in: rangeHz), options.loHz)
            }
            for other in ["--frequency", "--tone-offset"] {
                try rejectProbeArguments(args + ["325000000", other, "1"], containing: "--target-hz")
            }
            try rejectProbeArguments(preflight + ["--target-hz", "325000000"], containing: "tone")
        },
        TestCase(name: "duplex probe only offsets the requested frequency when explicitly asked") {
            for action in ["--preflight", "--burst"] {
                let args = [action, "--antenna", "--waveform", "tone", "--frequency"]
                let direct = try DuplexProbeOptions.parse(args + ["325000000"])
                try direct.validateFrequencies(in: rangeHz)
                try expectEqual(direct.toneOffsetHz, 0)
                try expectEqual(direct.loHz, 325_000_000)
                try expectEqual(direct.targetHz, 325_000_000)
                try expectEqual(direct.rxCenterHz(in: rangeHz), direct.loHz)
                let fractional = try DuplexProbeOptions.parse(args + ["325000000.1"])
                try expectNear(fractional.basebandHz, 0.1, tolerance: 1e-7)
                let lower = try DuplexProbeOptions.parse(args + ["325100000", "--tone-offset", "-100000"])
                try lower.validateFrequencies(in: rangeHz)
                try expectEqual(lower.loHz + lower.basebandHz, direct.targetHz)
                let bench = try DuplexProbeOptions.parse(args + ["1500000000", "--tone-offset", "100000", "--monitor-rx"])
                try expectEqual(bench.rxCenterHz(in: rangeHz), 1_500_000_000)
                try expectEqual(bench.targetHz, 1_500_100_000)
                let below = try DuplexProbeOptions.parse(args + ["145000000", "--monitor-rx"])
                try below.validateFrequencies(in: 1...Double(UInt32.max))
                try expect(abs(below.rxCenterHz(in: rangeHz) - below.targetHz) < below.sampleRateHz / 2)
            }
        },
        TestCase(name: "duplex probe enforces the RF range and both tone bandwidth limits") {
            let args = preflight + ["--waveform", "tone"]
            for offset in ["50000", "-50000"] {
                try rejectProbeArguments(args + ["--bandwidth", "100000", "--tone-offset", offset],
                                         containing: "TX bandwidth")
            }
            for (lo, offset) in [("325000000", "-1"), ("3800000000", "1"), ("324999999", "1")] {
                let options = try DuplexProbeOptions.parse(args + ["--frequency", lo, "--tone-offset", offset])
                do {
                    try options.validateFrequencies(in: rangeHz)
                    throw TestFailure("Accepted out-of-range LO or tone")
                } catch SDRError.invalidConfiguration { }
            }
        },
        TestCase(name: "duplex probe reports the tone implied by LO and sample rate readback") {
            let args = preflight + ["--frequency", "433820000", "--tone-offset", "100000"]
            let tone = try DuplexProbeOptions.parse(args + ["--waveform", "tone"])
            try expectEqual(tone.targetHz, 433_920_000)
            try expectEqual(tone.readbackToneHz(loHz: 433_819_998, sampleRateHz: 2_097_152), 433_919_998)
            try expectEqual(tone.readbackToneHz(loHz: 433_819_998, sampleRateHz: 2_097_153),
                            433_919_998 + 100_000.0 / 2_097_152)
            let silence = try DuplexProbeOptions.parse(args)
            try expectEqual(silence.basebandHz, 0)
            try expectEqual(silence.readbackToneHz(loHz: 433_819_998, sampleRateHz: 2_097_152), nil)
        },
        TestCase(name: "duplex probe keeps the target away from RX DC and ignores a stronger adjacent carrier") {
            for hz in ["325000000", "3800000000"] {
                let options = try DuplexProbeOptions.parse(preflight + ["--waveform", "tone", "--frequency", hz, "--monitor-rx"])
                let centerHz = options.rxCenterHz(in: rangeHz)
                try expect(rangeHz.contains(centerHz) && centerHz != options.targetHz)
                let size = DuplexProbeOptions.monitorFFTSize
                var samples = [Float]()
                for index in 0..<size {
                    let phase = 2 * Double.pi * Double(index) / options.sampleRateHz
                    let wanted = phase * (options.targetHz - centerHz)
                    let other = wanted + phase * 100_000
                    samples.append(Float(0.1 * cos(wanted) + 0.5 * cos(other)))
                    samples.append(Float(0.1 * sin(wanted) + 0.5 * sin(other)))
                }
                let buffer = IQBuffer(samples: samples, sampleRate: options.sampleRateHz, centerFrequency: centerHz)
                let slice = SpectrumAnalyzer(fftSize: size).process(buffer)
                guard let reading = options.monitorReading(in: slice) else { throw TestFailure("No RX target") }
                try expectNear(reading.frequencyHz, options.targetHz, tolerance: 1)
                try expectNear(Double(reading.levelDBFS), -20, tolerance: 0.1)
                try expect(slice.peakDBFS > reading.levelDBFS + 10)
            }
        },
        TestCase(name: "duplex probe checks the physical path and pad for both actions") {
            for action in [["--preflight"], ["--burst", "--waveform", "silence"]] {
                for pad in ["30", "60"] {
                    let options = try DuplexProbeOptions.parse(action + ["--cable", "--external-attenuation", pad])
                    try expectEqual(options.setup, .cable)
                    try expectEqual(options.policy, .cable)
                    try expectEqual(options.action, action.first == "--preflight" ? .preflight : .burst)
                    try expectEqual(options.waveform, "silence")
                    try expectEqual(options.externalAttenuationDB, Double(pad))
                }
                try rejectProbeArguments(action, containing: "--cable or --antenna")
                try rejectProbeArguments(action + cable + ["--antenna"], containing: "--cable or")
                try rejectProbeArguments(action + ["--cable"], containing: "30 and 60")
                for setup in ["--cable", "--antenna"] {
                    try rejectProbeArguments(action + [setup, "--external-attenuation"], containing: "Missing value")
                    try rejectProbeArguments(action + [setup, "--external-attenuation", "60.1"], containing: "60 dB")
                }
                try rejectProbeArguments(action + ["--cable", "--external-attenuation", "29.99"], containing: "30 and 60")
                try rejectProbeArguments(action + ["--antenna", "--external-attenuation", "-1"], containing: "0 and 60")
            }
        },
        TestCase(name: "duplex probe supports a direct antenna burst and separate optional preflight") {
            for waveform in ["silence", "tone"] {
                let args = ["--antenna", "--waveform", waveform, "--attenuation", "-89.75", "--duration", "0.1"]
                let burst = try DuplexProbeOptions.parse(["--burst"] + args)
                let check = try DuplexProbeOptions.parse(["--preflight", "--monitor-rx"] + args)
                try expectEqual(burst.action, .burst)
                try expectEqual(check.action, .preflight)
                try expect(check.monitorRX && !burst.monitorRX)
                for options in [check, burst] {
                    try expectEqual(options.setup, .antenna)
                    try expectEqual(options.policy, .antenna)
                    try expectEqual(options.externalAttenuationDB, 0)
                    try expectEqual(options.attenuationDB, -89.75)
                    try expectEqual(options.durationSeconds, 0.1)
                    try expectEqual(options.waveform, waveform)
                }
            }
        },
        TestCase(name: "duplex probe rejects ambiguous actions and invalid waveform bounds") {
            try rejectProbeArguments(cable, containing: "--preflight or --burst")
            try rejectProbeArguments(cable + ["--burst"], containing: "explicit --waveform")
            try rejectProbeArguments(preflight + ["--burst", "--waveform", "silence"],
                                     containing: "--preflight or --burst")
            try rejectProbeArguments(preflight + ["--preflight"], containing: "Duplicate option")
            try rejectProbeArguments(preflight + ["--waveform", "silence", "--waveform", "tone"], containing: "Duplicate option")
            try rejectProbeArguments(preflight + ["--waveform", "noise"], containing: "Waveform must be")
            try rejectProbeArguments(preflight + ["--duration", "nan"], containing: "Invalid duration")
            try rejectProbeArguments(preflight + ["--serial", "--monitor-rx"], containing: "Missing value")
            try rejectProbeArguments(preflight + ["--waveform", "tone", "--tone-offset", "-1048576"],
                                     containing: "Tone offset must be inside")
            _ = try DuplexProbeOptions.parse(preflight + ["--duration", "0.5"])
            try rejectProbeArguments(preflight + ["--duration", "0.500001"], containing: "complex samples")
            try rejectProbeArguments(preflight + ["--rate", "30720000", "--duration", "0.25"], containing: "complex samples")
        },
        TestCase(name: "duplex probe selects exactly one matching Pluto") {
            func pluto(_ serial: String, _ uri: String) -> DeviceDescriptor {
                DeviceDescriptor(id: "pluto:\(uri)", name: "Fake Pluto", transport: .pluto, serialNumber: serial,
                                 frequencyRange: 325_000_000...3_800_000_000, sampleRates: [2_097_152])
            }
            let a = pluto("a", "usb:1.1.1")
            let b = pluto("b", "usb:1.2.1")
            let devices = [DeviceDescriptor.simulator, a, b]
            let generic = try DuplexProbeOptions.parse(preflight)
            try expectEqual(try generic.selectPluto(from: [.simulator, a]), a)
            do {
                _ = try generic.selectPluto(from: devices)
                throw TestFailure("Selected an ambiguous Pluto")
            } catch SDRError.invalidConfiguration { }
            let byID = try DuplexProbeOptions.parse(preflight + ["--serial", "b"])
            try expectEqual(try byID.selectPluto(from: devices), b)
            let byURI = try DuplexProbeOptions.parse(preflight + ["--uri", "usb:1.1.1"])
            try expectEqual(try byURI.selectPluto(from: devices), a)
            for selectors in [["--serial", "c"], ["--serial", "b", "--uri", "usb:1.1.1"]] {
                let options = try DuplexProbeOptions.parse(preflight + selectors)
                do {
                    _ = try options.selectPluto(from: devices)
                    throw TestFailure("Selected an unrelated Pluto")
                } catch SDRError.deviceNotFound { }
            }
        }
    ]
}
