import Foundation

/// Interleaved I/Q samples normalized to approximately [-1, 1].
public struct IQBuffer: Sendable, Equatable {
    public let samples: [Float]
    public let sampleRate: Double
    public let centerFrequency: Double

    /// Complex frame offset in this stream, assigned before queueing. Nil for unindexed input.
    public let firstSampleIndex: UInt64?
    public let discontinuity: Bool

    public init(samples: [Float], sampleRate: Double, centerFrequency: Double, firstSampleIndex: UInt64? = nil,
                discontinuity: Bool = false) {
        self.discontinuity = discontinuity
        self.firstSampleIndex = firstSampleIndex
        self.samples = samples
        self.sampleRate = sampleRate
        self.centerFrequency = centerFrequency
    }

    public var count: Int { samples.count / 2 }

    public func real(_ index: Int) -> Float { samples[index * 2] }
    public func imaginary(_ index: Int) -> Float { samples[index * 2 + 1] }
}

/// One tracker per consumer. Counts observable software queue losses, not USB or ADC losses.
public struct IQContinuity: Sendable {
    public private(set) var droppedSamples: UInt64 = 0
    public private(set) var discontinuities = 0
    private var expected: UInt64?

    public init(expectedFirstIndex: UInt64? = nil) { expected = expectedFirstIndex }

    @discardableResult
    public mutating func observe(_ buffer: IQBuffer) -> Bool {
        observe(firstSampleIndex: buffer.firstSampleIndex, frameCount: buffer.count, discontinuity: buffer.discontinuity)
    }

    @discardableResult
    public mutating func observe(firstSampleIndex: UInt64?, frameCount: Int, discontinuity: Bool) -> Bool {
        var gap = discontinuity
        if let first = firstSampleIndex, let expected, first != expected {
            gap = true
            if first > expected { droppedSamples &+= first - expected }
        }
        expected = firstSampleIndex.map { $0 &+ UInt64(max(0, frameCount)) }
        if gap { discontinuities += 1 }
        return gap
    }
}

public enum DemodulationMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case fm
    case wfm
    case am
    case sam
    case dsb
    case usb
    case lsb
    case cw
    case raw

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .fm: "FM"
        case .wfm: "WFM"
        case .am: "AM"
        case .sam: "SAM"
        case .dsb: "DSB"
        case .usb: "USB"
        case .lsb: "LSB"
        case .cw: "CW"
        case .raw: "I/Q"
        }
    }

    public var help: String {
        switch self {
        case .fm: "Frequency modulation"
        case .wfm: "Wideband frequency modulation (stereo)"
        case .am: "Envelope amplitude modulation"
        case .sam: "Synchronous amplitude modulation with carrier tracking"
        case .dsb: "Coherent double-sideband amplitude modulation"
        case .usb: "Upper single sideband"
        case .lsb: "Lower single sideband"
        case .cw: "Morse code / continuous wave"
        case .raw: "Raw I/Q (audio off)"
        }
    }
}

public enum FrequencyUnit: String, CaseIterable, Sendable, Identifiable {
    case hz
    case khz
    case mhz
    case ghz

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .hz: "Hz"
        case .khz: "kHz"
        case .mhz: "MHz"
        case .ghz: "GHz"
        }
    }

    public var hertzMultiplier: Double {
        switch self {
        case .hz: 1
        case .khz: 1_000
        case .mhz: 1_000_000
        case .ghz: 1_000_000_000
        }
    }
}

public struct ReceiverConfiguration: Sendable, Hashable, Codable {
    public var centerFrequency: Double
    public var sampleRate: Double
    public var gainDB: Double?
    public var demodulationMode: DemodulationMode
    public var squelchDBFS: Double
    public var fftSize: Int
    public var correctionPPM: Double
    /// Nil leaves the input selection to the driver.
    public var rfInputID: String?

    /// Positive trim raises the programmed LO while preserving the dial frequency.
    public var hardwareFrequencyHz: Double {
        (centerFrequency * (1 + correctionPPM / 1_000_000)).rounded()
    }

    public init(
        centerFrequency: Double = 100_000_000,
        sampleRate: Double = 2_048_000,
        gainDB: Double? = nil,
        demodulationMode: DemodulationMode = .fm,
        squelchDBFS: Double = -85,
        fftSize: Int = 2_048,
        correctionPPM: Double = 0
    ) {
        self.centerFrequency = centerFrequency
        self.sampleRate = sampleRate
        self.gainDB = gainDB
        self.demodulationMode = demodulationMode
        self.squelchDBFS = squelchDBFS
        self.fftSize = fftSize
        self.correctionPPM = correctionPPM
    }
}

public struct SpectrumSlice: Sendable, Equatable, Codable {
    public let binsDBFS: [Float]
    public let centerFrequency: Double
    public let sampleRate: Double
    public let resolutionBandwidthHz: Double

    public init(
        binsDBFS: [Float],
        centerFrequency: Double,
        sampleRate: Double,
        resolutionBandwidthHz: Double
    ) {
        self.binsDBFS = binsDBFS
        self.centerFrequency = centerFrequency
        self.sampleRate = sampleRate
        self.resolutionBandwidthHz = resolutionBandwidthHz
    }

    public var startFrequency: Double { centerFrequency - sampleRate / 2 }
    public var endFrequency: Double { centerFrequency + sampleRate / 2 }

    /// In FFT-shifted order, DC is at index floor(N/2), including for even N.
    public func frequency(atBin index: Int) -> Double {
        guard !binsDBFS.isEmpty else { return centerFrequency }
        let clampedIndex = min(max(index, 0), binsDBFS.count - 1)
        let binWidth = sampleRate / Double(binsDBFS.count)
        return centerFrequency + Double(clampedIndex - binsDBFS.count / 2) * binWidth
    }

    package func nearestBin(to frequencyHz: Double) -> Int? {
        let count = binsDBFS.count
        guard count > 0, sampleRate.isFinite, sampleRate > 0 else { return nil }
        let offset = (frequencyHz - centerFrequency) / sampleRate
        guard (-0.5...0.5).contains(offset) else { return nil }
        let index = Double(count / 2) + offset * Double(count)
        return min(max(Int(index.rounded()), 0), count - 1)
    }

    /// Three-bin Hann magnitude interpolation for an isolated tone. Keep the measured
    /// bin at a band edge, where the other neighbor would wrap across Nyquist.
    package func hannPeakFrequencyHz(atBin index: Int) -> Double {
        let frequencyHz = frequency(atBin: index)
        let count = binsDBFS.count
        guard index > 0, index < count - 1, sampleRate.isFinite, sampleRate > 0 else { return frequencyHz }
        let peak = binsDBFS[index]
        let left = binsDBFS[index - 1]
        let right = binsDBFS[index + 1]
        guard peak.isFinite, left.isFinite, right.isFinite, peak >= left, peak >= right else { return frequencyHz }
        let lower = pow(10, Double(left - peak) / 20)
        let upper = pow(10, Double(right - peak) / 20)
        let fraction = 2 * (upper - lower) / (2 + upper + lower)
        // SpectrumAnalyzer's symmetric Hann spans N - 1 sample intervals.
        let offset = fraction * Double(count) / Double(count - 1)
        return frequencyHz + min(max(offset, -0.5), 0.5) * (sampleRate / Double(count))
    }

    public var peakIndex: Int {
        binsDBFS.indices.max(by: { binsDBFS[$0] < binsDBFS[$1] }) ?? 0
    }

    public var peakDBFS: Float { binsDBFS.indices.contains(peakIndex) ? binsDBFS[peakIndex] : -.infinity }

    public var noiseFloorDBFS: Float {
        guard !binsDBFS.isEmpty else { return -.infinity }
        let sorted = binsDBFS.sorted()
        let index = sorted.count / 2
        return sorted[index]
    }
}

public enum AudioChannelLayout: Sendable, Equatable, CaseIterable {
    case mono
    case stereo

    public var channelCount: Int {
        switch self {
        case .mono: 1
        case .stereo: 2
        }
    }
}

public struct AudioBuffer: Sendable, Equatable {
    public let samples: [Float]
    public let sampleRate: Double
    public let channelLayout: AudioChannelLayout

    public init(samples: [Float], sampleRate: Double = 48_000, channelLayout: AudioChannelLayout = .mono) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.channelLayout = channelLayout
    }

    public var frameCount: Int {
        samples.count / channelLayout.channelCount
    }

    public var rmsDBFS: Float {
        guard !samples.isEmpty else { return -.infinity }
        let sum = samples.reduce(0.0) { $0 + Double($1 * $1) }
        return Float(10 * log10(max(sum / Double(samples.count), 1e-12)))
    }
}

public enum DeviceTransport: String, Sendable, Hashable {
    case simulator
    case rtlSDR
    case pluto
    case remote
    case soapy

    package var manuallyAdded: Bool { self == .remote || self == .soapy }
}

public struct RFPath: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let frequencyRangeHz: ClosedRange<Double>?
    public let pllLocked: Bool?
    public var bandsHz: [ClosedRange<Double>]?

    public init(id: String, name: String, frequencyRangeHz: ClosedRange<Double>? = nil, pllLocked: Bool? = nil) {
        self.id = id
        self.name = name
        self.frequencyRangeHz = frequencyRangeHz
        self.pllLocked = pllLocked
    }

    public var summary: String {
        var parts = [name]
        if let bandsHz, bandsHz.count > 1 {
            parts.append(bandsHz.map { String(format: "%g–%g MHz", $0.lowerBound / 1e6, $0.upperBound / 1e6) }.joined(separator: ", "))
        } else if let range = frequencyRangeHz {
            parts.append(String(format: "%g–%g MHz", range.lowerBound / 1e6, range.upperBound / 1e6))
        } else {
            parts.append("Range unreported")
        }
        if let pllLocked { parts.append(pllLocked ? "PLL locked" : "PLL unlocked") }
        return parts.joined(separator: " · ")
    }

    public func warning(at frequencyHz: Double) -> String? {
        if let bandsHz, !bandsHz.isEmpty, !bandsHz.contains(where: { $0.contains(frequencyHz) }) {
            return "Outside the reported bands for \(name)."
        }
        if let range = frequencyRangeHz, !range.contains(frequencyHz) {
            return "Outside \(name)’s reported range " + String(format: "(%g–%g MHz).", range.lowerBound / 1e6, range.upperBound / 1e6)
        }
        if pllLocked == false { return "\(name) failed to lock at this frequency. Check the RF input or retune." }
        return nil
    }
}

/// Per-output capabilities. RX and TX may use different clocks, ports and gain scales.
public struct TransmitCapabilities: Sendable, Hashable {
    public let channel: Int
    public let channelCount: Int
    public let sampleRates: [Double]
    public let antennas: [String]
    public let gainRangeDB: ClosedRange<Double>?
    public let gainStepDB: Double
    public let bandwidthsHz: [ClosedRange<Double>]
    public let format: String
    package let fullScale: Float

    package init(channel: Int, channelCount: Int, sampleRates: [Double], antennas: [String],
                 gainRangeDB: ClosedRange<Double>?, gainStepDB: Double, bandwidthsHz: [ClosedRange<Double>],
                 format: String, fullScale: Float) {
        self.channel = channel
        self.channelCount = channelCount
        self.sampleRates = sampleRates
        self.antennas = antennas
        self.gainRangeDB = gainRangeDB
        self.gainStepDB = gainStepDB
        self.bandwidthsHz = bandwidthsHz
        self.format = format
        self.fullScale = fullScale
    }
}

public struct DeviceDescriptor: Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let transport: DeviceTransport
    public let serialNumber: String?
    /// Frequencies the transport can encode, independent of nominal RF performance.
    public let tuningLimitsHz: ClosedRange<Double>
    public let input: RFPath
    public let output: RFPath?
    public let receiveInputs: [RFPath]
    public var frequencyRange: ClosedRange<Double> { input.frequencyRangeHz ?? tuningLimitsHz }
    public let sampleRates: [Double]
    public let gainRange: ClosedRange<Double>?
    package var driverArguments: String?
    package var receiveChannel = 0
    public package(set) var receiveChannelCount = 1
    public package(set) var transmit: TransmitCapabilities?
    public var supportsTransmit: Bool { transport == .pluto || (transport == .soapy && transmit != nil) }
    public var supportsReceive: Bool { receiveChannelCount > 0 }
    /// The adapter must share a live RX stream and TX session on the same handle.
    /// Reporting separate RX and TX channels alone does not guarantee that capability.
    package var supportsDuplexMonitor: Bool { transport == .pluto && supportsReceive && supportsTransmit }
    public var transmitRates: [Double] { transmit?.sampleRates ?? sampleRates }
    public package(set) var supportsAGC = true

    public init(
        id: String,
        name: String,
        transport: DeviceTransport,
        serialNumber: String? = nil,
        frequencyRange: ClosedRange<Double>,
        sampleRates: [Double],
        gainRange: ClosedRange<Double>? = nil
    ) {
        self.init(id: id, name: name, transport: transport, serialNumber: serialNumber,
                  tuningLimitsHz: frequencyRange, input: RFPath(id: "rx", name: "Receiver", frequencyRangeHz: frequencyRange),
                  sampleRates: sampleRates, gainRange: gainRange)
    }

    public init(
        id: String, name: String, transport: DeviceTransport, serialNumber: String? = nil,
        tuningLimitsHz: ClosedRange<Double>, input: RFPath, output: RFPath? = nil, receiveInputs: [RFPath] = [],
        sampleRates: [Double], gainRange: ClosedRange<Double>? = nil
    ) {
        self.id = id
        self.name = name
        self.transport = transport
        self.serialNumber = serialNumber
        self.tuningLimitsHz = tuningLimitsHz
        self.input = input
        self.output = output
        self.receiveInputs = receiveInputs
        self.sampleRates = sampleRates
        self.gainRange = gainRange
    }
}

public enum SDRError: LocalizedError, Sendable, Equatable {
    case libraryMissing(String)
    case deviceNotFound
    case unsupported(String)
    case invalidConfiguration(String)
    case io(String)
    case disconnected

    public var errorDescription: String? {
        switch self {
        case let .libraryMissing(name):
            "The \(name) library could not be loaded. Install it and refresh devices (⌘R)."
        case .deviceNotFound:
            "No matching SDR device was found. Connect the device and refresh."
        case let .unsupported(message):
            message
        case let .invalidConfiguration(message):
            message
        case let .io(message):
            message
        case .disconnected:
            "The SDR device disconnected."
        }
    }
}
