import AppKit

/// A standalone native plugin. It needs only the system frameworks.
@MainActor
private final class PeakMeter: NSViewController {
    let label = NSTextField(labelWithString: "Start a receiver to measure peak power.")

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 424, height: 108))
        label.font = .monospacedDigitSystemFont(ofSize: 16, weight: .medium)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])
        preferredContentSize = container.frame.size
        view = container
    }
}

@MainActor @_cdecl("ChromaSDR_CreateTool_v1")
public func createTool() -> UnsafeMutableRawPointer {
    Unmanaged.passRetained(PeakMeter()).toOpaque()
}

@MainActor @_cdecl("ChromaSDR_UpdateTool_v1")
public func updateTool(_ context: UnsafeMutableRawPointer, _ centerHz: Double, _ sampleRateHz: Double,
                       _ bins: UnsafePointer<Float>?, _ count: Int32) {
    let meter = Unmanaged<PeakMeter>.fromOpaque(context).takeUnretainedValue()
    guard let bins, count > 0 else {
        meter.label.stringValue = "Start a receiver to measure peak power."
        return
    }
    let values = UnsafeBufferPointer(start: bins, count: Int(count))
    guard let peak = values.indices.max(by: { values[$0] < values[$1] }) else { return }
    let hz = centerHz + Double(peak - values.count / 2) * sampleRateHz / Double(count)
    meter.label.stringValue = String(format: "Peak %.1f dBFS at %.6f MHz", values[peak], hz / 1e6)
}
