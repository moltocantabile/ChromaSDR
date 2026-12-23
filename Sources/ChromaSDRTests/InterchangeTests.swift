import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import CryptoKit
import Foundation

private struct InterchangeFixture {
    let directoryURL: URL

    init() throws {
        directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChromaSDRInterchangeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: directoryURL) }
}

private func interchangeMetadata(frameCount: Int, sampleRate: Double = 64, frequency: Double = 100_000_000,
                                 gapOffsets: [Int]? = nil, sha256: Data? = nil) -> IQRecordingMetadata {
    IQRecordingMetadata(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000001") ?? UUID(),
        sampleRate: sampleRate,
        centerFrequency: frequency,
        frameCount: frameCount,
        durationSeconds: Double(frameCount) / sampleRate,
        createdAt: Date(timeIntervalSince1970: 0),
        gapOffsets: gapOffsets,
        sha256: sha256
    )
}

private func sigMFJSON(
    datatype: String = "cf32_le",
    sampleRate: String = "64",
    frequency: String = "100000000",
    extra: String = ""
) -> Data {
    Data("""
    {
      "core:version": "1.0.0",
      "core:datatype": "\(datatype)",
      "core:sample_rate": \(sampleRate),
      "core:frequency": \(frequency),
      "description": "fixture"\(extra)
    }
    """.utf8)
}

private struct WAVSidecarFixture: Codable {
    let format: String
    let channelLayout: String
    let sampleFormat: String
    let recording: IQRecordingMetadata
}

private func writeWAVFixture(
    directoryURL: URL,
    data: Data,
    format: WAVIQSampleFormat = .float32,
    sampleRate: UInt32 = 64,
    sidecarFormat: String = "wav-iq",
    channelLayout: String = "interleaved-iq",
    frameCount: Int? = nil,
    riffSize: UInt32? = nil,
    dataSize: UInt32? = nil,
    bigEndian: Bool = false
) throws -> URL {
    let url = directoryURL.appendingPathComponent("fixture.wav")
    var header = Data("RIFF".utf8)
    header.append(contentsOf: riffSize.map { littleEndianBytes(UInt32($0), bigEndian: bigEndian) } ?? littleEndianBytes(UInt32(36 + data.count), bigEndian: bigEndian))
    header.append(contentsOf: "WAVEfmt ".utf8)
    header.append(contentsOf: littleEndianBytes(UInt32(16), bigEndian: bigEndian))
    header.append(contentsOf: littleEndianBytes(format.wavFormatTag, bigEndian: bigEndian))
    header.append(contentsOf: littleEndianBytes(UInt16(2), bigEndian: bigEndian))
    header.append(contentsOf: littleEndianBytes(sampleRate, bigEndian: bigEndian))
    header.append(contentsOf: littleEndianBytes(sampleRate * UInt32(format.bitsPerSample / 8 * 2), bigEndian: bigEndian))
    header.append(contentsOf: littleEndianBytes(UInt16(format.bitsPerSample / 8 * 2), bigEndian: bigEndian))
    header.append(contentsOf: littleEndianBytes(format.bitsPerSample, bigEndian: bigEndian))
    header.append(contentsOf: "data".utf8)
    header.append(contentsOf: dataSize.map { littleEndianBytes(UInt32($0), bigEndian: bigEndian) } ?? littleEndianBytes(UInt32(data.count), bigEndian: bigEndian))
    try (header + data).write(to: url)
    let sidecar = WAVSidecarFixture(
        format: sidecarFormat,
        channelLayout: channelLayout,
        sampleFormat: format.rawValue,
        recording: interchangeMetadata(frameCount: frameCount ?? data.count / format.sigMFFormat.bytesPerFrame, sampleRate: Double(sampleRate))
    )
    try JSONEncoder().encode(sidecar).write(to: url.deletingPathExtension().appendingPathExtension("json"))
    return url
}

private func littleEndianBytes<T: FixedWidthInteger>(_ value: T, bigEndian: Bool = false) -> [UInt8] {
    let bytes = withUnsafeBytes(of: value.bigEndian) { Data($0) }
    return bigEndian ? Array(bytes) : Array(bytes.reversed())
}

private func auxiliaryWAV(_ wav: Data, center: UInt32 = 145_825_000, rate: UInt32 = 24_000,
                          month: UInt16 = 12, size: Int = 164) -> Data {
    var fields = Data()
    for value: UInt16 in [2021, month, 3, 15, 22, 38, 37, 489] {
        fields.append(contentsOf: littleEndianBytes(value))
    }
    fields.append(Data(count: 16))
    fields.append(contentsOf: littleEndianBytes(center))
    fields.append(contentsOf: littleEndianBytes(rate))
    fields.append(Data(count: size - fields.count))
    var chunk = Data("auxi".utf8)
    chunk.append(contentsOf: littleEndianBytes(UInt32(size)))
    chunk.append(fields)
    var result = wav
    result.insert(contentsOf: chunk, at: 36)
    result.replaceSubrange(4..<8, with: littleEndianBytes(UInt32(result.count - 8)))
    return result
}

private func recordIQ(
    format: IQRecordingFormat,
    wavSampleFormat: WAVIQSampleFormat = .float32,
    sigMFSampleFormat: SigMFSampleFormat = .cf32_le,
    sampleRate: Double = 1_024,
    samples: [Float]
) async throws -> (directoryURL: URL, url: URL, metadata: IQRecordingMetadata) {
    let fixture = try InterchangeFixture()
    let recorder = IQRecorder(directoryURL: fixture.directoryURL)
    let url = try await recorder.start(format: format, wavSampleFormat: wavSampleFormat, sigMFSampleFormat: sigMFSampleFormat)
    let midpoint = samples.count / 4 * 2
    try await recorder.append(IQBuffer(samples: Array(samples.prefix(midpoint)), sampleRate: sampleRate, centerFrequency: 100_000_000))
    try await recorder.append(IQBuffer(samples: Array(samples.dropFirst(midpoint)), sampleRate: sampleRate, centerFrequency: 100_000_000))
    let metadata = try await recorder.stop()
    return (fixture.directoryURL, url, metadata)
}

private func readAll(_ source: IQPlaybackSource) async throws -> [IQBuffer] {
    var result = [IQBuffer]()
    while let buffer = try await source.next() { result.append(buffer) }
    return result
}

public func interchangeTests() -> [TestCase] {
    [
        TestCase(name: "interchange SigMF cf32_le fixture uses explicit little-endian I then Q bytes") {
            let fixture = try InterchangeFixture()
            defer { fixture.cleanUp() }
            let samples: [Float] = [0.25, -0.5, 1, -1, -0.0, 2]
            let dataset = fixture.directoryURL.appendingPathComponent("bytes.sigmf")
            try samples.withUnsafeBytes { Data($0) }.write(to: dataset)
            try sigMFJSON().write(to: dataset.appendingPathExtension("sigmf-meta"))
            let reader = try SigMFReader(dataFileURL: dataset)
            let chunk = try reader.read(frameCount: 3)
            try expectEqual(chunk.samples, samples)
            try expectEqual(reader.metadata.datatype, .cf32_le)
            try expectEqual(reader.metadata.sampleRate, 64)
            try expectEqual(reader.metadata.frequency, 100_000_000)
            try expectEqual(reader.recordingMetadata.frameCount, 3)
            try expectEqual(chunk.data, samples.withUnsafeBytes { Data($0) })
        },
        TestCase(name: "interchange SigMF integer fixtures decode signed I/Q with scale and byte order") {
            let fixture = try InterchangeFixture()
            defer { fixture.cleanUp() }
            let ci8 = fixture.directoryURL.appendingPathComponent("signed.sigmf")
            try Data([0xFF, 0x7F, 0x80, 0x00]).write(to: ci8)
            try sigMFJSON(datatype: "ci8_le").write(to: ci8.appendingPathExtension("sigmf-meta"))
            let eight = try SigMFReader(dataFileURL: ci8).read(frameCount: 2)
            try expectEqual(eight.samples, [-1.0 / 127, 1, -128.0 / 127, 0])
            try expectEqual(try IQRecorder.load(from: ci8.appendingPathExtension("sigmf-meta")).samples, eight.samples)

            let ci16 = fixture.directoryURL.appendingPathComponent("signed16.sigmf")
            try Data([0x00, 0x80, 0xFF, 0x7F]).write(to: ci16)
            try sigMFJSON(datatype: "ci16_le").write(to: ci16.appendingPathExtension("sigmf-meta"))
            let sixteen = try SigMFReader(dataFileURL: ci16).read(frameCount: 1)
            try expectEqual(sixteen.samples, [-32_768.0 / 32_767, 1])
        },
        TestCase(name: "interchange SigMF recorder round-trips all three datatypes with bounded playback and seek") {
            let expected: [SigMFSampleFormat: [Float]] = [
                .cf32_le: [0.25, -0.5, 1, -1, 0.125, 0.75, -0.0, 0],
                .ci16_le: [2, -2, 0.5, -0.5, 0, 0.25, -0.25, 0.75],
                .ci8_le: [2, -2, 0.5, -0.5, 0, 0.25, -0.25, 0.75],
            ]
            for (format, values) in expected {
                let capture = try await recordIQ(format: .sigmf, sigMFSampleFormat: format, samples: values)
                defer { try? FileManager.default.removeItem(at: capture.directoryURL) }
                let recording = try IQRecorder.load(from: capture.url)
                let quantized: [Float]
                switch format {
                case .cf32_le: quantized = values
                case .ci16_le: quantized = [32_767, -32_768, 16_384, -16_384, 0, 8_192, -8_192, 24_576].map { Float($0) / 32_768 }
                case .ci8_le: quantized = [127, -128, 64, -64, 0, 32, -32, 96].map { Float($0) / 128 }
                }
                try expectEqual(capture.url.pathExtension, "sigmf-data")
                let metaURL = capture.url.deletingPathExtension().appendingPathExtension("sigmf-meta")
                let reader = try SigMFReader(dataFileURL: metaURL)
                try expectEqual(reader.metadata.datatype, format)
                try expectNear(reader.recordingMetadata.createdAt.timeIntervalSince(capture.metadata.createdAt), 0, tolerance: 0.001)
                try expectEqual(recording.samples, quantized)
                try expectEqual(recording.metadata.sampleRate, 1_024)
                try expectEqual(recording.metadata.centerFrequency, 100_000_000)
                let source = try IQPlaybackSource(dataFileURL: capture.url, chunkFrameCount: 3)
                try await source.seek(frameOffset: 1)
                try await source.play()
                let chunks = try await readAll(source)
                try expectEqual(chunks.map(\.count), [3])
                try expectEqual(chunks.flatMap(\.samples), Array(recording.samples.dropFirst(2)))
            }
        },
        TestCase(name: "interchange SigMF standard pair preserves source indices, UTC time and clipped signed endpoints") {
            let fixture = try InterchangeFixture()
            defer { fixture.cleanUp() }
            let file = fixture.directoryURL.appendingPathComponent("sample.v1.sigmf-data")
            let metaURL = file.deletingPathExtension().appendingPathExtension("sigmf-meta")
            try Data([0x80, 0x7f, 0x00, 0x01, 0xff, 0x40]).write(to: file)
            try Data("""
            {
              "global": {"core:datatype":"ci8","core:version":"1.2.6","core:sample_rate":2048000,
                         "core:offset":512,"core:description":"sample"},
              "captures": [{"core:sample_start":512,"core:frequency":100000000.25,
                            "core:datetime":"2001-01-01T00:00:00.125Z"}],
              "annotations": [{"core:sample_start":513,"core:sample_count":1}]
            }
            """.utf8).write(to: metaURL)
            let metadata = try IQRecorder.loadMetadata(from: metaURL)
            try expectEqual(metadata.createdAt, Date(timeIntervalSinceReferenceDate: 0.125))
            try expectEqual(metadata.centerFrequency, 100_000_000.25)
            try expectEqual(try SigMFReader(dataFileURL: file).metadata.description, "sample")
            let recording = try IQRecorder.load(from: file)
            try expectEqual(recording.buffer.firstSampleIndex, 512)
            try expectEqual(recording.samples, [-1, 127.0 / 128, 0, 1.0 / 128, -1.0 / 128, 0.5])
            let source = try IQPlaybackSource(dataFileURL: metaURL, chunkFrameCount: 2)
            try await source.play()
            try expectEqual(try await readAll(source).map(\.firstSampleIndex), [512, 514])
            try await source.seek(frameOffset: 1)
            try await source.play()
            try expectEqual(try await source.next()?.firstSampleIndex, 513)
            await source.cancel()
            try FileManager.default.removeItem(at: file)
            do {
                _ = try IQRecorder.loadMetadata(from: metaURL)
                throw TestFailure("Accepted a SigMF pair without a dataset")
            } catch SigMFError.invalidDataset { }
        },
        TestCase(name: "interchange SigMF rejects incompatible channels, capture layouts, required extensions and paths") {
            let valid = """
            {
              "global": {"core:datatype":"ci8","core:version":"1.2.6","core:sample_rate":2048000},
              "captures": [{"core:sample_start":0,"core:frequency":915000000}],
              "annotations": []
            }
            """
            let standard = try SigMFMetadata.decode(Data(valid.utf8))
            try expectEqual(standard.frequency, 915_000_000)
            for (before, after) in [
                ("1.2.6", "2.0.0"), ("ci8", "ci8_le"), ("ci8", "ci16_be"),
                ("2048000", "true"), ("2048000", "0"), ("915000000", "-1"),
                ("2048000", #"2048000,"core:dataset":"../other.bin""#),
                ("2048000", #"2048000,"core:metadata_only":true"#),
                ("2048000", #"2048000,"core:num_channels":2"#),
                ("2048000", #"2048000,"core:sha512":"zz""#),
                ("2048000", #"2048000,"core:trailing_bytes":1"#),
                ("2048000", #"2048000,"core:extensions":[{"name":"example","optional":false,"version":"1.0.0"}]"#),
                ("915000000", #"915000000,"core:datetime":"invalid""#),
                ("915000000", #"915000000,"core:header_bytes":4"#),
                ("915000000", #"915000000},{"core:sample_start":2,"core:frequency":100000000"#),
                (#""core:sample_start":0"#, #""core:sample_start":1"#),
                ("[]", "{}")
            ] {
                do {
                    _ = try SigMFMetadata.decode(Data(valid.replacingOccurrences(of: before, with: after).utf8))
                    throw TestFailure("Accepted incompatible SigMF field \(after)")
                } catch is SigMFError { }
            }
        },
        TestCase(name: "interchange SigMF checks SHA-512 across chunks and rechecks after rewinding") {
            let capture = try await recordIQ(format: .sigmf, samples: [0, 1, 1, 0, 0.5, -0.25])
            defer { try? FileManager.default.removeItem(at: capture.directoryURL) }
            var data = try Data(contentsOf: capture.url)
            let metadata = try Data(contentsOf: capture.url.deletingPathExtension().appendingPathExtension("sigmf-meta"))
            let digest = SHA512.hash(data: data).map { String(format: "%02x", $0) }.joined()
            try expect(String(decoding: metadata, as: UTF8.self).contains(digest))
            data[0] ^= 0x01
            try data.write(to: capture.url)
            do {
                _ = try IQRecorder.load(from: capture.url)
                throw TestFailure("Accepted corrupt SigMF dataset")
            } catch SigMFError.invalidDataset { }
            let source = try IQPlaybackSource(dataFileURL: capture.url, chunkFrameCount: 2)
            try await source.seek(frameOffset: 1)
            try await source.play()
            try expectEqual(try await readAll(source).flatMap(\.samples), [1, 0, 0.5, -0.25])
            try await source.seek(frameOffset: 0)
            try await source.play()
            try expectEqual(try await source.next()?.count, 2)
            do {
                _ = try await source.next()
                throw TestFailure("Accepted corrupt SigMF stream")
            } catch IQPlaybackError.corruptRecording { }
            try expectEqual(await source.state, .failed)
            for count in [0, 8, 23, 32] {
                try Data(count: count).write(to: capture.url)
                do {
                    _ = try IQRecorder.load(from: capture.url)
                    throw TestFailure("Accepted resized SigMF dataset")
                } catch SigMFError.invalidDataset { }
            }
        },
        TestCase(name: "interchange SigMF rejects invalid core metadata and truncated or oversized datasets") {
            let fixture = try InterchangeFixture()
            defer { fixture.cleanUp() }
            let dataset = fixture.directoryURL.appendingPathComponent("fixture.sigmf")
            let metadataURL = dataset.appendingPathExtension("sigmf-meta")
            try Data(count: 8).write(to: dataset)
            for json in [
                Data("not json".utf8), Data("[]".utf8), Data("{}".utf8),
                sigMFJSON(datatype: "ci16_be"), sigMFJSON(datatype: "cu8_le"),
                Data(String(decoding: sigMFJSON(), as: UTF8.self).replacingOccurrences(of: "\"core:version\": \"1.0.0\"", with: "\"core:version\": \"2.0.0\"").utf8),
                sigMFJSON(sampleRate: "0"), sigMFJSON(sampleRate: "-1"), sigMFJSON(sampleRate: "true"),
                sigMFJSON(frequency: "-1"), sigMFJSON(frequency: "\"100000000\""),
            ] {
                try json.write(to: metadataURL)
                do {
                    _ = try SigMFReader(dataFileURL: dataset)
                    throw TestFailure("Invalid SigMF metadata was accepted")
                } catch is SigMFError { }
            }
            try sigMFJSON().write(to: metadataURL)
            try Data(count: 7).write(to: dataset)
            do {
                _ = try SigMFReader(dataFileURL: dataset)
                throw TestFailure("Partial complex frame was accepted")
            } catch is SigMFError { }
            try Data(count: 16).write(to: dataset)
            try expectEqual(try SigMFReader(dataFileURL: dataset).recordingMetadata.frameCount, 2)
        },
        TestCase(name: "interchange WAV-IQ bounds the RIFF size including both chunk headers") {
            let end = UInt64(UInt32.max) + 8
            try expectEqual(try WAVIQWriter.riffSize(fileByteCount: end), UInt32.max)
            let invalid: [UInt64] = [0, 43, end + 1, end + 36]
            for size in invalid {
                do {
                    _ = try WAVIQWriter.riffSize(fileByteCount: size)
                    throw TestFailure("Accepted an unrepresentable RIFF length")
                } catch WAVIQError.invalidDataset { }
            }
        },
        TestCase(name: "interchange WAV-IQ PCM16 and float32 preserve interleaved layout and sample fidelity") {
            for format in [WAVIQSampleFormat.pcm16, .float32] {
                let values: [Float] = [-1, 1, -0.5, 0.5, 0, 0.125, -0.125, 0.75]
                let capture = try await recordIQ(format: .wavIQ, wavSampleFormat: format, samples: values)
                defer { try? FileManager.default.removeItem(at: capture.directoryURL) }
                let recording = try IQRecorder.load(from: capture.url)
                try expectEqual(recording.metadata, capture.metadata)
                for (actual, expected) in zip(recording.samples, values) {
                    try expectNear(Double(actual), Double(expected), tolerance: 1.0 / 32_767)
                }
                try expectEqual(recording.metadata.frameCount, 4)
                let reader = try WAVIQReader(dataFileURL: capture.url)
                try expectEqual(reader.sidecar.format, "wav-iq")
                try expectEqual(reader.sidecar.channelLayout, "interleaved-iq")
                try expectEqual(reader.sidecar.sampleFormat, format)
                try expectEqual(try reader.read(frameCount: 1).samples, Array(values.prefix(2)))
                try reader.seek(frameOffset: 3)
                let last = try reader.read(frameCount: 1).samples
                for (actual, expected) in zip(last, values.suffix(2)) {
                    try expectNear(Double(actual), Double(expected), tolerance: 1.0 / 32_767)
                }
                reader.close()
            }
        },
        TestCase(name: "interchange WAV-IQ PCM16 encodes signed little-endian words and rejects non-IQ channel metadata") {
            let fixture = try InterchangeFixture()
            defer { fixture.cleanUp() }
            let url = try writeWAVFixture(directoryURL: fixture.directoryURL, data: Data([0x00, 0x80, 0xFF, 0x7F]), format: .pcm16)
            let reader = try WAVIQReader(dataFileURL: url)
            try expectEqual(reader.sidecar.channelLayout, "interleaved-iq")
            try expectEqual(reader.bytesPerFrame, 4)
            try expectEqual(try reader.read(frameCount: 1).samples, [-32_768.0 / 32_767, 1])
            reader.close()
            let sidecarURL = url.deletingPathExtension().appendingPathExtension("json")
            for (marker, layout) in [("audio", "stereo-lr"), ("wav-iq", "stereo-lr"), ("wav-iq", "right-left")] {
                let invalid = WAVSidecarFixture(format: marker, channelLayout: layout, sampleFormat: "pcm16", recording: interchangeMetadata(frameCount: 1))
                try JSONEncoder().encode(invalid).write(to: sidecarURL)
                do {
                    _ = try WAVIQReader(dataFileURL: url)
                    throw TestFailure("Invalid WAV-IQ sidecar was accepted")
                } catch is WAVIQError { }
            }
            try FileManager.default.removeItem(at: sidecarURL)
            do {
                _ = try IQRecorder.loadMetadata(from: url)
                throw TestFailure("Missing WAV-IQ sidecar was accepted")
            } catch is WAVIQError { }
        },
        TestCase(name: "interchange WAV-IQ rejects malformed headers, truncated chunks and sidecar mismatches") {
            let fixture = try InterchangeFixture()
            defer { fixture.cleanUp() }
            let good = try writeWAVFixture(directoryURL: fixture.directoryURL, data: Data(count: 8))
            let goodData = try Data(contentsOf: good)
            try expectEqual(try WAVIQReader(dataFileURL: good).recordingMetadata.frameCount, 1)
            let sidecarURL = good.deletingPathExtension().appendingPathExtension("json")
            for (riffSize, dataSize) in [(UInt32(1_000), UInt32(8)), (UInt32(44), UInt32(7)), (UInt32(44), UInt32(16))] {
                _ = try writeWAVFixture(directoryURL: fixture.directoryURL, data: Data(count: 8), riffSize: riffSize, dataSize: dataSize)
                do {
                    _ = try WAVIQReader(dataFileURL: good)
                    throw TestFailure("Malformed WAV header was accepted")
                } catch is WAVIQError { }
            }
            _ = try writeWAVFixture(directoryURL: fixture.directoryURL, data: Data(count: 8), bigEndian: true)
            do {
                _ = try WAVIQReader(dataFileURL: good)
                throw TestFailure("Big-endian RIFF was accepted")
            } catch is WAVIQError { }
            try goodData.write(to: good)
            let truncated = goodData.prefix(48)
            try truncated.write(to: good)
            do {
                let reader = try WAVIQReader(dataFileURL: good)
                _ = try reader.read(frameCount: 1)
                reader.close()
                throw TestFailure("Truncated WAV data was accepted")
            } catch is WAVIQError { }
            try goodData.write(to: good)
            let sidecar = try JSONDecoder().decode(WAVSidecarFixture.self, from: Data(contentsOf: sidecarURL))
            let mismatch = WAVSidecarFixture(format: sidecar.format, channelLayout: sidecar.channelLayout, sampleFormat: "pcm16", recording: sidecar.recording)
            try JSONEncoder().encode(mismatch).write(to: sidecarURL)
            do {
                _ = try WAVIQReader(dataFileURL: good)
                throw TestFailure("WAV/sidecar encoding mismatch was accepted")
            } catch is WAVIQError { }
        },
        TestCase(name: "interchange WAV-IQ playback is chunk-bounded, seekable and checksum validating") {
            let values: [Float] = [0.25, -0.5, 1, -1, 0.125, 0.75, -0.0, 0]
            let capture = try await recordIQ(format: .wavIQ, samples: values)
            defer { try? FileManager.default.removeItem(at: capture.directoryURL) }
            let source = try IQPlaybackSource(dataFileURL: capture.url, chunkFrameCount: 3)
            try await source.play()
            let chunks = try await readAll(source)
            try expectEqual(chunks.map(\.count), [3, 1])
            try expectEqual(chunks.flatMap(\.samples), values)
            try await source.seek(frameOffset: 2)
            try await source.play()
            try expectEqual(try await readAll(source).flatMap(\.samples), Array(values.dropFirst(4)))

            var bytes = try Data(contentsOf: capture.url)
            bytes[44] ^= 1
            try bytes.write(to: capture.url)
            do {
                _ = try IQRecorder.load(from: capture.url)
                throw TestFailure("WAV checksum corruption was accepted")
            } catch is IQRecorderError { }
            let corrupt = try IQPlaybackSource(dataFileURL: capture.url)
            try await corrupt.play()
            do {
                _ = try await corrupt.next()
                throw TestFailure("Streaming checksum corruption was accepted")
            } catch let error as IQPlaybackError {
                guard case .corruptRecording = error else { throw TestFailure("Unexpected playback error: \(error)") }
            }
        },
    ] + recordingBoundaryTests() + externalInterchangeTests()
}

private func recordingBoundaryTests() -> [TestCase] {
    [
        TestCase(name: "interchange WAV-IQ rejects unsafe gap offsets before playback") {
            let fixture = try InterchangeFixture()
            defer { fixture.cleanUp() }
            let frames = 4_098
            let url = try writeWAVFixture(directoryURL: fixture.directoryURL, data: Data(count: frames * 8))
            let json = url.deletingPathExtension().appendingPathExtension("json")
            func setGaps(_ offsets: [Int]) throws {
                let metadata = interchangeMetadata(frameCount: frames, gapOffsets: offsets)
                let sidecar = WAVSidecarFixture(format: "wav-iq", channelLayout: "interleaved-iq",
                                                sampleFormat: "float32", recording: metadata)
                try JSONEncoder().encode(sidecar).write(to: json)
            }
            for offsets in [[0], [frames], [1, Int.min], [2, 1], [1, 1], Array(1...4_097)] {
                try setGaps(offsets)
                do {
                    _ = try IQPlaybackSource(dataFileURL: url)
                    throw TestFailure("Accepted invalid WAV-IQ gaps")
                } catch IQPlaybackError.invalidMetadata { }
            }
            try setGaps(Array(1...4_096))
            try expectEqual(try IQPlaybackSource(dataFileURL: url).metadata.gapOffsets?.count, 4_096)
        },
        TestCase(name: "interchange SDRangel auxi WAV opens in I/Q player and library without JSON") {
            let fixture = try InterchangeFixture()
            defer { fixture.cleanUp() }
            for format in [WAVIQSampleFormat.pcm16, .float32] {
                let url = try writeWAVFixture(directoryURL: fixture.directoryURL, data: Data("auxiauxi".utf8),
                                              format: format, sampleRate: 24_000)
                let sidecar = url.deletingPathExtension().appendingPathExtension("json")
                let wav = try Data(contentsOf: url)
                try FileManager.default.removeItem(at: sidecar)
                try expectEqual(await recordingUsesAudioPlayer(url), true)
                try auxiliaryWAV(wav).write(to: url)
                try expectEqual(await recordingUsesAudioPlayer(url), false)
                do {
                    _ = try WAVPlaybackReader(url: url)
                    throw TestFailure("Routed auxi baseband to speakers")
                } catch WAVPlaybackError.baseband {}
                let iq = try WAVIQReader(dataFileURL: url)
                try expectEqual(iq.dataOffset, 216)
                try expectEqual(iq.metadata.centerFrequency, 145_825_000)
                try expectEqual(iq.metadata.sampleRate, 24_000)
                try expectEqual(iq.metadata.frameCount, 8 / format.bytesPerFrame)
                try expectEqual(iq.sidecar.sampleFormat, format)
                try expectEqual(try iq.read(frameCount: iq.metadata.frameCount).data, Data("auxiauxi".utf8))
                let rows = try await RecordingFile.list(in: fixture.directoryURL)
                try expectEqual(rows.first?.kind, .wavIQ)
                try expectEqual(rows.first?.frequencyHz, 145_825_000)
                try expect(!FileManager.default.fileExists(atPath: sidecar.path))
            }
        },
        TestCase(name: "interchange rejects conflicting JSON, duplicate and malformed SDR auxi chunks") {
            let fixture = try InterchangeFixture()
            defer { fixture.cleanUp() }
            let url = try writeWAVFixture(directoryURL: fixture.directoryURL, data: Data(count: 8),
                                          format: .pcm16, sampleRate: 24_000)
            let sidecar = url.deletingPathExtension().appendingPathExtension("json")
            let wav = try Data(contentsOf: url)
            let aux = auxiliaryWAV(wav)
            try aux.write(to: url)
            func expectRejected() throws {
                do {
                    _ = try WAVIQReader(dataFileURL: url)
                    throw TestFailure("Accepted invalid SDR WAV metadata")
                } catch is WAVIQError {}
            }
            try expectRejected() // Existing sidecar says 100 MHz.
            try auxiliaryWAV(wav, center: 100_000_000).write(to: url)
            try expectEqual(try WAVIQReader(dataFileURL: url).metadata.createdAt, Date(timeIntervalSince1970: 0))
            try Data("{".utf8).write(to: sidecar)
            try expectRejected()
            try FileManager.default.removeItem(at: sidecar)
            var mono = aux
            mono[22] = 1
            for invalid in [mono, auxiliaryWAV(aux), auxiliaryWAV(wav, size: 40), auxiliaryWAV(wav, month: 13),
                            auxiliaryWAV(wav, rate: 48_000), auxiliaryWAV(wav, center: 0)] {
                try invalid.write(to: url)
                try expectEqual(await recordingUsesAudioPlayer(url), false)
                try expectRejected()
            }
        },
        TestCase(name: "interchange app routes audio WAV sidecars and excludes I/Q or ambiguous metadata") {
            let fixture = try InterchangeFixture()
            defer { fixture.cleanUp() }
            for mode in [DemodulationMode.fm, .wfm] {
                let config = ReceiverConfiguration(sampleRate: 48_000, demodulationMode: mode)
                let audio = try AudioRecorder(directoryURL: fixture.directoryURL, configuration: config,
                                              deviceID: "simulator", volume: 0)
                try audio.append(nil, input: IQBuffer(samples: [1, 0, 0, 1], sampleRate: 48_000, centerFrequency: 100e6))
                _ = try audio.finish()
                try expectEqual(await recordingUsesAudioPlayer(audio.url), true)
                let json = audio.url.deletingPathExtension().appendingPathExtension("json")
                guard var fields = try JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any] else {
                    throw TestFailure("Missing audio metadata")
                }
                fields["format"] = "wav-iq"
                try JSONSerialization.data(withJSONObject: fields).write(to: json)
                try expectEqual(await recordingUsesAudioPlayer(audio.url), false)
                fields.removeValue(forKey: "format")
                fields["frameCount"] = 3
                try JSONSerialization.data(withJSONObject: fields).write(to: json)
                try expectEqual(await recordingUsesAudioPlayer(audio.url), false)
                try Data("{".utf8).write(to: json)
                try expectEqual(await recordingUsesAudioPlayer(audio.url), false)
                try FileManager.default.removeItem(at: json)
                try expectEqual(await recordingUsesAudioPlayer(audio.url), true)
            }
            let iq = try writeWAVFixture(directoryURL: fixture.directoryURL, data: Data(count: 8),
                                         format: .pcm16, sampleRate: 48_000)
            try expectEqual(await recordingUsesAudioPlayer(iq), false)
        },
        TestCase(name: "interchange keeps a zero-frame break through the next data block") {
            let fixture = try InterchangeFixture()
            defer { fixture.cleanUp() }
            let recorder = IQRecorder(directoryURL: fixture.directoryURL)
            for format in [IQRecordingFormat.iq, .wavIQ, .sigmf] {
                let file = try await recorder.start(format: format)
                let samples: [Float] = [1, 0, 0, 1]
                let blocks: [([Float], UInt64, Bool)] = [(samples, 90, false), ([], 92, true),
                                                         ([], 92, false), (samples, 92, false), ([], 94, true)]
                for (values, index, gap) in blocks {
                    try await recorder.append(IQBuffer(samples: values, sampleRate: 48_000, centerFrequency: 100e6,
                                                       firstSampleIndex: index, discontinuity: gap))
                }
                let metadata = try await recorder.stop()
                try expectEqual(metadata.discontinuities, 2)
                try expectEqual(metadata.gapOffsets, [2])
                if format == .sigmf {
                    try expectEqual(try SigMFReader(dataFileURL: file).firstSampleIndex, nil)
                } else {
                    let source = try IQPlaybackSource(dataFileURL: file)
                    try await source.play()
                    try expectEqual(try await readAll(source).map(\.discontinuity), [false, true])
                }
            }
        },
        TestCase(name: "interchange WAV-IQ capacity finalizes the complete prefix before caller cancellation") {
            let fixture = try InterchangeFixture()
            defer { fixture.cleanUp() }
            let recorder = IQRecorder(directoryURL: fixture.directoryURL)
            let buffer = IQBuffer(samples: [-1, 1, 0, 0], sampleRate: 48_000, centerFrequency: 100e6)
            for format in [WAVIQSampleFormat.pcm16, .float32] {
                let capacity = WAVIQWriter.maximumFrameCount(format: format, riffLimit: .max)
                let total = 36 + capacity * format.bytesPerFrame
                try expect(total <= Int(UInt32.max) && total + format.bytesPerFrame > Int(UInt32.max))
                let file = try await recorder.start(format: .wavIQ, wavSampleFormat: format)
                let limit = UInt32(36 + buffer.count * format.bytesPerFrame)
                try await recorder.append(buffer, wavRIFFLimit: limit)
                do {
                    try await recorder.append(buffer, wavRIFFLimit: limit)
                    throw TestFailure("Accepted an oversized WAV-IQ append")
                } catch WAVIQError.invalidDataset { }
                // IQCapture cancels the recorder after an append error.
                await recorder.cancel()
                do {
                    _ = try await recorder.stop()
                    throw TestFailure("Capacity-limited recording remained active")
                } catch IQRecorderError.notRecording { }
                let recording = try IQRecorder.load(from: file)
                try expectEqual(recording.samples, buffer.samples)
                try expectEqual(recording.metadata.frameCount, buffer.count)
                try expect(recording.metadata.sha256 != nil)
            }
        },
        TestCase(name: "interchange verifies empty native and WAV-IQ checksums before finishing playback") {
            for format in [IQRecordingFormat.iq, .wavIQ] {
                let capture = try await recordIQ(format: format, samples: [])
                defer { try? FileManager.default.removeItem(at: capture.directoryURL) }
                let valid = try IQPlaybackSource(dataFileURL: capture.url)
                try await valid.play()
                try expectEqual(try await valid.next(), nil)
                let bad = interchangeMetadata(frameCount: 0, sampleRate: 1_024, sha256: Data(count: 32))
                let sidecar = WAVSidecarFixture(format: "wav-iq", channelLayout: "interleaved-iq",
                                                sampleFormat: "float32", recording: bad)
                let json = try format == .iq ? JSONEncoder().encode(bad) : JSONEncoder().encode(sidecar)
                try json.write(to: capture.url.deletingPathExtension().appendingPathExtension("json"))
                let source = try IQPlaybackSource(dataFileURL: capture.url)
                try await source.play()
                do {
                    _ = try await source.next()
                    throw TestFailure("Empty recording with a wrong digest reached EOF")
                } catch IQPlaybackError.corruptRecording { }
                try expectEqual(await source.state, .failed)
            }
        },
    ]
}

private func externalInterchangeTests() -> [TestCase] {
    guard let path = ProcessInfo.processInfo.environment["CHROMASDR_INTERCHANGE_DIRECTORY"] else { return [] }
    return ["ci8", "ci16_le", "cf32_le", "pcm16", "float32"].map { name in
        TestCase(name: "interchange external \(name) import and export") {
            let directory = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(name)
            let sigMF = SigMFSampleFormat(rawValue: name)
            let url = directory.appendingPathComponent(sigMF == nil ? "input.wav" : "input.sigmf-meta")
            let metadata = try IQRecorder.loadMetadata(from: url)
            try expectEqual(metadata.frameCount, 131_075)
            try expectEqual(metadata.sampleRate, 2_048_000)
            try expectEqual(metadata.centerFrequency, 100_000_000.25)
            try expectEqual(metadata.createdAt, Date(timeIntervalSinceReferenceDate: 0.125))
            let source = try IQPlaybackSource(dataFileURL: url, chunkFrameCount: 65_536)
            try await source.play()
            let chunks = try await readAll(source)
            try expectEqual(chunks.map(\.count), [65_536, 65_536, 3])
            let first: UInt64 = sigMF == nil ? 0 : 12_345
            try expectEqual(chunks.map(\.firstSampleIndex), [first, first + 65_536, first + 131_072])
            let samples = chunks.flatMap(\.samples)
            let reference = try Data(contentsOf: directory.appendingPathComponent("expected.f32"))
            let expected = reference.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            try expectEqual(samples.count, expected.count)
            let tolerance: Float = name == "pcm16" ? 1.0 / 32_767 : 0
            for index in samples.indices where !samples[index].isFinite || abs(samples[index] - expected[index]) > tolerance {
                throw TestFailure("I/Q mismatch at component \(index)")
            }
            try await source.seek(frameOffset: 131_074)
            try await source.play()
            try expectEqual(try await source.next()?.samples, Array(samples.suffix(2)))

            let recorder = IQRecorder(directoryURL: directory)
            if let sigMF {
                _ = try await recorder.start(format: .sigmf, sigMFSampleFormat: sigMF)
            } else if let wav = WAVIQSampleFormat(rawValue: name) {
                _ = try await recorder.start(format: .wavIQ, wavSampleFormat: wav)
            } else {
                throw TestFailure("Unknown fixture format")
            }
            for chunk in chunks { try await recorder.append(chunk) }
            try expectEqual(try await recorder.stop().frameCount, metadata.frameCount)
        }
    }
}
