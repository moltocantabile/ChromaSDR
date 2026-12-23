import ChromaSDRApp
import ChromaSDRCore
import Combine
import Foundation
import Metal

public func spectrumInteractionTests() -> [TestCase] {
    [
        TestCase(name: "spectrum receiver RTL diagnostics separate fresh weak samples from repeated FIFO and reset") {
            var seed: UInt32 = 7
            let samples = (0..<(4 * 1_880 * 2)).map { _ -> Float in
                seed = seed &* 1_664_525 &+ 1_013_904_223
                return seed >> 31 == 0 ? -1.0 / 256 : 1.0 / 256
            }
            func inspect(_ values: [Float], gap: Bool = false) -> RTLSampleDiagnostics.Finding? {
                RTLSampleDiagnostics.inspect(IQBuffer(samples: values, sampleRate: 2_048_000,
                                                       centerFrequency: 1_499_700_000, discontinuity: gap))
            }
            let repeated = (0..<samples.count).map { samples[$0 % 3_760] }
            try expectEqual(inspect(repeated), .repeating)
            try expectEqual(inspect(samples), .fewLevels)
            try expectEqual(inspect(Array(repeating: 0, count: samples.count)), .fewLevels)
            try expectEqual(inspect(samples, gap: true), nil)
            try expectEqual(inspect([]), nil)
            var healthy = samples
            healthy[11] = 0.1
            try expectEqual(inspect(healthy), nil)

            let base = ContinuousClock.now
            var check = RTLSampleDiagnostics()
            for n in 0..<4 {
                check.observe(.fewLevels, at: base + .milliseconds(n * 500))
                try expectEqual(check.diagnostic, nil)
            }
            check.observe(.fewLevels, at: base + .seconds(2))
            try expect(check.diagnostic?.contains("Sensitivity unverified") == true)
            check.observe(nil, at: base + .milliseconds(2_100))
            try expectEqual(check.diagnostic, nil)
            for n in 0...4 { check.observe(.repeating, at: base + .milliseconds(2_200 + n * 500)) }
            try expect(check.diagnostic?.contains("1,880") == true)
            check.observe(.repeating, at: base + .seconds(6))
            try expectEqual(check.diagnostic, nil)
        },
        TestCase(name: "spectrum receiver pace reproduces Pluto shortfall and healthy measured intervals") {
            let base = ContinuousClock.now
            for (rate, count, milliseconds, expected) in [(30_720_000.0, 39_075_840, 6_209, 20 as Int?),
                                                            (3_072_000, 11_304_960, 3_662, nil)] {
                var pace = ReceiverPacing()
                pace.observe(totalSamples: 32_768, rateHz: rate, transport: .pluto, at: base)
                let ready = base.advanced(by: .milliseconds(500))
                pace.observe(totalSamples: 98_304, rateHz: rate, transport: .pluto, at: ready)
                pace.observe(totalSamples: 98_304 + count, rateHz: rate, transport: .pluto,
                             at: ready.advanced(by: .milliseconds(milliseconds)))
                guard let reading = pace.reading else { throw TestFailure("No pace after measurement interval") }
                let measured = Double(count) * 1_000 / Double(milliseconds)
                try expectNear(reading.samplesPerSecond, measured, tolerance: 0.001)
                try expectNear(reading.fractionOfNominal, measured / rate, tolerance: 0.000001)
                try expectEqual(reading.warningPercent, expected)
                try expect(reading.diagnostic.contains("MS/s") && reading.diagnostic.contains("% of"))
            }
        },
        TestCase(name: "spectrum receiver pace ignores startup, clears on recovery and resets for a new grid or stream") {
            let base = ContinuousClock.now
            var pace = ReceiverPacing()
            func sample(_ ms: Int, _ count: Int, rate: Double = 1_000_000) {
                pace.observe(totalSamples: count, rateHz: rate, transport: .rtlSDR, at: base.advanced(by: .milliseconds(ms)))
            }
            sample(0, 0)
            sample(499, 100)
            sample(500, 1_000)
            sample(2_499, 1_000_000)
            try expect(pace.reading == nil)
            sample(2_500, 1_601_000)
            try expectEqual(pace.reading?.fractionOfNominal, 0.8)
            try expect(pace.reading?.warningPercent == nil)
            sample(4_500, 2_601_000)
            try expectEqual(pace.reading?.warningPercent, 50)
            sample(6_500, 4_301_000)
            try expectEqual(pace.reading?.warningPercent, 85)
            sample(8_500, 6_101_000)
            try expect(pace.reading?.warningPercent == nil)
            sample(8_550, 6_201_000, rate: 2_048_000)
            try expect(pace.reading == nil)
            sample(9_050, 6_301_000, rate: 2_048_000)
            sample(11_050, 6_710_600, rate: 2_048_000)
            try expectEqual(pace.reading?.warningPercent, 10)
            sample(11_100, 0, rate: 2_048_000)
            try expect(pace.reading == nil)
            sample(11_500, 10, rate: .nan)
            try expect(pace.reading == nil)
        },
        TestCase(name: "spectrum receiver pace warns on slow SoapySDR devices and clears after recovery") {
            let start = ContinuousClock.now
            var pace = ReceiverPacing()
            for ms in [0, 500, 2_500] {
                pace.observe(totalSamples: ms * 100, rateHz: 1_000_000, transport: .soapy,
                             at: start.advanced(by: .milliseconds(ms)))
            }
            try expectEqual(pace.reading?.warningPercent, 10)
            pace.observe(totalSamples: 2_050_000, rateHz: 1_000_000, transport: .soapy,
                         at: start.advanced(by: .milliseconds(4_500)))
            try expect(pace.reading?.warningPercent == nil)
        },
        TestCase(name: "spectrum receiver pace measures unpaced sources without hardware warnings") {
            for source in [DeviceTransport.simulator, .remote] {
                let start = ContinuousClock.now
                var pace = ReceiverPacing()
                for ms in [0, 500, 2_500] {
                    pace.observe(totalSamples: ms * 100, rateHz: 1_000_000, transport: source,
                                 at: start.advanced(by: .milliseconds(ms)))
                }
                try expectEqual(pace.reading?.fractionOfNominal, 0.1)
                try expect(pace.reading?.warningPercent == nil)
            }
        },
        TestCase(name: "spectrum scale, markers and zoom reset when discovery changes the selected source") {
            try await withControlWorkspace { _, session in
                session.spectrumScale = try SpectrumScale(floorDB: -80, ceilingDB: -5)
                let grid = SpectrumViewport(centerFrequencyHz: 100_000_000, sampleRateHz: 1_024_000, zoom: 8)
                session.spectrumViewport = grid
                session.display.setMarker(.b, at: 100_100_000, in: grid, live: false)
                try expectEqual(session.display.markers[.b]?.frequencyHz, 100_100_000)
                session.updateAvailableDevices([])
                try expectEqual(session.spectrumScale, .standard)
                try expect(session.spectrumViewport == nil)
                try expect(session.display.markers.isEmpty)
            }
        },
        TestCase(name: "spectrum source switch prefers the default on any receiver when the prior rate is unsupported") {
            try await withControlWorkspace { _, session in
                func device(_ id: String, _ transport: DeviceTransport, _ rates: [Double]) -> DeviceDescriptor {
                    DeviceDescriptor(id: id, name: id, transport: transport,
                                     frequencyRange: 80_000_000...1_000_000_000, sampleRates: rates)
                }
                let rtl = device("RTL", .rtlSDR, [225_001, 1_024_000, 2_048_000])
                let pluto = device("Pluto", .pluto, [1_000_000, 1_024_000])
                session.updateAvailableDevices([pluto])
                try expectEqual(session.configuration.sampleRate, 1_000_000)
                session.updateAvailableDevices([rtl])
                try expectEqual(session.configuration.sampleRate, 2_048_000)
                try expectEqual(session.vfoSet?.sampleRateHz, 2_048_000)
                session.updateAvailableDevices([pluto])
                session.configuration.sampleRate = 1_024_000
                session.updateAvailableDevices([rtl])
                try expectEqual(session.configuration.sampleRate, 1_024_000)
                session.updateAvailableDevices([device("Other RTL", .rtlSDR, [960_000, 2_400_000])])
                try expectEqual(session.configuration.sampleRate, 960_000)
                session.updateAvailableDevices([device("Other receiver", .pluto, [1_024_000, 2_048_000])])
                try expectEqual(session.configuration.sampleRate, 2_048_000)
            }
        },
        TestCase(name: "spectrum Metal shader compiles and exposes both render passes") {
            guard let device = MTLCreateSystemDefaultDevice() else { return }
            let library = try await device.makeLibrary(source: SpectrumShaders.source, options: nil)
            for function in ["gridVertex", "spectrumFragment", "traceVertex", "traceFragment"] {
                try expect(library.makeFunction(name: function) != nil, "Missing Metal function \(function)")
            }
        },
        TestCase(name: "spectrum refreshes do not invalidate unrelated controls during steady FM or WFM") {
            for mode in [DemodulationMode.fm, .wfm] {
                try await withControlWorkspace { workspace, session in
                    session.configuration.sampleRate = 240_000
                    session.configuration.demodulationMode = mode
                    workspace.start(session)
                    try await waitForWorkspace("No spectrum in \(mode)") { session.spectrum != nil }
                    var previous = session.spectrum
                    try await waitForWorkspace("Stalled spectrum in \(mode)") { session.spectrum != previous }
                    previous = session.spectrum
                    var changes = 0
                    let listener = session.objectWillChange.sink { changes += 1 }
                    defer { listener.cancel() }
                    let grid = SpectrumViewport(centerFrequencyHz: session.configuration.centerFrequency, sampleRateHz: 240_000)
                    session.display.setMarker(.a, at: grid.centerFrequencyHz, in: grid, live: true)
                    session.display.resetMaxima()
                    for _ in 0..<5 {
                        try await waitForWorkspace("Stalled spectrum in \(mode)") { session.spectrum != previous }
                        previous = session.spectrum
                    }
                    try expect(session.display.markers[.a]?.maximum != nil)
                    try expectEqual(changes, 0, "Whole-session updates for five \(mode) spectra")
                    session.tune(to: 102_000_000)
                    try expect(changes > 0, "Real tuning changes must still refresh the controls")
                }
            }
        },
        TestCase(name: "spectrum peak uses only finite visible bin centers after zoom and pan") {
            let grid = SpectrumViewport(centerFrequencyHz: 100_000_000, sampleRateHz: 800_000, zoom: 2)
            let slice = SpectrumSlice(binsDBFS: [-2, -30, .nan, -45, -50, -.infinity, -10, -12],
                                      centerFrequency: grid.centerFrequencyHz, sampleRate: 800_000, resolutionBandwidthHz: 100_000)
            let peak = SpectrumReadout.peak(in: slice, viewport: grid)
            try expectEqual(peak?.powerDBFS, -10)
            try expectEqual(peak?.frequencyHz, grid.upperFrequencyHz)
            let panned = try grid.panned(by: 0.5)
            try expectEqual(SpectrumReadout.peak(in: slice, viewport: panned)?.frequencyHz, 100_200_000)
            let clipped = try grid.panned(by: -0.1)
            try expectEqual(SpectrumReadout.peak(in: slice, viewport: clipped)?.frequencyHz, 99_900_000)
            let blank = SpectrumSlice(binsDBFS: [.infinity, .nan, -.infinity, .nan], centerFrequency: grid.centerFrequencyHz,
                                      sampleRate: 800_000, resolutionBandwidthHz: 200_000)
            try expect(SpectrumReadout.peak(in: blank, viewport: grid) == nil)
            let narrow = try grid.zoomed(by: 32, around: 0.5)
            try expectEqual(SpectrumReadout.peak(in: slice, viewport: narrow)?.frequencyHz, grid.centerFrequencyHz)
            let betweenBins = try narrow.panned(by: 4)
            try expect(SpectrumReadout.peak(in: slice, viewport: betweenBins) == nil)
        },
        TestCase(name: "spectrum markers compare two RF bins, retain timed maxima and reject incompatible references") {
            try await withControlWorkspace { _, session in
                let display = session.display
                let grid = SpectrumViewport(centerFrequencyHz: 100_000_000, sampleRateHz: 400_000)
                func frame(_ bins: [Float], center: Double = 100_000_000, rate: Double = 400_000, rbw: Double = 100_000) -> SpectrumSlice {
                    SpectrumSlice(binsDBFS: bins, centerFrequency: center, sampleRate: rate, resolutionBandwidthHz: rbw)
                }
                let quiet = frame([-80, -85, -70, -72])
                let burst = frame([-80, -90, -24, -72])
                let first = Date(timeIntervalSince1970: 1_000)
                let second = first.addingTimeInterval(0.05)
                display.publish(quiet, at: first)
                display.setMarker(.a, at: 99_900_000, in: grid, live: true)
                display.setMarker(.b, at: 100_000_000, in: grid, live: true)
                for hz in [99_799_999.0, 100_200_001, .nan, .infinity] {
                    display.setMarker(.a, at: hz, in: grid, live: true)
                }
                display.publish(burst, at: second)
                display.publish(burst, at: second.addingTimeInterval(0.05))
                display.publish(quiet)
                let outside = frame([-1, -1, -1, -1], center: 101_000_000)
                display.publish(outside)
                display.publish(nil)
                guard let a = display.markers[.a], let b = display.markers[.b] else { throw TestFailure("Missing markers") }
                try expectEqual(a.maximum?.powerDBFS, -85)
                try expectEqual(a.maximum?.observedAt, first)
                try expectEqual(b.maximum?.powerDBFS, -24)
                try expectEqual(b.maximum?.observedAt, second)
                try expectEqual(b.difference(from: a, in: burst).frequencyHz, 100_000)
                try expectEqual(b.difference(from: a, in: burst).powerDB, 66)
                try expectEqual(a.difference(from: b, in: quiet).powerDB, -15)
                try expect(b.difference(from: a, in: outside).powerDB == nil)
                try expect(b.difference(from: a, in: nil).powerDB == nil)
                try expectEqual(b.changeDB(in: burst, from: quiet), 46)
                for reference in [outside, frame([-80, -85]), frame(quiet.binsDBFS, rate: 500_000),
                                  frame(quiet.binsDBFS, rbw: 150_000), frame([-80, -85, .nan, -72])] {
                    try expect(b.changeDB(in: burst, from: reference) == nil)
                }
                display.resetMaxima()
                try expect(display.markers[.a]?.maximum == nil && display.markers[.b]?.maximum == nil)
                display.publish(quiet)
                try expectEqual(display.markers[.b]?.maximum?.powerDBFS, -70)
                display.clearMarker(.a)
                display.setMarker(.b, at: 100_000_000, in: grid, live: false)
                try expect(display.markers[.a] == nil && display.markers[.b]?.maximum == nil)
            }
        },
        TestCase(name: "spectrum axis ticks hold absolute frequencies while panning") {
            let ticks = SpectrumReadout.ticks(lower: 98_976_000, upper: 101_024_000, divisions: 12)
            try expectEqual(ticks, (495...505).map { Double($0) * 200_000 })
            let shifted = SpectrumReadout.ticks(lower: 99_076_000, upper: 101_124_000, divisions: 12)
            try expectEqual(shifted, Array(ticks.dropFirst()))
            try expectEqual(SpectrumReadout.ticks(lower: -112, upper: -18, divisions: 5), [-100, -80, -60, -40, -20])
            try expectEqual(SpectrumReadout.ticks(lower: .nan, upper: 0, divisions: 0), [])
        },
        TestCase(name: "spectrum cursor follows bins including both band edges after zoom") {
            let slice = SpectrumSlice(binsDBFS: [-90, -30, -40, -60], centerFrequency: 100_000_000,
                                      sampleRate: 1_000_000, resolutionBandwidthHz: 250_000)
            for index in slice.binsDBFS.indices {
                let measured = SpectrumReadout.power(at: slice.frequency(atBin: index), in: slice)
                try expectEqual(measured, slice.binsDBFS[index])
            }
            try expectEqual(SpectrumReadout.power(at: slice.startFrequency, in: slice), -90)
            try expectEqual(SpectrumReadout.power(at: slice.endFrequency, in: slice), -60)
            try expect(SpectrumReadout.power(at: slice.endFrequency + 1, in: slice) == nil)
            try expect(SpectrumReadout.power(at: .nan, in: slice) == nil)
            let zoom = SpectrumViewport(centerFrequencyHz: 100_000_000, sampleRateHz: 1_000_000, zoom: 2)
            try expectEqual(SpectrumReadout.power(at: zoom.frequency(atNormalizedX: 0.249), in: slice), -30)
            try expectEqual(SpectrumReadout.power(at: zoom.frequency(atNormalizedX: 0.25), in: slice), -40)
        },
        TestCase(name: "spectrum fit uses visible bins and rejects missing data") {
            let slice = SpectrumSlice(binsDBFS: [-12, -92, -61, -5], centerFrequency: 100_000_000,
                                      sampleRate: 1_000_000, resolutionBandwidthHz: 250_000)
            let zoom = SpectrumViewport(centerFrequencyHz: 100_000_000, sampleRateHz: 1_000_000, zoom: 2)
            let fit = SpectrumReadout.fittedScale(for: slice, in: try zoom.panned(by: -0.1))
            try expectEqual(fit?.floorDB, -100)
            try expectEqual(fit?.ceilingDB, -55)
            let blank = SpectrumSlice(binsDBFS: [.nan, -.infinity], centerFrequency: 100_000_000,
                                      sampleRate: 1_000_000, resolutionBandwidthHz: 500_000)
            try expect(SpectrumReadout.fittedScale(for: blank, in: zoom) == nil)
        },
        TestCase(name: "spectrum uses actual FFT sample rate after negotiation and preserves pan on same grid") {
            let saved = try SpectrumViewport(centerFrequencyHz: 100_000_000, sampleRateHz: 1_024_000, zoom: 4)
                .panned(by: -0.25)
            let retained = SpectrumReadout.viewport(centerHz: 100_000_000, rateHz: 1_024_000, saved: saved)
            try expectEqual(retained, saved)
            let actual = SpectrumReadout.viewport(centerHz: 100_000_000, rateHz: 2_048_000, saved: saved)
            try expectEqual(actual.visibleSpanHz, 512_000)
            try expectEqual(actual.visibleCenterFrequencyHz, 100_000_000)
        },
        TestCase(name: "spectrum scale accepts boundaries and preserves calibrated range") {
            let scale = try SpectrumScale(floorDB: -160, ceilingDB: 0)
            try expectEqual(scale.floorDB, -160)
            try expectEqual(scale.ceilingDB, 0)
            try expectNear(Double(scale.normalized(-80)), 0.5, tolerance: 0.0001)
            try expectEqual(SpectrumScale.standard.floorDB, -112)
            try expectEqual(SpectrumScale.standard.ceilingDB, -18)
        },
        TestCase(name: "spectrum scale rejects nonfinite crossing and narrow ranges") {
            let invalid: [(Float, Float)] = [
                (-161, -20), (-112, 1), (-100, -110), (-100, -95),
                (Float.nan, -20), (-112, Float.infinity), (-Float.infinity, -20)
            ]
            for (floor, ceiling) in invalid {
                do {
                    _ = try SpectrumScale(floorDB: floor, ceilingDB: ceiling)
                    throw TestFailure("Accepted invalid scale \(floor), \(ceiling)")
                } catch is SpectrumScale.ValidationError {}
            }
        },
        TestCase(name: "spectrum scale normalizes endpoints clamps and handles nonfinite bins") {
            let scale = try SpectrumScale()
            try expectEqual(scale.normalized(-112), 0)
            try expectEqual(scale.normalized(-18), 1)
            try expectEqual(scale.normalized(-200), 0)
            try expectEqual(scale.normalized(0), 1)
            try expectNear(Double(scale.normalized(-65)), 0.5, tolerance: 0.0001)
            try expectEqual(scale.normalized(Float.nan), 0)
            try expectEqual(scale.normalized(-Float.infinity), 0)
            try expectEqual(scale.normalized(Float.infinity), 0)
        },
        TestCase(name: "spectrum viewport maps the visible span rather than the hardware span") {
            let viewport = SpectrumViewport(centerFrequencyHz: 100_000_000, sampleRateHz: 2_048_000)
            try expectNear(viewport.lowerFrequencyHz, 100_000_000 - 1_024_000, tolerance: 0.001)
            try expectNear(viewport.upperFrequencyHz, 100_000_000 + 1_024_000, tolerance: 0.001)
            try expectNear(viewport.frequency(atNormalizedX: 0.5), 100_000_000, tolerance: 0.001)
            let zoomed = try viewport.zoomed(by: 4, around: 0.5)
            try expectNear(zoomed.visibleSpanHz, 512_000, tolerance: 0.001)
            try expectNear(zoomed.frequency(atNormalizedX: 0.25), 99_872_000, tolerance: 0.001)
            try expectNear(zoomed.frequency(atNormalizedX: 0.75), 100_128_000, tolerance: 0.001)
            try expectNear(zoomed.normalizedFrequency(99_872_000), 0.25, tolerance: 0.000001)
        },
        TestCase(name: "spectrum zoom keeps its clicked anchor fixed at every position") {
            let viewport = SpectrumViewport(centerFrequencyHz: 145_000_000, sampleRateHz: 1_000_000)
            for anchor in [0.0, 0.25, 0.5, 0.75, 1.0] {
                let zoomed = try viewport.zoomed(by: 8, around: anchor)
                try expectNear(zoomed.frequency(atNormalizedX: anchor), viewport.frequency(atNormalizedX: anchor), tolerance: 0.001)
            }
        },
        TestCase(name: "spectrum pan stays within the original grid and round-trips click mapping") {
            let full = SpectrumViewport(centerFrequencyHz: 100_000_000, sampleRateHz: 2_000_000)
            let zoomed = try full.zoomed(by: 4, around: 0.5)
            let panned = try zoomed.panned(by: 0.25)
            try expectNear(panned.visibleCenterFrequencyHz, 100_125_000, tolerance: 0.001)
            for x in [0.0, 0.2, 0.5, 0.8, 1.0] {
                let frequencyHz = panned.frequency(atNormalizedX: x)
                try expectNear(panned.normalizedFrequency(frequencyHz), x, tolerance: 0.000001)
                try expectNear((frequencyHz - full.centerFrequencyHz) / full.sampleRateHz + 0.5,
                               panned.normalizedFrequency(frequencyHz) / panned.zoom + panned.centerOffset + 0.5 - 0.5 / panned.zoom,
                               tolerance: 0.000001)
            }
            let edge = try zoomed.panned(by: 1_000)
            try expectNear(edge.upperFrequencyHz, full.upperFrequencyHz, tolerance: 0.001)
            try expectNear(edge.visibleCenterFrequencyHz, full.centerFrequencyHz + 750_000, tolerance: 0.001)
        },
        TestCase(name: "spectrum viewport clamps zoom and rejects invalid gestures") {
            let viewport = SpectrumViewport(centerFrequencyHz: 100_000_000, sampleRateHz: 2_000_000)
            try expectNear(try viewport.zoomed(by: 0.1, around: 0.5).zoom, 1, tolerance: 0.000001)
            try expectNear(try viewport.zoomed(by: 1_000, around: 0.5).zoom, SpectrumViewport.maximumZoom, tolerance: 0.000001)
            for factor in [0.0, -1.0, Double.nan, Double.infinity] {
                do {
                    _ = try viewport.zoomed(by: factor, around: 0.5)
                    throw TestFailure("Accepted zoom factor \(factor)")
                } catch is SpectrumViewport.ValidationError {}
            }
            do {
                _ = try viewport.panned(by: Double.nan)
                throw TestFailure("Accepted non-finite pan")
            } catch is SpectrumViewport.ValidationError {}
        },
        TestCase(name: "spectrum viewport sanitizes invalid grid and anchor values") {
            let invalid = SpectrumViewport(centerFrequencyHz: Double.nan, sampleRateHz: 0, zoom: Double.nan)
            try expectEqual(invalid.centerFrequencyHz, 0.5)
            try expectEqual(invalid.sampleRateHz, 1)
            try expectEqual(invalid.zoom, 1)
            let valid = SpectrumViewport(centerFrequencyHz: 100_000_000, sampleRateHz: 2_000_000)
            try expectNear(valid.frequency(atNormalizedX: -1), 99_000_000, tolerance: 0.001)
            try expectNear(valid.frequency(atNormalizedX: 2), 101_000_000, tolerance: 0.001)
        }
    ]
}
