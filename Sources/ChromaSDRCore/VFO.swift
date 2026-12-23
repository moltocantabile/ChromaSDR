import Foundation

public struct VFOSliceConfiguration: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var centerFrequencyHz: Double
    public var mode: DemodulationMode
    public var squelchDBFS: Double
    public var nfmConfiguration: NFMConfiguration?

    public init(
        id: UUID = UUID(),
        centerFrequencyHz: Double = 100_000_000,
        mode: DemodulationMode = .fm,
        squelchDBFS: Double = -85,
        nfmConfiguration: NFMConfiguration? = nil
    ) {
        self.id = id
        self.centerFrequencyHz = centerFrequencyHz
        self.mode = mode
        self.squelchDBFS = squelchDBFS
        self.nfmConfiguration = nfmConfiguration
    }

    public func validate(receiverCenterFrequencyHz: Double, sampleRateHz: Double) throws {
        guard receiverCenterFrequencyHz.isFinite else {
            throw VFOError.invalidReceiverCenterFrequencyHz
        }
        guard sampleRateHz.isFinite, sampleRateHz > 0 else {
            throw VFOError.invalidSampleRateHz
        }
        guard centerFrequencyHz.isFinite else {
            throw VFOError.invalidSliceCenterFrequencyHz(id)
        }
        let minimumFrequencyHz = receiverCenterFrequencyHz - sampleRateHz / 2
        let maximumFrequencyHz = receiverCenterFrequencyHz + sampleRateHz / 2
        guard centerFrequencyHz >= minimumFrequencyHz, centerFrequencyHz <= maximumFrequencyHz else {
            throw VFOError.sliceFrequencyOutsideSpan(
                id: id,
                centerFrequencyHz: centerFrequencyHz,
                minimumFrequencyHz: minimumFrequencyHz,
                maximumFrequencyHz: maximumFrequencyHz
            )
        }
        guard squelchDBFS.isFinite else {
            throw VFOError.invalidSquelchDBFS(id)
        }
        if let nfmConfiguration {
            guard mode == .fm else {
                throw VFOError.nfmConfigurationRequiresFMMode(id)
            }
            try nfmConfiguration.validate()
        }
    }
}

public struct MultiSliceCapacity: Equatable, Sendable {
    public static let maximumLiveDemodulators = 2
    public static let maximumSlicesPerSession = 2
    public static let maximumTwoSliceSampleRateHz = 3_200_000.0

    public var workspacePaneCount: Int
    /// Demodulators already live in other sessions, excluding the set being validated.
    public var otherLiveDemodulatorCount: Int

    public init(workspacePaneCount: Int = 1, otherLiveDemodulatorCount: Int = 0) {
        self.workspacePaneCount = workspacePaneCount
        self.otherLiveDemodulatorCount = otherLiveDemodulatorCount
    }

    public func validate(sliceCount: Int, sampleRateHz: Double) throws {
        guard sampleRateHz.isFinite, sampleRateHz > 0 else {
            throw VFOError.invalidSampleRateHz
        }
        guard (1...Self.maximumSlicesPerSession).contains(sliceCount) else {
            throw VFOError.invalidSliceCount(sliceCount)
        }
        guard workspacePaneCount > 0 else {
            throw VFOError.invalidWorkspacePaneCount(workspacePaneCount)
        }
        guard otherLiveDemodulatorCount >= 0 else {
            throw VFOError.invalidOtherLiveDemodulatorCount(otherLiveDemodulatorCount)
        }
        if sliceCount > 1 {
            guard workspacePaneCount == 1 else {
                throw VFOError.twoSlicesRequireOnePane(workspacePaneCount)
            }
            guard sampleRateHz <= Self.maximumTwoSliceSampleRateHz else {
                throw VFOError.twoSliceSampleRateTooHigh(
                    sampleRateHz: sampleRateHz,
                    maximumSampleRateHz: Self.maximumTwoSliceSampleRateHz
                )
            }
        }
        guard otherLiveDemodulatorCount <= Self.maximumLiveDemodulators - sliceCount else {
            throw VFOError.liveDemodulatorLimitExceeded(maximum: Self.maximumLiveDemodulators)
        }
    }
}

public struct VFOSet: Equatable, Sendable {
    public private(set) var slices: [VFOSliceConfiguration]
    public private(set) var selectedSliceID: UUID
    public let receiverCenterFrequencyHz: Double
    public let sampleRateHz: Double

    public init(
        slices: [VFOSliceConfiguration],
        selectedSliceID: UUID,
        receiverCenterFrequencyHz: Double,
        sampleRateHz: Double,
        capacity: MultiSliceCapacity = MultiSliceCapacity()
    ) throws {
        self.slices = slices
        self.selectedSliceID = selectedSliceID
        self.receiverCenterFrequencyHz = receiverCenterFrequencyHz
        self.sampleRateHz = sampleRateHz
        try validate(capacity: capacity)
    }

    public var selectedSlice: VFOSliceConfiguration? {
        slice(for: selectedSliceID)
    }

    public func slice(for id: UUID) -> VFOSliceConfiguration? {
        slices.first { $0.id == id }
    }

    public func validate(capacity: MultiSliceCapacity = MultiSliceCapacity()) throws {
        guard receiverCenterFrequencyHz.isFinite else {
            throw VFOError.invalidReceiverCenterFrequencyHz
        }
        guard !slices.isEmpty else {
            throw VFOError.emptySliceSet
        }
        try capacity.validate(sliceCount: slices.count, sampleRateHz: sampleRateHz)
        var ids = Set<UUID>()
        for slice in slices {
            guard ids.insert(slice.id).inserted else {
                throw VFOError.duplicateSliceID(slice.id)
            }
        }
        guard slices.contains(where: { $0.id == selectedSliceID }) else {
            throw VFOError.unknownSelectedSliceID(selectedSliceID)
        }
        for slice in slices {
            try slice.validate(
                receiverCenterFrequencyHz: receiverCenterFrequencyHz,
                sampleRateHz: sampleRateHz
            )
        }
    }

    public mutating func add(
        _ slice: VFOSliceConfiguration,
        capacity: MultiSliceCapacity = MultiSliceCapacity()
    ) throws {
        var candidate = self
        candidate.slices.append(slice)
        try candidate.validate(capacity: capacity)
        self = candidate
    }

    public mutating func remove(id: UUID) throws {
        guard let index = slices.firstIndex(where: { $0.id == id }) else {
            throw VFOError.unknownSliceID(id)
        }
        guard slices.count > 1 else {
            throw VFOError.cannotRemoveLastSlice
        }
        var candidate = self
        candidate.slices.remove(at: index)
        if candidate.selectedSliceID == id {
            candidate.selectedSliceID = candidate.slices[0].id
        }
        self = candidate
    }

    public mutating func select(id: UUID) throws {
        guard slices.contains(where: { $0.id == id }) else {
            throw VFOError.unknownSelectedSliceID(id)
        }
        selectedSliceID = id
    }

    public mutating func update(
        _ slice: VFOSliceConfiguration,
        capacity: MultiSliceCapacity = MultiSliceCapacity()
    ) throws {
        guard let index = slices.firstIndex(where: { $0.id == slice.id }) else {
            throw VFOError.unknownSliceID(slice.id)
        }
        var candidate = self
        candidate.slices[index] = slice
        try candidate.validate(capacity: capacity)
        self = candidate
    }
}

public enum VFOError: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
    case invalidReceiverCenterFrequencyHz
    case invalidSampleRateHz
    case invalidSliceCenterFrequencyHz(UUID)
    case sliceFrequencyOutsideSpan(
        id: UUID,
        centerFrequencyHz: Double,
        minimumFrequencyHz: Double,
        maximumFrequencyHz: Double
    )
    case invalidSquelchDBFS(UUID)
    case nfmConfigurationRequiresFMMode(UUID)
    case emptySliceSet
    case invalidSliceCount(Int)
    case duplicateSliceID(UUID)
    case unknownSelectedSliceID(UUID)
    case unknownSliceID(UUID)
    case cannotRemoveLastSlice
    case invalidWorkspacePaneCount(Int)
    case invalidOtherLiveDemodulatorCount(Int)
    case liveDemodulatorLimitExceeded(maximum: Int)
    case twoSlicesRequireOnePane(Int)
    case twoSliceSampleRateTooHigh(sampleRateHz: Double, maximumSampleRateHz: Double)

    public var description: String {
        switch self {
        case .invalidReceiverCenterFrequencyHz:
            "Receiver center frequency must be finite."
        case .invalidSampleRateHz:
            "Sample rate must be finite and positive."
        case .invalidSliceCenterFrequencyHz(let id):
            "Slice \(id) center frequency must be finite."
        case let .sliceFrequencyOutsideSpan(id, centerFrequencyHz, minimumFrequencyHz, maximumFrequencyHz):
            "Slice \(id) frequency \(centerFrequencyHz) Hz is outside \(minimumFrequencyHz)...\(maximumFrequencyHz) Hz."
        case .invalidSquelchDBFS(let id):
            "Slice \(id) squelch must be finite."
        case .nfmConfigurationRequiresFMMode(let id):
            "Slice \(id) NFM configuration requires FM mode."
        case .emptySliceSet:
            "A VFO set must contain at least one slice."
        case .invalidSliceCount(let count):
            "A VFO set must contain one or two slices, received \(count)."
        case .duplicateSliceID(let id):
            "Slice ID \(id) is duplicated."
        case .unknownSelectedSliceID(let id):
            "Selected slice \(id) does not exist."
        case .unknownSliceID(let id):
            "Slice \(id) does not exist."
        case .cannotRemoveLastSlice:
            "The last VFO slice cannot be removed."
        case .invalidWorkspacePaneCount(let count):
            "Workspace pane count must be positive, received \(count)."
        case .invalidOtherLiveDemodulatorCount(let count):
            "Other live demodulator count cannot be negative, received \(count)."
        case .liveDemodulatorLimitExceeded(let maximum):
            "A workspace can have at most \(maximum) live demodulators."
        case .twoSlicesRequireOnePane(let count):
            "Two slices require a one-pane workspace, received \(count) panes."
        case let .twoSliceSampleRateTooHigh(sampleRateHz, maximumSampleRateHz):
            "Two slices require a sample rate at or below \(maximumSampleRateHz) Hz, received \(sampleRateHz) Hz."
        }
    }

    public var errorDescription: String? { description }
}
