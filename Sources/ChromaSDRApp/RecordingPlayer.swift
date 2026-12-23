import AVFoundation
import ChromaSDRCore
import ChromaSDRFeatures
import SwiftUI
import UniformTypeIdentifiers

struct RecordingSelection: Identifiable {
    let id = UUID()
    let url: URL
    var autoplay = false
}

/// Resolve the same identifiers in an in-process host without an external accessibility client.
package struct RecordingControlBounds: PreferenceKey {
    package static var defaultValue: [String: Anchor<CGRect>] { [:] }
    package static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

extension View {
    package func recordingControl(_ id: String) -> some View {
        accessibilityIdentifier("recording." + id)
            .anchorPreference(key: RecordingControlBounds.self, value: .bounds) { [id: $0] }
    }
}

/// Each player owns its renderer. Transport changes invalidate queued audio.
package final class PlaybackAudioOutput: @unchecked Sendable {
    package struct Station: Sendable {
        package let frequencyHz: Double
        let weakFM: Bool
        package let stereo: WFMStereoStatus
        package let rds: RDSState
    }

    package struct Snapshot: Sendable {
        let rmsDBFS: Float
        let status: String
        let failure: String?
        let outputDeviceName: String?
        let outputDeviceNotice: String?
        package var station: Station?
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "ChromaSDR.RecordingPlaybackAudio", qos: .userInitiated)
    private let renderer: any AudioOutputDeviceRouting
    private let demodulator = Demodulator()
    private let audioResampler = PlaybackAudioResampler()
    private var audioQueue = [IQBuffer]()
    private var audioFrames = 0
    private var scheduledAudioFrames = 0
    private var audioGeneration: UInt64 = 0
    private var isRetired = false
    private var enabled = false
    private var started = false
    private var volume: Float = 0.5
    private var rms: Float = -.infinity
    private var failure: String?
    private var mode: DemodulationMode?
    private var tunedFrequencyHz: Double?
    private var station: Station?
    private var audioDSP = AudioDSPConfiguration()
    private var channelLayout: ChromaSDRCore.AudioChannelLayout = .mono
    private var playbackRate: Double = 1

    package init(renderer: any AudioOutputDeviceRouting) {
        self.renderer = renderer
    }

    package var snapshot: Snapshot {
        queue.sync {
            lock.lock()
            defer { lock.unlock() }
            return makeSnapshot()
        }
    }

    private func makeSnapshot() -> Snapshot {
        let status: String
        if isRetired {
            status = "Audio off"
        } else if !enabled {
            status = "Audio muted"
        } else if failure != nil {
            status = "Audio unavailable"
        } else if started {
            status = "Audio on"
        } else {
            status = audioFrames + scheduledAudioFrames == 0 ? "Audio ready" : "Audio starting"
        }
        return Snapshot(
            rmsDBFS: rms,
            status: status,
            failure: failure,
            outputDeviceName: renderer.outputDeviceName,
            outputDeviceNotice: renderer.outputDeviceNotice,
            station: station
        )
    }

    func pause() {
        queue.async { [self] in
            if started { stop() }
        }
    }

    package func resetForSeek() {
        queue.async { [self] in
            stop()
            demodulator.reset()
            station = nil
        }
    }

    /// Natural EOF lets already scheduled PCM play back; transport changes invalidate the drain.
    func finishPlayback() async -> String? {
        if Task.isCancelled { return nil }
        let initialState = drainState()
        guard !initialState.retired, initialState.enabled, initialState.started else { return nil }
        let generation = initialState.generation
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        var pendingAtDeadline = 0
        while ContinuousClock.now < deadline {
            if Task.isCancelled { return nil }
            let state = drainState()
            guard !state.retired, state.generation == generation else { return nil }
            if let failure = state.failure {
                stop(generation: generation)
                return failure
            }
            pendingAtDeadline = state.pendingFrames
            if pendingAtDeadline == 0 {
                stop(generation: generation)
                return nil
            }
            guard state.started, state.isRunning else {
                stop(generation: generation)
                return AudioOutputError.engineStopped.localizedDescription
            }
            do { try await Task.sleep(for: .milliseconds(5)) } catch {
                stop(generation: generation)
                return nil
            }
        }
        stop(generation: generation)
        return pendingAtDeadline > 0 ? "Audio playback did not finish before the output deadline." : nil
    }

    private struct DrainState: Sendable {
        let generation: UInt64
        let pendingFrames: Int
        let enabled: Bool
        let started: Bool
        let isRunning: Bool
        let retired: Bool
        let failure: String?
    }

    private func drainState() -> DrainState {
        queue.sync {
            lock.lock()
            defer { lock.unlock() }
            return DrainState(
                generation: audioGeneration,
                pendingFrames: audioFrames + scheduledAudioFrames,
                enabled: enabled,
                started: started,
                isRunning: renderer.isRunning,
                retired: isRetired,
                failure: failure
            )
        }
    }

    private func stop(generation expectedGeneration: UInt64) {
        queue.sync {
            lock.lock()
            guard audioGeneration == expectedGeneration else {
                lock.unlock()
                return
            }
            lock.unlock()
            stop()
        }
    }

    package func selectOutputDevice(_ deviceID: AudioDeviceID?) {
        queue.async { [self] in
            do {
                try renderer.setOutputDevice(deviceID)
                lock.lock()
                failure = nil
                lock.unlock()
                // A route change can interrupt an EOF drain. Only a fresh buffer may restart output.
                stop()
            } catch {
                lock.lock()
                failure = error.localizedDescription
                lock.unlock()
                stop()
            }
        }
    }

    func refreshOutputDevice() {
        queue.async { [self] in
            do {
                let routeChanged = try renderer.refreshOutputDevice()
                lock.lock()
                let hadFailure = failure != nil
                lock.unlock()
                if routeChanged || hadFailure {
                    lock.lock()
                    failure = nil
                    lock.unlock()
                    stop()
                } else {
                    lock.lock()
                    let stoppedUnexpectedly = started && !renderer.isRunning
                    lock.unlock()
                    if stoppedUnexpectedly {
                        lock.lock()
                        failure = AudioOutputError.engineStopped.localizedDescription
                        lock.unlock()
                        stop()
                    }
                }
            } catch {
                lock.lock()
                failure = error.localizedDescription
                lock.unlock()
                stop()
            }
        }
    }

    func retire() {
        queue.async { [self] in
            lock.lock()
            isRetired = true
            enabled = false
            audioQueue.removeAll()
            audioFrames = 0
            lock.unlock()
            stop()
        }
    }

    private func start() throws {
        renderer.setVolume(volume)
        try renderer.start(channelLayout: channelLayout)
        lock.lock()
        started = renderer.isRunning
        lock.unlock()
        guard started else { throw AudioOutputError.unavailableOutput }
        processAudio()
    }

    private func startEngine() {
        do {
            try start()
        } catch {
            lock.lock()
            failure = error.localizedDescription
            started = false
            audioQueue.removeAll()
            audioFrames = 0
            lock.unlock()
            renderer.stop()
        }
    }

    private func processAudio() {
        while true {
            lock.lock()
            guard enabled, started, failure == nil, !audioQueue.isEmpty else {
                lock.unlock()
                return
            }
            let buffer = audioQueue.removeFirst()
            audioFrames -= buffer.count
            let activeMode = mode
            lock.unlock()
            guard let activeMode else { continue }
            let decodedFrameEstimate = max(1, Int((Double(buffer.count) * 48_000 / buffer.sampleRate).rounded(.up)))
            let pacedFrameEstimate = audioResampler.outputFrameCount(inputFrameCount: decodedFrameEstimate) + 1
            lock.lock()
            let hasEstimatedCapacity = scheduledAudioFrames + pacedFrameEstimate <= Self.maximumPendingAudioFrames
            lock.unlock()
            guard hasEstimatedCapacity else {
                lock.lock()
                audioQueue.insert(buffer, at: 0)
                audioFrames += buffer.count
                lock.unlock()
                return
            }
            guard let samples = demodulator.process(buffer, mode: activeMode, squelchDBFS: -.infinity,
                                                    configuration: audioDSP,
                                                    tunedFrequencyHz: tunedFrequencyHz) else { continue }
            if activeMode == .wfm, let tunedFrequencyHz {
                station = Station(frequencyHz: tunedFrequencyHz, weakFM: audioDSP.weakFM,
                                  stereo: demodulator.wfmStereoStatus, rds: demodulator.rdsState)
            }
            let pacedSamples = audioResampler.process(samples)
            let pacedBuffer = ChromaSDRCore.AudioBuffer(samples: pacedSamples, sampleRate: samples.sampleRate,
                                                        channelLayout: samples.channelLayout)
            rms = pacedBuffer.rmsDBFS
            lock.lock()
            let layoutChanged = channelLayout != pacedBuffer.channelLayout
            let active = enabled && started && failure == nil
            let hasCapacity = scheduledAudioFrames + pacedBuffer.frameCount <= Self.maximumPendingAudioFrames
            lock.unlock()
            guard active else { continue }
            if layoutChanged {
                channelLayout = pacedBuffer.channelLayout
                stop()
                do { try start() } catch {
                    lock.lock()
                    failure = error.localizedDescription
                    lock.unlock()
                    stop()
                    return
                }
            }
            guard hasCapacity else {
                // DSP state has advanced; replaying this I/Q buffer would duplicate audio.
                continue
            }
            lock.lock()
            let generation = audioGeneration
            let frameCount = pacedBuffer.frameCount
            scheduledAudioFrames += frameCount
            lock.unlock()
            do {
                try renderer.schedule(pacedBuffer) { [weak self] in
                    self?.scheduledBufferFinished(frames: frameCount, generation: generation)
                }
            } catch {
                lock.lock()
                scheduledAudioFrames = max(0, scheduledAudioFrames - frameCount)
                failure = error.localizedDescription
                lock.unlock()
                stop()
                return
            }
        }
    }

    private func scheduledBufferFinished(frames: Int, generation: UInt64) {
        lock.lock()
        if generation == audioGeneration {
            scheduledAudioFrames = max(0, scheduledAudioFrames - frames)
        }
        lock.unlock()
        queue.async { [self] in processAudio() }
    }

    private func stop() {
        renderer.stop()
        lock.lock()
        started = false
        audioQueue.removeAll()
        audioFrames = 0
        scheduledAudioFrames = 0
        audioGeneration &+= 1
        rms = -.infinity
        audioResampler.reset(rate: playbackRate)
        lock.unlock()
    }

    private static let maximumPendingAudioFrames = AudioOutputQueueLimits.maximumPendingPCMFrames
}

private enum PlaybackDecoder: String, CaseIterable {
    case sstv = "SSTV", ax25 = "AX.25", ais = "AIS", adsb = "ADS-B", uat = "UAT", wifi = "802.11a/g"

    func supports(rate: Double) -> Bool {
        switch self {
        case .sstv, .ax25: true
        case .ais: AISReceiver.ratesHz.contains(rate)
        case .adsb: ADSBReceiver.ratesHz.contains(rate)
        case .uat: UATReceiver.ratesHz.contains(rate)
        case .wifi: rate == 20e6 || rate == 30.72e6
        }
    }

    static func initial(for metadata: IQRecordingMetadata) -> Self {
        if metadata.centerFrequency == ADSBReceiver.frequencyHz, adsb.supports(rate: metadata.sampleRate) { return .adsb }
        if metadata.centerFrequency == UATReceiver.frequencyHz, uat.supports(rate: metadata.sampleRate) { return .uat }
        if metadata.centerFrequency == AISReceiver.centerHz, ais.supports(rate: metadata.sampleRate) { return .ais }
        return .sstv
    }
}

/// Owned by the playback worker. Decoding stays independent of the speaker mode and speed.
package final class PlaybackPacketDecoder {
    private let demodulator = Demodulator()
    private let decoder = AX25Decoder()
    package private(set) var packets: [ReceiverPacketSnapshot] = []
    package private(set) var count = 0

    package init() {}

    package func process(_ buffer: IQBuffer, atEnd: Bool) {
        if buffer.discontinuity {
            demodulator.reset()
            decoder.reset()
        }
        guard let audio = demodulator.process(
            buffer, mode: .fm, squelchDBFS: -.infinity, nfmConfiguration: NFMConfiguration()
        ) else {
            demodulator.reset()
            decoder.reset()
            return
        }
        var received = decoder.process(audio)
        if atEnd {
            // Drain the 40-sample lookahead for a flag ending at the recording boundary.
            received += decoder.process(AudioBuffer(samples: [Float](repeating: 0, count: 40), sampleRate: 48_000))
            decoder.finish()
        }
        guard !received.isEmpty else { return }
        count += received.count
        packets.append(contentsOf: received.map { ReceiverPacketSnapshot(packet: $0) })
        if packets.count > 64 { packets.removeFirst(packets.count - 64) }
    }
}

/// Pull every chunk on one worker. Only the latest display snapshot crosses to the UI.
private actor RecordingPlayback {
    struct Snapshot: Sendable {
        let spectrum: SpectrumSlice?
        let video: SSTVSnapshot
        let progress: IQPlaybackProgress
        let managementFrame: LegacyWiFiFrame?
        let frameCount: Int
        let packets: [ReceiverPacketSnapshot]
        let aircraft: ADSBSnapshot
        let shipping: AISSnapshot
        var audio: PlaybackAudioOutput.Snapshot
    }

    private let source: IQPlaybackSource
    private let analyzer: SpectrumAnalyzer
    private let audio: PlaybackAudioOutput
    private let receiver = SSTVReceiver()
    private let wifi: LegacyWiFiDecoder?
    private let packetDecoder: PlaybackPacketDecoder?
    private let adsb: ADSBReceiver?
    private let uat: UATReceiver?
    private let ais: AISReceiver?
    private var shipping = AISSnapshot()
    private var aircraft = ADSBSnapshot()
    private var lastFrame: LegacyWiFiFrame?
    private var frameCount = 0
    private var video = SSTVSnapshot()
    private var spectrum: SpectrumSlice?

    let decoder: PlaybackDecoder

    init(url: URL, decoder requested: PlaybackDecoder?, audio: PlaybackAudioOutput, reference: ADSBReference?) throws {
        let header = try IQRecorder.loadMetadata(from: url)
        let decoder = requested ?? PlaybackDecoder.initial(for: header)
        self.decoder = decoder
        wifi = decoder == .wifi ? try LegacyWiFiDecoder() : nil
        packetDecoder = decoder == .ax25 ? PlaybackPacketDecoder() : nil
        adsb = decoder == .adsb ? ADSBReceiver(reference: reference) : nil
        uat = decoder == .uat ? UATReceiver() : nil
        ais = decoder == .ais ? AISReceiver() : nil
        let frames = Int(min(65_536, max(2_048, header.sampleRate * 0.04)))
        source = try IQPlaybackSource(dataFileURL: url, chunkFrameCount: frames)
        analyzer = SpectrumAnalyzer(fftSize: min(2_048, source.metadata.frameCount))
        self.audio = audio
    }

    func start(offset: Int) async throws -> IQRecordingMetadata {
        try await source.seek(frameOffset: offset)
        return source.metadata
    }

    func pause() async { await source.pause() }

    func next(rate: Double, audioConfiguration: @MainActor @Sendable () -> PlaybackAudioConfiguration?) async throws -> Snapshot {
        try await source.play()
        try await source.setRateMultiplier(rate)
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(50))
        repeat {
            guard let buffer = try await source.next() else { break }
            if buffer.count >= analyzer.fftSize { spectrum = analyzer.process(buffer) }
            if let wifi {
                let frames = try wifi.process(buffer)
                frameCount += frames.count
                if let last = frames.last { lastFrame = last }
            } else if let ais {
                shipping = ais.process(buffer)
            } else if let adsb {
                aircraft = adsb.process(buffer)
            } else if let uat {
                aircraft = uat.process(buffer)
            } else if let packetDecoder {
                let progress = await source.progress
                packetDecoder.process(buffer, atEnd: progress.frameOffset == progress.frameCount)
                frameCount = packetDecoder.count
            } else {
                let frame = receiver.process(buffer)
                video.update(from: receiver, frame: frame)
            }
            guard let configuration = await audioConfiguration() else { break }
            if await audio.process(buffer, rate: rate, configuration: configuration) {
                await source.primeAudio()
            }
        } while ContinuousClock.now < deadline
        return Snapshot(spectrum: spectrum, video: video, progress: await source.progress,
                        managementFrame: lastFrame, frameCount: frameCount,
                        packets: packetDecoder?.packets ?? [], aircraft: aircraft, shipping: shipping, audio: audio.snapshot)
    }
}

package struct PlaybackAudioConfiguration: Sendable {
    let enabled: Bool
    let mode: DemodulationMode
    let volume: Double
    let tunedFrequencyHz: Double?
    let dsp: AudioDSPConfiguration

    package init(
        enabled: Bool, mode: DemodulationMode, volume: Double,
        weakFM: Bool = false, noiseReduction: Bool = false, music: Bool = false,
        tunedFrequencyHz: Double? = nil
    ) {
        self.enabled = enabled
        self.mode = mode
        self.volume = volume
        self.tunedFrequencyHz = tunedFrequencyHz
        dsp = AudioDSPConfiguration(
            noiseReduction: mode == .wfm && noiseReduction ? .init(profile: weakFM && music ? .music : .standard) : nil,
            weakFM: mode == .wfm && weakFM
        )
    }
}

extension PlaybackState {
    var audioConfiguration: PlaybackAudioConfiguration {
        PlaybackAudioConfiguration(
            enabled: audioEnabled, mode: audioMode, volume: audioVolume,
            weakFM: weakFM, noiseReduction: noiseReduction, music: music, tunedFrequencyHz: tunedFrequencyHz
        )
    }
}

extension PlaybackAudioOutput {
    /// Only bounded I/Q buffers cross to the audio queue; DSP and rendering stay there.
    /// Returns true when the renderer starts with a fresh queue.
    @discardableResult
    package func process(_ buffer: IQBuffer, rate: Double, configuration: PlaybackAudioConfiguration) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                lock.lock()
                let retired = isRetired
                lock.unlock()
                guard !retired else { continuation.resume(returning: false); return }
                let frequencyHz = configuration.tunedFrequencyHz ?? buffer.centerFrequency
                guard abs(frequencyHz - buffer.centerFrequency) <= buffer.sampleRate / 2 else {
                    stop()
                    station = nil
                    continuation.resume(returning: false)
                    return
                }
                lock.lock()
                let retuned = mode != configuration.mode || tunedFrequencyHz != frequencyHz
                if retuned || !configuration.enabled || buffer.discontinuity || audioDSP.weakFM != configuration.dsp.weakFM {
                    station = nil
                }
                tunedFrequencyHz = frequencyHz
                let demodulationChanged = retuned || audioDSP != configuration.dsp
                let rateChanged = playbackRate != rate
                let nextLayout: ChromaSDRCore.AudioChannelLayout = configuration.mode == .wfm ? .stereo : .mono
                let layoutChanged = channelLayout != nextLayout
                channelLayout = nextLayout
                playbackRate = rate
                audioResampler.setRate(rate)
                enabled = configuration.enabled
                volume = Float(min(max(configuration.volume, 0), 1))
                mode = configuration.mode
                audioDSP = configuration.dsp
                let shouldReset = !enabled || buffer.discontinuity || demodulationChanged || rateChanged || layoutChanged
                lock.unlock()
                renderer.setVolume(volume)
                if shouldReset { stop() }
                // A recording gap marks the first valid samples after the break.
                if buffer.discontinuity { demodulator.reset() }
                lock.lock()
                let shouldStart = configuration.enabled && !started && failure == nil
                lock.unlock()
                if shouldStart { startEngine() }
                lock.lock()
                let active = enabled && started && failure == nil
                    && AudioOutputQueueLimits.admitsIQFrames(buffer.count, pendingFrames: audioFrames)
                if active {
                    audioQueue.append(buffer)
                    audioFrames += buffer.count
                }
                lock.unlock()
                processAudio()
                continuation.resume(returning: shouldStart && active)
            }
        }
    }
}

package struct RecordingPlayer: View {
    let url: URL
    private let close: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: PlaybackState

    package init(url: URL, audioOutput: PlaybackAudioOutput? = nil, close: (() -> Void)? = nil) {
        self.url = url
        self.close = close
        _model = StateObject(wrappedValue: PlaybackState(audioOutput: audioOutput))
    }

    // A dedicated host keeps playback's changing accessibility tree independent of the receiver workspace.
    static func present(url: URL, in window: NSWindow) {
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 600),
                             styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.title = "I/Q Playback"
        let player = RecordingPlayer(url: url) { [weak sheet] in
            guard let sheet else { return }
            sheet.sheetParent?.endSheet(sheet)
        }
        sheet.contentViewController = NSHostingController(rootView: player.environment(\.accessibilityEnabled, true))
        window.beginSheet(sheet) { _ in
            sheet.contentViewController = nil
            sheet.close()
        }
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("I/Q Playback", systemImage: "waveform").font(.headline)
                Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                Spacer()
                Button("Done", action: finish)
                    .keyboardShortcut(model.showingPositionPlot || model.showingReference ? nil : .cancelAction)
            }
            if let error = model.error {
                ContentUnavailableView("Cannot Play Recording", systemImage: "exclamationmark.triangle", description: Text(error))
            } else if let metadata = model.metadata {
                HStack {
                    Text("Center \(formatHz(metadata.centerFrequency))")
                    Text("Span \(formatHz(metadata.sampleRate))")
                    Spacer()
                    Text(metadata.droppedSamples.map { "Queue loss · \($0) samples" } ?? "Queue loss unknown")
                }
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                HStack(spacing: 16) {
                    spectrumPanel(metadata)
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("Decoder", selection: $model.decoder) {
                            ForEach(PlaybackDecoder.allCases.filter { $0.supports(rate: metadata.sampleRate) }, id: \.self) { choice in
                                Text(choice.rawValue).tag(choice)
                            }
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: model.decoder) { _, _ in seek(to: 0) }
                        if model.decoder == .ais {
                            VesselList(snapshot: model.snapshot?.shipping ?? AISSnapshot(), plotPresented: $model.showingPositionPlot)
                        } else if model.decoder == .uat {
                            AircraftList(snapshot: model.snapshot?.aircraft ?? ADSBSnapshot(), plotPresented: $model.showingPositionPlot)
                        } else if model.decoder == .adsb {
                            AircraftList(snapshot: model.snapshot?.aircraft ?? ADSBSnapshot(),
                                         plotPresented: $model.showingPositionPlot, referencePresented: $model.showingReference,
                                         reference: model.adsbReference) { reference in
                                model.adsbReference = reference
                                seek(to: 0)
                                model.playing = true
                            }
                        } else if model.decoder == .ax25 {
                            packetPanel
                        } else if model.decoder == .wifi {
                            Text("Verified frames · \(model.snapshot?.frameCount ?? 0)").font(.headline)
                            if let frame = model.snapshot?.managementFrame {
                                LabeledContent("SSID", value: frame.ssid ?? "—")
                                LabeledContent("BSSID", value: frame.bssid)
                                LabeledContent("Channel", value: frame.channel.map(String.init) ?? "—")
                                LabeledContent("Rate", value: "\(frame.rateMbps) Mb/s")
                                LabeledContent("Length", value: "\(frame.bytes.count) bytes")
                                LabeledContent("Carrier offset", value: formatHz(frame.carrierOffsetHz))
                                if let ppm = frame.sampleClockOffsetPPM {
                                    LabeledContent("Sample clock", value: String(format: "%+.1f ppm", ppm))
                                        .help("Estimated from OFDM pilots. Positive means the recorder sampled faster than the transmitter clock.")
                                }
                            } else {
                                Text("Waiting for a valid unprotected OFDM beacon or probe.")
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            SSTVPanel(snapshot: model.snapshot?.video ?? SSTVSnapshot())
                        }
                    }
                    .frame(width: 320)
                }
                .frame(height: 344)
                HStack(spacing: 8) {
                    Button { seek(to: 0) } label: { Image(systemName: "backward.end.fill") }
                        .accessibilityLabel("Return to start")
                        .recordingControl("rewind")
                    Button {
                        if model.position >= 1 { seek(to: 0); model.playing = true } else { model.playing.toggle() }
                    } label: { Image(systemName: model.playing ? "pause.fill" : "play.fill") }
                    .keyboardShortcut(.space, modifiers: [])
                    .accessibilityLabel(model.playing ? "Pause" : "Play")
                    .recordingControl(model.playing ? "pause" : "play")
                    Text(String(format: "%.2f / %.2f s", model.position * metadata.durationSeconds, metadata.durationSeconds))
                        .monospacedDigit()
                    Slider(value: $model.position, in: 0...1) { editing in
                        model.dragging = editing
                        if !editing { seek(to: Int(model.position * Double(metadata.frameCount))) }
                    }
                    .accessibilityLabel("Recording position")
                    .recordingControl("seek")
                    Picker("Rate", selection: $model.speed) {
                        ForEach([0.5, 1.0, 2.0, 4.0], id: \.self) { rate in
                            Text(String(format: "%g×", rate)).tag(rate)
                        }
                    }
                    .frame(width: 96)
                }
                HStack(spacing: 8) {
                    Toggle("Audio", isOn: $model.audioEnabled)
                        .toggleStyle(.switch).controlSize(.small)
                        .accessibilityLabel("Enable playback audio")
                        .recordingControl(model.audioEnabled ? "audioEnabled" : "audio")
                    Picker("Audio mode", selection: $model.audioMode) {
                        ForEach(DemodulationMode.allCases.filter { $0 != .raw }) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 72)
                    .disabled(!model.audioEnabled)
                    .accessibilityLabel("Playback demodulation mode")
                    .recordingControl("audioMode")
                    if model.audioMode == .wfm {
                        Toggle("Weak FM", isOn: $model.weakFM)
                            .toggleStyle(.checkbox)
                            .disabled(!model.audioEnabled)
                            .help("Use a narrower FM channel and mono audio for weak signals.")
                            .recordingControl("weakFM")
                        Toggle("Noise Reduction", isOn: $model.noiseReduction)
                            .toggleStyle(.checkbox)
                            .disabled(!model.audioEnabled)
                            .help("Reduce steady background noise in stereo or Weak FM audio by up to 12 dB.")
                            .recordingControl("noiseReduction")
                        Toggle("Music", isOn: Binding(
                            get: { model.music && model.weakFM && model.noiseReduction },
                            set: { model.music = $0 }
                        ))
                            .toggleStyle(.checkbox)
                            .disabled(!model.audioEnabled || !model.weakFM || !model.noiseReduction)
                            .help("With Weak FM and Noise Reduction enabled, preserve more musical detail.")
                            .recordingControl("music")
                    }
                    Image(systemName: "speaker.fill").font(.caption)
                    Slider(value: $model.audioVolume, in: 0...1)
                        .frame(maxWidth: 96)
                        .disabled(!model.audioEnabled)
                        .accessibilityLabel("Playback volume")
                        .recordingControl("audioVolume")
                    Text(String(format: "%d%%", Int(model.audioVolume * 100)))
                        .font(.caption.monospacedDigit()).frame(width: 32)
                    Spacer(minLength: 8)
                    Text(model.audioStatus)
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .accessibilityLabel("Playback audio status")
                        .recordingControl("audioStatus")
                    Text(model.audioRMSDBFS.map { String(format: "RMS %.1f dBFS", $0) } ?? "RMS —")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .frame(width: 104, alignment: .trailing)
                        .accessibilityLabel("Playback audio RMS")
                        .recordingControl("audioRMS")
                }
                HStack(spacing: 8) {
                    Text("Output").font(.caption).foregroundStyle(.secondary)
                    Picker("Playback output device", selection: Binding(
                        get: { model.outputDeviceID ?? AudioDeviceID(0) },
                        set: { model.selectOutputDevice($0 == 0 ? nil : $0) }
                    )) {
                        Text("System Default").tag(AudioDeviceID(0))
                        ForEach(model.outputDevices) { device in
                            Text(device.name)
                                .tag(device.id)
                                .disabled(!device.isAlive)
                                .help("\(device.manufacturer) · \(formatHz(device.sampleRateHz)) · \(device.channelCount) channels")
                        }
                        if let id = model.outputDeviceID, !model.outputDevices.contains(where: { $0.id == id }) {
                            Text("Unavailable (#\(id))").tag(id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 280)
                    .accessibilityLabel("Playback audio output device")
                    Button { model.refreshAudioOutputDevices() } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Refresh playback audio output devices")
                    if let device = model.effectiveOutputDevice {
                        Text("\(device.name) · \(formatHz(device.sampleRateHz)) · \(device.channelCount) ch")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                if let failure = model.snapshot?.audio.failure {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.red)
                }
                if let error = model.audioDrainError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.red)
                }
                if let notice = model.snapshot?.audio.outputDeviceNotice ?? model.audioOutputDeviceNotice {
                    Label(notice, systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption).foregroundStyle(.orange)
                }
                if let error = model.audioOutputDeviceError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.red)
                }
                Text("Click the spectrum to tune audio. Decoders stay at the recorded center. Seeking resets decoding. Switching decoders rewinds.")
                    .font(.caption).foregroundStyle(.secondary)
            } else { ProgressView("Opening recording…") }
        }
        .padding(24)
        .frame(width: 880, height: 600)
        .task(id: model.generation) { await play(from: model.seekOffset) }
        .task { await model.monitorAudioOutputDevices() }
        .onDisappear { model.stop() }
    }

    private func finish() {
        if let close { close() } else { dismiss() }
    }

    private func spectrumPanel(_ metadata: IQRecordingMetadata) -> some View {
        let frequency = model.tunedFrequencyHz ?? metadata.centerFrequency
        let span = SpectrumViewport(centerFrequencyHz: metadata.centerFrequency, sampleRateHz: metadata.sampleRate)
        let slice = model.snapshot?.spectrum
        return VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geometry in
                if let slice, !model.fallback {
                    SpectrumMetalView(binsDBFS: slice.binsDBFS, sampleRate: slice.sampleRate,
                                      centerFrequency: slice.centerFrequency, tunedFrequency: frequency,
                                      isRunning: model.playing, onTune: { model.tune(to: $0) },
                                      onRendererError: { message in
                                          if message != nil { Task { @MainActor in model.fallback = true } }
                                      })
                        .id(model.generation)
                        .accessibilityHidden(true)
                } else {
                    ZStack {
                        if let slice {
                            SpectrumViewportCanvas(binsDBFS: slice.binsDBFS, scale: .standard, viewport: span)
                        } else {
                            ContentUnavailableView("No Spectrum", systemImage: "waveform")
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { point in
                        model.tune(to: span.frequency(atNormalizedX: point.x / max(geometry.size.width, 1)))
                    }
                }
                Color.clear.recordingControl("playbackSpectrum").allowsHitTesting(false)
                // Keep the dial visible after seeking, while the previous spectrum is cleared.
                Image(systemName: "arrowtriangle.down.fill")
                    .font(.caption).foregroundStyle(.orange)
                    .recordingControl("playbackMarker")
                    .position(x: span.normalizedFrequency(frequency) * geometry.size.width, y: 8)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            HStack {
                Text("Tuned \(formatHz(frequency))")
                Spacer()
                if let slice {
                    Text(String(format: "Peak %.1f dBFS · %@", slice.peakDBFS, formatHz(slice.frequency(atBin: slice.peakIndex))))
                        .recordingControl("playbackPeak")
                }
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Text("Audio").foregroundStyle(.secondary)
                PlaybackFrequencyInput(model: model)
                    .frame(width: 112)
                    .help("Return tunes audio. Up and Down step by \(formatHz(model.tuningStepHz)). Hold Shift for ten steps.")
                    .recordingControl("playbackFrequency")
                Text("MHz").foregroundStyle(.secondary)
                Button("Tune") { model.tune() }.recordingControl("playbackTune")
                Button("Center") { model.tune(to: metadata.centerFrequency) }
                    .help("Return audio to the recording center")
                    .recordingControl("playbackCenter")
            }
            if let issue = model.frequency.issue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.red).recordingControl("playbackFrequencyError")
            }
            if model.audioMode == .wfm {
                let station = model.station
                let status = station.map { $0.stereo.isLocked ? "Stereo" : "Mono" } ?? "—"
                let pi = station?.rds.programmeIdentification.map { String(format: "%04X", $0) } ?? "—"
                Text("\(status)   RDS   PI \(pi)   PS \(station?.rds.programmeService ?? "—")")
                    .font(.callout.monospacedDigit()).recordingControl("playbackStation")
                Text("RT  \(station?.rds.radiotext ?? "—")")
                    .font(.caption).lineLimit(2, reservesSpace: true).textSelection(.enabled)
                    .recordingControl("playbackRadiotext")
            }
        }
    }

    private var packetPanel: some View {
        let packets = model.snapshot?.packets ?? []
        return VStack(alignment: .leading, spacing: 8) {
            Text("Verified packets · \(model.snapshot?.frameCount ?? 0)").font(.headline)
            Text("AX.25 / APRS · 1200 baud FM at recording center")
                .font(.caption).foregroundStyle(.secondary)
            if packets.isEmpty {
                ContentUnavailableView(model.position >= 1 ? "No Packets Found" : "Waiting for Packets",
                                       systemImage: "antenna.radiowaves.left.and.right")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(packets.reversed()) { item in
                            PacketRow(item: item).textSelection(.enabled)
                        }
                    }
                }
                .accessibilityLabel("AX.25 and APRS packet list")
            }
        }
    }

    private func seek(to offset: Int) {
        model.reset()
        model.seekOffset = min(offset, model.metadata?.frameCount ?? 0)
        model.generation = UUID()
        model.position = Double(model.seekOffset) / Double(max(1, model.metadata?.frameCount ?? 0))
        model.snapshot = nil
    }

    private func play(from offset: Int) async {
        let generation = model.generation
        do {
            let decoder = model.metadata == nil ? nil : model.decoder
            let reference = model.adsbReference
            let audio = model.audioOutput
            let worker = try await Task.detached {
                try RecordingPlayback(url: url, decoder: decoder, audio: audio, reference: reference)
            }.value
            let header = try await worker.start(offset: offset)
            try Task.checkCancellation()
            guard model.generation == generation else { return }
            guard header.frameCount > 0 else { throw SDRError.io("This recording contains no samples.") }
            model.decoder = worker.decoder
            if model.metadata == nil { model.frequency = ReceiverFrequencyEntry(header.centerFrequency) }
            model.metadata = header
            while !Task.isCancelled {
                if model.dragging || !model.playing {
                    model.playing = false
                    model.audioOutput.pause()
                    await worker.pause()
                    try await Task.sleep(for: .milliseconds(50))
                    continue
                }
                let next = try await worker.next(rate: model.speed) { [model] in
                    guard !Task.isCancelled, model.generation == generation, model.playing, !model.dragging else { return nil }
                    return model.audioConfiguration
                }
                try Task.checkCancellation()
                guard model.generation == generation else { return }
                model.snapshot = next
                if !model.dragging { model.position = next.progress.fractionComplete }
                if next.progress.frameOffset == header.frameCount {
                    model.playing = false
                    let drainFailure = await model.audioOutput.finishPlayback()
                    try Task.checkCancellation()
                    guard model.generation == generation else { return }
                    model.audioDrainError = drainFailure
                    var finished = next
                    finished.audio = model.audioOutput.snapshot
                    model.snapshot = finished
                    break
                }
            }
        } catch {
            guard model.generation == generation, !Task.isCancelled else { return }
            model.audioOutput.pause()
            if !Task.isCancelled { model.error = error.localizedDescription }
        }
    }
}

// The field editor consumes vertical arrows before SwiftUI keyboard handlers.
private struct PlaybackFrequencyInput: NSViewRepresentable {
    @ObservedObject var model: PlaybackState

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.delegate = context.coordinator
        field.usesSingleLineMode = true
        field.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        field.setAccessibilityLabel("Playback audio frequency in MHz")
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        if field.stringValue != model.frequency.text { field.stringValue = model.frequency.text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(model) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let model: PlaybackState
        init(_ model: PlaybackState) { self.model = model }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { model.frequency.text = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard let center = model.metadata?.centerFrequency else { return false }
            let current = model.tunedFrequencyHz ?? center
            switch command {
            case #selector(NSResponder.insertNewline(_:)):
                model.tune()
                if model.frequency.issue == nil { control.window?.makeFirstResponder(nil) }
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                model.frequency = ReceiverFrequencyEntry(current)
                control.window?.makeFirstResponder(nil)
                return true
            case #selector(NSResponder.moveUp(_:)): model.tune(to: current + model.tuningStepHz)
            case #selector(NSResponder.moveDown(_:)): model.tune(to: current - model.tuningStepHz)
            case #selector(NSResponder.moveUpAndModifySelection(_:)): model.tune(to: current + 10 * model.tuningStepHz)
            case #selector(NSResponder.moveDownAndModifySelection(_:)): model.tune(to: current - 10 * model.tuningStepHz)
            default: return false
            }
            textView.string = model.frequency.text
            textView.selectAll(nil)
            return true
        }
    }
}

@MainActor
private final class PlaybackState: ObservableObject {
    @Published var metadata: IQRecordingMetadata?
    @Published var snapshot: RecordingPlayback.Snapshot?
    @Published var error: String?
    @Published var decoder: PlaybackDecoder = .sstv
    @Published var showingPositionPlot = false
    @Published var showingReference = false
    @Published var adsbReference: ADSBReference?
    @Published var playing = true
    @Published var speed = 1.0
    @Published var seekOffset = 0
    @Published var generation = UUID()
    @Published var dragging = false
    @Published var position = 0.0
    @Published var fallback = false
    @Published var audioEnabled = false
    @Published var audioMode = DemodulationMode.fm
    @Published var weakFM = false
    @Published var noiseReduction = false
    @Published var music = false
    @Published var frequency = ReceiverFrequencyEntry(0)
    @Published var tunedFrequencyHz: Double?
    @Published var audioVolume = 0.5
    @Published var audioDrainError: String?
    @Published private(set) var outputDeviceID: AudioDeviceID?
    @Published private(set) var outputDevices: [AudioOutputDevice] = []
    @Published private(set) var effectiveOutputDevice: AudioOutputDevice?
    @Published private(set) var audioOutputDeviceNotice: String?
    @Published private(set) var audioOutputDeviceError: String?

    var audioStatus: String {
        if !audioEnabled { return "Audio muted" }
        if !playing { return position >= 1 ? "Audio ended" : "Audio paused" }
        if snapshot == nil { return "Audio ready" }
        return snapshot?.audio.status ?? "Audio ready"
    }
    var audioRMSDBFS: Float? { audioEnabled && playing ? snapshot?.audio.rmsDBFS : nil }
    var tuningStepHz: Double { audioMode == .wfm ? 10_000 : 1_000 }

    var station: PlaybackAudioOutput.Station? {
        guard audioEnabled, audioMode == .wfm, let current = snapshot?.audio.station,
              current.weakFM == weakFM, current.frequencyHz == (tunedFrequencyHz ?? metadata?.centerFrequency)
        else { return nil }
        return current
    }

    func tune(to targetHz: Double? = nil) {
        guard let metadata else { return }
        let center = metadata.centerFrequency
        let halfSpan = metadata.sampleRate / 2
        let range = (center - halfSpan)...(center + halfSpan)
        let hz: Double
        if let targetHz {
            hz = targetHz == center ? center : min(range.upperBound, max(range.lowerBound, targetHz.rounded()))
            frequency = ReceiverFrequencyEntry(hz)
        } else {
            guard let submitted = frequency.submit(rangeHz: range) else { return }
            hz = submitted
        }
        guard hz != (tunedFrequencyHz ?? center) else { return }
        tunedFrequencyHz = hz
        snapshot?.audio.station = nil
        audioOutput.resetForSeek()
    }

    func stop() {
        reset()
        audioOutput.retire()
    }

    func reset() {
        generation = UUID()
        playing = false
        audioOutput.resetForSeek()
        snapshot = nil
        audioDrainError = nil
    }

    let audioOutput: PlaybackAudioOutput

    init(audioOutput: PlaybackAudioOutput?) {
        let devices = (try? AudioDeviceCatalog.outputDevices()) ?? []
        outputDevices = devices
        let restoredID = AudioDeviceCatalog.restoreOutputDeviceID(from: devices)
        outputDeviceID = restoredID
        if let restoredID, let defaultID = try? AudioDeviceCatalog.defaultOutputDeviceID(),
           let resolution = try? AudioDeviceCatalog.resolve(requestedID: restoredID, defaultDeviceID: defaultID, devices: devices) {
            effectiveOutputDevice = resolution.device
            audioOutputDeviceNotice = resolution.notice
        } else if let defaultID = try? AudioDeviceCatalog.defaultOutputDeviceID(),
                  let resolution = try? AudioDeviceCatalog.resolve(requestedID: nil, defaultDeviceID: defaultID, devices: devices) {
            effectiveOutputDevice = resolution.device
        }
        self.audioOutput = audioOutput ?? PlaybackAudioOutput(renderer: AVAudioEngineRenderer(outputDeviceID: restoredID))
    }

    func refreshAudioOutputDevices() {
        do {
            let discovered = try AudioDeviceCatalog.outputDevices()
            let defaultID = try AudioDeviceCatalog.defaultOutputDeviceID()
            let resolution = try AudioDeviceCatalog.resolve(
                requestedID: outputDeviceID,
                defaultDeviceID: defaultID,
                devices: discovered
            )
            outputDevices = discovered
            effectiveOutputDevice = resolution.device
            audioOutputDeviceNotice = resolution.notice
            audioOutputDeviceError = nil
            audioOutput.refreshOutputDevice()
        } catch {
            outputDevices = []
            effectiveOutputDevice = nil
            audioOutputDeviceNotice = nil
            audioOutputDeviceError = error.localizedDescription
        }
    }

    func monitorAudioOutputDevices() async {
        while !Task.isCancelled {
            refreshAudioOutputDevices()
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    func selectOutputDevice(_ deviceID: AudioDeviceID?) {
        outputDeviceID = deviceID
        AudioDeviceCatalog.persistOutputDeviceID(
            deviceID,
            device: outputDevices.first(where: { $0.id == deviceID })
        )
        refreshAudioOutputDevices()
        audioOutput.selectOutputDevice(deviceID)
    }
}

package struct WAVPlayerSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: WAVPlaybackState

    private let autoplay: Bool

    package init(url: URL, engine: WAVPlaybackEngine? = nil, autoplay: Bool = false) {
        self.url = url
        self.autoplay = autoplay
        _model = StateObject(wrappedValue: WAVPlaybackState(engine: engine ?? WAVPlaybackEngine()))
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "music.note")
                    .font(.title2)
                    .foregroundStyle(.tint)
                    .frame(width: 40, height: 40)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("WAV Playback").font(.headline)
                    Text(url.lastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Button("Decode SSTV…") { model.showSSTV() }
                    .disabled(model.snapshot == nil)
                    .help("Pause audio and search the WAV from the beginning for Robot 36 or PD120 images")
                    .recordingControl("decodeSSTV")
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let error = model.error {
                ContentUnavailableView("Cannot Play WAV", systemImage: "exclamationmark.triangle", description: Text(error))
            } else if let snapshot = model.snapshot {
                VStack(spacing: 16) {
                    HStack(spacing: 8) {
                        Image(systemName: "waveform").font(.title2).foregroundStyle(.secondary)
                        Text(snapshot.metadata.formatDescription).font(.callout.monospacedDigit())
                        Spacer()
                        Text(wavTime(snapshot.metadata.durationSeconds)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 12) {
                        Button { model.seek(to: 0) } label: { Image(systemName: "backward.end.fill") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Return to start")
                        Button { model.togglePlaying() } label: { Image(systemName: snapshot.isPlaying ? "pause.fill" : "play.fill") }
                            .font(.title2)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .keyboardShortcut(.space, modifiers: [])
                            .accessibilityLabel(snapshot.isPlaying ? "Pause" : "Play")
                            .recordingControl(snapshot.isPlaying ? "pause" : "play")
                        Text("\(wavTime(snapshot.positionSeconds)) / \(wavTime(snapshot.metadata.durationSeconds))")
                            .font(.callout.monospacedDigit())
                            .frame(width: 128, alignment: .leading)
                            .accessibilityLabel("Playback position")
                    }
                    Slider(value: Binding(get: { snapshot.positionSeconds }, set: { model.seek(to: $0) }),
                           in: 0...max(snapshot.metadata.durationSeconds, 0.001))
                        .accessibilityLabel("Seek WAV playback")
                        .accessibilityValue(wavTime(snapshot.positionSeconds))
                        .recordingControl("seek")
                    Divider()
                    HStack(spacing: 12) {
                        Button { model.setMuted(!snapshot.isMuted) } label: {
                            Image(systemName: snapshot.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(snapshot.isMuted ? "Unmute" : "Mute")
                        Slider(value: Binding(get: { snapshot.volume }, set: { model.setVolume($0) }), in: 0...1)
                            .frame(maxWidth: 160)
                            .accessibilityLabel("WAV playback volume")
                        Text("\(Int(snapshot.volume * 100))%").font(.caption.monospacedDigit()).frame(width: 32, alignment: .trailing)
                        Spacer()
                        Text(snapshot.audio.status).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        Text("Output").font(.caption).foregroundStyle(.secondary)
                        wavOutputDevicePicker
                        Button { model.refreshAudioOutputDevices() } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Refresh WAV audio output devices")
                    }
                    if let device = model.effectiveOutputDevice {
                        Label("\(device.name) · \(formatHz(device.sampleRateHz)) · \(device.channelCount) ch", systemImage: "speaker.wave.2")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    if let error = snapshot.error {
                        Label(error, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red)
                    }
                    if let error = snapshot.audio.lastError {
                        Label(error, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red)
                    }
                    if let notice = snapshot.audio.outputDeviceNotice ?? model.outputDeviceNotice {
                        Label(notice, systemImage: "arrow.triangle.2.circlepath").font(.caption).foregroundStyle(.orange)
                    }
                    if let error = model.outputDeviceError {
                        Label(error, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red)
                    }
                    Text("Direct audio playback uses the shared speaker output. Seeking pauses playback.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                ProgressView("Opening WAV…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(24)
        .frame(width: 520, height: 380)
        .sheet(isPresented: $model.showingSSTV) { SSTVWAVSheet(url: url) }
        .task { await model.start(url: url, autoplay: autoplay) }
    }

    private var wavOutputDevicePicker: some View {
        Picker("WAV output device", selection: Binding(
            get: { model.outputDeviceID ?? AudioDeviceID(0) },
            set: { model.selectOutputDevice($0 == 0 ? nil : $0) }
        )) {
            Text("System Default").tag(AudioDeviceID(0))
            ForEach(model.outputDevices) { device in
                Text(device.name).tag(device.id).disabled(!device.isAlive)
                    .help("\(device.manufacturer) · \(formatHz(device.sampleRateHz)) · \(device.channelCount) channels")
            }
            if let id = model.outputDeviceID, !model.outputDevices.contains(where: { $0.id == id }) {
                Text("Unavailable (#\(id))").tag(id)
            }
        }
        .labelsHidden()
        .accessibilityLabel("WAV audio output device")
    }
}

@MainActor
private final class WAVPlaybackState: ObservableObject {
    @Published var showingSSTV = false
    @Published private(set) var snapshot: WAVPlaybackSnapshot?
    @Published private(set) var error: String?
    @Published private(set) var outputDeviceID: AudioDeviceID?
    @Published private(set) var outputDevices: [AudioOutputDevice] = []
    @Published private(set) var effectiveOutputDevice: AudioOutputDevice?
    @Published private(set) var outputDeviceNotice: String?
    @Published private(set) var outputDeviceError: String?
    private let engine: WAVPlaybackEngine

    init(engine: WAVPlaybackEngine) {
        self.engine = engine
        let devices = (try? AudioDeviceCatalog.outputDevices()) ?? []
        outputDevices = devices
        outputDeviceID = AudioDeviceCatalog.restoreOutputDeviceID(from: devices)
        refreshAudioOutputDevices()
    }

    func start(url: URL, autoplay: Bool) async {
        do {
            try await engine.open(url: url)
            await refreshSnapshot()
            try Task.checkCancellation()
            refreshAudioOutputDevices()
            if autoplay {
                await engine.play()
                await refreshSnapshot()
            }
            var reconcileCounter = 0
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(50))
                reconcileCounter += 1
                if reconcileCounter % 20 == 0 {
                    await engine.reconcileOutputDevice()
                    refreshAudioOutputDevices()
                }
                await refreshSnapshot()
            }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
        // The file can finish opening after dismissal. Clean up in the task that owns the open.
        await engine.close()
    }

    func showSSTV() {
        showingSSTV = true
        Task { await engine.pause(); await refreshSnapshot() }
    }

    func togglePlaying() { Task { await engine.togglePlaying(); await refreshSnapshot() } }
    func seek(to seconds: Double) { Task { await engine.seek(seconds: seconds); await refreshSnapshot() } }
    func setVolume(_ volume: Double) { Task { await engine.setVolume(volume); await refreshSnapshot() } }
    func setMuted(_ muted: Bool) { Task { await engine.setMuted(muted); await refreshSnapshot() } }
    func selectOutputDevice(_ deviceID: AudioDeviceID?) {
        outputDeviceID = deviceID
        AudioDeviceCatalog.persistOutputDeviceID(deviceID, device: outputDevices.first(where: { $0.id == deviceID }))
        Task { await engine.selectOutputDevice(deviceID); await refreshSnapshot() }
        refreshAudioOutputDevices()
    }

    private func refreshSnapshot() async {
        snapshot = await engine.snapshot()
    }

    func refreshAudioOutputDevices() {
        do {
            let discovered = try AudioDeviceCatalog.outputDevices()
            let defaultID = try AudioDeviceCatalog.defaultOutputDeviceID()
            let resolution = try AudioDeviceCatalog.resolve(requestedID: outputDeviceID, defaultDeviceID: defaultID, devices: discovered)
            outputDevices = discovered
            effectiveOutputDevice = resolution.device
            outputDeviceNotice = resolution.notice
            outputDeviceError = nil
        } catch {
            outputDevices = []
            effectiveOutputDevice = nil
            outputDeviceError = error.localizedDescription
        }
    }
}

private func wavTime(_ seconds: Double) -> String {
    let bounded = max(0, seconds)
    let minutes = Int(bounded) / 60
    let remainder = bounded - Double(minutes * 60)
    return String(format: "%d:%05.2f", minutes, remainder)
}
