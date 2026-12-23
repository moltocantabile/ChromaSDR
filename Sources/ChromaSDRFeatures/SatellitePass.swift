import Foundation

package struct SatellitePass: Sendable, Identifiable {
    package let start: SatelliteLook
    package let peak: SatelliteLook
    package let end: SatelliteLook
    package let alreadyUp: Bool
    package let continues: Bool
    package let track: [SatelliteLook]
    package var id: Date { start.time }
}

extension SatelliteOrbit {
    /// Predicted geometric passes in a 24-hour window, without terrain or refraction.
    package func passes(from station: GroundStation, starting start: Date) throws -> [SatellitePass] {
        let end = start.addingTimeInterval(86_400)
        let step: TimeInterval = 20
        func sample(_ time: Date) throws -> SatelliteLook { try look(from: station, at: time) }

        func crossing(_ a: SatelliteLook, _ b: SatelliteLook) throws -> SatelliteLook {
            var left = a, right = b
            while right.time.timeIntervalSince(left.time) > 0.1 {
                let mid = try sample(left.time.addingTimeInterval(right.time.timeIntervalSince(left.time) / 2))
                if (left.elevation >= 0) == (mid.elevation >= 0) { left = mid } else { right = mid }
            }
            return left.elevation >= 0 ? left : right
        }

        func pass(_ rise: SatelliteLook, _ best: SatelliteLook, _ set: SatelliteLook) throws -> SatellitePass {
            var a = max(rise.time, best.time.addingTimeInterval(-step))
            var b = min(set.time, best.time.addingTimeInterval(step))
            while b.timeIntervalSince(a) > 0.1 {
                let third = b.timeIntervalSince(a) / 3
                let left = try sample(a.addingTimeInterval(third))
                let right = try sample(b.addingTimeInterval(-third))
                if left.elevation > right.elevation { b = right.time } else { a = left.time }
            }
            let peak = try sample(a.addingTimeInterval(b.timeIntervalSince(a) / 2))
            let spacing = set.time.timeIntervalSince(rise.time) / 60
            let path = try (0...60).map { try sample(rise.time.addingTimeInterval(Double($0) * spacing)) }
            return SatellitePass(start: rise, peak: peak, end: set, alreadyUp: rise.time == start,
                                 continues: set.time == end, track: path)
        }

        var previous = try sample(start)
        var rise = previous.elevation >= 0 ? previous : nil
        var best = previous
        var result: [SatellitePass] = []
        while previous.time < end {
            try Task.checkCancellation()
            let current = try sample(min(previous.time.addingTimeInterval(step), end))
            if previous.elevation < 0, current.elevation >= 0 {
                rise = try crossing(previous, current)
                best = current
            }
            if current.elevation > best.elevation { best = current }
            if let first = rise, current.elevation < 0 || current.time == end {
                let last = current.elevation < 0 ? try crossing(previous, current) : current
                result.append(try pass(first, best, last))
                rise = nil
            }
            previous = current
        }
        return result
    }
}
