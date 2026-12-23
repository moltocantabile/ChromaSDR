import AVFAudio
import ChromaSDRCore
import CryptoKit
import Foundation

/// Pulls file or live PCM at its native clock and emits a continuous, band-limited baseband stream.
/// All state belongs to TXSignalSource's serial read path. Disk reads stay bounded even on long recordings.
final class TXPlayback {
    private typealias Block = (real: [Float], imaginary: [Float])
    private let inputFrames: Int
    private let pull: (Int) throws -> [Float]
    private let voiceFilter: PolyphaseComplexResampler?
    private let resampler: PolyphaseComplexResampler?
    private var remaining: Int?
    private var pending: Block = ([], [])
    private var position = 0

    convenience init(iq url: URL, outputRateHz: Double, loop: Bool) throws {
        let file: PlaybackFile
        let frames: Int
        let rate: Double
        let checksum: Data?
        let formats: [String: SigMFSampleFormat] = [
            "c8": .ci8_le, "cs8": .ci8_le, "c16": .ci16_le, "cs16": .ci16_le, "cf32": .cf32_le
        ]
        if let format = formats[url.pathExtension.lowercased()] {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let bytes = (attributes[.size] as? NSNumber)?.intValue,
                  bytes.isMultiple(of: format.bytesPerFrame) else {
                throw TXInputError("Choose a raw file containing complete I/Q sample pairs.")
            }
            frames = bytes / format.bytesPerFrame
            rate = outputRateHz
            checksum = nil
            file = try PlaybackFile(url: url, rawFormat: format)
        } else {
            let (metadata, recording) = try PlaybackFile.open(url)
            file = recording
            frames = metadata.frameCount
            rate = metadata.sampleRate
            checksum = metadata.sha256
        }
        var hash = SHA256()
        try self.init(rateHz: rate, outputRateHz: outputRateHz, frames: frames, loop: loop) { count, restart, last in
            if restart {
                try file.seek(frameOffset: 0)
                hash = SHA256()
            }
            let block = try file.read(frameCount: count)
            if let checksum {
                hash.update(data: block.data)
                if last, Data(hash.finalize()) != checksum {
                    throw TXInputError("The I/Q checksum does not match this recording.")
                }
            }
            return block.samples
        }
    }

    convenience init(audio settings: TXSignalSettings, outputRateHz: Double, live: TXLiveAudio?) throws {
        let rate: Double
        let frames: Int?
        let read: (Int, Bool) throws -> [Float]
        if let mode = settings.kind.sstvMode, let url = settings.imageURL {
            var encoder = try SSTVEncoder(frame: SSTVFrame.image(at: url, mode: mode))
            rate = SSTVEncoder.sampleRateHz
            frames = encoder.sampleCount
            read = { count, _ in encoder.read(count) }
        } else if settings.useMicrophone {
            guard let live else { throw TXInputError("Start microphone capture before transmitting.") }
            rate = live.sampleRateHz
            frames = nil
            read = { count, _ in try live.read(count) }
        } else {
            guard let url = settings.audioURL else { throw TXInputError("Choose a local audio file.") }
            let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
            let format = file.processingFormat
            rate = format.sampleRate
            frames = Int(file.length)
            let channels = Int(format.channelCount)
            guard (1...32).contains(channels),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192) else {
                throw TXInputError("Could not decode audio channels.")
            }
            read = { count, restart in
                if restart { file.framePosition = 0 }
                try file.read(into: buffer, frameCount: AVAudioFrameCount(count))
                guard buffer.frameLength == count, let data = buffer.floatChannelData else {
                    throw TXInputError("The audio file ended earlier than expected.")
                }
                var mono = [Float](repeating: 0, count: count)
                for channel in 0..<channels {
                    for index in 0..<count { mono[index] += data[channel][index] / Float(channels) }
                }
                return mono
            }
        }
        // The positive-frequency half of a real signal has half its amplitude.
        let gainDB = settings.kind.sstvMode != nil ? 0 : settings.audioGainDB
        let gain = Float(pow(10, gainDB / 20)) * (settings.kind.isSideband ? 2 : 1)
        let limitHz: Double = settings.kind == .nfm || settings.kind.sstvMode != nil || settings.kind.isSideband ? 3_000 : 15_000
        try self.init(rateHz: rate, outputRateHz: outputRateHz, frames: frames, loop: settings.loop,
                      audioCutoffHz: limitHz, sideband: settings.kind.isSideband) { count, restart, _ in
            let mono = try read(count, restart)
            var samples = [Float](repeating: 0, count: count * 2)
            for i in 0..<count {
                guard mono[i].isFinite else { throw TXInputError("The input contains invalid audio samples.") }
                samples[2 * i] = max(-1, min(1, mono[i])) * gain
            }
            return samples
        }
    }

    private init(rateHz: Double, outputRateHz: Double, frames: Int?, loop: Bool, audioCutoffHz: Double? = nil,
                 sideband: Bool = false, read: @escaping (_ count: Int, _ restart: Bool, _ last: Bool) throws -> [Float]) throws {
        let ratio = outputRateHz / rateHz
        let maxRate = audioCutoffHz == nil ? 100_000_000.0 : 384_000.0
        guard (8_000...maxRate).contains(rateHz), (1.0 / 32...4_096).contains(ratio) else {
            throw TXInputError("The recording sample rate is outside the supported range. Select a closer TX sample rate.")
        }
        if let frames {
            guard frames > 0, let duration = Int(exactly: (Double(frames) * ratio).rounded()) else {
                throw TXInputError("Choose a nonempty recording with a valid duration.")
            }
            if !loop { remaining = max(1, duration) }
        }
        inputFrames = min(8_192, max(1, Int(32_768 / ratio)))
        // Select a positive-frequency 300–3,000 Hz voice band at audio rate. This keeps
        // the long complex FIR out of the radio-rate interpolation path.
        if sideband {
            voiceFilter = PolyphaseComplexResampler(inputRate: rateHz, outputRate: 12_000,
                                                     cutoffHz: 1_350, centerHz: 1_650,
                                                     minimumTapCount: Int(rateHz / 150))
            resampler = PolyphaseComplexResampler(inputRate: 12_000, outputRate: outputRateHz,
                                                   cutoffHz: min(5_000, outputRateHz * 0.45))
        } else {
            voiceFilter = nil
            if rateHz != outputRateHz || audioCutoffHz != nil {
                let cutoff = min(audioCutoffHz ?? .infinity, min(rateHz, outputRateHz) * 0.45)
                let taps = audioCutoffHz == nil ? 65 : max(65, Int(rateHz / cutoff * 4))
                resampler = PolyphaseComplexResampler(inputRate: rateHz, outputRate: outputRateHz, cutoffHz: cutoff,
                                                       minimumTapCount: taps)
            } else {
                resampler = nil
            }
        }

        var cursor = 0
        var cache = [Float]()
        pull = { requested in
            var input = [Float]()
            input.reserveCapacity(requested * 2)
            while input.count < requested * 2 {
                let restart = frames == cursor
                if restart {
                    if !loop {
                        input.append(contentsOf: repeatElement(0, count: requested * 2 - input.count))
                        break
                    }
                    cursor = 0
                }
                let needed = requested - input.count / 2
                if !cache.isEmpty, let frames {
                    input.append(contentsOf: cache[2 * cursor..<2 * (cursor + needed)])
                    cursor = (cursor + needed) % frames
                    break
                }
                let count = min(needed, (frames ?? Int.max) - cursor)
                let samples = try read(count, restart, cursor + count == frames)
                guard samples.count == count * 2, samples.allSatisfy(\.isFinite) else {
                    throw TXInputError("The recording contains invalid samples.")
                }
                input.append(contentsOf: samples)
                // Cache short loops as whole periods so even a one-frame file needs a single copy per block.
                if loop, frames == count {
                    cache = samples
                    while cache.count < 2 * (count + requested) { cache += cache }
                }
                cursor += count
            }
            return input
        }
    }

    func read(_ count: Int) throws -> (real: [Float], imaginary: [Float]) {
        let length = min(count, remaining ?? count)
        var output: Block = ([], [])
        output.real.reserveCapacity(length)
        output.imaginary.reserveCapacity(length)
        while output.real.count < length {
            if position == pending.real.count {
                var samples = try pull(inputFrames)
                if let voiceFilter {
                    let analytic = voiceFilter.process(samples)
                    samples.removeAll(keepingCapacity: true)
                    for index in analytic.real.indices {
                        samples.append(analytic.real[index])
                        samples.append(analytic.imaginary[index])
                    }
                }
                if let resampler {
                    pending = ([], [])
                    pending = resampler.process(samples)
                } else {
                    pending.real.removeAll(keepingCapacity: true)
                    pending.imaginary.removeAll(keepingCapacity: true)
                    for frame in 0..<inputFrames {
                        pending.real.append(samples[2 * frame])
                        pending.imaginary.append(samples[2 * frame + 1])
                    }
                }
                position = 0
            }
            let end = min(position + length - output.real.count, pending.real.count)
            output.real.append(contentsOf: pending.real[position..<end])
            output.imaginary.append(contentsOf: pending.imaginary[position..<end])
            position = end
        }
        remaining? -= length
        return output
    }
}
