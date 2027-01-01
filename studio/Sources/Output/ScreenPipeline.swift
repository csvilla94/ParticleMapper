import CoreVideo
import Foundation
import Metal
import simd

/// A screen's settings (part of the saved project). Geometry is normalised so it survives
/// resolution changes; Phase 3 adds slices, meshes and masks here.
struct ScreenConfig: Codable, Equatable, Identifiable {
    enum Fit: String, Codable, CaseIterable { case stretch, fit, fill }
    enum Flip: String, Codable, CaseIterable { case auto, on, off }

    var id = UUID()
    var name = "Screen"
    var sourceId: String?
    var receiverId: String?          // a receiver's deviceId
    var width = 1920
    var height = 1080
    var fps = 60
    var bitrateKbps = 20_000
    var fit = Fit.fill
    var flip = Flip.auto
    var brightness = 0.0
    var contrast = 1.0
    var gamma = 1.0
    var latencyMode = "asap"
    var targetDelayMs = 100
    var displayLatencyMs = 0
    var blackout = false
    var maxUnackedFrames = 3
    /// "standard" (default when absent): never skips a frame, a busy frame is just larger.
    /// "lowLatency": VideoToolbox's low-latency rate control, which keeps frame sizes tight by
    /// skipping whole frames when content is too complex for the bitrate (measured: up to
    /// 25–29 skipped/s with particle content at 8–20 Mbit/s). Optional so older projects load.
    var rateControl: String?
    var usesLowLatencyRateControl: Bool { rateControl == "lowLatency" }
    /// Corner-pin: where the picture's corners land on the screen, normalised (0…1, y down),
    /// as [TLx, TLy, TRx, TRy, BRx, BRy, BLx, BLy]. nil = the whole screen (no warp).
    /// Optional so older projects load.
    var corners: [Double]?
    /// Intermediate warp points inside the corners; nil = corners only. Optional, as above.
    var mesh: WarpMesh?
    var activeMesh: WarpMesh? { mesh.flatMap { $0.isValid && !$0.isFlat ? $0 : nil } }
    /// Shapes hidden from (or the only ones shown on) the screen. Optional, as above.
    var masks: [ScreenMask]?
    var activeMasks: [ScreenMask] { Array((masks ?? []).filter { $0.enabled && $0.isValid }.prefix(ScreenMask.maxMasks)) }
    static let defaultCorners: [Double] = [0, 0, 1, 0, 1, 1, 0, 1]
    var isCornerPinned: Bool { corners.map { $0.count == 8 && $0 != Self.defaultCorners } ?? false }

    var encoderSettings: H264Encoder.Settings {
        .init(width: width, height: height, fps: fps, bitrateKbps: bitrateKbps, lowLatency: usesLowLatencyRateControl)
    }

    func streamStart(streamId: UInt32) -> [String: Any] {
        ["streamId": Int(streamId), "codec": "h264", "width": width, "height": height, "fps": fps,
         "bitrateKbps": bitrateKbps, "latencyMode": latencyMode, "targetDelayMs": targetDelayMs,
         "displayLatencyMs": displayLatencyMs]
    }
}

struct PipelineStats {
    var renderFPS = 0.0
    var encodeFPS = 0.0
    var encodeMs = 0.0          // source frame taken → encoded access unit ready
    var gpuMs = 0.0             // composite + NV12 on the GPU
    var kbps = 0.0
    var keyframes = 0
    /// Frames handed to the encoder that it skipped (rate control) per second.
    var encoderSkipped = 0
    var encoderNote = ""
}

/// One screen: its own thread wakes on each new source frame, composites it into the screen
/// texture, converts it to NV12 straight into an encoder buffer (one command buffer), encodes it
/// in hardware and offers the result to every projector showing this screen.
final class ScreenPipeline: @unchecked Sendable {
    let id: UUID
    let config: LockBox<ScreenConfig>
    let receivers = LockBox<[ReceiverConnection]>([])
    /// The latest composited screen texture, for the preview.
    let latestOutput = LockBox<MTLTexture?>(nil)

    private let gpu: GPU
    private let globalBlackout: LockBox<Bool>
    private let source = LockBox<VideoSource?>(nil)
    private let wake = DispatchSemaphore(value: 0)
    private let running = LockBox(true)
    private let token = UUID()
    private let encoderBox = LockBox<H264Encoder?>(nil)
    private let streamIdBox = LockBox<UInt32>(UInt32.random(in: 1...UInt32.max))
    private var outputs: [MTLTexture] = []
    private var ring = 0
    private let maskRenderer: MaskRenderer
    /// The warped screen's triangles, rebuilt only when the warp or the fit changes (render thread).
    private var meshCache: (mesh: WarpMesh, corners: [Double], dst: SIMD4<Float>, src: SIMD4<Float>, buffer: MTLBuffer, count: Int)?
    private var frameNumber: UInt32 = 0
    private var lastFrameUs: UInt64 = 0
    /// Frames handed to the encoder and not yet offered to projectors: frameNumber → when (us).
    private let pendingEncode = LockBox<[UInt32: UInt64]>([:])
    private let window = LockBox((start: StudioClock.nowUs(), rendered: 0, encoded: 0, bytes: 0, encodeMsSum: 0.0, gpuMsSum: 0.0, gpuN: 0, keyframes: 0, skipped: 0))
    /// Frame numbers on the wire count delivered frames only, so the receiver sees a gap only
    /// when a delivered frame was really lost. Touched on the encoder's callback thread only.
    private var wireNumber: UInt32 = 0

    init(config: ScreenConfig, gpu: GPU, globalBlackout: LockBox<Bool>) {
        id = config.id
        self.config = LockBox(config)
        self.gpu = gpu
        maskRenderer = MaskRenderer(gpu: gpu)
        self.globalBlackout = globalBlackout
        let t = Thread { [weak self] in self?.run() }
        t.name = "ParticleMapper.screen"
        t.qualityOfService = .userInteractive
        t.start()
    }

    func stop() {
        running.set(false)
        source.get()?.stopObserving(token)
        wake.signal()
        for r in receivers.get() { r.stopStream() }
        encoderBox.get()?.invalidate()
    }

    func setSource(_ s: VideoSource?) {
        if s === source.get() { return }
        source.get()?.stopObserving(token)
        source.set(s)
        s?.observe(token) { [weak self] in self?.wake.signal() }
    }

    /// Main thread. Settings changed: restart the stream if the encoder must change; otherwise
    /// apply live (bitrate) or tell the receivers (timing).
    func update(_ new: ScreenConfig) {
        let old = config.get()
        config.set(new)
        if old.encoderSettings != new.encoderSettings {
            restartStreams()
        }
        if old.latencyMode != new.latencyMode || old.targetDelayMs != new.targetDelayMs || old.displayLatencyMs != new.displayLatencyMs {
            for r in receivers.get() {
                r.sendCommand(["cmd": "timing", "latencyMode": new.latencyMode,
                               "targetDelayMs": new.targetDelayMs, "displayLatencyMs": new.displayLatencyMs])
            }
        }
        for r in receivers.get() { r.maxUnackedFrames.set(new.maxUnackedFrames) }
        wake.signal()
    }

    func attach(_ r: ReceiverConnection) {
        guard !receivers.get().contains(where: { $0 === r }) else { return }
        receivers.mutate { $0.append(r) }
        r.maxUnackedFrames.set(config.get().maxUnackedFrames)
        r.startStream(streamId: streamIdBox.get(), config: config.get().streamStart(streamId: streamIdBox.get()))
        encoderBox.get()?.requestKeyframe()
        wake.signal()
    }

    func detach(_ r: ReceiverConnection) {
        receivers.mutate { $0.removeAll { $0 === r } }
        r.stopStream()
    }

    func requestKeyframe() { encoderBox.get()?.requestKeyframe() }

    /// New encoder settings: new stream id, receivers get a fresh STREAM_START.
    private func restartStreams() {
        encoderBox.set(nil)  // the render thread builds a new one with the new settings
        let sid = UInt32.random(in: 1...UInt32.max)
        streamIdBox.set(sid)
        let start = config.get().streamStart(streamId: sid)
        for r in receivers.get() { r.startStream(streamId: sid, config: start) }
    }

    func takeStats() -> PipelineStats {
        let now = StudioClock.nowUs()
        let note: String
        if let e = encoderBox.get() {
            note = "H.264 HW" + (e.lowLatencyRateControl ? ", low-latency RC" : ", standard RC")
        } else {
            note = "encoder idle"
        }
        return window.mutate { w in
            let secs = max(Double(now - w.start) / 1_000_000, 0.001)
            let s = PipelineStats(renderFPS: Double(w.rendered) / secs, encodeFPS: Double(w.encoded) / secs,
                                  encodeMs: w.encoded > 0 ? w.encodeMsSum / Double(w.encoded) : 0,
                                  gpuMs: w.gpuN > 0 ? w.gpuMsSum / Double(w.gpuN) : 0,
                                  kbps: Double(w.bytes) * 8 / 1000 / secs, keyframes: w.keyframes, encoderSkipped: w.skipped, encoderNote: note)
            w = (now, 0, 0, 0, 0, 0, 0, 0, 0)
            return s
        }
    }

    // MARK: render thread

    private func run() {
        while running.get() {
            // Wake on a new source frame, or at 10 Hz so blackout and settings still go out.
            _ = wake.wait(timeout: .now() + .milliseconds(100))
            while wake.wait(timeout: .now()) == .success {} // coalesce: only the newest frame matters
            guard running.get() else { break }
            let cfg = config.get()
            let now = StudioClock.nowUs()
            let minInterval = UInt64(1_000_000 / Double(max(cfg.fps, 1)) * 0.85)
            if now - lastFrameUs < minInterval { continue }
            lastFrameUs = now
            autoreleasepool { renderFrame(cfg, captureUs: now) }
        }
    }

    private func ensureOutputs(_ cfg: ScreenConfig) {
        if let first = outputs.first, first.width == cfg.width, first.height == cfg.height { return }
        outputs = (0..<3).compactMap { gpu.makeScreenTexture(width: cfg.width, height: cfg.height, label: "\(cfg.name) \($0)") }
    }

    private func ensureEncoder(_ cfg: ScreenConfig) -> H264Encoder? {
        if let e = encoderBox.get(), e.settings == cfg.encoderSettings { return e }
        do {
            let e = try H264Encoder(settings: cfg.encoderSettings)
            e.onFrame = { [weak self] frame in self?.deliver(frame) }
            e.onSkipped = { [weak self] n in
                self?.pendingEncode.mutate { $0[n] = nil }
                self?.window.mutate { $0.skipped += 1 }
            }
            encoderBox.set(e)
            return e
        } catch {
            Log.video.error("\(String(describing: error), privacy: .public)")
            return nil
        }
    }

    private func renderFrame(_ cfg: ScreenConfig, captureUs: UInt64) {
        ensureOutputs(cfg)
        guard outputs.count == 3, let cb = gpu.queue.makeCommandBuffer() else { return }
        let out = outputs[ring]
        ring = (ring + 1) % outputs.count

        let mask = maskRenderer.prepare(cfg.activeMasks, width: out.width, height: out.height, in: cb)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = out
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        let src = source.get()
        if !(cfg.blackout || globalBlackout.get()), let src, let tex = src.currentTexture() {
            var u = Self.uniforms(cfg, sourceWidth: tex.width, sourceHeight: tex.height, defaultFlip: src.defaultFlip)
            enc.setFragmentBytes(&u, length: MemoryLayout<CompositeUniforms>.stride, index: 0)
            enc.setFragmentTexture(tex, index: 0)
            if let mesh = cfg.activeMesh, let (buffer, count) = meshBuffer(mesh, cfg: cfg, u: u) {
                enc.setRenderPipelineState(gpu.meshComposite)
                enc.setVertexBuffer(buffer, offset: 0, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: count)
            } else {
                enc.setRenderPipelineState(gpu.composite)
                enc.setVertexBytes(&u, length: MemoryLayout<CompositeUniforms>.stride, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
            if let mask { maskRenderer.apply(mask, in: enc) }
        }
        enc.endEncoding()

        var keepAlive: [CVMetalTexture] = []
        var encodeTarget: (H264Encoder, CVPixelBuffer)?
        let live = receivers.get().filter { $0.isStreaming }
        // Hold the frame back (render it for the preview, but do not encode it) while any
        // projector's window is full. Every projector is asked so each one counts its own.
        let pending = pendingEncode.mutate { p -> Int in
            p = p.filter { captureUs &- $0.value < 500_000 }   // encoder lost a frame
            return p.count
        }
        let room = live.map { $0.hasRoom(pending: pending) }.allSatisfy { $0 }
        if !live.isEmpty, room, let encoder = ensureEncoder(cfg), let pool = encoder.pixelBufferPool {
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            if let pb, let planes = planeTextures(pb, width: cfg.width, height: cfg.height),
               let ce = cb.makeComputeCommandEncoder() {
                keepAlive = [planes.0, planes.1]
                ce.setComputePipelineState(gpu.nv12)
                ce.setTexture(out, index: 0)
                ce.setTexture(CVMetalTextureGetTexture(planes.0), index: 1)
                ce.setTexture(CVMetalTextureGetTexture(planes.1), index: 2)
                let w = gpu.nv12.threadExecutionWidth
                let h = gpu.nv12.maxTotalThreadsPerThreadgroup / w
                ce.dispatchThreads(MTLSize(width: (cfg.width + 1) / 2, height: (cfg.height + 1) / 2, depth: 1),
                                   threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
                ce.endEncoding()
                encodeTarget = (encoder, pb)
            }
        }
        // Number only frames that are encoded: a held-back frame is not a gap in the stream,
        // and the receiver treats a gap as loss (keyframe request).
        if encodeTarget != nil {
            frameNumber &+= 1
            let n = frameNumber
            pendingEncode.mutate { $0[n] = captureUs }
        }
        let number = frameNumber
        cb.addCompletedHandler { [weak self] buffer in
            _ = keepAlive
            guard let self else { return }
            let gpuMs = (buffer.gpuEndTime - buffer.gpuStartTime) * 1000
            self.window.mutate { $0.rendered += 1; $0.gpuMsSum += gpuMs; $0.gpuN += 1 }
            self.latestOutput.set(out)
            if let (encoder, pb) = encodeTarget { encoder.encode(pb, frameNumber: number, captureUs: captureUs) }
        }
        cb.commit()
    }

    /// A new buffer per change: frames still on the GPU keep the one they were encoded with.
    private func meshBuffer(_ mesh: WarpMesh, cfg: ScreenConfig, u: CompositeUniforms) -> (MTLBuffer, Int)? {
        let corners = cfg.corners ?? ScreenConfig.defaultCorners
        if let m = meshCache, m.mesh == mesh, m.corners == corners, m.dst == u.dstRect, m.src == u.srcRect { return (m.buffer, m.count) }
        guard let pin = CornerPin(corners) else { return nil }
        let v = mesh.vertices(dst: u.dstRect, src: u.srcRect, pin: pin)
        guard let b = gpu.device.makeBuffer(bytes: v, length: v.count * MemoryLayout<MeshVertex>.stride, options: .storageModeShared) else { return nil }
        meshCache = (mesh, corners, u.dstRect, u.srcRect, b, v.count)
        return (b, v.count)
    }

    private func planeTextures(_ pb: CVPixelBuffer, width: Int, height: Int) -> (CVMetalTexture, CVMetalTexture)? {
        let attrs = [kCVMetalTextureUsage: NSNumber(value: MTLTextureUsage([.shaderRead, .shaderWrite]).rawValue)] as CFDictionary
        var y: CVMetalTexture?
        var c: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, gpu.textureCache, pb, attrs, .r8Unorm, width, height, 0, &y)
        CVMetalTextureCacheCreateTextureFromImage(nil, gpu.textureCache, pb, attrs, .rg8Unorm, width / 2, height / 2, 1, &c)
        guard let y, let c else { return nil }
        return (y, c)
    }

    /// Encoder thread: offer the frame to every projector on this screen.
    private func deliver(_ frame: EncodedFrame) {
        pendingEncode.mutate { $0[frame.frameNumber] = nil }
        wireNumber &+= 1
        let number = wireNumber
        let sid = streamIdBox.get()
        let flags = (frame.isKeyframe ? Wire.flagKeyframe : 0) | (frame.hasParameterSets ? Wire.flagParameterSets : 0)
        let message = Wire.video(streamId: sid, frameNumber: number, captureTimeUs: frame.captureUs,
                                 flags: flags, codec: Wire.codecH264, accessUnit: frame.data)
        var needKey = false
        for r in receivers.get() {
            if r.offerVideo(message, streamId: sid, frameNumber: number, isKeyframe: frame.isKeyframe) == .droppedNeedsKeyframe {
                needKey = true
            }
        }
        if needKey { encoderBox.get()?.requestKeyframe() }
        window.mutate {
            $0.encoded += 1
            $0.bytes += frame.data.count
            $0.encodeMsSum += Double(frame.encodedUs - frame.captureUs) / 1000
            if frame.isKeyframe { $0.keyframes += 1 }
        }
    }

    /// Where the source lands in the screen (Phase 1: one full-frame slice with a fit mode).
    static func uniforms(_ cfg: ScreenConfig, sourceWidth: Int, sourceHeight: Int, defaultFlip: Bool) -> CompositeUniforms {
        var dst = SIMD4<Float>(0, 0, 1, 1)
        var src = SIMD4<Float>(0, 0, 1, 1)
        let sa = Float(sourceWidth) / Float(max(sourceHeight, 1))
        let da = Float(cfg.width) / Float(max(cfg.height, 1))
        switch cfg.fit {
        case .stretch:
            break
        case .fit:
            if sa > da { let h = da / sa; dst = SIMD4(0, (1 - h) / 2, 1, (1 + h) / 2) }
            else { let w = sa / da; dst = SIMD4((1 - w) / 2, 0, (1 + w) / 2, 1) }
        case .fill:
            if sa > da { let w = da / sa; src = SIMD4((1 - w) / 2, 0, (1 + w) / 2, 1) }
            else { let h = sa / da; src = SIMD4(0, (1 - h) / 2, 1, (1 + h) / 2) }
        }
        let flip: Bool
        switch cfg.flip {
        case .auto: flip = defaultFlip
        case .on: flip = true
        case .off: flip = false
        }
        if flip { src = SIMD4(src.x, src.w, src.z, src.y) }
        var u = CompositeUniforms()
        u.dstRect = dst; u.srcRect = src
        u.brightness = Float(cfg.brightness); u.contrast = Float(cfg.contrast); u.gamma = Float(cfg.gamma); u.opacity = 1
        if cfg.isCornerPinned, let c = cfg.corners, let pin = CornerPin(c) {
            // The fitted rectangle (dst, inside the unit square) goes through the square→quad map.
            let tl = pin.map(dst.x, dst.y), tr = pin.map(dst.z, dst.y)
            let bl = pin.map(dst.x, dst.w), br = pin.map(dst.z, dst.w)
            u.p01 = SIMD4(tl.x, tl.y, tr.x, tr.y)
            u.p23 = SIMD4(bl.x, bl.y, br.x, br.y)
            u.q = CornerPin.weights(tl: tl, tr: tr, bl: bl, br: br)
            u.warped = 1
        }
        return u
    }
}

/// Projective map from the unit square onto a quadrilateral (Heckbert's square-to-quad), used
/// for corner-pinning a screen. Corners are given as [TLx, TLy, TRx, TRy, BRx, BRy, BLx, BLy].
struct CornerPin {
    private let a, b, c, d, e, f, g, h: Double

    init?(_ k: [Double]) {
        guard k.count == 8, k.allSatisfy({ $0.isFinite }) else { return nil }
        let (x0, y0, x1, y1, x2, y2, x3, y3) = (k[0], k[1], k[2], k[3], k[4], k[5], k[6], k[7])
        let dx1 = x1 - x2, dx2 = x3 - x2, dx3 = x0 - x1 + x2 - x3
        let dy1 = y1 - y2, dy2 = y3 - y2, dy3 = y0 - y1 + y2 - y3
        var g = 0.0, h = 0.0
        if abs(dx3) > 1e-12 || abs(dy3) > 1e-12 {
            let den = dx1 * dy2 - dx2 * dy1
            guard abs(den) > 1e-12 else { return nil }
            g = (dx3 * dy2 - dx2 * dy3) / den
            h = (dx1 * dy3 - dx3 * dy1) / den
        }
        a = x1 - x0 + g * x1; b = x3 - x0 + h * x3; c = x0
        d = y1 - y0 + g * y1; e = y3 - y0 + h * y3; f = y0
        self.g = g; self.h = h
    }

    /// (x·w, y·w, w) for a point of the unit square.
    func homogeneous(_ p: SIMD2<Double>) -> SIMD3<Double> {
        SIMD3(a * p.x + b * p.y + c, d * p.x + e * p.y + f, g * p.x + h * p.y + 1)
    }

    func map(_ p: SIMD2<Double>) -> SIMD2<Double> {
        let q = homogeneous(p)
        return SIMD2(q.x / q.z, q.y / q.z)
    }

    /// The unit-square point that lands on (x, y); nil where the map has no inverse.
    func unmap(_ x: Double, _ y: Double) -> SIMD2<Double>? {
        let m00 = a - g * x, m01 = b - h * x, m10 = d - g * y, m11 = e - h * y
        let det = m00 * m11 - m01 * m10
        guard abs(det) > 1e-12 else { return nil }
        return SIMD2(((x - c) * m11 - m01 * (y - f)) / det, (m00 * (y - f) - (x - c) * m10) / det)
    }

    func map(_ u: Float, _ v: Float) -> SIMD2<Float> {
        let (u, v) = (Double(u), Double(v))
        let w = g * u + h * v + 1
        return SIMD2(Float((a * u + b * v + c) / w), Float((d * u + e * v + f) / w))
    }

    /// Projective weight of each corner (order TL, TR, BL, BR) from where the diagonals cross;
    /// interpolating uv·q and q and dividing per pixel gives perspective-correct texturing.
    /// Falls back to 1 (affine) for a degenerate or non-convex quad.
    static func weights(tl: SIMD2<Float>, tr: SIMD2<Float>, bl: SIMD2<Float>, br: SIMD2<Float>) -> SIMD4<Float> {
        let r = br - tl, s = bl - tr
        let den = r.x * s.y - r.y * s.x
        guard abs(den) > 1e-9 else { return SIMD4(repeating: 1) }
        let t = ((tr.x - tl.x) * s.y - (tr.y - tl.y) * s.x) / den
        let u = ((tr.x - tl.x) * r.y - (tr.y - tl.y) * r.x) / den
        guard t > 0, t < 1, u > 0, u < 1 else { return SIMD4(repeating: 1) }
        let c = tl + r * t
        let dTL = simd_distance(tl, c), dBR = simd_distance(br, c)
        let dTR = simd_distance(tr, c), dBL = simd_distance(bl, c)
        guard dTL > 0, dBR > 0, dTR > 0, dBL > 0 else { return SIMD4(repeating: 1) }
        return SIMD4((dTL + dBR) / dBR, (dTR + dBL) / dBL, (dBL + dTR) / dTR, (dBR + dTL) / dTL)
    }
}
