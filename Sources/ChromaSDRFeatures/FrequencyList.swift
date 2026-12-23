import Foundation

public struct FrequencyList: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var bookmarks: [Bookmark]

    public init(id: UUID = UUID(), name: String, bookmarks: [Bookmark] = []) {
        self.id = id
        self.name = name
        self.bookmarks = bookmarks
    }
}

public enum FrequencyListError: LocalizedError, Equatable, Sendable {
    case unsupportedSchemaVersion(Int)
    case duplicateListID(UUID)
    case duplicateListName(String)
    case emptyListName(UUID)
    case duplicateBookmarkID(UUID)
    case emptyBookmarkName(UUID)
    case invalidFrequency(UUID)
    case invalidSampleRate(UUID)
    case invalidGain(UUID)
    case invalidSquelch(UUID)
    case invalidBandwidth(UUID)
    case invalidTag(UUID)
    case importTooLarge(maximumByteCount: Int)

    public var errorDescription: String? {
        switch self {
        case let .unsupportedSchemaVersion(version):
            "Frequency list schema version \(version) is not supported."
        case let .duplicateListID(id):
            "More than one list uses ID \(id.uuidString)."
        case let .duplicateListName(name):
            "More than one list is named “\(name)”."
        case let .emptyListName(id):
            "List \(id.uuidString) needs a name."
        case let .duplicateBookmarkID(id):
            "More than one bookmark uses ID \(id.uuidString)."
        case let .emptyBookmarkName(id):
            "Bookmark \(id.uuidString) needs a name."
        case let .invalidFrequency(id):
            "Bookmark \(id.uuidString) has an invalid frequency."
        case let .invalidSampleRate(id):
            "Bookmark \(id.uuidString) has an invalid sample rate."
        case let .invalidGain(id):
            "Bookmark \(id.uuidString) has an invalid gain."
        case let .invalidSquelch(id):
            "Bookmark \(id.uuidString) has an invalid squelch level."
        case let .invalidBandwidth(id):
            "Bookmark \(id.uuidString) needs a positive channel bandwidth no greater than its sample rate."
        case let .invalidTag(id):
            "Bookmark \(id.uuidString) has an empty or duplicate tag."
        case let .importTooLarge(maximumByteCount):
            "Frequency-list metadata exceeds the \(maximumByteCount)-byte import limit."
        }
    }
}

public struct FrequencyListDocument: Codable, Hashable, Sendable {
    public static let currentSchemaVersion = 1
    public static let maximumImportByteCount = 1_048_576
    public static let legacyListID = UUID(uuid: (
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1
    ))

    public var schemaVersion: Int
    public var lists: [FrequencyList]

    public init(schemaVersion: Int = currentSchemaVersion, lists: [FrequencyList]) {
        self.schemaVersion = schemaVersion
        self.lists = lists
    }

    public var bookmarks: [Bookmark] { lists.flatMap(\.bookmarks) }

    public var requiresImportReplacementConfirmation: Bool {
        !lists.isEmpty || !bookmarks.isEmpty
    }

    public var allTags: [String] {
        var tags: [String: String] = [:]
        for bookmark in bookmarks {
            for tag in bookmark.tags {
                tags[tag.lowercased()] = tag
            }
        }
        return tags.values.sorted { lhs, rhs in
            let left = lhs.lowercased()
            let right = rhs.lowercased()
            return left == right ? lhs < rhs : left < right
        }
    }

    public func list(id: UUID) -> FrequencyList? {
        lists.first { $0.id == id }
    }

    public func bookmark(id: UUID) -> Bookmark? {
        bookmarks.first { $0.id == id }
    }

    public func location(for bookmarkID: UUID) -> (listIndex: Int, bookmarkIndex: Int)? {
        for (listIndex, list) in lists.enumerated() {
            if let bookmarkIndex = list.bookmarks.firstIndex(where: { $0.id == bookmarkID }) {
                return (listIndex, bookmarkIndex)
            }
        }
        return nil
    }

    public func filteredBookmarks(query: String = "", listID: UUID? = nil, tag: String? = nil) -> [Bookmark] {
        let tokens = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let normalizedTag = tag?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lists
            .filter { listID == nil || $0.id == listID }
            .flatMap(\.bookmarks)
            .filter { bookmark in
                if let normalizedTag, !normalizedTag.isEmpty,
                   !bookmark.tags.contains(where: { $0.lowercased() == normalizedTag }) {
                    return false
                }
                let searchable = [
                    bookmark.name,
                    bookmark.notes,
                    bookmark.mode.title,
                    bookmark.tags.joined(separator: " "),
                    String(format: "%.6f", bookmark.frequency / 1_000_000),
                    String(bookmark.sampleRate),
                    bookmark.channelBandwidthHz.map { String($0) } ?? ""
                ].joined(separator: " ").lowercased()
                return tokens.allSatisfy(searchable.contains)
            }
    }

    public func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw FrequencyListError.unsupportedSchemaVersion(schemaVersion)
        }
        var listIDs = Set<UUID>()
        var listNames = Set<String>()
        var bookmarkIDs = Set<UUID>()
        for list in lists {
            guard listIDs.insert(list.id).inserted else {
                throw FrequencyListError.duplicateListID(list.id)
            }
            let name = list.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw FrequencyListError.emptyListName(list.id) }
            guard listNames.insert(name.lowercased()).inserted else {
                throw FrequencyListError.duplicateListName(list.name)
            }
            for bookmark in list.bookmarks {
                guard bookmarkIDs.insert(bookmark.id).inserted else {
                    throw FrequencyListError.duplicateBookmarkID(bookmark.id)
                }
                guard !bookmark.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw FrequencyListError.emptyBookmarkName(bookmark.id)
                }
                guard bookmark.frequency.isFinite, bookmark.frequency > 0 else {
                    throw FrequencyListError.invalidFrequency(bookmark.id)
                }
                guard bookmark.sampleRate.isFinite, bookmark.sampleRate > 0 else {
                    throw FrequencyListError.invalidSampleRate(bookmark.id)
                }
                if let gain = bookmark.gainDB, !gain.isFinite {
                    throw FrequencyListError.invalidGain(bookmark.id)
                }
                if let squelch = bookmark.squelchDBFS, !squelch.isFinite {
                    throw FrequencyListError.invalidSquelch(bookmark.id)
                }
                if let bandwidth = bookmark.channelBandwidthHz,
                   !bandwidth.isFinite || bandwidth <= 0 || bandwidth > bookmark.sampleRate {
                    throw FrequencyListError.invalidBandwidth(bookmark.id)
                }
                var seenTags = Set<String>()
                for tag in bookmark.tags {
                    let normalized = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard !normalized.isEmpty, seenTags.insert(normalized).inserted else {
                        throw FrequencyListError.invalidTag(bookmark.id)
                    }
                }
            }
        }
    }

    public func encodedData() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> (document: FrequencyListDocument, migratedLegacy: Bool) {
        let decoder = JSONDecoder()
        if let document = try? decoder.decode(FrequencyListDocument.self, from: data) {
            try document.validate()
            return (document, false)
        }
        let legacy = try decoder.decode([Bookmark].self, from: data)
        let document = FrequencyListDocument(lists: [
            FrequencyList(id: legacyListID, name: "Bookmarks", bookmarks: legacy)
        ])
        try document.validate()
        return (document, true)
    }

    public static func decode(contentsOf url: URL) throws -> (document: FrequencyListDocument, migratedLegacy: Bool) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: maximumImportByteCount + 1) else {
            return try decode(Data())
        }
        guard data.count <= maximumImportByteCount else {
            throw FrequencyListError.importTooLarge(maximumByteCount: maximumImportByteCount)
        }
        return try decode(data)
    }
}
