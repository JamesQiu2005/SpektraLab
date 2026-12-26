//  MacStockPerfCheck.swift — what Develop's film and paper browser costs, action by action, in the running app
//  (2.5.0, 2026-11-24; `tools/stock_perf_check.sh`):
//
//      CFFIXED_USER_HOME=<scratch> SpektraLab --stock-perf-check <dir> --stock-perf-pictures <raw-a> <raw-b> \
//          --defaults-suite <suite> [--capture-window <dir>]
//
//  The owner called the Develop page "almost not usable" once the catalogue went from 29 films to 121 (PR #143). The
//  measurements behind that were taken on another Mac (docs/prd/2026-11-23-2.5.0-bedrock.md §2.2), so this one is
//  repeatable on any: two RAWs copied into `<dir>/work`, made frames, and the actions that hurt, each measured alone:
//
//  - `open`: the first RAW opened in Develop, the film strip on All (every film), until its cards on screen are current;
//  - `walk`: the film grid scrolled end to end, waiting at each window for the cards there: every card of this edit
//    made once (what the old handoff called "walking all 121 per edit state");
//  - `scroll`: the same walk again, every card already made: what scrolling alone costs;
//  - `film-edit`, `print-edit`: Film Exposure +0.5 EV, then Print Brightness +0.3: the cards on screen made again;
//  - `repair-edit`, `edit-edit`: a dust spot healed, an Edit (Layer 2) exposure: a card compares films and papers, so
//    neither should make a card again (the owner's D4);
//  - `walk-edited`: the grid walked under the edit as it now stands;
//  - `switch`: the second RAW opened, until its cards on screen are current.
//
//  Each row says, for its action: the card renders asked for and made, served from memory and read from disk, the
//  card plans made, how often SwiftUI evaluated a card's face, a grid and the panel (`StockPerf`), the main thread's
//  CPU time and share of the wall, its longest stall and its time in stalls over 100 ms (a probe off the main thread
//  pings it every 5 ms), the time until the cards on screen were current (`visible_s`), the whole walk's (`all_s`),
//  and the app's footprint (`phys_footprint`, what `footprint -p` reads). The counts are what to compare across a busy
//  Mac: two other builds running move the seconds, not the counts. `<dir>/report.json` holds the rows; each is also a
//  `stock-perf: ROW` line. Before the last row's footprint is read the app prints `stock-perf: FOOTPRINT` and waits
//  for the script's `footprint -p` (`<dir>/footprint.txt`), with every card of both frames made.
//
//  And what the run holds, red when it fails: every action's cards become current; `repair-edit` and `edit-edit`
//  make no card and leave every card's very image (D4); after the footprint, a posted memory warning empties the
//  cards' memory and up to eight cards read back from disk and made afresh are compared by their pixels (`cacheAgrees`);
//  last, the card's key against every leaf of the edit (`keyCases`).
//
//  **In the Release build too** (the owner's complaint was about both, and their SwiftUI differs): only with its
//  argument, a scratch home (`CFFIXED_USER_HOME`) and a defaults suite of its own, so it can never touch a person's
//  library or settings; without them it says so and exits.

#if targetEnvironment(macCatalyst)
import Darwin
import Foundation
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
enum MacStockPerfCheck {
    static func startIfAsked(model: AppServices, arguments: [String] = CommandLine.arguments) {
        guard let i = MacCheckFolder.index(of: "--stock-perf-check", in: arguments) else { return }
        setvbuf(stdout, nil, _IOLBF, 0)
        let out = URL(fileURLWithPath: arguments[i + 1])
        // Never on a person's own library or settings.
        // In Release `--defaults-suite` is not honoured, so its presence alone is not settings of the run's own.
        guard StockPerf.mayMeasure(environment: ProcessInfo.processInfo.environment, arguments: arguments,
                                   bundleID: Bundle.main.bundleIdentifier, defaultsAreOwn: model.defaults !== UserDefaults.standard) else {
            print("stock-perf: FAIL runs only under a scratch home (CFFIXED_USER_HOME) with settings of its own: a --defaults-suite "
                  + "the build honours, or a check's copy of the app (tools/check_app.sh)")
            exit(2)
        }
        var pictures: [URL] = []
        if let p = arguments.firstIndex(of: "--stock-perf-pictures") {
            pictures = arguments[(p + 1)...].prefix { !$0.hasPrefix("--") }.map { URL(fileURLWithPath: $0) }
        }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            let report = await run(model, out: out, pictures: pictures)
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: out.appending(path: "report.json"))
            }
            let failures = (report["failures"] as? [String]) ?? ["no report"]
            print("stock-perf: \(failures.isEmpty ? "PASS" : "FAIL (\(failures.count))") — \(out.appending(path: "report.json").path)")
            await model.macLibrary.host.shutdown()
            exit(failures.isEmpty ? 0 : 1)
        }
    }

    // MARK: waiting

    static func until(_ seconds: Double, every ms: Int = 50, _ done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(ms))
        }
        return done()
    }

    static func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    /// The window, where the run was given `--capture-window` (after an action's row: it costs the row nothing).
    static func capture(_ name: String) async {
        guard CommandLine.arguments.contains("--capture-window") else { return }
        MacWindowCapture.capture(named: name)
        await pause(0.5)
    }

    /// Nothing queued or running.
    static func idle(_ m: AppServices, _ seconds: Double = 120) async -> Bool {
        await until(seconds, every: 50) { m.scheduler.snapshots.isEmpty }
    }

    // MARK: the film grid on screen

    /// The film grid's scroll view: the one in the window as tall inside as the film strip's cards are laid at its
    /// width (`StockGridLayout`, and the room under them that lets it reach its foot), as `MacStockGridCheck` finds it.
    static func filmGrid(_ cards: [StockPreviewCard]) -> UIScrollView? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        var found: [UIScrollView] = []
        func walk(_ v: UIView) {
            if let s = v as? UIScrollView, !s.isHidden, s.bounds.width > 0, s.bounds.height > 0 { found.append(s) }
            v.subviews.forEach(walk)
        }
        windows.forEach(walk)
        let groups = StockPreviewRules.groups(cards).map { (headed: !$0.brand.isEmpty, count: $0.cards.count) }
        return found.first { s in
            let l = StockGridLayout(groups: groups, width: Double(s.bounds.width))
            return s.contentSize.width <= s.bounds.width + 0.5
                && abs(Double(s.contentSize.height) - l.content - l.trailing(window: Double(s.bounds.height))) < 1
        }
    }

    // MARK: one action

    /// What the counters and the clocks read at one moment. An action's first one also starts its stalls afresh.
    @MainActor struct Mark {
        let tally: StockPerf.Tally
        let cpu: Double
        let wall: Date
        init(starting: Bool = true) {
            if starting { _ = MainThreadProbe.shared.take() }
            tally = StockPerf.tally; cpu = MainThreadProbe.shared.cpu(); wall = Date()
        }
    }

    static func record(_ name: String, from a: Mark, visible: Double?, all: Double?, ok: Bool, extra: [String: Any] = [:]) -> [String: Any] {
        let stalls = MainThreadProbe.shared.take()
        let b = Mark(starting: false), t = b.tally, s = a.tally
        let wall = b.wall.timeIntervalSince(a.wall), cpu = b.cpu - a.cpu
        func r(_ x: Double, _ places: Double = 1000) -> Double { (x * places).rounded() / places }
        var f: [String: Any] = [
            "action": name, "ok": ok,
            "submitted": t.submitted - s.submitted, "rendered": t.rendered - s.rendered, "cancelled": t.cancelled - s.cancelled,
            "failed": t.failed - s.failed, "from_memory": t.fromMemory - s.fromMemory, "from_disk": t.fromDisk - s.fromDisk,
            "plans": t.plans - s.plans, "state_changes": t.stateChanges - s.stateChanges,
            "card_bodies": t.cardBodies - s.cardBodies, "grid_bodies": t.gridBodies - s.gridBodies, "panel_bodies": t.panelBodies - s.panelBodies,
            "main_cpu_s": r(cpu), "wall_s": r(wall), "main_busy": wall > 0 ? r(cpu / wall, 100) : 0,
            "longest_stall_ms": Int(stalls.longest * 1000), "stalled_ms": Int(stalls.over100 * 1000),
            "footprint_mb": Int(MemoryProbe.footprint() >> 20),
        ]
        if let visible { f["visible_s"] = r(visible) }
        if let all { f["all_s"] = r(all) }
        for (k, v) in extra { f[k] = v }
        let order = ["action", "submitted", "rendered", "from_memory", "from_disk", "plans", "card_bodies", "grid_bodies",
                     "panel_bodies", "main_cpu_s", "main_busy", "longest_stall_ms", "stalled_ms", "visible_s", "all_s", "wall_s",
                     "footprint_mb", "cancelled", "failed", "state_changes", "ok"]
        let words = order.compactMap { k in f[k].map { "\(k)=\($0)" } } + extra.keys.sorted().filter { !order.contains($0) }.map { "\($0)=\(f[$0]!)" }
        print("stock-perf: ROW " + words.joined(separator: " "))
        return f
    }

    /// Seconds until every card of `strip` on screen is current (`StockPreviews.current`), or nil past `limit`.
    static func visibleCurrent(_ m: AppServices, _ strip: StockStrip, from start: Date, limit: Double = 90) async -> Double? {
        let ok = await until(limit, every: 20) {
            let c = m.stockPreviews.current(strip)
            return c.shown > 0 && c.current == c.shown
        }
        return ok ? Date().timeIntervalSince(start) : nil
    }

    /// The film grid scrolled from its top to its foot a window at a time, waiting at each for the cards there; then
    /// back to the top. Seconds for the whole of it, nil where a window's cards were not current within the limit.
    static func walk(_ m: AppServices, _ strip: StockStrip, grid: UIScrollView, perWindow: Double = 60, captureWalk: Bool = false) async -> (Double?, Int) {
        let start = Date()
        let window = Double(grid.bounds.height)
        let most = max(Double(grid.contentSize.height) - window, 0)
        var y = 0.0, windows = 0, ok = true
        grid.setContentOffset(.zero, animated: false)
        while true {
            grid.setContentOffset(CGPoint(x: 0, y: y), animated: false)
            windows += 1
            await pause(0.05)
            if await visibleCurrent(m, strip, from: Date(), limit: perWindow) == nil { ok = false }
            if windows == 12, captureWalk { await capture("walk-mid") }
            if y >= most - 0.5 { break }
            y = min(y + max(window - StockGridRule.brandHeader - 8, 40), most)
        }
        grid.setContentOffset(.zero, animated: false)
        await pause(0.05)
        _ = await visibleCurrent(m, strip, from: Date(), limit: perWindow)
        return (ok ? Date().timeIntervalSince(start) : nil, windows)
    }

    // MARK: the run

    static func develop(_ m: AppServices, _ id: UUID) async -> OpenFrameSession? {
        m.router.toDevelop(id)
        _ = await until(30) { m.openSession(id) != nil }
        guard let s = m.openSession(id) else { return nil }
        _ = await until(90, every: 50) { s.developed != nil && s.developedCGImage != nil && !s.isCatchingUp }
        return s
    }

    static func run(_ model: AppServices, out: URL, pictures: [URL]) async -> [String: Any] {
        var failures: [String] = [], rows: [[String: Any]] = []
        func check(_ ok: Bool, _ what: String) {
            if !ok { failures.append(what); print("stock-perf: FAIL \(what)") }
        }
        guard pictures.count >= 2 else { return ["failures": ["two pictures (--stock-perf-pictures a b)"]] }
        let fm = FileManager.default
        let work = out.appending(path: "work"), folder = work.appending(path: "Perf")
        try? fm.removeItem(at: work)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for p in pictures.prefix(2) { try? fm.copyItem(at: p, to: folder.appending(path: p.lastPathComponent)) }
        let store = model.macLibrary
        await store.start()
        do { _ = try await store.open(folder) } catch { return ["failures": ["the folder links: \(error.localizedDescription)"]] }
        await store.loadAll()
        let rowsOfStore = pictures.prefix(2).compactMap { p in store.images.first { $0.fileName == p.lastPathComponent } }
        guard rowsOfStore.count == 2,
              let made = try? await store.frames(for: rowsOfStore.map(\.id), focus: nil).frames,
              let a = made[rowsOfStore[0].id], let b = made[rowsOfStore[1].id] else {
            return ["failures": ["the pictures are frames"]]
        }
        let films = StockPreviewRules.filmStrip().count
        let build: String = {
            #if DEBUG
            "debug"
            #else
            "release"
            #endif
        }()
        print("stock-perf: BEGIN build=\(build) films=\(films) papers=\(StockCatalog.shared.papers.count)")
        MainThreadProbe.shared.start()
        defer { MainThreadProbe.shared.stop() }

        // open
        var mark = Mark()
        guard let s = await develop(model, a) else { return ["failures": ["the first frame opens in Develop"]] }
        let strip = model.stockPreviews.strip(for: a)
        let openVisible = await visibleCurrent(model, strip, from: mark.wall)
        check(openVisible != nil, "open: the cards on screen became current")
        rows.append(record("open", from: mark, visible: openVisible, all: nil, ok: openVisible != nil, extra: ["shown": strip.shown.count]))
        await capture("open-\(build)-\(films)")
        _ = await idle(model)

        guard let grid = await { () async -> UIScrollView? in
            var g: UIScrollView?
            _ = await until(20, every: 100) { g = filmGrid(strip.filmCards); return g != nil }
            return g
        }() else {
            check(false, "the film grid is on the page")
            return ["failures": failures, "rows": rows]
        }

        // walk: every card of this edit made once; then scroll: the same walk, nothing to make.
        mark = Mark()
        var (all, windows) = await walk(model, strip, grid: grid)
        check(all != nil, "walk: every window's cards became current")
        rows.append(record("walk", from: mark, visible: nil, all: all, ok: all != nil, extra: ["windows": windows]))
        _ = await idle(model)
        mark = Mark()
        (all, windows) = await walk(model, strip, grid: grid, captureWalk: true)
        rows.append(record("scroll", from: mark, visible: nil, all: all, ok: all != nil, extra: ["windows": windows]))

        // edits, each until the cards on screen are current again
        func edit(_ name: String, stales: Bool = true, _ mutate: @escaping (inout FrameEdit) -> Void) async {
            _ = await idle(model)
            await pause(0.3)
            let before = strip.shown.map { strip.state($0).image }
            let mark = Mark()
            s.change(mutate)
            // An edit's cards wait for its settling (`StockPreviews.editChanged`); one that stales none is current at once.
            await pause(0.05)
            _ = await until(90, every: 50) { !s.isCatchingUp }
            let visible = await visibleCurrent(model, strip, from: mark.wall)
            check(visible != nil, "\(name): the cards on screen became current")
            _ = await idle(model)
            let made = StockPerf.tally.submitted - mark.tally.submitted
            rows.append(record(name, from: mark, visible: visible, all: nil, ok: visible != nil))
            guard !stales else { return }
            // A card compares films and papers (D4): an edit that is neither makes no card again, and every card on
            // screen shows the very picture it showed before (the same image, not one made again alike).
            let after = strip.shown.map { strip.state($0).image }
            check(made == 0, "\(name): no card is made again (\(made) were)")
            check(after.count == before.count && zip(before, after).allSatisfy { $0 != nil && $0 === $1 },
                  "\(name): every card on screen keeps the picture it had")
        }
        await edit("film-edit") { $0.params.exposureCompensationEV += 0.5 }
        await edit("print-edit") { $0.params.printBrightnessStops += 0.3 }
        await edit("repair-edit", stales: false) { e in
            var layer = RepairLayer(name: "perf")
            layer.spots = [RepairSpot(centre: MaskPoint(0.5, 0.5), radius: 0.004)]
            e.repairs.append(layer)
        }
        await edit("edit-edit", stales: false) { $0.adjustments.exposure += 0.3 }

        mark = Mark()
        (all, windows) = await walk(model, strip, grid: grid)
        rows.append(record("walk-edited", from: mark, visible: nil, all: all, ok: all != nil, extra: ["windows": windows]))

        // switch: the second frame, until its cards on screen are current; then every one of its films made too.
        _ = await idle(model)
        mark = Mark()
        guard await develop(model, b) != nil else { check(false, "the second frame opens"); return ["failures": failures, "rows": rows] }
        let stripB = model.stockPreviews.strip(for: b)
        let switchVisible = await visibleCurrent(model, stripB, from: mark.wall)
        check(switchVisible != nil, "switch: the cards on screen became current")
        rows.append(record("switch", from: mark, visible: switchVisible, all: nil, ok: switchVisible != nil))
        await capture("switch-\(build)-\(films)")
        if let gridB = filmGrid(stripB.filmCards) {
            mark = Mark()
            (all, windows) = await walk(model, stripB, grid: gridB)
            rows.append(record("walk-switched", from: mark, visible: nil, all: all, ok: all != nil, extra: ["windows": windows]))
        }

        // resident: what the app holds with both frames' cards made, as `footprint -p` reads it.
        _ = await idle(model)
        await pause(1)
        print("stock-perf: FOOTPRINT \(getpid())")
        let file = out.appending(path: "footprint.txt")
        _ = await until(20, every: 100) { fm.fileExists(atPath: file.path) }
        mark = Mark()
        rows.append(record("resident", from: mark, visible: nil, all: nil, ok: true,
                        extra: ["memory_cards": model.stockPreviews.memoryCards, "memory_cache_kb": model.stockPreviews.memoryBytes >> 10]))
        await capture("resident-\(build)-\(films)")

        // A card served from memory or disk is the picture a fresh render gives: the second frame's cards: six films
        // and two papers (after the footprint, which a memory warning would empty).
        if let gridB = filmGrid(stripB.filmCards) {
            // A third of the way down: a window of film cards from more than one maker.
            gridB.setContentOffset(CGPoint(x: 0, y: (max(gridB.contentSize.height - gridB.bounds.height, 0) / 3).rounded()), animated: false)
            await pause(0.6)
            _ = await visibleCurrent(model, stripB, from: Date(), limit: 60)
        }
        let agrees = await cacheAgrees(model, stripB, check: check)
        // Four at the least: 29 films (`--films 29`) leave a third of the way down a window of two films and two papers.
        check(agrees.count >= 4, "cache: at least four cards compared (\(agrees.count))")
        print("stock-perf: CACHE \(agrees.count) cards \(agrees)")

        // The card's key (D4): every leaf of the edit moved, the key moving exactly when the card's inputs do. Last, so
        // its thousands of plans on the main thread are in no action's row; on the edit as the run left it (a repair in it).
        if let frame = model.library.frame(a) {
            let all = StockPreviewRules.filmStrip()
            let sample = [all.first, all.first { StockCatalog.shared.isSlide($0.film) },
                          all.first { StockCatalog.shared.stock($0.film)?.isMonochrome == true }].compactMap { $0 }
                + Array(StockPreviewRules.paperStrip(under: s.edit.params.filmStock).prefix(3))
            let k = keyCases(model, frame: frame, edit: s.edit, cards: sample)
            for f in k.failures.prefix(12) { check(false, "key: " + f) }
            check(k.failures.isEmpty, "key: \(k.moved) fields moved, the key followed what each card is made from (\(k.failures.count) did not)")
            check(k.moved > 60, "key: the edit's every field was moved (\(k.moved), not moved: \(k.unmoved.joined(separator: ", ")))")
            print("stock-perf: KEY moved \(k.moved), failures \(k.failures.count), not moved: \(k.unmoved.joined(separator: " "))")
        } else {
            check(false, "key: the frame is in the library")
        }
        return ["failures": failures, "rows": rows, "build": build, "films": films]
    }

    // MARK: the card's key (D4)

    /// **A card's key is what its picture is made from, and nothing else** (the owner's D4, 2026-11-24): every leaf of a
    /// frame's edit, as the edit is written (`FrameEdit`'s JSON, so a field added later is in this walk without anyone
    /// listing it), moved one at a time; for each, the card's key must move exactly when what the card is rendered
    /// from moves (`EngineRouter.CardPlan` without its key: the wire, the cut, the decode's words, the sizes). A key that
    /// stays while the plan moves serves a stale picture; a key that moves while the plan stays makes a card again for
    /// nothing (a dust spot, an Edit slider: D4). And the fields D4 names — the repairs, the masks, Layer 2, the
    /// watermarks — are moved by hand too (they are absent from the JSON when empty), and must move neither.
    /// Returns what failed, and how many leaves were moved.
    static func keyCases(_ m: AppServices, frame: LibraryFrame, edit: FrameEdit, cards: [StockPreviewCard]) -> (failures: [String], moved: Int, unmoved: [String]) {
        var failures: [String] = [], moved = 0, unmoved: [String] = []
        func plans(_ e: FrameEdit) -> [CardPlanned] {
            cards.map { card in
                CardPlanned(m.darkroom.cardPlan(frame, edit: StockPreviewRules.edit(card, from: e)))
            }
        }
        let base = plans(edit)
        func judge(_ name: String, _ e: FrameEdit) {
            moved += 1
            let now = plans(e)
            for (i, (a, b)) in zip(base, now).enumerated() {
                let keyMoved = a.key != b.key, inputsMoved = a.inputs != b.inputs
                if keyMoved != inputsMoved {
                    failures.append("\(name) on \(cards[i].id): the key \(keyMoved ? "moved" : "stayed") while what the card is made from \(inputsMoved ? "moved (" + a.moved(b) + ")" : "stayed")")
                    return
                }
            }
            // A change that moves what a card is made from asks the strip for its cards again (`StockStrip.asksAgain`):
            // a card whose key moved but which no strip asks for again shows its old picture (2026-11-25: Enable HDR on a
            // slide's card).
            if let i = base.indices.first(where: { base[$0].inputs != now[$0].inputs }), !StockStrip.asksAgain(from: edit, to: e) {
                failures.append("\(name) on \(cards[i].id): what the card is made from moved (\(base[i].moved(now[i]))), and the strip does not ask for it again")
            }
        }
        // Every leaf of the edit's JSON.
        let enc = JSONEncoder()
        guard let data = try? enc.encode(edit), let root = try? JSONSerialization.jsonObject(with: data) else {
            return (["the edit does not encode"], 0, [])
        }
        let films = StockCatalog.shared.films.map(\.id), papers = StockCatalog.shared.papers.map(\.id)
        // The words an edit's own choices are written as, so a choice is moved to another of its own.
        func words<E: CaseIterable & RawRepresentable>(_: E.Type) -> [String] where E.RawValue == String { E.allCases.map(\.rawValue) }
        let enumWords = words(FilmEdgeFormat.self) + words(FilmEdgeView.self) + words(FilmEdgeGate.self) + words(FilmEdgeHoles.self)
            + words(DateBackFace.self) + words(DateBackPlacement.self) + words(DateBackCorner.self) + words(DateBackOrder.self)
            + words(CropAspect.self) + words(DecodeSettings.WhiteBalance.self)
        func leaves(_ v: Any, _ path: [String]) -> [[String]] {
            if let d = v as? [String: Any] { return d.keys.sorted().flatMap { leaves(d[$0]!, path + [$0]) } }
            if let a = v as? [Any] { return a.indices.flatMap { leaves(a[$0], path + [String($0)]) } }
            return [path]
        }
        func moving(_ v: Any, _ key: String) -> [Any] {
            if let b = v as? Bool, CFGetTypeID(v as CFTypeRef) == CFBooleanGetTypeID() { return [!b] }
            if let n = v as? Double { return [n * 0.5 + 0.11, n - 0.37, n + 0.37, n + 1] }   // inside a 0…1 range first
            if let s = v as? String {
                if key == "filmStock" { return [films.first { $0 != s } ?? s] }
                if key == "printStock" { return [papers.first { $0 != s } ?? s] }
                return [s + "x", "", "center", "power", "gaussian", "long", "short", "120", "libraw", "coreimage", "legacy.1",
                        "source-reference.1"] + enumWords.filter { $0 != s }
            }
            return []
        }
        func set(_ root: Any, _ path: [String], _ value: Any) -> Any {
            guard let head = path.first else { return value }
            if var d = root as? [String: Any] { d[head] = set(d[head]!, Array(path.dropFirst()), value); return d }
            if var a = root as? [Any], let i = Int(head) { a[i] = set(a[i], Array(path.dropFirst()), value); return a }
            return root
        }
        func get(_ root: Any, _ path: [String]) -> Any {
            path.reduce(root) { v, k in (v as? [String: Any])?[k] ?? (Int(k).flatMap { (v as? [Any])?[$0] }) ?? NSNull() }
        }
        for path in leaves(root, []) {
            let name = path.joined(separator: ".")
            var did = false
            for value in moving(get(root, path), path.last ?? "") {
                guard let json = try? JSONSerialization.data(withJSONObject: set(root, path, value)),
                      let e = try? JSONDecoder().decode(FrameEdit.self, from: json), e != edit else { continue }
                judge(name, e)
                did = true
                break
            }
            if !did { unmoved.append(name) }
        }
        // What D4 names, absent from the JSON while empty: each must move nothing.
        var withRepair = edit
        var layer = RepairLayer(name: "key")
        layer.spots = [RepairSpot(centre: MaskPoint(0.4, 0.4), radius: 0.01)]
        withRepair.repairs.append(layer)
        judge("repairs", withRepair)
        var withEditPass = edit
        withEditPass.adjustments.exposure += 0.5
        judge("adjustments.exposure", withEditPass)
        var cut = edit
        cut.printCrop = Geometry.default.straightened(to: 3, in: CGSize(width: 100, height: 100))
        judge("printCrop", cut)
        var marked = edit
        marked.watermarks = [WatermarkPlacement(mark: UUID(), stage: .base, dx: 0.1, dy: 0.1, size: 0.2)]
        judge("watermarks", marked)
        var masked = edit
        masked.layers = LocalLayers(items: [])
        judge("layers", masked)
        // The corrected print is omitted from saved defaults, so the JSON walk can miss this switch.
        var hue = edit
        hue.params.negativeHue.toggle()
        judge("params.negativeHue", hue)
        // Enable HDR, both ways (absent from the JSON while it follows the default): a slide's card is its stretched scan.
        var hdrOn = edit; hdrOn.hdrChoice = true
        judge("hdrChoice on", hdrOn)
        var hdrOff = edit; hdrOff.hdrChoice = false
        judge("hdrChoice off", hdrOff)
        return (failures, moved, unmoved)
    }

    /// A card's plan as the key check compares it: its key, and the rest of it — what it is rendered from.
    struct CardPlanned: Equatable {
        var key: String?
        var inputs: EngineRouter.CardPlan?
        init(_ plan: EngineRouter.CardPlan?) {
            key = plan?.key
            inputs = plan.map { var p = $0; p.key = ""; return p }
        }

        /// What of the plan differs from `other`'s, by name.
        func moved(_ other: CardPlanned) -> String {
            guard let a = inputs, let b = other.inputs else { return "a plan made or not" }
            var out = Set(a.wire.keys).union(b.wire.keys).filter { a.wire[$0] != b.wire[$0] }.sorted().map { "wire." + $0 }
            if a.cut != b.cut { out.append("cut") }
            if a.turns != b.turns { out.append("turns") }
            if a.decodeLongEdge != b.decodeLongEdge { out.append("decode \(a.decodeLongEdge)->\(b.decodeLongEdge)") }
            if a.opens != b.opens { out.append("opens \(a.opens.width)x\(a.opens.height)->\(b.opens.width)x\(b.opens.height)") }
            if a.canvas != b.canvas { out.append("canvas \(a.canvas.width)x\(a.canvas.height)->\(b.canvas.width)x\(b.canvas.height)") }
            if a.source != b.source { out.append("source") }
            if a.strip != b.strip { out.append("strip") }
            if a.pixels != b.pixels { out.append("pixels") }
            if a.lens != b.lens { out.append("lens") }
            if a.piece != b.piece { out.append("piece") }
            if a.layers != b.layers { out.append("layers") }
            return out.joined(separator: ", ")
        }
    }

    // MARK: a cached card is the card a fresh render gives

    /// The pictures of `cards` as `strip` shows them now.
    static func pictures(_ strip: StockStrip, _ cards: [StockPreviewCard]) -> [CGImage?] {
        cards.map { strip.state($0).image?.cgImage }
    }

    /// Mean absolute difference of two pictures, 8-bit levels over R, G and B; nil where either is missing or their
    /// sizes differ.
    static func difference(_ a: CGImage?, _ b: CGImage?) -> Double? {
        guard let a, let b, a.width == b.width, a.height == b.height else { return nil }
        func bytes(_ i: CGImage) -> [UInt8]? {
            var px = [UInt8](repeating: 0, count: i.width * i.height * 4)
            guard let cx = CGContext(data: &px, width: i.width, height: i.height, bitsPerComponent: 8, bytesPerRow: i.width * 4,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            cx.draw(i, in: CGRect(x: 0, y: 0, width: i.width, height: i.height))
            return px
        }
        guard let x = bytes(a), let y = bytes(b) else { return nil }
        var sum = 0, n = 0
        for i in stride(from: 0, to: x.count, by: 4) {
            for c in 0..<3 { sum += abs(Int(x[i + c]) - Int(y[i + c])) }
            n += 3
        }
        return n > 0 ? Double(sum) / Double(n) : nil
    }

    /// `image` as the disk keeps a card: a JPEG at `StockPreviews.write`'s quality, read back.
    static func asKept(_ image: CGImage?) -> CGImage? {
        guard let image else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(dest), let source = CGImageSourceCreateWithData(data, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// The cards on screen three ways: as made (memory), read back from disk (the memory emptied, as a warning empties
    /// it), and made afresh (memory and disk emptied). Read-back and made-afresh must be one picture up to the JPEG the
    /// disk keeps (`StockPreviews.write`, quality 0.9); made and made-afresh, up to the render's own noise. What the JPEG
    /// costs is the picture's own (a night street loses 2.8 of 255 where two daylight frames lost under 2.5, the fixed
    /// bar until 2026-12-22), so it is measured on the card made afresh, and the bar is that and half a level.
    static func cacheAgrees(_ m: AppServices, _ strip: StockStrip, check: (Bool, String) -> Void) async -> [String: Any] {
        let sample = Array(strip.shown.filter { $0.strip == .film }.prefix(6)) + Array(strip.shown.filter { $0.strip == .paper }.prefix(2))
        guard !sample.isEmpty else { check(false, "cache: cards on screen to compare"); return [:] }
        _ = await idle(m)
        let made = pictures(strip, sample)
        // A memory warning, as the system sends it: the cards' memory is emptied (the larger cache of 2.5.0 is let go).
        let held = m.stockPreviews.memoryCards
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        _ = await until(5, every: 20) { m.stockPreviews.memoryCards == 0 }
        check(held > 0 && m.stockPreviews.memoryCards == 0,
              "cache: a memory warning empties the cards' memory (\(held) cards, \(m.stockPreviews.memoryCards) after)")
        _ = await visibleCurrent(m, strip, from: Date(), limit: 60)
        _ = await idle(m)
        let read = pictures(strip, sample)
        if let folder = m.stockPreviews.folder {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(strip.frameID.uuidString, isDirectory: true))
        }
        m.stockPreviews.trim()
        _ = await visibleCurrent(m, strip, from: Date(), limit: 90)
        _ = await idle(m)
        let fresh = pictures(strip, sample)
        var facts: [String: Any] = [:]
        for (i, card) in sample.enumerated() {
            let r: Double = difference(read[i], fresh[i]) ?? -1
            let d: Double = difference(made[i], fresh[i]) ?? -1
            let loss: Double = difference(asKept(fresh[i]), fresh[i]) ?? -1
            let rs = String(format: "%.2f", r), ds = String(format: "%.2f", d), ls = String(format: "%.2f", loss)
            facts[card.id] = ["disk_vs_fresh": rs, "made_vs_fresh": ds, "jpeg_loss": ls]
            check(r >= 0 && loss >= 0 && r <= loss + 0.5,
                  "cache: \(card.id)'s card read back from disk is the picture made afresh (mean |Δ| \(rs) of 255, its JPEG's own loss \(ls))")
            check(d >= 0 && d < 2.5, "cache: \(card.id)'s card as made is the picture made afresh (mean |Δ| \(ds) of 255)")
        }
        // The bar can see another card: the first film's as kept, against the second's made afresh.
        if sample.count > 1, let loss = difference(asKept(fresh[1]), fresh[1]), let other = difference(read[0], fresh[1]) {
            check(other > loss + 0.5, "cache: … and another film's card is not (mean |Δ| \(String(format: "%.2f", other)))")
        }
        return facts
    }
}

/// The main thread, watched from off it: its CPU time (`thread_info`), and how late a ping posted to it every 5 ms
/// runs — one ping in flight at a time, so a stall of 400 ms is one late ping of 400 ms, not eighty.
final class MainThreadProbe: @unchecked Sendable {
    static let shared = MainThreadProbe()
    private let port: thread_act_t
    private let lock = NSLock()
    private var running = false
    private var longest = 0.0, over100 = 0.0

    private init() { port = Thread.isMainThread ? mach_thread_self() : 0 }

    /// The main thread's CPU time since it started, in seconds.
    func cpu() -> Double {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(port, thread_flavor_t(THREAD_BASIC_INFO), $0, &count) }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.user_time.seconds + info.system_time.seconds)
            + Double(info.user_time.microseconds + info.system_time.microseconds) / 1e6
    }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard !running else { return }
        running = true
        let t = Thread { [self] in
            let answered = DispatchSemaphore(value: 0)
            while true {
                lock.lock(); let on = running; lock.unlock()
                guard on else { return }
                let sent = DispatchTime.now().uptimeNanoseconds
                DispatchQueue.main.async { answered.signal() }
                answered.wait()
                let late = Double(DispatchTime.now().uptimeNanoseconds - sent) / 1e9
                lock.lock()
                longest = max(longest, late)
                if late >= 0.1 { over100 += late }
                lock.unlock()
                usleep(5000)
            }
        }
        t.qualityOfService = .userInteractive
        t.start()
    }

    func stop() { lock.lock(); running = false; lock.unlock() }

    /// The longest stall and the time in stalls of 100 ms or more since the last take.
    func take() -> (longest: Double, over100: Double) {
        lock.lock(); defer { lock.unlock() }
        let r = (longest, over100)
        longest = 0; over100 = 0
        return r
    }
}
#endif
