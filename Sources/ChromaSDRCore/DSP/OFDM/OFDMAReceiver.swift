import Foundation

/// One externally supplied resource allocation for a synchronized OFDMA symbol.
public struct OFDMAAllocation: Sendable {
    public let id: Int
    public let grid: OFDMGrid
    public let pilotSymbols: [Float]
    public let modulation: OFDMModulation
    public let noiseVariance: Float

    public init(id: Int, grid: OFDMGrid, pilotSymbols: [Float], modulation: OFDMModulation, noiseVariance: Float) {
        self.id = id
        self.grid = grid
        self.pilotSymbols = pilotSymbols
        self.modulation = modulation
        self.noiseVariance = noiseVariance
    }
}

/// Split a shared FFT into disjoint allocations. No assumptions about the control
/// channel, scheduler or the higher-layer coding of any one radio standard.
public enum OFDMAReceiver {
    public static func demap(_ symbol: OFDMFFTSymbol, allocations: [OFDMAAllocation]) throws -> [Int: OFDMDemappingResult] {
        guard let first = allocations.first else {
            throw OFDMError.invalidGrid("missing OFDMA allocations")
        }
        var used = Set<Int>()
        var output: [Int: OFDMDemappingResult] = [:]
        for allocation in allocations {
            let grid = allocation.grid
            try grid.validate()
            let carriers = grid.dataSubcarriers + grid.pilotSubcarriers
            guard grid.configuration == first.grid.configuration,
                  output[allocation.id] == nil, used.isDisjoint(with: carriers) else {
                throw OFDMError.invalidGrid("OFDMA allocations must share an FFT grid and have unique IDs and disjoint carriers")
            }
            used.formUnion(carriers)
            let equalizer = try OFDMPilotEqualizer(grid: grid)
            let channel = try equalizer.estimateChannel(received: symbol.frequencyDomain, pilotSymbols: allocation.pilotSymbols)
            let corrected = try equalizer.equalize(received: symbol.frequencyDomain, channel: channel,
                                                  pilotSymbols: allocation.pilotSymbols)
            output[allocation.id] = try OFDMSoftDemapper(grid: grid).demap(
                equalized: corrected.values, modulation: allocation.modulation, noiseVariance: allocation.noiseVariance
            )
        }
        return output
    }
}
