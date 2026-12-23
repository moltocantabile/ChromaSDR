import Foundation

public enum SpectrumWindow: String, CaseIterable, Codable, Sendable, Identifiable {
    case hann
    case hamming
    case blackman
    case rectangular

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .hann: "Hann"
        case .hamming: "Hamming"
        case .blackman: "Blackman"
        case .rectangular: "Rectangular"
        }
    }
}

public enum SpectrumDetectorMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case average
    case peakHold
    case minHold

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .average: "Average"
        case .peakHold: "Peak Hold"
        case .minHold: "Min Hold"
        }
    }
}

public struct SpectrumAnalyzerConfiguration: Hashable, Codable, Sendable {
    public var window: SpectrumWindow
    /// Exponential power averaging alpha = 1 / averagingCount; 1 disables averaging.
    public var averagingCount: Int
    /// Peak/minimum hold follows averaging and clears on reset, grid, or configuration changes.
    public var detector: SpectrumDetectorMode

    public init(
        window: SpectrumWindow = .hann,
        averagingCount: Int = 8,
        detector: SpectrumDetectorMode = .average
    ) {
        self.window = window
        self.averagingCount = averagingCount
        self.detector = detector
    }

    public enum ValidationError: Error, Equatable, Sendable {
        case invalidAveragingCount(Int)
    }

    public func validate() throws {
        guard (1...256).contains(averagingCount) else {
            throw ValidationError.invalidAveragingCount(averagingCount)
        }
    }
}
