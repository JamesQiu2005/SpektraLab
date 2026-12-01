import Foundation

// Film simulation off (DESIGN 2.5.0 §9; RFC effects-only-render; Model/FrameEdit.swift `setAppliesFilm`): the switch is
// named for what the picture then is, and it gives back everything it took. Held here, with no view:
//  - every film and paper setting set away from its default — the stocks, the film's format and side, grain, grain
//    softness, halation, scatter, glare, couplers, the anti-halation layer, the effects' switches, the enlarger, the
//    pre-flash, the film edge (on, its format, view, gate, fog, leaks, turn) and the date back (on, its face and
//    place), the leak, the lens's soft filter, Edit's Layer 2, the decode — then off, then on: the edit is exactly the
//    edit it was;
//  - while off, nothing of them is lost: only the film edge's and the date back's own switches are off (the engine
//    draws them and no engine runs), and what they were is kept; a JSON round trip while off (a relaunch) changes
//    nothing, and on again after it gives the same edit back;
//  - off twice, or on while on, changes nothing;
//  - the name: with the film off the pair's line is *No Film Simulation*, wherever it stands (the develop line,
//    Copy Settings' Film & Paper); on, it is the pair's.
//
//   film_off_selftest
//
// `-D FILM_OFF_BROKEN_forget` (in Model/FrameEdit.swift's `setAppliesFilm`: the film edge not given back) and
// `-D FILM_OFF_BROKEN_name` (in Model/Stock.swift: the pair's name with the film off): how this test was shown red.

@main struct FilmOffSelftest {
    nonisolated(unsafe) static var passed = 0
    nonisolated(unsafe) static var failed: [String] = []
    static func expect(_ ok: Bool, _ name: @autoclosure () -> String) {
        if ok { passed += 1 } else { failed.append(name()); print("FAIL: \(name())") }
    }

    static func main() {
        var e = FrameEdit()
        e.params.filmStock = "kodak_ektar_100"
        e.params.printStock = "fujifilm_crystal_archive_typeii"
        e.params.exposureCompensationEV = 0.7
        e.params.printBrightnessStops = -0.3
        e.params.yFilterShift = 0.02; e.params.mFilterShift = -0.01
        e.params.preflashExposure = 0.004
        e.params.antihalationRemoved = true
        e.params.grainActive = false; e.params.halationActive = false; e.params.glareActive = false
        e.params.effects.grain = 1.6; e.params.effects.grainSoftnessUM = 2; e.params.effects.halation = 2.5
        e.params.effects.scatter = 0.4; e.params.effects.couplers = 0.6; e.params.effects.couplersActive = false
        e.filmEdge.active = true; e.filmEdge.format = .f6x7; e.filmEdge.fog = 2; e.filmEdge.leaks = 1.5; e.filmEdge.turn = 2
        e.dateBack.active = true; e.dateBack.style = .lcd; e.dateBack.corner = .tl; e.dateBack.size = 1.6
        e.leak.amount = 1.2
        e.adjustments.exposure = 0.3; e.adjustments.temperature = 10
        e.decode.setCustom(temperature: 4800, tint: 5)
        let was = e

        var off = e
        off.setAppliesFilm(false)
        expect(!off.appliesFilm && off.filmOff == FrameEdit.FilmOff(filmEdgeActive: true, dateBackActive: true),
               "off: the switch is off and keeps what the film edge's and the date back's switches were")
        expect(!off.filmEdge.active && !off.dateBack.active, "off: the film edge and the date back are not drawn (no engine runs)")
        var fieldsKept = off
        fieldsKept.filmEdge.active = true; fieldsKept.dateBack.active = true; fieldsKept.filmOff = nil
        expect(fieldsKept == was, "off: every other setting is where it was, unused (\(diff(fieldsKept, was)))")

        var twice = off
        twice.setAppliesFilm(false)
        expect(twice == off, "off twice is off once (the kept switches are not overwritten by the off ones)")

        var back = off
        back.setAppliesFilm(true)
        expect(back == was, "on again: the edit is exactly the edit it was (\(diff(back, was)))")
        var again = back
        again.setAppliesFilm(true)
        expect(again == back, "on while on changes nothing")

        // A relaunch while off: the edit as written and read back.
        let data = try! JSONEncoder().encode(off)
        let read = try! JSONDecoder().decode(FrameEdit.self, from: data)
        expect(read == off, "off, written and read back (a relaunch): the same edit (\(diff(read, off)))")
        var readBack = read
        readBack.setAppliesFilm(true)
        expect(readBack == was, "and on after the relaunch: the edit it was (\(diff(readBack, was)))")

        // An edit of 2.4.2's, the switch never moved: on.
        var plain = FrameEdit()
        plain.filmEdge.active = false
        let plainData = try! JSONEncoder().encode(plain)
        expect(!String(decoding: plainData, as: UTF8.self).contains("filmOff"), "an edit never switched off writes no filmOff (2.4.2's JSON)")

        // The name.
        let catalog = StockCatalog.shared
        let named = catalog.pairText(off)
        expect(named == "No Film Simulation", "off: the pair's line is No Film Simulation (\(named))")
        expect(catalog.pairText(was) == catalog.pairText(was.params), "on: the pair's line is the pair's (\(catalog.pairText(was)))")
        let summary = ClipboardGroup.filmAndPaper.summary(of: off)
        expect(summary == "No Film Simulation", "Copy Settings' Film & Paper says it too (\(summary))")

        print("Film off: \(passed) passed, \(failed.count) failed")
        exit(failed.isEmpty ? 0 : 1)
    }

    /// The top-level keys whose JSON differs, for a failure's line.
    static func diff(_ a: FrameEdit, _ b: FrameEdit) -> [String] {
        let enc = JSONEncoder(); enc.outputFormatting = .sortedKeys
        guard let x = try? JSONSerialization.jsonObject(with: enc.encode(a)) as? [String: Any],
              let y = try? JSONSerialization.jsonObject(with: enc.encode(b)) as? [String: Any] else { return ["?"] }
        return Set(x.keys).union(y.keys).filter { key in
            guard let a = x[key] else { return y[key] != nil }
            return !(a as AnyObject).isEqual(y[key])
        }.sorted()
    }
}
