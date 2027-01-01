import CoreGraphics
import ImageIO
import Metal
import XCTest

final class WarpMeshTests: XCTestCase {
    private let corners: [Double] = [0.15, 0.27, 0.86, 0.35, 0.99, 0.82, 0.06, 0.80]

    func testFlatMeshIsIdentityAndPassesThroughItsPoints() {
        for n in WarpMesh.sizes {
            let m = WarpMesh(n: n)
            XCTAssertTrue(m.isValid && m.isFlat)
            for (u, v) in [(0.0, 0.0), (0.13, 0.77), (0.5, 0.5), (1.0, 1.0)] {
                XCTAssertLessThan(simd_distance(m.evaluate(u, v), SIMD2(u, v)), 1e-12)
            }
        }
        var m = WarpMesh(n: 3)
        m.move(1, to: SIMD2(0.5, -0.2))
        m.move(0, to: SIMD2(0.4, 0.4))   // corners belong to the corner-pin
        XCTAssertEqual(m.point(0), SIMD2(0, 0))
        XCTAssertLessThan(simd_distance(m.evaluate(0.5, 0), SIMD2(0.5, -0.2)), 1e-12)
        XCTAssertLessThan(simd_distance(m.resampled(to: 5).evaluate(0.5, 0), SIMD2(0.5, -0.2)), 1e-12)
    }

    func testHandlesStayInsideThePane() {
        let pane = CGSize(width: 900, height: 500)
        let r = CornerPinOverlay.frameRect(aspect: 16.0 / 9, pane: pane)
        XCTAssertEqual(r.midX, 450, accuracy: 1e-9)
        XCTAssertEqual(r.midY, 250, accuracy: 1e-9)
        XCTAssertEqual(r.width / r.height, 16.0 / 9, accuracy: 1e-9)
        for p in [CGPoint(x: -4000, y: 9000), CGPoint(x: 450, y: -1), CGPoint(x: CGFloat.nan, y: 3)] {
            XCTAssertTrue(CGRect(origin: .zero, size: pane).insetBy(dx: 10, dy: 10).contains(CornerPinOverlay.reachable(p, in: pane)))
        }
        XCTAssertEqual(CornerPinOverlay.reachable(CGPoint(x: 100, y: 100), in: pane), CGPoint(x: 100, y: 100))
    }

    func testUnmapInvertsMap() {
        let pin = CornerPin(corners)!
        for p in [SIMD2(0.0, 0.0), SIMD2(0.3, 0.9), SIMD2(0.5, -0.2)] {
            let q = pin.map(p)
            XCTAssertLessThan(simd_distance(pin.unmap(q.x, q.y)!, p), 1e-9)
        }
    }

    func testProjectWithoutMeshLoadsAndMeshRoundTrips() throws {
        var c = ScreenConfig()
        let old = try JSONEncoder().encode(c)
        XCTAssertFalse(String(data: old, encoding: .utf8)!.contains("mesh"))
        XCTAssertNil(try JSONDecoder().decode(ScreenConfig.self, from: old).mesh)
        c.mesh = WarpMesh(n: 4)
        XCTAssertEqual(try JSONDecoder().decode(ScreenConfig.self, from: JSONEncoder().encode(c)), c)
    }

    /// Renders a grid through the real shaders: a flat mesh must match the corner-pin path, and
    /// pulling the top edge up must light pixels that were black.
    func testRenderedMesh() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw XCTSkip("no GPU") }
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../Shaders")
        let header = try String(contentsOf: dir.appendingPathComponent("ShaderTypes.h"), encoding: .utf8)
        let code = try String(contentsOf: dir.appendingPathComponent("Studio.metal"), encoding: .utf8)
            .replacingOccurrences(of: "#include \"ShaderTypes.h\"", with: header)
        let lib = try device.makeLibrary(source: code, options: nil)
        func pso(_ vertex: String) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: vertex)
            d.fragmentFunction = lib.makeFunction(name: "compositeFragment")
            d.colorAttachments[0].pixelFormat = .bgra8Unorm
            return try device.makeRenderPipelineState(descriptor: d)
        }
        let quad = try pso("compositeVertex"), meshed = try pso("meshVertex")
        let w = 960, h = 540
        func texture() -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]; d.storageMode = .shared
            return device.makeTexture(descriptor: d)!
        }
        let source = texture()
        var px = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h { for x in 0..<w where !(x % 60 < 3 || y % 60 < 3) {
            px[(y * w + x) * 4] = UInt8(40 + 200 * x / w); px[(y * w + x) * 4 + 1] = 90; px[(y * w + x) * 4 + 2] = UInt8(40 + 200 * y / h)
        } }
        source.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: px, bytesPerRow: w * 4)

        func render(_ mesh: WarpMesh?, _ name: String) throws -> [UInt8] {
            var cfg = ScreenConfig(); cfg.corners = corners
            var u = ScreenPipeline.uniforms(cfg, sourceWidth: w, sourceHeight: h, defaultFlip: false)
            let out = texture(), pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = out
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            let cb = queue.makeCommandBuffer()!, e = cb.makeRenderCommandEncoder(descriptor: pass)!
            e.setFragmentBytes(&u, length: MemoryLayout<CompositeUniforms>.stride, index: 0)
            e.setFragmentTexture(source, index: 0)
            if let mesh {
                let v = mesh.vertices(dst: u.dstRect, src: u.srcRect, pin: CornerPin(corners)!)
                e.setRenderPipelineState(meshed)
                e.setVertexBuffer(device.makeBuffer(bytes: v, length: v.count * MemoryLayout<MeshVertex>.stride)!, offset: 0, index: 0)
                e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: v.count)
            } else {
                e.setRenderPipelineState(quad)
                e.setVertexBytes(&u, length: MemoryLayout<CompositeUniforms>.stride, index: 0)
                e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
            e.endEncoding(); cb.commit(); cb.waitUntilCompleted()
            XCTAssertNil(cb.error)
            var got = [UInt8](repeating: 0, count: w * h * 4)
            out.getBytes(&got, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            let image = got.withUnsafeMutableBytes { CGContext(data: $0.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info)!.makeImage()! }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("warp-\(name).png")
            let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, image, nil); CGImageDestinationFinalize(dest)
            print("WARP_PNG \(url.path)")
            return got
        }
        let plain = try render(nil, "corners"), flat = try render(WarpMesh(n: 3), "flat")
        let diff = zip(plain, flat).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        XCTAssertLessThan(Double(diff) / Double(plain.count), 1.0, "flat mesh should match the corner-pin")
        var m = WarpMesh(n: 3)
        m.move(1, to: SIMD2(0.5, -0.4)); m.move(7, to: SIMD2(0.5, 1.25))
        let bent = try render(m, "bent")
        func lit(_ p: [UInt8]) -> Int { stride(from: 0, to: p.count, by: 4).filter { p[$0 + 1] > 20 }.count }
        XCTAssertGreaterThan(lit(bent), lit(plain) * 11 / 10)
    }
}
