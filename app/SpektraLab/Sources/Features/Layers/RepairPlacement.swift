//  RepairPlacement.swift — where a repair and its donor are on the canvas, and what a drag of either makes. Pure: no view,
//  no session (`tools/repair_place_selftest.swift`).
//
//  **S is where a repair is; the view is where it is drawn.** `RepairPlacement` is made anew at every draw and every
//  pointer event from what the canvas hands the stage at that moment (`shown`, the picture's rect; `toS`, that rect → S:
//  `MaskFrame.view`), and holds nothing. What outlives a frame — a stroke being drawn (`RepairDrag.stroke`), a repair or a
//  donor being moved — is in S, so a zoom or a pan under a pressed pointer moves the mark with the picture and never on it,
//  and the next move of the pointer puts it under the pointer again.

import CoreGraphics
import Foundation

struct RepairPlacement {
    let shown: CGRect
    let toS: MaskMatrix
    let source: PixelSize
    private let fromS: MaskMatrix
    let metric: MaskMetric

    init(shown: CGRect, toS: MaskMatrix, source: PixelSize) {
        self.shown = shown; self.toS = toS; self.source = source
        fromS = toS.inverted
        metric = MaskMetric(source: source)
    }

    func toSource(_ q: CGPoint) -> MaskPoint {
        let s = toS.apply(CGPoint(x: (q.x - shown.minX) / max(shown.width, 1e-6), y: (q.y - shown.minY) / max(shown.height, 1e-6)))
        return MaskPoint(Double(s.x), Double(s.y))
    }

    func toView(_ s: MaskPoint) -> CGPoint {
        let n = fromS.apply(CGPoint(x: s.x, y: s.y))
        return CGPoint(x: shown.minX + n.x * shown.width, y: shown.minY + n.y * shown.height)
    }

    /// A point of S moved by a metric offset.
    func moved(_ s: MaskPoint, by d: RepairShift) -> MaskPoint { MaskPoint(s.x + d.dx / metric.ax, s.y + d.dy / metric.ay) }

    /// The metric offset from one point of S to another.
    func offset(from a: MaskPoint, to b: MaskPoint) -> RepairShift { RepairShift((b.x - a.x) * metric.ax, (b.y - a.y) * metric.ay) }

    /// View points per metric unit about `s`: the mean of its two axes, as `RepairPass.Map.radius` takes a radius.
    func viewPerMetric(at s: MaskPoint) -> CGFloat {
        let o = toView(s), ex = toView(moved(s, by: RepairShift(0.01, 0))), ey = toView(moved(s, by: RepairShift(0, 0.01)))
        return (hypot(ex.x - o.x, ex.y - o.y) + hypot(ey.x - o.x, ey.y - o.y)) / 2 / 0.01
    }

    /// A repair's shape as drawn: its points and its radius in view points, moved by `shift` (its donor's shape).
    func shape(_ r: RepairPass.Repair, by shift: RepairShift = RepairShift(0, 0)) -> RepairShape {
        let pts = r.points.map { moved($0, by: shift) }
        return RepairShape(points: pts.map(toView), radius: pts.first.map { viewPerMetric(at: $0) * r.radius } ?? 0)
    }
}

/// A repair's shape, or its donor's, in the view: made for one draw or one hit, never kept.
struct RepairShape {
    var points: [CGPoint]
    var radius: CGFloat

    /// Where its handle is: a spot's centre, the middle of a line's length.
    var anchor: CGPoint {
        guard points.count > 1 else { return points.first ?? .zero }
        var left = zip(points, points.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) } / 2
        for (a, b) in zip(points, points.dropFirst()) {
            let l = hypot(b.x - a.x, b.y - a.y)
            if l >= left, l > 0 { return CGPoint(x: a.x + (b.x - a.x) * left / l, y: a.y + (b.y - a.y) * left / l) }
            left -= l
        }
        return points[points.count - 1]
    }

    /// The distance from `p` to its centre line.
    func distance(_ p: CGPoint) -> CGFloat {
        guard points.count > 1 else { return points.first.map { hypot(p.x - $0.x, p.y - $0.y) } ?? .infinity }
        var best = CGFloat.infinity
        for (a, b) in zip(points, points.dropFirst()) {
            let x = b.x - a.x, y = b.y - a.y, l2 = x * x + y * y
            let t = l2 > 0 ? min(max(((p.x - a.x) * x + (p.y - a.y) * y) / l2, 0), 1) : 0
            best = min(best, hypot(p.x - (a.x + t * x), p.y - (a.y + t * y)))
        }
        return best
    }
}

/// Which half of a repair's pair the pointer is on.
enum RepairGrip: Equatable { case destination, donor }

extension RepairPlacement {
    /// View points round a shape that still take the pointer, and round a handle.
    static let slack: CGFloat = 4, handleReach: CGFloat = 11

    /// The half of the picked repair's pair under `p`: a handle, or — `body` — anywhere inside either shape; of the two
    /// where both are under it, the one whose handle is nearer.
    func grip(_ p: CGPoint, of r: RepairPass.Repair, body: Bool) -> RepairGrip? {
        func reach(_ s: RepairShape) -> CGFloat? {
            let a = s.anchor, h = hypot(p.x - a.x, p.y - a.y)
            return h <= Self.handleReach || (body && s.distance(p) <= s.radius + Self.slack) ? h : nil
        }
        let there = reach(shape(r)), donor = r.shift.flatMap { reach(shape(r, by: $0)) }
        switch (there, donor) {
        case (nil, nil): return nil
        case (_?, nil): return .destination
        case (nil, _?): return .donor
        case (let a?, let b?): return b < a ? .donor : .destination
        }
    }

    /// The repair whose own shape is under `p`, the last made on top.
    func hit(_ p: CGPoint, in layer: RepairLayer) -> UUID? {
        RepairRules.inOrder(layer).last { let s = shape(.init($0)); return s.distance(p) <= s.radius + Self.slack }?.id
    }
}

/// A press on the canvas under way, in S: a stroke being drawn, or one half of a repair's pair being moved.
enum RepairDrag {
    /// Pressed, not moved far enough to be a drag.
    case pressed(at: MaskPoint)
    case stroke([MaskPoint])
    case move(RepairMove)
}

struct RepairMove {
    /// The repair as it was when it was taken.
    var base: any RepairMark
    var grip: RepairGrip
    /// The pointer in S, at the press and now.
    var from: MaskPoint
    var now: MaskPoint

    /// **The repair as the drag leaves it, and whether it may be left there.** Never moved somewhere else than the
    /// pointer has it: where the donor would read outside the picture, or the repair itself would leave it, the drag is
    /// refused there (`allowed` false, drawn so) and a release puts the repair back.
    func result(source: PixelSize, inside: [MaskPoint]?) -> (mark: any RepairMark, allowed: Bool) {
        let m = MaskMetric(source: source)
        let by = RepairShift((now.x - from.x) * m.ax, (now.y - from.y) * m.ay)
        var mark = base
        switch grip {
        case .donor:
            let was = base.shift ?? RepairShift(0, 0)
            let shift = RepairPass.snapped(RepairShift(was.dx + by.dx, was.dy + by.dy), source: source)
            mark.shift = shift
            return (mark, RepairPass.donorFits(.init(mark), shift: shift, source: source, inside: inside))
        case .destination:
            // In S before it is packed: a line's points are held to 0…1 when they are.
            let points = RepairPass.Repair(base).points.map { MaskPoint($0.x + by.dx / m.ax, $0.y + by.dy / m.ay) }
            mark.move(by: by, metric: (m.ax, m.ay))
            let on = points.allSatisfy { (0...1).contains($0.x) && (0...1).contains($0.y) }
            let edges = RepairPass.edges(source: source, inside: inside)
            let seen = points.contains { p in edges.allSatisfy { ($0.normal.x * (p.x * m.ax - $0.at.x) + $0.normal.y * (p.y * m.ay - $0.at.y)) >= 0 } }
            // A donor already refused (the picture cropped since) does not hold its repair where it is.
            let fits = base.shift.map { s in
                RepairPass.donorFits(.init(mark), shift: s, source: source, inside: inside)
                    || !RepairPass.donorFits(.init(base), shift: s, source: source, inside: inside)
            } ?? true
            return (mark, on && seen && fits)
        }
    }
}
