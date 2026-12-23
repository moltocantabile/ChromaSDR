import Foundation

/// UAT basic and long downlinks are shortened Reed–Solomon words over GF(256).
/// The primitive polynomial is x⁸+x⁷+x²+x+1. The first generator root is α¹²⁰.
enum UATErrorCorrection {
    private static let field: (exp: [UInt8], log: [Int]) = {
        var exp = [UInt8](repeating: 0, count: 510)
        var log = [Int](repeating: 0, count: 256)
        var x = 1
        for i in 0..<255 {
            exp[i] = UInt8(x)
            exp[i + 255] = UInt8(x)
            log[x] = i
            x <<= 1
            if x > 255 { x ^= 0x187 }
        }
        return (exp, log)
    }()

    private static func multiply(_ a: UInt8, _ b: UInt8) -> UInt8 {
        if a == 0 || b == 0 { return 0 }
        return field.exp[field.log[Int(a)] + field.log[Int(b)]]
    }

    private static func inverse(_ x: UInt8) -> UInt8 { field.exp[255 - field.log[Int(x)]] }

    private static func syndromes(_ symbols: [UInt8], parity: Int) -> [UInt8] {
        (120..<(120 + parity)).map { i in
            let root = field.exp[i]
            return symbols.reduce(UInt8(0)) { multiply($0, root) ^ $1 }
        }
    }

    static func correct(_ word: [UInt8]) -> (payload: [UInt8], repaired: Int)? {
        guard word.count == 30 || word.count == 48 else { return nil }
        let parity = word.count == 30 ? 12 : 14
        let syndrome = syndromes(word, parity: parity)
        if !syndrome.contains(where: { $0 != 0 }) { return (Array(word.dropLast(parity)), 0) }

        // Berlekamp–Massey gives the shortest recurrence over the syndrome sequence.
        var locator = [UInt8](repeating: 0, count: parity + 1)
        locator[0] = 1
        var previous = locator
        var order = 0, shift = 1
        var last: UInt8 = 1
        for i in 0..<parity {
            var error = syndrome[i]
            for j in 0..<order { error ^= multiply(locator[j + 1], syndrome[i - 1 - j]) }
            if error == 0 { shift += 1; continue }
            let saved = locator
            let scale = multiply(error, inverse(last))
            for j in shift...parity { locator[j] ^= multiply(scale, previous[j - shift]) }
            if 2 * order <= i {
                order = i + 1 - order
                guard order <= parity / 2 else { return nil }
                previous = saved
                last = error
                shift = 1
            } else { shift += 1 }
        }
        guard order > 0 else { return nil }

        // Chien search only the transmitted symbols. Reject roots in the shortened prefix.
        let powers = (0..<word.count).filter { exponent in
            let inverseRoot = field.exp[255 - exponent]
            return locator[0...order].reversed().reduce(UInt8(0)) { multiply($0, inverseRoot) ^ $1 } == 0
        }
        guard powers.count == order else { return nil }

        // Solve the small Vandermonde system for up to seven error magnitudes.
        var matrix = (0..<order).map { row in
            powers.map { field.exp[((120 + row) * $0) % 255] } + [syndrome[row]]
        }
        for col in 0..<order {
            guard let pivot = (col..<order).first(where: { matrix[$0][col] != 0 }) else { return nil }
            matrix.swapAt(pivot, col)
            let scale = inverse(matrix[col][col])
            for j in col...order { matrix[col][j] = multiply(matrix[col][j], scale) }
            for row in 0..<order where row != col {
                let factor = matrix[row][col]
                for j in col...order { matrix[row][j] ^= multiply(factor, matrix[col][j]) }
            }
        }
        var repaired = word
        for (i, exponent) in powers.enumerated() { repaired[word.count - 1 - exponent] ^= matrix[i][order] }
        guard syndromes(repaired, parity: parity).allSatisfy({ $0 == 0 }) else { return nil }
        return (Array(repaired.dropLast(parity)), order)
    }
}
