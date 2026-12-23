import ChromaSDRHardware

public func iioErrorPointerTests() -> [TestCase] {
    [
        TestCase(name: "libiio error decoder preserves nil") {
            try expectEqual(IIOErrorPointer.errno(nil), nil)
        },
        TestCase(name: "libiio error decoder preserves valid low and high addresses") {
            for address: UInt in [0x1_000, UInt(bitPattern: Int.max)] {
                try expectEqual(IIOErrorPointer.errno(pointer(address: address)), nil)
            }
        },
        TestCase(name: "libiio error decoder returns EPERM ENOMEM and ETIMEDOUT") {
            for errno: Int32 in [-1, -5, -12, -110] {
                try expectEqual(IIOErrorPointer.errno(errorPointer(errno)), errno)
            }
        },
        TestCase(name: "libiio error decoder honors the -4095 boundary") {
            try expectEqual(IIOErrorPointer.errno(errorPointer(-4_095)), -4_095)
            try expectEqual(IIOErrorPointer.errno(errorPointer(-4_096)), nil)
            try expectEqual(IIOErrorPointer.errno(errorPointer(-1)), -1)
        },
        TestCase(name: "libiio error decoder does not treat the former small-integer range as errors") {
            for address: UInt in [1, 4_095] {
                try expectEqual(IIOErrorPointer.errno(pointer(address: address)), nil)
            }
        },
        TestCase(name: "libiio error decoder preserves non-error high addresses") {
            for address: UInt in [UInt.max - 4_096, UInt(bitPattern: Int.max)] {
                try expectEqual(IIOErrorPointer.errno(pointer(address: address)), nil)
            }
        },
    ]
}

private func pointer(address: UInt) -> UnsafeMutableRawPointer? {
    UnsafeMutableRawPointer(bitPattern: address)
}

private func errorPointer(_ errno: Int32) -> UnsafeMutableRawPointer? {
    pointer(address: UInt(bitPattern: Int(errno)))
}
