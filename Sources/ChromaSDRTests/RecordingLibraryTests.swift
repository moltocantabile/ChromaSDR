import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private func libraryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("ChromaSDR-Library-\(UUID())", isDirectory: true)
}

public func recordingLibraryTests() -> [TestCase] {
    [
        TestCase(name: "recording library opens an empty workspace without creating files") {
            let directory = libraryDirectory()
            try expectEqual(try await RecordingFile.list(in: directory).count, 0)
            try expect(!FileManager.default.fileExists(atPath: directory.path))
        },
        TestCase(name: "recording library indexes all I/Q datasets only once and keeps stable IDs") {
            let directory = libraryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let recorder = IQRecorder(directoryURL: directory)
            let input = IQBuffer(samples: [0, 0, 1, -1], sampleRate: 240_000, centerFrequency: 96e6)
            for format in [IQRecordingFormat.iq, .wavIQ, .sigmf] {
                _ = try await recorder.start(format: format)
                try await recorder.append(input)
                _ = try await recorder.stop()
            }
            let legacy = directory.appendingPathComponent("legacy.sigmf")
            try Data(count: 16).write(to: legacy)
            try Data("""
            {"core:version":"1.0.0","core:datatype":"cf32_le","core:sample_rate":240000,"core:frequency":96000000}
            """.utf8).write(to: legacy.appendingPathExtension("sigmf-meta"))
            let files = try await RecordingFile.list(in: directory)
            try expectEqual(files.count, 4)
            try expectEqual(files.filter { $0.kind == .sigMF }.count, 2)
            try expectEqual(files.filter { $0.kind == .wavIQ }.count, 1)
            try expectEqual(files.filter { $0.kind == .native }.count, 1)
            try expect(files.allSatisfy { $0.issue == nil && $0.frequencyHz == 96e6 && $0.byteCount > 0 })
            try expect(files.allSatisfy { $0.matches("96.000") && $0.matches("96000000") && $0.matches(" ") })
            try expectEqual(files.filter { $0.matches(" LEGACY ") }.count, 1)
            try expectEqual(files.filter { $0.matches("unrelated") }.count, 0)
            try expectEqual(files.map(\.date), files.map(\.date).sorted(by: >))
            try expectEqual(try await RecordingFile.list(in: directory).map(\.id), files.map(\.id))
        },
        TestCase(name: "recording library displays VFO audio metadata, ignores active capture and supports ordinary WAV") {
            let directory = libraryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let config = ReceiverConfiguration(centerFrequency: 107.45e6, sampleRate: 240_000, demodulationMode: .fm)
            let vfo = AudioRecorder.Metadata.SelectedVFO(sliceID: UUID(), tunedFrequencyHz: 107.5e6,
                                                        mode: .wfm, squelchDBFS: -65)
            let audio = try AudioRecorder(directoryURL: directory, configuration: config, deviceID: "simulator",
                                          volume: 0, selectedVFO: vfo)
            let input = IQBuffer(samples: Array(repeating: 0, count: 4_800), sampleRate: config.sampleRate, centerFrequency: config.centerFrequency)
            try audio.append(nil, input: input)
            try expectEqual(try await RecordingFile.list(in: directory).count, 0)
            _ = try audio.finish()
            let external = directory.appendingPathComponent("Travel.WAV")
            try FileManager.default.copyItem(at: audio.url, to: external)
            let files = try await RecordingFile.list(in: directory)
            try expectEqual(files.count, 2)
            try expect(files.allSatisfy { $0.kind == .audio && $0.issue == nil && $0.durationSeconds == 0.01 })
            let station = files.first { $0.matches("wFm") }
            try expectEqual(station?.frequencyHz, 107.5e6)
            try expectEqual(station?.mode, .wfm)
            for query in ["107.5", "107.5 MHz", "107.500000 MHz", "107500 kHz", "107500000", " 107,5 mhz "] {
                try expectEqual(files.filter { $0.matches(query) }.map(\.id.lastPathComponent), [audio.url.lastPathComponent])
            }
            try expectEqual(files.filter { $0.matches("Travel") }.first?.frequencyHz, nil)
        },
        TestCase(name: "recording library keeps orphaned ChromaSDR WAV-IQ out of audio playback") {
            let directory = libraryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let recorder = IQRecorder(directoryURL: directory)
            let url = try await recorder.start(format: .wavIQ, wavSampleFormat: .pcm16)
            try await recorder.append(IQBuffer(samples: [1, 0, 0, 1], sampleRate: 48_000, centerFrequency: 96e6))
            _ = try await recorder.stop()
            try FileManager.default.removeItem(at: url.deletingPathExtension().appendingPathExtension("json"))
            try expectEqual(await recordingUsesAudioPlayer(url), false)
            let files = try await RecordingFile.list(in: directory)
            try expectEqual(files.first?.kind, .unavailable)
            try expect(files.first?.issue != nil)
        },
        TestCase(name: "recording library isolates damaged files, skips temporary data and refuses linked datasets") {
            let directory = libraryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for name in ["broken.iq", "unreadable.wav", "unreadable.json", "oversized.iq",
                         "capture.iq.partial", ".hidden.iq", "notes.txt", "orphan.sigmf-meta"] {
                try Data("x".utf8).write(to: directory.appendingPathComponent(name))
            }
            try Data(count: 4 * 1024 * 1024 + 1).write(to: directory.appendingPathComponent("oversized.json"))
            try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("alias.iq"),
                                                       withDestinationURL: directory.appendingPathComponent("broken.iq"))
            let files = try await RecordingFile.list(in: directory)
            try expectEqual(files.count, 3)
            try expect(files.allSatisfy { $0.issue != nil && $0.kind != .audio })
            try expect(files.contains { $0.issue?.contains("4 MiB") == true })
            try expectEqual(await recordingUsesAudioPlayer(directory.appendingPathComponent("unreadable.wav")), false)
        }
    ]
}
