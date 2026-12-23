import Foundation

/// Extended squitter. All bit offsets are zero-based, most significant bit first.
package struct ADSBMessage {
    package let bytes: [UInt8]
    package var icao: Int { bits(8, 24) }
    package var typeCode: Int { bits(32, 5) }
    package var downlinkFormat: Int { Int(bytes[0] >> 3) }
    private var control: UInt8 { bytes[0] & 7 }
    var surface: Bool { (5...8).contains(typeCode) }
    var source: String {
        if downlinkFormat == 17 { return "ADS-B" }
        switch control {
        case 2, 5: return "TIS-B"
        case 6: return "ADS-R"
        default: return "ADS-B"
        }
    }

    // Anonymous and track-file identifiers cannot be merged with an ICAO address
    // having the same 24 bits. The IMF is type-specific in fine TIS-B and ADS-R.
    var trackID: Int {
        guard downlinkFormat == 18 else { return icao }
        if control == 1 || control == 5 { return icao | (Int(control) << 24) }
        guard control == 2 || control == 6 else { return icao }
        let imf: Int
        switch typeCode {
        case 5...8: imf = bits(52, 1)
        case 0, 9...18, 20...22: imf = bits(39, 1)
        case 19: imf = bits(40, 1)
        default: imf = 0
        }
        return imf == 0 ? icao : icao | (Int(control) << 24)
    }

    package init?(_ bytes: [UInt8]) {
        guard bytes.count == 14 else { return nil }
        let df = bytes[0] >> 3
        guard df == 17 || (df == 18 && [0, 1, 2, 5, 6].contains(bytes[0] & 7)) else { return nil }
        var crc: UInt32 = 0
        for byte in bytes {
            crc ^= UInt32(byte) << 16
            for _ in 0..<8 {
                crc = (crc << 1) ^ (crc & 0x800000 != 0 ? 0x1FFF409 : 0)
            }
        }
        guard crc == 0 else { return nil }
        self.bytes = bytes
        guard icao != 0, icao != 0xFFFFFF else { return nil }
    }

    func bits(_ start: Int, _ count: Int) -> Int {
        var result = 0
        for i in start..<(start + count) {
            result = result << 1 | Int((bytes[i / 8] >> (7 - i % 8)) & 1)
        }
        return result
    }

    var callsign: String? {
        var chars: [UInt8] = []
        for i in 0..<8 {
            let code = bits(40 + i * 6, 6)
            switch code {
            case 1...26: chars.append(UInt8(64 + code))
            case 32, 48...57: chars.append(UInt8(code))
            default: return nil
            }
        }
        let result = String(decoding: chars, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return result.isEmpty ? nil : result
    }

    var altitudeFeet: Int? {
        let raw = bits(40, 12)
        if typeCode >= 20 { return Int((Double(raw) / 0.3048).rounded()) }
        if raw & 0x10 != 0 { return ((raw >> 5) << 4 | raw & 15) * 25 - 1_000 }
        // Gillham carries an 8-bit Gray counter and a reversing 100 ft subdivision.
        func gray(_ order: [Int]) -> Int {
            var result = 0, previous = 0
            for shift in order {
                previous ^= (raw >> shift) & 1
                result = result << 1 | previous
            }
            return result
        }
        let coarse = gray([2, 0, 10, 8, 6, 5, 3, 1]) // D2 D4 A1 A2 A4 B1 B2 B4
        var fine = gray([11, 9, 7]) // C1 C2 C4
        if fine == 7 { fine = 5 }
        else if !(1...4).contains(fine) { return nil }
        if coarse & 1 != 0 { fine = 6 - fine }
        return (coarse * 5 + fine - 13) * 100
    }

    var groundMovementKnots: Double? {
        let code = bits(37, 7)
        switch code {
        case 1...8: return Double(code - 1) / 8
        case 9...12: return 1 + Double(code - 9) / 4
        case 13...38: return 2 + Double(code - 13) / 2
        case 39...93: return 15 + Double(code - 39)
        case 94...108: return 70 + Double(code - 94) * 2
        case 109...124: return 100 + Double(code - 109) * 5
        default: return nil
        }
    }
}

package struct ADSBReference: Equatable, Sendable {
    package let latitude: Double
    package let longitude: Double
    package init?(latitude: Double, longitude: Double) {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude) else { return nil }
        self.latitude = latitude
        self.longitude = longitude
    }
}

struct PositionCPR {
    var time: Double
    var odd: Bool
    var y: Double
    var x: Double
    var geometric: Bool
    var surface: Bool
    var validitySeconds: Double { surface ? 25 : 10 }

    init(_ message: ADSBMessage, at time: Double) {
        self.time = time
        odd = message.bits(53, 1) == 1
        y = Double(message.bits(54, 17)) / 131_072
        x = Double(message.bits(71, 17)) / 131_072
        geometric = message.typeCode >= 20
        surface = message.surface
    }

    private func zones(_ latitude: Double) -> Double {
        if abs(latitude) >= 87 { return abs(latitude) == 87 ? 2 : 1 }
        let c = cos(latitude * .pi / 180)
        let angle = acos(1 - (1 - cos(.pi / 30)) / (c * c))
        return min(59, floor(2 * .pi / angle))
    }

    func position(pair: Self, reference: ADSBReference?) -> (latitude: Double, longitude: Double)? {
        guard odd != pair.odd, geometric == pair.geometric, surface == pair.surface,
              (0...validitySeconds).contains(time - pair.time), !surface || reference != nil else { return nil }
        let span = surface ? 90.0 : 360.0
        let even = odd ? pair : self
        let other = odd ? self : pair
        func mod(_ v: Double, _ n: Double) -> Double { v - n * floor(v / n) }
        let j = floor(59 * even.y - 60 * other.y + 0.5)
        func latitude(_ y: Double, _ n: Double) -> Double {
            let value = span / n * (mod(j, n) + y)
            if surface, let reference {
                return value + 90 * ((reference.latitude - value) / 90).rounded()
            }
            return value >= 270 ? value - 360 : value
        }
        let lat0 = latitude(even.y, 60)
        let lat1 = latitude(other.y, 59)
        let nl = zones(lat0)
        guard abs(lat0) <= 90, abs(lat1) <= 90, nl == zones(lat1) else { return nil }
        let m = floor(even.x * (nl - 1) - other.x * nl + 0.5)
        let n = max(1, nl - (odd ? 1 : 0))
        var lon = span / n * (mod(m, n) + x)
        if surface, let reference {
            lon += 90 * ((reference.longitude - lon) / 90).rounded()
        }
        return (odd ? lat1 : lat0, mod(lon + 180, 360) - 180)
    }
}

package struct ADSBAircraft: Identifiable, Equatable, Sendable {
    package let id: Int
    package var address: String {
        let hex = String(format: "%06X", id & 0xFFFFFF)
        return id > 0xFFFFFF ? "~\(id >> 24):\(hex)" : hex
    }
    package private(set) var source = "ADS-B"
    package private(set) var downlinkFormat = 17
    package private(set) var uatType: Int?
    package private(set) var correctedSymbols = 0
    package private(set) var onGround: Bool?
    package private(set) var callsign: String?
    package private(set) var altitudeFeet: Int?
    package private(set) var geometricAltitude = false
    package private(set) var speedKnots: Double?
    package private(set) var trackDegrees: Double?
    package private(set) var verticalFeetPerMinute: Int?
    package private(set) var latitude: Double?
    package private(set) var longitude: Double?
    package private(set) var lastPositionSeconds: Double?
    package private(set) var messageCount = 0
    package private(set) var lastSeenSeconds = 0.0
    package private(set) var lastMessage = ""
    package private(set) var signalDBFS = 0.0

    mutating func update(_ message: ADSBMessage, seconds: Double, levelDBFS: Double) {
        messageCount += 1
        source = message.source
        downlinkFormat = message.downlinkFormat
        lastSeenSeconds = seconds
        signalDBFS = levelDBFS
        lastMessage = message.bytes.map { String(format: "%02X", $0) }.joined()
        switch message.typeCode {
        case 1...4:
            if let name = message.callsign { callsign = name }
        case 5...8:
            if onGround != true { clearPosition() }
            onGround = true
            altitudeFeet = nil
            verticalFeetPerMinute = nil
            speedKnots = message.groundMovementKnots
            trackDegrees = message.bits(44, 1) == 0 ? nil : Double(message.bits(45, 7)) * 360 / 128
        case 9...18, 20...22:
            if onGround == true { clearPosition(); speedKnots = nil; trackDegrees = nil }
            onGround = false
            altitudeFeet = message.altitudeFeet
            geometricAltitude = message.typeCode >= 20
        case 19:
            let vertical = message.bits(69, 9)
            verticalFeetPerMinute = vertical == 0 ? nil : (vertical - 1) * (message.bits(68, 1) == 0 ? 64 : -64)
            let subtype = message.bits(37, 3)
            guard subtype == 1 || subtype == 2 else { return }
            let east = message.bits(46, 10)
            let north = message.bits(57, 10)
            guard east > 0, north > 0 else { speedKnots = nil; trackDegrees = nil; return }
            let x = Double(east - 1) * (message.bits(45, 1) == 1 ? -1 : 1)
            let y = Double(north - 1) * (message.bits(56, 1) == 1 ? -1 : 1)
            speedKnots = hypot(x, y) * (subtype == 2 ? 4 : 1)
            let degrees = atan2(x, y) * 180 / .pi
            trackDegrees = x == 0 && y == 0 ? nil : (degrees < 0 ? degrees + 360 : degrees)
        default: break
        }
    }

    private mutating func clearPosition() {
        latitude = nil
        longitude = nil
        lastPositionSeconds = nil
    }

    mutating func update(_ report: UATMessage, seconds: Double, levelDBFS: Double) {
        messageCount += 1
        lastSeenSeconds = seconds
        signalDBFS = levelDBFS
        lastMessage = report.bytes.map { String(format: "%02X", $0) }.joined()
        source = report.source
        uatType = report.type
        correctedSymbols = report.corrected
        if let name = report.callsign { callsign = name }
        if let position = report.position { locate(position) }
        onGround = report.onGround
        geometricAltitude = report.geometric
        altitudeFeet = report.altitudeFeet
        let velocity = report.velocity
        speedKnots = velocity.speed
        trackDegrees = velocity.track
        verticalFeetPerMinute = velocity.vertical
    }

    mutating func locate(_ point: (latitude: Double, longitude: Double)) {
        latitude = point.latitude
        longitude = point.longitude
        lastPositionSeconds = lastSeenSeconds
    }
}
