import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

func ax25TXTests() -> [TestCase] {
    [
        TestCase(name: "TX signal AX.25 I/Q recovers a direct UI frame through the FM receiver and repeats after silence") {
            let rate = 192_000.0
            let device = DeviceDescriptor(id: "test", name: "test", transport: .pluto,
                                          frequencyRange: 325_000_000...3_800_000_000, sampleRates: [rate])
            let config = TransmitConfiguration(device: device, loHz: 1_500_000_000, sampleRate: rate,
                                               bandwidthHz: rate, waveform: TXWaveform(sampleRate: rate, peakDBFS: -20))
            var settings = TXSignalSettings()
            settings.kind = .ax25
            settings.packetSource = "n0call-7"
            settings.packetDestination = "TEST-15"
            settings.packetMessage = "ChromaSDR ~~~? Testing 123"
            settings.offsetHz = 12_500
            settings.loop = false
            let encoder = try AX25Encoder(source: settings.packetSource, destination: settings.packetDestination,
                                          text: settings.packetMessage, sampleRateHz: rate,
                                          deviationHz: settings.deviationHz, loop: false)
            let n = encoder.frameSamples
            let once = try TXSignalSource(settings: settings, configuration: config)
            let single = try once.read(n + 17)
            try expect(single.suffix(34).allSatisfy { $0 == 0 })
            try expectEqual(try once.read(1), [])

            settings.loop = true
            let loop = try TXSignalSource(settings: settings, configuration: config)
            let demodulator = Demodulator()
            let receiver = AX25Receiver()
            var packets = [AX25Packet]()
            let second = n + Int(rate)
            let length = second + n
            for first in stride(from: 0, to: length, by: 4_093) {
                let count = min(length - first, 4_093)
                let codes = try loop.read(count)
                let quietStart = max(first, n), quietEnd = min(first + count, second)
                if quietStart < quietEnd {
                    let range = ((quietStart - first) * 2)..<((quietEnd - first) * 2)
                    try expect(codes[range].allSatisfy { $0 == 0 })
                }
                if first + count < n {
                    try expect(codes.elementsEqual(single[(2 * first)..<(2 * (first + count))]))
                }
                let iq = IQBuffer(samples: codes.map { Float($0) / 2_048 }, sampleRate: rate,
                                  centerFrequency: config.loHz, firstSampleIndex: UInt64(first))
                if let audio = demodulator.processNFM(iq, squelchDBFS: -100, tunedFrequencyHz: config.loHz + settings.offsetHz) {
                    packets += receiver.process(audio)
                }
            }
            try expectEqual(packets.count, 2)
            for packet in packets {
                try expectEqual(packet.source.display, "N0CALL-7")
                try expectEqual(packet.destination.display, "TEST-15")
                try expectEqual(packet.informationText, settings.packetMessage)
                try expectEqual(packet.control, 0x03)
                try expectEqual(packet.pid, 0xf0)
                try expect(packet.repeaters.isEmpty && AX25CRC.isValid(packet.frame))
                try expectEqual(packet.frame[6], 0xfe)
                try expectEqual(packet.frame[13], 0x6f)
            }
        },
        TestCase(name: "TX signal AX.25 form requires valid callsigns, printable text and a complete frame") {
            let rate = 2_097_152.0
            let device = DeviceDescriptor(id: "test", name: "test", transport: .pluto,
                                          frequencyRange: 325_000_000...3_800_000_000, sampleRates: [rate])
            var form = DuplexLabForm(centerFrequencyHz: 1_500_000_000, sampleRateHz: rate)
            form.mode = .burst
            form.kind = .ax25
            try expect(!form.loop && form.mode == .continuous)
            for invalid in ["", "N0CALL-16", "AB-", "-1", "CALL-1-2", "CALL-+3", "VERYLONG", "ß"] {
                form.packetSource = invalid
                try expect((try? form.plan(device: device, sessionID: UUID())) == nil)
            }
            form.packetSource = "N0CALL-7"
            for invalid in ["", " ", "\r", "é", String(repeating: "x", count: 257)] {
                form.packetMessage = invalid
                try expect((try? form.plan(device: device, sessionID: UUID())) == nil)
            }
            form.packetMessage = String(repeating: "~", count: 256)
            let plan = try form.plan(device: device, sessionID: UUID())
            try expectEqual(plan.signal.deviationHz, 2_500)
            try expectEqual(plan.signal.packetDestination, "CQ")
            try expect(plan.summary.contains("Once"))
            let spectrum = try plan.preview()
            try expect(spectrum.binsDBFS.contains { $0 > -60 })
            form.mode = .burst
            try expect((try? form.plan(device: device, sessionID: UUID())) == nil)
        }
    ]
}
