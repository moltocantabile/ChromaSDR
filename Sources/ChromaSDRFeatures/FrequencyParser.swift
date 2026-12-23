import ChromaSDRCore

public enum FrequencyParser {
    public static func parse(_ text: String, defaultUnit: FrequencyUnit = .mhz) -> Double? {
        let compact = text.filter { !$0.isWhitespace }.lowercased()
        guard !compact.isEmpty else { return nil }

        let suffixes: [(String, FrequencyUnit)] = [
            ("ghz", .ghz), ("mhz", .mhz), ("khz", .khz), ("hz", .hz),
            ("g", .ghz), ("m", .mhz), ("k", .khz),
        ]
        let numberText: String
        let unit: FrequencyUnit
        if let suffix = suffixes.first(where: { compact.hasSuffix($0.0) }) {
            numberText = String(compact.dropLast(suffix.0.count))
            unit = suffix.1
        } else {
            numberText = compact
            // Plain long integers in the MHz field are radio dial readings in Hz.
            unit = defaultUnit == .mhz && compact.count >= 5 && compact.allSatisfy(\.isNumber)
                ? .hz : defaultUnit
        }

        guard let value = Double(normalizingDecimals(in: numberText)),
              value.isFinite, value >= 0 else { return nil }
        let frequencyHz = value * unit.hertzMultiplier
        return frequencyHz.isFinite ? frequencyHz : nil
    }

    private static func normalizingDecimals(in text: String) -> String {
        let decimalSeparator: Character
        let groupingSeparator: Character?
        if let comma = text.firstIndex(of: ","), let dot = text.firstIndex(of: ".") {
            if comma > dot {
                decimalSeparator = ","
                groupingSeparator = "."
            } else {
                decimalSeparator = "."
                groupingSeparator = ","
            }
        } else if text.contains(",") {
            decimalSeparator = ","
            groupingSeparator = nil
        } else {
            decimalSeparator = "."
            groupingSeparator = nil
        }

        var normalized = ""
        for character in text {
            if character == decimalSeparator {
                normalized.append(".")
                continue
            }
            if let groupingSeparator, character == groupingSeparator { continue }
            normalized.append(character)
        }
        return normalized
    }
}
