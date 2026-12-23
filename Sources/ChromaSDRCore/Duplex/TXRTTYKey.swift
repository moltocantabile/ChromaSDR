import Foundation

/// ITA2 asynchronous FSK. Half-bit units let the stop interval last exactly 1.5 bits.
package struct TXRTTYKey {
    private static let letters = Dictionary(uniqueKeysWithValues: zip("ABCDEFGHIJKLMNOPQRSTUVWXYZ", [
        3, 25, 14, 9, 1, 13, 26, 20, 6, 11, 15, 18, 28, 12, 24, 22, 23, 10, 5, 16, 7, 30, 19, 29, 21, 17
    ]))
    private static let figures: [Character: Int] = [
        "0": 22, "1": 23, "2": 19, "3": 1, "4": 10, "5": 16, "6": 21, "7": 7, "8": 6, "9": 24,
        "-": 3, "'": 5, ",": 12, ":": 14, "(": 15, "\"": 17, ")": 18, "?": 25, ".": 28, "/": 29, ";": 30
    ]
    package let levels: [Float]
    private let framesPerUnit: Double
    private let loop: Bool
    private var unit = 0
    private var frame = 0

    package init(message: String, baud: Double, sampleRateHz: Double, loop: Bool) throws {
        guard (25...300).contains(baud), !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              message.count <= 256 else {
            throw DuplexError.invalidConfiguration("Enter an RTTY message of 1–256 characters and a rate of 25–300 baud.")
        }
        var symbols = [Float](repeating: 1, count: 16)
        func send(_ code: Int) {
            symbols += [-1, -1]
            for bit in 0..<5 {
                let value: Float = (code >> bit) & 1 == 1 ? 1 : -1
                symbols += [value, value]
            }
            symbols += [1, 1, 1]
        }
        send(31)
        var shifted = false
        for character in message.uppercased() {
            if character == "\r\n" {
                send(8)
                send(2)
                continue
            }
            if character.isWhitespace {
                send(character == "\r" ? 8 : character == "\n" ? 2 : 4)
                continue
            }
            if let letter = Self.letters[character] {
                if shifted { send(31) }
                shifted = false
                send(letter)
            } else if let figure = Self.figures[character] {
                if !shifted { send(27) }
                shifted = true
                send(figure)
            } else {
                throw DuplexError.invalidConfiguration("Unsupported RTTY character “\(character)”. Use A–Z, 0–9 and ITA2 punctuation.")
            }
        }
        if shifted { send(31) }
        send(8)
        send(2)
        levels = symbols
        framesPerUnit = sampleRateHz / (2 * baud)
        self.loop = loop
    }

    package mutating func levels(count: Int) -> [Float] {
        var output = [Float]()
        output.reserveCapacity(count)
        while output.count < count, unit < levels.count {
            // Round the accumulated clock, never each independent bit.
            let end = Int((Double(unit + 1) * framesPerUnit).rounded())
            let length = min(count - output.count, end - frame)
            output.append(contentsOf: repeatElement(levels[unit], count: length))
            frame += length
            if frame == end {
                unit += 1
                if loop, unit == levels.count {
                    unit = 0
                    frame = 0
                }
            }
        }
        return output
    }
}
