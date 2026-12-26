//  MacRepairPlaceCheck.swift — where a clone lands, in the running app, against the picture itself (tools/repair_check.sh's
//  part 3; the owner, 2026-12-22: "be careful about the repair and clone mask canvas location binding work").
//
//      CFFIXED_USER_HOME=<scratch> SpektraLab --library real --defaults-suite <name> --import DIR --repair-place OUT \
//          [--repair-place-break TERM] [--capture-window DIR]
//
//  DIR holds the marked photograph (`tools/repair_marked.swift`: a red disc with a blue dot off its middle, on soft grey) as a
//  TIFF and a JPEG, and, where there is one, a RAW.
//
//  **The truth is the developed picture, never the mapping under test.** For each geometry: the disc is found in the page's
//  own develop by its colour; a clone is made **by the pointer** (`MacHIDPost`: the events a mouse makes) at a place on the
//  canvas, and its donor's handle is dragged onto the disc's middle; then the develop is asked for and the copy found in it by
//  its colour: the middle of the copied disc says where the clone is, the dot where its pixels came from. The same is
//  read in a file exported at the page's size and one at the original's. Bars: 1.5 px of the page's develop for the
//  place, 1 px for the dot (`placeBar`, `dotBar`: a film's halation and grain move a disc's edge by parts of a pixel).
//
//    - as it is (film on, and off); a crop with a quarter turn; a flip; a straighten; a perspective; Edit's crop, in 编辑; a film edge;
//    - the canvas zoomed about a corner by the wheel, and the donor dragged with the picture zoomed under the pressed pointer;
//    - **on the screen** (the window drawn): the copy where the outline is, at the fit and zoomed in to the photograph's
//      own pixels, within a view point;
//    - a donor dragged outside a crop is refused and the clone left as it was; each act one step of Undo;
//    - a RAW by Apple's decoder or LibRaw's (the suite's), 镜头校正 on and off: a clone from a dark place to a light one, its
//      place in the develop's own change;
//    - a half-frame pair's piece has no repair stage and heals nothing.
//
//  `--repair-place-break crop|turn|flip|straighten|printcrop|film|half|median` drops that term of the canvas's matrix
//  (`MaskStageProbe.breaking`), or develops half a shift; `median` finds the disc as before 2026-12-23: red.

#if DEBUG && SPK_ENGINE && targetEnvironment(macCatalyst)
import CoreGraphics
import Foundation
import UIKit

@MainActor
enum MacRepairPlaceCheck {
    private struct Step: Encodable { var name: String; var ok: Bool; var detail: String; var seconds: Double }
    static let placeBar = 1.5, dotBar = 1.0
    private static var steps: [Step] = []
    private static var clock = Date()
    private static func step(_ name: String, _ ok: Bool, _ detail: String) {
        steps.append(Step(name: name, ok: ok, detail: detail, seconds: Date().timeIntervalSince(clock)))
        print("repair-place: \(ok ? "ok  " : "FAIL") \(name) -- \(detail)")
        fflush(stdout)
        clock = Date()
    }

    static func run(_ m: AppServices, out: URL, broken: String?) {
        Task {
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            MaskStageProbe.broken = broken
            countsRims = broken == "median"
            await walk(m, out: out, broken: broken)
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try? enc.encode(steps).write(to: out.appendingPathComponent("repair-place.json"))
            print("repair-place: done, \(steps.filter(\.ok).count) of \(steps.count) as they should be")
            exit(steps.allSatisfy(\.ok) && !steps.isEmpty ? 0 : 1)
        }
    }

    private struct Framing { var name: String; var edit = false; var zoom = false; var set: (inout FrameEdit) -> Void; var breaks: String? = nil }

    private static func walk(_ m: AppServices, out: URL, broken: String?) async {
        let given = CommandLine.arguments.firstIndex(of: "--import").flatMap {
            try? FileManager.default.contentsOfDirectory(atPath: CommandLine.arguments[$0 + 1]).filter { !$0.hasPrefix(".") }.count
        } ?? 1
        _ = await MacMasksCheck.until(120, every: 200) { m.library.frames.filter { !$0.isDemo && !$0.isComposite }.count >= given && m.library.frames.allSatisfy { !$0.develop.isBusy } }
        MacLibraryUI.store(m).move.dismiss()
        let photos = m.library.frames.filter { !$0.isDemo && !$0.isComposite }
        guard let tiff = photos.first(where: { $0.fileName.hasSuffix(".tif") }) else { return step("the marked photograph", false, "not imported") }
        let crop = CropRect(x: 0.2, y: 0.1, width: 0.65, height: 0.75)
        var framings: [Framing] = [
            Framing(name: "as it is", set: { _ in }),
            Framing(name: "a crop and a quarter turn", set: { $0.geometry.crop = crop; $0.geometry.quarterTurns = 1 }, breaks: "crop turn"),
            Framing(name: "a flip", set: { $0.geometry.flipH = true }, breaks: "flip"),
            Framing(name: "a straighten", set: { $0.geometry.crop = CropRect(x: 0.15, y: 0.15, width: 0.7, height: 0.7); $0.geometry.angle = 7 }, breaks: "straighten"),
            Framing(name: "a perspective", set: { $0.geometry.vertical = 6 }),
            Framing(name: "Edit's crop, in Edit", edit: true, set: { $0.printCrop.crop = crop }, breaks: "printcrop"),
        ] + layouts.map { l in
            Framing(name: "a film edge (layout \(l.body)/\(l.seed))", set: { $0.filmEdge.active = true; $0.filmEdge.cameraSeed = l.body; $0.frameSeed = l.seed },
                    breaks: "film median")
        } + [
            Framing(name: "zoomed and panned", zoom: true, set: { $0.geometry.crop = crop; $0.geometry.quarterTurns = 1 }),
            Framing(name: "no film", set: { $0.setAppliesFilm(false); $0.geometry.flipH = true }),
        ]
        if let broken { framings = framings.filter { $0.breaks?.contains(broken) == true || (broken == "half" && $0.name == "as it is") } }
        if let i = CommandLine.arguments.firstIndex(of: "--repair-place-only"), i + 1 < CommandLine.arguments.count {
            framings = framings.filter { $0.name.contains(CommandLine.arguments[i + 1]) }
        }
        guard let s = await MacMasksCheck.develop(m, tiff.id) else { return step("the page", false, "the marked photograph did not develop") }
        MacHistoryPageCheck.layoutWindows()
        for f in framings { await marked(m, s, f, out: out, broken: broken) }
        guard broken == nil else { return }
        await refused(m, s)
        await underZoom(m, s)
        await onScreen(m, s, out: out)
        await cost(m, s)
        if let jpeg = photos.first(where: { $0.fileName.hasSuffix(".jpg") }), let j = await MacMasksCheck.develop(m, jpeg.id) {
            await marked(m, j, Framing(name: "a JPEG, flipped", set: { $0.geometry.flipH = true }), out: out, broken: nil)
        }
        if let raw = photos.first(where: \.isRAW), let r = await MacMasksCheck.develop(m, raw.id) { await onRAW(m, r, out: out); await looks(m, r) }
        await inAPair(m, tiff)
    }

    // MARK: the pointer's own acts

    /// The stage's points → the window's.
    private static func window(_ p: CGPoint) -> CGPoint? {
        guard let f = RepairStageProbe.frame, let placed = RepairStageProbe.placed else { return nil }
        return CGPoint(x: f.minX + p.x * f.width / max(placed.area.width, 1), y: f.minY + p.y * f.height / max(placed.area.height, 1))
    }

    private static func placement(_ s: OpenFrameSession) -> RepairPlacement? {
        guard let p = RepairStageProbe.placed, p.frame == s.frameID, let f = s.frame else { return nil }
        return RepairPlacement(shown: p.shown, toS: p.toS, source: f.originalSize)
    }

    /// Where a point of the finished picture (normalised) is on the stage: Edit's crop as the canvas cuts it, the
    /// picture's rect. The cut's own map, not the stage's matrix.
    private static func onStage(_ n: CGPoint, _ s: OpenFrameSession) -> CGPoint? {
        guard let p = RepairStageProbe.placed, let base = s.developed?.size else { return nil }
        let o = onCut(n, s, CGSize(width: base.width, height: base.height))
        return CGPoint(x: p.shown.minX + o.x * p.shown.width, y: p.shown.minY + o.y * p.shown.height)
    }

    /// The place of the finished picture (normalised) the canvas shows at a point of the stage: `onStage` backwards.
    private static func shownAt(_ v: CGPoint, _ s: OpenFrameSession) -> CGPoint? {
        guard let p = RepairStageProbe.placed, let base = s.developed?.size else { return nil }
        let size = CGSize(width: base.width, height: base.height), crop = s.edit.printCrop.onFinished(size)
        let o = CGPoint(x: (v.x - p.shown.minX) / p.shown.width, y: (v.y - p.shown.minY) / p.shown.height)
        return crop.isIdentity ? o : crop.sourcePoint(forOutput: o, imageSize: size)
    }

    private static func onCut(_ n: CGPoint, _ s: OpenFrameSession, _ size: CGSize) -> CGPoint {
        let crop = s.edit.printCrop.onFinished(size)
        return crop.isIdentity ? n : MaskMatrix.through { crop.sourcePoint(forOutput: $0, imageSize: size) }.inverted.apply(n)
    }

    private static func click(_ p: CGPoint) async -> Bool {
        guard let w = window(p) else { return false }
        return await MacHIDPost.drag(w, w, steps: 1)
    }

    private static func drag(_ a: CGPoint, _ b: CGPoint, steps: Int = 24) async -> Bool {
        guard let from = window(a), let to = window(b) else { return false }
        return await MacHIDPost.drag(from, to, steps: steps)
    }

    /// A clone made by a click at `at` and its donor dragged to `from` (both on the stage): the clone, the steps it cost,
    /// and where the pointer was when it clicked and where the donor's handle was carried to, as the stage was given them
    /// (the Mac hands a mouse's place on its own grid, up to a point from what was asked).
    private static func clone(_ m: AppServices, _ s: OpenFrameSession, at: CGPoint, from donor: CGPoint, size: Double) async
        -> (mark: any RepairMark, steps: Int, clicked: CGPoint, dropped: CGPoint)? {
        let tools = RepairTools.shared
        tools.tool = .dust; tools.mode = .clone; tools.dustSize = size; tools.feather = 0; tools.opacity = 1; tools.outlines = true
        s.repairSelection = nil
        let before = await MacMaskToolsCheck.steps(m, s.frameID), count = s.pickedRepairLayer?.count ?? 0
        guard await click(at), let clicked = RepairStageProbe.press?.to, hypot(clicked.x - at.x, clicked.y - at.y) < 1.5 else { return nil }
        _ = await MacMasksCheck.until(30, every: 50) { (s.pickedRepairLayer?.count ?? 0) == count + 1 && s.pickedRepair != nil }
        await MacMasksCheck.pause(0.3)
        guard let made = s.pickedRepair, made.mode == .clone, let shift = made.shift, let place = placement(s) else { return nil }
        var handle = place.shape(.init(made), by: shift).anchor
        let area = CGRect(origin: .zero, size: RepairStageProbe.placed!.area).insetBy(dx: 8, dy: 8)
        if !area.contains(handle) {
            // Its proposed donor is off the zoomed canvas: put beside it, as the page's button does.
            s.setRepairSourceBeside()
            await MacMasksCheck.pause(0.3)
            guard let now = s.pickedRepair, let sh = now.shift else { return nil }
            handle = place.shape(.init(now), by: sh).anchor
        }
        var mid = await MacMaskToolsCheck.steps(m, s.frameID)
        guard await drag(handle, donor) else { return nil }
        await MacMasksCheck.pause(0.4)
        // The press taken part of the way along, or not carried to its end (the app left the front under the drag, as when
        // someone uses the Mac: twice in the release gate of 2026-12-26): the source is not on the disc, and what is read there says
        // nothing of the mapping. Dragged again from where it is, and said.
        let made1 = mid
        for turn in 1...2 {
            guard let press = RepairStageProbe.press, hypot(press.from.x - handle.x, press.from.y - handle.y) > 1.5 || hypot(press.to.x - donor.x, press.to.y - donor.y) > 1.5,
                  let now = s.pickedRepair, let sh = now.shift else { break }
            print(String(format: "repair-place: note a drag cut short (pressed at %.1f %.1f of %.1f %.1f, let go at %.1f %.1f of %.1f %.1f): again, %d", press.from.x, press.from.y,
                         handle.x, handle.y, press.to.x, press.to.y, donor.x, donor.y, turn))
            handle = place.shape(.init(now), by: sh).anchor
            mid = await MacMaskToolsCheck.steps(m, s.frameID)
            guard await drag(handle, donor) else { return nil }
            await MacMasksCheck.pause(0.4)
        }
        let after = await MacMaskToolsCheck.steps(m, s.frameID)
        guard let mark = s.pickedRepair, let press = RepairStageProbe.press else { return nil }
        return (mark, (made1 - before >= 1 ? 1 : 0) + (after - mid), clicked,
                CGPoint(x: handle.x + press.to.x - press.from.x, y: handle.y + press.to.y - press.from.y))
    }

    /// The wheel over `at` (the stage's points). The window is behind, where UIKit's hover sees no pointer: the scroll's own is
    /// put there first (`MacScrollMonitor.debugAim`).
    private static func wheel(_ at: CGPoint, dy: Int, count: Int) async {
        guard let w = window(at), let ui = MacHIDPost.window else { return }
        MacScrollMonitor.shared.debugAim(at: w, in: ui)
        // As much zoom as `count` events of `dy` pixels: a mouse's clicks, since two fingers pan (2026-12-23).
        let clicks = Int((Double(abs(dy) * count) / 0.77 / Double(MacScrollMonitor.pointsPerLine)).rounded())
        _ = await MacHIDPost.scroll(w, dy: dy, count: clicks, .wheel)
        await MacMasksCheck.pause(1.0)
    }

    // MARK: the marks in a picture

    private struct Pixels {
        var w: Int, h: Int, px: [UInt8]
        @MainActor init?(_ image: CGImage) {
            guard let p = MacRepairCheck.rgb(image) else { return nil }
            w = image.width; h = image.height; px = p
        }
        /// Resampled to another picture's size, to be read beside it.
        @MainActor init?(_ image: CGImage, as other: Pixels) {
            guard let p = MacRepairCheck.rgb(image, size: (other.w, other.h)) else { return nil }
            w = other.w; h = other.h; px = p
        }

        /// The middle of what is solidly red: where the marked disc is, whatever a film's edge prints round it. A place
        /// counts where it is red all round, a third of the disc's radius away: the edge print's letters and bars are red
        /// only along their rims. Until 2026-12-23 every red place counted, and with a film edge two in three of them are
        /// such rims: in some of a camera's layouts their middle lay past `disc`'s reach (83 px of 80), and the disc,
        /// there in the develop, was not found (`--repair-place-break median` puts that reading back).
        @MainActor var red: CGPoint? {
            func strong(_ x: Int, _ y: Int) -> Bool {
                guard x >= 0, y >= 0, x < w, y < h else { return false }
                let v = at(x, y)
                return v.x - v.y > 60 && v.x - v.z > 60 && v.y < 100
            }
            let r = MacRepairPlaceCheck.countsRims ? 0 : max(4, max(w, h) / 125)
            var xs: [Int] = [], ys: [Int] = []
            for y in stride(from: 0, to: h, by: 3) { for x in stride(from: 0, to: w, by: 3) {
                if strong(x, y), r == 0 || (strong(x - r, y) && strong(x + r, y) && strong(x, y - r) && strong(x, y + r)) { xs.append(x); ys.append(y) }
            } }
            guard xs.count > 30 else { return nil }
            xs.sort(); ys.sort()
            return CGPoint(x: xs[xs.count / 2], y: ys[ys.count / 2])
        }

        func at(_ x: Int, _ y: Int) -> SIMD3<Double> { let i = (y * w + x) * 4; return SIMD3(Double(px[i]), Double(px[i + 1]), Double(px[i + 2])) }

        /// The middle of what is red or blue within `r` px of `c` (nil: anywhere), and of what is blue in it; the area.
        func disc(near c: CGPoint? = nil, within r: Double = .infinity) -> (centre: CGPoint, dot: CGPoint, area: Double)? {
            var s = CGPoint.zero, n = 0.0, d = CGPoint.zero, k = 0.0
            let x0 = c.map { max(0, Int($0.x - r)) } ?? 0, x1 = c.map { min(w, Int($0.x + r) + 1) } ?? w
            let y0 = c.map { max(0, Int($0.y - r)) } ?? 0, y1 = c.map { min(h, Int($0.y + r) + 1) } ?? h
            guard x1 > x0, y1 > y0 else { return nil }
            for y in y0..<y1 { for x in x0..<x1 {
                let v = at(x, y), q = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                // How far from grey: full past 60 codes, so an edge's half-covered pixel counts half.
                let colour = min(max((max(v.x, v.y, v.z) - min(v.x, v.y, v.z) - 30) / 40, 0), 1)
                let blue = min(max((v.z - v.x - 25) / 30, 0), 1)
                s.x += q.x * colour; s.y += q.y * colour; n += colour
                d.x += q.x * blue; d.y += q.y * blue; k += blue
            } }
            guard n > 20, k > 2 else { return nil }
            return (CGPoint(x: s.x / n, y: s.y / n), CGPoint(x: d.x / k, y: d.y / k), n)
        }
    }

    // MARK: a framing

    /// A film edge's layout: the camera body (its gate's place, corners and tilt) and the frame's seed (its number, where
    /// the print falls). A new library draws both at random, so each run had its own; they are the check's now, printed with
    /// the row, and `--repair-place-layout BODY/SEED[,BODY/SEED…]` runs others.
    struct Layout { var body: Int, seed: Int }
    static var layouts: [Layout] = {
        let a = CommandLine.arguments
        let named = a.firstIndex(of: "--repair-place-layout").flatMap { $0 + 1 < a.count ? a[$0 + 1] : nil } ?? "855/518"   // one the old reading missed
        return named.split(separator: ",").compactMap { p in
            let v = p.split(separator: "/").compactMap { Int($0) }
            return v.count == 2 ? Layout(body: v[0], seed: v[1]) : nil
        }
    }()
    /// The old reading of the disc's place put back (`Pixels.red`).
    fileprivate static var countsRims = false

    private static func framed(_ m: AppServices, _ s: OpenFrameSession, _ f: Framing) async {
        NotificationCenter.default.post(name: MacDriver.zoomHundred, object: false)
        s.show(f.edit ? .edit : .develop)
        let stamp = s.developed?.stamp
        s.change { e in
            e.repairs = []; e.geometry = .default; e.printCrop = .default; e.filmEdge.active = false; e.setAppliesFilm(true)
            f.set(&e)
        }
        _ = await MacMasksCheck.until(6, every: 50) { s.developed?.stamp != stamp || s.isCatchingUp }
        _ = await MacMasksCheck.until(90, every: 100) { !s.isCatchingUp }
        await MacMasksCheck.settle(m)
    }

    private static func layer(_ m: AppServices, _ s: OpenFrameSession) async -> Bool {
        guard await MacRepairCheck.pressRepairButton(s) != nil else { return false }
        await MacMasksCheck.settle(m)
        return await MacMasksCheck.until(10, every: 50) { placement(s) != nil && RepairStageProbe.frame != nil }
    }

    private static func marked(_ m: AppServices, _ s: OpenFrameSession, _ f: Framing, out: URL, broken: String?) async {
        await framed(m, s, f)
        guard await layer(m, s), let page = s.developedCGImage, let before = Pixels(page), let red = before.red,
              let disc = before.disc(near: red, within: 0.04 * Double(max(before.w, before.h))) else {
            if let page = s.developedCGImage { MacRepairCheck.write(page, out.appendingPathComponent("place-\(f.name.filter { $0.isLetter })-before.png")) }
            return step(f.name, false, "the marked disc is not in the develop (\(s.pickedRepairLayer == nil ? "no repair layer" : "its page open"), the picture \(s.developed.map { "\($0.size.width)x\($0.size.height)" } ?? "none"), its image \(s.developedCGImage != nil), a stage \(placement(s) != nil))")
        }
        let long = Double(max(before.w, before.h))
        let nD = CGPoint(x: disc.centre.x / Double(before.w), y: disc.centre.y / Double(before.h))
        // The place it is copied to: a tenth of the picture's long edge or more from the disc, towards the picture's middle.
        let to = CGVector(dx: Double(before.w) / 2 - disc.centre.x, dy: Double(before.h) / 2 - disc.centre.y), l = max(hypot(to.dx, to.dy), 1)
        let away = max(0.14 * long, l * 0.9)
        let nT = CGPoint(x: (disc.centre.x + to.dx / l * away) / Double(before.w), y: (disc.centre.y + to.dy / l * away) / Double(before.h))
        let fitted = RepairStageProbe.placed?.shown.width ?? 1
        if f.zoom, let a = onStage(nD, s), let b = onStage(nT, s) {
            // By the wheel, about a place between the two: zoomed, and off the middle.
            await wheel(CGPoint(x: (a.x + b.x) / 2 + 60, y: (a.y + b.y) / 2 - 40), dy: 16, count: 6)
        }
        guard let vT = onStage(nT, s), let vD = onStage(nD, s), let shown = RepairStageProbe.placed?.shown else { return step(f.name, false, "no stage") }
        let zoomedBy = shown.width / max(fitted, 1)
        guard let (mark, cost, clicked, dropped) = await clone(m, s, at: vT, from: vD, size: 0.012) else {
            return step(f.name, false, "the pointer made no clone (\(s.pickedRepairLayer?.count ?? 0) repairs; \(MacHIDPost.stopped ?? "posted"))")
        }
        // The picture's own places under the pointer as it was: what the clone and its donor are held to.
        guard let cT = shownAt(clicked, s), let cD = shownAt(dropped, s) else { return step(f.name, false, "no stage") }
        if f.zoom { step("\(f.name): the wheel zooms while Repair is open", zoomedBy > 1.3, String(format: "%.2fx", zoomedBy)) }
        MacWindowCapture.capture(named: "place-" + f.name.filter { $0.isLetter || $0.isNumber })
        if broken == "half" {
            // The develop reads half the shift the outline shows.
            s.changePickedRepair { $0.shift = $0.shift.map { RepairShift($0.dx * 0.98, $0.dy * 0.98) } }
        }
        let stamp = s.developed?.stamp
        s.developRepairsNow()
        _ = await MacMasksCheck.until(90, every: 100) { s.developed?.stamp != stamp && s.repairsPending == 0 }
        await MacMasksCheck.settle(m)
        guard let after = s.developedCGImage, let made = Pixels(after) else { return step(f.name, false, "no develop") }
        // What the copied disc and its dot are off by, in the page's develop's pixels.
        func read(_ p: Pixels, cut: Bool) -> (place: Double, dot: Double, area: Double)? {
            let size = CGSize(width: before.w, height: before.h)
            let t = cut ? onCut(cT, s, size) : cT, d = cut ? onCut(cD, s, size) : cD
            let full = cut ? s.edit.printCrop.onFinished(size).outputSize(for: size) : size
            let k = Double(p.w) / Double(full.width), W = Double(p.w), H = Double(p.h)
            let r = 0.012 * long * 1.9 * k
            guard let copy = p.disc(near: CGPoint(x: t.x * W, y: t.y * H), within: r), // The dots alone, inside both discs: the ground's grain is blue here and there.
                  let its = p.disc(near: CGPoint(x: t.x * W, y: t.y * H), within: 0.0105 * long * k),
                  let was = p.disc(near: CGPoint(x: d.x * W, y: d.y * H), within: 0.0105 * long * k) else { return nil }
            let dot = hypot((its.dot.x - t.x * W) - (was.dot.x - d.x * W), (its.dot.y - t.y * H) - (was.dot.y - d.y * H)) / k
            return (hypot(copy.centre.x - t.x * W, copy.centre.y - t.y * H) / k, dot, copy.area / (k * k))
        }
        let name = f.name.filter { $0.isLetter || $0.isNumber }
        MacRepairCheck.write(after, out.appendingPathComponent("place-\(name).png"))
        if let r = read(made, cut: false) {
            step("\(f.name): the develop", r.place <= placeBar && r.dot <= dotBar,
                 String(format: "%dx%d, the picture %.0f x %.0f points as shown: the clone %.2f px from where it was clicked, its dot %.2f px from the donor's (bars %.1f, %.1f); %.0f px copied",
                        made.w, made.h, shown.width, shown.height, r.place, r.dot, placeBar, dotBar, r.area))
        } else { step("\(f.name): the develop", false, "the copy is not where it was clicked") }
        step("\(f.name): one step an act", cost == 2 && mark.shift != nil, "\(cost) steps for a click and a drag")
        guard broken == nil else { return }
        for (what, edge) in [("a file at the page's size", max(before.w, before.h)), ("a file at the original's size", s.frame?.originalSize.longEdge ?? 0)] {
            if let file = await MacRepairCheck.exported(m, s.frameID, longEdge: edge, as: out.appendingPathComponent("place-\(name)-\(edge).png")),
               let p = Pixels(file), let r = read(p, cut: true) {
                step("\(f.name): \(what)", r.place <= placeBar && r.dot <= dotBar,
                     String(format: "%dx%d: the clone %.2f px of the page's from where it was clicked, its dot %.2f", p.w, p.h, r.place, r.dot))
            } else { step("\(f.name): \(what)", false, "no export, or the copy is not in it") }
        }
    }

    // MARK: the rest

    private static func refused(_ m: AppServices, _ s: OpenFrameSession) async {
        await framed(m, s, Framing(name: "", set: { $0.geometry.crop = CropRect(x: 0.2, y: 0.1, width: 0.65, height: 0.75) }))
        guard await layer(m, s), let at = onStage(CGPoint(x: 0.6, y: 0.6), s), let from = onStage(CGPoint(x: 0.5, y: 0.5), s),
              let (mark, _, _, _) = await clone(m, s, at: at, from: from, size: 0.012), let place = placement(s), let shown = RepairStageProbe.placed?.shown else {
            return step("a donor outside the picture is refused", false, "no clone")
        }
        let before = await MacMaskToolsCheck.steps(m, s.frameID)
        _ = await drag(place.shape(.init(mark), by: mark.shift!).anchor, CGPoint(x: shown.minX + 3, y: shown.midY))
        await MacMasksCheck.pause(0.4)
        let after = await MacMaskToolsCheck.steps(m, s.frameID)
        step("a donor outside the picture is refused", s.pickedRepair?.shift == mark.shift && after == before, "its source \(s.pickedRepair?.shift == mark.shift ? "where it was" : "moved"), \(after - before) steps")
        // The repair moved: its donor with it.
        guard let place = placement(s) else { return }
        let a = place.shape(.init(mark)).anchor
        _ = await drag(a, CGPoint(x: a.x + 40, y: a.y - 24))
        await MacMasksCheck.pause(0.4)
        if let now = s.pickedRepair, let press = RepairStageProbe.press {
            let b = place.shape(.init(now)).anchor, off = hypot(b.x - a.x - (press.to.x - press.from.x), b.y - a.y - (press.to.y - press.from.y))
            step("a repair dragged goes with the pointer, its source with it", off < 0.5 && now.shift == mark.shift, String(format: "%.2f points off", off))
            s.undo()
            let label = await MacMasksCheck.lastLabel(m, s.frameID)
            step("Undo puts the drag back", s.pickedRepair.map { place.shape(.init($0)).anchor == a } == true, "the step \(label)")
        }
    }

    /// The picture zoomed while the donor is held: the donor is under the pointer when it lifts, on the picture as it is then.
    private static func underZoom(_ m: AppServices, _ s: OpenFrameSession) async {
        await framed(m, s, Framing(name: "", set: { _ in }))
        guard await layer(m, s), let at = onStage(CGPoint(x: 0.52, y: 0.52), s), let from = onStage(CGPoint(x: 0.47, y: 0.47), s),
              let (mark, _, _, _) = await clone(m, s, at: at, from: from, size: 0.008), let place = placement(s) else {
            return step("the canvas zoomed under a held donor", false, "no clone")
        }
        let start = place.shape(.init(mark), by: mark.shift!).anchor, end = CGPoint(x: start.x + 90, y: start.y - 50)
        Task {
            try? await Task.sleep(for: .milliseconds(330))
            NotificationCenter.default.post(name: MacDriver.zoomHundred, object: true)
        }
        let was = RepairStageProbe.placed?.shown.width ?? 0, before = place
        _ = await drag(start, end, steps: 120)
        await MacMasksCheck.pause(0.8)
        guard let now = s.pickedRepair, let shift = now.shift, let after = placement(s), let press = RepairStageProbe.press else { return step("the canvas zoomed under a held donor", false, "gone") }
        // The handle was taken where it was pressed, part of a point off its middle: that much of the picture stays between them.
        let donor = after.shape(.init(now), by: shift).anchor
        let grab = before.offset(from: before.toSource(press.from), to: before.toSource(start)), want = after.toView(after.moved(after.toSource(press.to), by: grab))
        let off = hypot(donor.x - want.x, donor.y - want.y)
        let zoomed = (RepairStageProbe.placed?.shown.width ?? 0) / max(was, 1)
        let base = now as? RepairSpot, first = mark as? RepairSpot
        step("the canvas zoomed under a held donor", off < 1 && zoomed > 1.4 && base?.centre == first?.centre,
             String(format: "zoomed %.2fx in the drag; the donor %.2f points from the pointer; the repair %@", zoomed, off, base?.centre == first?.centre ? "not moved" : "MOVED"))
        NotificationCenter.default.post(name: MacDriver.zoomHundred, object: false)
        await MacMasksCheck.pause(0.8)
    }

    /// What a frame of the stage costs with a full layer on it: 800 spots, 100 lines and a picked clone, its donor dragged,
    /// then the canvas zoomed. Said, never graded here (a time on a shared Mac): the stage's own drawing, and the display's
    /// frames that came late meanwhile.
    private static func cost(_ m: AppServices, _ s: OpenFrameSession) async {
        await framed(m, s, Framing(name: "", set: { _ in }))
        guard await layer(m, s), let at = onStage(CGPoint(x: 0.55, y: 0.5), s), let from = onStage(CGPoint(x: 0.47, y: 0.47), s) else { return }
        s.change { e in
            for i in 0..<800 { e.repairs[0].spots.append(RepairSpot(centre: MaskPoint(0.02 + 0.96 * Double(i % 36) / 35, 0.03 + 0.9 * Double(i / 36) / 24), radius: 0.003, found: true)) }
            for i in 0..<100 { let x = 0.05 + 0.9 * Double(i % 20) / 19, y = 0.06 + 0.85 * Double(i / 20) / 4
                e.repairs[0].lines.append(RepairLine(points: (0..<12).map { MaskPoint(x + 0.002 * Double($0), y + 0.004 * Double($0)) }, radius: 0.0015, found: true)) }
        }
        guard let (mark, _, _, _) = await clone(m, s, at: at, from: from, size: 0.012), let place = placement(s), let sh = mark.shift else {
            return step("the stage's cost with 900 repairs", false, "no clone")
        }
        func p(_ v: [Double], _ q: Double) -> Double { let v = v.sorted(); return v.isEmpty ? 0 : v[min(v.count - 1, Int(Double(v.count) * q))] }
        let handle = place.shape(.init(mark), by: sh).anchor
        for (what, act) in [("its source dragged", { () async in _ = await drag(handle, CGPoint(x: handle.x + 120, y: handle.y + 60), steps: 120) }),
                            ("the canvas zoomed", { () async in
                                for on in [true, false, true, false] { NotificationCenter.default.post(name: MacDriver.zoomHundred, object: on); await MacMasksCheck.pause(0.5) }
                            })] as [(String, () async -> Void)] {
            RepairStageProbe.millis = [:]
            let frames = Frames()
            await act()
            let gaps = frames.stop(), d = RepairStageProbe.millis
            step("the stage with 900 repairs, \(what) (said, not graded)", true, RepairStageProbe.Part.allCases.map {
                String(format: "%@ %d draws, median %.2f ms, p95 %.2f", $0.rawValue, d[$0]?.count ?? 0, p(d[$0] ?? [], 0.5), p(d[$0] ?? [], 0.95))
            }.joined(separator: "; ") + String(format: "; %d display frames, median %.1f ms, p95 %.1f, worst %.1f", gaps.count, p(gaps, 0.5), p(gaps, 0.95), gaps.max() ?? 0))
        }
        s.change { $0.repairs = [] }
    }

    /// The display's own frames, as they come to the main thread.
    private final class Frames: NSObject {
        private var link: CADisplayLink?, last: CFTimeInterval?, gaps: [Double] = []
        override init() {
            super.init()
            link = CADisplayLink(target: self, selector: #selector(tick))
            link?.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            link?.add(to: .main, forMode: .common)
        }
        @objc private func tick() { let now = CACurrentMediaTime(); if let last { gaps.append((now - last) * 1000) }; last = now }
        func stop() -> [Double] { link?.invalidate(); link = nil; return gaps }
    }

    /// The window drawn: the copy where the outline is.
    private static func onScreen(_ m: AppServices, _ s: OpenFrameSession, out: URL) async {
        await framed(m, s, Framing(name: "", set: { $0.geometry.crop = CropRect(x: 0.2, y: 0.12, width: 0.63, height: 0.71) }))
        guard await layer(m, s), let page = s.developedCGImage, let px = Pixels(page), let red = px.red,
              let disc = px.disc(near: red, within: 0.06 * Double(max(px.w, px.h))) else { return step("on the screen", false, "no disc") }
        let nD = CGPoint(x: disc.centre.x / Double(px.w), y: disc.centre.y / Double(px.h))
        guard let vD = onStage(nD, s), let vT = onStage(CGPoint(x: nD.x - 0.12, y: nD.y + 0.16), s),
              let (mark, _, _, _) = await clone(m, s, at: vT, from: vD, size: 0.012) else { return step("on the screen", false, "no clone") }
        s.developRepairsNow()
        _ = await MacMasksCheck.until(90, every: 100) { s.repairsPending == 0 }
        await MacMasksCheck.settle(m)
        RepairTools.shared.outlines = false
        for zoomed in [false, true] {
            if zoomed {
                // To the photograph's own pixels about the clone, near a corner of what is then the picture: its rect is far
                // larger than the canvas, where a rounding of it would show.
                if let p = placement(s) { await wheel(p.shape(.init(mark)).anchor, dy: 26, count: 10) }
                _ = await MacMasksCheck.until(30, every: 100) { s.fullView.detail != nil }
                await MacMasksCheck.pause(0.6)
            }
            guard let place = placement(s), let window = MacHIDPost.window, let centre = self.window(place.shape(.init(mark)).anchor) else { continue }
            let format = UIGraphicsImageRendererFormat(); format.scale = 2; format.opaque = true; format.preferredRange = .standard
            let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            guard let cg = image.cgImage, let p = Pixels(cg), let frame = RepairStageProbe.frame, let area = RepairStageProbe.placed?.area else { continue }
            let k = frame.width / max(area.width, 1), r = Double(place.shape(.init(mark)).radius * k) * 2
            let c = CGPoint(x: centre.x * 2, y: centre.y * 2)
            MacRepairCheck.write(cg, out.appendingPathComponent("screen-\(zoomed ? "zoomed" : "fit").png"))
            if let found = p.disc(near: c, within: r * 1.8) {
                let off = hypot(found.centre.x - c.x, found.centre.y - c.y) / 2
                step("on the screen, \(zoomed ? "zoomed in" : "at the fit"): the copy where its outline is", off <= 1,
                     String(format: "(%.2f, %.2f) points apart; the picture %.2f x %.2f points, its develop's shape %.5f against %.5f%@", (found.centre.x - c.x) / 2, (found.centre.y - c.y) / 2,
                            RepairStageProbe.placed?.shown.width ?? 0, RepairStageProbe.placed?.shown.height ?? 0,
                            Double(px.w) / Double(px.h), (RepairStageProbe.placed?.shown.width ?? 0) / max(RepairStageProbe.placed?.shown.height ?? 1, 1), zoomed ? ", the full-size render \(s.fullView.detail == nil ? "NOT " : "")on it" : ""))
            } else { step("on the screen, \(zoomed ? "zoomed in" : "at the fit")", false, "the copy is not there") }
        }
        RepairTools.shared.outlines = true
        NotificationCenter.default.post(name: MacDriver.zoomHundred, object: false)
        await MacMasksCheck.pause(0.8)
    }

    /// A RAW has no marks: a clone from a dark flat place to a light one (or the other way), and the develop's own change says
    /// where it landed.
    private static func onRAW(_ m: AppServices, _ s: OpenFrameSession, out: URL) async {
        for lens in [true, false] {
            let stamp = s.developed?.stamp, was = s.edit.decode.lensCorrection
            s.change { $0.repairs = []; $0.decode.lensCorrection = lens; $0.geometry.crop = CropRect(x: 0.1, y: 0.08, width: 0.8, height: 0.82) }
            if was != lens { _ = await MacMasksCheck.until(90, every: 100) { s.developed?.stamp != stamp } }
            _ = await MacMasksCheck.until(90, every: 100) { !s.isCatchingUp }
            await MacMasksCheck.settle(m)
            let what = "\(s.frame?.fileName ?? "a RAW"), \(RawDecoderChoice.current.rawValue), 镜头校正 \(lens ? "on" : "off")"
            guard await layer(m, s), let page = s.developedCGImage, let b = Pixels(page) else { step(what, false, "no page"); continue }
            // The flattest dark and the flattest light block among those a clone's width from the edges.
            let R = max(6, Int(0.012 * Double(max(b.w, b.h)))), stride2 = 3 * R
            var blocks: [(x: Int, y: Int, mean: Double, sd: Double)] = []
            for y in stride(from: 4 * R, to: b.h - 4 * R, by: stride2) { for x in stride(from: 4 * R, to: b.w - 4 * R, by: stride2) {
                var s1 = 0.0, s2 = 0.0, n = 0.0
                for j in stride(from: -R * 3 / 2, through: R * 3 / 2, by: 2) { for i in stride(from: -R * 3 / 2, through: R * 3 / 2, by: 2) {
                    let v = b.at(x + i, y + j), l = 0.3 * v.x + 0.6 * v.y + 0.1 * v.z; s1 += l; s2 += l * l; n += 1
                } }
                blocks.append((x, y, s1 / n, max(s2 / n - s1 / n * s1 / n, 0).squareRoot()))
            } }
            let flat = blocks.filter { $0.sd < 14 }
            guard let light = flat.max(by: { $0.mean < $1.mean }), let dark = flat.min(by: { $0.mean < $1.mean }), light.mean - dark.mean > 50 else {
                step(what, true, "NOT RUN: no flat light and dark place in this picture"); continue
            }
            let W = Double(b.w), H = Double(b.h), nT = CGPoint(x: Double(light.x) / W, y: Double(light.y) / H), nD = CGPoint(x: Double(dark.x) / W, y: Double(dark.y) / H)
            guard let vT = onStage(nT, s), let vD = onStage(nD, s), let made = await clone(m, s, at: vT, from: vD, size: 0.012),
                  let cT = shownAt(made.clicked, s) else { step(what, false, "no clone"); continue }
            let st = s.developed?.stamp
            s.developRepairsNow()
            _ = await MacMasksCheck.until(90, every: 100) { s.developed?.stamp != st && s.repairsPending == 0 }
            await MacMasksCheck.settle(m)
            func off(_ before: Pixels, _ after: Pixels) -> (Double, Double)? {
                let k = Double(after.w) / W, c = CGPoint(x: cT.x * Double(after.w), y: cT.y * Double(after.h)), r = Double(R) * 2.2 * k
                var sx = 0.0, sy = 0.0, n = 0.0
                for y in max(0, Int(c.y - r))..<min(after.h, Int(c.y + r)) { for x in max(0, Int(c.x - r))..<min(after.w, Int(c.x + r)) {
                    let d = before.at(x, y) - after.at(x, y), w = min(max((abs(d.x) + abs(d.y) + abs(d.z)) / 3 / (light.mean - dark.mean) * 2 - 0.5, 0), 1)
                    sx += (Double(x) + 0.5) * w; sy += (Double(y) + 0.5) * w; n += w
                } }
                return n > 20 ? (hypot(sx / n - c.x, sy / n - c.y) / k, n / (k * k)) : nil
            }
            guard let after = s.developedCGImage.flatMap(Pixels.init), let o = off(b, after) else { step(what, false, "the develop did not change where it was clicked"); continue }
            step(what + ": the develop", o.0 <= placeBar, String(format: "the clone %.2f px from where it was clicked (%dx%d); %.0f px changed of %.0f", o.0, b.w, b.h, o.1, Double.pi * Double(R * R)))
            let mine = await MacRepairCheck.exported(m, s.frameID, longEdge: max(b.w, b.h), as: out.appendingPathComponent("raw-clone.png")).flatMap { Pixels($0, as: b) }
            guard let mine, let file = off(b, mine) else {
                step(what + ": the export", false, "no file, or no change in it where it was clicked"); continue
            }
            step(what + ": the export", file.0 <= placeBar, String(format: "%.2f px", file.0))
        }
    }

    /// The page and the stage as a person sees them, for a capture: a picked heal and its source, a clone along a stroke
    /// waiting for its develop, and a source held outside the picture.
    private static func looks(_ m: AppServices, _ s: OpenFrameSession) async {
        guard CommandLine.arguments.contains("--capture-window") else { return }
        s.change { $0.repairs = [] }
        await MacMasksCheck.settle(m)
        guard await layer(m, s), let shown = RepairStageProbe.placed?.shown else { return }
        func at(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: shown.minX + x * shown.width, y: shown.minY + y * shown.height) }
        let tools = RepairTools.shared
        tools.mode = .heal; tools.tool = .dust; tools.dustSize = 0.012; tools.scratchSize = 0.008; tools.feather = 0.5
        for p in [at(0.3, 0.3), at(0.55, 0.22), at(0.42, 0.45)] {
            let n = s.pickedRepairLayer?.count ?? 0
            _ = await click(p)
            _ = await MacMasksCheck.until(20, every: 50) { (s.pickedRepairLayer?.count ?? 0) > n }
        }
        await MacMasksCheck.pause(0.5)
        MacWindowCapture.capture(named: "look-heal")
        tools.mode = .clone; tools.tool = .scratches
        let n = s.pickedRepairLayer?.count ?? 0
        s.repairSelection = nil
        _ = await drag(at(0.35, 0.62), at(0.6, 0.7))
        _ = await MacMasksCheck.until(20, every: 50) { (s.pickedRepairLayer?.count ?? 0) > n }
        await MacMasksCheck.pause(0.5)
        let made = s.pickedRepair
        step("a clone along a stroke, by the pointer", made?.mode == .clone && made is RepairLine && made?.shift != nil, "\(s.pickedRepairLayer?.count ?? 0) repairs")
        MacWindowCapture.capture(named: "look-clone-stroke")
        guard let made, let shift = made.shift, let place = placement(s) else { return }
        Task { try? await Task.sleep(for: .milliseconds(1500)); MacWindowCapture.capture(named: "look-refused") }
        _ = await drag(place.shape(.init(made), by: shift).anchor, at(-0.02, 0.5), steps: 90)
        await MacMasksCheck.pause(0.8)
        s.change { $0.repairs = [] }
    }

    /// A pair's piece takes no repair: no stage over it, nothing in its wire (`LayerRules.takesMasks`, `RepairRules.acting`).
    private static func inAPair(_ m: AppServices, _ f: LibraryFrame) async {
        var e = f.edit
        var l = RepairLayer(name: "x")
        l.spots = [RepairSpot(centre: MaskPoint(0.5, 0.5), radius: 0.01, shift: RepairShift(0.05, 0), mode: .clone)]
        e.repairs = [l]
        step("a pair's piece clones nothing", RepairRules.acting(e, isComposite: true).isEmpty && RepairRules.word(e, isComposite: true).isEmpty
             && !RepairRules.word(e, isComposite: false).isEmpty, "its photographs keep theirs; the piece's develop has none")
    }
}
#endif
