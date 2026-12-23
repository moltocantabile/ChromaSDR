import ChromaSDRCore
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

private func rgbImage(_ pixels: [UInt8], width: Int) -> CGImage? {
    guard !pixels.isEmpty, let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
    return CGImage(width: width, height: pixels.count / (width * 3), bitsPerComponent: 8, bitsPerPixel: 24,
                   bytesPerRow: width * 3, space: CGColorSpaceCreateDeviceRGB(),
                   bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: false,
                   intent: .defaultIntent)
}

package extension SSTVReceiver {
    func makePreviewImage() -> CGImage? {
        guard let mode = progress.mode else { return nil }
        return rgbImage(previewPixels, width: mode.width)
    }
}

public extension SSTVFrame {
    func makeImage() throws -> CGImage {
        guard mode != nil, rgbPixels.count == width * height * 3,
              let image = rgbImage(rgbPixels, width: width) else {
            throw SDRError.io("Invalid SSTV image.")
        }
        return image
    }

    func savePNG(to url: URL) throws {
        let image = try makeImage()
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw SDRError.io("Could not create a PNG encoder.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw SDRError.io("PNG encoding failed.") }
        try (data as Data).write(to: url, options: .atomic)
    }
}
