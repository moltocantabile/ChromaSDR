import ChromaSDRCore
import Foundation
import CryptoKit

public struct IQRecordingMetadata: Codable, Hashable, Sendable {
    static let maximumGapCount = 4_096

    public let id: UUID
    public let sampleRate: Double
    public let centerFrequency: Double
    public let frameCount: Int
    public let durationSeconds: Double
    public let createdAt: Date
    public let droppedSamples: UInt64?
    public let discontinuities: Int?
    public let gapOffsets: [Int]?
    public let sha256: Data?
    public let deviceID: String?
    public let configurationAtStart: ReceiverConfiguration?

    var hasValidGapOffsets: Bool {
        guard let gaps = gapOffsets else { return true }
        return gaps.count <= Self.maximumGapCount
            && gaps.allSatisfy { $0 > 0 && $0 < frameCount }
            && zip(gaps, gaps.dropFirst()).allSatisfy(<)
    }

    public init(
        id: UUID,
        sampleRate: Double,
        centerFrequency: Double,
        frameCount: Int,
        durationSeconds: Double,
        createdAt: Date,
        droppedSamples: UInt64? = nil,
        discontinuities: Int? = nil,
        gapOffsets: [Int]? = nil,
        sha256: Data? = nil,
        deviceID: String? = nil,
        configurationAtStart: ReceiverConfiguration? = nil
    ) {
        self.id = id
        self.sampleRate = sampleRate
        self.centerFrequency = centerFrequency
        self.frameCount = frameCount
        self.durationSeconds = durationSeconds
        self.createdAt = createdAt
        self.droppedSamples = droppedSamples
        self.discontinuities = discontinuities
        self.gapOffsets = gapOffsets
        self.sha256 = sha256
        self.deviceID = deviceID
        self.configurationAtStart = configurationAtStart
    }
}

public struct IQRecording: Sendable {
    public let metadata: IQRecordingMetadata
    public let samples: [Float]
    let firstSampleIndex: UInt64?

    public var buffer: IQBuffer {
        IQBuffer(
            samples: samples,
            sampleRate: metadata.sampleRate,
            centerFrequency: metadata.centerFrequency,
            firstSampleIndex: firstSampleIndex
        )
    }
}

public enum IQRecorderError: LocalizedError, Equatable, Sendable {
    case alreadyRecording
    case notRecording
    case missingConfiguration
    case invalidBuffer(String)
    case configurationMismatch
    case invalidMetadata(String)

    public var errorDescription: String? {
        switch self {
        case .alreadyRecording:
            "An I/Q recording is already active."
        case .notRecording:
            "No I/Q recording is active."
        case .missingConfiguration:
            "Append an I/Q buffer before stopping the recording."
        case let .invalidBuffer(message):
            message
        case .configurationMismatch:
            "The I/Q buffer does not match the active recording's sample rate and center frequency."
        case let .invalidMetadata(message):
            "The recording metadata is invalid: \(message)"
        }
    }
}

public enum IQRecordingFormat: String, Codable, Sendable {
    case iq
    case sigmf
    case wavIQ

    public var pathExtension: String {
        switch self {
        case .iq: "iq"
        case .sigmf: "sigmf-data"
        case .wavIQ: "wav"
        }
    }
}

public actor IQRecorder {
    private let directoryURL: URL
    private var fileHandle: FileHandle?
    private var temporaryURL: URL?
    private var recordingID: UUID?
    private var sampleRate: Double?
    private var centerFrequency: Double?
    private var createdAt = Date()
    private var frameCount = 0
    private var continuity = IQContinuity()
    private var indexed = true
    private var hash = SHA256()
    private var sigMFHash: SHA512?
    private var firstSampleIndex: UInt64?
    private var deviceID: String?
    private var configurationAtStart: ReceiverConfiguration?
    private var gapOffsets = [Int]()
    private var pendingGap = false
    private var format: IQRecordingFormat = .iq
    private var wavSampleFormat: WAVIQSampleFormat = .float32
    private var sigMFSampleFormat: SigMFSampleFormat = .cf32_le
    private var wavWriter: WAVIQWriter?

    public init(directoryURL: URL? = nil) {
        if let directoryURL {
            self.directoryURL = directoryURL
        } else if let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first {
            self.directoryURL = applicationSupport
                .appendingPathComponent("ChromaSDR/Recordings", isDirectory: true)
        } else {
            self.directoryURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("ChromaSDR/Recordings", isDirectory: true)
        }
    }

    public func start(
        format: IQRecordingFormat = .iq,
        wavSampleFormat: WAVIQSampleFormat = .float32,
        sigMFSampleFormat: SigMFSampleFormat = .cf32_le,
        deviceID: String? = nil,
        configuration: ReceiverConfiguration? = nil
    ) throws -> URL {
        guard fileHandle == nil else { throw IQRecorderError.alreadyRecording }
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let id = UUID()
        let finalURL = directoryURL.appendingPathComponent("ChromaSDR-\(id.uuidString).\(format.pathExtension)")
        let partialURL = finalURL.appendingPathExtension("partial")
        guard FileManager.default.createFile(atPath: partialURL.path, contents: nil) else {
            throw SDRError.io("Could not create the I/Q recording file.")
        }
        let handle = try FileHandle(forWritingTo: partialURL)
        fileHandle = handle
        temporaryURL = partialURL
        recordingID = id
        self.deviceID = deviceID
        configurationAtStart = configuration
        self.format = format
        self.wavSampleFormat = wavSampleFormat
        self.sigMFSampleFormat = sigMFSampleFormat
        wavWriter = nil
        sampleRate = nil
        centerFrequency = nil
        createdAt = Date()
        frameCount = 0
        continuity = IQContinuity()
        indexed = true
        hash = SHA256()
        sigMFHash = format == .sigmf ? SHA512() : nil
        firstSampleIndex = nil
        gapOffsets.removeAll(keepingCapacity: true)
        pendingGap = false
        return finalURL
    }

    public func append(_ buffer: IQBuffer) throws {
        try append(buffer, wavRIFFLimit: .max)
    }

    // A smaller RIFF ceiling exercises the same finalization path with a short recording.
    package func append(_ buffer: IQBuffer, wavRIFFLimit: UInt32) throws {
        guard let fileHandle else { throw IQRecorderError.notRecording }
        guard buffer.samples.count.isMultiple(of: 2) else {
            throw IQRecorderError.invalidBuffer("I/Q samples must contain interleaved real and imaginary pairs.")
        }
        guard buffer.sampleRate.isFinite, buffer.sampleRate > 0,
              buffer.centerFrequency.isFinite, buffer.centerFrequency >= 0 else {
            throw IQRecorderError.invalidBuffer("The I/Q sample rate or center frequency is invalid.")
        }

        if sampleRate == nil {
            sampleRate = buffer.sampleRate
            centerFrequency = buffer.centerFrequency
        } else if sampleRate != buffer.sampleRate || centerFrequency != buffer.centerFrequency {
            throw IQRecorderError.configurationMismatch
        }

        let frames = buffer.samples.count / 2
        guard frames <= Int.max - frameCount else {
            throw IQRecorderError.invalidBuffer("The recording exceeds the supported sample count.")
        }
        let encoded: Data
        switch format {
        case .iq:
            encoded = buffer.samples.withUnsafeBytes { Data($0) }
        case .sigmf:
            encoded = IQSampleCodec.encode(buffer.samples, as: sigMFSampleFormat)
        case .wavIQ:
            let maxFrames = WAVIQWriter.maximumFrameCount(format: wavSampleFormat, riffLimit: wavRIFFLimit)
            guard frames <= maxFrames - frameCount else {
                guard frameCount > 0 else {
                    cancel()
                    throw WAVIQError.invalidDataset("The first block exceeds the WAV size limit.")
                }
                // The session cancels on append errors. Publish the valid prefix before reporting the limit.
                let saved = try stop()
                throw WAVIQError.invalidDataset("WAV size limit reached. Saved \(saved.frameCount) complete frames.")
            }
            if wavWriter == nil {
                wavWriter = try WAVIQWriter(handle: fileHandle, sampleRate: buffer.sampleRate, format: wavSampleFormat)
            }
            encoded = wavWriter?.encode(buffer.samples) ?? Data()
        }
        if !encoded.isEmpty {
            try fileHandle.write(contentsOf: encoded)
            hash.update(data: encoded)
            sigMFHash?.update(data: encoded)
            if frameCount == 0 { firstSampleIndex = buffer.firstSampleIndex }
        }
        // Bound the JSON index even if a source suffers sustained overload.
        let gap = continuity.observe(buffer) || pendingGap
        pendingGap = gap && frames == 0
        if gap, frameCount > 0, frames > 0, gapOffsets.count < IQRecordingMetadata.maximumGapCount {
            gapOffsets.append(frameCount)
        }
        indexed = indexed && buffer.firstSampleIndex != nil
        frameCount += frames
    }

    public func stop() throws -> IQRecordingMetadata {
        guard let fileHandle else { throw IQRecorderError.notRecording }
        guard let sampleRate, let centerFrequency else {
            cancel()
            throw IQRecorderError.missingConfiguration
        }
        guard let temporaryURL else {
            cancel()
            throw IQRecorderError.notRecording
        }
        guard let recordingID else {
            cancel()
            throw IQRecorderError.notRecording
        }

        let metadata = IQRecordingMetadata(
            id: recordingID,
            sampleRate: sampleRate,
            centerFrequency: centerFrequency,
            frameCount: frameCount,
            durationSeconds: Double(frameCount) / sampleRate,
            createdAt: createdAt,
            droppedSamples: indexed ? continuity.droppedSamples : nil,
            discontinuities: indexed ? continuity.discontinuities : nil,
            gapOffsets: gapOffsets,
            sha256: Data(hash.finalize()),
            deviceID: deviceID,
            configurationAtStart: configurationAtStart
        )
        defer {
            self.fileHandle = nil
            resetState()
        }
        if format == .wavIQ {
            do {
                try wavWriter?.finish()
            } catch {
                try? fileHandle.close()
                throw SDRError.io("WAV-IQ could not be finalized. Samples remain at \(temporaryURL.path). \(error.localizedDescription)")
            }
        }
        try fileHandle.close()

        let finalURL = temporaryURL.deletingPathExtension()
        let metadataURL: URL
        switch format {
        case .iq, .wavIQ:
            metadataURL = finalURL.deletingPathExtension().appendingPathExtension("json")
        case .sigmf:
            metadataURL = finalURL.deletingPathExtension().appendingPathExtension("sigmf-meta")
        }
        var wroteMetadata = false
        do {
            switch format {
            case .iq:
                try writeMetadata(metadata, to: metadataURL)
            case .sigmf:
                var sigMF = SigMFMetadata(
                    datatype: sigMFSampleFormat,
                    sampleRate: metadata.sampleRate,
                    frequency: metadata.centerFrequency
                )
                sigMF.sha512 = sigMFHash?.datasetDigest()
                sigMF.createdAt = metadata.createdAt
                if indexed && continuity.discontinuities == 0 { sigMF.firstSampleIndex = firstSampleIndex }
                try SigMFReader.metadataData(sigMF).write(to: metadataURL, options: .withoutOverwriting)
            case .wavIQ:
                try WAVIQReader.writeSidecar(metadata, sampleFormat: wavSampleFormat, to: metadataURL)
            }
            wroteMetadata = true
            try FileManager.default.moveItem(at: temporaryURL, to: finalURL)
        } catch {
            if wroteMetadata { try? FileManager.default.removeItem(at: metadataURL) }
            throw SDRError.io("Capture could not be finalized. Raw samples remain at \(temporaryURL.path). \(error.localizedDescription)")
        }
        return metadata
    }

    public func cancel() {
        try? fileHandle?.close()
        fileHandle = nil
        if let temporaryURL {
            try? FileManager.default.removeItem(at: temporaryURL)
        }
        resetState()
    }

    private func resetState() {
        wavWriter = nil
        temporaryURL = nil
        recordingID = nil
        sampleRate = nil
        centerFrequency = nil
        frameCount = 0
    }

    static func interchangeReader(from dataFileURL: URL) throws -> (any IQDatasetReading)? {
        switch dataFileURL.pathExtension.lowercased() {
        case "sigmf", "sigmf-data", "sigmf-meta":
            try SigMFReader(dataFileURL: dataFileURL)
        case "wav":
            try WAVIQReader(dataFileURL: dataFileURL)
        default:
            nil
        }
    }

    public static func loadMetadata(from dataFileURL: URL) throws -> IQRecordingMetadata {
        if let reader = try interchangeReader(from: dataFileURL) { return reader.recordingMetadata }
        let metadataURL = dataFileURL.deletingPathExtension().appendingPathExtension("json")
        let metadata = try JSONDecoder().decode(IQRecordingMetadata.self, from: Data(contentsOf: metadataURL))
        guard metadata.sampleRate.isFinite, metadata.sampleRate > 0,
              metadata.centerFrequency.isFinite, metadata.centerFrequency >= 0,
              metadata.frameCount >= 0,
              metadata.durationSeconds.isFinite, metadata.durationSeconds >= 0 else {
            throw IQRecorderError.invalidMetadata("Values are outside the supported range.")
        }
        if let digest = metadata.sha256, digest.count != SHA256.byteCount {
            throw IQRecorderError.invalidMetadata("Invalid SHA-256 digest length.")
        }
        guard metadata.hasValidGapOffsets else {
            throw IQRecorderError.invalidMetadata("Invalid sample gap offsets.")
        }
        let expectedDuration = Double(metadata.frameCount) / metadata.sampleRate
        guard expectedDuration.isFinite, (metadata.discontinuities ?? 0) >= 0,
              abs(metadata.durationSeconds - expectedDuration) <= max(1e-9, expectedDuration * 1e-9) else {
            throw IQRecorderError.invalidMetadata("The duration does not match the frame count.")
        }
        return metadata
    }

    public static func load(from dataFileURL: URL) throws -> IQRecording {
        if let reader = try interchangeReader(from: dataFileURL) { return try loadInterchange(reader) }
        let metadata = try loadMetadata(from: dataFileURL)
        let bytesPerFrame = MemoryLayout<Float>.size * 2
        guard metadata.frameCount <= Int.max / bytesPerFrame else {
            throw IQRecorderError.invalidMetadata("The frame count is too large.")
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: dataFileURL.path)
        guard let size = attributes[.size] as? NSNumber,
              size.intValue == metadata.frameCount * bytesPerFrame else {
            throw IQRecorderError.invalidMetadata("The I/Q file size does not match its frame count.")
        }

        let handle = try FileHandle(forReadingFrom: dataFileURL)
        defer { try? handle.close() }
        var samples = [Float]()
        samples.reserveCapacity(metadata.frameCount * 2)
        var hash = SHA256()
        var remaining = metadata.frameCount * bytesPerFrame
        while remaining > 0 {
            guard let data = try handle.read(upToCount: min(remaining, 65_536 * bytesPerFrame)), !data.isEmpty else {
                throw IQRecorderError.invalidMetadata("The I/Q file ended before the expected number of samples.")
            }
            hash.update(data: data)
            samples.append(contentsOf: data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) })
            remaining -= data.count
        }
        if let digest = metadata.sha256, digest != Data(hash.finalize()) {
            throw IQRecorderError.invalidMetadata("The I/Q checksum does not match.")
        }
        return IQRecording(metadata: metadata, samples: samples, firstSampleIndex: nil)
    }

    private static func loadInterchange(_ reader: any IQDatasetReading) throws -> IQRecording {
        defer { reader.close() }
        var samples = [Float]()
        samples.reserveCapacity(reader.recordingMetadata.frameCount * 2)
        var hash = SHA256()
        var offset = 0
        while offset < reader.recordingMetadata.frameCount {
            let count = min(65_536, reader.recordingMetadata.frameCount - offset)
            let chunk = try reader.read(frameCount: count)
            if reader.recordingMetadata.sha256 != nil { hash.update(data: chunk.data) }
            samples.append(contentsOf: chunk.samples)
            offset += count
        }
        if let digest = reader.recordingMetadata.sha256, Data(hash.finalize()) != digest {
            throw IQRecorderError.invalidMetadata("The dataset checksum does not match.")
        }
        return IQRecording(metadata: reader.recordingMetadata, samples: samples, firstSampleIndex: reader.firstSampleIndex)
    }

    private func writeMetadata(_ metadata: IQRecordingMetadata, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(metadata)
        try data.write(to: url, options: .withoutOverwriting)
    }
}
