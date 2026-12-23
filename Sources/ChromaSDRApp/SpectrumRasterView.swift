import AppKit
import ChromaSDRCore

/// Preserve the raw FFTs for zoom and range changes. A new frame usually
/// needs just one row of color conversion, even on a Retina display.
package struct WaterfallRows {
    package init() {}
    private var rows = [[Float]](repeating: [], count: 512)
    private var next = 0
    package private(set) var count = 0
    private(set) var generation: UInt64 = 0

    package mutating func append(_ bins: [Float]) {
        guard !bins.isEmpty else { return }
        if count > 0, self[0].count != bins.count { self = Self() }
        rows[next] = bins
        next = (next + 1) % rows.count
        count = min(rows.count, count + 1)
        generation &+= 1
    }

    package subscript(age: Int) -> [Float] {
        rows[(next + rows.count - 1 - age) % rows.count]
    }

    package static func ranges(width: Int, bins: Int, viewport: SpectrumViewport) -> [Range<Int>] {
        guard width > 0, bins > 0 else { return [] }
        let step = Double(bins) / viewport.zoom / Double(width)
        let start = Double(bins / 2) + Double(bins) * viewport.centerOffset - step * Double(width) / 2
        return (0..<width).map { x in
            let low = start + Double(x) * step
            // Break exact half-bin ties toward the lower bin, including
            // one pixel per bin where the first sample must remain visible.
            let i = step <= 1 ? ceil(low + step / 2 - 0.5) : ceil(low)
            let first = min(bins - 1, max(0, Int(i)))
            let end = step <= 1 ? first + 1 : min(bins, Int(ceil(start + Double(x + 1) * step)))
            return first..<max(first + 1, end)
        }
    }
}

/// Compact live plots use the native backing store. The parent continues
/// to handle tuning, markers, panning, zoom and accessibility.
final class SpectrumRasterView: NSView {
    weak var coordinator: SpectrumMetalView.Coordinator?
    var history = WaterfallRows()
    private var bitmap: CGContext?
    private var drawnGeneration: UInt64 = 0
    private var ranges: [Range<Int>] = []
    private var previous: Parameters?
    private var colorSpace = CGColorSpaceCreateDeviceRGB()

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        // Match the window to avoid a full-frame color conversion on every commit.
        colorSpace = window?.colorSpace?.cgColorSpace ?? CGColorSpaceCreateDeviceRGB()
        previous = nil
        needsDisplay = true
    }

    private struct Parameters: Equatable {
        let width, height, bins: Int
        let scale: SpectrumScale
        let viewport: SpectrumViewport
        let dark: Bool
    }

    override var isOpaque: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func reset() {
        history = WaterfallRows()
        previous = nil
        bitmap = nil
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let coordinator else { return }
        let dark = coordinator.dark
        let backing = convertToBacking(bounds)
        let width = Int(backing.width.rounded())
        let height = Int(backing.height.rounded())
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }
        context.scaleBy(x: CGFloat(width) / bounds.width, y: CGFloat(height) / bounds.height)
        defer { layer?.contents = context.makeImage() }
        let trace = coordinator.showsWaterfall ? Int((Double(height) * 0.64).rounded()) : height
        let ratio = bounds.height / CGFloat(height)
        let bottom = CGFloat(height - trace) * ratio
        context.setFillColor(dark ? CGColor(red: 0.035, green: 0.045, blue: 0.055, alpha: 1)
                                  : CGColor(red: 0.975, green: 0.98, blue: 0.985, alpha: 1))
        context.fill(bounds)
        if height > trace {
            let config = Parameters(width: width, height: min(512, height - trace), bins: coordinator.latest.count,
                                    scale: coordinator.scale, viewport: coordinator.viewport, dark: dark)
            drawWaterfall(config, into: context, in: CGRect(x: 0, y: 0, width: bounds.width, height: bottom))
        }
        guard history.count > 0 else { return }
        let bins = history[0]
        let viewport = coordinator.viewport
        let step = bounds.width * viewport.zoom / Double(bins.count)
        let left = bounds.width * (0.5 - viewport.centerOffset * viewport.zoom) - Double(bins.count / 2) * step
        let path = CGMutablePath()
        let first = max(0, Int(floor(-left / step)))
        let last = min(bins.count, Int(ceil((bounds.width - left) / step)) + 1)
        guard first < last else { return }
        for i in first..<last {
            let y = bottom + CGFloat(coordinator.scale.normalized(bins[i])) * (bounds.height - bottom)
            let point = CGPoint(x: left + Double(i) * step, y: y)
            if i == first { path.move(to: point) } else { path.addLine(to: point) }
        }
        // Sample the linear fill at pixel centers. Clipping a Quartz gradient
        // against thousands of sharp peaks rebuilt a coverage mask every frame.
        if trace > 0, let pixels = context.data?.assumingMemoryBound(to: UInt32.self) {
            let low: SIMD3<Float> = dark ? [0.04, 0.11, 0.12] : [0.94, 0.98, 0.97]
            let high: SIMD3<Float> = dark ? [0.04, 0.39, 0.36] : [0.52, 0.86, 0.79]
            let dx = bounds.width / CGFloat(width) / step
            let x0 = dx / 2 - left / step
            let scale = coordinator.scale
            let edges = (0..<width).map { column -> Int in
                let x = x0 + Double(column) * dx
                guard x >= 0, x < Double(bins.count - 1) else { return trace }
                let i = Int(x)
                let a = scale.normalized(bins[i])
                let b = scale.normalized(bins[i + 1])
                let level = a + (b - a) * Float(x - Double(i))
                return Int((Float(trace) * (1 - level)).rounded())
            }
            for y in 0..<trace {
                let color = Self.pixel(high + (low - high) * ((Float(y) + 0.5) / Float(trace)))
                let row = pixels.advanced(by: y * width)
                for x in 0..<width where y >= edges[x] { row[x] = color }
            }
        }
        context.setStrokeColor(dark ? CGColor(red: 0.2, green: 0.95, blue: 0.72, alpha: 1)
                                    : CGColor(red: 0, green: 0.57, blue: 0.43, alpha: 1))
        context.setLineWidth(ratio)
        context.setLineJoin(.round)
        context.addPath(path)
        context.strokePath()
    }

    private func drawWaterfall(_ config: Parameters, into context: CGContext, in rect: CGRect) {
        let width = config.width, height = config.height
        let dirty = previous != config
        if dirty {
            ranges = WaterfallRows.ranges(width: width, bins: config.bins, viewport: config.viewport)
            bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                               bytesPerRow: width * 4, space: colorSpace,
                               bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            previous = config
        }
        guard let bitmap, let data = bitmap.data else { return }
        let added = dirty ? height : Int(min(UInt64(height), history.generation &- drawnGeneration))
        if added > 0 {
            if added < height {
                memmove(data.advanced(by: added * width * 4), data, (height - added) * width * 4)
            }
            let colors = config.dark ? Self.darkColors : Self.lightColors
            for age in 0..<added {
                let row = data.assumingMemoryBound(to: UInt32.self).advanced(by: age * width)
                guard age < history.count else {
                    row.update(repeating: colors[0], count: width)
                    continue
                }
                let bins = history[age]
                for x in 0..<width {
                    var peak = config.scale.floorDB
                    for i in ranges[x] where bins[i].isFinite { peak = max(peak, bins[i]) }
                    row[x] = colors[Int(config.scale.normalized(peak) * 1023)]
                }
            }
            drawnGeneration = history.generation
        }
        guard let image = bitmap.makeImage() else { return }
        context.interpolationQuality = .none
        context.draw(image, in: rect)
    }

    private static let darkColors = palette([0.025, 0.055, 0.09], [0.12, 0.48, 0.55], [1, 0.76, 0.25])
    private static let lightColors = palette([0.94, 0.96, 1], [0.15, 0.62, 0.75], [0.90, 0.42, 0.12])

    private static func pixel(_ rgb: SIMD3<Float>) -> UInt32 {
        0xff000000 | UInt32((rgb.x * 255).rounded()) << 16 | UInt32((rgb.y * 255).rounded()) << 8 | UInt32((rgb.z * 255).rounded())
    }

    private static func palette(_ base: SIMD3<Float>, _ warm: SIMD3<Float>, _ hot: SIMD3<Float>) -> [UInt32] {
        (0...1023).map {
            let t = Float($0) / 1023
            let rgb = t < 0.62 ? base + (warm - base) * (t / 0.62) : warm + (hot - warm) * ((t - 0.62) / 0.38)
            return pixel(rgb)
        }
    }
}
