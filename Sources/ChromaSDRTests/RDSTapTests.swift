import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import CryptoKit
import Foundation

private let rdsTapPI: UInt16 = 0x4A31
private let rdsTapPreamble: [UInt8] = [0, 1, 1, 0, 1, 0, 0, 1]
private let rdsTapTrailer: [UInt8] = [1, 0, 1]

// Independent fixture encoder: a shift-register CRC and direct differential
// baseband modulation, with no production RDS group or block helpers.
private func rdsTapCRC(_ information: UInt16) -> UInt16 {
    var crc: UInt16 = 0
    for bitIndex in stride(from: 15, through: 0, by: -1) {
        let bit = (information >> UInt16(bitIndex)) & 1
        let feedback = ((crc >> 9) & 1) ^ bit
        crc = (crc << 1) & 0x3FF
        if feedback != 0 { crc ^= 0x1B9 }
    }
    return crc
}

private func rdsTapBlock(_ information: UInt16, offset: UInt16) -> [UInt8] {
    let word = (UInt32(information) << 10) | UInt32(rdsTapCRC(information) ^ offset)
    return (0..<26).map { UInt8((word >> UInt32(25 - $0)) & 1) }
}

private func rdsTapText(_ text: String, count: Int) -> [UInt8] {
    let bytes = Array(text.utf8.prefix(count))
    return bytes + [UInt8](repeating: 0x20, count: count - bytes.count)
}

private func rdsTapPS(_ text: String, blockB: UInt16) -> [UInt8] {
    let bytes = rdsTapText(text, count: 2)
    let information: [UInt16] = [rdsTapPI, blockB, 0xE0CD,
        (UInt16(bytes[0]) << 8) | UInt16(bytes[1])]
    let offsets: [UInt16] = [0x0FC, 0x198, 0x168, 0x1B4]
    return information.enumerated().flatMap { rdsTapBlock($0.element, offset: offsets[$0.offset]) }
}

private func rdsTapRT(_ text: String, segment: Int) -> [UInt8] {
    let bytes = rdsTapText(text, count: 2)
    let b: UInt16 = 0x2CA0 | UInt16(segment)
    let information: [UInt16] = [rdsTapPI, b, rdsTapPI,
        (UInt16(bytes[0]) << 8) | UInt16(bytes[1])]
    let offsets: [UInt16] = [0x0FC, 0x198, 0x350, 0x1B4]
    return information.enumerated().flatMap { rdsTapBlock($0.element, offset: offsets[$0.offset]) }
}

private func rdsTapBits(repetitions: Int = 3) -> [UInt8] {
    var bits = rdsTapPreamble
    for _ in 0..<repetitions {
        // TP=1, PTY=5, TA=1, M/S=0, PS address 0...3.
        let psBlockB: [UInt16] = [0x04B4, 0x04B1, 0x04B2, 0x04B7]
        for segment in 0..<4 {
            let bytes = rdsTapText("RDSTAP", count: 8)
            bits.append(contentsOf: rdsTapPS(
                String(decoding: bytes[(segment * 2)..<(segment * 2 + 2)], as: UTF8.self),
                blockB: psBlockB[segment]
            ))
        }
        let bytes = Array("Native 57 kHz RDS\r".utf8)
        for segment in 0..<(bytes.count / 2) {
            let pair = bytes[(segment * 2)..<(segment * 2 + 2)]
            bits.append(contentsOf: rdsTapRT(String(decoding: pair, as: UTF8.self), segment: segment))
        }
    }
    bits.append(contentsOf: rdsTapTrailer)
    return bits
}

private func rdsTapBaseband(_ bits: [UInt8], sampleRate: Double) -> [Float] {
    var levels = [Double]()
    levels.reserveCapacity(bits.count * 2)
    var state = 1.0
    for bit in bits {
        if bit == 1 { state = -state }
        levels.append(state)
        levels.append(-state)
    }
    let count = Int((Double(levels.count) * sampleRate / (2 * RDSDecoder.symbolRate)).rounded(.down)) + 8
    return (0..<count).map { index in
        let position = Double(index) * 2 * RDSDecoder.symbolRate / sampleRate
        let halfIndex = min(levels.count - 1, max(0, Int(position)))
        return Float(levels[halfIndex])
    }
}

private func rdsTapMultiplex(_ baseband: [Float], sampleRate: Double) -> [Float] {
    baseband.enumerated().map { index, sample in
        let time = Double(index) / sampleRate
        let left = 0.1 * cos(2 * Double.pi * 1_000 * time)
        let right = 0.06 * cos(2 * Double.pi * 3_000 * time)
        let audio = left + right
        let pilot = 0.1 * cos(2 * Double.pi * 19_000 * time)
        let difference = (left - right) * cos(2 * Double.pi * 38_000 * time)
        let rds = 0.08 * Double(sample) * cos(2 * Double.pi * 57_000 * time + 0.4)
        return Float(audio + pilot + difference + rds)
    }
}

func playbackRDSSignal(offsetHz: Double) -> IQBuffer {
    let rate = 384_000.0
    return rdsTapIQ(rdsTapBaseband(rdsTapBits(), sampleRate: rate), sampleRate: rate, offsetHz: offsetHz)
}

private func rdsTapIQ(_ baseband: [Float], sampleRate: Double, centerFrequency: Double = 100_000_000,
                      offsetHz: Double = 0) -> IQBuffer {
    let multiplex = rdsTapMultiplex(baseband, sampleRate: sampleRate)
    var samples = [Float](repeating: 0, count: multiplex.count * 2)
    var phase = 0.0
    for (index, sample) in multiplex.enumerated() {
        phase += 2 * Double.pi * (75_000 * Double(sample) + offsetHz) / sampleRate
        samples[index * 2] = Float(0.5 * cos(phase))
        samples[index * 2 + 1] = Float(0.5 * sin(phase))
    }
    return IQBuffer(samples: samples, sampleRate: sampleRate, centerFrequency: centerFrequency)
}

private func rdsTapChunk(_ input: IQBuffer, start: Int, count: Int) -> IQBuffer {
    IQBuffer(samples: Array(input.samples[(start * 2)..<((start + count) * 2)]),
             sampleRate: input.sampleRate, centerFrequency: input.centerFrequency,
             firstSampleIndex: UInt64(start))
}

private func rdsTapToneAmplitude(_ samples: [Float], frequencyHz: Double) -> Double {
    guard !samples.isEmpty else { return 0 }
    var real = 0.0
    var imaginary = 0.0
    for (index, sample) in samples.enumerated() {
        let angle = 2 * Double.pi * frequencyHz * Double(index) / 48_000
        real += Double(sample) * cos(angle)
        imaginary += Double(sample) * sin(angle)
    }
    return 2 * hypot(real, imaginary) / Double(samples.count)
}

private func expectRDSTapMetadata(_ state: RDSState) throws {
    try expectEqual(state.programmeIdentification, rdsTapPI)
    try expectEqual(state.programmeService, "RDSTAP")
    try expectEqual(state.radiotext, "Native 57 kHz RDS")
    try expectEqual(state.trafficProgramme, true)
    try expectEqual(state.trafficAnnouncement, true)
    try expectEqual(state.musicSpeech, false)
    try expectEqual(state.programmeTypeCode, 5)
    try expect(state.isSynchronized)
    try expect(state.validGroups >= 30, "Groups: \(state.validGroups)")
    try expect(state.validBlocks >= 120, "Blocks: \(state.validBlocks)")
}

// University of Cambridge DSP exercises 13 and 14. Keep the recordings
// external and verify both inputs, including direct test runs without the script.
func rdsCambridgeIQ(path: String, wideband: Bool) throws -> Data {
    let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
    let expectedDigest = wideband
        ? "9fc95dc44a2c026b695ceeb99dc5c7ed62479cd8b39ceab701d28e1a4a5915f1"
        : "fcb91ec09028daa57a04f97aa381565e7f6343b0750f5998dccd6e7b294f32be"
    try expectEqual(data.count, wideband ? 102_498_304 : 38_400_000, "Cambridge IQ byte count")
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    try expectEqual(digest, expectedDigest, "Cambridge IQ SHA-256")
    return data
}

private func replayCambridgeIQ(_ data: Data, chunks: [Int]) throws -> RDSState {
    let demodulator = Demodulator()
    var sawInactiveAnnouncement = false
    try data.withUnsafeBytes { raw in
        let samples = raw.bindMemory(to: Float.self)
        var first = 0
        var chunk = 0
        while first < samples.count / 2 {
            let end = min(first + chunks[chunk % chunks.count], samples.count / 2)
            let input = IQBuffer(
                samples: Array(samples[(first * 2)..<(end * 2)]),
                sampleRate: 240_000, centerFrequency: 96_000_000, firstSampleIndex: UInt64(first)
            )
            _ = demodulator.process(input, mode: .wfm, squelchDBFS: -110)
            let state = demodulator.rdsState
            if let pi = state.programmeIdentification { try expectEqual(pi, 0xC41A) }
            if let ps = state.programmeService { try expectEqual(ps, "BBC Camb") }
            if state.trafficAnnouncement == false { sawInactiveAnnouncement = true }
            first = end
            chunk += 1
        }
    }
    try expect(sawInactiveAnnouncement)
    return demodulator.rdsState
}

private func replaySustainedCambridgeMPX(_ data: Data) throws {
    // Recover the real multiplex once. Resample 240 → 384 kS/s by 8:5 linear
    // interpolation, with the DC term of a 1 kHz tuning offset at 75 kHz deviation.
    let mpx = data.withUnsafeBytes { raw -> [Float] in
        let iq = raw.bindMemory(to: Float.self)
        var phase = [Float](repeating: 0, count: iq.count / 2)
        for i in 1..<phase.count {
            let a = iq[2 * i - 2], b = iq[2 * i - 1]
            let c = iq[2 * i], d = iq[2 * i + 1]
            phase[i] = atan2(d * a - c * b, c * a + d * b)
        }
        return (0..<(phase.count * 8 / 5)).map { i in
            let j = i * 5 / 8
            let fraction = Float(i * 5 % 8) / 8
            let delta = phase[min(j + 1, phase.count - 1)] - phase[j]
            let hertz = (phase[j] + fraction * delta) * (240_000 / (2 * Float.pi))
            return (hertz + 1_000) / 75_000
        }
    }
    let tap = RDSTap()
    for pass in 1...360 {
        for start in stride(from: 0, to: mpx.count, by: 16_384) {
            let end = min(start + 16_384, mpx.count)
            tap.process(Array(mpx[start..<end]), sampleRate: 384_000)
        }
        let state = tap.state
        let age = state.updateAge.group ?? .infinity
        print("RDS \(pass * 20) s  groups \(state.validGroups)  errors \(state.blockErrors)  age \(age) s")
        try expectEqual(state.validGroups, UInt64(pass * 227))
        try expect(state.isSynchronized && age < 0.1)
        try expectEqual(state.programmeIdentification, 0xC41A)
        try expectEqual(state.programmeService, "BBC Camb")
        try expectEqual(state.radiotext, "BBC Radio Cambridgeshire        ...the sound of the county")
    }
}

public func rdsTapTests() -> [TestCase] {
    var tests = [
        TestCase(name: "RDS 57 kHz tap decodes independent complex baseband at 96k and 192k") {
            for rate in [96_000.0, 192_000.0] {
                let tap = RDSTap()
                tap.process(rdsTapMultiplex(rdsTapBaseband(rdsTapBits(), sampleRate: rate), sampleRate: rate),
                            sampleRate: rate)
                try expectRDSTapMetadata(tap.state)
            }
        },
        TestCase(name: "WFM demodulator recovers RDS PI PS RT and preserves stereo at 96k 192k and 384k") {
            for rate in [96_000.0, 192_000.0, 384_000.0] {
                let input = rdsTapIQ(rdsTapBaseband(rdsTapBits(), sampleRate: rate), sampleRate: rate)
                let demodulator = Demodulator()
                guard let audio = demodulator.process(input, mode: .wfm, squelchDBFS: -85) else {
                    throw TestFailure("WFM returned no audio at \(rate) Hz")
                }
                try expectRDSTapMetadata(demodulator.rdsState)
                try expectEqual(audio.channelLayout, .stereo)
                try expect(audio.samples.count.isMultiple(of: 2))
                let left = audio.samples.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? $0.element : nil }
                let right = audio.samples.enumerated().compactMap { !$0.offset.isMultiple(of: 2) ? $0.element : nil }
                let leftAmplitude = rdsTapToneAmplitude(Array(left.dropFirst(5_760)), frequencyHz: 1_000)
                let rightAmplitude = rdsTapToneAmplitude(Array(right.dropFirst(5_760)), frequencyHz: 3_000)
                try expect(leftAmplitude > 0.02, "Left tone at \(rate) Hz: \(leftAmplitude)")
                try expect(rightAmplitude > 0.02, "Right tone at \(rate) Hz: \(rightAmplitude)")
            }
        },
        TestCase(name: "RDS tap retains weak modulation after sustained discriminator DC") {
            let rate = 384_000.0
            let baseband = rdsTapBaseband(rdsTapBits(repetitions: 1), sampleRate: rate)
            let multiplex = rdsTapMultiplex(baseband, sampleRate: rate)
            for offset: Float in [0.5, -0.1] {
                let tap = RDSTap()
                // A large tuning offset accelerates cancellation in unbounded CIC accumulators.
                let block = [Float](repeating: offset, count: 16_381)
                for _ in 0..<128 { tap.process(block, sampleRate: rate) }
                try expectEqual(tap.state.validBlocks, 0)
                try expectEqual(tap.state.blockErrors, 0)
                tap.process(multiplex.map { offset + $0 }, sampleRate: rate)
                try expectEqual(tap.state.programmeIdentification, rdsTapPI)
                try expectEqual(tap.state.programmeService, "RDSTAP")
                try expect(tap.state.isSynchronized)
                try expectEqual(tap.state.validGroups, 13)
                try expectEqual(tap.state.blockErrors, 0)
            }
        },
        TestCase(name: "RDS tap state is invariant across uneven IQ buffers") {
            let rate = 192_000.0
            let input = rdsTapIQ(rdsTapBaseband(rdsTapBits(repetitions: 1), sampleRate: rate), sampleRate: rate)
            let wholeDemodulator = Demodulator()
            guard let whole = wholeDemodulator.process(input, mode: .wfm, squelchDBFS: -85) else {
                throw TestFailure("Whole RDS fixture returned no audio")
            }
            let splitDemodulator = Demodulator()
            var audio: [Float] = []
            var start = 0
            for count in [1_003, 7_777, 20_001, 123_219] {
                let chunk = rdsTapChunk(input, start: start, count: count)
                if let output = splitDemodulator.process(chunk, mode: .wfm, squelchDBFS: -85) {
                    audio.append(contentsOf: output.samples)
                }
                start += count
            }
            if start < input.count {
                if let output = splitDemodulator.process(rdsTapChunk(input, start: start, count: input.count - start),
                                                         mode: .wfm, squelchDBFS: -85) {
                    audio.append(contentsOf: output.samples)
                }
            }
            try expectEqual(splitDemodulator.rdsState, wholeDemodulator.rdsState)
            try expectEqual(audio.count, whole.samples.count)
            try expect(zip(audio, whole.samples).allSatisfy { abs($0 - $1) < 0.000_001 },
                       "Split WFM audio differs from whole-buffer output")
        },
        TestCase(name: "RDS tap does not invent metadata from silence or pilot-only WFM") {
            for rate in [96_000.0, 192_000.0] {
                let input = rdsTapIQ([Float](repeating: 0, count: Int(0.5 * rate)), sampleRate: rate)
                let demodulator = Demodulator()
                _ = demodulator.process(input, mode: .wfm, squelchDBFS: -85)
                try expectEqual(demodulator.rdsState.validGroups, 0)
                try expectEqual(demodulator.rdsState.programmeIdentification, nil)
                try expectEqual(demodulator.rdsState.programmeService, nil)
                try expectEqual(demodulator.rdsState.radiotext, nil)
                try expect(!demodulator.rdsState.isSynchronized)
            }
        },
        TestCase(name: "RDS state resets on retune rate mode gap squelch and explicit reset") {
            let rate = 96_000.0
            let input = rdsTapIQ(rdsTapBaseband(rdsTapBits(repetitions: 2), sampleRate: rate), sampleRate: rate)
            let short = rdsTapChunk(input, start: 0, count: 384)
            let indexedInput = IQBuffer(samples: input.samples, sampleRate: rate,
                                        centerFrequency: input.centerFrequency, firstSampleIndex: 0)
            let demodulator = Demodulator()
            func decode() throws {
                _ = demodulator.process(indexedInput, mode: .wfm, squelchDBFS: -85)
                try expectEqual(demodulator.rdsState.programmeService, "RDSTAP")
            }
            func expectReset(_ event: String) throws {
                try expectEqual(demodulator.rdsState, RDSState(), event)
            }

            try decode()
            _ = demodulator.process(IQBuffer(samples: short.samples, sampleRate: rate,
                                             centerFrequency: input.centerFrequency + 1),
                                    mode: .wfm, squelchDBFS: -85)
            try expectReset("retune")
            try decode()
            _ = demodulator.process(short, mode: .fm, squelchDBFS: -85)
            try expectReset("mode")
            try decode()
            try expect(demodulator.process(short, mode: .wfm, squelchDBFS: 10) == nil)
            try expectReset("squelch")
            try decode()
            _ = demodulator.process(IQBuffer(samples: short.samples, sampleRate: rate,
                                             centerFrequency: input.centerFrequency, firstSampleIndex: 10_000),
                                    mode: .wfm, squelchDBFS: -85)
            try expectReset("gap")
            try decode()
            _ = demodulator.process(IQBuffer(samples: short.samples, sampleRate: rate,
                                             centerFrequency: input.centerFrequency, discontinuity: true),
                                    mode: .wfm, squelchDBFS: -85)
            try expectReset("discontinuity")
            try decode()
            _ = demodulator.process(IQBuffer(samples: short.samples, sampleRate: rate * 2,
                                             centerFrequency: input.centerFrequency),
                                    mode: .wfm, squelchDBFS: -85)
            try expectReset("rate")
            try decode()
            demodulator.reset()
            try expectReset("explicit")
        },
        TestCase(name: "receiver processor publishes selected WFM RDS state") {
            let rate = 192_000.0
            let slice = VFOSliceConfiguration(centerFrequencyHz: 100_000_000, mode: .wfm, squelchDBFS: -85)
            let set = try VFOSet(slices: [slice], selectedSliceID: slice.id,
                                 receiverCenterFrequencyHz: 100_000_000, sampleRateHz: rate)
            let processor = try ReceiverProcessor(set, fftSize: 512)
            await processor.configure(mode: .wfm, squelchDBFS: -85, audioEnabled: false, volume: 0)
            let input = rdsTapIQ(rdsTapBaseband(rdsTapBits(), sampleRate: rate), sampleRate: rate)
            let snapshot = try await processor.process(input)
            try expectRDSTapMetadata(snapshot.rdsState)
        },
        TestCase(name: "receiver hides stale RDS and stereo on paused stream retunes and rejects late snapshots") {
            let rate = 192_000.0
            var slice = VFOSliceConfiguration(centerFrequencyHz: 100_000_000, mode: .wfm)
            var inactive = VFOSliceConfiguration(centerFrequencyHz: slice.centerFrequencyHz, mode: .wfm)
            let tuned = try VFOSet(slices: [slice, inactive], selectedSliceID: slice.id,
                                   receiverCenterFrequencyHz: slice.centerFrequencyHz, sampleRateHz: rate)
            let processor = try ReceiverProcessor(tuned, fftSize: 512)
            await processor.configure(mode: .wfm, squelchDBFS: -85, audioEnabled: false, volume: 0)
            let input = rdsTapIQ(rdsTapBaseband(rdsTapBits(), sampleRate: rate), sampleRate: rate)
            let first = try await processor.process(input)
            let short = IQBuffer(samples: Array(input.samples.prefix(1024)), sampleRate: rate,
                                 centerFrequency: input.centerFrequency)
            let slower = try VFOSet(slices: tuned.slices, selectedSliceID: slice.id,
                                    receiverCenterFrequencyHz: slice.centerFrequencyHz, sampleRateHz: rate / 2)
            var status = BroadcastStatus()
            status.publish(first, for: slower)
            try expect(status.rds == nil && !status.stereo.isLocked)
            status.publish(first, for: slower, remoteSampleRateHz: rate)
            try expect(status.rds?.isSynchronized == true)
            status.publish(first, for: tuned)
            try expect(status.stereo.isLocked && status.rds?.isSynchronized == true)

            var editedStatus = status
            var edited = tuned
            inactive.centerFrequencyHz += 10_000
            try edited.update(inactive)
            slice.squelchDBFS = -75
            try edited.update(slice)
            editedStatus.retune(from: tuned, to: edited)
            try expectEqual(editedStatus.rds, first.rdsState)
            try expect(editedStatus.stereo.isLocked)

            // A coalesced selection round trip must retain the continuously tuned slice.
            var switched = tuned
            try switched.select(id: inactive.id)
            status.retune(from: tuned, to: switched)
            status.retune(from: switched, to: tuned)
            status.publish(first, for: tuned)
            try expect(status.rds == nil && !status.stereo.isLocked)
            _ = try await processor.applyVFOSet(tuned, audioEnabled: false, volume: 0,
                                                 tuningRevision: status.tuningRevision)
            let retained = try await processor.process(short)
            status.publish(retained, for: tuned)
            try expect(status.stereo.isLocked && status.rds?.isSynchronized == true)

            // No new I/Q between A → B → A. A delayed publication still belongs to the first A.
            var away = tuned
            slice.centerFrequencyHz += 40_000
            try away.update(slice)
            status.retune(from: tuned, to: away)
            try expect(status.rds == nil && !status.stereo.isLocked)
            status.retune(from: away, to: tuned)
            status.publish(retained, for: tuned)
            try expect(status.rds == nil && !status.stereo.isLocked)

            _ = try await processor.applyVFOSet(tuned, audioEnabled: false, volume: 0,
                                                 tuningRevision: status.tuningRevision)
            status.publish(try await processor.process(short), for: tuned)
            try expect(status.rds?.validGroups == 0 && !status.stereo.isLocked)

            // The other VFO stayed on the station and kept its history through the retune.
            status.retune(from: tuned, to: switched)
            try expect(status.rds == nil && !status.stereo.isLocked)
            _ = try await processor.applyVFOSet(switched, audioEnabled: false, volume: 0,
                                                 tuningRevision: status.tuningRevision)
            status.publish(try await processor.process(short), for: switched)
            try expect(status.rds?.isSynchronized == true && status.stereo.isLocked)

            status.retune(from: switched, to: tuned)
            _ = try await processor.applyVFOSet(tuned, audioEnabled: false, volume: 0,
                                                 tuningRevision: status.tuningRevision)
            let fresh = try await processor.process(input)
            status.publish(fresh, for: tuned)
            try expect(status.stereo.isLocked && status.rds?.isSynchronized == true)

            // A correction-PPM change can reset reception with an identical VFO set.
            status.retune(from: tuned, to: tuned, receiverRetuned: true)
            status.publish(fresh, for: tuned)
            try expect(status.rds == nil && !status.stereo.isLocked)
        },
        TestCase(name: "RDS tap handles offset WFM slices at 2.048 MS/s without invalid indexing") {
            let rate = 2_048_000.0
            let centerFrequency = 100_000_000.0
            let tunedFrequency = centerFrequency + 555_008
            let count = 4_096
            var samples = [Float](repeating: 0, count: count * 2)
            for index in 0..<count {
                let time = Double(index) / rate
                let phase = 2 * Double.pi * (tunedFrequency - centerFrequency) * time
                samples[index * 2] = Float(0.5 * cos(phase))
                samples[index * 2 + 1] = Float(0.5 * sin(phase))
            }
            let input = IQBuffer(samples: samples, sampleRate: rate, centerFrequency: centerFrequency)
            let demodulator = Demodulator()
            guard let audio = demodulator.process(input, mode: .wfm, squelchDBFS: -85,
                                                   tunedFrequencyHz: tunedFrequency) else {
                throw TestFailure("Offset high-rate WFM returned no audio")
            }
            try expectEqual(audio.channelLayout, .stereo)
            try expect(audio.samples.count.isMultiple(of: 2))
            try expectEqual(demodulator.rdsState.validGroups, 0)
        }
    ]
    if let path = ProcessInfo.processInfo.environment["CHROMASDR_RDS_CAMBRIDGE_IQ"] {
        tests.append(TestCase(name: "RDS Cambridge 96 MHz IQ recovers all groups and traffic flag change") {
            let data = try rdsCambridgeIQ(path: path, wideband: false)
            let state = try replayCambridgeIQ(data, chunks: [16_384])
            let split = try replayCambridgeIQ(data, chunks: [1_003, 7_777, 20_001, 123_219])
            try expectEqual(split, state)
            try expect(state.isSynchronized)
            try expectEqual(state.validGroups, 227)
            try expectEqual(state.correctedGroups, 0)
            try expectEqual(state.correctedBlocks, 0)
            try expectEqual(state.blockErrors, 0)
            try expectEqual(state.programmeIdentification, 0xC41A)
            try expectEqual(state.programmeService, "BBC Camb")
            try expectEqual(state.radiotext, "BBC Radio Cambridgeshire        ...the sound of the county")
            try expectEqual(state.trafficProgramme, true)
            try expectEqual(state.trafficAnnouncement, true)
            try expectEqual(state.musicSpeech, true)
            try expectEqual(state.programmeTypeCode, 9)
        })
    }
    if ProcessInfo.processInfo.environment["CHROMASDR_RDS_SUSTAINED"] == "1" {
        tests.append(TestCase(name: "RDS Cambridge sustained replay checks two hours at 384 kS/s") {
            guard let path = ProcessInfo.processInfo.environment["CHROMASDR_RDS_CAMBRIDGE_IQ"] else {
                throw TestFailure("Set CHROMASDR_RDS_CAMBRIDGE_IQ or use scripts/rds-broadcast.sh")
            }
            try replaySustainedCambridgeMPX(rdsCambridgeIQ(path: path, wideband: false))
        })
    }
    return tests
}
