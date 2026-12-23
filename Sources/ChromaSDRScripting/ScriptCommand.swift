import Foundation

public enum ScriptOperation: String, Codable, Sendable, CaseIterable {
    case tune
    case setSampleRate
    case capture
    case transmit
    case wait

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let name = try container.decode(String.self)
        if name == "set_sample_rate" {
            self = .setSampleRate
        } else if let value = Self(rawValue: name) {
            self = value
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown radio command '\(name)'.")
        }
    }
}

/// The app validates these actions before applying them in submission order.
public struct ScriptCommand: Codable, Equatable, Sendable {
    public let op: ScriptOperation
    public let payload: ScriptPayload

    public init(op: ScriptOperation, payload: ScriptPayload) {
        self.op = op
        self.payload = payload
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        op = try container.decode(ScriptOperation.self, forKey: .op)
        payload = try container.decode(ScriptPayload.self, forKey: .payload)
        switch op {
        case .tune:
            guard let centerFrequencyHz = payload.centerFrequencyHz else {
                throw DecodingError.dataCorruptedError(forKey: .payload, in: container, debugDescription: "tune requires center_frequency_hz")
            }
            guard centerFrequencyHz.isFinite else {
                throw DecodingError.dataCorruptedError(forKey: .payload, in: container, debugDescription: "center_frequency_hz must be finite")
            }
        case .setSampleRate:
            guard let sampleRateHz = payload.sampleRateHz else {
                throw DecodingError.dataCorruptedError(forKey: .payload, in: container, debugDescription: "setSampleRate requires sample_rate_hz")
            }
            guard sampleRateHz > 0, sampleRateHz.isFinite else {
                throw DecodingError.dataCorruptedError(forKey: .payload, in: container, debugDescription: "sample_rate_hz must be positive and finite")
            }
        case .capture:
            guard payload.durationSeconds != nil || payload.path != nil else {
                throw DecodingError.dataCorruptedError(forKey: .payload, in: container, debugDescription: "capture requires duration_seconds or path")
            }
            if let durationSeconds = payload.durationSeconds {
                guard durationSeconds > 0, durationSeconds.isFinite else {
                    throw DecodingError.dataCorruptedError(forKey: .payload, in: container, debugDescription: "duration_seconds must be positive and finite")
                }
            }
        case .wait, .transmit:
            let keys = try container.nestedContainer(keyedBy: PayloadKey.self, forKey: .payload).allKeys
            for key in keys {
                guard ScriptPayload.CodingKeys(rawValue: key.stringValue) != nil,
                      op == .transmit || key.stringValue == "duration_seconds" else {
                    throw DecodingError.dataCorruptedError(forKey: .payload, in: container,
                        debugDescription: "Unknown \(op.rawValue) field '\(key.stringValue)'.")
                }
            }
            if let issue = payload.timingError(for: op) {
                throw DecodingError.dataCorruptedError(forKey: .payload, in: container, debugDescription: issue)
            }
        }
    }
}

private struct PayloadKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

public struct ScriptPayload: Codable, Equatable, Sendable {
    public let centerFrequencyHz: Double?
    public let sampleRateHz: Double?
    public let durationSeconds: Double?
    public let path: String?
    public let mode: String?
    public let source: String?
    public let gainDB: Double?
    public let peakDBFS: Double?
    public let toneHz: Double?
    public let text: String?

    public init(
        centerFrequencyHz: Double? = nil,
        sampleRateHz: Double? = nil,
        durationSeconds: Double? = nil,
        path: String? = nil,
        mode: String? = nil,
        source: String? = nil,
        gainDB: Double? = nil,
        peakDBFS: Double? = nil,
        toneHz: Double? = nil,
        text: String? = nil
    ) {
        self.centerFrequencyHz = centerFrequencyHz
        self.sampleRateHz = sampleRateHz
        self.durationSeconds = durationSeconds
        self.path = path
        self.mode = mode
        self.source = source
        self.gainDB = gainDB
        self.peakDBFS = peakDBFS
        self.toneHz = toneHz
        self.text = text
    }

    package func timingError(for op: ScriptOperation) -> String? {
        if op == .transmit, let mode {
            guard mode == "once" || mode == "continuous" else { return "Use transmit mode once or continuous." }
            return durationSeconds == nil ? nil : "Use transmit mode or duration_seconds separately."
        }
        // Task.sleep and the TX sample counter both need representable durations.
        guard let durationSeconds, durationSeconds.isFinite, durationSeconds > 0,
              durationSeconds < Double(UInt64.max) / 1e9 else {
            return op == .transmit ? "transmit requires positive duration_seconds or mode once or continuous."
                                   : "wait requires positive duration_seconds."
        }
        return nil
    }

    fileprivate enum CodingKeys: String, CodingKey {
        case centerFrequencyHz = "center_frequency_hz"
        case sampleRateHz = "sample_rate_hz"
        case durationSeconds = "duration_seconds"
        case path, mode, source, text
        case gainDB = "gain_db"
        case peakDBFS = "peak_dbfs"
        case toneHz = "tone_hz"
    }
}
