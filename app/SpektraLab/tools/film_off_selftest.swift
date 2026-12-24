import Foundation

// Film simulation off (DESIGN 2.5.0 §9; RFC effects-only-render; Model/FrameEdit.swift `setAppliesFilm`): the switch is
// named for what the picture then is, and it gives back everything it took. Held here, with no view:
//  - every film and paper setting set away from its default — the stocks, the film's format and side, grain, grain
//    softness, halation, scatter, glare, couplers, the anti-halation layer, the effects' switches, the enlarger, the
//    pre-flash, the film edge (on, its format, view, gate, fog, leaks, turn) and the date back (on, its face and
//    place), the leak, the lens's soft filter, Edit's Layer 2, the decode — then off, then on: the edit is exactly the
//    edit it was;
//  - while off, nothing of them moves: the film edge, the date back and the leak stay on (the owner, 2026-12-23: the
//    switch decides the film's colour, blur and grain alone); a JSON round trip while off (a relaunch) changes nothing,
//    and on again after it gives the same edit back;
//  - an edit switched off by 2.4.2 or before, whose edge and date were put away and whose leak was not drawn, opens with
//    none of them on, stays so across a relaunch, and gives them back when the film is on again; what was switched on
//    meanwhile is kept;
//  - off twice, or on while on, changes nothing;
//  - an edit read as a double's or a pair's (`onFilm`) is on the film with nothing else moved;
//  - the name: with the film off the pair's line is *No Film Simulation*, wherever it stands (the develop line,
//    Copy Settings' Film & Paper); on, it is the pair's.
//
//   film_off_selftest
//
// `-D FILM_OFF_BROKEN_forget` (in Model/FrameEdit.swift's `setAppliesFilm`: an old edit's prints not given back),
// `-D FILM_OFF_BROKEN_edge` (there too: the film edge put away with the film, as before 2.5.0) and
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
        e.leak.kind = .band; e.leak.amount = 1.2
        e.adjustments.exposure = 0.3; e.adjustments.temperature = 10
        e.decode.setCustom(temperature: 4800, tint: 5)
        let was = e

        var off = e
        off.setAppliesFilm(false)
        expect(!off.appliesFilm && off.filmOff == FrameEdit.FilmOff(filmEdgeActive: true, dateBackActive: true, stays: true),
               "off: the switch is off, and writes the two switches a 2.4.2 build reads")
        expect(off.filmEdge.active && off.dateBack.active && off.leak.isOn && off.filmShows,
               "off: the film edge, the date back and the leak stay as they are set")
        var fieldsKept = off
        fieldsKept.filmOff = nil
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

        // An edit 2.4.2 switched off: its edge and date put away under `filmOff`, its leak set and not drawn.
        var old = was
        old.filmEdge.active = false; old.dateBack.active = false
        old.filmOff = FrameEdit.FilmOff(filmEdgeActive: true, dateBackActive: true)
        let opened = try! JSONDecoder().decode(FrameEdit.self, from: JSONEncoder().encode(old))
        expect(!opened.appliesFilm && !opened.filmEdge.active && !opened.dateBack.active && !opened.leak.isOn,
               "an edit an earlier build switched off opens as it looked: no edge, no date, no leak")
        let openedAgain = try! JSONDecoder().decode(FrameEdit.self, from: JSONEncoder().encode(opened))
        expect(openedAgain == opened, "and is the same edit after another relaunch (\(diff(openedAgain, opened)))")
        var givenBack = openedAgain
        givenBack.setAppliesFilm(true)
        expect(givenBack == was, "on: what that build put away is given back (\(diff(givenBack, was)))")
        var plainOld = old
        plainOld.filmOff = FrameEdit.FilmOff(filmEdgeActive: false, dateBackActive: false)
        plainOld.leak = LeakSettings()
        plainOld.filmEdge.active = true
        plainOld.setAppliesFilm(true)
        expect(plainOld.filmEdge.active && !plainOld.dateBack.active, "a film edge switched on since stays on, and nothing else comes on")

        // A double or a pair, always the film's: its edit read with the switch on, and nothing else of it moved.
        var asSaved = opened
        asSaved.filmOff = nil
        expect(opened.onFilm.appliesFilm && opened.onFilm == asSaved && !opened.onFilm.filmEdge.active && was.onFilm == was,
               "a double's edit is read as on the film, what an earlier build put away left away (\(diff(opened.onFilm, asSaved)))")
        expect(StockCatalog.shared.pairText(off.onFilm) == StockCatalog.shared.pairText(was), "and names its film and paper")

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
