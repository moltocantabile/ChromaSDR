import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private enum APRSIntegrationFixture {
    static func packet(
        _ information: String,
        destination: [UInt8]? = nil,
        control: UInt8 = 0x03,
        pid: UInt8? = 0xf0
    ) throws -> AX25Packet {
        try packet(Array(information.utf8), destination: destination, control: control, pid: pid)
    }

    static func packet(
        _ information: [UInt8],
        destination: [UInt8]? = nil,
        control: UInt8 = 0x03,
        pid: UInt8? = 0xf0
    ) throws -> AX25Packet {
        guard destination == nil || destination?.count == 7 else {
            throw TestFailure("Expected a seven-byte destination address")
        }
        var bytes = destination ?? [0x82, 0xa0, 0xa4, 0xa6, 0x40, 0x40, 0x60]
        bytes += [0x9c, 0x60, 0x86, 0x82, 0x98, 0x98, 0x73]
        bytes.append(control)
        if let pid { bytes.append(pid) }
        bytes += information
        let checksum = AX25CRC.compute(bytes)
        bytes.append(UInt8(truncatingIfNeeded: checksum))
        bytes.append(UInt8(truncatingIfNeeded: checksum >> 8))
        return try AX25Packet.parse(Data(bytes))
    }

    static func micEDestination(_ text: String) -> [UInt8] {
        var bytes = Array(text.uppercased().utf8.prefix(6)).map { $0 << 1 }
        while bytes.count < 6 { bytes.append(0x40) }
        bytes.append(0x60)
        return bytes
    }
}

public func aprsIntegrationTests() -> [TestCase] {
    [
        TestCase(name: "APRS integration snapshots parse position details") {
            let packet = try APRSIntegrationFixture.packet("!122345z4903.50N/07201.75W_088/036/A=001234Ridge")
            let snapshot = ReceiverPacketSnapshot(packet: packet)
            guard case let .position(position)? = snapshot.aprs else {
                throw TestFailure("Expected structured position information")
            }
            try expectEqual(snapshot.packet, packet)
            try expect(packet.isAPRS)
            try expectNear(position.latitudeDegrees, 49 + 3.0 / 60 + 50.0 / 6_000, tolerance: 0.000_001)
            try expectNear(position.longitudeDegrees, -(72 + 1.0 / 60 + 75.0 / 6_000), tolerance: 0.000_001)
            try expectEqual(position.symbolTable, "/")
            try expectEqual(position.symbolCode, "_")
            try expectEqual(position.courseDegrees, 88)
            try expectEqual(position.speedKnots, 36)
            try expectEqual(position.altitudeFeet, 1_234)
            try expectEqual(position.comment, "Ridge")
            try expectEqual(position.isCompressed, false)
            try expectEqual(position.timestamp, .some(.dayHoursMinutes(day: 12, hour: 23, minute: 45, timeZone: .utc)))
        },
        TestCase(name: "APRS integration snapshots parse object details") {
            let packet = try APRSIntegrationFixture.packet(";Ridge Bcn*092345h4903.50N/07201.75W>088/036/A=001234Ridge")
            let snapshot = ReceiverPacketSnapshot(packet: packet)
            guard case let .object(object)? = snapshot.aprs else {
                throw TestFailure("Expected structured object information")
            }
            try expectEqual(snapshot.packet, packet)
            try expectEqual(object.name, "Ridge Bcn")
            try expect(object.isLive)
            try expectEqual(object.timestamp, .some(.hoursMinutesSeconds(hour: 9, minute: 23, second: 45)))
            try expectNear(object.position.latitudeDegrees, 49 + 3.0 / 60 + 50.0 / 6_000, tolerance: 0.000_001)
            try expectNear(object.position.longitudeDegrees, -(72 + 1.0 / 60 + 75.0 / 6_000), tolerance: 0.000_001)
            try expectEqual(object.position.timestamp, object.timestamp)
            try expectEqual(object.position.courseDegrees, 88)
            try expectEqual(object.position.speedKnots, 36)
            try expectEqual(object.position.altitudeFeet, 1_234)
            try expectEqual(object.position.comment, "Ridge")
        },
        TestCase(name: "APRS integration snapshots parse dead item details") {
            let packet = try APRSIntegrationFixture.packet(")Trailhead_3352.12S\\15112.34EkTrail closed")
            let snapshot = ReceiverPacketSnapshot(packet: packet)
            guard case let .item(item)? = snapshot.aprs else {
                throw TestFailure("Expected structured item information")
            }
            try expectEqual(snapshot.packet, packet)
            try expectEqual(item.name, "Trailhead")
            try expect(!item.isLive)
            try expectNear(item.position.latitudeDegrees, -(33 + 52.0 / 60 + 12.0 / 6_000), tolerance: 0.000_001)
            try expectNear(item.position.longitudeDegrees, 151 + 12.0 / 60 + 34.0 / 6_000, tolerance: 0.000_001)
            try expectEqual(item.position.symbolTable, "\\")
            try expectEqual(item.position.symbolCode, "k")
            try expectEqual(item.position.comment, "Trail closed")
        },
        TestCase(name: "APRS integration snapshots parse raw weather details") {
            let rawText = "_10090556c270s045g060t072r025p100P050s012h85Sunny"
            let packet = try APRSIntegrationFixture.packet(rawText)
            let snapshot = ReceiverPacketSnapshot(packet: packet)
            guard case let .weather(weather)? = snapshot.aprs else {
                throw TestFailure("Expected structured weather information")
            }
            try expectEqual(snapshot.packet, packet)
            try expect(weather.position == nil)
            try expectEqual(weather.timestamp, .some(.monthDayHoursMinutes(month: 10, day: 9, hour: 5, minute: 56)))
            try expectEqual(weather.windDirectionDegrees, 270)
            try expectEqual(weather.windSpeedMph, 45)
            try expectEqual(weather.gustSpeedMph, 60)
            try expectEqual(weather.temperatureFahrenheit, 72)
            try expectEqual(weather.rainfallLastHourInches, 0.25)
            try expectEqual(weather.rainfallLast24HoursInches, 1)
            try expectEqual(weather.rainfallSinceMidnightInches, 0.5)
            try expectEqual(weather.snowfallLast24HoursInches, 0.12)
            try expectEqual(weather.humidityPercent, 85)
            try expectEqual(weather.comment, "Sunny")
            try expectEqual(weather.rawText, rawText)
        },
        TestCase(name: "APRS integration snapshots parse positioned weather details") {
            let rawText = "!122345z4903.50N/07201.75W_088/036c270s050g070t045r010p020P030s005h75Fog"
            let packet = try APRSIntegrationFixture.packet(rawText)
            let snapshot = ReceiverPacketSnapshot(packet: packet)
            guard case let .weather(weather)? = snapshot.aprs else {
                throw TestFailure("Expected structured weather information")
            }
            try expectEqual(snapshot.packet, packet)
            try expectNear(weather.position?.latitudeDegrees ?? 0, 49 + 3.0 / 60 + 50.0 / 6_000, tolerance: 0.000_001)
            try expectNear(weather.position?.longitudeDegrees ?? 0, -(72 + 1.0 / 60 + 75.0 / 6_000), tolerance: 0.000_001)
            try expectEqual(weather.position?.timestamp, .some(.dayHoursMinutes(day: 12, hour: 23, minute: 45, timeZone: .utc)))
            try expectEqual(weather.timestamp, weather.position?.timestamp)
            try expectEqual(weather.windDirectionDegrees, 270)
            try expectEqual(weather.windSpeedMph, 50)
            try expectEqual(weather.gustSpeedMph, 70)
            try expectEqual(weather.temperatureFahrenheit, 45)
            try expectEqual(weather.rainfallLastHourInches, 0.1)
            try expectEqual(weather.rainfallLast24HoursInches, 0.2)
            try expectEqual(weather.rainfallSinceMidnightInches, 0.3)
            try expectEqual(weather.snowfallLast24HoursInches, 0.05)
            try expectEqual(weather.humidityPercent, 75)
            try expectEqual(weather.comment, "Fog")
            try expectEqual(weather.rawText, rawText)
        },
        TestCase(name: "APRS integration snapshots parse message details without the legacy APRS flag") {
            let packet = try APRSIntegrationFixture.packet(":N0DEST   :Hello from APRS{AB12")
            let snapshot = ReceiverPacketSnapshot(packet: packet)
            guard case let .message(addressee, text, identifier)? = snapshot.aprs else {
                throw TestFailure("Expected structured message information")
            }
            try expect(!packet.isAPRS)
            try expectEqual(addressee, "N0DEST")
            try expectEqual(text, "Hello from APRS")
            try expectEqual(identifier, "AB12")
        },
        TestCase(name: "APRS integration snapshots parse status text and timestamp") {
            let packet = try APRSIntegrationFixture.packet(">122345zRidge station online")
            let snapshot = ReceiverPacketSnapshot(packet: packet)
            guard case let .status(text, timestamp)? = snapshot.aprs else {
                throw TestFailure("Expected structured status information")
            }
            try expect(!packet.isAPRS)
            try expectEqual(text, "Ridge station online")
            try expectEqual(timestamp, .some(.dayHoursMinutes(day: 12, hour: 23, minute: 45, timeZone: .utc)))
        },
        TestCase(name: "APRS integration snapshots parse Mic-E position message and status") {
            let packet = try APRSIntegrationFixture.packet(
                Array("`(a.n\"Oj/Returning".utf8),
                destination: APRSIntegrationFixture.micEDestination("S32UVT")
            )
            let snapshot = ReceiverPacketSnapshot(packet: packet)
            guard case let .micE(micE)? = snapshot.aprs else {
                throw TestFailure("Expected structured Mic-E information")
            }
            try expectEqual(snapshot.packet, packet)
            try expectEqual(micE.message, .standard(3))
            try expectNear(micE.position.latitudeDegrees, 33 + 25.64 / 60, tolerance: 0.000_001)
            try expectNear(micE.position.longitudeDegrees, -(112 + 9.18 / 60), tolerance: 0.000_001)
            try expectEqual(micE.position.symbolTable, "/")
            try expectEqual(micE.position.symbolCode, "j")
            try expectEqual(micE.position.speedKnots, 20)
            try expectEqual(micE.position.courseDegrees, 251)
            try expectEqual(micE.statusText, "Returning")
            try expect(micE.isCurrentGPS)
            try expect(micE.position.isCompressed)
        },
        TestCase(name: "APRS integration snapshots parse legacy Mic-E analog telemetry") {
            let packet = try APRSIntegrationFixture.packet(
                Array("`(a.n\"Oj/`FE00".utf8),
                destination: APRSIntegrationFixture.micEDestination("S32UVT")
            )
            let snapshot = ReceiverPacketSnapshot(packet: packet)
            guard case let .micE(micE)? = snapshot.aprs, let telemetry = micE.telemetry else {
                throw TestFailure("Expected legacy Mic-E analog telemetry")
            }
            try expectEqual(snapshot.packet, packet)
            try expectEqual(telemetry.analogChannels, [254, nil, 0, nil, nil])
            try expect(telemetry.digitalBits == nil && telemetry.sequence == nil)
            try expect(micE.statusText == nil && micE.position.comment == nil)
            try expect(micE.altitudeMeters == nil)
        },
        TestCase(name: "APRS integration snapshots parse T# Mic-E digital telemetry and sequence") {
            let numbered = try APRSIntegrationFixture.packet(
                Array("`(a.n\"Oj/T#123,001,002,003,004,005,10101010".utf8),
                destination: APRSIntegrationFixture.micEDestination("S32UVT")
            )
            guard case let .micE(numberedMicE)? = ReceiverPacketSnapshot(packet: numbered).aprs,
                  let numberedTelemetry = numberedMicE.telemetry else {
                throw TestFailure("Expected numbered T# Mic-E telemetry")
            }
            try expectEqual(numberedTelemetry.analogChannels, [1, 2, 3, 4, 5])
            try expectEqual(numberedTelemetry.digitalBits, [true, false, true, false, true, false, true, false])
            try expectEqual(numberedTelemetry.sequence, .number(123))
            try expect(numberedMicE.statusText == nil)

            let micSequence = try APRSIntegrationFixture.packet(
                Array("`(a.n\"Oj/T#MIC,254,000,001,002,003,11110000".utf8),
                destination: APRSIntegrationFixture.micEDestination("S32UVT")
            )
            guard case let .micE(micSequenceMicE)? = ReceiverPacketSnapshot(packet: micSequence).aprs,
                  let micTelemetry = micSequenceMicE.telemetry else {
                throw TestFailure("Expected MIC-sequence T# Mic-E telemetry")
            }
            try expectEqual(micTelemetry.analogChannels, [254, 0, 1, 2, 3])
            try expectEqual(micTelemetry.digitalBits, [true, true, true, true, false, false, false, false])
            try expectEqual(micTelemetry.sequence, .mic)
        },
        TestCase(name: "APRS integration snapshots parse Mic-E altitude in meters") {
            let packet = try APRSIntegrationFixture.packet(
                Array("`(a.n\"Oj/>\"4T}".utf8),
                destination: APRSIntegrationFixture.micEDestination("S32UVT")
            )
            let snapshot = ReceiverPacketSnapshot(packet: packet)
            guard case let .micE(micE)? = snapshot.aprs else {
                throw TestFailure("Expected Mic-E altitude information")
            }
            try expectEqual(snapshot.packet, packet)
            try expectEqual(micE.altitudeMeters, 61)
            try expectNear(micE.position.altitudeFeet ?? 0, 61 / 0.3048, tolerance: 0.000_001)
            try expect(micE.statusText == nil && micE.telemetry == nil)
        },
        TestCase(name: "APRS integration snapshots keep combined Mic-E altitude and status") {
            let packet = try APRSIntegrationFixture.packet(
                Array("`(a.n\"Oj/>\"4T}Returning".utf8),
                destination: APRSIntegrationFixture.micEDestination("S32UVT")
            )
            let snapshot = ReceiverPacketSnapshot(packet: packet)
            guard case let .micE(micE)? = snapshot.aprs else {
                throw TestFailure("Expected Mic-E altitude and status information")
            }
            try expectEqual(snapshot.packet, packet)
            try expectEqual(micE.altitudeMeters, 61)
            try expectEqual(micE.statusText, "Returning")
            try expectEqual(micE.position.comment, "Returning")
            try expect(micE.telemetry == nil)
        },
        TestCase(name: "APRS integration snapshots preserve Mic-E ambiguity DTI and symbol variants") {
            let ambiguous = try APRSIntegrationFixture.packet(
                Array("`(_fn\"Oj/".utf8),
                destination: APRSIntegrationFixture.micEDestination("T4SQZZ")
            )
            guard case let .micE(ambiguousMicE)? = ReceiverPacketSnapshot(packet: ambiguous).aprs else {
                throw TestFailure("Expected ambiguous Mic-E information")
            }
            try expectNear(ambiguousMicE.position.latitudeDegrees, 44 + 31.0 / 60, tolerance: 0.000_001)
            try expectNear(ambiguousMicE.position.longitudeDegrees, -(112 + 7.0 / 60), tolerance: 0.000_001)
            try expectEqual(ambiguousMicE.message, .standard(2))
            try expectEqual(ambiguousMicE.position.latitudeAmbiguityDigits, 2)
            try expectEqual(ambiguousMicE.position.longitudeAmbiguityDigits, 2)
            try expect(ambiguousMicE.isCurrentGPS)

            let fourDigit = try APRSIntegrationFixture.packet(
                Array("`(_fn\"Oj/".utf8),
                destination: APRSIntegrationFixture.micEDestination("T4ZZZZ")
            )
            guard case let .micE(fourDigitMicE)? = ReceiverPacketSnapshot(packet: fourDigit).aprs else {
                throw TestFailure("Expected four-digit ambiguous Mic-E information")
            }
            try expectNear(fourDigitMicE.position.latitudeDegrees, 44, tolerance: 0.000_001)
            try expectNear(fourDigitMicE.position.longitudeDegrees, -112, tolerance: 0.000_001)
            try expectEqual(fourDigitMicE.message, .standard(2))
            try expectEqual(fourDigitMicE.position.latitudeAmbiguityDigits, 4)
            try expectEqual(fourDigitMicE.position.longitudeAmbiguityDigits, 4)
            try expect(fourDigitMicE.isCurrentGPS)

            let variants: [(destination: String, message: APRSMicEMessage)] = [
                ("332UVT", .emergency),
                ("D32UVT", .custom(3)),
                ("SD2UVT", .unknown)
            ]
            for variant in variants {
                let packet = try APRSIntegrationFixture.packet(
                    Array("`(a.n\"Oj/".utf8),
                    destination: APRSIntegrationFixture.micEDestination(variant.destination)
                )
                guard case let .micE(micE)? = ReceiverPacketSnapshot(packet: packet).aprs else {
                    throw TestFailure("Expected Mic-E information for \(variant.destination)")
                }
                try expectEqual(micE.message, variant.message)
            }

            let previous = try APRSIntegrationFixture.packet(
                Array("'(a.n\"Oj\\Old fix".utf8),
                destination: APRSIntegrationFixture.micEDestination("S32U6T")
            )
            guard case let .micE(previousMicE)? = ReceiverPacketSnapshot(packet: previous).aprs else {
                throw TestFailure("Expected previous-beacon Mic-E information")
            }
            try expect(!previousMicE.isCurrentGPS)
            try expectNear(previousMicE.position.longitudeDegrees, -(12 + 9.18 / 60), tolerance: 0.000_001)
            try expectEqual(previousMicE.position.symbolTable, "\\")
            try expectEqual(previousMicE.position.symbolCode, "j")
            try expectEqual(previousMicE.statusText, "Old fix")

            let overlay = try APRSIntegrationFixture.packet(
                Array("`(a.n\"OjA".utf8),
                destination: APRSIntegrationFixture.micEDestination("S32UVT")
            )
            guard case let .micE(overlayMicE)? = ReceiverPacketSnapshot(packet: overlay).aprs else {
                throw TestFailure("Expected Mic-E information with an overlay symbol table")
            }
            try expect(overlayMicE.isCurrentGPS)
            try expectEqual(overlayMicE.position.symbolTable, "A")
            try expectEqual(overlayMicE.position.symbolCode, "j")
        },
        TestCase(name: "APRS integration snapshots reject malformed Mic-E and retain other formats") {
            let malformed = try APRSIntegrationFixture.packet(
                Array("`(a.n\"Oj".utf8),
                destination: APRSIntegrationFixture.micEDestination("S32UVT")
            )
            try expect(ReceiverPacketSnapshot(packet: malformed).aprs == nil)

            let position = try APRSIntegrationFixture.packet(
                "!4903.50N/07201.75W-",
                destination: APRSIntegrationFixture.micEDestination("S32UVT")
            )
            guard case .position = ReceiverPacketSnapshot(packet: position).aprs else {
                throw TestFailure("Expected ordinary position information")
            }

            let other = try APRSIntegrationFixture.packet(
                "$raw",
                destination: APRSIntegrationFixture.micEDestination("S32UVT")
            )
            try expectEqual(ReceiverPacketSnapshot(packet: other).aprs, .other(rawText: "$raw"))
        },
        TestCase(name: "APRS integration snapshots retain other printable payloads") {
            let packet = try APRSIntegrationFixture.packet("TECHPACKET")
            let snapshot = ReceiverPacketSnapshot(packet: packet)
            try expect(!packet.isAPRS)
            try expectEqual(snapshot.aprs, .other(rawText: "TECHPACKET"))
        },
        TestCase(name: "APRS integration snapshots leave non-APRS frames unstructured") {
            let wrongPID = try APRSIntegrationFixture.packet(">Not APRS", pid: 0xcf)
            let supervisory = try APRSIntegrationFixture.packet("", control: 0x01, pid: nil)
            try expect(!wrongPID.isAPRS)
            try expect(!supervisory.isAPRS)
            try expect(ReceiverPacketSnapshot(packet: wrongPID).aprs == nil)
            try expect(ReceiverPacketSnapshot(packet: supervisory).aprs == nil)
        }
    ]
}
