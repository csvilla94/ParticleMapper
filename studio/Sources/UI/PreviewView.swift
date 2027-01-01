import MetalKit
import SwiftUI

/// Shows a screen's composited output (exactly what is encoded) in the window, aspect-fit.
/// It only reads the pipeline's latest texture; it never sits on the streaming path.
struct PreviewView: NSViewRepresentable {
    let gpu: GPU
    let pipeline: ScreenPipeline?
    /// Size of the picture relative to aspect-fit, and its shift as a share of the view.
    var scale = 1.0
    var offset = CGPoint.zero

    func makeCoordinator() -> Coordinator { Coordinator(gpu: gpu) }

    func makeNSView(context: Context) -> MTKView {
        let v = MTKView(frame: .zero, device: gpu.device)
        v.colorPixelFormat = GPU.screenFormat
        v.clearColor = MTLClearColor(red: 0.03, green: 0.035, blue: 0.04, alpha: 1)
        v.preferredFramesPerSecond = 60
        v.framebufferOnly = true
        v.delegate = context.coordinator
        return v
    }

    func updateNSView(_ v: MTKView, context: Context) {
        context.coordinator.pipeline = pipeline
        context.coordinator.scale = Float(scale)
        context.coordinator.offset = SIMD2(Float(offset.x), Float(offset.y))
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        let gpu: GPU
        var pipeline: ScreenPipeline?
        var scale: Float = 1
        var offset = SIMD2<Float>(0, 0)

        init(gpu: GPU) { self.gpu = gpu }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
                  let cb = gpu.queue.makeCommandBuffer(), let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
            if let tex = pipeline?.latestOutput.get() {
                let vw = Float(view.drawableSize.width), vh = Float(view.drawableSize.height)
                let ta = Float(tex.width) / Float(tex.height), va = vw / max(vh, 1)
                var dst = SIMD4<Float>(0, 0, 1, 1)
                if ta > va { let h = va / ta; dst = SIMD4(0, (1 - h) / 2, 1, (1 + h) / 2) }
                else { let w = ta / va; dst = SIMD4((1 - w) / 2, 0, (1 + w) / 2, 1) }
                let shift = SIMD4(offset.x, offset.y, offset.x, offset.y)
                dst = (dst - 0.5) * scale + 0.5 + shift
                var u = CompositeUniforms()
                u.dstRect = dst; u.srcRect = SIMD4(0, 0, 1, 1); u.contrast = 1; u.gamma = 1; u.opacity = 1
                enc.setRenderPipelineState(gpu.composite)
                enc.setVertexBytes(&u, length: MemoryLayout<CompositeUniforms>.stride, index: 0)
                enc.setFragmentBytes(&u, length: MemoryLayout<CompositeUniforms>.stride, index: 0)
                enc.setFragmentTexture(tex, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
            enc.endEncoding()
            cb.present(drawable)
            cb.commit()
        }
    }
}
