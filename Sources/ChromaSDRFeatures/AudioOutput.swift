import AVFoundation
import AudioToolbox
import ChromaSDRCore
import CoreAudio
import Foundation

public enum AudioOutputError: LocalizedError, Sendable {
    case invalidSampleRate(Double)
    case invalidOutputSampleRate(Double)
    case invalidBufferSampleRate(expected: Double, actual: Double)
    case unavailableOutput
    case engineStopped
    case bufferAllocation
    case invalidRenderRequest
    case invalidAudioBuffer
    case coreAudio(OSStatus)
    case noOutputDevices

    public var errorDescription: String? {
        switch self {
        case let .invalidSampleRate(rate):
            "Audio output requires 48 kHz audio; received \(rate) Hz."
        case let .invalidOutputSampleRate(rate):
            "Audio output supports 44.1, 48, or 96 kHz; received \(rate) Hz."
        case let .invalidBufferSampleRate(expected, actual):
            "Audio buffers require \(expected) Hz; received \(actual) Hz."
        case .unavailableOutput:
            "The audio output device is unavailable."
        case .engineStopped:
            "The audio engine stopped. Disable and enable audio to retry."
        case .bufferAllocation:
            "The audio output buffer could not be created."
        case .invalidRenderRequest:
            "Offline rendering requires a started engine, a matching channel layout and sample rate, and 1–4,096 frames."
        case .invalidAudioBuffer:
            "Audio buffers must contain complete mono or stereo frames."
        case let .coreAudio(status):
            "CoreAudio could not access the output device (OSStatus \(status))."
        case .noOutputDevices:
            "No audio output devices are available."
        }
    }
}

public enum AudioOutputState: String, Sendable, Equatable {
    case off, muted, on, unavailable
}

public struct AudioOutputSnapshot: Sendable, Equatable {
    public let state: AudioOutputState
    public let status: String
    public let lastError: String?
    public let isRunning: Bool
    public let volume: Float
    public let channelLayout: ChromaSDRCore.AudioChannelLayout
    /// Rate used for pending, submitted, completed, and dropped frame counts.
    public let outputSampleRateHz: Double
    /// Scheduled frames awaiting the renderer's completion callback.
    public let pendingFrames: Int
    public let pendingMilliseconds: Double
    /// Frames rejected because the bounded pending budget was full.
    public let droppedFrames: UInt64
    /// Frames successfully handed to the renderer.
    public let submittedFrames: UInt64
    /// Played-back frames on hardware; rendered frames in offline manual-rendering mode.
    public let completedFrames: UInt64
    public let requestedOutputDeviceID: AudioDeviceID?
    public let effectiveOutputDeviceID: AudioDeviceID?
    public let outputDeviceName: String?
    public let outputDeviceNotice: String?
}

public enum AudioOutputQueueLimits {
    public static let maximumPendingIQFrames = 1_048_576
    public static let maximumPendingPCMFrames = 48_000

    public static func admitsIQFrames(_ frameCount: Int, pendingFrames: Int) -> Bool {
        frameCount > 0 && pendingFrames >= 0 && frameCount <= maximumPendingIQFrames - pendingFrames
    }
}

/// The scheduling boundary keeps the live receiver independent of AVAudioEngine in tests.
public protocol AudioOutputRendering: Sendable {
    var isRunning: Bool { get }
    func setVolume(_ volume: Float)
    func start() throws
    func start(channelLayout: ChromaSDRCore.AudioChannelLayout) throws
    func start(channelLayout: ChromaSDRCore.AudioChannelLayout, sampleRateHz: Double) throws
    /// Completion must represent rendered/played output, not merely data consumed by the player.
    func schedule(_ buffer: ChromaSDRCore.AudioBuffer, completion: @escaping @Sendable () -> Void) throws
    func stop()
}

public extension AudioOutputRendering {
    func start(channelLayout: ChromaSDRCore.AudioChannelLayout) throws { try start() }
    func start(channelLayout: ChromaSDRCore.AudioChannelLayout, sampleRateHz: Double) throws {
        try start(channelLayout: channelLayout)
    }
}

public protocol AudioOutputDeviceRouting: AudioOutputRendering {
    var requestedOutputDeviceID: AudioDeviceID? { get }
    var effectiveOutputDeviceID: AudioDeviceID? { get }
    var outputDeviceName: String? { get }
    var outputDeviceNotice: String? { get }
    func setOutputDevice(_ deviceID: AudioDeviceID?) throws
    func refreshOutputDevice() throws -> Bool
}

/// Bounded live audio scheduling. Late buffers are dropped instead of growing speaker latency.
public actor AudioOutput {
    public static let sampleRateHz = 48_000.0
    public static let supportedOutputSampleRatesHz: [Double] = [44_100, 48_000, 96_000]

    public static func isSupportedOutputSampleRate(_ sampleRateHz: Double) -> Bool {
        supportedOutputSampleRatesHz.contains(sampleRateHz)
    }

    private let renderer: any AudioOutputRendering
    private let frameLimitOverride: Int?
    private let resampler = PlaybackAudioResampler()
    private var enabled = false
    private var hasBeenEnabled = false
    private var running = false
    private var volume: Float = 0.5
    private var channelLayout: ChromaSDRCore.AudioChannelLayout = .mono
    private var outputSampleRateHz = AudioOutput.sampleRateHz
    private var failure: String?
    private var pendingFrames = 0
    private var droppedFrames: UInt64 = 0
    private var submittedFrames: UInt64 = 0
    private var completedFrames: UInt64 = 0
    private var generation: UInt64 = 0

    /// The default budget is 250 ms at the selected speaker rate. Explicit limits count output frames.
    public init(
        renderer: any AudioOutputRendering = AVAudioEngineRenderer(),
        maximumPendingFrames: Int? = nil
    ) {
        self.renderer = renderer
        self.frameLimitOverride = maximumPendingFrames.map { max(1, $0) }
    }

    public var isEnabled: Bool { enabled }
    public var outputDeviceID: AudioDeviceID? {
        (renderer as? any AudioOutputDeviceRouting)?.requestedOutputDeviceID
    }

    public func configure(
        enabled: Bool,
        volume: Double,
        channelLayout: ChromaSDRCore.AudioChannelLayout = .mono,
        outputSampleRateHz: Double = AudioOutput.sampleRateHz
    ) {
        guard Self.isSupportedOutputSampleRate(outputSampleRateHz) else {
            self.enabled = false
            failure = AudioOutputError.invalidOutputSampleRate(outputSampleRateHz).localizedDescription
            stopPlayback()
            return
        }
        self.enabled = enabled
        self.volume = volume.isFinite ? Float(min(max(volume, 0), 1)) : 0
        renderer.setVolume(self.volume)
        let rateChanged = self.outputSampleRateHz != outputSampleRateHz
        let layoutChanged = self.channelLayout != channelLayout
        if rateChanged || layoutChanged {
            self.channelLayout = channelLayout
            if rateChanged {
                self.outputSampleRateHz = outputSampleRateHz
                submittedFrames = 0
                completedFrames = 0
                droppedFrames = 0
            }
            resampler.reset(rate: Self.sampleRateHz / outputSampleRateHz)
            stopPlayback()
        }
        if enabled {
            hasBeenEnabled = true
            failure = nil
            startIfNeeded()
        } else {
            stopPlayback()
        }
    }

    public func start(
        volume: Double = 1,
        channelLayout: ChromaSDRCore.AudioChannelLayout = .mono,
        outputSampleRateHz: Double = AudioOutput.sampleRateHz
    ) {
        configure(enabled: true, volume: volume, channelLayout: channelLayout,
                  outputSampleRateHz: outputSampleRateHz)
    }

    public func setMuted(_ muted: Bool) {
        configure(enabled: !muted, volume: Double(volume), channelLayout: channelLayout,
                  outputSampleRateHz: outputSampleRateHz)
    }

    public func setVolume(_ volume: Double) {
        self.volume = volume.isFinite ? Float(min(max(volume, 0), 1)) : 0
        renderer.setVolume(self.volume)
    }

    public func selectOutputDevice(_ deviceID: AudioDeviceID?) {
        guard let routing = renderer as? any AudioOutputDeviceRouting else { return }
        do {
            try routing.setOutputDevice(deviceID)
            failure = nil
            stopPlayback()
            if enabled { startIfNeeded() }
        } catch {
            fail(error)
        }
    }

    public func reconcileOutputDevice() {
        guard let routing = renderer as? any AudioOutputDeviceRouting else { return }
        do {
            let routeChanged = try routing.refreshOutputDevice()
            if routeChanged || failure != nil {
                failure = nil
                stopPlayback()
                if enabled { startIfNeeded() }
            } else if running && !renderer.isRunning {
                fail(AudioOutputError.engineStopped)
            }
        } catch {
            fail(error)
        }
    }

    public func stop() {
        enabled = false
        hasBeenEnabled = false
        failure = nil
        stopPlayback()
    }

    /// Discards queued playback and invalidates its completions before resuming.
    public func flush() {
        stopPlayback()
        if enabled { startIfNeeded() }
    }

    public func append(_ buffer: ChromaSDRCore.AudioBuffer) {
        guard enabled, !buffer.samples.isEmpty else { return }
        guard buffer.sampleRate == Self.sampleRateHz else {
            fail(AudioOutputError.invalidSampleRate(buffer.sampleRate))
            return
        }
        guard buffer.samples.count % buffer.channelLayout.channelCount == 0 else {
            fail(AudioOutputError.invalidAudioBuffer)
            return
        }
        guard failure == nil else { return }
        if channelLayout != buffer.channelLayout {
            channelLayout = buffer.channelLayout
            resampler.reset(rate: Self.sampleRateHz / outputSampleRateHz)
            stopPlayback()
        }
        if running && !renderer.isRunning {
            fail(AudioOutputError.engineStopped)
            return
        }
        if !running {
            startIfNeeded()
            guard running else { return }
        }
        let samples = outputSampleRateHz == Self.sampleRateHz ? buffer.samples : resampler.process(buffer)
        guard !samples.isEmpty else { return }
        let outputBuffer = ChromaSDRCore.AudioBuffer(
            samples: samples,
            sampleRate: outputSampleRateHz,
            channelLayout: buffer.channelLayout
        )
        let count = outputBuffer.frameCount
        // An empty queue can still accept one oversized offline buffer.
        let capacityLimit = max(frameLimitOverride ?? Int(outputSampleRateHz / 4), count)
        guard count <= capacityLimit - pendingFrames else {
            droppedFrames += UInt64(count)
            return
        }
        // A 32,768-sample RTL read at 225,001 S/s spans 146 ms. Waiting for its
        // final played-back callback leaves no room for the next read. Release
        // credits every 20 ms for long blocks, keeping ordinary reads intact.
        let longBlock = count > Int(outputSampleRateHz / 10)
        let unitLimit = frameLimitOverride ?? (longBlock ? Int(outputSampleRateHz / 50) : count)
        let scheduledGeneration = generation
        var offset = 0
        do {
            while offset < count {
                let unitCount = min(unitLimit, count - offset)
                let startSample = offset * outputBuffer.channelLayout.channelCount
                let endSample = (offset + unitCount) * outputBuffer.channelLayout.channelCount
                let unit = count <= unitLimit ? outputBuffer : ChromaSDRCore.AudioBuffer(
                    samples: Array(outputBuffer.samples[startSample..<endSample]),
                    sampleRate: outputBuffer.sampleRate,
                    channelLayout: outputBuffer.channelLayout
                )
                try scheduleUnit(unit, generation: scheduledGeneration)
                offset += unitCount
            }
        } catch {
            fail(error)
        }
    }

    private func scheduleUnit(_ buffer: ChromaSDRCore.AudioBuffer, generation scheduledGeneration: UInt64) throws {
        let count = buffer.frameCount
        pendingFrames += count
        submittedFrames += UInt64(count)
        do {
            try renderer.schedule(buffer) { [weak self] in
                Task { await self?.completed(frames: count, generation: scheduledGeneration) }
            }
        } catch {
            pendingFrames -= count
            submittedFrames -= UInt64(count)
            throw error
        }
    }

    public func snapshot() -> AudioOutputSnapshot {
        let state: AudioOutputState
        if failure != nil {
            state = .unavailable
        } else if enabled {
            state = running ? .on : .muted
        } else {
            state = hasBeenEnabled ? .muted : .off
        }
        let status: String
        switch state {
        case .off: status = "Audio off"
        case .muted: status = "Audio muted"
        case .on: status = "Audio on"
        case .unavailable: status = "Audio unavailable"
        }
        return AudioOutputSnapshot(
            state: state,
            status: status,
            lastError: failure,
            isRunning: running && renderer.isRunning,
            volume: volume,
            channelLayout: channelLayout,
            outputSampleRateHz: outputSampleRateHz,
            pendingFrames: pendingFrames,
            pendingMilliseconds: Double(pendingFrames) * 1_000 / outputSampleRateHz,
            droppedFrames: droppedFrames,
            submittedFrames: submittedFrames,
            completedFrames: completedFrames,
            requestedOutputDeviceID: (renderer as? any AudioOutputDeviceRouting)?.requestedOutputDeviceID,
            effectiveOutputDeviceID: (renderer as? any AudioOutputDeviceRouting)?.effectiveOutputDeviceID,
            outputDeviceName: (renderer as? any AudioOutputDeviceRouting)?.outputDeviceName,
            outputDeviceNotice: (renderer as? any AudioOutputDeviceRouting)?.outputDeviceNotice
        )
    }

    private func startIfNeeded() {
        guard enabled, failure == nil, !running else { return }
        do {
            try renderer.start(channelLayout: channelLayout, sampleRateHz: outputSampleRateHz)
            running = renderer.isRunning
            guard running else { throw AudioOutputError.unavailableOutput }
        } catch {
            fail(error)
        }
    }

    private func completed(frames: Int, generation scheduledGeneration: UInt64) {
        guard scheduledGeneration == generation else { return }
        pendingFrames = max(0, pendingFrames - frames)
        completedFrames += UInt64(frames)
    }

    private func fail(_ error: Error) {
        failure = error.localizedDescription
        stopPlayback()
    }

    private func stopPlayback() {
        renderer.stop()
        running = false
        pendingFrames = 0
        generation &+= 1
    }
}

/// AVAudioEngine implementation. All calls are serialized by the owning AudioOutput actor.
public final class AVAudioEngineRenderer: AudioOutputDeviceRouting, @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let offlineMixer = AVAudioMixerNode()
    private let manualRenderingFormat: AVAudioFormat?
    private let manualRenderingError: Error?
    private let defaults: UserDefaults
    public private(set) var requestedOutputDeviceID: AudioDeviceID?
    private var requestedOutputDeviceUID: String?
    private var usesSystemDefault = false
    private var resolvedOutputDevice: AudioOutputDevice?
    public private(set) var outputDeviceNotice: String?
    private var appliedOutputDeviceID: AudioDeviceID?
    private var applySystemDefaultOnStart = false
    public private(set) var channelLayout: ChromaSDRCore.AudioChannelLayout = .mono
    public private(set) var outputSampleRateHz: Double = AudioOutput.sampleRateHz

    public init(
        outputDeviceID: AudioDeviceID? = nil,
        restorePersistedDevice: Bool = true,
        defaults: UserDefaults = .standard,
        manualRenderingFormat: AVAudioFormat? = nil
    ) {
        self.manualRenderingFormat = manualRenderingFormat
        self.defaults = defaults
        self.requestedOutputDeviceID = outputDeviceID
        if outputDeviceID == nil, restorePersistedDevice, manualRenderingFormat == nil {
            requestedOutputDeviceUID = defaults.string(forKey: AudioDeviceCatalog.outputDeviceUIDKey)
            if let devices = try? AudioDeviceCatalog.outputDevices() {
                requestedOutputDeviceID = AudioDeviceCatalog.restoreOutputDeviceID(from: devices, defaults: defaults)
                usesSystemDefault = requestedOutputDeviceID == nil
            }
        } else {
            usesSystemDefault = outputDeviceID == nil
        }
        if let manualRenderingFormat {
            do {
                try engine.enableManualRenderingMode(.offline, format: manualRenderingFormat,
                                                     maximumFrameCount: 4_096)
                manualRenderingError = nil
            } catch {
                manualRenderingError = error
            }
        } else {
            manualRenderingError = nil
        }
    }

    public var isRunning: Bool { engine.isRunning }
    public var effectiveOutputDeviceID: AudioDeviceID? { resolvedOutputDevice?.id }
    public var outputDeviceName: String? { resolvedOutputDevice?.name }

    package var bufferCompletionCallbackType: AVAudioPlayerNodeCompletionCallbackType {
        manualRenderingFormat == nil ? .dataPlayedBack : .dataRendered
    }

    public func setVolume(_ volume: Float) {
        player.volume = volume
    }

    public func start() throws { try start(channelLayout: .mono) }

    public func start(channelLayout: ChromaSDRCore.AudioChannelLayout) throws {
        try start(channelLayout: channelLayout, sampleRateHz: AudioOutput.sampleRateHz)
    }

    public func start(channelLayout: ChromaSDRCore.AudioChannelLayout, sampleRateHz: Double) throws {
        guard AudioOutput.isSupportedOutputSampleRate(sampleRateHz) else {
            throw AudioOutputError.invalidOutputSampleRate(sampleRateHz)
        }
        if let manualRenderingError { throw manualRenderingError }
        if let manualRenderingFormat {
            guard manualRenderingFormat.sampleRate == sampleRateHz else {
                throw AudioOutputError.invalidRenderRequest
            }
            let expectedChannels: AVAudioChannelCount = channelLayout == .mono ? 1 : 2
            guard manualRenderingFormat.channelCount == expectedChannels else {
                throw AudioOutputError.invalidRenderRequest
            }
        }
        try resolveOutputDevice()
        if player.engine == nil || self.channelLayout != channelLayout || self.outputSampleRateHz != sampleRateHz {
            player.stop()
            engine.stop()
            if player.engine == nil { engine.attach(player) }
            if manualRenderingFormat != nil, offlineMixer.engine == nil { engine.attach(offlineMixer) }
            guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRateHz,
                                             channels: AVAudioChannelCount(channelLayout.channelCount)) else {
                throw AudioOutputError.bufferAllocation
            }
            if manualRenderingFormat != nil {
                // The main mixer adds an extra equal-power downmix to offline 44.1 kHz mono.
                engine.connect(player, to: offlineMixer, format: format)
                engine.connect(offlineMixer, to: engine.outputNode, format: format)
                offlineMixer.outputVolume = 1
            } else {
                engine.connect(player, to: engine.mainMixerNode, format: format)
            }
            self.channelLayout = channelLayout
            self.outputSampleRateHz = sampleRateHz
        }
        if manualRenderingFormat == nil, requestedOutputDeviceID != nil || applySystemDefaultOnStart {
            try applyResolvedOutputDevice()
            applySystemDefaultOnStart = false
        }
        if manualRenderingFormat == nil {
            engine.mainMixerNode.outputVolume = 1
        }
        try engine.start()
        guard engine.isRunning else {
            engine.stop()
            throw AudioOutputError.unavailableOutput
        }
        if manualRenderingFormat == nil {
            try updateEffectiveOutputDevice()
        }
    }

    public func setOutputDevice(_ deviceID: AudioDeviceID?) throws {
        let devices = try AudioDeviceCatalog.outputDevices()
        let defaultID = try AudioDeviceCatalog.defaultOutputDeviceID()
        let resolution = try AudioDeviceCatalog.resolve(requestedID: deviceID, defaultDeviceID: defaultID, devices: devices)
        let changed = requestedOutputDeviceID != deviceID || resolvedOutputDevice?.id != resolution.device.id
        let switchingToDefault = deviceID == nil && requestedOutputDeviceID != nil
        requestedOutputDeviceID = deviceID
        requestedOutputDeviceUID = resolution.selectedUID
        usesSystemDefault = deviceID == nil
        resolvedOutputDevice = resolution.device
        outputDeviceNotice = resolution.notice
        AudioDeviceCatalog.persistOutputDeviceID(
            deviceID,
            device: resolution.device.id == deviceID ? resolution.device : nil,
            defaults: defaults
        )
        if changed {
            applySystemDefaultOnStart = switchingToDefault
            player.stop()
            engine.stop()
            appliedOutputDeviceID = nil
        }
    }

    public func refreshOutputDevice() throws -> Bool {
        guard manualRenderingFormat == nil else { return false }
        let wasRunning = engine.isRunning
        let previousID = resolvedOutputDevice?.id
        try resolveOutputDevice()
        if previousID != resolvedOutputDevice?.id, requestedOutputDeviceID != nil || wasRunning {
            applySystemDefaultOnStart = requestedOutputDeviceID == nil
            player.stop()
            engine.stop()
            appliedOutputDeviceID = nil
            return wasRunning
        }
        if wasRunning {
            try updateEffectiveOutputDevice()
        }
        return false
    }

    public func schedule(_ buffer: ChromaSDRCore.AudioBuffer, completion: @escaping @Sendable () -> Void) throws {
        guard buffer.sampleRate == outputSampleRateHz else {
            throw AudioOutputError.invalidBufferSampleRate(expected: outputSampleRateHz, actual: buffer.sampleRate)
        }
        let frameCount = buffer.frameCount
        guard frameCount > 0, buffer.samples.count % buffer.channelLayout.channelCount == 0,
              frameCount <= Int(UInt32.max),
              let format = AVAudioFormat(standardFormatWithSampleRate: buffer.sampleRate,
                                         channels: AVAudioChannelCount(buffer.channelLayout.channelCount)),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let channels = pcm.floatChannelData else {
            throw AudioOutputError.bufferAllocation
        }
        pcm.frameLength = AVAudioFrameCount(frameCount)
        if pcm.format.isInterleaved {
            let channel = channels[0]
            for index in buffer.samples.indices {
                let sample = buffer.samples[index]
                channel[index] = sample.isFinite ? min(max(sample, -1), 1) : 0
            }
        } else {
            let channelCount = buffer.channelLayout.channelCount
            for channelIndex in 0..<channelCount {
                let channel = channels[channelIndex]
                for frame in 0..<frameCount {
                    let sample = buffer.samples[frame * channelCount + channelIndex]
                    channel[frame] = sample.isFinite ? min(max(sample, -1), 1) : 0
                }
            }
        }
        player.scheduleBuffer(pcm, completionCallbackType: bufferCompletionCallbackType) { _ in completion() }
        if !player.isPlaying { player.play() }
    }

    public func stop() {
        player.stop()
        engine.stop()
        appliedOutputDeviceID = nil
    }

    private func resolveOutputDevice() throws {
        guard manualRenderingFormat == nil else {
            resolvedOutputDevice = nil
            outputDeviceNotice = nil
            return
        }
        let devices = try AudioDeviceCatalog.outputDevices()
        restorePersistedDeviceIfNeeded(from: devices, defaults: defaults)
        let defaultID = try AudioDeviceCatalog.defaultOutputDeviceID()
        let resolution = try AudioDeviceCatalog.resolve(
            requestedID: requestedOutputDeviceID,
            defaultDeviceID: defaultID,
            devices: devices
        )
        resolvedOutputDevice = resolution.device
        outputDeviceNotice = resolution.notice
    }

    package func restorePersistedDeviceIfNeeded(from devices: [AudioOutputDevice], defaults: UserDefaults) {
        guard requestedOutputDeviceID == nil, !usesSystemDefault else { return }
        if let requestedOutputDeviceUID {
            requestedOutputDeviceID = devices.first(where: { $0.uid == requestedOutputDeviceUID })?.id
        } else {
            requestedOutputDeviceID = AudioDeviceCatalog.restoreOutputDeviceID(from: devices, defaults: defaults)
        }
        usesSystemDefault = requestedOutputDeviceID == nil
    }

    private func applyResolvedOutputDevice() throws {
        guard let device = resolvedOutputDevice, let audioUnit = engine.outputNode.audioUnit else {
            throw AudioOutputError.unavailableOutput
        }
        var deviceID = device.id
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else { throw AudioOutputError.coreAudio(status) }
        appliedOutputDeviceID = deviceID
    }

    private func updateEffectiveOutputDevice() throws {
        guard let audioUnit = engine.outputNode.audioUnit else { throw AudioOutputError.unavailableOutput }
        var deviceID: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitGetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            &size
        )
        guard status == noErr else { throw AudioOutputError.coreAudio(status) }
        guard deviceID != kAudioObjectUnknown else { throw AudioOutputError.unavailableOutput }
        if let devices = try? AudioDeviceCatalog.outputDevices(), let device = devices.first(where: { $0.id == deviceID }) {
            resolvedOutputDevice = device
        }
        appliedOutputDeviceID = deviceID
    }

    /// Hardware-free graph validation for probes and tests configured with manual rendering.
    public func renderOffline(frameCount: Int) throws -> [Float] {
        guard frameCount > 0, frameCount <= 4_096, let format = manualRenderingFormat,
              format.channelCount == 1 || format.channelCount == 2,
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)) else {
            throw AudioOutputError.invalidRenderRequest
        }
        let status = try engine.renderOffline(AVAudioFrameCount(frameCount), to: pcm)
        guard status != .error, let channels = pcm.floatChannelData else {
            throw AudioOutputError.unavailableOutput
        }
        let first = channels[0]
        let channelCount = Int(format.channelCount)
        if format.isInterleaved {
            return Array(UnsafeBufferPointer(start: first, count: Int(pcm.frameLength) * channelCount))
        }
        var output: [Float] = []
        output.reserveCapacity(Int(pcm.frameLength) * channelCount)
        for frame in 0..<Int(pcm.frameLength) {
            for channelIndex in 0..<channelCount {
                let channel = channels[channelIndex]
                output.append(channel[frame])
            }
        }
        return output
    }
}
