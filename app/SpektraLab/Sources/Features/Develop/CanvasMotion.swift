//  CanvasMotion.swift — how the canvas moves: its curves and times, written once, and the arithmetic of a moving
//  viewport (2.5.0 DESIGN §13).
//
//  **One value.** Where the picture is on the canvas is its zoom (a multiple of the fit) and its offset, together
//  (`CanvasViewport`); the picture's rect (`CanvasRoom.shown`) is made of it in one place, and the picture and every
//  overlay are laid by that rect. A move (`CanvasMove`) goes from one viewport to another by a closed form of time, so
//  the rect at any moment is a number, not a frame of somebody's animation: `CanvasClock` asks it once a display frame,
//  and a test asks it at any moment it likes.
//
//  **The path.** The zoom runs in its logarithm, so its speed reads the same at every size. The offset is not animated
//  beside it: it is the straight function of the zoom through the move's two ends, which is a zoom about a fixed point.
//  Where the end is the anchor's own (nothing clamped), that point is the anchor, and what is under the pointer stays
//  under it at every moment; where the clamp moved the end (a picture back at its fit), the picture still goes there by
//  one steady zoom, never out to a side and back. What the zoom's line does not explain — a pan past an edge, the
//  velocity a hand let go with — is a second curve of the same kind, on the difference.
//
//  Foundation alone, no view: `tools/canvas_motion_selftest.swift` compiles it.

import CoreGraphics
import Foundation

/// The canvas's curves and times. Nothing on the canvas spells its own.
enum CanvasMotion {
    /// A zoom asked for (a key, a double click), and a gesture let go: there in 240 ms.
    static let settle = CanvasCurve(seconds: 0.24)
    /// The picture after a mouse wheel's clicks: home in 180 ms.
    static let chase = CanvasCurve(seconds: 0.18)
    /// Two fingers lifted from a pan on the move: the picture brakes for 200 ms. The system's own momentum is not used.
    static let lift = CanvasCurve(seconds: 0.2)
    /// A pan let go slower than this (points a second) was put down, not thrown: it stays where it is.
    static let throwFrom = 150.0
    /// A sharper part of the picture laid over the one shown (the full render's detail).
    static let detail = 0.12
    /// A new picture of the frame in the place of the last (a develop landed, a decode for a new size).
    static let develop = 0.1
    /// Another frame's picture out of the last one's.
    static let frame = 0.12
    /// The longest any fade is under Reduce Motion, where the curves are cuts.
    static let reduced = 0.1
    /// The zoom's readout: how long it stays after the last change, and its fade.
    static let readoutStays = 1.0
    static let readoutFade = 0.2
    /// A decode is asked for a new size of the canvas this long after the size last changed.
    static let sizeRests = 0.12
    /// The last frame's picture waits this long at most for the next one's pixels.
    static let frameWaits = 1.5

    static func fade(_ seconds: Double, reduce: Bool) -> Double { reduce ? min(seconds, reduced) : seconds }
}

/// A way home that ends: from `x` at the speed it has to 0, at rest there after `seconds` and not a moment later, and never
/// past it. The quartic `(1 − s)³ · (x + s·(3x + v·T))`: it starts as fast as it was going, is off quickly, and brakes.
///
/// It was a spring until 2026-12-23 (the owner: the stop should be more decisive): a zoom to 100 % swung 44 points past and
/// took 0.68 s to be still. Where the speed is more than the way that is left can take, the time is shorter instead.
struct CanvasCurve: Equatable {
    var seconds: Double

    /// The time it takes: all of it, or as long as the speed towards home has a use for. (From home itself a speed goes out
    /// and comes back: what a move turned to another line has across it. A gesture let go is given none, `CanvasLift.homing`.)
    func time(from x: Double, speed v: Double) -> Double { x * v < 0 ? min(seconds, 4 * abs(x / v)) : seconds }

    /// A displacement from the end and its speed, `t` seconds after it was `x` at `v` a second.
    func at(_ t: Double, from x: Double, speed v: Double) -> (x: Double, v: Double) {
        guard t > 0 else { return (x, v) }
        let T = time(from: x, speed: v)
        guard t < T else { return (0, 0) }
        let s = t / T, r = 1 - s, k = 3 * x + v * T
        return (r * r * r * (x + s * k), r * r * (r * k - 3 * (x + s * k)) / T)
    }

    /// How far a speed carries: the way that brakes from it and never pushes.
    func carries(_ v: Double) -> Double { v * seconds / 4 }
}

/// Where the picture is on the canvas: its zoom, a multiple of the fit, and its middle's offset from the canvas's.
struct CanvasViewport: Equatable {
    var zoom: CGFloat = 1
    var offset = CGSize.zero
    static let fit = CanvasViewport()
}

/// The canvas's room: its area and the picture's size at the fit in it.
struct CanvasRoom: Equatable {
    var area: CGSize
    var fit: CGSize

    /// The picture's rect on the canvas: the one source of where the picture is.
    func shown(_ v: CanvasViewport) -> CGRect {
        let w = fit.width * v.zoom, h = fit.height * v.zoom
        return CGRect(x: area.width / 2 + v.offset.width - w / 2, y: area.height / 2 + v.offset.height - h / 2, width: w, height: h)
    }

    /// The one clamp: centred where the picture is smaller than the area, its edges outside where it is larger.
    func clamped(_ o: CGSize, zoom z: CGFloat) -> CGSize {
        let w = fit.width * z, h = fit.height * z
        var o = o
        o.width = w <= area.width + 0.5 ? 0 : min(max(o.width, -(w - area.width) / 2), (w - area.width) / 2)
        o.height = h <= area.height + 0.5 ? 0 : min(max(o.height, -(h - area.height) / 2), (h - area.height) / 2)
        return o
    }

    func clamped(_ v: CanvasViewport) -> CanvasViewport { CanvasViewport(zoom: v.zoom, offset: clamped(v.offset, zoom: v.zoom)) }

    /// The offset that keeps the picture's point under `anchor` where it is when `from` is zoomed to `z`.
    func keeping(_ anchor: CGPoint, from: CanvasViewport, to z: CGFloat) -> CGSize {
        let k = z / max(from.zoom, 0.0001), x = anchor.x - area.width / 2, y = anchor.y - area.height / 2
        return CGSize(width: x - (x - from.offset.width) * k, height: y - (y - from.offset.height) * k)
    }

    /// `from` zoomed to `z` about `anchor`, inside the bounds; the fit, centred, at 1.
    func zoomed(_ from: CanvasViewport, to z: CGFloat, about anchor: CGPoint) -> CanvasViewport {
        z <= 1 ? .fit : clamped(CanvasViewport(zoom: z, offset: keeping(anchor, from: from, to: z)))
    }
}

/// How fast a viewport moves: the zoom's logarithm and the offset, a second.
struct CanvasVelocity: Equatable {
    var zoom: Double = 0
    var offset = CGSize.zero
    static let still = CanvasVelocity()
}

/// One move of the viewport, from where it was at the speed it had to `to`: its place at any moment.
struct CanvasMove {
    let from: CanvasViewport
    let to: CanvasViewport
    let curve: CanvasCurve
    private let velocity: CanvasVelocity
    /// The offset as a straight function of the zoom, through `to`: `to.offset + slope · (z − to.zoom)`.
    private let slope: CGSize
    /// What the line does not explain at the start, and how fast that moves.
    private let rest: CGSize, restSpeed: CGSize

    init(from: CanvasViewport, to: CanvasViewport, curve: CanvasCurve, velocity: CanvasVelocity = .still, about anchor: CGPoint, in room: CanvasRoom) {
        self.from = from; self.to = to; self.curve = curve; self.velocity = velocity
        let dz = from.zoom - to.zoom
        if abs(log(from.zoom / to.zoom)) > 1e-4 {
            slope = CGSize(width: (from.offset.width - to.offset.width) / dz, height: (from.offset.height - to.offset.height) / dz)
            rest = .zero
        } else {
            // No zoom to go: what is left of one (a pinch's speed) turns about the fingers.
            let z = max(to.zoom, 0.0001)
            slope = CGSize(width: -(anchor.x - room.area.width / 2 - to.offset.width) / z, height: -(anchor.y - room.area.height / 2 - to.offset.height) / z)
            rest = CGSize(width: from.offset.width - to.offset.width - slope.width * dz, height: from.offset.height - to.offset.height - slope.height * dz)
        }
        let zs = from.zoom * velocity.zoom
        restSpeed = CGSize(width: velocity.offset.width - slope.width * zs, height: velocity.offset.height - slope.height * zs)
    }

    /// The viewport `t` seconds in, its speed, and whether it is there: at its time, or a twentieth of a point off and slow.
    func at(_ t: Double, fit: CGSize) -> (viewport: CanvasViewport, velocity: CanvasVelocity, done: Bool) {
        let l = curve.at(t, from: log(from.zoom / to.zoom), speed: velocity.zoom)
        let rx = curve.at(t, from: rest.width, speed: restSpeed.width), ry = curve.at(t, from: rest.height, speed: restSpeed.height)
        let z = to.zoom * exp(l.x), dz = z - to.zoom, zs = z * l.v
        let v = CanvasViewport(zoom: z, offset: CGSize(width: to.offset.width + slope.width * dz + rx.x, height: to.offset.height + slope.height * dz + ry.x))
        let speed = CanvasVelocity(zoom: l.v, offset: CGSize(width: slope.width * zs + rx.v, height: slope.height * zs + ry.v))
        let long = max(fit.width, fit.height) * to.zoom
        let toGo = max(abs(l.x) * long, abs(v.offset.width - to.offset.width), abs(v.offset.height - to.offset.height))
        let pace = max(abs(l.v) * long, abs(speed.offset.width), abs(speed.offset.height))
        return (v, speed, (toGo < 0.05 && pace < 3) || t >= curve.seconds)
    }
}

/// Where a gesture let go comes to rest, and the speed it takes there.
enum CanvasLift {
    /// Two fingers lifted from a pan: a throw runs on a little and brakes; anything slower stays. Inside the bounds always:
    /// at an edge, or at the fit, there is no speed left that way.
    static func pan(_ at: CanvasViewport, speed: CGSize, in room: CanvasRoom) -> (to: CanvasViewport, speed: CanvasVelocity) {
        guard hypot(speed.width, speed.height) >= CanvasMotion.throwFrom else { return (room.clamped(at), .still) }
        let far = CGSize(width: at.offset.width + CanvasMotion.lift.carries(speed.width), height: at.offset.height + CanvasMotion.lift.carries(speed.height))
        let to = room.clamped(CanvasViewport(zoom: at.zoom, offset: far))
        return (to, homing(CanvasVelocity(offset: speed), from: at, to: to))
    }

    /// `v` with what of it goes away from `to` taken out: a gesture past a limit turns where it is let go, not further out.
    static func homing(_ v: CanvasVelocity, from: CanvasViewport, to: CanvasViewport) -> CanvasVelocity {
        func home(_ v: Double, _ way: Double) -> Double { v * way > 0 ? v : 0 }
        return CanvasVelocity(zoom: home(v.zoom, log(to.zoom / from.zoom)),
                              offset: CGSize(width: home(v.offset.width, to.offset.width - from.offset.width),
                                             height: home(v.offset.height, to.offset.height - from.offset.height)))
    }
}

/// A gesture's speed as it lets go, from its last moments: a hand that rested before it lifted has none.
struct CanvasTrace {
    private var samples: [(t: Double, v: CanvasViewport)] = []
    static let window = 0.08

    mutating func add(_ v: CanvasViewport, at t: Double) {
        samples.append((t, v))
        samples.removeAll { t - $0.t > Self.window * 2 }
    }
    mutating func clear() { samples = [] }

    func velocity(at now: Double) -> CanvasVelocity {
        guard let last = samples.last, now - last.t < 0.05 else { return .still }
        guard let first = samples.first(where: { last.t - $0.t <= Self.window }), last.t - first.t > 0.004 else { return .still }
        let dt = last.t - first.t
        return CanvasVelocity(zoom: log(max(last.v.zoom, 0.0001) / max(first.v.zoom, 0.0001)) / dt,
                              offset: CGSize(width: (last.v.offset.width - first.v.offset.width) / dt, height: (last.v.offset.height - first.v.offset.height) / dt))
    }
}

#if DEBUG
/// A zoom's path as the display showed it, for the checks: is any of it a jump?
enum CanvasPath {
    /// The fastest `curve` ever goes on the way over `log` of zoom, from rest: its logarithm a second.
    static func peak(_ curve: CanvasCurve, over log: Double) -> Double {
        (0...2000).map { abs(curve.at(Double($0) * 0.0005, from: log, speed: 0).v) }.max() ?? 0
    }

    /// The fastest the picture went between two frames next to each other, with that step and the display's time it took.
    /// `t` is when the display showed `zoom`, by the display: never the moment it was read, nor the clock's own word.
    static func fastest(_ path: [(t: Double, zoom: Double)]) -> (speed: Double, step: Double, gap: Double) {
        zip(path.dropFirst(), path).map { b, a in
            let step = abs(log(b.zoom / a.zoom)), gap = max(b.t - a.t, 1e-6)
            return (step / gap, step, gap)
        }.max { $0.0 < $1.0 } ?? (0, 0, 0)
    }
}
#endif
