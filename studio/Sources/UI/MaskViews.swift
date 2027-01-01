import SwiftUI

/// Inspector section: a screen's masks.
struct MaskSection: View {
    @EnvironmentObject var model: AppModel
    @Binding var screen: ScreenConfig

    private var masks: [ScreenMask] { screen.masks ?? [] }

    var body: some View {
        Section("Masks") {
            HStack {
                Button("Add rectangle") { add(.rectangle(name: nextName)) }
                Button("Add circle") { add(.circle(name: nextName, aspect: Double(screen.width) / Double(max(screen.height, 1)))) }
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
                    Text("Drag red points to shape it, the middle handle to move it. Click + to add a point; right-click a point to remove it.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var nextName: String {
        var n = masks.count + 1
        while masks.contains(where: { $0.name == "Mask \(n)" }) { n += 1 }
        return "Mask \(n)"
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

/// Handles of one mask over the preview; the screen's other masks are outlined faintly.
struct MaskOverlay: View {
    @EnvironmentObject var model: AppModel
    let screenId: UUID
    let maskId: UUID

    var body: some View {
        GeometryReader { geo in
            let cfg = model.binding(for: screenId) ?? ScreenConfig()
            let rect = CornerPinOverlay.frameRect(aspect: Double(cfg.width) / Double(max(cfg.height, 1)), pane: geo.size)
            ZStack {
                Path(rect).stroke(Color.white.opacity(0.5), lineWidth: 1)
                ForEach((cfg.masks ?? []).filter { $0.id != maskId && $0.isValid }) { m in
                    outline(m, rect).stroke(Color.red.opacity(0.4), lineWidth: 1)
                }
                if let m = cfg.masks?.first(where: { $0.id == maskId }), m.isValid {
                    outline(m, rect).stroke(Color.red, lineWidth: 1.5)
                    if m.points.count < ScreenMask.maxPoints {
                        ForEach(m.points.indices, id: \.self) { i in
                            Image(systemName: "plus.circle.fill").font(.system(size: 12))
                                .foregroundStyle(.black, .white.opacity(0.85))
                                .contentShape(Circle())
                                .position(at(m.midpoint(after: i), rect, geo.size))
                                .onTapGesture { edit { $0.insertPoint(after: i) } }
                        }
                    }
                    Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                        .font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                        .padding(6).background(Circle().fill(Color.red.opacity(0.8))).contentShape(Circle())
                        .position(at(m.center, rect, geo.size))
                        .gesture(drag(rect) { p in edit { $0.moveCenter(to: p) } })
                    ForEach(m.points.indices, id: \.self) { i in
                        Circle().fill(Color.red).overlay(Circle().stroke(.white, lineWidth: 1.5)).frame(width: 16, height: 16)
                            .padding(4).contentShape(Circle())
                            .contextMenu { Button("Remove point") { edit { $0.removePoint(i) } }.disabled(m.points.count <= 3) }
                            .position(at(m.points[i], rect, geo.size))
                            .gesture(drag(rect) { p in edit { $0.movePoint(i, to: p) } })
                    }
                }
            }
        }
        .coordinateSpace(name: "mask")
    }

    private func at(_ p: SIMD2<Double>, _ rect: CGRect, _ pane: CGSize) -> CGPoint {
        CornerPinOverlay.reachable(CornerPinOverlay.place(p, rect), in: pane)
    }

    private func outline(_ m: ScreenMask, _ rect: CGRect) -> Path {
        Path { p in p.addLines(m.outline.map { CornerPinOverlay.place($0, rect) }); p.closeSubpath() }
    }

    private func drag(_ rect: CGRect, _ move: @escaping (SIMD2<Double>) -> Void) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named("mask")).onChanged { g in
            move(SIMD2((g.location.x - rect.minX) / max(rect.width, 1), (g.location.y - rect.minY) / max(rect.height, 1)))
        }
    }

    private func edit(_ change: (inout ScreenMask) -> Void) {
        guard var s = model.binding(for: screenId), let i = s.masks?.firstIndex(where: { $0.id == maskId }) else { return }
        change(&s.masks![i])
        model.update(s)
    }
}
