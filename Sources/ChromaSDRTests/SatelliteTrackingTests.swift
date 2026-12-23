import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

// Vallado et al. SGP4-VER.TLE and tcppver.out, cases 00005 and 04632.
private let vanguard = """
0 VANGUARD 1
1 00005U 58002B   00179.78495062  .00000023  00000-0  28098-4 0  4753
2 00005  34.2682 348.7242 1859667 331.7664  19.3264 10.82419157413667
"""
private let deepSpace = """
1 04632U 70093B   04031.91070959 -.00000084  00000-0  10000-3 0  9955
2 04632  11.4628 273.1101 1450506 207.6000 143.9350  1.20231981 44145
"""

func satelliteTrackingTests() -> [TestCase] {
    [
        TestCase(name: "satellite tracking starts RX, keeps the dial fixed and yields to manual retunes") {
            try await withControlWorkspace { workspace, session in
                let orbit = try SatelliteOrbit(tle: vanguard)
                let station = try GroundStation(latitude: 40, longitude: -75, altitudeMeters: 120)
                let tracker = session.satelliteTracker
                tracker.start(session, in: workspace, orbit: orbit, site: station, frequencyHz: 145_800_000) {
                    orbit.epoch.addingTimeInterval(2000)
                }
                try await waitForWorkspace("No corrected downlink") {
                    tracker.appliedHz > 1100 && session.spectrum?.centerFrequency == 145_800_000
                }
                try expectNear(tracker.appliedHz, 1155.25, tolerance: 0.2)
                try expectEqual(session.configuration.centerFrequency, 145_800_000)
                session.tune(to: 144_390_000)
                try await waitForWorkspace("Tracking overrode manual tuning") {
                    !tracker.tracking && tracker.appliedHz == 0 && session.spectrum?.centerFrequency == 144_390_000
                }
                tracker.start(session, in: workspace, orbit: orbit, site: station, frequencyHz: 144_390_000) {
                    orbit.epoch.addingTimeInterval(3800)
                }
                try await waitForWorkspace("Tracking did not resume") { tracker.appliedHz < 0 }
                tracker.stop()
                try await waitForWorkspace("Doppler Off left the mixer running") { !tracker.tracking && tracker.appliedHz == 0 }
                try expectEqual(SessionSnapshot(session).stateTitle, "Receiving")
            }
        },
        TestCase(name: "satellite mixer follows positive and negative shifts continuously through zero") {
            try checkSatelliteMixer(mode: .fm)
            try checkSatelliteMixer(mode: .wfm)
        },
        TestCase(name: "satellite SGP4 matches published near-Earth and deep-space TEME vectors") {
            let first = try SatelliteOrbit(tle: vanguard)
            try expectEqual(first.name, "VANGUARD 1")
            let near = try first.teme(at: first.epoch.addingTimeInterval(360 * 60))
            let second = try SatelliteOrbit(tle: deepSpace)
            let far = try second.teme(at: second.epoch.addingTimeInterval(-5184 * 60))
            for i in 0..<3 {
                try expectNear(near.km[i], [-7154.03120202, -3783.17682504, -3536.19412294][i], tolerance: 1e-5)
                try expectNear(near.kmPerSecond[i], [4.741887409, -4.151817765, -2.093935425][i], tolerance: 1e-8)
                try expectNear(far.km[i], [-29020.02587128, 13819.84419063, -5713.33679183][i], tolerance: 1e-5)
                try expectNear(far.kmPerSecond[i], [-1.768068390, -3.235371192, -0.395206135][i], tolerance: 1e-8)
            }
        },
        TestCase(name: "satellite local azimuth, Doppler and pass times agree with independent Skyfield vectors") {
            // Skyfield 1.55 EarthSatellite.at, wgs84.latlon and find_events. UTC approximates UT1.
            let orbit = try SatelliteOrbit(tle: vanguard)
            let site = try GroundStation(latitude: 40, longitude: -75, altitudeMeters: 120)
            let inbound = try orbit.look(from: site, at: orbit.epoch.addingTimeInterval(2000))
            let outbound = try orbit.look(from: site, at: orbit.epoch.addingTimeInterval(3800))
            try expectNear(inbound.azimuth, 272.922295804, tolerance: 0.002)
            try expectNear(inbound.elevation, 15.567520545, tolerance: 0.002)
            try expectNear(inbound.distanceKM, 5414.371654, tolerance: 0.15)
            try expectNear(inbound.correctionHz(downlinkHz: 145_800_000), 1155.25029, tolerance: 0.2)
            try expectNear(outbound.correctionHz(downlinkHz: 145_800_000), -1067.06333, tolerance: 0.2)
            let passes = try orbit.passes(from: site, starting: orbit.epoch)
            guard let pass = passes.first else { throw TestFailure("No predicted passes") }
            try expectNear(pass.start.time.timeIntervalSince(orbit.epoch), 1645.366, tolerance: 1)
            try expectNear(pass.peak.time.timeIntervalSince(orbit.epoch), 2946.605, tolerance: 1)
            try expectNear(pass.end.time.timeIntervalSince(orbit.epoch), 4553.529, tolerance: 1)
            try expectNear(pass.peak.elevation, 47.38643, tolerance: 0.002)
            let partial = try orbit.passes(from: site, starting: inbound.time)
            try expect(partial.first?.alreadyUp == true)
        },
        TestCase(name: "satellite rejects corrupt elements and impossible station coordinates") {
            for input in ["", String(vanguard.dropLast()), vanguard + "\n" + deepSpace,
                          vanguard.replacingOccurrences(of: "28098", with: "28099"),
                          vanguard.replacingOccurrences(of: "2 00005", with: "2 00014")] {
                try expect((try? SatelliteOrbit(tle: input)) == nil)
            }
            try expect((try? GroundStation(latitude: 92, longitude: 0, altitudeMeters: 0)) == nil)
            try expect((try? GroundStation(latitude: 0, longitude: .nan, altitudeMeters: 0)) == nil)
        }
    ]
}

private func checkSatelliteMixer(mode: DemodulationMode) throws {
    let center = 145_800_000.0
    let rate = 192_000.0
    let slice = VFOSliceConfiguration(centerFrequencyHz: center, mode: mode,
                                      nfmConfiguration: mode == .fm ? NFMConfiguration() : nil)
    let set = try VFOSet(slices: [slice], selectedSliceID: slice.id,
                         receiverCenterFrequencyHz: center, sampleRateHz: rate)
    let reference = VFODemodulatorBank(set)
    let corrected = VFODemodulatorBank(set)
    try expect(!corrected.setDopplerOffsetHz(rate, for: slice.id))
    try expect(!corrected.setDopplerOffsetHz(100, for: UUID()))
    var phase = 0.0
    var maximum: Float = 0
    for (block, shift) in [1_103.0, 47.0, 0, -23.0, -999.0].enumerated() {
        try expect(corrected.setDopplerOffsetHz(shift, for: slice.id))
        var nominal: [Float] = [], shifted: [Float] = []
        let count = 16_513
        for index in 0..<count {
            let voice = 2.5 * sin(2 * Double.pi * 920 * Double(block * count + index) / rate)
            nominal.append(contentsOf: [Float(cos(voice)), Float(sin(voice))])
            shifted.append(contentsOf: [Float(cos(voice + phase)), Float(sin(voice + phase))])
            phase += 2 * Double.pi * shift / rate
        }
        func audio(_ bank: VFODemodulatorBank, _ samples: [Float]) throws -> [Float] {
            let iq = IQBuffer(samples: samples, sampleRate: rate, centerFrequency: center)
            guard let output = bank.process(iq).selected?.audio else { throw TestFailure("Missing satellite audio") }
            return output.samples
        }
        let expected = try audio(reference, nominal), actual = try audio(corrected, shifted)
        try expectEqual(expected.count, actual.count)
        for i in expected.indices { maximum = max(maximum, abs(expected[i] - actual[i])) }
    }
    try expect(maximum < 0.0001, "Doppler introduced an audible discontinuity of \(maximum)")
}
