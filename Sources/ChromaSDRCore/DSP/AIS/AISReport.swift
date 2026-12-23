import Foundation

/// Bit positions follow ITU-R M.1371. The shared HDLC parser delivers
/// octets in message order with the two validated FCS bytes still attached.
struct AISReport {
    private let bytes: [UInt8]
    var id: Int { bits(8, 30) }
    var type: Int { bits(0, 6) }

    init?(_ frame: [UInt8]) {
        guard frame.count >= 7 else { return nil }
        bytes = frame
        guard (1...999_999_999).contains(id) else { return nil }
        let count = frame.count - 2
        switch type {
        case 1...3, 18: guard count == 21 else { return nil }
        case 5: guard count == 53 else { return nil }
        case 19: guard count == 39 else { return nil }
        case 24:
            guard (bits(38, 2) == 0 && (20...21).contains(count))
                    || (bits(38, 2) == 1 && count == 21) else { return nil }
        default: return nil
        }
    }

    private func bits(_ first: Int, _ count: Int, signed: Bool = false) -> Int {
        var result = 0
        for i in first..<(first + count) {
            result = (result << 1) | Int((bytes[i / 8] >> (7 - i % 8)) & 1)
        }
        if signed, result >= 1 << (count - 1) { result -= 1 << count }
        return result
    }

    private func text(_ first: Int, count: Int) -> String? {
        var chars: [UInt8] = []
        for i in 0..<count {
            let code = bits(first + 6 * i, 6)
            if code == 0 { break }
            chars.append(UInt8(code < 32 ? code + 64 : code))
        }
        let string = String(decoding: chars, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return string.isEmpty ? nil : string
    }

    func apply(to ship: inout AISVessel, seconds: Double, channel: String) {
        ship.lastSeenSeconds = seconds
        ship.messageCount += 1
        ship.channel = channel
        ship.messageType = type
        switch type {
        case 1...3, 18, 19:
            let offset = type <= 3 ? 0 : -4
            let lon = Double(bits(61 + offset, 28, signed: true)) / 600_000
            let lat = Double(bits(89 + offset, 27, signed: true)) / 600_000
            let speed = bits(50 + offset, 10)
            let course = bits(116 + offset, 12)
            if abs(lat) <= 90, abs(lon) <= 180 {
                ship.longitude = lon
                ship.latitude = lat
                ship.lastPositionSeconds = seconds
            }
            ship.speedKnots = speed == 1023 ? nil : Double(speed) / 10
            ship.courseDegrees = course >= 3600 ? nil : Double(course) / 10
            if type == 19 { ship.name = text(143, count: 20) ?? ship.name }
        case 5:
            ship.callsign = text(70, count: 7) ?? ship.callsign
            ship.name = text(112, count: 20) ?? ship.name
        case 24:
            if bits(38, 2) == 0 { ship.name = text(40, count: 20) ?? ship.name }
            else { ship.callsign = text(90, count: 7) ?? ship.callsign }
        default: break
        }
    }
}
