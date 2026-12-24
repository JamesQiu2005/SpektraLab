//  CanvasGesture.swift — what a gesture on the Mac is, and whose (2.5.0 DESIGN §13).
//
//  The owner, 2026-12-23: a pinch zooms, two fingers moving side by side drag the picture; and "every trackpad action
//  moves the canvas" is a regression. The owner, 2026-12-24: the gestures' recognition itself is one. So:
//
//  - **Whose it is** is settled by where it begins: over a picture with nothing on it, or not. One begun elsewhere (the
//    column, the browser, the bar, a popover) is never a picture's, wherever the pointer goes and whatever momentum it has.
//  - **What it is** is what AppKit says it is: a scroll or a magnification (Apple's *Handling Trackpad Events*: the driver
//    decides which gesture the fingers make). A trackpad's scroll has phases (so has a Magic Mouse's): it **pans**. A
//    mouse's wheel has none: it **zooms**, in clicks, or smoothly where the mouse's driver sends precise deltas or a
//    momentum alone. A utility that makes a wheel into a trackpad's scroll (Mac Mouse Fix) has made it one: it pans, and
//    nothing in the event says otherwise. For such a mouse, **a scroll begun with Command held zooms**, whatever device it
//    is of. Command is read once, as the scroll begins.
//  - **A pan ends when the fingers lift.** The system's momentum after it is nobody's: the picture has its own short stop.
//  - Fingers that only rest begin nothing: a scroll is told of at its first movement, a pinch once it is one (`slight`).
//  - **One has the picture at a time, and nothing is refused to its end.** Who has it keeps it while it moves; the other
//    waits, and has it once the first is still or over and it has itself truly moved (`wobble`, `meant`): so the spread of
//    fingers that pan, or come off a pan, does not zoom, and fingers that pinch and then slide do pan.
//
//  **Until 2026-12-24** a pinch was judged by what came before it, and it was judged wrong. Fingers put down to pinch are
//  first a scroll that `mayBegin` and is `cancelled` as the driver sees the pinch; that was read as "a scroll has just
//  ended", so every ordinary pinch did nothing for its first 8 %. A scroll whose end was not heard did the same to every
//  pinch after it, a pinch begun in a pan was dead until all fingers were up, and one whose beginning was not heard never
//  began. Now only a scroll that has moved the picture, and just now, makes a pinch wait longer than any does.
//
//  **And the momentum after a scroll is that scroll's though its end was never heard** (2026-12-24, from a recording of the owner's
//  hand). While the main thread is busy AppKit merges the events that wait, and the one that says the fingers lifted goes with them.
//  The momentum then looked like a mouse's own, which zooms: a plain scroll zoomed the picture as the fingers left it.
//  A scroll whose beginning went the same way did nothing to its end; it begins with its first movement.
//
//  Foundation alone, no view: `tools/canvas_motion_selftest.swift` compiles it. `MacScrollMonitor` reads the events.

import CoreGraphics
import Foundation

/// One scroll event, as AppKit has it, its travel in the window's points.
struct ScrollEvent {
    // NSEventPhase
    static let began: UInt = 1, changed: UInt = 4, ended: UInt = 8, cancelled: UInt = 16, mayBegin: UInt = 32
    static func ends(_ phase: UInt) -> Bool { phase == ended || phase == cancelled }
    var phase: UInt = 0
    var momentum: UInt = 0
    var step = CGSize.zero
    var precise = true
    var time = 0.0
    /// The Command key is down (`NSEventModifierFlagCommand`).
    var command = false

    /// No phase of either kind: a mouse's wheel.
    var plain: Bool { phase == 0 && momentum == 0 }
}

/// One event of a trackpad's pinch (`NSEventTypeMagnify`): `by` is what it adds, 0.02 for two hundredths larger.
struct PinchEvent {
    var phase: UInt = ScrollEvent.changed
    var by: CGFloat = 0
    var time = 0.0
    /// The zoom's logarithm.
    var step: CGFloat { by.isFinite ? log(max(1 + by, 0.1)) : 0 }
}

/// The gestures under way: whose, what they are, and what the picture is told.
struct ScrollSorter {
    /// A pinch is told as a zoom's travel, as a smooth roll of a wheel is: a picture that zooms for one zooms for the other.
    enum Kind: Equatable { case pan, zoom, pinch }
    enum Act: Equatable { case begin(Kind, clicks: Bool), move(CGSize), end }

    /// The zoom's logarithm for a point of travel: 100 points are ×1.8.
    static let perPoint: CGFloat = 0.006

    private struct Live {
        var kind: Kind, clicks: Bool, plain: Bool
        /// A momentum with no scroll before it: a mouse's smooth scrolling.
        var rolls: Bool
        /// It comes after a pinch, or under one: it has the picture once it has truly moved.
        var waits: Bool
        var told = false, gone = CGSize.zero, moved = -1e9
        var far: Bool { hypot(gone.width, gone.height) >= ScrollSorter.wobble }
    }
    private enum State { case none, off(plain: Bool), on(Live) }
    private var state = State.none
    private var last = -1e9
    /// When a phased scroll last ended, moving or not: the momentum after it is its own. And one that panned.
    private var lifted = -1e9, panned = -1e9

    private struct Spread {
        /// How much it must zoom (its logarithm) before it has the picture.
        var least: CGFloat
        var told = false, gone: CGFloat = 0, most: CGFloat = 0, moved = -1e9
    }
    private enum Pinch { case none, off, on(Spread) }
    private var pinching = Pinch.none
    private var pinched = -1e9

    /// How much a pinch has zoomed (its logarithm) before it is taken for one: alone; beside or just after a pan; and one that
    /// had the picture and goes on after a rest. Apple says who decides the gesture (the driver) and gives no such number; the
    /// driver tells of a magnification for any spread of two fingers. Chrome waits for ×1.5 of one (and asks no more once it is
    /// zoomed), Firefox for 1/32 of an inch of spread to leave a pan. 5 % is about 1.5 mm between fingers 3 cm apart. It was
    /// 0.4 % for a day (the owner, 2026-12-24: "tuned too sensitive"), and 8 % by mistake before that.
    static let slight: CGFloat = 0.05, meant: CGFloat = 0.1, again: CGFloat = 0.004
    /// Two fingers that have moved less than this side by side may be a pinch beginning or ending.
    static let wobble: CGFloat = 8
    /// Fingers coming off one gesture are this long about it.
    static let lifting = 0.25
    /// A gesture that has not moved for this long rests, though its fingers are down: the other may have the picture.
    static let still = 0.12

    /// A plain wheel's events nearer than this are one turn of it.
    static let wheelGap = 0.2
    /// A stream this long without an event is told of as over (its end may never come); its next goes on as it was.
    static let streamGap = 0.5

    // MARK: a scroll

    /// What the picture is told of `e`. `over`: whether a picture is under the pointer with nothing on it, asked once a gesture.
    mutating func take(_ e: ScrollEvent, over: () -> Bool) -> [Act] {
        defer { last = e.time; if ScrollEvent.ends(e.phase) { lifted = e.time } }
        if e.phase == ScrollEvent.mayBegin { return close() }       // fingers resting: nothing yet, and nothing of the last
        var acts: [Act] = []
        if starts(e) {
            acts = close()
            state = over() ? .on(Live(kind: e.phase != 0 && !e.command ? .pan : .zoom, clicks: e.plain && !e.precise, plain: e.plain, rolls: e.momentum != 0,
                                      waits: !e.plain && e.time - pinched < Self.lifting)) : .off(plain: e.plain)
        }
        // Its momentum has begun, so the fingers are up, whether or not their lifting was heard: a busy main thread has
        // AppKit merge that event away (21 of 29 in the owner's recording, 2026-12-24).
        if e.momentum != 0, fingers {
            if case .on(let live) = state, live.told, live.far { panned = last }
            lifted = last
            return acts + close()
        }
        guard case .on(var live) = state else { return acts }
        if e.step != .zero { acts += moved(&live, e) }
        state = .on(live)
        if ScrollEvent.ends(e.phase) || ScrollEvent.ends(e.momentum) {
            if live.told, !live.plain, live.far { panned = e.time }
            acts += close()
        }
        return acts
    }

    private mutating func moved(_ live: inout Live, _ e: ScrollEvent) -> [Act] {
        live.moved = e.time
        live.gone.width += e.step.width; live.gone.height += e.step.height
        if live.told { return [.move(e.step)] }
        var acts: [Act] = []
        if case .on(var spread) = pinching, spread.told {
            // The pinch has the picture, and keeps it while it zooms.
            live.waits = true
            if spread.most >= Self.meant, e.time - spread.moved < Self.still { live.gone = .zero; return [] }
            guard live.far else { return [] }
            spread = Spread(least: Self.meant)
            pinching = .on(spread)
            acts = [.end]
        } else if live.waits, !live.far {
            return []
        }
        live.told = true
        return acts + [.begin(live.kind, clicks: live.clicks), .move(e.step)]
    }

    private func starts(_ e: ScrollEvent) -> Bool {
        // A movement with no scroll under way: its beginning was merged away as an end is.
        if e.phase != 0 {
            guard case .none = state else { return e.phase == ScrollEvent.began }
            return e.phase == ScrollEvent.began || (e.phase == ScrollEvent.changed && e.step != .zero)
        }
        // Momentum with no scroll before it: a mouse's smooth scrolling. After one, it is that scroll's, its end heard or not.
        if e.momentum != 0 { return e.momentum == ScrollEvent.began && e.time - lifted >= 0.3 && !(fingers && e.time - last < 0.3) }
        let turning: Bool = switch state { case .none: false; case .off(let plain): plain; case .on(let l): l.plain }
        return !turning || e.time - last >= Self.wheelGap
    }

    /// The scroll under way is of fingers (it has phases), and its end has not been heard.
    private var fingers: Bool {
        switch state { case .none: false; case .off(let plain): !plain; case .on(let l): !l.plain && !l.rolls }
    }

    /// The event went to somebody else (a row of cards, a strip in the column): so does the rest of its gesture.
    mutating func elsewhere(_ e: ScrollEvent) -> [Act] {
        last = e.time
        if ScrollEvent.ends(e.phase) { lifted = e.time }
        let acts = close()
        state = .off(plain: e.plain)
        return acts
    }

    /// The scroll is over for its picture.
    private mutating func close() -> [Act] {
        defer { state = .none }
        if case .on(let l) = state, l.told { return [.end] }
        return []
    }

    // MARK: a pinch

    /// What the picture is told of a pinch's event. One whose beginning was not heard begins with the first that is.
    mutating func pinch(_ e: PinchEvent, over: () -> Bool) -> [Act] {
        if e.phase == ScrollEvent.mayBegin { return [] }
        let ends = ScrollEvent.ends(e.phase)
        var acts: [Act] = []
        var fresh = e.phase == ScrollEvent.began
        if case .none = pinching, !ends { fresh = true }
        if fresh {
            acts = closePinch(e.time)
            pinching = over() ? .on(Spread(least: e.time - panned < Self.lifting ? Self.meant : Self.slight)) : .off
        }
        if case .on(var spread) = pinching, e.step != 0 {
            acts += zoomed(&spread, e)
            pinching = .on(spread)
        }
        return ends ? acts + closePinch(e.time) : acts
    }

    private mutating func zoomed(_ spread: inout Spread, _ e: PinchEvent) -> [Act] {
        spread.gone += e.step
        spread.most = max(spread.most, abs(spread.gone))
        if spread.told { spread.moved = e.time; return [.move(Self.travel(e.step))] }
        var acts: [Act] = []
        if case .on(var live) = state, live.told {
            // Two fingers are panning, now: what they spread by meanwhile is theirs. (A wheel's turn, or a pan not heard of for
            // a while, holds nothing up.)
            let since = e.time - live.moved
            if live.far, !live.plain, since < Self.lifting {
                spread.least = Self.meant
                if since < Self.still { spread.gone = 0; spread.most = 0; return [] }
            }
            guard abs(spread.gone) >= spread.least else { return [] }
            live.told = false; live.gone = .zero; live.waits = true
            state = .on(live)
            acts = [.end]
        }
        guard abs(spread.gone) >= spread.least else { return acts }
        spread.told = true
        spread.moved = e.time
        // It begins where the picture is: what it took to be one is not made up for, which would be a jump.
        return acts + [.begin(.pinch, clicks: false), .move(Self.travel(e.step))]
    }

    private static func travel(_ step: CGFloat) -> CGSize { CGSize(width: 0, height: step / perPoint) }

    private mutating func closePinch(_ time: Double) -> [Act] {
        defer { pinching = .none }
        guard case .on(let spread) = pinching, spread.told else { return [] }
        pinched = time
        return [.end]
    }

    // MARK: rest

    /// How long after its last event the gesture that has the picture is over if no other comes; nil where nobody waits for one.
    var waits: Double? {
        if case .on(let spread) = pinching, spread.told { return Self.streamGap }
        guard case .on(let l) = state else { return nil }
        return l.plain ? Self.wheelGap : Self.streamGap
    }

    /// No event came for `waits`.
    mutating func rested() -> [Act] {
        var acts: [Act] = []
        if case .on(let spread) = pinching, spread.told { pinching = .on(Spread(least: Self.again)); acts = [.end] }
        guard case .on(var live) = state else { return acts }
        if live.plain { return acts + close() }
        if live.told { live.told = false; state = .on(live); acts.append(.end) }
        return acts
    }

    /// The picture has gone: what is left of the gestures on it is nobody's.
    mutating func drop() {
        if case .on(let l) = state { state = .off(plain: l.plain) }
        if case .on = pinching { pinching = .off }
    }
}
