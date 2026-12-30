// canvas_motion_selftest.swift -- the canvas's motion as arithmetic (CanvasMotion.swift, CanvasZoom.swift, CanvasGesture.swift;
// DESIGN 2.5.0 §13): the picture's rect at every sampled moment of a move, the point under the pointer, a move turned back,
// how a move ends, the stops, and what a scroll is and whose.
//
// Each rule is also asked of the way it was not done (`control`), which must fail it: a canvas that hands its overlays the
// end of the move (SwiftUI's own animation, measured 2026-12-22), one that eases the offset beside the zoom, a click
// that starts from rest.
import CoreGraphics
import Foundation

@main enum CanvasMotionSelftest {
    @MainActor static func main() {
        var passed = 0, failed = 0
        func hold(_ ok: Bool, _ message: String) { if ok { passed += 1 } else { failed += 1; print("FAIL: \(message)") } }
        // Only an explicitly covered window can consume a retry. A nil or
        // partly visible state cannot turn an image failure into a skip.
        var visibility = CanvasReadVisibility()
        hold(visibility.next(bits: nil) == .read, "unknown visibility makes no excuse for an unreadable frame")
        hold(visibility.next(bits: 2) == .read && visibility.next(bits: 3) == .read, "at least partially visible")
        hold(visibility.next(bits: 0) == .retry(1), "a fully covered window gets a first retry")
        hold(visibility.next(bits: 2) == .read, "uncovered window resumes at this frame")
        hold(visibility.next(bits: 0) == .retry(2), "mid-zoom occlusion shares the original retry budget")
        hold(visibility.next(bits: 0) == .incomplete && visibility.next(bits: 0) == .incomplete,
             "a persistently covered window yields neither a pass nor an unbounded loop")
        let room = CanvasRoom(area: CGSize(width: 900, height: 700), fit: CGSize(width: 868, height: 579))
        let moments = (0...60).map { Double($0) * 0.01 }
        func apart(_ a: CGRect, _ b: CGRect) -> CGFloat { max(abs(a.minX - b.minX), abs(a.minY - b.minY), abs(a.width - b.width), abs(a.height - b.height)) }

        // The curve: where it starts, that it ends, and its speed the slope of its place.
        for s in [CanvasMotion.settle, CanvasMotion.chase, CanvasMotion.lift] {
            for (x, v) in [(1.0, 0.0), (-2.0, 30.0), (0.0, -12.0)] {
                hold(s.at(0, from: x, speed: v) == (x, v), "a curve starts where it is, as fast as it goes")
                hold(s.at(s.seconds, from: x, speed: v) == (0, 0), "and ends, still, at its time")
                let ok = moments.allSatisfy { t in
                    let d = (s.at(t + 1e-6, from: x, speed: v).x - s.at(t, from: x, speed: v).x) / 1e-6
                    return abs(d - s.at(t, from: x, speed: v).v) < 1e-2
                }
                hold(ok, "its speed is the slope of its place (\(s), \(x), \(v))")
            }
        }
        // How it ends: at home for good within its time, never past it, and with no tail: from the farthest zoom there is, half a
        // point from home with a fifth of its time to go at most. The spring it was (0.3 s, damped 0.85) is the control.
        func spring(_ t: Double, _ x: Double, _ v: Double) -> Double {
            let w = 2 * .pi / 0.3, z = 0.85, d = w * (1 - z * z).squareRoot()
            return exp(-z * w * t) * (x * cos(d * t) + (v + z * w * x) / d * sin(d * t))
        }
        let fine = (0...4000).map { Double($0) * 0.00025 }
        func past(_ at: (Double) -> Double) -> Double { fine.map { -at($0) }.max()! }
        func home(_ at: (Double) -> Double, within: Double) -> Double { fine.last { abs(at($0)) > within } ?? 0 }
        for s in [CanvasMotion.settle, CanvasMotion.chase, CanvasMotion.lift] {
            hold(s.seconds <= 0.25, "a stop is a quarter of a second at most")
            for (x, v) in [(1.0, 0.0), (1, -3), (1, -20), (1, -400), (1, 25), (0.001, -40)] {
                hold(past { s.at($0, from: x, speed: v).x } <= 1e-12, "never past home (\(s.seconds) s from \(x) at \(v))")
                hold(home({ s.at($0, from: x, speed: v).x }, within: 0) <= s.seconds, "and there in its time")
            }
        }
        let far = log(9.146), long = 868 * 9.146, half = 0.5 / long
        let new = home({ CanvasMotion.settle.at($0, from: far, speed: 0).x }, within: half), old = home({ spring($0, far, 0) }, within: half)
        hold(new < 0.24 && past { spring($0, far, 0) } * long > 20 && old > 0.4, "control: the spring it was goes \(past { spring($0, far, 0) } * long) pt past and creeps to \(old) s")
        print(String(format: "  fit to 100 %%, within half a point of home: %.0f ms, the spring it was %.0f", new * 1000, old * 1000))
        hold(abs(CanvasMotion.chase.at(0.15, from: 1, speed: 0).x) < 0.02, "the wheel's picture is home, within a fiftieth, in 150 ms")

        // A zoom about a point nothing clamps, in and out: the point stays, at every moment.
        let start = room.zoomed(.fit, to: 2.6, about: CGPoint(x: 470, y: 330))
        for (from, z, p) in [(start, 5.0, CGPoint(x: 610, y: 260)), (start, 9.0, CGPoint(x: 120, y: 600)), (room.zoomed(start, to: 6, about: CGPoint(x: 500, y: 300)), 3.2, CGPoint(x: 480, y: 380))] {
            let to = room.zoomed(from, to: z, about: p)
            hold(to.offset == room.keeping(p, from: from, to: z), "the case is one the edges do not hold")
            let move = CanvasMove(from: from, to: to, curve: CanvasMotion.settle, about: p, in: room)
            let r0 = room.shown(from), n = CGPoint(x: (p.x - r0.minX) / r0.width, y: (p.y - r0.minY) / r0.height)
            func drift(_ v: CanvasViewport) -> CGFloat { let r = room.shown(v); return hypot(r.minX + n.x * r.width - p.x, r.minY + n.y * r.height - p.y) }
            let worst = moments.map { drift(move.at($0, fit: room.fit).viewport) }.max()!
            hold(worst < 0.5, "the point under the pointer stays under it to \(z)x (worst \(worst) pt)")
            // Control: the zoom and the offset each on a spring of their own, as `withAnimation` moves two values.
            let control = moments.map { t -> CGFloat in
                let k = CanvasMotion.settle.at(t, from: 1, speed: 0).x
                return drift(CanvasViewport(zoom: exp(log(from.zoom) * k + log(to.zoom) * (1 - k)),
                                            offset: CGSize(width: from.offset.width * k + to.offset.width * (1 - k), height: from.offset.height * k + to.offset.height * (1 - k))))
            }.max()!
            hold(control > 0.5, "control: an offset eased beside the zoom lets it go (\(control) pt), so the rule can fail")
            // Control: an overlay handed the end while the picture is on its way.
            let jumped = moments.map { apart(room.shown(move.at($0, fit: room.fit).viewport), room.shown(to)) }.max()!
            hold(jumped > 50, "control: an overlay handed the move's end is \(jumped) pt off its picture")
        }

        // Back to the fit from a corner: one steady zoom, never further from the fit than it was.
        let corner = room.clamped(CanvasViewport(zoom: 6, offset: CGSize(width: 9999, height: -9999)))
        let home = CanvasMove(from: corner, to: .fit, curve: CanvasMotion.settle, about: CGPoint(x: 700, y: 100), in: room)
        let away = moments.map { hypot(home.at($0, fit: room.fit).viewport.offset.width, home.at($0, fit: room.fit).viewport.offset.height) }
        hold(zip(away.dropFirst(), away).allSatisfy { $0 <= $1 + 0.02 * away[0] }, "a zoom home goes home, not out to a side")
        hold(home.at(3, fit: room.fit).done && apart(room.shown(home.at(3, fit: room.fit).viewport), room.shown(.fit)) < 0.05, "and gets there")

        // Turned back at any moment: the place and the speed are the move's own.
        let up = CanvasMove(from: .fit, to: room.zoomed(.fit, to: 6, about: CGPoint(x: 600, y: 300)), curve: CanvasMotion.settle, about: CGPoint(x: 600, y: 300), in: room)
        for t in [0.02, 0.07, 0.12, 0.2, 0.3] {
            let a = up.at(t, fit: room.fit)
            let down = CanvasMove(from: a.viewport, to: .fit, curve: CanvasMotion.settle, velocity: a.velocity, about: CGPoint(x: 200, y: 200), in: room)
            hold(apart(room.shown(down.at(0, fit: room.fit).viewport), room.shown(a.viewport)) < 1e-6, "turned at \(t) s it is where it was")
            let e = 1e-4, before = up.at(t - e, fit: room.fit).viewport, after = down.at(e, fit: room.fit).viewport
            let v0 = (log(a.viewport.zoom) - log(before.zoom)) / e, v1 = (log(after.zoom) - log(a.viewport.zoom)) / e
            let o0 = (a.viewport.offset.width - before.offset.width) / e, o1 = (after.offset.width - a.viewport.offset.width) / e
            hold(abs(v0 - v1) < 0.3 && abs(o0 - o1) < 80, "and goes on as fast as it went (zoom \(v0) → \(v1), offset \(o0) → \(o1))")
            let rest = CanvasMove(from: a.viewport, to: .fit, curve: CanvasMotion.settle, about: CGPoint(x: 200, y: 200), in: room)
            let v2 = (log(rest.at(e, fit: room.fit).viewport.zoom) - log(a.viewport.zoom)) / e
            if t < 0.15 { hold(abs(v0 - v2) > 1, "control: started from rest it stops dead (\(v0) → \(v2))") }
        }

        // A wheel spun: a click every 40 ms, each a new target from where it is as fast as it goes.
        func spin(carry: Bool) -> [Double] {
            var at = start, speed = CanvasVelocity.still, target = start.zoom, out: [Double] = []
            let p = CGPoint(x: 520, y: 390)
            for _ in 0..<8 {
                target *= exp(24 * 0.006)
                let m = CanvasMove(from: at, to: room.zoomed(at, to: target, about: p), curve: CanvasMotion.chase, velocity: carry ? speed : .still, about: p, in: room)
                for k in 1...5 { out.append(log(m.at(Double(k) * 0.008, fit: room.fit).viewport.zoom)) }
                let r = m.at(0.04, fit: room.fit); at = r.viewport; speed = r.velocity
            }
            return out
        }
        func jerk(_ l: [Double]) -> Double { let d = zip(l.dropFirst(), l).map { $0 - $1 }; let run = Array(d.dropFirst(10)); return (run.max()! - run.min()!) / (run.reduce(0, +) / Double(run.count)) }
        let smooth = jerk(spin(carry: true)), stutter = jerk(spin(carry: false))
        hold(smooth < 0.45, "a spun wheel is one zoom: its steps vary by \(smooth) of their mean")
        hold(stutter > smooth * 1.5, "control: each click from rest stutters (\(stutter))")

        // The clock: two moves asked inside one display frame (a scroll's .began and .changed) are one move from here.
        CanvasClock.byHand = true
        for before in [0.0, 50.0] {
            let clock = CanvasClock()
            if before > 0 {     // a clock that has moved already, and come home
                clock.go(to: room.zoomed(.fit, to: 2, about: .zero), CanvasMotion.chase, about: .zero, in: room)
                clock.tick(at: before); clock.tick(at: before + 5)
            }
            let from = clock.now.zoom, p = CGPoint(x: 520, y: 390)
            clock.go(to: room.zoomed(clock.now, to: from * 1.2, about: p), CanvasMotion.chase, about: p, in: room)
            clock.go(to: room.zoomed(clock.now, to: from * 1.4, about: p), CanvasMotion.chase, about: p, in: room)
            clock.tick(at: 100)
            hold(clock.moving && abs(clock.now.zoom - from) < 0.01, "asked twice before a frame, a move starts where it is (\(from) → \(clock.now.zoom), moving \(clock.moving))")
            clock.tick(at: 100.03)
            hold(clock.moving && clock.now.zoom > from && clock.now.zoom < from * 1.4, "and is on its way at the next (\(clock.now.zoom))")
            clock.tick(at: 105)
            hold(!clock.moving && abs(clock.now.zoom - from * 1.4) < 1e-6, "and lands")
        }

        // Turned back with the display's frames missed at any moment round it, by the display's own times: never faster than
        // the spring goes, and where the move is at that time.
        let own = 9.146, bar = CanvasPath.peak(CanvasMotion.settle, over: log(own)), mid = CGPoint(x: 450, y: 350)
        typealias Path = [(t: Double, zoom: Double)]
        /// `after`: each frame as the display shows it. `before`: read by a link called ahead of the canvas's, the frame before
        /// under this one's time, as the in-app row read it until 2026-12-23.
        func turned(at n: Int, missing: Range<Int>, back: Bool = true) -> (after: Path, before: Path) {
            let clock = CanvasClock(), far = room.zoomed(.fit, to: own, about: mid)
            var after: Path = [], before: Path = []
            clock.go(to: far, CanvasMotion.settle, about: mid, in: room)
            for k in 0..<90 {
                if back, k == n { clock.go(to: .fit, CanvasMotion.settle, about: mid, in: room) }
                guard !missing.contains(k) else { continue }
                let t = 200 + Double(k) / 120
                before.append((t, clock.now.zoom))
                clock.tick(at: t)
                after.append((t, clock.now.zoom))
            }
            return (after, before)
        }
        /// The row as it was: over two frames, against the same in a whole zoom.
        func overTwo(_ p: Path) -> Double { zip(p.dropFirst(2), p).map { abs(log($0.zoom / $1.zoom)) / ($0.t - $1.t) }.max() ?? 0 }
        let whole = overTwo(turned(at: 0, missing: 0..<0, back: false).before)
        var worst = 0.0, asWas = 0.0
        for n in 4...16 { for from in (n - 3)...(n + 3) { for many in 0...6 {
            let r = turned(at: n, missing: from..<(from + many))
            worst = max(worst, CanvasPath.fastest(r.after).speed)
            asWas = max(asWas, overTwo(r.before) / whole)
        } } }
        hold(worst <= bar * 1.001, "turned back with frames missed, it goes no faster than its spring (\(worst) of \(bar) a second)")
        print("  turned with frames missed: at most \(worst) of the spring's \(bar) a second; the old row's reading \(asWas) of a whole zoom's")
        hold(asWas > 1.25, "control: read a frame behind its time, the same path is \(asWas) of a whole zoom's speed, over the old row's 1.25")
        // The jumps the row is there for, none of them hidden by the display's time.
        let good = turned(at: 11, missing: 0..<0).after
        let skips = good.enumerated().map { i, p in (t: p.t, zoom: good[min(i < 6 ? i : i + 2, good.count - 1)].zoom) }
        let stalls = good.enumerated().map { i, p in (t: p.t, zoom: good[(5...7).contains(i) ? 5 : i].zoom) }
        let cuts = good.enumerated().map { i, p in (t: p.t, zoom: i < 11 ? p.zoom : 1) }
        for (what, path) in [("skips two frames ahead", skips), ("stands still and catches up", stalls), ("cuts to the end", cuts)] {
            hold(CanvasPath.fastest(path).speed > bar * 1.05, "control: a clock that \(what) is over the bar (\(CanvasPath.fastest(path).speed) of \(bar))")
        }

        // The clamp, and a hand's speed.
        hold(room.clamped(CGSize(width: 50, height: 9), zoom: 1) == .zero, "at the fit the picture is in the middle")
        hold(room.zoomed(start, to: 0.7, about: .zero) == .fit, "nothing rests below the fit")
        var trace = CanvasTrace()
        for k in 0...10 { trace.add(CanvasViewport(zoom: 2, offset: CGSize(width: Double(k) * 4, height: 0)), at: Double(k) * 0.008) }
        hold(abs(trace.velocity(at: 0.081).offset.width - 500) < 1, "a hand let go on the move has its speed")
        hold(trace.velocity(at: 0.2) == .still, "one that rested before it let go has none")

        // Two fingers lifted: a throw runs on a little inside the bounds; a slow one stays; an edge and the fit give nothing.
        let mid2 = CanvasViewport(zoom: 4, offset: CGSize(width: 30, height: -20))
        let thrown = CanvasLift.pan(mid2, speed: CGSize(width: 1500, height: -900), in: room)
        hold(abs(thrown.to.offset.width - 105) < 0.01 && abs(thrown.to.offset.height + 65) < 0.01 && thrown.to.zoom == 4, "a throw at 1500 pt a second runs on 75 pt (\(thrown.to.offset))")
        let run = CanvasMove(from: mid2, to: thrown.to, curve: CanvasMotion.lift, velocity: thrown.speed, about: .zero, in: room)
        let xs = fine.map { run.at($0, fit: room.fit).viewport.offset.width }
        hold(zip(xs.dropFirst(), xs).allSatisfy { $0 >= $1 - 1e-9 } && xs.allSatisfy { $0 <= 105 + 1e-9 } && run.at(0.2, fit: room.fit).done, "it slows from there to rest in 200 ms, never back")
        hold(CanvasLift.pan(mid2, speed: CGSize(width: 90, height: 90), in: room).to == mid2, "let go slowly it stays where it is")
        let rim = room.clamped(CanvasViewport(zoom: 4, offset: CGSize(width: 1e5, height: 0)))
        let at = CanvasLift.pan(rim, speed: CGSize(width: 3000, height: 0), in: room)
        hold(at.to == rim && at.speed == .still, "thrown at an edge it does not move")
        hold(CanvasLift.pan(.fit, speed: CGSize(width: 3000, height: 3000), in: room).to == .fit, "nor at the fit")
        hold(CanvasLift.homing(CanvasVelocity(zoom: 2, offset: CGSize(width: 5, height: 5)), from: CanvasViewport(zoom: 11), to: CanvasViewport(zoom: 9, offset: CGSize(width: 4, height: 0)))
             == CanvasVelocity(zoom: 0, offset: CGSize(width: 5, height: 0)), "past a limit only the speed home is kept")

        // Two fingers pan while a zoom is on its way: the zoom goes on as it would, the picture goes with them, lands as far on as
        // they went, and is never off its bounds on the way.
        for (from, to, name) in [(CanvasViewport.fit, room.zoomed(.fit, to: 6, about: mid), "in"), (room.zoomed(.fit, to: 6, about: mid), CanvasViewport.fit, "home")] {
            let alone = CanvasClock(from), panned = CanvasClock(from)
            for c in [alone, panned] { c.go(to: to, CanvasMotion.settle, about: mid, in: room); c.tick(at: 200) }
            var inside = true, same = true, moved = false
            for k in 1...40 {
                let t = 200 + Double(k) * 0.008
                if k <= 10 { panned.carry(CGSize(width: -12, height: 5), in: room) }
                for c in [alone, panned] where c.moving { c.tick(at: t) }
                inside = inside && apart(room.shown(panned.now), room.shown(room.clamped(panned.now))) < 1e-6
                same = same && abs(panned.now.zoom - alone.now.zoom) < 1e-9
                moved = moved || panned.now.offset != alone.now.offset
            }
            let went = CGSize(width: panned.now.offset.width - alone.now.offset.width, height: panned.now.offset.height - alone.now.offset.height)
            hold(inside && same && !panned.moving, "a zoom \(name) panned on its way is the same zoom, inside its bounds, and lands")
            hold(name == "in" ? moved && abs(went.width + 120) < 1e-6 && abs(went.height - 50) < 1e-6 : went == .zero, "panned as far as the fingers went, and at the fit nowhere (\(name): \(went))")
        }

        scrolls(hold)

        // The largest zoom is 200 % of the original's pixels, whatever the fit is.
        for own in [0.3, 0.6, 1, 1.9, 9.1] as [CGFloat] {
            let top = CanvasZoom.top(own: own)
            hold(top == max(1, own * 2), "the largest zoom is 200 % (\(top / own * 100) % at a fit of \(100 / own) %)")
            var z: CGFloat = 1
            for _ in 0..<12 { z = CanvasZoom.next(from: z, up: true, own: own, top: top) }
            hold(abs(z - top) < 1e-9, "and Zoom In ends there (\(z), \(top))")
        }
        // The stops a person can name.
        func walk(_ own: CGFloat, _ top: CGFloat, up: Bool, from: CGFloat) -> [CGFloat] {
            var z = from, out: [CGFloat] = []
            for _ in 0..<12 { let n = CanvasZoom.next(from: z, up: up, own: own, top: top); if n == z { break }; out.append(n); z = n }
            return out
        }
        let percent = { (z: CGFloat) in Int((z / 6 * 100).rounded()) }
        hold(walk(6, 6, up: true, from: 1).map(percent) == [25, 33, 50, 67, 100], "from the fit at 17 %: 25, 33, 50, 67, 100 %")
        hold(walk(6, 6, up: false, from: 6).map(percent) == [67, 50, 33, 25, 17], "and back to the fit")
        hold(walk(3.9, 3.9, up: true, from: 1).map { Int(($0 / 3.9 * 100).rounded()) } == [33, 50, 67, 100], "a stop within 4 % of the fit is not one of its own (25 % at a fit of 25.6 %)")
        hold(walk(1.2, 3, up: true, from: 1) == [1.2, 2.4], "a small picture goes to 200 % where the canvas does")
        hold(walk(0.1, 3, up: true, from: 1) == [3], "one with no stop above its fit goes as far as the canvas does")
        hold(CanvasZoom.next(from: 2.7, up: true, own: 6, top: 6) == 3 && CanvasZoom.next(from: 2.7, up: false, own: 6, top: 6) == 2, "from between two stops, to the next each way")
        hold(CanvasZoom.actual(own: 4) == 4 && CanvasZoom.actual(own: 1.2) == 1.2 && CanvasZoom.actual(own: 0.8) == 1.5, "Actual Size is actual where the canvas is not past it")
        hold(CanvasMotion.fade(0.12, reduce: true) <= 0.1 && CanvasMotion.fade(0.12, reduce: false) == 0.12, "Reduce Motion's fades are short")
        print("canvas motion: \(passed) passed, \(failed) failed, 0 skipped")
        if failed > 0 { exit(1) }
    }

    /// What a scroll is and whose (`ScrollSorter`).
    static func scrolls(_ hold: (Bool, String) -> Void) {
        typealias E = ScrollEvent
        typealias Act = ScrollSorter.Act
        /// The events of one act of a hand, 8 ms apart from `t`, each with whether the pointer is over the picture then.
        func fingers(_ t: Double, _ step: CGSize, _ n: Int = 6, over: (Int) -> Bool, tail: Bool = true) -> [(E, Bool)] {
            var out = [(E(phase: E.began, time: t), over(0))]
            for k in 1...n { out.append((E(phase: E.changed, step: step, time: t + Double(k) * 0.008), over(k))) }
            out.append((E(phase: E.ended, time: t + Double(n + 1) * 0.008), over(n)))
            if tail {
                for k in 0..<n { out.append((E(momentum: k == 0 ? E.began : E.changed, step: step, time: t + Double(n + 2 + k) * 0.008), over(n))) }
                out.append((E(momentum: E.ended, time: t + Double(2 * n + 2) * 0.008), over(n)))
            }
            return out
        }
        func told(_ events: [(E, Bool)], _ s: inout ScrollSorter) -> [Act] { events.flatMap { e, over in s.take(e) { over } } }
        func gone(_ acts: [Act]) -> CGSize { acts.reduce(into: .zero) { if case .move(let d) = $1 { $0.width += d.width; $0.height += d.height } } }
        func zooms(_ acts: [Act]) -> Bool { acts.contains { if case .begin(.zoom, _) = $0 { true } else { false } } }

        var s = ScrollSorter()
        for step in [CGSize(width: 0, height: -8), CGSize(width: 7, height: 0), CGSize(width: 3, height: 5)] {
            let a = told(fingers(1, step, over: { _ in true }), &s)
            hold(a.first == .begin(.pan, clicks: false) && !zooms(a) && a.last == .end, "two fingers pan and never zoom, whichever way they go")
            hold(gone(a) == CGSize(width: step.width * 6, height: step.height * 6), "as far as the fingers went: the momentum after them is nobody's (\(gone(a)))")
        }
        // Begun off the picture: never the picture's, though the pointer comes over it, though its momentum does.
        s = ScrollSorter()
        hold(told(fingers(1, CGSize(width: 0, height: -8), over: { $0 > 2 }), &s).isEmpty, "a scroll begun over the column never moves the picture")
        // Control: the way it was, a scroll with no picture yet asked again at every event.
        var has = false, was = 0
        for (e, over) in fingers(1, CGSize(width: 0, height: -8), over: { $0 > 2 }) where e.step != .zero { if !has { has = over }; if has { was += 1 } }
        hold(was > 0, "control: asked at every event, the same scroll moved it \(was) times")
        // And the other way about: begun over the picture, it is the picture's to its end.
        hold(gone(told(fingers(3, CGSize(width: 0, height: -8), over: { $0 < 2 }), &s)).height == -48, "one begun over the picture is its to the end")
        hold(!told(fingers(5, CGSize(width: 1, height: 1), over: { _ in true }), &s).isEmpty, "and the next is asked for itself")
        // One a row of cards took.
        s = ScrollSorter()
        for (e, _) in fingers(1, CGSize(width: 9, height: 0), over: { _ in true }, tail: false) { _ = s.elsewhere(e) }
        hold(told([(E(momentum: E.began, step: CGSize(width: 9, height: 0), time: 1.07), true), (E(momentum: E.changed, step: CGSize(width: 9, height: 0), time: 1.08), true)], &s).isEmpty, "nor the momentum of one a row took")

        // Fingers that rest, and lift.
        s = ScrollSorter()
        hold(told([(E(phase: E.mayBegin, time: 1), true), (E(phase: E.cancelled, time: 1.4), true)], &s).isEmpty, "fingers that only rest move nothing")
        hold(told([(E(phase: E.began, time: 2), true), (E(phase: E.ended, time: 2.1), true)], &s).isEmpty, "nor a scroll that goes nowhere")

        // A mouse's wheel: no phases. Clicks; and a driver's smooth roll, and a momentum alone.
        s = ScrollSorter()
        func click(_ t: Double, _ over: Bool = true, precise: Bool = false) -> (E, Bool) { (E(step: CGSize(width: 0, height: 24), precise: precise, time: t), over) }
        hold(told([click(1), click(1.06), click(1.12)], &s) == [.begin(.zoom, clicks: true), .move(CGSize(width: 0, height: 24)), .move(CGSize(width: 0, height: 24)), .move(CGSize(width: 0, height: 24))], "a wheel's clicks are one zoom")
        hold(s.waits == ScrollSorter.wheelGap && s.rested() == [.end], "over when it rests")
        hold(told([click(3, precise: true)], &s).first == .begin(.zoom, clicks: false), "a smooth roll with no phases is a wheel's, and zooms")
        s = ScrollSorter()
        hold(told([(E(momentum: E.began, step: CGSize(width: 0, height: 9), time: 9), true)], &s).first == .begin(.zoom, clicks: false), "so is a momentum with no scroll before it")
        s = ScrollSorter()
        hold(told([click(1, false), click(1.06), click(1.12)], &s).isEmpty, "a wheel spun on from the column over the picture is not the picture's")
        hold(!told([click(1.5)], &s).isEmpty, "the next turn of it is")

        // Command held as a scroll begins: a zoom, of any device, smooth, and its momentum nobody's as a pan's is.
        func commanded(_ events: [(E, Bool)], _ held: (Int) -> Bool) -> [(E, Bool)] {
            events.enumerated().map { k, e in var c = e.0; c.command = held(k); return (c, e.1) }
        }
        s = ScrollSorter()
        let roll = fingers(1, CGSize(width: 0, height: 8), over: { _ in true })
        var c = told(commanded(roll) { _ in true }, &s)
        hold(c.first == .begin(.zoom, clicks: false) && c.last == .end && gone(c).height == 48, "a phased scroll begun with Command zooms, smoothly, and ends when it ends (\(c.first as Any), \(gone(c)))")
        c = told(commanded(fingers(3, CGSize(width: 0, height: 8), over: { _ in true })) { $0 < 3 }, &s)
        hold(c.first == .begin(.zoom, clicks: false) && gone(c).height == 48 && c.filter { $0 == .end }.count == 1, "Command let go on the way changes nothing")
        c = told(commanded(fingers(5, CGSize(width: 0, height: 8), over: { _ in true })) { $0 > 0 }, &s)
        hold(c.first == .begin(.pan, clicks: false) && !zooms(c), "nor does Command pressed on the way: a pan stays a pan")
        c = told(fingers(7, CGSize(width: 0, height: 8), over: { _ in true }), &s)
        hold(c.first == .begin(.pan, clicks: false), "and the next scroll without it pans")
        hold(told(commanded(fingers(9, CGSize(width: 0, height: 8), over: { _ in false })) { _ in true }, &s).isEmpty, "begun off the picture it is nobody's, Command or not")
        s = ScrollSorter()
        hold(told(commanded([click(1), click(1.06)]) { _ in true }, &s).first == .begin(.zoom, clicks: true), "a wheel's clicks with Command are the clicks they were")

        // A stream whose end is late: told of as over, and gone on with as what it was, by whoever had it.
        s = ScrollSorter()
        _ = told(Array(fingers(1, CGSize(width: 2, height: 0), over: { _ in true }).prefix(4)), &s)
        hold(s.rested() == [.end] && s.rested().isEmpty, "fingers held still are at rest, once")
        hold(told([(E(phase: E.changed, step: CGSize(width: 2, height: 0), time: 2.4), false)], &s) == [.begin(.pan, clicks: false), .move(CGSize(width: 2, height: 0))], "and pan on")
        // A gesture whose end never came is ended by the next one's beginning.
        hold(told([(E(phase: E.began, time: 4), false)], &s) == [.end], "the next gesture ends one left open")

        // A scroll whose end AppKit merged away (a busy main thread: 21 of 29 in the owner's recording, 2026-12-24): the momentum after
        // it is still that scroll's and nobody's. It was read as a mouse's, and zoomed.
        for command in [false, true] {
            s = ScrollSorter()
            let lost = fingers(1, CGSize(width: 0, height: 8), over: { _ in true }).filter { !E.ends($0.0.phase) }
            c = told(commanded(lost) { _ in command }, &s)
            hold(c.filter { $0 != .end && !{ if case .move = $0 { true } else { false } }($0) } == [.begin(command ? .zoom : .pan, clicks: false)] && gone(c).height == 48 && c.last == .end,
                 "a scroll whose end was not heard ends at its momentum, which does nothing\(command ? ", with Command" : "") (\(gone(c)))")
        }
        s = ScrollSorter()
        c = told(fingers(1, CGSize(width: 0, height: 8), over: { _ in true }).filter { !E.ends($0.0.phase) && $0.0.momentum != E.began }, &s)
        hold(!zooms(c) && gone(c).height == 48, "nor where the momentum's beginning was lost with it (\(gone(c)))")
        s = ScrollSorter()
        hold(told(fingers(1, CGSize(width: 0, height: 8), over: { _ in false }).map { ($0.0, $0.0.momentum != 0) }.filter { !E.ends($0.0.phase) }, &s).isEmpty, "nor one begun off the picture")
        // And one whose beginning went the same way, into the fingers' coming down: it did nothing to its end.
        s = ScrollSorter()
        let headless = [(E(phase: E.mayBegin, time: 0.9), true)] + fingers(1, CGSize(width: 0, height: 8), over: { _ in true }).filter { $0.0.phase != E.began }
        c = told(headless, &s)
        hold(c.first == .begin(.pan, clicks: false) && !zooms(c) && gone(c).height == 48 && c.last == .end, "a scroll whose beginning was not heard pans (\(gone(c)))")
        s = ScrollSorter()
        hold(told(headless.map { ($0.0, false) }, &s).isEmpty, "and off the picture is nobody's")
        s = ScrollSorter()
        _ = told(Array(fingers(1, CGSize(width: 2, height: 0), over: { _ in true }).prefix(4)), &s)
        let own = (0..<4).map { (E(momentum: $0 == 0 ? E.began : E.changed, step: CGSize(width: 0, height: 9), time: 9 + Double($0) * 0.008), true) }
        c = told(own, &s)
        hold(zooms(c) && gone(c).height == 36, "a mouse's own momentum, long after, still zooms (\(gone(c)))")

        // A pinch, as AppKit has it: `by` an event, 8 ms apart from `t`.
        func spread(_ t: Double, _ by: [CGFloat], began: Bool = true, ends: Bool = true) -> [PinchEvent] {
            (began ? [PinchEvent(phase: E.began, time: t)] : []) + by.enumerated().map { PinchEvent(by: $1, time: t + Double($0 + 1) * 0.008) }
                + (ends ? [PinchEvent(phase: E.ended, time: t + Double(by.count + 1) * 0.008)] : [])
        }
        func pinched(_ events: [PinchEvent], _ s: inout ScrollSorter, over: Bool = true) -> [Act] { events.flatMap { s.pinch($0) { over } } }
        func pinches(_ acts: [Act]) -> Bool { acts.contains(.begin(.pinch, clicks: false)) }
        /// The zoom told, as a magnification.
        func zoomed(_ acts: [Act]) -> Double { exp(Double(gone(acts).height * ScrollSorter.perPoint)) }
        func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-6 }
        // Twelve events of 2 %: the third makes it a pinch, and the sixth one that had to be meant.
        let two = [CGFloat](repeating: 0.02, count: 12), all = pow(1.02, 10.0), late = pow(1.02, 7.0)

        // As the trackpad has every pinch: the fingers rest (a scroll that may begin), the driver sees the pinch (the scroll is
        // cancelled), the pinch. It has the picture once it is one, from where the picture is.
        s = ScrollSorter()
        hold(told([(E(phase: E.mayBegin, time: 1), true), (E(phase: E.cancelled, time: 1.05), true)], &s).isEmpty, "fingers that come down move nothing")
        c = pinched(spread(1.05, two), &s)
        hold(c.first == .begin(.pinch, clicks: false) && c.last == .end && near(zoomed(c), all), "a pinch has the picture at 5 %, though a scroll was cancelled for it, and zooms by the rest (\(zoomed(c)) of \(all))")
        for few in [[0.02, 0.02], [0.01, 0.01, 0.01, 0.01], [0.03, -0.03, 0.03, -0.03, 0.03, -0.03]] as [[CGFloat]] {
            var t = ScrollSorter()
            hold(pinched(spread(1, few), &t).isEmpty, "fingers that shift by less do not zoom (\(few))")
        }
        c = pinched(spread(1.2, two.map { -$0 }), &s)
        hold(c.first == .begin(.pinch, clicks: false) && near(zoomed(c), pow(0.98, 10.0)), "so does the next, right after it, the other way")
        hold(pinched(spread(2, two), &s, over: false).isEmpty, "one begun off the picture is not the picture's")
        hold(pinched([PinchEvent(phase: E.began, time: 3), PinchEvent(phase: E.ended, time: 3.1)], &s).isEmpty, "nor is one that goes nowhere told of")

        // What is lost on the way (a busy main thread, a utility between the driver and the app) costs no later gesture.
        c = pinched(spread(4, two, began: false), &s)
        hold(pinches(c) && c.last == .end && near(zoomed(c), all), "a pinch whose beginning was not heard is one")
        _ = told(Array(fingers(5, CGSize(width: 0, height: 9), over: { _ in true }).prefix(5)), &s)
        hold(s.rested() == [.end] && near(zoomed(pinched(spread(15, two), &s)), all), "a scroll whose end was not heard holds up no pinch after it")
        s = ScrollSorter()
        _ = told(Array(fingers(1, CGSize(width: 0, height: 9), over: { _ in true }).prefix(5)), &s)
        c = pinched(spread(2, two), &s)
        hold(c.first == .end && near(zoomed(c), all), "not even before it was told of as over")
        s = ScrollSorter()
        _ = pinched(spread(1, two, ends: false), &s)
        hold(s.waits == ScrollSorter.streamGap && s.rested() == [.end], "a pinch whose end was not heard rests as a scroll does")
        hold(near(zoomed(pinched(spread(1.8, [0.01], began: false, ends: false), &s)), 1.01) && s.rested() == [.end], "and goes on after it from its first movement")
        c = told(fingers(3, CGSize(width: 0, height: -9), over: { _ in true }), &s)
        hold(c.first == .begin(.pan, clicks: false) && gone(c).height == -54, "and holds up no scroll after it")
        s = ScrollSorter()
        _ = pinched(spread(1, two, ends: false), &s)
        c = told(fingers(1.4, CGSize(width: 0, height: -9), over: { _ in true }), &s)
        hold(c.prefix(2) == [.end, .begin(.pan, clicks: false)], "not even before it rested")
        _ = pinched(spread(5, two, ends: false), &s)
        c = pinched(spread(6, two), &s)
        hold(c.prefix(2) == [.end, .begin(.pinch, clicks: false)], "the next pinch ends one left open")
        // The scroll's cancelled told after the pinch's beginning: a utility holds scrolls up, and not pinches.
        s = ScrollSorter()
        _ = told([(E(phase: E.mayBegin, time: 1), true)], &s)
        c = pinched(spread(1.05, two, ends: false), &s) + told([(E(phase: E.cancelled, time: 1.06), true)], &s) + pinched(spread(1.16, two, began: false), &s)
        hold(c.filter { $0 == .begin(.pinch, clicks: false) }.count == 1 && near(zoomed(c), all * pow(1.02, 12.0)), "the scroll's end, late, does not touch the pinch")

        // Fingers that pan spread a little, on the way and coming off: not a pinch.
        s = ScrollSorter()
        var mixed: [Act] = [], drift = CGFloat(0)
        _ = s.pinch(PinchEvent(phase: E.began, time: 1.001)) { true }
        for (k, (e, _)) in fingers(1, CGSize(width: 0, height: 9), 40, over: { _ in true }, tail: false).enumerated() {
            mixed += s.take(e) { true } + s.pinch(PinchEvent(by: 0.003, time: e.time + 0.001)) { true }
            if k > 0 { drift += 0.003 }
        }
        hold(drift > ScrollSorter.meant && !pinches(mixed) && gone(mixed).height == 360, "a long pan whose fingers drift \(Int(drift * 100)) % apart pans and does not zoom")
        hold(!pinches(pinched(spread(1.34, [0.01, 0.01, 0.01], began: false), &s)), "nor does the spread as they come off it")
        s = ScrollSorter()
        _ = told(fingers(1, CGSize(width: 0, height: 9), over: { _ in true }), &s)
        c = pinched(spread(1.08, two), &s)
        hold(pinches(c) && near(zoomed(c), late), "a pinch right after a pan is one once it is meant, and begins with no jump (\(zoomed(c)))")
        _ = told(fingers(3, CGSize(width: 0, height: 9), over: { _ in true }), &s)
        hold(near(zoomed(pinched(spread(3.4, two), &s)), all), "a third of a second after one it is a pinch as any other")
        // A wheel's turn is no finger's: it holds up nothing.
        s = ScrollSorter()
        _ = told([click(1), click(1.05)], &s)
        c = pinched(spread(1.06, two), &s)
        hold(c.first == .end && near(zoomed(c), all), "nor has a pinch to wait after a wheel's turn")

        // One gesture into the other without lifting: neither is dead to its end.
        s = ScrollSorter()
        c = pinched(spread(1, two, ends: false), &s)
        let under = told(Array(fingers(1.05, CGSize(width: 0, height: 5), 4, over: { _ in true }, tail: false).prefix(5)), &s)
        hold(under.isEmpty, "a scroll that begins while a pinch zooms waits")
        var slid: [Act] = []
        for k in 0..<30 { slid += s.take(E(phase: E.changed, step: CGSize(width: 0, height: 5), time: 1.1 + Double(k) * 0.008)) { true } }
        hold(slid.prefix(2) == [.end, .begin(.pan, clicks: false)] && gone(slid).height > 50, "and pans once the fingers only slide (\(gone(slid).height) of 150)")
        slid = pinched(spread(1.34, [0.02, 0.02], began: false, ends: false), &s)
        hold(slid.isEmpty, "a spread as they slide is the pan's")
        slid = pinched((0..<10).map { PinchEvent(by: 0.02, time: 1.5 + Double($0) * 0.008) }, &s)
        hold(slid.prefix(2) == [.end, .begin(.pinch, clicks: false)], "and once they slide no more, a pinch")
        // A hair of a pinch before the pan the fingers were making all along.
        s = ScrollSorter()
        _ = pinched(spread(1, [0.03, 0.03], ends: false), &s)
        c = told(fingers(1.03, CGSize(width: 0, height: 5), over: { _ in true }), &s)
        hold(c.prefix(2) == [.end, .begin(.pan, clicks: false)] && gone(c).height >= 25, "a pinch of less than 10 % gives way to a pan")
        hold(told(fingers(2, CGSize(width: 0, height: 5), over: { _ in true }), &s).first == .begin(.pan, clicks: false), "and the next scroll pans")

        // The picture goes in the middle of one: the rest is nobody's.
        s = ScrollSorter()
        _ = pinched(spread(1, two, ends: false), &s); s.drop()
        hold(pinched(spread(1.1, two, began: false), &s).isEmpty && pinches(pinched(spread(2, two), &s)), "a picture gone takes its pinch with it, and no other")
    }
}
