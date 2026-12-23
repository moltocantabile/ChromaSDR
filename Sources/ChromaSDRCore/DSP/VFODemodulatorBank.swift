import Foundation

/// Serial fan-out for the slices sharing one receiver's full-span I/Q stream.
public final class VFODemodulatorBank {
    public struct Output: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let configuration: VFOSliceConfiguration
        public let audio: AudioBuffer?
        public let nfmState: NFMState
        public let wfmStereoStatus: WFMStereoStatus
        public let rdsState: RDSState
    }

    public struct Result: Sendable {
        public let selectedSliceID: UUID
        public let slices: [Output]

        public var selected: Output? { slices.first { $0.id == selectedSliceID } }
        public func output(for id: UUID) -> Output? { slices.first { $0.id == id } }
    }

    private struct SliceState {
        var configuration: VFOSliceConfiguration
        let demodulator: Demodulator
    }

    public private(set) var sliceSet: VFOSet
    public private(set) var audioConfiguration: AudioDSPConfiguration?
    private var states: [SliceState]

    public init(_ set: VFOSet, audioConfiguration: AudioDSPConfiguration? = nil) {
        self.sliceSet = set
        self.audioConfiguration = audioConfiguration
        states = set.slices.map { SliceState(configuration: $0, demodulator: Demodulator()) }
    }

    public var selectedSliceID: UUID { sliceSet.selectedSliceID }

    @discardableResult
    package func setDopplerOffsetHz(_ offsetHz: Double, for sliceID: UUID) -> Bool {
        guard let state = states.first(where: { $0.configuration.id == sliceID }),
              selectedSliceID == sliceID, offsetHz.isFinite,
              abs(state.configuration.centerFrequencyHz + offsetHz - sliceSet.receiverCenterFrequencyHz)
                <= sliceSet.sampleRateHz / 2 else { return false }
        state.demodulator.dopplerOffsetHz = offsetHz
        return true
    }

    /// Updates audio processing without discarding per-slice demodulation history.
    public func setAudioConfiguration(_ configuration: AudioDSPConfiguration?) {
        audioConfiguration = configuration
    }

    /// Retains demodulator history by stable slice ID. Receiver retunes reset every slice.
    public func update(_ set: VFOSet) {
        let receiverChanged = set.receiverCenterFrequencyHz != sliceSet.receiverCenterFrequencyHz
            || set.sampleRateHz != sliceSet.sampleRateHz
        var retained: [SliceState] = []
        retained.reserveCapacity(set.slices.count)
        for slice in set.slices {
            let previous = states.first { $0.configuration.id == slice.id }
            let demodulator = previous?.demodulator ?? Demodulator()
            if receiverChanged || set.selectedSliceID != slice.id ||
                previous?.configuration.centerFrequencyHz != slice.centerFrequencyHz ||
                previous?.configuration.mode != slice.mode {
                demodulator.dopplerOffsetHz = 0
            }
            retained.append(SliceState(configuration: slice, demodulator: demodulator))
        }
        states = retained
        sliceSet = set
        if receiverChanged {
            for state in states { state.demodulator.reset() }
        }
    }

    public func process(_ buffer: IQBuffer) -> Result {
        if buffer.discontinuity { reset() }
        let slices = states.map { state in
            let configuration = state.configuration
            let audio = state.demodulator.process(
                buffer,
                mode: configuration.mode,
                squelchDBFS: configuration.squelchDBFS,
                configuration: audioConfiguration,
                nfmConfiguration: configuration.nfmConfiguration,
                tunedFrequencyHz: configuration.centerFrequencyHz
            )
            return Output(
                id: configuration.id,
                configuration: configuration,
                audio: audio,
                nfmState: state.demodulator.nfmState,
                wfmStereoStatus: state.demodulator.wfmStereoStatus,
                rdsState: state.demodulator.rdsState
            )
        }
        return Result(selectedSliceID: sliceSet.selectedSliceID, slices: slices)
    }

    package func resetSlice(id: UUID) {
        states.first { $0.configuration.id == id }?.demodulator.reset()
    }

    public func reset() {
        for state in states { state.demodulator.reset() }
    }
}
