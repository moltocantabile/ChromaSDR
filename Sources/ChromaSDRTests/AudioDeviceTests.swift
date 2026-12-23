import ChromaSDRApp
import ChromaSDRCore
import ChromaSDRFeatures
import Foundation

private func audioDevice(
    _ deviceID: AudioDeviceID,
    uid: String? = nil,
    name: String? = nil,
    isDefault: Bool = false,
    isAlive: Bool = true
) -> AudioOutputDevice {
    AudioOutputDevice(
        id: deviceID,
        uid: uid ?? "device-\(deviceID)",
        name: name ?? "Output \(deviceID)",
        manufacturer: "Test Manufacturer",
        sampleRateHz: 48_000,
        channelCount: 2,
        isDefault: isDefault,
        isAlive: isAlive
    )
}

private final class FakeRoutingRenderer: AudioOutputDeviceRouting, @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var startCount = 0
    private var volume: Float = 0
    private var requested: AudioDeviceID?
    private var effective: AudioOutputDevice?
    private var notice: String?
    private var pendingFallback: AudioOutputDevice?

    init(requested: AudioDeviceID?, effective: AudioOutputDevice?, notice: String? = nil) {
        self.requested = requested
        self.effective = effective
        self.notice = notice
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    var requestedOutputDeviceID: AudioDeviceID? {
        lock.lock()
        defer { lock.unlock() }
        return requested
    }

    var effectiveOutputDeviceID: AudioDeviceID? { effective?.id }
    var outputDeviceName: String? { effective?.name }
    var outputDeviceNotice: String? { notice }

    var starts: Int {
        lock.lock()
        defer { lock.unlock() }
        return startCount
    }

    func setVolume(_ volume: Float) {
        lock.lock()
        defer { lock.unlock() }
        self.volume = volume
    }

    func start() throws {
        lock.lock()
        defer { lock.unlock() }
        running = true
        startCount += 1
    }

    func schedule(_ buffer: ChromaSDRCore.AudioBuffer, completion: @escaping @Sendable () -> Void) throws {
        completion()
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        running = false
    }

    func setOutputDevice(_ deviceID: AudioDeviceID?) throws {
        lock.lock()
        defer { lock.unlock() }
        requested = deviceID
        if effective?.id != deviceID {
            effective = deviceID.map { audioDevice($0) }
            running = false
        }
        notice = nil
    }

    func refreshOutputDevice() throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let fallback = pendingFallback else { return false }
        pendingFallback = nil
        effective = fallback
        notice = "Selected output disappeared; using \(fallback.name)."
        running = false
        return true
    }

    func simulateFallback(to device: AudioOutputDevice) {
        lock.lock()
        defer { lock.unlock() }
        pendingFallback = device
    }
}

public func audioDeviceTests() -> [TestCase] {
    [
        TestCase(name: "audio device resolution follows the system default without a preference") {
            let builtIn = audioDevice(1, name: "Built-in")
            let speakers = audioDevice(2, name: "Speakers", isDefault: true)
            let resolution = try AudioDeviceCatalog.resolve(
                requestedID: nil,
                defaultDeviceID: 2,
                devices: [builtIn, speakers]
            )
            try expectEqual(resolution.device, speakers)
            try expectEqual(resolution.requestedID, nil)
            try expect(!resolution.usedFallback)
            try expect(resolution.notice == nil)
            try expect(resolution.selectedUID == nil)
        },
        TestCase(name: "audio device resolution keeps a live explicit selection") {
            let builtIn = audioDevice(1, name: "Built-in", isDefault: true)
            let headphones = audioDevice(2, name: "Headphones")
            let resolution = try AudioDeviceCatalog.resolve(
                requestedID: 2,
                defaultDeviceID: 1,
                devices: [builtIn, headphones]
            )
            try expectEqual(resolution.device, headphones)
            try expect(!resolution.usedFallback)
            try expect(resolution.notice == nil)
            try expectEqual(resolution.selectedUID, "device-2")
        },
        TestCase(name: "audio device resolution falls back from an unplugged selection") {
            let builtIn = audioDevice(1, name: "Built-in", isDefault: true)
            let headphones = audioDevice(2, name: "Headphones", isAlive: false)
            let resolution = try AudioDeviceCatalog.resolve(
                requestedID: 2,
                defaultDeviceID: 1,
                devices: [builtIn, headphones]
            )
            try expectEqual(resolution.device, builtIn)
            try expectEqual(resolution.requestedID, 2)
            try expect(resolution.usedFallback)
            try expect(resolution.notice?.contains("unavailable") == true)
            try expect(resolution.notice?.contains("Built-in") == true)
            try expect(resolution.selectedUID == nil)
        },
        TestCase(name: "audio device resolution uses the first live output when the default is gone") {
            let headphones = audioDevice(7, name: "Headphones")
            let interface = audioDevice(9, name: "Interface")
            let resolution = try AudioDeviceCatalog.resolve(
                requestedID: 99,
                defaultDeviceID: 99,
                devices: [headphones, interface]
            )
            try expectEqual(resolution.device, headphones)
            try expect(resolution.usedFallback)
            try expect(resolution.notice?.contains("Headphones") == true)
        },
        TestCase(name: "audio device resolution reports an explicit no-device failure") {
            do {
                _ = try AudioDeviceCatalog.resolve(requestedID: 1, defaultDeviceID: nil, devices: [])
                throw TestFailure("Expected no output devices to fail")
            } catch AudioOutputError.noOutputDevices {
                // Expected deterministic empty-hardware state.
            }
        },
        TestCase(name: "audio device persistence restores stable UIDs across ID changes") {
            let suiteName = "ChromaSDR.AudioDeviceTests.\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suiteName) else {
                throw TestFailure("Cannot create isolated UserDefaults suite")
            }
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let original = audioDevice(11, uid: "stable-headphones", name: "Headphones")
            AudioDeviceCatalog.persistOutputDeviceID(original.id, device: original, defaults: defaults)
            let reconnected = audioDevice(42, uid: "stable-headphones", name: "Headphones")
            try expectEqual(
                AudioDeviceCatalog.restoreOutputDeviceID(from: [reconnected], defaults: defaults),
                reconnected.id
            )
            AudioDeviceCatalog.persistOutputDeviceID(nil, defaults: defaults)
            try expect(AudioDeviceCatalog.restoreOutputDeviceID(from: [reconnected], defaults: defaults) == nil)
            try expect(defaults.object(forKey: AudioDeviceCatalog.outputDeviceIDKey) == nil)
            try expect(defaults.object(forKey: AudioDeviceCatalog.outputDeviceUIDKey) == nil)
        },
        TestCase(name: "audio device persistence ignores a recycled ID when the saved UID is missing") {
            let suiteName = "ChromaSDR.AudioDeviceTests.\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suiteName) else {
                throw TestFailure("Cannot create isolated UserDefaults suite")
            }
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(NSNumber(value: 11), forKey: AudioDeviceCatalog.outputDeviceIDKey)
            defaults.set("missing-headphones", forKey: AudioDeviceCatalog.outputDeviceUIDKey)
            let recycled = audioDevice(42, uid: "different-device", name: "Recycled output")
            try expect(AudioDeviceCatalog.restoreOutputDeviceID(from: [recycled], defaults: defaults) == nil)
        },
        TestCase(name: "audio device persistence restores legacy numeric preferences without a UID") {
            let suiteName = "ChromaSDR.AudioDeviceTests.\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suiteName) else {
                throw TestFailure("Cannot create isolated UserDefaults suite")
            }
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(NSNumber(value: 11), forKey: AudioDeviceCatalog.outputDeviceIDKey)
            let legacy = audioDevice(11, name: "Legacy output")
            try expectEqual(
                AudioDeviceCatalog.restoreOutputDeviceID(from: [legacy], defaults: defaults),
                legacy.id
            )
        },
        TestCase(name: "audio output pane startup uses the pane's route even after another pane saves a device") {
            let suiteName = "ChromaSDR.AudioDeviceTests.\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suiteName) else {
                throw TestFailure("Cannot create isolated UserDefaults suite")
            }
            defer { defaults.removePersistentDomain(forName: suiteName) }
            AudioDeviceCatalog.persistOutputDeviceID(42, defaults: defaults)
            let system = ReceiverSession.makeAudioRenderer(outputDeviceID: nil, defaults: defaults)
            let selected = ReceiverSession.makeAudioRenderer(outputDeviceID: 11, defaults: defaults)
            try expect(system.requestedOutputDeviceID == nil)
            try expectEqual(selected.requestedOutputDeviceID, 11)
        },
        TestCase(name: "audio output pane focus and starting a second simulator preserve the speaker selection") {
            try await withControlWorkspace { workspace, first in
                await workspace.setAudioEnabled(true, for: first).value
                workspace.addSession()
                guard let second = workspace.activeSession, second !== first else { throw TestFailure("Missing pane") }
                second.tune(to: 103_500_000)
                workspace.start(second)
                try await waitForWorkspace("Silent simulator did not start") { second.spectrum != nil }
                try expect(first.audioEnabled && !second.audioEnabled)
                try expect(!first.isMonitoringAudio && !second.isMonitoringAudio)
                workspace.activate(first)
                workspace.activate(second)
                await workspace.removeSession(second.id)
                try expect(first.audioEnabled && !second.audioEnabled)
                first.stop()
                try expect(first.audioEnabled && !first.isMonitoringAudio)
                try expectEqual(first.audioStatus, "Audio starts with receiver")
                await workspace.setAudioEnabled(false, for: first).value
                try expectEqual(first.audioStatus, "Audio off")
            }
        },
        TestCase(name: "audio output pane transfer and mute follow click order regardless of focus and removal") {
            try await withControlWorkspace { workspace, first in
                workspace.addSession()
                guard let second = workspace.activeSession, second !== first else { throw TestFailure("Missing pane") }
                workspace.setAudioEnabled(true, for: first)
                let transfer = workspace.setAudioEnabled(true, for: second)
                workspace.activate(first)
                await transfer.value
                try expect(!first.audioEnabled && second.audioEnabled)
                workspace.setAudioEnabled(true, for: first)
                let mute = workspace.setAudioEnabled(false, for: first)
                workspace.activate(second)
                await mute.value
                try expect(!first.audioEnabled && !second.audioEnabled)
                await workspace.setAudioEnabled(true, for: second).value
                await workspace.removeSession(second.id)
                await workspace.setAudioEnabled(true, for: second).value
                try expect(!first.audioEnabled && !second.audioEnabled)
                workspace.setAudioEnabled(true, for: first)
                await workspace.shutdownAll()
                try expect(!first.audioEnabled)
            }
        },
        TestCase(name: "audio output system default ignores another pane's later persisted device") {
            let suiteName = "ChromaSDR.AudioDeviceTests.\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suiteName) else {
                throw TestFailure("Cannot create isolated UserDefaults suite")
            }
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let renderer = AVAudioEngineRenderer(restorePersistedDevice: false, defaults: defaults)
            let builtIn = audioDevice(1, name: "Built-in", isDefault: true)
            let headphones = audioDevice(2, uid: "other-pane-headphones", name: "Headphones")
            AudioDeviceCatalog.persistOutputDeviceID(headphones.id, device: headphones, defaults: defaults)
            renderer.restorePersistedDeviceIfNeeded(from: [builtIn, headphones], defaults: defaults)
            try expect(renderer.requestedOutputDeviceID == nil)
        },
        TestCase(name: "audio output exposes selected route metadata and restarts cleanly") {
            let renderer = FakeRoutingRenderer(requested: nil, effective: audioDevice(1, name: "Built-in"))
            let output = AudioOutput(renderer: renderer)
            await output.start()
            await output.selectOutputDevice(2)
            let snapshot = await output.snapshot()
            try expectEqual(snapshot.requestedOutputDeviceID, 2)
            try expectEqual(snapshot.effectiveOutputDeviceID, 2)
            try expectEqual(snapshot.outputDeviceName, "Output 2")
            try expectEqual(snapshot.state, .on)
            try expectEqual(renderer.starts, 2)
        },
        TestCase(name: "audio output reconciles an unplugged route to its fallback") {
            let fallback = audioDevice(1, name: "Built-in")
            let renderer = FakeRoutingRenderer(requested: 2, effective: audioDevice(2, name: "Headphones"))
            let output = AudioOutput(renderer: renderer)
            await output.start()
            renderer.simulateFallback(to: fallback)
            await output.reconcileOutputDevice()
            let snapshot = await output.snapshot()
            try expectEqual(snapshot.requestedOutputDeviceID, 2)
            try expectEqual(snapshot.effectiveOutputDeviceID, 1)
            try expectEqual(snapshot.outputDeviceName, "Built-in")
            try expect(snapshot.outputDeviceNotice?.contains("Built-in") == true)
            try expectEqual(snapshot.state, .on)
            try expectEqual(renderer.starts, 2)
        },
    ]
}
