import ControlPack
import AppKit
import ChromaSDRApp
import SwiftUI

public func controlUISmokeTests() -> [TestCase] {
    guard ProcessInfo.processInfo.environment["CHROMASDR_UI_SMOKE"] == "1" else { return [] }
    return [
        TestCase(name: "workspace UI uses one full-height divider across toolbar and panes after resize and sidebar toggles") {
            try await withControlWorkspace { workspace, _ in
                try await exerciseWorkspaceDivider(workspace)
            }
        },
        TestCase(name: "control API UI validates the port and toggles the listener offscreen") {
            try await withControlWorkspace { workspace, _ in
                try await exerciseControlSheet(workspace)
            }
        }
    ]
}

@MainActor
private func exerciseWorkspaceDivider(_ workspace: ReceiverWorkspace) async throws {
    _ = NSApplication.shared
    let state = ConsoleViewState()
    let host = NSHostingController(rootView: ContentView(workspace: workspace, viewState: state))
    let bounds = NSRect(x: -10_000, y: -10_000, width: 1_280, height: 820)
    let window = NSWindow(contentRect: bounds, styleMask: [.titled, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.alphaValue = 0
    window.contentViewController = host
    window.setFrame(bounds, display: true)
    window.orderFront(nil)

    func splitView(in view: NSView) -> NSSplitView? {
        if let split = view as? NSSplitView { return split }
        for child in view.subviews {
            if let split = splitView(in: child) { return split }
        }
        return nil
    }
    func verifySplit(at width: CGFloat) throws {
        host.view.layoutSubtreeIfNeeded()
        guard let split = splitView(in: host.view), split.arrangedSubviews.count == 2,
              let toolbar = window.toolbar else { throw TestFailure("Missing workspace split or toolbar") }
        try expect(toolbar.items.allSatisfy { !($0 is NSTrackingSeparatorToolbarItem) },
                   "A separate toolbar separator could drift from the panel divider")
        split.setPosition(width, ofDividerAt: 0)
        host.view.layoutSubtreeIfNeeded()
        let left = split.arrangedSubviews[0], right = split.arrangedSubviews[1]
        let sidebar = left.convert(left.bounds, to: nil)
        let detail = right.convert(right.bounds, to: nil)
        try expectEqual(sidebar.maxX, width)
        try expectEqual(detail.minX, sidebar.maxX + split.dividerThickness)
        try expectEqual(sidebar.origin, .zero)
        try expectEqual(detail.minY, 0)
        try expectEqual(sidebar.maxY, window.frame.height)
        try expectEqual(detail.maxY, window.frame.height)
        try expect(left.safeAreaInsets.top > 0, "Toolbar has no reserved space")
        try expectEqual(left.safeAreaInsets.top, right.safeAreaInsets.top)
        try expectEqual(sidebar.maxY - left.safeAreaInsets.top, window.contentLayoutRect.maxY)
    }
    try await waitForWorkspace("Workspace toolbar did not appear") { window.toolbar != nil }
    try verifySplit(at: 248)
    try verifySplit(at: 264)
    state.showsSidebar = false
    try await waitForWorkspace("Sidebar did not collapse") {
        splitView(in: host.view)?.arrangedSubviews.count == 1
    }
    window.setContentSize(NSSize(width: 960, height: 640))
    window.appearance = NSAppearance(named: .darkAqua)
    workspace.selectLayout(.columns)
    try expectEqual(workspace.layout, .columns)
    state.showsSidebar = true
    try await waitForWorkspace("Sidebar did not reopen") {
        splitView(in: host.view)?.arrangedSubviews.count == 2
    }
    try verifySplit(at: 248)
    workspace.selectLayout(.rows)
    try verifySplit(at: 264)
}

@MainActor
private func exerciseControlSheet(_ workspace: ReceiverWorkspace) async throws {
    _ = NSApplication.shared
    let host = NSHostingView(rootView: ControlAPISheet(workspace: workspace) {})
    let bounds = NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: host.fittingSize)
    let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.alphaValue = 0
    window.contentView = host
    window.orderFront(nil)
    host.layoutSubtreeIfNeeded()

    func find<T: NSControl>(_ type: T.Type, in view: NSView) -> T? {
        if let control = view as? T { return control }
        for child in view.subviews {
            if let control = find(type, in: child) { return control }
        }
        return nil
    }
    guard let field = find(NSTextField.self, in: host), let toggle = find(NSSwitch.self, in: host) else {
        throw TestFailure("Missing Control API port field or switch")
    }
    func enterPort(_ text: String) async throws {
        guard field.isEnabled, window.makeFirstResponder(field), let editor = field.currentEditor() as? NSTextView else {
            throw TestFailure("Cannot edit the Control API port")
        }
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        window.makeFirstResponder(nil)
        try await waitForWorkspace("Port binding did not update") { workspace.controlAPIPortText == text }
    }

    try expectEqual(field.stringValue, "8765")
    try expect(toggle.state == .off)
    try await enterPort("65536")
    toggle.performClick(nil)
    try await waitForWorkspace("Invalid port was not rejected") {
        workspace.controlAPIError != nil && toggle.state == .off && field.isEnabled
    }
    try expect(!workspace.isControlAPIEnabled && workspace.controlAPIToken == nil)

    try await enterPort("0")
    toggle.performClick(nil)
    try await waitForWorkspace("Listener did not start on an automatic port") {
        (workspace.controlAPIBoundPort ?? 0) > 0 && toggle.state == .on && !field.isEnabled
    }
    try expect(workspace.controlAPIToken != nil && workspace.controlAPIError == nil)
    toggle.performClick(nil)
    try await waitForWorkspace("Disabling the listener did not reset the controls") {
        !workspace.isControlAPIEnabled && toggle.state == .off && field.isEnabled
    }
    try expect(workspace.controlAPIToken == nil)
}
