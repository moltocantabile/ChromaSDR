// Finder displays this at 660 × 400 pt. Keep the two icon positions clear.
import AppKit

let size = NSSize(width: 660, height: 400)
let blue = NSColor(srgbRed: 0.03, green: 0.54, blue: 0.87, alpha: 1)
let violet = NSColor(srgbRed: 0.39, green: 0.39, blue: 0.83, alpha: 1)
let rose = NSColor(srgbRed: 0.91, green: 0.30, blue: 0.49, alpha: 1)
let ink = NSColor(srgbRed: 0.10, green: 0.16, blue: 0.27, alpha: 1)

func label(_ text: String, at top: CGFloat, size points: CGFloat, weight: NSFont.Weight = .regular) {
    let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: points, weight: weight),
        .foregroundColor: ink.withAlphaComponent(weight == .regular ? 0.82 : 1)
    ]
    let bounds = text.size(withAttributes: attributes)
    text.draw(at: .init(x: round((size.width - bounds.width) / 2), y: size.height - top - bounds.height),
              withAttributes: attributes)
}

func draw() {
    let background = NSGradient(colors: [
        blue.withAlphaComponent(0.10), .white, rose.withAlphaComponent(0.08)
    ])!
    let canvas = NSRect(origin: .zero, size: size)
    NSColor.white.setFill()
    canvas.fill()
    background.draw(in: canvas, angle: 12)
    label("Install ChromaSDR", at: 35, size: 28, weight: .semibold)
    label("Drag ChromaSDR to the Applications folder.", at: 78, size: 16)

    let arrow = NSBezierPath()
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.lineWidth = 7
    arrow.move(to: .init(x: 285, y: 200))
    arrow.line(to: .init(x: 375, y: 200))
    arrow.move(to: .init(x: 355, y: 220))
    arrow.line(to: .init(x: 375, y: 200))
    arrow.line(to: .init(x: 355, y: 180))
    violet.setStroke()
    arrow.stroke()
    label("After copying, eject the disk and open ChromaSDR from Applications.", at: 310, size: 14)

    // A ribbon of phase-shifted traces echoes the waveform in the app icon.
    for i in 0..<25 {
        let t = CGFloat(i) / 24
        let curve = NSBezierPath()
        curve.move(to: .init(x: -5, y: 48 - 40 * t))
        curve.curve(to: .init(x: 665, y: 4 + 50 * t),
                    controlPoint1: .init(x: 175 + 130 * t, y: -68 + 152 * t),
                    controlPoint2: .init(x: 400 + 110 * t, y: 109 - 172 * t))
        blue.blended(withFraction: t, of: rose)!.withAlphaComponent(0.29).setStroke()
        curve.stroke()
    }
}

for scale in [1, 2] {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale,
                                  pixelsHigh: Int(size.height) * scale, bitsPerSample: 8, samplesPerPixel: 4,
                                  hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                  bytesPerRow: 0, bitsPerPixel: 0)!
    bitmap.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    let file = scale == 1 ? "Guide.png" : "Guide@2x.png"
    let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    try bitmap.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(file))
}
