//  film_edge_steps_selftest.swift — the Film Edge flow's steps and what greys its options, on this Mac.
//
//      tools/selftest.sh                # with the other checks
//      tools/selftest.sh --self-test    # the checks' own check: each broken rule must be caught
//
//  A tester (2026-10-18): Frame, Edge and Date opened only after *Next* had been pressed as far as
//  them. The owner (2026-10-19): one journey, but the user is not held to it; options a choice makes
//  meaningless are greyed instead. `Features/FilmEdge/FilmEdgeJourney.swift` holds both, and here:
//
//  - **the steps** — from a fresh open at any entry every step can be tapped; the date alone is one
//    step; Next and Back walk in order;
//  - **the film edge when jumping** — the page's moves made as the page makes them (`make`): a tap
//    from Film or Frame to Edge or Date puts the film edge on, with the host's body and the cut the
//    guide shows, exactly as Next × n would; back to the guide writes nothing; a format changed there
//    goes on with the next jump forward, the body kept; the date alone never puts a film edge on;
//  - **the frame number** — greyed where the edge print is not in the scan, held against the app's
//    port of the engine's own layout (`FilmLayout`): for every stock it has an edge look for, every
//    format and both views, the number is greyed exactly where 3 and 13 print the same marks on the
//    canvas;
//  - **the holes and the date** — holes on perforated film only; a date's faces, corner and size
//    while it is on and where the camera's back printed them.
//
//  Compiled with the model, the film edge's layout and the journey. No engine, no page.
//
//  AGENTS.md: a check that cannot fire is not a check. `--self-test` runs the same checks against a rule
//  broken on purpose, one at a time, and requires each run to fail.

import CoreGraphics
import Foundation
import SwiftUI

struct Checker {
    var passed = 0
    var failed = 0
    var quiet = false
    mutating func expect(_ ok: Bool, _ what: @autoclosure () -> String) {
        if ok { passed += 1 } else {
            failed += 1
            if !quiet { print("  FAILED: \(what())") }
        }
    }
}

/// The app's rules, or one broken on purpose.
struct Rules {
    var name = "the app's"
    var isOpen: (FilmEdgeJourney, FilmEdgeStep) -> Bool = { $0.isOpen($1) }
    var go: (FilmEdgeJourney, FilmEdgeStep) -> FilmEdgeJourney.Move = { $0.go(to: $1) }
    var written: (FrameEdit, Int, Geometry?) -> FrameEdit = { FilmEdgeJourney.written($0, bodySeed: $1, framing: $2) }
    var frameNumber: (FilmEdgeSettings, String) -> Bool = { FilmEdgeOptions.frameNumber($0, stockID: $1) }
    var face: (DateBackFace, DateBackSettings, FilmEdgeSettings) -> Bool = { FilmEdgeOptions.face($0, $1, $2) }
    var holesRow: (FilmEdgeSettings) -> FilmEdgeOptions.HolesRow = { FilmEdgeOptions.holesRow($0) }
    var view: (FilmEdgeSettings) -> Bool = { FilmEdgeOptions.view($0) }

    static var broken: [Rules] {
        var gated = Rules(name: "a step waits for Next (the tester's report)")
        gated.isOpen = { j, s in s.rawValue <= j.step.rawValue }
        var silent = Rules(name: "a jump forward writes no film edge")
        silent.go = { j, s in
            if case .to(let t, _) = j.go(to: s) { return .to(t, writes: false) }
            return .stay
        }
        var bodiless = Rules(name: "the film edge goes on with no body")
        bodiless.written = { d, _, g in
            var e = d
            e.filmEdge.active = true
            if let g { e.filmEdge.framing = g }
            return e
        }
        var reseeded = Rules(name: "a second write gives the frame a new body")
        reseeded.written = { d, seed, g in
            var e = FilmEdgeJourney.written(d, bodySeed: seed, framing: g)
            e.filmEdge.cameraSeed = seed
            return e
        }
        var numbered = Rules(name: "the frame number is open everywhere")
        numbered.frameNumber = { _, _ in true }
        var unnumbered = Rules(name: "the frame number is greyed in Filed on 120 too")
        unnumbered.frameNumber = { e, s in FilmEdgeOptions.frameNumber(e, stockID: s) && e.mode == .strip }
        var faces = Rules(name: "a face is open while the date is off")
        faces.face = { f, b, e in var on = b; on.active = true; return FilmEdgeOptions.face(f, on, e) }
        var colourOff = Rules(name: "120's hole colour shown with the keyholes off")
        colourOff.holesRow = { e in
            if case .perforations = FilmEdgeOptions.holesRow(e) { return .perforations(showsColour: true) }
            return FilmEdgeOptions.holesRow(e)
        }
        var switched135 = Rules(name: "135 given the keyholes' switch")
        switched135.holesRow = { e in e.format.isPerforated ? .perforations(showsColour: true) : FilmEdgeOptions.holesRow(e) }
        var viewOpen = Rules(name: "View open on 135 Full Width (the owner, 2026-11-11)")
        viewOpen.view = { _ in true }
        var viewShut = Rules(name: "View greyed on every panoramic format")
        viewShut.view = { e in e.format.group != .panoramic }
        return [gated, silent, bodiless, reseeded, numbered, unnumbered, faces, colourOff, switched135, viewOpen, viewShut]
    }
}

/// The page, as far as the film edge goes: its journey and its draft, and its `make`.
struct Page {
    var journey: FilmEdgeJourney
    var draft: FrameEdit
    /// The cut the guide shows for the draft as it is.
    var guide: Geometry
    var bodySeed: Int
    var writes = 0
    var ended = false
    let rules: Rules

    init(entry: FilmEdgeStep, draft: FrameEdit, guide: Geometry, bodySeed: Int, rules: Rules) {
        let alone = entry == .date && !draft.filmEdge.active
        journey = FilmEdgeJourney(entry: entry, dateAlone: alone)
        self.draft = draft
        self.guide = guide
        self.bodySeed = bodySeed
        self.rules = rules
    }

    mutating func make(_ move: FilmEdgeJourney.Move) {
        switch move {
        case .stay: return
        case .to(_, let w):
            if w { write() }
            journey.arrive(move)
        case .develop(let w):
            if w { write() }
            ended = true
        }
    }

    mutating func write() {
        guard !journey.dateAlone else { return }
        draft = rules.written(draft, bodySeed, guide)
        writes += 1
    }

    mutating func tap(_ s: FilmEdgeStep) { make(rules.go(journey, s)) }
    mutating func next() { make(journey.next(filmEdgeOn: draft.filmEdge.active)) }
    mutating func back() { make(journey.back()) }
}

func framing(_ x: Double) -> Geometry {
    var g = Geometry.default
    g.crop = CropRect(x: x, y: 0.1, width: 0.6, height: 0.4)
    return g
}

/// A frame whose film edge was never on: no body yet, no cut.
func fresh() -> FrameEdit {
    FrameEdit.default
}

// MARK: - the steps

func stepChecks(_ c: inout Checker, _ r: Rules) {
    for entry in FilmEdgeStep.allCases {
        let j = FilmEdgeJourney(entry: entry, dateAlone: false)
        c.expect(j.step == entry, "opened at \(entry), the journey is at \(j.step)")
        for s in FilmEdgeStep.allCases {
            c.expect(r.isOpen(j, s), "a fresh open at \(entry): \(s) cannot be tapped")
            let move = r.go(j, s)
            if s == entry {
                c.expect(move == .stay, "a tap on the step shown (\(s)) moves: \(move)")
            } else if case .to(let t, _) = move {
                c.expect(t == s, "a tap on \(s) from \(entry) goes to \(t)")
            } else {
                c.expect(false, "a tap on \(s) from a fresh open at \(entry) goes nowhere")
            }
        }
    }
    // The date alone: one step, and nowhere else to go.
    let alone = FilmEdgeJourney(entry: .date, dateAlone: true)
    c.expect(alone.step == .date, "the date alone is not at Date")
    for s in FilmEdgeStep.allCases where s != .date {
        c.expect(!r.isOpen(alone, s), "the date alone opens \(s)")
        c.expect(r.go(alone, s) == .stay, "the date alone goes to \(s)")
    }
    c.expect(alone.back() == .stay, "the date alone goes back")
    c.expect(alone.next(filmEdgeOn: false) == .develop(writes: false), "the date alone's Develop writes a film edge")

    // Next and Back walk in order, and only leaving the guide writes.
    var j = FilmEdgeJourney(entry: .film, dateAlone: false)
    let expected: [(FilmEdgeStep, Bool)] = [(.frame, false), (.edge, true), (.date, false)]
    for (s, w) in expected {
        let move = j.next(filmEdgeOn: j.step.rawValue >= FilmEdgeStep.edge.rawValue)
        c.expect(move == .to(s, writes: w), "Next from \(j.step) is \(move), not to \(s) writing \(w)")
        j.arrive(move)
    }
    c.expect(j.next(filmEdgeOn: true) == .develop(writes: false), "Develop with the film edge on writes it again")
    c.expect(j.next(filmEdgeOn: false) == .develop(writes: true), "Develop with the film edge outstanding does not write it")
    for s in [FilmEdgeStep.edge, .frame, .film] {
        let move = j.back()
        c.expect(move == .to(s, writes: false), "Back from \(j.step) is \(move)")
        j.arrive(move)
    }
    c.expect(j.back() == .stay, "Back from Film goes somewhere")

    // Every tap: written exactly when it leaves the guide for the developed film.
    for from in FilmEdgeStep.allCases {
        for to in FilmEdgeStep.allCases where to != from {
            let move = r.go(FilmEdgeJourney(entry: from, dateAlone: false), to)
            let want = from.showsGuide && !to.showsGuide
            c.expect(move == .to(to, writes: want), "a tap \(from) → \(to) is \(move), should write: \(want)")
        }
    }
}

// MARK: - the film edge when jumping

func jumpChecks(_ c: inout Checker, _ r: Rules) {
    let g1 = framing(0.2)
    // Straight to Edge or Date from a fresh open: on, the host's body, the guide's cut.
    for target in [FilmEdgeStep.edge, .date] {
        for entry in [FilmEdgeStep.film, .frame] {
            var p = Page(entry: entry, draft: fresh(), guide: g1, bodySeed: 42, rules: r)
            p.tap(target)
            c.expect(p.journey.step == target, "\(entry) → \(target): at \(p.journey.step)")
            c.expect(p.draft.filmEdge.active, "\(entry) → \(target): the film edge is not on")
            c.expect(p.draft.filmEdge.cameraSeed == 42, "\(entry) → \(target): body \(p.draft.filmEdge.cameraSeed), not the host's 42")
            c.expect(p.draft.filmEdge.framing == g1, "\(entry) → \(target): the cut is not the guide's")
            c.expect(p.writes == 1, "\(entry) → \(target): written \(p.writes) times")
        }
    }
    // A jump is the walk: the same frame either way.
    var walked = Page(entry: .film, draft: fresh(), guide: g1, bodySeed: 42, rules: r)
    walked.next(); walked.next(); walked.next()
    var jumped = Page(entry: .film, draft: fresh(), guide: g1, bodySeed: 42, rules: r)
    jumped.tap(.date)
    c.expect(walked.journey.step == .date && jumped.journey.step == .date, "the walk or the jump is not at Date")
    c.expect(walked.draft == jumped.draft, "Film → Date by a tap is not the frame Next × 3 makes")

    // Back to the guide writes nothing; a format changed there goes on with the next jump, the body kept.
    var p = Page(entry: .film, draft: fresh(), guide: g1, bodySeed: 42, rules: r)
    p.tap(.date)
    let onFrame = p.draft
    p.tap(.film)
    c.expect(p.journey.step == .film && p.writes == 1 && p.draft == onFrame, "back to Film from Date wrote")
    p.draft.filmEdge.format = .f6x7
    p.draft.filmEdge.framing = nil
    let g2 = framing(0.3)
    p.guide = g2
    p.bodySeed = 77                       // another host's body: a frame keeps its own
    p.tap(.edge)
    c.expect(p.draft.filmEdge.format == .f6x7, "the format changed on Film did not go on")
    c.expect(p.draft.filmEdge.framing == g2, "the cut after the format changed is not the guide's")
    c.expect(p.draft.filmEdge.cameraSeed == 42, "the frame's body became \(p.draft.filmEdge.cameraSeed) on a second write")
    c.expect(p.writes == 2, "Film → Edge after Back wrote \(p.writes - 1) times")
    // Edge ↔ Date, and Frame → Film, write nothing.
    p.tap(.date); p.tap(.edge); p.tap(.frame); p.tap(.film)
    c.expect(p.writes == 2, "moves between Edge and Date, or within the guide, wrote")
    // A body given before is kept.
    var seeded = fresh()
    seeded.filmEdge.cameraSeed = 19
    var q = Page(entry: .film, draft: seeded, guide: g1, bodySeed: 42, rules: r)
    q.tap(.edge)
    c.expect(q.draft.filmEdge.cameraSeed == 19, "the frame's body 19 became \(q.draft.filmEdge.cameraSeed)")
    // A film edge already on, entered at Date: every step, and nothing written by the opening.
    var on = fresh()
    on.filmEdge.active = true
    on.filmEdge.cameraSeed = 19
    var d = Page(entry: .date, draft: on, guide: g1, bodySeed: 42, rules: r)
    c.expect(!d.journey.dateAlone, "a film edge on, entered at Date, is the date alone")
    d.tap(.film)
    c.expect(d.journey.step == .film && d.writes == 0, "Date → Film with the film edge on wrote, or did not go")
    // The date alone: Develop never puts a film edge on.
    var alone = Page(entry: .date, draft: fresh(), guide: g1, bodySeed: 42, rules: r)
    alone.tap(.edge)
    alone.next()
    c.expect(alone.ended && alone.writes == 0 && !alone.draft.filmEdge.active, "the date alone put a film edge on")
}

// MARK: - the frame number, against the layout

/// The edge print's marks on the canvas: those whose outline reaches inside it.
func shownEdge(_ g: FilmGeometry) -> [FilmMark] {
    let canvas = CGRect(x: g.sLo, y: g.tLo, width: g.sHi - g.sLo, height: g.tHi - g.tLo)
    return g.edge.filter {
        let box = FilmGeometry.outline([$0]).boundingRect
        return !box.isEmpty && box.intersects(canvas)
    }
}

func layout(_ format: FilmEdgeFormat, _ mode: FilmEdgeView, stock: String, number: Int) -> FilmGeometry? {
    var r = FilmEdgeRequest()
    r.format = format
    r.mode = mode
    r.cameraSeed = 19
    r.frameSeed = 5
    r.frameNumber = number
    r.stockID = stock
    r.edgeText = "KODAK GB 200-7"
    let long = 3600.0
    let w = Int(long), h = Int((long * format.acrossMM / format.alongMM).rounded())
    r.frame = PixelSize(width: w, height: h)
    guard let first = FilmLayout.layout(r) else { return nil }
    r.turn = first.vertical ? 1 : 0
    return FilmLayout.layout(r)
}

func frameNumberChecks(_ c: inout Checker, _ r: Rules) {
    var cases = 0
    for stock in EdgeLook.table.keys.sorted() {
        for format in FilmEdgeFormat.allCases {
            for mode in FilmEdgeView.allCases {
                // Two numbers of one parity: a motion-picture print has no numbers, but where its
                // dash and name fall follows the frame's parity, which is no number to choose.
                guard let a = layout(format, mode, stock: stock, number: 3),
                      let b = layout(format, mode, stock: stock, number: 13) else {
                    c.expect(false, "\(stock) \(format.label) \(mode): no layout")
                    continue
                }
                let seen = shownEdge(a) != shownEdge(b)
                var edge = FilmEdgeSettings()
                edge.active = true
                edge.format = format
                edge.mode = mode
                let open = r.frameNumber(edge, stock)
                c.expect(open == seen, "\(stock) \(format.label) \(mode.label): the frame number is "
                         + (open ? "open" : "greyed") + " but " + (seen ? "moves the edge print" : "moves nothing on the canvas"))
                let reason = FilmEdgeOptions.frameNumberReason(edge, stockID: stock)
                c.expect((reason == nil) == FilmEdgeOptions.frameNumber(edge, stockID: stock),
                         "\(stock) \(format.label) \(mode.label): a reason given where the number shows, or none where greyed")
                cases += 1
            }
        }
    }
    c.expect(cases >= 200, "only \(cases) layouts held the frame number")
}

// MARK: - no print known

/// 2.5.0 (the owner, 2026-12-21): a stock whose film edge has no reference (`EdgeLook.print` false: every stock the
/// table does not list, and the Fujifilm negatives at its end) prints no name, numbers, arrows or bars on any gauge,
/// even when words are sent -- the film edge and the date back as ever -- and the frame number says why it is greyed.
/// A Fujifilm colour negative among them keeps its 135 stripes (the owner, 2026-11-11), and never prints them on 120.
/// The controls: a stock with a reference still prints its name and numbers.
func noPrintChecks(_ c: inout Checker) {
    func lay(_ format: FilmEdgeFormat, _ stock: String, words: String = "SOME FILM 400") -> FilmGeometry? {
        var q = FilmEdgeRequest(); q.format = format; q.mode = .strip; q.cameraSeed = 19; q.frameSeed = 5
        q.frameNumber = 12; q.stockID = stock; q.edgeText = words
        q.frame = PixelSize(width: 3600, height: Int((3600 * format.acrossMM / format.alongMM).rounded()))
        q.date = DateRequest(text: "'26 10 1")
        return FilmLayout.layout(q)
    }
    let formats: [FilmEdgeFormat] = [.f135, .half, .xpan, .sprocket135, .f645, .f6x7, .f6x17]
    for stock in ["kodak_pro_400mc", "kodak_kodachrome_64", "ilford_delta_100", "fujifilm_superia_1600"] {
        let fuji = stock.hasPrefix("fujifilm_")
        for format in formats {
            guard let g = lay(format, stock) else { c.expect(false, "\(stock) \(format.label): no layout"); continue }
            c.expect(g.printedName.isEmpty && g.printedNumbers.isEmpty && g.dxCodes.isEmpty,
                     "\(stock) \(format.label): prints '\(g.printedName)' \(g.printedNumbers) with no reference")
            // (a date where the format carries one: 135, Half, 645; XPan, Full Width, 6×7 and 6×17 carry none)
            if [.f135, .half, .f645].contains(format) {
                c.expect(!g.date.isEmpty, "\(stock) \(format.label): the date back went with the edge print")
            }
            // What is left on the film's edge: Fujifilm's stripes on 135-gauge film, nothing else.
            let striped = fuji && g.perforated
            c.expect(g.edge.isEmpty == !striped, "\(stock) \(format.label): " + (g.edge.isEmpty ? "no stripes" : "\(g.edge.count) marks"))
            var edge = FilmEdgeSettings(); edge.active = true; edge.format = format
            c.expect(FilmEdgeOptions.frameNumberReason(edge, stockID: stock) != nil,
                     "\(stock) \(format.label): the frame number is open with no edge print")
        }
    }
    // AF3-207U pp. 18–20. Unsupported gauges must stay blank even if
    // a caller supplies arbitrary edge text. No DX numbers were inferred.
    let guide = [
        ("fujifilm_pro_160s", "PRO 160S", "FUJI PRO160S"),
        ("fujifilm_pro_160c", "PRO 160C", "FUJI PRO160C"),
        ("fujifilm_npl_160", "", "FUJI NPL 160"),
        ("fujifilm_pro_800z", "800", "FUJI PRO 800Z"),
        ("fujifilm_superia_reala", "REALA", "FUJI REALA"),
        ("fujifilm_superia_100", "S-100", "FUJI S-100"),
        ("fujifilm_superia_200", "S-200", ""),
        ("fujifilm_true_definition_400", "TD400", ""),
        ("fujifilm_superia_xtra_800", "S-800", ""),
        ("fujifilm_neopan_400", "", "FUJI NP400PR"),
        ("fujifilm_velvia_50", "FUJI RVP", "FUJI RVP"),
        ("fujifilm_velvia_100f", "FUJI RVP100F", "FUJI RVP100F"),
        ("fujifilm_astia_100f", "FUJI RAP100F", "FUJI RAP100F"),
        ("fujifilm_provia_400f", "FUJI RHPIII", "FUJI RHPIII"),
        ("fujifilm_64t_type_ii", "FUJI RTPII", "FUJI RTPII"),
        ("fujifilm_sensia_100", "FUJI RA", ""),
        ("fujifilm_sensia_200", "FUJI RM", ""),
        ("fujifilm_sensia_400", "FUJI RH", ""),
    ]
    for (id, small, roll) in guide {
        let stock = Stock(id: id, name: "Must not be printed", shortName: "", kind: "", stage: "filming")
        for format in formats {
            let words = format.gauge == "135" ? small : roll
            c.expect(stock.edgeText(gauge: format.gauge) == words, "\(id) \(format.gauge): source text")
            guard let g = lay(format, id, words: words.isEmpty ? "UNVERIFIED" : words) else {
                c.expect(false, "\(id) \(format.label): missing geometry")
                continue
            }
            c.expect(g.printedName.isEmpty == words.isEmpty && g.printedNumbers.isEmpty == words.isEmpty && g.dxCodes.isEmpty,
                     "\(id) \(format.label): wrong gauge or unverified DX")
            if format.gauge == "120" && !words.isEmpty {
                let dual = ["fujifilm_neopan_400", "fujifilm_velvia_50", "fujifilm_provia_400f", "fujifilm_64t_type_ii"].contains(id)
                let dots = g.edge.compactMap { mark -> Double? in
                    if case .circle(_, let t, _) = mark { return t }
                    return nil
                }
                c.expect(dots.contains { $0 < 2 } && dots.contains { $0 > g.filmW - 2 } == dual,
                         "\(id) \(format.label): wrong printed edges")
                c.expect(g.printedName == String(words.dropFirst(5)), "\(id): incomplete roll text")
            }
            if !words.isEmpty && format.isPerforated {
                c.expect(g.printedName == words, "\(id) \(format.label): truncated lettering \(g.printedName)")
            }
        }
    }
    // The two photographed ILFORD strips have opposite name bands and
    // arrow directions. Check the actual geometry, including the independent
    // 120 name pitch, instead of accepting any non-empty print.
    for (id, gauge, label) in [("ilford_fp4_plus_125", "135", "ILFORD FP4 PLUS"),
                               ("ilford_delta_400", "120", "ILFORD DELTA 400 PRO")] {
        let stock = Stock(id: id, name: "Do not fall back", shortName: "", kind: "", stage: "filming")
        for format in formats {
            let active = format.gauge == gauge
            let words = stock.edgeText(gauge: format.gauge)
            c.expect(words == (active ? label : ""), "\(id): text on \(format.label)")
            guard let g = lay(format, id, words: active ? label : "NOT THIS GAUGE") else {
                c.expect(false, "\(id): no layout on \(format.label)")
                continue
            }
            c.expect(g.dxCodes.isEmpty && g.dxNumber == nil && !stock.edgeLook.stripes135, "\(id): no inferred codes or stripes")
            if !active {
                c.expect(g.edge.isEmpty && g.printedName.isEmpty && g.printedNumbers.isEmpty,
                         "\(id): print escaped to \(format.label)")
                continue
            }
            c.expect(g.printedName == label && !g.printedNumbers.isEmpty, "\(id): visible name and numbers \(format.label)")
            let fp4 = gauge == "135"
            c.expect(stock.edgeLook.nameOnFarBand(on: format) == !fp4, "\(id): turn hint")
            var points: [Double] = [], starts: [Double] = []
            for mark in g.edge {
                guard case .poly(let v) = mark else { c.expect(false, "\(id): unexpected mark"); continue }
                if v.count == 6 {
                    c.expect((v[2] > v[0]) == fp4 && (v[3] > g.filmW - 2) == fp4, "\(id): triangle side and point")
                    points.append(v[2])
                } else if v.count == 8 && (fp4 ? v[1] < 2 : v[1] > g.filmW - 2) {
                    starts.append(v[0])
                }
            }
            let pitch = fp4 ? 38.0 : 41.0
            c.expect(points.count > 1 && zip(points, points.dropFirst()).allSatisfy { abs($1 - $0 - pitch) < 0.001 },
                     "\(id): numbered triangle pitch")
            var runs: [[Double]] = []
            for x in starts.sorted() {
                if let end = runs.last?.last, x - end < 3 { runs[runs.count - 1].append(x) }
                else { runs.append([x]) }
            }
            c.expect(runs.count > 1 && zip(runs, runs.dropFirst()).allSatisfy {
                abs($1[0] - $0[0] - (fp4 ? 38 : 68)) < 0.001
            }, "\(id): separate designation pitch")
            c.expect(runs.first.map { (17...20).contains($0.last! - $0[0]) } == true, "\(id): measured label width")
        }
    }
    for (stock, words) in [("kodak_gold_200", "KODAK GB 200-7"), ("fujifilm_xtra_400", "FUJI S-400")] {
        let g = lay(.f135, stock, words: words)
        c.expect(g.map { !$0.printedName.isEmpty && !$0.printedNumbers.isEmpty } ?? false, "\(stock) 135: its own print is gone")
    }
}

// MARK: - View

/// View (Strip · Filed) is open exactly where the View kept changes what the engine is told and what is laid out:
/// greyed on 135 Full Width, whose picture is the film's whole width (the owner, 2026-11-11), open on every other.
func viewChecks(_ c: inout Checker, _ r: Rules) {
    for format in FilmEdgeFormat.allCases {
        var strip = FilmEdgeSettings(); strip.active = true; strip.format = format
        var filed = strip; filed.mode = .filed
        func sent(_ e: FilmEdgeSettings) -> String? {
            e.wire(edgeText: "", frameSeed: 1, fNumber: 0).first { $0.name == "overscan_mode" }.map { "\($0.value)" }
        }
        func canvas(_ e: FilmEdgeSettings) -> PixelSize? {
            var q = FilmEdgeRequest(); q.format = format; q.mode = e.view; q.cameraSeed = 19; q.frameSeed = 5
            q.frame = PixelSize(width: 3600, height: Int((3600 * format.acrossMM / format.alongMM).rounded()))
            return FilmLayout.layout(q)?.canvas
        }
        let changes = sent(strip) != sent(filed) || canvas(strip) != canvas(filed)
        c.expect(r.view(strip) == changes && r.view(filed) == changes,
                 "\(format.label): View is " + (r.view(filed) ? "open" : "greyed") + " but the View kept " + (changes ? "changes" : "changes nothing"))
    }
}

// MARK: - the holes and the date

/// 齿孔, one row (the owner, 2026-11-11): 135 and its wide formats keep their colour row with no switch; a 120 format
/// on an engine with the keyholes has the switch, with the colour under it only while it is on; without such an
/// engine, 120 has nothing to choose.
func holesRowChecks(_ c: inout Checker, _ r: Rules) {
    EngineFeatures.publish(Set(EngineFeatures.Feature.allCases.map(\.rawValue)))
    for format in FilmEdgeFormat.allCases {
        var e = FilmEdgeSettings()
        e.format = format
        for p in FilmEdgePerforation.allCases {
            e.perforation = p
            let want: FilmEdgeOptions.HolesRow = format.isPerforated || format.isCine ? .colour
                : .perforations(showsColour: p == .ks65)
            c.expect(r.holesRow(e) == want, "\(format.label), keyholes \(p.rawValue): the holes row is \(r.holesRow(e)), not \(want)")
        }
    }
    EngineFeatures.publish([])
    var e = FilmEdgeSettings()
    e.format = .f6x7
    e.perforation = .ks65
    c.expect(r.holesRow(e) == .none, "120 on an engine without the keyholes has nothing to choose")
    e.format = .f135
    c.expect(r.holesRow(e) == .colour, "135 keeps its colour on any engine")
}

func optionChecks(_ c: inout Checker, _ r: Rules) {
    for format in FilmEdgeFormat.allCases {
        var e = FilmEdgeSettings()
        e.format = format
        c.expect(FilmEdgeOptions.holes(e) == (format == .f135 || format == .half || format == .xpan || format == .sprocket135
                                              || format.isCine),
                 "holes on \(format.label) are " + (FilmEdgeOptions.holes(e) ? "open" : "greyed"))
        // 120 with the keyholes has holes to see through (PRD-D §3.2); 135's own are the format's.
        e.perforation = .ks65
        c.expect(FilmEdgeOptions.holes(e) == (format.isPerforated || format.is120 || format.isCine),
                 "holes on \(format.label) with the keyholes are " + (FilmEdgeOptions.holes(e) ? "open" : "greyed"))
    }

    var edge = FilmEdgeSettings()
    edge.active = true
    var back = DateBackSettings()
    // Off: every face, the corner and the size wait for the switch.
    for f in DateBackFace.allCases { c.expect(!r.face(f, back, edge), "\(f.label) is open with the date off") }
    c.expect(!FilmEdgeOptions.corner(back, edge), "the corner is open with the date off")
    c.expect(!FilmEdgeOptions.size(back, edge), "the size is open with the date off")
    // On, on 135 with a film edge: every face, the corner, the size.
    back.active = true
    // (Perforation Data waits for an engine that draws it, which this check has none of: tools/lens_edge_selftest.swift.)
    for f in DateBackFace.dateFaces { c.expect(r.face(f, back, edge), "\(f.label) is greyed on 135 with the date on") }
    c.expect(!r.face(.perfs, back, edge), "Perforation Data is open on an engine without it")
    c.expect(FilmEdgeOptions.corner(back, edge) && FilmEdgeOptions.size(back, edge), "the corner or the size is greyed on 135")
    // The data face goes beside the frame: no corner, a size.
    back.style = .data
    c.expect(!FilmEdgeOptions.corner(back, edge), "the corner is open for the data face")
    c.expect(FilmEdgeOptions.size(back, edge), "the size is greyed for the data face")
    back.style = .lcd
    // The bare frame: no film edge to print data between frames.
    var bare = FilmEdgeSettings()
    bare.active = false
    c.expect(!r.face(.data, back, bare) && r.face(.lcd, back, bare) && r.face(.dots, back, bare), "the bare frame's faces")
    // 645 printed data in its margin only; 6×7 and the panoramic formats nothing at all.
    edge.format = .f645
    c.expect(r.face(.data, back, edge) && !r.face(.lcd, back, edge) && !r.face(.dots, back, edge), "645's faces")
    // (and no cine camera printed a date, API-SPEC §24)
    for format in [FilmEdgeFormat.f6x6, .f6x7, .f6x8, .f6x9, .xpan, .f6x12, .f6x17, .super8, .cine16, .cine35, .cine65,
                   .cine65x15] {
        edge.format = format
        c.expect(FilmEdgeOptions.printsNothing(back, edge), "\(format.label) prints a date")
        for f in DateBackFace.allCases { c.expect(!r.face(f, back, edge), "\(f.label) is open on \(format.label)") }
        c.expect(!FilmEdgeOptions.corner(back, edge) && !FilmEdgeOptions.size(back, edge), "the corner or size is open on \(format.label)")
    }
}

// MARK: - 电影, the cine gauges (API-SPEC §24, 2026-11-15)

/// The 片幅 filter's 电影 chip and its five cards, and the rule the port must never keep a copy of: whether a gauge
/// shows its neighbours is the engine's table's (`EngineGauges`, read from `spk_overscan_formats`). The table here is
/// the engine's own reply, kept in `tools/overscan_formats.json` (`tools/film_edge_parity.py` holds it to the live
/// engine's, so it cannot drift unseen).
func cineChecks(_ c: inout Checker) {
    let cine: [FilmEdgeFormat] = [.super8, .cine16, .cine35, .cine65, .cine65x15]
    // No engine table read: no 电影 chip, no card, no layout (the develop still draws it: the engine is the film).
    EngineGauges.publish(json: Data(#"{"formats":[]}"#.utf8))
    c.expect(!FilmEdgeFormat.offered.contains(where: \.isCine) && !FilmEdgeFormat.Filter.offered().contains(.cine),
             "no 电影 without an engine that has the cine gauges")
    var q = FilmEdgeRequest(); q.format = .cine16; q.frame = PixelSize(width: 3705, height: 2250)
    c.expect(FilmLayout.layout(q) == nil, "no cine layout without the engine's table")
    guard let table = FileManager.default.contents(atPath: "tools/overscan_formats.json"), EngineGauges.publish(json: table)
    else { c.expect(false, "the engine's table (tools/overscan_formats.json) reads"); return }
    c.expect(FilmEdgeFormat.Filter.offered() == [.all, .film135, .film120, .panoramic, .cine],
             "片幅: All · 135 · 120 · Wide · Cine, \(FilmEdgeFormat.Filter.offered().map(\.rawValue))")
    c.expect(FilmEdgeFormat.Filter.cine.formats() == cine, "电影's cards: Super 8 · 16mm · 35mm · 70mm · 70mm 15-perf")
    c.expect(cine.map(\.cardTitle) == ["Super 8", "16mm", "35mm", "70mm", "70mm"]
             && cine.map(\.cardDetail) == ["1.44", "1.65", L("Cine"), L("Cine"), L("15-perf")],
             "the cards' names and captions, \(cine.map(\.cardDetail))")
    c.expect(FilmEdgeFormat.Filter.film135.formats().allSatisfy { !$0.isCine }
             && FilmEdgeFormat.Filter.all.formats() == FilmEdgeFormat.offered && FilmEdgeFormat.offered.filter(\.isCine) == cine,
             "the other chips show no cine card; All shows every format")
    // Every film has every cine gauge (the owner's decision, 2026-11-12): none is greyed for the stock.
    for id in ["kodak_portra_400", "fujifilm_c200", "kodak_vision3_250d", "kodak_tri_x_400", "kodak_ultramax_400"] {
        let s = Stock(id: id, name: id, shortName: id, kind: "colour negative", stage: "filming",
                      use: id.contains("vision3") ? "cine" : "still")
        c.expect(cine.allSatisfy { s.isMade(in: $0, keyholes: true) }, "\(id) is made in every cine gauge")
    }
    // A card picked: on, white holes, no keyholes, a strip; nothing printed, no date.
    for f in cine {
        var e = FilmEdgeSettings(); e.format = .f6x7; e.perforation = .ks65; e.holes = .black; e.mode = .filed
        e.take(format: f, stockID: "kodak_vision3_250d")
        e.active = true
        c.expect(e.holes == .white && e.perforation == .none && e.view == .strip && !FilmEdgeOptions.view(e),
                 "\(f.label) starts with white holes, no keyholes, as a strip")
        c.expect(FilmEdgeOptions.frameNumberReason(e, stockID: "kodak_portra_400") == f.edgePrintReason && f.edgePrintReason != nil,
                 "\(f.label): the frame number says no edge text is printed")
        c.expect(!f.drawsAnyDate, "\(f.label) prints no date")
        let wire = Dictionary(e.wire(edgeText: "", frameSeed: 1, fNumber: 0).map { ($0.name, "\($0.value)") }, uniquingKeysWith: { a, _ in a })
        c.expect(wire["overscan_format"]?.contains(f.rawValue) == true && wire["overscan_mode"]?.contains("strip") == true,
                 "\(f.label) is sent as \(f.rawValue), strip")
    }
    // The neighbours are the engine's table's, never the port's: Super 8 and 16 mm show them, the others do not, and
    // a table that says otherwise is followed.
    func laid(_ f: FilmEdgeFormat) -> FilmGeometry? {
        var r = FilmEdgeRequest(); r.format = f; r.cameraSeed = 19; r.frameSeed = 5
        let long = 3600, short = Int((3600 * min(f.alongMM, f.acrossMM) / max(f.alongMM, f.acrossMM)).rounded())
        r.frame = PixelSize(width: long, height: short)   // a landscape picture: Super 8 … 70mm down, 15-perf across
        return FilmLayout.layout(r)
    }
    for f in cine {
        let g = laid(f)
        let shows = (g?.neighbourPrev ?? 0) > 0 && (g?.neighbourNext ?? 0) > 0
        c.expect(g != nil && shows == (f == .super8 || f == .cine16) && shows == (EngineGauges.cine(f)?.neighbours ?? false),
                 "\(f.label): neighbours " + (shows ? "shown" : "none") + ", as the engine's table says")
        let rows = Set((g?.holes ?? []).map { $0.minY < (g?.filmW ?? 0) / 2 ? 1 : 2 })
        let want: Set<Int> = f == .super8 ? [1] : f == .cine16 ? [2] : [1, 2]
        c.expect(rows == want, "\(f.label): holes on rows \(rows.sorted()), the table's \(want.sorted())")
    }
    if let g16 = laid(.cine16) {
        let along = Double(g16.vertical ? g16.canvas.height : g16.canvas.width) * g16.px
        c.expect(abs(along - 15.95 * 9 / 16) < 3 * g16.px, "16mm's canvas is 16:9 of the film: \(along) mm along")
        c.expect(g16.holes.count >= 2 && abs((g16.holes[1].midX - g16.holes[0].midX) - 7.605) < 1e-9,
                 "16mm: one hole a frame, 7.605 mm apart")
    }
    var flipped = String(decoding: table, as: UTF8.self)
    flipped = flipped.replacingOccurrences(of: "\"neighbours\": true", with: "\"neighbours\": false")
    EngineGauges.publish(json: Data(flipped.utf8))
    if let g = laid(.super8) {
        let along = Double(g.vertical ? g.canvas.height : g.canvas.width) * g.px
        c.expect(g.neighbourPrev == 0 && g.neighbourNext == 0 && abs(along - 4.234) < 3 * g.px,
                 "a table that gives Super 8 no neighbours is followed: one advance, none drawn (\(along) mm)")
    }
    EngineGauges.publish(json: table)
}

@main
enum Main {
    static func main() {
        // The engine's format table (API-SPEC §24), as the app reads it from its engine: every check below lays the
        // cine gauges out with it (`cineChecks` also takes it away, and puts it back).
        if let table = FileManager.default.contents(atPath: "tools/overscan_formats.json") { EngineGauges.publish(json: table) }
        func run(_ rules: Rules, quiet: Bool) -> Checker {
            var c = Checker(quiet: quiet)
            stepChecks(&c, rules)
            jumpChecks(&c, rules)
            frameNumberChecks(&c, rules)
            optionChecks(&c, rules)
            holesRowChecks(&c, rules)
            viewChecks(&c, rules)
            cineChecks(&c)
            noPrintChecks(&c)
            return c
        }
        if CommandLine.arguments.contains("--self-test") {
            var caught = 0
            let rules = Rules.broken
            for rule in rules {
                if run(rule, quiet: true).failed == 0 { print("  NOT CAUGHT: \(rule.name)") } else { caught += 1 }
            }
            print("film edge steps self-test: \(caught) of \(rules.count) broken rules caught")
            exit(caught == rules.count ? 0 : 1)
        }
        let c = run(Rules(), quiet: false)
        print("film edge steps checks: \(c.passed) passed, \(c.failed) failed")
        exit(c.failed == 0 ? 0 : 1)
    }
}
