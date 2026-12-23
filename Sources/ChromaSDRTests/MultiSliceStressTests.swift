import ChromaSDRCore
import ChromaSDRStressKit
import Foundation

private func multiSliceStressID(_ lastByte: UInt8) -> UUID {
    UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, lastByte))
}

private func multiSliceStressSet(
    sliceCount: Int,
    sampleRateHz: Double,
    workspacePaneCount: Int = 1
) throws -> VFOSet {
    let receiverCenterFrequencyHz = 100_000_000.0
    let primaryOffsetHz = sliceCount == 1 ? 0 : -0.183 * sampleRateHz
    let primary = VFOSliceConfiguration(
        id: multiSliceStressID(1),
        centerFrequencyHz: receiverCenterFrequencyHz + primaryOffsetHz,
        mode: .fm,
        squelchDBFS: -85,
        nfmConfiguration: NFMConfiguration()
    )
    var slices = [primary]
    if sliceCount == 2 {
        slices.append(VFOSliceConfiguration(
            id: multiSliceStressID(2),
            centerFrequencyHz: receiverCenterFrequencyHz + 0.271 * sampleRateHz,
            mode: .wfm,
            squelchDBFS: -85
        ))
    }
    return try VFOSet(
        slices: slices,
        selectedSliceID: primary.id,
        receiverCenterFrequencyHz: receiverCenterFrequencyHz,
        sampleRateHz: sampleRateHz,
        capacity: MultiSliceCapacity(workspacePaneCount: workspacePaneCount)
    )
}

private func expectMultiSliceStressError(
    _ expected: VFOError,
    _ body: () throws -> Void
) throws {
    do {
        try body()
        throw TestFailure("Expected \(expected)")
    } catch let error as VFOError {
        try expectEqual(error, expected)
    } catch {
        throw TestFailure("Expected \(expected), received \(error)")
    }
}

private func expectMultiSliceStressParseError(
    _ expected: String,
    _ arguments: [String]
) throws {
    do {
        _ = try StressOptions.parse(arguments)
    } catch {
        try expect(
            error.localizedDescription.contains(expected),
            "Expected \(expected), received \(error.localizedDescription)"
        )
        return
    }
    throw TestFailure("Expected stress parser error containing \(expected)")
}

public func multiSliceStressTests() -> [TestCase] {
    [
        TestCase(name: "multi-slice stress parser preserves simulator defaults and accepts live tuning") {
            guard let defaults = try StressOptions.parse([]) else {
                throw TestFailure("Expected default stress options")
            }
            try expectEqual(defaults.device, .simulator)
            try expectEqual(defaults.frequencyHz, 100_000_000)
            try expectEqual(defaults.sampleRateHz, 2_048_000)
            try expectEqual(defaults.sessions, 1)
            try expectEqual(defaults.slices, 1)
            try expectEqual(defaults.configuration.centerFrequency, 100_000_000)

            let frequencyHz = 103_717_500.0
            let sampleRateHz = 2_048_000.0
            guard let live = try StressOptions.parse([
                "--device", "rtlsdr",
                "--frequency", String(frequencyHz),
                "--rate", String(sampleRateHz),
                "--sessions", "1",
                "--slices", "2"
            ]) else {
                throw TestFailure("Expected live stress options")
            }
            try expectEqual(live.device, .rtlsdr)
            try expectEqual(live.frequencyHz, frequencyHz)
            try expectEqual(live.configuration.centerFrequency, frequencyHz)
            try expectEqual(live.configuration.sampleRate, sampleRateHz)
            let set = try live.makeVFOSet()
            try expectEqual(set.receiverCenterFrequencyHz, frequencyHz)
            try expectEqual(set.sampleRateHz, sampleRateHz)
            try expectEqual(set.slices[0].centerFrequencyHz, frequencyHz - 0.183 * sampleRateHz)
            try expectEqual(set.slices[1].centerFrequencyHz, frequencyHz + 0.271 * sampleRateHz)
        },
        TestCase(name: "multi-slice stress selects a named RTL receiver and keeps its manual gain local") {
            let args = ["--rtl-gain", "43.9", "--rtl-serial", "b"]
            guard let options = try StressOptions.parse(["--device", "both"] + args) else {
                throw TestFailure("Missing receiver options")
            }
            let devices = ["a", "b"].map {
                DeviceDescriptor(id: $0, name: "RTL", transport: .rtlSDR, serialNumber: $0,
                                 frequencyRange: 24e6...1.6e9, sampleRates: [1_024_000])
            }
            let rtl = options.forSession(0)
            try expectEqual(try rtl.selectReceiver(in: devices).id, "b")
            try expect((try? rtl.selectReceiver(in: [devices[0]])) == nil)
            try expectEqual(rtl.configuration.gainDB, 43.9)
            try expect(options.forSession(1).configuration.gainDB == nil)
            try expectMultiSliceStressParseError("--rtl-serial", ["--device", "pluto"] + args)
            try expectMultiSliceStressParseError("--rtl-gain", ["--device", "rtlsdr", "--rtl-gain", "nan"])
            try expectMultiSliceStressParseError("--rtl-gain", ["--device", "rtlsdr", "--rtl-gain", "1e100"])
        },
        TestCase(name: "multi-slice stress parser rejects invalid devices and frequencies") {
            let cases: [([String], String)] = [
                (["--device", "typo"], "--device must be simulator, rtlsdr, pluto, or both"),
                (["--device", "pluto", "--sessions", "2"], "--device pluto requires --sessions 1"),
                (["--device", "both", "--sessions", "1"], "--device both requires --sessions 2"),
                (["--device", "both", "--slices", "2", "--rate", "3200001"], "rtlsdr: Two slices require"),
                (["--device", "both", "--slices", "2", "--pluto-rate", "3200001"], "pluto: Two slices require"),
                (["--device", "pluto", "--pluto-rate", "3072000"], "require --device both"),
                (["--device", "both", "--pluto-rate", "nan"], "--pluto-rate must be a finite positive number"),
                (["--device", "both", "--pluto-frequency", "-1"], "--pluto-frequency must be a finite positive number"),
                (["--device"], "Missing value for --device"),
                (["--frequency"], "Missing value for --frequency"),
                (["--frequency", "0"], "--frequency must be a finite positive number"),
                (["--frequency", "-1"], "--frequency must be a finite positive number"),
                (["--frequency", "nan"], "--frequency must be a finite positive number"),
                (["--frequency", "inf"], "--frequency must be a finite positive number"),
                (["--frequency", "103.7175MHz"], "--frequency must be a finite positive number"),
                (["--device", "rtlsdr", "--frequency", "4294967296"], "--frequency must not exceed"),
                (["--device", "rtlsdr", "--rate", "2048000.5"], "--rate must be an integer number of Hz for RTL-SDR")
            ]
            for (arguments, expected) in cases {
                try expectMultiSliceStressParseError(expected, arguments)
            }
        },
        TestCase(name: "multi-slice stress runs a separate two-slice bank for each physical receiver") {
            guard let options = try StressOptions.parse([
                "--device", "both", "--slices", "2", "--frequency", "107500000", "--rate", "2048000",
                "--pluto-frequency", "2400000000", "--pluto-rate", "3200000"
            ]) else { throw TestFailure("Missing two-radio options") }
            try expectEqual(options.sessions, 2)
            let banks = try (0..<options.sessions).map { VFODemodulatorBank(try options.forSession($0).makeVFOSet()) }
            for (index, bank) in banks.enumerated() {
                let center = [107_500_000.0, 2_400_000_000.0][index]
                let rate = [2_048_000.0, 3_200_000.0][index]
                try expectEqual(bank.sliceSet.receiverCenterFrequencyHz, center)
                try expectEqual(bank.sliceSet.sampleRateHz, rate)
                try expectEqual(bank.sliceSet.slices.map(\.centerFrequencyHz), [center - 0.183 * rate, center + 0.271 * rate])
                try expectEqual(bank.sliceSet.slices.map(\.mode), [.fm, .wfm])
                let iq = IQBuffer(samples: [Float](repeating: 0, count: 4_096), sampleRate: rate, centerFrequency: center)
                try expectEqual(bank.process(iq).slices.map(\.id), bank.sliceSet.slices.map(\.id))
            }
        },
        TestCase(name: "multi-slice stress assigns independent physical radio configurations and readbacks") {
            guard let solo = try StressOptions.parse(["--device", "pluto"]),
                  let pair = try StressOptions.parse(["--device", "both"]),
                  let highRate = try StressOptions.parse([
                    "--frequency", "107500000", "--rate", "3200000", "--device", "both",
                    "--pluto-frequency", "1500000000", "--pluto-rate", "3072000"
                  ]) else { throw TestFailure("Missing physical stress configuration") }
            try expectEqual(solo.sessions, 1)
            try expectEqual(solo.frequencyHz, 2_400_000_000)
            try expectEqual(solo.sampleRateHz, 2_097_152)
            try expectEqual(pair.sessions, 2)
            try expectEqual(pair.forSession(0).device, .rtlsdr)
            try expectEqual(pair.forSession(1).device, .pluto)
            try expectEqual(pair.forSession(1).configuration, solo.configuration)
            let rtl = highRate.forSession(0)
            let pluto = highRate.forSession(1)
            try expectEqual(rtl.frequencyHz, 107_500_000)
            try expectEqual(rtl.sampleRateHz, 3_200_000)
            try expectEqual(pluto.frequencyHz, 1_500_000_000)
            try expectEqual(pluto.sampleRateHz, 3_072_000)
            try expect(pluto.matchesReadback(frequencyHz: 1_500_000_000, rateHz: 3_071_999))
            try expect(!pluto.matchesReadback(frequencyHz: 1_500_000_000, rateHz: 3_071_998))
            try expect(!pluto.matchesReadback(frequencyHz: nil, rateHz: 3_072_000))
            try expect(!rtl.matchesReadback(frequencyHz: 107_500_000, rateHz: 3_199_999))
            let descriptor = DeviceDescriptor(id: "pluto:test", name: "test", transport: .pluto,
                                              frequencyRange: 325_000_000...3_800_000_000, sampleRates: [3_072_000])
            try expectEqual(try pluto.selectReceiver(in: [descriptor]), descriptor)
            try expectEqual(try? rtl.selectReceiver(in: [descriptor]), nil)
            try expectEqual(try? pluto.selectReceiver(in: [descriptor, descriptor]), nil)
        },
        TestCase(name: "multi-slice stress measures concurrent delivery and excludes first buffer and idle time") {
            let start = ContinuousClock.now
            var a = StressWindow(), b = StressWindow(), later = StressWindow()
            try expectEqual(a.samplesPerSecond, nil)
            a.observe(16_384, at: start)
            try expectEqual(a.samplesPerSecond, nil)
            a.observe(12_800_000, at: start + .seconds(2))
            b.observe(32_768, at: start + .milliseconds(250))
            b.observe(9_600_000, at: start + .milliseconds(3_250))
            later.observe(512, at: start + .seconds(5))
            try expectEqual(a.samplesPerSecond, 6_400_000)
            try expectEqual(b.samplesPerSecond, 3_200_000)
            try expectEqual(a.overlapSeconds(with: b), 1.75)
            try expectEqual(b.overlapSeconds(with: later), 0)
        },
        TestCase(name: "multi-slice stress parser enforces physical-session and two-slice capacity limits") {
            try expectMultiSliceStressParseError(
                "--device rtlsdr requires --sessions 1",
                ["--device", "rtlsdr", "--sessions", "2"]
            )
            try expectMultiSliceStressParseError(
                "--slices 2 requires --sessions 1",
                ["--slices", "2", "--sessions", "2"]
            )
            try expectMultiSliceStressParseError(
                "Two slices require a sample rate at or below 3200000.0 Hz",
                ["--slices", "2", "--rate", "3200000.5"]
            )
            for argument in ["--seconds", "--timeout"] {
                try expectMultiSliceStressParseError(
                    "\(argument) must not exceed 3600 seconds",
                    [argument, "1e308"]
                )
                try expectMultiSliceStressParseError(
                    "\(argument) must not exceed 3600 seconds",
                    [argument, "3600.5"]
                )
            }
            guard let boundary = try StressOptions.parse(["--seconds", "3600", "--cycles", "2"]) else {
                throw TestFailure("Expected duration boundary options")
            }
            try expectEqual(boundary.seconds, 3_600)
            try expectEqual(boundary.timeoutSeconds, StressOptions.maximumDurationSeconds)
        },
        TestCase(name: "multi-slice stress bank exposes one or two deterministic slice outputs") {
            let fixtures: [(sliceCount: Int, sampleRateHz: Double)] = [
                (1, 30_720_000),
                (2, MultiSliceCapacity.maximumTwoSliceSampleRateHz)
            ]
            for fixture in fixtures {
                let set = try multiSliceStressSet(
                    sliceCount: fixture.sliceCount,
                    sampleRateHz: fixture.sampleRateHz
                )
                let bank = VFODemodulatorBank(set)
                try expectEqual(bank.sliceSet.slices.count, fixture.sliceCount)
                let input = IQBuffer(
                    samples: [Float](repeating: 0, count: 4_096),
                    sampleRate: fixture.sampleRateHz,
                    centerFrequency: set.receiverCenterFrequencyHz,
                    firstSampleIndex: 0
                )
                let result = bank.process(input)
                try expectEqual(result.slices.map(\.id), set.slices.map(\.id))
                try expectEqual(result.selectedSliceID, set.selectedSliceID)
            }
        },
        TestCase(name: "multi-slice stress capacity rejects extra slices panes and over-rate two-slice sets") {
            let set = try multiSliceStressSet(sliceCount: 2, sampleRateHz: 2_048_000)
            let first = set.slices[0]
            let second = set.slices[1]
            let third = VFOSliceConfiguration(
                id: multiSliceStressID(3),
                centerFrequencyHz: 100_900_000,
                mode: .am
            )
            try expectMultiSliceStressError(.invalidSliceCount(3)) {
                _ = try VFOSet(
                    slices: [first, second, third],
                    selectedSliceID: first.id,
                    receiverCenterFrequencyHz: set.receiverCenterFrequencyHz,
                    sampleRateHz: set.sampleRateHz
                )
            }
            try expectMultiSliceStressError(.twoSlicesRequireOnePane(2)) {
                _ = try multiSliceStressSet(
                    sliceCount: 2,
                    sampleRateHz: 2_048_000,
                    workspacePaneCount: 2
                )
            }
            try expectMultiSliceStressError(.twoSliceSampleRateTooHigh(
                sampleRateHz: 3_200_000.5,
                maximumSampleRateHz: 3_200_000
            )) {
                _ = try multiSliceStressSet(sliceCount: 2, sampleRateHz: 3_200_000.5)
            }
            try expectMultiSliceStressError(.liveDemodulatorLimitExceeded(maximum: 2)) {
                try MultiSliceCapacity(otherLiveDemodulatorCount: 1).validate(
                    sliceCount: 2,
                    sampleRateHz: 2_048_000
                )
            }
        }
    ]
}
