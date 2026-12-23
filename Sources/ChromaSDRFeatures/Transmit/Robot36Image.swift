import AVFAudio
import ChromaSDRCore
import CoreGraphics
import Foundation
import ImageIO

extension SSTVFrame {
    /// Apply camera orientation and preserve the entire image against black.
    package static func image(at url: URL, mode: SSTVMode) throws -> SSTVFrame {
        let w = mode.width, h = mode.height
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: w * 2
        ]
        guard url.isFileURL, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else {
            throw TXInputError("Choose an image that macOS can open, such as PNG or JPEG.")
        }
        let scale = min(CGFloat(w) / CGFloat(image.width), CGFloat(h) / CGFloat(image.height))
        let width = CGFloat(image.width) * scale
        let height = CGFloat(image.height) * scale
        context.interpolationQuality = .high
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        context.draw(image, in: CGRect(x: (CGFloat(w) - width) / 2, y: (CGFloat(h) - height) / 2, width: width, height: height))
        return withExtendedLifetime(context) {
            let rgba = data.assumingMemoryBound(to: UInt8.self)
            var rgb = [UInt8](repeating: 0, count: w * h * 3)
            for i in 0..<(w * h) {
                rgb[3 * i] = rgba[4 * i]
                rgb[3 * i + 1] = rgba[4 * i + 1]
                rgb[3 * i + 2] = rgba[4 * i + 2]
            }
            return SSTVFrame(width: w, height: h, rgbPixels: rgb)
        }
    }
}

extension SSTVFrame {
    /// Export one complete frame independently of the radio and the transmit loop setting.
    package func saveAudioWAV(to url: URL) throws {
        guard url.isFileURL, url.pathExtension.lowercased() == "wav" else {
            throw TXInputError("Choose a local WAV file.")
        }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).wav")
        let manager = FileManager.default
        defer { try? manager.removeItem(at: temporary) }
        try writeAudio(to: temporary)
        if manager.fileExists(atPath: url.path) {
            _ = try manager.replaceItemAt(url, withItemAt: temporary)
        } else {
            try manager.moveItem(at: temporary, to: url)
        }
    }

    private func writeAudio(to url: URL) throws {
        var encoder = try SSTVEncoder(frame: self)
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: SSTVEncoder.sampleRateHz,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ])
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8_192),
              let channel = buffer.floatChannelData?[0] else {
            throw TXInputError("Could not prepare mono audio for the WAV file.")
        }
        var remaining = encoder.sampleCount
        while remaining > 0 {
            try Task.checkCancellation()
            let count = min(remaining, Int(buffer.frameCapacity))
            let samples = encoder.read(count)
            buffer.frameLength = AVAudioFrameCount(count)
            for i in samples.indices { channel[i] = samples[i] * 0.8 }
            try file.write(from: buffer)
            remaining -= count
        }
    }
}
