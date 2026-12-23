import AppKit
import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import ChromaSDRFixtures
import Foundation
import SwiftUI

// Reference messages from Junzi Sun, The 1090 Megahertz Riddle, chapters 4–7.
private let identification = "8D4840D6202CC371C32CE0576098"
private let positionEven = "8D40621D58C382D690C8AC2863A7"
private let positionOdd = "8D40621D58C386435CC412692AD6"
private let speedFrame = "8D485020994409940838175B284F"
private let airportEven = "8C4841753AAB238733C8CD4020B1"
private let airportOdd = "8C4841753A8A35323FAEBDAC702D"

private func ppm(_ hex: String, rate: Double = 2e6, phase: Double = 0.5) -> [Float] {
    var chips = [1, 0, 1, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0]
    for value in hex.compactMap(\.hexDigitValue) {
        for n in (0..<4).reversed() {
            chips += (value >> n & 1) == 1 ? [1, 0] : [0, 1]
        }
    }
    var samples = [Float](repeating: 0, count: 26)
    for i in 0..<Int(ceil(Double(chips.count) * rate / 2e6)) {
        let index = Int((Double(i) + phase) * 2e6 / rate)
        let gain: Float = index < chips.count && chips[index] != 0 ? 0.55 : 0.02
        let angle = Float(i) * 0.23
        samples.append(cos(angle) * gain + sin(angle * 1.33) * 0.01)
        samples.append(sin(angle) * gain + cos(angle * 0.97) * 0.01)
    }
    return samples + [Float](repeating: 0, count: 32)
}

private func packet(_ samples: [Float], rate: Double = 2e6, hz: Double = 1_090e6, first: UInt64? = nil,
                    gap: Bool = false) -> IQBuffer {
    IQBuffer(samples: samples, sampleRate: rate, centerFrequency: hz, firstSampleIndex: first, discontinuity: gap)
}

@MainActor
func checkTrafficPlayback(_ buffer: IQBuffer, contact: String) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let recorder = IQRecorder(directoryURL: directory)
    let url = try await recorder.start(format: .sigmf)
    try await recorder.append(buffer)
    _ = try await recorder.stop()

    _ = NSApplication.shared
    let host = NSHostingView(rootView: RecordingPlayer(url: url).environment(\.accessibilityEnabled, true))
    let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 880, height: 600),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    window.contentView = host
    window.orderBack(nil)
    defer { window.contentView = nil; window.close() }
    // Traverse the actual playback accessibility tree after the short file reaches EOF.
    func containsContact(_ node: NSObject) -> Bool {
        if node.responds(to: NSSelectorFromString("accessibilityValue")),
           let value = node.value(forKey: "accessibilityValue") as? String, value.contains(contact) { return true }
        guard node.responds(to: NSSelectorFromString("accessibilityChildren")),
              let children = node.value(forKey: "accessibilityChildren") as? [NSObject] else { return false }
        return children.contains { containsContact($0) }
    }
    try await Task.sleep(for: .milliseconds(150))
    try await waitForWorkspace("Playback did not expose decoded contact \(contact)") {
        host.layoutSubtreeIfNeeded()
        return containsContact(host)
    }
}

@MainActor
private func exerciseAirband() async throws {
    let workspace = ReceiverWorkspace(discoverDevices: false, hardware: FixtureDeviceRepository())
    workspace.applyDeviceDiscovery([.simulator])
    guard let session = workspace.activeSession else { throw TestFailure("No active session") }
    session.configuration.sampleRate = 1_024_000
    await session.tunePreset(to: ADSBReceiver.frequencyHz, decoder: .adsb)
    try expect(session.trafficDecoder == .adsb)
    try expectEqual(session.configuration.centerFrequency, 1_090_000_000)
    try expectEqual(session.configuration.demodulationMode, .raw)
    try expectEqual(session.configuration.sampleRate, 2_048_000)
    await session.tunePreset(to: UATReceiver.frequencyHz, decoder: .uat)
    try expect(session.trafficDecoder == .uat)
    try expectEqual(session.configuration.centerFrequency, 978_000_000)
    await session.tunePreset(to: AISReceiver.centerHz, decoder: .ais)
    try expect(session.trafficDecoder == .ais)
    try expectEqual(session.configuration.centerFrequency, 162_000_000)
    try expectEqual(session.configuration.demodulationMode, .raw)
    await session.tunePreset(to: 121_500_000, spacing: .narrow)
    try expect(session.trafficDecoder == nil)
    try expectEqual(session.configuration.demodulationMode, .am)
    try expectNear(session.tuningStepHz ?? 0, 25_000 / 3, tolerance: 1e-9)
    try expectEqual(session.vfoSet?.selectedSlice?.centerFrequencyHz, 121_500_000)
    await workspace.shutdownAll()
}

func aviationTests() -> [TestCase] {
    var tests = [
        TestCase(name: "aviation surface CPR requires a reference and combines the Schiphol reports") {
            let pair = packet(ppm(airportEven) + ppm(airportOdd))
            let unresolved = ADSBReceiver().process(pair)
            try expectEqual(unresolved.aircraft.first?.onGround, true)
            try expect(unresolved.aircraft.first?.latitude == nil)
            try expect(ADSBReference(latitude: 91, longitude: 0) == nil)
            try expect(ADSBReference(latitude: 0, longitude: .nan) == nil)
            let reference = ADSBReference(latitude: 51.990, longitude: 4.375)
            let receiver = ADSBReceiver(reference: reference)
            let result = receiver.process(pair)
            try expectEqual(result.aircraft.first?.address, "484175")
            try expectEqual(result.aircraft.first?.speedKnots, 16)
            try expectEqual(result.aircraft.first?.trackDegrees, 98.4375)
            try expectNear(result.aircraft.first?.latitude ?? 0, 52.320607, tolerance: 0.000001)
            try expectNear(result.aircraft.first?.longitude ?? 0, 4.734735, tolerance: 0.000001)
            let processor = try ReceiverProcessor(fftSize: 2048, mode: .raw, squelchDBFS: 0)
            await processor.setTrafficDecoder(.adsb, reference: reference)
            await processor.reset()
            let raw = pair.samples + [Float](repeating: 0, count: 4096)
            let replay = try await processor.process(packet(raw))
            try expectNear(replay.adsbSnapshot?.aircraft.first?.latitude ?? 0, 52.320607, tolerance: 0.000001)
        },
        TestCase(name: "aviation Gillham Q zero pressure altitude covers odd and even 500-foot bands") {
            for (frame, altitude) in [
                ("8D40621D580802D690C8ACC250E1", -1_200),
                ("8D40621D5820A2D690C8AC2B0C45", 0),
                ("8D40621D583622D690C8ACC29653", 10_000),
                ("8D40621D58E0B2D690C8AC3D7E61", 32_100),
                ("8D40621D586432D690C8ACFD5A4D", 38_000),
                ("8D40621D5822B2D690C8AC0E1888", 60_000)
            ] {
                let snapshot = ADSBReceiver().process(packet(ppm(frame)))
                try expectEqual(snapshot.aircraft.first?.altitudeFeet, altitude)
            }
        },
        TestCase(name: "aviation DF18 rejects coarse or reserved formats and separates anonymous addresses") {
            let rx = ADSBReceiver()
            for invalid in ["934840D6202CC371C32CE0C2FFE5", "944840D6202CC371C32CE0B45D84", "974840D6202CC371C32CE05CCE0C"] {
                try expectEqual(rx.process(packet(ppm(invalid))).frames, 0)
            }
            let first = rx.process(packet(ppm("904840D6202CC371C32CE02A6C6D", rate: 2.4e6), rate: 2.4e6))
            try expectEqual(first.aircraft.first?.downlinkFormat, 18)
            try expectEqual(first.aircraft.first?.callsign, "KLM1023")
            let rebroadcast = rx.process(packet(ppm("964840D6202CC371C32CE004BF74", rate: 2.4e6), rate: 2.4e6))
            try expectEqual(rebroadcast.aircraft.first?.source, "ADS-R")
            try expectEqual(rebroadcast.aircraft.first?.messageCount, 2)
            let anonymous = rx.process(packet(ppm("914840D6202CC371C32CE0721D15", rate: 2.4e6), rate: 2.4e6))
            try expectEqual(anonymous.aircraft.count, 2)
            try expectEqual(anonymous.aircraft.first?.address, "~1:4840D6")
            let tisb = rx.process(packet(ppm("954840D6202CC371C32CE0EC2CFC", rate: 2.4e6), rate: 2.4e6))
            try expectEqual(tisb.aircraft.first?.source, "TIS-B")
            try expectEqual(tisb.aircraft.first?.address, "~5:4840D6")
            try expectEqual(tisb.aircraft.count, 3)
        },
        TestCase(name: "traffic output aviation Beast TCP streams verified I/Q to a loopback client") {
            try await checkBeastOutput(packet(ppm(identification) + [Float](repeating: 0, count: 4096)))
        },
        TestCase(name: "aviation Nearby fits the main group across the date line and preserves all contacts") {
            let local = [179.8, 179.9, 179.95, -179.95, -179.9, -179.8].compactMap { longitude in
                TrafficPosition(String(longitude), latitude: 0, longitude: longitude, ageSeconds: 1, maximumAge: 30)
            }
            try expect(TrafficProjection(local).nearby == nil)
            guard let distant = TrafficPosition("D", latitude: 0, longitude: -145, ageSeconds: 1, maximumAge: 30)
            else { throw TestFailure("Invalid distant position") }
            let all = TrafficProjection(local + [distant])
            guard let nearby = all.nearby else { throw TestFailure("Missing Nearby fit") }
            try expectEqual(nearby.marks.map(\.id), local.map(\.id))
            try expectNear(abs(nearby.mapRegion.center.longitude), 180, tolerance: 1e-8)
            try expectNear(nearby.mapRegion.span.longitudeDelta, 0.52, tolerance: 1e-8)
            try expect(nearby.ringNM < all.ringNM)
            try expectEqual(all.marks.count, 7)
            try expect(TrafficProjection(Array(local.prefix(3)) + [distant]).nearby == nil)
        },
        TestCase(name: "aviation contact projection wraps the date line, preserves north and scales in nautical miles") {
            func plot(_ coordinates: [(Double, Double)]) -> TrafficProjection {
                TrafficProjection(coordinates.compactMap { lat, lon in
                    TrafficPosition("A", latitude: lat, longitude: lon, ageSeconds: 1, maximumAge: 30)
                })
            }
            let dateLine = plot([(0, 179.9), (0, -179.9)])
            try expectEqual(dateLine.marks.count, 2)
            try expectNear(dateLine.marks[0].eastNM, -6.004, tolerance: 0.002)
            try expectNear(dateLine.marks[1].eastNM, 6.004, tolerance: 0.002)
            try expect(dateLine.ringNM * 3 > 6.004)
            try expectNear(abs(dateLine.mapRegion.center.longitude), 180, tolerance: 1e-8)
            try expectNear(dateLine.mapRegion.span.longitudeDelta, 0.26, tolerance: 1e-8)
            let vertical = plot([(51, -2), (52, -2)])
            try expectNear(vertical.marks[1].northNM, 30.02, tolerance: 0.01)
            try expectNear(vertical.marks[1].eastNM, 0, tolerance: 1e-9)
            let pole = plot([(89.99, 0), (89.99, 180)])
            for mark in pole.marks {
                try expectNear(hypot(mark.eastNM, mark.northNM), 0.6004, tolerance: 0.002)
            }
            let solo = plot([(60, 24)])
            try expect(solo.ringNM > 0)
            try expect(solo.mapRegion.span.latitudeDelta > 0)
            try expectNear(solo.marks[0].eastNM, 0, tolerance: 1e-9)
            try expectNear(solo.marks[0].northNM, 0, tolerance: 1e-9)
            try expect(plot([(.nan, 0), (0, .infinity), (91, 0), (0, -181)]).marks.isEmpty)
        },
        TestCase(name: "aviation ADS-B rejects corrupt CRC, missing preamble and false DF") {
            let rx = ADSBReceiver()
            var bad = ppm(identification)
            bad.replaceSubrange(0..<58, with: repeatElement(0, count: 58))
            try expectEqual(rx.process(packet(bad)).frames, 0)
            try expectEqual(rx.process(packet(ppm("8D4840D6202CC371C32CE0576099"))).frames, 0)
            try expectEqual(rx.process(packet(ppm("854840D6202CC371C32CE0576098"))).frames, 0)
            try expectEqual(rx.process(packet(ppm(identification))).frames, 1)
        },
        TestCase(name: "aviation ADS-B handles fractional sample rates, indexed chunk boundaries and replay") {
            for rate in [2e6, 2_048_000, 2_097_152, 2_400_000, 3_072_000, 3_200_000, 6_400_000] {
                let rx = ADSBReceiver()
                let samples = ppm(identification, rate: rate) + ppm(identification, rate: rate)
                var result = ADSBSnapshot()
                for first in stride(from: 0, to: samples.count, by: 58) {
                    let part = Array(samples[first..<min(first + 58, samples.count)])
                    result = rx.process(packet(part, rate: rate, first: UInt64(first / 2)))
                }
                try expectEqual(result.frames, 2, "Frequency \(rate)")
                try expectEqual(result.aircraft.count, 1)
                try expectEqual(result.aircraft.first?.callsign, "KLM1023")
                try expectEqual(result.aircraft.first?.address, "4840D6")
                try expectEqual(result.aircraft.first?.lastMessage, identification)
                try expect(result.csv.contains("4840D6,KLM1023"))
            }
        },
        TestCase(name: "aviation ADS-B decodes altitude, airborne CPR and ground vector") {
            let rx = ADSBReceiver()
            let initial = rx.process(packet(ppm(positionOdd)))
            try expect(initial.aircraft.first?.latitude == nil)
            let combined = rx.process(packet(ppm(positionEven) + ppm(speedFrame)))
            guard let position = combined.aircraft.first(where: { $0.address == "40621D" }),
                  let speed = combined.aircraft.first(where: { $0.address == "485020" }) else {
                throw TestFailure("Missing aircraft")
            }
            try expectEqual(position.altitudeFeet, 38_000)
            try expectNear(position.latitude ?? 0, 52.257202, tolerance: 0.00001)
            try expectNear(position.longitude ?? 0, 3.919373, tolerance: 0.00001)
            try expectEqual(position.lastPositionSeconds, position.lastSeenSeconds)
            try expectNear(speed.speedKnots ?? 0, 159.2, tolerance: 0.1)
            try expectNear(speed.trackDegrees ?? 0, 182.88, tolerance: 0.02)
            try expectEqual(speed.verticalFeetPerMinute, -832)
            let latest = rx.process(packet(ppm(positionOdd)))
            try expectNear(latest.aircraft.first?.latitude ?? 0, 52.26578, tolerance: 0.00002)
        },
        TestCase(name: "aviation ADS-B resets across gaps, retunes, unsupported rates and adjacent frames") {
            let rx = ADSBReceiver()
            _ = rx.process(packet(ppm(positionEven)))
            try expect(rx.process(packet(ppm(positionOdd), gap: true)).aircraft.first?.longitude == nil)
            let a = ppm(identification)
            _ = rx.process(packet(Array(a.prefix(240)), first: 0))
            let result = rx.process(packet(Array(a.dropFirst(240)), first: 200))
            try expectEqual(result.frames, 2)
            try expect(rx.process(packet(a, hz: 100e6)).issue != nil)
            try expect(rx.process(packet(a, rate: 1_024_000)).issue != nil)
            let next = rx.process(packet(a))
            try expectEqual(next.frames, 1)
            try expect(next.issue == nil)
            try expectEqual(next.aircraft.first?.callsign, "KLM1023")
        },
        TestCase(name: "aviation processor submits full rate IQ in raw mode and clears on request") {
            let p = try ReceiverProcessor(fftSize: 2048, mode: .raw, squelchDBFS: 0)
            let input = packet(ppm(identification) + [Float](repeating: 0, count: 4096))
            let before = try await p.process(input)
            try expect(before.adsbSnapshot == nil)
            await p.setTrafficDecoder(.adsb, revision: 1)
            let first = try await p.process(input)
            try expectEqual(first.adsbSnapshot?.aircraft.first?.callsign, "KLM1023")
            try expectEqual(first.trafficRevision, 1)
            await p.reset()
            let reset = try await p.process(packet([Float](repeating: 0, count: 4096)))
            try expectEqual(reset.adsbSnapshot?.frames, 0)
            try expectEqual(reset.trafficRevision, 1)
            await p.setTrafficDecoder(.adsb, revision: 2)
            let cleared = try await p.process(packet([Float](repeating: 0, count: 4096)))
            try expectEqual(cleared.adsbSnapshot?.frames, 0)
            try expectEqual(cleared.trafficRevision, 2)
            await p.setTrafficDecoder(nil)
            let after = try await p.process(input)
            try expect(after.adsbSnapshot == nil)
            await p.reset()
        },
        TestCase(name: "aviation airband maps ICAO channel labels to the exact carrier and groups scan peaks") {
            let narrow = AirbandSpacing.narrow
            let wide = AirbandSpacing.wide
            try expectEqual(wide.index(channel: "136.975"), 759)
            try expectEqual(narrow.index(channel: "118.005"), 0)
            try expectEqual(narrow.index(channel: "118.010"), 1)
            try expectEqual(narrow.index(channel: "118.015"), 2)
            try expectNear(narrow.carrierHz(1), 118_008_333.33333333, tolerance: 1e-5)
            try expect(narrow.index(channel: "118.020") == nil)
            try expect(narrow.index(channel: "118.025") == nil)
            try expect(wide.index(channel: "137.000") == nil)
            try expect(wide.index(channel: "121.505") == nil)
            for plan in [wide, narrow] {
                for i in 0..<plan.count {
                    try expectEqual(plan.index(channel: plan.channel(i)), i)
                    try expectEqual(plan.nearestIndex(to: plan.carrierHz(i)), i)
                }
                try expectEqual(plan.scan(sampleRateHz: 2_048_000).endFrequency, plan.carrierHz(plan.count - 1))
                let peak = DetectedSignal(frequencyHz: 121_500_081, powerDBFS: -50, prominenceDB: 15, binIndex: 3)
                try expectEqual(plan.snap([peak]).first?.frequencyHz, 121_500_000)
            }
        },
        TestCase(name: "aviation presets set the receiver mode, rate, VFO and stepping") {
            try await exerciseAirband()
        }
    ]
    if ProcessInfo.processInfo.environment["CHROMASDR_UI_SMOKE"] == "1" {
        tests.append(TestCase(name: "aviation playback selects ADS-B and exposes the verified flight at EOF") {
            let samples = ppm(identification) + [Float](repeating: 0, count: 8192)
            try await checkTrafficPlayback(packet(samples), contact: "KLM1023")
        })
        tests.append(TestCase(name: "aviation position popover fits compact light and dark appearances") {
            let position = ADSBReceiver().process(packet(ppm(positionEven) + ppm(positionOdd)))
            try await MainActor.run {
                _ = NSApplication.shared
                for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                    for snapshot in [ADSBSnapshot(), position] {
                        let host = NSHostingView(rootView: TrafficPlot(aircraft: snapshot))
                        host.appearance = NSAppearance(named: appearance)
                        host.setFrameSize(host.fittingSize)
                        host.layoutSubtreeIfNeeded()
                        try expect((400...450).contains(host.bounds.width))
                        try expect((300...455).contains(host.bounds.height))
                        try expect(host.bitmapImageRepForCachingDisplay(in: host.bounds) != nil)
                    }
                }
            }
        })
    }
    if let path = ProcessInfo.processInfo.environment["CHROMASDR_ADSB_IQ_TEST"] {
        tests.append(TestCase(name: "aviation recorded dump1090 modes1.bin at 2 MS/s") {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
            let receiver = ADSBReceiver()
            var snapshot = ADSBSnapshot()
            for first in stride(from: 0, to: bytes.count, by: 32_768) {
                let iq = bytes[first..<min(first + 32_768, bytes.count)].map { (Float($0) - 127.5) / 128 }
                snapshot = receiver.process(packet(iq, first: UInt64(first / 2)))
            }
            print("dump1090 modes1.bin: \(snapshot.frames) valid DF17 frames")
            try expect(snapshot.frames >= 120)
            try expectEqual(snapshot.aircraft.first?.address, "4D2023")
            try expectEqual(snapshot.aircraft.first?.callsign, "AMC421")
        })
    }
    return tests + uatTests()
}
