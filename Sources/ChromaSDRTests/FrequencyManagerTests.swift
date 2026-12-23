import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private func frequencyManagerTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("ChromaSDRFrequencyManagerTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func frequencyManagerID(_ lastByte: UInt8) -> UUID {
    UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, lastByte))
}

private func expectFrequencyListError(
    _ expected: FrequencyListError,
    _ body: () throws -> Void
) throws {
    do {
        try body()
        throw TestFailure("Expected \(expected)")
    } catch let error as FrequencyListError {
        try expectEqual(error, expected)
    } catch {
        throw TestFailure("Expected \(expected), received \(error)")
    }
}

public func frequencyManagerTests() -> [TestCase] {
    channelScannerTests() + [
        TestCase(name: "frequency manager bookmarks save and recall the audible VFO without doubling its offset") {
            try await withControlWorkspace { workspace, session in
                session.tune(to: 103_500_000)
                workspace.addVFOSlice(to: session)
                guard let second = session.vfoSet?.slices.last?.id else { throw TestFailure("Missing second channel") }
                session.selectVFOSlice(id: second)
                session.recallBookmark(Bookmark(name: "Station", frequency: 103_800_000, mode: .wfm, squelchDBFS: -71))
                let saved = session.currentChannelBookmark()
                try expectEqual(saved.name, "103.800000 MHz")
                try expectEqual(saved.frequency, 103_800_000)
                try expectEqual(saved.mode, .wfm)
                try expectEqual(saved.squelchDBFS, -71)
                try expectEqual(session.currentChannelBookmark(name: "New Entry 1").frequency, saved.frequency)
                try expectEqual(session.configuration.centerFrequency, 103_500_000)
                session.tuneSelectedChannel(to: 103_900_000)
                try expectEqual(session.vfoSet?.selectedSlice?.centerFrequencyHz, 103_900_000)
                session.recallBookmark(saved)
                try expectEqual(session.vfoSet?.slices.map(\.centerFrequencyHz), [103_500_000, 103_800_000])
                try expectEqual(session.vfoSet?.selectedSliceID, second)
                let before = session.vfoSet
                session.recallBookmark(Bookmark(name: "Invalid", frequency: 102_000_000, mode: .am, sampleRate: 123))
                try expectEqual(session.vfoSet, before)
                try expect(session.errorMessage != nil)
            }
        },
        TestCase(name: "frequency manager live recall follows changed rate and preserves a compatible second station") {
            try await withControlWorkspace { workspace, session in
                workspace.addVFOSlice(to: session)
                guard let second = session.vfoSet?.slices.last?.id else { throw TestFailure("Missing second channel") }
                session.selectVFOSlice(id: second)
                workspace.start(session)
                try await waitForWorkspace("No simulator spectrum") { session.spectrum != nil }
                session.recallBookmark(Bookmark(name: "Next", frequency: 100_800_000, mode: .am, sampleRate: 1_024_000))
                try await waitForWorkspace("Retune did not reach the radio") {
                    !session.isApplyingConfiguration && session.spectrum?.centerFrequency == 100_400_000 &&
                    session.spectrum?.sampleRate == 1_024_000
                }
                try expectEqual(session.vfoSet?.slices.map(\.centerFrequencyHz), [100_000_000, 100_800_000])
                try expectEqual(session.vfoSet?.selectedSlice?.mode, .am)
                session.tuneSelectedChannel(to: 105_000_000)
                try await waitForWorkspace("Remote scan result missed the selected channel") {
                    !session.isApplyingConfiguration && session.spectrum?.centerFrequency == 105_000_000
                }
                try expectEqual(session.vfoSet?.selectedSliceID, second)
                try expectEqual(session.vfoSet?.selectedSlice?.centerFrequencyHz, 105_000_000)
                session.tuneSelectedChannel(to: 104_900_000)
                try expectEqual(session.vfoSet?.selectedSlice?.centerFrequencyHz, 104_900_000)
                try expectEqual(session.configuration.centerFrequency, 105_000_000)
            }
        },
        TestCase(name: "frequency manager selection restores each FM slice's squelch tone and deviation") {
            try await withControlWorkspace { workspace, session in
                workspace.addVFOSlice(to: session)
                guard let channels = session.vfoSet?.slices, channels.count == 2 else { throw TestFailure("Missing channels") }
                let primary = NFMConfiguration(deviationHz: 2_500, squelch: .ctcss(frequencyHz: 100))
                let secondary = NFMConfiguration(squelch: .ctcss(frequencyHz: 123))
                session.nfmConfiguration = primary
                session.updateNFMConfiguration()
                session.selectVFOSlice(id: channels[1].id)
                session.nfmConfiguration = secondary
                session.updateNFMConfiguration()
                session.selectVFOSlice(id: channels[0].id)
                try expectEqual(session.nfmConfiguration, primary)
                session.updateNFMConfiguration()
                session.selectVFOSlice(id: channels[1].id)
                try expectEqual(session.nfmConfiguration, secondary)
                try expectEqual(session.vfoSet?.slices.map(\.nfmConfiguration), [primary, secondary])
            }
        },
        TestCase(name: "frequency manager NFM settings survive mode changes and bookmark recall on either VFO") {
            try await withControlWorkspace { workspace, session in
                workspace.addVFOSlice(to: session)
                guard let slices = session.vfoSet?.slices, slices.count == 2 else { throw TestFailure("Missing VFOs") }
                let first = NFMConfiguration(deviationHz: 2_500, deEmphasis: .microseconds50)
                let second = NFMConfiguration(squelch: .dcs(code: 23, inverted: true))
                session.nfmConfiguration = first
                session.updateNFMConfiguration()
                session.setSelectedVFOMode(.am)
                try expect(session.vfoSet?.selectedSlice?.nfmConfiguration == nil)
                session.selectVFOSlice(id: slices[1].id)
                session.nfmConfiguration = second
                session.updateNFMConfiguration()
                let saved = session.currentChannelBookmark()
                session.setSelectedVFOMode(.wfm)
                session.selectVFOSlice(id: slices[0].id)
                session.setSelectedVFOMode(.fm)
                try expectEqual(session.nfmConfiguration, first)
                session.selectVFOSlice(id: slices[1].id)
                session.recallBookmark(saved)
                try expectEqual(session.nfmConfiguration, second)
                try expectEqual(session.vfoSet?.slices.map(\.nfmConfiguration), [first, second])
            }
        },
        TestCase(name: "frequency manager migrates flat bookmark JSON without losing state") {
            let directory = try frequencyManagerTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let fileURL = directory.appendingPathComponent("bookmarks.json")
            let legacyJSON = """
            [
              {
                "id": "00000000-0000-0000-0000-000000000002",
                "name": "Legacy FM",
                "frequency": 100500000,
                "mode": "fm",
                "sampleRate": 2048000,
                "gainDB": 12,
                "squelchDBFS": -80
              }
            ]
            """
            try Data(legacyJSON.utf8).write(to: fileURL)

            let store = BookmarkStore(directoryURL: directory)
            let document = try await store.loadDocument()
            try expectEqual(document.schemaVersion, FrequencyListDocument.currentSchemaVersion)
            try expectEqual(document.lists.count, 1)
            try expectEqual(document.lists[0].id, FrequencyListDocument.legacyListID)
            try expectEqual(document.lists[0].name, "Bookmarks")
            let expected = Bookmark(
                id: frequencyManagerID(2),
                name: "Legacy FM",
                frequency: 100_500_000,
                mode: .fm,
                sampleRate: 2_048_000,
                gainDB: 12,
                squelchDBFS: -80
            )
            try expectEqual(document.bookmarks, [expected])
            try expectEqual(try await store.load(), [expected])

            let migrated = try FrequencyListDocument.decode(Data(contentsOf: fileURL))
            try expectEqual(migrated.migratedLegacy, false)
            try expectEqual(migrated.document, document)
        },
        TestCase(name: "frequency manager groups and filters bookmarks deterministically") {
            let air = Bookmark(
                id: frequencyManagerID(3),
                name: "Airband",
                frequency: 126_000_000,
                mode: .am,
                notes: "Approach and departure",
                tags: ["Aviation", "Safety"],
                channelBandwidthHz: 25_000
            )
            let weather = Bookmark(
                id: frequencyManagerID(4),
                name: "Weather",
                frequency: 162_550_000,
                mode: .fm,
                notes: "Local weather receiver",
                tags: ["Weather", "Safety"],
                channelBandwidthHz: 50_000
            )
            let marine = Bookmark(
                id: frequencyManagerID(5),
                name: "Marina",
                frequency: 156_800_000,
                mode: .fm,
                notes: "Working channel",
                tags: ["Marine"]
            )
            let airList = FrequencyList(id: frequencyManagerID(10), name: "Air", bookmarks: [air])
            let utilityList = FrequencyList(id: frequencyManagerID(11), name: "Utility", bookmarks: [weather, marine])
            let document = FrequencyListDocument(lists: [airList, utilityList])
            try document.validate()

            try expectEqual(document.bookmarks, [air, weather, marine])
            try expectEqual(document.filteredBookmarks(listID: airList.id), [air])
            try expectEqual(document.filteredBookmarks(query: "LOCAL weather"), [weather])
            try expectEqual(document.filteredBookmarks(tag: "safety"), [air, weather])
            try expectEqual(document.filteredBookmarks(query: "working", tag: "marine"), [marine])
            try expectEqual(document.filteredBookmarks(query: "missing"), [])
            try expectEqual(document.allTags, ["Aviation", "Marine", "Safety", "Weather"])
        },
        TestCase(name: "frequency manager JSON round-trip preserves bandwidth and receiver state") {
            let directory = try frequencyManagerTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let bookmark = Bookmark(
                id: frequencyManagerID(6),
                name: "Repeater",
                frequency: 145_620_000.125,
                mode: .fm,
                sampleRate: 2_048_000,
                gainDB: 24.25,
                squelchDBFS: -72.5,
                notes: "North side; use narrow FM.",
                tags: ["Amateur", "Repeater"],
                channelBandwidthHz: 12_500.5
            )
            let document = FrequencyListDocument(lists: [
                FrequencyList(id: frequencyManagerID(12), name: "Amateur", bookmarks: [bookmark])
            ])
            let data = try document.encodedData()
            let decoded = try FrequencyListDocument.decode(data)
            try expectEqual(decoded.migratedLegacy, false)
            try expectEqual(decoded.document, document)

            let store = BookmarkStore(directoryURL: directory)
            try await store.save(document)
            let reloaded = try await store.loadDocument()
            try expectEqual(reloaded, document)
            try expectEqual(reloaded.bookmarks[0].channelBandwidthHz, 12_500.5)
            try expectEqual(reloaded.bookmarks[0].gainDB, 24.25)
            try expectEqual(reloaded.bookmarks[0].squelchDBFS, -72.5)
            try expectEqual(reloaded.bookmarks[0].sampleRate, 2_048_000)
        },
        TestCase(name: "frequency manager keeps groups during legacy store mutations") {
            let directory = try frequencyManagerTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let first = Bookmark(id: frequencyManagerID(7), name: "First", frequency: 100_000_000, mode: .fm)
            let second = Bookmark(id: frequencyManagerID(8), name: "Second", frequency: 200_000_000, mode: .am)
            let firstList = FrequencyList(id: frequencyManagerID(13), name: "First List", bookmarks: [first])
            let secondList = FrequencyList(id: frequencyManagerID(14), name: "Second List", bookmarks: [second])
            let store = BookmarkStore(directoryURL: directory)
            try await store.save(FrequencyListDocument(lists: [firstList, secondList]))

            var updated = second
            updated.channelBandwidthHz = 8_000
            updated.tags = ["Updated"]
            try await store.update(updated)
            let third = Bookmark(id: frequencyManagerID(9), name: "Third", frequency: 300_000_000, mode: .fm)
            try await store.add(third)
            try await store.remove(id: first.id)

            let document = try await store.loadDocument()
            try expectEqual(document.lists.map(\.id), [firstList.id, secondList.id])
            try expectEqual(document.lists[0].bookmarks, [third])
            try expectEqual(document.lists[1].bookmarks, [updated])
            try expectEqual(document.bookmarks, [third, updated])
        },
        TestCase(name: "frequency manager rejects corrupt files without overwriting them") {
            let directory = try frequencyManagerTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let fileURL = directory.appendingPathComponent("bookmarks.json")
            try Data("not json".utf8).write(to: fileURL)
            let store = BookmarkStore(directoryURL: directory)

            do {
                _ = try await store.loadDocument()
                throw TestFailure("Expected corrupt JSON to fail")
            } catch is TestFailure {
                throw TestFailure("Expected corrupt JSON to fail")
            } catch {
                // Expected decoding failure.
            }
            try expectEqual(String(decoding: try Data(contentsOf: fileURL), as: UTF8.self), "not json")

            let future = FrequencyListDocument(schemaVersion: 99, lists: [])
            try expectFrequencyListError(.unsupportedSchemaVersion(99)) { try future.validate() }
        },
        TestCase(name: "frequency manager validates imports before replacing saved data") {
            let directory = try frequencyManagerTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = BookmarkStore(directoryURL: directory)
            let valid = FrequencyListDocument(lists: [
                FrequencyList(id: frequencyManagerID(15), name: "Saved", bookmarks: [
                    Bookmark(id: frequencyManagerID(16), name: "Saved Entry", frequency: 100_000_000, mode: .fm)
                ])
            ])
            try await store.save(valid)
            let fileURL = directory.appendingPathComponent("bookmarks.json")
            let originalData = try Data(contentsOf: fileURL)

            var invalid = valid
            invalid.lists[0].bookmarks[0].channelBandwidthHz = 3_000_000
            try expectFrequencyListError(.invalidBandwidth(frequencyManagerID(16))) { try invalid.validate() }
            let invalidImportData = try JSONEncoder().encode(invalid)
            do {
                _ = try FrequencyListDocument.decode(invalidImportData)
                throw TestFailure("Expected invalid imported bandwidth to fail")
            } catch is TestFailure {
                throw TestFailure("Expected invalid imported bandwidth to fail")
            } catch let error as FrequencyListError {
                try expectEqual(error, .invalidBandwidth(frequencyManagerID(16)))
            }
            do {
                try await store.save(invalid)
                throw TestFailure("Expected invalid bandwidth to fail")
            } catch is TestFailure {
                throw TestFailure("Expected invalid bandwidth to fail")
            } catch let error as FrequencyListError {
                try expectEqual(error, .invalidBandwidth(frequencyManagerID(16)))
            }
            try expectEqual(try Data(contentsOf: fileURL), originalData)

            invalid = valid
            invalid.lists[0].bookmarks[0].tags = ["Duplicate", "duplicate"]
            try expectFrequencyListError(.invalidTag(frequencyManagerID(16))) { try invalid.validate() }
        },
        TestCase(name: "frequency manager confirms import replacement for empty named lists") {
            let emptyDocument = FrequencyListDocument(lists: [])
            try expect(!emptyDocument.requiresImportReplacementConfirmation)

            let emptyLists = FrequencyListDocument(lists: [
                FrequencyList(id: frequencyManagerID(17), name: "Empty List")
            ])
            try expect(emptyLists.bookmarks.isEmpty)
            try expect(emptyLists.requiresImportReplacementConfirmation)

            let populated = FrequencyListDocument(lists: [
                FrequencyList(id: frequencyManagerID(18), name: "Populated", bookmarks: [
                    Bookmark(id: frequencyManagerID(19), name: "Entry", frequency: 100_000_000, mode: .fm)
                ])
            ])
            try expect(populated.requiresImportReplacementConfirmation)
        },
        TestCase(name: "frequency manager bounds metadata imports and rejects oversized files") {
            let directory = try frequencyManagerTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let document = FrequencyListDocument(lists: [
                FrequencyList(id: frequencyManagerID(20), name: "Imported")
            ])
            let validURL = directory.appendingPathComponent("valid.json")
            try document.encodedData().write(to: validURL)
            let decoded = try FrequencyListDocument.decode(contentsOf: validURL)
            try expectEqual(decoded.document, document)
            try expectEqual(decoded.migratedLegacy, false)

            let oversizedURL = directory.appendingPathComponent("oversized.json")
            try Data(repeating: 0x20, count: FrequencyListDocument.maximumImportByteCount + 1).write(to: oversizedURL)
            do {
                _ = try FrequencyListDocument.decode(contentsOf: oversizedURL)
                throw TestFailure("Expected oversized metadata import to fail")
            } catch is TestFailure {
                throw TestFailure("Expected oversized metadata import to fail")
            } catch let error as FrequencyListError {
                try expectEqual(error, .importTooLarge(maximumByteCount: FrequencyListDocument.maximumImportByteCount))
            }
        },
        TestCase(name: "frequency manager switches row drafts and applies only the requested entry without saving") {
            try await withControlWorkspace { _, session in
                let first = Bookmark(name: "Broadcast", frequency: 107_500_000, mode: .wfm)
                let second = Bookmark(name: "Airband", frequency: 124_000_000.25, mode: .am)
                let entries = FrequencyListDocument(lists: [FrequencyList(name: "Local", bookmarks: [first, second])])
                let model = FrequencyManagerModel(session: session)
                model.document = entries
                model.selectedBookmarkID = first.id
                try expectEqual(model.draft.name, first.name)
                try expectEqual(model.draft.frequencyText, "107.500000")
                try expectEqual(model.draft.mode, first.mode)
                model.draft.frequencyText = "107.25"
                model.draft.mode = .fm
                model.selectedBookmarkID = second.id
                try expectEqual(model.draft.name, second.name)
                try expectEqual(model.draft.mode, second.mode)
                try expect(model.apply(second))
                try expectEqual(session.currentChannelBookmark().frequency, second.frequency)
                model.selectedBookmarkID = nil
                model.selectedBookmarkID = first.id
                try expectEqual(model.draft.frequencyText, "107.25")
                try expect(model.apply(first))
                try expectEqual(session.currentChannelBookmark().frequency, 107_250_000)
                try expectEqual(session.currentChannelBookmark().mode, .fm)
                model.draft.frequencyText = "bad"
                try expect(!model.apply(first))
                try expectEqual(session.currentChannelBookmark().frequency, 107_250_000)
                try expectEqual(model.draft.frequencyText, "bad")
                try expectEqual(model.document, entries)
            }
        }
    ]
}
