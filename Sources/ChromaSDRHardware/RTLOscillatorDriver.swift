import ChromaSDRCore
import Foundation

// The handle and all calls into librtlsdr stay on a single worker.
package protocol RTLOscillatorIO: AnyObject {
    var writeSeconds: Double { get }
    func confirm(programmedHz: Double) throws
    func prepare() throws
    func tune(targetHz: Double) throws -> Double
    func standby() -> Bool
    func close() -> Bool
}

extension RTLOscillatorIO {
    package var writeSeconds: Double { 0 }
}

/// Uses the R820T/2 power-on IF. Setting bandwidth or sample rate changes it.
package final class RTLOscillatorDriver: RTLOscillatorIO {
    private static let ifHz = 3_570_000.0
    private static let referenceHz = 28_800_000.0
    private typealias ReadUSB = @convention(c) (
        UnsafeMutableRawPointer?, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<CChar>?
    ) -> Int32
    private typealias ReadRegisters = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt8>?, Int32) -> Int32
    private let library: DynamicLibrary
    private let api: RTLLibrary
    private let device: UnsafeMutableRawPointer
    private let serial: String
    private let usb: ReadUSB
    private let registers: ReadRegisters
    private typealias SetStages = @convention(c) (UnsafeMutableRawPointer?, Int32, Int32, Int32) -> Int32
    private let setStages: SetStages?
    private let setDithering: RTLLibrary.WriteDirect
    private typealias WriteRegister = @convention(c) (UnsafeMutableRawPointer?, UInt32, UInt32, UInt32) -> Int32
    private let writeRegister: WriteRegister?
    private typealias Repeater = @convention(c) (UnsafeMutableRawPointer?, Int32) -> Void
    private let repeater: Repeater?
    private let tunerRegisters: ReadRegisters?
    private var cached = [UInt8](repeating: 0, count: 32)
    package enum Reference: Sendable { case off, fixed, keyed }
    private let reference: Reference
    private typealias Bandwidth = @convention(c) (UnsafeMutableRawPointer?, UInt32) -> Int32
    private let bandwidth: Bandwidth?
    private var currentRate: UInt32?
    private var ready = false
    private var holding = false
    private(set) package var writeSeconds: Double = 0

    // Rounded-kHz divider selection and fractional-N word of the 28.8 MHz R820T/2.
    package static func stepHz(at targetHz: Double) throws -> Double {
        let kHz = (targetHz / 1000).rounded()
        guard UInt32(exactly: targetHz - 3_570_000) != nil, targetHz <= 1_760_000_000,
              let divider = [2.0, 4, 8, 16, 32, 64].first(where: { (1_770_000..<3_540_000).contains(kHz * $0) }) else {
            throw SDRError.invalidConfiguration("Enter whole Hz within the R820T fundamental PLL range.")
        }
        return 57_600_000 / (divider * 65_536)
    }

    // On the tested R820T/2 the in-band line moves by 4 Hz per sample/s.
    // Align it to each rounded PLL position, with the measured 55 Hz trim.
    package static func keyedRate(programmedHz: Double) throws -> UInt32 {
        guard abs(programmedHz - 325_000_000) <= 4_200 else {
            throw SDRError.invalidConfiguration("Keyed clock requires the 325 MHz tone grid.")
        }
        return UInt32(((programmedHz - 11 * referenceHz + 55) / 4).rounded())
    }

    package init(serial: String, fast: Bool, targetsHz: [Double], fundamental: Bool,
                 reference: Reference = .off) throws {
        self.reference = reference
        self.serial = serial
        library = try DynamicLibrary(paths: RTLSDR.libraryPaths, name: "librtlsdr")
        api = try RTLLibrary(library: library)
        // rtlsdr_get_version packs major << 16 | minor. This 0.9 ABI provides
        // the 32-byte register array with five live bytes and cached PLL words.
        let version = library.loadIfPresent("rtlsdr_get_version", as: RTLLibrary.ReadUInt32Version.self)
        guard version?() == 9, api.readClock != nil, api.pllStatus != nil, api.readTuner != nil,
              api.readDirect != nil, api.writeDirect != nil, api.readFrequency != nil else {
            throw SDRError.unsupported("The R820T experiment needs librtlsdr 0.9 with PLL, input and clock readback.")
        }
        usb = try library.load("rtlsdr_get_usb_strings", as: ReadUSB.self)
        registers = try library.load("rtlsdr_get_tuner_i2c_register", as: ReadRegisters.self)
        // These three direct calls belong to the same 0.9 driver. Retain
        // ordinary tuning when the ABI or the PLL layout does not match.
        let direct = fast && reference == .off && Self.sameMux(targetsHz)
        bandwidth = reference == .off ? nil : try library.load("rtlsdr_set_tuner_bandwidth", as: Bandwidth.self)
        guard reference == .off || (fundamental && api.readRate != nil) else {
            throw SDRError.unsupported("The in-band clock requires RTL sample rate readback.")
        }
        writeRegister = direct ? library.loadIfPresent("r820t_set_i2c_register", as: WriteRegister.self) : nil
        repeater = library.loadIfPresent("rtlsdr_set_i2c_repeater", as: Repeater.self)
        tunerRegisters = library.loadIfPresent("r820t_get_i2c_reg_array", as: ReadRegisters.self)
        setStages = fundamental ? try library.load("rtlsdr_set_tuner_gain_ext", as: SetStages.self) : nil
        setDithering = try library.load("rtlsdr_set_dithering", as: RTLLibrary.WriteDirect.self)
        let indices = api.descriptors().enumerated().filter { $0.element.serialNumber == serial }
        guard let match = indices.first else { throw SDRError.deviceNotFound }
        guard indices.count == 1 else { throw SDRError.io("Multiple RTL-SDR devices have serial \(serial).") }
        var opened: UnsafeMutableRawPointer?
        guard api.open(&opened, UInt32(match.offset)) == 0, let opened else {
            throw SDRError.io("Could not open the selected RTL-SDR. Stop reception on this device and try again.")
        }
        device = opened
    }

    package func prepare() throws {
        var buffer = [CChar](repeating: 0, count: 256)
        guard usb(device, nil, nil, &buffer) == 0,
              String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) == serial else {
            throw SDRError.io("The opened RTL-SDR serial does not match the selected device.")
        }
        var clock: UInt32 = 0
        guard api.readTuner?(device) == 5, api.readDirect?(device) == 0,
              api.readClock?(device, nil, &clock) == 0, Double(clock) == Self.referenceHz else {
            throw SDRError.unsupported("Use an R820T/2 tuner with a 28.8 MHz reference on its tuner input.")
        }
        ready = true
        if let setStages {
            guard api.setGainMode(device, 1) == 0, setStages(device, 15, 0, 0) == 0 else {
                throw SDRError.io("Could not apply the R820T/2 LNA profile for fundamental text.")
            }
        }
        guard setDithering(device, 0) == 0 else { throw SDRError.io("RTL PLL dither control failed.") }
    }

    // Match r82xx_set_pll's rounded-kHz selection and 16-bit fractional-N word.
    package static func predict(_ targetHz: Double) throws -> Double {
        let stepHz = try Self.stepHz(at: targetHz)
        return (targetHz / stepHz).rounded() * stepHz
    }

    package static func programmedFrequency(_ bytes: [UInt8]) throws -> Double {
        // Only status bytes 0...4 come from the tuner. Divider words are
        // cached writes. The receiver measures the actual emitted frequency.
        guard bytes.count == 32, bytes[2] & 0x40 != 0 else {
            throw SDRError.io("The RTL tuner lost PLL lock.")
        }
        guard bytes[7] & 0x80 == 0, bytes[0x10] & 0x10 == 0, bytes[0x12] & 0x10 != 0 else {
            throw SDRError.io("Unexpected RTL sideband, reference divider or dither setting.")
        }
        let divider = 2 << (bytes[0x10] >> 5)
        let n = 13 + 4 * Int(bytes[0x14] & 63) + Int(bytes[0x14] >> 6)
        let fraction = bytes[0x12] & 8 == 0 ? Int(bytes[0x16]) * 256 + Int(bytes[0x15]) : 0
        return 2 * referenceHz * Double(65_536 * n + fraction) / Double(65_536 * divider)
    }

    // r82xx_set_mux in librtlsdr 0.9 changes the RF input or tracking filter
    // at these LO boundaries. Crossing one requires the normal tuning path.
    package static func sameMux(_ targetsHz: [Double]) -> Bool {
        guard let low = targetsHz.min(), let high = targetsHz.max() else { return false }
        let boundariesMHz = [50, 55, 60, 65, 70, 75, 80, 90, 100, 110, 120, 140, 180, 220, 250, 280, 310, 450, 588, 650]
        return !boundariesMHz.contains { low < Double($0) * 1e6 && high >= Double($0) * 1e6 }
    }

    // The entire frequency change must fit R0x15 with fractional mode active.
    package static func fractionByte(_ bytes: [UInt8], targetHz: Double) -> UInt8? {
        guard let current = try? programmedFrequency(bytes), bytes[0x12] & 8 == 0,
              let stepHz = try? Self.stepHz(at: targetHz) else { return nil }
        let divider = 2 << (bytes[0x10] >> 5)
        let delta = (targetHz / stepHz).rounded() - current / stepHz
        guard stepHz == 2 * referenceHz / (65_536 * Double(divider)),
              let low = UInt8(exactly: Double(bytes[0x15]) + delta),
              low != 0 || bytes[0x16] != 0 else { return nil }
        return low
    }

    package func tune(targetHz: Double) throws -> Double {
        if ready, holding, let writeRegister, let tunerRegisters, let low = Self.fractionByte(cached, targetHz: targetHz) {
            let begin = DispatchTime.now()
            // Direct R820T ABI takes data before mask.
            guard writeRegister(device, 0x15, UInt32(low), 0xff) == 0 else {
                throw SDRError.io("The RTL tuner fraction write failed.")
            }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - begin.uptimeNanoseconds) / 1e9
            writeSeconds = writeSeconds * 0.75 + elapsed * 0.25
            return try lockedFrequency(tunerRegisters)
        }
        releaseRepeater()
        let started = DispatchTime.now()
        guard ready, let center = UInt32(exactly: targetHz - Self.ifHz),
              api.setCenterFrequency(device, center) == 0, api.readFrequency?(device) == center,
              api.pllStatus?(device) == 0 else { throw SDRError.io("RTL tuning or PLL lock check failed.") }
        if let bandwidth {
            let rate = reference == .keyed ? try Self.keyedRate(programmedHz: Self.predict(targetHz)) : 2_048_000
            // Pin the 3.57 MHz IF before setting the rate. Otherwise the
            // driver silently moves the LO when it adjusts the tuner filter.
            if currentRate == nil, bandwidth(device, 6_000_000) != 0 {
                throw SDRError.io("The RTL tuner could not hold the 3.57 MHz IF.")
            }
            if rate != currentRate {
                guard api.setSampleRate(device, rate) == 0, api.readRate?(device) == rate,
                      api.pllStatus?(device) == 0 else {
                    throw SDRError.io("The RTL clock rate or PLL lock check failed.")
                }
                if reference == .keyed {
                    writeSeconds = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
                }
                currentRate = rate
            }
        }
        if let repeater, writeRegister != nil, let tunerRegisters {
            // The repeater owns cs_mutex. Only call direct I²C functions on
            // this worker until release, including on failed reads and Stop.
            repeater(device, 1)
            holding = true
            let begin = DispatchTime.now()
            let result = try lockedFrequency(tunerRegisters)
            writeSeconds = Double(DispatchTime.now().uptimeNanoseconds - begin.uptimeNanoseconds) / 1e9
            return result
        }
        return try lockedFrequency(registers)
    }

    package func confirm(programmedHz: Double) throws {
        let read: ReadRegisters
        if holding, let tunerRegisters { read = tunerRegisters }
        else { read = registers }
        if let currentRate, api.readRate?(device) != currentRate {
            throw SDRError.io("The RTL clock rate changed during transmission.")
        }
        guard try lockedFrequency(read) == programmedHz else {
            throw SDRError.io("The final RTL frequency did not match.")
        }
    }

    private func releaseRepeater() {
        if holding {
            repeater?(device, 0)
            holding = false
            writeSeconds = 0
        }
    }

    private func lockedFrequency(_ registers: ReadRegisters) throws -> Double {
        guard registers(device, &cached, 32) == 0 else { throw SDRError.io("Could not read the RTL tuner status.") }
        return try Self.programmedFrequency(cached)
    }

    package func standby() -> Bool {
        releaseRepeater()
        guard ready else { return true } // Identity check failed before any tune.
        // Direct sampling invokes tuner standby. The previous center is then
        // applied only to the demodulator, avoiding a second RF location.
        return api.writeDirect?(device, 1) == 0 && api.readDirect?(device) == 1
    }

    package func close() -> Bool {
        releaseRepeater()
        return api.close(device) == 0
    }
}
