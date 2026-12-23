import ChromaSDRCore
import CryptoKit
import Foundation

public enum SigMFError: LocalizedError, Equatable, Sendable {
    case invalidMetadata(String)
    case invalidDataset(String)
    case io(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidMetadata(message): "The SigMF metadata is invalid: \(message)"
        case let .invalidDataset(message): "The SigMF dataset is invalid: \(message)"
        case let .io(message): message
        }
    }
}

public enum SigMFSampleFormat: String, Codable, Sendable {
    case ci8_le = "ci8"
    case ci16_le
    case cf32_le

    public var bytesPerFrame: Int {
        switch self {
        case .ci8_le: 2
        case .ci16_le: 4
        case .cf32_le: 8
        }
    }
}

public struct SigMFMetadata: Codable, Sendable, Equatable {
    public let version: String
    public let datatype: SigMFSampleFormat
    public let sampleRate: Double
    public let frequency: Double
    public let description: String

    var sha512: String?
    var createdAt: Date?
    var firstSampleIndex: UInt64?
    private(set) var legacy = false

    public init(
        version: String = "1.2.6",
        datatype: SigMFSampleFormat,
        sampleRate: Double,
        frequency: Double,
        description: String = "ChromaSDR I/Q recording"
    ) {
        self.version = version
        self.datatype = datatype
        self.sampleRate = sampleRate
        self.frequency = frequency
        self.description = description
    }

    private enum Key: String, CodingKey {
        case global, captures, annotations
        case version = "core:version"
        case datatype = "core:datatype"
        case sampleRate = "core:sample_rate"
        case frequency = "core:frequency"
        case description = "core:description"
        case oldDescription = "description"
        case sha512 = "core:sha512"
        case datetime = "core:datetime"
        case sampleStart = "core:sample_start"
        case globalIndex = "core:global_index"
        case numChannels = "core:num_channels"
        case offset = "core:offset"
        case headerBytes = "core:header_bytes"
        case trailingBytes = "core:trailing_bytes"
        case dataset = "core:dataset"
        case metadataOnly = "core:metadata_only"
        case extensions = "core:extensions"
    }

    private struct Extension: Decodable { let optional: Bool }

    public init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: Key.self)
        // Older ChromaSDR recordings used flat metadata and a raw .sigmf file.
        legacy = !root.contains(.global) && !root.contains(.captures) && !root.contains(.annotations)
        let global = legacy ? root : try root.nestedContainer(keyedBy: Key.self, forKey: .global)
        version = try global.decode(String.self, forKey: .version)
        let type = try global.decode(String.self, forKey: .datatype)
        guard let format = SigMFSampleFormat(rawValue: legacy && type == "ci8_le" ? "ci8" : type) else {
            throw SigMFError.invalidMetadata("Expected ci8, ci16_le or cf32_le.")
        }
        datatype = format
        sampleRate = try global.decode(Double.self, forKey: .sampleRate)
        description = try global.decodeIfPresent(String.self, forKey: legacy ? .oldDescription : .description) ?? ""
        if legacy {
            frequency = try global.decode(Double.self, forKey: .frequency)
        } else {
            guard !global.contains(.dataset),
                  try global.decodeIfPresent(Bool.self, forKey: .metadataOnly) != true,
                  try global.decodeIfPresent(Int.self, forKey: .numChannels) ?? 1 == 1,
                  try global.decodeIfPresent(Int.self, forKey: .trailingBytes) ?? 0 == 0 else {
                throw SigMFError.invalidMetadata("Expected a single-channel .sigmf-data recording.")
            }
            let extensions = try global.decodeIfPresent([Extension].self, forKey: .extensions) ?? []
            guard extensions.allSatisfy(\.optional) else {
                throw SigMFError.invalidMetadata("This recording requires an unsupported extension.")
            }
            _ = try root.nestedUnkeyedContainer(forKey: .annotations)
            var captures = try root.nestedUnkeyedContainer(forKey: .captures)
            guard captures.count == 1 else {
                throw SigMFError.invalidMetadata("Playback requires one capture with a center frequency.")
            }
            let capture = try captures.nestedContainer(keyedBy: Key.self)
            let offset = try global.decodeIfPresent(UInt64.self, forKey: .offset)
            guard (offset ?? 0) <= Int64.max, try capture.decode(UInt64.self, forKey: .sampleStart) == (offset ?? 0),
                  try capture.decodeIfPresent(Int.self, forKey: .headerBytes) ?? 0 == 0 else {
                throw SigMFError.invalidMetadata("The capture must start at the first sample without a header.")
            }
            firstSampleIndex = try capture.decodeIfPresent(UInt64.self, forKey: .globalIndex) ?? offset
            frequency = try capture.decode(Double.self, forKey: .frequency)
            if let timestamp = try capture.decodeIfPresent(String.self, forKey: .datetime) {
                let style = Date.ISO8601FormatStyle(includingFractionalSeconds: timestamp.contains("."))
                guard timestamp.hasSuffix("Z"), let date = try? style.parse(timestamp) else {
                    throw SigMFError.invalidMetadata("Expected a UTC core:datetime.")
                }
                createdAt = date
            }
            if global.contains(.sha512) {
                sha512 = try global.decode(String.self, forKey: .sha512).lowercased()
            }
        }
        try validate()
    }

    private func validate() throws {
        guard version.wholeMatch(of: /1\.[0-2]\.[0-9]+/) != nil, !legacy || version == "1.0.0" else {
            throw SigMFError.invalidMetadata("Unsupported SigMF version \(version).")
        }
        guard sampleRate > 0, sampleRate <= 1e12, (0...1e12).contains(frequency) else {
            throw SigMFError.invalidMetadata("Invalid sample rate or center frequency.")
        }
        if let firstSampleIndex, firstSampleIndex > Int64.max {
            throw SigMFError.invalidMetadata("The first sample index exceeds the supported range.")
        }
        if let sha512, sha512.wholeMatch(of: /[a-f0-9]{128}/) == nil {
            throw SigMFError.invalidMetadata("Invalid core:sha512 digest.")
        }
    }

    public func encode(to encoder: Encoder) throws {
        try validate()
        var root = encoder.container(keyedBy: Key.self)
        var global = root.nestedContainer(keyedBy: Key.self, forKey: .global)
        try global.encode(version, forKey: .version)
        try global.encode(datatype, forKey: .datatype)
        try global.encode(sampleRate, forKey: .sampleRate)
        try global.encode(description, forKey: .description)
        try global.encodeIfPresent(sha512, forKey: .sha512)
        var captures = root.nestedUnkeyedContainer(forKey: .captures)
        var capture = captures.nestedContainer(keyedBy: Key.self)
        try capture.encode(0, forKey: .sampleStart)
        try capture.encode(frequency, forKey: .frequency)
        try capture.encodeIfPresent(firstSampleIndex, forKey: .globalIndex)
        if let createdAt {
            try capture.encode(createdAt.ISO8601Format(.init(includingFractionalSeconds: true)), forKey: .datetime)
        }
        try root.encode([String](), forKey: .annotations)
    }

    public static func decode(_ data: Data) throws -> SigMFMetadata {
        do {
            return try JSONDecoder().decode(Self.self, from: data)
        } catch let error as SigMFError {
            throw error
        } catch {
            throw SigMFError.invalidMetadata("Missing or malformed SigMF fields.")
        }
    }
}

extension SHA512 {
    func datasetDigest() -> String {
        finalize().map { String(format: "%02x", $0) }.joined()
    }
}

package enum IQMetadataFile {
    static let maximumByteCount = 4 * 1024 * 1024

    package static func read(_ url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while true {
            guard let chunk = try handle.read(upToCount: 65_536) else { break }
            if chunk.isEmpty { break }
            guard data.count <= maximumByteCount - chunk.count else {
                throw NSError(domain: "ChromaSDR", code: 1, userInfo: [NSLocalizedDescriptionKey: "Metadata exceeds the 4 MiB limit."])
            }
            data.append(chunk)
        }
        return data
    }
}

package enum IQSampleCodec {
    // The reference SigMF reader scales by 2^(bits-1). WAV-IQ and the old flat format use the positive maximum.
    static func encode(_ samples: [Float], as format: SigMFSampleFormat, legacyScale: Bool = false) -> Data {
        var data = Data()
        data.reserveCapacity(samples.count * (format.bytesPerFrame / 2))
        switch format {
        case .ci8_le:
            for sample in samples {
                let value = Int8(clamping: lround(Double(min(max(sample, -1), 1)) * (legacyScale ? 127 : 128)))
                data.append(UInt8(bitPattern: value))
            }
        case .ci16_le:
            for sample in samples {
                let value = Int16(clamping: lround(Double(min(max(sample, -1), 1)) * (legacyScale ? 32_767 : 32_768)))
                let bits = UInt16(bitPattern: value).littleEndian
                data.append(UInt8(truncatingIfNeeded: bits))
                data.append(UInt8(truncatingIfNeeded: bits >> 8))
            }
        case .cf32_le:
            for sample in samples {
                let bits = sample.bitPattern.littleEndian
                for shift in stride(from: 0, to: 32, by: 8) {
                    data.append(UInt8(truncatingIfNeeded: bits >> shift))
                }
            }
        }
        return data
    }

    static func decode(_ data: Data, as format: SigMFSampleFormat, legacyScale: Bool = false) -> [Float] {
        var samples = [Float]()
        samples.reserveCapacity(data.count / (format.bytesPerFrame / 2))
        switch format {
        case .ci8_le:
            for byte in data {
                samples.append(Float(Int8(bitPattern: byte)) / (legacyScale ? 127 : 128))
            }
        case .ci16_le:
            var index = 0
            while index + 1 < data.count {
                let bits = UInt16(data[index]) | (UInt16(data[index + 1]) << 8)
                samples.append(Float(Int16(bitPattern: bits)) / (legacyScale ? 32_767 : 32_768))
                index += 2
            }
        case .cf32_le:
            var index = 0
            while index + 3 < data.count {
                let bits = UInt32(data[index]) | (UInt32(data[index + 1]) << 8)
                    | (UInt32(data[index + 2]) << 16) | (UInt32(data[index + 3]) << 24)
                samples.append(Float(bitPattern: bits))
                index += 4
            }
        }
        return samples
    }
}

/// Pull-based reader; the dataset is read only in caller-sized complex-frame chunks.
public final class SigMFReader: IQDatasetReading {
    public let metadata: SigMFMetadata
    package var firstSampleIndex: UInt64? { metadata.firstSampleIndex }
    public let recordingMetadata: IQRecordingMetadata
    public let dataOffset: UInt64
    public let datasetByteCount: Int
    public var bytesPerFrame: Int { metadata.datatype.bytesPerFrame }
    private let handle: FileHandle
    private var offset = 0
    private var hash: SHA512?

    public init(dataFileURL: URL, metadataFileURL: URL? = nil) throws {
        let ext = dataFileURL.pathExtension.lowercased()
        let base = dataFileURL.deletingPathExtension()
        let metaURL: URL
        switch ext {
        case "sigmf-meta": metaURL = dataFileURL
        case "sigmf-data": metaURL = metadataFileURL ?? base.appendingPathExtension("sigmf-meta")
        default: metaURL = metadataFileURL ?? dataFileURL.appendingPathExtension("sigmf-meta")
        }
        let data: Data
        do {
            data = try IQMetadataFile.read(metaURL)
        } catch {
            if ext == "sigmf", !FileManager.default.fileExists(atPath: metaURL.path) {
                throw SigMFError.invalidMetadata("Legacy .sigmf files need their .sigmf.sigmf-meta sidecar. Extract SigMF archives before opening a pair.")
            }
            throw SigMFError.invalidMetadata("Could not read \(metaURL.lastPathComponent): \(error.localizedDescription)")
        }
        metadata = try SigMFMetadata.decode(data)
        let dataFileURL = ext == "sigmf-meta"
            ? (metadata.legacy ? base : base.appendingPathExtension("sigmf-data"))
            : dataFileURL
        guard dataFileURL.pathExtension.lowercased() == (metadata.legacy ? "sigmf" : "sigmf-data") else {
            throw SigMFError.invalidDataset("The filename does not match the SigMF metadata format.")
        }
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: dataFileURL.path)
        } catch {
            throw SigMFError.invalidDataset("Could not read \(dataFileURL.lastPathComponent). \(error.localizedDescription)")
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber else {
            throw SigMFError.invalidDataset("The dataset is not a regular file.")
        }
        let (frames, remainder) = size.uint64Value.quotientAndRemainder(dividingBy: UInt64(metadata.datatype.bytesPerFrame))
        guard remainder == 0 else {
            throw SigMFError.invalidDataset("The dataset ends with an incomplete complex frame.")
        }
        guard let byteCount = Int(exactly: size.uint64Value) else {
            throw SigMFError.invalidDataset("The dataset is too large.")
        }
        let frameCount = Int(frames)
        if let expected = metadata.sha512 {
            hash = SHA512()
            if frameCount == 0, hash?.datasetDigest() != expected {
                throw SigMFError.invalidDataset("SHA-512 checksum mismatch.")
            }
        }
        let durationSeconds = Double(frameCount) / metadata.sampleRate
        guard durationSeconds.isFinite else {
            throw SigMFError.invalidMetadata("The recording duration is outside the supported range.")
        }
        recordingMetadata = IQRecordingMetadata(
            id: UUID(),
            sampleRate: metadata.sampleRate,
            centerFrequency: metadata.frequency,
            frameCount: frameCount,
            durationSeconds: durationSeconds,
            createdAt: metadata.createdAt ?? attributes[.creationDate] as? Date ?? Date()
        )
        datasetByteCount = byteCount
        dataOffset = 0
        handle = try FileHandle(forReadingFrom: dataFileURL)
    }

    deinit { try? handle.close() }

    public func seek(frameOffset: Int) throws {
        guard (0...recordingMetadata.frameCount).contains(frameOffset) else {
            throw SigMFError.invalidDataset("The frame offset is outside the dataset.")
        }
        try handle.seek(toOffset: UInt64(frameOffset) * UInt64(bytesPerFrame))
        offset = frameOffset
        hash = frameOffset == 0 && metadata.sha512 != nil ? SHA512() : nil
    }

    public func read(frameCount: Int) throws -> (data: Data, samples: [Float]) {
        guard frameCount > 0, frameCount <= recordingMetadata.frameCount - offset else {
            throw SigMFError.invalidDataset("The requested chunk is outside the dataset.")
        }
        let (byteCount, overflow) = frameCount.multipliedReportingOverflow(by: bytesPerFrame)
        guard !overflow else { throw SigMFError.invalidDataset("The requested chunk is too large.") }
        var data = Data(capacity: byteCount)
        while data.count < byteCount {
            guard let bytes = try handle.read(upToCount: byteCount - data.count), !bytes.isEmpty else {
                throw SigMFError.invalidDataset("The dataset ended before the expected number of samples.")
            }
            data.append(bytes)
        }
        offset += frameCount
        hash?.update(data: data)
        if offset == recordingMetadata.frameCount, let hash, hash.datasetDigest() != metadata.sha512 {
            throw SigMFError.invalidDataset("SHA-512 checksum mismatch.")
        }
        return (data, IQSampleCodec.decode(data, as: metadata.datatype, legacyScale: metadata.legacy))
    }

    public func close() { try? handle.close() }

    public static func metadataData(_ metadata: SigMFMetadata) throws -> Data {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            return try encoder.encode(metadata)
        } catch let error as SigMFError {
            throw error
        } catch {
            throw SigMFError.invalidMetadata(error.localizedDescription)
        }
    }
}
