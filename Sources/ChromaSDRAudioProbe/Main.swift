import ChromaSDRFixtures
import AVFoundation
import ChromaSDRCore
import ChromaSDRHardware
import ChromaSDRFeatures
import CoreAudio
import Darwin
import Foundation

@main
struct ChromaSDRAudioProbe {
    fileprivate static let toneFrequencyHz = 1_000.0
    fileprivate static let tonePeakDBFS = -20.0
    fileprivate static let toneDurationSeconds = 1.0
    private static let renderChunkFrames = 4_096
    private static let minimumSignal = 1e-6
    private static let receiverSquelchDBFS = -85.0
    private static let wfmStereoLeftFrequencyHz = 1_000.0
    private static let wfmStereoRightFrequencyHz = 3_000.0
    private static let wfmStereoLeftAmplitude = 0.12
    private static let wfmStereoRightAmplitude = 0.08
    private static let wfmStereoPilotAmplitude = 0.1
    private static let wfmStereoSampleRateHz = 96_000.0
    private static let wfmStereoDurationSeconds = 0.5
    private static let wfmStereoSettleSeconds = 0.15
    private static let udpLoopbackDurationSeconds = 0.25
    private static let udpLoopbackRightAmplitude = 0.08

    static func main() async {
        let status = await runMain()
        exit(Int32(status))
    }

    private static func runMain() async -> Int {
        do {
            let options = try parseArguments(Array(CommandLine.arguments.dropFirst()))
            let handlers = options.receiver == nil ? nil : ProbeSignalHandlers()
            defer { handlers?.restore() }
            let interruption = handlers?.interruption ?? ProbeInterruption()
            let report = await run(options, interruption: interruption)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            var output = try encoder.encode(report)
            output.append(0x0A)
            FileHandle.standardOutput.write(output)
            return report.success ? 0 : 1
        } catch {
            let failure = FailureReport(error: error.localizedDescription)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            var output = try? encoder.encode(failure)
            output?.append(0x0A)
            if let output { FileHandle.standardOutput.write(output) }
            fputs("ChromaSDRAudioProbe: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    private static func run(_ options: Options, interruption: ProbeInterruption) async -> ProbeReport {
        if options.udpLoopback {
            return await runUDPLoopback()
        }
        let wavURL = URL(fileURLWithPath: "dist/audio-probe.wav").standardizedFileURL
        try? FileManager.default.removeItem(at: wavURL)
        if let receiver = options.receiver {
            return await runReceiver(receiver, options: options, wavURL: wavURL, interruption: interruption)
        }
        if options.wfmStereo {
            return await runWFMStereo(options: options, wavURL: wavURL)
        }
        let tone = makeTone(channelLayout: options.stereo ? .stereo : .mono)
        let toneMetrics = measure(tone.samples)
        let amplitude = pow(10, tonePeakDBFS / 20)
        guard toneMetrics.finite,
              abs(toneMetrics.rms - amplitude / sqrt(2)) < 1e-6 else {
            return ProbeReport(
                success: false,
                mode: "tone",
                realTimeRequested: options.run,
                tone: ToneReport(buffer: tone, amplitude: amplitude, expectedRMS: amplitude / sqrt(2)),
                outputDevice: outputDeviceInfo(),
                offline: makeOfflineReport(status: "fail", framesRendered: 0, renderCalls: 0,
                                           metrics: toneMetrics, wavPath: nil,
                                           error: "Generated tone failed its amplitude self-check.",
                                           channels: tone.channelLayout.channelCount),
                realTime: RealTimeReport(status: "skipped", requested: options.run, framesScheduled: 0,
                                         error: nil),
                receiver: nil,
                wfmStereo: nil,
                udpLoopback: nil,
                audioOutput: nil,
                errors: ["Generated tone failed its amplitude self-check."]
            )
        }

        var errors: [String] = []
        let (offline, offlineSnapshot, _) = await runOffline(tone: tone, wavURL: wavURL)
        if offline.status != "pass" {
            errors.append(offline.error ?? "Offline audio rendering failed.")
        }

        var selectedSnapshot = offlineSnapshot
        var realTime = RealTimeReport(status: "skipped", requested: options.run, framesScheduled: 0, error: nil)
        if options.run {
            let (realTimeReport, realTimeSnapshot) = await runRealTime(tone: tone)
            realTime = realTimeReport
            if let realTimeSnapshot { selectedSnapshot = realTimeSnapshot }
            if realTime.status != "pass" {
                errors.append(realTime.error ?? "Real-time audio output failed.")
            }
        }

        return ProbeReport(
            success: errors.isEmpty,
            mode: "tone",
            realTimeRequested: options.run,
            tone: ToneReport(buffer: tone, amplitude: amplitude, expectedRMS: amplitude / sqrt(2)),
            outputDevice: outputDeviceInfo(),
            offline: offline,
            realTime: realTime,
            receiver: nil,
            wfmStereo: nil,
            udpLoopback: nil,
            audioOutput: selectedSnapshot,
            errors: errors
        )
    }

    private static func runOffline(
        tone: ChromaSDRCore.AudioBuffer,
        wavURL: URL
    ) async -> (OfflineReport, SnapshotReport?, [Float]) {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: AudioOutput.sampleRateHz,
                                         channels: AVAudioChannelCount(tone.channelLayout.channelCount)) else {
            return (makeOfflineReport(status: "fail", framesRendered: 0, renderCalls: 0, metrics: nil,
                                      wavPath: nil, error: "Could not create the 48 kHz render format.",
                                       channels: tone.channelLayout.channelCount), nil, [])
        }

        let renderer = AVAudioEngineRenderer(restorePersistedDevice: false, manualRenderingFormat: format)
        let output = AudioOutput(renderer: renderer, maximumPendingFrames: tone.frameCount)
        await output.start(volume: 1, channelLayout: tone.channelLayout)
        var snapshot = SnapshotReport(await output.snapshot())
        guard snapshot.lastError == nil, snapshot.isRunning else {
            await output.stop()
            return (makeOfflineReport(status: "fail", framesRendered: 0, renderCalls: 0, metrics: nil,
                                       wavPath: nil,
                                       error: snapshot.lastError ?? "The offline engine did not start.",
                                       channels: tone.channelLayout.channelCount), snapshot, [])
        }

        await output.append(tone)
        var rendered: [Float] = []
        rendered.reserveCapacity(tone.samples.count)
        var renderedFrames = 0
        var renderCalls = 0

        do {
            while renderedFrames < tone.frameCount {
                let frameCount = min(renderChunkFrames, tone.frameCount - renderedFrames)
                let chunk = try renderer.renderOffline(frameCount: frameCount)
                guard chunk.count == frameCount * tone.channelLayout.channelCount else {
                    throw ProbeError.incompleteRender(expected: frameCount, actual: chunk.count / tone.channelLayout.channelCount)
                }
                rendered.append(contentsOf: chunk)
                renderedFrames += chunk.count / tone.channelLayout.channelCount
                renderCalls += 1
            }

            snapshot = await waitForCompletion(output, timeoutSeconds: 2)
            let metrics = measure(rendered)
            try FileManager.default.createDirectory(at: wavURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try writeWAV(ChromaSDRCore.AudioBuffer(samples: rendered, sampleRate: AudioOutput.sampleRateHz,
                                                  channelLayout: tone.channelLayout), to: wavURL)

            var problems: [String] = []
            if let error = snapshot.lastError { problems.append(error) }
            if !snapshot.isRunning { problems.append("The offline engine stopped before validation completed.") }
            if snapshot.submittedFrames != UInt64(tone.frameCount) {
                problems.append("Submitted \(snapshot.submittedFrames) of \(tone.frameCount) frames.")
            }
            if snapshot.completedFrames != UInt64(tone.frameCount) {
                problems.append("Completed \(snapshot.completedFrames) of \(tone.frameCount) frames.")
            }
            if snapshot.droppedFrames != 0 {
                problems.append("Dropped \(snapshot.droppedFrames) frames.")
            }
            if !metrics.finite { problems.append("Rendered PCM contains non-finite samples.") }
            if metrics.rms < minimumSignal || metrics.peak < minimumSignal {
                problems.append("Rendered PCM is silent.")
            }

            await output.stop()
            let report = makeOfflineReport(
                status: problems.isEmpty ? "pass" : "fail",
                framesRendered: renderedFrames,
                renderCalls: renderCalls,
                metrics: metrics,
                wavPath: wavURL.path,
                error: problems.isEmpty ? nil : problems.joined(separator: " "),
                channels: tone.channelLayout.channelCount
            )
            return (report, snapshot, rendered)
        } catch {
            snapshot = SnapshotReport(await output.snapshot())
            await output.stop()
            return (makeOfflineReport(status: "fail", framesRendered: renderedFrames, renderCalls: renderCalls,
                                       metrics: rendered.isEmpty ? nil : measure(rendered), wavPath: nil,
                                       error: error.localizedDescription,
                                        channels: tone.channelLayout.channelCount), snapshot, rendered)
        }
    }

    private static func runRealTime(tone: ChromaSDRCore.AudioBuffer) async -> (RealTimeReport, SnapshotReport?) {
        let renderer = AVAudioEngineRenderer(restorePersistedDevice: false)
        let output = AudioOutput(renderer: renderer)
        await output.start(volume: 1, channelLayout: tone.channelLayout)
        var snapshot = SnapshotReport(await output.snapshot())
        guard snapshot.lastError == nil, snapshot.isRunning else {
            await output.stop()
            return (RealTimeReport(status: "fail", requested: true,
                                   framesScheduled: snapshot.submittedFrames,
                                   error: snapshot.lastError ?? "The real-time engine did not start."), snapshot)
        }

        let chunkFrames = 960
        var offsetFrames = 0
        do {
            while offsetFrames < tone.frameCount {
                let endFrame = min(offsetFrames + chunkFrames, tone.frameCount)
                let start = offsetFrames * tone.channelLayout.channelCount
                let end = endFrame * tone.channelLayout.channelCount
                await output.append(ChromaSDRCore.AudioBuffer(samples: Array(tone.samples[start..<end]),
                                                            sampleRate: tone.sampleRate,
                                                            channelLayout: tone.channelLayout))
                offsetFrames = endFrame
                if offsetFrames < tone.frameCount { try await Task.sleep(for: .milliseconds(20)) }
            }

            snapshot = await waitForCompletion(output, timeoutSeconds: 5)
            var problems: [String] = []
            if let error = snapshot.lastError { problems.append(error) }
            if !snapshot.isRunning { problems.append("The real-time engine stopped during playback.") }
            if snapshot.submittedFrames != UInt64(tone.frameCount) {
                problems.append("Submitted \(snapshot.submittedFrames) of \(tone.frameCount) frames.")
            }
            if snapshot.completedFrames != UInt64(tone.frameCount) {
                problems.append("Completed \(snapshot.completedFrames) of \(tone.frameCount) frames.")
            }
            if snapshot.droppedFrames != 0 {
                problems.append("Dropped \(snapshot.droppedFrames) frames.")
            }

            await output.stop()
            return (RealTimeReport(status: problems.isEmpty ? "pass" : "fail", requested: true,
                                   framesScheduled: snapshot.submittedFrames,
                                   error: problems.isEmpty ? nil : problems.joined(separator: " ")), snapshot)
        } catch {
            snapshot = SnapshotReport(await output.snapshot())
            await output.stop()
            return (RealTimeReport(status: "fail", requested: true,
                                   framesScheduled: snapshot.submittedFrames,
                                   error: error.localizedDescription), snapshot)
        }
    }

    private static func runWFMStereo(options: Options, wavURL: URL) async -> ProbeReport {
        let iq = makeWFMStereoIQ()
        let demodulator = Demodulator()
        guard let audio = demodulator.process(
            iq,
            mode: .wfm,
            squelchDBFS: -120,
            configuration: AudioDSPConfiguration(lowPassHz: 20_000, highPassHz: 20)
        ) else {
            let message = "The synthetic WFM multiplex did not demodulate."
            let report = WFMStereoReport(
                status: "fail",
                sampleRateHz: AudioOutput.sampleRateHz,
                channels: 2,
                audioDSP: "highPassHz=20, lowPassHz=20000",
                frames: 0,
                durationSeconds: 0,
                leftToneHz: wfmStereoLeftFrequencyHz,
                rightToneHz: wfmStereoRightFrequencyHz,
                leftLevel: 0,
                rightLevel: 0,
                leftLevelDBFS: -200,
                rightLevelDBFS: -200,
                leftCrosstalkDB: -200,
                rightCrosstalkDB: -200,
                leftCrosstalkDBFS: -200,
                rightCrosstalkDBFS: -200,
                pilotLocked: false,
                pilotPresent: false,
                blend: 0,
                pilotLevel: 0,
                pilotFrequencyHz: 19_000,
                wavPath: nil,
                error: message
            )
            return ProbeReport(
                success: false,
                mode: "wfm-stereo",
                realTimeRequested: options.run,
                tone: nil,
                outputDevice: outputDeviceInfo(),
                offline: nil,
                realTime: nil,
                receiver: nil,
                wfmStereo: report,
                udpLoopback: nil,
                audioOutput: nil,
                errors: [message]
            )
        }
        guard audio.channelLayout == .stereo else {
            let message = "The WFM demodulator did not return stereo PCM."
            let report = WFMStereoReport(
                status: "fail",
                sampleRateHz: audio.sampleRate,
                channels: audio.channelLayout.channelCount,
                audioDSP: "highPassHz=20, lowPassHz=20000",
                frames: audio.frameCount,
                durationSeconds: Double(audio.frameCount) / audio.sampleRate,
                leftToneHz: wfmStereoLeftFrequencyHz,
                rightToneHz: wfmStereoRightFrequencyHz,
                leftLevel: 0,
                rightLevel: 0,
                leftLevelDBFS: -200,
                rightLevelDBFS: -200,
                leftCrosstalkDB: -200,
                rightCrosstalkDB: -200,
                leftCrosstalkDBFS: -200,
                rightCrosstalkDBFS: -200,
                pilotLocked: demodulator.wfmStereoStatus.isLocked,
                pilotPresent: demodulator.wfmStereoStatus.pilotPresent,
                blend: demodulator.wfmStereoStatus.blend,
                pilotLevel: demodulator.wfmStereoStatus.pilotLevel,
                pilotFrequencyHz: demodulator.wfmStereoStatus.pilotFrequencyHz,
                wavPath: nil,
                error: message
            )
            return ProbeReport(
                success: false,
                mode: "wfm-stereo",
                realTimeRequested: options.run,
                tone: nil,
                outputDevice: outputDeviceInfo(),
                offline: nil,
                realTime: nil,
                receiver: nil,
                wfmStereo: report,
                udpLoopback: nil,
                audioOutput: nil,
                errors: [message]
            )
        }

        var errors: [String] = []
        let (offline, offlineSnapshot, rendered) = await runOffline(tone: audio, wavURL: wavURL)
        if offline.status != "pass" { errors.append(offline.error ?? "Offline stereo rendering failed.") }
        var selectedSnapshot = offlineSnapshot
        var realTime = RealTimeReport(status: "skipped", requested: options.run, framesScheduled: 0, error: nil)
        if options.run {
            let (realTimeReport, realTimeSnapshot) = await runRealTime(tone: audio)
            realTime = realTimeReport
            if let realTimeSnapshot { selectedSnapshot = realTimeSnapshot }
            if realTime.status != "pass" { errors.append(realTime.error ?? "Real-time stereo output failed.") }
        }

        let stereo = measureWFMStereo(rendered)
        let status = demodulator.wfmStereoStatus
        if !status.isLocked { errors.append("The 19 kHz pilot did not lock.") }
        if !status.pilotPresent { errors.append("The 19 kHz pilot is not present.") }
        if status.blend < 0.99 { errors.append("Stereo blend did not reach 99%.") }
        if stereo.leftLevel < 0.01 || stereo.rightLevel < 0.01 {
            errors.append("The recovered left/right program levels are too low.")
        }
        if stereo.leftCrosstalkDBFS > -40 || stereo.rightCrosstalkDBFS > -40 {
            errors.append("Left/right crosstalk exceeds -40 dBFS.")
        }
        if let peak = offline.peak, peak > 1 { errors.append("Rendered stereo PCM exceeds full scale.") }

        let report = WFMStereoReport(
            status: errors.isEmpty ? "pass" : "fail",
            sampleRateHz: audio.sampleRate,
            channels: audio.channelLayout.channelCount,
            audioDSP: "highPassHz=20, lowPassHz=20000",
            frames: audio.frameCount,
            durationSeconds: Double(audio.frameCount) / audio.sampleRate,
            leftToneHz: wfmStereoLeftFrequencyHz,
            rightToneHz: wfmStereoRightFrequencyHz,
            leftLevel: stereo.leftLevel,
            rightLevel: stereo.rightLevel,
            leftLevelDBFS: stereo.leftLevelDBFS,
            rightLevelDBFS: stereo.rightLevelDBFS,
            leftCrosstalkDB: stereo.leftCrosstalkDB,
            rightCrosstalkDB: stereo.rightCrosstalkDB,
            leftCrosstalkDBFS: stereo.leftCrosstalkDBFS,
            rightCrosstalkDBFS: stereo.rightCrosstalkDBFS,
            pilotLocked: status.isLocked,
            pilotPresent: status.pilotPresent,
            blend: status.blend,
            pilotLevel: status.pilotLevel,
            pilotFrequencyHz: status.pilotFrequencyHz,
            wavPath: offline.wavPath,
            error: errors.isEmpty ? nil : errors.joined(separator: " ")
        )
        return ProbeReport(
            success: errors.isEmpty,
            mode: "wfm-stereo",
            realTimeRequested: options.run,
            tone: nil,
            outputDevice: outputDeviceInfo(),
            offline: offline,
            realTime: realTime,
            receiver: nil,
            wfmStereo: report,
            udpLoopback: nil,
            audioOutput: selectedSnapshot,
            errors: errors
        )
    }

    private static func runUDPLoopback() async -> ProbeReport {
        let mono = await runUDPLayout(.mono)
        let stereo = await runUDPLayout(.stereo)
        var errors: [String] = []
        if mono.status != "pass" { errors.append(mono.error ?? "Mono UDP loopback failed.") }
        if stereo.status != "pass" { errors.append(stereo.error ?? "Stereo UDP loopback failed.") }
        let report = UDPLoopbackReport(
            status: errors.isEmpty ? "pass" : "fail",
            host: "127.0.0.1",
            sampleRateHz: UDPAudioSink.sampleRateHz,
            encoding: "S16LE",
            durationSeconds: udpLoopbackDurationSeconds,
            mono: mono,
            stereo: stereo,
            error: errors.isEmpty ? nil : errors.joined(separator: " ")
        )
        return ProbeReport(
            success: errors.isEmpty,
            mode: "udp-loopback",
            realTimeRequested: false,
            tone: nil,
            outputDevice: outputDeviceInfo(),
            offline: nil,
            realTime: nil,
            receiver: nil,
            wfmStereo: nil,
            udpLoopback: report,
            audioOutput: nil,
            errors: errors
        )
    }

    private static func runUDPLayout(_ channelLayout: ChromaSDRCore.AudioChannelLayout) async -> UDPLayoutReport {
        let audio = makeUDPTone(channelLayout)
        let expectedData = s16LE(audio.samples)
        let expectedPacketSizes = stride(from: 0, to: expectedData.count, by: UDPAudioSink.payloadByteCount)
            .map { min(UDPAudioSink.payloadByteCount, expectedData.count - $0) }
        let expectedPacketCount = expectedPacketSizes.count
        var sink: UDPAudioSink?
        var snapshot: UDPAudioSinkSnapshot?
        var datagrams: [Data] = []
        var problems: [String] = []
        var packetSizesVerified = true
        var byteOrderVerified = true

        do {
            let loopback = try UDPLoopbackReceiver()
            let udp = UDPAudioSink()
            sink = udp
            try udp.start(host: "127.0.0.1", port: loopback.port, channelLayout: channelLayout)
            udp.append(audio)

            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            var current = udp.snapshot()
            while current.sentPackets < UInt64(expectedPacketCount) || current.pendingFrames > 0 {
                if let error = current.lastError {
                    problems.append(error)
                    break
                }
                if ContinuousClock.now >= deadline {
                    problems.append("Timed out waiting for UDP send completion.")
                    break
                }
                try await Task.sleep(for: .milliseconds(1))
                current = udp.snapshot()
            }
            snapshot = udp.snapshot()
            if problems.isEmpty {
                datagrams = try loopback.receive(expectedCount: expectedPacketCount, timeoutSeconds: 2)
            }
            udp.stop()
        } catch {
            problems.append(error.localizedDescription)
            sink?.stop()
        }

        if let snapshot {
            if let error = snapshot.lastError { problems.append(error) }
            if !snapshot.isEnabled || !snapshot.isRunning {
                problems.append("The UDP sink was not enabled and running.")
            }
            if snapshot.submittedFrames != UInt64(audio.frameCount) {
                problems.append("Submitted \(snapshot.submittedFrames) of \(audio.frameCount) frames.")
            }
            if snapshot.sentFrames != UInt64(audio.frameCount) {
                problems.append("Sent \(snapshot.sentFrames) of \(audio.frameCount) frames.")
            }
            if snapshot.sentPackets != UInt64(expectedPacketCount) {
                problems.append("Sent \(snapshot.sentPackets) of \(expectedPacketCount) packets.")
            }
            if snapshot.pendingFrames != 0 || snapshot.pendingBuffers != 0 {
                problems.append("UDP pending frames/buffers did not drain.")
            }
            if snapshot.droppedFrames != 0 || snapshot.invalidBuffers != 0
                || snapshot.failedPackets != 0 || snapshot.errorCount != 0 {
                problems.append("UDP reported drops, invalid buffers, failed packets, or errors.")
            }
        } else {
            problems.append("No UDP sink snapshot was produced.")
        }

        if datagrams.count != expectedPacketCount {
            problems.append("Received \(datagrams.count) of \(expectedPacketCount) datagrams.")
        }
        for (index, packet) in datagrams.enumerated() {
            guard index < expectedPacketSizes.count else {
                problems.append("Received an unexpected extra datagram.")
                packetSizesVerified = false
                byteOrderVerified = false
                break
            }
            if packet.count != expectedPacketSizes[index] {
                packetSizesVerified = false
                problems.append("Datagram \(index) has \(packet.count) bytes; expected \(expectedPacketSizes[index]).")
            }
            let start = index * UDPAudioSink.payloadByteCount
            let end = min(start + UDPAudioSink.payloadByteCount, expectedData.count)
            let expected = expectedData[start..<end]
            if packet != Data(expected) {
                byteOrderVerified = false
                problems.append("Datagram \(index) payload differs from expected S16LE bytes.")
            }
        }

        let decoded = datagrams.flatMap { decodeS16LE($0) }
        let metrics = measure(decoded)
        var leftLevel: Double?
        var rightLevel: Double?
        var leftLevelDBFS: Double?
        var rightLevelDBFS: Double?
        var crosstalkDBFS: Double?
        if channelLayout == .mono {
            let level = toneAmplitude(decoded, frequencyHz: toneFrequencyHz, sampleRateHz: UDPAudioSink.sampleRateHz)
            leftLevel = level
            leftLevelDBFS = 20 * log10(max(level, 1e-12))
            if abs(level - pow(10, tonePeakDBFS / 20)) > 0.005 {
                problems.append("Mono tone level is outside the expected -20 dBFS tolerance.")
            }
        } else {
            let leftSamples = stride(from: 0, to: decoded.count, by: 2).map { decoded[$0] }
            let rightSamples = stride(from: 1, to: decoded.count, by: 2).map { decoded[$0] }
            let left = toneAmplitude(leftSamples, frequencyHz: toneFrequencyHz, sampleRateHz: UDPAudioSink.sampleRateHz)
            let right = toneAmplitude(rightSamples, frequencyHz: 3_000, sampleRateHz: UDPAudioSink.sampleRateHz)
            let leftCrosstalk = toneAmplitude(
                leftSamples,
                frequencyHz: 3_000,
                sampleRateHz: UDPAudioSink.sampleRateHz
            )
            let rightCrosstalk = toneAmplitude(
                rightSamples,
                frequencyHz: toneFrequencyHz,
                sampleRateHz: UDPAudioSink.sampleRateHz
            )
            leftLevel = left
            rightLevel = right
            leftLevelDBFS = 20 * log10(max(left, 1e-12))
            rightLevelDBFS = 20 * log10(max(right, 1e-12))
            crosstalkDBFS = max(20 * log10(max(leftCrosstalk, 1e-12)),
                                20 * log10(max(rightCrosstalk, 1e-12)))
            if abs(left - pow(10, tonePeakDBFS / 20)) > 0.005
                || abs(right - udpLoopbackRightAmplitude) > 0.005 {
                problems.append("Stereo tone levels are outside the expected tolerance.")
            }
            if let crosstalkDBFS, crosstalkDBFS > -40 {
                problems.append("Stereo crosstalk exceeds -40 dBFS.")
            }
        }
        if !metrics.finite { problems.append("Received PCM contains non-finite samples.") }
        if metrics.rms < minimumSignal || metrics.peak < minimumSignal {
            problems.append("Received PCM is silent.")
        }
        if metrics.peak > 1 { problems.append("Received PCM exceeds full scale.") }

        return UDPLayoutReport(
            status: problems.isEmpty ? "pass" : "fail",
            channelLayout: channelLayout == .mono ? "mono" : "stereo",
            channels: channelLayout.channelCount,
            frames: audio.frameCount,
            durationSeconds: Double(audio.frameCount) / audio.sampleRate,
            expectedPacketCount: expectedPacketCount,
            receivedPacketCount: datagrams.count,
            packetSizes: datagrams.map(\.count),
            receivedBytes: datagrams.reduce(0) { $0 + $1.count },
            packetSizesVerified: packetSizesVerified,
            byteOrderVerified: byteOrderVerified,
            channelLayoutVerified: byteOrderVerified && decoded.count == audio.samples.count,
            rms: metrics.rms,
            peak: metrics.peak,
            rmsDBFS: metrics.rmsDBFS,
            peakDBFS: metrics.peakDBFS,
            leftLevel: leftLevel,
            rightLevel: rightLevel,
            leftLevelDBFS: leftLevelDBFS,
            rightLevelDBFS: rightLevelDBFS,
            crosstalkDBFS: crosstalkDBFS,
            pendingFrames: snapshot?.pendingFrames ?? 0,
            pendingBuffers: snapshot?.pendingBuffers ?? 0,
            submittedFrames: snapshot?.submittedFrames ?? 0,
            sentFrames: snapshot?.sentFrames ?? 0,
            sentPackets: snapshot?.sentPackets ?? 0,
            droppedFrames: snapshot?.droppedFrames ?? 0,
            invalidBuffers: snapshot?.invalidBuffers ?? 0,
            failedPackets: snapshot?.failedPackets ?? 0,
            errorCount: snapshot?.errorCount ?? 0,
            lastError: snapshot?.lastError,
            error: problems.isEmpty ? nil : problems.joined(separator: " ")
        )
    }

    private static func makeUDPTone(_ channelLayout: ChromaSDRCore.AudioChannelLayout) -> ChromaSDRCore.AudioBuffer {
        let frameCount = Int(UDPAudioSink.sampleRateHz * udpLoopbackDurationSeconds)
        let amplitude = pow(10, tonePeakDBFS / 20)
        var samples = [Float](repeating: 0, count: frameCount * channelLayout.channelCount)
        for frame in 0..<frameCount {
            let time = Double(frame) / UDPAudioSink.sampleRateHz
            let left = Float(amplitude * sin(2 * Double.pi * toneFrequencyHz * time))
            if channelLayout == .mono {
                samples[frame] = left
            } else {
                let right = Float(udpLoopbackRightAmplitude * sin(2 * Double.pi * 3_000 * time))
                samples[frame * 2] = left
                samples[frame * 2 + 1] = right
            }
        }
        return ChromaSDRCore.AudioBuffer(samples: samples, sampleRate: UDPAudioSink.sampleRateHz,
                                         channelLayout: channelLayout)
    }

    private static func s16LE(_ samples: [Float]) -> Data {
        var data = Data()
        data.reserveCapacity(samples.count * 2)
        for sample in samples {
            let clamped = sample.isFinite ? min(max(sample, -1), 1) : 0
            let scale = clamped < 0 ? 32_768.0 : 32_767.0
            let word = UInt16(bitPattern: Int16((Double(clamped) * scale).rounded()))
            data.append(UInt8(word & 0xff))
            data.append(UInt8(word >> 8))
        }
        return data
    }

    private static func decodeS16LE(_ data: Data) -> [Float] {
        var samples: [Float] = []
        samples.reserveCapacity(data.count / 2)
        var offset = 0
        while offset + 1 < data.count {
            let word = UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
            samples.append(Float(Int16(bitPattern: word)) / 32_768)
            offset += 2
        }
        return samples
    }

    private static func makeWFMStereoIQ() -> IQBuffer {
        let frameCount = Int(wfmStereoSampleRateHz * wfmStereoDurationSeconds)
        var samples = [Float](repeating: 0, count: frameCount * 2)
        var phase = 0.0
        for frame in 0..<frameCount {
            let time = Double(frame) / wfmStereoSampleRateHz
            let left = wfmStereoLeftAmplitude * cos(2 * Double.pi * wfmStereoLeftFrequencyHz * time)
            let right = wfmStereoRightAmplitude * cos(2 * Double.pi * wfmStereoRightFrequencyHz * time)
            let pilotAngle = 2 * Double.pi * 19_000 * time
            let multiplex = left + right + wfmStereoPilotAmplitude * cos(pilotAngle)
                + (left - right) * cos(2 * pilotAngle)
            phase += 2 * Double.pi * 75_000 * multiplex / wfmStereoSampleRateHz
            samples[frame * 2] = Float(0.5 * cos(phase))
            samples[frame * 2 + 1] = Float(0.5 * sin(phase))
        }
        return IQBuffer(samples: samples, sampleRate: wfmStereoSampleRateHz, centerFrequency: 100_000_000)
    }

    private static func measureWFMStereo(_ samples: [Float]) -> WFMStereoMetrics {
        let left = stride(from: 0, to: samples.count, by: 2).map { samples[$0] }
        let right = stride(from: 1, to: samples.count, by: 2).map { samples[$0] }
        let dropFrames = min(left.count, Int(AudioOutput.sampleRateHz * wfmStereoSettleSeconds))
        let settledLeft = Array(left.dropFirst(dropFrames))
        let settledRight = Array(right.dropFirst(dropFrames))
        let leftLevel = toneAmplitude(settledLeft, frequencyHz: wfmStereoLeftFrequencyHz,
                                      sampleRateHz: AudioOutput.sampleRateHz)
        let rightLevel = toneAmplitude(settledRight, frequencyHz: wfmStereoRightFrequencyHz,
                                       sampleRateHz: AudioOutput.sampleRateHz)
        let leftCrosstalk = toneAmplitude(settledLeft, frequencyHz: wfmStereoRightFrequencyHz,
                                          sampleRateHz: AudioOutput.sampleRateHz)
        let rightCrosstalk = toneAmplitude(settledRight, frequencyHz: wfmStereoLeftFrequencyHz,
                                           sampleRateHz: AudioOutput.sampleRateHz)
        return WFMStereoMetrics(
            leftLevel: leftLevel,
            rightLevel: rightLevel,
            leftLevelDBFS: 20 * log10(max(leftLevel, 1e-12)),
            rightLevelDBFS: 20 * log10(max(rightLevel, 1e-12)),
            leftCrosstalkDB: 20 * log10(max(leftCrosstalk, 1e-12) / max(leftLevel, 1e-12)),
            rightCrosstalkDB: 20 * log10(max(rightCrosstalk, 1e-12) / max(rightLevel, 1e-12)),
            leftCrosstalkDBFS: 20 * log10(max(leftCrosstalk, 1e-12)),
            rightCrosstalkDBFS: 20 * log10(max(rightCrosstalk, 1e-12))
        )
    }

    private static func toneAmplitude(_ samples: [Float], frequencyHz: Double, sampleRateHz: Double) -> Double {
        guard !samples.isEmpty else { return 0 }
        var real = 0.0
        var imaginary = 0.0
        for (index, sample) in samples.enumerated() {
            let angle = 2 * Double.pi * frequencyHz * Double(index) / sampleRateHz
            real += Double(sample) * cos(angle)
            imaginary += Double(sample) * sin(angle)
        }
        return 2 * sqrt(real * real + imaginary * imaginary) / Double(samples.count)
    }

    private static func runReceiver(
        _ source: String,
        options: Options,
        wavURL: URL,
        interruption: ProbeInterruption
    ) async -> ProbeReport {
        let sampleRateHz = source == "simulator" ? 240_000.0 : 2_048_000.0
        let centerFrequencyHz = options.frequencyHz ?? 100_000_000.0
        let expectedCarrierOffsetHz = source == "simulator" ? 0.041 * sampleRateHz : 0
        let mode = options.receiverMode ?? receiverMode(for: source)
        let audioDSP = receiverAudioDSP(for: source, mode: mode)
        let audioDSPDescription = receiverAudioDSPDescription(for: source, mode: mode)
        let captureSeconds = options.seconds ?? 1
        let renderer = AVAudioEngineRenderer(restorePersistedDevice: false)
        let output = AudioOutput(renderer: renderer)
        await output.start(volume: 1)
        var snapshot = SnapshotReport(await output.snapshot())

        var device: (any SDRDevice)?
        var deviceDescriptor: DeviceDescriptor?
        var iqBuffers = 0
        var iqSamples = 0
        var demodulatedBuffers = 0
        var demodulatedFrames = 0
        var durationSeconds = 0.0
        var continuity = IQContinuity()
        var strongestSlice: SpectrumSlice?
        var targetCarrierPeakDBFS: Float?
        var metrics: Metrics?
        var wavPath: String?
        var audioChannelLayout: ChromaSDRCore.AudioChannelLayout = .mono
        var broadcast = WFMBroadcastObservation()
        var iqRecorder: IQRecorder?
        var iqRecordingURL: URL?
        var iqRecordingMetadata: IQRecordingMetadata?
        var iqRecordedFrames = 0
        var iqRecordingError: String?

        do {
            guard snapshot.lastError == nil, snapshot.isRunning else {
                throw ProbeError.audioOutputStart(snapshot.lastError ?? "The engine is not running.")
            }

            let hardware = FixtureDeviceRepository(discoverPhysicalDevices: source == "rtlsdr")
            let devices = try await hardware.discover()
            guard let descriptor = devices.first(where: {
                $0.transport.rawValue.lowercased() == source
            }) else {
                throw ProbeError.receiverNotFound(source, await hardware.discoveryIssues)
            }
            deviceDescriptor = descriptor
            let opened = try await hardware.open(descriptor)
            device = opened
            interruption.setHandler { Task { await opened.stop() } }
            if interruption.isInterrupted { throw CancellationError() }
            var configuration = ReceiverConfiguration(
                centerFrequency: centerFrequencyHz,
                sampleRate: sampleRateHz,
                demodulationMode: mode,
                squelchDBFS: receiverSquelchDBFS,
                fftSize: 2_048
            )
            if source == "rtlsdr", let gainRange = descriptor.gainRange {
                configuration.gainDB = (gainRange.lowerBound + gainRange.upperBound) / 2
            }
            try await opened.start(configuration: configuration)
            if let directory = options.iqOutputDirectory {
                let recorder = IQRecorder(directoryURL: URL(fileURLWithPath: directory, isDirectory: true))
                iqRecordingURL = try await recorder.start(
                    format: .iq,
                    deviceID: descriptor.id,
                    configuration: configuration
                )
                iqRecorder = recorder
            }

            let analyzer = SpectrumAnalyzer(fftSize: 512)
            let demodulator = Demodulator()
            var audioSamples: [Float] = []
            audioSamples.reserveCapacity(Int(AudioOutput.sampleRateHz * Double(captureSeconds)))
            let started = Date()
            let deadline = ContinuousClock.now.advanced(by: .seconds(max(5, Double(captureSeconds) * 3)))
            let targetIQSamples = Int(sampleRateHz * Double(captureSeconds))
            for await buffer in opened.samples() {
                if interruption.isInterrupted { break }
                iqBuffers += 1
                iqSamples += buffer.count
                _ = continuity.observe(buffer)
                if let iqRecorder {
                    try await iqRecorder.append(buffer)
                    iqRecordedFrames += buffer.count
                }
                let slice = analyzer.process(buffer)
                if let current = strongestSlice {
                    if slice.peakDBFS > current.peakDBFS { strongestSlice = slice }
                } else {
                    strongestSlice = slice
                }
                if let carrierPeak = carrierPeakDBFS(in: slice, offsetHz: expectedCarrierOffsetHz) {
                    targetCarrierPeakDBFS = max(targetCarrierPeakDBFS ?? -.infinity, carrierPeak)
                }
                let audio = demodulator.process(
                    buffer,
                    mode: mode,
                    squelchDBFS: receiverSquelchDBFS,
                    configuration: audioDSP
                )
                if mode == .wfm {
                    broadcast.observe(stereoStatus: demodulator.wfmStereoStatus, rdsState: demodulator.rdsState)
                }
                if let audio {
                    demodulatedBuffers += 1
                    demodulatedFrames += audio.frameCount
                    audioChannelLayout = audio.channelLayout
                    audioSamples.append(contentsOf: audio.samples)
                    await output.append(audio)
                }
                if iqSamples >= targetIQSamples || ContinuousClock.now >= deadline { break }
            }
            durationSeconds = Date().timeIntervalSince(started)
            let deviceError = await opened.lastError
            await opened.stop()
            device = nil
            interruption.clearHandler()

            let iqResult = await finishIQRecording(iqRecorder, recordedFrames: iqRecordedFrames)
            iqRecordingMetadata = iqResult.metadata
            iqRecordingError = iqResult.error
            iqRecorder = nil

            snapshot = await waitForCompletion(output, timeoutSeconds: 5)
            metrics = audioSamples.isEmpty ? nil : measure(audioSamples)
            if !audioSamples.isEmpty {
                try FileManager.default.createDirectory(at: wavURL.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try writeWAV(ChromaSDRCore.AudioBuffer(samples: audioSamples, sampleRate: AudioOutput.sampleRateHz,
                                                      channelLayout: audioChannelLayout), to: wavURL)
                wavPath = wavURL.path
            }

            var problems: [String] = []
            if let deviceError { problems.append(deviceError.localizedDescription) }
            if interruption.isInterrupted { problems.append("Capture interrupted by signal.") }
            if let iqRecordingError { problems.append(iqRecordingError) }
            if let error = snapshot.lastError { problems.append(error) }
            if !snapshot.isRunning { problems.append("The receiver audio engine stopped during playback.") }
            if iqBuffers == 0 { problems.append("The receiver produced no I/Q buffers.") }
            if continuity.droppedSamples != 0 || continuity.discontinuities != 0 {
                problems.append("I/Q continuity reported \(continuity.droppedSamples) dropped samples and \(continuity.discontinuities) discontinuities.")
            }
            let minimumDemodulatedFrames = Int(AudioOutput.sampleRateHz * Double(captureSeconds) * 0.8)
            if demodulatedFrames < minimumDemodulatedFrames {
                problems.append("Demodulated \(demodulatedFrames) frames; expected at least \(minimumDemodulatedFrames).")
            }
            if let metrics {
                if !metrics.finite { problems.append("Demodulated PCM contains non-finite samples.") }
                if metrics.rms < minimumSignal || metrics.peak < minimumSignal {
                    problems.append("Demodulated PCM is silent.")
                }
                if metrics.peak > 1 { problems.append("Demodulated PCM exceeds full scale.") }
            } else {
                problems.append("The demodulator produced no PCM.")
            }
            if snapshot.submittedFrames != UInt64(demodulatedFrames) {
                problems.append("Submitted \(snapshot.submittedFrames) of \(demodulatedFrames) demodulated frames.")
            }
            if snapshot.completedFrames != UInt64(demodulatedFrames) {
                problems.append("Completed \(snapshot.completedFrames) of \(demodulatedFrames) demodulated frames.")
            }
            if snapshot.droppedFrames != 0 {
                problems.append("Dropped \(snapshot.droppedFrames) audio frames.")
            }
            if strongestSlice == nil { problems.append("The spectrum analyzer produced no slice.") }
            if let target = targetCarrierPeakDBFS, target.isFinite, target <= -100 {
                problems.append("The expected carrier was not detected.")
            } else if targetCarrierPeakDBFS == nil {
                problems.append("The expected carrier was not detected.")
            }

            await output.stop()
            let broadcastReport = mode == .wfm ? broadcast.report() : nil
            let iqRecordingReport = makeIQRecordingReport(
                directory: options.iqOutputDirectory,
                dataURL: iqRecordingURL,
                metadata: iqRecordingMetadata,
                error: iqRecordingError
            )
            let report = makeReceiverReport(
                source: source,
                status: problems.isEmpty ? "pass" : "fail",
                device: deviceDescriptor,
                centerFrequencyHz: centerFrequencyHz,
                sampleRateHz: sampleRateHz,
                mode: mode,
                audioDSPDescription: audioDSPDescription,
                durationSeconds: durationSeconds,
                expectedCarrierOffsetHz: expectedCarrierOffsetHz,
                iqBuffers: iqBuffers,
                iqSamples: iqSamples,
                iqDurationSeconds: Double(iqSamples) / sampleRateHz,
                continuity: continuity,
                strongestSlice: strongestSlice,
                targetCarrierDBFS: targetCarrierPeakDBFS,
                demodulatedBuffers: demodulatedBuffers,
                demodulatedFrames: demodulatedFrames,
                audioChannelLayout: audioChannelLayout,
                broadcast: broadcastReport,
                iqRecording: iqRecordingReport,
                metrics: metrics,
                wavPath: wavPath,
                error: problems.isEmpty ? nil : problems.joined(separator: " ")
            )
            return ProbeReport(
                success: report.status == "pass",
                mode: "receiver",
                realTimeRequested: true,
                tone: nil,
                outputDevice: outputDeviceInfo(),
                offline: nil,
                realTime: nil,
                receiver: report,
                wfmStereo: nil,
                udpLoopback: nil,
                audioOutput: snapshot,
                errors: report.error.map { [$0] } ?? []
            )
        } catch {
            snapshot = SnapshotReport(await output.snapshot())
            await output.stop()
            if let device { await device.stop() }
            interruption.clearHandler()
            let iqResult = await finishIQRecording(iqRecorder, recordedFrames: iqRecordedFrames)
            iqRecordingMetadata = iqResult.metadata
            iqRecordingError = iqResult.error
            iqRecorder = nil
            var message = error.localizedDescription
            if let iqRecordingError { message += " \(iqRecordingError)" }
            let broadcastReport = mode == .wfm ? broadcast.report() : nil
            let iqRecordingReport = makeIQRecordingReport(
                directory: options.iqOutputDirectory,
                dataURL: iqRecordingURL,
                metadata: iqRecordingMetadata,
                error: iqRecordingError
            )
            let report = makeReceiverReport(
                source: source,
                status: "fail",
                device: deviceDescriptor,
                centerFrequencyHz: centerFrequencyHz,
                sampleRateHz: sampleRateHz,
                mode: mode,
                audioDSPDescription: audioDSPDescription,
                durationSeconds: durationSeconds,
                expectedCarrierOffsetHz: expectedCarrierOffsetHz,
                iqBuffers: iqBuffers,
                iqSamples: iqSamples,
                iqDurationSeconds: Double(iqSamples) / sampleRateHz,
                continuity: continuity,
                strongestSlice: strongestSlice,
                targetCarrierDBFS: targetCarrierPeakDBFS,
                demodulatedBuffers: demodulatedBuffers,
                demodulatedFrames: demodulatedFrames,
                audioChannelLayout: audioChannelLayout,
                broadcast: broadcastReport,
                iqRecording: iqRecordingReport,
                metrics: metrics,
                wavPath: wavPath,
                error: message
            )
            return ProbeReport(
                success: false,
                mode: "receiver",
                realTimeRequested: true,
                tone: nil,
                outputDevice: outputDeviceInfo(),
                offline: nil,
                realTime: nil,
                receiver: report,
                wfmStereo: nil,
                udpLoopback: nil,
                audioOutput: snapshot,
                errors: [message]
            )
        }
    }

    private static func carrierPeakDBFS(in slice: SpectrumSlice, offsetHz: Double) -> Float? {
        let targetFrequencyHz = slice.centerFrequency + offsetHz
        var peak: Float = -.infinity
        for (index, value) in slice.binsDBFS.enumerated() {
            if abs(slice.frequency(atBin: index) - targetFrequencyHz) <= 2_000 {
                peak = max(peak, value)
            }
        }
        return peak.isFinite ? peak : nil
    }

    private static func receiverMode(for source: String) -> DemodulationMode {
        source == "simulator" ? .wfm : .fm
    }

    private static func receiverAudioDSP(
        for source: String,
        mode: DemodulationMode
    ) -> AudioDSPConfiguration {
        AudioDSPConfiguration(lowPassHz: mode == .wfm ? 20_000 : (source == "simulator" ? 20_000 : 12_000),
                              highPassHz: 20)
    }

    private static func receiverAudioDSPDescription(for source: String, mode: DemodulationMode) -> String {
        "highPassHz=20, lowPassHz=\(mode == .wfm ? 20_000 : (source == "simulator" ? 20_000 : 12_000))"
    }

    private static func waitForCompletion(
        _ output: AudioOutput,
        timeoutSeconds: Double
    ) async -> SnapshotReport {
        var snapshot = SnapshotReport(await output.snapshot())
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeoutSeconds))
        while snapshot.pendingFrames > 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
            snapshot = SnapshotReport(await output.snapshot())
        }
        return snapshot
    }

    private static func makeTone(channelLayout: ChromaSDRCore.AudioChannelLayout) -> ChromaSDRCore.AudioBuffer {
        let frameCount = Int(AudioOutput.sampleRateHz * toneDurationSeconds)
        let amplitude = pow(10, tonePeakDBFS / 20)
        let omega = 2 * Double.pi * toneFrequencyHz / AudioOutput.sampleRateHz
        var samples = [Float](repeating: 0, count: frameCount * channelLayout.channelCount)
        for frame in 0..<frameCount {
            let value = Float(amplitude * sin(omega * Double(frame)))
            for channel in 0..<channelLayout.channelCount {
                samples[frame * channelLayout.channelCount + channel] = value
            }
        }
        return ChromaSDRCore.AudioBuffer(samples: samples, sampleRate: AudioOutput.sampleRateHz, channelLayout: channelLayout)
    }

    private static func measure(_ samples: [Float]) -> Metrics {
        var sum = 0.0
        var peak = 0.0
        var finite = true
        for sample in samples {
            guard sample.isFinite else {
                finite = false
                continue
            }
            let value = Double(sample)
            sum += value * value
            peak = max(peak, abs(value))
        }
        let rms = samples.isEmpty ? 0 : sqrt(sum / Double(samples.count))
        return Metrics(
            rms: rms,
            peak: peak,
            rmsDBFS: 20 * log10(max(rms, 1e-12)),
            peakDBFS: 20 * log10(max(peak, 1e-12)),
            finite: finite
        )
    }

    private static func writeWAV(_ audio: ChromaSDRCore.AudioBuffer, to url: URL) throws {
        let channelCount = audio.channelLayout.channelCount
        guard audio.frameCount > 0, audio.samples.count == audio.frameCount * channelCount,
              audio.sampleRate.isFinite, audio.sampleRate > 0, audio.sampleRate <= Double(UInt32.max) / Double(2 * channelCount),
              audio.samples.count <= (Int(UInt32.max) - 36) / 2 else {
            throw ProbeError.invalidWAVRequest
        }
        let sampleRate = UInt32(audio.sampleRate.rounded())
        let dataSize = UInt32(audio.samples.count * 2)
        var data = Data()
        append("RIFF", to: &data)
        append(UInt32(36) + dataSize, to: &data)
        append("WAVE", to: &data)
        append("fmt ", to: &data)
        append(UInt32(16), to: &data)
        append(UInt16(1), to: &data)
        append(UInt16(channelCount), to: &data)
        append(sampleRate, to: &data)
        append(sampleRate * UInt32(2 * channelCount), to: &data)
        append(UInt16(2 * channelCount), to: &data)
        append(UInt16(16), to: &data)
        append("data", to: &data)
        append(dataSize, to: &data)
        for sample in audio.samples {
            let clamped = sample.isFinite ? min(max(sample, -1), 1) : 0
            append(UInt16(bitPattern: Int16((Double(clamped) * 32_767).rounded())), to: &data)
        }
        try data.write(to: url, options: .atomic)
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }

    private static func append(_ value: String, to data: inout Data) {
        data.append(contentsOf: value.utf8)
    }

    private final class ProbeInterruption: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: (@Sendable () -> Void)?
        private var interrupted = false

        var isInterrupted: Bool {
            lock.lock()
            defer { lock.unlock() }
            return interrupted
        }

        func setHandler(_ handler: @escaping @Sendable () -> Void) {
            lock.lock()
            self.handler = handler
            let shouldCall = interrupted
            lock.unlock()
            if shouldCall { handler() }
        }

        func clearHandler() {
            lock.lock()
            handler = nil
            lock.unlock()
        }

        func interrupt() {
            lock.lock()
            interrupted = true
            let handler = self.handler
            lock.unlock()
            handler?()
        }
    }

    private final class ProbeSignalHandlers {
        let interruption = ProbeInterruption()
        private var sources: [DispatchSourceSignal] = []

        init() {
            for signalNumber in [SIGINT, SIGTERM] {
                signal(signalNumber, SIG_IGN)
                let source = DispatchSource.makeSignalSource(
                    signal: signalNumber,
                    queue: .global(qos: .utility)
                )
                source.setEventHandler { [interruption] in interruption.interrupt() }
                sources.append(source)
                source.resume()
            }
        }

        func restore() {
            for source in sources { source.cancel() }
            sources.removeAll()
            signal(SIGINT, SIG_DFL)
            signal(SIGTERM, SIG_DFL)
        }
    }

    private static func posixError(_ operation: String) -> NSError {
        let code = Int(errno)
        return NSError(
            domain: NSPOSIXErrorDomain,
            code: code,
            userInfo: [NSLocalizedDescriptionKey: "\(operation): \(String(cString: strerror(Int32(code))))"]
        )
    }

    private final class UDPLoopbackReceiver {
        let port: UInt16
        private let descriptor: Int32

        init() throws {
            descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard descriptor >= 0 else { throw ChromaSDRAudioProbe.posixError("socket") }
            let socketDescriptor = descriptor

            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            var loopback = in_addr()
            guard inet_pton(AF_INET, "127.0.0.1", &loopback) == 1 else {
                close(descriptor)
                throw ChromaSDRAudioProbe.posixError("inet_pton")
            }
            address.sin_addr = loopback
            address.sin_port = 0
            let bindStatus = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(socketDescriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindStatus == 0 else {
                close(descriptor)
                throw ChromaSDRAudioProbe.posixError("bind")
            }

            var bound = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameStatus = withUnsafeMutablePointer(to: &bound) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(socketDescriptor, $0, &length)
                }
            }
            guard nameStatus == 0 else {
                close(descriptor)
                throw ChromaSDRAudioProbe.posixError("getsockname")
            }
            port = UInt16(bigEndian: bound.sin_port)

            var receiveBuffer: Int32 = 1_048_576
            if setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &receiveBuffer,
                          socklen_t(MemoryLayout<Int32>.size)) != 0 {
                close(descriptor)
                throw ChromaSDRAudioProbe.posixError("setsockopt(SO_RCVBUF)")
            }
        }

        deinit {
            close(descriptor)
        }

        func receive(expectedCount: Int, timeoutSeconds: Double) throws -> [Data] {
            var timeout = timeval(
                tv_sec: Int(timeoutSeconds),
                tv_usec: Int32((timeoutSeconds - floor(timeoutSeconds)) * 1_000_000)
            )
            guard setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                             socklen_t(MemoryLayout<timeval>.size)) == 0 else {
                throw ChromaSDRAudioProbe.posixError("setsockopt(SO_RCVTIMEO)")
            }

            var datagrams: [Data] = []
            var buffer = [UInt8](repeating: 0, count: 2_048)
            for _ in 0..<expectedCount {
                let count = buffer.withUnsafeMutableBytes { bytes -> Int in
                    guard let baseAddress = bytes.baseAddress else { return -1 }
                    return recvfrom(descriptor, baseAddress, bytes.count, 0, nil, nil)
                }
                guard count >= 0 else { throw ChromaSDRAudioProbe.posixError("recvfrom") }
                datagrams.append(Data(buffer.prefix(count)))
            }

            var extraTimeout = timeval(tv_sec: 0, tv_usec: 100_000)
            _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &extraTimeout,
                           socklen_t(MemoryLayout<timeval>.size))
            let extraCount = buffer.withUnsafeMutableBytes { bytes -> Int in
                guard let baseAddress = bytes.baseAddress else { return -1 }
                return recvfrom(descriptor, baseAddress, bytes.count, 0, nil, nil)
            }
            if extraCount >= 0 { throw UDPProbeError.unexpectedDatagram }
            if errno != EAGAIN && errno != EWOULDBLOCK { throw ChromaSDRAudioProbe.posixError("recvfrom(extra)") }
            return datagrams
        }
    }

    private enum UDPProbeError: LocalizedError {
        case unexpectedDatagram

        var errorDescription: String? { "Received an unexpected extra UDP datagram." }
    }

    private static func outputDeviceInfo() -> OutputReport {
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        var defaultDeviceID = AudioObjectID(0)
        var defaultAddress = propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        var defaultSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let defaultStatus = AudioObjectGetPropertyData(
            systemObject, &defaultAddress, 0, nil, &defaultSize, &defaultDeviceID
        )

        var devicesAddress = propertyAddress(kAudioHardwarePropertyDevices)
        var devicesSize: UInt32 = 0
        var deviceIDs: [AudioObjectID] = []
        let sizeStatus = AudioObjectGetPropertyDataSize(
            systemObject, &devicesAddress, 0, nil, &devicesSize
        )
        if sizeStatus == noErr, devicesSize >= UInt32(MemoryLayout<AudioObjectID>.size) {
            let count = Int(devicesSize) / MemoryLayout<AudioObjectID>.stride
            deviceIDs = [AudioObjectID](repeating: 0, count: count)
            var readSize = devicesSize
            let readStatus = deviceIDs.withUnsafeMutableBytes { bytes in
                guard let baseAddress = bytes.baseAddress else { return sizeStatus }
                return AudioObjectGetPropertyData(
                    systemObject, &devicesAddress, 0, nil, &readSize, baseAddress
                )
            }
            if readStatus != noErr { deviceIDs.removeAll(keepingCapacity: false) }
        }

        var devices: [OutputDeviceReport] = []
        for deviceID in deviceIDs {
            guard let channels = outputChannelCount(deviceID), channels > 0 else { continue }
            devices.append(deviceReport(deviceID, isDefault: deviceID == defaultDeviceID,
                                        outputChannels: channels))
        }

        var error: String?
        if defaultStatus != noErr || defaultDeviceID == 0 {
            error = "CoreAudio default output query failed with status \(defaultStatus)."
        } else if !devices.contains(where: { $0.id == defaultDeviceID }) {
            let fallback = deviceReport(defaultDeviceID, isDefault: true,
                                        outputChannels: outputChannelCount(defaultDeviceID))
            devices.append(fallback)
        }
        devices.sort { ($0.name ?? "") < ($1.name ?? "") }
        let defaultDevice = devices.first { $0.id == defaultDeviceID }
        return OutputReport(
            available: defaultStatus == noErr && defaultDeviceID != 0,
            defaultDeviceID: defaultStatus == noErr && defaultDeviceID != 0 ? defaultDeviceID : nil,
            defaultDevice: defaultDevice,
            devices: devices,
            error: error
        )
    }

    private static func deviceReport(
        _ deviceID: AudioObjectID,
        isDefault: Bool,
        outputChannels: Int?
    ) -> OutputDeviceReport {
        let format = outputFormat(deviceID)
        return OutputDeviceReport(
            id: deviceID,
            name: stringProperty(deviceID, selector: kAudioObjectPropertyName,
                                 scope: kAudioObjectPropertyScopeGlobal),
            uid: stringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID,
                                scope: kAudioObjectPropertyScopeGlobal),
            manufacturer: stringProperty(deviceID, selector: kAudioDevicePropertyDeviceManufacturer,
                                         scope: kAudioObjectPropertyScopeGlobal),
            isDefault: isDefault,
            outputChannels: outputChannels,
            sampleRateHz: format?.mSampleRate,
            format: format.map(AudioFormatReport.init)
        )
    }

    private static func outputChannelCount(_ deviceID: AudioObjectID) -> Int? {
        var address = propertyAddress(kAudioDevicePropertyStreamConfiguration,
                                      scope: kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioBufferList>.size) else { return nil }
        let memory = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { memory.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, memory) == noErr else { return nil }
        let buffers = UnsafeMutableAudioBufferListPointer(
            memory.assumingMemoryBound(to: AudioBufferList.self)
        )
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func outputFormat(_ deviceID: AudioObjectID) -> AudioStreamBasicDescription? {
        var address = propertyAddress(kAudioDevicePropertyStreamFormat, scope: kAudioObjectPropertyScopeOutput)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &format) == noErr else { return nil }
        return format
    }

    private static func stringProperty(
        _ object: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> String? {
        var address = propertyAddress(selector, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr,
              size == UInt32(MemoryLayout<CFString>.size) else { return nil }
        var value: CFString = "Unknown" as CFString
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, pointer)
        }
        guard status == noErr else { return nil }
        return value as String
    }

    private static func propertyAddress(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    private static func makeOfflineReport(
        status: String,
        framesRendered: Int,
        renderCalls: Int,
        metrics: Metrics?,
        wavPath: String?,
        error: String?,
        channels: Int = 1
    ) -> OfflineReport {
        OfflineReport(
            status: status,
            framesRendered: framesRendered,
            renderCalls: renderCalls,
            sampleRateHz: AudioOutput.sampleRateHz,
            channels: channels,
            rms: metrics?.rms,
            peak: metrics?.peak,
            rmsDBFS: metrics?.rmsDBFS,
            peakDBFS: metrics?.peakDBFS,
            wavPath: wavPath,
            error: error
        )
    }

    private static func makeReceiverReport(
        source: String,
        status: String,
        device: DeviceDescriptor?,
        centerFrequencyHz: Double,
        sampleRateHz: Double,
        mode: DemodulationMode,
        audioDSPDescription: String,
        durationSeconds: Double,
        expectedCarrierOffsetHz: Double,
        iqBuffers: Int,
        iqSamples: Int,
        iqDurationSeconds: Double,
        continuity: IQContinuity,
        strongestSlice: SpectrumSlice?,
        targetCarrierDBFS: Float?,
        demodulatedBuffers: Int,
        demodulatedFrames: Int,
        audioChannelLayout: ChromaSDRCore.AudioChannelLayout,
        broadcast: WFMBroadcastReport?,
        iqRecording: IQRecordingReport?,
        metrics: Metrics?,
        wavPath: String?,
        error: String?
    ) -> ReceiverReport {
        ReceiverReport(
            source: source,
            status: status,
            deviceName: device?.name,
            deviceID: device?.id,
            centerFrequencyHz: centerFrequencyHz,
            sampleRateHz: sampleRateHz,
            mode: mode.rawValue,
            squelchDBFS: receiverSquelchDBFS,
            audioDSP: audioDSPDescription,
            durationSeconds: durationSeconds,
            expectedCarrierOffsetHz: expectedCarrierOffsetHz,
            expectedCarrierFrequencyHz: centerFrequencyHz + expectedCarrierOffsetHz,
            iqBuffers: iqBuffers,
            iqSamples: iqSamples,
            iqDurationSeconds: iqDurationSeconds,
            iqDroppedSamples: continuity.droppedSamples,
            iqDiscontinuities: continuity.discontinuities,
            spectrumPeakDBFS: finiteDouble(strongestSlice?.peakDBFS),
            spectrumPeakFrequencyHz: strongestSlice.map { $0.frequency(atBin: $0.peakIndex) },
            spectrumNoiseFloorDBFS: finiteDouble(strongestSlice?.noiseFloorDBFS),
            spectrumResolutionBandwidthHz: strongestSlice?.resolutionBandwidthHz,
            targetCarrierDBFS: finiteDouble(targetCarrierDBFS),
            demodulatedBuffers: demodulatedBuffers,
            demodulatedFrames: demodulatedFrames,
            channels: audioChannelLayout.channelCount,
            audioChannelLayout: audioChannelLayout == .mono ? "mono" : "stereo",
            wfmBroadcast: broadcast,
            iqRecording: iqRecording,
            rms: metrics?.rms,
            peak: metrics?.peak,
            rmsDBFS: metrics?.rmsDBFS,
            peakDBFS: metrics?.peakDBFS,
            wavPath: wavPath,
            error: error
        )
    }

    private static func finishIQRecording(
        _ recorder: IQRecorder?,
        recordedFrames: Int
    ) async -> (metadata: IQRecordingMetadata?, error: String?) {
        guard let recorder else { return (nil, nil) }
        guard recordedFrames > 0 else {
            await recorder.cancel()
            return (nil, nil)
        }
        do {
            return (try await recorder.stop(), nil)
        } catch {
            await recorder.cancel()
            return (nil, error.localizedDescription)
        }
    }

    private static func makeIQRecordingReport(
        directory: String?,
        dataURL: URL?,
        metadata: IQRecordingMetadata?,
        error: String?
    ) -> IQRecordingReport? {
        guard let directory else { return nil }
        return IQRecordingReport(
            format: "iq",
            directory: URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL.path,
            dataPath: dataURL?.path,
            metadataPath: dataURL?.deletingPathExtension().appendingPathExtension("json").path,
            metadata: metadata,
            error: error
        )
    }

    private static func finiteDouble(_ value: Float?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return Double(value)
    }

    private struct Options {
        var run = false
        var stereo = false
        var wfmStereo = false
        var udpLoopback = false
        var receiver: String?
        var receiverMode: DemodulationMode?
        var frequencyHz: Double?
        var seconds: Int?
        var iqOutputDirectory: String?
    }

    private static func parseArguments(_ arguments: [String]) throws -> Options {
        var options = Options()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--run":
                options.run = true
                index += 1
            case "--stereo":
                options.stereo = true
                index += 1
            case "--wfm-stereo":
                options.wfmStereo = true
                index += 1
            case "--udp-loopback":
                options.udpLoopback = true
                index += 1
            case "--receiver":
                guard index + 1 < arguments.count else {
                    throw ProbeError.missingValue(argument)
                }
                let value = arguments[index + 1].lowercased()
                guard ["simulator", "rtlsdr"].contains(value) else {
                    throw ProbeError.invalidReceiver(value)
                }
                options.receiver = value
                index += 2
            case "--receiver-mode":
                guard index + 1 < arguments.count else {
                    throw ProbeError.missingValue(argument)
                }
                let value = arguments[index + 1].lowercased()
                guard value == "fm" || value == "wfm" else {
                    throw ProbeError.invalidReceiverMode(value)
                }
                options.receiverMode = value == "fm" ? .fm : .wfm
                index += 2
            case "--seconds":
                guard index + 1 < arguments.count else {
                    throw ProbeError.missingValue(argument)
                }
                guard let value = Int(arguments[index + 1]), (1...30).contains(value) else {
                    throw ProbeError.invalidSeconds(arguments[index + 1])
                }
                options.seconds = value
                index += 2
            case "--iq-output":
                guard index + 1 < arguments.count else {
                    throw ProbeError.missingValue(argument)
                }
                let value = arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else { throw ProbeError.invalidIQOutput }
                options.iqOutputDirectory = value
                index += 2
            case "--frequency":
                guard index + 1 < arguments.count else {
                    throw ProbeError.missingValue(argument)
                }
                guard let value = Double(arguments[index + 1]), value.isFinite, value > 0 else {
                    throw ProbeError.invalidFrequency(arguments[index + 1])
                }
                options.frequencyHz = value
                index += 2
            case "--help", "-h":
                print("Usage: ChromaSDRAudioProbe [--stereo | --wfm-stereo | --udp-loopback] [--run] [--receiver simulator|rtlsdr [--frequency Hz] [--receiver-mode fm|wfm] [--seconds 1...30] [--iq-output DIR]]")
                print("Default: render a 1 kHz, -20 dBFS tone offline to dist/audio-probe.wav.")
                print("--stereo: render dual-mono 1 kHz tone to a stereo WAV.")
                print("--wfm-stereo: demodulate synthetic 19 kHz-pilot L/R tones through the stereo graph; --run also plays it.")
                print("--udp-loopback: send deterministic S16LE mono/stereo tones through UDPAudioSink to a loopback receiver.")
                print("--run: also play the direct tone for 1 second through the default output.")
                print("--receiver simulator|rtlsdr --run: tune a known carrier and play demodulated audio.")
                print("--receiver-mode fm|wfm: override the source default; WFM reports stereo pilot and RDS state.")
                print("--seconds 1...30: receiver capture duration (default 1).")
                print("--iq-output DIR: also save raw native .iq buffers before demodulation (receiver mode only).")
                exit(0)
            default:
                throw ProbeError.unknownArgument(argument)
            }
        }
        if options.receiver != nil && !options.run {
            throw ProbeError.receiverRequiresRun
        }
        if options.receiverMode != nil && options.receiver == nil {
            throw ProbeError.receiverModeRequiresReceiver
        }
        if options.seconds != nil && options.receiver == nil {
            throw ProbeError.secondsRequireReceiver
        }
        if options.iqOutputDirectory != nil && options.receiver == nil {
            throw ProbeError.iqOutputRequiresReceiver
        }
        if options.stereo && options.receiver != nil {
            throw ProbeError.stereoRequiresDirectTone
        }
        if options.wfmStereo && options.receiver != nil {
            throw ProbeError.wfmStereoRequiresSynthetic
        }
        if options.wfmStereo && options.stereo {
            throw ProbeError.wfmStereoConflictsWithDirectStereo
        }
        if options.udpLoopback && (options.receiver != nil || options.wfmStereo || options.stereo || options.run) {
            throw ProbeError.udpLoopbackRequiresStandalone
        }
        if options.frequencyHz != nil && options.receiver == nil {
            throw ProbeError.frequencyRequiresReceiver
        }
        return options
    }
}

private struct ProbeReport: Codable {
    let success: Bool
    let mode: String
    let realTimeRequested: Bool
    let tone: ToneReport?
    let outputDevice: OutputReport
    let offline: OfflineReport?
    let realTime: RealTimeReport?
    let receiver: ReceiverReport?
    let wfmStereo: WFMStereoReport?
    let udpLoopback: UDPLoopbackReport?
    let audioOutput: SnapshotReport?
    let errors: [String]
}

private struct FailureReport: Codable {
    let success: Bool
    let error: String

    init(error: String) {
        success = false
        self.error = error
    }
}

private struct ToneReport: Codable {
    let frequencyHz: Double
    let peakDBFS: Double
    let durationSeconds: Double
    let sampleRateHz: Double
    let channels: Int
    let frames: Int
    let amplitude: Double
    let expectedRMS: Double

    init(buffer: ChromaSDRCore.AudioBuffer, amplitude: Double, expectedRMS: Double) {
        frequencyHz = ChromaSDRAudioProbe.toneFrequencyHz
        peakDBFS = ChromaSDRAudioProbe.tonePeakDBFS
        durationSeconds = ChromaSDRAudioProbe.toneDurationSeconds
        sampleRateHz = AudioOutput.sampleRateHz
        channels = buffer.channelLayout.channelCount
        frames = buffer.frameCount
        self.amplitude = amplitude
        self.expectedRMS = expectedRMS
    }
}

private struct OfflineReport: Codable {
    let status: String
    let framesRendered: Int
    let renderCalls: Int
    let sampleRateHz: Double
    let channels: Int
    let rms: Double?
    let peak: Double?
    let rmsDBFS: Double?
    let peakDBFS: Double?
    let wavPath: String?
    let error: String?
}

private struct RealTimeReport: Codable {
    let status: String
    let requested: Bool
    let framesScheduled: UInt64
    let error: String?
}

private struct ReceiverReport: Codable {
    let source: String
    let status: String
    let deviceName: String?
    let deviceID: String?
    let centerFrequencyHz: Double
    let sampleRateHz: Double
    let mode: String
    let squelchDBFS: Double
    let audioDSP: String
    let durationSeconds: Double
    let expectedCarrierOffsetHz: Double
    let expectedCarrierFrequencyHz: Double
    let iqBuffers: Int
    let iqSamples: Int
    let iqDurationSeconds: Double
    let iqDroppedSamples: UInt64
    let iqDiscontinuities: Int
    let spectrumPeakDBFS: Double?
    let spectrumPeakFrequencyHz: Double?
    let spectrumNoiseFloorDBFS: Double?
    let spectrumResolutionBandwidthHz: Double?
    let targetCarrierDBFS: Double?
    let demodulatedBuffers: Int
    let demodulatedFrames: Int
    let channels: Int
    let audioChannelLayout: String
    let wfmBroadcast: WFMBroadcastReport?
    let iqRecording: IQRecordingReport?
    let rms: Double?
    let peak: Double?
    let rmsDBFS: Double?
    let peakDBFS: Double?
    let wavPath: String?
    let error: String?
}

private struct IQRecordingReport: Codable {
    let format: String
    let directory: String
    let dataPath: String?
    let metadataPath: String?
    let metadata: IQRecordingMetadata?
    let error: String?
}

private struct WFMBroadcastObservation {
    var stereoStatus = WFMStereoStatus()
    var stereoLockedObserved = false
    var stereoPilotPresentObserved = false
    var stereoLockedBuffers = 0
    var stereoPilotPresentBuffers = 0
    var maximumStereoBlend: Float = 0
    var maximumStereoPilotLevel: Float = 0
    var rdsState = RDSState()
    var rdsSynchronizedObserved = false
    var rdsSynchronizedBuffers = 0

    mutating func observe(stereoStatus: WFMStereoStatus, rdsState: RDSState) {
        self.stereoStatus = stereoStatus
        self.rdsState = rdsState
        if stereoStatus.isLocked {
            stereoLockedObserved = true
            stereoLockedBuffers += 1
        }
        if stereoStatus.pilotPresent {
            stereoPilotPresentObserved = true
            stereoPilotPresentBuffers += 1
        }
        maximumStereoBlend = max(maximumStereoBlend, stereoStatus.blend)
        maximumStereoPilotLevel = max(maximumStereoPilotLevel, stereoStatus.pilotLevel)
        if rdsState.isSynchronized {
            rdsSynchronizedObserved = true
            rdsSynchronizedBuffers += 1
        }
    }

    func report() -> WFMBroadcastReport {
        let decodeStatus: String
        if rdsState.validGroups > 0 {
            decodeStatus = "rds_groups_decoded"
        } else if rdsSynchronizedObserved || rdsState.isSynchronized {
            decodeStatus = "rds_sync_observed"
        } else if stereoLockedObserved || stereoPilotPresentObserved {
            decodeStatus = "pilot_observed"
        } else {
            decodeStatus = "not_observed"
        }
        return WFMBroadcastReport(
            stereoFinal: WFMStereoStatusReport(stereoStatus),
            stereoAggregate: WFMStereoAggregateReport(
                lockedObserved: stereoLockedObserved,
                pilotPresentObserved: stereoPilotPresentObserved,
                lockedBuffers: stereoLockedBuffers,
                pilotPresentBuffers: stereoPilotPresentBuffers,
                maximumBlend: maximumStereoBlend,
                maximumPilotLevel: maximumStereoPilotLevel
            ),
            rdsFinal: RDSStateReport(rdsState),
            rdsSynchronizedObserved: rdsSynchronizedObserved,
            rdsSynchronizedBuffers: rdsSynchronizedBuffers,
            decodeStatus: decodeStatus
        )
    }
}

private struct WFMBroadcastReport: Codable {
    let stereoFinal: WFMStereoStatusReport
    let stereoAggregate: WFMStereoAggregateReport
    let rdsFinal: RDSStateReport
    let rdsSynchronizedObserved: Bool
    let rdsSynchronizedBuffers: Int
    let decodeStatus: String
}

private struct WFMStereoStatusReport: Codable {
    let isLocked: Bool
    let pilotPresent: Bool
    let blend: Float
    let pilotLevel: Float
    let pilotFrequencyHz: Double

    init(_ status: WFMStereoStatus) {
        isLocked = status.isLocked
        pilotPresent = status.pilotPresent
        blend = status.blend
        pilotLevel = status.pilotLevel
        pilotFrequencyHz = status.pilotFrequencyHz
    }
}

private struct WFMStereoAggregateReport: Codable {
    let lockedObserved: Bool
    let pilotPresentObserved: Bool
    let lockedBuffers: Int
    let pilotPresentBuffers: Int
    let maximumBlend: Float
    let maximumPilotLevel: Float
}

private struct RDSStateReport: Codable {
    let isSynchronized: Bool
    let programmeIdentification: UInt16?
    let programmeIdentificationHex: String?
    let programmeService: String?
    let radiotext: String?
    let trafficAnnouncement: Bool?
    let trafficProgramme: Bool?
    let musicSpeech: Bool?
    let programmeTypeCode: Int?
    let validGroups: UInt64
    let validBlocks: UInt64
    let correctedGroups: UInt64?
    let correctedBlocks: UInt64?
    let blockErrors: UInt64
    let crcErrors: UInt64
    let offsetErrors: UInt64
    let incompleteGroups: UInt64
    let resynchronizations: UInt64
    let updateAge: RDSUpdateAgesReport

    init(_ state: RDSState) {
        isSynchronized = state.isSynchronized
        programmeIdentification = state.programmeIdentification
        programmeIdentificationHex = state.programmeIdentification.map { String(format: "%04X", $0) }
        programmeService = state.programmeService
        radiotext = state.radiotext
        trafficAnnouncement = state.trafficAnnouncement
        trafficProgramme = state.trafficProgramme
        musicSpeech = state.musicSpeech
        programmeTypeCode = state.programmeTypeCode
        validGroups = state.validGroups
        validBlocks = state.validBlocks
        correctedGroups = state.correctedGroups > 0 ? state.correctedGroups : nil
        correctedBlocks = state.correctedBlocks > 0 ? state.correctedBlocks : nil
        blockErrors = state.blockErrors
        crcErrors = state.crcErrors
        offsetErrors = state.offsetErrors
        incompleteGroups = state.incompleteGroups
        resynchronizations = state.resynchronizations
        updateAge = RDSUpdateAgesReport(state.updateAge)
    }
}

private struct RDSUpdateAgesReport: Codable {
    let group: Double?
    let programmeIdentification: Double?
    let programmeService: Double?
    let radiotext: Double?
    let flags: Double?

    init(_ ages: RDSUpdateAges) {
        group = ages.group
        programmeIdentification = ages.programmeIdentification
        programmeService = ages.programmeService
        radiotext = ages.radiotext
        flags = ages.flags
    }
}

private struct WFMStereoReport: Codable {
    let status: String
    let sampleRateHz: Double
    let channels: Int
    let audioDSP: String
    let frames: Int
    let durationSeconds: Double
    let leftToneHz: Double
    let rightToneHz: Double
    let leftLevel: Double
    let rightLevel: Double
    let leftLevelDBFS: Double
    let rightLevelDBFS: Double
    let leftCrosstalkDB: Double
    let rightCrosstalkDB: Double
    let leftCrosstalkDBFS: Double
    let rightCrosstalkDBFS: Double
    let pilotLocked: Bool
    let pilotPresent: Bool
    let blend: Float
    let pilotLevel: Float
    let pilotFrequencyHz: Double
    let wavPath: String?
    let error: String?
}

private struct UDPLoopbackReport: Codable {
    let status: String
    let host: String
    let sampleRateHz: Double
    let encoding: String
    let durationSeconds: Double
    let mono: UDPLayoutReport
    let stereo: UDPLayoutReport
    let error: String?
}

private struct UDPLayoutReport: Codable {
    let status: String
    let channelLayout: String
    let channels: Int
    let frames: Int
    let durationSeconds: Double
    let expectedPacketCount: Int
    let receivedPacketCount: Int
    let packetSizes: [Int]
    let receivedBytes: Int
    let packetSizesVerified: Bool
    let byteOrderVerified: Bool
    let channelLayoutVerified: Bool
    let rms: Double
    let peak: Double
    let rmsDBFS: Double
    let peakDBFS: Double
    let leftLevel: Double?
    let rightLevel: Double?
    let leftLevelDBFS: Double?
    let rightLevelDBFS: Double?
    let crosstalkDBFS: Double?
    let pendingFrames: Int
    let pendingBuffers: Int
    let submittedFrames: UInt64
    let sentFrames: UInt64
    let sentPackets: UInt64
    let droppedFrames: UInt64
    let invalidBuffers: UInt64
    let failedPackets: UInt64
    let errorCount: UInt64
    let lastError: String?
    let error: String?
}

private struct SnapshotReport: Codable {
    let state: String
    let status: String
    let lastError: String?
    let isRunning: Bool
    let volume: Float
    let pendingFrames: Int
    let pendingMilliseconds: Double
    let submittedFrames: UInt64
    let completedFrames: UInt64
    let droppedFrames: UInt64

    init(_ snapshot: AudioOutputSnapshot) {
        state = snapshot.state.rawValue
        status = snapshot.status
        lastError = snapshot.lastError
        isRunning = snapshot.isRunning
        volume = snapshot.volume
        pendingFrames = snapshot.pendingFrames
        pendingMilliseconds = snapshot.pendingMilliseconds
        submittedFrames = snapshot.submittedFrames
        completedFrames = snapshot.completedFrames
        droppedFrames = snapshot.droppedFrames
    }
}

private struct Metrics {
    let rms: Double
    let peak: Double
    let rmsDBFS: Double
    let peakDBFS: Double
    let finite: Bool
}

private struct WFMStereoMetrics {
    let leftLevel: Double
    let rightLevel: Double
    let leftLevelDBFS: Double
    let rightLevelDBFS: Double
    let leftCrosstalkDB: Double
    let rightCrosstalkDB: Double
    let leftCrosstalkDBFS: Double
    let rightCrosstalkDBFS: Double
}

private struct OutputReport: Codable {
    let available: Bool
    let defaultDeviceID: UInt32?
    let defaultDevice: OutputDeviceReport?
    let devices: [OutputDeviceReport]
    let error: String?
}

private struct OutputDeviceReport: Codable {
    let id: UInt32
    let name: String?
    let uid: String?
    let manufacturer: String?
    let isDefault: Bool
    let outputChannels: Int?
    let sampleRateHz: Double?
    let format: AudioFormatReport?
}

private struct AudioFormatReport: Codable {
    let formatID: UInt32
    let formatFlags: UInt32
    let bytesPerPacket: UInt32
    let framesPerPacket: UInt32
    let bytesPerFrame: UInt32
    let channelsPerFrame: UInt32
    let bitsPerChannel: UInt32

    init(_ format: AudioStreamBasicDescription) {
        formatID = UInt32(format.mFormatID)
        formatFlags = UInt32(format.mFormatFlags)
        bytesPerPacket = format.mBytesPerPacket
        framesPerPacket = format.mFramesPerPacket
        bytesPerFrame = format.mBytesPerFrame
        channelsPerFrame = format.mChannelsPerFrame
        bitsPerChannel = format.mBitsPerChannel
    }
}

private enum ProbeError: LocalizedError {
    case unknownArgument(String)
    case missingValue(String)
    case invalidReceiver(String)
    case invalidReceiverMode(String)
    case invalidSeconds(String)
    case receiverModeRequiresReceiver
    case secondsRequireReceiver
    case invalidIQOutput
    case iqOutputRequiresReceiver
    case invalidFrequency(String)
    case receiverRequiresRun
    case frequencyRequiresReceiver
    case stereoRequiresDirectTone
    case wfmStereoRequiresSynthetic
    case wfmStereoConflictsWithDirectStereo
    case udpLoopbackRequiresStandalone
    case receiverNotFound(String, [String])
    case audioOutputStart(String)
    case incompleteRender(expected: Int, actual: Int)
    case invalidWAVRequest

    var errorDescription: String? {
        switch self {
        case let .unknownArgument(argument):
            "Unknown argument: \(argument). Use --help for usage."
        case let .missingValue(argument):
            "Missing value for \(argument)."
        case let .invalidReceiver(receiver):
            "Unsupported receiver: \(receiver). Use simulator or rtlsdr."
        case let .invalidReceiverMode(mode):
            "Unsupported receiver mode: \(mode). Use fm or wfm."
        case let .invalidSeconds(seconds):
            "Invalid seconds: \(seconds). Use an integer from 1 to 30."
        case .receiverModeRequiresReceiver:
            "--receiver-mode requires --receiver."
        case .secondsRequireReceiver:
            "--seconds requires --receiver."
        case .invalidIQOutput:
            "--iq-output requires a non-empty directory path."
        case .iqOutputRequiresReceiver:
            "--iq-output requires --receiver."
        case let .invalidFrequency(frequency):
            "Invalid frequency: \(frequency)."
        case .receiverRequiresRun:
            "Receiver mode requires --run because it plays real-time audio."
        case .frequencyRequiresReceiver:
            "--frequency requires --receiver."
        case .stereoRequiresDirectTone:
            "--stereo applies to the direct tone probe; receiver mode uses its demodulated channel layout."
        case .wfmStereoRequiresSynthetic:
            "--wfm-stereo is a synthetic mode and cannot be combined with --receiver."
        case .wfmStereoConflictsWithDirectStereo:
            "--wfm-stereo and --stereo select different probe fixtures."
        case .udpLoopbackRequiresStandalone:
            "--udp-loopback is standalone and cannot be combined with --run, --stereo, --wfm-stereo, or --receiver."
        case let .receiverNotFound(receiver, issues):
            issues.isEmpty ? "No \(receiver) receiver was found." : "No \(receiver) receiver was found. \(issues.joined(separator: " "))"
        case let .audioOutputStart(message):
            "The audio output engine did not start: \(message)"
        case let .incompleteRender(expected, actual):
            "Offline renderer returned \(actual) frames; expected \(expected)."
        case .invalidWAVRequest:
            "The rendered PCM cannot be represented as a 16-bit WAV."
        }
    }
}
