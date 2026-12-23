import ChromaSDRCore
import CryptoKit
import Foundation

public enum WAVIQError: LocalizedError, Equatable, Sendable {
    case invalidMetadata(String)
    case invalidHeader(String)
    case invalidDataset(String)
    case io(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidMetadata(message): "The WAV-IQ metadata is invalid: \(message)"
        case let .invalidHeader(message): "The WAV-IQ header is invalid: \(message)"
        case let .invalidDataset(message): "The WAV-IQ dataset is invalid: \(message)"
        case let .io(message): message
        }
    }
}

public enum WAVIQSampleFormat: String, Codable, Sendable {
    case pcm16
    case float32

    public var sigMFFormat: SigMFSampleFormat {
        switch self {
        case .pcm16: .ci16_le
        case .float32: .cf32_le
        }
    }

    public var wavFormatTag: UInt16 {
        switch self {
        case .pcm16: 1
        case .float32: 3
        }
    }

    public var bitsPerSample: UInt16 {
        switch self {
        case .pcm16: 16
        case .float32: 32
        }
    }

    public var bytesPerFrame: Int { sigMFFormat.bytesPerFrame }
}

public struct WAVIQSidecar: Codable, Sendable {
    public let format: String
    public let channelLayout: String
    public let sampleFormat: WAVIQSampleFormat
    public let recording: IQRecordingMetadata
}

package protocol IQDatasetReading: AnyObject {
    var recordingMetadata: IQRecordingMetadata { get }
    var firstSampleIndex: UInt64? { get }
    var bytesPerFrame: Int { get }
    var datasetByteCount: Int { get }
    func seek(frameOffset: Int) throws
    func read(frameCount: Int) throws -> (data: Data, samples: [Float])
    func close()
}

package final class WAVIQWriter {
    private let handle: FileHandle
    private let format: WAVIQSampleFormat

    package init(handle: FileHandle, sampleRate: Double, format: WAVIQSampleFormat) throws {
        self.handle = handle
        self.format = format
        guard sampleRate <= Double(UInt32.max), sampleRate.rounded() == sampleRate else {
            throw WAVIQError.invalidHeader("The sample rate must be a positive 32-bit integer.")
        }
        let rate = UInt32(sampleRate)
        let blockAlign = UInt16(format.bitsPerSample / 8 * 2)
        guard rate <= UInt32.max / UInt32(blockAlign) else {
            throw WAVIQError.invalidHeader("The WAV byte rate exceeds the 32-bit limit.")
        }
        var header = Data("RIFF".utf8)
        header.append(littleEndian: UInt32(36))
        header.append(contentsOf: "WAVEfmt ".utf8)
        header.append(littleEndian: UInt32(16))
        header.append(littleEndian: format.wavFormatTag)
        header.append(littleEndian: UInt16(2))
        header.append(littleEndian: rate)
        header.append(littleEndian: rate * UInt32(blockAlign))
        header.append(littleEndian: blockAlign)
        header.append(littleEndian: format.bitsPerSample)
        header.append(contentsOf: "data".utf8)
        header.append(littleEndian: UInt32(0))
        try handle.write(contentsOf: header)
    }

    package func encode(_ samples: [Float]) -> Data {
        IQSampleCodec.encode(samples, as: format.sigMFFormat, legacyScale: true)
    }

    package static func maximumFrameCount(format: WAVIQSampleFormat, riffLimit: UInt32) -> Int {
        max(0, Int(riffLimit) - 36) / format.bytesPerFrame
    }

    package static func riffSize(fileByteCount: UInt64) throws -> UInt32 {
        // The outer RIFF size includes the format and data chunk headers.
        guard fileByteCount >= 44, let size = UInt32(exactly: fileByteCount - 8) else {
            throw WAVIQError.invalidDataset("The recording exceeds the WAV 32-bit size limit.")
        }
        return size
    }

    package func finish() throws {
        let end = try handle.seekToEnd()
        let size = try Self.riffSize(fileByteCount: end)
        try handle.seek(toOffset: 4)
        var riffSize = Data()
        riffSize.append(littleEndian: size)
        try handle.write(contentsOf: riffSize)
        try handle.seek(toOffset: 40)
        var dataSize = Data()
        dataSize.append(littleEndian: UInt32(end - 44))
        try handle.write(contentsOf: dataSize)
        try handle.seek(toOffset: end)
    }
}

public final class WAVIQReader: IQDatasetReading {
    public let metadata: IQRecordingMetadata
    public let sidecar: WAVIQSidecar
    public let dataOffset: UInt64
    public let datasetByteCount: Int
    public var recordingMetadata: IQRecordingMetadata { metadata }
    package var firstSampleIndex: UInt64? { nil }
    public var bytesPerFrame: Int { Int(sidecar.sampleFormat.sigMFFormat.bytesPerFrame) }
    private let handle: FileHandle
    private var frameOffset = 0

    public init(dataFileURL: URL, metadataFileURL: URL? = nil) throws {
        let metaURL = metadataFileURL ?? dataFileURL.deletingPathExtension().appendingPathExtension("json")
        let supplied = metadataFileURL != nil || FileManager.default.fileExists(atPath: metaURL.path)
            ? try Self.readSidecar(metaURL) : nil
        handle = try FileHandle(forReadingFrom: dataFileURL)
        do {
            let (offset, byteCount, format, sampleRate, embedded) = try Self.parseHeader(handle)
            guard let description = supplied ?? embedded else {
                throw WAVIQError.invalidMetadata("Expected a WAV-IQ JSON sidecar or an SDRangel auxi header.")
            }
            let saved = description.recording
            guard format == description.sampleFormat else {
                throw WAVIQError.invalidHeader("The WAV encoding does not match the sidecar sampleFormat.")
            }
            guard sampleRate == saved.sampleRate else {
                throw WAVIQError.invalidHeader("The WAV sample rate does not match the sidecar.")
            }
            if let embedded, embedded.recording.centerFrequency != saved.centerFrequency {
                throw WAVIQError.invalidMetadata("The auxi center frequency does not match the sidecar.")
            }
            let (expectedBytes, overflow) = saved.frameCount.multipliedReportingOverflow(by: format.bytesPerFrame)
            guard !overflow, byteCount == expectedBytes else {
                throw WAVIQError.invalidDataset("The WAV data size does not match the sidecar frame count.")
            }
            sidecar = description
            dataOffset = offset
            datasetByteCount = byteCount
            metadata = saved
        } catch {
            try? handle.close()
            throw error
        }
    }

    private static func readSidecar(_ metaURL: URL) throws -> WAVIQSidecar {
        let metaData: Data
        do {
            metaData = try IQMetadataFile.read(metaURL)
        } catch {
            throw WAVIQError.invalidMetadata("Could not read \(metaURL.lastPathComponent): \(error.localizedDescription)")
        }
        let sidecar: WAVIQSidecar
        do {
            sidecar = try JSONDecoder().decode(WAVIQSidecar.self, from: metaData)
        } catch {
            throw WAVIQError.invalidMetadata(error.localizedDescription)
        }
        guard sidecar.format == "wav-iq", sidecar.channelLayout == "interleaved-iq" else {
            throw WAVIQError.invalidMetadata("The sidecar must identify wav-iq with interleaved-iq channels.")
        }
        let saved = sidecar.recording
        guard saved.sampleRate.isFinite, saved.sampleRate > 0,
              saved.centerFrequency.isFinite, saved.centerFrequency >= 0,
              saved.frameCount >= 0, saved.durationSeconds.isFinite, saved.durationSeconds >= 0 else {
            throw WAVIQError.invalidMetadata("Invalid recording values.")
        }
        if let digest = saved.sha256, digest.count != SHA256.byteCount {
            throw WAVIQError.invalidMetadata("Invalid SHA-256 digest length.")
        }
        guard saved.hasValidGapOffsets else {
            throw WAVIQError.invalidMetadata("Invalid sample gap offsets.")
        }
        let expectedDuration = Double(saved.frameCount) / saved.sampleRate
        guard expectedDuration.isFinite, (saved.discontinuities ?? 0) >= 0,
              abs(saved.durationSeconds - expectedDuration) <= max(1e-9, expectedDuration * 1e-9) else {
            throw WAVIQError.invalidMetadata("The duration does not match the frame count.")
        }
        return sidecar
    }

    deinit { try? handle.close() }

    public func seek(frameOffset: Int) throws {
        guard (0...metadata.frameCount).contains(frameOffset) else {
            throw WAVIQError.invalidDataset("The frame offset is outside the recording.")
        }
        try handle.seek(toOffset: dataOffset + UInt64(frameOffset * bytesPerFrame))
        self.frameOffset = frameOffset
    }

    public func read(frameCount: Int) throws -> (data: Data, samples: [Float]) {
        guard frameCount > 0 else { throw WAVIQError.invalidDataset("The chunk size must be positive.") }
        guard frameCount <= metadata.frameCount - frameOffset else {
            throw WAVIQError.invalidDataset("The requested chunk is outside the recording.")
        }
        let (byteCount, overflow) = frameCount.multipliedReportingOverflow(by: bytesPerFrame)
        guard !overflow else { throw WAVIQError.invalidDataset("The requested chunk is too large.") }
        var data = Data(capacity: byteCount)
        while data.count < byteCount {
            guard let bytes = try handle.read(upToCount: byteCount - data.count), !bytes.isEmpty else {
                throw WAVIQError.invalidDataset("The WAV ended before the expected number of samples.")
            }
            data.append(bytes)
        }
        frameOffset += frameCount
        return (data, IQSampleCodec.decode(data, as: sidecar.sampleFormat.sigMFFormat, legacyScale: true))
    }

    public func close() { try? handle.close() }

    // Inspect chunk identifiers before audio playback, even for unsupported I/Q encodings.
    static func hasAuxiliaryChunk(_ url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var found = false
        try visitChunks(handle) { id, _, _ in
            if id == "auxi" { found = true }
        }
        return found
    }

    private static func visitChunks(_ handle: FileHandle, _ visit: (String, UInt64, UInt64) throws -> Void) throws {
        let header = try readExactly(handle, count: 12)
        guard String(decoding: header[0..<4], as: UTF8.self) == "RIFF",
              String(decoding: header[8..<12], as: UTF8.self) == "WAVE" else {
            throw WAVIQError.invalidHeader("Expected a little-endian RIFF/WAVE file.")
        }
        let fileSize = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        let riffEnd = UInt64(header.uInt32(at: 4)) + 8
        guard riffEnd <= fileSize else {
            throw WAVIQError.invalidHeader("The RIFF size exceeds the file size.")
        }
        var offset: UInt64 = 12
        var chunkCount = 0
        while offset + 8 <= riffEnd {
            chunkCount += 1
            guard chunkCount <= 4_096 else { throw WAVIQError.invalidHeader("Too many WAV chunks.") }
            try handle.seek(toOffset: offset)
            let chunk = try readExactly(handle, count: 8)
            let size = UInt64(chunk.uInt32(at: 4))
            let payload = offset + 8
            guard payload + size <= riffEnd else {
                throw WAVIQError.invalidHeader("A chunk extends past the RIFF boundary.")
            }
            try visit(String(decoding: chunk[0..<4], as: UTF8.self), payload, size)
            offset = payload + size + (size % 2)
        }
    }

    private static func parseHeader(_ handle: FileHandle) throws -> (UInt64, Int, WAVIQSampleFormat, Double, WAVIQSidecar?) {
        var format: WAVIQSampleFormat?
        var sampleRate: Double?
        var dataRange: (offset: UInt64, count: Int)?
        var auxiliary: Data?
        try visitChunks(handle) { id, payload, size in
            if id == "fmt " {
                guard size >= 16, dataRange == nil else {
                    throw WAVIQError.invalidHeader("Invalid fmt chunk.")
                }
                let fields = try readExactly(handle, count: 16)
                let tag = fields.uInt16(at: 0)
                let channels = fields.uInt16(at: 2)
                let rate = fields.uInt32(at: 4)
                let byteRate = fields.uInt32(at: 8)
                let blockAlign = fields.uInt16(at: 12)
                let bits = fields.uInt16(at: 14)
                let resolved: WAVIQSampleFormat
                switch tag {
                case 1:
                    guard bits == 16 else { throw WAVIQError.invalidHeader("PCM WAV-IQ must use 16-bit samples.") }
                    resolved = .pcm16
                case 3:
                    guard bits == 32 else { throw WAVIQError.invalidHeader("Float WAV-IQ must use 32-bit samples.") }
                    resolved = .float32
                default:
                    throw WAVIQError.invalidHeader("Unsupported WAV encoding tag \(tag).")
                }
                guard channels == 2, rate > 0,
                      blockAlign == UInt16(resolved.bitsPerSample / 8 * 2),
                      UInt32(blockAlign) > 0, byteRate % UInt32(blockAlign) == 0,
                      byteRate / UInt32(blockAlign) == rate else {
                    throw WAVIQError.invalidHeader("Expected stereo interleaved I/Q with consistent rates and alignment.")
                }
                guard format == nil else { throw WAVIQError.invalidHeader("Duplicate fmt chunk.") }
                format = resolved
                sampleRate = Double(rate)
            } else if id == "auxi" {
                guard auxiliary == nil, size == 164 else {
                    throw WAVIQError.invalidHeader("Expected one 164-byte SDRangel auxi chunk.")
                }
                auxiliary = try readExactly(handle, count: 40)
            } else if id == "data" {
                guard let format, dataRange == nil else {
                    throw WAVIQError.invalidHeader("The data chunk must follow one fmt chunk.")
                }
                guard size % UInt64(format.bytesPerFrame) == 0 else {
                    throw WAVIQError.invalidHeader("The data chunk ends with an incomplete complex frame.")
                }
                dataRange = (payload, Int(size))
            }
        }
        guard let format, let sampleRate, let dataRange else {
            throw WAVIQError.invalidHeader("Missing fmt or data chunk.")
        }
        try handle.seek(toOffset: dataRange.offset)
        let embedded = try auxiliary.map {
            try auxiliaryMetadata($0, format: format, sampleRate: sampleRate, frames: dataRange.count / format.bytesPerFrame)
        }
        return (dataRange.offset, dataRange.count, format, sampleRate, embedded)
    }

    private static func auxiliaryMetadata(
        _ fields: Data, format: WAVIQSampleFormat, sampleRate: Double, frames: Int
    ) throws -> WAVIQSidecar {
        // SDRangel stores two 16-byte SYSTEMTIMEs in local time, then center Hz and sample rate.
        let center = Double(fields.uInt32(at: 32))
        guard center > 0, Double(fields.uInt32(at: 36)) == sampleRate else {
            throw WAVIQError.invalidMetadata("Invalid auxi center frequency or conflicting sample rate.")
        }
        let date = DateComponents(
            year: Int(fields.uInt16(at: 0)), month: Int(fields.uInt16(at: 2)), day: Int(fields.uInt16(at: 6)),
            hour: Int(fields.uInt16(at: 8)), minute: Int(fields.uInt16(at: 10)), second: Int(fields.uInt16(at: 12))
        )
        let milliseconds = fields.uInt16(at: 14)
        let calendar = Calendar(identifier: .gregorian)
        guard milliseconds < 1_000, date.isValidDate(in: calendar), let start = calendar.date(from: date) else {
            throw WAVIQError.invalidMetadata("Invalid auxi recording start time.")
        }
        let recording = IQRecordingMetadata(
            id: UUID(), sampleRate: sampleRate, centerFrequency: center, frameCount: frames,
            durationSeconds: Double(frames) / sampleRate, createdAt: start.addingTimeInterval(Double(milliseconds) / 1_000)
        )
        return WAVIQSidecar(format: "wav-iq", channelLayout: "interleaved-iq", sampleFormat: format, recording: recording)
    }

    private static func readExactly(_ handle: FileHandle, count: Int) throws -> Data {
        var data = Data(capacity: count)
        while data.count < count {
            guard let bytes = try handle.read(upToCount: count - data.count), !bytes.isEmpty else {
                throw WAVIQError.invalidHeader("The file ended inside a header chunk.")
            }
            data.append(bytes)
        }
        return data
    }

    package static func writeSidecar(_ metadata: IQRecordingMetadata, sampleFormat: WAVIQSampleFormat, to url: URL) throws {
        let sidecar = WAVIQSidecar(format: "wav-iq", channelLayout: "interleaved-iq", sampleFormat: sampleFormat, recording: metadata)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(sidecar).write(to: url, options: .withoutOverwriting)
    }
}

private extension Data {
    init(littleEndian value: UInt16) {
        self = Data([UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8)])
    }

    init(littleEndian value: UInt32) {
        self = Data(stride(from: 0, to: 32, by: 8).map { UInt8(truncatingIfNeeded: value >> $0) })
    }

    mutating func append(littleEndian value: UInt16) { append(contentsOf: [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8)]) }
    mutating func append(littleEndian value: UInt32) { append(contentsOf: stride(from: 0, to: 32, by: 8).map { UInt8(truncatingIfNeeded: value >> $0) }) }
    func uInt16(at index: Int) -> UInt16 { UInt16(self[index]) | (UInt16(self[index + 1]) << 8) }
    func uInt32(at index: Int) -> UInt32 {
        UInt32(self[index]) | (UInt32(self[index + 1]) << 8) | (UInt32(self[index + 2]) << 16) | (UInt32(self[index + 3]) << 24)
    }
}
