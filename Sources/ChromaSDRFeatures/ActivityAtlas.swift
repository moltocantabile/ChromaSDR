import ChromaSDRCore
import Foundation

public struct ActivityTrace: Codable, Identifiable, Sendable {
    public let id: UUID
    public let date: Date
    public let deviceID: String
    public let spectrum: SpectrumSlice

    public func peakChangeDB(comparedWith current: SpectrumSlice) -> Float? {
        guard spectrum.centerFrequency == current.centerFrequency,
              spectrum.sampleRate == current.sampleRate,
              spectrum.binsDBFS.count == current.binsDBFS.count else { return nil }
        return zip(current.binsDBFS, spectrum.binsDBFS).lazy.map(-).max { abs($0) < abs($1) }
    }
}

/// Shared across panes so simultaneous appends enforce a single disk limit.
public actor ActivityAtlas {
    private let directory: URL
    private let capacity: Int

    public init(directory: URL? = nil, capacity: Int = 180) {
        self.directory = directory ?? URL.applicationSupportDirectory.appending(path: "ChromaSDR/Activity")
        self.capacity = max(1, capacity)
    }

    private func files() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "trace" && $0.lastPathComponent.hasPrefix("Chroma-") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    public func append(_ spectrum: SpectrumSlice, deviceID: String, date: Date = .now) throws {
        guard (1...32_768).contains(spectrum.binsDBFS.count),
              spectrum.binsDBFS.allSatisfy(\.isFinite), spectrum.centerFrequency.isFinite,
              spectrum.sampleRate.isFinite, spectrum.sampleRate > 0 else {
            throw SDRError.invalidConfiguration("Activity history requires a valid spectrum.")
        }
        let trace = ActivityTrace(id: UUID(), date: date, deviceID: deviceID, spectrum: spectrum)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(trace)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let timestamp = String(format: "%020.6f", date.timeIntervalSince1970)
        let url = directory.appendingPathComponent("Chroma-\(timestamp)-\(trace.id).trace")
        try data.write(to: url, options: .atomic)
        for expired in try files().dropFirst(capacity) { try FileManager.default.removeItem(at: expired) }
    }

    public func load(deviceID: String) throws -> [ActivityTrace] {
        let decoder = PropertyListDecoder()
        return try files().prefix(capacity).compactMap { url in
            let trace = try decoder.decode(ActivityTrace.self, from: Data(contentsOf: url))
            return trace.deviceID == deviceID ? trace : nil
        }
    }
}
