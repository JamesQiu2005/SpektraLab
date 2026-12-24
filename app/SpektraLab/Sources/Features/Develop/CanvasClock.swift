//  CanvasClock.swift — the canvas's one clock (2.5.0 DESIGN §13, M1).
//
//  Measured on 2026-12-22, before this: the window draws the develop page with no animation at all
//  (`MainWindowLayout.content`'s `.transaction`, since 2.2.0), so every zoom asked for was a cut, whatever
//  `withAnimation` said; and with that lifted the picture sprang while the overlays, which are handed the value and not
//  the frame, stood at the end already: a repair's ring up to 107 screen pixels off its place through a zoom.
//
//  So the canvas is not animated by SwiftUI. The viewport on screen is this object's `now`, moved once a display frame
//  by the display link along the move's closed form (`CanvasMove`); the picture and every overlay are laid in the same
//  update from the same rect (`CanvasPlaced`, `CanvasLaid`). A gesture writes `now` itself.
//
//  - `now` moves every frame: only the two views that lay things by it read it.
//  - `rest` is where it is going, and changes when that does: what is asked for once (a decode, the full render's part
//    on screen, VoiceOver's value) follows `rest`, and starts before the picture gets there.
//  - A move asked for while one runs starts from `now` at the speed it has: a reversal turns, it never jumps.

import QuartzCore
import SwiftUI
import UIKit

@MainActor @Observable
final class CanvasClock {
    /// The viewport on the screen this frame.
    private(set) var now: CanvasViewport
    /// Where it is going; `now` when nothing moves.
    private(set) var rest: CanvasViewport
    /// A move is running.
    private(set) var moving = false
    /// A hand has it: a pinch, a drag, a scroll that has not ended.
    private(set) var held = false

    @ObservationIgnored private var move: CanvasMove?
    /// What two fingers have panned while the move ran (`carry`), and the room it is held in.
    @ObservationIgnored private var carried: (by: CGSize, room: CanvasRoom)?
    @ObservationIgnored private var fit = CGSize(width: 1, height: 1)
    /// The move's time runs from the display's frame it was asked in; the last frame shown.
    @ObservationIgnored private var began: CFTimeInterval?
    @ObservationIgnored private var last: CFTimeInterval = 0
    @ObservationIgnored private var speed = CanvasVelocity.still
    @ObservationIgnored private var trace = CanvasTrace()
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private var watch: DispatchWorkItem?

    init(_ v: CanvasViewport = .fit) { now = v; rest = v }

    /// Whether what is asked for at rest may be asked now, and is still right in a moment.
    var atRest: Bool { !moving && !held }

    /// The picture's rect this frame. At rest it is inside the bounds whatever the room has just become.
    func shown(in room: CanvasRoom) -> CGRect { room.shown(atRest ? room.clamped(now) : now) }
    /// The rect the picture is going to.
    func restShown(in room: CanvasRoom) -> CGRect { room.shown(room.clamped(rest)) }

    // MARK: a hand

    /// A gesture takes the picture where it is, in the middle of a move or not.
    func hold() {
        if move != nil { stop() }
        guard !held else { return }
        trace.clear()
        trace.add(now, at: CACurrentMediaTime())
        held = true
    }

    /// The gesture's own place for the picture.
    func put(_ v: CanvasViewport) {
        trace.add(v, at: CACurrentMediaTime())
        if v != now { now = v }
    }

    /// The gesture is over; its speed as it let go.
    func release() -> CanvasVelocity {
        let v = held ? trace.velocity(at: CACurrentMediaTime()) : .still
        held = false
        trace.clear()
        return v
    }

    /// A wheel's session is held while it lasts, though its picture is moved by `go`.
    func holdForWheel() { if !held { held = true; trace.clear() } }

    // MARK: a move

    /// To `to`, on `curve`; at once with none (Reduce Motion). `speed`: a gesture's, let go; else a running move's own.
    func go(to: CanvasViewport, _ curve: CanvasCurve?, about anchor: CGPoint, in room: CanvasRoom, speed given: CanvasVelocity? = nil) {
        let v = given ?? (moving ? speed : .still)
        if rest != to { rest = to }
        fit = room.fit
        guard let curve, now != to || v != .still else {
            stop()
            if now != to { now = to }
            return
        }
        carried = nil
        move = CanvasMove(from: now, to: to, curve: curve, velocity: v, about: anchor, in: room)
        speed = v
        // From the last frame shown; asked twice inside one display frame, the move still begins with the next.
        began = began == nil ? nil : last
        if !moving { moving = true }
        run()
    }

    /// Two fingers pan while a zoom is on its way: the zoom goes on, and the picture goes with the fingers, on the way there and
    /// where it lands. (Until 2026-12-24 a pan was dropped until the zoom had landed: its first quarter of a second.)
    func carry(_ step: CGSize, in room: CanvasRoom) {
        guard move != nil else { return }
        let to = room.clamped(CanvasViewport(zoom: rest.zoom, offset: CGSize(width: rest.offset.width + step.width, height: rest.offset.height + step.height)))
        guard to != rest else { return }
        let was = carried?.by ?? .zero
        carried = (CGSize(width: was.width + to.offset.width - rest.offset.width, height: was.height + to.offset.height - rest.offset.height), room)
        rest = to
    }

    /// The room changed under the picture: what was fitted stays fitted, what was zoomed stays inside.
    func refit(in room: CanvasRoom) {
        guard !held else { return }
        let to = room.clamped(rest)
        if moving { if to != rest { go(to: to, move?.curve, about: CGPoint(x: room.area.width / 2, y: room.area.height / 2), in: room) } else { fit = room.fit } }
        else if now != to { now = to; rest = to }
    }

    /// Where it is, still.
    private func stop() {
        link?.invalidate(); link = nil
        watch?.cancel(); watch = nil
        move = nil; carried = nil; began = nil; speed = .still
        if moving { moving = false }
    }

    // MARK: the display's frames

    private final class Tick: NSObject {
        weak var clock: CanvasClock?
        init(_ c: CanvasClock) { clock = c }
        @objc func fired(_ l: CADisplayLink) {
            MainActor.assumeIsolated {
                guard let clock else { l.invalidate(); return }
                clock.frame(l.timestamp, showing: l.targetTimestamp)
            }
        }
    }

    private func run() {
        #if DEBUG
        if Self.byHand { return }
        #endif
        rouse()
        guard link == nil else { return }
        let tick = Tick(self)
        // The display the window is on: a Mac's screens differ (120 Hz, 160 Hz).
        let screen = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }?.screen
        let l = screen?.displayLink(withTarget: tick, selector: #selector(Tick.fired(_:))) ?? CADisplayLink(target: tick, selector: #selector(Tick.fired(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 240, preferred: 240)
        l.add(to: .main, forMode: .common)
        link = l
    }

    /// A window nobody can see has no frames: the move is then over, not stuck.
    private func rouse() {
        watch?.cancel()
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.land() } }
        watch = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
    }
    @ObservationIgnored private var roused: CFTimeInterval = 0

    private func frame(_ at: CFTimeInterval, showing: CFTimeInterval) {
        guard move != nil else { stop(); return }
        if at - roused > 0.2 { roused = at; rouse() }
        if began == nil { began = at }
        show(showing)
    }

    private func show(_ time: CFTimeInterval) {
        guard let move, let began else { return }
        let r = move.at(time - began, fit: fit)
        last = time
        speed = r.velocity
        if r.done { land(); return }
        guard let carried else { now = r.viewport; return }
        let o = r.viewport.offset
        now = carried.room.clamped(CanvasViewport(zoom: r.viewport.zoom, offset: CGSize(width: o.width + carried.by.width, height: o.height + carried.by.height)))
    }

    private func land() {
        guard move != nil else { return }
        stop()
        now = rest
    }

    #if DEBUG
    /// A check moves the frames itself (`MacCanvasMotionCheck`): no display link, each frame asked for by its time.
    static var byHand = false
    /// The frame `t` seconds into the move.
    func step(to t: Double) { if began == nil { began = 0 }; show((began ?? 0) + t) }
    /// A display's frame at `t`, as the link hands it (`canvas_motion_selftest`).
    func tick(at t: CFTimeInterval) { frame(t, showing: t) }
    #endif
}

/// The picture, laid by the clock's rect. `content` is the same view from frame to frame: only its place is made again.
struct CanvasPlaced<Content: View>: View {
    let clock: CanvasClock
    let room: CanvasRoom
    let content: Content

    var body: some View {
        let r = clock.shown(in: room)
        #if DEBUG
        let _ = CanvasProbe.picture = r
        #endif
        content.frame(width: r.width, height: r.height).position(x: r.midX, y: r.midY)
    }
}

/// The canvas's size, frame by frame of a rail's motion (`Transaction.railMoves`): a `GeometryReader` is handed the size
/// its parent ends at, at once (measured 2026-12-22, inside a geometry group too), so the size is animated here, by the
/// same transaction, and everything on the canvas is laid in the room there is.
struct CanvasRoomed<Content: View>: View, Animatable {
    var size: CGSize
    @ViewBuilder let content: (CGSize) -> Content

    nonisolated var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(size.width, size.height) }
        set { size = CGSize(width: newValue.first, height: newValue.second) }
    }

    var body: some View { content(size) }
}

/// What lies over the picture, made from the clock's rect every frame.
struct CanvasLaid<Content: View>: View {
    let clock: CanvasClock
    let room: CanvasRoom
    @ViewBuilder let content: (CGRect) -> Content

    var body: some View {
        #if DEBUG
        // `--canvas-motion-break jump`: the overlays handed where the picture is going, as SwiftUI's own animation hands it.
        let r = CanvasProbe.jumps ? clock.restShown(in: room) : clock.shown(in: room)
        #else
        let r = clock.shown(in: room)
        #endif
        #if DEBUG
        let _ = CanvasProbe.overlays = r
        #endif
        content(r)
    }
}

#if DEBUG
/// The rect the page's picture was last laid by, and its overlays': `MacCanvasMotionCheck` holds them to each other.
@MainActor
enum CanvasProbe {
    static var picture = CGRect.zero
    static var overlays = CGRect.zero
    static let jumps = zip(CommandLine.arguments, CommandLine.arguments.dropFirst()).contains { $0 == "--canvas-motion-break" && $1 == "jump" }
}
#endif

/// Where the canvas is in a move, for an overlay whose picture cannot be made every frame (the mask's, `MaskStage`): it
/// lays the last one it has by the rect it is handed, and makes the next for `rest`.
struct CanvasStir: Equatable {
    /// Moving, or in a hand.
    var stirs = false
    /// The picture's rect where it is going; nil in a hand.
    var rest: CGRect?
}

private struct CanvasStirKey: EnvironmentKey { static let defaultValue = CanvasStir() }
extension EnvironmentValues {
    var canvasStir: CanvasStir {
        get { self[CanvasStirKey.self] }
        set { self[CanvasStirKey.self] = newValue }
    }
}

// MARK: a rail's motion

private struct RailMovesKey: TransactionKey { static let defaultValue = false }
extension Transaction {
    /// A rail beside the canvas is folding or opening in 冲洗/编辑: the one motion the window lets into the page
    /// (`MainWindowLayout.content`). The canvas is a geometry group, so it is handed its size and place frame by frame of
    /// that motion, and the picture is refitted in each: rail and picture are one movement, with the rail's own curve.
    var railMoves: Bool {
        get { self[RailMovesKey.self] }
        set { self[RailMovesKey.self] = newValue }
    }
}

extension CanvasMotion {
    /// A placed picture back from past the edge of its gate (the crop page under a film edge, the film-edge flow).
    static let back = Animation.easeOut(duration: 0.2)
    /// The window's browser (its bar button's own since 2.2.0), and the column.
    static let browser = Animation.smooth(duration: 0.2)
    static let column = Animation.easeOut(duration: 0.18)

    /// A rail's change, moved with `animation` and the canvas with it; at once with none (Reduce Motion).
    @MainActor static func rail(_ animation: Animation?, page: Bool = true, _ change: () -> Void) {
        var t = Transaction(animation: UIAccessibility.isReduceMotionEnabled ? nil : animation)
        t.railMoves = page
        withTransaction(t, change)
    }
}
