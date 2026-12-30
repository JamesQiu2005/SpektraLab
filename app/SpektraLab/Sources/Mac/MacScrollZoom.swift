//  MacScrollZoom.swift — a mouse's wheel and a trackpad's two-finger scroll, on a picture.
//
//  The owner, 2026-10-23: "the frame view is not made for a mouse/trackpad: scroll to zoom
//  in/out does not work." SwiftUI on the operating system has no scroll-wheel input, and UIKit under Mac
//  Catalyst gives a scroll to a `UIPanGestureRecognizer` that allows scroll types — but only
//  its scroll phase: **the momentum after it never reaches the recogniser** (measured
//  2026-10-23 with synthetic CGEvents: a phased scroll of 10 events and 12 momentum events gave
//  10 changes and an end; 15 momentum events alone gave nothing at all). A Logitech mouse under
//  Mac Mouse Fix scrolls as a trackpad does, phased and with momentum, so most of a wheel turn
//  was lost, and on the crop page and the film-edge flow there was no scroll zoom at all.
//
//  So the scroll is read where AppKit has it whole: one local monitor of the app's scroll
//  events (`NSEvent`, reached through the Objective-C runtime — Catalyst links AppKit but its
//  headers are not ours), each event with its scroll phase, its momentum phase and its
//  precise or line delta. What a scroll is — a trackpad's two fingers **pan**, a mouse's wheel **zooms**, any scroll begun with Command **zooms** —
//  and whose it is are decided once, where it begins (`ScrollSorter`, CanvasGesture.swift): the registered view under
//  the pointer, where nothing is presented over it and no other scroll view is on top, or nobody's to its end. The
//  monitor consumes only what a row of cards takes (`MacWheelRow.swift`). If the monitor cannot be made, the
//  old scroll-type pan recognisers are used instead.
//
//  **Where the pointer is** is the event's own place in the window. Until 2026-12-23 it was the last place UIKit's hover
//  had told, and the event's only where there was none: a hover that has gone quiet (it says nothing while the app is not
//  in front) left it over the picture, and every scroll over the column, the browser and the bar then moved the canvas.
//  An event of another window (a popover's own) is no picture's.
//
//  The view tells its owner what the scroll is and its travel since it began, both ways (a pan's in the view's own
//  points, so the picture stays under the fingers at any interface scale; a zoom's in the window's, a line of a plain
//  wheel 24 of them), and where the pointer is in the view's own space. **A trackpad's pinch is read here
//  too** (`NSEventTypeMagnify`, since 2026-12-24), in AppKit's order beside the scroll, and told as a zoom's travel, so that
//  which of the two the fingers make is settled once (`ScrollSorter`) and the picture moves with the first event of it.
//  Until then it was SwiftUI's `MagnifyGesture`, which asked here whether it might have the picture. The pages keep theirs
//  for a Mac whose monitor could not be made (`hearsPinch`).
//  Mac only, `#if targetEnvironment(macCatalyst)`: PAGES.md.

import ObjectiveC
import SwiftUI
import UIKit

struct MacScrollZoom: UIViewRepresentable {
    enum Phase { case began, changed, ended }
    /// A scroll as its picture is told of it.
    struct Scroll {
        /// Two fingers on a trackpad pan; a mouse's wheel zooms, so does any scroll begun with Command, and so does a pinch.
        var kind: ScrollSorter.Kind
        /// A plain wheel's whole clicks, not a smooth roll: `DevelopCanvas` chases a click and follows a roll.
        var clicks = false
        /// Since it began, in points. Positive: the content goes right and down with the fingers; a zoom's `height`, in.
        var travel = CGSize.zero
    }
    typealias Handler = (Phase, Scroll, CGPoint) -> Void
    /// (phase, the scroll, the pointer).
    var onScroll: Handler
    /// Told the view it is, for an owner who asks where the pointer is over it (a key's zoom).
    var place: Place? = nil

    /// Where the pointer is over a picture, in the picture's points: nil where it is not over it.
    @MainActor final class Place {
        fileprivate(set) weak var view: UIView?
        var pointer: CGPoint? { view.flatMap { MacScrollMonitor.shared.pointer(over: $0) } }
        /// Whether a pinch of UIKit's that began at `p` is the picture's.
        func open(at p: CGPoint) -> Bool { view.map { MacScrollZoom.open($0, at: p) } ?? true }
    }

    func makeUIView(context: Context) -> Probe {
        let v = Probe()
        place?.view = v
        v.isUserInteractionEnabled = false      // it is never hit: the monitor (or the window's recogniser) does the work
        v.onScroll = onScroll
        return v
    }

    func updateUIView(_ v: Probe, context: Context) { v.onScroll = onScroll; place?.view = v }

    static func dismantleUIView(_ v: Probe, coordinator: ()) { v.detach() }

    final class Probe: UIView, UIGestureRecognizerDelegate {
        var onScroll: Handler?
        private var recognizers: [UIPanGestureRecognizer] = []
        private weak var host: UIView?
        /// The scroll under way began with Command held: it zooms to its end.
        private var commanded = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard let window else { return }
            if MacScrollMonitor.shared.start(in: window) {
                MacScrollMonitor.shared.register(self, accepts: { [weak self] p in self?.takes(p) ?? false }) { [weak self] phase, scroll, p in
                    self?.onScroll?(phase, scroll, p)
                }
                return
            }
            // No monitor: the scroll phase alone, through UIKit: a wheel's clicks, and a trackpad's glide.
            recognizers = [UIScrollTypeMask.discrete, .continuous].map { type in
                let r = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
                r.allowedScrollTypesMask = type
                r.allowedTouchTypes = []                 // no finger and no click: those are the picture's
                r.cancelsTouchesInView = false
                r.delaysTouchesBegan = false
                r.delaysTouchesEnded = false
                r.delegate = self
                window.addGestureRecognizer(r)
                return r
            }
            host = window
        }

        func detach() {
            MacScrollMonitor.shared.unregister(self)
            for r in recognizers { host?.removeGestureRecognizer(r) }
            recognizers = []
        }

        func takes(_ p: CGPoint) -> Bool { MacScrollZoom.open(self, at: p) }

        override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {   // also the delegate's
            takes(g.location(in: self))
        }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        @objc private func scrolled(_ g: UIPanGestureRecognizer) {
            let p = g.location(in: self)
            let t = g.translation(in: self), dy = t.y
            if g.state == .began { commanded = g.modifierFlags.contains(.command) }
            let scroll = Scroll(kind: g.allowedScrollTypesMask == .discrete || commanded ? .zoom : .pan, travel: CGSize(width: t.x, height: t.y))
            #if DEBUG
            if MacScrollZoom.logs { NSLog("macscroll pan %@ dy %.1f at %.0f,%.0f", MacScrollZoom.name(g.state), dy, p.x, p.y) }
            #endif
            switch g.state {
            case .began: onScroll?(.began, scroll, p)
            case .changed: onScroll?(.changed, scroll, p)
            case .ended, .cancelled, .failed: onScroll?(.ended, scroll, p)
            default: break
            }
        }
    }

    /// Whether a gesture beginning at `p` of `view` is its own: only over it, only while it is shown, and only with nothing
    /// presented over it or drawn over that point.
    static func open(_ view: UIView, at p: CGPoint) -> Bool {
        guard let w = view.window, view.bounds.contains(p) else { return false }
        var v: UIView? = view
        while let u = v { if u.isHidden || u.alpha < 0.01 { return false }; v = u.superview }
        // A page, a sheet or a popover presented anywhere in the window: what is under it is not touched.
        var front = w.rootViewController
        while let over = front?.presentedViewController { front = over }
        if let front, front !== w.rootViewController, !view.isDescendant(of: front.view) { return false }
        let own = sequence(first: view as UIResponder, next: { $0.next }).lazy.compactMap { $0 as? UIViewController }.first
        if own?.presentedViewController != nil { return false }
        // Something that scrolls, over this point in the same window, takes it.
        if let top = w.hitTest(view.convert(p, to: w), with: nil),
           let scroll = sequence(first: top, next: { $0.superview }).first(where: { $0 is UIScrollView }),
           !scroll.isDescendant(of: view), !view.isDescendant(of: scroll) { return false }
        return true
    }
}

/// The app's scroll events, whole: see the head of the file. One per app, on the main thread.
@MainActor
final class MacScrollMonitor {
    static let shared = MacScrollMonitor()

    typealias Handler = MacScrollZoom.Handler
    struct Entry {
        weak var view: UIView?
        let accepts: (CGPoint) -> Bool
        let handler: Handler
    }
    fileprivate(set) var entries: [Entry] = []
    private var monitor: AnyObject?
    private var failed = false
    /// The pointer, per window, in that window's points (UIKit's hover).
    fileprivate var pointer: [ObjectIdentifier: CGPoint] = [:]
    fileprivate weak var pointerWindow: UIWindow?
    private var hovered: Set<ObjectIdentifier> = []

    /// The scroll under way: whose and what (`ScrollSorter`), the view it is told to, and its travel so far.
    private var sorter = ScrollSorter()
    private struct Session {
        let entry: Entry
        let window: UIWindow
        var scroll = MacScrollZoom.Scroll(kind: .zoom)
    }
    /// The one that has the picture; and whose the scroll and the pinch under way are, as each began.
    private var session: Session?, scrollAt: Session?, pinchAt: Session?
    /// The windows the pointer has left (its last place in them is kept for a scroll, and is no longer where it is).
    private var away: Set<ObjectIdentifier> = []

    /// Where the pointer is over `view` now, in its points; nil outside it.
    func pointer(over view: UIView) -> CGPoint? {
        guard let w = view.window, !away.contains(ObjectIdentifier(w)), let at = pointer[ObjectIdentifier(w)] else { return nil }
        let p = w.convert(at, to: view)
        return view.bounds.contains(p) ? p : nil
    }
    private var ending: DispatchWorkItem?

    /// AppKit has told of a pinch here: every picture's pinch is then told by `onScroll`, and UIKit's of the same fingers is
    /// not asked. False until the first, and for good where the monitor could not be made: the pages' own then have it.
    private(set) var hearsPinch = false

    /// When AppKit says the event happened, on the clock of `systemUptime`: a main thread that was busy reads two gestures
    /// of a moment apart as one. Now, for an event that says nothing of it (a check's).
    private static func time(of e: NSObject?) -> Double {
        let now = ProcessInfo.processInfo.systemUptime
        guard let at = (e?.value(forKey: "timestamp") as? NSNumber)?.doubleValue, at <= now, now - at < 5 else { return now }
        return at
    }

    /// A pinch's event, before UIKit has it: told to the picture under the pointer as it comes. Nothing is taken: a page with
    /// no scroll of its own (the pair's placing, 摆放) has its pinch from UIKit.
    private func magnified(_ event: AnyObject) {
        let e = event as? NSObject
        func number(_ key: String) -> NSNumber? { e?.value(forKey: key) as? NSNumber }
        let pinch = PinchEvent(phase: number("phase")?.uintValue ?? 0, by: CGFloat(number("magnification")?.doubleValue ?? 0), time: Self.time(of: e))
        hearsPinch = true
        #if DEBUG
        if MacScrollZoom.logs { NSLog("macscroll magnify phase %lu by %.4f", pinch.phase, pinch.by) }
        magnifies.append(pinch.phase)
        #endif
        let window = locate(e)
        tell(sorter.pinch(pinch) {
            pinchAt = begin(in: window)
            return pinchAt != nil
        })
        wait()
    }

    /// The gesture that has the picture is over if no event comes for a while.
    private func wait() {
        ending?.cancel(); ending = nil
        guard let waits = sorter.waits else { return }
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self.map { $0.tell($0.sorter.rested()) } } }
        ending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + waits, execute: work)
    }

    #if DEBUG
    /// The phases of the pinches heard, for a check.
    var magnifies: [UInt] = []
    /// The phases of the scroll events UIKit was given, for a check; and whether it holds a scroll with no end.
    var passed: [UInt] = []
    var leftOpen: Bool { open }
    #endif

    /// A line of a wheel with no precise deltas, in window points: one click is about ×1.15.
    static let pointsPerLine: CGFloat = 24

    /// Makes the monitor once (and the hover on `window`); false when AppKit's monitor cannot be had.
    func start(in window: UIWindow) -> Bool {
        watchPointer(in: window)
        return install()
    }

    /// UIKit's hover on `window`, once: where the pointer is, in its points.
    fileprivate func watchPointer(in window: UIWindow) {
        let id = ObjectIdentifier(window)
        guard !hovered.contains(id) else { return }
        hovered.insert(id)
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovering(_:)))
        hover.cancelsTouchesInView = false
        window.addGestureRecognizer(hover)
    }

    /// The monitor, made once; false when AppKit's monitor cannot be had.
    func install() -> Bool {
        if monitor != nil { return true }
        if failed { return false }
        guard let cls: AnyClass = NSClassFromString("NSEvent"),
              let method = class_getClassMethod(cls, NSSelectorFromString("addLocalMonitorForEventsMatchingMask:handler:")) else {
            failed = true
            return false
        }
        typealias Add = @convention(c) (AnyClass, Selector, UInt64, @escaping @convention(block) (AnyObject) -> AnyObject?) -> AnyObject?
        let add = unsafeBitCast(method_getImplementation(method), to: Add.self)
        let block: @convention(block) (AnyObject) -> AnyObject? = { event in
            // Never consumed, so a scroll view under the pointer still scrolls — but for a row of cards
            // moved by it (`MacWheelRows`, 2026-10-24), whose column must not scroll with it.
            if (event as? NSObject)?.value(forKey: "type") as? UInt == 30 {      // NSEventTypeMagnify
                MainActor.assumeIsolated { MacScrollMonitor.shared.magnified(event) }
                return event
            }
            let taken = MainActor.assumeIsolated { MacScrollMonitor.shared.scrolled(event) }
            return taken ? nil : event
        }
        monitor = add(cls, NSSelectorFromString("addLocalMonitorForEventsMatchingMask:handler:"), 1 << 22 | 1 << 30, block)   // NSEventMaskScrollWheel, NSEventMaskMagnify
        if monitor == nil { failed = true }
        return monitor != nil
    }

    func register(_ view: UIView, accepts: @escaping (CGPoint) -> Bool, handler: @escaping Handler) {
        entries.removeAll { $0.view == nil || $0.view === view }
        entries.append(Entry(view: view, accepts: accepts, handler: handler))
    }

    func unregister(_ view: UIView) {
        entries.removeAll { $0.view == nil || $0.view === view }
        if let s = session, s.entry.view == nil || s.entry.view === view { session = nil }
        if [scrollAt, pinchAt].contains(where: { $0.map { $0.entry.view == nil || $0.entry.view === view } ?? false }) { scrollAt = nil; pinchAt = nil; sorter.drop() }
    }

    @objc private func hovering(_ g: UIHoverGestureRecognizer) {
        guard let w = g.view as? UIWindow else { return }
        // An end has no place of its own (it says 0, 0): the last one stays, and is not where the pointer is any more.
        guard g.state == .began || g.state == .changed else { away.insert(ObjectIdentifier(w)); return }
        away.remove(ObjectIdentifier(w))
        pointer[ObjectIdentifier(w)] = g.location(in: w)
        pointerWindow = w
    }

    /// UIKit was given a scroll's beginning, or the fingers' rest before it, and not its end yet.
    private var open = false

    /// Whether a row of cards took the event (`MacWheelRows`), which is then the row's alone — or the column did, from
    /// over a strip that scrolls up and down inside it (`MacNestedScrolls`).
    ///
    /// **A scroll UIKit was given the beginning of, it is given the end of**: a row takes a scroll at its first sideways
    /// movement, after its beginning has gone by. Left open, the scroll keeps the gestures under the pointer bound to it,
    /// and cancels them whenever their view goes (`MacNestedScrolls`: the crash of 2.5.0).
    private func scrolled(_ event: AnyObject) -> Bool {
        let e = event as? NSObject
        for entry in entries { if let w = entry.view?.window { watchPointer(in: w) } }
        // Where the event is, from AppKit; the hover's last word only for an event that says no window (a check's).
        let window = locate(e)
        let at = window.flatMap { pointer[ObjectIdentifier($0)] }
        let sorted = read(e, in: window)
        // A row's, a strip's or the column's from over a strip that scrolls inside it (`MacNestedScrolls`): theirs to the end.
        if let window, let at, MacWheelRows.shared.take(event, window: window, at: at) || MacNestedScrolls.shared.take(event, window: window, at: at) {
            tell(sorter.elsewhere(sorted))
            let closes = open && ScrollEvent.ends(sorted.phase)
            pass(sorted, given: closes)
            return !closes
        }
        pass(sorted, given: true)
        #if DEBUG
        if MacScrollZoom.logs {
            NSLog("macscroll event phase %lu momentum %lu precise %d -> %.1f, %.1f", sorted.phase, sorted.momentum, sorted.precise ? 1 : 0, sorted.step.width, sorted.step.height)
        }
        #endif
        tell(sorter.take(sorted) {
            scrollAt = begin(in: window)
            return scrollAt != nil
        })
        wait()
        return false
    }

    /// What UIKit is given of a scroll (`open`).
    private func pass(_ e: ScrollEvent, given: Bool) {
        guard given else { return }
        if e.phase == ScrollEvent.mayBegin || e.phase == ScrollEvent.began { open = true }
        if ScrollEvent.ends(e.phase) { open = false }
        #if DEBUG
        passed.append(e.phase)
        #endif
    }

    /// The window an event is in, and the pointer with it. Nil for another window's event: a popover's own, a panel's.
    private func locate(_ e: NSObject?) -> UIWindow? {
        guard let host = e?.value(forKey: "window") as? NSObject else { return pointerWindow }
        var seen: [UIWindow] = []
        for case let w? in entries.map({ $0.view?.window }) + [pointerWindow] where !seen.contains(where: { $0 === w }) { seen.append(w) }
        for w in seen {
            if let at = Self.place(of: e, in: w) {
                pointer[ObjectIdentifier(w)] = at
                away.remove(ObjectIdentifier(w))
                pointerWindow = w
                return w
            }
        }
        // The window, in a shape that is not its content's: the hover's word.
        return seen.first { MacDisplay.nsWindow(for: $0) === host }
    }

    /// The event's phases, and its travel in the window's points.
    private func read(_ e: NSObject?, in window: UIWindow?) -> ScrollEvent {
        func number(_ key: String) -> NSNumber? { e?.value(forKey: key) as? NSNumber }
        let precise = number("hasPreciseScrollingDeltas")?.boolValue ?? false
        // AppKit's points are larger than the window's: "scaled Catalyst mode" draws the window at 0.77.
        var scale: CGFloat = 1 / 0.77
        if let window, let frame = ((e?.value(forKey: "window") as? NSObject)?.value(forKey: "frame") as? NSValue)?.cgRectValue, frame.width > 0 {
            scale = window.bounds.width / frame.width
        }
        let k = precise ? scale : Self.pointsPerLine
        return ScrollEvent(phase: number("phase")?.uintValue ?? 0, momentum: number("momentumPhase")?.uintValue ?? 0,
                           step: CGSize(width: CGFloat(number("scrollingDeltaX")?.doubleValue ?? 0) * k, height: CGFloat(number("scrollingDeltaY")?.doubleValue ?? 0) * k),
                           precise: precise, time: Self.time(of: e),
                           command: (number("modifierFlags")?.uintValue ?? 0) & (1 << 20) != 0)      // NSEventModifierFlagCommand
    }

    /// Where `event` is in `window`'s points, from AppKit (its window's content fills its frame, y runs up), when it is
    /// that window's event.
    static func place(of e: NSObject?, in window: UIWindow) -> CGPoint? {
        guard let e, let at = (e.value(forKey: "locationInWindow") as? NSValue)?.cgPointValue,
              let frame = ((e.value(forKey: "window") as? NSObject)?.value(forKey: "frame") as? NSValue)?.cgRectValue, frame.width > 0,
              abs(frame.width / max(frame.height, 1) - window.bounds.width / max(window.bounds.height, 1)) < 0.03,
              // Of its size too: another window of the app (Locate Missing Originals') may have the same shape.
              abs(frame.width / max(window.bounds.width, 1) / CGFloat(MacMetric.scale) - 1) < 0.05 else { return nil }
        let k = window.bounds.width / frame.width
        return CGPoint(x: at.x * k, y: (frame.height - at.y) * k)
    }

    /// The picture under the pointer, if one is and nothing is on it.
    private func begin(in window: UIWindow?) -> Session? {
        guard let window, let at = pointer[ObjectIdentifier(window)] else { return nil }
        entries.removeAll { $0.view == nil }
        for entry in entries.reversed() {
            guard let view = entry.view, view.window === window else { continue }
            if entry.accepts(window.convert(at, to: view)) { return Session(entry: entry, window: window) }
        }
        return nil
    }

    /// What the sorter says, to the picture it says it of.
    private func tell(_ acts: [ScrollSorter.Act]) {
        for act in acts {
            switch act {
            case .begin(let kind, let clicks):
                session = kind == .pinch ? pinchAt : scrollAt
                session?.scroll = MacScrollZoom.Scroll(kind: kind, clicks: clicks)
                deliver(.began)
            case .move(let step):
                guard let view = session?.entry.view else { session = nil; continue }
                // A pan is in the picture's own points: the page may be drawn larger than the window's (`InterfaceScale`).
                let drawn = session?.scroll.kind == .pan ? view.convert(view.bounds, to: session?.window).width / max(view.bounds.width, 1) : 1
                session?.scroll.travel.width += step.width / max(drawn, 0.01)
                session?.scroll.travel.height += step.height / max(drawn, 0.01)
                deliver(.changed)
            case .end:
                deliver(.ended)
                session = nil
            }
        }
    }

    private func deliver(_ phase: MacScrollZoom.Phase) {
        guard let s = session, let view = s.entry.view else { session = nil; return }
        let at = pointer[ObjectIdentifier(s.window)].map { s.window.convert($0, to: view) } ?? CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        s.entry.handler(phase, s.scroll, at)
    }
}

#if DEBUG
extension MacScrollMonitor {
    /// `--mac-drive`'s `pointer.picture`: the scroll's pointer put at the middle of the picture that takes a
    /// scroll (the last registered view that is shown), for events posted to the process, which carry no
    /// window and are never hovered.
    func debugAimAtPicture() {
        for entry in entries.reversed() {
            guard let view = entry.view, let window = view.window, !view.isHidden else { continue }
            let mid = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: window)
            guard entry.accepts(window.convert(mid, to: view)) else { continue }
            debugAim(at: mid, in: window)
            return
        }
        NSLog("macscroll aim: no picture takes a scroll")
    }

    /// The scroll's pointer at `p` in `window`'s points.
    func debugAim(at p: CGPoint, in window: UIWindow) {
        watchPointer(in: window)
        pointer[ObjectIdentifier(window)] = p
        pointerWindow = window
        NSLog("macscroll aim %.0f,%.0f", p.x, p.y)
    }
}

extension MacWheelRows {
    /// `--mac-drive`'s `pointer.row`: the scroll's pointer on the first card row shown.
    func debugAimAtRow() {
        for w in probes {
            guard let p = w.probe, let window = p.window, let scroll = p.scrollView, scroll.window != nil else { continue }
            let mid = scroll.convert(CGPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: window)
            NSLog("macscroll row offset %.0f of %.0f", scroll.contentOffset.x, scroll.contentSize.width)
            MacScrollMonitor.shared.debugAim(at: mid, in: window)
            return
        }
        NSLog("macscroll aim: no row")
    }
}

extension MacScrollZoom {
    /// `--log-scroll`: every scroll event a picture takes, and the zoom it made, in the log (checks only).
    static let logs = CommandLine.arguments.contains("--log-scroll")
    static func name(_ s: UIGestureRecognizer.State) -> String {
        switch s {
        case .began: "began"
        case .changed: "changed"
        case .ended: "ended"
        case .cancelled: "cancelled"
        case .failed: "failed"
        default: "other"
        }
    }
}
#endif

extension View {
    /// Mac only: a wheel or a two-finger scroll over this view, as `MacScrollZoom` tells it.
    func macScrollZoom(at place: MacScrollZoom.Place? = nil, _ onScroll: @escaping MacScrollZoom.Handler) -> some View {
        background(MacScrollZoom(onScroll: onScroll, place: place))
    }
}
