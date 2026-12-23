import Foundation

public enum RDSBlockOffset: UInt16, Sendable, Equatable, CaseIterable {
    case a = 0x0FC
    case b = 0x198
    case c = 0x168
    case cPrime = 0x350
    case d = 0x1B4
}

/// One 26-bit RDS block: 16 information bits followed by the XOR of the
/// 10-bit CRC checkword and the block offset word.
public struct RDSBlock: Sendable, Equatable {
    public let offset: RDSBlockOffset
    public let information: UInt16
    public let checkword: UInt16

    public var word: UInt32 {
        (UInt32(information) << 10) | UInt32(checkword)
    }

    public init?(word: UInt32) {
        guard word & 0xFC00_0000 == 0,
              let offset = RDSBlockOffset(rawValue: Self.syndrome(word)) else { return nil }
        self.offset = offset
        self.information = UInt16((word >> 10) & 0xFFFF)
        self.checkword = UInt16(word & 0x03FF)
    }

    public static func isValid(_ word: UInt32) -> Bool {
        word & 0xFC00_0000 == 0 && RDSBlockOffset(rawValue: syndrome(word)) != nil
    }

    /// Polynomial division by x^10 + x^8 + x^7 + x^5 + x^4 + x^3 + 1.
    /// A valid shortened cyclic codeword leaves its offset word as the syndrome.
    package static func syndrome(_ word: UInt32) -> UInt16 {
        var remainder = word & 0x03FF_FFFF
        for degree in stride(from: 25, through: 10, by: -1) {
            if remainder & (UInt32(1) << UInt32(degree)) != 0 {
                remainder ^= UInt32(0x5B9) << UInt32(degree - 10)
            }
        }
        return UInt16(remainder & 0x03FF)
    }
}

/// Four CRC-valid blocks in on-air order. Version-B groups repeat the PI in C′.
public struct RDSGroup: Sendable, Equatable {
    public let a: RDSBlock
    public let b: RDSBlock
    public let c: RDSBlock
    public let d: RDSBlock

    public init?(a: RDSBlock, b: RDSBlock, c: RDSBlock, d: RDSBlock) {
        let versionB = b.information & 0x0800 != 0
        guard a.offset == .a, b.offset == .b, d.offset == .d,
              c.offset == (versionB ? .cPrime : .c),
              !versionB || c.information == a.information else { return nil }
        self.a = a
        self.b = b
        self.c = c
        self.d = d
    }

    public var blocks: [RDSBlock] { [a, b, c, d] }

    public var programmeIdentification: UInt16 { a.information }

    public var groupType: Int { Int((b.information >> 12) & 0x000F) }

    public var isVersionB: Bool { b.information & 0x0800 != 0 }

    public var segmentIndex: Int? {
        switch groupType {
        case 0:
            // Bit 2 is decoder identification (DI), separate from the PS address.
            return Int(b.information & 0x0003)
        case 2:
            return Int(b.information & 0x000F)
        default:
            return nil
        }
    }

    public var programmeTypeCode: Int? {
        Int((b.information >> 5) & 0x001F)
    }

    /// Raw bytes of blocks C/C′ and D. Only 2A carries text in both blocks.
    public var textBytes: [UInt8] {
        [
            UInt8(truncatingIfNeeded: c.information >> 8),
            UInt8(truncatingIfNeeded: c.information),
            UInt8(truncatingIfNeeded: d.information >> 8),
            UInt8(truncatingIfNeeded: d.information)
        ]
    }
}
