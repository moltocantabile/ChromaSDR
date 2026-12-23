import CoreAudio
import Foundation

public typealias AudioDeviceID = AudioObjectID

public struct AudioOutputDevice: Identifiable, Hashable, Sendable {
    public let id: AudioDeviceID
    public let uid: String
    public let name: String
    public let manufacturer: String
    public let sampleRateHz: Double
    public let channelCount: Int
    public let isDefault: Bool
    public let isAlive: Bool

    public init(
        id: AudioDeviceID,
        uid: String,
        name: String,
        manufacturer: String,
        sampleRateHz: Double,
        channelCount: Int,
        isDefault: Bool,
        isAlive: Bool
    ) {
        self.id = id
        self.uid = uid
        self.name = name
        self.manufacturer = manufacturer
        self.sampleRateHz = sampleRateHz
        self.channelCount = channelCount
        self.isDefault = isDefault
        self.isAlive = isAlive
    }
}

public struct AudioOutputDeviceResolution: Equatable, Sendable {
    public let requestedID: AudioDeviceID?
    public let device: AudioOutputDevice
    public let usedFallback: Bool
    public let notice: String?

    public var effectiveID: AudioDeviceID { device.id }
    public var selectedUID: String? {
        guard let requestedID, requestedID == device.id else { return nil }
        return device.uid
    }
}

public enum AudioDeviceCatalog {
    public static let outputDeviceIDKey = "audio.outputDeviceID"
    public static let outputDeviceUIDKey = "audio.outputDeviceUID"

    public static func outputDevices() throws -> [AudioOutputDevice] {
        let defaultID = try defaultOutputDeviceID()
        let ids = try outputDeviceIDs()
        var devices: [AudioOutputDevice] = []
        for id in ids {
            do {
                let channels = try outputChannelCount(for: id)
                guard channels > 0 else { continue }
                devices.append(AudioOutputDevice(
                    id: id,
                    uid: try stringProperty(kAudioDevicePropertyDeviceUID, for: id),
                    name: try stringProperty(kAudioObjectPropertyName, for: id),
                    manufacturer: try stringProperty(kAudioObjectPropertyManufacturer, for: id),
                    sampleRateHz: try nominalSampleRate(for: id),
                    channelCount: channels,
                    isDefault: id == defaultID,
                    isAlive: try isAlive(id)
                ))
            } catch AudioOutputError.coreAudio(let status)
                where status == kAudioHardwareBadPropertySizeError
                    || status == kAudioHardwareUnsupportedOperationError
                    || status == kAudioHardwareUnknownPropertyError
                    || status == kAudioHardwareBadObjectError {
                continue
            }
        }
        return devices
    }

    public static func defaultOutputDeviceID() throws -> AudioDeviceID? {
        var address = propertyAddress(kAudioHardwarePropertyDefaultOutputDevice, scope: kAudioObjectPropertyScopeGlobal)
        var value: AudioObjectID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &value
        )
        guard status == noErr else { throw AudioOutputError.coreAudio(status) }
        return value == kAudioObjectUnknown ? nil : value
    }

    public static func restoreOutputDeviceID(
        from devices: [AudioOutputDevice],
        defaults: UserDefaults = .standard
    ) -> AudioDeviceID? {
        if let uid = defaults.string(forKey: outputDeviceUIDKey) {
            return devices.first(where: { $0.uid == uid })?.id
        }
        guard let number = defaults.object(forKey: outputDeviceIDKey) as? NSNumber else { return nil }
        let id = number.uint32Value
        return id == kAudioObjectUnknown ? nil : id
    }

    public static func persistOutputDeviceID(
        _ deviceID: AudioDeviceID?,
        device: AudioOutputDevice? = nil,
        defaults: UserDefaults = .standard
    ) {
        guard let deviceID else {
            defaults.removeObject(forKey: outputDeviceIDKey)
            defaults.removeObject(forKey: outputDeviceUIDKey)
            return
        }
        defaults.set(NSNumber(value: deviceID), forKey: outputDeviceIDKey)
        if let device {
            defaults.set(device.uid, forKey: outputDeviceUIDKey)
        } else {
            defaults.removeObject(forKey: outputDeviceUIDKey)
        }
    }

    public static func resolve(
        requestedID: AudioDeviceID?,
        defaultDeviceID: AudioDeviceID?,
        devices: [AudioOutputDevice]
    ) throws -> AudioOutputDeviceResolution {
        let usable = devices.filter(\.isAlive)
        if let requestedID, let device = usable.first(where: { $0.id == requestedID }) {
            return AudioOutputDeviceResolution(requestedID: requestedID, device: device, usedFallback: false, notice: nil)
        }
        if let defaultDeviceID, let device = usable.first(where: { $0.id == defaultDeviceID }) {
            let notice = requestedID.map { "Output device #\($0) is unavailable; using \(device.name)." }
            return AudioOutputDeviceResolution(requestedID: requestedID, device: device, usedFallback: requestedID != nil, notice: notice)
        }
        if let device = usable.first {
            let reason = requestedID.map { "Output device #\($0) is unavailable" } ?? "The system default output is unavailable"
            return AudioOutputDeviceResolution(
                requestedID: requestedID,
                device: device,
                usedFallback: true,
                notice: "\(reason); using \(device.name)."
            )
        }
        throw AudioOutputError.noOutputDevices
    }

    private static func outputDeviceIDs() throws -> [AudioDeviceID] {
        var address = propertyAddress(kAudioHardwarePropertyDevices, scope: kAudioObjectPropertyScopeGlobal)
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size)
        guard status == noErr else { throw AudioOutputError.coreAudio(status) }
        guard size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.stride
        var ids = [AudioDeviceID](repeating: kAudioObjectUnknown, count: count)
        status = ids.withUnsafeMutableBytes { bytes in
            guard let baseAddress = bytes.baseAddress else { return kAudioHardwareUnspecifiedError }
            return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, baseAddress)
        }
        guard status == noErr else { throw AudioOutputError.coreAudio(status) }
        return ids.filter { $0 != kAudioObjectUnknown }
    }

    private static func outputChannelCount(for deviceID: AudioDeviceID) throws -> Int {
        var address = propertyAddress(kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeOutput)
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size)
        guard status == noErr else { throw AudioOutputError.coreAudio(status) }
        let byteCount = max(Int(size), MemoryLayout<AudioBufferList>.stride)
        let memory = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { memory.deallocate() }
        memory.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)
        status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, memory)
        guard status == noErr else { throw AudioOutputError.coreAudio(status) }

        let list = memory.bindMemory(to: AudioBufferList.self, capacity: 1)
        let buffersOffset = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers) ?? 0
        let maximumBuffers = max(0, (Int(size) - buffersOffset) / MemoryLayout<AudioBuffer>.stride)
        guard Int(list.pointee.mNumberBuffers) <= maximumBuffers else { return 0 }
        var channels = 0
        for index in 0..<Int(list.pointee.mNumberBuffers) {
            let buffer = memory.advanced(by: buffersOffset + index * MemoryLayout<AudioBuffer>.stride)
                .load(as: AudioBuffer.self)
            channels += Int(buffer.mNumberChannels)
        }
        return channels
    }

    private static func nominalSampleRate(for deviceID: AudioDeviceID) throws -> Double {
        var address = propertyAddress(kAudioDevicePropertyNominalSampleRate, scope: kAudioObjectPropertyScopeGlobal)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &size,
            &rate
        )
        guard status == noErr else { throw AudioOutputError.coreAudio(status) }
        return rate
    }

    private static func isAlive(_ deviceID: AudioDeviceID) throws -> Bool {
        var address = propertyAddress(kAudioDevicePropertyDeviceIsAlive, scope: kAudioObjectPropertyScopeGlobal)
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &size,
            &alive
        )
        guard status == noErr else { throw AudioOutputError.coreAudio(status) }
        return alive != 0
    }

    private static func stringProperty(_ selector: AudioObjectPropertySelector, for deviceID: AudioDeviceID) throws -> String {
        var address = propertyAddress(selector, scope: kAudioObjectPropertyScopeGlobal)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              size == UInt32(MemoryLayout<CFString>.size) else {
            throw AudioOutputError.coreAudio(kAudioHardwareBadPropertySizeError)
        }
        var value: CFString = "" as CFString
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(
                deviceID,
                &address,
                0,
                nil,
                &size,
                UnsafeMutableRawPointer(pointer)
            )
        }
        guard status == noErr else { throw AudioOutputError.coreAudio(status) }
        return value as String
    }

    private static func propertyAddress(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
    }
}
