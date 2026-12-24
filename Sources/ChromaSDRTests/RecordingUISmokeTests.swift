import AppKit
import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import ChromaSDRScripting
import CoreAudio
import SwiftUI
import os

func recordingUISmokeTests() -> [TestCase] {
    let storage = TestCase(name: "recording workspace confines scripted simulator I/Q to its temporary directory") {
        try await withControlWorkspace { workspace, session in
            let directory = try recordingDirectory(session)
            // Exercise the storage contract at the simulator's lowest supported rate.
            // Larger blocks reduce the number of wakeups per contiguous capture.
            session.configuration.sampleRate = 240_000
            session.setSelectedVFOMode(.raw)
            session.configuration.fftSize = 16_384
            workspace.start(session)
            try await waitForWorkspace("Simulator never produced a spectrum") { session.spectrum != nil }
            let capture = ScriptCommand(op: .capture, payload: ScriptPayload(durationSeconds: 0.5))
            let first = try await session.applyScriptCommands([capture])
            let second = try await session.applyScriptCommands([capture])
            try expect(first != second, "Repeated script capture reused a path")
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            try expectEqual(files.map(\.pathExtension).sorted(), ["iq", "iq", "json", "json"])
            for file in files where file.pathExtension == "iq" {
                let recording = try IQRecorder.load(from: file)
                try expectEqual(recording.metadata.deviceID, "simulator")
                try expectEqual(recording.metadata.sampleRate, 240_000)
                try expectEqual(recording.metadata.frameCount, 120_000)
                try expectEqual(recording.metadata.durationSeconds, 0.5)
                try expectEqual(recording.metadata.discontinuities, 0)
                try expectEqual(recording.metadata.droppedSamples, 0)
            }
            let named = directory.appending(path: "explicit.iq")
            let custom = ScriptCommand(op: .capture, payload: ScriptPayload(durationSeconds: 0.14, path: named.path))
            let originalHz = session.configuration.centerFrequency
            let tune = ScriptCommand(op: .tune, payload: ScriptPayload(centerFrequencyHz: originalHz + 100_000))
            do {
                _ = try await session.applyScriptCommands([tune, custom, custom])
                throw TestFailure("Accepted duplicate script destinations")
            } catch SDRError.invalidConfiguration {}
            try expectEqual(session.configuration.centerFrequency, originalHz)
            _ = try await session.applyScriptCommands([custom])
            let before = try IQRecorder.load(from: named)
            try expectEqual(before.metadata.frameCount, 33_600)
            do {
                _ = try await session.applyScriptCommands([tune, custom])
                throw TestFailure("Overwrote named script capture")
            } catch SDRError.invalidConfiguration {}
            try expectEqual(session.configuration.centerFrequency, originalHz)
            try expectEqual(try IQRecorder.load(from: named).metadata, before.metadata)
            let longer = ScriptCommand(op: .capture, payload: ScriptPayload(durationSeconds: 10))
            let active = Task { try await session.applyScriptCommands([longer]) }
            try await waitForWorkspace("Script never started collecting samples") {
                let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
                return files?.contains { $0.hasSuffix(".partial") } == true
            }
            _ = try await session.applyScriptCommands([tune])
            do {
                _ = try await active.value
                throw TestFailure("Saved an interrupted capture after a retune")
            } catch is CancellationError {}
            try expectEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 6)
            _ = try await session.applyScriptCommands([capture])
            try expectEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 8)
        }
    }
    let interrupted = TestCase(name: "scripted I/Q rejects gaps retunes stalls and cancellation then recovers") {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let capture = IQCapture(directoryURL: directory)
        let sessionID = UUID()
        let configuration = ReceiverConfiguration(centerFrequency: 102_300_000, sampleRate: 240_000)
        let samples = (0..<32_768).map { Float($0) / 32_768 }
        func block(_ offset: UInt64, shift: Double = 0, gap: Bool = false) -> IQBuffer {
            IQBuffer(samples: samples, sampleRate: configuration.sampleRate,
                     centerFrequency: configuration.centerFrequency + shift,
                     firstSampleIndex: offset, discontinuity: gap)
        }
        for mode in ["gap", "retune", "flag", "cancel", "stall", "unaligned", "complete"] {
            let task = Task {
                try await capture.captureScripted(sessionID: sessionID, deviceID: "simulator", configuration: configuration,
                                                  durationSeconds: 0.100001, destination: nil)
            }
            let deadline = ContinuousClock.now + .seconds(2)
            while !(await capture.isRecording) {
                guard ContinuousClock.now < deadline else { throw TestFailure("Script did not begin") }
                try await Task.sleep(for: .milliseconds(2))
            }
            if mode == "complete" || mode == "unaligned" {
                try await capture.append(block(0, shift: -100_000), sessionID: sessionID)
                try await capture.append(IQBuffer(samples: samples, sampleRate: 1_024_000,
                                                  centerFrequency: configuration.centerFrequency), sessionID: sessionID)
            }
            if mode != "unaligned" {
                try await capture.append(block(100, gap: mode == "complete"), sessionID: sessionID)
            }
            switch mode {
            case "cancel": task.cancel()
            case "stall", "unaligned": break
            default:
                try await capture.append(block(mode == "gap" ? 16_485 : 16_484,
                                               shift: mode == "retune" ? 1 : 0, gap: mode == "flag"), sessionID: sessionID)
            }
            do {
                let result = try await task.value
                try expectEqual(mode, "complete")
                let recording = try IQRecorder.load(from: result.url)
                try expectEqual(recording.metadata.frameCount, 24_001)
                try expectEqual(recording.metadata.discontinuities, 0)
                try expectEqual(recording.metadata.sampleRate, configuration.sampleRate)
                try expectEqual(recording.metadata.centerFrequency, configuration.centerFrequency)
                try expectEqual(recording.samples, Array((samples + samples).prefix(48_002)))
            } catch is CancellationError {
                try expectEqual(mode, "cancel")
            } catch IQRecorderError.configurationMismatch {
                try expectEqual(mode, "retune")
            } catch SDRError.io(let message) {
                switch mode {
                case "unaligned": try expect(message.contains("timed out") && message.contains("frequency and sample rate"))
                case "stall": try expect(message.contains("timed out"))
                case "flag", "gap": try expect(message.contains("gap"))
                default: throw TestFailure("Unexpected failure for \(mode): \(message)")
                }
            }
            if mode != "complete" {
                try expectEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
            }
        }
    }
    let frequency = TestCase(name: "receiver frequency fields recover from syntax and range errors on unchanged and changed edits") {
        var center = ReceiverFrequencyEntry(100_000_000)
        let rangeHz = 24_000_000.0...1_766_000_000
        center.text = "oops"
        try expectEqual(center.submit(rangeHz: rangeHz), nil)
        try expect(center.issue != nil)
        center.text = "100.0"
        try expectEqual(center.submit(rangeHz: rangeHz), 100_000_000)
        try expectEqual(center.text, "100.000000")
        try expectEqual(center.issue, nil)
        center.text = "2.4 GHz"
        try expectEqual(center.submit(rangeHz: rangeHz), nil)
        try expect(center.issue?.contains("1766.000000 MHz") == true)
        center.text = "103.5 MHz"
        try expectEqual(center.submit(rangeHz: rangeHz), 103_500_000)
        try expectEqual(center.issue, nil)
        var channel = ReceiverFrequencyEntry(103_600_000)
        let spanHz = 102_476_000.0...104_524_000
        channel.text = "908"
        try expectEqual(channel.submit(rangeHz: spanHz), nil)
        try expect(channel.issue?.contains("102.476000 to 104.524000 MHz") == true)
        channel.text = "103.8"
        try expectEqual(channel.submit(rangeHz: spanHz), 103_800_000)
        try expectEqual(channel.issue, nil)
        try expectEqual(channel.text, "103.800000")
    }
    let levels = TestCase(name: "receiver gain and clip levels validate tenths and exact device limits") {
        for (range, text, expected) in [(0.0...49.6, "32.8", 32.8), (-3...73, "−3", -3),
                                        (-110...0, " -64.5 ", -64.5)] {
            try expectEqual(ReceiverLevelControl.parse(text, range: range), expected)
            for edge in [range.lowerBound, range.upperBound] {
                try expectEqual(ReceiverLevelControl.parse(String(edge), range: range), edge)
            }
            for invalid in ["", "nan", "infinity", "0.01", "32.85", "1 dB", String(range.lowerBound - 0.1),
                            String(range.upperBound + 0.1)] {
                try expect(ReceiverLevelControl.parse(invalid, range: range) == nil)
            }
        }
    }
    let trim = TestCase(name: "receiver LO trim accepts signed fine corrections and preserves the dial") {
        func parse(_ text: String) -> Double? {
            ReceiverLevelControl.parse(text, range: -200...200, kind: .loTrim)
        }
        guard let ppm = parse(" −1.89 ") else { throw TestFailure("Rejected negative trim") }
        let config = ReceiverConfiguration(centerFrequency: 325_000_000, correctionPPM: ppm)
        try expectEqual(config.centerFrequency, 325_000_000)
        try expectEqual(config.hardwareFrequencyHz, 324_999_386)
        try expectEqual(parse("+0.0001"), 0.0001)
        try expectEqual(parse("−200"), -200)
        try expectEqual(parse("+200"), 200)
        for invalid in ["", "nan", "+inf", "−200.0001", "200.01", "0.00001", "2 ppm"] {
            try expect(parse(invalid) == nil)
        }
    }
    let sstv = TestCase(name: "SSTV mode starts on receive and rejects incompatible channels") {
        try await withControlWorkspace { workspace, session in
            session.configuration.sampleRate = 240_000
            session.setSelectedVFOMode(.wfm)
            await session.setSSTVMode(true)
            try expect(session.sstvSelected && !session.decodingVideo)
            try expectEqual(session.configuration.demodulationMode, .fm)
            workspace.addVFOSlice(to: session)
            try expectEqual(session.vfoSet?.slices.count, 1)
            try expect(session.errorMessage?.contains("SSTV") == true)
            workspace.start(session)
            try await waitForWorkspace("SSTV did not start") { session.decodingVideo && session.spectrum != nil }
            await session.setSSTVMode(false)
            try expect(!session.sstvSelected && !session.decodingVideo)
            workspace.addVFOSlice(to: session)
            try expectEqual(session.vfoSet?.slices.count, 2)
            await session.setSSTVMode(true)
            try expect(!session.sstvSelected && !session.decodingVideo)
            try expect(session.errorMessage?.contains("one VFO") == true)
        }
    }
    let weakFM = TestCase(name: "I/Q playback Weak FM flushes queued stereo and restores stereo when switched off") {
        let renderer = SilentRenderer(holdCompletions: true)
        let output = PlaybackAudioOutput(renderer: renderer)
        let input = WFMTestSignal().iq(duration: 0.3, sampleRate: 240_000)
        let normal = PlaybackAudioConfiguration(enabled: true, mode: .wfm, volume: 0.5)
        let weak = PlaybackAudioConfiguration(enabled: true, mode: .wfm, volume: 0.5, weakFM: true)
        // At half speed one block fills over half the PCM queue. The second must wait.
        let started = await output.process(input, rate: 0.5, configuration: normal)
        try expect(started, "Playback did not request initial audio priming")
        guard let first = renderer.latest else { throw TestFailure("No WFM playback") }
        try expectEqual(first.channelLayout, .stereo)
        try expect(first.frameCount > AudioOutputQueueLimits.maximumPendingPCMFrames / 2)
        try expect(stride(from: 0, to: first.samples.count, by: 2).contains {
            abs(first.samples[$0] - first.samples[$0 + 1]) > 0.05
        }, "Expected distinct left and right tones")
        let restarted = await output.process(input, rate: 0.5, configuration: normal)
        try expect(!restarted, "Unchanged audio requested repeat priming")
        try expectEqual(renderer.frames, first.frameCount, "The second block was not queued")

        let switched = await output.process(input, rate: 0.5, configuration: weak)
        try expect(switched, "Weak FM did not request fresh audio priming")
        guard let mono = renderer.latest,
              let expected = Demodulator().process(input, mode: .wfm, squelchDBFS: -.infinity,
                                                    configuration: .init(weakFM: true))
        else { throw TestFailure("No Weak FM output") }
        try expectEqual(renderer.frames, first.frameCount * 2)
        try expectEqual(mono.channelLayout, .stereo)
        try expect(mono.samples == PlaybackAudioResampler(rate: 0.5).process(expected), "Stale PCM after enabling Weak FM")
        try expect(mono.rmsDBFS > -60 && stride(from: 0, to: mono.samples.count, by: 2).allSatisfy {
            mono.samples[$0] == mono.samples[$0 + 1]
        }, "Expected audible dual mono")
        await output.process(input, rate: 0.5, configuration: normal)
        try expectEqual(renderer.frames, first.frameCount * 3)
        try expect(renderer.latest?.samples == first.samples, "Disabling Weak FM did not restore stereo")

        await output.process(input, rate: 0.5, configuration: .init(enabled: true, mode: .fm, volume: 0.5, weakFM: true))
        let fmRestarted = await output.process(input, rate: 0.5, configuration: .init(enabled: true, mode: .fm, volume: 0.5))
        try expect(!fmRestarted, "An inactive Weak FM preference reset FM playback")
    }
    let noiseReduction = TestCase(name: "I/Q playback WFM noise reduction switches independently and flushes queued audio") {
        let renderer = SilentRenderer(holdCompletions: true)
        let output = PlaybackAudioOutput(renderer: renderer)
        let input = WFMTestSignal().iq(duration: 0.3, sampleRate: 240_000)
        for weak in [false, true] {
            // Switching noise reduction should keep the same RF filters and stereo lock as live reception.
            let reference = Demodulator()
            func expected(reduced: Bool) throws -> [Float] {
                let dsp = AudioDSPConfiguration(noiseReduction: reduced ? .init() : nil, weakFM: weak)
                guard let audio = reference.process(input, mode: .wfm, squelchDBFS: -.infinity, configuration: dsp)
                else { throw TestFailure("Missing reference WFM audio") }
                return PlaybackAudioResampler(rate: 0.5).process(audio)
            }
            let bypass = PlaybackAudioConfiguration(enabled: true, mode: .wfm, volume: 0.5, weakFM: weak)
            let reduced = PlaybackAudioConfiguration(enabled: true, mode: .wfm, volume: 0.5,
                                                     weakFM: weak, noiseReduction: true)
            await output.process(input, rate: 0.5, configuration: bypass)
            let original = try expected(reduced: false)
            try expect(renderer.latest?.samples == original)
            await output.process(input, rate: 0.5, configuration: bypass)
            let restarted = await output.process(input, rate: 0.5, configuration: reduced)
            try expect(restarted)
            let filtered = try expected(reduced: true)
            try expect(renderer.latest?.samples == filtered && filtered != original,
                       "Playback noise reduction disagrees with live WFM, Weak FM = \(weak)")
            await output.process(input, rate: 0.5, configuration: bypass)
            let restored = try expected(reduced: false)
            try expect(renderer.latest?.samples == restored, "Noise reduction history survived bypass")
        }
        let fm = PlaybackAudioConfiguration(enabled: true, mode: .fm, volume: 0.5, noiseReduction: true)
        await output.process(input, rate: 1, configuration: fm)
        let reset = await output.process(input, rate: 1, configuration: .init(enabled: true, mode: .fm, volume: 0.5))
        try expect(!reset, "A hidden noise reduction preference changed FM playback")
    }
    let gaps = TestCase(name: "I/Q playback resets audio history on seek and plays the first block after a gap") {
        let input = WFMTestSignal().iq(duration: 0.12, sampleRate: 240_000)
        let gap = IQBuffer(samples: input.samples, sampleRate: input.sampleRate,
                           centerFrequency: input.centerFrequency, discontinuity: true)
        for mode in [DemodulationMode.wfm, .fm] {
            let renderer = SilentRenderer(holdCompletions: true)
            let output = PlaybackAudioOutput(renderer: renderer)
            let settings = PlaybackAudioConfiguration(enabled: true, mode: mode, volume: 0.5,
                                                      weakFM: true, noiseReduction: true)
            await output.process(input, rate: 1, configuration: settings)
            guard let fresh = renderer.latest else { throw TestFailure("Missing \(mode) audio") }
            output.resetForSeek()
            await output.process(input, rate: 1, configuration: settings)
            try expectEqual(renderer.frames, 2 * fresh.frameCount)
            try expect(renderer.latest?.samples == fresh.samples, "Stale \(mode) audio after seek")
            await output.process(gap, rate: 1, configuration: settings)
            try expectEqual(renderer.frames, 3 * fresh.frameCount)
            try expect(renderer.latest?.samples == fresh.samples, "Stale \(mode) audio after gap")
        }
    }
    let tuning = TestCase(name: "I/Q playback tuning recovers offset WFM stereo and RDS and clears stale station data") {
        let renderer = SilentRenderer()
        let output = PlaybackAudioOutput(renderer: renderer)
        let input = playbackRDSSignal(offsetHz: 64_000)
        let frequency = input.centerFrequency + 64_000
        let tuned = PlaybackAudioConfiguration(enabled: true, mode: .wfm, volume: 0.5, tunedFrequencyHz: frequency)
        for start in stride(from: 0, to: input.count, by: 16_381) {
            let end = min(input.count, start + 16_381)
            let block = IQBuffer(samples: Array(input.samples[(2 * start)..<(2 * end)]),
                                 sampleRate: input.sampleRate, centerFrequency: input.centerFrequency,
                                 firstSampleIndex: UInt64(start))
            await output.process(block, rate: 1, configuration: tuned)
        }
        guard let station = output.snapshot.station else { throw TestFailure("Missing WFM playback station") }
        try expectEqual(station.frequencyHz, frequency)
        try expect(station.stereo.isLocked)
        try expectEqual(station.rds.programmeIdentification, 0x4A31)
        try expectEqual(station.rds.programmeService, "RDSTAP")
        try expectEqual(station.rds.radiotext, "Native 57 kHz RDS")
        let short = IQBuffer(samples: Array(input.samples.prefix(8_192)), sampleRate: input.sampleRate,
                             centerFrequency: input.centerFrequency, firstSampleIndex: UInt64(input.count))
        let moved = await output.process(short, rate: 1, configuration: .init(enabled: true, mode: .wfm, volume: 0.5))
        try expect(moved, "Retuning did not discard queued audio")
        try expectEqual(output.snapshot.station?.frequencyHz, input.centerFrequency)
        try expectEqual(output.snapshot.station?.rds, RDSState())
        try expect(output.snapshot.station?.stereo.isLocked == false)
        output.resetForSeek()
        try expect(output.snapshot.station == nil)
        let frames = renderer.frames
        let outside = PlaybackAudioConfiguration(enabled: true, mode: .fm, volume: 0.5,
                                                  tunedFrequencyHz: input.centerFrequency - input.sampleRate)
        await output.process(short, rate: 1, configuration: outside)
        try expectEqual(renderer.frames, frames, "Out-of-span playback aliased onto the recording")
    }
    let defaults = [storage, interrupted, frequency, levels, trim, sstv, weakFM, noiseReduction, gaps, tuning]
    guard ProcessInfo.processInfo.environment["CHROMASDR_UI_SMOKE"] == "1" else { return defaults }
    return defaults + [
        TestCase(name: "recording UI playback tuning and WFM playback Weak FM, noise reduction and Music controls") {
            let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let recorder = IQRecorder(directoryURL: directory)
            let file = try await recorder.start()
            let input = WFMTestSignal().iq(duration: 0.2, sampleRate: 240_000)
            for _ in 0..<15 { try await recorder.append(input) }
            _ = try await recorder.stop()
            try await RecordingWindow.checkPlaybackWeakFM(file)
        },
        TestCase(name: "receiver UI switches WFM noise reduction between Music and standard") {
            try await withControlWorkspace { workspace, session in
                session.setSelectedVFOMode(.wfm)
                let receiver = RecordingWindow(ReceiverPane(session: session, workspace: workspace) { _ in },
                                               width: 940, height: 812, appearance: .aqua)
                defer { receiver.close() }
                try await receiver.click("weakFM", at: 0.1)
                try await receiver.click("showProcessing")
                try await receiver.checkVisible(["noiseReduction", "music"])
                try await receiver.click("noiseReduction", at: 0.06)
                try await waitForWorkspace("Standard noise reduction did not start") {
                    session.audioDSPConfiguration.noiseReduction?.profile == .standard
                }
                try await receiver.click("music", at: 0.12)
                try await waitForWorkspace("Music profile did not start") {
                    session.audioDSPConfiguration.noiseReduction?.profile == .music
                }
                try await receiver.click("music", at: 0.12)
                try await waitForWorkspace("Music profile did not switch off") {
                    session.audioDSPConfiguration.noiseReduction?.profile == .standard
                }
            }
        },
        TestCase(name: "receiver UI selects SSTV before start and returns to FM on a live receiver") {
            try await withControlWorkspace { workspace, session in
                session.configuration.sampleRate = 240_000
                session.setSelectedVFOMode(.wfm)
                let receiver = RecordingWindow(ReceiverPane(session: session, workspace: workspace) { _ in },
                                               width: 940, height: 718, appearance: .aqua)
                defer { receiver.close() }
                try await receiver.checkVisible(["receiverMode", "weakFM", "showDecoders"])
                try await receiver.click("showDecoders")
                try await receiver.checkVisible(["chooseSSTV"])
                try await receiver.click("chooseSSTV")
                try await receiver.waitFor("exitSSTV")
                try expect(session.sstvSelected && !session.decodingVideo)
                try await receiver.click("startReceiver")
                try await receiver.checkVisible(["sstvProgress", "exitSSTV"])
                try expect(session.decodingVideo)
                try await receiver.click("exitSSTV")
                try await waitForWorkspace("SSTV did not stop") { !session.sstvSelected && !session.decodingVideo }
                try expectEqual(session.configuration.demodulationMode, .fm)
                try await receiver.checkVisible(["stopReceiver", "receiverMode"])
            }
        },
        TestCase(name: "receiver UI applies numeric gain, LO trim and trigger levels on commit and rejects invalid edits") {
            try await exerciseLevelEntry()
        },
        TestCase(name: "receiver UI keeps essential controls accessible in narrow and tall panes") {
            try await exerciseEmptyReceiver()
            try await withControlWorkspace { workspace, session in
                try await exercisePaneLayout(workspace, session: session)
            }
        },
        TestCase(name: "receiver UI channel scanner stays controllable with the popover closed") {
            try await withControlWorkspace { workspace, session in
                let receiver = RecordingWindow(ReceiverPane(session: session, workspace: workspace) { _ in },
                                               width: 340, height: 640, appearance: .aqua)
                defer { receiver.close() }
                try await receiver.checkVisible(["scanChannels"])
                session.channelScanner.dwellSeconds = 30
                session.channelScanner.start(session, in: workspace, group: ChannelScan.presets[3])
                try await waitForWorkspace("No first channel") { session.spectrum?.centerFrequency == 162_400_000 }
                try await receiver.click("channelScanNext")
                try await waitForWorkspace("Next did not advance the receiver") { session.spectrum?.centerFrequency == 162_425_000 }
                try await receiver.click("channelScanStop")
                try await waitForWorkspace("Stop did not leave the receiver tuned") {
                    !session.channelScanner.running && session.spectrum?.centerFrequency == 162_425_000
                }
            }
        },
        TestCase(name: "receiver UI opens the Activity Atlas and returns to analysis") {
            try await withControlWorkspace { workspace, session in
                let pane = ReceiverPane(session: session, workspace: workspace) { _ in }
                let receiver = RecordingWindow(pane.environment(\.accessibilityEnabled, true),
                                               width: 930, height: 812, appearance: .aqua)
                defer { receiver.close() }
                try await receiver.click("showAnalysis")
                try await receiver.checkActivityAtlas()
                try await receiver.checkVisible(["activityAtlas", "saveHistory"])
            }
        },
        TestCase(name: "receiver UI steps while tuning and opens live analysis and processing from the dial") {
            try await withControlWorkspace { workspace, session in
                session.configuration.sampleRate = 240_000
                let receiver = RecordingWindow(ReceiverPane(session: session, workspace: workspace) { _ in },
                                               width: 930, height: 812, appearance: .aqua)
                defer { receiver.close() }
                try await receiver.click("toggleInspector")
                try await receiver.click("startReceiver")
                try await waitForWorkspace("No spectrum after starting receiver") { session.spectrum != nil }
                let initial = session.configuration.centerFrequency
                try receiver.checkArrowKeys(session)
                for id in ["coarseStepUp", "stepDown", "coarseStepUp", "stepUp"] {
                    try await receiver.click(id)
                }
                try await waitForWorkspace("Lost a step during live retuning") {
                    session.spectrum?.centerFrequency == initial + 250_000
                }
                let dial = receiver.dialFrame
                try await receiver.click("showAnalysis")
                try await receiver.checkVisible(["activityAtlas", "saveHistory", "saveReference", "signalMetrics"])
                try expectEqual(receiver.dialFrame, dial)
                try await receiver.click("saveReference")
                try await receiver.click("clearReference")
                try await receiver.click("showProcessing")
                try await receiver.checkVisible(["highPass", "noiseReduction", "swapIQ"])
                try expectEqual(receiver.dialFrame, dial)
                try await receiver.click("highPass", at: 0.08)
                try await receiver.checkVisible(["highPassCutoff"])
                try receiver.checkCutoffSlider(session)
                try await receiver.click("showProcessing")
                try await receiver.click("showProcessing")
                try await receiver.checkVisible(["highPassCutoff"])
                try await receiver.click("highPass", at: 0.08)
                try await receiver.click("showProcessing")
                try await receiver.checkVisible(["toggleInspector", "stopReceiver"])
            }
        },
        TestCase(name: "receiver UI scan result tunes silently until Listen starts monitoring") {
            try await withControlWorkspace { workspace, session in
                session.recallBookmark(Bookmark(name: "Quiet", frequency: 100_000_000, mode: .fm,
                                                sampleRate: 240_000, squelchDBFS: 0))
                let receiver = RecordingWindow(ReceiverPane(session: session, workspace: workspace) { _ in },
                                               width: 704, height: 790, appearance: .aqua)
                defer { receiver.close() }
                try await receiver.click("scan")
                try await receiver.waitFor("stopScan")
                try await receiver.waitFor("scan")
                let hz = try await receiver.firstScanFrequency()
                try await receiver.click("scanTune-\(hz)")
                try await waitForWorkspace("Scan result did not tune") { session.currentChannelBookmark().frequency == hz }
                try expect(!session.audioEnabled && session.spectrum == nil)
                session.tune(to: hz + 10_000)
                session.setSelectedVFOMode(.raw)
                try await receiver.click("scanListen-\(hz)")
                try expectEqual(session.configuration.centerFrequency, hz + 10_000)
                try expect(!session.audioEnabled)
                session.setSelectedVFOMode(.fm)
                try await receiver.click("scanListen-\(hz)")
                try await waitForWorkspace("Listen did not start the selected channel") {
                    session.spectrum?.centerFrequency == hz && session.audioEnabled
                }
                try expectEqual(session.currentChannelBookmark().frequency, hz)
            }
        },
        TestCase(name: "receiver UI routes first frequency shortcut to the pane selected without a mouse click") {
            try await withControlWorkspace { workspace, session in
                workspace.addSession()
                guard let other = workspace.activeSession, other !== session,
                      let source = workspace.devices.first(where: { $0.transport == .simulator }) else {
                    throw TestFailure("Missing simulator panes")
                }
                let receiver = RecordingWindow(ReceiverPane(session: session, workspace: workspace) { _ in },
                                               width: 704, height: 512, appearance: .aqua)
                defer { receiver.close() }
                try await receiver.waitFor("startReceiver")
                try receiver.sendArrow(.upArrow)
                try expectEqual(session.configuration.centerFrequency, 100_000_000)
                // Accessibility menu actions can select a source without sending a tap to the pane.
                try expect(workspace.selectDevice(source.id, for: session))
                try expect(workspace.activeSession === session, "Source selection left the other receiver active")
                try receiver.checkArrowKeys(session)
                NotificationCenter.default.post(name: .focusActiveFrequency, object: other)
                try await receiver.checkFrequencyEntry(session, menuFirst: true)
                try expectEqual(other.configuration.centerFrequency, 100_000_000)
                receiver.close()
                session.tuningStepHz = 100_000
                let state = ConsoleViewState()
                state.showTransmitter(session, in: workspace)
                await state.showReceiver(session)
                let restored = RecordingWindow(ReceiverPane(session: session, workspace: workspace) { _ in },
                                               width: 472, height: 628, appearance: .aqua)
                defer { restored.close() }
                try await restored.waitFor("stepPicker")
                try restored.sendArrow(.rightArrow)
                try expectEqual(session.configuration.centerFrequency, 100_100_000)
                try await restored.click("coarseStepDown")
                try expectEqual(session.configuration.centerFrequency, 99_100_000)
                try expectEqual(other.tuningStepHz, nil)
            }
        },
        TestCase(name: "recording UI exposes empty, filtered and unreadable libraries without an empty accessibility table") {
            try await withControlWorkspace { _, session in
                let directory = try recordingDirectory(session)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try await checkLibrary(directory, notice: "No Recordings Yet")
                let file = directory.appending(path: "test.wav")
                try Data("invalid WAV".utf8).write(to: file)
                try await checkLibrary(directory, notice: "No Matches", query: "nothing-matches-this")
                try await checkLibrary(file, notice: "Cannot Read Recordings")
            }
        },
        TestCase(name: "recording UI captures simulator I/Q and WAV and replays both offscreen") {
            try await withControlWorkspace { workspace, session in
                try await exerciseRecordingUI(workspace, session: session)
            }
        }
    ]
}

@MainActor
private func recordingDirectory(_ session: ReceiverSession) throws -> URL {
    let directory = session.captureDirectoryURL
    let root = directory.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL
    try expectEqual(root, FileManager.default.temporaryDirectory.standardizedFileURL)
    return directory
}

@MainActor
private final class RecordingWindow {
    @MainActor private final class Controls {
        var frames = [String: CGRect]()
    }

    private let controls = Controls()
    private let window: NSWindow

    init(_ content: some View, width: CGFloat, height: CGFloat, appearance: NSAppearance.Name) {
        _ = NSApplication.shared
        let controls = self.controls
        let host = NSHostingView(rootView: content.overlayPreferenceValue(RecordingControlBounds.self) { anchors in
            GeometryReader { geometry in
                let frames = anchors.mapValues { geometry[$0] }
                Color.clear.onChange(of: frames, initial: true) { _, new in controls.frames = new }
            }
            .allowsHitTesting(false)
        })
        let bounds = NSRect(x: -10_000, y: -10_000, width: width, height: height)
        window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.appearance = NSAppearance(named: appearance)
        host.sizingOptions = []
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
    }

    func close() {
        guard window.contentView != nil else { return }
        window.orderOut(nil)
        window.contentView = nil
        window.close()
    }

    func checkActivityAtlas() async throws {
        try await click("activityAtlas")
        try await waitForWorkspace("Activity Atlas sheet did not open") {
            self.window.attachedSheet?.isVisible == true
        }
        window.attachedSheet?.cancelOperation(nil)
        try await waitForWorkspace("Activity Atlas sheet did not dismiss") { self.window.attachedSheet == nil }
    }

    func checkNotice(_ title: String, query: String?) async throws {
        guard let host = window.contentView else { throw TestFailure("Missing library host") }
        if let query {
            try await waitForWorkspace("Missing populated library table") {
                host.layoutSubtreeIfNeeded()
                return host.accessibilityChildren()?.contains { $0 is NSScrollView } == true
            }
            func searchField(in view: NSView) -> NSTextField? {
                if let field = view as? NSTextField, field.isEditable { return field }
                for child in view.subviews {
                    if let field = searchField(in: child) { return field }
                }
                return nil
            }
            guard let field = searchField(in: host), window.makeFirstResponder(field),
                  let editor = field.currentEditor() as? NSTextView else { throw TestFailure("Missing library search field") }
            editor.insertText(query, replacementRange: editor.selectedRange())
        }
        try await waitForWorkspace("Missing accessible library notice: \(title)") {
            host.layoutSubtreeIfNeeded()
            let children = host.accessibilityChildren() ?? []
            guard !children.contains(where: { $0 is NSScrollView }) else { return false }
            // SwiftUI text exposes AppKit accessibility selectors without NSAccessibilityProtocol conformance.
            return children.contains { child in
                guard let node = child as? NSObject else { return false }
                return ["accessibilityLabel", "accessibilityValue"].contains { key in
                    node.responds(to: NSSelectorFromString(key)) && node.value(forKey: key) as? String == title
                }
            }
        }
    }

    func waitFor(_ id: String) async throws {
        var previous: CGRect?
        try await waitForWorkspace("Missing recording control \(id)") {
            self.window.contentView?.layoutSubtreeIfNeeded()
            let frame = self.controls.frames[id]
            defer { previous = frame }
            return frame?.isEmpty == false && previous == frame
        }
    }

    func firstScanFrequency() async throws -> Double {
        let prefix = "scanListen-"
        try await waitForWorkspace("No scan results") { self.controls.frames.keys.contains { $0.hasPrefix(prefix) } }
        let first = controls.frames.filter { $0.key.hasPrefix(prefix) }.min { $0.value.minY < $1.value.minY }
        guard let key = first?.key, let hz = Double(key.dropFirst(prefix.count)) else {
            throw TestFailure("Missing Listen frequency")
        }
        return hz
    }

    func checkVisible(_ ids: [String]) async throws {
        guard let host = window.contentView else { throw TestFailure("Missing receiver host") }
        for id in ids {
            try await waitFor(id)
            guard let frame = controls.frames[id], host.bounds.contains(frame) else {
                throw TestFailure("\(id) is outside the \(host.bounds.size) pane: \(String(describing: controls.frames[id]))")
            }
        }
    }

    func checkWFMControls(compact: Bool) async throws {
        let minimums = [("receiverMode", 100.0), ("weakFM", 60.0), ("showDecoders", compact ? 14.0 : 70.0),
                        ("monitorAudio", 44.0), ("showAnalysis", 64.0), ("showProcessing", 64.0)]
        try await checkVisible(minimums.map { $0.0 })
        var previous = [CGRect]()
        for (name, width) in minimums {
            guard let frame = controls.frames[name], frame.width >= width,
                  !previous.contains(where: { $0.intersects(frame) }) else {
                throw TestFailure("Truncated or overlapping WFM control \(name): \(String(describing: controls.frames[name]))")
            }
            previous.append(frame)
        }
    }

    static func checkPlaybackWeakFM(_ file: URL) async throws {
        let renderer = SilentRenderer()
        let output = PlaybackAudioOutput(renderer: renderer)
        let player = RecordingWindow(RecordingPlayer(url: file, audioOutput: output),
                                     width: 880, height: 600, appearance: .darkAqua)
        defer { player.close() }
        try await player.waitFor("playbackPeak")
        try await player.click("pause")
        try await player.waitFor("play")
        try await player.click("audio")
        try await player.checkVisible(["audioEnabled", "audioMode"])
        try expect(player.controls.frames["weakFM"] == nil, "Unexpected Weak FM control in FM")
        try expect(player.controls.frames["noiseReduction"] == nil, "Unexpected noise reduction control in FM")
        guard let host = player.window.contentView else { throw TestFailure("Missing playback window") }
        func control<T: NSControl>(_ id: String, in view: NSView) -> T? {
            if let match = view as? T, let frame = player.controls.frames[id],
               frame.contains(match.convert(NSPoint(x: match.bounds.midX, y: match.bounds.midY), to: host)) { return match }
            return view.subviews.lazy.compactMap { control(id, in: $0) as T? }.first
        }
        try await player.checkVisible(["playbackFrequency", "playbackTune", "playbackCenter"])
        guard let field: NSTextField = control("playbackFrequency", in: host), field.isEditable else {
            throw TestFailure("Missing playback frequency input")
        }
        func submit(_ text: String) throws {
            guard player.window.makeFirstResponder(field), let editor = field.currentEditor() as? NSTextView else {
                throw TestFailure("Cannot edit playback frequency")
            }
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: editor.selectedRange())
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        }
        func checkMarker(_ fraction: CGFloat, line: UInt = #line) async throws {
            try await player.waitFor("playbackMarker")
            guard let marker = player.controls.frames["playbackMarker"],
                  let spectrum = player.controls.frames["playbackSpectrum"] else {
                throw TestFailure("Missing playback spectrum or marker at \(line)")
            }
            try expect(abs(marker.midX - spectrum.minX - fraction * spectrum.width) < 1,
                       "Playback marker \(marker) missed \(fraction) of \(spectrum) at \(line)")
        }
        try submit("101.1")
        try await player.waitFor("playbackFrequencyError")
        try await checkMarker(0.5)
        try submit("99950 kHz")
        try await waitForWorkspace("Return did not tune to 99.95 MHz") {
            field.stringValue == "99.950000" && player.controls.frames["playbackFrequencyError"] == nil
        }
        try await player.click("playbackSpectrum", at: 0.75)
        try await waitForWorkspace("Click did not tune within recorded span") {
            guard let mhz = Double(field.stringValue) else { return false }
            return abs(mhz - 100.06) < 0.001
        }
        try await checkMarker(0.75)
        try await player.click("playbackCenter")
        try await waitForWorkspace("Center did not restore 100 MHz") { field.stringValue == "100.000000" }
        guard player.window.makeFirstResponder(field), let editor = field.currentEditor() else {
            throw TestFailure("Playback frequency has no field editor")
        }
        try player.sendArrow(.upArrow, to: editor)
        try await waitForWorkspace("Up did not step playback by 1 kHz") { field.stringValue == "100.001000" }
        try player.sendArrow(.leftArrow, to: editor)
        try expectEqual(field.stringValue, "100.001000")
        try player.sendArrow(.downArrow, to: editor)
        try await waitForWorkspace("Down did not restore 100 MHz") { field.stringValue == "100.000000" }
        guard let picker: NSPopUpButton = control("audioMode", in: host), picker.isEnabled else {
            throw TestFailure("Missing playback demodulation picker")
        }
        guard let menu = picker.menu, let item = menu.item(withTitle: "WFM") else {
            throw TestFailure("Missing WFM in \(picker.itemTitles)")
        }
        menu.performActionForItem(at: menu.index(of: item))
        let row = ["audioMode", "weakFM", "noiseReduction", "music", "audioVolume", "audioStatus", "audioRMS"]
        try await player.checkVisible(row)
        try await player.checkVisible(["playbackStation", "playbackRadiotext"])
        var lastX: CGFloat = 0
        for (key, width) in zip(row, [72.0, 72, 110, 52, 76, 52, 104]) {
            guard let frame = player.controls.frames[key], frame.minX >= lastX,
                  frame.width >= width, frame.height <= 26 else {
                throw TestFailure("Truncated or overlapping \(key) in WFM row: \(String(describing: player.controls.frames[key]))")
            }
            lastX = frame.maxX
        }
        guard let checkbox: NSButton = control("weakFM", in: host), checkbox.isEnabled,
              let reduction: NSButton = control("noiseReduction", in: host), reduction.isEnabled,
              let music: NSButton = control("music", in: host), !music.isEnabled else {
            throw TestFailure("Missing WFM checkboxes")
        }
        try expectEqual(checkbox.state, .off)
        try expectEqual(reduction.state, .off)
        try await player.click("play")
        try await waitForWorkspace("No stereo playback") {
            guard let audio = renderer.latest, audio.channelLayout == .stereo else { return false }
            return stride(from: 0, to: audio.samples.count, by: 2).contains {
                abs(audio.samples[$0] - audio.samples[$0 + 1]) > 0.05
            }
        }
        // The native button draws the focus ring. SwiftUI handles clicks on the checkbox.
        let starts = renderer.starts
        try await player.click("noiseReduction", at: 0.06)
        try await waitForWorkspace("Noise reduction did not refresh WFM audio") { renderer.starts > starts }
        try await player.click("weakFM", at: 0.1)
        try await waitForWorkspace("Weak FM did not switch to dual mono") {
            guard let audio = renderer.latest, audio.channelLayout == .stereo, audio.rmsDBFS > -60 else { return false }
            return stride(from: 0, to: audio.samples.count, by: 2).allSatisfy {
                audio.samples[$0] == audio.samples[$0 + 1]
            }
        }
        let weakStarts = renderer.starts
        try expect(music.isEnabled, "Music did not activate with Weak FM and noise reduction")
        try await player.click("music", at: 0.12)
        try await waitForWorkspace("Music did not refresh WFM audio") { renderer.starts > weakStarts }
        for (text, hz, fraction) in [("100.03", 100_030_000.0, 0.625), ("99.97", 99_970_000.0, 0.375)] {
            try submit(text)
            try await waitForWorkspace("Retuning while playing did not reach \(hz) Hz") {
                output.snapshot.station?.frequencyHz == hz
            }
            try await checkMarker(fraction)
        }
        try await player.click("rewind")
        try await player.waitFor("play")
        try await checkMarker(0.375)
        try expect(output.snapshot.station == nil && player.controls.frames["playbackPeak"] == nil)
        try await player.click("seek", at: 0.82)
        try await player.waitFor("play")
        try await checkMarker(0.375)
        try await player.click("play")
        try await player.waitFor("playbackPeak")
        try await waitForWorkspace("Playback did not reach EOF after seeking") { player.controls.frames["play"] != nil }
        try await checkMarker(0.375)
        try expectEqual(output.snapshot.station?.frequencyHz, 99_970_000)
        try await player.click("playbackCenter")
        try await checkMarker(0.5)
        try expect(output.snapshot.station == nil, "Retuning at EOF retained the old station")
        try await player.click("audioEnabled")
        try await player.waitFor("audio")
        try expect(!checkbox.isEnabled && !reduction.isEnabled && !music.isEnabled, "WFM processing remained enabled while muted")
    }

    func checkStepControls() throws {
        guard let dial = controls.frames["dial"] else { throw TestFailure("Missing dial") }
        var previous: CGRect?
        for id in ["coarseStepUp", "stepUp", "stepDown", "coarseStepDown"] {
            guard let frame = controls.frames[id], frame.width >= 24, frame.height >= 18,
                  (0...76).contains(frame.minX - dial.maxX),
                  previous.map({ $0.maxY <= frame.minY && $0.midX == frame.midX }) ?? true else {
                throw TestFailure("Misplaced \(id) \(String(describing: controls.frames[id])) beside dial \(dial)")
            }
            previous = frame
        }
    }

    var dialFrame: [String: CGRect] {
        controls.frames.filter { ["dial", "stepPicker", "stepUp", "showAnalysis", "showProcessing"].contains($0.key) }
    }

    func checkCutoffSlider(_ session: ReceiverSession) throws {
        guard let host = window.contentView, let frame = controls.frames["highPassCutoff"] else {
            throw TestFailure("Missing cutoff slider")
        }
        func slider(in view: NSView) -> NSSlider? {
            if let slider = view as? NSSlider, slider.convert(slider.bounds, to: host).intersects(frame) {
                return slider
            }
            return view.subviews.lazy.compactMap { slider(in: $0) }.first
        }
        guard let cutoff = slider(in: host) else { throw TestFailure("Missing native cutoff slider") }
        try expectEqual(cutoff.numberOfTickMarks, 0)
        if window.makeFirstResponder(cutoff), window.firstResponder === cutoff {
            let hz = session.configuration.centerFrequency
            try sendArrow(.rightArrow)
            try expectEqual(session.configuration.centerFrequency, hz, "Slider arrow changed the receiver")
            window.makeFirstResponder(nil)
        }
    }

    func sendArrow(_ arrow: NSEvent.SpecialKey, modifiers: NSEvent.ModifierFlags = [], to editor: NSText? = nil) throws {
        let code: UInt16
        switch arrow {
        case .leftArrow: code = 123
        case .rightArrow: code = 124
        case .downArrow: code = 125
        case .upArrow: code = 126
        default: throw TestFailure("Expected arrow key")
        }
        guard let character = UnicodeScalar(arrow.rawValue), let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers.union([.function, .numericPad]),
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: String(character), charactersIgnoringModifiers: String(character), isARepeat: false, keyCode: code
        ) else { throw TestFailure("Could not create arrow event") }
        if let editor { editor.keyDown(with: event) } else { NSApp.sendEvent(event) }
    }

    func checkArrowKeys(_ session: ReceiverSession) throws {
        let initial = session.configuration.centerFrequency
        try sendArrow(.upArrow)
        try expectEqual(session.configuration.centerFrequency, initial + 12_500, "Up")
        try sendArrow(.rightArrow, modifiers: .shift)
        try expectEqual(session.configuration.centerFrequency, initial + 137_500, "Shift-right")
        try sendArrow(.downArrow, modifiers: [.option, .shift])
        try expectEqual(session.configuration.centerFrequency, initial + 12_500, "Shift-Option-down")
        try sendArrow(.leftArrow)
        try expectEqual(session.configuration.centerFrequency, initial, "Left")
    }

    func checkFrequencyEntry(_ session: ReceiverSession, menuFirst: Bool = false) async throws {
        func findDial(_ view: NSView) -> NSTextField? {
            if view.identifier?.rawValue == "receiverCenter" { return view as? NSTextField }
            for child in view.subviews {
                if let field = findDial(child) { return field }
            }
            return nil
        }
        guard let host = window.contentView, let dial = findDial(host) else { throw TestFailure("Missing dial") }
        try expect(!dial.acceptsFirstResponder && dial.currentEditor() == nil, "Dial captured the initial Space shortcut")
        let initial = session.configuration.centerFrequency
        for (text, target) in [("101.1", 101_100_000.0), ("100.1", 100_100_000.0), ("100.0", initial)] {
            if menuFirst && text == "101.1" {
                NotificationCenter.default.post(name: .focusActiveFrequency, object: session)
            } else if let command = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "f", charactersIgnoringModifiers: "f",
                isARepeat: false, keyCode: 3
            ) {
                try expect(window.performKeyEquivalent(with: command), "Command-F was not handled")
            }
            guard let editor = dial.currentEditor() as? NSTextView else {
                throw TestFailure("Command-F did not focus the receiver dial")
            }
            try expectEqual(editor.selectedRange().length, editor.string.utf16.count)
            if text == "101.1" {
                try sendArrow(.leftArrow)
                try expectEqual(session.configuration.centerFrequency, initial, "Left retuned while editing the frequency")
                editor.selectAll(nil)
            }
            editor.insertText(text, replacementRange: editor.selectedRange())
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try await waitForWorkspace("Return did not tune \(text) MHz") { session.configuration.centerFrequency == target }
            try expectEqual(dial.currentEditor(), nil, "Return left the dial consuming Space")
        }
        for command in [#selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)), nil] {
            NotificationCenter.default.post(name: .focusActiveFrequency, object: session)
            guard let editor = dial.currentEditor() as? NSTextView else { throw TestFailure("Dial did not regain focus") }
            editor.insertText("100.125", replacementRange: editor.selectedRange())
            if let command {
                editor.doCommand(by: command)
            } else {
                try await click("applyFrequency")
            }
            let applied = command == nil
            try await waitForWorkspace("Stale frequency after \(applied ? "Apply" : "Tab")") {
                dial.currentEditor() == nil && dial.stringValue == (applied ? "100.125000" : "100.000000")
            }
            try expectEqual(session.configuration.centerFrequency, applied ? 100_125_000 : initial)
        }
        session.tune(to: initial)
    }

    func editLevel(_ text: String, beforeCommit: () throws -> Void) throws {
        func input(in view: NSView) -> NSTextField? {
            if let input = view as? NSTextField, input.isEditable { return input }
            return view.subviews.lazy.compactMap { input(in: $0) }.first
        }
        guard let host = window.contentView, let field = input(in: host), window.makeFirstResponder(field),
              let editor = field.currentEditor() as? NSTextView else { throw TestFailure("Missing numeric level field") }
        try expect(host.bounds.contains(field.convert(field.bounds, to: host)), "Level field outside narrow controls")
        editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try beforeCommit()
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    }

    func click(_ id: String, at fraction: CGFloat = 0.5) async throws {
        try await waitFor(id)
        guard let host = window.contentView, let frame = controls.frames[id] else {
            throw TestFailure("Recording control disappeared: \(id)")
        }
        let point = NSPoint(x: frame.minX + fraction * frame.width, y: frame.midY)
        try expect(host.bounds.contains(point), "Control \(id) is outside the window")
        let location = host.convert(point, to: nil)
        if id == "audio" || id == "audioEnabled" {
            func findSwitch(in view: NSView) -> NSSwitch? {
                if let control = view as? NSSwitch, control.convert(control.bounds, to: host).intersects(frame) {
                    return control
                }
                for child in view.subviews {
                    if let found = findSwitch(in: child) { return found }
                }
                return nil
            }
            guard let control = findSwitch(in: host), control.isEnabled else {
                throw TestFailure("Cannot find the playback audio switch")
            }
            control.performClick(nil)
            return
        }
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            ) else { throw TestFailure("Could not click \(id)") }
            window.sendEvent(event)
        }
    }
}

@MainActor
private func exerciseLevelEntry() async throws {
    final class Changes { var values = [Double]() }
    let cases: [(ClosedRange<Double>, Double, Double, ReceiverLevelControl.Kind)] = [
        (0...49.6, 0, 32.8, .level), (-110...0, -45, -62.5, .level), (-200...200, 0, -1.8925, .loTrim)
    ]
    for (range, initial, requested, kind) in cases {
        let changes = Changes()
        let level = ReceiverLevelControl("Level", value: Binding(
            get: { changes.values.last ?? initial },
            set: { changes.values.append($0) }
        ), range: range, kind: kind)
        let editor = RecordingWindow(level, width: 148, height: 96, appearance: .aqua)
        defer { editor.close() }
        try editor.editLevel(String(range.upperBound + 1)) { try expect(changes.values.isEmpty) }
        try expect(changes.values.isEmpty)
        try editor.editLevel(String(requested)) { try expect(changes.values.isEmpty) }
        try await waitForWorkspace("Exact level was not applied") { !changes.values.isEmpty }
        try expectEqual(changes.values, [requested])
    }
}

@MainActor
private func checkLibrary(_ directory: URL, notice: String, query: String? = nil) async throws {
    let browser = RecordingBrowser(directory: directory).environment(\.accessibilityEnabled, true)
    let window = RecordingWindow(browser, width: 720, height: 500, appearance: .aqua)
    defer { window.close() }
    try await window.checkNotice(notice, query: query)
}

@MainActor
private func exerciseEmptyReceiver() async throws {
    let workspace = ReceiverWorkspace(discoverDevices: false)
    let rtl = DeviceDescriptor(id: "local", name: "Local", transport: .rtlSDR,
                               frequencyRange: 24_000_000...1_766_000_000, sampleRates: [2_048_000])
    let pluto = DeviceDescriptor(id: "second", name: "Second", transport: .pluto,
                                 frequencyRange: 325_000_000...3_800_000_000, sampleRates: [2_097_152])
    guard let first = workspace.activeSession else { throw TestFailure("Missing first pane") }
    for index in 0...1 {
        if index == 1 { workspace.addSession() }
        guard let session = workspace.activeSession else { throw TestFailure("Missing receiver") }
        var openedRemote = false
        var openedLibrary = false
        let pane = ReceiverPane(session: session, workspace: workspace,
                                connectRemote: { openedRemote = true },
                                browseRecordings: { openedLibrary = true }) { _ in }
        let receiver = RecordingWindow(pane, width: 319, height: 480, appearance: .aqua)
        defer { receiver.close() }
        try expect(session.selectedDevice == nil)
        try await receiver.checkVisible(["refreshReceivers", "connectRemote", "browseRecordings"])
        try await receiver.click("connectRemote")
        try await receiver.click("browseRecordings")
        try expect(openedRemote && openedLibrary)
        workspace.applyDeviceDiscovery(index == 0 ? [rtl] : [rtl, pluto])
        try await receiver.checkVisible(["receiverMode", "startReceiver"])
        try expectEqual(session.selectedDevice, index == 0 ? rtl : pluto)
        try expectEqual(first.selectedDevice, rtl)
    }
    await workspace.shutdownAll()
}

@MainActor
private func exercisePaneLayout(_ workspace: ReceiverWorkspace, session: ReceiverSession) async throws {
    let controls = ["startReceiver", "dial", "stepPicker", "coarseStepUp", "stepUp", "stepDown", "coarseStepDown",
                    "showAnalysis", "showProcessing", "spectrumMarkers", "spectrumRange",
                    "captureIQ", "recordWAV", "armClip", "scanChannels", "scan", "toggleInspector"]
    let original = session.configuration.centerFrequency
    for size in [CGSize(width: 1_020, height: 1_840), CGSize(width: 704, height: 512),
                 CGSize(width: 664, height: 512), CGSize(width: 472, height: 628),
                 CGSize(width: 340, height: 520), CGSize(width: 319, height: 480)] {
        if size.width == 319 { workspace.addSession() }
        let pane = ReceiverPane(session: session, workspace: workspace) { _ in }
        let receiver = RecordingWindow(pane, width: size.width, height: size.height, appearance: .darkAqua)
        defer { receiver.close() }
        try await receiver.checkVisible(controls)
        try receiver.checkStepControls()
        session.setSelectedVFOMode(.wfm)
        try await receiver.checkWFMControls(compact: size.width < 664)
        session.setSelectedVFOMode(.fm)
        if size.width == 704 { try await receiver.checkFrequencyEntry(session) }
        try await receiver.click("stepUp")
        try await waitForWorkspace("Step up did not tune the radio") { session.configuration.centerFrequency == original + 12_500 }
        try await waitForWorkspace("Tuning did not activate the pane") { workspace.activeSession === session }
        try await receiver.click("stepDown")
        try await waitForWorkspace("Step down did not restore the dial") { session.configuration.centerFrequency == original }
        try await receiver.click("toggleInspector")
        try await receiver.click("coarseStepUp")
        try await waitForWorkspace("Ten steps up did not tune the radio") { session.configuration.centerFrequency == original + 125_000 }
        try await receiver.click("coarseStepDown")
        try await waitForWorkspace("Ten steps down did not restore the dial") { session.configuration.centerFrequency == original }
        try await receiver.checkVisible(controls)
        if size.width == 319 {
            let dial = receiver.dialFrame
            try await receiver.click("showAnalysis")
            try await receiver.checkVisible(["activityAtlas", "saveHistory", "saveReference", "showProcessing"])
            try expectEqual(receiver.dialFrame, dial)
            try await receiver.click("showProcessing")
            try await receiver.checkVisible(["highPass", "noiseReduction", "swapIQ", "showAnalysis"])
            try expectEqual(receiver.dialFrame, dial)
            try await receiver.click("showProcessing")
            try await receiver.checkVisible(controls)
        }
    }
}

@MainActor
private func exerciseRecordingUI(_ workspace: ReceiverWorkspace, session: ReceiverSession) async throws {
    let directory = try recordingDirectory(session)
    session.configuration.sampleRate = 240_000
    // Provide enough consecutive samples for the pre-roll before the debug DSP queue fills.
    session.configuration.fftSize = 16_384
    var opened: URL?
    let pane = ReceiverPane(session: session, workspace: workspace) { opened = $0 }
    let receiver = RecordingWindow(pane, width: 740, height: 540, appearance: .aqua)
    defer { receiver.close() }
    try await receiver.click("startReceiver")
    try await waitForWorkspace("Simulator never produced a spectrum") { session.spectrum != nil }
    try await receiver.click("armClip")
    try await waitForWorkspace("Manual clip was not saved") {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return false }
        return files.contains { $0.pathExtension == "iq" }
    }
    guard let clip = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .first(where: { $0.pathExtension == "iq" }) else { throw TestFailure("Missing manual clip") }
    try await receiver.click("captureIQ")
    try await receiver.waitFor("stopIQ")
    try await receiver.click("recordWAV")
    try await receiver.waitFor("stopWAV")
    // A second of debug DSP can exceed the normal UI deadline during concurrent builds.
    let targetBytes = Int(session.configuration.sampleRate) * 2 * MemoryLayout<Float>.size
    let deadline = ContinuousClock.now + .seconds(15)
    while true {
        if let error = session.errorMessage { throw TestFailure(error) }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        let partial = files.first { $0.pathExtension == "partial" }
        let size = try partial?.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        if size >= targetBytes { break }
        guard ContinuousClock.now < deadline else {
            throw TestFailure("Insufficient I/Q for playback (\(size) / \(targetBytes) bytes)")
        }
        try await Task.sleep(for: .milliseconds(50))
    }
    try await receiver.click("stopIQ")
    try await receiver.waitFor("captureIQ")
    try await receiver.click("stopWAV")
    try await receiver.click("playLastWAV")
    try await waitForWorkspace("Play last WAV did not open the recording") { opened != nil }
    try await receiver.click("stopReceiver")
    try await receiver.waitFor("startReceiver")
    try expectEqual(session.errorMessage, nil)
    guard let wav = opened, wav == session.lastAudioURL else { throw TestFailure("Wrong WAV opened") }
    try expectEqual(directory.standardizedFileURL, wav.deletingLastPathComponent().standardizedFileURL)
    let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    try expectEqual(files.map(\.pathExtension).sorted(), ["iq", "iq", "json", "json", "json", "wav"])
    guard let iq = files.first(where: { $0.pathExtension == "iq" && $0 != clip }) else { throw TestFailure("Missing main capture") }
    try expectEqual(try IQRecorder.load(from: clip).metadata.deviceID, "simulator")
    let recording = try IQRecorder.load(from: iq)
    try expectEqual(recording.metadata.deviceID, "simulator")
    try expectEqual(recording.metadata.sampleRate, session.configuration.sampleRate)
    try expect(recording.metadata.sha256 != nil && recording.samples.contains { abs($0) > 0.01 })
    let reader = try WAVPlaybackReader(url: wav)
    let chunk = try await reader.nextChunk()
    await reader.close()
    let sidecar = wav.deletingPathExtension().appendingPathExtension("json")
    let metadata = try JSONDecoder().decode(AudioRecorder.Metadata.self, from: Data(contentsOf: sidecar))
    try expectEqual(metadata.deviceID, "simulator")
    try expectEqual(metadata.inputSampleRateHz, session.configuration.sampleRate)
    try expectEqual(metadata.frameCount, Int64(reader.metadata.frameCount))
    try expectEqual(reader.metadata.sampleRateHz, 48_000)
    try expect((chunk?.rmsDBFS ?? -.infinity) > -80, "Silent WAV capture")
    try await exerciseIQPlayer(iq)
    try await exerciseWAVPlayer(wav)
    try await dismissWhileOpening(reader.metadata)
}

private final class SilentRenderer: AudioOutputDeviceRouting, Sendable {
    private let holdCompletions: Bool
    private let state = OSAllocatedUnfairLock(initialState: (
        running: false, frames: 0, device: nil as AudioDeviceID?, latest: nil as ChromaSDRCore.AudioBuffer?, starts: 0
    ))
    init(holdCompletions: Bool = false) { self.holdCompletions = holdCompletions }
    var isRunning: Bool { state.withLock { $0.running } }
    var frames: Int { state.withLock { $0.frames } }
    var starts: Int { state.withLock { $0.starts } }
    var latest: ChromaSDRCore.AudioBuffer? { state.withLock { $0.latest } }
    var requestedOutputDeviceID: AudioDeviceID? { state.withLock { $0.device } }
    var effectiveOutputDeviceID: AudioDeviceID? { requestedOutputDeviceID }
    var outputDeviceName: String? { nil }
    var outputDeviceNotice: String? { nil }

    func setOutputDevice(_ deviceID: AudioDeviceID?) { state.withLock { $0.device = deviceID } }
    func refreshOutputDevice() -> Bool { false }
    func setVolume(_ volume: Float) {}
    func start() {
        state.withLock {
            $0.running = true
            $0.starts += 1
        }
    }
    func stop() { state.withLock { $0.running = false } }

    func schedule(_ buffer: ChromaSDRCore.AudioBuffer, completion: @escaping @Sendable () -> Void) {
        state.withLock {
            $0.frames += buffer.frameCount
            $0.latest = buffer
        }
        if !holdCompletions { completion() }
    }
}

@MainActor
private func exerciseWAVPlayer(_ url: URL) async throws {
    let output = SilentRenderer()
    let engine = WAVPlaybackEngine(renderer: output)
    let player = RecordingWindow(WAVPlayerSheet(url: url, engine: engine), width: 520, height: 380, appearance: .darkAqua)
    defer { player.close() }
    try await player.waitFor("play")
    try expectEqual(output.frames, 0, "Opening a WAV file should leave playback paused")
    try await player.click("play")
    try await waitForWorkspace("WAV did not play") { output.frames > 0 }
    try await player.click("pause")
    try await player.waitFor("play")
    try await player.click("play")
    try await player.waitFor("pause")
    try await player.click("seek", at: 0.4)
    try await player.waitFor("play")
    guard let snapshot = await engine.snapshot() else { throw TestFailure("Missing WAV transport") }
    try expectNear(snapshot.positionSeconds / snapshot.metadata.durationSeconds, 0.4, tolerance: 0.05)
    try await player.click("play")
    try await waitForWorkspace("WAV did not resume") { output.isRunning }
    player.close()
    try await waitForWorkspace("WAV output survived dismissal") { !output.isRunning }
    try expectEqual(await engine.snapshot(), nil)
    let autoplay = SilentRenderer()
    let explicit = RecordingWindow(
        WAVPlayerSheet(url: url, engine: WAVPlaybackEngine(renderer: autoplay), autoplay: true),
        width: 520, height: 380, appearance: .aqua
    )
    defer { explicit.close() }
    try await waitForWorkspace("Play WAV did not start playback") { autoplay.frames > 0 }
}

@MainActor
private func exerciseIQPlayer(_ url: URL) async throws {
    let output = SilentRenderer()
    let other = SilentRenderer(holdCompletions: true)
    let firstAudio = PlaybackAudioOutput(renderer: output)
    let secondAudio = PlaybackAudioOutput(renderer: other)
    let first = RecordingWindow(RecordingPlayer(url: url, audioOutput: firstAudio), width: 880, height: 600, appearance: .aqua)
    defer { first.close() }
    try await first.click("pause")
    try await first.waitFor("play")
    let second = RecordingWindow(RecordingPlayer(url: url, audioOutput: secondAudio), width: 880, height: 600, appearance: .darkAqua)
    defer { second.close() }
    try await second.click("pause")
    try await second.waitFor("play")
    firstAudio.selectOutputDevice(42)
    try await first.click("audio")
    try await first.waitFor("audioEnabled")
    try await first.click("rewind")
    try await first.click("play")
    try await first.waitFor("pause")
    try await second.click("play")
    try await second.waitFor("pause")
    try await waitForWorkspace("First I/Q player did not render audio") { output.frames > 0 }
    try await first.click("seek", at: 0.4)
    try await first.waitFor("play")
    try await waitForWorkspace("I/Q seek did not stop audio") { !output.isRunning }
    let frames = output.frames
    try await first.click("play")
    try await waitForWorkspace("First I/Q player did not resume") { output.frames > frames }
    first.close()
    try await waitForWorkspace("I/Q output survived dismissal") { !output.isRunning }
    try expectEqual(output.requestedOutputDeviceID, 42, "Playback overwrote the selected route")
    try expectEqual(other.frames, 0, "The muted player shared the other player’s audio settings")
    try await second.click("rewind")
    try await second.click("audio")
    try await second.waitFor("audioEnabled")
    try await second.click("play")
    try await waitForWorkspace("Second I/Q player did not render independently") { other.frames > 0 }
    try expect(!output.isRunning)
    try await second.waitFor("play")
    try expect(other.isRunning, "Expected pending audio at EOF")
    secondAudio.selectOutputDevice(43)
    try await waitForWorkspace("Route change restarted audio at EOF") {
        other.requestedOutputDeviceID == 43 && !other.isRunning
    }
    let endFrames = other.frames
    try await second.click("play")
    try await waitForWorkspace("Replay could not start on the new route") { other.frames > endFrames }
    second.close()
    try await waitForWorkspace("Second I/Q output survived dismissal") { !other.isRunning }
}

// Opening a WAV first closes the previous source. Hold that operation until the sheet is dismissed.
private final class DelayedWAVSource: WAVPlaybackSource, Sendable {
    let metadata: WAVPlaybackMetadata
    private let closing = OSAllocatedUnfairLock(initialState: false)
    var isClosing: Bool { closing.withLock { $0 } }

    init(_ metadata: WAVPlaybackMetadata) { self.metadata = metadata }
    func nextChunk() async throws -> ChromaSDRCore.AudioBuffer? { nil }
    func seek(seconds: Double) async {}
    func close() async {
        closing.withLock { $0 = true }
        try? await Task.sleep(for: .seconds(1))
    }
}

@MainActor
private func dismissWhileOpening(_ metadata: WAVPlaybackMetadata) async throws {
    let output = SilentRenderer()
    let source = DelayedWAVSource(metadata)
    weak var retained: WAVPlaybackEngine?
    do {
        let engine = WAVPlaybackEngine(source: source, renderer: output)
        retained = engine
        let player = RecordingWindow(WAVPlayerSheet(url: metadata.url, engine: engine, autoplay: true), width: 520, height: 380, appearance: .aqua)
        defer { player.close() }
        try await waitForWorkspace("WAV open never started") { source.isClosing }
    }
    try await waitForWorkspace("WAV open retained its engine after dismissal") { retained == nil }
    try expectEqual(output.frames, 0, "WAV playback started after dismissal")
}
