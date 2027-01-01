import CoreGraphics
import ImageIO
import Metal
import XCTest

final class ScreenMaskTests: XCTestCase {
    func testEditing() {
        var m = ScreenMask.rectangle(name: "a")
        m.insertPoint(at: m.midpoint(after: 3), after: 3)
        XCTAssertEqual(m.points.count, 5)
        XCTAssertLessThan(simd_distance(m.points[4], SIMD2(0.35, 0.5)), 1e-9)
        m.removePoint(4); m.removePoint(0); m.removePoint(0)
        XCTAssertEqual(m.points.count, 3, "never fewer than three points")
        let size = m.points[1] - m.points[0]
        m.moveCenter(to: SIMD2(0.9, 0.1))
        XCTAssertLessThan(simd_distance(m.center, SIMD2(0.9, 0.1)), 1e-9)
        XCTAssertLessThan(simd_distance(m.points[1] - m.points[0], size), 1e-9)
        m.movePoint(0, to: SIMD2(9, -9))
        XCTAssertEqual(m.points[0], SIMD2(1.5, -0.5))
    }

    func testRoundedCircleIsRound() {
        for p in ScreenMask.circle(name: "c", aspect: 16.0 / 9).outline {
            XCTAssertEqual(simd_length((p - SIMD2(0.5, 0.5)) * SIMD2(16.0 / 9, 1)), 0.2, accuracy: 0.001)
        }
    }

    func testProjectRoundTrip() throws {
        var c = ScreenConfig()
        XCTAssertNil(try JSONDecoder().decode(ScreenConfig.self, from: JSONEncoder().encode(c)).masks)
        c.masks = [.circle(name: "c", aspect: 1.5), ScreenMask(name: "bad", points: [])]
        XCTAssertEqual(try JSONDecoder().decode(ScreenConfig.self, from: JSONEncoder().encode(c)), c)
        XCTAssertEqual(c.activeMasks.count, 1)
    }

    /// Masks a white frame through the real shaders and checks pixels.
    func testRenderedMasks() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../Shaders")
        let header = try String(contentsOf: dir.appendingPathComponent("ShaderTypes.h"), encoding: .utf8)
        let code = try String(contentsOf: dir.appendingPathComponent("Studio.metal"), encoding: .utf8)
            .replacingOccurrences(of: "#include \"ShaderTypes.h\"", with: header)
        let gpu = try GPU(source: code), renderer = MaskRenderer(gpu: gpu)
        let w = 1920, h = 1080
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: GPU.screenFormat, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]; d.storageMode = .shared
        let out = gpu.device.makeTexture(descriptor: d)!

        func render(_ masks: [ScreenMask], _ name: String) throws -> (Double, Double) -> Int {
            let cb = gpu.queue.makeCommandBuffer()!
            let mask = renderer.prepare(masks, width: w, height: h, in: cb)
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = out
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 1, green: 1, blue: 1, alpha: 1)
            let e = cb.makeRenderCommandEncoder(descriptor: pass)!
            if let mask { renderer.apply(mask, in: e) }
            e.endEncoding(); cb.commit(); cb.waitUntilCompleted()
            XCTAssertNil(cb.error)
            print(String(format: "MASK_GPU %@ %.2f ms", name, (cb.gpuEndTime - cb.gpuStartTime) * 1000))
            var px = [UInt8](repeating: 0, count: w * h * 4)
            out.getBytes(&px, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            let image = px.withUnsafeMutableBytes { CGContext(data: $0.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info)!.makeImage()! }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("mask-\(name).png")
            let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, image, nil); CGImageDestinationFinalize(dest)
            print("MASK_PNG \(url.path)")
            return { x, y in Int(px[(Int(y * Double(h)) * w + Int(x * Double(w))) * 4]) }
        }

        XCTAssertEqual(try render([], "none")(0.5, 0.5), 255)
        // A concave "L" hidden, and a soft circle hidden.
        let l = ScreenMask(name: "L", points: [SIMD2(0.1, 0.1), SIMD2(0.2, 0.1), SIMD2(0.2, 0.7), SIMD2(0.4, 0.7), SIMD2(0.4, 0.9), SIMD2(0.1, 0.9)])
        var soft = ScreenMask.circle(name: "c", aspect: 16.0 / 9); soft.feather = 0.1; soft.moveCenter(to: SIMD2(0.7, 0.4))
        let hide = try render([l, soft], "hide")
        XCTAssertEqual(hide(0.15, 0.3), 0)
        XCTAssertEqual(hide(0.3, 0.8), 0)
        XCTAssertEqual(hide(0.3, 0.3), 255, "the notch of the L stays lit")
        XCTAssertEqual(hide(0.7, 0.4), 0)
        XCTAssertEqual(Double(hide(0.7, 0.6)), 128, accuracy: 20, "half-lit on a soft edge")
        // Two "show only" shapes add up; a hide on top cuts into them.
        var a = ScreenMask.rectangle(name: "a"); a.mode = .keep; a.moveCenter(to: SIMD2(0.25, 0.5))
        var b = ScreenMask.circle(name: "b", aspect: 16.0 / 9); b.mode = .keep; b.moveCenter(to: SIMD2(0.75, 0.5))
        var cut = ScreenMask.circle(name: "cut", aspect: 16.0 / 9); cut.moveCenter(to: SIMD2(0.1, 0.5))
        let keep = try render([a, b, cut], "keep")
        XCTAssertEqual(keep(0.3, 0.5), 255)
        XCTAssertEqual(keep(0.75, 0.5), 255)
        XCTAssertEqual(keep(0.5, 0.5), 0)
        XCTAssertEqual(keep(0.15, 0.5), 0)
    }
}
