import ChromaSDRCore
import Foundation

package struct ChannelSchedule: Equatable, Sendable {
    package let start: Date
    package let end: Date

    package init(start: Date, end: Date) throws {
        guard start.timeIntervalSince1970.isFinite, end.timeIntervalSince1970.isFinite, end > start else {
            throw SDRError.invalidConfiguration("End time must follow the start time.")
        }
        self.start = start
        self.end = end
    }

    package enum Phase { case waiting, scanning, complete }
    package func phase(at date: Date) -> Phase {
        if date < start { return .waiting }
        return date < end ? .scanning : .complete
    }
}

extension ChannelScan {
    package static func range(from lowerHz: Double, through upperHz: Double, stepHz: Double,
                              mode: DemodulationMode) throws -> FrequencyList {
        guard lowerHz.isFinite, upperHz.isFinite, stepHz.isFinite, lowerHz >= 1,
              lowerHz <= upperHz, stepHz > 0, lowerHz + stepHz > lowerHz else {
            throw SDRError.invalidConfiguration("Enter positive frequencies in ascending order and a positive step.")
        }
        // The editor materializes one bookmark per stop for its channel picker and skip list.
        let intervals = (upperHz - lowerHz) / stepHz
        guard intervals < 4096 else {
            throw SDRError.invalidConfiguration("Choose a larger step or limit the scan to 4,096 stops.")
        }
        let count = Int((intervals + 1e-9).rounded(.down)) + 1
        let channels = (0..<count).map { index in
            let hz = min(upperHz, lowerHz + Double(index) * stepHz)
            return Bookmark(name: String(format: "%.9g MHz", hz / 1e6), frequency: hz, mode: mode)
        }
        return FrequencyList(name: "Custom range", bookmarks: channels)
    }
}
