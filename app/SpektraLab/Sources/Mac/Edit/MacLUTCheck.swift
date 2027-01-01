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
        if CommandLine.arguments.contains("--strict-lut-check") {
            await strictBatch(model, out: out, step: step)
            return
        }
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
        // Glare is the engine's one unseeded stage (trap 1): every export is a render of its own, and with glare on two
        // renders of one edit differ by up to 0.04 — more than a code-by-code comparison can see past. Off, they are
        // the same picture to the bit, so the LUT's export is held to its arithmetic on the export without it.
        let stamp = session.developed?.stamp
        session.change { $0.params.glareActive = false }
        for _ in 0..<600 where session.developed?.stamp == stamp { try? await Task.sleep(for: .milliseconds(100)) }
        guard await developed(session), let base = session.developedCGImage else { return step("the page developed", false, "no develop landed") }
        step("a photograph", true, "\(photo.fileName), develop \(base.width) x \(base.height), LUTs kept in \(luts.folder.path)")

        await capture(session, "lut-empty")
        step("L0 visible by default, empty library", FeatureFlags.luts && AdjustTool.lut.isOffered &&
             LUTToolShown.last != nil && luts.loaded && luts.assets.isEmpty, "no interface override")
        // L1 · import.
        let files = out.appendingPathComponent("cubes", isDirectory: true)
        try? FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        func cube(_ t: CubeLUT, _ name: String) -> URL {
            let u = files.appendingPathComponent(name); try? CubeParser.text(t, title: name).write(to: u, atomically: true, encoding: .utf8); return u
        }
        if CommandLine.arguments.contains("--lut-empty-import") {
            // Only Finder is stubbed. An empty tool goes directly to the file picker.
            let before = session.edit
            func request(_ files: [URL]?) {
                LUTImportPanel.debugAnswer = .some(files)
                NotificationCenter.default.post(name: LUTToolShown.browse, object: "import")
            }
            request(nil)
            try? await Task.sleep(for: .milliseconds(500))
            step("Empty picker cancel", LUTImportPanel.debugAnswer == nil && luts.assets.isEmpty &&
                 session.edit == before && model.router.cover == nil, "no sheet or added table")
            request([cube(swap, "Swap RB.cube")])
            for _ in 0..<60 where luts.assets.isEmpty || luts.importing {
                try? await Task.sleep(for: .milliseconds(50))
            }
            await capture(session, "lut-first-import")
            step("Empty picker opens Finder once", LUTImportPanel.debugAnswer == nil &&
                 model.router.cover == nil && luts.asset(swap.id)?.encoding == .srgb &&
                 LUTToolShown.choiceRows == [swap.id] && session.edit == before, "one tile, no automatic edit")
            NotificationCenter.default.post(name: LUTToolShown.browse, object: "settings")
            await capture(session, "lut-first-settings")
            step("Browser opens management in Settings", model.router.cover != nil && MacSettingsCheck.section == .luts &&
                 LUTToolShown.managerRows == [swap.id] && session.edit == before, "same library, no edits")
            return
        }
        if CommandLine.arguments.contains("--lut-installed-looks") {
            // Opt-in only. The runner uses a copy of the app, its own bundle
            // identifier and a scratch library. The Adobe folder is read only.
            let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"]
            guard let home, !home.isEmpty,
                  Bundle.main.bundleIdentifier?.hasPrefix("com.spektralab.mac.check.") == true,
                  luts.folder.resolvingSymlinksInPath().path.hasPrefix(URL(fileURLWithPath: home).resolvingSymlinksInPath().path + "/"),
                  luts.assets.isEmpty else { return step("isolated LUT test", false, "must use lut_check.sh") }
            let before = session.edit
            let initial = LUTThumbnailRenderer.shared.counters
            luts.findLooks()
            for _ in 0..<1800 where luts.looking { try? await Task.sleep(for: .milliseconds(100)) }
            guard let discovered = luts.scan, !luts.looking else { return step("Adobe scan", false, "scan incomplete") }
            let keys = Set(discovered.compactMap(\.idForInstall))
            step("scan is read only", !keys.isEmpty && luts.assets.isEmpty && session.edit == before,
                 "\(discovered.count) looks, \(keys.count) unique compatible tables")
            guard !keys.isEmpty else { return }
            LUTSettings.open(model.router, reference: session.shownAdjustments.lut)
            for _ in 0..<100 where MacSettingsCheck.section != .luts { try? await Task.sleep(for: .milliseconds(50)) }
            NotificationCenter.default.post(name: MacSettingsLUTs.drive, object: "adobe")
            await capture(session, "available-adobe")
            await checkLookRows(session, discovered: discovered, installed: false, step: step)
            model.router.dismissCover()
            try? await Task.sleep(for: .milliseconds(450))
            luts.installLooks()
            for _ in 0..<1800 where luts.assets.count < keys.count { try? await Task.sleep(for: .milliseconds(100)) }
            for _ in 0..<100 where luts.importing { try? await Task.sleep(for: .milliseconds(100)) }
            step("installation is confined to the test copy", luts.present == keys && session.edit == before,
                 "\(luts.present.count) ready to use")
            guard !luts.present.isEmpty else { return }
            for _ in 0..<160 where LUTThumbnailRenderer.shared.counters.displayed < initial.displayed + 3 {
                try? await Task.sleep(for: .milliseconds(100))
            }
            await capture(session, "installed-edit")
            let counters = LUTThumbnailRenderer.shared.counters
            step("only visible Looks reach the preview renderer",
                 counters.displayed > initial.displayed && counters.failed == initial.failed &&
                 counters.requested - initial.requested < keys.count && session.edit == before,
                 "requests \(counters.requested - initial.requested), displayed \(counters.displayed - initial.displayed), failed \(counters.failed - initial.failed)")
            if let choice = luts.assets.first(where: { $0.name == "Artistic 03" }) ?? luts.assets.first {
                session.chooseLUT(choice)
                await capture(session, "installed-selected")
                step("chosen look retained", session.edit.adjustments.lut?.id == choice.id, "selected by asset identity")
            }
            LUTSettings.open(model.router, reference: session.shownAdjustments.lut)
            await capture(session, "installed-settings")
            NotificationCenter.default.post(name: MacSettingsLUTs.drive, object: "adobe")
            await capture(session, "installed-adobe")
            await checkLookRows(session, discovered: discovered, installed: true, step: step)
            step("settings show the scan", MacSettingsCheck.section == .luts && luts.scan?.count == discovered.count,
                 "list and diagnostics are separate from the editor")
            return
        }
        if CommandLine.arguments.contains("--lut-settings-only") {
            // Drive the real Settings page. Only the native file-picker response is supplied.
            let before = session.edit
            LUTSettings.open(model.router, reference: session.shownAdjustments.lut)
            await capture(session, "settings-empty")
            step("S1 Settings opens on the LUT library", MacSettingsCheck.section == .luts &&
                 LUTToolShown.managerRows == [] && luts.scan == nil, "no automatic scan")
            LUTImportPanel.debugAnswer = .some([cube(swap, "Swap RB.cube")])
            NotificationCenter.default.post(name: MacSettingsLUTs.drive, object: "import")
            for _ in 0..<100 where luts.assets.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
            await capture(session, "settings-import")
            step("S2 a single file goes straight to sRGB without an encoding question",
                 luts.asset(swap.id)?.encoding == .srgb && LUTToolShown.managerRows == [swap.id] &&
                 LUTImportPanel.debugAnswer == nil && session.edit == before, "one interaction, no edit")
            var urls: [URL] = []
            for i in 1...720 {
                let tint = Float(i) / 1024
                let table = CubeLUT.made(size: 3) { c in SIMD3(c.x, c.y, c.z * tint) }
                urls.append(cube(table, "Studio \(i).cube"))
            }
            LUTImportPanel.debugAnswer = .some(urls)
            NotificationCenter.default.post(name: MacSettingsLUTs.drive, object: "import")
            for _ in 0..<600 where luts.assets.count < 721 { try? await Task.sleep(for: .milliseconds(50)) }
            guard let middle = luts.assets.first(where: { $0.name == "Studio 365" }) else {
                return step("S3 721 synthetic tables", false, "\(luts.assets.count) in library")
            }
            let ready = !luts.importing && luts.outcomes.count == 720
            let grouped = await luts.setGroup(middle.id, "Portrait")
            let starred = await luts.setFavorite(middle.id, true)
            step("S3 new rows accept immediate organization", ready && grouped && starred && session.edit == before,
                 "ready \(ready), grouped \(grouped), starred \(starred), report \(luts.outcomes.count)")
            await capture(session, "settings-library")
            step("S3 721 synthetic tables in the settings list", LUTToolShown.managerRows == luts.assets.map(\.id)
                 && luts.assets.count == 721 && luts.scan == nil, "synthetic cubes only, no third-party assets")
            NotificationCenter.default.post(name: MacSettingsLUTs.drive, object: "favorites")
            await capture(session, "settings-favorites")
            step("S4 favorites isolate the grouped table", LUTToolShown.managerRows == [middle.id]
                 && MacSettingsLUTs.inspectedID == middle.id && luts.groups == ["Portrait"] && session.edit == before,
                 "rows \(LUTToolShown.managerRows?.count ?? -1), groups \(luts.groups), inspector \(MacSettingsLUTs.inspectedID == middle.id), photo unchanged \(session.edit == before)")
            NotificationCenter.default.post(name: MacSettingsLUTs.drive, object: "organize")
            await capture(session, "settings-organize")
            NotificationCenter.default.post(name: MacSettingsLUTs.drive, object: "move")
            for _ in 0..<100 where !luts.groups.contains("Studio tests") { try? await Task.sleep(for: .milliseconds(50)) }
            await capture(session, "settings-moved")
            step("S4 grouped selection", luts.assets.filter { $0.group == "Studio tests" }.count == 3
                 && luts.asset(middle.id)?.group == "Portrait" && luts.asset(middle.id)?.favorite == true
                 && MacSettingsLUTs.inspectedID.flatMap({ luts.asset($0)?.group }) == "Studio tests"
                 && session.edit == before, "only the three selected rows moved and the inspector followed")
            NotificationCenter.default.post(name: MacSettingsLUTs.drive, object: "report")
            await capture(session, "settings-report")
            NotificationCenter.default.post(name: MacSettingsLUTs.drive, object: "adobe")
            await capture(session, "settings-adobe")
            step("S5 Adobe needs a scan action", luts.scan == nil && !luts.looking && session.edit == before,
                 "opening the tab never reads the Adobe folder")
            return
        }
        let bad = files.appendingPathComponent("shaper.cube")
        try? "LUT_1D_SIZE 2\n0 0 0\n1 1 1\n".write(to: bad, atomically: true, encoding: .utf8)
        let outcome = await luts.importFiles([cube(swap, "Swap RB.cube"), cube(halfSat, "Half saturation.cube"),
                                              cube(CubeLUT.identity(size: 33), "Identity.cube"), bad, cube(swap, "swap again.cube")], encoding: .srgb)
        let lines = outcome.map { $0.file + ": " + $0.line }
        step("L1 import: three LUTs, a 1D file and a duplicate refused", luts.assets.count == 3 && outcome.count == 5 && outcome[3].line == L("Not a 3D LUT")
             && outcome[4].line == LUTRefusal.duplicate(name: "Swap RB").line, lines.joined(separator: " · "))
        guard let swapA = luts.asset(swap.id), let halfA = luts.asset(halfSat.id) else { return }
        await luts.setEncoding(halfA.id, .rec709)
        let beforeSearch = session.edit
        func drive(_ command: String) {
            NotificationCenter.default.post(name: LUTToolShown.browse, object: command)
        }
        await capture(session, "lut-choices")
        step("L1 inline browser shows imported assets", LUTToolShown.choiceRows == luts.assets.map(\.id),
             "visible choices \(LUTToolShown.choiceRows?.count ?? -1)")
        if CommandLine.arguments.contains("--lut-grid-720") {
            step("L1 initial three thumbnails fit the editor", LUTToolShown.galleryFits,
                 "gallery height \(LUTToolShown.galleryHeight)")
        }
        NotificationCenter.default.post(name: LUTToolShown.search, object: "no-match-888")
        await capture(session, "lut-no-results")
        step("L1 filtered choices have no results", LUTToolShown.choiceRows == [], "empty list after search")
        if CommandLine.arguments.contains("--lut-grid-720") {
            step("L1 no-match message fits both scroll views", LUTToolShown.galleryFits && LUTToolShown.emptyTextFits,
                 "gallery \(LUTToolShown.galleryHeight) pt, outer \(LUTToolShown.galleryFits), text \(LUTToolShown.emptyTextFits)")
        }
        drive("apply")
        drive("clear")
        try? await Task.sleep(for: .milliseconds(500))
        if CommandLine.arguments.contains("--lut-grid-720") || CommandLine.arguments.contains("--lut-grid-pointer") {
            // Do not reopen the tool here. An explicit reveal hides a clipped
            // bottom row when clearing a search brings the pictures back.
            MacWindowCapture.capture(named: "lut-after-clear")
            let firstRow = luts.assets.prefix(LUTToolShown.columns).map(\.id)
            step("L1 clearing an empty query restores the entire row", LUTToolShown.galleryFits &&
                 LUTToolShown.choiceRows?.count == 3 && !firstRow.isEmpty && LUTToolShown.fittingTiles.isSuperset(of: firstRow),
                 "gallery \(LUTToolShown.galleryHeight) pt, outer \(LUTToolShown.galleryFits), complete tiles \(LUTToolShown.fittingTiles.count)")
        }
        step("L1 import, search and cancel leave the frame unchanged", beforeSearch == session.edit &&
             session.edit.adjustments.lut == nil, "explicit choice required")

        if CommandLine.arguments.contains("--lut-grid-hover") {
            await hover(session, model: model, swap: swapA, half: luts.asset(halfA.id) ?? halfA, step: step)
            return
        }

        // Scratch-home route for the actual grid. Three original tables plus
        // 717 distinct, intentionally small transforms. No camera profiles,
        // external library or additional export suite.
        let large = CommandLine.arguments.contains("--lut-grid-720")
        if large || CommandLine.arguments.contains("--lut-choices-only") {
            let count = large ? 717 : 80
            let files = (1...count).map { n in
                let lift = Float(n) / 1000
                let tint = Float((n * 7) % 11) / 12
                return cube(CubeLUT.made(size: 2) { p in
                    SIMD3<Float>(p.x * (1 - tint) + p.z * tint, p.y * (1 - lift), p.z * (1 - tint) + p.y * tint)
                }, large && n == count
                    ? "Z Spring Portrait Collection – Warm Lights and Long Shadows – Daylight 03.cube"
                    : "Studio \(n).cube")
            }
            let initial = LUTThumbnailRenderer.shared.counters
            _ = await luts.importFiles(files, encoding: .srgb)
            let assets = luts.assets
            step("L1 large library", assets.count == count + 3, "rows \(assets.count)")
            guard assets.count == count + 3 else { return }
            let index = large ? 451 : 55
            let centre = assets[index]
            session.chooseLUT(centre)
            await capture(session, "lut-applied")
            drive("locate")
            await capture(session, "lut-current")
            step("L1 locate active tile", LUTToolShown.cursor == centre.id, centre.name)
            let columns = LUTToolShown.columns
            drive("right")
            try? await Task.sleep(for: .milliseconds(300))
            step("L1 next tile", LUTToolShown.cursor == assets[index + 1].id && session.edit.adjustments.lut?.id == centre.id,
                 "moving alone leaves the edit unchanged")
            let keys = MacShortcutRegistry.shared
            let right = UIKeyCommand.inputRightArrow
            step("L1 arrows belong to the focused grid", keys.registrations(of: right).first == L("LUT") + " →",
                 keys.registrations(of: right).joined(separator: ", "))
            drive("down")
            try? await Task.sleep(for: .milliseconds(300))
            step("L1 next row", columns > 0 && LUTToolShown.cursor == assets[index + 1 + columns].id, "\(columns) across")
            NotificationCenter.default.post(name: LUTToolShown.search, object: "Studio 5")
            try? await Task.sleep(for: .milliseconds(300))
            drive("last")
            await capture(session, "lut-focused")
            if large {
                step("L1 search leaves its selected result fully visible",
                     LUTToolShown.galleryFits && LUTToolShown.visibleCursor == LUTToolShown.cursor && LUTToolShown.cursor != nil,
                     "gallery inside editor: \(LUTToolShown.galleryFits), height \(LUTToolShown.galleryHeight)")
            }
            let matches = luts.choiceIndex.matching("Studio 5")
            step("L1 navigate filtered tiles", LUTToolShown.cursor == matches.last?.id &&
                 LUTToolShown.choiceRows?.count == matches.count && (large || matches.count == 17),
                 "last available tile, \(matches.count) results")
            drive("clear")
            try? await Task.sleep(for: .milliseconds(500))
            step("L1 leaving the grid releases the arrow keys", !keys.registrations(of: right).contains(L("LUT") + " →"),
                 keys.registrations(of: right).joined(separator: ", "))
            if large {
                drive("last")
                await capture(session, "lut-end")
                step("L1 reach item 720", LUTToolShown.cursor == assets.last?.id && (assets.last?.name.count ?? 0) > 60,
                     "last item: \(assets.last?.name ?? "-")")
                step("L1 last picture and caption fit both scroll views",
                     LUTToolShown.galleryFits && LUTToolShown.visibleCursor == assets.last?.id,
                     "gallery inside editor: \(LUTToolShown.galleryFits), tile inside gallery: \(LUTToolShown.visibleCursor == assets.last?.id)")
                drive("apply")
                try? await Task.sleep(for: .milliseconds(400))
                step("L1 commit focused tile", session.edit.adjustments.lut?.id == assets.last?.id, "Return")
                session.undo()
                try? await Task.sleep(for: .milliseconds(400))
                step("L1 undo tile", session.edit.adjustments.lut?.id == centre.id, "one step")
                drive("locate")
                try? await Task.sleep(for: .milliseconds(300))
                drive("star")
                _ = await MacMasksCheck.until(4) { luts.asset(centre.id)?.favorite == true }
                drive("favorites")
                await capture(session, "lut-starred")
                step("L1 favorites", LUTToolShown.choiceRows == [centre.id], "only starred items")
                drive("favorites")
                try? await Task.sleep(for: .milliseconds(300))
                drive("fold")
                await capture(session, "lut-folded")
                step("L1 collapse group", LUTToolShown.choiceRows == [], "nothing left to select")
                step("L1 folded gallery only occupies its header", LUTToolShown.galleryHeight > 0 && LUTToolShown.galleryHeight <= 50,
                     "height \(LUTToolShown.galleryHeight)")
                drive("fold")
                drive("size")
                session.switchLUT(false)
                await capture(session, "lut-bypass")
                let final = LUTThumbnailRenderer.shared.counters
                step("L1 lazy current-photo thumbnails", final.displayed > initial.displayed &&
                     final.requested - initial.requested < 720 && LUTToolShown.choiceRows?.count == 720,
                     "requested \(final.requested - initial.requested), shown \(final.displayed - initial.displayed), failed \(final.failed - initial.failed)")
                step("L1 bypass keeps the chosen LUT", session.edit.adjustments.lut?.id == centre.id &&
                     session.edit.adjustments.lut?.on == false, "bypass")
                return
            }
            LUTSettings.open(model.router, reference: session.shownAdjustments.lut)
            await capture(session, "lut-manager")
            step("L1 management list", LUTToolShown.managerRows == luts.assets.map(\.id)
                 && session.edit.adjustments.lut?.id == centre.id, "all choices recorded, no edit on management")
            return
        }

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
                let ask = FullView.Ask(rect: CGRect(x: 0, y: 0, width: 1, height: 1), pixels: PixelSize(width: base.width, height: base.height),
                                       adjustments: session.edit.adjustments)
                var detail: CGImage?
                for _ in 0..<300 {
                    // Asked every time round: the page is at the fit, and its canvas lets the zoom go (`unwant`) when the render's
                    // arrival moves its key. Asked once, a request made before that was dropped and no detail ever came
                    // (2.5.0's second release gate: 4 of 7 runs of the LUT check, its first LUT each time).
                    full.want(); full.show(ask)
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
        step("L4 the tool keeps the missing reference by name", toolSaid == "Swap RB", "the tool drew missing: \(toolSaid ?? "nothing")")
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
        // Management uses the actual Settings route.
        LUTToolShown.managerRows = nil
        LUTSettings.open(model.router, reference: session.shownAdjustments.lut)
        try? await Task.sleep(for: .seconds(1.5))
        await capture(session, "lut-manager")
        step("L6 LUT manager opens with the current list", LUTToolShown.managerRows == luts.assets.map(\.id), "manager appeared")
        model.router.dismissCover()
        try? await Task.sleep(for: .milliseconds(400))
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

    /// The opt-in installed-looks check uses its existing, isolated inventory.
    /// Driving filters here must not rescan, install, or change a photo.
    private static func checkLookRows(_ session: OpenFrameSession, discovered: [LUTDiscovery],
                                      installed: Bool, step: (String, Bool, String) -> Void) async {
        let before = session.edit
        let keys = Set(discovered.compactMap(\.idForInstall))
        let skipped = discovered.count - keys.count
        let count = installed ? 0 : keys.count
        let prefix = installed ? "installed" : "available"
        let shown = MacSettingsLUTs.visibleLooks
        step("\(prefix) default list is compatible only",
             shown?.scope == .compatible && Set(shown?.keys ?? []) == keys && shown?.skipped == 0
             && shown?.available == count && shown?.installed == keys.count - count,
             "\(shown?.keys.count ?? -1) displayed, \(shown?.available ?? -1) available, \(shown?.installed ?? -1) in library")
        guard installed else { return }
        NotificationCenter.default.post(name: MacSettingsLUTs.drive, object: "skipped")
        await capture(session, "installed-skipped")
        let refusals = MacSettingsLUTs.visibleLooks
        step("skipped rows have reasons", refusals?.scope == .skipped && refusals?.keys.isEmpty == true
             && refusals?.skipped == skipped, "\(refusals?.skipped ?? -1) of \(skipped)")
        NotificationCenter.default.post(name: MacSettingsLUTs.drive, object: "all-looks")
        await capture(session, "installed-all")
        let all = MacSettingsLUTs.visibleLooks
        step("all scan results reachable", all?.scope == .all && Set(all?.keys ?? []) == keys &&
             all?.skipped == skipped && session.edit == before && LUTLibrary.shared.present == keys,
             "\(all?.keys.count ?? -1) compatible, \(all?.skipped ?? -1) skipped")
        NotificationCenter.default.post(name: MacSettingsLUTs.drive, object: "compatible")
    }

    // MARK: helpers

    /// Drive dwell and cancellation without moving the person's mouse. The
    /// image and caption are read at their real SwiftUI mount points.
    private static func hover(_ session: OpenFrameSession, model: AppServices, swap: LUTAsset, half: LUTAsset,
                              step: (String, Bool, String) -> Void) async {
        func drive(_ command: String) {
            NotificationCenter.default.post(name: LUTToolShown.browse, object: command)
        }
        func showing(_ id: String?) -> Bool {
            session.auditionedLUTID == id && session.displayedLUTAuditionID == id && LUTToolShown.auditionBadge == id
        }
        let before = session.edit
        let shown = session.shownAdjustments
        defer { session.cancelLUTAudition() }
        if CommandLine.arguments.contains("--lut-grid-pointer") {
            let issue = await session.verifyLUTPointerForCheck(swap)
            let fixture = CommandLine.arguments.contains("--lut-grid-focus-fixture")
            step(fixture ? "Hover routing with isolated focus fixture" : "Hover from local pointer",
                 issue == nil, issue ?? "local mouseMoved mounted then restored")
        }
        try? await Task.sleep(for: .milliseconds(750))
        session.requestLUTAuditionForCheck(swap)
        try? await Task.sleep(for: .milliseconds(90))
        session.cancelLUTAudition()
        try? await Task.sleep(for: .milliseconds(650))
        step("Hover leaves before dwell", showing(nil) && session.edit == before, "no late preview")
        session.requestLUTAuditionForCheck(half)
        try? await Task.sleep(for: .milliseconds(90))
        session.requestLUTAuditionForCheck(swap)
        let visible = await MacMasksCheck.until(6) { showing(swap.id) }
        step("Hover shows only the last tile", visible && session.edit == before && session.shownAdjustments == shown,
             "temporary canvas and badge, no edit")
        MacWindowCapture.capture(named: "lut-hover-preview")
        drive("first")
        let released = await MacMasksCheck.until(3) { showing(nil) }
        step("Hover yields to keyboard", released && session.edit == before, "arrows restore canvas")
        try? await Task.sleep(for: .milliseconds(750))
        MacWindowCapture.capture(named: "lut-hover-restored")
        guard let id = LUTToolShown.cursor, let asset = LUTLibrary.shared.asset(id) else {
            step("Hover finds the first tile", false, "no focused tile")
            return
        }
        session.requestLUTAuditionForCheck(asset)
        let first = await MacMasksCheck.until(6) { showing(id) }
        drive("apply")
        let applied = await MacMasksCheck.until(3) { showing(nil) && session.edit.adjustments.lut?.id == id }
        step("Hover click commits one choice", first && applied, asset.name)
        guard applied else { return }
        session.undo()
        let restored = await MacMasksCheck.until(3) { session.edit.adjustments.lut == nil }
        step("Hover choice undoes once", restored && showing(nil), "no preview in history")
        session.chooseLUT(half)
        session.switchLUT(false)
        try? await Task.sleep(for: .milliseconds(750))
        let bypassed = session.edit
        session.requestLUTAuditionForCheck(swap)
        try? await Task.sleep(for: .milliseconds(1200))
        step("Hover respects bypass", showing(nil) && session.edit == bypassed, "only thumbnails audition while off")
        session.switchLUT(true)
        try? await Task.sleep(for: .milliseconds(850))
        let issue = await session.verifyLUTAuditionForCheck(swap, model: model)
        step("Hover agrees with a committed picture", issue == nil, issue ?? "geometry, layers and marks")
    }

    /// The window drawn as it is now (`--capture-window`), after the page has had a moment.
    private static func capture(_ session: OpenFrameSession, _ name: String) async {
        session.pageNavigation.open(.lut)
        try? await Task.sleep(for: .seconds(1))
        MacWindowCapture.layOutAll()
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

    // The file set on disk is the contract. In particular, a retry cannot silently
    // write another copy of a success, even with the same name or identical pixels.
    private static func strictBatch(_ model: AppServices, out: URL, step: (String, Bool, String) -> Void) async {
        let library = model.library, luts = LUTLibrary.shared, run = MacExportRun.shared
        for _ in 0..<300 where library.frames.count < 10 { try? await Task.sleep(for: .milliseconds(100)) }
        let ids = library.frames.filter { !$0.isDemo && !$0.isComposite }.map(\.id)
        guard ids.count == 10 else { return step("strict: ten input photographs", false, "\(ids.count)") }
        let fm = FileManager.default
        let cube = out.appendingPathComponent("Swap.cube")
        let folder = out.appendingPathComponent("delivery", isDirectory: true)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            try CubeParser.text(swap, title: cube.lastPathComponent).write(to: cube, atomically: true, encoding: .utf8)
        } catch { return step("strict: own output folder", false, error.localizedDescription) }
        let wanted = Set([ids[1], ids[8]])
        for (n, id) in ids.enumerated() {
            library.update(id) { f in
                f.edit.hdr = false
                f.edit.params.glareActive = false
                f.edit.params.grainActive = false
                if wanted.contains(id) || n == 2 || n == 3 {
                    f.edit.adjustments.lut = LUTReference(id: swap.id, name: "Swap", on: n != 2, intensity: n == 3 ? 0 : 100)
                }
            }
        }
        let recipe = ExportRecipe(format: .jpeg, size: .longEdge(800), colour: .sRGB, destination: .files)
        func waitForEnd() async {
            for _ in 0..<1800 where run.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        }
        func files() -> [URL] {
            (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        }
        if model.macLibrary.move.showsPage { model.macLibrary.move.notNow(); await MacMasksCheck.pause(1) }
        model.router.dismissCover()
        model.router.toLibrary()
        model.router.present(.export(ids))
        guard await MacMasksCheck.until(20, { MacExportPage.strictHook != nil }) else {
            return step("strict: option appeared in Export", false, "missing control")
        }
        await MacMasksCheck.pause(0.6)
        MacExportPage.strictHook?(recipe, folder)
        guard run.isRunning else { return step("strict: page starts batch", false, "refused") }
        try? await Task.sleep(for: .milliseconds(450))
        MacExportCheck.snapshot("strict-delivery", out: out)
        await waitForEnd()
        let first = files()
        let skipped = Set(run.problems.compactMap(\.frameID))
        let ok = !run.isRunning && first.count == 8 && run.saved == 8 && skipped == wanted
        step("strict: only the two active missing LUTs stop their files", ok,
             "\(first.count) files, \(skipped.count) problems")
        guard ok else { return }
        struct FileSnapshot: Equatable {
            let inode: UInt64
            let modified: Date
            let data: Data
        }
        func fingerprint(_ url: URL) throws -> FileSnapshot {
            let attr = try fm.attributesOfItem(atPath: url.path)
            guard let inode = attr[.systemFileNumber] as? NSNumber, let modified = attr[.modificationDate] as? Date
            else { throw CocoaError(.fileReadUnknown) }
            return FileSnapshot(inode: inode.uint64Value, modified: modified, data: try Data(contentsOf: url))
        }
        do {
            let before = try first.map(fingerprint)
            step("strict: no retry while missing", !run.retryRestoredLUTs(in: library, exporter: model.exporter), "")
            let pair = MacExportRun()
            var print = recipe
            print.format = .tiff
            let began = pair.startPair([ids[1]], recipe: recipe, also: print, folder: out.appending(path: "pair"),
                                       exporter: model.exporter, requireLUTs: true)
            let blocked = await MacMasksCheck.until(30) { pair.isFinished }
            step("strict: missing table blocks both formats", began && blocked && pair.saved == 0 &&
                 pair.problems.count == 2 && pair.retryable.isEmpty, "no ordinary retry while missing")
            // Share stops at the temporary files the page would offer. Never open
            // a sharing service from a check.
            let share = MacExportRun()
            var sharing = recipe
            sharing.destination = .share
            let sharingStarted = share.start([ids[0], ids[1]], recipe: sharing, folder: nil,
                                             exporter: model.exporter, requireLUTs: true)
            let shared = await MacMasksCheck.until(60) { share.isFinished }
            step("strict: Share only offers the eligible file",
                 sharingStarted && shared && share.shareFiles.count == 1 &&
                 share.shareFiles.allSatisfy { fm.fileExists(atPath: $0.path) } &&
                 share.problems.compactMap(\.frameID) == [ids[1]] && share.lines.last?.blockedLUT?.id == swap.id, "")
            let sheet = MacExportRun(), paper = out.appending(path: "sheets")
            var layout = PrintLayout(paper: .in4x6)
            layout.ppi = 150
            let sheetStarted = sheet.start([ids[1]], recipe: recipe, folder: paper,
                                           exporter: model.exporter, sheet: layout, requireLUTs: true)
            let withheld = await MacMasksCheck.until(30) { sheet.isFinished }
            step("strict: no sheet printed without its LUT",
                 sheetStarted && withheld && sheet.saved == 0 && sheet.lines.first?.blockedLUT?.id == swap.id &&
                 ((try? fm.contentsOfDirectory(atPath: paper.path)) ?? []).isEmpty, "")
            _ = await luts.importFiles([cube], encoding: .srgb)
            try? await Task.sleep(for: .milliseconds(500))
            MacExportCheck.snapshot("strict-restored", out: out)
            guard run.retryRestoredLUTs(in: library, exporter: model.exporter) else {
                return step("strict: restored batch starts", false, "refused")
            }
            await waitForEnd()
            let all = files()
            let after = try first.map(fingerprint)
            step("strict: eight successes untouched", before == after, "")
            let added = Set(all).subtracting(first)
            let retried = run.lines.compactMap { line -> URL? in
                guard let id = line.frameID, wanted.contains(id), case .saved(let url) = line.state else { return nil }
                return url
            }
            step("strict: only the two blocked files added", added.count == 2 && added == Set(retried)
                 && run.saved == 10 && run.problems.isEmpty && !run.isRunning, "\(all.count) files")
            func pixels(_ url: URL) -> [Double]? {
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let image = CGImageSourceCreateImageAtIndex(src, 0, nil),
                      max(image.width, image.height) == 800 else { return nil }
                return blocks(image)
            }
            let plain = first.compactMap(pixels), healed = added.compactMap(pixels)
            step("strict: ten readable 800 px exports", plain.count == 8 && healed.count == 2, "")
            guard let base = plain.first else { return }
            // All ten inputs are copies. Compare the restored files with the expected red/blue swap,
            // allowing for JPEG quantisation and chroma subsampling.
            let swapped = base.indices.map { base[$0 - $0 % 3 + 2 - $0 % 3] }
            for values in healed {
                let error = zip(values, swapped).map { abs($0 - $1) }.reduce(0, +) / Double(base.count)
                let unchanged = zip(values, base).map { abs($0 - $1) }.reduce(0, +) / Double(base.count)
                step("strict: restored table baked into JPEG", error < 3 && error < unchanged, "\(error) vs \(unchanged)")
            }
            guard let original = library.frame(ids[1]) else { return step("strict: paired frame", false, "missing") }
            library.update(ids[1]) { $0.edit.adjustments.brightness += 5 }
            step("strict: changed edit cannot join restored delivery", pair.restoredSlots(in: library).isEmpty, "")
            library.update(ids[1]) { $0.edit = original.edit }
            let resumed = pair.retryRestoredLUTs(in: library, exporter: model.exporter)
            let complete = await MacMasksCheck.until(60) { pair.isFinished }
            step("strict: restored pair uses one look", resumed && complete && pair.saved == 2 && pair.problems.isEmpty &&
                 pair.lines.allSatisfy { $0.details != nil && $0.blockedLUT == nil && $0.withoutLUT == nil }, "JPEG and TIFF")
            step("strict: no retry for a past Share request", share.restoredSlots(in: library).isEmpty &&
                 !share.retryRestoredLUTs(in: library, exporter: model.exporter), "")
            let resumedSheet = sheet.retryRestoredLUTs(in: library, exporter: model.exporter)
            let completeSheet = await MacMasksCheck.until(60) { sheet.isFinished }
            guard resumedSheet && completeSheet, sheet.saved == 1, sheet.problems.isEmpty,
                  let row = sheet.lines.first, row.blockedLUT == nil, row.withoutLUT == nil, case .saved(let url) = row.state,
                  let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(src, 0, nil),
                  let tags = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
                return step("strict: restored sheet", false, "missing or unreadable sheet")
            }
            step("strict: restored sheet keeps its layout and resolution",
                 [image.width, image.height].sorted() == [600, 900] && ExportWriter.resolution(tags) == layout.ppi,
                 "\(image.width)×\(image.height) at \(ExportWriter.resolution(tags) ?? 0) PPI")
        } catch { step("strict: read back files", false, error.localizedDescription) }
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
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.copyItem(at: url, to: file)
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
