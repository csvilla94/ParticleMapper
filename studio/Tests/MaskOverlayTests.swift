import AppKit
import SwiftUI
import XCTest

/// Drives the real mask overlays with synthetic mouse events in an off-screen window.
@MainActor
final class MaskOverlayTests: XCTestCase {
    private final class Box: ObservableObject {
        @Published var screen = ScreenConfig()
        var drawn: [SIMD2<Double>]?
    }
    private struct EditHost: View {
        @ObservedObject var box: Box
        let id: UUID
        var body: some View { MaskOverlay(screen: $box.screen, maskId: id) }
    }
    private let pane = CGSize(width: 1000, height: 600)
    private var window: NSWindow!
    private var frame: CGRect { CornerPinOverlay.frameRect(aspect: 16.0 / 9, pane: pane) }

    private func show<V: View>(_ v: V) {
        _ = NSApplication.shared
        window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: pane.width, height: pane.height), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: v.frame(width: pane.width, height: pane.height))
        window.orderBack(nil)
        spin()
    }
    override func tearDown() async throws { await MainActor.run { window?.close(); window = nil } }

    private func spin() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    private func at(_ x: Double, _ y: Double) -> CGPoint { CornerPinOverlay.place(SIMD2(x, y), frame) }

    private func mouse(_ type: NSEvent.EventType, _ p: CGPoint) {
        window.sendEvent(NSEvent.mouseEvent(with: type, location: NSPoint(x: p.x, y: pane.height - p.y), modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
        spin()
    }
    private func drag(_ a: CGPoint, _ b: CGPoint) {
        mouse(.leftMouseDown, a)
        for k in 1...4 { let t = Double(k) / 4; mouse(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)) }
        mouse(.leftMouseUp, b)
    }

    func testReshapeWithTheMouse() {
        let box = Box(), m = ScreenMask.rectangle(name: "m")
        box.screen.masks = [m]
        show(EditHost(box: box, id: m.id))
        func pts() -> [SIMD2<Double>] { box.screen.masks![0].points }

        // Grabbing a little beside a point still moves it.
        let corner = at(0.35, 0.35)
        drag(CGPoint(x: corner.x - 8, y: corner.y - 8), at(0.1, 0.2))
        XCTAssertEqual(pts().count, 4)
        XCTAssertLessThan(simd_distance(pts()[0], SIMD2(0.1, 0.2)), 0.01)

        // Pulling the right edge makes a new point there.
        drag(at(0.65, 0.5), at(0.9, 0.5))
        XCTAssertEqual(pts().count, 5)
        XCTAssertLessThan(simd_distance(pts()[2], SIMD2(0.9, 0.5)), 0.01)

        // Dragging inside moves everything by the same amount; a click moves nothing.
        let before = pts()
        drag(at(0.5, 0.5), at(0.55, 0.6))
        for (a, b) in zip(before, pts()) { XCTAssertLessThan(simd_distance(b - a, SIMD2(0.05, 0.1)), 0.01) }
        let still = pts()
        let p = at(still[1].x, still[1].y)
        mouse(.leftMouseDown, CGPoint(x: p.x + 6, y: p.y)); mouse(.leftMouseUp, CGPoint(x: p.x + 6, y: p.y))
        XCTAssertEqual(pts(), still)
        // A press away from the shape does nothing.
        drag(at(0.02, 0.98), at(0.3, 0.9))
        XCTAssertEqual(pts(), still)
    }

    func testDrawWithTheMouse() {
        let box = Box()
        show(MaskDrawOverlay(screen: box.screen) { box.drawn = $0 })
        let shape: [SIMD2<Double>] = [SIMD2(0.2, 0.2), SIMD2(0.7, 0.3), SIMD2(0.8, 0.8), SIMD2(0.5, 0.5), SIMD2(0.2, 0.9)]
        for s in shape + [shape[0]] {
            XCTAssertNil(box.drawn)
            mouse(.leftMouseDown, at(s.x, s.y)); mouse(.leftMouseUp, at(s.x, s.y))
        }
        XCTAssertEqual(box.drawn?.count, 5)
        for (a, b) in zip(box.drawn ?? [], shape) { XCTAssertLessThan(simd_distance(a, b), 0.005) }
    }

    func testHitOnRoundedOutline() {
        let c = ScreenMask.circle(name: "c", aspect: 16.0 / 9)
        for i in c.points.indices {
            let q = c.midpoint(after: i)
            XCTAssertEqual(MaskHit.test(c, at: at(q.x, q.y), frame: frame, pane: pane), .edge(i))
        }
        XCTAssertEqual(MaskHit.test(c, at: at(0.5, 0.5), frame: frame, pane: pane), .body)
    }
}
