import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

func channelScheduleTests() -> [TestCase] {
    [
        TestCase(name: "channel schedule starts an idle receiver and stops after the listening window") {
            try await withControlWorkspace { workspace, session in
                let start = Date.now.addingTimeInterval(0.4)
                let window = try ChannelSchedule(start: start, end: start.addingTimeInterval(1.5))
                let group = try ChannelScan.range(from: 97_400_000, through: 97_500_000, stepHz: 100_000, mode: .wfm)
                let scanner = session.channelScanner
                scanner.schedule(session, in: workspace, group: group, window: window)
                try expect(!scanner.running && scanner.scheduled != nil && session.spectrum == nil)
                try await waitForWorkspace("Scheduled receiver did not start") { session.spectrum?.centerFrequency == 97_400_000 }
                try expect(Date.now >= start)
                try await waitForWorkspace("Schedule kept receiving") {
                    scanner.scheduled == nil && !scanner.running && SessionSnapshot(session).stateTitle == "Stopped"
                }
            }
        },
        TestCase(name: "channel schedule respects pending cancellation and manual tuning") {
            try await withControlWorkspace { workspace, session in
                let scanner = session.channelScanner
                let window = try ChannelSchedule(start: .now.addingTimeInterval(2), end: .now.addingTimeInterval(8))
                scanner.schedule(session, in: workspace, group: ChannelScan.presets[1], window: window)
                scanner.stop()
                try expect(scanner.scheduled == nil)
                scanner.schedule(session, in: workspace, group: ChannelScan.presets[1], window: window)
                session.tune(to: 105_300_000)
                try await waitForWorkspace("Retune failed to cancel schedule") { scanner.scheduled == nil }
                try expect(!scanner.running && session.configuration.centerFrequency == 105_300_000)
            }
        },
        TestCase(name: "channel schedule handles exact boundaries, overnight and invalid dates") {
            let start = Date(timeIntervalSince1970: 86_395)
            let end = start.addingTimeInterval(60)
            let schedule = try ChannelSchedule(start: start, end: end)
            try expectEqual(schedule.phase(at: start.addingTimeInterval(-1)), .waiting)
            try expectEqual(schedule.phase(at: start), .scanning)
            try expectEqual(schedule.phase(at: end), .complete)
            try expect((try? ChannelSchedule(start: end, end: start)) == nil)
            try expect((try? ChannelSchedule(start: start, end: start)) == nil)
        },
        TestCase(name: "channel schedule custom range includes the final grid channel and rejects unbounded grids") {
            let band = try ChannelScan.range(from: 156_300_000, through: 156_375_000, stepHz: 25_000, mode: .fm)
            try expectEqual(band.bookmarks.map(\.frequency), [156_300_000, 156_325_000, 156_350_000, 156_375_000])
            let offGrid = try ChannelScan.range(from: 87_500_000, through: 87_680_000, stepHz: 100_000, mode: .wfm)
            try expectEqual(offGrid.bookmarks.map(\.frequency), [87_500_000, 87_600_000])
            for step in [0.0, -1, .nan, .infinity, 1] {
                try expect((try? ChannelScan.range(from: 1, through: 100_000, stepHz: step, mode: .am)) == nil)
            }
        }
    ]
}
