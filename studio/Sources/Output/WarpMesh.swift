import Foundation
import simd

/// Intermediate warp points between a screen's corners: an n × n grid, row by row from the top
/// left, as [x0, y0, x1, y1, …] in the unit square *before* the corner-pin. Moving a corner
/// therefore carries the whole grid along, and the four corner points themselves never move here.
/// Between points the surface is a Catmull-Rom spline, so edges bend smoothly.
struct WarpMesh: Codable, Equatable {
    static let sizes = [3, 4, 5]
    static let limits = -0.5...1.5
    private(set) var n: Int
    private(set) var points: [Double]

    init(n: Int) {
        self.n = n
        points = (0..<n * n).flatMap { [Double($0 % n) / Double(n - 1), Double($0 / n) / Double(n - 1)] }
    }

    /// A hand-edited or damaged project file must not crash the render thread.
    var isValid: Bool { (2...16).contains(n) && points.count == n * n * 2 && points.allSatisfy(\.isFinite) }
    var isFlat: Bool { self == WarpMesh(n: n) }

    func isCorner(_ i: Int) -> Bool { (i % n == 0 || i % n == n - 1) && (i / n == 0 || i / n == n - 1) }

    func point(_ i: Int) -> SIMD2<Double> { SIMD2(points[i * 2], points[i * 2 + 1]) }

    mutating func move(_ i: Int, to p: SIMD2<Double>) {
        guard !isCorner(i), p.x.isFinite, p.y.isFinite else { return }
        points[i * 2] = min(max(p.x, Self.limits.lowerBound), Self.limits.upperBound)
        points[i * 2 + 1] = min(max(p.y, Self.limits.lowerBound), Self.limits.upperBound)
    }

    /// The same shape sampled onto another grid size.
    func resampled(to m: Int) -> WarpMesh {
        var out = WarpMesh(n: m)
        for i in 0..<m * m where !out.isCorner(i) {
            out.move(i, to: evaluate(Double(i % m) / Double(m - 1), Double(i / m) / Double(m - 1)))
        }
        return out
    }

    /// Where (u, v) of the undistorted picture lands. An untouched grid returns (u, v).
    func evaluate(_ u: Double, _ v: Double) -> SIMD2<Double> {
        let (col, wu) = Self.basis(u, n), (row, wv) = Self.basis(v, n)
        var sum = SIMD2<Double>(0, 0)
        for j in 0..<4 { for i in 0..<4 { sum += control(col + i - 1, row + j - 1) * (wu[i] * wv[j]) } }
        return sum
    }

    /// Grid point, continued in a straight line one step past each edge.
    private func control(_ c: Int, _ r: Int) -> SIMD2<Double> {
        if c < 0 { return control(0, r) * 2 - control(1, r) }
        if c >= n { return control(n - 1, r) * 2 - control(n - 2, r) }
        if r < 0 { return point(c) * 2 - point(n + c) }
        if r >= n { return point((n - 1) * n + c) * 2 - point((n - 2) * n + c) }
        return point(r * n + c)
    }

    private static func basis(_ x: Double, _ n: Int) -> (Int, SIMD4<Double>) {
        let s = min(max(x, 0), 1) * Double(n - 1)
        let cell = min(Int(s), n - 2)
        let t = s - Double(cell), t2 = t * t, t3 = t2 * t
        return (cell, SIMD4(-t3 + 2 * t2 - t, 3 * t3 - 5 * t2 + 2, -3 * t3 + 4 * t2 + t, t3 - t2) * 0.5)
    }

    static let cells = 32

    /// Triangles for the whole picture: fitted rectangle → mesh → corner-pin. Positions stay
    /// homogeneous so the GPU interpolates with correct perspective and clips safely.
    func vertices(dst: SIMD4<Float>, src: SIMD4<Float>, pin: CornerPin) -> [MeshVertex] {
        let side = Self.cells + 1
        var grid: [MeshVertex] = []
        grid.reserveCapacity(side * side)
        for j in 0..<side {
            for i in 0..<side {
                let s = Float(i) / Float(Self.cells), t = Float(j) / Float(Self.cells)
                let p = evaluate(Double(dst.x + (dst.z - dst.x) * s), Double(dst.y + (dst.w - dst.y) * t))
                let h = pin.homogeneous(p)
                // Screen coordinates (y down) → clip space.
                let pos = SIMD4<Float>(Float(h.x * 2 - h.z), Float(h.z - h.y * 2), 0, Float(h.z))
                grid.append(MeshVertex(position: pos, uv: SIMD4(src.x + (src.z - src.x) * s, src.y + (src.w - src.y) * t, 0, 0)))
            }
        }
        var out: [MeshVertex] = []
        out.reserveCapacity(Self.cells * Self.cells * 6)
        for j in 0..<Self.cells {
            for i in 0..<Self.cells {
                let a = j * side + i, b = a + 1, c = a + side, d = c + 1
                for k in [a, b, c, b, d, c] { out.append(grid[k]) }
            }
        }
        return out
    }
}
