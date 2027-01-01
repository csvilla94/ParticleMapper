import Foundation
import Metal
import simd

/// A shape that hides part of a screen, or shows the picture only inside it. Points are normalised
/// screen coordinates (0…1, y down), applied after the warp, so a mask stays put on the wall when
/// the warp changes. `smooth` rounds the outline through the points.
struct ScreenMask: Codable, Equatable, Identifiable {
    enum Mode: String, Codable { case hide, keep }
    static let maxPoints = 64, maxMasks = 16
    static let limits = -0.5...1.5

    var id = UUID()
    var name: String
    var mode = Mode.hide
    var enabled = true
    var smooth = false
    var feather = 0.0                 // width of the soft edge, as a share of the screen's height
    var points: [SIMD2<Double>]

    static func rectangle(name: String) -> ScreenMask {
        ScreenMask(name: name, points: [SIMD2(0.35, 0.35), SIMD2(0.65, 0.35), SIMD2(0.65, 0.65), SIMD2(0.35, 0.65)])
    }

    static func circle(name: String, aspect: Double) -> ScreenMask {
        ScreenMask(name: name, smooth: true, points: (0..<12).map {
            let a = Double($0) * .pi / 6
            return SIMD2(0.5 + 0.2 / aspect * cos(a), 0.5 + 0.2 * sin(a))
        })
    }

    static func nextName(_ masks: [ScreenMask]) -> String {
        var n = masks.count + 1
        while masks.contains(where: { $0.name == "Mask \(n)" }) { n += 1 }
        return "Mask \(n)"
    }

    /// A damaged project file must not reach the GPU.
    var isValid: Bool {
        (3...Self.maxPoints).contains(points.count) && feather.isFinite && points.allSatisfy { $0.x.isFinite && $0.y.isFinite }
    }

    var center: SIMD2<Double> { points.reduce(SIMD2(0, 0), +) / Double(max(points.count, 1)) }

    private static func clamp(_ p: SIMD2<Double>) -> SIMD2<Double> {
        simd_clamp(p, SIMD2(repeating: limits.lowerBound), SIMD2(repeating: limits.upperBound))
    }

    mutating func movePoint(_ i: Int, to p: SIMD2<Double>) {
        guard points.indices.contains(i), p.x.isFinite, p.y.isFinite else { return }
        points[i] = Self.clamp(p)
    }

    /// Moves the whole shape, keeping its form.
    mutating func moveCenter(to p: SIMD2<Double>) {
        guard p.x.isFinite, p.y.isFinite else { return }
        let d = Self.clamp(p) - center
        for i in points.indices { points[i] += d }
    }

    mutating func insertPoint(at p: SIMD2<Double>, after i: Int) {
        guard points.indices.contains(i), points.count < Self.maxPoints, p.x.isFinite, p.y.isFinite else { return }
        points.insert(Self.clamp(p), at: i + 1)
    }

    mutating func removePoint(_ i: Int) {
        guard points.indices.contains(i), points.count > 3 else { return }
        points.remove(at: i)
    }

    /// Halfway along the outline between point i and the next.
    func midpoint(after i: Int) -> SIMD2<Double> { onOutline(i, 0.5) }

    private func onOutline(_ i: Int, _ t: Double) -> SIMD2<Double> {
        let n = points.count
        let b = points[i], c = points[(i + 1) % n]
        guard smooth else { return b + (c - b) * t }
        let a = points[(i + n - 1) % n], d = points[(i + 2) % n]
        let linear = (c - a) * t
        let square = (a * 2 - b * 5 + c * 4 - d) * (t * t)
        let cube = (b * 3 - a - c * 3 + d) * (t * t * t)
        return b + (linear + square + cube) * 0.5
    }

    /// The closed outline as straight pieces.
    var outline: [SIMD2<Double>] {
        guard smooth else { return points }
        return points.indices.flatMap { i in (0..<12).map { onOutline(i, Double($0) / 12) } }
    }
}

/// Draws a screen's masks into a visibility texture, only when they change, and multiplies each
/// frame by it. All on the GPU. Used on the pipeline's render thread only.
final class MaskRenderer {
    private let gpu: GPU
    private var texture: MTLTexture?
    private var drawn: [ScreenMask] = []

    init(gpu: GPU) { self.gpu = gpu }

    /// Call before the frame's render pass. nil when there is nothing to mask.
    func prepare(_ masks: [ScreenMask], width: Int, height: Int, in cb: MTLCommandBuffer) -> MTLTexture? {
        guard !masks.isEmpty else { return nil }
        if let t = texture, t.width == width, t.height == height, drawn == masks { return t }
        if texture?.width != width || texture?.height != height {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: width, height: height, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            texture = gpu.device.makeTexture(descriptor: d)
        }
        var shapes: [MaskShape] = [], points: [SIMD2<Float>] = []
        for m in masks {
            let o = m.outline
            shapes.append(MaskShape(first: UInt32(points.count), count: UInt32(o.count), keep: m.mode == .keep ? 1 : 0,
                                    featherPx: Float(min(max(m.feather, 0), 1)) * Float(height)))
            points += o.map { SIMD2(Float($0.x) * Float(width), Float($0.y) * Float(height)) }
        }
        var count = UInt32(shapes.count)
        guard let texture,
              let sb = gpu.device.makeBuffer(bytes: shapes, length: shapes.count * MemoryLayout<MaskShape>.stride),
              let pb = gpu.device.makeBuffer(bytes: points, length: points.count * MemoryLayout<SIMD2<Float>>.stride),
              let ce = cb.makeComputeCommandEncoder() else { return nil }
        ce.setComputePipelineState(gpu.maskRaster)
        ce.setTexture(texture, index: 0)
        ce.setBuffer(sb, offset: 0, index: 0)
        ce.setBuffer(pb, offset: 0, index: 1)
        ce.setBytes(&count, length: 4, index: 2)
        let w = gpu.maskRaster.threadExecutionWidth
        ce.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                           threadsPerThreadgroup: MTLSize(width: w, height: gpu.maskRaster.maxTotalThreadsPerThreadgroup / w, depth: 1))
        ce.endEncoding()
        drawn = masks
        return texture
    }

    /// Call at the end of the frame's render pass.
    func apply(_ texture: MTLTexture, in enc: MTLRenderCommandEncoder) {
        enc.setRenderPipelineState(gpu.maskApply)
        enc.setFragmentTexture(texture, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }
}
