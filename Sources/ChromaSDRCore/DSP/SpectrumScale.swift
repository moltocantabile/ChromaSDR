import Foundation

/// Display-only spectrum amplitude range. Measurement bins remain calibrated dBFS.
public struct SpectrumScale: Equatable, Sendable {
    public static let standard = SpectrumScale(validatedFloorDB: -112, ceilingDB: -18)
    public static let floorRange = ClosedRange<Float>(uncheckedBounds: (lower: -160, upper: -40))
    public static let ceilingRange = ClosedRange<Float>(uncheckedBounds: (lower: -100, upper: 0))
    public static let minimumRangeDB: Float = 10

    public let floorDB: Float
    public let ceilingDB: Float

    public init(floorDB: Float = -112, ceilingDB: Float = -18) throws {
        guard Self.floorRange.contains(floorDB), Self.ceilingRange.contains(ceilingDB),
              ceilingDB - floorDB >= Self.minimumRangeDB else {
            throw ValidationError.invalidRange(floorDB: floorDB, ceilingDB: ceilingDB)
        }
        self.floorDB = floorDB
        self.ceilingDB = ceilingDB
    }

    private init(validatedFloorDB: Float, ceilingDB: Float) {
        floorDB = validatedFloorDB
        self.ceilingDB = ceilingDB
    }

    public enum ValidationError: Error, Equatable, Sendable {
        case invalidRange(floorDB: Float, ceilingDB: Float)
    }

    /// Maps dBFS to 0...1; non-finite measurements render at the floor.
    public func normalized(_ valueDBFS: Float) -> Float {
        guard valueDBFS.isFinite else { return 0 }
        return min(max((valueDBFS - floorDB) / (ceilingDB - floorDB), 0), 1)
    }
}

/// A bounded viewport into an FFT-shifted grid spanning center ± sampleRate / 2.
public struct SpectrumViewport: Equatable, Sendable {
    public static let maximumZoom: Double = 64

    public let centerFrequencyHz: Double
    public let sampleRateHz: Double
    public let zoom: Double
    /// Visible-center offset from grid center, in fractions of the full grid.
    public let centerOffset: Double

    public init(centerFrequencyHz: Double, sampleRateHz: Double, zoom: Double = 1) {
        let rate = sampleRateHz.isFinite && sampleRateHz > 0 ? sampleRateHz : 1
        let gridCenter = centerFrequencyHz.isFinite ? centerFrequencyHz : rate / 2
        let magnification = zoom.isFinite ? min(max(zoom, 1), Self.maximumZoom) : 1
        self.centerFrequencyHz = gridCenter
        self.sampleRateHz = rate
        self.zoom = magnification
        centerOffset = 0
    }

    private init(centerFrequencyHz: Double, sampleRateHz: Double, zoom: Double, centerOffset: Double) {
        self.centerFrequencyHz = centerFrequencyHz
        self.sampleRateHz = sampleRateHz
        self.zoom = zoom
        self.centerOffset = min(max(centerOffset, -(1 - 1 / zoom) / 2), (1 - 1 / zoom) / 2)
    }

    public var visibleCenterFrequencyHz: Double { centerFrequencyHz + centerOffset * sampleRateHz }
    public var visibleSpanHz: Double { sampleRateHz / zoom }
    public var lowerFrequencyHz: Double { visibleCenterFrequencyHz - visibleSpanHz / 2 }
    public var upperFrequencyHz: Double { visibleCenterFrequencyHz + visibleSpanHz / 2 }

    public func frequency(atNormalizedX x: Double) -> Double {
        lowerFrequencyHz + min(max(x, 0), 1) * visibleSpanHz
    }

    public func normalizedFrequency(_ frequencyHz: Double) -> Double {
        guard visibleSpanHz > 0 else { return 0 }
        return min(max((frequencyHz - lowerFrequencyHz) / visibleSpanHz, 0), 1)
    }

    public enum ValidationError: Error, Equatable, Sendable {
        case invalidZoomFactor(Double)
        case invalidPan(Double)
    }

    /// Keeps the frequency under `normalizedX` fixed while changing magnification.
    public func zoomed(by factor: Double, around normalizedX: Double) throws -> SpectrumViewport {
        guard factor.isFinite, factor > 0 else { throw ValidationError.invalidZoomFactor(factor) }
        let anchor = min(max(normalizedX, 0), 1)
        let frequencyHz = frequency(atNormalizedX: anchor)
        let nextZoom = min(max(zoom * factor, 1), Self.maximumZoom)
        let nextOffset = (frequencyHz - centerFrequencyHz) / sampleRateHz - (anchor - 0.5) / nextZoom
        return SpectrumViewport(centerFrequencyHz: centerFrequencyHz, sampleRateHz: sampleRateHz,
                                zoom: nextZoom, centerOffset: nextOffset)
    }

    /// Pans by a signed number of visible widths and keeps the full grid in view.
    public func panned(by viewWidths: Double) throws -> SpectrumViewport {
        guard viewWidths.isFinite else { throw ValidationError.invalidPan(viewWidths) }
        return SpectrumViewport(centerFrequencyHz: centerFrequencyHz, sampleRateHz: sampleRateHz,
                                zoom: zoom, centerOffset: centerOffset + viewWidths / zoom)
    }
}
