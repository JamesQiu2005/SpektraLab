//  MacFilmOffCheck.swift — a debug build's proof, in the running app, that film simulation off says what it is
//  (DESIGN 2.5.0 §9; RFC effects-only-render: no new effect, no new render).
//
//      CFFIXED_USER_HOME=<scratch> SpektraLab --library real --import <folder> --film-off-check <dir>
//
//  `tools/film_off_check.sh` runs it on copies of two pictures. Every act is the one the page's own control makes, called
//  from inside the app; what the page shows is read from it (`FilmOffNotice.drawn`, the develop line). Writes
//  `<dir>/report.json`; exits 0 when every check passes. Not in a release build.
//
//  O1 every film and paper setting moved, then the switch off (Apply Film Emulation's own act): the picture develops
//     with no film; the one line with Turn On stands at the top of 胶片与相纸 and of 格式; the pair's line reads
//     No Film Simulation (`pairText`, Copy Settings' Film & Paper), and the develop line under the picture says it
//     when the frame is opened again;
//  O2 Decode's white balance still answers, as one step (Apple's decode takes it; its exposure and curve are the
//     film's and stay dimmed, as before: the digital path applies neither, and nothing new is rendered);
//  O3 Turn On, through the line's own action: the edit is exactly what it was before the switch, and the line is gone;
//     one Undo takes the film off again, one Redo on.
//  `--film-off-check-break forget` turns the film edge off again after Turn On (the switch had it not kept what the
//  film edge was): the check must be red.

#if DEBUG
import Foundation
import UIKit

@MainActor
enum MacFilmOffCheck {
    static func startIfAsked(model: AppServices, arguments: [String] = CommandLine.arguments) {
        guard let i = arguments.firstIndex(of: "--film-off-check") else { return }
        setvbuf(stdout, nil, _IOLBF, 0)
        guard i + 1 < arguments.count, arguments[i + 1].hasPrefix("/") else {
            print("film-off-check: FAIL --film-off-check takes an absolute folder"); exit(2)
        }
        let out = URL(fileURLWithPath: arguments[i + 1])
        let broken = arguments.firstIndex(of: "--film-off-check-break").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            let r = MacHistoryCheck.Report()
            r.prefix = "film-off-check"
            r.note("start", ["broken": broken ?? "-"])
            if let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"], !home.isEmpty {
                await run(model, r, broken: broken)
            } else {
                r.check(false, "CFFIXED_USER_HOME is set: refused to run")
            }
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let report: [String: Any] = ["steps": r.steps, "failures": r.failures, "checks": r.checks, "passed": r.failures.isEmpty]
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: out.appending(path: "report.json"))
            }
            print("film-off-check: wrote \(out.appending(path: "report.json").path), \(r.checks) checks, \(r.failures.count) failures")
            model.library.flush()
            await model.macLibrary.host.shutdown()
            exit(r.failures.isEmpty ? 0 : 1)
        }
    }

    static func until(_ s: Double, _ done: () -> Bool) async -> Bool { await MacHistoryCheck.until(s, every: 50, done) }
    static func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    /// The window drawn, as a capture draws it (the app is never active at the login window: its passes come late).
    static func drawn() -> Int {
        for w in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap(\.windows) where !w.isHidden {
            w.setNeedsLayout(); w.layoutIfNeeded()
            _ = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in
                w.drawHierarchy(in: w.bounds, afterScreenUpdates: true)
            }
        }
        return FilmOffNotice.drawn
    }

    static func open(_ m: AppServices, _ id: LibraryFrame.ID, _ r: MacHistoryCheck.Report, _ name: String) async -> OpenFrameSession? {
        MacDevelopCarry.shared.frames = [id]
        m.router.dismissCover()
        m.router.toDevelop(id)
        guard await until(30, { m.openSession(id) != nil }), let page = m.openSession(id) else {
            r.check(false, "Develop opens on \(name)"); return nil
        }
        page.show(.develop)
        _ = await until(60) { page.developed != nil && !page.status.busy }
        return page
    }

    static func run(_ m: AppServices, _ r: MacHistoryCheck.Report, broken: String?) async {
        let photos = await MacHistoryCheck.photographs(m, atLeast: 2)
        guard photos.count >= 2, let page = await open(m, photos[0].id, r, "A") else { r.check(false, "two photographs"); return }
        let a = photos[0].id, b = photos[1].id
        page.pageNavigation.step = .filmAndPaper
        // O1 · every film and paper setting moved, then off.
        MacHistoryCheck.gesture(page) { e in
            e.params.exposureCompensationEV = 0.7
            e.params.printBrightnessStops = -0.3
            e.params.effects.grain = 1.6; e.params.effects.halation = 2.2; e.params.effects.couplers = 0.6
            e.params.antihalationRemoved = true
            e.filmEdge.active = true; e.filmEdge.fog = 2
            e.dateBack.active = true
        }
        _ = await until(90) { !page.status.busy }
        let was = page.edit
        r.check(was.appliesFilm && drawn() == 0, "O1: with the film on, no line stands at the top")
        page.change { $0.setAppliesFilm(false) }                     // Apply Film Emulation's own act
        _ = await until(90) { !page.status.busy }
        r.check(!page.edit.appliesFilm && page.developed != nil, "O1: off, the picture develops without the film")
        r.check(await until(5) { drawn() == 1 }, "O1: the line with Turn On stands at the top of 胶片与相纸 (\(FilmOffNotice.drawn))")
        page.pageNavigation.step = .format
        r.check(await until(5) { drawn() == 1 }, "O1: and at the top of 格式 (\(FilmOffNotice.drawn))")
        page.pageNavigation.step = .filmAndPaper
        let pair = StockCatalog.shared.pairText(page.edit), copy = ClipboardGroup.filmAndPaper.summary(of: page.edit)
        r.check(pair == L("No Film Simulation") && copy == L("No Film Simulation"),
                "O1: the pair's line and Copy Settings' Film & Paper read No Film Simulation (\(pair); \(copy))")
        // The develop line under the picture, as the frame is opened again.
        _ = await open(m, b, r, "B")
        guard let again = await open(m, a, r, "A again") else { return }
        let line = again.status.text
        r.note("O1 line", ["status": line])
        r.check(!line.contains(StockCatalog.shared.pairText(was.params)) && line.contains(L("No Film Simulation")),
                "O1: the develop line under the picture says No Film Simulation where the pair stood (\(line))")
        // The info strip under the picture (2026-11-25: a capture showed "From the camera's picture" alone): it is handed the
        // whole line; where the line does not fit, No Film Simulation is what stays. At the width the capture's strip had
        // (461 pt), and the 369 pt the check's own window gives it, as the fitting measures it; then as the window draws it now.
        let item = MacInfoStrip.Item(name: again.frame?.fileName ?? "A-plain_bund.jpg")
        for width: CGFloat in [461, 380, 369] {
            let fit = MacInfoStrip.Fit(image: item, status: (line, false), room: width - MacMetric.pt(20), gap: MacMetric.pt(14))
            r.check(fit.status?.contains(L("No Film Simulation")) == true,
                    "O1: in a strip \(Int(width)) pt wide the line keeps No Film Simulation (\(fit.status ?? "none"))")
        }
        _ = await until(5) { MacInfoStrip.drawn?.asked?.contains(L("No Film Simulation")) == true }
        let strip = MacInfoStrip.drawn
        r.note("O1 strip", ["asked": strip?.asked ?? "-", "shown": strip?.shown ?? "-", "width": Double(strip?.width ?? 0)])
        r.check(strip?.asked?.contains(L("No Film Simulation")) == true && strip?.shown?.contains(L("No Film Simulation")) == true,
                "O1: the strip is handed the line and shows No Film Simulation (\(strip?.shown ?? "none") of \(strip?.asked ?? "none"))")
        // The library's own question (the catalog move) comes up on a fresh library: put away for the capture.
        m.router.dismissCover()
        for w in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap(\.windows) {
            w.rootViewController?.presentedViewController?.dismiss(animated: false)
        }
        await pause(1)
        MacWindowCapture.capture(named: "O1-film-off-film-tab")
        again.pageNavigation.step = .format
        await pause(1)
        MacWindowCapture.capture(named: "O1-film-off-format-tab")
        again.pageNavigation.step = .filmAndPaper
        // O2 · Decode's white balance still answers (Apple's decode takes it); one step, which Undo takes back.
        let before = again.edit
        MacHistoryCheck.gesture(again) { $0.decode.setTemperature(4300) }
        _ = await until(90) { !again.status.busy }
        r.check(again.edit.decode.temperature == 4300 && !again.edit.appliesFilm && again.developed != nil,
                "O2: Decode's white balance answers with the film off, and the picture develops")
        again.undo()
        r.check(await until(5) { again.edit == before }, "O2: one Undo takes it back")
        _ = await until(90) { !again.status.busy }
        // O3 · Turn On, through the line's own action.
        let off = again.edit
        NotificationCenter.default.post(name: FilmOffNotice.press, object: nil)
        _ = await until(5) { again.edit.appliesFilm }
        if broken == "forget" { again.change { $0.filmEdge.active = false } }
        _ = await until(90) { !again.status.busy }
        r.check(again.edit == was, "O3: Turn On gives back every value exactly as it was")
        r.check(await until(5) { drawn() == 0 }, "O3: and the line is gone")
        again.undo()
        let undone = await until(5) { again.edit == off }
        again.redo()
        let redone = await until(5) { again.edit.appliesFilm }
        r.check(undone && redone, "O3: one Undo takes the film off again, one Redo puts it back")
    }
}
#endif
