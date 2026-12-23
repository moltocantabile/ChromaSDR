package enum IIOErrorPointer {
    package static func errno(_ pointer: UnsafeRawPointer?) -> Int32? {
        guard let pointer else { return nil }
        let address = UInt(bitPattern: pointer)
        // Match libiio's iio_err: the top 4,095 pointer values encode negative errors.
        guard address >= UInt.max - 4_094 else { return nil }
        return Int32(bitPattern: UInt32(truncatingIfNeeded: address))
    }
}
