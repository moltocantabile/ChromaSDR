import ChromaSDRCore
import CryptoKit
import Darwin
import Security
import SwiftUI

/// Metadata is inspected without loading code. Only the user-approved copy
/// can be opened, and only after an explicit choice in the Plugins menu.
package struct ToolInfo: Codable, Equatable {
    let id: String
    let name: String
    let version: String
    let digest: Data

    package static func inspect(_ file: URL) throws -> Self {
        let attrs = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard file.pathExtension == "bundle", attrs.isRegularFile == true, attrs.isSymbolicLink != true,
              let size = attrs.fileSize, (1...64*1024*1024).contains(size) else {
            throw ToolError("Choose a single ChromaSDR tool bundle up to 64 MB.")
        }
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        guard let info = CFBundleCopyInfoDictionaryForURL(file as CFURL) as? [String: Any],
              info["ChromaSDRToolAPI"] as? Int == 1,
              let id = info["CFBundleIdentifier"] as? String, !id.isEmpty, id.utf8.count <= 160,
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46 }),
              let name = info["CFBundleName"] as? String, (1...60).contains(name.count),
              let version = info["CFBundleShortVersionString"] as? String, (1...24).contains(version.count),
              (name + version).rangeOfCharacter(from: .controlCharacters) == nil else {
            throw ToolError("Expected a ChromaSDR API 1 tool with an identifier, name and version.")
        }
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: 0)
        guard SecStaticCodeCreateWithPath(file as CFURL, flags, &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess else {
            throw ToolError("The plugin signature is missing or invalid.")
        }
        return Self(id: id, name: name, version: version, digest: Data(SHA256.hash(data: data)))
    }
}

struct ToolError: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

package struct InstalledTool: Codable, Identifiable, Equatable {
    package let id: UUID
    let info: ToolInfo
    package var enabled = true
}

@MainActor
package final class ToolStore: ObservableObject {
    static let shared = ToolStore()
    private let directory: URL
    private let defaults: UserDefaults
    private static let key = "installedNativeTools"
    @Published package private(set) var tools: [InstalledTool]
    private var loaded: [UUID: ToolModule] = [:]

    package init(directory: URL = URL.applicationSupportDirectory.appending(path: "ChromaSDR/PlugIns"), defaults: UserDefaults = .standard) {
        self.directory = directory
        self.defaults = defaults
        tools = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([InstalledTool].self, from: $0) } ?? []
    }

    private func url(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".bundle") }

    package func install(_ source: URL, approved: ToolInfo) throws {
        guard !tools.contains(where: { $0.info.id == approved.id }) else {
            throw ToolError("This plugin is already installed. Remove it before installing a replacement.")
        }
        let record = InstalledTool(id: UUID(), info: approved)
        let target = url(record.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: target)
        do {
            guard try ToolInfo.inspect(target) == approved else { throw ToolError("The plugin changed during installation.") }
            try save(tools + [record])
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw error
        }
    }

    package func remove(_ id: UUID) throws {
        guard tools.contains(where: { $0.id == id }) else { return }
        do { try FileManager.default.removeItem(at: url(id)) }
        catch CocoaError.fileNoSuchFile { }
        loaded[id] = nil
        try save(tools.filter { $0.id != id })
    }

    package func enable(_ id: UUID, _ enabled: Bool) throws {
        var updated = tools
        guard let i = updated.firstIndex(where: { $0.id == id }) else { return }
        updated[i].enabled = enabled
        try save(updated)
    }

    private func save(_ updated: [InstalledTool]) throws {
        defaults.set(try JSONEncoder().encode(updated), forKey: Self.key)
        tools = updated
    }

    package func open(_ id: UUID) throws -> OpenTool {
        guard let record = tools.first(where: { $0.id == id && $0.enabled }) else { throw ToolError("Plugin unavailable.") }
        let path = url(id)
        guard try ToolInfo.inspect(path) == record.info else { throw ToolError("Plugin changed. Remove it and install a trusted copy.") }
        let module = try loaded[id] ?? ToolModule(path)
        loaded[id] = module
        return OpenTool(name: record.info.name, module: module)
    }
}

@MainActor
final class ToolModule {
    typealias Create = @convention(c) () -> UnsafeMutableRawPointer?
    typealias Update = @convention(c) (UnsafeMutableRawPointer, Double, Double, UnsafePointer<Float>?, Int32) -> Void
    let create: Create
    let update: Update

    init(_ path: URL) throws {
        // A Swift class may remain referenced after the window closes. Retain
        // the image until process exit even when its managed file is removed.
        guard let handle = dlopen(path.path, RTLD_NOW | RTLD_LOCAL | RTLD_FIRST) else {
            throw ToolError(dlerror().map { String(cString: $0) } ?? "Cannot load this plugin.")
        }
        guard let create = dlsym(handle, "ChromaSDR_CreateTool_v1"),
              let update = dlsym(handle, "ChromaSDR_UpdateTool_v1") else {
            throw ToolError("Missing required ChromaSDR API 1 functions.")
        }
        self.create = unsafeBitCast(create, to: Create.self)
        self.update = unsafeBitCast(update, to: Update.self)
    }
}

@MainActor
package struct OpenTool: Identifiable {
    package let id = UUID()
    let name: String
    let module: ToolModule
}

struct ToolView: NSViewControllerRepresentable {
    let tool: OpenTool
    @ObservedObject var display: SpectrumDisplay
    @ObservedObject var session: ReceiverSession

    func makeNSViewController(context: Context) -> NSViewController {
        guard let pointer = tool.module.create() else {
            let error = NSViewController()
            error.view = NSTextField(labelWithString: "The plugin could not create a view.")
            return error
        }
        context.coordinator.pointer = pointer
        return Unmanaged<NSViewController>.fromOpaque(pointer).takeRetainedValue()
    }

    final class Coordinator { var pointer: UnsafeMutableRawPointer? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func updateNSViewController(_ controller: NSViewController, context: Context) {
        guard let pointer = context.coordinator.pointer else { return }
        guard session.phase == .receiving, let slice = display.slice else {
            tool.module.update(pointer, 0, 0, nil, 0)
            return
        }
        slice.binsDBFS.withUnsafeBufferPointer {
            tool.module.update(pointer, slice.centerFrequency, slice.sampleRate, $0.baseAddress, Int32($0.count))
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsViewController: NSViewController, context: Context) -> CGSize? {
        let size = nsViewController.preferredContentSize
        return CGSize(width: min(900, max(320, size.width)), height: min(600, max(80, size.height)))
    }
}
