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
//  E  what prints on the film stays (the owner, 2026-12-23; `FilmPlate`), on 135 and on 6x7, grain and glare off so two
//     renders can be compared: E1 the switch leaves the film edge on, the canvas is the film's either way, and past the
//     gate the two pictures are one; E2 inside the gate the picture is the plain film-off render of the same cut; E3 a
//     date in the frame prints there, and nowhere else; E4 a leak lights the picture and never darkens it, with the film
//     edge and without; E5 the export is the canvas. The film on and off are written beside the report, as PNGs.
//  `--film-off-check-break forget` turns the film edge off again after Turn On (the switch had it not kept what the
//  film edge was), `--film-off-check-break edge` turns it off with the film, as before 2.5.0: each must be red.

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
                try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
                if arguments.contains("--film-guide-only") {
                    await guidePrints(model, r, out: out, dualOnly: arguments.contains("--film-dual-only"),
                                      ilfordOnly: arguments.contains("--film-ilford-only"))
                } else if arguments.contains("--film-marks-only") {
                    await marks(model, r, out: out)
                } else {
                    if broken != "edge" { await run(model, r, broken: broken) }
                    if broken != "forget" { await prints(model, r, out: out, broken: broken) }
                    if broken == nil { await marks(model, r, out: out) }
                }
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
            MacWindowCapture.layOut([w])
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

    // MARK: E · what prints on the film stays

    /// The page's develop of `change`, once it has landed.
    static func develops(_ page: OpenFrameSession, _ change: (inout FrameEdit) -> Void) async -> CGImage? {
        page.change(change)
        await pause(0.3)
        _ = await until(90) { !page.status.busy }
        await pause(0.2)
        return page.developedCGImage
    }
    static func save(_ image: CGImage?, _ url: URL) {
        guard let image else { return }
        try? UIImage(cgImage: image).pngData()?.write(to: url)
    }
    /// The mean and the 99th percentile of the difference of two pictures of one size, in sRGB codes, over the pixels
    /// `takes` says (at the pixel's centre).
    static func apart(_ a: CGImage, _ b: CGImage, _ takes: (CGPoint) -> Bool) -> (mean: Double, p99: Double, n: Int, brighter: Double)? {
        guard a.width == b.width, a.height == b.height, let x = MacMaskFlatCheck.plane(a), let y = MacMaskFlatCheck.plane(b) else { return nil }
        var d: [Double] = [], up = 0.0
        for v in 0..<x.h { for u in 0..<x.w where takes(CGPoint(x: Double(u) + 0.5, y: Double(v) + 0.5)) {
            let e = y.codes[v * x.w + u] - x.codes[v * x.w + u]
            d.append(abs(e)); up = max(up, e)
        } }
        guard !d.isEmpty else { return nil }
        d.sort()
        return (d.reduce(0, +) / Double(d.count), d[Int(Double(d.count - 1) * 0.99)], d.count, up)
    }

    /// Guide and photographed-strip inventory only. Save the actual develop and export for 1:1
    /// inspection, with a known edge and unresolved gauges in the same run.
    static func guidePrints(_ m: AppServices, _ r: MacHistoryCheck.Report, out: URL, dualOnly: Bool, ilfordOnly: Bool) async {
        guard let photo = await MacHistoryCheck.photographs(m, atLeast: 1).first,
              let page = await open(m, photo.id, r, "guide") else {
            r.check(false, "guide: a photograph opens")
            return
        }
        var cases: [(String, FilmEdgeFormat)] = [("kodak_portra_400", .f135), ("fujifilm_superia_1600", .f135),
                                                ("fujifilm_npl_160", .f135), ("fujifilm_sensia_100", .f6x7)]
        for (id, look) in EdgeLook.table.sorted(by: { $0.key < $1.key }) where look.guide != nil {
            if look.prints(on: "135") { cases.append((id, .f135)) }
            if look.prints(on: "120") { cases.append((id, .f6x7)) }
        }
        if ilfordOnly {
            cases = cases.filter { EdgeLook.of($0.0).photographed }
            r.check(cases.count == 2, "ILFORD: the two documented gauges")
            cases += [("ilford_fp4_plus_125", .f6x7), ("ilford_delta_400", .f135)]
        } else if dualOnly {
            cases = cases.filter { EdgeLook.of($0.0).k120 == .fujiDual && $0.1 == .f6x7 }
            r.check(cases.count == 4, "guide: four documented double-edge layouts")
        } else {
            r.check(cases.count == 34, "guide: 30 stock/gauge pairs plus four controls")
        }
        for (id, format) in cases {
            let name = id + "-" + format.gauge
            let preview = await develops(page) { e in
                e = FrameEdit()
                e.params.load(film: id)
                e.params.grainActive = false
                e.params.glareActive = false
                e.filmEdge.active = true
                e.filmEdge.format = format
                e.filmEdge.cameraSeed = 7
                e.filmEdge.frameNumber = 12
                e.filmEdge.turn = format.defaultTurn(pictureAspect: photo.originalSize.aspect)
            }
            guard let preview, page.edit.params.filmStock == id, page.edit.filmEdge.effective,
                  page.edit.filmEdge.format == format, !page.status.busy,
                  let file = await MacMaskToolsCheck.export(m, photo.id, longEdge: max(preview.width, preview.height),
                                                            to: out.appending(path: name + "-export.png")),
                  let diff = MacMaskToolsCheck.difference(file, preview, long: 1000) else {
                r.check(false, "guide: " + name + " develops and exports")
                continue
            }
            save(preview, out.appending(path: name + "-preview.png"))
            let mean = diff.d.reduce(0, +) / Double(diff.d.count)
            let words = StockCatalog.shared.stock(id)?.edgeText(gauge: format.gauge) ?? ""
            if ilfordOnly {
                let expected = ["ilford_fp4_plus_125-135": "ILFORD FP4 PLUS",
                                "ilford_delta_400-120": "ILFORD DELTA 400 PRO"]
                r.check(words == (expected[name] ?? ""), "ILFORD: \(name) gauge-specific text")
            }
            r.note(name, ["preview": "\(preview.width)x\(preview.height)", "export": "\(file.width)x\(file.height)",
                          "edgeText": words, "mean": mean])
            r.check(mean < 0.8, "guide: \(name) preview and export (mean \(mean) of 255)")
        }
    }

    /// R-30: the film-on canvas, with a fixed leak and date. E5 below covers
    /// only the digital plate. Here every stage must move pixels on the same
    /// canvas and survive an actual PNG export. This is a surface comparison,
    /// not the engine's numerical parity test.
    static func marks(_ m: AppServices, _ r: MacHistoryCheck.Report, out: URL) async {
        guard let photo = await MacHistoryCheck.photographs(m, atLeast: 1).first,
              let page = await open(m, photo.id, r, "marks") else {
            r.check(false, "marks: a photograph opens")
            return
        }
        let base = await develops(page) { e in
            e = FrameEdit()
            e.params.grainActive = false
            e.params.glareActive = false
            e.filmEdge.active = true
            e.filmEdge.format = .f135
            e.filmEdge.cameraSeed = 7
            e.filmEdge.turn = FilmEdgeFormat.f135.defaultTurn(pictureAspect: photo.originalSize.aspect)
        }
        guard let base else { r.check(false, "marks: film edge develops"); return }
        var previous: (preview: CGImage, file: CGImage)?
        for name in ["edge", "leak", "date"] {
            let preview: CGImage?
            switch name {
            case "leak":
                preview = await develops(page) {
                    $0.leak.kind = .band
                    $0.leak.amount = 1.5
                    $0.leak.seed = 11
                }
            case "date":
                preview = await develops(page) {
                    $0.dateBack.active = true
                    $0.dateBack.style = .lcd
                    $0.dateBack.placement = .frame
                    $0.dateBack.customText = "'26 12 23"
                }
            default: preview = base
            }
            guard let preview, page.edit.appliesFilm, page.edit.filmEdge.effective, !page.status.busy,
                  let file = await MacMaskToolsCheck.export(m, photo.id, longEdge: max(preview.width, preview.height),
                                                            to: out.appending(path: name + "-export.png")),
                  let diff = MacMaskToolsCheck.difference(file, preview, long: 1000) else {
                r.check(false, "marks: " + name + " develops and exports at the canvas aspect")
                return
            }
            save(preview, out.appending(path: name + "-preview.png"))
            let mean = diff.d.reduce(0, +) / Double(diff.d.count)
            r.note(name, ["preview": "\(preview.width)x\(preview.height)", "export": "\(file.width)x\(file.height)", "mean": mean])
            r.check(mean < 0.8, "marks: \(name) preview and export (mean \(mean) of 255)")
            if let previous {
                for (old, new, surface) in [(previous.preview, preview, "preview"), (previous.file, file, "export")] {
                    let moved = MacMaskToolsCheck.difference(old, new, long: 1000)?.d.filter { $0 > 3 }.count ?? 0
                    r.check(moved > 0, "marks: \(name) changes \(moved) pixels on \(surface)")
                }
            }
            previous = (preview, file)
        }
    }

    static func prints(_ m: AppServices, _ r: MacHistoryCheck.Report, out: URL, broken: String?) async {
        let photos = await MacHistoryCheck.photographs(m, atLeast: 2)
        guard photos.count >= 2 else { r.check(false, "E: two photographs"); return }
        for (photo, format) in [(photos[0], FilmEdgeFormat.f135), (photos[1], .f6x7)] {
            let name = format == .f135 ? "135" : "6x7"
            guard let page = await open(m, photo.id, r, name) else { return }
            let film = await develops(page) { e in
                e = FrameEdit()
                e.params.grainActive = false; e.params.glareActive = false
                e.filmEdge.active = true; e.filmEdge.format = format; e.filmEdge.cameraSeed = 7
                e.filmEdge.turn = format.defaultTurn(pictureAspect: photo.originalSize.aspect)
            }
            var broke = false
            let digital = await develops(page) { e in
                e.setAppliesFilm(false)
                if broken == "edge" { e.filmEdge.active = false; broke = true }
            }
            _ = broke
            save(film, out.appending(path: "\(name)-film-on.png")); save(digital, out.appending(path: "\(name)-film-off.png"))
            guard let film, let digital, let frame = m.library.frame(photo.id) ?? page.frame,
                  let g = m.filmEdge(for: frame, edit: page.edit, forcing: true)?.geometry else { r.check(false, "E \(name): the develops land"); continue }
            r.check(!page.edit.appliesFilm && page.edit.filmEdge.active, "E1 \(name): the film edge stays on with the film off")
            r.check(film.width == digital.width && film.height == digital.height,
                    "E1 \(name): one canvas, film on and off (\(film.width)x\(film.height), \(digital.width)x\(digital.height))")
            // A canvas pixel's place on the film, mm past the gate (negative inside).
            let toFilm = g.filmToCanvas.inverted(), mm = g.canvasMM.width / Double(film.width)
            func past(_ p: CGPoint) -> Double {
                let q = CGPoint(x: p.x * mm, y: p.y * mm).applying(toFilm)
                return max(g.gateS0 - q.x, q.x - g.gateS0 - g.gateAlong, g.gateT0 - q.y, q.y - g.gateT0 - g.gateAcross)
            }
            // 0.5 mm past the gate: nearer, the film's halation and the gate's bevel carry the picture's light over its edge.
            let outside = apart(film, digital) { past($0) > 0.5 }, near = apart(film, digital) { let d = past($0); return d > 0.1 && d <= 0.5 }
            r.note("E1 \(name)", ["past": outside.map { "\($0)" } ?? "-", "near": near.map { "\($0)" } ?? "-"])
            r.check((outside?.mean ?? 99) < 0.5 && (outside?.p99 ?? 99) <= 2, "E1 \(name): past the gate the picture is the film's (\(outside.map { "\($0)" } ?? "-"))")

            // E2 · the plain film-off render of the gate's own cut.
            let cut = page.edit.pictureGeometry(source: frame.originalSize)
            let plain = await develops(page) { $0.geometry = cut; $0.filmEdge.active = false }
            save(plain, out.appending(path: "\(name)-plain.png"))
            let shape = cut.outputSize(for: CGSize(width: frame.originalSize.width, height: frame.originalSize.height))
            r.check(plain.map { abs(Double($0.width) / Double($0.height) / Double(shape.width / shape.height) - 1) < 0.01 } == true,
                    "E2 \(name): a cropped digital picture keeps its shape (\(plain?.width ?? 0)x\(plain?.height ?? 0))")
            if let plain, let a = MacMaskFlatCheck.plane(digital), let b = MacMaskFlatCheck.plane(plain) {
                let box = g.pictureBox, k = CGFloat(b.w) / box.box.width, ky = CGFloat(b.h) / box.box.height
                let t = CGAffineTransform(translationX: box.centre.x, y: box.centre.y).rotated(by: box.tilt * .pi / 180)
                    .translatedBy(x: -box.centre.x, y: -box.centre.y).inverted()
                // Means over cells of 40 x 40 places, so two scales of one picture can be held to each other.
                var cells: [Double] = [], worst = 0.0
                for cy in 0..<20 { for cx in 0..<30 {
                    var sa = 0.0, sb = 0.0, n = 0.0
                    for j in 0..<40 { for i in 0..<40 {
                        let q = CGPoint(x: box.box.minX + box.box.width * (CGFloat(cx) + (CGFloat(i) + 0.5) / 40) / 30,
                                        y: box.box.minY + box.box.height * (CGFloat(cy) + (CGFloat(j) + 0.5) / 40) / 20)
                        let u = q.applying(t.inverted())
                        let c = CGPoint(x: u.x / mm, y: u.y / mm)
                        guard past(c) < -0.7 * Double(max(box.box.width, box.box.height)) / 36,
                              let x = MacMaskFlatCheck.sample(a.codes, a.w, a.h, c.x, c.y),
                              let y = MacMaskFlatCheck.sample(b.codes, b.w, b.h, (q.x - box.box.minX) * k, (q.y - box.box.minY) * ky) else { continue }
                        sa += x; sb += y; n += 1
                    } }
                    if n > 800 { let d = abs(sa - sb) / n; cells.append(d); worst = max(worst, d) }
                } }
                let mean = cells.reduce(0, +) / Double(max(cells.count, 1))
                r.note("E2 \(name)", ["cells": cells.count, "mean": mean, "worst": worst, "plain": "\(plain.width)x\(plain.height)"])
                r.check(cells.count > 300 && mean < 0.4 && worst < 3, "E2 \(name): inside the gate it is the plain digital picture (mean \(mean), worst cell \(worst) of 255)")
            } else { r.check(false, "E2 \(name): the plain render lands") }
            // Back to the gate.
            func framed(_ e: inout FrameEdit) { e.geometry = .default; e.filmEdge.active = broken != "edge" }

            // E3 · a date in the frame (135's back; no 6x7 printed one).
            if format == .f135 {
                let dated = await develops(page) { framed(&$0); $0.dateBack.active = true; $0.dateBack.style = .lcd; $0.dateBack.placement = .frame; $0.dateBack.customText = "'26 12 23" }
                save(dated, out.appending(path: "\(name)-film-off-date.png"))
                if let dated, let all = apart(digital, dated, { _ in true }), let p = MacMaskFlatCheck.plane(dated), let q = MacMaskFlatCheck.plane(digital) {
                    let moved = zip(p.codes, q.codes).filter { abs($0 - $1) > 8 }.count
                    r.note("E3", ["all": "\(all)", "moved": moved])
                    r.check(all.brighter > 20 && moved > 50 && Double(moved) < 0.02 * Double(p.codes.count), "E3: the date prints over the digital picture, and only there (\(moved) pixels, up to +\(all.brighter))")
                } else { r.check(false, "E3: the dated develop lands") }
            }
            // E4 · a leak, with the film edge and on the bare picture.
            for edge in [true, false] {
                let bare = edge ? digital : await develops(page) { framed(&$0); $0.dateBack.active = false; $0.leak = LeakSettings(); $0.filmEdge.active = false }
                let lit = await develops(page) { framed(&$0); $0.dateBack.active = false; $0.filmEdge.active = edge && broken != "edge"; $0.leak.kind = .band; $0.leak.amount = 1.5; $0.leak.seed = 11 }
                save(lit, out.appending(path: "\(name)-film-off-leak\(edge ? "" : "-bare").png"))
                if let bare, let lit, let up = apart(bare, lit, { edge ? past($0) < -0.3 : true }), let down = apart(lit, bare, { edge ? past($0) < -0.3 : true }) {
                    r.note("E4 \(name) \(edge ? "edge" : "bare")", ["up": "\(up)", "darker": down.brighter])
                    r.check(up.brighter > 20 && down.brighter <= 2, "E4 \(name)\(edge ? "" : ", no film edge"): the leak lights the picture and darkens none of it (up to +\(up.brighter), -\(down.brighter))")
                } else { r.check(false, "E4 \(name): the leak's develops land") }
            }
            // E5 · the export is the canvas.
            _ = await develops(page) { framed(&$0); $0.leak = LeakSettings() }
            if let file = await MacMaskToolsCheck.export(m, photo.id, longEdge: max(film.width, film.height), to: out.appending(path: "\(name)-export.png")) {
                let f = MacMaskToolsCheck.difference(file, digital, long: 1000)
                let mean = f.map { $0.d.reduce(0, +) / Double($0.d.count) }
                r.note("E5 \(name)", ["file": "\(file.width)x\(file.height)", "mean": mean ?? -1])
                r.check((mean ?? 99) < 0.8, "E5 \(name): the export is the canvas (mean \(mean ?? -1) of 255)")
            } else { r.check(false, "E5 \(name): the export is written") }
        }
        #if SPK_ENGINE
        r.check(FilmPlate.drifted == 0, "E: every picture was laid in the engine's own gate, by its shape (\(FilmPlate.drifted) were not)")
        #endif
    }
}
#endif
