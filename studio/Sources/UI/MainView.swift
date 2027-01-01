import SwiftUI

struct MainView: View {
    @EnvironmentObject var model: AppModel
    @State private var maskZoom = PreviewZoom()
    @EnvironmentObject var registry: SourceRegistry

    var body: some View {
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 220, ideal: 250)
        } detail: {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        GeometryReader { geo in
                            let id = model.selectedScreenId.flatMap { model.binding(for: $0)?.id }
                            // While editing, zoom out so handles beyond the frame stay in view.
                            let maskId = model.editingMaskId.flatMap { m in
                                id.flatMap { model.binding(for: $0) }?.masks?.contains { $0.id == m } == true ? m : nil
                            }
                            let editing = id != nil && (model.editingCorners || maskId != nil || model.drawingMask)
                            let masking = id != nil && (maskId != nil || model.drawingMask)
                            let zoom = masking ? maskZoom : PreviewZoom()
                            ZStack {
                                Color.black
                                PreviewView(gpu: model.gpu, pipeline: model.pipeline(for: model.selectedScreenId),
                                            scale: (editing ? CornerPinOverlay.editScale : 1) * zoom.scale, offset: zoom.offset)
                                if model.editingCorners, let id { CornerPinOverlay(screenId: id) }
                                if let id, let cfg = model.binding(for: id) {
                                    if let maskId {
                                        MaskOverlay(screen: Binding(get: { model.binding(for: id) ?? cfg }, set: { model.update($0) }), maskId: maskId, zoom: $maskZoom)
                                            .id(maskId)
                                    } else if model.drawingMask {
                                        MaskDrawOverlay(screen: cfg, zoom: $maskZoom) { points in
                                            model.drawingMask = false
                                            guard let points, var s = model.binding(for: id) else { return }
                                            let m = ScreenMask(name: ScreenMask.nextName(s.masks ?? []), points: points)
                                            s.masks = (s.masks ?? []) + [m]
                                            model.update(s)
                                            model.editingMaskId = m.id
                                        }
                                        .id(id)
                                    }
                                }
                            }
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()
                            .onChange(of: masking) { maskZoom = PreviewZoom() }
                            .onChange(of: id) { maskZoom = PreviewZoom() }
                        }
                        ScreenStatsBar()
                    }
                    Divider()
                    ScrollView {
                        if let id = model.selectedScreenId, model.binding(for: id) != nil {
                            ScreenInspector(screenId: id).padding(14)
                        } else {
                            Text("Select or add a screen").foregroundStyle(.secondary).padding(30)
                        }
                    }
                    .frame(width: 340)
                }
                Divider()
                ProjectorsPanel().frame(height: 230)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Text(model.serverStatus).font(.caption).foregroundStyle(.secondary)
                Button {
                    model.setGlobalBlackout(!model.isGlobalBlackout)
                } label: {
                    Label(model.isGlobalBlackout ? "Blackout ON" : "Blackout", systemImage: model.isGlobalBlackout ? "moon.fill" : "moon")
                }
                .tint(model.isGlobalBlackout ? .red : nil)
                .buttonStyle(.borderedProminent)
                .help("Black out every projector (⇧⌘B)")
            }
        }
        .sheet(isPresented: Binding(get: { !model.pinRequests.isEmpty }, set: { _ in })) {
            if let id = model.pinRequests.first { PINSheet(connectionId: id) }
        }
    }
}

struct Sidebar: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var registry: SourceRegistry

    var body: some View {
        List(selection: $model.selectedScreenId) {
            Section("Screens") {
                ForEach(model.project.screens) { s in
                    HStack {
                        Image(systemName: s.blackout ? "moon.fill" : "rectangle.on.rectangle")
                        VStack(alignment: .leading) {
                            Text(s.name)
                            Text(model.projectors.first { $0.id == s.receiverId }?.name ?? "No projector")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .tag(s.id)
                }
                Button { model.addScreen() } label: { Label("Add screen", systemImage: "plus") }
                    .buttonStyle(.borderless)
            }
            Section("Sources") {
                ForEach(registry.sources, id: \.id) { s in
                    VStack(alignment: .leading) {
                        Text(s.name)
                        Text("\(s.detail) · \(String(format: "%.0f", s.measuredFPS)) fps").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section("Projectors") {
                ForEach(model.projectors) { p in
                    HStack {
                        Circle().fill(color(p.state)).frame(width: 8, height: 8)
                        Text(p.name)
                        Spacer()
                        Text(p.state.rawValue).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if model.projectors.isEmpty {
                    Text("Open ParticleMapper Receiver on a projector on this network.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func color(_ s: ProjectorRow.State) -> Color {
        switch s {
        case .offline: return .gray
        case .pairing: return .yellow
        case .connecting: return .orange
        case .online: return .blue
        case .streaming: return .green
        }
    }
}

struct ScreenStatsBar: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var registry: SourceRegistry

    var body: some View {
        let s = model.selectedScreenId.flatMap { model.pipelineStats[$0] } ?? PipelineStats()
        let src = registry.source(id: model.selectedScreen?.sourceId)
        HStack(spacing: 16) {
            stat("Source", src.map { String(format: "%.0f fps", $0.measuredFPS) } ?? "none")
            stat("Render", String(format: "%.0f fps", s.renderFPS))
            stat("GPU", String(format: "%.2f ms", s.gpuMs))
            stat("Encode", String(format: "%.0f fps", s.encodeFPS))
            stat("Capture→encoded", String(format: "%.1f ms", s.encodeMs))
            stat("Bitrate", String(format: "%.1f Mbit/s", s.kbps / 1000))
            stat("Keyframes", "\(s.keyframes)/s")
            stat("Encoder skipped", "\(s.encoderSkipped)/s")
            Text(s.encoderNote).font(.caption).foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.bar)
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.system(.caption, design: .monospaced))
        }
    }
}

struct ScreenInspector: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var registry: SourceRegistry
    let screenId: UUID

    private var screen: Binding<ScreenConfig> {
        Binding(get: { model.binding(for: screenId) ?? ScreenConfig() }, set: { model.update($0) })
    }

    private static let sizes: [(String, Int, Int)] = [("1280 × 720", 1280, 720), ("1920 × 1080", 1920, 1080),
                                                      ("2560 × 1440", 2560, 1440), ("3840 × 2160 (4K, experimental)", 3840, 2160)]

    var body: some View {
        Form {
            Section("Screen") {
                TextField("Name", text: screen.name)
                Picker("Source", selection: screen.sourceId) {
                    Text("None").tag(String?.none)
                    ForEach(registry.sources, id: \.id) { Text($0.name).tag(String?.some($0.id)) }
                    if let id = screen.wrappedValue.sourceId, registry.source(id: id) == nil {
                        Text("\(id) (missing)").tag(String?.some(id))
                    }
                }
                Picker("Projector", selection: screen.receiverId) {
                    Text("None (preview only)").tag(String?.none)
                    ForEach(model.projectors) { p in Text("\(p.name) – \(p.state.rawValue)").tag(String?.some(p.id)) }
                }
                Toggle("Blackout this screen", isOn: screen.blackout)
            }
            Section("Warp") {
                Toggle("Edit warp (drag the handles on the preview)", isOn: $model.editingCorners)
                Picker("Points", selection: Binding(
                    get: { screen.wrappedValue.mesh?.n ?? 2 },
                    set: { n in
                        let old = screen.wrappedValue.mesh
                        screen.wrappedValue.mesh = n == 2 ? nil : (old.map { $0.isValid ? $0.resampled(to: n) : WarpMesh(n: n) } ?? WarpMesh(n: n))
                        if n != 2 { model.editingCorners = true }
                    })) {
                    Text("Corners only").tag(2)
                    ForEach(WarpMesh.sizes, id: \.self) { Text("\($0) × \($0)").tag($0) }
                }
                HStack {
                    Text(screen.wrappedValue.isCornerPinned || screen.wrappedValue.activeMesh != nil ? "Warped" : "Full screen (no warp)")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reset corners") { screen.wrappedValue.corners = nil }
                        .disabled(screen.wrappedValue.corners == nil)
                    Button("Reset points") { screen.wrappedValue.mesh = screen.wrappedValue.mesh.map { WarpMesh(n: $0.n) } }
                        .disabled(screen.wrappedValue.activeMesh == nil)
                }
            }
            MaskSection(screen: screen)
            Section("Output") {
                Picker("Resolution", selection: Binding(
                    get: { "\(screen.wrappedValue.width)x\(screen.wrappedValue.height)" },
                    set: { v in
                        let parts = v.split(separator: "x").compactMap { Int($0) }
                        if parts.count == 2 { screen.wrappedValue.width = parts[0]; screen.wrappedValue.height = parts[1] }
                    })) {
                    ForEach(Self.sizes, id: \.0) { Text($0.0).tag("\($0.1)x\($0.2)") }
                    let cur = "\(screen.wrappedValue.width)x\(screen.wrappedValue.height)"
                    if !Self.sizes.contains(where: { "\($0.1)x\($0.2)" == cur }) { Text(cur).tag(cur) }
                }
                Picker("Frame rate", selection: screen.fps) {
                    Text("60 fps").tag(60); Text("50 fps").tag(50); Text("30 fps").tag(30)
                }
                LabeledContent("Bitrate") {
                    HStack {
                        Slider(value: Binding(get: { Double(screen.wrappedValue.bitrateKbps) / 1000 },
                                              set: { screen.wrappedValue.bitrateKbps = Int($0.rounded()) * 1000 }), in: 4...80)
                        Text("\(screen.wrappedValue.bitrateKbps / 1000) Mbit/s").monospacedDigit().frame(width: 80, alignment: .trailing)
                    }
                }
                Picker("Fit source", selection: screen.fit) {
                    ForEach(ScreenConfig.Fit.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                }.pickerStyle(.segmented)
                Picker("Flip source vertically", selection: screen.flip) {
                    Text("Auto (Syphon: on)").tag(ScreenConfig.Flip.auto)
                    Text("On").tag(ScreenConfig.Flip.on)
                    Text("Off").tag(ScreenConfig.Flip.off)
                }
            }
            Section("Colour") {
                slider("Brightness", screen.brightness, -0.5...0.5)
                slider("Contrast", screen.contrast, 0.5...1.5)
                slider("Gamma", screen.gamma, 0.5...2.0)
            }
            Section("Timing") {
                Picker("Presentation", selection: screen.latencyMode) {
                    Text("As soon as decoded").tag("asap")
                    Text("Synced (fixed delay)").tag("synced")
                }
                Stepper("Sync delay: \(screen.wrappedValue.targetDelayMs) ms", value: screen.targetDelayMs, in: 20...500, step: 5)
                    .disabled(screen.wrappedValue.latencyMode != "synced")
                Stepper("Projector's own latency: \(screen.wrappedValue.displayLatencyMs) ms", value: screen.displayLatencyMs, in: 0...300, step: 1)
                Stepper("Max frames in flight: \(screen.wrappedValue.maxUnackedFrames)", value: screen.maxUnackedFrames, in: 1...8)
                Picker("Rate control", selection: Binding(get: { screen.wrappedValue.rateControl ?? "standard" },
                                                          set: { screen.wrappedValue.rateControl = $0 })) {
                    Text("Standard (never skips frames)").tag("standard")
                    Text("Low-latency (may skip frames)").tag("lowLatency")
                }
            }
            Section {
                HStack {
                    Button("Identify projector") { if let r = screen.wrappedValue.receiverId { model.identify(r) } }
                        .disabled(screen.wrappedValue.receiverId == nil)
                    Spacer()
                    Button("Delete screen", role: .destructive) { model.removeScreen(screenId) }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func slider(_ label: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        LabeledContent(label) {
            HStack {
                Slider(value: value, in: range)
                Text(String(format: "%.2f", value.wrappedValue)).monospacedDigit().frame(width: 44, alignment: .trailing)
            }
        }
    }
}

struct ProjectorsPanel: View {
    @EnvironmentObject var model: AppModel
    @State private var renaming: ProjectorRow?
    @State private var newName = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Projectors").font(.headline)
                if model.projectors.isEmpty {
                    Text("No projectors yet. Install ParticleMapper Receiver on a projector (docs/SIDELOADING.md) and open it on the same network.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.projectors) { p in row(p) }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .alert("Rename projector", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Rename") { if let r = renaming { model.rename(r.id, to: newName) }; renaming = nil }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }

    private func row(_ p: ProjectorRow) -> some View {
        let lat = p.stats["latencyMs"] as? [String: Any] ?? [:]
        let fps = p.stats["fps"] as? [String: Any] ?? [:]
        let clock = p.stats["clock"] as? [String: Any] ?? [:]
        func num(_ d: [String: Any], _ k: String) -> Double { (d[k] as? Double) ?? Double((d[k] as? Int) ?? 0) }
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(p.name).bold()
                Text(p.model).foregroundStyle(.secondary)
                Text(p.address).font(.caption).foregroundStyle(.secondary)
                Text(p.state.rawValue).font(.caption).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(.quaternary))
                Spacer()
                Button("Identify") { model.identify(p.id) }.disabled(p.connectionId == nil)
                Button("Rename…") { newName = p.name; renaming = p }
                Button("Forget", role: .destructive) { model.forget(p.id) }.disabled(!p.paired)
            }
            if !p.display.isEmpty || !p.decoders.isEmpty {
                Text([p.display, p.decoders].filter { !$0.isEmpty }.joined(separator: "   ·   "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if p.state == .streaming {
                Text(String(format: "render %.0f fps · decode %.0f fps · net %.1f ms · decode %.1f ms · end-to-end %.1f ms (max %.1f) · rtt %.1f ms · ack %.1f ms · sent %.1f Mbit/s · held %d · dropped studio %d / projector %.0f · late %.0f · queue %.0f · %@",
                            num(fps, "render"), num(fps, "decode"), num(lat, "network"), num(lat, "decode"),
                            num(lat, "endToEnd"), num(lat, "endToEndMax"), num(clock, "rttUs") / 1000, p.send.ackMs,
                            p.send.kbps / 1000, p.send.heldFrames, p.send.droppedFrames, num(p.stats, "dropped"), num(p.stats, "late"),
                            num(p.stats, "queue"), (p.stats["decoder"] as? String) ?? ""))
                    .font(.system(.caption, design: .monospaced))
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(.quinary))
    }
}

struct PINSheet: View {
    @EnvironmentObject var model: AppModel
    let connectionId: UUID
    @State private var pin = ""

    var body: some View {
        let name = model.connection(connectionId)?.identity.get().name ?? "Projector"
        VStack(alignment: .leading, spacing: 12) {
            Text("Pair with \(name)").font(.title2).bold()
            Text("Enter the 6-digit PIN shown on the projector.").foregroundStyle(.secondary)
            TextField("PIN", text: $pin)
                .font(.system(size: 28, design: .monospaced))
                .textFieldStyle(.roundedBorder)
                .onSubmit(pair)
            if !model.pinMessage.isEmpty { Text(model.pinMessage).foregroundStyle(.red) }
            HStack {
                Button("Not now") {
                    model.connection(connectionId)?.close("pairing declined")
                    model.pinRequests.removeAll { $0 == connectionId }
                }
                Spacer()
                Button("Pair", action: pair).keyboardShortcut(.defaultAction).disabled(pin.filter(\.isNumber).count != 6)
            }
        }
        .padding(24)
        .frame(width: 380)
    }

    private func pair() {
        model.submitPIN(pin, for: connectionId)
        pin = ""
    }
}

/// Draggable warp handles over the preview: four corners (yellow) and, when the screen has a
/// mesh, its intermediate points (cyan). The preview shows the screen aspect-fit, so the
/// handles sit on that fitted rectangle; dragging one writes the screen's corners (normalised).
struct CornerPinOverlay: View {
    @EnvironmentObject var model: AppModel
    let screenId: UUID
    private static let labels = ["TL", "TR", "BR", "BL"]
    /// Share of the pane the preview takes while editing; the rest is room around the frame.
    static let editScale = 0.7

    var body: some View {
        GeometryReader { geo in
            let cfg = model.binding(for: screenId) ?? ScreenConfig()
            let rect = Self.frameRect(aspect: Double(cfg.width) / Double(max(cfg.height, 1)), pane: geo.size)
            let k = (cfg.corners?.count == 8 ? cfg.corners : nil) ?? ScreenConfig.defaultCorners
            let pts = (0..<4).map { CGPoint(x: rect.minX + k[$0 * 2] * rect.width, y: rect.minY + k[$0 * 2 + 1] * rect.height) }
            ZStack {
                // The projector's frame: anything outside it is not projected.
                Path(rect).stroke(Color.white.opacity(0.5), lineWidth: 1)
                Path { p in p.addLines(pts); p.closeSubpath() }
                    .stroke(Color.yellow, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                if let mesh = cfg.mesh, mesh.isValid, let pin = CornerPin(k) {
                    meshLines(mesh, pin, rect).stroke(Color.cyan.opacity(0.7), lineWidth: 1)
                    ForEach((0..<mesh.n * mesh.n).filter { !mesh.isCorner($0) }, id: \.self) { i in
                        Circle().fill(Color.cyan.opacity(0.85)).frame(width: 14, height: 14)
                            .padding(5).contentShape(Circle())
                            .position(Self.reachable(Self.place(pin.map(mesh.point(i)), rect), in: geo.size))
                            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("cornerpin")).onChanged { g in
                                guard var s = model.binding(for: screenId), s.mesh?.n == mesh.n,
                                      let p = pin.unmap((g.location.x - rect.minX) / max(rect.width, 1),
                                                        (g.location.y - rect.minY) / max(rect.height, 1)) else { return }
                                s.mesh?.move(i, to: p)
                                model.update(s)
                            })
                    }
                }
                ForEach(0..<4, id: \.self) { i in
                    ZStack {
                        Circle().fill(Color.yellow.opacity(0.85)).frame(width: 22, height: 22)
                        Text(Self.labels[i]).font(.system(size: 8, weight: .bold)).foregroundStyle(.black)
                    }
                    .position(Self.reachable(pts[i], in: geo.size))
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("cornerpin")).onChanged { g in
                        var c = k
                        c[i * 2] = min(max((g.location.x - rect.minX) / max(rect.width, 1), -0.5), 1.5)
                        c[i * 2 + 1] = min(max((g.location.y - rect.minY) / max(rect.height, 1), -0.5), 1.5)
                        var s = cfg
                        s.corners = c
                        model.update(s)
                    })
                }
            }
        }
        .coordinateSpace(name: "cornerpin")
    }

    /// Where the frame sits in the pane while editing.
    static func frameRect(aspect: Double, pane: CGSize) -> CGRect {
        let inner = CGSize(width: pane.width * editScale, height: pane.height * editScale)
        return fitted(aspect: aspect, in: inner)
            .offsetBy(dx: (pane.width - inner.width) / 2, dy: (pane.height - inner.height) / 2)
    }

    /// A handle beyond the pane is drawn at its edge, so it can always be grabbed.
    static func reachable(_ p: CGPoint, in pane: CGSize) -> CGPoint {
        let m = 14.0
        guard p.x.isFinite, p.y.isFinite else { return CGPoint(x: pane.width / 2, y: pane.height / 2) }
        return CGPoint(x: max(m, min(p.x, pane.width - m)), y: max(m, min(p.y, pane.height - m)))
    }

    static func place(_ p: SIMD2<Double>, _ r: CGRect) -> CGPoint {
        CGPoint(x: r.minX + p.x * r.width, y: r.minY + p.y * r.height)
    }

    private func meshLines(_ mesh: WarpMesh, _ pin: CornerPin, _ rect: CGRect) -> Path {
        Path { path in
            let steps = (mesh.n - 1) * 8
            for line in 0..<mesh.n {
                let fixed = Double(line) / Double(mesh.n - 1)
                let along = (0...steps).map { Double($0) / Double(steps) }
                path.addLines(along.map { Self.place(pin.map(mesh.evaluate($0, fixed)), rect) })
                path.addLines(along.map { Self.place(pin.map(mesh.evaluate(fixed, $0)), rect) })
            }
        }
    }

    static func fitted(aspect: Double, in size: CGSize) -> CGRect {
        let va = size.width / max(size.height, 1)
        if aspect > va {
            let h = size.width / aspect
            return CGRect(x: 0, y: (size.height - h) / 2, width: size.width, height: h)
        }
        let w = size.height * aspect
        return CGRect(x: (size.width - w) / 2, y: 0, width: w, height: size.height)
    }
}
