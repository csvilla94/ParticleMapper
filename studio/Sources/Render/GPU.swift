import CoreVideo
import Metal

/// Device, queue, shader library and the pipelines every screen shares.
final class GPU: @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let library: MTLLibrary
    let composite: MTLRenderPipelineState
    let meshComposite: MTLRenderPipelineState
    let maskApply: MTLRenderPipelineState
    let maskRaster: MTLComputePipelineState
    let nv12: MTLComputePipelineState
    let pattern: MTLComputePipelineState
    let textureCache: CVMetalTextureCache

    static let screenFormat: MTLPixelFormat = .bgra8Unorm

    /// `source`: shader source to compile instead of the app's library (unit tests have none).
    init(source: String? = nil) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw StudioError.gpu("no Metal device") }
        guard let queue = device.makeCommandQueue() else { throw StudioError.gpu("no command queue") }
        queue.label = "ParticleMapper"
        self.device = device
        self.queue = queue
        library = try source.map { try device.makeLibrary(source: $0, options: nil) } ?? device.makeDefaultLibrary(bundle: .main)

        let rp = MTLRenderPipelineDescriptor()
        rp.label = "composite"
        rp.vertexFunction = library.makeFunction(name: "compositeVertex")
        rp.fragmentFunction = library.makeFunction(name: "compositeFragment")
        rp.colorAttachments[0].pixelFormat = Self.screenFormat
        composite = try device.makeRenderPipelineState(descriptor: rp)
        rp.label = "mesh composite"
        rp.vertexFunction = library.makeFunction(name: "meshVertex")
        meshComposite = try device.makeRenderPipelineState(descriptor: rp)
        rp.label = "mask"
        rp.vertexFunction = library.makeFunction(name: "maskVertex")
        rp.fragmentFunction = library.makeFunction(name: "maskFragment")
        let blend = rp.colorAttachments[0]!
        blend.isBlendingEnabled = true
        blend.sourceRGBBlendFactor = .zero
        blend.destinationRGBBlendFactor = .sourceAlpha
        blend.sourceAlphaBlendFactor = .zero
        blend.destinationAlphaBlendFactor = .one
        maskApply = try device.makeRenderPipelineState(descriptor: rp)

        guard let nv12Fn = library.makeFunction(name: "bgraToNV12"),
              let maskFn = library.makeFunction(name: "maskRaster"),
              let patternFn = library.makeFunction(name: "testPattern") else { throw StudioError.gpu("missing kernels") }
        maskRaster = try device.makeComputePipelineState(function: maskFn)
        nv12 = try device.makeComputePipelineState(function: nv12Fn)
        pattern = try device.makeComputePipelineState(function: patternFn)

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard let cache else { throw StudioError.gpu("no texture cache") }
        textureCache = cache
    }

    func makeScreenTexture(width: Int, height: Int, label: String) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.screenFormat, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead, .shaderWrite]
        d.storageMode = .private
        let t = device.makeTexture(descriptor: d)
        t?.label = label
        return t
    }
}

enum StudioError: Error, CustomStringConvertible {
    case gpu(String)
    case encoder(String)

    var description: String {
        switch self {
        case .gpu(let s): return "GPU: \(s)"
        case .encoder(let s): return "Encoder: \(s)"
        }
    }
}
