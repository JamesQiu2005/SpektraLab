//  develop_defaults_selftest.swift — Develop with Defaults' rule (`Model/DevelopDefaults.swift`), checked on this Mac.
//
//      tools/gate.py selftest --only develop_defaults_selftest
//      <binary> --self-test     # each broken rule below must be caught
//
//  The one thing the batch must never get wrong is to develop over a person's edit (DESIGN 2.5.0 §5). So: every kind
//  of edit the app records is put on a frame, alone, and the frame must be left as it is, whatever its develop says;
//  the engine's own write-backs (a solved exposure, a RAW's facts) must not make an untouched frame "edited"; and the
//  verdict's order is held (a composite before anything, an edit before any state of its develop).
//
//  `--self-test` runs the same checks against rules broken on purpose — among them **a rule that calls an edited frame
//  unedited** in three ways (history ignored, the edit's structure ignored, the develop judged first) — and requires
//  each run to fail.

import Foundation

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

typealias Rule = DevelopDefaultsRule
typealias Facts = DevelopDefaultsRule.Facts

/// The rule under test, so a broken one can be put in its place.
struct Rules {
    var name = "the app's"
    var verdict: (Facts) -> Rule.Verdict = Rule.verdict
    var changed: (FrameEdit, PixelSize, Bool) -> Bool = { Rule.changedSinceBirth($0, photo: $1, isRAW: $2) }
    var stocks: (FrameEdit, Rule.Defaults, PixelSize) -> Bool = { Rule.stocksDiffer($0, from: $1, photo: $2) }

    static let broken: [Rules] = [
        Rules(name: "an edited frame called unedited: its history ignored", verdict: { f in
            var g = f; g.historySteps = 0; return Rule.verdict(g)
        }),
        Rules(name: "an edited frame called unedited: its edit's own changes ignored (history alone)", verdict: { f in
            var g = f; g.editChanged = false; return Rule.verdict(g)
        }),
        Rules(name: "an edited frame called unedited: its develop judged before its edit", verdict: { f in
            if f.hasFrame, !f.isComposite, f.isConnected, !f.everDeveloped { return .applyDefaults }
            return Rule.verdict(f)
        }),
        Rules(name: "a frame's layers, masks and repairs not counted as an edit", changed: { e, size, raw in
            var x = e; x.layers = nil; x.repairs = []; return Rule.changedSinceBirth(x, photo: size, isRAW: raw)
        }),
        Rules(name: "a crop not counted as an edit", changed: { e, size, raw in
            var x = e; x.geometry = .default; x.printCrop = .default; return Rule.changedSinceBirth(x, photo: size, isRAW: raw)
        }),
        Rules(name: "the engine's own write-backs counted as the person's edit", changed: { e, size, raw in
            e != Rule.asBorn(e, photo: size, isRAW: raw)
        }),
        // The rule before 2026-11-25: a person's soft filter, aberrations, lens profile and HDR peak set aside by name, as
        // if the engine wrote them.
        Rules(name: "a person's 镜头, lens profile or HDR peak taken for the engine's write-back", changed: { e, size, raw in
            var x = e
            x.lens = LensSettings(); x.decode.lensProfile = nil; x.hdrPeakStops = nil
            return Rule.changedSinceBirth(x, photo: size, isRAW: raw)
        }),
        Rules(name: "an edited frame called unedited: a film or paper not the batch's taken for the defaults", verdict: { f in
            var g = f; g.stocksDiffer = false; return Rule.verdict(g)
        }),
        Rules(name: "a pair or a double exposure developed", verdict: { f in
            var g = f; g.isComposite = false; return Rule.verdict(g)
        }),
        Rules(name: "a picture that is not connected made a frame", verdict: { f in
            var g = f; g.isConnected = true; return Rule.verdict(g)
        }),
        Rules(name: "a frame the batch developed developed again when its scope is run again", verdict: { f in
            let v = Rule.verdict(f); return v == .alreadyDeveloped ? .developAgain : v
        }),
    ]
}

/// A frame's edit as a new frame is born (`ImportService.frame`): the defaults with a film and paper, a seed, a RAW's
/// lens correction.
func born(film: String = "kodak_portra_400", paper: String = "kodak_portra_endura", photo: PixelSize, raw: Bool) -> FrameEdit {
    var e = FrameEdit.default
    e.params.printStock = paper
    e.params.load(film: film, recommendingPaper: false)
    e.params = e.params.heldToItsPhoto(photo)
    e.frameSeed = 917_331
    if raw { e.decode.lensCorrection = true }
    return e
}

func checks(_ c: inout Checker, _ r: Rules) {
    let photo = PixelSize(width: 6048, height: 4024)
    // Untouched: never "edited", whether RAW or not, whatever film it was born with, and whatever the engine wrote back.
    for raw in [true, false] {
        for (film, paper) in [("kodak_portra_400", "kodak_portra_endura"), ("fujifilm_velvia_50", "kodak_portra_endura"), ("kodak_tri_x_400", "ilford_mgiv")] {
            var e = born(film: film, paper: paper, photo: photo, raw: raw)
            c.expect(!r.changed(e, photo, raw), "\(film) on \(paper), RAW \(raw): a frame as it was born is untouched")
            e.solvedEV = 1.25
            e.placementNeedsFit = true
            e.rawExposureFacts = RawExposureFacts(sourcePath: "/x.NEF", treatment: .sourceReferencePlusOne, decoderVersion: "1",
                                                  baselineExposureEV: 0.5, initialExposureEV: 0, initialShadowBias: 0,
                                                  appliedExposureEV: 0.5, appliedShadowBias: 0)
            e.decoder = "libraw"
            // (HDR Peak Brightness is not here: only a person's slider writes it. Until 2026-11-25 this block set it,
            // and the rule set it aside — `DevelopDefaultsRule.writeBacks`.)
            // As Shot, the camera's own temperature and tint as the decode writes them back.
            e.decode.temperature = 4471.6
            e.decode.tint = 10.2
            c.expect(!r.changed(e, photo, raw), "\(film), RAW \(raw): what the engine writes back by itself is not an edit")
        }
    }
    // Every kind of edit, alone, is an edit.
    let base = born(photo: photo, raw: true)
    let defaults = Rule.Defaults(film: "kodak_portra_400", paper: "kodak_portra_endura")
    c.expect(!r.stocks(base, defaults, photo), "a frame born with the batch's film and paper holds the batch's stocks")
    var edits: [(String, (inout FrameEdit) -> Void)] = [
        ("a crop", { var g = Geometry(); g.crop = CropRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8); $0.geometry = g }),
        ("a quarter turn", { $0.geometry.quarterTurns = 1 }),
        ("a straightening", { $0.geometry.angle = 1.5 }),
        ("Edit's crop", { var g = Geometry(); g.crop = CropRect(x: 0, y: 0, width: 0.5, height: 1); $0.printCrop = g }),
        ("Edit's exposure", { $0.adjustments.exposure = -0.3 }),
        ("a mask layer", { $0.layers = LocalLayers(items: [LocalLayer(name: "Sky")]) }),
        ("a repair", { $0.repairs = [RepairLayer(name: "修复 1")] }),
        ("a watermark", { $0.watermarks = [WatermarkPlacement(mark: UUID(), anchor: .br, dx: 0.1, dy: 0.1, size: 0.2, rotation: 0)] }),
        ("the film edge", { $0.filmEdge.active = true }),
        ("the date back", { $0.dateBack.active = true }),
        ("Film Simulation off", { $0.filmOff = FrameEdit.FilmOff(filmEdgeActive: false, dateBackActive: false) }),
        ("Enable HDR chosen", { $0.hdrChoice = true }),
        ("Film Exp. Comp.", { $0.params.exposureCompensationEV = 0.7 }),
        ("a white balance", { $0.decode.whiteBalance = .custom; $0.decode.temperature = 4300 }),
        ("lens correction off on a RAW", { $0.decode.lensCorrection = false }),
        ("another film's grain", { $0.params.load(film: "kodak_ektar_100", recommendingPaper: false) }),
        // Each set by a person's control alone (`LensEdgePanels`, `LensCorrectionPart`, the HDR section), never by the
        // engine: the rule set all three aside until 2026-11-25.
        ("a soft filter (镜头)", { $0.lens.filter = .blackMist }),
        ("a lens character (镜头's aberrations)", { $0.lens.character = .swirl }),
        ("the soft filter's strength alone", { $0.lens.strength = 2 }),
        ("a lens profile chosen", { $0.decode.lensProfile = DecodeSettings.LensPick(key: "canon-ef-50-1.8", name: "Canon EF 50mm f/1.8") }),
        ("HDR Peak Brightness", { $0.hdrPeak = 3 }),
    ]
    edits.append(("another seed's grain kept, a paper changed", { $0.params.printStock = "fujifilm_crystal_archive_typeii" }))
    for (what, change) in edits {
        var e = base
        change(&e)
        guard e != base else { c.expect(false, "\(what): the test's own change changed nothing"); continue }
        let changed = r.changed(e, photo, true), stocks = r.stocks(e, defaults, photo)
        c.expect(changed || stocks, "\(what) is an edit (its edit \(changed), its stocks \(stocks))")
        // And such a frame is left alone whatever its develop says.
        for (developed, missing, busy) in [(false, true, false), (true, true, false), (true, false, false), (false, true, true)] {
            let f = Facts(hasFrame: true, editChanged: changed, stocksDiffer: stocks, everDeveloped: developed, previewMissing: missing, isBusy: busy)
            c.expect(r.verdict(f) == .edited, "\(what), developed \(developed), preview missing \(missing), busy \(busy): left as it is (got \(r.verdict(f)))")
        }
    }
    // History: a step of any origin is the person's.
    for steps in [1, 2, 40] {
        for (developed, missing) in [(false, true), (true, true), (true, false)] {
            let f = Facts(hasFrame: true, historySteps: steps, everDeveloped: developed, previewMissing: missing)
            c.expect(r.verdict(f) == .edited, "\(steps) history steps, developed \(developed), preview missing \(missing): left as it is (got \(r.verdict(f)))")
        }
    }
    // The rest of the table.
    let table: [(String, Facts, Rule.Verdict)] = [
        ("no frame, its file there", Facts(), .makeAndDevelop),
        ("no frame, not connected", Facts(isConnected: false), .notConnected),
        ("no frame, unreadable", Facts(isUnreadable: true), .unreadable),
        ("a pair's row", Facts(isComposite: true), .composite),
        ("a double exposure with a frame", Facts(hasFrame: true, isComposite: true, everDeveloped: true, previewMissing: false), .composite),
        ("an edited pair", Facts(hasFrame: true, isComposite: true, historySteps: 3), .composite),
        ("a frame never developed, untouched", Facts(hasFrame: true), .applyDefaults),
        ("a frame developed, untouched, its preview gone", Facts(hasFrame: true, everDeveloped: true, previewMissing: true), .developAgain),
        ("a frame developed, untouched, its preview there", Facts(hasFrame: true, everDeveloped: true, previewMissing: false), .alreadyDeveloped),
        ("a frame under way", Facts(hasFrame: true, isBusy: true), .underWay),
        ("a frame not connected, untouched", Facts(hasFrame: true, isConnected: false), .notConnected),
        ("a frame not connected, edited", Facts(hasFrame: true, isConnected: false, historySteps: 1), .edited),
    ]
    for (what, f, want) in table { c.expect(r.verdict(f) == want, "\(what): \(want) (got \(r.verdict(f)))") }
    // Every fact combination: an edited frame (by history or by its edit) is never developed.
    var combos = 0
    for bits in 0..<(1 << 9) {
        func b(_ i: Int) -> Bool { bits & (1 << i) != 0 }
        let f = Facts(hasFrame: true, isComposite: b(0), isConnected: b(1), isUnreadable: b(2), historySteps: b(3) ? 1 : 0,
                      editChanged: b(4), stocksDiffer: b(8), everDeveloped: b(5), previewMissing: b(6), isBusy: b(7))
        if f.historySteps > 0 || f.editChanged || f.stocksDiffer {
            combos += 1
            c.expect(!r.verdict(f).develops, "facts \(String(bits, radix: 2)): an edited frame is never developed (got \(r.verdict(f)))")
        }
    }
    c.expect(combos == 448, "every combination with an edit was tried (\(combos))")
    // Applying the defaults to a frame never touched: its film and paper, and nothing else.
    let d = Rule.Defaults(film: "kodak_ektar_100", paper: "kodak_portra_endura")
    c.expect(r.stocks(base, d, photo), "a frame of Portra 400 does not hold a batch's Ektar 100")
    let applied = Rule.applying(d, to: base, photo: photo)
    c.expect(applied.params.filmStock == "kodak_ektar_100" && applied.params.printStock == "kodak_portra_endura" && applied.frameSeed == base.frameSeed
             && applied.geometry == base.geometry && applied.decode == base.decode, "the defaults given again: the film and the paper, and the rest as it was")
    c.expect(!r.changed(applied, photo, true), "and the frame is still untouched: it is as born with those stocks")
}

@main
struct DevelopDefaultsSelfTest {
    static func main() {
        if CommandLine.arguments.contains("--self-test") {
            var caught = 0
            for rule in Rules.broken {
                var c = Checker(quiet: true)
                checks(&c, rule)
                if c.failed == 0 { print("  NOT CAUGHT: \(rule.name)") } else { caught += 1; print("  caught: \(rule.name) (\(c.failed) checks red)") }
            }
            print("develop-defaults self-test: \(caught) of \(Rules.broken.count) broken rules caught")
            exit(caught == Rules.broken.count ? 0 : 1)
        }
        var c = Checker()
        checks(&c, Rules())
        print("develop-defaults checks: \(c.passed) passed, \(c.failed) failed")
        exit(c.failed == 0 ? 0 : 1)
    }
}
