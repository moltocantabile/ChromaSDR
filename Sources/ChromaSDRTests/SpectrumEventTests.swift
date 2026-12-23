import AppKit
import ChromaSDRApp
import ChromaSDRCore
import SwiftUI

func waterfallTests() -> [TestCase] {
    [
        TestCase(name: "waterfall keeps the newest 512 full precision rows through wrap and clears a changed FFT width") {
            var rows = WaterfallRows()
            for i in 0...520 { rows.append([Float(i), -78.125]) }
            try expectEqual(rows.count, 512)
            try expectEqual(rows[0], [520, -78.125])
            try expectEqual(rows[511], [9, -78.125])
            rows.append([-105])
            try expectEqual(rows.count, 1)
            try expectEqual(rows[0], [-105])
        },
        TestCase(name: "waterfall maps every FFT bin at full span and preserves single-bin peaks at high zoom") {
            let full = SpectrumViewport(centerFrequencyHz: 100e6, sampleRateHz: 2_048_000)
            for width in [1, 911, 2047, 2048] {
                let ranges = WaterfallRows.ranges(width: width, bins: 2048, viewport: full)
                try expectEqual(ranges.flatMap(Array.init), Array(0..<2048))
            }
            let zoom = SpectrumViewport(centerFrequencyHz: 100e6, sampleRateHz: 2_048_000, zoom: 4)
            let ranges = WaterfallRows.ranges(width: 2048, bins: 2048, viewport: zoom)
            try expect(ranges.allSatisfy { $0.count == 1 })
            try expectEqual(ranges[1024], 1024..<1025)
        }
    ]
}

func spectrumEventTests() -> [TestCase] {
    guard ProcessInfo.processInfo.environment["CHROMASDR_UI_SMOKE"] == "1" else { return [] }
    return [
        TestCase(name: "spectrum UI handles click modifiers, drags, hover and tuning menu in the receiver pane") {
            try await withControlWorkspace { workspace, session in
                try await exercisePlot(workspace, session: session)
            }
        }
    ]
}

@MainActor
private func exercisePlot(_ workspace: ReceiverWorkspace, session: ReceiverSession) async throws {
    _ = NSApplication.shared
    session.configuration.sampleRate = 240_000
    workspace.start(session)
    try await waitForWorkspace("Simulator never produced a spectrum") { session.spectrum != nil }
    let center = session.configuration.centerFrequency
    let initial = SpectrumViewport(centerFrequencyHz: center, sampleRateHz: session.configuration.sampleRate, zoom: 2.72)
    session.spectrumViewport = initial

    let pane = ReceiverPane(session: session, workspace: workspace) { _ in }
    let host = NSHostingView(rootView: pane)
    host.sizingOptions = []
    let bounds = NSRect(x: -10_000, y: -10_000, width: 1_024, height: 740)
    let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    window.contentView = host
    window.orderBack(nil)
    defer {
        window.orderOut(nil)
        window.contentView = nil
        window.close()
    }

    func findPlot(_ view: NSView) -> SpectrumMTKView? {
        if let plot = view as? SpectrumMTKView { return plot }
        for child in view.subviews {
            if let plot = findPlot(child) { return plot }
        }
        return nil
    }

    try await waitForWorkspace("Missing Metal plot") {
        host.layoutSubtreeIfNeeded()
        return (findPlot(host)?.bounds.width ?? 0) > 500
    }
    guard let plot = findPlot(host) else { throw TestFailure("Missing Metal view") }

    func event(_ type: NSEvent.EventType, x: Double, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        let point = NSPoint(x: x * plot.bounds.width, y: plot.bounds.midY)
        guard let event = NSEvent.mouseEvent(
            with: type, location: plot.convert(point, to: nil), modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
        ) else { throw TestFailure("Could not create \(type) event") }
        return event
    }

    // The invisible window cannot become key and request tracking areas from the event loop.
    plot.updateTrackingAreas()
    try expect(plot.trackingAreas.contains { $0.options.contains([.mouseMoved, .mouseEnteredAndExited]) },
               "Missing hover tracking area")
    plot.mouseMoved(with: try event(.mouseMoved, x: 0.33))
    guard let cursor = plot.cursorLocation else { throw TestFailure("Hover did not show a cursor") }
    try expectNear(cursor.x, 0.33 * plot.bounds.width, tolerance: 0.01)
    try expectNear(cursor.y, plot.bounds.midY, tolerance: 0.01)
    guard let exit = NSEvent.enterExitEvent(
        with: .mouseExited, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, eventNumber: 1, trackingNumber: 0, userData: nil
    ) else { throw TestFailure("Missing hover exit event") }
    plot.mouseExited(with: exit)
    try expect(plot.cursorLocation == nil)

    // A single drag update plus a different release point must count the entire movement.
    window.sendEvent(try event(.leftMouseDown, x: 0.75))
    window.sendEvent(try event(.leftMouseDragged, x: 0.55))
    window.sendEvent(try event(.leftMouseUp, x: 0.5))
    let panned = try initial.panned(by: 0.25)
    try expectNear(session.spectrumViewport?.centerOffset ?? -1, panned.centerOffset, tolerance: 0.000001)
    try expectEqual(session.configuration.centerFrequency, center)
    try expectEqual(session.vfoSet?.selectedSlice?.centerFrequencyHz, center)

    for release in [NSEvent.ModifierFlags.option, []] {
        let x = release.isEmpty ? 0.41 : 0.63
        window.sendEvent(try event(.leftMouseDown, x: x, flags: .option))
        window.sendEvent(try event(.leftMouseUp, x: x, flags: release))
        try expectEqual(session.configuration.centerFrequency, center, "Option-click must leave the receiver alone")
        try expectNear(session.vfoSet?.selectedSlice?.centerFrequencyHz ?? 0, panned.frequency(atNormalizedX: x), tolerance: 1)
        try await waitForWorkspace("VFO still tuning") { !session.isApplyingConfiguration }
    }

    let right = try event(.rightMouseDown, x: 0.29)
    guard let menu = plot.menu(for: right), let index = menu.items.firstIndex(where: { $0.title.contains("Selected VFO") }) else {
        throw TestFailure("Missing selected VFO action")
    }
    let vfo = session.vfoSet?.selectedSlice?.centerFrequencyHz
    for (id, x) in [(SpectrumMarkerID.a, 0.29), (.b, 0.72)] {
        guard let actions = plot.menu(for: try event(.rightMouseDown, x: x)),
              let setMarker = actions.items.firstIndex(where: { $0.title.contains("Set Marker \(id.rawValue)") }) else {
            throw TestFailure("Missing marker placement action")
        }
        actions.performActionForItem(at: setMarker)
        try expectNear(session.display.markers[id]?.frequencyHz ?? 0, panned.frequency(atNormalizedX: x), tolerance: 1)
        try expect(session.display.markers[id]?.maximum != nil)
        try expectEqual(session.configuration.centerFrequency, center)
        try expectEqual(session.vfoSet?.selectedSlice?.centerFrequencyHz, vfo)
    }
    menu.performActionForItem(at: index)
    try expectNear(session.vfoSet?.selectedSlice?.centerFrequencyHz ?? 0, panned.frequency(atNormalizedX: 0.29), tolerance: 1)
    try expectEqual(session.configuration.centerFrequency, center)
    try await waitForWorkspace("Menu still tuning") { !session.isApplyingConfiguration }

    window.sendEvent(try event(.leftMouseDown, x: 0.33))
    window.sendEvent(try event(.leftMouseUp, x: 0.33))
    try expectNear(session.configuration.centerFrequency, panned.frequency(atNormalizedX: 0.33), tolerance: 1)
}
