//  MacRepairBurstCheck.swift — 修复's render scheduling on a 45 MP frame, in the running app (tools/repair_check.sh;
//  DESIGN 2.5.0 §1, bedrock §2.3 part 3a, the performance PRD's "Dedicated Repair workspace" acceptance).
//
//      CFFIXED_USER_HOME=<scratch> SpektraLab --library real --defaults-suite <name> --import DIR \
//          --repair-burst OUT [--repair-marks N] [--repair-burst-relaunch RUN1] [--repair-burst-break hold|ahead]
//
//  DIR holds a 45 MP NEF and a small JPEG (the other frame a switch goes to). Renders are counted by the scheduler's own
//  record of the jobs it started (`RenderQueue.startedJobs`, every kind but an export), decodes by the host's
//  (`EngineRouter.pageSourceCounts`) — never by timing:
//
//    - **entry**: the 图层 panel's 新建修复图层 disc, pressed through its own action; the page's clean decode kept from then;
//    - **a burst** of N marks by hand: each saved and outlined at once, **no** film or paper render while Repair owns the
//      canvas, the page's line "N repairs not developed yet"; Undo and Redo of a mark deferred like the mark;
//    - **an export started mid-burst** renders the marks (its own snapshot of the edit), against one made before them;
//    - **Develop Now**: one develop, no decode of the file (the kept decode), the picture healed where the marks are;
//    - **leaving** by 胶片's row, by another mode (编辑), by another frame: each **exactly one** develop of the latest marks;
//      the button again picks the layer the frame has (no second one); a develop in flight at entry takes no marks;
//      a frame left takes no late picture;
//    - the time from a mark's click to its outline on screen (its commit, then the main actor's next turn), and the
//      window the script reads `footprint -p` in (`burst-start` / `burst-end` files in OUT);
//    - **the relaunch** (`--repair-burst-relaunch RUN1`, after run 1 quit with marks pending): the marks and their Undo
//      kept, the frame's preview out of date, its first develop of the marks.
//
//  Writes `<out>/repair-burst.json` (and `recorded.json` in run 1). Exit 0 when every step is as it should be.

#if DEBUG && SPK_ENGINE
import CoreGraphics
import Foundation
import UIKit

@MainActor
enum MacRepairBurstCheck {
    private struct Step: Encodable { var name: String; var ok: Bool; var detail: String; var seconds: Double }
    struct Recorded: Codable { var frame: UUID; var repairs: Int; var label: String; var pending: Int }

    static func run(_ model: AppServices, arguments: [String] = CommandLine.arguments) {
        guard let i = arguments.firstIndex(of: "--repair-burst"), i + 1 < arguments.count else { return }
        let out = URL(fileURLWithPath: arguments[i + 1], isDirectory: true)
        let marks = arguments.firstIndex(of: "--repair-marks").flatMap { $0 + 1 < arguments.count ? Int(arguments[$0 + 1]) : nil } ?? 10
        let relaunch = arguments.firstIndex(of: "--repair-burst-relaunch").flatMap {
            $0 + 1 < arguments.count ? URL(fileURLWithPath: arguments[$0 + 1], isDirectory: true) : nil
        }
        // A broken rule put back, for the check's own self-test (it must go red): `hold`, every mark developed as before
        // 2.5.0; `ahead`, no clean decode kept on entry.
        switch arguments.firstIndex(of: "--repair-burst-break").flatMap({ $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }) {
        case "hold": OpenFrameSession.repairHoldsMarks = false
        case "ahead": OpenFrameSession.repairKeepsSourceAhead = false
        case "owner": EngineHost.slotIgnoresOwner = true      // the kept decode's slot kept and dropped whoever's it is
        default: break
        }
        Task { await walk(model, out: out, marks: marks, relaunch: relaunch) }
    }

    /// The renders the scheduler started for `id`, by kind; an export's left out (it is not the canvas's).
    private static func renders(_ m: AppServices, _ id: UUID) -> [JobKind: Int] {
        (m.scheduler.startedJobs[id] ?? [:]).filter { $0.key != .export }
    }
    private static func total(_ k: [JobKind: Int]) -> Int { k.values.reduce(0, +) }
    /// The develops of the frame, its stock cards left out: a card's key still carries the repairs on this branch, so the
    /// strip's cards follow a develop of the marks when the strip is on screen — the stock browser's work (D4) takes
    /// repairs out of the card's key. Said beside the count, never hidden.
    private static func develops(_ k: [JobKind: Int]) -> Int { k.filter { $0.key != .stockPreview }.values.reduce(0, +) }
    private static func since(_ a: [JobKind: Int], _ b: [JobKind: Int]) -> String {
        let kinds = Set(a.keys).union(b.keys).sorted { $0.rawValue < $1.rawValue }
        let moved = kinds.compactMap { k -> String? in
            let d = (b[k] ?? 0) - (a[k] ?? 0)
            return d == 0 ? nil : "\(k.rawValue) +\(d)"
        }
        return moved.isEmpty ? "none" : moved.joined(separator: ", ")
    }

    private static func walk(_ m: AppServices, out: URL, marks: Int, relaunch: URL?) async {
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var steps: [Step] = []
        var clock = Date()
        func step(_ name: String, _ ok: Bool, _ detail: String) {
            steps.append(Step(name: name, ok: ok, detail: detail, seconds: Date().timeIntervalSince(clock)))
            print("repair-burst: \(ok ? "ok  " : "FAIL") \(name) -- \(detail)")
            clock = Date()
        }
        var quitting = false
        defer {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try? enc.encode(steps).write(to: out.appendingPathComponent("repair-burst.json"))
            print("repair-burst: done, \(steps.filter(\.ok).count) of \(steps.count) as they should be")
            if quitting { m.settleForQuit() }
            exit(steps.allSatisfy(\.ok) && !steps.isEmpty ? 0 : 1)
        }
        let photos = await MacHistoryCheck.photographs(m, atLeast: relaunch == nil ? 2 : 1)
        MacLibraryUI.store(m).move.dismiss()
        if let relaunch { return await relaunched(m, photos, previous: relaunch, step: step) }
        guard let raw = photos.filter(\.isRAW).max(by: { $0.originalSize.width * $0.originalSize.height < $1.originalSize.width * $1.originalSize.height }),
              let other = photos.first(where: { $0.id != raw.id }) else {
            return step("a 45 MP RAW and another frame", false, "\(photos.count) photographs")
        }
        let id = raw.id
        step("a 45 MP RAW and another frame", raw.originalSize.width * raw.originalSize.height >= 40_000_000,
             "\(raw.fileName) \(raw.originalSize.width) x \(raw.originalSize.height), the decoder \(m.settings.rawDecoder.rawValue); the other \(other.fileName)")
        _ = await MacMasksCheck.until(60, every: 200) { m.library.frame(id).map { !$0.develop.isBusy } ?? false }
        guard let s = await MacMasksCheck.develop(m, id), let before = s.developedCGImage else {
            return step("the page", false, "no develop")
        }
        MacRepairCheck.write(before, out.appendingPathComponent("0-before.png"))
        // An export before any mark: what the one made mid-burst is held against.
        let exportEdge = 2048
        guard let e0 = await MacRepairCheck.exported(m, id, longEdge: exportEdge, as: out.appendingPathComponent("1-export-before.png")) else {
            return step("an export before the marks", false, "none")
        }
        await MacMasksCheck.settle(m)

        // Entry, through the disc.
        let d0 = m.darkroom.pageSourceCounts(id).decodes
        guard let layerID = await MacRepairCheck.pressRepairButton(s) else { return step("Repair from its own button", false, "nothing answered") }
        let label = await MacMasksCheck.lastLabel(m, id)
        step("Repair from its own button", s.edit.repairs.count == 1 && label == "New Repair Layer",
             "\(s.edit.repairs.count) repair layer, picked \(s.layerPick.key), the step \(label)")
        // The canonical decode the patches are chosen on (made once, on the pick), then the page's clean decode.
        if let source = s.findSource { _ = try? await RepairFinding.shared.canonical(source, size: raw.originalSize) }
        let kept = await MacMasksCheck.until(60, every: 100) { m.darkroom.pageSourceCounts(id).keptBytes > 0 }
        let k0 = m.darkroom.pageSourceCounts(id)
        step("the page's clean decode kept from entry", kept,
             "\(k0.keptBytes >> 20) MB kept, \(k0.decodes - d0) decode of the file made for it")
        await MacMasksCheck.settle(m)

        // The burst.
        let tools = RepairTools.shared
        tools.tool = .dust
        tools.dustSize = 0.006
        let r0 = renders(m, id), dBurst = m.darkroom.pageSourceCounts(id).decodes
        try? Data().write(to: out.appendingPathComponent("burst-start"))
        var placed: [MaskPoint] = []
        var latencies: [Double] = []
        let rows = max(1, (marks + 5) / 6)
        for k in 0..<marks {
            let p = MaskPoint(0.15 + 0.14 * Double(k % 6), 0.15 + 0.7 * Double(k / 6) / Double(max(rows - 1, 1)))
            let had = s.pickedRepairLayer?.count ?? 0
            let t0 = Date()
            s.addRepair(spot: p)
            _ = await MacMasksCheck.until(30, every: 2) { (s.pickedRepairLayer?.count ?? 0) > had }
            // On screen: the outline is drawn from the layer at the main actor's next turn.
            await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
            latencies.append(Date().timeIntervalSince(t0) * 1000)
            placed.append(p)
        }
        try? await Task.sleep(for: .seconds(2))   // past the film side's pause and any develop it would ask
        try? Data().write(to: out.appendingPathComponent("burst-end"))
        let r1 = renders(m, id)
        let sorted = latencies.sorted()
        let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        step("a burst of \(marks) marks: no film or paper render while Repair owns the canvas",
             total(r1) == total(r0) && s.pickedRepairLayer?.count == marks,
             "renders \(since(r0, r1)); \(s.pickedRepairLayer?.count ?? 0) marks kept; decodes \(m.darkroom.pageSourceCounts(id).decodes - dBurst)")
        step("each mark outlined at once", median < 250,
             String(format: "click to outline: median %.0f ms, worst %.0f ms over %d marks (load %@)", median, sorted.last ?? 0, latencies.count,
                    ProcessInfo.processInfo.loadText))
        step("the page's line says what waits", s.repairsPending == marks && s.status.text == OpenFrameSession.repairsWaiting(marks),
             "pending \(s.repairsPending), the line '\(s.status.text)'")

        // The window as a person sees it now: the bandage disc beside "+", the outlines, the line and Develop Now.
        MacWindowCapture.capture(named: "burst-pending")
        try? await Task.sleep(for: .seconds(1))
        // The strip under the picture as last drawn: the line whole and Develop Now beside it, enabled.
        let drawn = MacInfoStrip.drawn?.shown, button = MacInfoStrip.drawnAction
        step("the strip under the picture draws the line and Develop Now",
             drawn == s.status.text && button?.id == "repair.develop-now" && button?.enabled == true,
             "drawn '\(drawn ?? "none")' in \(Int(MacInfoStrip.drawn?.width ?? 0)) pt, the button "
                + (button.map { $0.id + ($0.enabled ? ", enabled" : ", greyed") } ?? "not drawn"))

        // Trap 33: the surfaces that show the frame (the navigator, the info strip's viewer, the Export page's preview:
        // `MacShownFrame`) show the canvas's picture, not a develop of their own of the marks.
        if let f = m.library.frame(id) {
            let shown = MacShownFrame.of(f, model: m).developed?.stamp
            step("the surfaces that show the frame show the canvas's picture while marks wait", shown != nil && shown == s.developed?.stamp,
                 "the shown frame's develop is the page's: \(shown == s.developed?.stamp)")
        }

        // Undo and Redo of a mark: deferred like the mark.
        s.undo()
        _ = await MacMasksCheck.until(10) { (s.pickedRepairLayer?.count ?? 0) == marks - 1 }
        try? await Task.sleep(for: .seconds(1))
        let undone = s.repairsPending == marks - 1
        s.redo()
        _ = await MacMasksCheck.until(10) { (s.pickedRepairLayer?.count ?? 0) == marks }
        try? await Task.sleep(for: .seconds(1))
        let r2 = renders(m, id)
        step("Undo and Redo of a mark in Repair develop nothing", undone && s.repairsPending == marks && total(r2) == total(r0),
             "renders \(since(r0, r2)); pending after Undo \(undone ? marks - 1 : -1), after Redo \(s.repairsPending)")

        // An export started with the marks pending: its own snapshot of the edit, the marks healed in it.
        let discs = (s.pickedRepairLayer?.spots ?? []).map { ($0.centre, $0.radius) }
        if let e1 = await MacRepairCheck.exported(m, id, longEdge: exportEdge, as: out.appendingPathComponent("2-export-mid-burst.png")) {
            let inside = MacRepairCheck.meanDifference(e0, e1, at: discs, inside: true)
            let outside = MacRepairCheck.meanDifference(e0, e1, at: discs, inside: false)
            step("an export started with marks pending renders them", inside > 3 * max(outside, 0.25),
                 String(format: "against the export before them: inside the marks %.2f sRGB codes moved, outside %.2f", inside, outside))
        } else { step("an export started with marks pending renders them", false, "no export") }
        let r3 = renders(m, id)
        step("the export started no canvas render", total(r3) == total(r0), "renders \(since(r0, r3)); still pending \(s.repairsPending)")

        // Develop Now: one develop of the latest marks, from the kept decode, and Repair stays.
        let d4 = m.darkroom.pageSourceCounts(id).decodes
        s.developRepairsNow()
        _ = await MacMasksCheck.until(60, every: 50) { s.repairsPending == 0 }
        await MacMasksCheck.settle(m)
        let r4 = renders(m, id)
        let healed = s.developedCGImage.map { MacRepairCheck.meanDifference(before, $0, at: discs, inside: true) } ?? 0
        let healedOut = s.developedCGImage.map { MacRepairCheck.meanDifference(before, $0, at: discs, inside: false) } ?? 255
        step("Develop Now: one develop, no decode of the file, still in Repair",
             total(r4) - total(r3) == 1 && m.darkroom.pageSourceCounts(id).decodes == d4 && s.layerPick.repairID == layerID && s.repairsPending == 0
                && healed > 2 * max(healedOut, 0.25),
             String(format: "renders %@; decodes +%d; the canvas inside the marks %.2f, outside %.2f; picked %@", since(r3, r4),
                    m.darkroom.pageSourceCounts(id).decodes - d4, healed, healedOut, s.layerPick.key))
        if let page = s.developedCGImage { MacRepairCheck.write(page, out.appendingPathComponent("3-develop-now.png")) }
        MacWindowCapture.capture(named: "burst-develop-now")

        /// `n` more marks, then `leave()`; exactly one develop asked for them.
        func leaving(_ how: String, _ n: Int, offset: Double, _ leave: () -> Void, settled: () async -> Void) async {
            let a = renders(m, id), d = m.darkroom.pageSourceCounts(id).decodes
            for k in 0..<n {
                let had = s.pickedRepairLayer?.count ?? 0
                s.addRepair(spot: MaskPoint(0.22 + 0.14 * Double(k), 0.25 + offset))
                _ = await MacMasksCheck.until(30, every: 5) { (s.pickedRepairLayer?.count ?? 0) > had }
            }
            try? await Task.sleep(for: .seconds(1))
            let during = renders(m, id), pending = s.repairsPending
            leave()
            await settled()
            let after = renders(m, id)
            step("leaving by \(how): one develop of the latest marks",
                 total(during) == total(a) && pending == n && develops(after) - develops(during) == 1,
                 "while marking \(since(a, during)), pending \(pending); on leaving \(since(during, after)); decodes +\(m.darkroom.pageSourceCounts(id).decodes - d)")
        }
        await leaving("胶片's row", 3, offset: 0.1, { s.pick(row: .film) }, settled: {
            await MacMasksCheck.settle(m)
        })
        let wanted = m.darkroom.stamp(raw, edit: s.edit, longEdge: m.library.frame(id)?.previewDevelopLongEdge(s.edit) ?? 0)
        step("the canvas is of the edit after leaving", s.developed?.stamp == wanted && s.repairsPending == 0,
             "the picture's stamp is the edit's: \(s.developed?.stamp == wanted)")

        // In again: the button picks the layer the frame has. A develop already in flight as Repair is entered takes no
        // marks made after it, and is the only one.
        let rIn = renders(m, id)
        s.change { $0.params.exposureCompensationEV += 0.3 }
        let again = await MacRepairCheck.pressRepairButton(s)
        step("the button picks the frame's repair layer", again == layerID && s.edit.repairs.count == 1,
             "\(s.edit.repairs.count) repair layer, picked \(s.layerPick.key)")
        for k in 0..<2 {
            let had = s.pickedRepairLayer?.count ?? 0
            s.addRepair(spot: MaskPoint(0.3 + 0.2 * Double(k), 0.45))
            _ = await MacMasksCheck.until(30, every: 5) { (s.pickedRepairLayer?.count ?? 0) > had }
        }
        await MacMasksCheck.settle(m)
        let rFlight = renders(m, id)
        step("a develop in flight at entry is the only one, and takes no later mark",
             develops(rFlight) - develops(rIn) == 1 && s.repairsPending == 2,
             "renders \(since(rIn, rFlight)); pending \(s.repairsPending)")
        s.developRepairsNow()
        _ = await MacMasksCheck.until(60, every: 50) { s.repairsPending == 0 }
        await MacMasksCheck.settle(m)

        await leaving("another mode (编辑)", 3, offset: 0.2, { s.show(.edit) }, settled: { await MacMasksCheck.settle(m) })
        s.show(.develop)
        await MacMasksCheck.settle(m)

        // Another frame: the page closes; its one develop is the frame's own (its kept develop of the edit).
        weak var left = s
        await leaving("another frame", 3, offset: 0.3, { m.router.toDevelop(other.id) }, settled: {
            _ = await MacMasksCheck.until(30) { m.openSession(other.id)?.developed != nil }
            _ = await MacMasksCheck.until(90, every: 200) {
                guard let f = m.library.frame(id) else { return false }
                return f.developed?.stamp == m.darkroom.stamp(f, edit: f.edit, longEdge: f.previewDevelopLongEdge(f.edit))
            }
            await MacMasksCheck.settle(m)
        })
        let f = m.library.frame(id)
        let keptOfEdit = f.map { $0.developed?.stamp == m.darkroom.stamp($0, edit: $0.edit, longEdge: $0.previewDevelopLongEdge($0.edit)) } ?? false
        try? await Task.sleep(for: .seconds(2))
        step("the frame left keeps a develop of its marks, and takes no late picture",
             keptOfEdit && (left?.developed == nil),
             "kept develop of the edit \(keptOfEdit); the closed page's picture \(left?.developed == nil ? "none" : "landed late")")

        // A quick A → B → A, Repair entered on each (2026-11-25's review): the kept decode's slot names its frame in every
        // keep and drop. A is the RAW (its decode ahead takes long enough for a switch to overtake it), B the small frame.
        await quickSwitch(m, a: id, b: other.id, step: step)

        // The relaunch's half: back on the RAW, marks pending, then quit as ⌘Q does (`settleForQuit`).
        guard let s2 = await MacMasksCheck.develop(m, id), await MacRepairCheck.pressRepairButton(s2) != nil else {
            return step("marks pending at quit", false, "no page")
        }
        for k in 0..<3 {
            let had = s2.pickedRepairLayer?.count ?? 0
            s2.addRepair(spot: MaskPoint(0.25 + 0.2 * Double(k), 0.8))
            _ = await MacMasksCheck.until(30, every: 5) { (s2.pickedRepairLayer?.count ?? 0) > had }
        }
        try? await Task.sleep(for: .seconds(1))
        let lastLabel = await MacMasksCheck.lastLabel(m, id)
        let rec = Recorded(frame: id, repairs: s2.pickedRepairLayer?.count ?? 0, label: lastLabel, pending: s2.repairsPending)
        try? JSONEncoder().encode(rec).write(to: out.appendingPathComponent("recorded.json"))
        step("marks pending at quit", rec.pending == 3, "\(rec.repairs) marks, \(rec.pending) pending, the last step \(rec.label)")
        m.library.persistence?.saveNow(m.library.frames, folders: [], selectedID: nil)
        quitting = true
    }

    /// **A quick switch with Repair entered on each frame** (`EngineHost.baseSource`'s owner). Decodes are the host's count
    /// of the canvas's decodes of each file (`pageSourceCounts`), kept bytes the slot's for that frame — never timing:
    ///  1. A heals nothing; Repair entered (its clean decode made ahead, a 45 MP decode), a mark placed, and the page moved
    ///     to B before the decode lands: once it lands, **nothing is kept for A**, whose page is closed (before 2026-11-25
    ///     the decode was kept for nobody until the next canvas develop).
    ///  2. B given a repair that heals, so B's page keeps its decode; A, healing nothing again, entered and left before its
    ///     decode lands, with no mark (so its page lets go when the decode lands): A's late "let go" must not take **B's** — B's next Develop Now opens from its kept decode, **no decode**
    ///     (before: A's release dropped the one slot whoever's it was, and B decoded its file again).
    ///  3. Back to A, Repair entered: A's Develop Now no decode either, and nothing kept for B, closed.
    /// `--repair-burst-break owner` puts the ownerless slot back and must be red.
    private static func quickSwitch(_ m: AppServices, a: UUID, b: UUID, step: (String, Bool, String) -> Void) async {
        func counts(_ id: UUID) -> (decodes: Int, keptBytes: Int) { m.darkroom.pageSourceCounts(id) }
        func open(_ id: UUID) async -> OpenFrameSession? {
            m.router.toDevelop(id)
            _ = await MacMasksCheck.until(30) { m.openSession(id) != nil }
            guard let s = m.openSession(id) else { return nil }
            _ = await MacMasksCheck.until(90, every: 100) { s.developed != nil && !s.isCatchingUp }
            return s
        }
        func mark(_ s: OpenFrameSession, _ p: MaskPoint) async {
            let had = s.pickedRepairLayer?.count ?? 0
            s.addRepair(spot: p)
            _ = await MacMasksCheck.until(10, every: 5) { (s.pickedRepairLayer?.count ?? 0) > had }
        }
        /// On `s`: Repair entered, a mark, Develop Now: the decodes of its file that cost.
        func developNowDecodes(_ s: OpenFrameSession, _ id: UUID, _ p: MaskPoint) async -> Int {
            guard await MacRepairCheck.pressRepairButton(s) != nil else { return -1 }
            _ = await MacMasksCheck.until(30, every: 100) { counts(id).keptBytes > 0 }
            await MacMasksCheck.settle(m)
            await mark(s, p)
            let d = counts(id).decodes
            s.developRepairsNow()
            _ = await MacMasksCheck.until(60, every: 50) { s.repairsPending == 0 }
            await MacMasksCheck.settle(m)
            return counts(id).decodes - d
        }
        /// A, healing nothing: Repair entered (a mark at once where `marking`: a frame that heals keeps its decode, so its
        /// page's own let-go keeps it), and the page moved to B while A's decode ahead runs. What is kept for A the moment
        /// that decode lands (a later canvas develop of B's may clear the slot: read before it can).
        func enterAndLeave(_ sa: OpenFrameSession, marking: Bool) async -> (landed: Bool, aheadFor: Int, keptOnLanding: Int) {
            sa.change { $0.repairs = [] }
            await MacMasksCheck.settle(m)
            let before = counts(a).decodes, begun = m.darkroom.aheadBegun(a)
            guard await MacRepairCheck.pressRepairButton(sa) != nil else { return (false, 0, 0) }
            if marking { await mark(sa, MaskPoint(0.5, 0.5)) }
            // The switch once A's decode ahead is under way (and before it lands: a 45 MP decode).
            _ = await MacMasksCheck.until(30, every: 2) { m.darkroom.aheadBegun(a) > begun }
            m.router.toDevelop(b)
            // A's decode ahead lands (the count moves) whatever page is open by then.
            let landed = await MacMasksCheck.until(30, every: 2) { counts(a).decodes > before }
            try? await Task.sleep(for: .milliseconds(20))
            let keptOnLanding = counts(a).keptBytes
            _ = await MacMasksCheck.until(30) { m.openSession(b)?.developed != nil }
            await MacMasksCheck.settle(m)
            try? await Task.sleep(for: .seconds(1))
            return (landed, counts(a).decodes - before, keptOnLanding)
        }

        // A decode ahead lands 1.5 s later than this Mac makes it (a slower Mac's, or a larger file's), so the switch
        // overtakes it every run: on this Mac a 45 MP decode at the page's size lands before the page has closed.
        EngineHost.aheadLandsLater = 1.5
        defer { EngineHost.aheadLandsLater = 0 }
        // 1. Kept for nobody.
        guard let sa = await open(a) else { return step("a quick switch: A's page", false, "no page") }
        await MacMasksCheck.settle(m)
        let r1 = await enterAndLeave(sa, marking: true)
        let keptA = counts(a).keptBytes
        step("a quick switch: A's decode made ahead lands after A closed, and nothing is kept for A",
             r1.landed && r1.keptOnLanding == 0 && keptA == 0 && m.openSession(a) == nil,
             "A's decode ahead landed \(r1.landed) (\(r1.aheadFor) decode); kept for A as it landed \(r1.keptOnLanding >> 20) MB, after B's develop \(keptA >> 20) MB; A's page open \(m.openSession(a) != nil)")

        // 2. B's kept decode survives A's late let-go.
        guard let sb = m.openSession(b) else { return step("a quick switch: B's page", false, "no page") }
        let bFirst = await developNowDecodes(sb, b, MaskPoint(0.3, 0.3))
        let keptB0 = counts(b).keptBytes
        guard let sa2 = await open(a) else { return step("a quick switch: A again", false, "no page") }
        await MacMasksCheck.settle(m)
        let r2 = await enterAndLeave(sa2, marking: false)
        guard let sb2 = m.openSession(b) else { return step("a quick switch: B again", false, "no page") }
        let keptB = counts(b).keptBytes
        await mark(sb2, MaskPoint(0.6, 0.4))
        let db = counts(b).decodes
        sb2.developRepairsNow()
        _ = await MacMasksCheck.until(60, every: 50) { sb2.repairsPending == 0 }
        await MacMasksCheck.settle(m)
        let bNow = counts(b).decodes - db
        step("a quick switch: A's late let-go leaves B's kept decode, and B's next Develop Now decodes nothing",
             bFirst == 0 && keptB0 > 0 && r2.landed && keptB > 0 && bNow == 0,
             "B's first Develop Now +\(bFirst) decodes; B kept \(keptB0 >> 20) MB, after A's switch \(keptB >> 20) MB; A's ahead landed \(r2.landed); B's Develop Now after it +\(bNow) decodes")

        // 3. Back to A.
        guard let sa3 = await open(a) else { return step("a quick switch: back to A", false, "no page") }
        await MacMasksCheck.settle(m)
        let aNow = await developNowDecodes(sa3, a, MaskPoint(0.4, 0.6))
        step("a quick switch: back on A, Repair's Develop Now decodes nothing, and nothing is kept for B, closed",
             aNow == 0 && counts(b).keptBytes == 0 && counts(a).keptBytes > 0,
             "A's Develop Now +\(aNow) decodes; kept for B \(counts(b).keptBytes >> 20) MB, for A \(counts(a).keptBytes >> 20) MB")
    }

    private static func relaunched(_ m: AppServices, _ photos: [LibraryFrame], previous: URL,
                                   step: (String, Bool, String) -> Void) async {
        guard let data = try? Data(contentsOf: previous.appendingPathComponent("recorded.json")),
              let rec = try? JSONDecoder().decode(Recorded.self, from: data),
              let frame = m.library.frame(rec.frame) else { return step("the relaunch", false, "nothing recorded, or the frame is gone") }
        let count = frame.edit.repairs.first?.count ?? 0
        let stale = m.darkroom.needsDevelop(frame)
        step("the marks are kept, and the preview reads out of date", count == rec.repairs && stale,
             "\(count) of \(rec.repairs) marks; the kept preview needs a develop: \(stale)")
        guard let s = await MacMasksCheck.develop(m, rec.frame) else { return step("the page after the relaunch", false, "no develop") }
        let f = m.library.frame(rec.frame)
        let ofEdit = f.map { s.developed?.stamp == m.darkroom.stamp($0, edit: s.edit, longEdge: $0.previewDevelopLongEdge(s.edit)) } ?? false
        step("the first develop after the relaunch is of the marks", ofEdit && s.repairsPending == 0, "the picture is of the edit: \(ofEdit)")
        let label = await MacMasksCheck.lastLabel(m, rec.frame)
        s.undo()
        _ = await MacMasksCheck.until(10) { (s.edit.repairs.first?.count ?? 0) == rec.repairs - 1 }
        step("Undo of the last mark survives the relaunch", label == rec.label && (s.edit.repairs.first?.count ?? 0) == rec.repairs - 1,
             "the last step \(label), \(s.edit.repairs.first?.count ?? 0) marks after Undo")
    }
}

extension ProcessInfo {
    /// The 1-minute load, for a measurement's note.
    var loadText: String {
        var load = [Double](repeating: 0, count: 3)
        return getloadavg(&load, 3) > 0 ? String(format: "%.2f", load[0]) : "?"
    }
}
#endif
