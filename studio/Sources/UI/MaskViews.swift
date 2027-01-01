import SwiftUI

/// Inspector section: a screen's masks.
struct MaskSection: View {
    @EnvironmentObject var model: AppModel
    @Binding var screen: ScreenConfig

    private var masks: [ScreenMask] { screen.masks ?? [] }

    var body: some View {
        Section("Masks") {
            HStack {
                Button(model.drawingMask ? "Cancel drawing" : "Draw shape") { model.drawingMask.toggle() }
                Button("Rectangle") { add(.rectangle(name: ScreenMask.nextName(masks))) }
                Button("Circle") { add(.circle(name: ScreenMask.nextName(masks), aspect: Double(screen.width) / Double(max(screen.height, 1)))) }
            }
            .disabled(masks.count >= ScreenMask.maxMasks)
            ForEach(masks) { m in
                HStack {
                    Toggle("", isOn: bind(m, \.enabled)).labelsHidden().help("Turn this mask on or off")
                    Text(m.name)
                    Spacer()
                    Button(model.editingMaskId == m.id ? "Done" : "Edit") {
                        model.editingMaskId = model.editingMaskId == m.id ? nil : m.id
                    }
                    Button(role: .destructive) { remove(m) } label: { Image(systemName: "trash") }
                        .help("Delete this mask")
                }
                if model.editingMaskId == m.id {
                    TextField("Name", text: bind(m, \.name))
                    Picker("Inside the shape", selection: bind(m, \.mode)) {
                        Text("Black out").tag(ScreenMask.Mode.hide)
                        Text("Show only this").tag(ScreenMask.Mode.keep)
                    }
                    Toggle("Rounded", isOn: bind(m, \.smooth))
                    HStack {
                        Text("Soft edge")
                        Slider(value: bind(m, \.feather), in: 0...0.2)
                    }
                    Text("On the preview: drag a point to move it, drag anywhere on the line to pull out a new point, or drag inside the shape to move all of it. Click a point to select it, then Remove point. Pinch or ⌘-scroll to zoom in, scroll to move around.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func add(_ m: ScreenMask) {
        screen.masks = masks + [m]
        model.editingMaskId = m.id
    }

    private func remove(_ m: ScreenMask) {
        if model.editingMaskId == m.id { model.editingMaskId = nil }
        let rest = masks.filter { $0.id != m.id }
        screen.masks = rest.isEmpty ? nil : rest
    }

    private func bind<V>(_ m: ScreenMask, _ key: WritableKeyPath<ScreenMask, V>) -> Binding<V> {
        Binding(get: { (masks.first { $0.id == m.id } ?? m)[keyPath: key] },
                set: { v in
                    guard let i = masks.firstIndex(where: { $0.id == m.id }) else { return }
                    screen.masks?[i][keyPath: key] = v
                })
    }
}

/// What a press on the preview grabs, in order of preference.
enum MaskHit: Equatable {
    case point(Int)
    case edge(Int)      // the outline after point i: a new point is pulled out of it
    case body

    static let pointRadius = 18.0, edgeRadius = 10.0

    static func test(_ m: ScreenMask, at p: CGPoint, frame: CGRect, pane: CGSize, zoomed: Bool = false) -> MaskHit? {
        func near(_ q: CGPoint) -> Double { hypot(q.x - p.x, q.y - p.y) }
        let handles = m.points.map { handlePlace($0, frame, pane, zoomed: zoomed) }
        if let i = handles.indices.min(by: { near(handles[$0]) < near(handles[$1]) }), near(handles[i]) <= pointRadius { return .point(i) }
        let line = m.outline.map { CornerPinOverlay.place($0, frame) }
        let perEdge = line.count / m.points.count
        var best = (distance: Double.infinity, edge: 0)
        for k in line.indices {
            let a = line[k], b = line[(k + 1) % line.count]
            let dx = b.x - a.x, dy = b.y - a.y
            let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / max(dx * dx + dy * dy, 1e-9)))
            let d = near(CGPoint(x: a.x + dx * t, y: a.y + dy * t))
            if d < best.distance { best = (d, k / perEdge) }
        }
        if best.distance <= edgeRadius, m.points.count < ScreenMask.maxPoints { return .edge(best.edge) }
        // Even-odd, as the shader fills it (Path.contains misses when a point is level with p).
        var inside = false
        for k in line.indices {
            let a = line[k], b = line[(k + 1) % line.count]
            if (a.y > p.y) != (b.y > p.y), p.x < a.x + (b.x - a.x) * (p.y - a.y) / (b.y - a.y) { inside.toggle() }
        }
        return inside ? .body : nil
    }
}

private func normalised(_ p: CGPoint, _ frame: CGRect) -> SIMD2<Double> {
    SIMD2((p.x - frame.minX) / max(frame.width, 1), (p.y - frame.minY) / max(frame.height, 1))
}

private func maskFrame(_ cfg: ScreenConfig, _ pane: CGSize, _ zoom: PreviewZoom) -> CGRect {
    zoom.apply(CornerPinOverlay.frameRect(aspect: Double(cfg.width) / Double(max(cfg.height, 1)), pane: pane), pane: pane)
}

/// Handles beyond the pane wait at its edge, except when zoomed in: there they are simply out of view.
private func handlePlace(_ p: SIMD2<Double>, _ frame: CGRect, _ pane: CGSize, zoomed: Bool) -> CGPoint {
    let q = CornerPinOverlay.place(p, frame)
    return zoomed ? q : CornerPinOverlay.reachable(q, in: pane)
}

private struct MaskDot: View {
    var color = Color.red
    var size = 16.0
    var body: some View {
        Circle().fill(color).overlay(Circle().stroke(.white, lineWidth: 1.5)).frame(width: size, height: size).allowsHitTesting(false)
    }
}

/// Edits one mask over the preview; the screen's other masks are outlined faintly. One gesture
/// covers the whole pane and grabs the nearest part, so nothing small has to be hit exactly.
struct MaskOverlay: View {
    @Binding var screen: ScreenConfig
    let maskId: UUID
    @Binding var zoom: PreviewZoom
    @State private var selected: Int?
    @State private var grab: Grab?

    private struct Grab { var hit: MaskHit?; var center: SIMD2<Double>; var moved = false }

    var body: some View {
        GeometryReader { geo in
            let rect = maskFrame(screen, geo.size, zoom)
            ZStack {
                Color.clear
                Path(rect).stroke(Color.white.opacity(0.5), lineWidth: 1)
                ForEach((screen.masks ?? []).filter { $0.id != maskId && $0.isValid }) { m in
                    outline(m, rect).stroke(Color.red.opacity(0.4), lineWidth: 1)
                }
                if let m = mask {
                    outline(m, rect).stroke(Color.red, lineWidth: 2)
                    if m.points.count < ScreenMask.maxPoints {
                        ForEach(m.points.indices, id: \.self) { i in
                            MaskDot(color: .white.opacity(0.6), size: 8).position(at(m.midpoint(after: i), rect, geo.size))
                        }
                    }
                    ForEach(m.points.indices, id: \.self) { i in
                        MaskDot(color: selected == i ? .yellow : .red).position(at(m.points[i], rect, geo.size))
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { change($0, rect, geo.size) }
                .onEnded { _ in grab = nil })
            .previewZoom($zoom, pane: geo.size)
            .overlay(alignment: .top) {
                if let m = mask {
                    HStack {
                        Text("Drag a point, or pull a new one out of the line")
                        Button("Remove point") {
                            if let i = selected { edit { $0.removePoint(i) } }
                            selected = nil
                        }
                        .disabled(selected == nil || m.points.count <= 3)
                    }
                    .font(.caption).padding(6).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6)).padding(6)
                }
            }
        }
    }

    private var mask: ScreenMask? { screen.masks?.first { $0.id == maskId && $0.isValid } }

    private func change(_ g: DragGesture.Value, _ rect: CGRect, _ pane: CGSize) {
        guard let m = mask else { return }
        if grab == nil {
            var hit = MaskHit.test(m, at: g.startLocation, frame: rect, pane: pane, zoomed: zoom.isZoomed)
            if case .edge(let i) = hit {
                edit { $0.insertPoint(at: normalised(g.startLocation, rect), after: i) }
                hit = .point(i + 1)
            }
            if case .point(let i) = hit { selected = i } else { selected = nil }
            grab = Grab(hit: hit, center: m.center)
        }
        guard var now = grab else { return }
        // A click only selects; the point must not jump to the pointer.
        if !now.moved {
            guard hypot(g.translation.width, g.translation.height) > 2 else { return }
            now.moved = true
            grab = now
        }
        switch now.hit {
        case .point(let i): edit { $0.movePoint(i, to: normalised(g.location, rect)) }
        case .body: edit { $0.moveCenter(to: now.center + normalised(g.location, rect) - normalised(g.startLocation, rect)) }
        case .edge, nil: break
        }
    }

    private func at(_ p: SIMD2<Double>, _ rect: CGRect, _ pane: CGSize) -> CGPoint {
        handlePlace(p, rect, pane, zoomed: zoom.isZoomed)
    }

    private func outline(_ m: ScreenMask, _ rect: CGRect) -> Path {
        Path { p in p.addLines(m.outline.map { CornerPinOverlay.place($0, rect) }); p.closeSubpath() }
    }

    private func edit(_ change: (inout ScreenMask) -> Void) {
        guard let i = screen.masks?.firstIndex(where: { $0.id == maskId }) else { return }
        change(&screen.masks![i])
    }
}

/// Draws a new outline point by point. Clicking the first point again (or Finish) closes it.
struct MaskDrawOverlay: View {
    let screen: ScreenConfig
    @Binding var zoom: PreviewZoom
    /// The finished outline, or nil when cancelled.
    let done: ([SIMD2<Double>]?) -> Void
    @State private var points: [SIMD2<Double>] = []
    @State private var pointer: CGPoint?

    var body: some View {
        GeometryReader { geo in
            let rect = maskFrame(screen, geo.size, zoom)
            let placed = points.map { CornerPinOverlay.place($0, rect) }
            ZStack {
                Color.clear
                Path(rect).stroke(Color.white.opacity(0.5), lineWidth: 1)
                Path { $0.addLines(placed + (points.isEmpty ? [] : [pointer].compactMap { $0 })) }.stroke(Color.red, lineWidth: 2)
                ForEach(placed.indices, id: \.self) { i in
                    MaskDot(color: i == 0 && points.count >= 3 ? .green : .red).position(placed[i])
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover(coordinateSpace: .local) { phase in
                if case .active(let p) = phase { pointer = p } else { pointer = nil }
            }
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local).onEnded { g in
                if points.count >= 3, let first = placed.first, hypot(first.x - g.location.x, first.y - g.location.y) <= MaskHit.pointRadius {
                    done(points)
                } else {
                    points.append(normalised(g.location, rect))
                    if points.count == ScreenMask.maxPoints { done(points) }
                }
            })
            .previewZoom($zoom, pane: geo.size)
            .overlay(alignment: .top) {
                HStack {
                    Text(points.count < 3 ? "Click around the area to outline it" : "Click the green point to close the shape")
                    Button("Undo point") { points.removeLast() }.disabled(points.isEmpty)
                    Button("Finish") { done(points) }.disabled(points.count < 3)
                    Button("Cancel") { done(nil) }
                }
                .font(.caption).padding(6).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6)).padding(6)
            }
        }
    }
}
