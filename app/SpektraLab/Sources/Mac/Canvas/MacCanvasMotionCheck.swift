//  MacCanvasMotionCheck.swift — how the canvas moves, in the running app (tools/canvas_motion_check.sh).
//
//      CFFIXED_USER_HOME=<scratch> SpektraLab --library real --defaults-suite <name> --import DIR \
//          --canvas-motion-check OUT [--canvas-motion-only record,…] [--capture-window DIR]
//
//  One flat picture with one black square at a known place in S (`tools/canvas_chart.py`), and each overlay in turn laid
//  on the square: a repair's ring, a brush dab's overlay, Compare's line, a picked watermark's handles.
//
//    - **bind**: the clock moved by hand through a zoom in and out, a dozen moments of each, the window read at each: the
//      rect the overlays are handed is the picture's, and what is drawn is under a screen pixel off its place.
//    - **anchor**: a zoom about a point: that point's drift at every moment, and the page's own commands and stops.
//    - **wheel**: a mouse's clicks (posted as a hand's): one motion, no frame back or still in it, about the pointer; turned
//      back in the middle of it; a smooth roll, direct.
//    - **turn**: a zoom turned back half way: no frame jumps. A zoom asked for stops soon, and not past where it stops.
//    - **pan**: a drag past an edge and its way back; no momentum. Two fingers on a trackpad: point for point both ways, no
//      zoom, a short stop, nothing at an edge or at the fit. Space over a lit brush: the drag pans, no stroke. A pinch
//      posted reaches AppKit's monitor and not UIKit's recognisers: that its phases are heard, and what the page's pinch is
//      then told, alone and under a pan. (`canvas_motion_selftest` holds the rest of who has the picture.)
//    - **still**: a trackpad's scroll over everything that is not the picture (the column, the browser, the bar,
//      the line under the picture), and one begun there whose pointer comes over the picture: the canvas does not move.
//    - **rail**: the column and the browser folded and opened: the picture's place every frame.
//    - **pace** (--front): the display's callbacks through each motion with the overlays on.
//    - **session**: zooms, pans at 100 % and changes of frame, twenty of each, for `footprint -p` beside it.
//    - **record**: nothing is judged here. Each overlay's zoom from fit to 100 % and back is run by the page's own
//      command (`MacDriver.zoomHundred`) while a recorder outside the app takes the window at the display's rate
//      (`tools/canvas_record.swift`); the times are printed on its clock. It works on any build, old or new.

#if DEBUG && targetEnvironment(macCatalyst)
/// One budget for the complete binding check. AppKit reports visible if
/// any part of the window is visible (NSWindowOcclusionStateVisible).
struct CanvasReadVisibility {
    enum Action: Equatable { case read, retry(Int), incomplete }
    private var retries = 0

    mutating func next(bits: Int?) -> Action {
        guard let bits, bits & 2 == 0 else { return .read }
        guard retries < 2 else { return .incomplete }
        retries += 1
        return .retry(retries)
    }
}
#endif

#if DEBUG && SPK_ENGINE && targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import QuartzCore
import UIKit

@MainActor
enum MacCanvasMotionCheck {
    static let tag = "canvas-motion-check"
    /// The square's middle in S.
    static let mark = MaskPoint(0.52, 0.48)

    /// The display's callbacks and the main thread's turns while an act runs.
    final class Pace: NSObject {
        private var link: CADisplayLink?
        private(set) var stamps: [CFTimeInterval] = []
        private(set) var refresh: CFTimeInterval = 1.0 / 120
        func start() {
            stamps = []
            let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 240, preferred: 240)
            l.add(to: .main, forMode: .common)
            link = l
        }
        func stop() { link?.invalidate(); link = nil }
        @objc private func tick(_ l: CADisplayLink) { stamps.append(l.timestamp); refresh = l.targetTimestamp - l.timestamp }
        /// The gaps between callbacks, in ms.
        var gaps: [Double] { zip(stamps.dropFirst(), stamps).map { ($0 - $1) * 1000 } }
        /// "n frames, median, worst; histogram" in whole refreshes.
        func words() -> String {
            let g = gaps
            guard !g.isEmpty else { return "no frames" }
            let r = g.sorted()[g.count / 2]
            var hist: [Int: Int] = [:]
            for x in g { hist[max(1, Int((x / r).rounded())), default: 0] += 1 }
            let h = hist.keys.sorted().map { "\($0)x:\(hist[$0]!)" }.joined(separator: " ")
            return String(format: "%d frames, median %.2f ms, worst %.2f ms, over one refresh %d [%@]", g.count, r, g.max()!, g.filter { $0 > 1.5 * r }.count, h)
        }
    }

    static func run(_ model: AppServices, arguments: [String] = CommandLine.arguments) {
        guard let i = arguments.firstIndex(of: "--canvas-motion-check"), i + 1 < arguments.count else { return }
        let out = URL(fileURLWithPath: arguments[i + 1], isDirectory: true)
        var only: Set<String> = []
        if let j = arguments.firstIndex(of: "--canvas-motion-only"), j + 1 < arguments.count { only = Set(arguments[j + 1].split(separator: ",").map(String.init)) }
        Task { await walk(model, out: out, only: only) }
    }

    static func say(_ s: String) { print("\(tag): \(s)"); fflush(stdout) }

    static func zoom(_ hundred: Bool) { NotificationCenter.default.post(name: MacDriver.zoomHundred, object: hundred) }

    /// A photograph of the library, open in Develop and developed.
    static func open(_ m: AppServices) async -> (LibraryFrame, OpenFrameSession)? {
        var photo: LibraryFrame?
        for _ in 0..<900 {
            if let p = m.library.frames.first(where: { !$0.isComposite && !$0.isDemo && $0.fileName.hasPrefix("chart") }), !p.develop.isBusy { photo = p; break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        MacLibraryUI.store(m).move.dismiss()
        guard let photo, let s = await MacMasksCheck.develop(m, photo.id) else { return nil }
        s.change { $0.params.effects.grain = 0; $0.params.effects.halation = 0; $0.params.effects.glare = 0 }
        await MacMasksCheck.settle(m)
        return (photo, s)
    }

    /// The canvas in the window's own share (top left), from the mask stage's or the picture's view.
    static func canvasInWindow() -> (CGRect, CGSize)? {
        guard let w = MacHIDPost.window else { return nil }
        // The scroll's probe is laid behind the canvas, exactly its size (`macScrollZoom`).
        return canvasView().map { ($0.convert($0.bounds, to: w), w.bounds.size) }
    }

    static func canvasView() -> UIView? {
        var found: UIView?
        func walk(_ v: UIView) {
            if v is MacScrollZoom.Probe, v.bounds.width > 200 { found = v }
            v.subviews.forEach(walk)
        }
        MacHIDPost.window.map(walk)
        return found
    }

    /// The window's points to one of the canvas's: the page is drawn at the interface's scale (`InterfaceScale`).
    static var windowPerPoint: CGFloat {
        guard let (c, _) = canvasInWindow(), let w = DevelopCanvas.seen?.room.area.width, w > 0 else { return 1 }
        return c.width / w
    }

    /// The canvas's point `p` in the window.
    static func inWindow(_ p: CGPoint) -> CGPoint {
        guard let (c, _) = canvasInWindow() else { return p }
        let k = windowPerPoint
        return CGPoint(x: c.minX + p.x * k, y: c.minY + p.y * k)
    }

    enum Overlay: String, CaseIterable { case repair, mask, compare, watermark }

    /// `overlay` alone on the square.
    static func lay(_ overlay: Overlay, _ m: AppServices, _ s: OpenFrameSession, _ id: UUID) async -> Bool {
        let tools = MaskTools.shared
        tools.putDown(); tools.held = false; tools.alone = false
        // Each alone: a repair heals the square away, and a layer's own develop would move under the next.
        s.pick(row: .film)
        s.change { $0.repairs = []; $0.layers = nil; $0.watermarks = [] }
        await MacMasksCheck.settle(m)
        switch overlay {
        case .repair:
            guard await MacRepairCheck.pressRepairButton(s) != nil else { return false }
            RepairTools.shared.tool = .dust; RepairTools.shared.dustSize = 0.02
            s.addRepair(spot: mark)
            guard await MacMasksCheck.until(30, every: 50, { (s.pickedRepairLayer?.count ?? 0) > 0 }) else { return false }
            s.repairSelection = s.pickedRepairLayer?.spots.last?.id
        case .mask:
            s.pick(row: .film)
            tools.setSettings(.brush, BrushSettings(radius: 0.012, hardness: 1, flow: 1))
            // Under the square, clear of it: twice the square's side down, at every zoom.
            MacMaskToolsCheck.stroke(s, id, [MaskPoint(mark.x, mark.y + 0.03), MaskPoint(mark.x + 0.0001, mark.y + 0.03)])
            tools.putDown(); tools.held = true
            guard s.layerPick.maskID != nil else { return false }
        case .compare:
            s.pick(row: .film)
            guard let dev = MacShellBar.shared.develop, !dev.compareOn else { return false }
            dev.compare()
            await MacMasksCheck.pause(1)
            guard let (c, _) = canvasInWindow(), let p = DevelopCanvas.probe else { return false }
            _ = p
            // The line dragged onto the square, by a hand's events: from the middle to 0.52 of the picture, at 100 %.
            zoom(true); await MacMasksCheck.pause(1)
            let w = (DevelopCanvas.probe?.zoom ?? 1) * (DevelopCanvas.seen?.room.fit.width ?? 0) * windowPerPoint
            _ = await MacHIDPost.drag(CGPoint(x: c.midX, y: c.midY + 60), CGPoint(x: c.midX + 0.02 * w, y: c.midY + 60))
            await MacMasksCheck.pause(0.4)
            lineOff = 0
            guard let v = seen(.compare) else { return false }
            lineOff = Double((v.overlay.x - v.square.x) / CanvasProbe.picture.width)
            zoom(false); await MacMasksCheck.pause(1)
        case .watermark:
            if MacShellBar.shared.develop?.compareOn == true { MacShellBar.shared.develop?.compare() }
            guard let png = markPNG(), case .success(let added) = await m.watermarks.add(png, name: "Motion") else { return false }
            // In shares of the short side of the picture as it is laid.
            let short = (DevelopCanvas.seen?.room.fit).map { Double($0.width / $0.height) } ?? 1.5
            let p = WatermarkPlacement(mark: added.mark.id, stage: .full, anchor: .tl, dx: mark.x * short, dy: mark.y, size: 0.05)
            s.change { $0.watermarks = [p] }
            s.pick(row: .watermark(p.id)); s.watermarkSelected = true
        }
        await MacMasksCheck.settle(m)
        await MacMasksCheck.pause(0.5)
        return true
    }

    /// The picture's width at the fit in a canvas of `size` (`DevelopCanvas.fitSize`, the 12-point inset).
    static func pictureWidth(_ size: CGSize, _ aspect: CGFloat) -> CGFloat {
        let inset = (12 * 10 / 9 / InterfaceScale.padTarget).rounded()
        return min(size.width - inset * 2, (size.height - inset * 2) * aspect)
    }

    /// A 2:1 mark, clear but for its two ends.
    private static func markPNG() -> Data? {
        let f = UIGraphicsImageRendererFormat(); f.scale = 1; f.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: 400, height: 200), format: f).pngData { c in
            UIColor.white.setFill()
            c.fill(CGRect(x: 0, y: 0, width: 24, height: 200)); c.fill(CGRect(x: 376, y: 0, width: 24, height: 200))
        }
    }

    private static func walk(_ m: AppServices, out: URL, only: Set<String>) async {
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        guard let (photo, s) = await open(m) else { say("FAIL no photograph developed"); exit(1) }
        say("open \(photo.fileName), \(photo.originalSize.width) x \(photo.originalSize.height)")
        if only.contains("record") { await record(m, photo, s, out: out); say("done"); exit(0) }
        for (name, part) in parts where only.isEmpty ? name != "pace" && name != "session" : only.contains(name) { await part(m, photo, s, out) }
        say("done"); exit(0)
    }

    static var failed = 0
    static func check(_ ok: Bool, _ what: String, _ detail: String = "") {
        if !ok { failed += 1 }
        say("\(ok ? "ok  " : "FAIL") \(what)\(detail.isEmpty ? "" : " -- \(detail)")")
    }

    typealias Part = (AppServices, LibraryFrame, OpenFrameSession, URL) async -> Void
    static let parts: [(String, Part)] = [("bind", bind), ("anchor", anchor), ("wheel", wheel), ("turn", turn), ("pan", pan), ("still", still), ("rail", rail), ("pages", pages),
                                          ("pace", pace), ("session", session)]

    // MARK: record

    static func record(_ m: AppServices, _ photo: LibraryFrame, _ s: OpenFrameSession, out: URL) async {
        say("FRONT \(ProcessInfo.processInfo.processIdentifier)")
        let front = await MacMasksCheck.until(20, every: 100) { UIApplication.shared.applicationState == .active }
        say("the app is \(front ? "in front" : "NOT in front (application state \(UIApplication.shared.applicationState.rawValue))")")
        // The full render first, so no develop runs under a zoom that is being looked at.
        zoom(true); await MacMasksCheck.pause(1); await MacMasksCheck.settle(m); await MacMasksCheck.pause(4); await MacMasksCheck.settle(m)
        zoom(false); await MacMasksCheck.pause(1)
        guard let (c, w) = canvasInWindow() else { say("FAIL no canvas"); return }
        try? "\(c.minX / w.width) \(c.minY / w.height) \(c.width / w.width) \(c.height / w.height)".write(to: out.appendingPathComponent("canvas.txt"), atomically: true, encoding: .utf8)
        _ = await MacMasksCheck.until(20, every: 100) { FileManager.default.fileExists(atPath: out.appendingPathComponent("recording").path) }
        for overlay in Overlay.allCases {
            guard await lay(overlay, m, s, photo.id) else { say("FAIL \(overlay.rawValue) could not be laid"); continue }
            MacWindowCapture.capture(named: "rest-\(overlay.rawValue)")
            await MacMasksCheck.pause(0.6)
            for way in [true, false] {
                let pace = Pace(); pace.start()
                try? await Task.sleep(for: .milliseconds(200))
                say(String(format: "PHASE %@ %@ %.6f", overlay.rawValue, way ? "in" : "out", CACurrentMediaTime()))
                zoom(way)
                await MacMasksCheck.pause(0.6)
                pace.stop()
                say("pace \(overlay.rawValue) \(way ? "in" : "out"): \(pace.words())")
                await MacMasksCheck.pause(1.2)
            }
        }
        try? "".write(to: out.appendingPathComponent("recorded"), atomically: true, encoding: .utf8)
        await MacMasksCheck.pause(1)
    }

    // MARK: reading the window

    /// The canvas as it is drawn now, at two pixels a point, and the middles of the square and of the overlay in the
    /// canvas's points: the pixels' own centroid, so a soft edge weighs the same on every side.
    static func seen(_ overlay: Overlay) -> (square: CGPoint, overlay: CGPoint, image: UIImage)? {
        guard let (c, _) = canvasInWindow(), let w = MacHIDPost.window else { return nil }
        let f = UIGraphicsImageRendererFormat(); f.scale = 2; f.opaque = true; f.preferredRange = .standard
        let image = UIGraphicsImageRenderer(size: c.size, format: f).image { _ in
            w.drawHierarchy(in: CGRect(x: -c.minX, y: -c.minY, width: w.bounds.width, height: w.bounds.height), afterScreenUpdates: true)
        }
        guard let cg = image.cgImage, let p = MacMaskToolsCheck.pixels(cg) else { return nil }
        let at = CanvasProbe.picture.insetBy(dx: 3, dy: 3), k = 2 * windowPerPoint
        let xs = max(0, Int(at.minX * k))..<max(1, min(p.w, Int(at.maxX * k))), ys = max(0, Int(at.minY * k))..<max(1, min(p.h, Int(at.maxY * k)))
        guard !xs.isEmpty, !ys.isEmpty else { return nil }
        // Only about the square's place in the picture: the canvas's own notes are dark and white too.
        let whole = CanvasProbe.picture, here = CGPoint(x: whole.minX + mark.x * whole.width, y: whole.minY + mark.y * whole.height)
        func about(_ share: Double) -> (Range<Int>, Range<Int>) {
            let d = Double(whole.width) * share
            func cut(_ r: Range<Int>, _ m: Double) -> Range<Int> { let a = max(r.lowerBound, Int((m - d) * Double(k))); return a..<max(a, min(r.upperBound, Int((m + d) * Double(k)))) }
            return (cut(xs, here.x), cut(ys, here.y))
        }
        func middle(_ weight: (Double, Double, Double) -> Double, within share: Double, rows: Range<Int>? = nil, columns: Range<Int>? = nil) -> (CGPoint, Double)? {
            var n = 0.0, sx = 0.0, sy = 0.0
            let (xs, ys) = about(share)
            for y in rows ?? ys {
                for x in columns.map({ xs.clamped(to: $0) }) ?? xs {
                    let i = 4 * (y * p.w + x), v = weight(Double(p.px[i]), Double(p.px[i + 1]), Double(p.px[i + 2]))
                    if v > 0 { n += v; sx += v * (Double(x) + 0.5); sy += v * (Double(y) + 0.5) }
                }
            }
            return n > 3 ? (CGPoint(x: sx / n / k, y: sy / n / k), n) : nil
        }
        // Darker than the flat grey by a third and more: the square (an outline's shade is lighter than that and lies evenly round it).
        guard let square = middle({ r, g, b in max(0, 60 - max(r, g, b)) / 60 }, within: 0.008)?.0 else { return nil }
        let over: CGPoint?
        switch overlay {
        case .repair: over = middle({ r, g, b in r - b > 60 && g - b > 25 ? min((r - b) / 110, 1) : 0 }, within: 0.03)?.0
        case .mask: over = middle({ r, g, b in r - g > 24 && r - b > 24 ? min((r - g) / 70, 1) : 0 }, within: 0.036)?.0
        // The line where it crosses the square: white on black.
        case .compare:
            // Its round grip stays in the middle of the canvas, and the picture's square passes under it: where the grip's
            // white rim lies across the square it is read for the line (1.2 px off with every rect exact, 2026-12-22), and just inside it the disc's shade
            // hides the square's edge (1.6 px, 2026-12-23).
            if let area = DevelopCanvas.seen?.room.area {
                let grip = (max(whole.minY, 0) + min(whole.maxY, area.height)) / 2, side = whole.width * 0.004 + 4.5
                if abs(abs(Double(here.y - grip)) - Double(CompareLine.grip)) < Double(side) { return nil }
            }
            let half = Double(CanvasProbe.picture.width) * 0.004 * Double(k), y = Double(square.y) * Double(k)
            over = middle({ r, g, b in min(r, g, b) > 90 ? min(r, g, b) / 255 : 0 }, within: 0.01, rows: max(0, Int(y - half))..<max(1, Int(y + half)))?.0
        // The mark's two ends are far apart, so one edge column counted at one end and not at the other moved their common
        // middle by 2 to 3 pixels: each end's own middle, weighed by how white it is over the grey, and half way between.
        case .watermark:
            let white: (Double, Double, Double) -> Double = { r, g, b in min(max(min(r, g, b) - 135, 0) / 120, 1) }
            let split = Int((square.x * k).rounded())
            let left = middle(white, within: 0.03, columns: 0..<split)?.0, right = middle(white, within: 0.03, columns: split..<p.w)?.0
            over = left.flatMap { l in right.map { CGPoint(x: (l.x + $0.x) / 2, y: (l.y + $0.y) / 2) } }
        }
        return over.map { (square, $0, image) }
    }

    /// Where `overlay` should be from the square, in the canvas's points, on a picture as large as it is now.
    static func meant(_ overlay: Overlay) -> CGPoint { CGPoint(x: overlay == .compare ? lineOff * CanvasProbe.picture.width : 0, y: overlay == .mask ? 0.03 * CanvasProbe.picture.height : 0) }

    /// How far from the square's middle the hand left Compare's line, a share of the picture (read at 100 %, at rest).
    static var lineOff = 0.0

    static func turnLoop() async { for _ in 0..<2 { try? await Task.sleep(for: .milliseconds(12)) } }

    // MARK: the parts

    /// The check's window over the others, or back under them; the app is never activated, so the keys stay where they are.
    /// **Read covered, a window is not what a person sees** (2026-12-23): a large ring is a layer of its own that takes its
    /// new pixels when the window server composites it, which it does not do for a window wholly behind others. There
    /// `drawHierarchy` read a ring 112 points off that `screencapture` had on its place; in view, 0.28 at most.
    private static func visibleForReading(_ window: NSObject?, budget: inout CanvasReadVisibility) async -> Bool {
        guard let window else { return true }
        func bits() -> Int? { (window.value(forKey: "occlusionState") as? NSNumber)?.intValue }
        while true {
            switch budget.next(bits: bits()) {
            case .read:
                return true
            case .retry(let attempt):
                say("another window covers the canvas, retrying visibility (\(attempt)/2)")
                _ = window.perform(NSSelectorFromString("orderFrontRegardless"), with: nil)
                _ = await MacMasksCheck.until(3, every: 50) { (bits() ?? 2) & 2 != 0 }
                await turnLoop()
            case .incomplete:
                say("OCCLUDED bind: cannot read the covered window after two retries")
                return false
            }
        }
    }

    static func bind(_ m: AppServices, _ photo: LibraryFrame, _ s: OpenFrameSession, _ out: URL) async {
        let window = MacHIDPost.window.flatMap { MacDisplay.nsWindow(for: $0) }
        _ = window?.perform(NSSelectorFromString("orderFrontRegardless"), with: nil)
        defer {
            CanvasClock.byHand = false
            _ = window?.perform(NSSelectorFromString("orderBack:"), with: nil)
        }
        var visibility = CanvasReadVisibility()
        await turnLoop()
        guard await visibleForReading(window, budget: &visibility) else { return }
        zoom(true); await DevelopCanvas.landed(); await MacMasksCheck.pause(4); await MacMasksCheck.settle(m)
        zoom(false); await DevelopCanvas.landed(); await MacMasksCheck.pause(1)
        // `--canvas-motion-overlays repair,repair`: these alone, as often as they are named.
        let args = CommandLine.arguments, i = args.firstIndex(of: "--canvas-motion-overlays")
        let named = i.flatMap { $0 + 1 < args.count ? args[$0 + 1].split(separator: ",").compactMap { Overlay(rawValue: String($0)) } : nil }
        for overlay in named ?? Overlay.allCases {
            guard await lay(overlay, m, s, photo.id) else { check(false, "bind: \(overlay.rawValue) is laid"); continue }
            for way in [true, false] {
                CanvasClock.byHand = true
                zoom(way)
                await turnLoop()
                guard let clock = DevelopCanvas.seen?.clock else {
                    CanvasClock.byHand = false
                    check(false, "bind: the canvas's clock"); continue
                }
                var worstRect = 0.0, worstSeen = 0.0, moved: Set<Int> = [], line: [String] = [], read = 0
                for t in [0.01, 0.03, 0.05, 0.07, 0.09, 0.115, 0.14, 0.17, 0.2, 0.25, 0.32, 0.42] {
                    clock.step(to: t)
                    await turnLoop()
                    // A window can also be covered *after* the initial zoom.
                    // Hold the existing clock position. A bad reading already
                    // observed in this loop is still a failure, never a skip.
                    guard await visibleForReading(window, budget: &visibility) else {
                        if worstRect >= 0.01 || worstSeen > 1 {
                            check(false, "bind: \(overlay.rawValue) failed before the window was covered")
                        }
                        clock.step(to: 3)
                        return
                    }
                    let a = CanvasProbe.picture, b = CanvasProbe.overlays
                    worstRect = max(worstRect, abs(a.minX - b.minX), abs(a.minY - b.minY), abs(a.width - b.width), abs(a.height - b.height))
                    moved.insert(Int(a.width))
                    guard let v = seen(overlay) else { line.append(String(format: "%.0fms unread", t * 1000)); continue }
                    let want = meant(overlay)
                    let dx = Double(v.overlay.x - v.square.x - want.x), dy = overlay == .compare || overlay == .watermark ? 0 : Double(v.overlay.y - v.square.y - want.y)
                    read += 1
                    // The screen's pixels: 1.54 to a point of the page (the 0.77 trap).
                    let off = hypot(dx, dy) * 1.54
                    if off > worstSeen { worstSeen = off; if off > 1 { try? v.image.pngData()?.write(to: out.appendingPathComponent("bind-\(overlay.rawValue)-\(way ? "in" : "out")-\(Int(t * 1000)).png")) } }
                    line.append(String(format: "%.0fms %.2f", t * 1000, off))
                }
                clock.step(to: 3)
                CanvasClock.byHand = false
                await turnLoop()
                let word = "bind: \(overlay.rawValue), \(way ? "to 100 %" : "to the fit")"
                check(moved.count >= 9, "\(word): the picture moves through the zoom", "\(moved.count) sizes of 12 moments")
                check(worstRect < 0.01, "\(word): the overlays are handed the picture's own rect", String(format: "worst %.3f pt", worstRect))
                check(read >= 8 && worstSeen <= 1, "\(word): what is drawn is on its place in the picture, within a screen pixel",
                      String(format: "worst %.2f px, %d of 12 read: ", worstSeen, read) + line.joined(separator: " "))
            }
        }
        _ = await lay(.repair, m, s, photo.id)
        s.pick(row: .film); s.change { $0.repairs = [] }
        await MacMasksCheck.settle(m)
    }

    /// The zoom's own percentages, by the page's keys as the window registers them.
    private static func press(_ key: String) {
        MacShortcutRegistry.shared.perform(UIKeyCommand(title: "", action: #selector(AppDelegate.spkShortcut(_:)), input: key, modifierFlags: key == "," || key == "." ? [] : .command))
    }

    static func anchor(_ m: AppServices, _ photo: LibraryFrame, _ s: OpenFrameSession, _ out: URL) async {
        zoom(false); await DevelopCanvas.landed()
        guard let c = DevelopCanvas.seen, let clock = c.clock, let own = DevelopCanvas.own else { return check(false, "anchor: the canvas") }
        // About a point of the picture: the same point of it is there at every moment.
        let room = c.room, r0 = clock.shown(in: room)
        let p = CGPoint(x: r0.midX + r0.width * 0.21, y: r0.midY - r0.height * 0.17)
        func under(_ r: CGRect) -> CGPoint { CGPoint(x: (p.x - r.minX) / r.width, y: (p.y - r.minY) / r.height) }
        let n = under(r0)
        for way in [true, false] {
            CanvasClock.byHand = true
            let from = clock.now
            let z: CGFloat = way ? own : own * 0.6
            clock.go(to: room.zoomed(from, to: z, about: p), CanvasMotion.settle, about: p, in: room)
            var worst = 0.0
            for k in 1...40 {
                clock.step(to: Double(k) * 0.0125)
                await Task.yield()
                let r = clock.shown(in: room)
                worst = max(worst, Double(hypot(r.minX + n.x * r.width - p.x, r.minY + n.y * r.height - p.y)))
            }
            clock.step(to: 3); CanvasClock.byHand = false
            check(worst < 0.5, "anchor: the point zoomed about stays there, \(way ? "in" : "out")", String(format: "worst drift %.3f pt in 40 moments, to %.2fx", worst, z))
        }
        // The keys: the stops, up and down, and what the readout says at each.
        press(","); await DevelopCanvas.landed()
        var up: [String] = [], down: [String] = []
        func word() -> String { ZoomReadout.words(DevelopCanvas.probe?.zoom ?? 0, own: DevelopCanvas.own ?? 1) }
        for _ in 0..<8 { press("="); await DevelopCanvas.landed(); if up.last != word() { up.append(word()) } }
        MacWindowCapture.capture(named: "readout")
        for _ in 0..<8 { press("-"); await DevelopCanvas.landed(); if down.last != word() { down.append(word()) } }
        let named: Set<String> = ["25 %", "33 %", "50 %", "67 %", "100 %", "200 %"]
        check(!up.isEmpty && up.allSatisfy(named.contains) && up.last == "200 %", "anchor: ⌘+ walks the named stops to 200 %, the largest zoom", up.joined(separator: " · "))
        check(down.last == L("Fit") && down.dropLast().allSatisfy(named.contains) && Set(down.dropLast()) == Set(up.dropLast()), "anchor: ⌘− walks them back to the fit", down.joined(separator: " · "))
        press("."); await DevelopCanvas.landed()
        check(word() == "100 %", "anchor: Actual Size is one of the original's pixels to one of the screen's", word())
        press(","); await DevelopCanvas.landed()
        check(DevelopCanvas.probe?.zoom == 1 && DevelopCanvas.probe?.offset == .zero, "anchor: Fit is the fit")
    }

    /// The viewport at every frame of `act` until it has landed.
    static func track(_ seconds: Double = 0.3, _ act: () async -> Void) async -> [(t: Double, v: DevelopCanvas.Probe)] {
        let log = Log(); log.start()
        await act()
        try? await Task.sleep(for: .seconds(seconds))
        await DevelopCanvas.landed()
        log.stop()
        return log.seen
    }
    private final class Log: NSObject {
        private var link: CADisplayLink?
        var seen: [(t: Double, v: DevelopCanvas.Probe)] = []
        func start() { let l = CADisplayLink(target: self, selector: #selector(tick(_:))); l.preferredFrameRateRange = .init(minimum: 60, maximum: 240, preferred: 240); l.add(to: .main, forMode: .common); link = l }
        func stop() { link?.invalidate(); link = nil }
        // Each frame by the time the display shows it, read once every link of this turn has run: this link may be called before
        // the canvas's own, and read then it had the frame before under this one's time. After a missed frame
        // that puts three frames' way over the time of two (the likely cause of the turn row's one red in ten, 2026-12-22, whose
        // path was not kept).
        @objc func tick(_ l: CADisplayLink) {
            let shows = l.targetTimestamp
            DispatchQueue.main.async { MainActor.assumeIsolated { if let p = DevelopCanvas.probe { self.seen.append((shows, p)) } } }
        }
    }
    /// The largest step of the zoom's logarithm between two frames, and how many frames of the motion stood still or went back.
    static func steps(_ s: [(t: Double, v: DevelopCanvas.Probe)]) -> (largest: Double, back: Int, still: Int, moving: Int) {
        let l = s.map { log(Double($0.v.zoom)) }, d = zip(l.dropFirst(), l).map { $0 - $1 }
        guard let a = d.firstIndex(where: { abs($0) > 1e-5 }), let b = d.lastIndex(where: { abs($0) > 1e-5 }) else { return (0, 0, 0, 0) }
        let run = d[a...b]
        return (run.map(abs).max() ?? 0, run.filter { $0 < -1e-4 }.count, run.filter { abs($0) <= 1e-6 }.count, run.count)
    }

    static func wheel(_ m: AppServices, _ photo: LibraryFrame, _ s: OpenFrameSession, _ out: URL) async {
        zoom(false); await DevelopCanvas.landed()
        guard let seen = DevelopCanvas.seen, let clock = seen.clock, let own = DevelopCanvas.own else { return check(false, "wheel: the canvas") }
        let r0 = clock.shown(in: seen.room), p = CGPoint(x: r0.midX + r0.width * 0.12, y: r0.midY + r0.height * 0.1), at = inWindow(p)
        // From a zoom where the picture covers the canvas both ways. Under it the clamp keeps the shorter side in the middle,
        // so the pointer's point cannot stay on that side, and should not (from 1.8x in a tall canvas: 18 pt, all of it down).
        let room = seen.room, covers = max(room.area.width / room.fit.width, room.area.height / room.fit.height)
        let start = room.zoomed(.fit, to: min(covers * 1.05, own * 0.4), about: p)
        clock.go(to: start, nil, about: p, in: room)
        await MacMasksCheck.pause(0.3)
        let a = clock.shown(in: seen.room), n = CGPoint(x: (p.x - a.minX) / a.width, y: (p.y - a.minY) / a.height), z0 = Double(clock.now.zoom)
        let run = await track { if !(await MacHIDPost.scroll(at, dy: 1, count: 6, .wheel)) { say("UNREACHED wheel: the clicks were not posted") } }
        let k = steps(run), end = clock.shown(in: seen.room)
        func gone(_ v: DevelopCanvas.Probe) -> Double {
            let r = seen.room.shown(CanvasViewport(zoom: v.zoom, offset: v.offset))
            let x = r.minX + n.x * r.width - p.x, y = r.minY + n.y * r.height - p.y
            return Double(hypot(x, y))
        }
        let drift = run.map { gone($0.v) }.max() ?? 99
        // Where the app was told the pointer is, against where it was posted: a posted event's place is AppKit's to round.
        let told = canvasView().flatMap { MacScrollMonitor.shared.pointer(over: $0) }
        let off = told.map { Double(hypot($0.x - p.x, $0.y - p.y)) } ?? .nan
        // The one point that is in the same place before and after, and how far any frame takes it from there.
        let s = end.width / a.width, fixed = CGPoint(x: (end.minX - a.minX * s) / (1 - s), y: (end.minY - a.minY * s) / (1 - s))
        let q = CGPoint(x: (fixed.x - a.minX) / a.width, y: (fixed.y - a.minY) / a.height)
        let slip = run.map { f -> Double in
            let r = seen.room.shown(CanvasViewport(zoom: f.v.zoom, offset: f.v.offset))
            return Double(hypot(r.minX + q.x * r.width - fixed.x, r.minY + q.y * r.height - fixed.y))
        }.max() ?? 99
        let from = Double(hypot(fixed.x - p.x, fixed.y - p.y))
        let went = log(Double(clock.now.zoom) / z0)
        check(went > 0.05 && k.moving > 20, "wheel: six clicks zoom in", String(format: "×%.2f over %d frames", exp(went), k.moving))
        // A click is a step of the target; the picture takes it over many frames, none of them a jump, none back, none still.
        check(k.largest < went / 6 * 0.5 && k.back == 0 && k.still <= 1, "wheel: they are one zoom, not six",
              String(format: "largest step %.3f of a click's %.3f; %d frames back, %d still", k.largest, went / 6, k.back, k.still))
        // A screen pixel is 0.65 pt of the page: the point held is the pointer's, and nothing slips from it on the way.
        check(slip < 0.05 && from < 0.65, "wheel: about the pointer all the way",
              String(format: "the point held is %.3f pt from where the pointer was posted (the app was told %.3f), and slips %.3f pt; the posted point drifts %.3f; ended at %.0f × %.0f",
                     from, off, slip, drift, end.width, end.height))
        // Turned back while it is still on its way, from where three clicks more do not reach the largest zoom.
        clock.go(to: start, nil, about: p, in: room)
        await MacMasksCheck.pause(0.3)
        let z1 = clock.now.zoom
        let back = await track {
            async let up = MacHIDPost.scroll(at, dy: 1, count: 3, .wheel)
            _ = await up
            _ = await MacHIDPost.scroll(at, dy: -1, count: 3, .wheel)
        }
        let kb = steps(back)
        check(kb.largest < 0.08 && abs(clock.now.zoom / z1 - 1) < 0.02, "wheel: turned back, it comes back to where it was with no jump",
              String(format: "largest step %.3f; %.3fx → %.3fx", kb.largest, z1, clock.now.zoom))
        // A mouse whose driver rolls smoothly, with a momentum alone: a wheel still, and it zooms.
        let z2 = clock.now.zoom
        let roll = await track { _ = await MacHIDPost.scroll(at, dy: -20, count: 12, .momentum) }
        check(clock.now.zoom < z2 * 0.9, "wheel: a smooth roll with no fingers under it zooms, direct", String(format: "%.2fx → %.2fx over %d frames", z2, clock.now.zoom, steps(roll).moving))
        zoom(false); await DevelopCanvas.landed()
    }

    static func turn(_ m: AppServices, _ photo: LibraryFrame, _ s: OpenFrameSession, _ out: URL) async {
        zoom(false); await DevelopCanvas.landed()
        // A jump is a step the canvas's own curve has no speed for in the time the display took over it. The bar is the curve's own
        // (from the fit to 100 %, the farthest there is), and the time is the display's, not the clock's: a clock that skips,
        // catches up or cuts is over the bar. A frame the display missed is a longer time and a step to match, a late frame
        // and not a jump; it is said in the row, and `--pace` is where it is graded.
        guard let own = DevelopCanvas.own else { return check(false, "turn: the canvas") }
        let bar = CanvasPath.peak(CanvasMotion.settle, over: log(Double(max(own, 1.5))))
        // As it comes, and with the main thread held over three of the display's frames just as it is turned.
        for held in [false, true] {
            let run = await track {
                zoom(true)
                try? await Task.sleep(for: .milliseconds(90))
                if held { Thread.sleep(forTimeInterval: 0.026) }
                zoom(false)
            }
            let path = run.map { (t: $0.t, zoom: Double($0.v.zoom)) }, k = CanvasPath.fastest(path), top = path.map(\.zoom).max() ?? 1
            let late = zip(path.dropFirst(), path).map { $0.t - $1.t }.max() ?? 0
            try? path.map { String(format: "%.5f,%.5f", $0.t, $0.zoom) }.joined(separator: "\n")
                .write(to: out.appendingPathComponent("turn\(held ? "-held" : "").csv"), atomically: true, encoding: .utf8)
            check(top > 1.3 && k.speed <= bar * 1.05, "turn: a zoom turned back half way turns, it does not jump\(held ? ", with frames missed at the turn" : "")",
                  String(format: "reached %.2fx, fastest %.1f a second (%.3f in %.1f ms), the curve's own %.1f; longest frame %.1f ms", top, k.speed, k.step, k.gap * 1000, bar, late * 1000))
            await DevelopCanvas.landed()
        }
        check(DevelopCanvas.probe?.atRest == true, "turn: and it lands")
        zoom(false); await DevelopCanvas.landed()
        // How long a zoom asked for takes, and how long the last of it creeps: from the frame it is half a point from home.
        for up in [true, false] {
            let run = await track { zoom(up); try? await Task.sleep(for: .milliseconds(1100)) }
            let long = Double(max(DevelopCanvas.seen?.room.fit.width ?? 0, DevelopCanvas.seen?.room.fit.height ?? 0)), end = Double(run.last?.v.zoom ?? 1)
            let first = run.first { abs(log(Double($0.v.zoom) / Double(run[0].v.zoom))) > 1e-6 }?.t ?? 0
            let home = run.last { abs(Double($0.v.zoom) - end) * long > 0.5 }?.t ?? 0, last = run.last { !$0.v.atRest }?.t ?? 0
            let past = run.map { (Double($0.v.zoom) - end) * long * (up ? 1 : -1) }.max() ?? 0
            check(last - first < 0.3 && past < 0.5, "turn: a zoom \(up ? "in" : "home") stops: soon, and not past where it stops",
                  String(format: "within half a point after %.0f ms, at rest after %.0f; at most %.1f pt past it", (home - first) * 1000, (last - first) * 1000, past))
        }
    }

    static func pan(_ m: AppServices, _ photo: LibraryFrame, _ s: OpenFrameSession, _ out: URL) async {
        s.pick(row: .film)
        zoom(true); await DevelopCanvas.landed(); await MacMasksCheck.pause(0.5)
        guard let (c, _) = canvasInWindow(), let seen = DevelopCanvas.seen, let clock = seen.clock else { return check(false, "pan: the canvas") }
        let mid = CGPoint(x: c.midX, y: c.midY), k = windowPerPoint
        func drag(_ by: CGSize) async -> [(t: Double, v: DevelopCanvas.Probe)] {
            await track { if !(await MacHIDPost.drag(mid, CGPoint(x: mid.x + by.width * k, y: mid.y + by.height * k), steps: 12)) { say("UNREACHED pan: the drag was not posted") } }
        }
        let before = clock.now.offset
        let run = await drag(CGSize(width: 90, height: -50))
        let went = CGSize(width: clock.now.offset.width - before.width, height: clock.now.offset.height - before.height)
        check(abs(went.width - 90) < 11 && abs(went.height + 50) < 11, "pan: the picture goes with the hand and stays where it is let go (no momentum)", "\(went), \(run.count) frames")
        // Far past the left edge: a third of the way out there, then back.
        let limit = seen.room.clamped(CGSize(width: 1e5, height: clock.now.offset.height), zoom: clock.now.zoom)
        clock.go(to: CanvasViewport(zoom: clock.now.zoom, offset: limit), nil, about: .zero, in: seen.room)
        await MacMasksCheck.pause(0.2)
        let past = await drag(CGSize(width: 150, height: 0)), most = past.map(\.v.offset.width).max() ?? 0
        check(most > limit.width + 20 && most < limit.width + 80 && abs(clock.now.offset.width - limit.width) < 0.5, "pan: past an edge it follows at a third and comes back",
              String(format: "%.0f out, back to %.1f of the edge", most - limit.width, clock.now.offset.width - limit.width))
        // Two fingers on a trackpad. AppKit's points are larger than the page's: a posted one is this many of them.
        let scale = Double(k > 0 ? 1 / (0.77 * k) : 0), z = clock.now.zoom
        func home() async { clock.go(to: CanvasViewport(zoom: z), nil, about: .zero, in: seen.room); await MacMasksCheck.pause(0.2) }
        func fingers(_ dx: Int, _ dy: Int, _ kind: MacHIDPost.Scroll, command: Bool = false) async -> [(t: Double, v: DevelopCanvas.Probe)] {
            await track { if !(await MacHIDPost.scroll(mid, dx: dx, dy: dy, count: 10, kind, command: command)) { say("UNREACHED pan: the scroll was not posted") } }
        }
        await home()
        let two = await fingers(6, -9, .glide), end = clock.now
        let least = CGSize(width: 60 * scale, height: -90 * scale), most2 = 1 + CanvasMotion.lift.seconds / 4 / 0.16
        check(end.zoom == z && two.allSatisfy { $0.v.zoom == z }, "pan: two fingers never zoom", String(format: "%.3fx → %.3fx", z, end.zoom))
        // A pinch, as the trackpad has it: the picture zooms once it is one (5 %), by the rest, about the pointer, and stays there.
        func pinch(_ by: Double, _ count: Int = 12, panning: Bool = false, cut: Bool = false) async -> [(t: Double, v: DevelopCanvas.Probe)] {
            MacScrollMonitor.shared.magnifies = []
            return await track { if !(await MacHIDPost.pinch(mid, by: by, count: count, panning: panning, cut: cut)) { say("UNREACHED pan: the pinch was not posted") } }
        }
        let half = seen.room.zoomed(.fit, to: max(z * 0.5, 1.6), about: CGPoint(x: seen.room.area.width / 2, y: seen.room.area.height / 2))
        func back(_ v: CanvasViewport) async { clock.go(to: v, nil, about: .zero, in: seen.room); await MacMasksCheck.pause(0.3) }
        for (cut, words) in [(false, ""), (true, ", its beginning and end lost")] {
            await back(half)
            let run = await pinch(0.015, cut: cut), heard = MacScrollMonitor.shared.magnifies, want = 9 * log(1.015), got = log(Double(clock.now.zoom / half.zoom))
            check(heard.count >= 12 && abs(got - want) < 0.002, "pan: a pinch\(words) zooms the picture by what it is past 5 %, and no further once let go",
                  String(format: "×%.3f, the fingers ×%.3f; phases %@", exp(got), exp(want), heard.map(String.init).joined(separator: " ")))
            let first = run.first { $0.v.zoom != half.zoom }.map { log(Double($0.v.zoom / half.zoom)) } ?? 9
            check(first < 0.035, "pan: with no jump as it begins\(words)", String(format: "the first step seen ×%.4f", exp(first)))
        }
        await back(half)
        let slight = await pinch(0.01, 4)
        check(slight.allSatisfy { $0.v.zoom == half.zoom }, "pan: fingers that spread by 4 % do not zoom")
        // Out from a corner: never off its bounds on the way, so nothing to jump home to.
        await back(seen.room.clamped(CanvasViewport(zoom: half.zoom, offset: CGSize(width: 1e5, height: 1e5))))
        let out1 = await pinch(-0.02), off = out1.map { p -> Double in
            let v = CanvasViewport(zoom: p.v.zoom, offset: p.v.offset), c = seen.room.clamped(v)
            return Double(hypot(v.offset.width - c.offset.width, v.offset.height - c.offset.height))
        }.max() ?? 99
        check(off < 0.01 && clock.now.zoom < half.zoom * 0.9, "pan: a pinch out from a corner keeps the picture inside", String(format: "×%.3f, at most %.2f pt off", clock.now.zoom / half.zoom, off))
        // Begun as two fingers pan, and over before they rest: the pan's.
        await back(half)
        let under = await pinch(0.01, panning: true)
        check(under.allSatisfy { $0.v.zoom == half.zoom } && clock.now.offset.height < half.offset.height - 20, "pan: fingers that spread a little as they pan do not zoom",
              String(format: "×%.4f, moved %.0f pt", clock.now.zoom / half.zoom, clock.now.offset.height - half.offset.height))
        // Two fingers the moment a zoom is asked for: it goes on, and they have the picture.
        await back(.fit)
        let hurried = await track { zoom(true); _ = await MacHIDPost.scroll(mid, dx: 0, dy: -9, count: 10, .glide) }
        check(abs(clock.now.zoom / z - 1) < 0.001 && clock.now.offset.height < -60 * scale, "pan: two fingers on a zoom's way pan, and the zoom lands",
              String(format: "×%.3f of it, moved %.0f pt over %d frames", clock.now.zoom / z, clock.now.offset.height, hurried.count))
        await back(CanvasViewport(zoom: z))
        await home()
        let share = CGSize(width: end.offset.width / least.width, height: end.offset.height / least.height)
        check(share.width > 0.98 && share.width < most2 && share.height > 0.98 && share.height < most2, "pan: the picture goes with two fingers, both ways, and stops soon after them",
              String(format: "the fingers %.0f, %.0f pt; the picture %.0f, %.0f", least.width, least.height, end.offset.width, end.offset.height))
        // While they are down: where they are. The share of the travel in, against the picture's, by the largest step.
        let steps2 = zip(two.dropFirst(), two).map { hypot($0.v.offset.width - $1.v.offset.width, $0.v.offset.height - $1.v.offset.height) }
        let turnsBack = zip(two.dropFirst(), two).contains { $0.v.offset.width - $1.v.offset.width < -0.01 || $0.v.offset.height - $1.v.offset.height > 0.01 }
        let moving = two.filter { !$0.v.atRest }.map(\.t), lasts = (moving.last ?? 0) - (moving.first ?? 0)
        check(!turnsBack && lasts < 0.55, "pan: it does not turn back, nor creep", String(format: "largest step %.1f pt; %.0f ms from the first of 10 events to rest", steps2.max() ?? 0, lasts * 1000))
        let edge = seen.room.clamped(CGSize(width: 1e5, height: 0), zoom: z)
        clock.go(to: CanvasViewport(zoom: z, offset: edge), nil, about: .zero, in: seen.room); await MacMasksCheck.pause(0.2)
        let against = await fingers(12, 0, .glide)
        check(against.allSatisfy { abs($0.v.offset.width - edge.width) < 0.01 && abs($0.v.offset.height) < 0.01 }, "pan: against an edge it does not drift")
        zoom(false); await DevelopCanvas.landed()
        let fit = await fingers(8, -8, .glide)
        check(fit.allSatisfy { $0.v.zoom == 1 && $0.v.offset == .zero }, "pan: at the fit two fingers move nothing")
        // The same fingers with Command down zoom: 90 pt of travel is this much (a zoom's travel is in the window's points, at
        // any interface scale), and the momentum after it none.
        let byCommand = await fingers(0, 9, .glide, command: true), into = clock.now.zoom, want = exp(90 / 0.77 * Double(ScrollSorter.perPoint))
        check(abs(log(into / want)) < 0.05 && !byCommand.isEmpty, "pan: with Command down two fingers zoom, and their momentum adds nothing",
              String(format: "%.3fx, %.3fx by the travel", into, want))
        zoom(true); await DevelopCanvas.landed(); await MacMasksCheck.pause(0.3)
        // Space over a lit brush.
        MaskTools.shared.light(.brush)
        await MacMasksCheck.pause(0.3)
        let layers = s.edit.layers, was = clock.now.offset
        MacSpaceKey.heldByCheck = true
        _ = MacShellBar.shared.develop?.space(.down)
        await MacMasksCheck.pause(0.4)
        _ = await drag(CGSize(width: -80, height: 30))
        let back = MacShellBar.shared.develop?.originalOn == false
        MacSpaceKey.heldByCheck = false
        _ = MacShellBar.shared.develop?.space(.up)
        check(abs(clock.now.offset.width - was.width + 80) < 11 && s.edit.layers == layers, "pan: Space over a lit brush pans, and paints nothing",
              "moved \(clock.now.offset.width - was.width)")
        check(back, "pan: once it pans the develop is back under the hand")
        MaskTools.shared.putDown()
        zoom(false); await DevelopCanvas.landed()
    }

    /// A gesture begun off the picture leaves it where it is; what is under it still scrolls.
    static func still(_ m: AppServices, _ photo: LibraryFrame, _ s: OpenFrameSession, _ out: URL) async {
        zoom(true); await DevelopCanvas.landed(); await MacMasksCheck.pause(0.5)
        guard let (c, w) = canvasInWindow(), let clock = DevelopCanvas.seen?.clock else { return check(false, "still: the canvas") }
        say("still: window \(w), canvas \(c)")
        MacWindowCapture.capture(named: "still")
        let mid = CGPoint(x: c.midX, y: c.midY), side = (w.width - c.maxX) / 2 + c.maxX
        var places: [(String, CGPoint)] = [("the bar", CGPoint(x: c.midX, y: c.minY / 2)), ("the line under the picture", CGPoint(x: c.midX, y: (c.maxY + w.height) / 2))]
        for k in [0.06, 0.2, 0.4, 0.6, 0.85] {
            let y = c.minY + (w.height - c.minY) * k
            if c.minX > 60 { places.append(("the column at \(Int(k * 100)) %", CGPoint(x: c.minX / 2, y: y))) }
            if w.width - c.maxX > 60 { places.append(("the browser at \(Int(k * 100)) %", CGPoint(x: side, y: y))) }
        }
        func moves(_ act: () async -> Bool) async -> (Bool, String) {
            let a = clock.now
            let run = await track { if !(await act()) { say("UNREACHED still: not posted") } }
            await DevelopCanvas.landed()
            let far = run.map { max(abs(Double($0.v.zoom / a.zoom) - 1) * 1000, abs(Double($0.v.offset.width - a.offset.width)), abs(Double($0.v.offset.height - a.offset.height))) }.max() ?? 0
            let b = clock.now
            zoom(true); await DevelopCanvas.landed()
            return (far < 0.01 && a == b, String(format: "%.3fx at %.0f,%.0f → %.3fx at %.0f,%.0f", a.zoom, a.offset.width, a.offset.height, b.zoom, b.offset.width, b.offset.height))
        }
        // The control: the same act on the picture does move it, so a still row is not an act that reached nothing.
        let a = await moves { await MacHIDPost.scroll(mid, dx: 5, dy: -8, count: 10, .glide) }
        check(!a.0, "still: control: two fingers over the picture move it", a.1)
        for (what, p) in places {
            let a = await moves { await MacHIDPost.scroll(p, dx: 5, dy: -8, count: 10, .glide) }
            check(a.0, "still: two fingers over \(what)", a.1)
        }
        for (what, p) in places where what.hasSuffix("40 %") || what == "the bar" {
            let a = await moves { await MacHIDPost.scroll(p, dx: 5, dy: -8, count: 10, .glide, wanders: mid) }
            check(a.0, "still: begun over \(what), the pointer then over the picture", a.1)
        }
        zoom(false); await DevelopCanvas.landed()
    }

    static func rail(_ m: AppServices, _ photo: LibraryFrame, _ s: OpenFrameSession, _ out: URL) async {
        guard let dev = MacShellBar.shared.develop else { return check(false, "rail: the page's bar") }
        func watch(_ what: String, _ act: () -> Void) async {
            let was = CanvasProbe.picture.width
            let log = Rects(); log.start()
            act()
            await MacMasksCheck.pause(0.6)
            log.stop()
            let w = log.seen.map(\.width), from = w.first ?? 0, to = w.last ?? 0
            let between = Set(w.filter { abs($0 - from) > 0.5 && abs($0 - to) > 0.5 }.map { Int($0 * 2) }).count
            let apart = log.apart, before = Double(was)
            check(abs(to - from) > 20 && between >= 6, "rail: \(what): the picture is refitted frame by frame with it", String(format: "%.0f → %.0f pt wide, %d sizes between", from, to, between))
            // From where it was, one way, to where it ends.
            let way = to > CGFloat(before) ? 1.0 : -1.0
            let wrong = zip([was] + w, w).map { (Double($1) - Double($0)) * way }.min() ?? 0
            check(wrong > -1, "rail: \(what): it goes one way, from where it was", String(format: "from %.0f; worst step the other way %.1f pt", before, -min(wrong, 0)))
            check(apart < 0.01, "rail: \(what): the overlays stay on it", String(format: "worst %.3f pt apart", apart))
        }
        await watch("the browser goes") { CanvasMotion.rail(CanvasMotion.browser) { MacLibraryBrowser.shared.viewerShown = false } }
        await watch("the browser comes") { CanvasMotion.rail(CanvasMotion.browser) { MacLibraryBrowser.shared.viewerShown = true } }
        await watch("the column goes") { dev.toggleColumn() }
        await watch("the column comes") { dev.toggleColumn() }
    }
    private final class Rects: NSObject {
        private var link: CADisplayLink?
        var seen: [CGRect] = [], apart = 0.0
        func start() { let l = CADisplayLink(target: self, selector: #selector(tick)); l.add(to: .main, forMode: .common); link = l }
        func stop() { link?.invalidate(); link = nil }
        @objc func tick() {
            MainActor.assumeIsolated {
                let a = CanvasProbe.picture, b = CanvasProbe.overlays
                seen.append(a)
                apart = max(apart, Double(abs(a.minX - b.minX)), Double(abs(a.width - b.width)), Double(abs(a.minY - b.minY)))
            }
        }
    }

    /// A pinch on the other pictures that take a scroll: the crop, and the Light Table. The same fingers, the same way.
    static func pages(_ m: AppServices, _ photo: LibraryFrame, _ s: OpenFrameSession, _ out: URL) async {
        guard let (c, w) = canvasInWindow() else { return check(false, "pages: the canvas") }
        let mid = CGPoint(x: c.midX, y: c.midY)
        m.router.inlineCrop = InlineCrop(frameID: photo.id, target: .source)
        await MacMasksCheck.pause(1.5)
        CropProbe.crop = nil
        _ = await MacHIDPost.pinch(mid, by: -0.03, count: 12)
        let small = CropProbe.crop
        _ = await MacHIDPost.pinch(mid, by: 0.02, count: 10)
        let large = CropProbe.crop
        check(small.map { $0.width < 0.75 && abs($0.x + $0.width / 2 - 0.5) < 0.01 } == true && (large?.width ?? 0) > (small?.width ?? 9) * 1.1,
              "pages: a pinch sizes the crop about its middle, both ways", String(format: "whole → %.3f → %.3f", small?.width ?? -1, large?.width ?? -1))
        m.router.inlineCrop = nil
        await MacMasksCheck.pause(0.8)
        m.router.toLibrary(); m.router.open(.lightTable)
        guard await MacMasksCheck.until(20, every: 100, { LightTableCheckHook.table != nil }), let table = LightTableCheckHook.table else { return check(false, "pages: the Light Table") }
        await MacMasksCheck.pause(1.2)
        let was = table.viewport.zoom, at = CGPoint(x: w.width / 2, y: w.height / 2)
        _ = await MacHIDPost.pinch(at, by: 0.03, count: 14)
        await MacMasksCheck.pause(0.6)
        let on = table.viewport.zoom
        check(on > was * 1.4, "pages: a pinch zooms the Light Table", String(format: "%.3fx → %.3fx, the fingers ×%.3f", was, on, pow(1.03, 14.0)))
        _ = await MacHIDPost.scroll(at, dx: 4, dy: -8, count: 10, .glide)
        check(abs(table.viewport.zoom / on - 1) < 1e-6, "pages: and two fingers after it pan it and do not zoom")
        m.router.toLibrary()
        await MacMasksCheck.pause(0.5)
    }

    static func pace(_ m: AppServices, _ photo: LibraryFrame, _ s: OpenFrameSession, _ out: URL) async {
        say("FRONT \(ProcessInfo.processInfo.processIdentifier)")
        let front = await MacMasksCheck.until(20, every: 100) { UIApplication.shared.applicationState == .active }
        var load = [Double](repeating: 0, count: 3); getloadavg(&load, 3)
        say(String(format: "pace: the app %@, load %.1f", front ? "in front" : "NOT in front", load[0]))
        zoom(true); await DevelopCanvas.landed(); await MacMasksCheck.pause(4); await MacMasksCheck.settle(m)
        zoom(false); await DevelopCanvas.landed(); await MacMasksCheck.pause(1)
        func timed(_ what: String, _ act: () async -> Void) async {
            let p = Pace(); p.start()
            try? await Task.sleep(for: .milliseconds(120))
            await act()
            p.stop()
            say("pace \(what): \(p.words())")
            await MacMasksCheck.pause(0.8)
        }
        for overlay in Overlay.allCases {
            guard await lay(overlay, m, s, photo.id) else { continue }
            for k in 1...5 {
                await timed("\(overlay.rawValue) spring in \(k)") { zoom(true); await MacMasksCheck.pause(0.5) }
                await timed("\(overlay.rawValue) spring out \(k)") { zoom(false); await MacMasksCheck.pause(0.5) }
            }
            guard let (c, _) = canvasInWindow() else { continue }
            let at = CGPoint(x: c.midX + 30, y: c.midY + 20)
            for k in 1...3 {
                await timed("\(overlay.rawValue) wheel in \(k)") { _ = await MacHIDPost.scroll(at, dy: 1, count: 12, .wheel) }
                await timed("\(overlay.rawValue) wheel out \(k)") { _ = await MacHIDPost.scroll(at, dy: -1, count: 12, .wheel) }
            }
            zoom(false); await DevelopCanvas.landed()
        }
    }

    static func session(_ m: AppServices, _ photo: LibraryFrame, _ s: OpenFrameSession, _ out: URL) async {
        let ids = m.library.frames.filter { !$0.isComposite && !$0.isDemo }.map(\.id)
        guard ids.count > 1 else { return say("session: one frame alone, nothing to change to") }
        for id in ids { _ = await MacMasksCheck.develop(m, id); zoom(true); await MacMasksCheck.pause(4); await MacMasksCheck.settle(m); zoom(false); await MacMasksCheck.pause(0.6) }
        say("SESSION START")
        for k in 0..<20 {
            MacShellBar.shared.develop?.open(ids[k % ids.count])
            await MacMasksCheck.pause(0.9)
            zoom(true); await MacMasksCheck.pause(1.1)
            NotificationCenter.default.post(name: DevelopCanvas.checkPan, object: CGSize(width: 140, height: -90)); await MacMasksCheck.pause(0.7)
            NotificationCenter.default.post(name: DevelopCanvas.checkPan, object: CGSize(width: -200, height: 120)); await MacMasksCheck.pause(0.7)
            zoom(false); await MacMasksCheck.pause(0.8)
        }
        say("SESSION END")
        await MacMasksCheck.pause(3)
    }
}
#endif
