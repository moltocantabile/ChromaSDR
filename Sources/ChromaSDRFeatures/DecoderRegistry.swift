import ChromaSDRCore
import Foundation

public struct DecoderProgress: Sendable, Equatable {
    public let fraction: Double
    public let message: String?

    public init(fraction: Double, message: String? = nil) {
        self.fraction = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        self.message = message
    }
}

/// A decoder owns its state and is invoked only by the registry's serial worker.
public protocol DecoderTask: Sendable {
    associatedtype Input: Sendable
    associatedtype Output: Sendable

    var id: String { get }
    var maximumInputBytes: Int { get }
    func inputByteCount(_ input: Input) -> Int
    func decode(_ input: Input, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> Output
    func reset()
}

public extension DecoderTask {
    var maximumInputBytes: Int { 1_048_576 }
    func reset() {}
}

public enum DecoderJobState: String, Sendable {
    case idle, queued, running, completed, failed, cancelled
}

public struct DecoderJobSnapshot: Sendable {
    public let decoderID: String
    public let state: DecoderJobState
    public let activeJobID: UInt64?
    public let queuedJobID: UInt64?
    public let lastCompletedJobID: UInt64?
    public let lastCancelledJobID: UInt64?
    public let progress: DecoderProgress?
    public let output: (any Sendable)?
    public let lastError: String?
    public let pendingInputBytes: Int
    public let completedJobs: UInt64
    public let failedJobs: UInt64
    public let cancelledJobs: UInt64
    public let supersededInputs: UInt64
    public let rejectedInputs: UInt64
}

public struct DecoderRegistrySnapshot: Sendable {
    public let jobs: [DecoderJobSnapshot]
    public let activeJobID: UInt64?
    public let isIdle: Bool
}

public enum DecoderRegistryError: LocalizedError, Sendable {
    case invalidDecoderID
    case duplicateDecoder(String)
    case unknownDecoder(String)
    case registryAtCapacity(Int)
    case inputTypeMismatch(String)
    case invalidInputSize(String)
    case inputTooLarge(decoderID: String, bytes: Int, limit: Int)

    public var errorDescription: String? {
        switch self {
        case .invalidDecoderID:
            "Decoder IDs must be nonempty."
        case let .duplicateDecoder(id):
            "Decoder \(id) is already registered."
        case let .unknownDecoder(id):
            "Decoder \(id) is not registered."
        case let .registryAtCapacity(limit):
            "The decoder registry is limited to \(limit) decoders."
        case let .inputTypeMismatch(id):
            "The input type does not match decoder \(id)."
        case let .invalidInputSize(id):
            "Decoder \(id) returned an invalid input size."
        case let .inputTooLarge(id, bytes, limit):
            "Decoder \(id) input is \(bytes) bytes; the limit is \(limit)."
        }
    }
}

/// One serial background worker with one replaceable pending input per decoder.
/// Submitting newer input invalidates an older in-flight result for that decoder.
public final class DecoderRegistry: @unchecked Sendable {
    private struct Registration: Sendable {
        let maximumInputBytes: Int
        let inputByteCount: @Sendable (any Sendable) throws -> Int
        let decode: @Sendable (any Sendable, @escaping @Sendable (DecoderProgress) -> Void) throws -> any Sendable
        let reset: @Sendable () -> Void
    }

    private struct Job: Sendable {
        let id: UInt64
        let decoderID: String
        let generation: UInt64
        let input: any Sendable
        let byteCount: Int
    }

    private struct Reset: Sendable {
        let order: UInt64
        let decoderID: String
    }

    private enum WorkItem: Sendable {
        case job(Job)
        case reset(Reset)

        var decoderID: String {
            switch self {
            case let .job(job): job.decoderID
            case let .reset(reset): reset.decoderID
            }
        }
    }

    private struct MutableJob {
        var decoderID: String
        var generation: UInt64 = 0
        var state: DecoderJobState = .idle
        var progress: DecoderProgress?
        var output: (any Sendable)?
        var lastError: String?
        var lastCompletedJobID: UInt64?
        var lastCancelledJobID: UInt64?
        var completedJobs: UInt64 = 0
        var failedJobs: UInt64 = 0
        var cancelledJobs: UInt64 = 0
        var supersededInputs: UInt64 = 0
        var rejectedInputs: UInt64 = 0
    }

    private struct TypedTask<Task: DecoderTask>: Sendable {
        let task: Task

        func inputByteCount(_ input: any Sendable) throws -> Int {
            guard let typed = input as? Task.Input else {
                throw DecoderRegistryError.inputTypeMismatch(task.id)
            }
            return task.inputByteCount(typed)
        }

        func decode(_ input: any Sendable, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> any Sendable {
            guard let typed = input as? Task.Input else {
                throw DecoderRegistryError.inputTypeMismatch(task.id)
            }
            return try task.decode(typed, progress: progress)
        }

        func reset() {
            task.reset()
        }
    }

    private let maximumInputBytes: Int
    private let maximumRegisteredDecoders: Int
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "ChromaSDR.DecoderRegistry", qos: .utility)
    private var registrations: [String: Registration] = [:]
    private var jobs: [String: MutableJob] = [:]
    private var pending: [String: Job] = [:]
    private var resets: [String: Reset] = [:]
    private var worker: WorkItem?
    private var workerScheduled = false
    private var nextOperationID: UInt64 = 1
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    public init(maximumInputBytes: Int = 1_048_576, maximumRegisteredDecoders: Int = 16) {
        self.maximumInputBytes = max(1, maximumInputBytes)
        self.maximumRegisteredDecoders = max(1, maximumRegisteredDecoders)
    }

    public func register<Task: DecoderTask>(_ task: Task) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !task.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DecoderRegistryError.invalidDecoderID
        }
        guard registrations[task.id] == nil else {
            throw DecoderRegistryError.duplicateDecoder(task.id)
        }
        guard registrations.count < maximumRegisteredDecoders else {
            throw DecoderRegistryError.registryAtCapacity(maximumRegisteredDecoders)
        }
        let typed = TypedTask(task: task)
        registrations[task.id] = Registration(
            maximumInputBytes: min(maximumInputBytes, max(0, task.maximumInputBytes)),
            inputByteCount: { try typed.inputByteCount($0) },
            decode: { try typed.decode($0, progress: $1) },
            reset: { typed.reset() }
        )
        jobs[task.id] = MutableJob(decoderID: task.id)
    }

    @discardableResult
    public func submit<Input: Sendable>(_ input: Input, decoderID: String) throws -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        guard let registration = registrations[decoderID] else {
            throw DecoderRegistryError.unknownDecoder(decoderID)
        }
        let bytes: Int
        do {
            bytes = try registration.inputByteCount(input)
        } catch {
            jobs[decoderID]?.rejectedInputs += 1
            throw error
        }
        guard bytes >= 0 else {
            jobs[decoderID]?.rejectedInputs += 1
            throw DecoderRegistryError.invalidInputSize(decoderID)
        }
        guard bytes <= registration.maximumInputBytes else {
            jobs[decoderID]?.rejectedInputs += 1
            throw DecoderRegistryError.inputTooLarge(decoderID: decoderID, bytes: bytes, limit: registration.maximumInputBytes)
        }
        let id = nextOperationID
        nextOperationID &+= 1
        jobs[decoderID]?.generation &+= 1
        let job = Job(id: id, decoderID: decoderID,
                      generation: jobs[decoderID]?.generation ?? 0, input: input, byteCount: bytes)
        if pending[decoderID] != nil { jobs[decoderID]?.supersededInputs += 1 }
        pending[decoderID] = job
        jobs[decoderID]?.state = .queued
        jobs[decoderID]?.progress = nil
        jobs[decoderID]?.output = nil
        jobs[decoderID]?.lastError = nil
        jobs[decoderID]?.lastCompletedJobID = nil
        scheduleWorkerIfNeeded()
        return id
    }

    /// Cancels active and queued jobs, then resets task state on the existing
    /// serial worker before any job submitted after this call.
    public func reset(decoderID: String) {
        lock.lock()
        defer { lock.unlock() }
        guard registrations[decoderID] != nil else { return }
        cancelLocked(decoderID: decoderID)
        if var job = jobs[decoderID] {
            job.progress = nil
            job.output = nil
            job.lastError = nil
            job.lastCompletedJobID = nil
            if job.state != .cancelled { job.state = .idle }
            jobs[decoderID] = job
        }
        if resets[decoderID] == nil, !isResettingLocked(decoderID: decoderID) {
            resets[decoderID] = Reset(order: nextOperationID, decoderID: decoderID)
            nextOperationID &+= 1
        }
        scheduleWorkerIfNeeded()
    }

    /// Invalidates active and queued results. A running synchronous decoder finishes
    /// before the worker accepts another job, but its stale result is discarded.
    public func cancel(decoderID: String) {
        lock.lock()
        defer { lock.unlock() }
        cancelLocked(decoderID: decoderID)
    }

    public func cancelAll() {
        lock.lock()
        defer { lock.unlock() }
        for id in Array(jobs.keys) where pending[id] != nil || activeJobIDLocked(decoderID: id) != nil {
            cancelLocked(decoderID: id)
        }
    }

    public func snapshot() -> DecoderRegistrySnapshot {
        lock.lock()
        defer { lock.unlock() }
        let snapshots = jobs.values.map { job -> DecoderJobSnapshot in
            DecoderJobSnapshot(
                decoderID: job.decoderID,
                state: job.state,
                activeJobID: activeJobIDLocked(decoderID: job.decoderID),
                queuedJobID: pending[job.decoderID]?.id,
                lastCompletedJobID: job.lastCompletedJobID,
                lastCancelledJobID: job.lastCancelledJobID,
                progress: job.progress,
                output: job.output,
                lastError: job.lastError,
                pendingInputBytes: pending[job.decoderID]?.byteCount ?? 0,
                completedJobs: job.completedJobs,
                failedJobs: job.failedJobs,
                cancelledJobs: job.cancelledJobs,
                supersededInputs: job.supersededInputs,
                rejectedInputs: job.rejectedInputs
            )
        }.sorted { $0.decoderID < $1.decoderID }
        return DecoderRegistrySnapshot(
            jobs: snapshots,
            activeJobID: activeJobIDLocked(),
            isIdle: worker == nil && pending.isEmpty && resets.isEmpty
        )
    }

    public func waitUntilIdle() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if worker == nil && pending.isEmpty && resets.isEmpty {
                lock.unlock()
                continuation.resume()
            } else {
                idleWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    private func cancelLocked(decoderID: String) {
        guard var job = jobs[decoderID] else { return }
        let queued = pending.removeValue(forKey: decoderID)
        let activeID = activeJobIDLocked(decoderID: decoderID)
        guard queued != nil || activeID != nil else { return }
        job.generation &+= 1
        job.state = .cancelled
        job.progress = nil
        job.output = nil
        job.lastError = nil
        job.cancelledJobs &+= UInt64((queued == nil ? 0 : 1) + (activeID == nil ? 0 : 1))
        job.lastCancelledJobID = queued?.id ?? activeID
        jobs[decoderID] = job
    }

    private func scheduleWorkerIfNeeded() {
        guard !workerScheduled else { return }
        workerScheduled = true
        queue.async { [self] in drain() }
    }

    private func activeJobIDLocked(decoderID: String? = nil) -> UInt64? {
        guard case let .job(job)? = worker else { return nil }
        return decoderID == nil || job.decoderID == decoderID ? job.id : nil
    }

    private func isResettingLocked(decoderID: String) -> Bool {
        if case let .reset(reset)? = worker { return reset.decoderID == decoderID }
        return false
    }

    private func nextWorkItemLocked() -> WorkItem? {
        let job = pending.values.min(by: { $0.id < $1.id })
        let reset = resets.values.min(by: { $0.order < $1.order })
        switch (job, reset) {
        case let (.some(job), .some(reset)):
            return job.id < reset.order ? .job(job) : .reset(reset)
        case let (.some(job), .none):
            return .job(job)
        case let (.none, .some(reset)):
            return .reset(reset)
        case (.none, .none):
            return nil
        }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let next = nextWorkItemLocked() else {
                worker = nil
                workerScheduled = false
                let waiters = idleWaiters
                idleWaiters.removeAll()
                lock.unlock()
                for waiter in waiters { waiter.resume() }
                return
            }
            switch next {
            case let .job(job):
                pending.removeValue(forKey: job.decoderID)
                worker = .job(job)
                jobs[job.decoderID]?.state = .running
                jobs[job.decoderID]?.progress = DecoderProgress(fraction: 0)
            case let .reset(reset):
                resets.removeValue(forKey: reset.decoderID)
                worker = .reset(reset)
                if pending[reset.decoderID] == nil {
                    jobs[reset.decoderID]?.state = .idle
                }
            }
            let registration = registrations[next.decoderID]
            lock.unlock()

            let result: Result<any Sendable, Error>?
            do {
                switch next {
                case let .job(job):
                    guard let registration else { throw DecoderRegistryError.unknownDecoder(job.decoderID) }
                    result = .success(try registration.decode(job.input) { [self] progress in
                        report(progress, decoderID: job.decoderID, jobID: job.id, generation: job.generation)
                    })
                case .reset:
                    registration?.reset()
                    result = nil
                }
            } catch {
                result = .failure(error)
            }

            lock.lock()
            worker = nil
            if case let .reset(reset) = next, pending[reset.decoderID] == nil {
                jobs[reset.decoderID]?.state = .idle
            }
            if case let .job(job) = next, let result,
               var snapshot = jobs[job.decoderID], snapshot.generation == job.generation {
                switch result {
                case let .success(output):
                    snapshot.state = .completed
                    snapshot.progress = DecoderProgress(fraction: 1)
                    snapshot.output = output
                    snapshot.lastError = nil
                    snapshot.lastCompletedJobID = job.id
                    snapshot.completedJobs += 1
                case let .failure(error):
                    if error is CancellationError {
                        snapshot.state = .cancelled
                        snapshot.cancelledJobs += 1
                        snapshot.lastCancelledJobID = job.id
                    } else {
                        snapshot.state = .failed
                        snapshot.failedJobs += 1
                        snapshot.lastError = error.localizedDescription
                    }
                    snapshot.output = nil
                }
                jobs[job.decoderID] = snapshot
            }
            lock.unlock()
        }
    }

    private func report(_ progress: DecoderProgress, decoderID: String, jobID: UInt64, generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard case let .job(active)? = worker, active.id == jobID, active.decoderID == decoderID,
               jobs[decoderID]?.generation == generation else { return }
        jobs[decoderID]?.progress = progress
    }
}

/// Serial owner for a streaming AX.25 decoder. Share it only with its registry task.
public final class AX25Receiver: @unchecked Sendable {
    private let lock = NSLock()
    private var decoder = AX25Decoder()

    public init() {}

    public func process(_ audio: AudioBuffer, progress: ((Double) -> Void)? = nil) -> [AX25Packet] {
        lock.lock()
        defer { lock.unlock() }
        return decoder.process(audio, progress: progress)
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        decoder.reset()
    }
}

public struct AX25DecoderTask: DecoderTask {
    public let id = "ax25"
    private let receiver: AX25Receiver

    public init(receiver: AX25Receiver = AX25Receiver()) {
        self.receiver = receiver
    }

    public var maximumInputBytes: Int { 1_048_576 }

    public func inputByteCount(_ input: AudioBuffer) -> Int {
        input.samples.count * MemoryLayout<Float>.stride
    }

    public func decode(_ input: AudioBuffer, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> [AX25Packet] {
        progress(DecoderProgress(fraction: 0))
        let packets = receiver.process(input) { progress(DecoderProgress(fraction: $0)) }
        progress(DecoderProgress(fraction: 1))
        return packets
    }

    public func reset() {
        receiver.reset()
    }
}

/// Serial owner for a streaming POCSAG decoder. Share it only with its registry task.
public final class POCSAGReceiver: @unchecked Sendable {
    private let lock = NSLock()
    private var decoder: POCSAGDecoder

    public init(baudRate: POCSAGBaudRate = .baud1200) throws {
        decoder = try POCSAGDecoder(baudRate: baudRate)
    }

    public var baudRate: POCSAGBaudRate {
        lock.lock()
        defer { lock.unlock() }
        return decoder.baudRate
    }

    public func setBaudRate(_ baudRate: POCSAGBaudRate) throws {
        lock.lock()
        defer { lock.unlock() }
        guard decoder.baudRate != baudRate else { return }
        decoder = try POCSAGDecoder(baudRate: baudRate)
    }

    public func process(_ audio: AudioBuffer, progress: ((Double) -> Void)? = nil) -> [POCSAGMessage] {
        lock.lock()
        defer { lock.unlock() }
        return decoder.process(audio, progress: progress)
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        decoder.reset()
    }
}

public struct POCSAGDecoderTask: DecoderTask {
    public let id = "pocsag"
    public let receiver: POCSAGReceiver

    public init(receiver: POCSAGReceiver? = nil) throws {
        let receiver = try receiver ?? POCSAGReceiver()
        self.receiver = receiver
    }

    public var maximumInputBytes: Int { 1_048_576 }

    public func inputByteCount(_ input: AudioBuffer) -> Int {
        input.samples.count * MemoryLayout<Float>.stride
    }

    public func decode(_ input: AudioBuffer, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> [POCSAGMessage] {
        progress(DecoderProgress(fraction: 0))
        let messages = receiver.process(input) { progress(DecoderProgress(fraction: $0)) }
        progress(DecoderProgress(fraction: 1))
        return messages
    }

    public func reset() {
        receiver.reset()
    }
}

/// Serial owner for a streaming Morse decoder. Share it only with its registry task.
public final class MorseReceiver: @unchecked Sendable {
    private let lock = NSLock()
    private var decoder: MorseDecoder

    public init(configuration: MorseConfiguration = MorseConfiguration()) throws {
        decoder = try MorseDecoder(configuration: configuration)
    }

    public var configuration: MorseConfiguration {
        lock.lock()
        defer { lock.unlock() }
        return decoder.configuration
    }

    public func setConfiguration(_ configuration: MorseConfiguration) throws {
        lock.lock()
        defer { lock.unlock() }
        guard decoder.configuration != configuration else { return }
        decoder = try MorseDecoder(configuration: configuration)
    }

    public func process(_ audio: AudioBuffer, progress: ((Double) -> Void)? = nil) -> [MorseMessage] {
        lock.lock()
        defer { lock.unlock() }
        return decoder.process(audio, progress: progress)
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        decoder.reset()
    }
}

public struct MorseDecoderTask: DecoderTask {
    public let id = "morse"
    public let receiver: MorseReceiver

    public init(receiver: MorseReceiver? = nil) throws {
        self.receiver = try receiver ?? MorseReceiver()
    }

    public var maximumInputBytes: Int { 1_048_576 }

    public func inputByteCount(_ input: AudioBuffer) -> Int {
        input.samples.count * MemoryLayout<Float>.stride
    }

    public func decode(_ input: AudioBuffer, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> [MorseMessage] {
        progress(DecoderProgress(fraction: 0))
        let messages = receiver.process(input) { progress(DecoderProgress(fraction: $0)) }
        progress(DecoderProgress(fraction: 1))
        return messages
    }

    public func reset() {
        receiver.reset()
    }
}

/// Serial owner for a streaming DTMF decoder. Share it only with its registry task.
public final class DTMFReceiver: @unchecked Sendable {
    private let lock = NSLock()
    private var decoder: DTMFDecoder

    public init(configuration: DTMFConfiguration = DTMFConfiguration()) throws {
        decoder = try DTMFDecoder(configuration: configuration)
    }

    public var configuration: DTMFConfiguration {
        lock.lock()
        defer { lock.unlock() }
        return decoder.configuration
    }

    public func setConfiguration(_ configuration: DTMFConfiguration) throws {
        lock.lock()
        defer { lock.unlock() }
        guard decoder.configuration != configuration else { return }
        decoder = try DTMFDecoder(configuration: configuration)
    }

    public func process(_ audio: AudioBuffer, progress: ((Double) -> Void)? = nil) -> [DTMFMessage] {
        lock.lock()
        defer { lock.unlock() }
        return decoder.process(audio, progress: progress)
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        decoder.reset()
    }
}

public struct DTMFDecoderTask: DecoderTask {
    public let id = "dtmf"
    public let receiver: DTMFReceiver

    public init(receiver: DTMFReceiver? = nil) throws {
        self.receiver = try receiver ?? DTMFReceiver()
    }

    public var maximumInputBytes: Int { 1_048_576 }

    public func inputByteCount(_ input: AudioBuffer) -> Int {
        input.samples.count * MemoryLayout<Float>.stride
    }

    public func decode(_ input: AudioBuffer, progress: @escaping @Sendable (DecoderProgress) -> Void) throws -> [DTMFMessage] {
        progress(DecoderProgress(fraction: 0))
        let messages = receiver.process(input) { progress(DecoderProgress(fraction: $0)) }
        progress(DecoderProgress(fraction: 1))
        return messages
    }

    public func reset() {
        receiver.reset()
    }
}
