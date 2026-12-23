import ChromaSDRCore
import ChromaSDRDuplexProbeKit
import ChromaSDRHardware
import Foundation

@main
struct ChromaSDRDuplexProbe {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            if arguments.contains("--help") || arguments.contains("-h") {
                print("""
                    Usage: ChromaSDRDuplexProbe (--preflight | --burst --waveform tone|silence)
                        (--cable --external-attenuation 30...60 | --antenna [--external-attenuation 0...60])
                        [--monitor-rx] [--uri usb:] [--serial SERIAL]
                        [--target-hz Hz | --frequency Hz [--tone-offset Hz]]
                        [--rate Hz] [--bandwidth Hz] [--attenuation dB] [--duration s] [--peak dBFS]
                    --preflight checks settings and readback without sending. Its default waveform is silence.
                    --burst sends one finite waveform immediately. The antenna path defaults to 0 dB external attenuation.
                    --frequency sets the TX LO in Hz. For a tone, RF = --frequency + --tone-offset (default 0 Hz).
                    --target-hz sets the RF tone directly and chooses an offset LO after hardware discovery.
                    --monitor-rx checks the tone bin (TX LO for silence) and shifts the RX LO to avoid DC or a band edge.
                    """)
                return
            }
            var options = try DuplexProbeOptions.parse(arguments)
            let policy = options.policy
            print("action=\(options.action.rawValue) setup=\(options.setup.rawValue) external_attenuation_db=\(options.externalAttenuationDB)")
            let hardware = HardwareManager()
            let devices = try await hardware.discover()
            let descriptor = try options.selectPluto(from: devices)
            try options.resolveTarget(in: descriptor.output?.frequencyRangeHz ?? descriptor.frequencyRange)
            try options.validateFrequencies(in: descriptor.tuningLimitsHz)
            if let warning = descriptor.output?.warning(at: options.loHz) ?? descriptor.output?.warning(at: options.targetHz) {
                print("TX warning: \(warning)")
            }
            let rxCenter = options.rxCenterHz(in: descriptor.frequencyRange)
            if let warning = descriptor.input.warning(at: rxCenter) { print("RX warning: \(warning)") }

            let waveform = TXWaveform(
                sampleRate: options.sampleRateHz,
                peakDBFS: options.peakDBFS,
                durationSeconds: options.durationSeconds
            )
            let tx = TransmitConfiguration(
                device: descriptor,
                loHz: options.loHz,
                sampleRate: options.sampleRateHz,
                bandwidthHz: options.bandwidthHz,
                attenuationDB: options.attenuationDB,
                externalAttenuationDB: options.externalAttenuationDB,
                waveform: waveform
            )
            try policy.validate(tx)
            let burst: TXIQBurst
            if options.waveform == "silence" {
                burst = try TXIQBurst(
                    waveform: waveform,
                    samples: [Int16](repeating: 0, count: Int((waveform.durationSeconds * waveform.sampleRate).rounded()) * 2),
                    policy: policy
                )
            } else {
                burst = try makeToneBurst(waveform: waveform, offsetHz: options.basebandHz, policy: policy)
                print("tx_target_hz=\(options.targetHz) baseband_hz=\(options.basebandHz)")
            }
            let boundTX = burst.configuration(tx)
            print("waveform=\(options.waveform) complex_samples=\(burst.sampleCount)")
            let device = try await DuplexRadio.open(descriptor, policy: policy)
            let rxMonitor = RXLevelMonitor(options: options)
            var monitorTask: Task<Void, Never>?
            var baselineRX: RXLevelMonitor.Snapshot?
            var probeError: Error?
            do {
                var rx = ReceiverConfiguration(
                    centerFrequency: rxCenter,
                    sampleRate: options.sampleRateHz,
                    fftSize: DuplexProbeOptions.monitorFFTSize
                )
                rx.gainDB = descriptor.gainRange.map { ($0.lowerBound + $0.upperBound) / 2 }
                try await device.start(configuration: rx)

                if options.monitorRX {
                    print("rx_center_hz=\(rx.centerFrequency) rx_monitor_hz=\(options.targetHz)")
                    let stream = device.samples()
                    monitorTask = Task {
                        for await buffer in stream {
                            await rxMonitor.process(buffer)
                        }
                    }
                    try await Task.sleep(for: .milliseconds(250))
                    baselineRX = await rxMonitor.snapshot
                }

                let readback = try await device.configureTransmit(boundTX)
                try options.verifyIdentity(readback, for: descriptor)
                print("model=\(readback.model) firmware=\(readback.firmware) serial=\(readback.serialNumber)")
                print("lo_hz=\(readback.loHz) rate_hz=\(readback.sampleRateHz) bandwidth_hz=\(readback.bandwidthHz)")
                if let toneHz = options.readbackToneHz(loHz: readback.loHz, sampleRateHz: readback.sampleRateHz) {
                    print("tx_readback_tone_hz=\(toneHz) tx_readback_error_hz=\(toneHz - options.targetHz)")
                }
                print("attenuation_db=\(readback.attenuationDB) port=\(readback.rfPort) ensm=\(readback.ensmMode) sample_size=\(readback.sampleSize)")

                if options.action == .burst {
                    await rxMonitor.reset()
                    try Task.checkCancellation()
                    print("tx_start_epoch=\(Date().timeIntervalSince1970)")
                    let burstReport = try await device.transmit(burst, configuration: boundTX)
                    guard burstReport.txOffVerified else { throw SDRError.io(burstReport.summary) }
                    await monitorTask?.value
                }
            } catch {
                probeError = error
            }

            let report = try await finishDuplexProbe(device, monitor: monitorTask)
            print(report.summary)
            if let probeError { throw probeError }
            let expected: DuplexKillReason = options.action == .preflight ? .stopped : .burstComplete
            guard report.reason == expected.rawValue else {
                throw SDRError.io("Unexpected TX stop reason: \(report.reason)")
            }
            if options.action == .preflight {
                print("preflight=true tx_burst=false")
            } else if let baselineRX {
                let duringRX = await rxMonitor.snapshot
                print("rx_baseline_peak_dbfs=\(baselineRX.peakDBFS) rx_baseline_peak_hz=\(baselineRX.peakFrequencyHz)")
                print("rx_during_peak_dbfs=\(duringRX.peakDBFS) rx_during_peak_hz=\(duringRX.peakFrequencyHz)")
                print("rx_during_above_baseline_db=\(duringRX.peakDBFS - baselineRX.peakDBFS)")
            }
        } catch {
            fputs("ChromaSDRDuplexProbe: \(error) — \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private actor RXLevelMonitor {
        struct Snapshot: Sendable {
            let peakDBFS: Float
            let peakFrequencyHz: Double
        }

        private let options: DuplexProbeOptions
        private let analyzer = SpectrumAnalyzer(fftSize: DuplexProbeOptions.monitorFFTSize)
        private var peakDBFS: Float = -.infinity
        private var peakFrequencyHz: Double = 0

        init(options: DuplexProbeOptions) {
            self.options = options
        }

        var snapshot: Snapshot {
            Snapshot(peakDBFS: peakDBFS, peakFrequencyHz: peakFrequencyHz)
        }

        func process(_ buffer: IQBuffer) {
            guard let reading = options.monitorReading(in: analyzer.process(buffer)),
                  reading.levelDBFS > peakDBFS else { return }
            peakDBFS = reading.levelDBFS
            peakFrequencyHz = reading.frequencyHz
        }

        func reset() {
            peakDBFS = -.infinity
            peakFrequencyHz = 0
        }
    }

    private static func makeToneBurst(
        waveform: TXWaveform,
        offsetHz: Double,
        policy: DuplexPolicy
    ) throws -> TXIQBurst {
        let count = (waveform.durationSeconds * waveform.sampleRate).rounded()
        guard count > 0, count <= Double(Int.max) else {
            throw SDRError.invalidConfiguration("Invalid burst sample count.")
        }
        var modulator = TXModulator(sampleRateHz: waveform.sampleRate, offsetHz: offsetHz, peakDBFS: waveform.peakDBFS)
        let samples = modulator.carrier(count: Int(count))
        return try TXIQBurst(waveform: waveform, samples: samples, policy: policy)
    }
}
