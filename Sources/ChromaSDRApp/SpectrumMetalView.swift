import SwiftUI
import MetalKit
import ChromaSDRCore

private struct Uniforms {
    var viewport: SIMD2<Float>
    var tunedOffset: Float
    var drawsGrid: UInt32
    var dark: UInt32
    var newestRow: UInt32
    var rowCount: UInt32
}

struct SpectrumViewportCanvas: View {
    let binsDBFS: [Float]
    let scale: SpectrumScale
    let viewport: SpectrumViewport

    static func trace(_ slice: SpectrumSlice, in viewport: SpectrumViewport,
                      scale: SpectrumScale, size: CGSize) -> Path {
        var path = Path()
        for index in slice.binsDBFS.indices {
            let hz = slice.frequency(atBin: index)
            guard hz >= viewport.lowerFrequencyHz, hz <= viewport.upperFrequencyHz else { continue }
            let point = CGPoint(x: viewport.normalizedFrequency(hz) * size.width,
                                y: size.height * CGFloat(1 - scale.normalized(slice.binsDBFS[index])))
            if path.isEmpty { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }

    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(nsColor: .textBackgroundColor)))
            let slice = SpectrumSlice(binsDBFS: binsDBFS, centerFrequency: viewport.centerFrequencyHz,
                                      sampleRate: viewport.sampleRateHz, resolutionBandwidthHz: 0)
            context.stroke(Self.trace(slice, in: viewport, scale: scale, size: size), with: .color(.teal), lineWidth: 1)
        }
        .accessibilityHidden(true)
    }
}

private struct DisplayParams {
    var startDB: Float
    var rangeDB: Float
    var viewportStart: Float
    var viewportWidth: Float
    var traceHeight: Float
}

package final class SpectrumMTKView: MTKView {
    weak var interaction: SpectrumMetalView.Coordinator?
    var onTuneVFO: ((Double) -> Void)?
    var onSetMarker: ((SpectrumMarkerID, Double) -> Void)?
    var onHover: ((CGPoint?) -> Void)?
    package private(set) var cursorLocation: CGPoint?
    private var pointerArea: NSTrackingArea?

    private struct Press {
        let origin: CGPoint
        let viewport: SpectrumViewport
        let option: Bool
        var dragging = false
    }
    private var press: Press?

    package override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard pointerArea == nil else { return }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited,
                                            .mouseMoved, .enabledDuringMouseDrag],
                                  owner: self)
        addTrackingArea(area)
        pointerArea = area
    }

    private func location(_ event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil)
        return CGPoint(x: point.x - bounds.minX, y: isFlipped ? point.y - bounds.minY : bounds.maxY - point.y)
    }

    private func showCursor(_ point: CGPoint?) {
        guard let onHover else { return }
        let visible = point.flatMap { CGRect(origin: .zero, size: bounds.size).contains($0) ? $0 : nil }
        guard visible != cursorLocation else { return }
        cursorLocation = visible
        onHover(visible)
    }

    package override func mouseEntered(with event: NSEvent) { showCursor(location(event)) }
    package override func mouseMoved(with event: NSEvent) { showCursor(location(event)) }
    package override func mouseExited(with event: NSEvent) { showCursor(nil) }

    package override func mouseDown(with event: NSEvent) {
        guard let interaction, bounds.width > 0 else { return }
        let point = location(event)
        showCursor(point)
        // The modifier can be released before AppKit delivers mouse-up.
        press = Press(origin: point, viewport: interaction.viewport, option: event.modifierFlags.contains(.option))
    }

    package override func mouseDragged(with event: NSEvent) { updatePress(event, released: false) }
    package override func mouseUp(with event: NSEvent) { updatePress(event, released: true) }

    private func updatePress(_ event: NSEvent, released: Bool) {
        guard var press, let interaction, bounds.width > 0 else { return }
        let point = location(event)
        showCursor(point)
        let dx = press.origin.x - point.x
        if abs(dx) >= 3 || abs(press.origin.y - point.y) >= 3 { press.dragging = true }
        self.press = released ? nil : press
        guard press.viewport.centerFrequencyHz == interaction.viewport.centerFrequencyHz,
              press.viewport.sampleRateHz == interaction.viewport.sampleRateHz,
              press.viewport.zoom == interaction.viewport.zoom else { self.press = nil; return }
        if press.dragging {
            // Use the complete displacement, including a coalesced first or last drag event.
            guard let change = interaction.onViewportChange,
                  let next = try? press.viewport.panned(by: dx / bounds.width), next != interaction.viewport else { return }
            interaction.viewport = next
            change(next)
            setNeedsDisplay(bounds)
        } else if released {
            let hz = press.viewport.frequency(atNormalizedX: press.origin.x / bounds.width)
            if let onTuneVFO, press.option || event.modifierFlags.contains(.option) {
                onTuneVFO(hz)
            } else {
                interaction.onTune(hz)
            }
        }
    }

    package override func menu(for event: NSEvent) -> NSMenu? {
        guard let interaction, onTuneVFO != nil, bounds.width > 0 else { return super.menu(for: event) }
        let hz = interaction.viewport.frequency(atNormalizedX: location(event).x / bounds.width)
        let menu = NSMenu()
        for (name, selector) in [("Tune Selected VFO", #selector(tuneVFO)), ("Tune Receiver", #selector(tuneReceiver))] {
            let item = menu.addItem(withTitle: "\(name) to \(formatHz(hz))", action: selector, keyEquivalent: "")
            item.target = self
            item.representedObject = hz
        }
        if onSetMarker != nil {
            menu.addItem(.separator())
            for id in SpectrumMarkerID.allCases {
                let title = String(format: "Set Marker %@ at %.6f MHz", id.rawValue, hz / 1e6)
                let item = menu.addItem(withTitle: title, action: #selector(setMarker), keyEquivalent: "")
                item.target = self
                item.representedObject = (id, hz)
            }
        }
        return menu
    }

    @objc private func setMarker(_ item: NSMenuItem) {
        if let (id, hz) = item.representedObject as? (SpectrumMarkerID, Double) { onSetMarker?(id, hz) }
    }

    @objc private func tuneVFO(_ item: NSMenuItem) {
        if let hz = item.representedObject as? Double { onTuneVFO?(hz) }
    }

    @objc private func tuneReceiver(_ item: NSMenuItem) {
        if let hz = item.representedObject as? Double { interaction?.onTune(hz) }
    }

    package override func scrollWheel(with event: NSEvent) {
        guard let interaction, interaction.onViewportChange != nil else {
            super.scrollWheel(with: event)
            return
        }
        interaction.scrollWheel(with: event)
    }

    package override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        press = nil
        if window != nil { setNeedsDisplay(bounds) }
    }
}

/// Metal draws the spectrum trace and the scrolling waterfall from the same texture.
struct SpectrumMetalView: NSViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    let binsDBFS: [Float]
    let sampleRate: Double
    let centerFrequency: Double
    let tunedFrequency: Double
    let isRunning: Bool
    let scale: SpectrumScale
    let viewport: SpectrumViewport
    let showsWaterfall: Bool
    let drawsGrid: Bool
    let historyGeneration: Int
    let frameNumber: UInt64?
    let onTune: (Double) -> Void
    let onTuneVFO: ((Double) -> Void)?
    let onSetMarker: ((SpectrumMarkerID, Double) -> Void)?
    let onHover: ((CGPoint?) -> Void)?
    let onViewportChange: ((SpectrumViewport) -> Void)?
    let onRendererError: @MainActor (String?) -> Void

    init(
        binsDBFS: [Float], sampleRate: Double, centerFrequency: Double, tunedFrequency: Double,
        isRunning: Bool, scale: SpectrumScale = .standard, viewport: SpectrumViewport? = nil,
        showsWaterfall: Bool = true, drawsGrid: Bool = true, historyGeneration: Int = 0, frameNumber: UInt64? = nil,
        onTune: @escaping (Double) -> Void,
        onTuneVFO: ((Double) -> Void)? = nil,
        onSetMarker: ((SpectrumMarkerID, Double) -> Void)? = nil,
        onHover: ((CGPoint?) -> Void)? = nil,
        onViewportChange: ((SpectrumViewport) -> Void)? = nil,
        onRendererError: @escaping @MainActor (String?) -> Void
    ) {
        self.binsDBFS = binsDBFS
        self.sampleRate = sampleRate
        self.centerFrequency = centerFrequency
        self.tunedFrequency = tunedFrequency
        self.isRunning = isRunning
        self.scale = scale
        self.viewport = viewport ?? SpectrumViewport(centerFrequencyHz: centerFrequency, sampleRateHz: sampleRate)
        self.showsWaterfall = showsWaterfall
        self.drawsGrid = drawsGrid
        self.historyGeneration = historyGeneration
        self.frameNumber = frameNumber
        self.onTune = onTune
        self.onTuneVFO = onTuneVFO
        self.onSetMarker = onSetMarker
        self.onHover = onHover
        self.onViewportChange = onViewportChange
        self.onRendererError = onRendererError
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onTune: onTune, onViewportChange: onViewportChange, onRendererError: onRendererError)
    }

    func makeNSView(context: Context) -> SpectrumMTKView {
        let view = SpectrumMTKView()
        view.delegate = context.coordinator
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.preferredFramesPerSecond = 30
        view.clearColor = MTLClearColor(red: 0.025, green: 0.03, blue: 0.04, alpha: 1)
        view.interaction = context.coordinator
        context.coordinator.metalView = view
        return view
    }

    func updateNSView(_ nsView: SpectrumMTKView, context: Context) {
        nsView.onTuneVFO = onTuneVFO
        nsView.onSetMarker = onSetMarker
        nsView.onHover = onHover
        let coordinator = context.coordinator
        coordinator.onTune = onTune
        coordinator.onViewportChange = onViewportChange
        coordinator.onRendererError = onRendererError
        let reset = coordinator.centerFrequency != centerFrequency || coordinator.sampleRate != sampleRate ||
            coordinator.historyGeneration != historyGeneration || coordinator.latest.count != binsDBFS.count
        let newFrame = reset || (frameNumber.map { $0 != coordinator.frameNumber } ?? (coordinator.latest != binsDBFS))
        guard newFrame || coordinator.tunedFrequency != tunedFrequency || coordinator.scale != scale ||
            coordinator.viewport != viewport || coordinator.showsWaterfall != showsWaterfall ||
            coordinator.drawsGrid != drawsGrid || coordinator.isRunning != isRunning ||
            coordinator.dark != (colorScheme == .dark) else { return }
        // The Metal render queue has a significant per-process working set.
        // Keep the full shader path for large FFTs and standalone previews.
        if !drawsGrid, binsDBFS.count <= 4_096 {
            if coordinator.raster == nil {
                coordinator.releaseMetal()
                let raster = SpectrumRasterView(frame: nsView.bounds)
                raster.autoresizingMask = [.width, .height]
                raster.wantsLayer = true
                raster.coordinator = coordinator
                nsView.addSubview(raster)
                coordinator.raster = raster
            }
            if reset { coordinator.raster?.reset() }
        } else {
            coordinator.raster?.removeFromSuperview()
            coordinator.raster = nil
            coordinator.setupIfNeeded()
        }
        if reset { coordinator.clearHistory() }
        coordinator.sampleRate = sampleRate
        coordinator.tunedFrequency = tunedFrequency
        coordinator.centerFrequency = centerFrequency
        coordinator.isRunning = isRunning
        coordinator.scale = scale
        coordinator.viewport = viewport
        coordinator.showsWaterfall = showsWaterfall
        coordinator.historyGeneration = historyGeneration
        coordinator.drawsGrid = drawsGrid
        coordinator.dark = colorScheme == .dark
        if newFrame {
            if let raster = coordinator.raster { raster.history.append(binsDBFS) }
            else if !binsDBFS.isEmpty { coordinator.append(binsDBFS) }
            coordinator.latest = binsDBFS
            coordinator.frameNumber = frameNumber
        }
        if let raster = coordinator.raster { raster.needsDisplay = true }
        else { nsView.setNeedsDisplay(nsView.bounds) }
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        var onTune: (Double) -> Void
        var onViewportChange: ((SpectrumViewport) -> Void)?
        var onRendererError: @MainActor (String?) -> Void
        var latest: [Float] = []
        var sampleRate: Double = 2_048_000
        var centerFrequency: Double = 100_000_000
        var tunedFrequency: Double = 100_000_000
        var isRunning = false
        var scale = SpectrumScale.standard
        var viewport = SpectrumViewport(centerFrequencyHz: 100_000_000, sampleRateHz: 2_048_000)
        var showsWaterfall = true
        var historyGeneration = 0
        var frameNumber: UInt64?
        var drawsGrid = true
        var dark = false
        fileprivate weak var metalView: MTKView?
        fileprivate weak var raster: SpectrumRasterView?
        private var device: MTLDevice?
        private var queue: MTLCommandQueue?
        private var gridPipeline: MTLRenderPipelineState?
        private var linePipeline: MTLRenderPipelineState?
        private var texture: MTLTexture?
        private var textureRow = 0
        private var rowCount = 0
        private let textureHeight = 512

        init(onTune: @escaping (Double) -> Void, onViewportChange: ((SpectrumViewport) -> Void)?,
             onRendererError: @escaping @MainActor (String?) -> Void) {
            self.onTune = onTune
            self.onViewportChange = onViewportChange
            self.onRendererError = onRendererError
        }

        @MainActor func releaseMetal() {
            guard device != nil else { return }
            metalView?.releaseDrawables()
            metalView?.device = nil
            texture = nil
            gridPipeline = nil
            linePipeline = nil
            queue = nil
            device = nil
            onRendererError(nil)
        }

        @MainActor func setupIfNeeded() {
            guard device == nil else { return }
            guard let device = MTLCreateSystemDefaultDevice(),
                  let queue = device.makeCommandQueue(maxCommandBufferCount: 2) else {
                onRendererError("Metal is unavailable. Showing the Canvas renderer.")
                return
            }
            let library: MTLLibrary
            do {
                library = try device.makeLibrary(source: SpectrumShaders.source, options: nil)
            } catch {
                onRendererError("Metal shaders could not compile. Showing the Canvas renderer.")
                return
            }
            self.device = device
            self.queue = queue
            metalView?.device = device
            (metalView?.layer as? CAMetalLayer)?.maximumDrawableCount = 2
            do {
                let vertex = library.makeFunction(name: "gridVertex")
                let fragment = library.makeFunction(name: "spectrumFragment")
                let lineVertex = library.makeFunction(name: "traceVertex")
                let lineFragment = library.makeFunction(name: "traceFragment")
                gridPipeline = try device.makeRenderPipelineState(descriptor: makeDescriptor(vertex: vertex, fragment: fragment))
                linePipeline = try device.makeRenderPipelineState(descriptor: makeDescriptor(vertex: lineVertex, fragment: lineFragment))
                guard allocateHistory(width: 1) else { return }
                onRendererError(nil)
            } catch {
                onRendererError("Metal setup failed. Showing the Canvas renderer.")
            }
        }

        private func makeDescriptor(vertex: MTLFunction?, fragment: MTLFunction?) throws -> MTLRenderPipelineDescriptor {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            return descriptor
        }

        @MainActor private func allocateHistory(width: Int) -> Bool {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .r32Float, width: width, height: textureHeight, mipmapped: false)
            descriptor.usage = .shaderRead
            descriptor.storageMode = .shared
            texture = device?.makeTexture(descriptor: descriptor)
            guard texture != nil else {
                onRendererError("Could not allocate the waterfall texture.")
                return false
            }
            return true
        }

        @MainActor func append(_ bins: [Float]) {
            guard device != nil, !bins.isEmpty else { return }
            // Preserve every FFT bin up to the maximum user-selectable FFT size.
            let width = min(16_384, bins.count)
            if texture?.width != width {
                clearHistory()
                guard allocateHistory(width: width) else { return }
            }
            guard let texture else { return }
            let values: [Float]
            if bins.count == width {
                values = bins
            } else {
                values = (0..<width).map { index in
                    let lo = index * bins.count / width
                    let hi = (index + 1) * bins.count / width
                    return bins[lo..<hi].max() ?? -.infinity
                }
            }
            texture.replace(region: MTLRegionMake2D(0, textureRow, width, 1), mipmapLevel: 0,
                            withBytes: values, bytesPerRow: width * MemoryLayout<Float>.stride)
            textureRow = (textureRow + 1) % textureHeight
            rowCount = min(rowCount + 1, textureHeight)
        }

        func clearHistory() {
            // Invalidate the history logically. The GPU can still be reading the previous row.
            rowCount = 0
        }

        func draw(in view: MTKView) {
            guard let queue, let gridPipeline, let linePipeline, let texture else { return }
            guard let descriptor = view.currentRenderPassDescriptor, let drawable = view.currentDrawable else { return }
            guard let commandBuffer = queue.makeCommandBuffer(),
                  let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else { return }
            let size = view.drawableSize
            guard size.width > 0, size.height > 0 else { encoder.endEncoding(); return }
            let tunedX = (tunedFrequency - viewport.lowerFrequencyHz) / viewport.visibleSpanHz
            var uniforms = Uniforms(
                viewport: SIMD2<Float>(Float(size.width), Float(size.height)),
                tunedOffset: tunedX >= 0 && tunedX <= 1 ? Float(tunedX) : -1,
                drawsGrid: drawsGrid ? 1 : 0,
                dark: dark ? 1 : 0,
                newestRow: UInt32((textureRow + textureHeight - 1) % textureHeight),
                rowCount: UInt32(rowCount)
            )
            var display = DisplayParams(
                startDB: scale.floorDB,
                rangeDB: scale.ceilingDB - scale.floorDB,
                viewportStart: Float(0.5 + viewport.centerOffset - 0.5 / viewport.zoom),
                viewportWidth: Float(1 / viewport.zoom),
                traceHeight: showsWaterfall ? 0.64 : 1
            )
            encoder.setRenderPipelineState(gridPipeline)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.setFragmentBytes(&display, length: MemoryLayout<DisplayParams>.stride, index: 1)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            if rowCount > 0 {
                encoder.setRenderPipelineState(linePipeline)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
                encoder.setVertexBytes(&display, length: MemoryLayout<DisplayParams>.stride, index: 2)
                encoder.setVertexTexture(texture, index: 0)
                var fill: UInt32 = 1
                encoder.setVertexBytes(&fill, length: MemoryLayout<UInt32>.stride, index: 1)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: texture.width * 2)
                fill = 0
                encoder.setVertexBytes(&fill, length: MemoryLayout<UInt32>.stride, index: 1)
                encoder.drawPrimitives(type: .lineStrip, vertexStart: 0, vertexCount: texture.width)
            }
            encoder.endEncoding()
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        @MainActor func scrollWheel(with event: NSEvent) {
            guard let view = metalView, view.bounds.width > 0, let onViewportChange else { return }
            let point = view.convert(event.locationInWindow, from: nil)
            let x = min(max(point.x / view.bounds.width, 0), 1)
            let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.005 : 0.16)
            guard abs(delta) > 0.001 else { return }
            let factor = exp(min(max(delta, -1), 1))
            if let next = try? viewport.zoomed(by: factor, around: Double(x)), next != viewport {
                viewport = next
                onViewportChange(next)
                view.setNeedsDisplay(view.bounds)
            }
        }
    }
}
