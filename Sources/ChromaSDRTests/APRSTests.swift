import ChromaSDRCore
import Foundation

private enum APRSFixture {
    static func address(_ text: String) -> [UInt8] {
        var bytes = Array(text.uppercased().utf8.prefix(6)).map { $0 << 1 }
        while bytes.count < 6 { bytes.append(0x40) }
        bytes.append(0x60)
        return bytes
    }

    static func packet(
        _ information: String,
        control: UInt8 = 0x03,
        pid: UInt8? = 0xf0
    ) throws -> AX25Packet {
        try packet(Array(information.utf8), control: control, pid: pid)
    }

    static func packet(
        _ information: [UInt8],
        destination: [UInt8]? = nil,
        sourceSSID: UInt8 = 0,
        control: UInt8 = 0x03,
        pid: UInt8? = 0xf0
    ) throws -> AX25Packet {
        guard destination == nil || destination?.count == 7 else {
            throw TestFailure("Expected a seven-byte destination address")
        }
        var bytes = (destination ?? address("APRS")) + address("N0CALL")
        bytes[13] |= (sourceSSID << 1) | 1
        bytes.append(control)
        if let pid { bytes.append(pid) }
        bytes += information
        let checksum = AX25CRC.compute(bytes)
        bytes.append(UInt8(truncatingIfNeeded: checksum))
        bytes.append(UInt8(truncatingIfNeeded: checksum >> 8))
        return try AX25Packet.parse(Data(bytes))
    }
}

private func parseAPRS(_ text: String) throws -> APRSInformation {
    guard let information = APRSInformation.parse(try APRSFixture.packet(text)) else {
        throw TestFailure("Expected APRS information from \(text)")
    }
    return information
}

private func expectInvalidAPRS(_ text: String) throws {
    let packet = try APRSFixture.packet(text)
    try expect(APRSInformation.parse(packet) == nil, text)
}

private func parseMicE(_ destination: String, _ information: [UInt8]) throws -> APRSMicE {
    let packet = try APRSFixture.packet(
        information,
        destination: APRSFixture.address(destination)
    )
    guard case let .micE(micE) = APRSInformation.parse(packet) else {
        throw TestFailure("Expected Mic-E information from \(destination)")
    }
    return micE
}

private func expectInvalidMicE(_ destination: String, _ information: [UInt8]) throws {
    let packet = try APRSFixture.packet(
        information,
        destination: APRSFixture.address(destination)
    )
    try expect(APRSInformation.parse(packet) == nil, destination)
}

public func aprsTests() -> [TestCase] {
    [
        TestCase(name: "APRS validates UI control PID and printable information") {
            let invalidFrames: [(control: UInt8, pid: UInt8?)] = [(0x01, nil), (0x02, 0xf0), (0x13, 0xf0)]
            for frame in invalidFrames {
                let packet = try APRSFixture.packet([], control: frame.control, pid: frame.pid)
                try expect(APRSInformation.parse(packet) == nil)
            }
            let wrongPID = try APRSFixture.packet("!4903.50N/07201.75W-", pid: 0xcf)
            try expect(APRSInformation.parse(wrongPID) == nil)
            let empty = try APRSFixture.packet("")
            try expect(APRSInformation.parse(empty) == nil)
            let binary = try APRSFixture.packet([0x21, 0xff])
            try expect(APRSInformation.parse(binary) == nil)
            let pollFinal = try APRSFixture.packet("!4903.50N/07201.75W-", control: 0x13)
            try expect(APRSInformation.parse(pollFinal) != nil)
        },
        TestCase(name: "APRS accepts a terminal CR or CRLF and preserves the AX.25 payload") {
            for suffix in ["\r", "\r\n"] {
                let text = ">122345zMoving" + suffix
                let packet = try APRSFixture.packet(text)
                try expectEqual(APRSInformation.parse(packet), .status(
                    text: "Moving", timestamp: .dayHoursMinutes(day: 12, hour: 23, minute: 45, timeZone: .utc)
                ))
                try expectEqual(packet.information, Data(text.utf8))
                let micE = try parseMicE("S32UVT", Array(("'(a.n\"Oj/Returning" + suffix).utf8))
                try expectEqual(micE.statusText, "Returning")
            }
            for invalid in ["\r", "\r\n", ">embedded\rcontrol", ">double\r\r", ">lone\n"] {
                try expectInvalidAPRS(invalid)
            }
        },
        TestCase(name: "APRS Mic-E analog channel bytes can end in CR or CRLF") {
            for channels: [UInt8] in [[1, 2, 3, 4, 13], [1, 2, 3, 13, 10]] {
                let payload = Array("`(a.n\"Oj/".utf8) + [0x1d] + channels
                for suffix: [UInt8] in [[], [13], [13, 10]] {
                    let micE = try parseMicE("S32UVT", payload + suffix)
                    try expectEqual(micE.telemetry?.analogChannels, channels.map { Optional(Int($0)) })
                }
            }
        },
        TestCase(name: "APRS NMEA RMC verifies its own checksum and resolves the tracker symbol") {
            let sentence = "$GPRMC,123519,A,4807.038,N,01131.000,E,022.4,084.4,230394,003.1,W*6A\r\n"
            for (destination, symbol) in [("GPSLJ", "j"), ("GPSMV", ">"), ("GPSC74", "j"), ("GPS", "U")] {
                let packet = try APRSFixture.packet(
                    Array(sentence.utf8), destination: APRSFixture.address(destination), sourceSSID: 2
                )
                guard case let .position(fix) = APRSInformation.parse(packet) else {
                    throw TestFailure("Expected GPS RMC position")
                }
                try expectNear(fix.latitudeDegrees, 48 + 7.038 / 60, tolerance: 1e-12)
                try expectNear(fix.longitudeDegrees, 11 + 31.000 / 60, tolerance: 1e-12)
                try expectEqual(fix.timestamp, .hoursMinutesSeconds(hour: 12, minute: 35, second: 19))
                try expectEqual(fix.symbolTable, "/")
                try expectEqual(fix.symbolCode, Character(symbol))
                try expectEqual(fix.speedKnots, 22.4)
                try expectEqual(fix.courseDegrees, 84)
                try expect(fix.altitudeFeet == nil && !fix.isCompressed)
            }
            guard case let .position(pole) = try parseAPRS("$GPRMC,000000,A,9000.0,N,18000.0,E,,,010121,,,A*73") else {
                throw TestFailure("Expected GPS RMC position with optional fields absent")
            }
            try expectEqual(pole.latitudeDegrees, 90)
            try expectEqual(pole.longitudeDegrees, 180)
            try expect(pole.speedKnots == nil && pole.courseDegrees == nil)
        },
        TestCase(name: "APRS NMEA GGA retains fractional minutes and signed altitude without inferring motion") {
            guard case let .position(fix) = try parseAPRS(
                "$GPGGA,235950.7,4032.75016,S,12345.625417,W,2,08,0.9,-15.24,M,48.1,M,,*4E\r"
            ) else { throw TestFailure("Expected GPS GGA position") }
            try expectNear(fix.latitudeDegrees, -40 - 32.75016 / 60, tolerance: 1e-12)
            try expectNear(fix.longitudeDegrees, -123 - 45.625417 / 60, tolerance: 1e-12)
            try expectEqual(fix.timestamp, .hoursMinutesSeconds(hour: 23, minute: 59, second: 50))
            try expectNear(fix.altitudeFeet ?? 0, -50, tolerance: 1e-12)
            try expect(fix.speedKnots == nil && fix.courseDegrees == nil)
            guard case let .position(zero) = try parseAPRS("$GPGGA,020309,0000.0,N,00000.0,E,1,05,1.0,,,,,,*7E") else {
                throw TestFailure("Expected GPS GGA position without altitude")
            }
            try expect(zero.altitudeFeet == nil)
        },
        TestCase(name: "APRS NMEA rejects damaged checksums invalid fixes and malformed fields") {
            let rmc = "GPRMC,123519,A,4807.038,N,01131.000,E,022.4,084.4,230394,003.1,W,A"
            let gga = "GPGGA,235950.7,4032.75016,S,12345.625417,W,2,08,0.9,-15.24,M,48.1,M,,"
            for suffix in ["", "*", "*0G", "*00", "*000"] {
                try expectInvalidAPRS("$" + rmc + suffix)
            }
            for (sentence, index, replacement) in [
                (rmc, 1, "240000"), (rmc, 1, "135960"), (rmc, 1, "123519..0"), (rmc, 2, "V"),
                (rmc, 3, "9000.001"), (rmc, 3, "4960.0"), (rmc, 3, "123.4"), (rmc, 4, "E"),
                (rmc, 5, "18000.001"), (rmc, 5, "18100.0"), (rmc, 6, "S"), (rmc, 7, "-1.2"),
                (rmc, 8, "360.1"), (rmc, 9, "XXXXXX"), (rmc, 9, "310299"), (rmc, 9, "291300"),
                (rmc, 9, "290201"), (rmc, 10, "181"), (rmc, 11, "N"), (rmc, 12, "N"),
                (gga, 6, "0"), (gga, 6, "8"), (gga, 7, "00"), (gga, 7, "xx"), (gga, 8, "bad"),
                (gga, 9, "1e2"), (gga, 9, "nan"), (gga, 10, "F"), (gga, 11, "-1.a"),
                (gga, 12, "Z"), (gga, 13, "-1.0"), (gga, 14, "A")
            ] {
                var fields = sentence.components(separatedBy: ",")
                fields[index] = replacement
                let body = fields.joined(separator: ",")
                let checksum = body.utf8.reduce(UInt8(0), ^)
                try expectInvalidAPRS("$" + body + String(format: "*%02X", checksum))
            }
            try expectEqual(try parseAPRS("$OTHER"), .other(rawText: "$OTHER"))
        },
        TestCase(name: "APRS parses the standard uncompressed position example") {
            guard case let .position(position) = try parseAPRS("!4903.50N/07201.75W-Test 001234") else {
                throw TestFailure("Expected position")
            }
            try expectNear(position.latitudeDegrees, 49 + 3.5 / 60, tolerance: 1e-12)
            try expectNear(position.longitudeDegrees, -(72 + 1.75 / 60), tolerance: 1e-12)
            try expectEqual(position.symbolTable, "/")
            try expectEqual(position.symbolCode, "-")
            try expectEqual(position.comment, "Test 001234")
            try expect(position.timestamp == nil)
            try expect(position.courseDegrees == nil && position.speedKnots == nil && position.altitudeFeet == nil)
            try expect(!position.isCompressed)
        },
        TestCase(name: "APRS parses south east coordinates and alternate symbols") {
            guard case let .position(position) = try parseAPRS("!3352.12S\\15112.34Ekdown under") else {
                throw TestFailure("Expected position")
            }
            try expectNear(position.latitudeDegrees, -(33 + 52.12 / 60), tolerance: 1e-12)
            try expectNear(position.longitudeDegrees, 151 + 12.34 / 60, tolerance: 1e-12)
            try expectEqual(position.symbolTable, "\\")
            try expectEqual(position.symbolCode, "k")
            try expectEqual(position.comment, "down under")
        },
        TestCase(name: "APRS accepts exact latitude and longitude boundaries") {
            guard case let .position(position) = try parseAPRS("!9000.00N/18000.00E_") else {
                throw TestFailure("Expected position")
            }
            try expectNear(position.latitudeDegrees, 90, tolerance: 1e-12)
            try expectNear(position.longitudeDegrees, 180, tolerance: 1e-12)
            try expectEqual(position.symbolCode, "_")
        },
        TestCase(name: "APRS parses zulu local and seconds position timestamps") {
            guard case let .position(zulu) = try parseAPRS("@092345z4903.50N/07201.75W>comment") else {
                throw TestFailure("Expected zulu position")
            }
            try expectEqual(zulu.timestamp, .dayHoursMinutes(day: 9, hour: 23, minute: 45, timeZone: .utc))
            try expectEqual(zulu.comment, "comment")

            guard case let .position(local) = try parseAPRS("/092345/4903.50N/07201.75W>") else {
                throw TestFailure("Expected local position")
            }
            try expectEqual(local.timestamp, .dayHoursMinutes(day: 9, hour: 23, minute: 45, timeZone: .local))

            guard case let .position(seconds) = try parseAPRS("=234517h4903.50N/07201.75W>") else {
                throw TestFailure("Expected seconds position")
            }
            try expectEqual(seconds.timestamp, .hoursMinutesSeconds(hour: 23, minute: 45, second: 17))

            guard case let .position(exclaimTimestamp) = try parseAPRS("!122345z4903.50N/07201.75W_088/036/A=001234Ridge") else {
                throw TestFailure("Expected exclamatory timestamped position")
            }
            try expectEqual(exclaimTimestamp.timestamp, .dayHoursMinutes(day: 12, hour: 23, minute: 45, timeZone: .utc))
            try expectEqual(exclaimTimestamp.comment, "Ridge")
        },
        TestCase(name: "APRS parses uncompressed course speed altitude and comment") {
            guard case let .position(position) = try parseAPRS("=4903.50N/07201.75W>088/036/A=001234Test") else {
                throw TestFailure("Expected position")
            }
            try expectEqual(position.courseDegrees, 88)
            try expectEqual(position.speedKnots, 36)
            try expectEqual(position.altitudeFeet, 1_234)
            try expectEqual(position.comment, "Test")
        },
        TestCase(name: "APRS handles course speed sentinels and ordinary slash comments") {
            guard case let .position(stationary) = try parseAPRS("!4903.50N/07201.75W>315/000") else {
                throw TestFailure("Expected stationary position")
            }
            try expectEqual(stationary.courseDegrees, 315)
            try expectEqual(stationary.speedKnots, 0)

            guard case let .position(unknown) = try parseAPRS("!4903.50N/07201.75W>.../...") else {
                throw TestFailure("Expected unknown course speed")
            }
            try expect(unknown.courseDegrees == nil && unknown.speedKnots == nil)

            guard case let .position(zero) = try parseAPRS("!4903.50N/07201.75W>000/000") else {
                throw TestFailure("Expected zero-sentinel position")
            }
            try expect(zero.courseDegrees == nil && zero.speedKnots == nil)

            guard case let .position(comment) = try parseAPRS("!4903.50N/07201.75W-abc/def") else {
                throw TestFailure("Expected commented position")
            }
            try expectEqual(comment.comment, "abc/def")
        },
        TestCase(name: "APRS parses the chapter 9 compressed position vector") {
            guard case let .position(position) = try parseAPRS("=/5L!!<*e7>{?!") else {
                throw TestFailure("Expected compressed position")
            }
            try expectNear(position.latitudeDegrees, 49.5, tolerance: 1e-12)
            try expectNear(position.longitudeDegrees, -180 + 20_427_156.0 / 190_463, tolerance: 1e-12)
            try expectEqual(position.symbolTable, "/")
            try expectEqual(position.symbolCode, ">")
            try expect(position.courseDegrees == nil && position.speedKnots == nil && position.altitudeFeet == nil)
            try expect(position.comment == nil)
            try expect(position.isCompressed)
        },
        TestCase(name: "APRS parses compressed course and speed") {
            guard case let .position(position) = try parseAPRS("=/5L!!<*e7>7P[") else {
                throw TestFailure("Expected compressed course speed")
            }
            try expectEqual(position.courseDegrees, 88)
            try expectNear(position.speedKnots ?? 0, pow(1.08, 47) - 1, tolerance: 1e-12)
        },
        TestCase(name: "APRS parses compressed south east coordinates and no-data trailer") {
            // APRS101 base-91 formula for 33.5 S, 151.25 E; longitude is quantized to the wire grid.
            guard case let .position(position) = try parseAPRS("!\\_H!!tbe7> sT") else {
                throw TestFailure("Expected compressed southeast position")
            }
            try expectNear(position.latitudeDegrees, -33.5, tolerance: 1e-12)
            try expectNear(position.longitudeDegrees, -180 + 63_090_868.0 / 190_463, tolerance: 1e-12)
            try expectEqual(position.symbolTable, "\\")
            try expect(position.courseDegrees == nil && position.speedKnots == nil && position.altitudeFeet == nil)
        },
        TestCase(name: "APRS parses the chapter 9 compressed altitude vector") {
            guard case let .position(position) = try parseAPRS("!/5L!!<*e7>S]S") else {
                throw TestFailure("Expected compressed altitude")
            }
            try expectEqual(position.altitudeFeet, 10_004)
            try expect(position.courseDegrees == nil && position.speedKnots == nil)
        },
        TestCase(name: "APRS parses compressed timestamps symbols and comments") {
            guard case let .position(position) = try parseAPRS("@092345z\\5L!!<*e7>7P[Balloon") else {
                throw TestFailure("Expected compressed position")
            }
            try expectEqual(position.timestamp, .dayHoursMinutes(day: 9, hour: 23, minute: 45, timeZone: .utc))
            try expectEqual(position.symbolTable, "\\")
            try expectEqual(position.symbolCode, ">")
            try expectEqual(position.comment, "Balloon")
            try expect(position.isCompressed)
        },
        TestCase(name: "APRS parses message addressees text and identifiers") {
            guard case let .message(addressee, text, identifier) = try parseAPRS(":N0CALL   :Testing{003") else {
                throw TestFailure("Expected message")
            }
            try expectEqual(addressee, "N0CALL")
            try expectEqual(text, "Testing")
            try expectEqual(identifier, "003")

            guard case let .message(plainAddressee, plainText, plainIdentifier) = try parseAPRS(":N0DEST   :Hello") else {
                throw TestFailure("Expected plain message")
            }
            try expectEqual(plainAddressee, "N0DEST")
            try expectEqual(plainText, "Hello")
            try expect(plainIdentifier == nil)
        },
        TestCase(name: "APRS parses acknowledgements and five-character message identifiers") {
            guard case let .message(ackAddressee, ackText, ackIdentifier) = try parseAPRS(":N1CALL-14:ack003") else {
                throw TestFailure("Expected acknowledgement")
            }
            try expectEqual(ackAddressee, "N1CALL-14")
            try expectEqual(ackText, "ack")
            try expectEqual(ackIdentifier, "003")

            guard case let .message(_, text, identifier) = try parseAPRS(":N0CALL   :hello{123456") else {
                throw TestFailure("Expected message text")
            }
            try expectEqual(text, "hello{123456")
            try expect(identifier == nil)
        },
        TestCase(name: "APRS rejects malformed message envelopes") {
            for text in [
                ":TOOLONGADDR:hi",
                ":N0CALL   Hello",
                ":N0CALL   :",
                ":BAD CALL :hi"
            ] {
                try expectInvalidAPRS(text)
            }
        },
        TestCase(name: "APRS parses status text and zulu status timestamps") {
            guard case let .status(text, timestamp) = try parseAPRS(">Balloon ascending through 5000m") else {
                throw TestFailure("Expected status")
            }
            try expectEqual(text, "Balloon ascending through 5000m")
            try expect(timestamp == nil)

            guard case let .status(timedText, timedTimestamp) = try parseAPRS(">092345zBalloon") else {
                throw TestFailure("Expected timestamped status")
            }
            try expectEqual(timedText, "Balloon")
            try expectEqual(timedTimestamp, .dayHoursMinutes(day: 9, hour: 23, minute: 45, timeZone: .utc))

            guard case let .status(regressionText, regressionTimestamp) = try parseAPRS(">122345zRidge station online") else {
                throw TestFailure("Expected timestamped status regression")
            }
            try expectEqual(regressionText, "Ridge station online")
            try expectEqual(regressionTimestamp, .dayHoursMinutes(day: 12, hour: 23, minute: 45, timeZone: .utc))
        },
        TestCase(name: "APRS parses live and killed object reports") {
            guard case let .object(live) = try parseAPRS(";WA2PNU   *050457z4051.72N/07325.53W]BBS & FlexNet 145.070 MHz ActonEOC") else {
                throw TestFailure("Expected live object")
            }
            try expectEqual(live.name, "WA2PNU")
            try expect(live.isLive)
            try expectEqual(live.timestamp, .dayHoursMinutes(day: 5, hour: 4, minute: 57, timeZone: .utc))
            try expectNear(live.position.latitudeDegrees, 40 + 51.72 / 60, tolerance: 1e-12)
            try expectNear(live.position.longitudeDegrees, -(73 + 25.53 / 60), tolerance: 1e-12)
            try expectEqual(live.position.symbolCode, "]")
            try expectEqual(live.position.comment, "BBS & FlexNet 145.070 MHz ActonEOC")

            guard case let .object(dead) = try parseAPRS(";ActonEOC _070352z4229.20N/07125.95WoFire, EMS, Police, Heli-pad, Dial 911") else {
                throw TestFailure("Expected killed object")
            }
            try expectEqual(dead.name, "ActonEOC")
            try expect(!dead.isLive)
            try expectEqual(dead.timestamp, .dayHoursMinutes(day: 7, hour: 3, minute: 52, timeZone: .utc))
            try expectEqual(dead.position.comment, "Fire, EMS, Police, Heli-pad, Dial 911")
        },
        TestCase(name: "APRS parses compressed objects without timestamps") {
            guard case let .object(object) = try parseAPRS(";FLIGHTPTH*/5L!!<*e7>7P[Ridge") else {
                throw TestFailure("Expected compressed object")
            }
            try expectEqual(object.name, "FLIGHTPTH")
            try expect(object.isLive && object.timestamp == nil)
            try expect(object.position.isCompressed)
            try expectEqual(object.position.courseDegrees, 88)
            try expectEqual(object.position.comment, "Ridge")
        },
        TestCase(name: "APRS parses live and killed item reports without timestamps") {
            guard case let .item(live) = try parseAPRS(")I91 3N!4903.50N/07201.75Wm{55}") else {
                throw TestFailure("Expected live item")
            }
            try expectEqual(live.name, "I91 3N")
            try expect(live.isLive)
            try expectEqual(live.position.comment, "{55}")

            guard case let .item(dead) = try parseAPRS(")FirstAid_3352.12S\\15112.34Ekdown under") else {
                throw TestFailure("Expected killed item")
            }
            try expectEqual(dead.name, "FirstAid")
            try expect(!dead.isLive)
            try expectNear(dead.position.latitudeDegrees, -(33 + 52.12 / 60), tolerance: 1e-12)
            try expectEqual(dead.position.comment, "down under")
        },
        TestCase(name: "APRS rejects malformed object and item names states timestamps and positions") {
            for text in [
                ";SHORT*050457z4903.50N/07201.75W-",
                ";OBJECT   !050457z4903.50N/07201.75W-",
                ";OBJECT   *002345z4903.50N/07201.75W-",
                ";OBJECT   *050457z9100.00N/07201.75W-",
                ")AB!4903.50N/07201.75W-",
                ")TENCHARNAM!4903.50N/07201.75W-",
                ")ITEM*4903.50N/07201.75W-",
                ")ITEM_092345z4903.50N/07201.75W-",
                ")ITEM!4960.00N/07201.75W-"
            ] {
                try expectInvalidAPRS(text)
            }
        },
        TestCase(name: "APRS parses complete positioned weather reports") {
            let raw = "@091842z4256.20N/07049.42W_310/004g015t081r000p033P002h54b10001/- Hampton, NH Wx"
            guard case let .weather(weather) = try parseAPRS(raw) else {
                throw TestFailure("Expected complete weather report")
            }
            try expectEqual(weather.rawText, raw)
            try expectEqual(weather.timestamp, .dayHoursMinutes(day: 9, hour: 18, minute: 42, timeZone: .utc))
            try expectEqual(weather.position?.symbolCode, "_")
            try expect(weather.position?.courseDegrees == nil && weather.position?.speedKnots == nil)
            try expectEqual(weather.windDirectionDegrees, 310)
            try expectEqual(weather.windSpeedMph, 4)
            try expectEqual(weather.gustSpeedMph, 15)
            try expectEqual(weather.temperatureFahrenheit, 81)
            try expectEqual(weather.rainfallLastHourInches, 0)
            try expectNear(weather.rainfallLast24HoursInches ?? 0, 0.33, tolerance: 1e-12)
            try expectNear(weather.rainfallSinceMidnightInches ?? 0, 0.02, tolerance: 1e-12)
            try expectEqual(weather.humidityPercent, 54)
            try expect(weather.snowfallLast24HoursInches == nil)
            try expectEqual(weather.comment, "/- Hampton, NH Wx")
        },
        TestCase(name: "APRS parses negative temperatures snowfall unknown values and full humidity") {
            guard case let .weather(weather) = try parseAPRS("!4256.20N/07049.42W_.../...g...t-07r012p345P006h00s008Snow") else {
                throw TestFailure("Expected weather report with negative temperature")
            }
            try expect(weather.windDirectionDegrees == nil && weather.windSpeedMph == nil)
            try expect(weather.gustSpeedMph == nil)
            try expectEqual(weather.temperatureFahrenheit, -7)
            try expectNear(weather.rainfallLastHourInches ?? 0, 0.12, tolerance: 1e-12)
            try expectNear(weather.rainfallLast24HoursInches ?? 0, 3.45, tolerance: 1e-12)
            try expectNear(weather.rainfallSinceMidnightInches ?? 0, 0.06, tolerance: 1e-12)
            try expectEqual(weather.humidityPercent, 100)
            try expectNear(weather.snowfallLast24HoursInches ?? 0, 0.08, tolerance: 1e-12)
            try expectEqual(weather.comment, "Snow")
        },
        TestCase(name: "APRS parses prefixed wind fields and compressed positioned weather") {
            guard case let .weather(rawWind) = try parseAPRS("!4903.50N/07201.75W_c220s000g015t081r000p033P002h54MacAPRS") else {
                throw TestFailure("Expected prefixed weather wind")
            }
            try expectEqual(rawWind.windDirectionDegrees, 220)
            try expectEqual(rawWind.windSpeedMph, 0)
            try expect(rawWind.position?.courseDegrees == nil && rawWind.position?.speedKnots == nil)
            try expectEqual(rawWind.comment, "MacAPRS")

            guard case let .weather(compressed) = try parseAPRS("@092345z/5L!!<*e7_7P[g010t072h45Ridge") else {
                throw TestFailure("Expected compressed weather")
            }
            try expect(compressed.position?.isCompressed == true)
            try expect(compressed.position?.courseDegrees == nil && compressed.position?.speedKnots == nil)
            try expectEqual(compressed.windDirectionDegrees, 88)
            try expectNear(compressed.windSpeedMph ?? 0, pow(1.08, 47) - 1, tolerance: 1e-12)
            try expectEqual(compressed.temperatureFahrenheit, 72)
            try expectEqual(compressed.comment, "Ridge")
        },
        TestCase(name: "APRS parses positionless raw weather and preserves generic raw payloads") {
            let raw = "_10090556c...s...g...t...P012Jim"
            guard case let .weather(weather) = try parseAPRS(raw) else {
                throw TestFailure("Expected positionless weather")
            }
            try expect(weather.position == nil)
            try expectEqual(weather.timestamp, .monthDayHoursMinutes(month: 10, day: 9, hour: 5, minute: 56))
            try expectEqual(weather.rawText, raw)
            try expectEqual(weather.rainfallSinceMidnightInches, 0.12)
            try expectEqual(weather.comment, "Jim")

            guard case let .weather(generic) = try parseAPRS("_weather payload") else {
                throw TestFailure("Expected generic positionless weather")
            }
            try expect(generic.position == nil && generic.timestamp == nil)
            try expectEqual(generic.rawText, "_weather payload")
            try expectEqual(generic.comment, "weather payload")
            try expectEqual(try parseAPRS("$weather payload"), .other(rawText: "$weather payload"))
        },
        TestCase(name: "APRS preserves zero weather values") {
            guard case let .weather(weather) = try parseAPRS("_10090556c220s000g000t000r000p000P000s000h00") else {
                throw TestFailure("Expected zero-valued weather")
            }
            try expectEqual(weather.windSpeedMph, 0)
            try expectEqual(weather.gustSpeedMph, 0)
            try expectEqual(weather.temperatureFahrenheit, 0)
            try expectEqual(weather.rainfallLastHourInches, 0)
            try expectEqual(weather.rainfallLast24HoursInches, 0)
            try expectEqual(weather.rainfallSinceMidnightInches, 0)
            try expectEqual(weather.snowfallLast24HoursInches, 0)
            try expectEqual(weather.humidityPercent, 100)
        },
        TestCase(name: "APRS rejects malformed weather timestamps and fields") {
            for text in [
                "_13090556c220s004g015t081",
                "_10092556c220s004g015t081",
                "_10090556c220s0040g015t081",
                "!4256.20N/07049.42W_361/004g015t081",
                "!4256.20N/07049.42W_220/004g15t081",
                "!4256.20N/07049.42W_220/004g015t1AB",
                "!4256.20N/07049.42W_220/004g015t-00",
                "!4256.20N/07049.42W_220/004g015r1000",
                "!4256.20N/07049.42W_220/004g015h100",
                "!4256.20N/07049.42W_220/004g015s1000",
                "!4256.20N/07049.42W_220/004h50h51",
                "!4960.00N/07049.42W_220/004g015t081"
            ] {
                try expectInvalidAPRS(text)
            }
        },
        TestCase(name: "APRS retains unknown valid payloads as raw other information") {
            try expectEqual(try parseAPRS("#OBJECT:raw text"), .other(rawText: "#OBJECT:raw text"))
            try expectEqual(
                try parseAPRS("<SOURCE>DEST,path:payload"),
                .other(rawText: "<SOURCE>DEST,path:payload")
            )
            try expectEqual(try parseAPRS("$weather payload"), .other(rawText: "$weather payload"))
        },
        TestCase(name: "APRS rejects malformed and out-of-range uncompressed coordinates") {
            for text in [
                "!9100.00N/07201.75W-",
                "!4903.50N/18101.00W-",
                "!4960.00N/07201.75W-",
                "!9000.01N/07201.75W-",
                "!4903.50X/07201.75W-",
                "!4903.50N/07201.75",
                "!49x3.50N/07201.75W-",
                "!4903.50N/07201.75W>361/010"
            ] {
                try expectInvalidAPRS(text)
            }
        },
        TestCase(name: "APRS rejects invalid position and status timestamps") {
            for text in [
                "@002345z4903.50N/07201.75W-",
                "@092400z4903.50N/07201.75W-",
                "@092360z4903.50N/07201.75W-",
                "=234560h4903.50N/07201.75W-",
                "!123456z4903.50N/07201.75W-",
                ">123456zstatus",
                ">002345zstatus"
            ] {
                try expectInvalidAPRS(text)
            }
        },
        TestCase(name: "APRS rejects invalid compressed lengths base91 and coordinate ranges") {
            for text in [
                "!/5L!!<*e7>7P",
                "!/5L!!<*e7>7P|",
                "!/5L!|<*e7>7P[",
                "!/{{{{!!!!>7P[",
                "!/5L!!{{{{>7P["
            ] {
                try expectInvalidAPRS(text)
            }
        },
        TestCase(name: "APRS decodes the Mic-E worked position and standard message vector") {
            let micE = try parseMicE("S32UVT", Array("`(a.n\"Oj/Returning".utf8))
            try expectNear(micE.position.latitudeDegrees, 33 + 25.64 / 60, tolerance: 1e-12)
            try expectNear(micE.position.longitudeDegrees, -(112 + 9.18 / 60), tolerance: 1e-12)
            try expectEqual(micE.position.speedKnots, 20)
            try expectEqual(micE.position.courseDegrees, 251)
            try expectEqual(micE.position.symbolTable, "/")
            try expectEqual(micE.position.symbolCode, "j")
            try expectEqual(micE.message, .standard(3))
            try expectEqual(micE.statusText, "Returning")
            try expect(micE.isCurrentGPS)
            try expectEqual(micE.position.latitudeAmbiguityDigits, 0)
            try expectEqual(micE.position.longitudeAmbiguityDigits, 0)
            try expect(micE.position.isCompressed)
        },
        TestCase(name: "APRS decodes the literal APRS101 Mic-E information example") {
            let micE = try parseMicE("S32UVT", Array("`(_fn\"Oj/".utf8))
            try expectNear(micE.position.latitudeDegrees, 33 + 25.64 / 60, tolerance: 1e-12)
            try expectNear(micE.position.longitudeDegrees, -(112 + 7.74 / 60), tolerance: 1e-12)
            try expectEqual(micE.position.speedKnots, 20)
            try expectEqual(micE.position.courseDegrees, 251)
            try expectEqual(micE.message, .standard(3))
        },
        TestCase(name: "APRS decodes both APRS101 Mic-E speed and course encodings") {
            let standard = try parseMicE("S32UVT", Array("`(a.t]zj/".utf8))
            try expectEqual(standard.position.speedKnots, 86)
            try expectEqual(standard.position.courseDegrees, 194)

            let alternate = try parseMicE("S32UVT", Array("`(a.$Yzj/".utf8))
            try expectEqual(alternate.position.speedKnots, 86)
            try expectEqual(alternate.position.courseDegrees, 194)
        },
        TestCase(name: "APRS decodes Mic-E emergency custom and mixed message bits") {
            let emergency = try parseMicE("332UVT", Array("`(a.n\"Oj/".utf8))
            try expectEqual(emergency.message, .emergency)

            let custom = try parseMicE("D32UVT", Array("`(a.n\"Oj/".utf8))
            try expectEqual(custom.message, .custom(3))

            let customTwo = try parseMicE("F2DUVT", Array("`(a.n\"Oj/".utf8))
            try expectEqual(customTwo.message, .custom(2))

            let mixed = try parseMicE("SD2UVT", Array("`(a.n\"Oj/".utf8))
            try expectEqual(mixed.message, .unknown)
        },
        TestCase(name: "APRS decodes Mic-E hemispheres and longitude offset") {
            let southEast = try parseMicE("332564", Array("`(a.n\"Oj/".utf8))
            try expectNear(southEast.position.latitudeDegrees, -(33 + 25.64 / 60), tolerance: 1e-12)
            try expectNear(southEast.position.longitudeDegrees, 12 + 9.18 / 60, tolerance: 1e-12)
            try expectEqual(southEast.message, .emergency)

            let northEastOffset = try parseMicE("S32UV4", Array("`(a.n\"Oj/".utf8))
            try expectNear(northEastOffset.position.longitudeDegrees, 112 + 9.18 / 60, tolerance: 1e-12)

            let northWestNoOffset = try parseMicE("S32U6T", Array("`(a.n\"Oj/".utf8))
            try expectNear(northWestNoOffset.position.longitudeDegrees, -(12 + 9.18 / 60), tolerance: 1e-12)
        },
        TestCase(name: "APRS preserves Mic-E position ambiguity") {
            let micE = try parseMicE("T4SQZZ", Array("`(_fn\"Oj/".utf8))
            try expectNear(micE.position.latitudeDegrees, 44 + 31.0 / 60, tolerance: 1e-12)
            try expectNear(micE.position.longitudeDegrees, -(112 + 7.0 / 60), tolerance: 1e-12)
            try expectEqual(micE.position.latitudeAmbiguityDigits, 2)
            try expectEqual(micE.position.longitudeAmbiguityDigits, 2)
            try expectEqual(micE.message, .standard(2))

            let oneDigit = try parseMicE("44154L", Array("`(a.n\"Oj/".utf8))
            try expectNear(oneDigit.position.latitudeDegrees, -(44 + 15.4 / 60), tolerance: 1e-12)
            try expectNear(oneDigit.position.longitudeDegrees, 12 + 9.1 / 60, tolerance: 1e-12)
            try expectEqual(oneDigit.position.latitudeAmbiguityDigits, 1)
            try expectEqual(oneDigit.position.longitudeAmbiguityDigits, 1)
        },
        TestCase(name: "APRS preserves four-digit Mic-E ambiguity and L latitude digits") {
            let fourDigits = try parseMicE("T4ZZZZ", Array("`(_fn\"Oj/".utf8))
            try expectNear(fourDigits.position.latitudeDegrees, 44, tolerance: 1e-12)
            try expectNear(fourDigits.position.longitudeDegrees, -112, tolerance: 1e-12)
            try expectEqual(fourDigits.position.latitudeAmbiguityDigits, 4)
            try expectEqual(fourDigits.position.longitudeAmbiguityDigits, 4)
            try expectEqual(fourDigits.message, .standard(2))

            let latinDigits = try parseMicE("44LLLL", Array("`(a.n\"Oj/".utf8))
            try expectNear(latinDigits.position.latitudeDegrees, -44, tolerance: 1e-12)
            try expectNear(latinDigits.position.longitudeDegrees, 12, tolerance: 1e-12)
            try expectEqual(latinDigits.position.latitudeAmbiguityDigits, 4)
            try expectEqual(latinDigits.position.longitudeAmbiguityDigits, 4)
            try expectEqual(latinDigits.message, .emergency)
        },
        TestCase(name: "APRS decodes Mic-E symbol table overlays") {
            let micE = try parseMicE("S32UVT", Array("`(a.n\"OjA".utf8))
            try expectEqual(micE.position.symbolTable, "A")
            try expectEqual(micE.position.symbolCode, "j")
        },
        TestCase(name: "APRS decodes Mic-E old GPS data alternate symbols and status") {
            let micE = try parseMicE("S32U6T", Array("'(a.n\"Oj\\Old fix".utf8))
            try expectNear(micE.position.longitudeDegrees, -(12 + 9.18 / 60), tolerance: 1e-12)
            try expectEqual(micE.position.symbolTable, "\\")
            try expectEqual(micE.position.symbolCode, "j")
            try expectEqual(micE.statusText, "Old fix")
            try expect(!micE.isCurrentGPS)
        },
        TestCase(name: "APRS decodes legacy Mic-E analog telemetry without status text") {
            let fiveChannels = try parseMicE("S32UVT", Array("`(a.n\"Oj/'7200007100".utf8))
            guard let fiveTelemetry = fiveChannels.telemetry else {
                throw TestFailure("Expected five-channel Mic-E telemetry")
            }
            try expectEqual(fiveTelemetry.analogChannels, [114, 0, 0, 113, 0])
            try expect(fiveTelemetry.digitalBits == nil && fiveTelemetry.sequence == nil)
            try expect(fiveChannels.statusText == nil && fiveChannels.position.comment == nil)
            try expect(fiveChannels.altitudeMeters == nil)

            let twoChannels = try parseMicE("S32UVT", Array("`(a.n\"Oj/`FE00".utf8))
            guard let twoTelemetry = twoChannels.telemetry else {
                throw TestFailure("Expected two-channel Mic-E telemetry")
            }
            try expectEqual(twoTelemetry.analogChannels, [254, nil, 0, nil, nil])
            try expect(twoTelemetry.digitalBits == nil && twoTelemetry.sequence == nil)

            var binaryBytes = Array("`(a.n\"Oj/".utf8)
            binaryBytes.append(0x1d)
            binaryBytes += [0, 1, 127, 128, 255]
            let binary = try parseMicE("S32UVT", binaryBytes)
            guard let binaryTelemetry = binary.telemetry else {
                throw TestFailure("Expected binary Mic-E telemetry")
            }
            try expectEqual(binaryTelemetry.analogChannels, [0, 1, 127, 128, 255])
            try expect(binaryTelemetry.digitalBits == nil && binaryTelemetry.sequence == nil)
        },
        TestCase(name: "APRS decodes T# sequence analog and digital telemetry in Mic-E status") {
            for prefix in ["", ">", "]", "`", "'"] {
                let numbered = try parseMicE(
                    "S32UVT",
                    Array("`(a.n\"Oj/\(prefix)T#123,001,002,003,004,005,10101010".utf8)
                )
                guard let numberedTelemetry = numbered.telemetry else {
                    throw TestFailure("Expected numbered Mic-E status telemetry")
                }
                try expectEqual(numberedTelemetry.sequence, .number(123))
                try expectEqual(numberedTelemetry.analogChannels, [1, 2, 3, 4, 5])
                try expectEqual(numberedTelemetry.digitalBits, [true, false, true, false, true, false, true, false])
                try expect(numbered.statusText == nil && numbered.position.comment == nil)
            }

            for report in [
                "T#MIC,254,000,001,002,003,11110000",
                "T#MIC254,000,001,002,003,11110000"
            ] {
                let micSequence = try parseMicE("S32UVT", Array("`(a.n\"Oj/\(report)".utf8))
                guard let telemetry = micSequence.telemetry else {
                    throw TestFailure("Expected MIC-sequence Mic-E status telemetry")
                }
                try expectEqual(telemetry.sequence, .mic)
                try expectEqual(telemetry.analogChannels, [254, 0, 1, 2, 3])
                try expectEqual(telemetry.digitalBits, [true, true, true, true, false, false, false, false])
            }
        },
        TestCase(name: "APRS decodes the APRS101 Mic-E altitude vector and status suffix") {
            for status in ["\"4T}", ">\"4T}", "]\"4T}", "`\"4T}", "'\"4T}"] {
                let micE = try parseMicE("S32UVT", Array("`(a.n\"Oj/\(status)".utf8))
                try expectEqual(micE.altitudeMeters, 61)
                try expectNear(micE.position.altitudeFeet ?? 0, 61 / 0.3048, tolerance: 1e-12)
                try expect(micE.statusText == nil && micE.position.comment == nil)
                try expect(micE.telemetry == nil)
            }

            for prefix in ["", ">", "]", "`", "'"] {
                let combined = try parseMicE("S32UVT", Array("`(a.n\"Oj/\(prefix)\"4T}Returning".utf8))
                try expectEqual(combined.altitudeMeters, 61)
                try expectEqual(combined.statusText, "Returning")
                try expectEqual(combined.position.comment, "Returning")
            }
        },
        TestCase(name: "APRS rejects malformed recognized Mic-E telemetry and altitude") {
            for status in [
                "'720000710",
                "'72000071000",
                "'G200007100",
                "`FE0",
                "T#12,001,002,003,004,005,10101010",
                "T#ABC,001,002,003,004,005,10101010",
                "T#123,256,002,003,004,005,10101010",
                "T#123,001,002,003,004,005",
                "T#123,001,002,003,004,005,1010101",
                "T#123,001,002,003,004,005,1010101X",
                "T#123,001,002,003,004,005,10101010extra",
                ">T#123,256,002,003,004,005,10101010",
                "\"4|}",
                ">\"4|}",
                "]\"4|}",
                "`\"4|}",
                "'\"4|}"
            ] {
                try expectInvalidMicE("S32UVT", Array("`(a.n\"Oj/\(status)".utf8))
            }

            var shortBinary = Array("`(a.n\"Oj/".utf8)
            shortBinary.append(0x1d)
            shortBinary += [0, 1, 127, 128]
            try expectInvalidMicE("S32UVT", shortBinary)
        },
        TestCase(name: "APRS standalone telemetry decodes decimal channels, optional comment and compact MIC") {
            let numbered = try parseAPRS("T#023,810,341,667,710,385,00011000Beacon\r\n")
            let expected = APRSTelemetry(
                analogChannels: [810, 341, 667, 710, 385],
                digitalBits: [false, false, false, true, true, false, false, false], sequence: .number(23)
            )
            try expectEqual(numbered, .telemetry(expected, comment: "Beacon"))
            for prefix in ["MIC", "MIC,"] {
                let report = try parseAPRS("T#\(prefix)001,000,999,255,256,01010101")
                guard case let .telemetry(telemetry, nil) = report else { throw TestFailure("Expected MIC telemetry") }
                try expectEqual(telemetry.sequence, .mic)
                try expectEqual(telemetry.analogChannels, [1, 0, 999, 255, 256])
            }
        },
        TestCase(name: "APRS standalone telemetry validates channel widths, separators, bits and sequence") {
            for report in ["T#", "T#MIC", "T#021,001,002,003,004,005", "T#ABC,001,002,003,004,005,01010101",
                           "T#021,1000,002,003,004,005,01010101", "T#021,000,002,,004,005,01010101",
                           "T#021,123,002,003,004,005,0101010", "T#021,123,002,003,004,005,01010102"] {
                try expectInvalidAPRS(report)
            }
            try expectEqual(try parseAPRS("TECHPACKET"), .other(rawText: "TECHPACKET"))
        },
        TestCase(name: "APRS preserves unknown Mic-E and ordinary status messages") {
            for status in [">IO91SX/G Hello world", "Station } online", ">\"4T", "Hello T#123"] {
                let micE = try parseMicE("S32UVT", Array("`(a.n\"Oj/\(status)".utf8))
                try expectEqual(micE.statusText, status)
                try expectEqual(micE.position.comment, status)
                try expect(micE.telemetry == nil && micE.altitudeMeters == nil)
            }

            guard case let .status(text, timestamp) = try parseAPRS(">\"4T}Returning") else {
                throw TestFailure("Expected ordinary status report")
            }
            try expectEqual(text, "\"4T}Returning")
            try expect(timestamp == nil)
        },
        TestCase(name: "APRS rejects malformed recognized Mic-E packets") {
            for information in [
                "`(a.n\"Oj",
                "`%a.n\"Oj/",
                "`(ba.n\"Oj/",
                "`(a.\"Oj/",
                "`(a. n\"Oj/",
                "`(a.n\"Ojx",
                "`(a.n\"Oj/\u{01}"
            ] {
                try expectInvalidMicE("S32UVT", Array(information.utf8))
            }
            for destination in ["APRS", "S32MVT", "Y10PVT", "S36PVT", "Z32UVT"] {
                try expectInvalidMicE(destination, Array("`(a.n\"Oj/".utf8))
            }

            var oddDestination = APRSFixture.address("S32UVT")
            oddDestination[0] |= 1
            do {
                _ = try APRSFixture.packet(Array("`(a.n\"Oj/".utf8), destination: oddDestination)
                throw TestFailure("AX.25 accepted an extension bit inside a Mic-E callsign")
            } catch AX25DecodeError.invalidAddress { }
        },
        TestCase(name: "APRS keeps non-Mic-E frames in their existing formats") {
            let packet = try APRSFixture.packet(
                Array("!4903.50N/07201.75W-".utf8),
                destination: APRSFixture.address("S32UVT")
            )
            guard case let .position(position) = APRSInformation.parse(packet) else {
                throw TestFailure("Expected ordinary position information")
            }
            try expectNear(position.latitudeDegrees, 49 + 3.5 / 60, tolerance: 1e-12)

            let unknown = try APRSFixture.packet(
                Array("$raw".utf8),
                destination: APRSFixture.address("S32UVT")
            )
            try expectEqual(APRSInformation.parse(unknown), .other(rawText: "$raw"))
        },
        TestCase(name: "APRS rejects oversized status text") {
            try expectInvalidAPRS(">" + String(repeating: "x", count: 63))
        }
    ]
}
