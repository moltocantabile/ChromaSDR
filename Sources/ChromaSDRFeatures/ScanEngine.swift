import ChromaSDRCore
import Foundation

public struct ScanConfiguration: Sendable, Equatable {
    public var startFrequency: Double
    public var endFrequency: Double
    public var stepHz: Double
    public var dwellSeconds: Double
    public var adaptive: Bool
    public var thresholdAboveFloor: Float
    public var minimumProminenceDB: Float

    public init(
        startFrequency: Double,
        endFrequency: Double,
        stepHz: Double,
        dwellSeconds: Double,
        adaptive: Bool = true,
        thresholdAboveFloor: Float = 12,
        minimumProminenceDB: Float = 6
    ) {
        self.startFrequency = startFrequency
        self.endFrequency = endFrequency
        self.stepHz = stepHz
        self.dwellSeconds = dwellSeconds
        self.adaptive = adaptive
        self.thresholdAboveFloor = thresholdAboveFloor
        self.minimumProminenceDB = minimumProminenceDB
    }

    var isValid: Bool {
        startFrequency.isFinite && startFrequency >= 0
            && endFrequency.isFinite && endFrequency >= startFrequency
            && stepHz.isFinite && stepHz > 0
            && dwellSeconds.isFinite && dwellSeconds >= 0 && dwellSeconds <= 86_400
            && thresholdAboveFloor.isFinite && thresholdAboveFloor >= 0
            && minimumProminenceDB.isFinite && minimumProminenceDB >= 0
    }

    func tunedFrequencies() -> UnfoldFirstSequence<Double> {
        sequence(first: startFrequency) { last in
            guard last < endFrequency else { return nil }
            let next = last + stepHz
            if next <= last || next >= endFrequency - stepHz * 1e-9 { return endFrequency }
            return next
        }
    }

    public func clamped(to range: ClosedRange<Double>) -> ScanConfiguration {
        guard range.lowerBound <= range.upperBound else { return self }
        var clamped = self
        clamped.startFrequency = min(max(startFrequency, range.lowerBound), range.upperBound)
        clamped.endFrequency = min(max(endFrequency, range.lowerBound), range.upperBound)
        return clamped
    }
}

public enum ScanEvent: Sendable, Equatable {
    case started(ScanConfiguration)
    case tuned(Double)
    case detected([DetectedSignal])
    case completed
    case failed(message: String)
}

public actor ScanEngine {
    private let device: any SDRDevice
    private let analyzer: SpectrumAnalyzer
    private var scanTask: Task<Void, Never>?
    // shortcut: report at most 8 peaks per tune, add a setting if dense-band scans need more.
    private static let maximumSignalsPerTune = 8

    public init(device: any SDRDevice, analyzer: SpectrumAnalyzer) {
        self.device = device
        self.analyzer = analyzer
    }

    public func scan(
        _ configuration: ScanConfiguration,
        base: ReceiverConfiguration
    ) -> AsyncStream<ScanEvent> {
        scanTask?.cancel()
        let previousTask = scanTask

        return AsyncStream { continuation in
            let task = Task {
                await previousTask?.value
                await self.run(configuration, base: base, continuation: continuation)
            }
            scanTask = task
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    public func stop() async {
        let task = scanTask
        task?.cancel()
        await task?.value
    }

    public static func dwellSeconds(
        for signals: [DetectedSignal],
        previousSignals: [DetectedSignal],
        configuration: ScanConfiguration
    ) -> Double {
        guard configuration.adaptive, !signals.isEmpty else {
            return configuration.dwellSeconds
        }
        let sameBins = signals.count == previousSignals.count && signals.allSatisfy { signal in
            previousSignals.contains { previous in
                abs(previous.frequencyHz - signal.frequencyHz) <= max(configuration.stepHz, 1)
            }
        }
        return configuration.dwellSeconds * (sameBins ? 2 : 4)
    }

    private func run(
        _ configuration: ScanConfiguration,
        base: ReceiverConfiguration,
        continuation: AsyncStream<ScanEvent>.Continuation
    ) async {
        guard !Task.isCancelled else {
            continuation.finish()
            return
        }
        guard configuration.isValid else {
            try? await device.update(configuration: base)
            continuation.yield(.failed(message: "The scan frequency range or dwell settings are invalid."))
            continuation.finish()
            return
        }
        guard base.sampleRate.isFinite, base.sampleRate > 0 else {
            continuation.yield(.failed(message: "The receiver sample rate is invalid."))
            continuation.finish()
            return
        }
        guard configuration.stepHz <= base.sampleRate else {
            continuation.yield(.failed(message: "The scan step exceeds the receiver sample-rate span and would leave coverage gaps."))
            continuation.finish()
            return
        }

        continuation.yield(.started(configuration))
        var initial = base
        initial.centerFrequency = configuration.startFrequency
        do {
            try await device.start(configuration: initial)
        } catch {
            try? await device.update(configuration: base)
            continuation.yield(.failed(message: error.localizedDescription))
            continuation.finish()
            return
        }
        // A remote radio may negotiate a decimator. Native devices can report a rounded
        // oscillator rate while continuing to label frames with the configured rate.
        let negotiatedRate = await device.readback()?.sampleRateHz
        var sampleIterator = device.samples().makeAsyncIterator()
        var previousSignals: [DetectedSignal] = []
        var finalEvent: ScanEvent = .completed

        for (index, frequency) in configuration.tunedFrequencies().enumerated() {
            guard !Task.isCancelled else { break }
            var tuned = base
            tuned.centerFrequency = frequency
            do {
                if index > 0 {
                    try await device.update(configuration: tuned)
                }
                continuation.yield(.tuned(frequency))

                var signals: [DetectedSignal] = []
                let dwellDeadline = ContinuousClock.now.advanced(by: .seconds(configuration.dwellSeconds))
                var slice: SpectrumSlice?
                while let buffer = await sampleIterator.next() {
                    guard !Task.isCancelled else { throw CancellationError() }
                    guard buffer.centerFrequency == frequency,
                          buffer.sampleRate == base.sampleRate || buffer.sampleRate == negotiatedRate else { continue }
                    guard configuration.stepHz <= buffer.sampleRate else {
                        throw SDRError.io("The scan step exceeds the negotiated rate and would leave coverage gaps.")
                    }
                    slice = analyzer.process(buffer)
                    if ContinuousClock.now >= dwellDeadline { break }
                }
                guard let slice else {
                    throw await device.lastError ?? SDRError.io("The device did not provide I/Q samples during the scan dwell.")
                }
                signals = SignalDetector.signals(
                    in: slice,
                    thresholdAboveFloor: configuration.thresholdAboveFloor,
                    minimumProminenceDB: configuration.minimumProminenceDB,
                    maxCount: Self.maximumSignalsPerTune
                )
                let adaptiveSeconds = Self.dwellSeconds(
                    for: signals,
                    previousSignals: previousSignals,
                    configuration: configuration
                )
                let extraSeconds = adaptiveSeconds - configuration.dwellSeconds
                if extraSeconds > 0 {
                    let extraDeadline = ContinuousClock.now.advanced(by: .seconds(extraSeconds))
                    var activeSlice: SpectrumSlice?
                    while let buffer = await sampleIterator.next() {
                        guard !Task.isCancelled else { throw CancellationError() }
                        guard buffer.centerFrequency == frequency, buffer.sampleRate == slice.sampleRate else { continue }
                        activeSlice = analyzer.process(buffer)
                        if ContinuousClock.now >= extraDeadline { break }
                    }
                    guard let activeSlice else {
                        throw await device.lastError ?? SDRError.io("The device did not provide I/Q samples during adaptive dwell.")
                    }
                    signals = SignalDetector.signals(
                        in: activeSlice,
                        thresholdAboveFloor: configuration.thresholdAboveFloor,
                        minimumProminenceDB: configuration.minimumProminenceDB,
                        maxCount: Self.maximumSignalsPerTune
                    )
                }
                previousSignals = signals
                continuation.yield(.detected(signals))
            } catch {
                finalEvent = Task.isCancelled
                    ? .completed
                    : .failed(message: error.localizedDescription)
                break
            }
        }

        do {
            try await device.update(configuration: base)
        } catch {
            let reason: String
            if case let .failed(message) = finalEvent { reason = message + " " } else { reason = "" }
            finalEvent = .failed(message: reason + "Could not restore the original receiver configuration: \(error.localizedDescription)")
        }
        continuation.yield(finalEvent)
        continuation.finish()
    }
}
