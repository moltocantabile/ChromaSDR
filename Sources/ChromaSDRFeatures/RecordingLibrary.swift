import ChromaSDRCore
import Foundation

/// One row per dataset, regardless of the number of companion files.
package struct RecordingFile: Identifiable, Sendable {
    package enum Kind: String, Sendable {
        case audio = "WAV audio"
        case native = "I/Q"
        case sigMF = "SigMF"
        case wavIQ = "WAV-IQ"
        case unavailable = "Unavailable"
    }

    package let id: URL
    package let kind: Kind
    package let date: Date
    package let byteCount: Int64
    package let frequencyHz: Double?
    package let mode: DemodulationMode?
    package let durationSeconds: Double?
    package let issue: String?

    package func matches(_ query: String) -> Bool {
        let filter = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if filter.isEmpty { return true }
        if let frequencyHz, let selected = FrequencyParser.parse(filter), abs(frequencyHz - selected) < 0.5 { return true }
        let frequency = frequencyHz.map { String(format: "%.6f MHz %.0f Hz", $0 / 1e6, $0) } ?? ""
        return [id.lastPathComponent, kind.rawValue, frequency, mode?.title ?? ""]
            .contains { $0.localizedCaseInsensitiveContains(filter) }
    }

    @concurrent
    package static func list(in directory: URL) async throws -> [Self] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
            )
        } catch CocoaError.fileReadNoSuchFile {
            // The recorder creates the directory on first use.
            return []
        }
        var result = [Self]()
        for url in files {
            try Task.checkCancellation()
            guard ["iq", "sigmf", "sigmf-data", "wav"].contains(url.pathExtension.lowercased()),
                  let info = try? url.resourceValues(forKeys: keys), info.isRegularFile == true,
                  info.isSymbolicLink == false else { continue }
            let size = Int64(info.fileSize ?? 0)
            let date = info.contentModificationDate ?? .distantPast
            do {
                let ext = url.pathExtension.lowercased()
                let base = url.deletingPathExtension()
                let metadataURL = switch ext {
                case "sigmf": url.appendingPathExtension("sigmf-meta")
                case "sigmf-data": base.appendingPathExtension("sigmf-meta")
                default: base.appendingPathExtension("json")
                }
                if FileManager.default.fileExists(atPath: metadataURL.path) {
                    let metadata = try metadataURL.resourceValues(forKeys: keys)
                    guard metadata.isRegularFile == true, metadata.isSymbolicLink == false,
                          let bytes = metadata.fileSize, bytes <= IQMetadataFile.maximumByteCount else {
                        throw IQPlaybackError.invalidMetadata("Expected a regular sidecar of at most 4 MiB.")
                    }
                } else if ext == "wav", recordingName(base, hasPrefix: "Audio-") {
                    // AudioRecorder writes its WAV in place and publishes JSON when finished.
                    continue
                }
                if ext == "wav", let audio = audioDetails(url) {
                    let header = audio.header
                    result.append(Self(
                        id: url, kind: .audio, date: audio.sidecar?.createdAt ?? date, byteCount: size,
                        frequencyHz: audio.sidecar?.selectedVFO?.tunedFrequencyHz ?? audio.sidecar?.centerFrequencyHz,
                        mode: audio.sidecar?.mode, durationSeconds: header.durationSeconds, issue: nil
                    ))
                } else {
                    let metadata = try IQPlaybackSource(dataFileURL: url).metadata
                    result.append(Self(
                        id: url, kind: ext == "iq" ? .native : ext == "wav" ? .wavIQ : .sigMF,
                        date: metadata.createdAt, byteCount: size, frequencyHz: metadata.centerFrequency,
                        mode: metadata.configurationAtStart?.demodulationMode,
                        durationSeconds: metadata.durationSeconds, issue: nil
                    ))
                }
            } catch {
                result.append(Self(
                    id: url, kind: .unavailable,
                    date: date, byteCount: size, frequencyHz: nil, mode: nil, durationSeconds: nil,
                    issue: error.localizedDescription
                ))
            }
        }
        return result.sorted {
            $0.date == $1.date ? $0.id.lastPathComponent < $1.id.lastPathComponent : $0.date > $1.date
        }
    }
}

private func recordingName(_ base: URL, hasPrefix prefix: String) -> Bool {
    let stem = base.lastPathComponent
    return stem.hasPrefix(prefix) && UUID(uuidString: String(stem.dropFirst(prefix.count))) != nil
}

private typealias AudioDetails = (header: WAVPlaybackMetadata, sidecar: AudioRecorder.Metadata?)

// An ambiguous sidecar must never send stereo baseband to the speakers.
private func audioDetails(_ url: URL) -> AudioDetails? {
    let sidecar = url.deletingPathExtension().appendingPathExtension("json")
    guard FileManager.default.fileExists(atPath: sidecar.path) else {
        // ChromaSDR's WAV-IQ files retain their identity if the JSON is lost.
        guard !recordingName(url.deletingPathExtension(), hasPrefix: "ChromaSDR-"),
              let header = try? WAVPlaybackReader(url: url).metadata else { return nil }
        return (header, nil)
    }
    guard let data = try? IQMetadataFile.read(sidecar),
          let audio = try? JSONDecoder().decode(AudioRecorder.Metadata.self, from: data),
          let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          fields.keys.allSatisfy({ !["format", "recording", "sampleFormat", "channelLayout"].contains($0) }),
          audio.mode != .raw, audio.audioSampleRateHz == 48_000,
          let header = try? WAVPlaybackReader(url: url).metadata, !header.isFloat, header.bitsPerChannel == 16,
          header.sampleRateHz == audio.audioSampleRateHz, header.channelCount == audio.channelCount,
          header.frameCount == audio.frameCount else { return nil }
    return (header, audio)
}

@concurrent
package func recordingUsesAudioPlayer(_ url: URL) async -> Bool {
    url.pathExtension.lowercased() == "wav" && audioDetails(url) != nil
}
