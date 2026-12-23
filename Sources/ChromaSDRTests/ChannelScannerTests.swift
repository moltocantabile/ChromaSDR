import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import ChromaSDRFixtures
import Foundation

func channelScannerTests() -> [TestCase] {
    [
        TestCase(name: "channel scanner loads saved groups and never rewrites bookmarks on skip") {
            try await checkSavedChannelGroups()
        },
        TestCase(name: "channel scanner regional grids contain FM, NOAA and marine voice") {
            let grids = ChannelScan.presets
            try expectEqual(grids.count, 4)
            try expect(grids[0].bookmarks.contains { $0.frequency == 97_400_000 && $0.mode == .wfm })
            try expectEqual(grids[1].bookmarks.count, 100)
            try expectEqual(grids[1].bookmarks.first?.frequency, 88_100_000)
            try expectEqual(grids[1].bookmarks.last?.frequency, 107_900_000)
            try expect(grids[2].bookmarks.contains { $0.frequency == 156_800_000 && $0.mode == .fm })
            try expect(!grids[2].bookmarks.contains { $0.frequency == 156_525_000 })
            try expectEqual(grids[3].bookmarks.map(\.frequency), [
                162_400_000, 162_425_000, 162_450_000, 162_475_000, 162_500_000, 162_525_000, 162_550_000
            ])
        },
        TestCase(name: "channel scanner ignores DC and neighbors and releases after quiet") {
            let channel = Bookmark(name: "Channel", frequency: 125_000_000, mode: .am, channelBandwidthHz: 10_000)
            func level(_ offset: Int, _ center: Double = 125_000_000) -> Double? {
                var bins = [Float](repeating: -90, count: 256)
                bins[128] = -5
                bins[128 + offset] = -50
                return ChannelScan.levelDB(SpectrumSlice(binsDBFS: bins, centerFrequency: center,
                                                        sampleRate: 256_000, resolutionBandwidthHz: 1_000), for: channel)
            }
            try expectEqual(level(15), 0)
            try expectEqual(level(-4), 40)
            try expectEqual(level(3, 130_000_000), nil)
            var scan = ChannelScan(channels: [channel])
            try expectEqual(scan.observe(elapsedSeconds: 0.1, levelDB: level(15), dwellSeconds: 1, holdAboveDB: 12), .dwell)
            try expectEqual(scan.observe(elapsedSeconds: 1, levelDB: level(-4), dwellSeconds: 1, holdAboveDB: 12), .hold)
            try expectEqual(scan.observe(elapsedSeconds: 1.5, levelDB: nil, dwellSeconds: 1, holdAboveDB: 12), .hold)
            try expectEqual(scan.observe(elapsedSeconds: 2, levelDB: level(15), dwellSeconds: 1, holdAboveDB: 12), .advance)
            try expectEqual(scan.observe(elapsedSeconds: 3, levelDB: level(-4), dwellSeconds: 1, holdAboveDB: nil), .advance)
        },
        TestCase(name: "channel scanner uses live reception, changes modes, skips only this run and stops in place") {
            try await withControlWorkspace { workspace, session in
                let saved = FrequencyList(name: "Saved", bookmarks: [
                    Bookmark(name: "Voice", frequency: 125_000_000, mode: .am, sampleRate: 123),
                    Bookmark(name: "FM", frequency: 97_400_000, mode: .wfm),
                    Bookmark(name: "Marine", frequency: 156_800_000, mode: .fm)
                ])
                let scanner = session.channelScanner
                let originalRate = session.configuration.sampleRate
                scanner.start(session, in: workspace, group: saved, startIndex: 2)
                try await waitForWorkspace("Monitor failed to open on chosen channel") {
                    session.spectrum?.centerFrequency == 156_800_000
                }
                scanner.advance(skipping: true)
                try await waitForWorkspace("Monitor failed to wrap around after skip") {
                    session.spectrum?.centerFrequency == 125_000_000
                }
                try expectEqual(session.vfoSet?.selectedSlice?.mode, .am)
                try expectEqual(session.configuration.sampleRate, originalRate)
                try expectEqual(scanner.scan?.channels.count, 2)
                try expectEqual(saved.bookmarks.count, 3)
                scanner.advance()
                try await waitForWorkspace("Next did not change station") {
                    session.spectrum?.centerFrequency == 97_400_000
                }
                try expectEqual(session.vfoSet?.selectedSlice?.mode, .wfm)
                scanner.stop()
                try expect(!scanner.running && session.spectrum != nil)
                try expectEqual(session.configuration.centerFrequency, 97_400_000)
                scanner.start(session, in: workspace, group: saved)
                try await waitForWorkspace("Second scan did not restart") { session.spectrum?.centerFrequency == 125_000_000 }
                try expectEqual(scanner.scan?.channels.count, 3)
                session.stop()
                try expect(!scanner.running)
            }
        },
        TestCase(name: "channel scanner advances on dwell and yields to manual tuning") {
            try await withControlWorkspace { workspace, session in
                let scanner = session.channelScanner
                scanner.dwellSeconds = 0.5
                scanner.holdOnActivity = false
                scanner.start(session, in: workspace, group: ChannelScan.presets[3])
                try await waitForWorkspace("No automatic advance") { session.spectrum?.centerFrequency == 162_425_000 }
                session.tune(to: 105_400_000)
                try await waitForWorkspace("Manual tuning lost to memory scanner") {
                    !scanner.running && session.spectrum?.centerFrequency == 105_400_000
                }
                workspace.addVFOSlice(to: session)
                scanner.start(session, in: workspace, group: ChannelScan.presets[3])
                try expect(!scanner.running)
            }
        }
    ]
}

@MainActor
private func checkSavedChannelGroups() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let group = FrequencyList(name: "My stations", bookmarks: [
        Bookmark(name: "Local", frequency: 97_400_000, mode: .wfm, notes: "Stereo")
    ])
    let saved = FrequencyListDocument(lists: [FrequencyList(name: "Empty"), group])
    let store = BookmarkStore(directoryURL: directory)
    try await store.save(saved)
    let workspace = ReceiverWorkspace(discoverDevices: false, storageDirectory: directory,
                                      hardware: FixtureDeviceRepository())
    await workspace.refreshDevices()
    do {
        guard let session = workspace.activeSession else { throw TestFailure("Missing receiver") }
        let scanner = session.channelScanner
        await scanner.refresh(session)
        try expectEqual(scanner.groups.first, group)
        scanner.start(session, in: workspace, group: group)
        try await waitForWorkspace("No saved channel audio path") { session.spectrum?.centerFrequency == 97_400_000 }
        scanner.advance(skipping: true)
        try await waitForWorkspace("Skip left empty scan running") { !scanner.running }
        let unchanged = try await store.loadDocument()
        try expectEqual(unchanged, saved)
    } catch {
        await workspace.shutdownAll()
        throw error
    }
    await workspace.shutdownAll()
}
