import ChromaSDRCore
import ChromaSDRFeatures
import SwiftUI

package enum SpectrumMarkerID: String, CaseIterable, Sendable {
    case a = "A", b = "B"

    var color: Color { self == .a ? .cyan : .pink }
}

package struct SpectrumMarker {
    package let frequencyHz: Double
    package internal(set) var maximum: (powerDBFS: Float, observedAt: Date)?

    mutating func observe(_ slice: SpectrumSlice, at date: Date) {
        guard let db = SpectrumReadout.power(at: frequencyHz, in: slice),
              db > (maximum?.powerDBFS ?? -.infinity) else { return }
        maximum = (db, date)
    }

    package func changeDB(in slice: SpectrumSlice, from reference: SpectrumSlice) -> Double? {
        guard slice.centerFrequency == reference.centerFrequency, slice.sampleRate == reference.sampleRate,
              slice.resolutionBandwidthHz == reference.resolutionBandwidthHz,
              slice.binsDBFS.count == reference.binsDBFS.count,
              let current = SpectrumReadout.power(at: frequencyHz, in: slice),
              let previous = SpectrumReadout.power(at: frequencyHz, in: reference) else { return nil }
        return Double(current) - Double(previous)
    }

    package func difference(from other: Self, in slice: SpectrumSlice?) -> (frequencyHz: Double, powerDB: Double?) {
        let hz = frequencyHz - other.frequencyHz
        guard let slice, let current = SpectrumReadout.power(at: frequencyHz, in: slice),
              let previous = SpectrumReadout.power(at: other.frequencyHz, in: slice) else { return (hz, nil) }
        return (hz, Double(current) - Double(previous))
    }
}

/// Geometry in Hz and dBFS. The tick lattice stays on absolute frequencies while the user pans.
package enum SpectrumReadout {
    package static func ticks(lower: Double, upper: Double, divisions: Int) -> [Double] {
        guard divisions > 0, lower.isFinite, upper.isFinite, upper > lower else { return [] }
        let ideal = (upper - lower) / Double(min(divisions, 100))
        let decade = pow(10, floor(log10(ideal)))
        guard let step = [1.0, 2, 5, 10].map({ $0 * decade }).first(where: { $0 >= ideal }),
              step.isFinite, step > 0 else { return [] }
        let first = ceil(lower / step) * step
        return (0...min(divisions, 100)).map { first + step * Double($0) }.filter { $0 <= upper }
    }

    package static func viewport(centerHz: Double, rateHz: Double, saved: SpectrumViewport?) -> SpectrumViewport {
        if let saved, saved.centerFrequencyHz == centerHz, saved.sampleRateHz == rateHz { return saved }
        return SpectrumViewport(centerFrequencyHz: centerHz, sampleRateHz: rateHz, zoom: saved?.zoom ?? 1)
    }

    package static func power(at frequencyHz: Double, in slice: SpectrumSlice) -> Float? {
        guard let index = slice.nearestBin(to: frequencyHz) else { return nil }
        let value = slice.binsDBFS[index]
        return value.isFinite ? value : nil
    }

    /// Match the bin centers drawn in the viewport. A clipped neighbor can be stronger.
    private static func visibleBins(count: Int, viewport: SpectrumViewport) -> Range<Int> {
        let center = Double(count / 2) + viewport.centerOffset * Double(count)
        let radius = Double(count) / (2 * viewport.zoom)
        let low = max(0, Int(ceil(center - radius)))
        let high = min(count, Int(floor(center + radius)) + 1)
        return low..<high
    }

    package static func peak(in slice: SpectrumSlice, viewport: SpectrumViewport) -> (frequencyHz: Double, powerDBFS: Float)? {
        guard slice.centerFrequency == viewport.centerFrequencyHz, slice.sampleRate == viewport.sampleRateHz else { return nil }
        let bins = slice.binsDBFS
        let visible = visibleBins(count: bins.count, viewport: viewport)
        var peak: Float = -.infinity
        var index = visible.lowerBound
        for i in visible where bins[i].isFinite && bins[i] > peak {
            peak = bins[i]
            index = i
        }
        guard peak.isFinite else { return nil }
        return (slice.frequency(atBin: index), peak)
    }

    /// Fit once on demand, leaving the manual scale stable as the signal changes.
    package static func fittedScale(for slice: SpectrumSlice, in viewport: SpectrumViewport) -> SpectrumScale? {
        let bins = slice.binsDBFS
        let visible = visibleBins(count: bins.count, viewport: viewport)
        let values = bins[visible].filter(\.isFinite).sorted()
        guard let peak = values.last else { return nil }
        let floor = max(SpectrumScale.floorRange.lowerBound,
                        min(SpectrumScale.floorRange.upperBound, (values[values.count / 10] / 5).rounded(.down) * 5 - 5))
        let ceiling = max(SpectrumScale.ceilingRange.lowerBound, floor + 20,
                          min(SpectrumScale.ceilingRange.upperBound, (peak / 5).rounded(.up) * 5 + 5))
        return try? SpectrumScale(floorDB: floor, ceilingDB: ceiling)
    }
}

struct ReceiverSpectrum: View {
    @ObservedObject private var session: ReceiverSession
    @ObservedObject private var display: SpectrumDisplay
    private let workspace: ReceiverWorkspace
    @StateObject private var ui = ChartState()

    private final class ChartState: ObservableObject {
        @Published var rendererError: String?
        @Published var showsRange = false
        @Published var showsMarkers = false
        @Published var entry = ReceiverFrequencyEntry(0)
        @Published var cursor: CGPoint?
    }

    init(session: ReceiverSession, workspace: ReceiverWorkspace) {
        self.session = session
        self.display = session.display
        self.workspace = workspace
    }

    // A stopped session retains its last spectrum for diagnostics. It is no longer a live tuning grid.
    private var slice: SpectrumSlice? {
        guard session.phase == .receiving, !session.isScanning,
              let slice = display.slice, !slice.binsDBFS.isEmpty,
              slice.centerFrequency == session.configuration.centerFrequency else { return nil }
        return slice
    }

    private var viewport: SpectrumViewport {
        SpectrumReadout.viewport(centerHz: slice?.centerFrequency ?? session.configuration.centerFrequency,
                                 rateHz: slice?.sampleRate ?? session.configuration.sampleRate,
                                 saved: session.spectrumViewport)
    }

    private var waterfall: Bool { session.showsWaterfall && ui.rendererError == nil }
    private var canTune: Bool { !session.isScanning && !session.isApplyingConfiguration && session.phase != .connecting }

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                controls(width: geometry.size.width)
                    .background(Color(nsColor: .underPageBackgroundColor))
                plot
                FrequencyAxis(visible: viewport).equatable()
                if geometry.size.width > 550, geometry.size.height > 225 {
                    inlineRange
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary, lineWidth: 0.5) }
    }

    private var inlineRange: some View {
        VStack(spacing: 4) {
            HStack {
                Text(waterfall ? "SPECTRUM + WATERFALL · NEWEST AT TOP" : "SPECTRUM")
                Spacer()
                Text("Click to tune · drag to pan · scroll to zoom")
            }
            .font(.system(size: 9, weight: .medium))
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(format: "FLOOR %.0f dBFS", session.spectrumScale.floorDB))
                    Slider(value: Binding(get: { session.spectrumScale.floorDB }, set: { session.setSpectrumFloor($0) }),
                           in: SpectrumScale.floorRange, step: 1).accessibilityLabel("Spectrum floor in dBFS")
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(format: "CEILING %.0f dBFS", session.spectrumScale.ceilingDB))
                    Slider(value: Binding(get: { session.spectrumScale.ceilingDB }, set: { session.setSpectrumCeiling($0) }),
                           in: SpectrumScale.ceilingRange, step: 1).accessibilityLabel("Spectrum ceiling in dBFS")
                }
            }
            .font(.caption2.monospacedDigit())
        }
        .controlSize(.small)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    private func controls(width: CGFloat) -> some View {
        let visible = viewport
        let peak = width >= 760 || ui.showsMarkers ? slice.flatMap { SpectrumReadout.peak(in: $0, viewport: visible) } : nil
        return HStack(spacing: width >= 400 ? 8 : 4) {
            Button { session.resetSpectrumViewport() } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                .help("Reset spectrum viewport").accessibilityLabel("Reset spectrum viewport")
                .disabled(visible.zoom <= 1)
            Button { session.spectrumViewport = try? visible.zoomed(by: 0.5, around: 0.5) } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .disabled(visible.zoom <= 1).help("Zoom out").accessibilityLabel("Zoom out spectrum")
            Text(String(format: "%.2f×", visible.zoom)).monospacedDigit()
                .frame(minWidth: 32)
                .accessibilityLabel("Spectrum zoom \(String(format: "%.2f", visible.zoom)) times")
            Button { session.spectrumViewport = try? visible.zoomed(by: 2, around: 0.5) } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .disabled(visible.zoom >= SpectrumViewport.maximumZoom)
            .help("Zoom in").accessibilityLabel("Zoom in spectrum")
            Button { session.spectrumViewport = try? visible.panned(by: -0.25) } label: { Image(systemName: "chevron.left") }
                .disabled(visible.centerOffset <= -(1 - 1 / visible.zoom) / 2)
                .help("Pan left").accessibilityLabel("Pan spectrum left")
            Button { session.spectrumViewport = try? visible.panned(by: 0.25) } label: { Image(systemName: "chevron.right") }
                .disabled(visible.centerOffset >= (1 - 1 / visible.zoom) / 2)
                .help("Pan right").accessibilityLabel("Pan spectrum right")

            Spacer(minLength: 0)
            if width >= 600 {
                Text(String(format: "Span %.3f kHz", visible.visibleSpanHz / 1_000))
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            if width >= 760, let peak {
                Text(String(format: "Peak %.1f dBFS", peak.powerDBFS))
                    .monospacedDigit().foregroundStyle(.secondary)
                    .help(String(format: "Strongest visible bin at %.6f MHz", peak.frequencyHz / 1e6))
            }
            Spacer(minLength: 0)
            Button {
                workspace.activate(session)
                ui.entry = ReceiverFrequencyEntry(session.selectedVFOSlice?.centerFrequencyHz ?? visible.centerFrequencyHz)
                ui.showsMarkers.toggle()
            } label: {
                if width >= 480 {
                    Label("Markers", systemImage: "scope")
                } else {
                    Image(systemName: "scope")
                }
            }
            .accessibilityLabel("Spectrum markers")
            .recordingControl("spectrumMarkers")
            .help("Measure two frequencies and hold their maximum levels")
            .popover(isPresented: $ui.showsMarkers) { markerControls(peakHz: peak?.frequencyHz) }
            if ui.rendererError == nil {
                Toggle("Waterfall", isOn: $session.showsWaterfall)
                    .toggleStyle(.checkbox).accessibilityLabel("Show waterfall")
                Button { session.clearWaterfallHistory() } label: { Image(systemName: "trash") }
                    .disabled(!waterfall).help("Clear waterfall history").accessibilityLabel("Clear waterfall history")
            } else {
                Text("Canvas").help(ui.rendererError ?? "")
            }
            Button { ui.showsRange.toggle() } label: {
                if width >= 430 {
                    Label("Range", systemImage: "slider.horizontal.3")
                } else {
                    Image(systemName: "slider.horizontal.3")
                }
            }
            .accessibilityLabel("Spectrum range")
            .recordingControl("spectrumRange")
            .help("Adjust the dBFS range or fit it to the visible spectrum")
            .popover(isPresented: $ui.showsRange) { rangeControls }
        }
        .controlSize(.small).buttonStyle(.borderless)
        .font(.caption).lineLimit(1)
        .padding(.horizontal, 12).frame(height: 32)
    }

    private func placeMarker(_ id: SpectrumMarkerID, at hz: Double) {
        guard canTune else { return }
        workspace.activate(session)
        display.setMarker(id, at: hz, in: viewport, live: slice != nil)
    }

    private func markerControls(peakHz: Double?) -> some View {
        let visible = viewport
        let sampled = (visible.centerFrequencyHz - visible.sampleRateHz / 2)...(visible.centerFrequencyHz + visible.sampleRateHz / 2)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Spectrum markers").font(.headline)
                Spacer()
                Button("Reset Max") { display.resetMaxima() }
                    .disabled(display.markers.isEmpty)
                    .help("Start both maxima again with the next display frame")
            }
            HStack(spacing: 8) {
                TextField("Marker frequency", text: $ui.entry.text)
                    .accessibilityLabel("Marker frequency in MHz")
                Text("MHz")
                ForEach(SpectrumMarkerID.allCases, id: \.self) { id in
                    Button("Set \(id.rawValue)") {
                        if let hz = ui.entry.submit(rangeHz: sampled) { placeMarker(id, at: hz) }
                    }
                    .disabled(!canTune)
                }
            }
            if let issue = ui.entry.issue {
                Text(issue).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(SpectrumMarkerID.allCases, id: \.self) { id in
                Divider()
                markerRow(id, peakHz: peakHz)
            }
            Divider()
            if let a = display.markers[.a], let b = display.markers[.b] {
                let delta = b.difference(from: a, in: slice)
                HStack {
                    Text("B − A").bold()
                    Spacer()
                    Text(String(format: "%+.0f Hz", delta.frequencyHz))
                    Text(delta.powerDB.map { String(format: "%+.1f dB", $0) } ?? "— dB")
                }
            } else {
                Text("Right-click the plot to place a marker.").foregroundStyle(.secondary)
            }
            Text("Max uses displayed FFT frames and their local display time.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .monospacedDigit().controlSize(.small).buttonStyle(.bordered).lineLimit(nil)
        .frame(width: 336).padding(16)
    }

    private func markerRow(_ id: SpectrumMarkerID, peakHz: Double?) -> some View {
        let marker = display.markers[id]
        let vfo = session.selectedVFOSlice?.centerFrequencyHz
        let value = marker.flatMap { mark in slice.flatMap { SpectrumReadout.power(at: mark.frequencyHz, in: $0) } }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(id.rawValue).bold().foregroundStyle(id.color).accessibilityLabel("Marker \(id.rawValue)")
                if let marker {
                    Text(String(format: "%.6f MHz", marker.frequencyHz / 1e6))
                    Spacer()
                    if let value {
                        Text(String(format: "%.1f dBFS", value))
                    } else if let slice, marker.frequencyHz < slice.startFrequency || marker.frequencyHz > slice.endFrequency {
                        Text("Outside band").foregroundStyle(.secondary)
                    } else {
                        Text("No live data").foregroundStyle(.secondary)
                    }
                } else {
                    Text("Unset").foregroundStyle(.secondary)
                }
            }
            if let marker {
                HStack {
                    if let maximum = marker.maximum {
                        Text(String(format: "Max %.1f dBFS", maximum.powerDBFS))
                        Spacer()
                        Text(maximum.observedAt, format: .dateTime.hour().minute().second().secondFraction(.fractional(3)))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Max —").foregroundStyle(.secondary)
                    }
                }
                if let reference = session.referenceTrace, let slice, value != nil {
                    if let db = marker.changeDB(in: slice, from: reference) {
                        Text(String(format: "%+.1f dB vs reference", db)).foregroundStyle(.orange)
                    } else {
                        Text("Reference grid unavailable").foregroundStyle(.secondary)
                    }
                }
            }
            HStack(spacing: 8) {
                Button("At VFO") { if let vfo { placeMarker(id, at: vfo) } }
                    .disabled(!canTune || vfo == nil)
                    .accessibilityLabel("Set marker \(id.rawValue) at selected VFO")
                Button("At Peak") { if let peakHz { placeMarker(id, at: peakHz) } }
                    .disabled(!canTune || peakHz == nil)
                    .help("Place marker \(id.rawValue) at the strongest visible FFT bin")
                    .accessibilityLabel("Set marker \(id.rawValue) at visible peak")
                Spacer()
                Button("Tune VFO") { if let marker { workspace.tuneVFO(session, to: marker.frequencyHz) } }
                    .disabled(!canTune || vfo == nil || value == nil)
                    .accessibilityLabel("Tune selected VFO to marker \(id.rawValue)")
                Button("Clear") { display.clearMarker(id) }
                    .disabled(marker == nil)
                    .accessibilityLabel("Clear marker \(id.rawValue)")
            }
        }
    }

    private var rangeControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Spectrum range").font(.headline)
            Text(String(format: "Ceiling  %.0f dBFS", session.spectrumScale.ceilingDB))
            Slider(value: Binding(get: { session.spectrumScale.ceilingDB }, set: { session.setSpectrumCeiling($0) }),
                   in: SpectrumScale.ceilingRange, step: 1)
                .accessibilityLabel("Spectrum ceiling in dBFS")
            Text(String(format: "Floor  %.0f dBFS", session.spectrumScale.floorDB))
            Slider(value: Binding(get: { session.spectrumScale.floorDB }, set: { session.setSpectrumFloor($0) }),
                   in: SpectrumScale.floorRange, step: 1)
                .accessibilityLabel("Spectrum floor in dBFS")
            HStack {
                Button("Reset") { session.spectrumScale = .standard }
                Spacer()
                Button("Fit Signal") {
                    if let slice, let scale = SpectrumReadout.fittedScale(for: slice, in: viewport) {
                        session.spectrumScale = scale
                    }
                }
                .disabled(slice == nil)
                .help("Fit the range to the visible FFT bins")
            }
        }
        .monospacedDigit().frame(width: 224).padding(16)
    }

    private var plot: some View {
        let visible = viewport
        let bins = slice?.binsDBFS ?? []
        let tuned = session.selectedVFOSlice?.centerFrequencyHz ?? session.configuration.centerFrequency
        return SpectrumMetalView(
            binsDBFS: bins, sampleRate: visible.sampleRateHz, centerFrequency: visible.centerFrequencyHz,
            tunedFrequency: tuned, isRunning: !bins.isEmpty, scale: session.spectrumScale,
            viewport: visible, showsWaterfall: waterfall, drawsGrid: false,
            historyGeneration: session.waterfallHistoryGeneration, frameNumber: display.frameNumber,
            onTune: { hz in
                workspace.activate(session)
                if canTune { workspace.tune(session, to: hz) }
            },
            onTuneVFO: canTune ? { hz in
                workspace.activate(session)
                if canTune { workspace.tuneVFO(session, to: hz) }
            } : nil,
            onSetMarker: { id, hz in placeMarker(id, at: hz) },
            onHover: { ui.cursor = $0 },
            onViewportChange: { session.spectrumViewport = $0 },
            onRendererError: { message in
                Task { @MainActor in ui.rendererError = message }
            }
        )
        .overlay {
            if ui.rendererError != nil {
                SpectrumViewportCanvas(binsDBFS: bins, scale: session.spectrumScale, viewport: visible)
                    .allowsHitTesting(false)
            }
        }
        .overlay { markings.allowsHitTesting(false) }
        .overlay {
            if bins.isEmpty && (ui.cursor == nil || session.isScanning || session.phase == .connecting) {
                Group {
                    if session.isScanning {
                        ProgressView("Scanning \(formatHz(session.configuration.centerFrequency))")
                    } else if session.phase == .connecting {
                        ProgressView("Connecting…")
                    } else if session.phase == .idle {
                        if session.selectedDevice == nil {
                            Text("Refresh devices or connect a remote receiver.")
                        } else {
                            Label("Ready to receive · Space to start", systemImage: "waveform")
                        }
                    } else {
                        Text("Waiting for spectrum…")
                    }
                }
                .font(.callout).controlSize(.small)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .allowsHitTesting(false)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Spectrum\(waterfall ? " and waterfall" : ""). Visible \(formatHz(visible.lowerFrequencyHz)) to \(formatHz(visible.upperFrequencyHz)).")
        .accessibilityValue("\(session.bookmarks.count) bookmark markers, \(session.referenceTrace == nil ? "no reference trace" : "reference trace shown").")
        .accessibilityHint("Click to tune the receiver. Option-click to tune the selected VFO. Right-click to tune or place markers. Drag to pan or scroll to zoom.")
        .help("Click to tune · Option-click for VFO only · Right-click to tune or place markers · Drag to pan · Scroll to zoom")
    }

    // The axes and annotations usually stay fixed while the Metal trace streams.
    // Only markers and the cursor need power samples from each new frame.
    private var markings: some View {
        let markers = display.markers.mapValues(\.frequencyHz)
        return SpectrumMarkings(
            visible: viewport, scale: session.spectrumScale, showsWaterfall: waterfall,
            reference: session.referenceTrace, bookmarks: session.bookmarks,
            vfoSet: session.isScanning ? nil : session.vfoSet, cursor: ui.cursor,
            markers: markers, slice: ui.cursor == nil && markers.isEmpty ? nil : slice
        ).equatable()
    }
}

private func frequencyTicks(in visible: SpectrumViewport, width: CGFloat) -> [Double] {
    SpectrumReadout.ticks(lower: visible.lowerFrequencyHz, upper: visible.upperFrequencyHz,
                          divisions: max(2, Int(width / 84))).filter {
        let x = visible.normalizedFrequency($0) * width
        return x >= 40 && x <= width - 72
    }
}

private struct FrequencyAxis: View, Equatable {
    let visible: SpectrumViewport

    var body: some View {
        return Canvas { context, size in
            let divisions = max(2, Int(size.width / 84))
            let minimumStep = visible.visibleSpanHz / Double(divisions)
            let decimals = min(6, max(1, Int(ceil(log10(1_000_000 / max(minimumStep, 1))))))
            for hz in frequencyTicks(in: visible, width: size.width) {
                let x = visible.normalizedFrequency(hz) * size.width
                let label = Text(String(format: "%.*f", decimals, hz / 1e6))
                    .font(.system(size: 10, design: .monospaced)).foregroundColor(.primary.opacity(0.85))
                context.draw(label, at: CGPoint(x: x, y: size.height / 2))
            }
            context.draw(Text("MHz").font(.caption2).foregroundColor(.primary.opacity(0.7)),
                         at: CGPoint(x: size.width - 8, y: size.height / 2), anchor: .trailing)
        }
        .frame(height: 22)
        .accessibilityHidden(true)
    }
}

private struct SpectrumMarkings: View, Equatable {
    let visible: SpectrumViewport
    let scale: SpectrumScale
    let showsWaterfall: Bool
    let reference: SpectrumSlice?
    let bookmarks: [Bookmark]
    let vfoSet: VFOSet?
    let cursor: CGPoint?
    let markers: [SpectrumMarkerID: Double]
    let slice: SpectrumSlice?

    var body: some View {
        return Canvas { context, size in
            let height = size.height * (showsWaterfall ? 0.64 : 1)
            let grid = Color.primary.opacity(0.14)
            let font = Font.system(size: 10, design: .monospaced)
            func vertical(_ x: CGFloat, to y: CGFloat, color: Color, width: CGFloat = 0.5) {
                context.fill(Path(CGRect(x: x - width / 2, y: 0, width: width, height: y)), with: .color(color))
            }
            for hz in frequencyTicks(in: visible, width: size.width) {
                vertical(visible.normalizedFrequency(hz) * size.width, to: height, color: grid)
            }
            context.draw(Text("dBFS").font(.caption2).foregroundColor(.primary.opacity(0.75)),
                         at: CGPoint(x: 8, y: 10), anchor: .leading)
            for db in SpectrumReadout.ticks(lower: Double(scale.floorDB), upper: Double(scale.ceilingDB),
                                             divisions: max(2, Int(height / 26))) {
                let y = height * CGFloat(1 - scale.normalized(Float(db)))
                guard y > 22, y < height - 6 else { continue }
                context.fill(Path(CGRect(x: 38, y: y, width: size.width - 38, height: 0.5)), with: .color(grid))
                context.draw(Text(String(format: "%.0f", db)).font(font).foregroundColor(.primary.opacity(0.83)),
                             at: CGPoint(x: 8, y: y), anchor: .leading)
            }
            if let reference {
                let path = SpectrumViewportCanvas.trace(reference, in: visible, scale: scale,
                                                        size: CGSize(width: size.width, height: height))
                context.stroke(path, with: .color(.orange.opacity(0.9)), lineWidth: 1)
            }
            for mark in bookmarks.lazy.filter({ (visible.lowerFrequencyHz...visible.upperFrequencyHz).contains($0.frequency) }).prefix(32) {
                let x = visible.normalizedFrequency(mark.frequency) * size.width
                vertical(x, to: height, color: .purple, width: 1)
                context.fill(Path(ellipseIn: CGRect(x: x - 3, y: 2, width: 6, height: 6)), with: .color(.purple))
            }
            if let set = vfoSet {
                for (index, vfo) in set.slices.enumerated() {
                    let hz = vfo.centerFrequencyHz
                    guard hz >= visible.lowerFrequencyHz, hz <= visible.upperFrequencyHz else { continue }
                    let x = visible.normalizedFrequency(hz) * size.width
                    let active = vfo.id == set.selectedSliceID
                    let color = active ? Color.teal : Color.indigo
                    vertical(x, to: size.height, color: color.opacity(0.8), width: 1)
                    if x > 40 && cursor == nil {
                        let label = Text("VFO \(index + 1)").font(font.weight(.medium)).foregroundColor(color)
                        let close = set.selectedSlice.map { abs(visible.normalizedFrequency($0.centerFrequencyHz) * size.width - x) < 52 } ?? false
                        context.draw(label, at: CGPoint(x: x + (x > size.width - 44 ? -4 : 4), y: !active && close ? 26 : 11),
                                     anchor: x > size.width - 44 ? .trailing : .leading)
                    }
                }
            }
            for id in SpectrumMarkerID.allCases {
                guard let marker = markers[id],
                      (visible.lowerFrequencyHz...visible.upperFrequencyHz).contains(marker) else { continue }
                let x = visible.normalizedFrequency(marker) * size.width
                vertical(x, to: size.height, color: id.color.opacity(0.7), width: 1)
                var text = id.rawValue
                if let slice, let db = SpectrumReadout.power(at: marker, in: slice) {
                    let y = height * CGFloat(1 - scale.normalized(db))
                    context.fill(Path(ellipseIn: CGRect(x: x - 3, y: y - 3, width: 6, height: 6)), with: .color(id.color))
                    text += String(format: " %.1f dBFS", db)
                }
                let label = context.resolve(Text(text).font(font.weight(.medium)).foregroundColor(id.color))
                let width = label.measure(in: size).width + 8
                let left = min(max(x - width / 2, 0), size.width - width)
                let bottom = size.height - (id == .b && markers[.a] != nil ? 18 : 0)
                context.fill(Path(roundedRect: CGRect(x: left, y: bottom - 16, width: width, height: 16), cornerRadius: 4),
                             with: .color(.black.opacity(0.75)))
                context.draw(label, at: CGPoint(x: left + width / 2, y: bottom - 8))
            }
            if let cursor {
                let hz = visible.frequency(atNormalizedX: cursor.x / max(1, size.width))
                vertical(cursor.x, to: size.height, color: .primary.opacity(0.85), width: 1)
                var text = String(format: "%.6f MHz", hz / 1e6)
                if cursor.y <= height, let slice, let db = SpectrumReadout.power(at: hz, in: slice) {
                    let y = height * CGFloat(1 - scale.normalized(db))
                    context.fill(Path(ellipseIn: CGRect(x: cursor.x - 3, y: y - 3, width: 6, height: 6)), with: .color(.white))
                    text += String(format: "  %.1f dBFS", db)
                }
                let label = context.resolve(Text(text).font(font.weight(.medium)).foregroundColor(.white))
                let width = label.measure(in: size).width + 16
                let x = min(max(cursor.x - width / 2, 0), size.width - width)
                context.fill(Path(roundedRect: CGRect(x: x, y: 2, width: width, height: 20), cornerRadius: 4),
                             with: .color(Color(red: 0.13, green: 0.2, blue: 0.28)))
                context.draw(label, at: CGPoint(x: x + width / 2, y: 12))
            }
        }
    }
}
