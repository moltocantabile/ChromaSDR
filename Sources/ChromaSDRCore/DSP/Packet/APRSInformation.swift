import Foundation

public enum APRSTimestamp: Sendable, Equatable {
    public enum TimeZone: Sendable, Equatable {
        case utc
        case local
    }

    case dayHoursMinutes(day: Int, hour: Int, minute: Int, timeZone: TimeZone)
    case monthDayHoursMinutes(month: Int, day: Int, hour: Int, minute: Int)
    case hoursMinutesSeconds(hour: Int, minute: Int, second: Int)
}

public struct APRSPosition: Sendable, Equatable {
    public let latitudeDegrees: Double
    public let longitudeDegrees: Double
    public let symbolTable: Character
    public let symbolCode: Character
    public let timestamp: APRSTimestamp?
    public let courseDegrees: Int?
    public let speedKnots: Double?
    public let altitudeFeet: Double?
    public let comment: String?
    public let isCompressed: Bool
    public let latitudeAmbiguityDigits: Int
    public let longitudeAmbiguityDigits: Int

    public init(
        latitudeDegrees: Double,
        longitudeDegrees: Double,
        symbolTable: Character,
        symbolCode: Character,
        timestamp: APRSTimestamp? = nil,
        courseDegrees: Int? = nil,
        speedKnots: Double? = nil,
        altitudeFeet: Double? = nil,
        comment: String? = nil,
        isCompressed: Bool,
        latitudeAmbiguityDigits: Int = 0,
        longitudeAmbiguityDigits: Int = 0
    ) {
        self.latitudeDegrees = latitudeDegrees
        self.longitudeDegrees = longitudeDegrees
        self.symbolTable = symbolTable
        self.symbolCode = symbolCode
        self.timestamp = timestamp
        self.courseDegrees = courseDegrees
        self.speedKnots = speedKnots
        self.altitudeFeet = altitudeFeet
        self.comment = comment
        self.isCompressed = isCompressed
        self.latitudeAmbiguityDigits = latitudeAmbiguityDigits
        self.longitudeAmbiguityDigits = longitudeAmbiguityDigits
    }
}

public enum APRSMicEMessage: Sendable, Equatable {
    case standard(Int)
    case custom(Int)
    case emergency
    case unknown
}

public enum APRSTelemetrySequence: Sendable, Equatable {
    case number(Int)
    case mic
}

public struct APRSTelemetry: Sendable, Equatable {
    public let analogChannels: [Int?]
    public let digitalBits: [Bool]?
    public let sequence: APRSTelemetrySequence?

    public init(
        analogChannels: [Int?],
        digitalBits: [Bool]? = nil,
        sequence: APRSTelemetrySequence? = nil
    ) {
        self.analogChannels = analogChannels
        self.digitalBits = digitalBits
        self.sequence = sequence
    }
}

public typealias APRSMicETelemetry = APRSTelemetry
public typealias APRSMicETelemetrySequence = APRSTelemetrySequence

public struct APRSMicE: Sendable, Equatable {
    public let position: APRSPosition
    public let message: APRSMicEMessage
    public let isCurrentGPS: Bool
    public let telemetry: APRSMicETelemetry?
    public let altitudeMeters: Double?

    public var statusText: String? { position.comment }

    public init(
        position: APRSPosition,
        message: APRSMicEMessage,
        isCurrentGPS: Bool,
        telemetry: APRSMicETelemetry? = nil,
        altitudeMeters: Double? = nil
    ) {
        self.position = position
        self.message = message
        self.isCurrentGPS = isCurrentGPS
        self.telemetry = telemetry
        self.altitudeMeters = altitudeMeters
    }
}

public struct APRSObject: Sendable, Equatable {
    public let name: String
    public let isLive: Bool
    public let timestamp: APRSTimestamp?
    public let position: APRSPosition

    public init(name: String, isLive: Bool, timestamp: APRSTimestamp?, position: APRSPosition) {
        self.name = name
        self.isLive = isLive
        self.timestamp = timestamp
        self.position = position
    }
}

public struct APRSItem: Sendable, Equatable {
    public let name: String
    public let isLive: Bool
    public let position: APRSPosition

    public init(name: String, isLive: Bool, position: APRSPosition) {
        self.name = name
        self.isLive = isLive
        self.position = position
    }
}

public struct APRSWeather: Sendable, Equatable {
    public let position: APRSPosition?
    public let timestamp: APRSTimestamp?
    public let windDirectionDegrees: Int?
    public let windSpeedMph: Double?
    public let gustSpeedMph: Double?
    public let temperatureFahrenheit: Double?
    public let rainfallLastHourInches: Double?
    public let rainfallLast24HoursInches: Double?
    public let rainfallSinceMidnightInches: Double?
    public let snowfallLast24HoursInches: Double?
    public let humidityPercent: Double?
    public let comment: String?
    public let rawText: String

    public init(
        position: APRSPosition?,
        timestamp: APRSTimestamp?,
        windDirectionDegrees: Int?,
        windSpeedMph: Double?,
        gustSpeedMph: Double?,
        temperatureFahrenheit: Double?,
        rainfallLastHourInches: Double?,
        rainfallLast24HoursInches: Double?,
        rainfallSinceMidnightInches: Double?,
        snowfallLast24HoursInches: Double?,
        humidityPercent: Double?,
        comment: String?,
        rawText: String
    ) {
        self.position = position
        self.timestamp = timestamp
        self.windDirectionDegrees = windDirectionDegrees
        self.windSpeedMph = windSpeedMph
        self.gustSpeedMph = gustSpeedMph
        self.temperatureFahrenheit = temperatureFahrenheit
        self.rainfallLastHourInches = rainfallLastHourInches
        self.rainfallLast24HoursInches = rainfallLast24HoursInches
        self.rainfallSinceMidnightInches = rainfallSinceMidnightInches
        self.snowfallLast24HoursInches = snowfallLast24HoursInches
        self.humidityPercent = humidityPercent
        self.comment = comment
        self.rawText = rawText
    }
}

public enum APRSInformation: Sendable, Equatable {
    case position(APRSPosition)
    case object(APRSObject)
    case item(APRSItem)
    case weather(APRSWeather)
    case message(addressee: String, text: String, identifier: String?)
    case status(text: String, timestamp: APRSTimestamp?)
    case telemetry(APRSTelemetry, comment: String?)
    case micE(APRSMicE)
    case other(rawText: String)

    /// Parses APRS information from an AX.25 UI frame with PID 0xf0.
    /// Unknown printable payloads are retained; malformed recognized reports are rejected.
    public static func parse(_ packet: AX25Packet) -> APRSInformation? {
        guard packet.control & 0xef == 0x03, packet.pid == 0xf0 else { return nil }
        var bytes = Array(packet.information)
        // Some TNCs include a terminal CR or CRLF. Binary Mic-E telemetry may
        // legitimately end with these values in its five analog channels.
        let micE = bytes.first == 0x27 || bytes.first == 0x60
        let binaryTelemetry = micE && bytes.count == 15 && bytes[9] == 0x1d
        if !binaryTelemetry {
            if bytes.suffix(2) == [0x0d, 0x0a] {
                bytes.removeLast(2)
            } else if bytes.last == 0x0d {
                bytes.removeLast()
            }
        }
        guard !bytes.isEmpty else { return nil }

        if micE {
            guard let micE = parseMicE(packet, bytes) else { return nil }
            return .micE(micE)
        }

        guard bytes.allSatisfy({ $0 >= 0x20 && $0 <= 0x7e }) else { return nil }

        switch bytes[0] {
        case 0x24 where bytes.starts(with: "$GPRMC".utf8) || bytes.starts(with: "$GPGGA".utf8):
            guard let position = parseNMEAPosition(packet, bytes) else { return nil }
            return .position(position)
        case 0x21, 0x3d, 0x2f, 0x40: // ! = / @
            guard let position = parsePosition(bytes) else { return nil }
            if position.symbolCode == "_", hasWeatherFields(position.comment) {
                guard let weather = parseWeather(bytes, position: position) else { return nil }
                return .weather(weather)
            }
            return .position(position)
        case 0x3b: // ;
            guard let object = parseObject(bytes) else { return nil }
            return .object(object)
        case 0x29: // )
            guard let item = parseItem(bytes) else { return nil }
            return .item(item)
        case 0x5f: // _
            guard let weather = parseWeather(bytes, position: nil) else { return nil }
            return .weather(weather)
        case 0x3a: // :
            guard let message = parseMessage(bytes) else { return nil }
            return .message(addressee: message.addressee, text: message.text, identifier: message.identifier)
        case 0x3e: // >
            guard let status = parseStatus(bytes) else { return nil }
            return .status(text: status.text, timestamp: status.timestamp)
        case 0x54 where bytes.starts(with: "T#".utf8):
            // NO-84 and other trackers use the entire three-digit range.
            let compact = bytes.count > 5 && bytes.starts(with: "T#MIC".utf8) && bytes[5] != 0x2c
            let length = compact ? 33 : 34
            guard bytes.count >= length,
                  let report = parseTelemetryReport(bytes.prefix(length), maximumAnalog: 999) else { return nil }
            return .telemetry(report, comment: bytes.count > length ? text(bytes[length...]) : nil)
        default:
            return .other(rawText: String(decoding: bytes, as: UTF8.self))
        }
    }

    private static func parseNMEAPosition(_ packet: AX25Packet, _ bytes: [UInt8]) -> APRSPosition? {
        let end = bytes.count - 3
        guard bytes.firstIndex(of: 0x2a) == end,
              let checksum = parseHexByte(bytes[end + 1], bytes[end + 2]),
              bytes[1..<end].reduce(0, ^) == checksum else { return nil }
        let fields = text(bytes[1..<end]).split(separator: ",", omittingEmptySubsequences: false)
        let rmc = fields.first == "GPRMC"
        guard rmc ? (12...13).contains(fields.count) : (fields.first == "GPGGA" && fields.count == 15),
              nmeaDecimal(fields[1], digits: 6) != nil, let time = Int(fields[1].prefix(6)),
              time / 10_000 < 24, time / 100 % 100 < 60, time % 100 < 60 else { return nil }

        let first = rmc ? 3 : 2
        guard let latitude = nmeaCoordinate(fields[first], fields[first + 1], latitude: true),
              let longitude = nmeaCoordinate(fields[first + 2], fields[first + 3], latitude: false) else { return nil }
        var course: Int?
        var speed: Double?
        var altitude: Double?
        if rmc {
            guard fields[2] == "A", fields[9].isEmpty || validNMEADate(fields[9]),
                  fields[11].isEmpty || fields[11] == "E" || fields[11] == "W",
                  fields.count == 12 || ["A", "D", "F", "R", "P"].contains(fields[12]) else { return nil }
            if !fields[10].isEmpty {
                // Older trackers may send a variation with a trailing decimal point.
                let variation = fields[10].last == "." ? fields[10].dropLast() : fields[10]
                guard !fields[11].isEmpty, let angle = nmeaDecimal(variation), angle <= 180 else { return nil }
            }
            if !fields[7].isEmpty {
                guard let knots = nmeaDecimal(fields[7]) else { return nil }
                speed = knots
            }
            if !fields[8].isEmpty {
                guard let degrees = nmeaDecimal(fields[8]), degrees < 360 else { return nil }
                course = Int(degrees.rounded())
            }
        } else {
            guard ["1", "2", "4", "5"].contains(fields[6]),
                  fields[7].count <= 2, fields[7].utf8.allSatisfy(\.isASCIIDigit),
                  let satellites = Int(fields[7]), satellites > 0,
                  fields[8].isEmpty || nmeaDecimal(fields[8]) != nil,
                  fields[10].isEmpty || fields[10] == "M",
                  fields[12].isEmpty || fields[12] == "M",
                  fields[13].isEmpty || nmeaDecimal(fields[13]) != nil,
                  fields[14].count <= 4, fields[14].utf8.allSatisfy(\.isASCIIDigit) else { return nil }
            if !fields[11].isEmpty {
                guard fields[12] == "M", nmeaDecimal(fields[11], signed: true) != nil else { return nil }
            }
            if !fields[9].isEmpty {
                guard fields[10] == "M", let meters = nmeaDecimal(fields[9], signed: true) else { return nil }
                altitude = meters / 0.3048
            }
        }
        let (table, code) = trackerSymbol(packet)
        return APRSPosition(
            latitudeDegrees: latitude, longitudeDegrees: longitude, symbolTable: table, symbolCode: code,
            timestamp: .hoursMinutesSeconds(hour: time / 10_000, minute: time / 100 % 100, second: time % 100),
            courseDegrees: course, speedKnots: speed, altitudeFeet: altitude, isCompressed: false
        )
    }

    private static func validNMEADate(_ field: Substring) -> Bool {
        guard field.count == 6, field.utf8.allSatisfy(\.isASCIIDigit),
              let date = Int(field) else { return false }
        let month = date / 100 % 100
        let year = date % 100
        let days = [31, year % 4 == 0 ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        return (1...12).contains(month) && (1...days[month - 1]).contains(date / 10_000)
    }

    private static func nmeaDecimal(_ field: Substring, digits: Int? = nil, signed: Bool = false) -> Double? {
        let magnitude = signed && field.first == "-" ? field.dropFirst() : field
        let parts = magnitude.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), digits == nil || parts[0].count == digits,
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy(\.isASCIIDigit) }),
              let value = Double(field), value.isFinite else { return nil }
        return value
    }

    private static func nmeaCoordinate(_ field: Substring, _ hemisphere: Substring, latitude: Bool) -> Double? {
        let count = latitude ? 2 : 3
        let limit = latitude ? 90 : 180
        guard hemisphere == (latitude ? "N" : "E") || hemisphere == (latitude ? "S" : "W"),
              field.prefix(count).utf8.allSatisfy(\.isASCIIDigit),
              let degrees = Int(field.prefix(count)), degrees <= limit,
              let minutes = nmeaDecimal(field.dropFirst(count), digits: 2), minutes < 60,
              degrees < limit || minutes == 0 else { return nil }
        let coordinate = Double(degrees) + minutes / 60
        return hemisphere == "S" || hemisphere == "W" ? -coordinate : coordinate
    }

    // Raw NMEA has no in-band icon. APRS 1.0.1 chapter 20 gives the GPS
    // destination precedence over the legacy stand-alone tracker source SSID.
    private static func trackerSymbol(_ packet: AX25Packet) -> (Character, Character) {
        let destination = packet.destination.callsign
        if destination.hasPrefix("GPS") {
            let suffix = destination.dropFirst(3)
            if suffix.count == 3, let table = suffix.first, table == "C" || table == "E",
               let number = UInt8(suffix.dropFirst()), (1...94).contains(number) {
                return (table == "C" ? "/" : "\\", Character(UnicodeScalar(number + 32)))
            }
            if suffix.count == 2, let group = suffix.first, let code = suffix.last {
                switch group {
                case "P": return ("/", code)
                case "L" where code.isLetter: return ("/", Character(code.lowercased()))
                case "M" where ("R"..."X").contains(code):
                    if let ascii = code.asciiValue { return ("/", Character(UnicodeScalar(ascii - 24))) }
                default: break
                }
            }
        }
        let symbols = Array(" aUfbYX's><OjRkv")
        let ssid = Int(packet.source.ssid)
        return ssid == 0 ? (" ", " ") : ("/", symbols[ssid])
    }

    private static func parseMicE(_ packet: AX25Packet, _ bytes: [UInt8]) -> APRSMicE? {
        guard bytes.count >= 9, packet.frame.count >= 6,
              let destination = parseMicEDestination(Array(packet.frame.prefix(6))) else {
            return nil
        }
        let degreeValue = Int(bytes[1]) - 28
        let minuteValue = Int(bytes[2]) - 28
        let hundredthValue = Int(bytes[3]) - 28
        guard (38...127).contains(Int(bytes[1])), (38...97).contains(Int(bytes[2])),
              (28...127).contains(Int(bytes[3])) else {
            return nil
        }
        var longitudeDegrees = degreeValue + destination.longitudeOffset
        if (180...189).contains(longitudeDegrees) {
            longitudeDegrees -= 80
        } else if (190...199).contains(longitudeDegrees) {
            longitudeDegrees -= 190
        }
        var longitudeMinutes = minuteValue >= 60 ? minuteValue - 60 : minuteValue
        var longitudeHundredths = hundredthValue
        guard (0...179).contains(longitudeDegrees), (0...59).contains(longitudeMinutes),
              (0...99).contains(longitudeHundredths) else {
            return nil
        }
        switch destination.ambiguityDigits {
        case 1:
            longitudeHundredths -= longitudeHundredths % 10
        case 2:
            longitudeHundredths = 0
        case 3:
            longitudeMinutes -= longitudeMinutes % 10
            longitudeHundredths = 0
        case 4:
            longitudeMinutes = 0
            longitudeHundredths = 0
        default:
            break
        }

        let speedTens = Int(bytes[4]) - 28
        let speedCourse = Int(bytes[5]) - 28
        let courseUnits = Int(bytes[6]) - 28
        guard (0...99).contains(speedTens), (0...99).contains(speedCourse),
              (0...99).contains(courseUnits) else {
            return nil
        }
        var speed = speedTens * 10 + speedCourse / 10
        if speed >= 800 { speed -= 800 }
        var course = (speedCourse % 10) * 100 + courseUnits
        if course >= 400 { course -= 400 }
        guard (0...799).contains(speed), (0...360).contains(course),
              let symbolCode = printableASCII(bytes[7]),
              bytes[8] == 0x2f || bytes[8] == 0x5c
                || (0x41...0x5a).contains(bytes[8]) || (0x30...0x39).contains(bytes[8]),
              let symbolTable = printableASCII(bytes[8]) else {
            return nil
        }

        let optionalBytes = Array(bytes[9...])
        var telemetry: APRSMicETelemetry?
        var altitudeMeters: Double?
        var status: String?
        if optionalBytes.first == 0x1d {
            guard let parsed = parseMicELegacyTelemetry(optionalBytes) else { return nil }
            telemetry = parsed
        } else {
            guard optionalBytes.allSatisfy({ $0 >= 0x20 && $0 <= 0x7e }) else { return nil }
            var statusBytes = optionalBytes
            var parsedLegacyTelemetry = false
            if let first = statusBytes.first, isMicEDevicePrefix(first) {
                let afterPrefix = Array(statusBytes.dropFirst())
                if hasMicEAltitudeShape(afterPrefix) {
                    guard let encodedAltitude = decodeBase91(afterPrefix[..<3]) else { return nil }
                    // APRS101 encodes meters relative to 10 km below mean sea level.
                    altitudeMeters = Double(encodedAltitude - 10_000)
                    statusBytes = Array(afterPrefix.dropFirst(4))
                } else if afterPrefix.starts(with: [0x54, 0x23]) {
                    statusBytes = afterPrefix
                } else if first == 0x60 || first == 0x27 {
                    guard let parsed = parseMicELegacyTelemetry(optionalBytes) else { return nil }
                    telemetry = parsed
                    parsedLegacyTelemetry = true
                }
            } else if let first = statusBytes.first, first == 0x60 || first == 0x27 {
                guard let parsed = parseMicELegacyTelemetry(optionalBytes) else { return nil }
                telemetry = parsed
                parsedLegacyTelemetry = true
            }

            if !parsedLegacyTelemetry {
                if altitudeMeters == nil, statusBytes.first.map(isMicEDevicePrefix) == false,
                   hasMicEAltitudeShape(statusBytes) {
                    guard let encodedAltitude = decodeBase91(statusBytes[..<3]) else { return nil }
                    altitudeMeters = Double(encodedAltitude - 10_000)
                    statusBytes = Array(statusBytes.dropFirst(4))
                }
                // A Mic-E status field may begin with a chapter 13 telemetry report.
                if statusBytes.starts(with: [0x54, 0x23]) {
                    guard let parsed = parseTelemetryReport(statusBytes[...], maximumAnalog: 255) else { return nil }
                    telemetry = parsed
                } else {
                    status = statusBytes.isEmpty ? nil : text(statusBytes[...])
                }
            }
        }
        let latitude = destination.latitudeDegrees
        let longitude = (Double(longitudeDegrees) + Double(longitudeMinutes) / 60
            + Double(longitudeHundredths) / 6_000) * (destination.isWest ? -1 : 1)
        let position = APRSPosition(
            latitudeDegrees: latitude,
            longitudeDegrees: longitude,
            symbolTable: symbolTable,
            symbolCode: symbolCode,
            courseDegrees: course == 0 ? nil : course,
            speedKnots: Double(speed),
            altitudeFeet: altitudeMeters.map { $0 / 0.3048 },
            comment: status,
            isCompressed: true,
            latitudeAmbiguityDigits: destination.ambiguityDigits,
            longitudeAmbiguityDigits: destination.ambiguityDigits
        )
        return APRSMicE(
            position: position,
            message: destination.message,
            isCurrentGPS: bytes[0] == 0x60,
            telemetry: telemetry,
            altitudeMeters: altitudeMeters
        )
    }

    private static func isMicEDevicePrefix(_ byte: UInt8) -> Bool {
        byte == 0x3e || byte == 0x5d || byte == 0x60 || byte == 0x27
    }

    private static func hasMicEAltitudeShape(_ bytes: [UInt8]) -> Bool {
        bytes.count >= 4 && bytes[3] == 0x7d
    }

    private static func parseMicELegacyTelemetry(_ bytes: [UInt8]) -> APRSMicETelemetry? {
        guard let flag = bytes.first else { return nil }
        if flag == 0x1d {
            guard bytes.count == 6 else { return nil }
            return APRSMicETelemetry(analogChannels: bytes.dropFirst().map { Optional(Int($0)) })
        }

        let channels: [Int]
        let expectedCount: Int
        switch flag {
        case 0x60:
            channels = [0, 2]
            expectedCount = 5
        case 0x27:
            channels = [0, 1, 2, 3, 4]
            expectedCount = 11
        default:
            return nil
        }
        guard bytes.count == expectedCount else { return nil }
        var values: [Int?] = [nil, nil, nil, nil, nil]
        for (index, channel) in channels.enumerated() {
            guard let value = parseHexByte(bytes[1 + index * 2], bytes[2 + index * 2]) else { return nil }
            values[channel] = value
        }
        return APRSMicETelemetry(analogChannels: values)
    }

    private static func parseHexByte(_ tens: UInt8, _ ones: UInt8) -> Int? {
        guard let high = hexNibble(tens), let low = hexNibble(ones) else { return nil }
        return high * 16 + low
    }

    private static func hexNibble(_ byte: UInt8) -> Int? {
        switch byte {
        case 0x30...0x39: return Int(byte - 0x30)
        case 0x41...0x46: return Int(byte - 0x41 + 10)
        case 0x61...0x66: return Int(byte - 0x61 + 10)
        default: return nil
        }
    }

    private static func parseTelemetryReport(_ bytes: ArraySlice<UInt8>, maximumAnalog: Int) -> APRSTelemetry? {
        guard bytes.count >= 8, bytes.starts(with: [0x54, 0x23]) else { return nil }
        let sequenceBytes = bytes[2..<5]
        let sequence: APRSTelemetrySequence
        let isMICSequence: Bool
        if sequenceBytes.allSatisfy(\.isASCIIDigit), let value = integer(sequenceBytes) {
            sequence = .number(value)
            isMICSequence = false
        } else if text(sequenceBytes) == "MIC" {
            sequence = .mic
            isMICSequence = true
        } else {
            return nil
        }

        var offset = 5
        var firstCommaRequired = true
        if isMICSequence {
            if offset < bytes.endIndex, bytes[offset] == 0x2c {
                offset += 1
            }
            firstCommaRequired = false
        }
        var analogChannels: [Int?] = []
        for channel in 0..<5 {
            if channel > 0 || firstCommaRequired {
                guard offset < bytes.endIndex, bytes[offset] == 0x2c else { return nil }
                offset += 1
            }
            guard bytes.endIndex - offset >= 3,
                  bytes[offset..<offset + 3].allSatisfy(\.isASCIIDigit),
                  let value = integer(bytes[offset..<offset + 3]), value <= maximumAnalog else {
                return nil
            }
            analogChannels.append(value)
            offset += 3
        }
        guard bytes.endIndex - offset == 9, bytes[offset] == 0x2c else { return nil }
        offset += 1
        let digitalBytes = bytes[offset...]
        guard digitalBytes.allSatisfy({ $0 == 0x30 || $0 == 0x31 }) else { return nil }
        return APRSTelemetry(
            analogChannels: analogChannels,
            digitalBits: digitalBytes.map { $0 == 0x31 },
            sequence: sequence
        )
    }

    private static func parseMicEDestination(
        _ bytes: [UInt8]
    ) -> (latitudeDegrees: Double, isWest: Bool, longitudeOffset: Int, ambiguityDigits: Int, message: APRSMicEMessage)? {
        guard bytes.count == 6 else { return nil }
        var digits: [Int?] = []
        var messageValue = 0
        var hasStandardMessage = false
        var hasCustomMessage = false

        // APRS101 uses P-Z and A-K in the first three bytes for standard/custom message bits.
        for (index, byte) in bytes.enumerated() {
            guard byte & 1 == 0 else { return nil }
            let character = byte >> 1
            let digit: Int?
            switch character {
            case 0x30...0x39:
                digit = Int(character - 0x30)
            case 0x41...0x4a:
                guard index < 3 else { return nil }
                digit = Int(character - 0x41)
                hasCustomMessage = true
                messageValue |= 1 << (2 - index)
            case 0x4b:
                guard index < 3 else { return nil }
                digit = nil
                hasCustomMessage = true
                messageValue |= 1 << (2 - index)
            case 0x4c:
                digit = nil
            case 0x50...0x59:
                digit = Int(character - 0x50)
                if index < 3 {
                    hasStandardMessage = true
                    messageValue |= 1 << (2 - index)
                }
            case 0x5a:
                digit = nil
                if index < 3 {
                    hasStandardMessage = true
                    messageValue |= 1 << (2 - index)
                }
            default:
                return nil
            }
            digits.append(digit)
        }

        var ambiguityDigits = 0
        var sawAmbiguity = false
        // L/Z mark trailing ambiguous latitude digits; longitude loses the same precision.
        for digit in digits {
            if digit == nil {
                sawAmbiguity = true
                ambiguityDigits += 1
            } else if sawAmbiguity {
                return nil
            }
        }
        guard ambiguityDigits <= 4 else { return nil }
        let values = digits.map { $0 ?? 0 }
        let degrees = values[0] * 10 + values[1]
        let minutes = values[2] * 10 + values[3]
        let hundredths = values[4] * 10 + values[5]
        guard degrees <= 90, minutes <= 59, hundredths <= 99,
              degrees < 90 || (minutes == 0 && hundredths == 0) else {
            return nil
        }

        let message: APRSMicEMessage
        if hasStandardMessage && hasCustomMessage {
            message = .unknown
        } else if hasCustomMessage {
            message = .custom(7 - messageValue)
        } else if hasStandardMessage {
            message = .standard(7 - messageValue)
        } else {
            message = .emergency
        }
        let magnitude = Double(degrees) + Double(minutes) / 60 + Double(hundredths) / 6_000
        let characters = bytes.map { $0 >> 1 }
        return (
            latitudeDegrees: characters[3] >= 0x50 ? magnitude : -magnitude,
            isWest: characters[5] >= 0x50,
            longitudeOffset: characters[4] >= 0x50 ? 100 : 0,
            ambiguityDigits: ambiguityDigits,
            message: message
        )
    }

    private static func hasWeatherFields(_ comment: String?) -> Bool {
        // The weather symbol alone does not turn an ordinary position into a weather report.
        guard let first = comment?.first else { return false }
        return ["c", "s", "g", "t", "r", "p", "P", "h", "b"].contains(first)
    }

    private static func parseObject(_ bytes: [UInt8]) -> APRSObject? {
        guard bytes.count >= 12, bytes[10] == 0x2a || bytes[10] == 0x5f else { return nil }
        var offset = 11
        guard let timestamp = parseTimestamp(in: bytes, from: &offset, allowLocal: true, allowSeconds: true) else {
            return nil
        }
        guard let position = parsePositionBody(bytes[offset...], timestamp: timestamp.timestamp) else { return nil }
        var name = text(bytes[1..<10])
        while name.last == " " { name.removeLast() }
        return APRSObject(
            name: name,
            isLive: bytes[10] == 0x2a,
            timestamp: timestamp.timestamp,
            position: position
        )
    }

    private static func parseItem(_ bytes: [UInt8]) -> APRSItem? {
        guard let delimiter = bytes.dropFirst().firstIndex(where: { $0 == 0x21 || $0 == 0x5f }),
              (3...9).contains(delimiter - 1) else { return nil }
        guard let position = parsePositionBody(bytes[bytes.index(after: delimiter)...], timestamp: nil) else {
            return nil
        }
        return APRSItem(name: text(bytes[1..<delimiter]), isLive: bytes[delimiter] == 0x21, position: position)
    }

    private static func parsePosition(_ bytes: [UInt8]) -> APRSPosition? {
        var offset = 1
        guard let timestampResult = parseTimestamp(in: bytes, from: &offset, allowLocal: true, allowSeconds: true) else {
            return nil
        }
        guard offset < bytes.count else { return nil }
        return parsePositionBody(bytes[offset...], timestamp: timestampResult.timestamp)
    }

    private static func parsePositionBody(
        _ body: ArraySlice<UInt8>,
        timestamp: APRSTimestamp?
    ) -> APRSPosition? {
        guard !body.isEmpty else { return nil }
        if body[body.startIndex].isASCIIDigit {
            return parseUncompressedPosition(body, timestamp: timestamp)
        }
        return parseCompressedPosition(body, timestamp: timestamp)
    }

    private static func parseUncompressedPosition(
        _ body: ArraySlice<UInt8>,
        timestamp: APRSTimestamp?
    ) -> APRSPosition? {
        guard body.count >= 19 else { return nil }
        let latitudeBytes = body[body.startIndex..<body.startIndex + 8]
        let longitudeBytes = body[body.startIndex + 9..<body.startIndex + 18]
        guard let latitude = parseCoordinate(
              latitudeBytes,
              degreeDigits: 2,
              hemisphere: latitudeBytes[latitudeBytes.startIndex + 7]
            ),
            let longitude = parseCoordinate(
              longitudeBytes,
              degreeDigits: 3,
              hemisphere: longitudeBytes[longitudeBytes.startIndex + 8]
            ),
              let symbolTable = printableASCII(body[body.startIndex + 8]),
              let symbolCode = printableASCII(body[body.startIndex + 18]) else {
            return nil
        }

        var offset = body.startIndex + 19
        var courseDegrees: Int?
        var speedKnots: Double?
        if body.endIndex - offset >= 7 && body[offset + 3] == 0x2f {
            let courseBytes = body[offset..<offset + 3]
            let speedBytes = body[offset + 4..<offset + 7]
            if courseBytes.allSatisfy(isCourseSpeedByte), speedBytes.allSatisfy(isCourseSpeedByte) {
                guard (courseBytes.allSatisfy(\.isASCIIDigit) || courseBytes.allSatisfy(isUnknownCourseSpeedByte)),
                      (speedBytes.allSatisfy(\.isASCIIDigit) || speedBytes.allSatisfy(isUnknownCourseSpeedByte)) else {
                    return nil
                }
                let course = parseCourseSpeedField(courseBytes)
                let speed = parseCourseSpeedField(speedBytes)
                if let course, course > 360 { return nil }
                if course == 0, speed == 0 {
                    courseDegrees = nil
                    speedKnots = nil
                } else {
                    courseDegrees = course == 0 ? nil : course
                    speedKnots = speed.map(Double.init)
                }
                offset += 7
            }
        }

        let (commentAltitude, comment) = altitudeAndComment(text(body[offset...]))
        return APRSPosition(
            latitudeDegrees: latitude,
            longitudeDegrees: longitude,
            symbolTable: symbolTable,
            symbolCode: symbolCode,
            timestamp: timestamp,
            courseDegrees: courseDegrees,
            speedKnots: speedKnots,
            altitudeFeet: commentAltitude,
            comment: comment,
            isCompressed: false
        )
    }

    private static func parseCompressedPosition(
        _ body: ArraySlice<UInt8>,
        timestamp: APRSTimestamp?
    ) -> APRSPosition? {
        guard body.count >= 13,
              let symbolTable = printableASCII(body[body.startIndex]),
              let symbolCode = printableASCII(body[body.startIndex + 9]) else {
            return nil
        }
        let start = body.startIndex
        guard let latitudeValue = decodeBase91(body[start + 1..<start + 5]),
              let longitudeValue = decodeBase91(body[start + 5..<start + 9]),
              latitudeValue <= 180 * 380_926,
              longitudeValue <= 360 * 190_463,
              let typeValue = decodeBase91(body[start + 12..<start + 13]) else {
            return nil
        }

        var courseDegrees: Int?
        var speedKnots: Double?
        var altitudeFeet: Double?
        if body[start + 10] == 0x20 {
            // A space in the first course/speed byte explicitly suppresses csT data.
            guard decodeBase91(body[start + 11..<start + 12]) != nil else { return nil }
        } else {
            guard let courseValue = decodeBase91(body[start + 10..<start + 11]),
                  let speedValue = decodeBase91(body[start + 11..<start + 12]) else {
                return nil
            }
            if typeValue & 0x18 == 0x10 {
                altitudeFeet = floor(pow(1.002, Double(courseValue * 91 + speedValue)))
            } else if courseValue <= 89 {
                courseDegrees = courseValue * 4
                speedKnots = max(0, pow(1.08, Double(speedValue)) - 1)
            }
        }

        let (commentAltitude, comment) = altitudeAndComment(text(body[(start + 13)...]))
        return APRSPosition(
            latitudeDegrees: 90 - Double(latitudeValue) / 380_926,
            longitudeDegrees: -180 + Double(longitudeValue) / 190_463,
            symbolTable: symbolTable,
            symbolCode: symbolCode,
            timestamp: timestamp,
            courseDegrees: courseDegrees,
            speedKnots: speedKnots,
            altitudeFeet: commentAltitude ?? altitudeFeet,
            comment: comment,
            isCompressed: true
        )
    }

    private static func parseWeather(_ bytes: [UInt8], position: APRSPosition?) -> APRSWeather? {
        let rawText = text(bytes[...])
        var offset = 1
        var timestamp = position?.timestamp
        if position == nil, bytes.count >= 8, bytes[1..<7].allSatisfy(\.isASCIIDigit), bytes[7] == 0x7a {
            guard let result = parseTimestamp(in: bytes, from: &offset, allowLocal: false, allowSeconds: false),
                  result.timestamp != nil else { return nil }
            timestamp = result.timestamp
        } else if position == nil, bytes.count >= 9, bytes[1..<9].allSatisfy(\.isASCIIDigit) {
            guard let month = integer(bytes[1..<3]), (1...12).contains(month),
                  let day = integer(bytes[3..<5]), (1...31).contains(day),
                  let hour = integer(bytes[5..<7]), hour <= 23,
                  let minute = integer(bytes[7..<9]), minute <= 59 else { return nil }
            timestamp = .monthDayHoursMinutes(month: month, day: day, hour: hour, minute: minute)
            offset = 9
        }

        let fields: ArraySlice<UInt8>
        if let position {
            let commentBytes = position.comment.map { Array($0.utf8) } ?? []
            fields = commentBytes[...]
        } else {
            fields = bytes[offset...]
        }
        var index = fields.startIndex
        var direction = position?.courseDegrees
        var speed = position?.speedKnots
        var gust: Double?
        var temperature: Double?
        var rainHour: Double?
        var rain24Hours: Double?
        var rainMidnight: Double?
        var snowfall: Double?
        var humidity: Double?
        var seen = Set<UInt8>()

        func number(_ field: ArraySlice<UInt8>) -> (value: Int?, valid: Bool) {
            guard field.allSatisfy({ $0.isASCIIDigit || $0 == 0x2e || $0 == 0x20 }) else { return (nil, false) }
            if field.allSatisfy(\.isASCIIDigit) { return (integer(field), true) }
            guard field.allSatisfy({ $0 == 0x2e || $0 == 0x20 }) else { return (nil, false) }
            return (nil, true)
        }

        func hasValue(at index: Int) -> Bool {
            index < fields.endIndex && (fields[index].isASCIIDigit || fields[index] == 0x2e
                || fields[index] == 0x20 || fields[index] == 0x2d)
        }

        if fields.count >= 4, fields[index] == 0x63, hasValue(at: index + 1) {
            let result = number(fields[index + 1..<index + 4])
            guard result.valid, result.value.map({ $0 <= 360 }) ?? true else { return nil }
            direction = result.value.flatMap { $0 == 0 ? nil : $0 }
            index += 4
            if fields.count - index >= 4, fields[index] == 0x73, hasValue(at: index + 1) {
                let result = number(fields[index + 1..<index + 4])
                guard result.valid else { return nil }
                speed = result.value.map(Double.init)
                index += 4
                guard index == fields.endIndex || !fields[index].isASCIIDigit else { return nil }
            }
        }

        while index < fields.endIndex {
            let marker = fields[index]
            let width = marker == 0x68 ? 2 : 3
            if marker == 0x62, fields.endIndex - index > 5,
               fields[index + 1..<index + 6].allSatisfy({ $0.isASCIIDigit || $0 == 0x2e || $0 == 0x20 }) {
                index += 6
                continue
            }
            guard [0x67, 0x74, 0x72, 0x70, 0x50, 0x73, 0x68].contains(marker),
                  hasValue(at: index + 1) else { break }
            guard fields.endIndex - index > width, !seen.contains(marker) else { return nil }
            let start = index + 1
            let end = index + 1 + width
            if marker == 0x74, fields[start] == 0x2d {
                guard width == 3, fields[end - 1].isASCIIDigit, fields[start + 1].isASCIIDigit,
                      let value = integer(fields[start + 1..<end]), (1...99).contains(value) else { return nil }
                temperature = -Double(value)
            } else {
                let result = number(fields[start..<end])
                guard result.valid else { return nil }
                switch marker {
                case 0x67: gust = result.value.map(Double.init)
                case 0x74: temperature = result.value.map(Double.init)
                case 0x72: rainHour = result.value.map { Double($0) / 100 }
                case 0x70: rain24Hours = result.value.map { Double($0) / 100 }
                case 0x50: rainMidnight = result.value.map { Double($0) / 100 }
                case 0x73: snowfall = result.value.map { Double($0) / 100 }
                case 0x68:
                    guard result.value.map({ $0 <= 99 }) ?? true else { return nil }
                    humidity = result.value.map { $0 == 0 ? 100 : Double($0) }
                default: break
                }
            }
            seen.insert(marker)
            index = end
            guard index == fields.endIndex || !fields[index].isASCIIDigit else { return nil }
        }

        let comment = index == fields.endIndex ? nil : text(fields[index...])
        let weatherPosition = position.map {
            APRSPosition(
                latitudeDegrees: $0.latitudeDegrees,
                longitudeDegrees: $0.longitudeDegrees,
                symbolTable: $0.symbolTable,
                symbolCode: $0.symbolCode,
                timestamp: $0.timestamp,
                altitudeFeet: $0.altitudeFeet,
                comment: $0.comment,
                isCompressed: $0.isCompressed
            )
        }
        return APRSWeather(
            position: weatherPosition,
            timestamp: timestamp,
            windDirectionDegrees: direction,
            windSpeedMph: speed,
            gustSpeedMph: gust,
            temperatureFahrenheit: temperature,
            rainfallLastHourInches: rainHour,
            rainfallLast24HoursInches: rain24Hours,
            rainfallSinceMidnightInches: rainMidnight,
            snowfallLast24HoursInches: snowfall,
            humidityPercent: humidity,
            comment: comment,
            rawText: rawText
        )
    }

    private static func parseMessage(_ bytes: [UInt8]) -> (addressee: String, text: String, identifier: String?)? {
        guard bytes.count >= 12, bytes[10] == 0x3a else { return nil }
        let field = bytes[1..<10]
        var trimmed = field
        while trimmed.first == 0x20 { trimmed = trimmed.dropFirst() }
        while trimmed.last == 0x20 { trimmed = trimmed.dropLast() }
        guard !trimmed.isEmpty,
              trimmed.allSatisfy({ $0 >= 0x21 && $0 <= 0x7e }),
              trimmed.allSatisfy({ $0.isASCIIAlphanumeric || $0 == 0x2d }) else {
            return nil
        }
        let addressee = String(decoding: trimmed, as: UTF8.self)
        var messageBytes = Array(bytes[11...])
        var identifier: String?

        if messageBytes.count > 3,
           (messageBytes.starts(with: [0x61, 0x63, 0x6b]) || messageBytes.starts(with: [0x72, 0x65, 0x6a])) {
            let number = messageBytes.dropFirst(3)
            if (1...5).contains(number.count), number.allSatisfy(\.isASCIIAlphanumeric) {
                messageBytes = Array(messageBytes.prefix(3))
                identifier = String(decoding: number, as: UTF8.self)
            }
        }

        if identifier == nil, let brace = messageBytes.lastIndex(of: 0x7b) {
            let number = messageBytes[messageBytes.index(after: brace)...]
            if (1...5).contains(number.count), number.allSatisfy(\.isASCIIAlphanumeric) {
                identifier = String(decoding: number, as: UTF8.self)
                messageBytes = Array(messageBytes[..<brace])
            }
        }

        guard !messageBytes.isEmpty, messageBytes.count <= 67 else { return nil }
        return (addressee, String(decoding: messageBytes, as: UTF8.self), identifier)
    }

    private static func parseStatus(_ bytes: [UInt8]) -> (text: String, timestamp: APRSTimestamp?)? {
        var offset = 1
        guard let timestampResult = parseTimestamp(in: bytes, from: &offset, allowLocal: false, allowSeconds: false) else {
            return nil
        }
        let textBytes = bytes[offset...]
        guard !textBytes.isEmpty, textBytes.count <= (timestampResult.timestamp == nil ? 62 : 55) else { return nil }
        return (String(decoding: textBytes, as: UTF8.self), timestampResult.timestamp)
    }

    /// Returns nil for an invalid timestamp-shaped field; a nil timestamp with count zero means absent.
    private static func parseTimestamp(
        in bytes: [UInt8],
        from offset: inout Int,
        allowLocal: Bool,
        allowSeconds: Bool
    ) -> (timestamp: APRSTimestamp?, count: Int)? {
        guard bytes.count - offset >= 7,
              bytes[offset..<offset + 6].allSatisfy(\.isASCIIDigit) else {
            return (nil, 0)
        }
        let indicator = bytes[offset + 6]
        if indicator == 0x7a || (allowLocal && indicator == 0x2f) {
            guard let day = integer(bytes[offset..<offset + 2]), (1...31).contains(day),
                  let hour = integer(bytes[offset + 2..<offset + 4]), hour <= 23,
                  let minute = integer(bytes[offset + 4..<offset + 6]), minute <= 59 else {
                return nil
            }
            offset += 7
            return (.dayHoursMinutes(
                day: day,
                hour: hour,
                minute: minute,
                timeZone: indicator == 0x7a ? .utc : .local
            ), 7)
        }
        if allowSeconds && indicator == 0x68 {
            guard let hour = integer(bytes[offset..<offset + 2]), hour <= 23,
                  let minute = integer(bytes[offset + 2..<offset + 4]), minute <= 59,
                  let second = integer(bytes[offset + 4..<offset + 6]), second <= 59 else {
                return nil
            }
            offset += 7
            return (.hoursMinutesSeconds(hour: hour, minute: minute, second: second), 7)
        }
        return (nil, 0)
    }

    private static func parseCoordinate(
        _ bytes: ArraySlice<UInt8>,
        degreeDigits: Int,
        hemisphere: UInt8
    ) -> Double? {
        let hemispheres: [UInt8] = degreeDigits == 2 ? [0x4e, 0x53] : [0x45, 0x57]
        guard bytes.count == degreeDigits + 6,
              hemispheres.contains(hemisphere),
              bytes[bytes.startIndex + degreeDigits + 2] == 0x2e,
              bytes[bytes.startIndex + degreeDigits + 5] == hemisphere else {
            return nil
        }
        let degreeBytes = bytes[bytes.startIndex..<bytes.startIndex + degreeDigits]
        let minuteBytes = bytes[bytes.startIndex + degreeDigits..<bytes.startIndex + degreeDigits + 2]
        let hundredthBytes = bytes[bytes.startIndex + degreeDigits + 3..<bytes.startIndex + degreeDigits + 5]
        guard degreeBytes.allSatisfy(\.isASCIIDigit),
              minuteBytes.allSatisfy(\.isASCIIDigit),
              hundredthBytes.allSatisfy(\.isASCIIDigit),
              let degrees = integer(degreeBytes),
              let minutes = integer(minuteBytes), minutes <= 59,
              let hundredths = integer(hundredthBytes), hundredths <= 99 else {
            return nil
        }
        let maximumDegrees = degreeDigits == 2 ? 90 : 180
        guard degrees <= maximumDegrees,
              degrees < maximumDegrees || (minutes == 0 && hundredths == 0) else {
            return nil
        }
        let magnitude = Double(degrees) + Double(minutes) / 60 + Double(hundredths) / 6_000
        return hemisphere == 0x4e || hemisphere == 0x45 ? magnitude : -magnitude
    }

    private static func parseCourseSpeedField(_ bytes: ArraySlice<UInt8>) -> Int? {
        guard bytes.allSatisfy(\.isASCIIDigit) else { return nil }
        return integer(bytes)
    }

    private static func isCourseSpeedByte(_ byte: UInt8) -> Bool {
        byte.isASCIIDigit || isUnknownCourseSpeedByte(byte)
    }

    private static func isUnknownCourseSpeedByte(_ byte: UInt8) -> Bool {
        byte == 0x2e || byte == 0x20
    }

    private static func altitudeAndComment(_ value: String) -> (altitudeFeet: Double?, comment: String?) {
        var searchStart = value.startIndex
        while searchStart < value.endIndex,
              let range = value.range(of: "/A=", range: searchStart..<value.endIndex) {
            let numberStart = range.upperBound
            guard let numberEnd = value.index(numberStart, offsetBy: 6, limitedBy: value.endIndex) else {
                searchStart = numberStart
                continue
            }
            let number = value[numberStart..<numberEnd]
            if number.allSatisfy(\.isASCII), number.allSatisfy({ $0 >= "0" && $0 <= "9" }),
               let altitude = Double(number) {
                var comment = value
                comment.removeSubrange(range.lowerBound..<numberEnd)
                return (altitude, comment.isEmpty ? nil : comment)
            }
            searchStart = numberEnd
        }
        return (nil, value.isEmpty ? nil : value)
    }

    private static func decodeBase91(_ bytes: ArraySlice<UInt8>) -> Int? {
        guard !bytes.isEmpty, bytes.allSatisfy({ $0 >= 0x21 && $0 <= 0x7b }) else { return nil }
        return bytes.reduce(0) { $0 * 91 + Int($1 - 33) }
    }

    private static func integer(_ bytes: ArraySlice<UInt8>) -> Int? {
        guard !bytes.isEmpty, bytes.allSatisfy(\.isASCIIDigit) else { return nil }
        return bytes.reduce(0) { $0 * 10 + Int($1 - 48) }
    }

    private static func printableASCII(_ byte: UInt8) -> Character? {
        guard byte >= 0x21, byte <= 0x7e else { return nil }
        return Character(UnicodeScalar(byte))
    }

    private static func text(_ bytes: ArraySlice<UInt8>) -> String {
        String(decoding: bytes, as: UTF8.self)
    }
}

private extension UInt8 {
    var isASCIIDigit: Bool { self >= 0x30 && self <= 0x39 }
    var isASCIIAlphanumeric: Bool {
        isASCIIDigit || (self >= 0x41 && self <= 0x5a) || (self >= 0x61 && self <= 0x7a)
    }
}
