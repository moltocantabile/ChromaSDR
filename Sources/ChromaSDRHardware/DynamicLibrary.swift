import Darwin
import Foundation
import ChromaSDRCore

package final class DynamicLibrary: @unchecked Sendable {
    let handle: UnsafeMutableRawPointer

    static func installed(_ names: [String], environment: [String: String]) -> [String] {
        var prefixes = ["/opt/homebrew", "/usr/local"]
        if let prefix = environment["HOMEBREW_PREFIX"], prefix.hasPrefix("/") {
            prefixes.removeAll { $0 == prefix }
            prefixes.insert(prefix, at: 0)
        }
        return names.flatMap { name in
            prefixes.map { "\($0)/lib/\(name)" }
        }
    }

    package init(paths: [String], name: String, exportSymbols: Bool = false) throws {
        var loaded: UnsafeMutableRawPointer?
        for path in paths {
            if let handle = dlopen(path, RTLD_NOW | (exportSymbols ? RTLD_GLOBAL : RTLD_LOCAL)) {
                loaded = handle
                break
            }
        }
        guard let loaded else {
            throw SDRError.libraryMissing("\(name) (searched: \(paths.joined(separator: ", ")))")
        }
        handle = loaded
    }

    func load<T>(_ name: String, as type: T.Type) throws -> T {
        guard let symbol = dlsym(handle, name) else {
            throw SDRError.libraryMissing("\(name) symbol in the installed SDR library")
        }
        return unsafeBitCast(symbol, to: type)
    }

    func loadIfPresent<T>(_ name: String, as type: T.Type) -> T? {
        guard let symbol = dlsym(handle, name) else { return nil }
        return unsafeBitCast(symbol, to: type)
    }

    deinit {
        dlclose(handle)
    }
}
