import ChromaSDRCore
import Foundation

private func standardOFDMGrid() -> OFDMGrid {
    let data = Array((-26)...(-22))
        + Array((-20)...(-8))
        + Array((-6)...(-1))
        + Array(1...6)
        + Array(8...20)
        + Array(22...26)
    return OFDMGrid(
        configuration: OFDMConfiguration(
            fftSize: 64,
            cyclicPrefixLength: 16,
            sampleRateHz: 20_000_000
        ),
        pilotSubcarriers: [-21, -7, 7, 21],
        dataSubcarriers: data
    )
}

private func smallOFDMGrid() -> OFDMGrid {
    OFDMGrid(
        configuration: OFDMConfiguration(
            fftSize: 16,
            cyclicPrefixLength: 4,
            sampleRateHz: 16_000_000
        ),
        pilotSubcarriers: [-2, 2],
        dataSubcarriers: [-1, 1]
    )
}

private func demapperOFDMGrid() -> OFDMGrid {
    OFDMGrid(
        configuration: OFDMConfiguration(
            fftSize: 16,
            cyclicPrefixLength: 4,
            sampleRateHz: 16_000_000
        ),
        pilotSubcarriers: [-2, 2],
        dataSubcarriers: [1]
    )
}

private func ofdmBody(fftSize: Int, seed: Int = 0) -> [Float] {
    var samples = [Float](repeating: 0, count: fftSize * 2)
    for index in 0..<fftSize {
        samples[index * 2] = Float((index * 7 + seed) % 19 - 9) / 10
        samples[index * 2 + 1] = Float((index * 11 + seed * 3) % 23 - 11) / 10
    }
    return samples
}

private func addCyclicPrefix(_ body: [Float], length: Int) -> [Float] {
    let prefixStart = body.count - length * 2
    return Array(body[prefixStart..<body.count]) + body
}

private func ofdmTone(fftSize: Int, bin: Int, amplitude: Float, phase: Double = 0) -> [Float] {
    var samples = [Float](repeating: 0, count: fftSize * 2)
    for index in 0..<fftSize {
        let angle = 2 * Double.pi * Double(bin * index) / Double(fftSize) + phase
        samples[index * 2] = amplitude * Float(cos(angle))
        samples[index * 2 + 1] = amplitude * Float(sin(angle))
    }
    return samples
}

private func expectOFDMError(_ body: () throws -> Void) throws {
    do {
        try body()
    } catch is OFDMError {
        return
    }
    throw TestFailure("Expected an OFDMError")
}

private func expectComplexNear(
    _ values: [Float],
    bin: Int,
    real: Double,
    imaginary: Double,
    tolerance: Double = 1e-5
) throws {
    try expectNear(Double(values[bin * 2]), real, tolerance: tolerance)
    try expectNear(Double(values[bin * 2 + 1]), imaginary, tolerance: tolerance)
}

private func complexMultiply(
    _ left: (real: Float, imaginary: Float),
    _ right: (real: Float, imaginary: Float)
) -> (real: Float, imaginary: Float) {
    (
        left.real * right.real - left.imaginary * right.imaginary,
        left.real * right.imaginary + left.imaginary * right.real
    )
}

private func setOFDMBin(
    _ values: inout [Float],
    fftSize: Int,
    subcarrier: Int,
    _ value: (real: Float, imaginary: Float)
) {
    let bin = subcarrier < 0 ? subcarrier + fftSize : subcarrier
    values[bin * 2] = value.real
    values[bin * 2 + 1] = value.imaginary
}

private func smallGridReceivedSymbol(phase: Double = 0) -> [Float] {
    let grid = smallOFDMGrid()
    var values = [Float](repeating: 0, count: grid.configuration.fftSize * 2)
    let rotation = (real: Float(cos(phase)), imaginary: Float(sin(phase)))
    let pilots: [(real: Float, imaginary: Float)] = [(1, 0), (0, 1)]
    let data: [(real: Float, imaginary: Float)] = [(0.5, -0.25), (-0.75, 0.4)]
    for (subcarrier, pilot) in zip(grid.pilotSubcarriers, pilots) {
        let channel = (real: Float(3 + subcarrier), imaginary: Float(1))
        setOFDMBin(
            &values,
            fftSize: grid.configuration.fftSize,
            subcarrier: subcarrier,
            complexMultiply(complexMultiply(channel, pilot), rotation)
        )
    }
    for (subcarrier, symbol) in zip(grid.dataSubcarriers, data) {
        let channel = (real: Float(3 + subcarrier), imaginary: Float(1))
        setOFDMBin(
            &values,
            fftSize: grid.configuration.fftSize,
            subcarrier: subcarrier,
            complexMultiply(complexMultiply(channel, symbol), rotation)
        )
    }
    return values
}

private func demapperAxisLevels(_ modulation: OFDMModulation) -> [Double] {
    switch modulation {
    case .bpsk:
        return [-1, 1]
    case .qpsk:
        let scale = 1 / sqrt(2.0)
        return [-scale, scale]
    case .qam16:
        let scale = 1 / sqrt(10.0)
        return [-3 * scale, -scale, scale, 3 * scale]
    case .qam64:
        let scale = 1 / sqrt(42.0)
        return [
            -7 * scale, -5 * scale, -3 * scale, -scale,
            scale, 3 * scale, 5 * scale, 7 * scale,
        ]
    }
}

private func demapperGrayCodes(_ modulation: OFDMModulation) -> [Int] {
    switch modulation {
    case .bpsk, .qpsk:
        return [0, 1]
    case .qam16:
        return [0, 1, 3, 2]
    case .qam64:
        return [0, 1, 3, 2, 6, 7, 5, 4]
    }
}

private func demapperPoint(
    bits: [Int],
    modulation: OFDMModulation
) -> (real: Double, imaginary: Double) {
    let bitsPerAxis: Int
    switch modulation {
    case .bpsk, .qpsk:
        bitsPerAxis = 1
    case .qam16:
        bitsPerAxis = 2
    case .qam64:
        bitsPerAxis = 3
    }
    let levels = demapperAxisLevels(modulation)
    let grayCodes = demapperGrayCodes(modulation)

    func level(for axisBits: [Int]) -> Double {
        var code = 0
        for bit in axisBits {
            code = (code << 1) | bit
        }
        guard let index = grayCodes.firstIndex(of: code) else { return 0 }
        return levels[index]
    }

    let realBits = Array(bits.prefix(bitsPerAxis))
    let real = level(for: realBits)
    guard modulation != .bpsk else { return (real, 0) }
    let imaginaryBits = Array(bits.dropFirst(bitsPerAxis))
    return (real, level(for: imaginaryBits))
}

private func runDemapperCase(_ modulation: OFDMModulation) throws {
    let grid = demapperOFDMGrid()
    let demapper = try OFDMSoftDemapper(grid: grid)
    let bitCount = modulation.bitsPerSubcarrier
    let patternCount = 1 << bitCount
    let noiseVariance: Float = 1e-4

    for pattern in 0..<patternCount {
        let bits = (0..<bitCount).map { (pattern >> (bitCount - 1 - $0)) & 1 }
        let point = demapperPoint(bits: bits, modulation: modulation)
        var equalized = [Float](repeating: 0, count: grid.configuration.fftSize * 2)
        equalized[2] = Float(point.real)
        equalized[3] = Float(point.imaginary)
        let result = try demapper.demap(
            equalized: equalized,
            modulation: modulation,
            noiseVariance: noiseVariance
        )
        try expectEqual(result.logLikelihoodRatios.count, bitCount)
        try expectEqual(result.carriers.count, 1)
        let carrier = result.carriers[0]
        try expectEqual(carrier.subcarrier, 1)
        try expectEqual(carrier.noiseVariance, noiseVariance)
            let signalPower = point.real * point.real + point.imaginary * point.imaginary
            let expectedSNR = 10 * log10(signalPower / Double(noiseVariance))
            try expectNear(Double(carrier.snrDB), expectedSNR, tolerance: 1e-4)
            try expect(
                carrier.evmPercent < 0.001,
                "Expected near-zero EVM for an exact constellation point: pattern=\(pattern), point=\(point), evm=\(carrier.evmPercent)"
            )
        for (bit, llr) in zip(bits, carrier.logLikelihoodRatios) {
            if bit == 0 {
                try expect(llr > 0, "Bit zero should have a positive LLR")
            } else {
                try expect(llr < 0, "Bit one should have a negative LLR")
            }
        }
    }
}

public func ofdmTests() -> [TestCase] {
    [
        TestCase(name: "OFDMA separates allocations with independent channel phases and rejects overlap") {
            let grid = smallOFDMGrid()
            let receiver = try OFDMReceiver(grid: grid)
            var body = [Float](repeating: 0, count: 32)
            for (bin, phase) in [(-2, 0.0), (-1, 0.0), (2, Double.pi / 2), (1, -Double.pi / 2)] {
                let tone = ofdmTone(fftSize: 16, bin: bin, amplitude: 0.2, phase: phase)
                for index in tone.indices { body[index] += tone[index] }
            }
            guard let symbol = try receiver.process(addCyclicPrefix(body, length: 4)).first else {
                throw TestFailure("Missing OFDMA symbol")
            }
            func allocation(_ id: Int, side: Int) -> OFDMAAllocation {
                let subgrid = OFDMGrid(configuration: grid.configuration, pilotSubcarriers: [2 * side],
                                       dataSubcarriers: [side])
                return OFDMAAllocation(id: id, grid: subgrid, pilotSymbols: [1, 0], modulation: .bpsk, noiseVariance: 0.01)
            }
            let left = allocation(1, side: -1)
            let right = allocation(2, side: 1)
            let result = try OFDMAReceiver.demap(symbol, allocations: [left, right])
            try expectEqual(result.count, 2)
            try expect((result[1]?.logLikelihoodRatios.first ?? 0) < 0)
            try expect((result[2]?.logLikelihoodRatios.first ?? 0) > 0)
            try expectOFDMError { _ = try OFDMAReceiver.demap(symbol, allocations: [left, allocation(2, side: -1)]) }
            try expectOFDMError { _ = try OFDMAReceiver.demap(symbol, allocations: [left, allocation(1, side: 1)]) }
        },
        TestCase(name: "20 MS/s OFDM stream discards partial symbols on gaps and retunes") {
            let receiver = try OFDMReceiver(grid: standardOFDMGrid())
            func input(_ index: UInt64, _ count: Int, center: Double = 2.4e9) -> IQBuffer {
                IQBuffer(samples: Array(repeating: 0, count: count * 2), sampleRate: 20e6,
                         centerFrequency: center, firstSampleIndex: index)
            }
            try expectEqual(try receiver.process(input(0, 40)).count, 0)
            try expectEqual(try receiver.process(input(40, 40)).first?.frame.discontinuity, false)
            try expectEqual(try receiver.process(input(80, 40)).count, 0)
            try expectEqual(try receiver.process(input(200, 40)).count, 0)
            try expectEqual(try receiver.process(input(240, 40)).first?.frame.discontinuity, true)
            try expectEqual(try receiver.process(input(280, 80, center: 2.41e9)).first?.frame.discontinuity, true)
        },
        TestCase(name: "OFDM configuration and grid validate physical and carrier roles") {
            let grid = standardOFDMGrid()
            try grid.configuration.validate()
            try grid.validate()
            try expectNear(grid.subcarrierSpacingHz, 312_500, tolerance: 1e-9)
            try expectEqual(grid.configuration.symbolSampleCount, 80)
            try expectEqual(grid.fftBin(for: -1), 63)
            try expectEqual(grid.fftBin(for: 7), 7)
            try expectEqual(grid.fftBin(for: 32), nil)
            try expectNear(grid.frequencyHz(for: -21) ?? .nan, -6_562_500, tolerance: 1e-6)

            let invalidConfigurations = [
                OFDMConfiguration(fftSize: 0, cyclicPrefixLength: 0, sampleRateHz: 1),
                OFDMConfiguration(fftSize: 63, cyclicPrefixLength: 16, sampleRateHz: 1),
                OFDMConfiguration(fftSize: 64, cyclicPrefixLength: -1, sampleRateHz: 1),
                OFDMConfiguration(fftSize: 64, cyclicPrefixLength: 64, sampleRateHz: 1),
                OFDMConfiguration(fftSize: 64, cyclicPrefixLength: 16, sampleRateHz: 0),
                OFDMConfiguration(fftSize: 64, cyclicPrefixLength: 16, sampleRateHz: .nan),
            ]
            for configuration in invalidConfigurations {
                try expectOFDMError { try configuration.validate() }
            }

            let invalidGrids = [
                OFDMGrid(configuration: grid.configuration, pilotSubcarriers: [], dataSubcarriers: [1]),
                OFDMGrid(configuration: grid.configuration, pilotSubcarriers: [1], dataSubcarriers: []),
                OFDMGrid(configuration: grid.configuration, pilotSubcarriers: [1], dataSubcarriers: [1]),
                OFDMGrid(configuration: grid.configuration, pilotSubcarriers: [1], dataSubcarriers: [1, 1]),
                OFDMGrid(configuration: grid.configuration, pilotSubcarriers: [32], dataSubcarriers: [1]),
            ]
            for invalidGrid in invalidGrids {
                try expectOFDMError { try invalidGrid.validate() }
            }
        },
        TestCase(name: "OFDM cyclic-prefix framer removes the prefix and reports timing") {
            let configuration = OFDMConfiguration(fftSize: 8, cyclicPrefixLength: 3, sampleRateHz: 8_000)
            let framer = try OFDMCyclicPrefixFramer(configuration: configuration)
            let firstBody = ofdmBody(fftSize: 8, seed: 1)
            let secondBody = ofdmBody(fftSize: 8, seed: 2)
            let input = addCyclicPrefix(firstBody, length: 3)
                + addCyclicPrefix(secondBody, length: 3)
            let batch = try framer.process(input)

            try expectEqual(batch.symbols.count, 2)
            try expect(!batch.discontinuity)
            try expectEqual(batch.symbols[0].samples, firstBody)
            try expectEqual(batch.symbols[0].symbolIndex, 0)
            try expectEqual(batch.symbols[0].cyclicPrefixStartSampleIndex, 0)
            try expectEqual(batch.symbols[0].bodyStartSampleIndex, 3)
            try expectEqual(batch.symbols[1].samples, secondBody)
            try expectEqual(batch.symbols[1].cyclicPrefixStartSampleIndex, 11)
            try expectEqual(batch.symbols[1].bodyStartSampleIndex, 14)
        },
        TestCase(name: "OFDM cyclic-prefix framing is chunk invariant and reports discontinuities") {
            let configuration = OFDMConfiguration(fftSize: 8, cyclicPrefixLength: 3, sampleRateHz: 8_000)
            let firstBody = ofdmBody(fftSize: 8, seed: 3)
            let secondBody = ofdmBody(fftSize: 8, seed: 4)
            let symbol = addCyclicPrefix(firstBody, length: 3)
            let input = symbol + addCyclicPrefix(secondBody, length: 3)
            let whole = try OFDMCyclicPrefixFramer(configuration: configuration).process(input)

            let splitFramer = try OFDMCyclicPrefixFramer(configuration: configuration)
            var splitSymbols: [OFDMSymbolFrame] = []
            var offset = 0
            for complexCount in [1, 2, 4, 3, 7, 9] {
                let end = min(offset + complexCount, input.count / 2)
                let chunk = Array(input[(offset * 2)..<(end * 2)])
                splitSymbols.append(contentsOf: try splitFramer.process(chunk).symbols)
                offset = end
                if offset == input.count / 2 { break }
            }
            try expectEqual(splitSymbols, whole.symbols)

            let discontinuousFramer = try OFDMCyclicPrefixFramer(configuration: configuration)
            let partial = Array(symbol.prefix(10))
            _ = try discontinuousFramer.process(partial)
            let batch = try discontinuousFramer.process(symbol, discontinuity: true)
            try expectEqual(batch.discardedBufferedSampleCount, 5)
            try expect(batch.discontinuity)
            try expectEqual(batch.symbols.count, 1)
            try expect(batch.symbols[0].discontinuity)
            try expectEqual(batch.symbols[0].samples, firstBody)
            try expectEqual(batch.symbols[0].cyclicPrefixStartSampleIndex, 5)
        },
        TestCase(name: "OFDM FFT preserves tone sign and applies one-over-N scaling") {
            let fftSize = 16
            let fft = try OFDMFFT(fftSize: fftSize)
            let phase = 0.37
            let transformed = try fft.forward(ofdmTone(fftSize: fftSize, bin: 3, amplitude: 0.5, phase: phase))
            try expectComplexNear(
                transformed,
                bin: 3,
                real: 0.5 * cos(phase),
                imaginary: 0.5 * sin(phase),
                tolerance: 1e-6
            )
            try expectComplexNear(transformed, bin: 13, real: 0, imaginary: 0, tolerance: 1e-6)
            try expectComplexNear(transformed, bin: 0, real: 0, imaginary: 0, tolerance: 1e-6)

            var impulse = [Float](repeating: 0, count: fftSize * 2)
            impulse[0] = 1
            let impulseSpectrum = try fft.forward(impulse)
            for bin in 0..<fftSize {
                let magnitude = sqrt(
                    Double(impulseSpectrum[bin * 2]) * Double(impulseSpectrum[bin * 2])
                        + Double(impulseSpectrum[bin * 2 + 1]) * Double(impulseSpectrum[bin * 2 + 1])
                )
                try expectNear(magnitude, 1.0 / Double(fftSize), tolerance: 1e-7)
            }

            var constant = [Float](repeating: 0, count: fftSize * 2)
            for index in 0..<fftSize {
                constant[index * 2] = 0.25
                constant[index * 2 + 1] = -0.5
            }
            let constantSpectrum = try fft.forward(constant)
            try expectComplexNear(constantSpectrum, bin: 0, real: 0.25, imaginary: -0.5, tolerance: 1e-7)
        },
        TestCase(name: "OFDM pilot estimate interpolates and equalizes the channel") {
            let grid = smallOFDMGrid()
            let equalizer = try OFDMPilotEqualizer(grid: grid)
            let pilots: [Float] = [1, 0, 0, 1]
            let received = smallGridReceivedSymbol()
            let channel = try equalizer.estimateChannel(received: received, pilotSymbols: pilots)
            try expectEqual(channel.validPilotCount, 2)
            try expectComplexNear(channel.values, bin: 14, real: 1, imaginary: 1, tolerance: 1e-6)
            try expectComplexNear(channel.values, bin: 2, real: 5, imaginary: 1, tolerance: 1e-6)
            try expectComplexNear(channel.values, bin: 15, real: 2, imaginary: 1, tolerance: 1e-6)
            try expectComplexNear(channel.values, bin: 1, real: 4, imaginary: 1, tolerance: 1e-6)

            let equalized = try equalizer.equalize(
                received: received,
                channel: channel,
                pilotSymbols: pilots,
                regularization: 1e-8
            )
            try expectNear(Double(equalized.commonPhaseRadians), 0, tolerance: 1e-6)
            try expectComplexNear(equalized.values, bin: 15, real: 0.5, imaginary: -0.25, tolerance: 1e-5)
            try expectComplexNear(equalized.values, bin: 1, real: -0.75, imaginary: 0.4, tolerance: 1e-5)
        },
        TestCase(name: "OFDM pilot interpolation crosses DC, clamps both edges and skips muted pilots") {
            let grid = OFDMGrid(configuration: smallOFDMGrid().configuration,
                                pilotSubcarriers: [4, -4, 0, 2], dataSubcarriers: [-2, 1])
            let equalizer = try OFDMPilotEqualizer(grid: grid)
            var received = [Float](repeating: 0, count: 32)
            for k in grid.pilotSubcarriers {
                setOFDMBin(&received, fftSize: 16, subcarrier: k, (Float(k + 5), Float(2 - k)))
            }
            let channel = try equalizer.estimateChannel(received: received, pilotSymbols: [1,0, 1,0, 0,0, 1,0])
            try expectEqual(channel.validPilotCount, 3)
            for k in -8..<8 {
                let clamped = Double(max(-4, min(4, k)))
                try expectComplexNear(channel.values, bin: (16 + k) % 16, real: 5 + clamped, imaginary: 2 - clamped)
            }
        },
        TestCase(name: "OFDM equalizer removes common phase using current pilots") {
            let equalizer = try OFDMPilotEqualizer(grid: smallOFDMGrid())
            let pilots: [Float] = [1, 0, 0, 1]
            let channel = try equalizer.estimateChannel(
                received: smallGridReceivedSymbol(),
                pilotSymbols: pilots
            )
            let phase = 0.61
            let equalized = try equalizer.equalize(
                received: smallGridReceivedSymbol(phase: phase),
                channel: channel,
                pilotSymbols: pilots,
                regularization: 1e-8
            )
            try expectNear(Double(equalized.commonPhaseRadians), phase, tolerance: 1e-5)
            try expectComplexNear(equalized.values, bin: 15, real: 0.5, imaginary: -0.25, tolerance: 1e-5)
            try expectComplexNear(equalized.values, bin: 1, real: -0.75, imaginary: 0.4, tolerance: 1e-5)
        },
        TestCase(name: "OFDM pilot estimation rejects zero and invalid pilots safely") {
            let equalizer = try OFDMPilotEqualizer(grid: smallOFDMGrid())
            let received = smallGridReceivedSymbol()
            let pilots: [Float] = [1, 0, 0, 1]
            try expectOFDMError {
                _ = try equalizer.estimateChannel(
                    received: received,
                    pilotSymbols: [0, 0, 0, 0]
                )
            }
            try expectOFDMError {
                _ = try equalizer.estimateChannel(
                    received: [Float](repeating: 0, count: 32),
                    pilotSymbols: pilots
                )
            }
            try expectOFDMError {
                _ = try equalizer.estimateChannel(received: received, pilotSymbols: [1, 0])
            }
            var nonfiniteReceived = received
            nonfiniteReceived[0] = .nan
            try expectOFDMError {
                _ = try equalizer.estimateChannel(received: nonfiniteReceived, pilotSymbols: pilots)
            }
            let channel = try equalizer.estimateChannel(
                received: received,
                pilotSymbols: [0, 0, 0, 1]
            )
            try expectEqual(channel.validPilotCount, 1)
            try expectOFDMError {
                _ = try equalizer.equalize(received: received, channel: channel, pilotSymbols: [0, 0, 0, 0])
            }
            try expectOFDMError {
                _ = try equalizer.equalize(received: Array(repeating: 0, count: 32), channel: channel, pilotSymbols: pilots)
            }
            try expectOFDMError {
                _ = try equalizer.equalize(
                    received: received,
                    channel: channel,
                    pilotSymbols: pilots,
                    regularization: .nan
                )
            }
        },
        TestCase(name: "BPSK soft demapper returns signed LLRs and carrier quality") {
            try runDemapperCase(.bpsk)
        },
        TestCase(name: "QPSK soft demapper returns Gray-ordered LLRs and carrier quality") {
            try runDemapperCase(.qpsk)
        },
        TestCase(name: "16-QAM soft demapper returns Gray-ordered LLRs and carrier quality") {
            try runDemapperCase(.qam16)
        },
        TestCase(name: "64-QAM soft demapper returns Gray-ordered LLRs and carrier quality") {
            try runDemapperCase(.qam64)
        },
        TestCase(name: "OFDM soft demapper handles zero energy and rejects invalid input") {
            let demapper = try OFDMSoftDemapper(grid: demapperOFDMGrid())
            let zero = try demapper.demap(
                equalized: [Float](repeating: 0, count: 32),
                modulation: .bpsk,
                noiseVariance: 0.01
            )
            try expectEqual(zero.logLikelihoodRatios[0], 0)
            try expectEqual(zero.carriers[0].snrDB, -.infinity)
            try expectEqual(zero.carriers[0].evmPercent, .infinity)
            try expectOFDMError {
                _ = try demapper.demap(equalized: [0, 0], modulation: .qpsk, noiseVariance: 0.01)
            }
            var nonfinite = [Float](repeating: 0, count: 32)
            nonfinite[2] = .infinity
            try expectOFDMError {
                _ = try demapper.demap(equalized: nonfinite, modulation: .qpsk, noiseVariance: 0.01)
            }
            for noiseVariance: Float in [0, -1, .nan, .infinity] {
                try expectOFDMError {
                    _ = try demapper.demap(
                        equalized: [Float](repeating: 0, count: 32),
                        modulation: .qpsk,
                        noiseVariance: noiseVariance
                    )
                }
            }
        },
        TestCase(name: "OFDM likelihoods remain finite and signed on extreme inputs") {
            let demapper = try OFDMSoftDemapper(grid: demapperOFDMGrid())
            var bins = [Float](repeating: 0, count: 32)
            bins[2] = .greatestFiniteMagnitude
            bins[3] = -.greatestFiniteMagnitude
            for mode in OFDMModulation.allCases {
                let result = try demapper.demap(equalized: bins, modulation: mode, noiseVariance: .leastNormalMagnitude)
                let llrs = result.logLikelihoodRatios
                try expect(llrs.allSatisfy { $0.isFinite })
                try expectEqual(llrs[0], -.greatestFiniteMagnitude)
                if mode != .bpsk { try expectEqual(llrs[llrs.count / 2], .greatestFiniteMagnitude) }
            }
        },
        TestCase(name: "OFDM receiver output is invariant across chunk boundaries") {
            let grid = OFDMGrid(
                configuration: OFDMConfiguration(fftSize: 8, cyclicPrefixLength: 3, sampleRateHz: 8_000),
                pilotSubcarriers: [-1, 1],
                dataSubcarriers: [2]
            )
            let first = addCyclicPrefix(ofdmBody(fftSize: 8, seed: 5), length: 3)
            let second = addCyclicPrefix(ofdmBody(fftSize: 8, seed: 6), length: 3)
            let input = first + second
            let whole = try OFDMReceiver(grid: grid).process(input)
            let splitReceiver = try OFDMReceiver(grid: grid)
            var split: [OFDMFFTSymbol] = []
            var offset = 0
            for complexCount in [1, 1, 2, 5, 3, 10] {
                let end = min(offset + complexCount, input.count / 2)
                split.append(contentsOf: try splitReceiver.process(
                    Array(input[(offset * 2)..<(end * 2)])
                ))
                offset = end
                if offset == input.count / 2 { break }
            }
            try expectEqual(split, whole)
            try expectEqual(whole.count, 2)
        },
        TestCase(name: "OFDM primitives reject odd and nonfinite input and reset safely") {
            let configuration = OFDMConfiguration(fftSize: 8, cyclicPrefixLength: 3, sampleRateHz: 8_000)
            let framer = try OFDMCyclicPrefixFramer(configuration: configuration)
            try expectOFDMError { _ = try framer.process([0]) }
            let symbol = addCyclicPrefix(ofdmBody(fftSize: 8, seed: 7), length: 3)
            let afterOddInput = try framer.process(symbol)
            try expect(afterOddInput.symbols[0].discontinuity)
            var nonfiniteSymbol = symbol
            nonfiniteSymbol[0] = .nan
            try expectOFDMError { _ = try framer.process(nonfiniteSymbol) }

            let fft = try OFDMFFT(fftSize: 8)
            try expectOFDMError { _ = try fft.forward([0]) }
            try expectOFDMError { _ = try fft.forward([Float](repeating: .nan, count: 16)) }
            try expectOFDMError { _ = try OFDMFFT(fftSize: 63) }

            let grid = OFDMGrid(
                configuration: configuration,
                pilotSubcarriers: [-1, 1],
                dataSubcarriers: [2]
            )
            let receiver = try OFDMReceiver(grid: grid)
            try expectOFDMError { _ = try receiver.process([0]) }
        },
    ]
}
