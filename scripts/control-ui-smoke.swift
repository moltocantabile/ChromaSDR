import AppKit
import ApplicationServices

struct Failure: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

func wait<T>(_ message: String, for condition: () -> T?) throws -> T {
    let deadline = ContinuousClock.now + .seconds(5)
    repeat {
        if let result = condition() { return result }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.075))
    } while ContinuousClock.now < deadline
    throw Failure(message)
}

extension AXUIElement {
    func attribute(_ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, name as CFString, &value) == .success else { return nil }
        return value
    }

    func text(_ name: String) -> String { attribute(name) as? String ?? "" }
    func flag(_ name: String) -> Bool? { (attribute(name) as? NSNumber)?.boolValue }
    func labeled(_ name: String) -> Bool {
        ["AXDescription", "AXTitle"].contains { text($0).caseInsensitiveCompare(name) == .orderedSame }
    }

    func find(_ matches: (AXUIElement) -> Bool) -> AXUIElement? {
        var queue = [self]
        var index = 0
        while index < queue.count && index < 600 {
            let element = queue[index]
            if matches(element) { return element }
            queue += element.attribute("AXChildren") as? [AXUIElement] ?? []
            index += 1
        }
        return nil
    }

    func press() throws {
        let result = AXUIElementPerformAction(self, "AXPress" as CFString)
        guard result == .success else { throw Failure("AXPress failed with code \(result.rawValue).") }
    }

    func enterPort(_ port: String) throws {
        guard AXUIElementSetAttributeValue(self, "AXValue" as CFString, port as CFString) == .success,
              text("AXValue") == port else { throw Failure("Could not edit the TCP port.") }
    }
}

func checkStatus(port: Int, listening: Bool) throws {
    let curl = Process()
    curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    curl.environment = [:]
    curl.arguments = ["--disable", "--noproxy", "*", "--max-time", "3", "--silent", "--output", "/dev/null",
                      "--write-out", "%{http_code}", "http://127.0.0.1:\(port)/v1/status"]
    let answer = Pipe()
    curl.standardOutput = answer
    try curl.run()
    curl.waitUntilExit()
    let status = String(decoding: answer.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    if !listening {
        guard curl.terminationStatus == 7 else { throw Failure("Expected connection refusal after disabling the listener.") }
    } else if curl.terminationStatus != 0 || status != "401" {
        throw Failure("Expected HTTP 401 from the unauthenticated status request.")
    }
}

func run() throws {
    guard AXIsProcessTrusted() else { throw Failure("This check requires existing macOS Accessibility access.") }
    let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "dist/ChromaSDR.app/Contents/MacOS/ChromaSDR")
    guard FileManager.default.isExecutableFile(atPath: binary.path) else { throw Failure("Run scripts/build-app.sh first.") }
    let previous = NSWorkspace.shared.frontmostApplication
    let process = Process()
    process.executableURL = binary
    process.standardError = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    let pid = process.processIdentifier
    defer {
        if process.isRunning, let app = NSRunningApplication(processIdentifier: pid) {
            if app.isActive { previous?.activate(options: []) }
            _ = app.terminate()
            _ = try? wait("Waiting for application shutdown") { process.isRunning ? nil : true }
        }
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
    }

    let root = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(root, 1)
    let window = try wait("No application window.") { (root.attribute("AXWindows") as? [AXUIElement])?.first }
    let configure = try wait("Missing Control API button.") { window.find { $0.labeled("Configure local Control API") } }
    try configure.press()
    let sheet = try wait("No Control API sheet.") { window.find { $0.text("AXRole") == "AXSheet" } }
    let toggle = try wait("Missing switch.") { sheet.find { $0.labeled("Enable local Control API") } }
    let field = try wait("Missing port field.") { sheet.find { $0.labeled("Control API TCP port") } }
    guard toggle.flag("AXValue") == false, field.flag("AXEnabled") == true, field.text("AXValue") == "8765" else {
        throw Failure("Expected an initially disabled listener and editable default port 8765.")
    }
    defer { if toggle.flag("AXValue") == true { try? toggle.press() } }
    try field.enterPort("65536")
    try toggle.press()
    _ = try wait("Missing invalid-port error.") {
        sheet.find { $0.text("AXValue").hasPrefix("Enter a TCP port") || $0.text("AXDescription").hasPrefix("Enter a TCP port") }
    }
    guard toggle.flag("AXValue") == false, field.flag("AXEnabled") == true else {
        throw Failure("Invalid port 65536 enabled the listener or locked the field.")
    }
    try field.enterPort("0")
    try toggle.press()
    let address = try wait("No loopback URL.") { sheet.find { $0.text("AXValue").hasPrefix("http://127.0.0.1:") } }
    guard let url = URL(string: address.text("AXValue")), url.path == "/v1/status", let port = url.port, port > 0,
          toggle.flag("AXValue") == true, field.flag("AXEnabled") == false,
          sheet.find({ $0.text("AXValue") == "Bearer token hidden" }) != nil else {
        throw Failure("Expected a bound loopback port, disabled port field and hidden bearer token.")
    }
    try checkStatus(port: port, listening: true)
    try toggle.press()
    _ = try wait("Switch did not stop the listener and unlock the port.") {
        toggle.flag("AXValue") == false && field.flag("AXEnabled") == true ? true : nil
    }
    try checkStatus(port: port, listening: false)
    if let done = sheet.find({ $0.labeled("Done") }) { try done.press() }
}

guard CommandLine.arguments.dropFirst() == ["--run"] else {
    print("Run swift scripts/control-ui-smoke.swift --run to open and check a fresh packaged app instance.")
    exit(2)
}
do {
    try run()
    print("PASS packaged Control API sheet, port validation, masked token, HTTP 401 and listener shutdown")
} catch {
    print("FAIL", (error as? Failure)?.message ?? error.localizedDescription)
    exit(1)
}
