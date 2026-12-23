import ChromaSDRCore
import Foundation

public struct Bookmark: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var frequency: Double
    public var mode: DemodulationMode
    public var sampleRate: Double
    public var gainDB: Double?
    public var squelchDBFS: Double?
    public var notes: String
    public var tags: [String]
    public var channelBandwidthHz: Double?

    private enum CodingKeys: String, CodingKey {
        case id, name, frequency, mode, sampleRate, gainDB, squelchDBFS
        case notes, tags, channelBandwidthHz
    }

    public init(
        id: UUID = UUID(),
        name: String,
        frequency: Double,
        mode: DemodulationMode,
        sampleRate: Double = 2_048_000,
        gainDB: Double? = nil,
        squelchDBFS: Double? = nil,
        notes: String = "",
        tags: [String] = [],
        channelBandwidthHz: Double? = nil
    ) {
        self.id = id
        self.name = name
        self.frequency = frequency
        self.mode = mode
        self.sampleRate = sampleRate
        self.gainDB = gainDB
        self.squelchDBFS = squelchDBFS
        self.notes = notes
        self.tags = tags
        self.channelBandwidthHz = channelBandwidthHz
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        frequency = try values.decode(Double.self, forKey: .frequency)
        mode = try values.decode(DemodulationMode.self, forKey: .mode)
        sampleRate = try values.decode(Double.self, forKey: .sampleRate)
        gainDB = try values.decodeIfPresent(Double.self, forKey: .gainDB)
        squelchDBFS = try values.decodeIfPresent(Double.self, forKey: .squelchDBFS)
        notes = try values.decodeIfPresent(String.self, forKey: .notes) ?? ""
        tags = try values.decodeIfPresent([String].self, forKey: .tags) ?? []
        channelBandwidthHz = try values.decodeIfPresent(Double.self, forKey: .channelBandwidthHz)
    }
}

public enum BookmarkStoreError: LocalizedError, Equatable, Sendable {
    case duplicateBookmark(UUID)
    case bookmarkNotFound(UUID)

    public var errorDescription: String? {
        switch self {
        case let .duplicateBookmark(id):
            "A bookmark with ID \(id.uuidString) already exists."
        case let .bookmarkNotFound(id):
            "No bookmark with ID \(id.uuidString) was found."
        }
    }
}

public actor BookmarkStore {
    private let directoryURL: URL
    private let fileURL: URL
    private static let fileLock = NSLock()

    public init(directoryURL: URL? = nil) {
        if let directoryURL {
            self.directoryURL = directoryURL
        } else if let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first {
            self.directoryURL = applicationSupport.appendingPathComponent("ChromaSDR", isDirectory: true)
        } else {
            self.directoryURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("ChromaSDR", isDirectory: true)
        }
        fileURL = self.directoryURL.appendingPathComponent("bookmarks.json")
    }

    public func load() throws -> [Bookmark] {
        try loadDocument().bookmarks
    }

    public func loadDocument() throws -> FrequencyListDocument {
        try Self.withFileLock { try loadDocumentLocked() }
    }

    public func save(_ document: FrequencyListDocument) throws {
        try Self.withFileLock { try writeLocked(document) }
    }

    public func add(_ bookmark: Bookmark) throws {
        try Self.withFileLock {
            var document = try loadDocumentLocked()
            guard !document.bookmarks.contains(where: { $0.id == bookmark.id }) else {
                throw BookmarkStoreError.duplicateBookmark(bookmark.id)
            }
            if document.lists.isEmpty {
                document.lists = [FrequencyList(id: FrequencyListDocument.legacyListID, name: "Bookmarks")]
            }
            document.lists[0].bookmarks.append(bookmark)
            try writeLocked(document)
        }
    }

    public func remove(id: UUID) throws {
        try Self.withFileLock {
            var document = try loadDocumentLocked()
            guard let location = document.location(for: id) else {
                throw BookmarkStoreError.bookmarkNotFound(id)
            }
            document.lists[location.listIndex].bookmarks.remove(at: location.bookmarkIndex)
            try writeLocked(document)
        }
    }

    public func update(_ bookmark: Bookmark) throws {
        try Self.withFileLock {
            var document = try loadDocumentLocked()
            guard let location = document.location(for: bookmark.id) else {
                throw BookmarkStoreError.bookmarkNotFound(bookmark.id)
            }
            document.lists[location.listIndex].bookmarks[location.bookmarkIndex] = bookmark
            try writeLocked(document)
        }
    }

    private func loadDocumentLocked() throws -> FrequencyListDocument {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return FrequencyListDocument(lists: [
                FrequencyList(id: FrequencyListDocument.legacyListID, name: "Bookmarks")
            ])
        }
        let data = try Data(contentsOf: fileURL)
        let decoded = try FrequencyListDocument.decode(data)
        if decoded.migratedLegacy {
            try writeLocked(decoded.document)
        }
        return decoded.document
    }

    private func writeLocked(_ document: FrequencyListDocument) throws {
        try document.validate()
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(document)
        try data.write(to: fileURL, options: .atomic)
    }

    private static func withFileLock<T>(_ body: () throws -> T) rethrows -> T {
        fileLock.lock()
        defer { fileLock.unlock() }
        return try body()
    }
}
