//  MacLUTCheck.swift — the managed LUTs on every surface that shows the frame, in the running app (DESIGN 2.5.0 §7;
//  PRD edit-export's Acceptance, RFC edit-presets-and-luts' Verification; traps 33, 34).
//
//      CFFIXED_USER_HOME=<scratch> SpektraLab --library real --defaults-suite <name> --import DIR --lut-check --out DIR
//                                                                                    (tools/lut_check.sh)
//
//  One photograph, opened as a page takes it. Every act is the one the tool and the manager call (`LUTLibrary`,
//  `OpenFrameSession.chooseLUT`), driven from inside the app (the screen may be at the login window):
//
//    L1 import: three tables and a 1D file and a second file of one of the tables — two refusals in the design's words;
//    L2 for R and B swapped (sRGB) and saturation halved (Rec. 709, 60 %): **the export's pixels are the table's own
//       arithmetic** (a 16-bit Display P3 TIFF with the LUT against the step in Swift on the same TIFF without it, code
//       by code), and the page (`Layer2Live.shown`) and a tile's copy (`Layer2Copies.served`) against that export
//       (16 × 16 block means, ≤ 3 sRGB codes, as MacFinishedLayersCheck's bar), with the LUT's own move many times that;
//    L3 one step of Undo for the choice and one for the intensity, named *LUT: …*; Undo takes each back;
//    L4 the asset removed: the page and the export the picture without it, the reference missing by its name and kept
//       in the edit, nothing for Layer 2 to do; the table imported again: the page draws it again;
//    L9 an export's summary of each file as it was made: a LUT removed after its batch leaves "had its LUT", a batch made
//       while it was missing says so even once it is back; Remove refused while an export runs, and says why;
//    L8 a launch before the LUTs are read: the reference not known yet (never missing), the edited copy kept on disk and
//       not made again;
//    L5 Enable HDR on: the page and the export without the LUT; off, with it;
//    L6 off and 0 %: the page is the develop to the block.
//
//  Writes `<out>/lut-check.json` and the pictures; exit 0 when every step is as it should be. Not in a release build.

#if DEBUG && SPK_ENGINE
import CoreGraphics
import Foundation
import ImageIO
import UIKit

@MainActor
enum MacLUTCheck {
    private struct Step: Encodable { var name: String; var ok: Bool; var detail: String; var seconds: Double }

    static func run(_ model: AppServices, arguments: [String] = CommandLine.arguments) {
        guard arguments.contains("--lut-check") else { return }
        guard let i = arguments.firstIndex(of: "--out"), i + 1 < arguments.count, arguments[i + 1].hasPrefix("/") else {
            print("lut-check: FAIL --lut-check takes --out and an absolute folder"); exit(2)
        }
        let out = URL(fileURLWithPath: arguments[i + 1], isDirectory: true)
        // `--lut-check-break export`: the export drops the LUT (its arithmetic step must go red: `--self-test`).
        if let b = arguments.firstIndex(of: "--lut-check-break"), b + 1 < arguments.count {
            switch arguments[b + 1] {
            case "export": Layer2LUT.brokenExport = true
            case "zoom": Layer2LUT.brokenZoom = true                // the zoom's detail without the LUT
            case "import": Layer2LUT.brokenImportGuard = true       // an import's LUT on a frame no longer shown
            // 2026-11-25's defects put back: no state for a library not read yet (L8); a missing LUT's reference something
            // for Layer 2 to do (L4); the export summary read from the library as it is now, and Remove under an export (L9).
            case "loading": LUTRegistry.brokenLoading = true
            case "neutral": _ = LUTRegistry.shared; LUTReference.availability = { _ in .present }
            case "summary": MacExportRun.brokenSummary = true; LUTLibrary.shared.removeRefusal = nil
            default: break
            }
        }
        Task { await walk(model, out: out) }
    }

    static let swap = CubeLUT.made(size: 33) { SIMD3($0.z, $0.y, $0.x) }
    static let halfSat = CubeLUT.made(size: 17) { c in
        let l = (c * SIMD3(0.2126, 0.7152, 0.0722)).sum(); return SIMD3(repeating: l) + (c - SIMD3(repeating: l)) * 0.5
    }

    private static func walk(_ model: AppServices, out: URL) async {
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var steps: [Step] = []
        var clock = Date()
        func step(_ name: String, _ ok: Bool, _ detail: String) {
            steps.append(Step(name: name, ok: ok, detail: detail, seconds: Date().timeIntervalSince(clock)))
            print("lut-check: \(ok ? "ok  " : "FAIL") \(name) -- \(detail)")
            clock = Date()
        }
        defer {
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try? enc.encode(steps).write(to: out.appendingPathComponent("lut-check.json"))
            print("lut-check: done, \(steps.filter(\.ok).count) of \(steps.count) as they should be")
            exit(steps.allSatisfy(\.ok) && !steps.isEmpty ? 0 : 1)
        }
        let luts = LUTLibrary.shared
        for _ in 0..<100 where !luts.loaded { try? await Task.sleep(for: .milliseconds(50)) }
        guard let photo = await settled(model) else { return step("a photograph", false, "the library has none developed") }
        let id = photo.id
        // The page as a person opens it, on Edit, with the LUT's section open: what the captures show.
        MacDevelopCarry.shared.frames = [id]
        model.router.dismissCover()
        MacEditPresetsCheck.dismissAll()
        model.router.toDevelop(id)
        for _ in 0..<300 where model.openSession(id) == nil { try? await Task.sleep(for: .milliseconds(100)) }
        guard let session = model.openSession(id) else { return step("the page opens", false, "no page for the photograph") }
        session.show(.edit)
        session.pageNavigation.open(.lut)          // the column opens the section and scrolls to it
        guard await developed(session) else { return step("the page developed", false, "no develop landed") }
        if CommandLine.arguments.contains("--print-strip-check") {
            session.change { edit in
                edit.setAppliesFilm(true)
                edit.hdr = false
                edit.frameSeed = 3107
                edit.params.glareActive = false
                edit.params.printBrightnessStops = 0
            }
            for _ in 0..<300 where session.historyLoading { try? await Task.sleep(for: .milliseconds(100)) }
            guard let strip = PrintStrip(session: session) else { return step("eligible negative", false, "") }
            let before = session.historyShape.cursorSeq
            let region = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
            var samples: [[UInt16]] = []
            let papers = Array(strip.papers.prefix(3))
            let choices = strip.brightness + papers.map(PrintStrip.Choice.paper)
            for choice in choices {
                guard let image = await strip.render(choice, model: model, edge: 900),
                      let crop = PrintStrip.crop(image, to: region), let values = codes(crop)
                else { return step("test print", false, "\(choice)") }
                samples.append(values)
            }
            step("five brightnesses and three papers", samples.count == 8, "\(samples.count)")
            step("cancel does not touch edit or history", session.edit == strip.edit && session.historyShape.cursorSeq == before, "")
            step("outside -3...3 unavailable", strip.candidate(.brightness(-3.01)) == nil && strip.candidate(.brightness(3.01)) == nil, "")
            step("adopt exactly one step", strip.apply(choices[0], to: session) && session.historyShape.cursorSeq == before + 1, "")
            step("stale strip cannot overwrite a newer edit", !strip.apply(choices[1], to: session), "")
            step("undo restores the prior edit", session.undo() && session.edit == strip.edit, "")
            guard let open = PrintStrip(session: session) else { return step("reopen print strip", false, "") }
            let original = session.edit
            let cursor = session.historyShape.cursorSeq
            let facts = RawExposureFacts(sourcePath: photo.developSource?.path ?? "", treatment: original.decode.rawExposureTreatment,
                                         decoderVersion: "check", baselineExposureEV: 0, initialExposureEV: 0,
                                         initialShadowBias: 0, appliedExposureEV: 0, appliedShadowBias: 0)
            session.readRawExposure(facts)
            step("decode provenance arrived with no history step", session.edit.rawExposureFacts == facts
                 && session.historyShape.cursorSeq == cursor && session.edit != original, "")
            guard let changedPaper = papers.first(where: { $0 != original.params.printStock }) else {
                return step("a second compatible paper", false, "")
            }
            let accepted = open.apply(.paper(changedPaper), to: session)
            step("paper still applies after decode readback", accepted && session.edit.params.printStock == changedPaper
                 && session.edit.rawExposureFacts == facts && session.historyShape.cursorSeq == cursor + 1, "")
            if accepted {
                step("paper change makes the old strip stale", !open.apply(choices[0], to: session), "")
                step("paper undo restores the original paper", session.undo()
                     && session.edit.params.printStock == original.params.printStock, "")
            }
            guard let camera = PrintStrip(session: session) else { return step("open before white balance", false, "") }
            let kelvin = session.edit.decode.temperature + 25
            let tint = session.edit.decode.tint + 1
            let position = session.historyShape.cursorSeq
            session.readAsShot(kelvin, tint)
            step("As Shot readback preserves the strip and no-op has no history step",
                 session.edit.decode.temperature == kelvin && session.edit.decode.tint == tint
                 && camera.apply(camera.brightness[2], to: session) && session.historyShape.cursorSeq == position, "")
            session.change { $0.decode.tintAsShotOverride = false }
            step("manual tint stops an older strip", !camera.apply(choices[0], to: session), "")
            _ = session.undo()
            for (i, choice) in choices.enumerated() {
                session.change { edit in
                    edit = strip.edit
                    if i < 5 { edit.params.printBrightnessStops = Double(i - 2) / 3 }
                    else { edit.params.printStock = papers[i - 5] }
                }
                guard let image = await exported(model, id, 900, out.appendingPathComponent("individual-\(i).tif")),
                      let crop = image.cropping(to: CGRect(x: 0.25 * Double(image.width), y: 0.25 * Double(image.height),
                                                          width: Double(image.width) / 2, height: Double(image.height) / 2).integral),
                      let values = codes(crop) else { return step("standalone file", false, "\(i)") }
                step("print \(i) matches independent TIFF", values == samples[i], "\(choice), \(values.count) codes")
            }
            // A queued frame is read when its turn comes. Try adopting before the worker gets that turn.
            guard let queued = PrintStrip(session: session) else { return step("strip before export", false, "") }
            let saved = session.edit
            let history = session.historyShape.cursorSeq
            let recipe = ExportRecipe(format: .tiff, size: .longEdge(900), colour: .displayP3, destination: .files)
            model.exporter.start([id], recipe: recipe)
            let held = model.exporter.isExporting && session.exportHolds()
            let adopted = queued.apply(queued.brightness[3], to: session)
            step("queued export protects the edit and history", held && !adopted && session.edit == saved
                 && session.historyShape.cursorSeq == history, "held \(held), adopted \(adopted)")
            model.exporter.stop()
            model.exporter.clear()
            step("same strip works after export stops", !session.exportHolds()
                 && queued.apply(queued.brightness[3], to: session) && session.historyShape.cursorSeq == history + 1, "")
            for direction in [-1, 1] {
                session.change { $0.params.printBrightnessStops = 2 * Double(direction) }
                var reached = true
                for _ in 0..<3 {
                    guard let row = PrintStrip(session: session), row.apply(row.brightness[2 + direction], to: session)
                    else { reached = false; break }
                }
                let limit = session.edit.params.printBrightnessStops
                step("three thirds reach the signed brightness limit", reached && limit == 3 * Double(direction), "got \(limit)")
                session.change { $0.params.printBrightnessStops = 2.7 * Double(direction) }
                guard let edge = PrintStrip(session: session) else { return step("strip near limit", false, "") }
                step("a real overrun stays unavailable", edge.candidate(edge.brightness[2 + direction]) == nil
                     && edge.candidate(edge.brightness[2]) == session.edit, "direction \(direction)")
            }
            return
        }
        // Glare is the engine's one unseeded stage (trap 1): every export is a render of its own, and with glare on two
        // renders of one edit differ by up to 0.04 — more than a code-by-code comparison can see past. Off, they are
        // the same picture to the bit, so the LUT's export is held to its arithmetic on the export without it.
        let stamp = session.developed?.stamp
        session.change { $0.params.glareActive = false }
        for _ in 0..<600 where session.developed?.stamp == stamp { try? await Task.sleep(for: .milliseconds(100)) }
        guard await developed(session), let base = session.developedCGImage else { return step("the page developed", false, "no develop landed") }
        step("a photograph", true, "\(photo.fileName), develop \(base.width) x \(base.height), LUTs kept in \(luts.folder.path)")

        // L1 · import.
        let files = out.appendingPathComponent("cubes", isDirectory: true)
        try? FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        func cube(_ t: CubeLUT, _ name: String) -> URL {
            let u = files.appendingPathComponent(name); try? CubeParser.text(t, title: name).write(to: u, atomically: true, encoding: .utf8); return u
        }
        let bad = files.appendingPathComponent("shaper.cube")
        try? "LUT_1D_SIZE 2\n0 0 0\n1 1 1\n".write(to: bad, atomically: true, encoding: .utf8)
        let outcome = await luts.importFiles([cube(swap, "Swap RB.cube"), cube(halfSat, "Half saturation.cube"),
                                              cube(CubeLUT.identity(size: 33), "Identity.cube"), bad, cube(swap, "swap again.cube")], encoding: .srgb)
        let lines = outcome.map { $0.file + ": " + $0.line }
        step("L1 import: three LUTs, a 1D file and a duplicate refused", luts.assets.count == 3 && outcome[3].line == "Not a 3D LUT"
             && outcome[4].line == "Already imported as “Swap RB”", lines.joined(separator: " · "))
        guard let swapA = luts.asset(swap.id), let halfA = luts.asset(halfSat.id) else { return }
        await luts.setEncoding(halfA.id, .rec709)

        let edge = min(1600, max(base.width, base.height))
        session.layer2.display(maxPixel: edge)
        defer { session.layer2.display(maxPixel: nil) }
        guard let plain = await exported(model, id, edge, out.appendingPathComponent("plain.tif")) else {
            return step("an export without a LUT", false, "the export did not land")
        }
        let plainPage = await page(session, want: nil) ?? base
        // The reference for the arithmetic: the identity LUT's export. An edit with nothing in Layer 2 is exported by the
        // plain transform, whose gamut compression is not the page's (`Layer2Export`'s header), so the export through
        // Layer 2 with the identity is the picture the LUT's arithmetic starts from — and it must be the plain one's
        // to the block, which says the identity is the identity in a file too.
        guard let identity = luts.asset(CubeLUT.identity(size: 33).id) else { return step("the identity", false, "not imported") }
        session.chooseLUT(identity)
        guard let reference = await exported(model, id, edge, out.appendingPathComponent("identity.tif")) else {
            return step("the identity's export", false, "the export did not land")
        }
        let id0 = difference(reference, plain)
        step("the identity LUT's export is the export without one", id0.mean <= 0.5, String(format: "mean %.2f, worst %.2f sRGB codes", id0.mean, id0.worst))
        session.chooseLUT(nil)

        // L2 · each table on the page, a tile's copy and the export, the export by the table's own arithmetic.
        for (asset, table, intensity, e) in [(swapA, swap, 100.0, LUTEncoding.srgb), (halfA, halfSat, 60.0, .rec709)] {
            session.chooseLUT(asset)
            if intensity != 100 { session.changeEdit { $0.lut?.intensity = intensity } }
            let want = session.edit.adjustments.lut
            guard let shown = await page(session, want: want) else { step("L2 \(asset.name): the page", false, "no picture with the LUT"); continue }
            write(shown, out.appendingPathComponent(asset.name + "-page.png"))
            guard let file = await exported(model, id, edge, out.appendingPathComponent(asset.name + "-export.tif")) else {
                step("L2 \(asset.name): the export", false, "the export did not land"); continue
            }
            let u = Layer2LUT.uniforms(size: table.size, domainMin: table.domainMin, domainMax: table.domainMax, encoding: e, intensity: intensity / 100)
            let arithmetic = codes(reference)
            if let a = arithmetic, let b = codes(file), a.count == b.count {
                var worst = 0, sum = 0.0
                for i in stride(from: 0, to: a.count, by: 4) {
                    let c = SIMD3<Float>(Float(a[i]), Float(a[i + 1]), Float(a[i + 2])) / 65535
                    let o = Layer2LUT.apply(c, table: table, u)
                    for k in 0..<3 {
                        let w = Int((min(max(o[k], 0), 1) * 65535).rounded())
                        let d = abs(w - Int(b[i + k])); worst = max(worst, d); sum += Double(d)
                    }
                }
                let mean = sum / Double(a.count / 4 * 3)
                step("L2 \(asset.name) (\(e.title), \(Int(intensity)) %): the export's pixels are the table's own arithmetic",
                     worst <= 4 && mean < 0.5, String(format: "worst %d of 65,535, mean %.3f codes, %d pixels", worst, mean, a.count / 4))
            } else { step("L2 \(asset.name): the export's pixels", false, "the two TIFFs could not be read at one size") }
            let moved = difference(shown, plainPage).mean
            let pe = difference(shown, file)
            step("L2 \(asset.name): the page against the export", pe.mean <= 3 && moved > max(1.5, 5 * pe.mean),
                 String(format: "mean %.2f, worst %.2f sRGB codes (bar 3); the LUT moves the page %.2f", pe.mean, pe.worst, moved))
            await capture(session, "lut-tool-\(asset.name)")
            if let copy = await tile(model, id) {
                write(copy, out.appendingPathComponent(asset.name + "-tile.png"))
                let ce = difference(copy, file)
                step("L2 \(asset.name): a tile's copy against the export", ce.mean <= 3, String(format: "mean %.2f, worst %.2f", ce.mean, ce.worst))
            } else { step("L2 \(asset.name): a tile's copy", false, "no copy with the LUT (\(Layer2Copies.shared.copies[id]?.key ?? "none"))") }
            // The zoom: the full render's detail of the whole finished picture, at the page's pixels — the surface a
            // person sees past the preview's size (2.5.0 hardening: it had no LUT step, MacFinishedLayersCheck's pattern).
            let full = session.fullView
            full.want()
            for _ in 0..<1800 where full.state != .ready && full.state != .failed && full.state != .off { try? await Task.sleep(for: .milliseconds(100)) }
            if full.state == .ready {
                full.show(FullView.Ask(rect: CGRect(x: 0, y: 0, width: 1, height: 1), pixels: PixelSize(width: base.width, height: base.height),
                                       adjustments: session.edit.adjustments))
                var detail: CGImage?
                for _ in 0..<300 {
                    if let d = full.detail, d.adjustments == session.edit.adjustments { detail = d.image; break }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                if let detail {
                    write(detail, out.appendingPathComponent(asset.name + "-zoom.png"))
                    let ze = difference(detail, file)
                    step("L2 \(asset.name): the zoom's detail against the export", ze.mean <= 3,
                         String(format: "mean %.2f, worst %.2f sRGB codes (bar 3); detail %dx%d", ze.mean, ze.worst, detail.width, detail.height))
                } else { step("L2 \(asset.name): the zoom's detail", false, "no detail of this edit") }
                full.unwant()
            } else { step("L2 \(asset.name): the zoom's detail", false, "the full render is \(full.state)") }
        }

        // L3 · history: one step each, named, and Undo.
        let before = await MacEditPresetsCheck.steps(model, id).count
        session.chooseLUT(swapA)
        session.beganEdit()
        for v in stride(from: 90.0, through: 40, by: -10) { session.moveEdit { $0.lut?.intensity = v } }
        session.endedEdit()
        let after = await MacEditPresetsCheck.steps(model, id)
        let labels = after.suffix(max(0, after.count - before)).map(\.label.text)
        step("L3 a choice and an intensity's drag: two steps of Undo, named", after.count - before == 2 && labels.allSatisfy { $0.hasPrefix("LUT") },
             "\(labels)")
        session.undo()
        let undone = session.edit.adjustments.lut?.intensity == 60 && session.edit.adjustments.lut?.id == swap.id   // the drag undone; the choice kept the intensity it found
        session.undo()
        step("L3 Undo takes each back", undone && session.edit.adjustments.lut?.id == halfSat.id, "after two: \(session.edit.adjustments.lut.map { $0.name + " \($0.intensity)" } ?? "none")")
        session.chooseLUT(swapA)

        // L4 · missing, then healed.
        let withLUT = await page(session, want: session.edit.adjustments.lut)
        await luts.remove(swapA.id)
        let missing = luts.state(of: session.edit.adjustments.lut)
        // A missing table's reference is nothing for Layer 2 to do (`LUTReference.draws`), and stays in the edit.
        let neutral = !session.edit.editPassActs && !session.edit.drawnAdjustments.isActive && session.edit.adjustments.lut?.id == swapA.id
        step("L4 a missing LUT's reference: Layer 2 has nothing to do, the reference is kept in the edit",
             neutral, "Edit's pass acts \(session.edit.editPassActs), the reference \(session.edit.adjustments.lut?.name ?? "gone")")
        let drawnWithout = await page(session, want: nil, settle: 1.5)
        let without = drawnWithout.map { difference($0, plainPage).mean } ?? 255
        let fileWithout = await exported(model, id, edge, out.appendingPathComponent("missing-export.tif"))
        await capture(session, "lut-tool-missing")
        let toolSaid = LUTToolShown.last?.missing
        step("L4 the tool says Missing: name", toolSaid == "Swap RB", "the tool drew missing: \(toolSaid ?? "nothing")")
        step("L4 removed: missing by its name, the page and the export drawn without it",
             missing == .missing(name: "Swap RB") && without <= 1.5 && (fileWithout.map { difference($0, plain).mean } ?? 255) <= 1.5,
             String(format: "state %@; page vs no LUT %.2f; export vs no LUT %.2f", "\(missing)", without, fileWithout.map { difference($0, plain).mean } ?? 255))
        _ = await luts.importFiles([files.appendingPathComponent("swap again.cube")], encoding: .srgb)
        let healed = await page(session, want: session.edit.adjustments.lut, settle: 1.5)
        step("L4 imported again (another file of the table): the page draws it again",
             luts.state(of: session.edit.adjustments.lut) != missing && healed.map { a in withLUT.map { difference(a, $0).mean <= 1.5 } ?? false } ?? false,
             "state \(luts.state(of: session.edit.adjustments.lut))")

        // L9 · an export's summary is of each file as it was made, and Remove waits for the export (2026-11-25's review).
        let l9 = out.appendingPathComponent("l9", isDirectory: true)
        try? FileManager.default.removeItem(at: l9)
        try? FileManager.default.createDirectory(at: l9, withIntermediateDirectories: true)
        let r9 = ExportRecipe(format: .jpeg, size: .longEdge(800), colour: .sRGB, destination: .files)
        func batch9() async -> Bool {
            for _ in 0..<600 where model.exporter.isExporting || MacExportRun.shared.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
            MacExportRun.shared.reset(); model.exporter.clear()
            let begun = MacExportRun.shared.start([id], recipe: r9, folder: l9, exporter: model.exporter)
            return begun
        }
        func ended9() async { for _ in 0..<1800 where MacExportRun.shared.isRunning { try? await Task.sleep(for: .milliseconds(100)) } }
        let begun9 = await batch9()
        let refused9 = await luts.remove(swapA.id)
        let why9 = luts.error
        step("L9 Remove is refused while an export runs, and says why",
             begun9 && !refused9 && luts.present.contains(swapA.id) && why9 != nil,
             "export begun \(begun9); removed \(refused9); \(why9 ?? "no line")")
        await ended9()
        let lineWith = MacExportRun.shared.missingLUTLine(model.library)
        luts.error = nil
        await luts.remove(swapA.id)
        let lineAfterRemove = MacExportRun.shared.missingLUTLine(model.library)
        step("L9 a LUT removed after its batch: the batch's summary still says it had its LUT",
             MacExportRun.shared.saved == 1 && lineWith == nil && lineAfterRemove == nil && !luts.present.contains(swapA.id),
             "saved \(MacExportRun.shared.saved); the line before \(lineWith ?? "none"), after the removal \(lineAfterRemove ?? "none")")
        _ = await batch9()
        await ended9()
        let lineMissing = MacExportRun.shared.missingLUTLine(model.library)
        _ = await luts.importFiles([files.appendingPathComponent("swap again.cube")], encoding: .srgb)
        let lineHealed = MacExportRun.shared.missingLUTLine(model.library)
        step("L9 a batch made while it is missing says so, and still does once it is back",
             lineMissing != nil && lineMissing == lineHealed, "\(lineMissing ?? "no line") / \(lineHealed ?? "no line")")
        MacExportRun.shared.reset(); model.exporter.clear()

        // L8 · a launch before the LUTs are read: nothing reads missing, and the edited copy is kept, not made again.
        _ = await page(session, want: session.edit.adjustments.lut, settle: 1)
        if let copied = await tile(model, id), let before = Layer2Copies.shared.copies[id] {
            _ = copied
            let made0 = Layer2Copies.shared.made
            let ref = session.edit.adjustments.lut
            luts.beginLoadingForCheck()
            let state = luts.state(of: ref)
            let notMissing = !luts.isMissing(ref) && session.edit.editPassActs
            Layer2Copies.shared.watchAgain()
            try? await Task.sleep(for: .seconds(1.5))
            let kept = FileManager.default.fileExists(atPath: ImportService.previews.appendingPathComponent(before.name).path)
            await luts.load()
            try? await Task.sleep(for: .seconds(1.5))
            Layer2Copies.shared.reconcileSoon(after: 0)
            try? await Task.sleep(for: .seconds(2))
            let after = Layer2Copies.shared.copies[id]
            step("L8 a launch before the LUTs are read: nothing missing, the edited copy kept and not made again",
                 state == .loading(name: ref?.name ?? "") && notMissing && kept && Layer2Copies.shared.made == made0 && after?.name == before.name,
                 "state \(state); taken for missing \(!notMissing); the copy on disk while loading \(kept); copies made \(Layer2Copies.shared.made - made0); the same copy \(after?.name == before.name)")
        } else { step("L8 a launch before the LUTs are read", false, "no edited copy with the LUT to begin with") }

        // L5 · HDR: not applied to an HDR picture.
        session.change { $0.hdr = true }
        let hdrPage = await page(session, want: nil, settle: 1.5)
        let hdrFile = await exported(model, id, edge, out.appendingPathComponent("hdr-export.tif"))
        await capture(session, "lut-tool-hdr")
        step("L5 the tool says it is not applied to an HDR picture", LUTToolShown.last?.hdrLine == true, "\(String(describing: LUTToolShown.last))")
        step("L5 Enable HDR on: the page and the export without the LUT (\(session.edit.holdsLUTForHDR))",
             session.edit.holdsLUTForHDR && (hdrPage.map { difference($0, plainPage).mean } ?? 255) <= 1.5
             && (hdrFile.map { difference($0, plain).mean } ?? 255) <= 1.5,
             String(format: "page %.2f, export %.2f from the picture without it", hdrPage.map { difference($0, plainPage).mean } ?? 255,
                    hdrFile.map { difference($0, plain).mean } ?? 255))
        session.change { $0.hdr = false }

        // L6 · off and 0 %: nothing drawn.
        session.switchLUT(false)
        let offPage = await page(session, want: nil, settle: 1.5)
        session.switchLUT(true)
        session.changeEdit { $0.lut?.intensity = 0 }
        let zeroPage = await page(session, want: nil, settle: 1.5)
        step("L6 off, and 0 %: the develop as it is", (offPage.map { difference($0, plainPage).mean } ?? 255) <= 1.5
             && (zeroPage.map { difference($0, plainPage).mean } ?? 255) <= 1.5 && session.edit.adjustments.lut != nil,
             "the choice kept: \(session.edit.adjustments.lut?.name ?? "none")")
        // The manager: the Edit Combinations sheet on its LUTs side, from the tool's Manage LUTs….
        NotificationCenter.default.post(name: LUTToolShown.manage, object: nil)
        try? await Task.sleep(for: .seconds(1.5))
        await capture(session, "lut-manager")
        MacEditPresetsCheck.dismissAll()
        session.change { $0 = .default }

        // L7 · an import's LUT chosen only where the page still shows the frame it was asked on (`chooseImported`): the
        // import runs behind a sheet and a panel, and a person may have gone to another frame meanwhile.
        let positive = session.chooseImported(halfA, askedOn: id, shownBy: model)
        let chosenHere = session.edit.adjustments.lut?.id == halfA.id
        session.change { $0 = .default }
        guard let other = model.library.frames.first(where: { !$0.isComposite && !$0.isDemo && $0.id != id }) else {
            return step("L7 an import after the page moved on", false, "a second photograph")
        }
        model.router.toDevelop(other.id)
        for _ in 0..<300 where model.openSession(other.id) == nil || model.openSession(id) != nil { try? await Task.sleep(for: .milliseconds(100)) }
        let moved = model.openSession(other.id) != nil && model.openSession(id) == nil
        let late = session.chooseImported(halfA, askedOn: id, shownBy: model)
        try? await Task.sleep(for: .milliseconds(300))
        let left = model.library.frame(id)?.edit.adjustments.lut
        step("L7 an import that lands after the page moved to another frame chooses nothing there",
             positive == .chosen && chosenHere && moved && late == .notShown && left == nil,
             "on its page: \(positive); the page moved on: \(moved); late: \(late); the first frame's LUT \(left?.name ?? "none")")
    }

    // MARK: helpers

    /// The window drawn as it is now (`--capture-window`), after the page has had a moment.
    private static func capture(_ session: OpenFrameSession, _ name: String) async {
        session.pageNavigation.open(.lut)
        try? await Task.sleep(for: .seconds(1))
        for w in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap(\.windows) where !w.isHidden {
            w.setNeedsLayout(); w.layoutIfNeeded()
        }
        try? await Task.sleep(for: .milliseconds(300))
        MacWindowCapture.capture(named: name)
    }

    /// The page's picture once it is the edit's: with `want` drawn (nil: no LUT drawn, the layer neutral or the LUT held).
    private static func page(_ session: OpenFrameSession, want: LUTReference?, settle: Double = 0.8) async -> CGImage? {
        let live = session.layer2
        for _ in 0..<200 {
            try? await Task.sleep(for: .milliseconds(100))
            if want == nil, !live.isActive { return session.developedCGImage }
            if let s = live.shown, live.shownAdjustments?.lut == session.edit.drawnAdjustments.lut { _ = s; break }
        }
        try? await Task.sleep(for: .seconds(settle))
        if want == nil, !live.isActive { return session.developedCGImage }
        return live.shown
    }

    private static func tile(_ model: AppServices, _ id: LibraryFrame.ID) async -> CGImage? {
        let keptBefore = model.library.frame(id)?.developed?.stamp
        model.develop(id)
        for _ in 0..<1200 {
            if let f = model.library.frame(id), !f.develop.isBusy, f.developed != nil, f.developed?.stamp != keptBefore || f.develop == .developed,
               model.scheduler.snapshots.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        Layer2Copies.shared.reconcileSoon(after: 0)
        let word = LUTRegistry.shared.word(model.library.frame(id)?.edit.drawnAdjustments.lut) ?? "-"
        for _ in 0..<1200 {
            if let f = model.library.frame(id), let c = Layer2Copies.shared.copies[id], c.key.contains(word), let ref = Layer2Copies.shared.served(f),
               let url = ref.fileURL, let src = CGImageSourceCreateWithURL(url as CFURL, nil),
               let image = CGImageSourceCreateImageAtIndex(src, 0, nil) { return image }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    private static func settled(_ model: AppServices) async -> LibraryFrame? {
        for _ in 0..<900 {
            let photos = model.library.frames.filter { !$0.isComposite && !$0.isDemo }
            if let p = photos.first, photos.allSatisfy({ !$0.develop.isBusy }), model.scheduler.snapshots.isEmpty { return p }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return nil
    }

    private static func developed(_ session: OpenFrameSession) async -> Bool {
        for _ in 0..<900 {
            if session.developed != nil, session.developedCGImage != nil { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// A 16-bit Display P3 TIFF at `edge`, through `ExportService`, copied to `file`.
    private static func exported(_ model: AppServices, _ id: LibraryFrame.ID, _ edge: Int, _ file: URL) async -> CGImage? {
        for _ in 0..<600 where model.exporter.isExporting { try? await Task.sleep(for: .milliseconds(100)) }
        var recipe = ExportRecipe()
        recipe.format = .tiff
        recipe.colour = .displayP3
        recipe.size = .longEdge(edge)
        model.exporter.start([id], recipe: recipe)
        for _ in 0..<1800 {
            if let b = model.exporter.batch, b.finished { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let url = model.exporter.batch?.files.first else { return nil }
        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  CGImageSourceCopyPropertiesAtIndex(source, 0, nil) != nil else {
                print("lut-check: cannot read the export before copying \(file.lastPathComponent)")
                return nil
            }
            try fm.copyItem(at: url, to: file)
            guard fm.contentsEqual(atPath: url.path, andPath: file.path) else {
                print("lut-check: copied bytes differ for \(file.lastPathComponent)")
                return nil
            }
        } catch {
            print("lut-check: copying \(file.lastPathComponent) failed: \(error)")
            return nil
        }
        // Read from the copy, decoded now: the batch's own file goes with the next batch, and an image over it would
        // decode lazily from a file that is no longer there.
        guard let src = CGImageSourceCreateWithURL(file as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
        return image
    }

    /// A picture's RGBA codes, 16 bits, Display P3 (a Display P3 TIFF is read with no conversion).
    private static func codes(_ image: CGImage) -> [UInt16]? {
        let w = image.width, h = image.height
        var px = [UInt16](repeating: 0, count: w * h * 4)
        guard let space = CGColorSpace(name: CGColorSpace.displayP3),
              let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 16, bytesPerRow: w * 8, space: space,
                                  bitmapInfo: CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return px
    }

    /// Two pictures as 16 × 16 block means in sRGB codes: the mean difference, and the worst block's.
    private static func difference(_ a: CGImage, _ b: CGImage) -> (mean: Double, worst: Double) {
        guard let x = blocks(a), let y = blocks(b) else { return (255, 255) }
        var sum = 0.0, worst = 0.0
        for i in 0..<(x.count / 3) {
            let d = (abs(x[3 * i] - y[3 * i]) + abs(x[3 * i + 1] - y[3 * i + 1]) + abs(x[3 * i + 2] - y[3 * i + 2])) / 3
            sum += d; worst = max(worst, d)
        }
        return (sum / Double(x.count / 3), worst)
    }

    private static func blocks(_ image: CGImage, side: Int = 16) -> [Double]? {
        var px = [UInt8](repeating: 0, count: side * side * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: &px, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        var out: [Double] = []
        for i in 0..<(side * side) { out.append(Double(px[4 * i])); out.append(Double(px[4 * i + 1])); out.append(Double(px[4 * i + 2])) }
        return out
    }

    private static func write(_ image: CGImage, _ url: URL) { try? UIImage(cgImage: image).pngData()?.write(to: url) }
}
#endif
