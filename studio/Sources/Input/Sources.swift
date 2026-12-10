import Foundation
import Metal

/// Something that produces frames for screens: a Syphon server or a built-in pattern.
/// Screen pipelines subscribe and are woken on each new frame (encode on arrival, not on a timer).
class VideoSource: @unchecked Sendable {
    let id: String
    let name: String
    let detail: String
    /// Sources published by OpenGL-convention apps (ParticleVJ, Resolume…) arrive upside down
    /// for a Metal client; screens flip them by default (see docs/ARCHITECTURE.md §1).
    let defaultFlip: Bool

    private let latest = LockBox<MTLTexture?>(nil)
    private let observers = LockBox<[UUID: @Sendable () -> Void]>([:])
    let frameCount = LockBox(0)
    private let fpsWindow = LockBox((count: 0, start: StudioClock.nowUs(), fps: 0.0))

    init(id: String, name: String, detail: String, defaultFlip: Bool) {
        self.id = id
        self.name = name
        self.detail = detail
        self.defaultFlip = defaultFlip
    }

    func currentTexture() -> MTLTexture? { latest.get() }

    func observe(_ token: UUID, _ callback: @escaping @Sendable () -> Void) { observers.mutate { $0[token] = callback } }
    func stopObserving(_ token: UUID) { observers.mutate { $0[token] = nil } }

    /// Frames per second actually received, over the last second.
    var measuredFPS: Double { fpsWindow.get().fps }

    /// Subclasses call this from any thread with each new frame.
    func publish(_ texture: MTLTexture) {
        latest.set(texture)
        frameCount.mutate { $0 += 1 }
        let now = StudioClock.nowUs()
        fpsWindow.mutate { w in
            w.count += 1
            let elapsed = now - w.start
            if elapsed >= 1_000_000 {
                w.fps = Double(w.count) * 1_000_000 / Double(elapsed)
                w.count = 0
                w.start = now
            }
        }
        for cb in observers.get().values { cb() }
    }

    func stop() {}
}

/// A Syphon server, read with SyphonMetalClient: the frame is an IOSurface-backed MTLTexture,
/// shared with the publishing app, never copied by the CPU.
final class SyphonSource: VideoSource, @unchecked Sendable {
    private var client: SyphonMetalClient?

    init(description: [String: Any], device: MTLDevice) {
        let uuid = (description[SyphonServerDescriptionUUIDKey] as? String) ?? UUID().uuidString
        let server = (description[SyphonServerDescriptionNameKey] as? String) ?? ""
        let app = (description[SyphonServerDescriptionAppNameKey] as? String) ?? "Syphon"
        super.init(id: "syphon:\(app):\(server)", name: server.isEmpty ? app : "\(app) – \(server)",
                   detail: "Syphon \(uuid.prefix(8))", defaultFlip: true)
        client = SyphonMetalClient(serverDescription: description, device: device, options: nil) { [weak self] c in
            guard let self, let texture = c.newFrameImage() else { return }
            self.publish(texture)
        }
    }

    override func stop() {
        client?.stop()
        client = nil
    }
}

/// Built-in calibration/test patterns, drawn by a compute kernel at a steady 60 fps on their own thread.
final class PatternSource: VideoSource, @unchecked Sendable {
    enum Kind: UInt32 { case testCard = 0, latencyClock = 1 }

    private let gpu: GPU
    private let kind: Kind
    private let running = LockBox(true)
    private var frame: UInt32 = 0
    private var textures: [MTLTexture] = []

    init(kind: Kind, gpu: GPU, width: Int = 1920, height: Int = 1080) {
        self.gpu = gpu
        self.kind = kind
        let name = kind == .testCard ? "Test card" : "Latency clock"
        super.init(id: "pattern:\(kind.rawValue)", name: name, detail: "Built-in pattern", defaultFlip: false)
        // A small ring so a screen can still be sampling one while the next is drawn.
        for i in 0..<3 {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            if let t = gpu.device.makeTexture(descriptor: d) { t.label = "\(name) \(i)"; textures.append(t) }
        }
        let thread = Thread { [weak self] in self?.run() }
        thread.name = "ParticleMapper.pattern.\(kind.rawValue)"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func run() {
        let period: UInt64 = 1_000_000 / 60
        var next = StudioClock.nowUs()
        while running.get() {
            draw()
            next += period
            let now = StudioClock.nowUs()
            if next > now { usleep(useconds_t(next - now)) } else { next = now }
        }
    }

    private func draw() {
        guard !textures.isEmpty, let cb = gpu.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return }
        let target = textures[Int(frame) % textures.count]
        var u = PatternUniforms(mode: kind.rawValue, frame: frame, fps: 60, pad: 0)
        enc.setComputePipelineState(gpu.pattern)
        enc.setTexture(target, index: 0)
        enc.setBytes(&u, length: MemoryLayout<PatternUniforms>.stride, index: 0)
        let w = gpu.pattern.threadExecutionWidth
        let h = gpu.pattern.maxTotalThreadsPerThreadgroup / w
        enc.dispatchThreads(MTLSize(width: target.width, height: target.height, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
        enc.endEncoding()
        cb.addCompletedHandler { [weak self] _ in self?.publish(target) }
        cb.commit()
        frame &+= 1
    }

    override func stop() { running.set(false) }
}

/// Keeps the list of available sources in step with Syphon's server directory.
@MainActor
final class SourceRegistry: ObservableObject {
    @Published private(set) var sources: [VideoSource] = []
    private let gpu: GPU
    private var syphon: [String: SyphonSource] = [:]
    private let patterns: [PatternSource]
    private var observers: [NSObjectProtocol] = []

    init(gpu: GPU) {
        self.gpu = gpu
        patterns = [PatternSource(kind: .testCard, gpu: gpu), PatternSource(kind: .latencyClock, gpu: gpu)]
        let names: [NSNotification.Name] = [.SyphonServerAnnounce, .SyphonServerUpdate, .SyphonServerRetire]
        for n in names {
            observers.append(NotificationCenter.default.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        refresh()
    }

    func source(id: String?) -> VideoSource? {
        guard let id else { return nil }
        return sources.first { $0.id == id }
    }

    func refresh() {
        var seen = Set<String>()
        for raw in SyphonServerDirectory.shared().servers {
            var desc: [String: Any] = [:]
            for (k, v) in raw { desc[k] = v }
            let probe = SyphonSource.idFor(desc)
            seen.insert(probe)
            if syphon[probe] == nil {
                let s = SyphonSource(description: desc, device: gpu.device)
                syphon[s.id] = s
                Log.studio.info("Syphon source: \(s.name, privacy: .public)")
            }
        }
        for (id, s) in syphon where !seen.contains(id) {
            s.stop()
            syphon[id] = nil
        }
        sources = patterns + syphon.values.sorted { $0.name < $1.name }
    }
}

extension SyphonSource {
    /// Stable across restarts of the publishing app (Syphon's UUID changes each launch).
    static func idFor(_ description: [String: Any]) -> String {
        let server = (description[SyphonServerDescriptionNameKey] as? String) ?? ""
        let app = (description[SyphonServerDescriptionAppNameKey] as? String) ?? "Syphon"
        return "syphon:\(app):\(server)"
    }
}
