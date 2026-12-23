import ChromaSDRCore
import Foundation

private func multiSliceID(_ lastByte: UInt8) -> UUID {
    UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, lastByte))
}

private func multiSliceConfiguration(
    _ id: UUID,
    centerFrequencyHz: Double = 100_000_000,
    mode: DemodulationMode = .fm,
    squelchDBFS: Double = -85,
    nfmConfiguration: NFMConfiguration? = nil
) -> VFOSliceConfiguration {
    VFOSliceConfiguration(
        id: id,
        centerFrequencyHz: centerFrequencyHz,
        mode: mode,
        squelchDBFS: squelchDBFS,
        nfmConfiguration: nfmConfiguration
    )
}

private func expectMultiSliceError(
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

public func multiSliceTests() -> [TestCase] {
    let firstID = multiSliceID(1)
    let secondID = multiSliceID(2)
    let missingID = multiSliceID(3)
    let receiverCenterFrequencyHz = 100_500_000.0
    let sampleRateHz = 2_048_000.0
    let minimumFrequencyHz = receiverCenterFrequencyHz - sampleRateHz / 2
    let maximumFrequencyHz = receiverCenterFrequencyHz + sampleRateHz / 2

    return [
        TestCase(name: "multi-slice defaults preserve one selected FM slice") {
            let defaults = VFOSliceConfiguration(id: firstID)
            try expectEqual(defaults.centerFrequencyHz, 100_000_000)
            try expectEqual(defaults.mode, .fm)
            try expectEqual(defaults.squelchDBFS, -85)
            try expect(defaults.nfmConfiguration == nil)
            try expectEqual(MultiSliceCapacity.maximumLiveDemodulators, 2)
            try expectEqual(MultiSliceCapacity.maximumSlicesPerSession, 2)
            try expectEqual(MultiSliceCapacity.maximumTwoSliceSampleRateHz, 3_200_000)

            let capacity = MultiSliceCapacity()
            try expectEqual(capacity.workspacePaneCount, 1)
            try expectEqual(capacity.otherLiveDemodulatorCount, 0)
            let set = try VFOSet(
                slices: [defaults],
                selectedSliceID: firstID,
                receiverCenterFrequencyHz: 100_000_000,
                sampleRateHz: sampleRateHz
            )
            try expectEqual(set.slices, [defaults])
            try expectEqual(set.selectedSliceID, firstID)
            try expectEqual(set.selectedSlice, defaults)
            try expectEqual(set.slice(for: missingID), nil)
        },
        TestCase(name: "multi-slice add select update and remove preserve stable IDs and order") {
            let first = multiSliceConfiguration(firstID)
            let second = multiSliceConfiguration(secondID, centerFrequencyHz: 101_000_000, mode: .am)
            var set = try VFOSet(
                slices: [first],
                selectedSliceID: firstID,
                receiverCenterFrequencyHz: receiverCenterFrequencyHz,
                sampleRateHz: sampleRateHz
            )

            try set.add(second)
            try expectEqual(set.slices.map(\.id), [firstID, secondID])
            try expectEqual(set.selectedSliceID, firstID, "Adding a slice must not interrupt selected audio")
            try set.select(id: secondID)
            try expectEqual(set.selectedSliceID, secondID)

            var updatedFirst = first
            updatedFirst.centerFrequencyHz = 100_100_000
            updatedFirst.squelchDBFS = -90
            try set.update(updatedFirst)
            try expectEqual(set.slices.map(\.id), [firstID, secondID])
            try expectEqual(set.slice(for: firstID), updatedFirst)
            try expectEqual(set.slice(for: secondID), second)
            try expectEqual(set.selectedSliceID, secondID, "Updating another slice must preserve selection")

            try set.remove(id: secondID)
            try expectEqual(set.slices, [updatedFirst])
            try expectEqual(set.selectedSliceID, firstID, "Removing the selected slice selects the first remainder")

            try set.add(second)
            try set.select(id: secondID)
            try set.remove(id: firstID)
            try expectEqual(set.slices, [second])
            try expectEqual(set.selectedSliceID, secondID, "Removing another slice must preserve selection")
        },
        TestCase(name: "multi-slice capacity enforces workspace and rate matrix") {
            try MultiSliceCapacity().validate(sliceCount: 1, sampleRateHz: 30_720_000)
            try MultiSliceCapacity(
                workspacePaneCount: 2,
                otherLiveDemodulatorCount: 1
            ).validate(sliceCount: 1, sampleRateHz: 30_720_000)
            try MultiSliceCapacity().validate(
                sliceCount: 2,
                sampleRateHz: MultiSliceCapacity.maximumTwoSliceSampleRateHz
            )

            try expectMultiSliceError(.twoSlicesRequireOnePane(2)) {
                try MultiSliceCapacity(workspacePaneCount: 2).validate(sliceCount: 2, sampleRateHz: 2_048_000)
            }
            try expectMultiSliceError(.twoSliceSampleRateTooHigh(
                sampleRateHz: 3_200_000.5,
                maximumSampleRateHz: 3_200_000
            )) {
                try MultiSliceCapacity().validate(sliceCount: 2, sampleRateHz: 3_200_000.5)
            }
            try expectMultiSliceError(.liveDemodulatorLimitExceeded(maximum: 2)) {
                try MultiSliceCapacity(otherLiveDemodulatorCount: 1).validate(sliceCount: 2, sampleRateHz: 2_048_000)
            }
            try expectMultiSliceError(.liveDemodulatorLimitExceeded(maximum: 2)) {
                try MultiSliceCapacity(otherLiveDemodulatorCount: 2).validate(sliceCount: 1, sampleRateHz: 2_048_000)
            }
            try expectMultiSliceError(.invalidSliceCount(0)) {
                try MultiSliceCapacity().validate(sliceCount: 0, sampleRateHz: 2_048_000)
            }
            try expectMultiSliceError(.invalidSliceCount(3)) {
                try MultiSliceCapacity().validate(sliceCount: 3, sampleRateHz: 2_048_000)
            }
            try expectMultiSliceError(.invalidWorkspacePaneCount(0)) {
                try MultiSliceCapacity(workspacePaneCount: 0).validate(sliceCount: 1, sampleRateHz: 2_048_000)
            }
            try expectMultiSliceError(.invalidOtherLiveDemodulatorCount(-1)) {
                try MultiSliceCapacity(otherLiveDemodulatorCount: -1).validate(sliceCount: 1, sampleRateHz: 2_048_000)
            }
            for rate in [0.0, -1.0, .nan, .infinity] {
                try expectMultiSliceError(.invalidSampleRateHz) {
                    try MultiSliceCapacity().validate(sliceCount: 1, sampleRateHz: rate)
                }
            }
        },
        TestCase(name: "multi-slice validates finite frequencies and inclusive span boundaries") {
            try multiSliceConfiguration(firstID, centerFrequencyHz: minimumFrequencyHz).validate(
                receiverCenterFrequencyHz: receiverCenterFrequencyHz,
                sampleRateHz: sampleRateHz
            )
            try multiSliceConfiguration(firstID, centerFrequencyHz: maximumFrequencyHz).validate(
                receiverCenterFrequencyHz: receiverCenterFrequencyHz,
                sampleRateHz: sampleRateHz
            )

            for frequency in [minimumFrequencyHz - 1, maximumFrequencyHz + 1] {
                try expectMultiSliceError(.sliceFrequencyOutsideSpan(
                    id: firstID,
                    centerFrequencyHz: frequency,
                    minimumFrequencyHz: minimumFrequencyHz,
                    maximumFrequencyHz: maximumFrequencyHz
                )) {
                    try multiSliceConfiguration(firstID, centerFrequencyHz: frequency).validate(
                        receiverCenterFrequencyHz: receiverCenterFrequencyHz,
                        sampleRateHz: sampleRateHz
                    )
                }
            }
            for frequency in [Double.nan, .infinity, -.infinity] {
                try expectMultiSliceError(.invalidSliceCenterFrequencyHz(firstID)) {
                    try multiSliceConfiguration(firstID, centerFrequencyHz: frequency).validate(
                        receiverCenterFrequencyHz: receiverCenterFrequencyHz,
                        sampleRateHz: sampleRateHz
                    )
                }
            }
            for center in [Double.nan, .infinity, -.infinity] {
                try expectMultiSliceError(.invalidReceiverCenterFrequencyHz) {
                    try multiSliceConfiguration(firstID).validate(
                        receiverCenterFrequencyHz: center,
                        sampleRateHz: sampleRateHz
                    )
                }
            }
            for rate in [0.0, -1.0, .nan, .infinity] {
                try expectMultiSliceError(.invalidSampleRateHz) {
                    try multiSliceConfiguration(firstID).validate(
                        receiverCenterFrequencyHz: receiverCenterFrequencyHz,
                        sampleRateHz: rate
                    )
                }
            }
            for squelch in [Double.nan, .infinity, -.infinity] {
                try expectMultiSliceError(.invalidSquelchDBFS(firstID)) {
                    try multiSliceConfiguration(firstID, squelchDBFS: squelch).validate(
                        receiverCenterFrequencyHz: receiverCenterFrequencyHz,
                        sampleRateHz: sampleRateHz
                    )
                }
            }
        },
        TestCase(name: "multi-slice set rejects empty duplicate incomplete and over-capacity states") {
            let first = multiSliceConfiguration(firstID)
            let second = multiSliceConfiguration(secondID, centerFrequencyHz: 101_000_000)
            let third = multiSliceConfiguration(missingID, centerFrequencyHz: 101_100_000)
            try expectMultiSliceError(.emptySliceSet) {
                _ = try VFOSet(
                    slices: [],
                    selectedSliceID: firstID,
                    receiverCenterFrequencyHz: receiverCenterFrequencyHz,
                    sampleRateHz: sampleRateHz
                )
            }
            try expectMultiSliceError(.invalidSliceCount(3)) {
                _ = try VFOSet(
                    slices: [first, second, third],
                    selectedSliceID: firstID,
                    receiverCenterFrequencyHz: receiverCenterFrequencyHz,
                    sampleRateHz: sampleRateHz
                )
            }
            try expectMultiSliceError(.duplicateSliceID(firstID)) {
                _ = try VFOSet(
                    slices: [first, first],
                    selectedSliceID: firstID,
                    receiverCenterFrequencyHz: receiverCenterFrequencyHz,
                    sampleRateHz: sampleRateHz
                )
            }
            try expectMultiSliceError(.unknownSelectedSliceID(missingID)) {
                _ = try VFOSet(
                    slices: [first],
                    selectedSliceID: missingID,
                    receiverCenterFrequencyHz: receiverCenterFrequencyHz,
                    sampleRateHz: sampleRateHz
                )
            }
            try expectMultiSliceError(.twoSlicesRequireOnePane(2)) {
                _ = try VFOSet(
                    slices: [first, second],
                    selectedSliceID: firstID,
                    receiverCenterFrequencyHz: receiverCenterFrequencyHz,
                    sampleRateHz: sampleRateHz,
                    capacity: MultiSliceCapacity(workspacePaneCount: 2)
                )
            }
            try expectMultiSliceError(.twoSliceSampleRateTooHigh(
                sampleRateHz: 30_720_000,
                maximumSampleRateHz: 3_200_000
            )) {
                _ = try VFOSet(
                    slices: [first, second],
                    selectedSliceID: firstID,
                    receiverCenterFrequencyHz: 100_500_000,
                    sampleRateHz: 30_720_000
                )
            }
        },
        TestCase(name: "multi-slice NFM configuration is valid only for FM and uses NFM validation") {
            let nfm = NFMConfiguration(deviationHz: 2_500, squelch: .ctcss(frequencyHz: 100))
            try multiSliceConfiguration(firstID, nfmConfiguration: nfm).validate(
                receiverCenterFrequencyHz: receiverCenterFrequencyHz,
                sampleRateHz: sampleRateHz
            )
            for mode in DemodulationMode.allCases where mode != .fm {
                try expectMultiSliceError(.nfmConfigurationRequiresFMMode(firstID)) {
                    try multiSliceConfiguration(firstID, mode: mode, nfmConfiguration: nfm).validate(
                        receiverCenterFrequencyHz: receiverCenterFrequencyHz,
                        sampleRateHz: sampleRateHz
                    )
                }
            }
            let invalidConfigurations: [NFMConfiguration] = [
                .init(deviationHz: 0),
                .init(squelch: .ctcss(frequencyHz: 90)),
                .init(squelch: .dcs(code: 0, inverted: false))
            ]
            for configuration in invalidConfigurations {
                do {
                    try multiSliceConfiguration(firstID, nfmConfiguration: configuration).validate(
                        receiverCenterFrequencyHz: receiverCenterFrequencyHz,
                        sampleRateHz: sampleRateHz
                    )
                    throw TestFailure("Invalid NFM configuration was accepted")
                } catch is NFMConfigurationError {
                }
            }
        },
        TestCase(name: "multi-slice mutations fail atomically without changing slices or selection") {
            let first = multiSliceConfiguration(firstID)
            let second = multiSliceConfiguration(secondID, centerFrequencyHz: 101_000_000)
            var set = try VFOSet(
                slices: [first],
                selectedSliceID: firstID,
                receiverCenterFrequencyHz: receiverCenterFrequencyHz,
                sampleRateHz: sampleRateHz
            )
            let original = set

            try expectMultiSliceError(.duplicateSliceID(firstID)) { try set.add(first) }
            try expectEqual(set, original)
            try expectMultiSliceError(.sliceFrequencyOutsideSpan(
                id: secondID,
                centerFrequencyHz: maximumFrequencyHz + 1,
                minimumFrequencyHz: minimumFrequencyHz,
                maximumFrequencyHz: maximumFrequencyHz
            )) {
                try set.add(multiSliceConfiguration(secondID, centerFrequencyHz: maximumFrequencyHz + 1))
            }
            try expectEqual(set, original)
            try expectMultiSliceError(.twoSlicesRequireOnePane(2)) {
                try set.add(second, capacity: MultiSliceCapacity(workspacePaneCount: 2))
            }
            try expectEqual(set, original)
            try expectMultiSliceError(.liveDemodulatorLimitExceeded(maximum: 2)) {
                try set.add(second, capacity: MultiSliceCapacity(otherLiveDemodulatorCount: 1))
            }
            try expectEqual(set, original)
            try expectMultiSliceError(.unknownSelectedSliceID(missingID)) { try set.select(id: missingID) }
            try expectEqual(set, original)
            try expectMultiSliceError(.unknownSliceID(missingID)) {
                try set.update(multiSliceConfiguration(missingID))
            }
            try expectEqual(set, original)
            try expectMultiSliceError(.unknownSliceID(missingID)) { try set.remove(id: missingID) }
            try expectEqual(set, original)
            try expectMultiSliceError(.cannotRemoveLastSlice) { try set.remove(id: firstID) }
            try expectEqual(set, original)

            var invalidUpdate = first
            invalidUpdate.centerFrequencyHz = minimumFrequencyHz - 1
            try expectMultiSliceError(.sliceFrequencyOutsideSpan(
                id: firstID,
                centerFrequencyHz: invalidUpdate.centerFrequencyHz,
                minimumFrequencyHz: minimumFrequencyHz,
                maximumFrequencyHz: maximumFrequencyHz
            )) {
                try set.update(invalidUpdate)
            }
            try expectEqual(set, original)
            invalidUpdate = first
            invalidUpdate.mode = .am
            invalidUpdate.nfmConfiguration = NFMConfiguration()
            try expectMultiSliceError(.nfmConfigurationRequiresFMMode(firstID)) { try set.update(invalidUpdate) }
            try expectEqual(set, original)
            do {
                var invalidNFM = first
                invalidNFM.nfmConfiguration = .init(deviationHz: 0)
                try set.update(invalidNFM)
                throw TestFailure("Invalid NFM update was accepted")
            } catch is NFMConfigurationError {
            }
            try expectEqual(set, original)
        }
    ]
}
