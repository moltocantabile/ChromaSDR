import Foundation

public enum SSTVDecoderPhase: String, Sendable {
    case searching, decodingVIS, receiving, completed, invalidInput
}

public enum SSTVMode: String, Sendable, CaseIterable {
    case robot36 = "Robot 36"
    case pd120 = "PD120"

    public var width: Int { self == .robot36 ? 320 : 640 }
    public var height: Int { self == .robot36 ? 240 : 496 }
    fileprivate var syncSamples: Int { self == .robot36 ? SSTVTiming.syncSamples : SSTVTiming.pd120Sync }
    fileprivate var period: Double { self == .robot36 ? Double(SSTVTiming.lineSamples) : SSTVTiming.pd120Pair }
    fileprivate var rowsPerSync: Int { self == .robot36 ? 1 : 2 }
}

public struct SSTVProgress: Sendable, Equatable {
    public let phase: SSTVDecoderPhase
    public let decodedLines: Int
    public let mode: SSTVMode?

    public init(phase: SSTVDecoderPhase, decodedLines: Int, mode: SSTVMode? = nil) {
        self.phase = phase
        self.decodedLines = decodedLines
        self.mode = mode
    }
}

public struct SSTVFrame: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let rgbPixels: [UInt8]
    public var mode: SSTVMode? { SSTVMode.allCases.first { $0.width == width && $0.height == height } }

    public init(width: Int, height: Int, rgbPixels: [UInt8]) {
        self.width = width
        self.height = height
        self.rgbPixels = rgbPixels
    }
}

/// Serial SSTV receiver. A valid VIS header selects the scan timing and color format.
public final class SSTVDecoder {
    public var onProgress: ((SSTVProgress) -> Void)?

    private enum Stage {
        case searching
        case awaitingFirstLine(Int)
        case receiving
    }

    private var history = SSTVSampleHistory()
    private var stage = Stage.searching
    // Absolute 48 kHz sample indices. A new VIS can arrive mid-frame.
    private var nextVISCheck = 0
    private var candidateStart: Int?
    private var nextLineCheck = 0
    private var correctionHz = 0.0
    private var lineStart = 0.0
    private var mode = SSTVMode.robot36
    private var period = Double(SSTVTiming.lineSamples)
    private var misses = 0
    private var separators = 0
    private var lines = 0
    private(set) var pixels = [UInt8]()
    private var luma = [Double](repeating: 0, count: 640)
    private var cr = [Double](repeating: 0, count: 640)
    private var cb = [Double](repeating: 0, count: 640)

    public init() {}

    public func process(_ buffer: AudioBuffer) -> SSTVFrame? {
        guard buffer.sampleRate == SSTVTiming.sampleRate, buffer.channelLayout == .mono,
              buffer.samples.allSatisfy(\.isFinite) else {
            history = SSTVSampleHistory()
            nextVISCheck = 0
            candidateStart = nil
            discardFrame(.invalidInput)
            return nil
        }
        var result: SSTVFrame?
        for sample in buffer.samples {
            guard history.append(sample) else { continue }
            let time = history.latest
            if time >= nextVISCheck { checkVIS(at: time) }
            switch stage {
            case .searching:
                continue
            case .awaitingFirstLine(let expected):
                guard time >= expected + mode.syncSamples + 816 else { continue }
                guard let sync = history.lineSync(near: expected, radius: 640, correctionHz: correctionHz,
                                                  syncSamples: mode.syncSamples),
                      let porch = history.toneFrequency(center: sync + mode.syncSamples + (mode == .pd120 ? 50 : 108),
                                                         window: mode == .pd120 ? 72 : 120),
                      (1_300...2_500).contains(porch - correctionHz) else {
                    discardFrame()
                    continue
                }
                lineStart = Double(sync)
                period = mode.period
                lines = 0
                misses = 0
                separators = 0
                pixels.removeAll(keepingCapacity: true)
                pixels.reserveCapacity(mode.width * mode.height * 3)
                stage = .receiving
                nextLineCheck = sync + Int(period.rounded()) + mode.syncSamples + 288
                onProgress?(SSTVProgress(phase: .receiving, decodedLines: 0, mode: mode))
            case .receiving:
                guard time >= nextLineCheck else { continue }
                let final = lines + mode.rowsPerSync == mode.height
                guard (final || trackSync()), decodeScan(final: final) else {
                    discardFrame()
                    continue
                }
                lines += mode.rowsPerSync
                onProgress?(SSTVProgress(phase: .receiving, decodedLines: lines, mode: mode))
                if final {
                    result = SSTVFrame(width: mode.width, height: mode.height, rgbPixels: pixels)
                    stage = .searching
                    onProgress?(SSTVProgress(phase: .completed, decodedLines: lines, mode: mode))
                } else {
                    lineStart += period
                    // The transmitter may stop on the last sample. Allow for
                    // discriminator delay and one pixel of clock uncertainty.
                    let end = Int((lineStart + period).rounded())
                    nextLineCheck = lines + mode.rowsPerSync == mode.height
                        ? end - SSTVSampleHistory.latency - 14 : end + mode.syncSamples + 288
                }
            }
        }
        return result
    }

    // The 10 ms leader break and VIS tones can look like on-time syncs
    // after an interruption. Keep tracking rows until the entire VIS verifies.
    private func checkVIS(at time: Int) {
        nextVISCheck = time + 48
        if let start = candidateStart {
            candidateStart = nil
            guard let header = readHeader(at: start) else {
                if case .searching = stage { onProgress?(SSTVProgress(phase: .searching, decodedLines: 0)) }
                return
            }
            correctionHz = header.offsetHz
            mode = header.mode
            stage = .awaitingFirstLine(start + 10 * SSTVTiming.visBitSamples)
            onProgress?(SSTVProgress(phase: .searching, decodedLines: 0))
            return
        }

        // Require 20 ms near 1,200 Hz following at least 100 ms of leader.
        let start = time - 960
        guard let tail = history.toneFrequency(center: start + 720, window: 384),
              abs(tail - 1_200) <= 170,
              let hz = history.toneFrequency(center: start + 480, window: 960),
              abs(hz - 1_200) <= 120, abs(tail - hz) <= 50,
              let leader = history.toneFrequency(center: start - 2_880, window: 4_800),
              abs(leader - 1_900) <= 175 else { return }
        candidateStart = start
        nextVISCheck = start + 9 * SSTVTiming.visBitSamples + 960
        if case .searching = stage { onProgress?(SSTVProgress(phase: .decodingVIS, decodedLines: 0)) }
    }

    private func readHeader(at start: Int) -> (mode: SSTVMode, offsetHz: Double)? {
        let bitSamples = SSTVTiming.visBitSamples
        guard let startHz = history.toneFrequency(center: start + 720, window: 960),
              let stopHz = history.toneFrequency(center: start + 9 * bitSamples + 480, window: 720),
              abs(startHz - 1_200) <= 120, abs(stopHz - startHz) <= 50 else { return nil }
        var bits = [UInt8]()
        for symbol in 1...8 {
            let center = start + bitSamples * symbol + 720
            guard let hz = history.toneFrequency(center: center, window: 960) else { return nil }
            let delta = hz - startHz
            guard abs(abs(delta) - 100) <= 50 else { return nil }
            bits.append(delta < 0 ? 1 : 0)
        }
        switch SSTVVIS.parse(bits) {
        case SSTVVIS.robot36: return (.robot36, startHz - 1_200)
        case SSTVVIS.pd120: return (.pd120, startHz - 1_200)
        default: return nil
        }
    }

    // Track position and sample-clock error separately. A fade may erase
    // up to three consecutive syncs without changing the row or chroma order.
    private func trackSync() -> Bool {
        let predicted = Int((lineStart + period).rounded())
        guard let sync = history.lineSync(near: predicted, radius: 160, correctionHz: correctionHz,
                                          syncSamples: mode.syncSamples) else {
            misses += 1
            return misses < 4
        }
        misses = 0
        // Follow slow tuning drift from the middle 6 ms of a reliable sync.
        if let hz = history.toneFrequency(center: sync + 216, window: 288) {
            let delta = hz - 1_200 - correctionHz
            if abs(delta) < 65 { correctionHz += delta / 8 }
        }
        let error = Double(sync - predicted)
        if lines == 0 {
            // The first sync may be merged with the VIS stop.
            lineStart += error
        } else {
            lineStart += error * 0.2
            let limit = mode.period / 144
            period = min(mode.period + limit, max(mode.period - limit, period + min(70, max(-70, error)) * 0.02))
        }
        return true
    }

    private func decodeScan(final: Bool) -> Bool {
        if final {
            guard let hz = history.toneFrequency(center: history.latest - 128, window: 256),
                  (1_250...2_550).contains(hz - correctionHz) else { return false }
        }
        switch mode {
        case .robot36: return decodeRobot36(final: final)
        case .pd120:
            decodePD120()
            return true
        }
    }

    // Each 508.48 ms PD120 scan carries two luma planes and shared chroma in Y₁, Cr, Cb, Y₂ order.
    // Keep the fractional 9.12 samples per pixel through the end of the second line.
    private func decodePD120() {
        let scale = period / SSTVTiming.pd120Pair
        let step = SSTVTiming.pd120Plane / 640
        func pixel(_ x: Int, _ plane: Int) -> Double {
            let start = SSTVTiming.pd120LumaStart + SSTVTiming.pd120Plane * Double(plane)
            let center = Int((lineStart + scale * (start + (Double(x) + 0.5) * step)).rounded())
            let tone = history.toneFrequency(center: min(history.latest - 10, center), window: 20) ?? 0
            // PD120 uses studio-range BT.601 (Y 16...235, Cr and Cb 16...240).
            let code = (tone - correctionHz - 1_500) * 255 / 800
            return min(1, max(0, (code - 16) / (plane == 0 || plane == 3 ? 219 : 224)))
        }
        for x in 0..<640 {
            cr[x] = pixel(x, 1)
            cb[x] = pixel(x, 2)
        }
        for plane in [0, 3] {
            for x in 0..<640 {
                let rgb = SSTVColor.rgb(luma: pixel(x, plane), u: cb[x], v: cr[x])
                pixels.append(rgb.0)
                pixels.append(rgb.1)
                pixels.append(rgb.2)
            }
        }
    }

    private func decodeRobot36(final: Bool) -> Bool {
        let odd = !lines.isMultiple(of: 2)
        let scale = period / Double(SSTVTiming.lineSamples)
        let separatorCenter = Int((lineStart + Double(SSTVTiming.lumaEnd + 108) * scale).rounded())
        let separatorHz = history.toneFrequency(center: separatorCenter, window: 128) ?? 0
        let validSeparator = abs(separatorHz - correctionHz - (odd ? 2_300 : 1_500)) < 200
        if validSeparator { separators += 1 }
        // Permit occasional damaged separators, but reject reversed color order
        // and require a real last row even when a truncated stream continues.
        if final && (!validSeparator || separators < 180) { return false }
        let samplesPerPixel = Double(SSTVTiming.lumaEnd - SSTVTiming.lumaStart) / 320
        func pixel(_ index: Int, _ start: Int) -> Double {
            let nominal = Double(start) + (Double(index) + 0.5) * samplesPerPixel
            let center = Int((lineStart + scale * nominal).rounded())
            let value = history.toneFrequency(center: min(history.latest - 12, center), window: 24) ?? 0
            return min(1, max(0, (value - correctionHz - 1_500) / 800))
        }
        for x in 0..<320 {
            luma[(odd ? 320 : 0) + x] = pixel(x, SSTVTiming.lumaStart)
        }
        for x in 0..<160 {
            let value = pixel(x, SSTVTiming.chromaStart)
            if odd { cb[x] = value } else { cr[x] = value }
        }
        // A Cr/Cb pair belongs to both rows. Wait for Cb before rendering either.
        if odd {
            for x in 0..<640 {
                let pair = (x % 320) / 2
                let rgb = SSTVColor.rgb(luma: luma[x], u: cb[pair], v: cr[pair])
                pixels.append(rgb.0)
                pixels.append(rgb.1)
                pixels.append(rgb.2)
            }
        }
        return true
    }

    private func discardFrame(_ phase: SSTVDecoderPhase = .searching) {
        stage = .searching
        pixels.removeAll(keepingCapacity: true)
        onProgress?(SSTVProgress(phase: phase, decodedLines: 0))
    }
}
