//  grain_softness_selftest.swift — Grain Softness (`EffectStrengths.grainSoftnessUM`, the wire's `grain_softness_um`,
//  carry commit 1340cae3) where the app names and keeps a picture. Built and run by `tools/grain_softness_selftest.sh`
//  (`gate.py selftest --only grain_softness_selftest`), which also builds the develop stamp and the stock card's key as
//  they were the commit before the field (97e27876), renamed `DevelopStampBefore` and `StockPreviewKeyBefore`.
//
//  - **The keys at 0**: over a spread of wires (the default, a moved exposure with the negative scanned, a Decode
//    curve), RAW or not, with a cut or none, today's develop stamp and card key of a frame at softness 0 are the keys
//    the app named the same frame by before the field existed (its wire then had no `grain_softness_um`). So no kept
//    develop and no stock card of a 2.4.2 library is made again.
//  - **The keys away from 0**: 2.5 um is another stamp and another card than 0 and than 3 um.
//  - **An old edit**: 2.1.4's pinned `frame-edit.json` and `frame-edit-default.json` (no `grainSoftnessUM`, as every
//    edit 2.4.2 saved) read with softness 0; a frame at 0 is saved without the key, so an old edit is the same JSON
//    after a save (`persisted_check` holds the whole document); a frame at 2.5 um is saved with it and reads back 2.5.
//  - `--self-test`: each rule broken in turn (the stamp or the card naming the field at 0, either leaving it out
//    when set, the key written at 0, an old edit read with a softness) must fail the checks.

import CryptoKit
import Foundation

final class Checks {
    var passed = 0, failed = 0
    let quiet: Bool
    init(quiet: Bool) { self.quiet = quiet }
    func expect(_ ok: Bool, _ what: @autoclosure () -> String) {
        if ok { passed += 1 } else { failed += 1; if !quiet { print("  FAILED: \(what())") } }
    }
}

typealias Wire = [String: ParamValue]

struct Rules {
    var name = "the app's"
    var stamp: (_ wire: Wire, _ cut: Geometry?, _ raw: Bool) -> String = { w, c, r in
        DevelopStamp.of(wire: w, cut: c, decode: DecodeSettings(), isRAW: r, longEdge: 2400, engine: "engine 1|abc")
    }
    var card: (_ wire: Wire, _ cut: String?) -> String = { w, c in
        StockPreviewKey.of(wire: w, decode: "decode", cut: c, source: "frame.jpg|1234", engine: "engine 1|abc")
    }
    var encode: (FrameEdit) throws -> Data = { try JSONEncoder().encode($0) }
    var decode: (Data) throws -> FrameEdit = { try JSONDecoder().decode(FrameEdit.self, from: $0) }

    static var broken: [Rules] {
        var a = Rules(name: "the stamp names Grain Softness at 0 (the loop before the skip)")
        a.stamp = { w, c, r in DevelopStampBefore.of(wire: w, cut: c, decode: DecodeSettings(), isRAW: r, longEdge: 2400, engine: "engine 1|abc") }
        var b = Rules(name: "the card's key names Grain Softness at 0")
        b.card = { w, c in StockPreviewKeyBefore.of(wire: w, decode: "decode", cut: c, source: "frame.jpg|1234", engine: "engine 1|abc") }
        var c = Rules(name: "the stamp leaves Grain Softness out when it is set")
        c.stamp = { w, cut, r in
            var w = w; w["grain_softness_um"] = nil
            return DevelopStamp.of(wire: w, cut: cut, decode: DecodeSettings(), isRAW: r, longEdge: 2400, engine: "engine 1|abc") }
        var d = Rules(name: "the card's key leaves Grain Softness out when it is set")
        d.card = { w, cut in
            var w = w; w["grain_softness_um"] = nil
            return StockPreviewKey.of(wire: w, decode: "decode", cut: cut, source: "frame.jpg|1234", engine: "engine 1|abc") }
        var e = Rules(name: "grainSoftnessUM written at 0 (the synthesized encoding)")
        e.encode = { edit in
            let data = try JSONEncoder().encode(edit)
            guard var doc = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  var params = doc["params"] as? [String: Any], var effects = params["effects"] as? [String: Any] else { return data }
            effects["grainSoftnessUM"] = effects["grainSoftnessUM"] ?? 0.0
            params["effects"] = effects; doc["params"] = params
            return try JSONSerialization.data(withJSONObject: doc)
        }
        var f = Rules(name: "an edit without the key read with a softness")
        f.decode = { data in
            var edit = try JSONDecoder().decode(FrameEdit.self, from: data)
            if !String(decoding: data, as: UTF8.self).contains("grainSoftnessUM") { edit.params.effects.grainSoftnessUM = 1 }
            return edit
        }
        return [a, b, c, d, e, f]
    }
}

/// A frame's wire at a softness, and the same frame's wire as the app sent it before the field existed.
func wires() -> [(name: String, at: (Double) -> Wire)] {
    func make(_ change: @escaping (inout FilmParams) -> Void) -> (Double) -> Wire {
        { softness in
            var p = FilmParams.default; change(&p); p.effects.grainSoftnessUM = softness
            return p.fullDelta
        }
    }
    return [
        ("the default", make { _ in }),
        ("+0.7 EV, the negative scanned", make { $0.exposureCompensationEV = 0.7; $0.scanFilm = true }),
        ("grain at 1.6, one layer", make { $0.effects.grain = 1.6; $0.effects.grainLayered = false }),
    ]
}

// The historical renderer predates all four fields. Keep today's full wire on the other side.
func before(_ w: Wire) -> Wire {
    var w = w
    for key in ["grain_softness_um", "negative_hue", "preflash_y_filter_shift", "preflash_m_filter_shift"] {
        w[key] = nil
    }
    return w
}

func keyChecks(_ c: Checks, _ r: Rules) {
    let neutral = FilmParams.default.fullDelta
    for (key, value) in [("negative_hue", ParamValue.bool(false)), ("preflash_y_filter_shift", .double(1)),
                         ("preflash_m_filter_shift", .double(-1))] {
        var changed = neutral
        changed[key] = value
        c.expect(r.card(changed, nil) != r.card(neutral, nil), "a non-default \(key) changes the card")
    }
    var cut = Geometry.default
    cut.crop = CropRect(x: 0.1, y: 0.1, width: 0.6, height: 0.7); cut.quarterTurns = 1
    var same = 0, total = 0
    for (_, at) in wires() {
        let w0 = at(0)
        c.expect(w0["grain_softness_um"] == .double(0), "the wire at 0 still carries grain_softness_um (the engine is told)")
        for g in [nil, cut] as [Geometry?] {
            for raw in [false, true] {
                total += 1
                if r.stamp(w0, g, raw) == DevelopStampBefore.of(wire: before(w0), cut: g, decode: DecodeSettings(), isRAW: raw,
                                                                 longEdge: 2400, engine: "engine 1|abc") { same += 1 }
            }
            total += 1
            if r.card(w0, g?.cutKey) == StockPreviewKeyBefore.of(wire: before(w0), decode: "decode", cut: g?.cutKey,
                                                                 source: "frame.jpg|1234", engine: "engine 1|abc") { same += 1 }
        }
    }
    c.expect(same == total, "at softness 0 every stamp and card key is the one from before the field: \(same) of \(total)")

    for (name, at) in wires() {
        let w0 = at(0), w25 = at(2.5), w3 = at(3)
        for raw in [false, true] {
            c.expect(r.stamp(w25, nil, raw) != r.stamp(w0, nil, raw), "\(name): 2.5 um is another stamp than 0")
            c.expect(r.stamp(w25, nil, raw) != r.stamp(w3, nil, raw), "\(name): 2.5 um is another stamp than 3 um")
            c.expect(r.stamp(w25, nil, raw) != DevelopStampBefore.of(wire: before(w25), decode: DecodeSettings(), isRAW: raw,
                                                                    longEdge: 2400, engine: "engine 1|abc"),
                     "\(name): 2.5 um is not the stamp a frame without softness had")
        }
        c.expect(r.card(w25, nil) != r.card(w0, nil), "\(name): 2.5 um is another card than 0")
        c.expect(r.card(w25, nil) != r.card(w3, nil), "\(name): 2.5 um is another card than 3 um")
    }
}

func fileChecks(_ c: Checks, _ r: Rules, here: String) {
    for name in ["frame-edit.json", "frame-edit-default.json"] {
        let url = URL(fileURLWithPath: here + "/tools/persisted_2.1.4/" + name)
        guard let data = try? Data(contentsOf: url) else { c.expect(false, "\(name): the pinned fixture reads"); continue }
        c.expect(!String(decoding: data, as: UTF8.self).contains("grainSoftnessUM"), "\(name): an old edit, without the key")
        guard let edit = try? r.decode(data) else { c.expect(false, "\(name): decodes"); continue }
        c.expect(edit.params.effects.grainSoftnessUM == 0, "\(name): an old edit reads with Grain Softness 0, not \(edit.params.effects.grainSoftnessUM)")
        guard let again = try? r.encode(edit) else { c.expect(false, "\(name): encodes"); continue }
        c.expect(!String(decoding: again, as: UTF8.self).contains("grainSoftnessUM"), "\(name): saved again, still without the key")
    }
    var soft = FrameEdit(); soft.params.effects.grainSoftnessUM = 2.5
    guard let data = try? r.encode(soft) else { c.expect(false, "an edit at 2.5 um encodes"); return }
    c.expect(String(decoding: data, as: UTF8.self).contains("\"grainSoftnessUM\""), "an edit at 2.5 um is saved with the key")
    c.expect((try? r.decode(data))?.params.effects.grainSoftnessUM == 2.5, "an edit at 2.5 um reads back 2.5")
    c.expect((try? r.decode(data)) == soft, "an edit at 2.5 um round-trips whole")
}

@main
enum Main {
    static func main() {
        let here = CommandLine.arguments.count > 1 && !CommandLine.arguments[1].hasPrefix("--") ? CommandLine.arguments[1] : "."
        func run(_ r: Rules, quiet: Bool) -> Checks {
            let c = Checks(quiet: quiet)
            keyChecks(c, r)
            fileChecks(c, r, here: here)
            return c
        }
        if CommandLine.arguments.contains("--self-test") {
            var caught = 0
            for rule in Rules.broken {
                if run(rule, quiet: true).failed == 0 { print("  NOT CAUGHT: \(rule.name)") } else { caught += 1 }
            }
            print("grain softness self-test: \(caught) of \(Rules.broken.count) broken rules caught")
            exit(caught == Rules.broken.count ? 0 : 1)
        }
        let c = run(Rules(), quiet: false)
        print("grain softness checks: \(c.passed) passed, \(c.failed) failed")
        exit(c.failed == 0 ? 0 : 1)
    }
}
