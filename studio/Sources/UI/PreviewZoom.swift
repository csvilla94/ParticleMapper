import AppKit
import SwiftUI

/// How far the preview is zoomed in while editing masks. It changes only what Studio's window
/// shows, never what is sent to the projector.
struct PreviewZoom: Equatable {
    static let maxScale = 16.0
    private(set) var scale = 1.0
    /// Shift of the picture, as a share of the pane.
    private(set) var offset = CGPoint.zero

    var isZoomed: Bool { scale > 1 }

    func apply(_ r: CGRect, pane: CGSize) -> CGRect {
        CGRect(x: pane.width * (0.5 + offset.x) + (r.minX - pane.width / 2) * scale,
               y: pane.height * (0.5 + offset.y) + (r.minY - pane.height / 2) * scale,
               width: r.width * scale, height: r.height * scale)
    }

    /// Zooms so that whatever is under `p` stays under it.
    mutating func zoom(by factor: Double, around p: CGPoint, pane: CGSize) {
        guard factor.isFinite, factor > 0, pane.width > 0, pane.height > 0 else { return }
        let new = min(max(scale * factor, 1), Self.maxScale), k = new / scale
        let x = p.x / pane.width - 0.5, y = p.y / pane.height - 0.5
        offset = CGPoint(x: x - (x - offset.x) * k, y: y - (y - offset.y) * k)
        scale = new
        clamp()
    }

    mutating func pan(dx: Double, dy: Double, pane: CGSize) {
        guard pane.width > 0, pane.height > 0 else { return }
        offset.x += dx / pane.width
        offset.y += dy / pane.height
        clamp()
    }

    /// Far enough to reach points outside the frame; always centred when not zoomed.
    private mutating func clamp() {
        let limit = min(CornerPinOverlay.editScale * scale, 1.4 * (scale - 1))
        offset.x = min(max(offset.x, -limit), limit)
        offset.y = min(max(offset.y, -limit), limit)
    }

    /// Trackpad: pinch zooms, two fingers pan (⌘ zooms). Mouse: the wheel zooms.
    mutating func handle(_ e: NSEvent, at p: CGPoint, pane: CGSize) {
        switch e.type {
        case .magnify: zoom(by: 1 + e.magnification, around: p, pane: pane)
        case .scrollWheel where !e.hasPreciseScrollingDeltas: zoom(by: pow(1.15, max(-4, min(4, e.scrollingDeltaY))), around: p, pane: pane)
        case .scrollWheel where e.modifierFlags.contains(.command): zoom(by: exp(e.scrollingDeltaY * 0.01), around: p, pane: pane)
        case .scrollWheel: pan(dx: e.scrollingDeltaX, dy: e.scrollingDeltaY, pane: pane)
        default: break
        }
    }
}

extension View {
    /// Scroll and pinch input over the whole pane, and − / + / Fit buttons in its corner.
    func previewZoom(_ zoom: Binding<PreviewZoom>, pane: CGSize) -> some View {
        background(ZoomInput(zoom: zoom))
            .overlay(alignment: .bottomTrailing) {
                let center = CGPoint(x: pane.width / 2, y: pane.height / 2)
                HStack {
                    Button { zoom.wrappedValue.zoom(by: 1 / 1.5, around: center, pane: pane) } label: { Image(systemName: "minus.magnifyingglass") }
                        .keyboardShortcut("-", modifiers: .command).disabled(!zoom.wrappedValue.isZoomed).help("Zoom out (⌘−)")
                    Text("\(Int((zoom.wrappedValue.scale * 100).rounded()))%").monospacedDigit().frame(width: 44)
                    Button { zoom.wrappedValue.zoom(by: 1.5, around: center, pane: pane) } label: { Image(systemName: "plus.magnifyingglass") }
                        .keyboardShortcut("=", modifiers: .command).disabled(zoom.wrappedValue.scale >= PreviewZoom.maxScale).help("Zoom in (⌘+)")
                    Button("Fit") { zoom.wrappedValue = PreviewZoom() }
                        .keyboardShortcut("0", modifiers: .command).disabled(!zoom.wrappedValue.isZoomed).help("Show the whole frame (⌘0)")
                }
                .font(.caption).padding(6).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6)).padding(6)
            }
    }
}

/// Catches scroll and pinch over its area. SwiftUI has no scroll-wheel gesture, hence the monitor;
/// clicks and drags are not touched.
private struct ZoomInput: NSViewRepresentable {
    @Binding var zoom: PreviewZoom

    func makeNSView(context: Context) -> Catcher { Catcher() }
    func updateNSView(_ v: Catcher, context: Context) { v.onEvent = { zoom.handle($0, at: $1, pane: $2) } }

    final class Catcher: NSView {
        var onEvent: ((NSEvent, CGPoint, CGSize) -> Void)?
        private var monitor: Any?

        override var isFlipped: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] e in
                guard let self, e.window != nil, e.window === self.window else { return e }
                let p = self.convert(e.locationInWindow, from: nil)
                guard self.bounds.contains(p) else { return e }
                self.onEvent?(e, p, self.bounds.size)
                return nil
            }
        }

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
}
