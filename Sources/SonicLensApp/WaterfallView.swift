import MetalKit
import SonicLensCore
import SwiftUI

/// The spectrogram or the 3D waterfall, drawn by the GPU.
struct WaterfallView: View {
    let model: StudioModel

    var body: some View {
        MetalView(model: model)
            .accessibilityElement()
            .accessibilityLabel(model.style.view.rawValue)
            .accessibilityIdentifier("visualizer")
    }
}

@MainActor
private final class WaterfallRenderer: NSObject, MTKViewDelegate {
    private let model: StudioModel
    private var texture: MTLTexture?
    /// Rows of the history that are in the texture.
    private var uploaded = 0
    private var isFrameInFlight = false

    init(model: StudioModel) { self.model = model }

    func configure(_ view: MTKView) {
        view.delegate = self
        // Floating point keeps highlights above SDR white on displays that can show them.
        view.colorPixelFormat = .rgba16Float
        view.framebufferOnly = false  // A compute kernel writes the drawable.
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        if let layer = view.layer as? CAMetalLayer {
            layer.colorspace = CGColorSpace(name: CGColorSpace.extendedSRGB)
            layer.wantsExtendedDynamicRangeContent = true
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        // One frame at a time, so that the GPU never reads the texture while rows are replaced.
        guard let engine = model.engine, model.errorMessage == nil, !isFrameInFlight else { return }
        if view.device == nil { view.device = engine.device }
        do {
            let texture = try self.texture ?? engine.makeHistoryTexture()
            let history = model.history
            let isNew = self.texture == nil || history.total < uploaded
            guard let drawable = view.currentDrawable, let commands = engine.queue.makeCommandBuffer() else { return }
            engine.upload(history, newest: isNew ? SpectrumHistory.rowCount : history.total - uploaded, to: texture)
            self.texture = texture
            uploaded = history.total

            var style = model.style
            style.highlightGain = min(max(Float(headroom(of: view)) - 1, 0), 1)
            try engine.encodeWaterfall(texture, newestRow: history.newestRow, style: style, to: drawable.texture, in: commands)
            commands.present(drawable)
            commands.addCompletedHandler { [weak self] commands in
                let failure = commands.error?.localizedDescription
                Task { @MainActor in self?.frameCompleted(failure) }
            }
            isFrameInFlight = true
            commands.commit()
        } catch {
            model.errorMessage = "\(error)"
        }
    }

    private func frameCompleted(_ failure: String?) {
        isFrameInFlight = false
        if let failure { model.errorMessage = failure }
    }

    /// Peak brightness relative to SDR white.
    private func headroom(of view: MTKView) -> CGFloat {
        #if os(macOS)
        view.window?.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1
        #else
        view.window?.screen.potentialEDRHeadroom ?? 1
        #endif
    }
}

#if os(macOS)
private struct MetalView: NSViewRepresentable {
    let model: StudioModel

    func makeCoordinator() -> WaterfallRenderer { WaterfallRenderer(model: model) }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        context.coordinator.configure(view)
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {}
}
#else
private struct MetalView: UIViewRepresentable {
    let model: StudioModel

    func makeCoordinator() -> WaterfallRenderer { WaterfallRenderer(model: model) }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        context.coordinator.configure(view)
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {}
}
#endif
