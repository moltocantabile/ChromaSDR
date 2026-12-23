import CSGP4
import Foundation

package struct OrbitError: LocalizedError, Sendable {
    let reason: String
    package init(_ reason: String) { self.reason = reason }
    package var errorDescription: String? { reason }
}

/// A NORAD two-line element set. SGP4 uses WGS-72 constants even though an
/// observer normally enters WGS-84 coordinates.
package struct SatelliteOrbit: Sendable {
    package let catalogID: String
    package let name: String
    package let epoch: Date
    private let elements: ElsetRec

    package init(tle: String) throws {
        guard tle.utf8.count <= 1_024 else { throw OrbitError("Enter one satellite at a time.") }
        let lines = tle.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard lines.count == 2 || lines.count == 3 else {
            throw OrbitError("Paste two TLE lines and an optional satellite name.")
        }
        let first = try Self.line(lines[lines.count - 2], number: 1)
        let second = try Self.line(lines[lines.count - 1], number: 2)
        let id = String(decoding: first[2..<7], as: UTF8.self).trimmingCharacters(in: .whitespaces)
        guard first[2..<7].elementsEqual(second[2..<7]), !id.isEmpty,
              id.dropFirst().allSatisfy(\.isNumber),
              id.first?.isNumber == true || (id.count == 5 && id.first?.isUppercase == true) else {
            throw OrbitError("Check the satellite numbers on both TLE lines.")
        }
        catalogID = id
        let title = lines.count == 3 ? lines[0] : ""
        name = title.isEmpty ? "NORAD \(id)" : title.hasPrefix("0 ") ? String(title.dropFirst(2)) : title

        func value(_ bytes: [UInt8], _ indices: Range<Int>) throws -> Double {
            let text = String(decoding: bytes[indices], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            guard text.allSatisfy({ "0123456789.+-".contains($0) }),
                  let result = Double(text), result.isFinite else {
                throw OrbitError("Invalid TLE number in column \(indices.lowerBound + 1).")
            }
            return result
        }
        func impliedExponent(_ start: Int) throws -> Double {
            let sign = first[start]
            let powerSign = first[start + 6]
            guard [32, 43, 45].contains(sign), [43, 45].contains(powerSign),
                  first[(start + 1)..<(start + 6)].allSatisfy({ (48...57).contains($0) }),
                  (48...57).contains(first[start + 7]) else {
                throw OrbitError("Invalid TLE scientific notation.")
            }
            let digits = try value(first, (start + 1)..<(start + 6))
            let exponent = Double(first[start + 7] - 48) * (powerSign == 45 ? -1 : 1)
            return (sign == 45 ? -digits : digits) * pow(10, exponent - 5)
        }

        guard first[18..<23].allSatisfy({ (48...57).contains($0) }), first[23] == 46,
              first[24..<32].allSatisfy({ (48...57).contains($0) }),
              second[26..<33].allSatisfy({ (48...57).contains($0) }) else {
            throw OrbitError("Invalid TLE epoch or eccentricity.")
        }
        let shortYear = Int(try value(first, 18..<20))
        let year = shortYear < 57 ? 2000 + shortYear : 1900 + shortYear
        let day = try value(first, 20..<32)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        guard let january = utc.date(from: DateComponents(year: year, month: 1, day: 1)),
              let days = utc.range(of: .day, in: .year, for: january)?.count,
              day >= 1, day < Double(days + 1) else { throw OrbitError("Invalid TLE day of year.") }
        epoch = january.addingTimeInterval((day - 1) * 86_400)

        let inclination = try value(second, 8..<16)
        let node = try value(second, 17..<25)
        let perigee = try value(second, 34..<42)
        let anomaly = try value(second, 43..<51)
        let revolutions = try value(second, 52..<63)
        guard (0...180).contains(inclination), [node, perigee, anomaly].allSatisfy({ (0..<360).contains($0) }),
              revolutions > 0, revolutions < 18 else { throw OrbitError("Invalid orbital angles or mean motion.") }
        var record = ElsetRec()
        record.whichconst = wgs72
        record.epochyr = Int32(shortYear)
        record.epochdays = day
        record.jdsatepoch = january.timeIntervalSince1970 / 86_400 + 2_440_587.5 + floor(day) - 1
        record.jdsatepochF = day - floor(day)
        record.bstar = try impliedExponent(53)
        record.inclo = inclination * .pi / 180
        record.nodeo = node * .pi / 180
        record.argpo = perigee * .pi / 180
        record.mo = anomaly * .pi / 180
        record.ecco = try value(second, 26..<33) * 1e-7
        let radiansPerMinute = 2 * Double.pi / 1440
        record.no_kozai = revolutions * radiansPerMinute
        record.ndot = try value(first, 33..<43) * radiansPerMinute / 1440
        record.nddot = try impliedExponent(44) * radiansPerMinute / (1440 * 1440)
        guard sgp4init(Int8(UInt8(ascii: "i")), &record), record.error == 0 else {
            throw OrbitError("SGP4 rejected this orbit at its epoch (code \(record.error)).")
        }
        elements = record
    }

    private static func line(_ string: String, number: Int) throws -> [UInt8] {
        let bytes = Array(string.utf8)
        guard bytes.count == 69, bytes[0] == UInt8(48 + number), bytes[1] == 32,
              bytes.allSatisfy({ (32...126).contains($0) }) else {
            throw OrbitError("TLE line \(number) must have 69 columns including its checksum.")
        }
        let sum = bytes.prefix(68).reduce(0) { $0 + ((48...57).contains($1) ? Int($1 - 48) : $1 == 45 ? 1 : 0) }
        guard bytes[68] == UInt8(sum % 10 + 48) else { throw OrbitError("Checksum mismatch on TLE line \(number).") }
        return bytes
    }

    package func teme(at date: Date) throws -> (km: SIMD3<Double>, kmPerSecond: SIMD3<Double>) {
        let minutes = date.timeIntervalSince(epoch) / 60
        // The deep-space integrator advances in 720-minute steps. Reject unbounded input.
        guard minutes.isFinite, abs(minutes) < 53_000_000 else { throw OrbitError("Invalid tracking date.") }
        var record = elements
        var r = [Double](repeating: 0, count: 3)
        var v = r
        guard sgp4(&record, minutes, &r, &v), record.error == 0, r.allSatisfy(\.isFinite), v.allSatisfy(\.isFinite) else {
            throw OrbitError("Propagation failed (SGP4 code \(record.error)). Load a newer TLE.")
        }
        return (SIMD3(r), SIMD3(v))
    }

    package func look(from station: GroundStation, at date: Date) throws -> SatelliteLook {
        let (r, v) = try teme(at: date)
        // TEME → rotating Earth, approximating UT1 with UTC (no online Earth-orientation data).
        let angle = gstime(2_440_587.5 + date.timeIntervalSince1970 / 86_400)
        let c = cos(angle), s = sin(angle)
        func rotate(_ u: SIMD3<Double>) -> SIMD3<Double> {
            SIMD3(c * u.x + s * u.y, c * u.y - s * u.x, u.z)
        }
        let position = rotate(r)
        let velocity = rotate(v) + 7.29211514670698e-5 * SIMD3(position.y, -position.x, 0)
        return station.look(position: position, velocity: velocity, at: date)
    }
}

package struct GroundStation: Sendable {
    private let position: SIMD3<Double>
    private let east: SIMD3<Double>
    private let north: SIMD3<Double>
    private let up: SIMD3<Double>

    package init(latitude: Double, longitude: Double, altitudeMeters: Double) throws {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude),
              (-1_000...20_000).contains(altitudeMeters) else {
            throw OrbitError("Enter latitude ±90°, longitude ±180° and altitude −1,000 to 20,000 m.")
        }
        let lat = latitude * .pi / 180, lon = longitude * .pi / 180
        let radius = 6378.137, f = 1 / 298.257223563
        let e2 = f * (2 - f), n = radius / sqrt(1 - e2 * sin(lat) * sin(lat))
        east = SIMD3(-sin(lon), cos(lon), 0)
        north = SIMD3(-sin(lat) * cos(lon), -sin(lat) * sin(lon), cos(lat))
        up = SIMD3(cos(lat) * cos(lon), cos(lat) * sin(lon), sin(lat))
        position = (n + altitudeMeters / 1_000) * up - SIMD3(0, 0, n * e2 * sin(lat))
    }

    fileprivate func look(position satellite: SIMD3<Double>, velocity: SIMD3<Double>, at date: Date) -> SatelliteLook {
        let delta = satellite - position
        func projection(_ axis: SIMD3<Double>) -> Double {
            delta.x * axis.x + delta.y * axis.y + delta.z * axis.z
        }
        let distance = sqrt(projection(delta))
        let e = projection(east), n = projection(north)
        let az = atan2(e, n) * 180 / .pi
        return SatelliteLook(time: date, azimuth: az < 0 ? az + 360 : az,
                             elevation: atan2(projection(up), hypot(e, n)) * 180 / .pi,
                             distanceKM: distance, rangeRateKMPerSecond: projection(velocity) / distance)
    }
}

package struct SatelliteLook: Sendable {
    package let time: Date
    package let azimuth: Double
    package let elevation: Double
    package let distanceKM: Double
    package let rangeRateKMPerSecond: Double

    package func correctionHz(downlinkHz: Double) -> Double {
        -downlinkHz * rangeRateKMPerSecond / 299_792.458
    }
}
