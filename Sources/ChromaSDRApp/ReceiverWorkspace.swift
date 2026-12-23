import ChromaSDRCore
import ChromaSDRFeatures
import ChromaSDRHardware
import Foundation
import SwiftUI

package enum WorkspaceLayout: String, CaseIterable, Identifiable {
    case single, columns, rows, grid
    package var id: String { rawValue }
    var title: String {
        switch self {
        case .single: "Single"
        case .columns: "Columns"
        case .rows: "Rows"
        case .grid: "Grid"
        }
    }
    var symbol: String {
        switch self {
        case .single: "rectangle"
        case .columns: "rectangle.split.2x1"
        case .rows: "rectangle.split.1x2"
        case .grid: "square.grid.2x2"
        }
    }
}

@MainActor
package enum ReceiverWorkspacePolicy {
    package static func overlaps(_ a: DeviceDescriptor, _ b: DeviceDescriptor) -> Bool {
        a.id == b.id || a.soapySource?.mayUse(b) == true || b.soapySource?.mayUse(a) == true
    }

    package static func oscillatorUses(_ radio: DeviceDescriptor, excluding sender: ReceiverSession? = nil) -> Bool {
        WorkspaceTerminationOwner.shared.workspaces.contains { window in
            window.sessions.contains { pane in
                if let rx = pane.oscillator?.listeningDevice, overlaps(rx, radio) { return true }
                guard pane !== sender, pane.oscillator?.isRunning == true, let tx = pane.selectedDevice else { return false }
                return overlaps(tx, radio)
            }
        }
    }

    static func mergedDeviceList(discovered: [DeviceDescriptor], preserved: [DeviceDescriptor]) -> [DeviceDescriptor] {
        discovered + preserved.filter { candidate in
            candidate.transport.manuallyAdded && !discovered.contains { $0.id == candidate.id }
        }
    }

    static func duplicateSessionID(selecting descriptor: DeviceDescriptor, in sessions: [ReceiverSession], excluding sessionID: UUID) -> UUID? {
        guard descriptor.transport != .simulator else { return nil }
        let source = descriptor.soapySource
        return sessions.first { pane in
            guard pane.id != sessionID else { return false }
            if let reserved = pane.oscillator?.listeningDevice, overlaps(reserved, descriptor) { return true }
            if pane.selectedDeviceID == descriptor.id { return true }
            guard pane.isActive || pane.isScanning || pane.isDuplexOpen || pane.isOpeningDuplex || pane.oscillator?.isRunning == true,
                  let current = pane.selectedDevice else { return false }
            return source?.mayUse(current) == true || current.soapySource?.mayUse(descriptor) == true
        }?.id
    }

    static func linkedFrequency(_ frequency: Double, for descriptor: DeviceDescriptor) -> Double? {
        descriptor.supportsReceive && descriptor.tuningLimitsHz.contains(frequency) ? frequency : nil
    }

    #if DEBUG
    static func verify() {
        let physical = DeviceDescriptor(id: "physical", name: "Physical", transport: .rtlSDR,
                                        frequencyRange: 1_000_000...100_000_000,
                                        sampleRates: [2_048_000])
        let first = ReceiverSession()
        let second = ReceiverSession()
        second.selectedDeviceID = physical.id
        precondition(duplicateSessionID(selecting: physical, in: [first, second], excluding: first.id) == second.id)
        precondition(linkedFrequency(50_000_000, for: physical) == 50_000_000)
        precondition(linkedFrequency(200_000_000, for: physical) == nil)
        let remote = DeviceDescriptor(id: "rtltcp://radio.local:1234", name: "Remote", transport: .remote,
                                       frequencyRange: 24_000_000...1_766_000_000, sampleRates: [2_048_000])
        precondition(mergedDeviceList(discovered: [physical], preserved: [remote]).contains { $0.id == remote.id })
        precondition(mergedDeviceList(discovered: [physical, remote], preserved: [remote]).count == 2)
    }
    #endif
}

@MainActor
package final class ReceiverWorkspace: ObservableObject {
    @Published package private(set) var sessions: [ReceiverSession]
    @Published package private(set) var devices: [DeviceDescriptor] = []
    @Published private(set) var discoveryIssues: [String] = []
    @Published private(set) var closingSessionIDs = Set<UUID>()
    @Published package private(set) var layout: WorkspaceLayout = .single
    private var preferredSplit: WorkspaceLayout = .columns
    @Published package var linkedTuning = false {
        didSet { if !linkedTuning { clearLinkedTuneWarning() } }
    }
    @Published var activeSessionID: UUID
    @Published private(set) var vfoGeneration = 0
    @Published package private(set) var controlAPIBoundPort: UInt16?
    @Published package private(set) var controlAPIToken: String?
    @Published package private(set) var controlAPIError: String?
    @Published package var controlAPIPortText = String(ControlAPIServer.defaultPort) {
        didSet { controlAPIError = nil }
    }
    @Published package private(set) var isStartingControlAPI = false

    package let hardware: any DeviceRepository
    private var refreshID = UUID()
    private let bookmarkStore: BookmarkStore
    private let atlas: ActivityAtlas
    private let captureDirectory: URL?
    private var closingDeviceIDs = Set<String>()
    private var isShuttingDown = false
    private var linkedTuneWarnings = [UUID: String]()
    private var audioGeneration = UUID()
    private var serialAudioTask: Task<Void, Never>?
    private lazy var controlAPIAdapter = ReceiverControlAPIAdapter(workspace: self)
    private var controlAPIServer: ControlAPIServer?

    package init(discoverDevices: Bool = true, storageDirectory: URL? = nil,
                 hardware: any DeviceRepository = HardwareManager()) {
        self.hardware = hardware
        #if DEBUG
        ReceiverWorkspacePolicy.verify()
        #endif
        bookmarkStore = BookmarkStore(directoryURL: storageDirectory)
        atlas = ActivityAtlas(directory: storageDirectory?.appending(path: "Activity"))
        captureDirectory = storageDirectory?.appending(path: "Recordings")
        let first = ReceiverSession(bookmarkStore: bookmarkStore, atlas: atlas, captureDirectoryURL: captureDirectory, hardware: hardware)
        sessions = [first]
        activeSessionID = first.id
        WorkspaceTerminationOwner.shared.register(self)
        shareBookmarks(from: first)
        if discoverDevices { Task { await refreshDevices() } }
    }

    package var activeSession: ReceiverSession? { sessions.first { $0.id == activeSessionID } }
    package var canAddPane: Bool { !isShuttingDown && closingSessionIDs.isEmpty }
    package var isControlAPIEnabled: Bool { isStartingControlAPI || controlAPIBoundPort != nil }

    package func session(for id: UUID) -> ReceiverSession? { sessions.first { $0.id == id } }

    package func setControlAPIEnabled(_ enabled: Bool) {
        guard enabled else {
            stopControlAPI()
            return
        }
        guard controlAPIServer == nil else { return }

        guard controlAPIPortText.utf8.allSatisfy({ (48...57).contains($0) }),
              let port = UInt16(controlAPIPortText) else {
            controlAPIError = "Enter a TCP port from 1 to 65535, or 0 to choose an available port."
            return
        }
        controlAPIPortText = String(port)
        do {
            let server = try ControlAPIServer(handler: controlAPIAdapter, port: port) { [weak self] server, error in
                await self?.controlAPIFailed(server, error: error)
            }
            controlAPIServer = server
            isStartingControlAPI = true
            Task { @MainActor [weak self] in
                guard self?.controlAPIServer === server else { return }
                do {
                    let boundPort = try await server.start()
                    guard let self, self.controlAPIServer === server else {
                        server.stop()
                        return
                    }
                    self.controlAPIAdapter.setAcceptsCommands(true)
                    self.controlAPIToken = server.bearerToken
                    self.controlAPIBoundPort = boundPort
                    self.isStartingControlAPI = false
                } catch {
                    self?.controlAPIFailed(server, error: error)
                }
            }
        } catch {
            controlAPIError = error.localizedDescription
        }
    }

    private func controlAPIFailed(_ server: ControlAPIServer, error: Error) {
        guard controlAPIServer === server else { return }
        stopControlAPI()
        controlAPIError = "Listener unavailable. \(error.localizedDescription) Try another port or enter 0."
    }

    private func stopControlAPI() {
        controlAPIAdapter.setAcceptsCommands(false)
        let server = controlAPIServer
        controlAPIServer = nil
        server?.stop()
        controlAPIBoundPort = nil
        controlAPIToken = nil
        controlAPIError = nil
        isStartingControlAPI = false
    }

    private func shareBookmarks(from session: ReceiverSession) {
        session.bookmarksChanged = { [weak self, id = session.id] bookmarks in
            guard let self else { return }
            for other in sessions where other.id != id { other.replaceBookmarks(bookmarks) }
        }
    }

    package func selectLayout(_ choice: WorkspaceLayout) {
        guard choice != layout, closingSessionIDs.isEmpty else { return }
        if choice != .single {
            preferredSplit = choice
            if sessions.count == 1 {
                addSession()
                return
            }
        }
        // Single focuses the selected pane. Only Close removes a session.
        layout = choice
    }

    package func addSession() {
        guard canAddPane else { return }
        let session = ReceiverSession(bookmarkStore: bookmarkStore, atlas: atlas, captureDirectoryURL: captureDirectory, hardware: hardware)
        session.updateAvailableDevices(devices, issues: discoveryIssues, reserved: reservedDeviceIDs(excluding: session))
        shareBookmarks(from: session)
        sessions.append(session)
        layout = preferredSplit
        activate(session)
        vfoGeneration &+= 1
    }

    package func removeSession(_ id: UUID) async {
        guard sessions.count - closingSessionIDs.count > 1, !closingSessionIDs.contains(id), let session = session(for: id) else { return }
        clearLinkedTuneWarning()
        closingSessionIDs.insert(id)
        defer { closingSessionIDs.remove(id) }
        let closingDeviceID = session.selectedDeviceID
        if let closingDeviceID, session.selectedDevice?.transport != .simulator { closingDeviceIDs.insert(closingDeviceID) }
        if activeSessionID == id, let replacement = sessions.first(where: { $0.id != id && !closingSessionIDs.contains($0.id) }) {
            activeSessionID = replacement.id
        }
        await session.shutdown()
        sessions.removeAll { $0.id == id }
        if sessions.count == 1 { layout = .single }
        vfoGeneration &+= 1
        if let closingDeviceID { closingDeviceIDs.remove(closingDeviceID) }
        if activeSessionID == id { activeSessionID = sessions[0].id }
    }

    package func refreshDevices() async {
        let id = UUID()
        refreshID = id
        do {
            let discovered = try await hardware.discover()
            let issues = await (hardware as? HardwareManager)?.discoveryIssues ?? []
            guard id == refreshID else { return }
            applyDeviceDiscovery(discovered, issues: issues)
        } catch {
            guard id == refreshID else { return }
            for session in sessions { session.errorMessage = error.localizedDescription }
        }
    }

    private func reservedDeviceIDs(excluding session: ReceiverSession) -> Set<String> {
        closingDeviceIDs.union(sessions.filter { $0 !== session }.compactMap(\.selectedDeviceID))
    }

    func checkAvailable(_ source: SoapySource) throws {
        for window in WorkspaceTerminationOwner.shared.workspaces {
            for pane in window.sessions {
                if let receiver = pane.oscillator?.listeningDevice, source.mayUse(receiver) {
                    throw SDRError.io("Stop the text listener before connecting to this receiver.")
                }
                if pane.isActive || pane.isScanning || pane.isDuplexOpen || pane.isOpeningDuplex || pane.oscillator?.isRunning == true,
                   let device = pane.selectedDevice, source.mayUse(device) {
                    throw SDRError.io("Stop \(device.name) before connecting, or specify another serial number.")
                }
            }
        }
    }

    package func applyDeviceDiscovery(_ discovered: [DeviceDescriptor], issues: [String] = []) {
        discoveryIssues = issues
        var available = ReceiverWorkspacePolicy.mergedDeviceList(discovered: discovered, preserved: devices)
        // USB discovery cannot claim a Pluto already leased by this pane. Its active stream owns disconnects.
        for session in sessions where session.isActive || session.isOpeningDuplex || session.isDuplexOpen || session.isScanning {
            guard let radio = session.selectedDevice, radio.transport == .pluto,
                  !available.contains(where: { $0.id == radio.id || (radio.serialNumber != nil &&
                      $0.transport == .pluto && $0.serialNumber == radio.serialNumber) }) else { continue }
            available.append(radio)
        }
        devices = available
        for session in sessions {
            let reserved = reservedDeviceIDs(excluding: session)
            session.reconcileDiscovery(available, issues: issues, reserved: reserved)
        }
        vfoGeneration &+= 1
    }

    func configureRemoteDevice(_ descriptor: DeviceDescriptor, for session: ReceiverSession, centerFrequencyHz: Double,
                               sampleRateHz: Double, gainDB: Double?) throws {
        guard descriptor.transport.manuallyAdded else { throw SDRError.deviceNotFound }
        guard centerFrequencyHz.isFinite, descriptor.tuningLimitsHz.contains(centerFrequencyHz) else {
            throw SDRError.invalidConfiguration("Enter a frequency the driver can represent.")
        }
        guard !descriptor.supportsReceive || (sampleRateHz.isFinite && descriptor.sampleRates.contains(sampleRateHz)) else {
            throw SDRError.invalidConfiguration("Choose a sample rate supported by the receiver.")
        }
        if let gainDB {
            guard gainDB.isFinite, let range = descriptor.gainRange, range.contains(gainDB) else {
                throw SDRError.invalidConfiguration("Gain must be within the receiver's supported range, or use AGC.")
            }
        }
        let previous = session.selectedDevice
        let added = !devices.contains(where: { $0.id == descriptor.id })
        if added || descriptor.transport == .soapy {
            if let index = devices.firstIndex(where: { $0.id == descriptor.id }) {
                devices[index] = descriptor
            } else {
                devices.append(descriptor)
            }
            for pane in sessions { pane.updateAvailableDevices(devices, issues: discoveryIssues, reserved: reservedDeviceIDs(excluding: pane)) }
        }
        guard selectDevice(descriptor.id, for: session) else {
            if added { removeUnusedRemote(descriptor.id) }
            throw SDRError.invalidConfiguration(session.errorMessage ?? "The receiver could not be selected.")
        }
        if let previous, previous.transport.manuallyAdded, previous.id != descriptor.id {
            removeUnusedRemote(previous.id)
        }
        session.configuration.centerFrequency = centerFrequencyHz
        guard descriptor.supportsReceive else { return }
        session.configuration.sampleRate = sampleRateHz
        session.configuration.gainDB = gainDB
        if !descriptor.receiveInputs.contains(where: { $0.id == session.configuration.rfInputID }) {
            session.configuration.rfInputID = nil
        }
        session.updateConfiguration()
    }

    private func removeUnusedRemote(_ id: String) {
        guard !sessions.contains(where: { $0.selectedDeviceID == id }) else { return }
        devices.removeAll { $0.id == id && $0.transport.manuallyAdded }
        for pane in sessions { pane.updateAvailableDevices(devices, issues: discoveryIssues, reserved: reservedDeviceIDs(excluding: pane)) }
    }

    func disconnectRemote(_ deviceID: String) async {
        guard devices.contains(where: { $0.id == deviceID && $0.transport.manuallyAdded }) else { return }
        closingDeviceIDs.insert(deviceID)
        defer { closingDeviceIDs.remove(deviceID) }
        for session in sessions where session.selectedDeviceID == deviceID {
            if session.isScanning { session.stopScan() }
            await session.shutdown()
            if session.selectedDeviceID == deviceID { session.selectDevice(nil) }
        }
        vfoGeneration &+= 1
        removeUnusedRemote(deviceID)
    }

    package func selectDevice(_ deviceID: String, for session: ReceiverSession, focus: Bool = true) -> Bool {
        guard !session.isPairedTransmitterPane else { return false }
        guard !closingSessionIDs.contains(session.id) else {
            session.errorMessage = "This pane is closing."
            return false
        }
        guard let descriptor = devices.first(where: { $0.id == deviceID }) else { return false }
        if closingDeviceIDs.contains(deviceID) {
            session.errorMessage = "That receiver is still shutting down. Try again shortly."
            return false
        }
        if let duplicateID = ReceiverWorkspacePolicy.duplicateSessionID(selecting: descriptor, in: sessions, excluding: session.id) {
            session.errorMessage = "\(descriptor.name) is already selected in pane \(paneNumber(for: duplicateID) ?? 1). Choose another receiver."
            return false
        }
        if session.selectedDeviceID != deviceID { clearLinkedTuneWarning() }
        session.selectDevice(deviceID)
        // Keyboard and accessibility menu selections bypass the pane's tap gesture.
        if focus { activate(session) }
        vfoGeneration &+= 1
        return true
    }

    package func addVFOSlice(to session: ReceiverSession) {
        session.addVFOSlice()
        vfoGeneration &+= 1
    }

    func removeVFOSlice(id: UUID, from session: ReceiverSession) {
        session.removeVFOSlice(id: id)
        vfoGeneration &+= 1
    }

    func selectVFOSlice(id: UUID, in session: ReceiverSession) {
        session.selectVFOSlice(id: id)
    }

    func setVFOMode(_ mode: DemodulationMode, in session: ReceiverSession) {
        session.setSelectedVFOMode(mode)
    }

    func setVFOSquelch(_ squelchDBFS: Double, in session: ReceiverSession) {
        session.setSelectedVFOSquelch(squelchDBFS)
    }

    func tuneVFO(_ session: ReceiverSession, to frequencyHz: Double) {
        session.tuneSelectedVFO(to: frequencyHz)
    }

    package func start(_ session: ReceiverSession) {
        guard !isShuttingDown, !closingSessionIDs.contains(session.id), self.session(for: session.id) === session else { return }
        if let descriptor = session.selectedDevice,
            ReceiverWorkspacePolicy.duplicateSessionID(selecting: descriptor, in: sessions, excluding: session.id) != nil {
            session.errorMessage = "\(descriptor.name) is already selected in another pane."
            return
        }
        session.start()
    }

    func openDuplex(for session: ReceiverSession, plan: DuplexLabPlan, monitor: DuplexToneMonitor?) async throws {
        guard !isShuttingDown, sessions.contains(where: { $0 === session }) else { throw CancellationError() }
        guard !closingSessionIDs.contains(session.id) else { throw SDRError.io("This pane is closing.") }
        guard let descriptor = session.selectedDevice, descriptor.supportsTransmit else {
            throw SDRError.unsupported("Select a radio with TX support.")
        }
        guard !ReceiverWorkspacePolicy.oscillatorUses(descriptor),
              ReceiverWorkspacePolicy.duplicateSessionID(selecting: descriptor, in: sessions, excluding: session.id) == nil else {
            throw SDRError.io("This radio is already selected in another pane.")
        }
        guard !session.isMultiSlice else { throw SDRError.invalidConfiguration("The transmitter requires a single VFO slice.") }
        try await session.openDuplex(plan: plan, monitor: monitor)
    }

    private func clearLinkedTuneWarning() {
        for (id, message) in linkedTuneWarnings {
            if let pane = session(for: id), pane.errorMessage == message { pane.errorMessage = nil }
        }
        linkedTuneWarnings.removeAll()
    }

    package func tune(_ session: ReceiverSession, to frequency: Double) {
        guard !closingSessionIDs.contains(session.id) else { return }
        if session.isScanning { session.stopScan() }
        guard let descriptor = session.selectedDevice, descriptor.tuningLimitsHz.contains(frequency) else {
            session.errorMessage = "Enter a frequency the receiver driver can represent."
            return
        }
        clearLinkedTuneWarning()
        session.tune(to: frequency)
        guard linkedTuning, !session.isDuplexOpen, !session.isOpeningDuplex else { return }
        for other in sessions where other.id != session.id && !other.isDuplexOpen && !other.isOpeningDuplex {
            guard let descriptor = other.selectedDevice, descriptor.supportsReceive else { continue }
            if let linked = ReceiverWorkspacePolicy.linkedFrequency(frequency, for: descriptor) {
                if other.isScanning { other.stopScan() }
                other.tune(to: linked)
            } else if other.errorMessage == nil {
                let message = "Linked tuning skipped: \(String(format: "%.6f", frequency / 1e6)) MHz cannot be represented by \(descriptor.name)."
                linkedTuneWarnings[other.id] = message
                other.errorMessage = message
            }
        }
    }

    package func activate(_ session: ReceiverSession) {
        guard activeSessionID != session.id, !closingSessionIDs.contains(session.id), sessions.contains(where: { $0.id == session.id }) else { return }
        activeSessionID = session.id
    }

    // Enqueue clicks in order. Focus changes must never cancel an explicit mute or transfer.
    @discardableResult
    package func setAudioEnabled(_ enabled: Bool, for session: ReceiverSession) -> Task<Void, Never> {
        let previous = serialAudioTask
        let generation = audioGeneration
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, self.audioGeneration == generation,
                  self.session(for: session.id) === session, !self.closingSessionIDs.contains(session.id) else { return }
            if enabled {
                for other in self.sessions where other !== session {
                    await other.setAudioEnabled(false)
                }
                guard self.audioGeneration == generation, self.session(for: session.id) === session,
                      !self.closingSessionIDs.contains(session.id) else { return }
            }
            await session.setAudioEnabled(enabled)
        }
        serialAudioTask = task
        return task
    }

    package func paneNumber(for id: UUID) -> Int? {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return nil }
        return index + 1
    }

    package func shutdownAll() async {
        synchronousTXOff()
        audioGeneration = UUID()
        stopControlAPI()
        await controlAPIAdapter.waitForPendingCommands()
        await serialAudioTask?.value
        await withTaskGroup(of: Void.self) { group in
            for session in sessions { group.addTask { await session.shutdown() } }
        }
    }

    package func synchronousTXOff() {
        // Block queued bursts before draining any pending control or audio work.
        isShuttingDown = true
        for session in sessions {
            session.oscillator?.stop()
            _ = session.synchronousDuplexTXOff()
        }
    }
}
