import Combine
import Foundation
import Network

/// A projector as the UI sees it: paired before and/or connected now.
struct ProjectorRow: Identifiable {
    enum State: String { case offline = "Offline", pairing = "Needs PIN", connecting = "Connecting", online = "Online", streaming = "Streaming" }
    let id: String                 // deviceId
    var name: String
    var model: String
    var address: String
    var state: State
    var paired: Bool
    var connectionId: UUID?
    var display: String
    var decoders: String
    var stats: [String: Any]
    var send: ReceiverConnection.SendStats
}

/// The saved project (Phase 1: screens only). Versioned for future migrations.
struct Project: Codable {
    var version = 1
    var name = "Untitled"
    var screens: [ScreenConfig] = []
    var globalBlackout = false
}

@MainActor
final class AppModel: ObservableObject, ReceiverConnectionDelegate {
    let gpu: GPU
    let registry: SourceRegistry
    let store: PairingStore
    let server: StudioServer
    let studioName: String

    @Published var project: Project { didSet { projectChanged(oldValue) } }
    @Published var selectedScreenId: UUID?
    /// Corner handles are shown on the preview (for the selected screen) only while this is on.
    @Published var editingCorners = false { didSet { if editingCorners { editingMaskId = nil; drawingMask = false } } }
    /// The mask whose handles are shown on the preview; warp and mask editing exclude each other.
    @Published var editingMaskId: UUID? { didSet { if editingMaskId != nil { editingCorners = false; drawingMask = false } } }
    /// A new mask is being outlined on the preview.
    @Published var drawingMask = false { didSet { if drawingMask { editingCorners = false; editingMaskId = nil } } }
    @Published private(set) var projectors: [ProjectorRow] = []
    @Published private(set) var pipelineStats: [UUID: PipelineStats] = [:]
    @Published private(set) var serverStatus = ""
    @Published var pinRequests: [UUID] = []
    @Published var pinMessage = ""

    private var connections: [UUID: ReceiverConnection] = [:]
    private var receiverStats: [String: [String: Any]] = [:]
    private var sendStats: [String: ReceiverConnection.SendStats] = [:]
    private var pipelines: [UUID: ScreenPipeline] = [:]
    private let globalBlackout = LockBox(false)
    private let projectURL: URL
    private let statsWriter: StatsWriter
    private var saveWork: DispatchWorkItem?
    private var timer: Timer?
    private var cancellables: Set<AnyCancellable> = []

    init() throws {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ParticleMapper", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        projectURL = support.appendingPathComponent("project.json")
        statsWriter = StatsWriter(directory: support)
        gpu = try GPU()
        registry = SourceRegistry(gpu: gpu)
        store = PairingStore(directory: support)
        studioName = Host.current().localizedName ?? "ParticleMapper Studio"
        server = StudioServer(name: studioName, studioId: store.studioId)

        var loaded = (try? Data(contentsOf: projectURL)).flatMap { try? JSONDecoder().decode(Project.self, from: $0) } ?? Project()
        if loaded.screens.isEmpty {
            loaded.screens = [ScreenConfig(name: "Screen 1", sourceId: "pattern:0")]
        }
        project = loaded
        selectedScreenId = loaded.screens.first?.id
        globalBlackout.set(loaded.globalBlackout)

        server.onConnection = { [weak self] c in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.accept(c) } }
        }
        server.start()
        registry.$sources.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.reconcile() } }
        }.store(in: &cancellables)
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        reconcile()
    }

    // MARK: project

    var selectedScreen: ScreenConfig? { project.screens.first { $0.id == selectedScreenId } }

    func binding(for id: UUID) -> ScreenConfig? { project.screens.first { $0.id == id } }

    func update(_ screen: ScreenConfig) {
        guard let i = project.screens.firstIndex(where: { $0.id == screen.id }) else { return }
        var s = screen
        s.width -= s.width % 2   // NV12 needs even sizes
        s.height -= s.height % 2
        project.screens[i] = s
    }

    func addScreen() {
        let n = project.screens.count + 1
        let s = ScreenConfig(name: "Screen \(n)", sourceId: project.screens.last?.sourceId)
        project.screens.append(s)
        selectedScreenId = s.id
    }

    func removeScreen(_ id: UUID) {
        project.screens.removeAll { $0.id == id }
        if selectedScreenId == id { selectedScreenId = project.screens.first?.id }
    }

    var isGlobalBlackout: Bool { project.globalBlackout }

    func setGlobalBlackout(_ on: Bool) {
        project.globalBlackout = on
    }

    private func projectChanged(_ old: Project) {
        globalBlackout.set(project.globalBlackout)
        if old.globalBlackout != project.globalBlackout {
            for c in connections.values { c.sendCommand(["cmd": "blackout", "on": project.globalBlackout]) }
        }
        reconcile()
        scheduleSave()
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let snapshot = project
        let url = projectURL
        let work = DispatchWorkItem {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? enc.encode(snapshot) { try? data.write(to: url, options: .atomic) }
        }
        saveWork = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    // MARK: screens ↔ pipelines ↔ projectors

    /// Brings pipelines, sources and projector assignments in line with the project.
    private func reconcile() {
        let ids = Set(project.screens.map(\.id))
        for (id, p) in pipelines where !ids.contains(id) {
            p.stop()
            pipelines[id] = nil
        }
        var claimed = Set<String>()
        for cfg in project.screens {
            let p: ScreenPipeline
            if let existing = pipelines[cfg.id] {
                p = existing
                if existing.config.get() != cfg { existing.update(cfg) }
            } else {
                p = ScreenPipeline(config: cfg, gpu: gpu, globalBlackout: globalBlackout)
                pipelines[cfg.id] = p
            }
            p.setSource(registry.source(id: cfg.sourceId))
            // One projector shows one screen; the first screen that names it wins.
            var wanted: ReceiverConnection?
            if let rid = cfg.receiverId, !claimed.contains(rid) {
                wanted = connections.values.first { $0.isAuthenticated.get() && $0.identity.get().deviceId == rid }
                claimed.insert(rid)
            }
            for r in p.receivers.get() where r !== wanted { p.detach(r) }
            if let wanted {
                p.attach(wanted)
                wanted.sendCommand(["cmd": "blackout", "on": cfg.blackout || project.globalBlackout])
            }
        }
        rebuildProjectors()
    }

    func pipeline(for id: UUID?) -> ScreenPipeline? { id.flatMap { pipelines[$0] } }

    // MARK: connections

    private func accept(_ c: NWConnection) {
        let r = ReceiverConnection(connection: c, store: store, studioName: studioName)
        r.delegate = self
        connections[r.connectionId] = r
        r.start()
        rebuildProjectors()
    }

    func receiverDidIdentify(_ c: ReceiverConnection) { rebuildProjectors() }

    func receiverNeedsPIN(_ c: ReceiverConnection) {
        #if DEBUG
        // Automated tests only: answer with a fixed PIN (tools/pm_fakereceiver.py --fixed-pin).
        if let testPIN = ProcessInfo.processInfo.environment["PM_TEST_PIN"] {
            c.submitPIN(testPIN) { _ in }
            return
        }
        #endif
        if !pinRequests.contains(c.connectionId) { pinRequests.append(c.connectionId) }
        pinMessage = ""
        rebuildProjectors()
    }

    func receiverDidAuthenticate(_ c: ReceiverConnection) {
        pinRequests.removeAll { $0 == c.connectionId }
        // A projector that has never been assigned goes to the first screen without one.
        let id = c.identity.get().deviceId
        if !project.screens.contains(where: { $0.receiverId == id }),
           let i = project.screens.firstIndex(where: { $0.receiverId == nil }) {
            project.screens[i].receiverId = id
            let d = c.identity.get()
            if d.displayWidth >= 640, d.displayHeight >= 360 {
                // Match the projector's panel so no scaling happens after Studio.
                project.screens[i].width = min(d.displayWidth, 1920) & ~1
                project.screens[i].height = min(d.displayHeight, 1080) & ~1
            }
        }
        reconcile()
    }

    func receiver(_ c: ReceiverConnection, stats: [String: Any]) {
        receiverStats[c.identity.get().deviceId] = stats
    }

    func receiverRequestedKeyframe(_ c: ReceiverConnection, reason: String) {
        for p in pipelines.values where p.receivers.get().contains(where: { $0 === c }) { p.requestKeyframe() }
    }

    func receiver(_ c: ReceiverConnection, renamed name: String) { rebuildProjectors() }

    func receiverDidClose(_ c: ReceiverConnection, reason: String) {
        connections[c.connectionId] = nil
        pinRequests.removeAll { $0 == c.connectionId }
        for p in pipelines.values { p.detach(c) }
        receiverStats[c.identity.get().deviceId] = nil
        rebuildProjectors()
    }

    func submitPIN(_ pin: String, for connectionId: UUID) {
        guard let c = connections[connectionId] else { return }
        c.submitPIN(pin) { [weak self] ok in
            self?.pinMessage = ok ? "" : "That PIN didn't match. Check the projector and try again."
        }
    }

    func connection(_ id: UUID) -> ReceiverConnection? { connections[id] }

    // MARK: projector actions

    func identify(_ deviceId: String) {
        let label = project.screens.firstIndex { $0.receiverId == deviceId }.map { "\($0 + 1)" } ?? ""
        liveConnection(deviceId)?.sendCommand(["cmd": "identify", "seconds": 5, "label": label])
    }

    func rename(_ deviceId: String, to name: String) {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        store.remember(name: n, deviceId: deviceId)
        if let c = liveConnection(deviceId) {
            c.identity.mutate { $0.name = n }
            c.sendCommand(["cmd": "rename", "name": n])
        }
        rebuildProjectors()
    }

    func forget(_ deviceId: String) {
        store.forget(deviceId: deviceId)
        liveConnection(deviceId)?.close("forgotten by studio")
        for i in project.screens.indices where project.screens[i].receiverId == deviceId { project.screens[i].receiverId = nil }
        rebuildProjectors()
    }

    private func liveConnection(_ deviceId: String) -> ReceiverConnection? {
        connections.values.first { $0.isAuthenticated.get() && $0.identity.get().deviceId == deviceId }
    }

    // MARK: status

    private func tick() {
        serverStatus = server.status.get()
        var ps: [UUID: PipelineStats] = [:]
        for (id, p) in pipelines { ps[id] = p.takeStats() }
        pipelineStats = ps
        for c in connections.values where c.isAuthenticated.get() {
            sendStats[c.identity.get().deviceId] = c.takeSendStats()
        }
        rebuildProjectors()
        statsWriter.write(snapshot())
    }

    /// Everything the stats bar and the projector rows show, as JSON (see StatsWriter).
    private func snapshot() -> [String: Any] {
        let r = { (x: Double) in (x * 10).rounded() / 10 }
        let screens: [[String: Any]] = project.screens.map { sc in
            let st = pipelineStats[sc.id] ?? PipelineStats()
            return ["name": sc.name, "source": sc.sourceId ?? "", "sourceFPS": r(registry.source(id: sc.sourceId)?.measuredFPS ?? 0),
                    "projector": projectors.first { $0.id == sc.receiverId }?.name ?? "",
                    "settings": ["width": sc.width, "height": sc.height, "fps": sc.fps, "bitrateKbps": sc.bitrateKbps,
                                 "maxFramesInFlight": sc.maxUnackedFrames, "rateControl": sc.rateControl ?? "standard", "latencyMode": sc.latencyMode,
                                 "blackout": sc.blackout],
                    "renderFPS": r(st.renderFPS), "encodeFPS": r(st.encodeFPS), "captureToEncodedMs": r(st.encodeMs),
                    "gpuMs": (st.gpuMs * 100).rounded() / 100, "mbps": r(st.kbps / 1000), "keyframesPerSec": st.keyframes, "encoderSkippedPerSec": st.encoderSkipped,
                    "encoder": st.encoderNote]
        }
        let projectors: [[String: Any]] = projectors.map { p in
            ["name": p.name, "model": p.model, "address": p.address, "state": p.state.rawValue, "display": p.display,
             "studio": ["sentFrames": p.send.sentFrames, "held": p.send.heldFrames, "dropped": p.send.droppedFrames,
                        "mbps": r(p.send.kbps / 1000), "ackMs": r(p.send.ackMs), "inFlight": p.send.unacked],
             "receiver": p.stats]
        }
        return ["time": ISO8601DateFormatter().string(from: Date()), "server": serverStatus,
                "globalBlackout": project.globalBlackout, "screens": screens, "projectors": projectors]
    }

    private func rebuildProjectors() {
        var rows: [String: ProjectorRow] = [:]
        let saved = store.contents
        for (deviceId, _) in saved.tokens {
            rows[deviceId] = ProjectorRow(id: deviceId, name: saved.names[deviceId] ?? "Projector",
                                          model: saved.models[deviceId] ?? "", address: "", state: .offline, paired: true,
                                          connectionId: nil, display: "", decoders: "", stats: [:], send: .init())
        }
        for c in connections.values {
            let d = c.identity.get()
            guard !d.deviceId.isEmpty else { continue }
            let state: ProjectorRow.State
            if pinRequests.contains(c.connectionId) { state = .pairing }
            else if !c.isAuthenticated.get() { state = .connecting }
            else if c.isStreaming { state = .streaming }
            else { state = .online }
            let decoders = d.decoders.map { dec -> String in
                let codec = ((dec["codec"] as? String) ?? "?").uppercased()
                let hw = (dec["hardware"] as? Bool) == true ? "HW" : "SW"
                let ll = (dec["lowLatency"] as? Bool) == true ? ", low-latency" : ""
                return "\(codec) \(hw)\(ll) 1080p≤\((dec["fps1080"] as? Int) ?? 0) 2160p≤\((dec["fps2160"] as? Int) ?? 0)"
            }.joined(separator: " · ")
            rows[d.deviceId] = ProjectorRow(id: d.deviceId, name: d.name, model: d.modelLabel, address: d.address, state: state,
                                            paired: saved.tokens[d.deviceId] != nil, connectionId: c.connectionId,
                                            display: d.displayWidth > 0 ? "\(d.displayWidth)×\(d.displayHeight) @ \(String(format: "%.0f", d.refreshHz)) Hz" : "",
                                            decoders: decoders, stats: receiverStats[d.deviceId] ?? [:],
                                            send: sendStats[d.deviceId] ?? .init())
        }
        projectors = rows.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
