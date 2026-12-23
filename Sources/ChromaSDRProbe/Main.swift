import ChromaSDRFixtures
import ChromaSDRCore
import ChromaSDRHardware
import Foundation

@main
struct ChromaSDRProbe {
    static func main() async {
        do {
            let options = try parseArguments(Array(CommandLine.arguments.dropFirst()))
            if let arguments = options.soapy {
                let source = try SoapySource(arguments: arguments, channel: options.channel, transmitChannel: options.txChannel)
                let radio = try await source.inspect()
                print("rx_rates_hz=\(radio.sampleRates) inputs=\(radio.receiveInputs.map(\.name))")
                if let tx = radio.transmit { print("tx=\(tx)") }
                if options.txCheck {
                    try await checkTX(radio, options: options)
                    return
                }
                guard radio.supportsReceive else { return }
                print(try await capture(radio, options: options))
                return
            }
            let generated = options.device == "simulator" && !options.list && !options.parallel
            let devices = generated ? [DeviceDescriptor.simulator] : try await HardwareManager().discover()

            if options.list {
                for device in devices {
                    print("\(device.transport.rawValue)\t\(device.id)\t\(device.name)")
                }
                return
            }

            if options.parallel {
                let targets = devices.filter { $0.transport != .simulator }
                guard targets.count >= 2 else {
                    throw SDRError.invalidConfiguration("--parallel requires at least two physical receivers.")
                }
                let captures = targets.sorted { $0.id < $1.id }.map { target in
                    (target.transport.rawValue, Task { try await capture(target, options: options) })
                }
                var failed = false
                for (name, task) in captures {
                    switch await task.result {
                    case let .success(output):
                        print("[\(name)]\n\(output)")
                    case let .failure(error):
                        failed = true
                        fputs("[\(name)] \(error.localizedDescription)\n", stderr)
                    }
                }
                if failed { exit(1) }
                return
            }

            let descriptor: DeviceDescriptor
            if let remote = options.remote {
                let address = remote.hasPrefix("rtltcp://") ? remote : "rtltcp://\(remote)"
                let endpoint = try RTLTCPEndpoint(id: address)
                descriptor = try DeviceDescriptor.rtlTCP(host: endpoint.host, port: endpoint.port)
            } else {
                guard let local = devices.first(where: { $0.transport.rawValue.lowercased() == options.device }) else {
                    throw SDRError.deviceNotFound
                }
                descriptor = local
            }
            print(try await capture(descriptor, options: options))
        } catch {
            fputs("ChromaSDRProbe: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func checkTX(_ radio: DeviceDescriptor, options: Options) async throws {
        guard let tx = radio.transmit, let frequency = options.frequencyHz, let first = tx.sampleRates.first else {
            throw SDRError.invalidConfiguration("TX preflight requires a TX channel and --frequency in Hz.")
        }
        let rate = options.sampleRateHz ?? (tx.sampleRates.contains(2_097_152) ? 2_097_152 : first)
        let config = TransmitConfiguration(device: radio, loHz: frequency, sampleRate: rate,
            bandwidthHz: min(rate, 1_000_000), attenuationDB: options.txGain ?? tx.gainRangeDB?.lowerBound ?? 0,
            externalAttenuationDB: 0, waveform: TXWaveform(sampleRate: rate, peakDBFS: -20),
            antenna: options.input)
        let device = try await HardwareManager.openTransmitter(radio, policy: .antenna)
        do {
            print("tx_readback=\(try await device.configureTransmit(config))")
        } catch {
            let report = await device.stopTransmit()
            await device.disconnect()
            print(report.summary)
            throw error
        }
        let report = await device.stopTransmit()
        await device.disconnect()
        guard report.txOffVerified else { throw SDRError.io(report.summary) }
        print(report.summary)
    }

    private static func capture(_ descriptor: DeviceDescriptor, options: Options) async throws -> String {
        let hardware = FixtureDeviceRepository(discoverPhysicalDevices: false)
        let preferred = defaultFrequency(for: descriptor)
        let frequency = options.frequencyHz ?? min(max(preferred, descriptor.frequencyRange.lowerBound), descriptor.frequencyRange.upperBound)
        let sampleRate = options.sampleRateHz
            ?? descriptor.sampleRates.first(where: { $0 == 2_048_000 })
            ?? descriptor.sampleRates.first
            ?? 2_048_000
        var configuration = ReceiverConfiguration(
            centerFrequency: frequency,
            sampleRate: sampleRate,
            fftSize: 2_048
        )
        configuration.gainDB = descriptor.gainRange.map { ($0.lowerBound + $0.upperBound) / 2 }
        configuration.rfInputID = options.input

        let device = try await hardware.open(descriptor)
        try await device.start(configuration: configuration)
        var readback = await device.readback()
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(options.seconds)) } catch { return }
            await device.stop()
        }

        let analyzer = SpectrumAnalyzer(fftSize: configuration.fftSize)
        var latest: SpectrumSlice?
        var frames = 0
        var samples = 0
        var continuity = IQContinuity(expectedFirstIndex: 0)
        var initialReadback: String?
        var retuneError: (any Error)?
        for await buffer in device.samples() {
            continuity.observe(buffer)
            if let frequency = options.retuneHz, initialReadback == nil {
                initialReadback = readback?.summary ?? "Readback unavailable"
                configuration.centerFrequency = frequency
                do {
                    try await device.update(configuration: configuration)
                    readback = await device.readback()
                } catch {
                    retuneError = error
                    break
                }
                continue
            }
            guard buffer.centerFrequency == configuration.centerFrequency else { continue }
            latest = analyzer.process(buffer)
            frames += 1
            samples += buffer.count
            if frames >= options.frames { break }
        }
        let failure = await device.lastError
        watchdog.cancel()
        await watchdog.value
        await device.stop()

        if let retuneError { throw retuneError }
        if let failure { throw failure }
        guard let latest else { throw SDRError.io("The device did not provide I/Q samples.") }
        let warning = readback?.tuningWarning(requestedLOHz: configuration.hardwareFrequencyHz, transport: descriptor.transport)
            ?? descriptor.input.warning(at: configuration.hardwareFrequencyHz)
        return [
            "device=\(descriptor.name)",
            initialReadback.map { "initial_readback=\($0)" },
            "center_hz=\(configuration.centerFrequency)",
            "sample_rate_hz=\(configuration.sampleRate)",
            readback?.summary ?? "Readback unavailable",
            warning.map { "RX warning: \($0)" },
            "frames=\(frames) samples=\(samples)",
            "queue_dropped_samples=\(continuity.droppedSamples) gaps=\(continuity.discontinuities)",
            String(format: "peak_dbfs=%.2f noise_floor_dbfs=%.2f rbw_hz=%.2f",
                   latest.peakDBFS, latest.noiseFloorDBFS, latest.resolutionBandwidthHz),
            String(format: "peak_frequency_hz=%.0f", latest.frequency(atBin: latest.peakIndex)),
        ].compactMap { $0 }.joined(separator: "\n")
    }

    private static func defaultFrequency(for descriptor: DeviceDescriptor) -> Double {
        switch descriptor.transport {
        case .simulator: 100_000_000
        case .rtlSDR: 100_000_000
        case .pluto: 2_400_000_000
        case .remote, .soapy: 100_000_000
        }
    }

    private struct Options: Sendable {
        var list = false
        var parallel = false
        var device = "simulator"
        var remote: String?
        var soapy: String?
        var channel = 0
        var txChannel = 0
        var txGain: Double?
        var txCheck = false
        var input: String?
        var frequencyHz: Double?
        var retuneHz: Double?
        var sampleRateHz: Double?
        var seconds = 2.0
        var frames = 8
    }

    private static func parseArguments(_ arguments: [String]) throws -> Options {
        var options = Options()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--list":
                options.list = true
                index += 1
            case "--parallel":
                options.parallel = true
                index += 1
            case "--tx-check":
                options.txCheck = true
                index += 1
            case "--device", "--remote", "--soapy", "--channel", "--tx-channel", "--tx-gain", "--input", "--frequency", "--retune", "--rate", "--seconds", "--frames":
                guard index + 1 < arguments.count else {
                    throw SDRError.invalidConfiguration("Missing value for \(argument).")
                }
                let value = arguments[index + 1]
                switch argument {
                case "--device":
                    options.device = value.lowercased()
                case "--remote":
                    options.remote = value
                case "--soapy":
                    options.soapy = value
                case "--input":
                    options.input = value
                case "--tx-gain":
                    guard let parsed = Double(value), parsed.isFinite else {
                        throw SDRError.invalidConfiguration("Invalid TX gain: \(value)")
                    }
                    options.txGain = parsed
                case "--channel", "--tx-channel":
                    guard let parsed = Int(value), parsed >= 0 else {
                        throw SDRError.invalidConfiguration("Invalid channel: \(value)")
                    }
                    if argument == "--tx-channel" { options.txChannel = parsed }
                    else { options.channel = parsed }
                case "--frequency", "--retune":
                    guard let parsed = Double(value), parsed.isFinite, parsed >= 0 else {
                        throw SDRError.invalidConfiguration("Invalid frequency: \(value)")
                    }
                    if argument == "--retune" { options.retuneHz = parsed }
                    else { options.frequencyHz = parsed }
                case "--rate":
                    guard let parsed = Double(value), parsed.isFinite, parsed > 0 else {
                        throw SDRError.invalidConfiguration("Invalid sample rate: \(value)")
                    }
                    options.sampleRateHz = parsed
                case "--seconds":
                    guard let parsed = Double(value), parsed.isFinite, parsed > 0, parsed < Double(Int64.max) else {
                        throw SDRError.invalidConfiguration("Invalid duration: \(value)")
                    }
                    options.seconds = parsed
                case "--frames":
                    guard let parsed = Int(value), parsed > 0 else {
                        throw SDRError.invalidConfiguration("Invalid frame count: \(value)")
                    }
                    options.frames = parsed
                default:
                    break
                }
                index += 2
            case "--help", "-h":
                print("Usage: ChromaSDRProbe [--list | --parallel | --device simulator|rtlsdr|pluto | --remote host:port | --soapy driver=name[,key=value] [--channel N] [--tx-channel N] [--tx-check --frequency Hz [--tx-gain dB]]] [--input antennaID] [--frequency Hz] [--retune Hz] [--rate Hz] [--seconds N] [--frames N]")
                exit(0)
            default:
                throw SDRError.invalidConfiguration("Unknown argument: \(argument)")
            }
        }
        guard options.seconds > 0, options.frames > 0 else {
            throw SDRError.invalidConfiguration("Seconds and frames must be positive.")
        }
        guard arguments.filter({ ["--list", "--parallel", "--device", "--remote", "--soapy"].contains($0) }).count <= 1 else {
            throw SDRError.invalidConfiguration("Choose one of --list, --parallel, --device, --remote or --soapy.")
        }
        guard options.soapy != nil || !arguments.contains(where: { ["--channel", "--tx-channel", "--tx-gain", "--tx-check"].contains($0) }) else {
            throw SDRError.invalidConfiguration("Channel and TX options require --soapy.")
        }
        guard options.txGain == nil || options.txCheck else {
            throw SDRError.invalidConfiguration("--tx-gain requires --tx-check.")
        }
        guard options.input == nil || options.soapy != nil || (options.device == "rtlsdr" && !options.parallel) else {
            throw SDRError.invalidConfiguration("--input requires --soapy or --device rtlsdr.")
        }
        return options
    }
}
