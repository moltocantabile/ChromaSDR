import Foundation

/// UAT ADS-B downlink state vector. Bit offsets count from the first byte of the payload.
struct UATMessage {
    let bytes: [UInt8]
    let corrected: Int
    var type: Int { Int(bytes[0] >> 3) }
    private var qualifier: Int { Int(bytes[0] & 7) }
    private var airGround: Int { bits(96, 2) }
    var onGround: Bool? { airGround == 3 ? nil : airGround == 2 }
    var source: String { qualifier == 2 || qualifier == 3 ? "TIS-B UAT" : "UAT" }
    var geometric: Bool { bytes[9] & 1 != 0 }
    var trackID: Int { bits(8, 24) | (qualifier == 2 ? 0 : qualifier << 24) }

    init?(_ codeword: [UInt8]) {
        guard let result = UATErrorCorrection.correct(codeword) else { return nil }
        bytes = result.payload
        corrected = result.repaired
        guard (type == 0) == (bytes.count == 18), type <= 10, qualifier <= 5,
              bits(8, 24) != 0, bits(8, 24) != 0xFFFFFF else { return nil }
    }

    private func bits(_ start: Int, _ count: Int) -> Int {
        var value = 0
        for i in start..<(start + count) {
            value = value << 1 | Int((bytes[i / 8] >> (7 - i % 8)) & 1)
        }
        return value
    }

    var position: (latitude: Double, longitude: Double)? {
        let lat = bits(32, 23), lon = bits(55, 24)
        guard lat != 0 || lon != 0 || bits(92, 4) != 0 else { return nil }
        let step = 360.0 / 16_777_216
        let y = Double(lat) * step, x = Double(lon) * step
        return (y > 90 ? y - 180 : y, x > 180 ? x - 360 : x)
    }

    var altitudeFeet: Int? {
        let code = bits(80, 12)
        return code == 0 ? nil : (code - 1) * 25 - 1000
    }

    var velocity: (speed: Double?, track: Double?, vertical: Int?) {
        func component(_ start: Int) -> Double? {
            let magnitude = bits(start + 1, 10)
            guard magnitude != 0 else { return nil }
            let sign = bits(start, 1) == 0 ? 1 : -1
            return Double((magnitude - 1) * sign * (airGround == 1 ? 4 : 1))
        }
        if airGround == 2 {
            let speed = bits(100, 10)
            // Magnetic and true headings describe orientation, not the direction of motion.
            let track = bits(110, 2) == 1 ? Double(bits(112, 9)) * 360 / 512 : nil
            return (speed > 0 ? Double(speed - 1) : nil, track, nil)
        }
        guard airGround < 2 else { return (nil, nil, nil) }
        let rate = bits(123, 9)
        let vertical = rate == 0 ? nil : (rate - 1) * (bits(122, 1) == 1 ? -64 : 64)
        guard let north = component(99), let east = component(110) else { return (nil, nil, vertical) }
        let degrees = atan2(east, north) * 180 / .pi
        let course = east == 0 && north == 0 ? nil : (degrees < 0 ? degrees + 360 : degrees)
        return (hypot(east, north), course, vertical)
    }

    var callsign: String? {
        guard type == 1 || type == 3, bytes[26] & 2 != 0 else { return nil }
        let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ  ..".utf8)
        var name: [UInt8] = []
        for start in [136, 152, 168] {
            let packed = bits(start, 16)
            if start != 136 { name.append(alphabet[(packed / 1600) % 40]) }
            name.append(alphabet[(packed / 40) % 40])
            name.append(alphabet[packed % 40])
        }
        let result = String(decoding: name, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return result.isEmpty ? nil : result
    }
}
