//  MacEditPresetsCheck.swift — a debug build's proof, in the running app, of 编辑's Presets and the Edit Combinations'
//  rename (DESIGN 2.5.0 §6; PRD edit-export's Acceptance, RFC edit-presets-and-luts' Verification).
//
//      CFFIXED_USER_HOME=<scratch> SpektraLab --library real --import <folder> \
//          --edit-presets-check <dir> --edit-presets-phase first|relaunch|damaged
//
//  `tools/edit_presets_check.sh` runs the three phases on one scratch home: the first with 2.1.4's `look-presets.json`
//  laid in beside the library and no `edit-presets.json`; the relaunch after the script has added to the file two
//  presets a newer SpektraLab made (a version 2 entry, and one holding a group this build lacks — since 2.5.0's LUT is known, a "grain"); the last
//  after it has made the file garbage. Every act is the one the column's controls call, driven from inside the app
//  (no posted events: the screen may be at the login window), and what the section shows is read from it
//  (`EditPresetsShown`, written by the section as it is drawn). Writes `<dir>/report.json`; exits 0 when every check
//  passes. Not in a release build.
//
//  first:   F0 no file: an empty list, the empty line drawn · F1 2.4.2's combinations listed (the rename moved no file)
//           · F2 the section folds and opens · F3 Save: the popover's boxes start at the groups not at rest; the row,
//           its marks, its words · F4 a click applies Light and Colour and nothing else — the curve, a mask layer, a
//           repair layer, the crop, the negative's settings as they were — one step named *Preset: name*, the canvas
//           drawing it; Undo and Redo · F5 applied while a develop runs: both land · F6 a name taken: refused, then
//           Replace in place · F7 the star · F8 Delete and Undo Delete · F9 the page moved to another frame between the
//           click and the apply: nothing changes · F10 an export reading the frame (trap 34): refused, then applied
//           once it ends · F11 an Edit Combination's step is *Combination: name* · F12 the section left folded.
//  relaunch: R1 the presets kept, the newer ones held and said · R2 the fold remembered · R3 apply after relaunch ·
//           R4 the held entries written back exactly through a write.
//  damaged: D1 the garbage set aside beside itself, the list empty and writable, said · D2 and it saves.

#if DEBUG
import Foundation
import UIKit

@MainActor
enum MacEditPresetsCheck {
    static func startIfAsked(model: AppServices, arguments: [String] = CommandLine.arguments) {
        guard let i = arguments.firstIndex(of: "--edit-presets-check") else { return }
        setvbuf(stdout, nil, _IOLBF, 0)
        guard i + 1 < arguments.count, arguments[i + 1].hasPrefix("/") else {
            print("edit-presets-check: FAIL --edit-presets-check takes an absolute folder"); exit(2)
        }
        let out = URL(fileURLWithPath: arguments[i + 1])
        let phase = arguments.firstIndex(of: "--edit-presets-phase").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil } ?? "first"
        EditPresetsShown.broken = arguments.firstIndex(of: "--edit-presets-check-break").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            let r = MacHistoryCheck.Report()
            r.prefix = "edit-presets-check"
            r.note("phase", ["phase": phase, "broken": EditPresetsShown.broken ?? "-"])
            if let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"], !home.isEmpty {
                switch phase {
                case "first": await first(model, r, out)
                case "relaunch": await relaunch(model, r)
                case "damaged": await damaged(model, r)
                default: r.check(false, "a known phase (\(phase))")
                }
            } else {
                r.check(false, "CFFIXED_USER_HOME is set (the debug build keeps its library where the person's is): refused to run")
            }
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let report: [String: Any] = ["phase": phase, "steps": r.steps, "failures": r.failures, "checks": r.checks,
                                         "passed": r.failures.isEmpty]
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: out.appending(path: "report.json"))
            }
            print("edit-presets-check: wrote \(out.appending(path: "report.json").path), \(r.checks) checks, \(r.failures.count) failures")
            model.library.flush()
            await model.macLibrary.host.shutdown()
            exit(r.failures.isEmpty ? 0 : 1)
        }
    }

    // MARK: - helpers

    static var url: URL { ImportService.root.appendingPathComponent("edit-presets.json") }
    static func until(_ s: Double, _ done: () -> Bool) async -> Bool { await MacHistoryCheck.until(s, every: 50, done) }
    static func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    /// Develop open on `id`, showing Edit, with the column's section drawn.
    static func open(_ m: AppServices, _ id: LibraryFrame.ID, _ r: MacHistoryCheck.Report, _ name: String) async -> OpenFrameSession? {
        MacDevelopCarry.shared.frames = [id]
        // A relaunch may put up the library's own question first (the catalog move): put away, so a capture shows the page.
        m.router.dismissCover()
        dismissAll()
        m.router.toDevelop(id)
        guard await until(30, { m.openSession(id) != nil }), let page = m.openSession(id) else {
            r.check(false, "Develop opens on \(name)"); return nil
        }
        page.show(.edit)
        _ = await until(60) { page.developed != nil }
        let drawn = await until(10) { EditPresetsShown.last?.frame == id }
        r.check(drawn, "\(name): Edit's column draws the Presets section")
        return page
    }

    /// A row pressed through its own action (the section's `apply`), as on the frame `shown`.
    static func press(_ id: UUID, shown: LibraryFrame.ID) {
        NotificationCenter.default.post(name: EditPresetsShown.press, object: id, userInfo: ["shown": shown])
    }

    /// What the section shows now. The window is laid out first: with the screen at the login window the app is never
    /// active, and SwiftUI's passes for a window that is not key come late (measured here: a row restored by Undo Delete
    /// drawn only when the capture laid the window out, 10 s on) — the same layout `MacWindowCapture` makes.
    static func shown() -> EditPresetsShown? {
        // A layout alone did not do it (F7 read a star 3 s late); a draw after the screen's updates does, as the capture's
        // does. At most every 0.4 s, into a 1 × 1 image.
        if Date().timeIntervalSince(drawnAt) > 0.4 {
            drawnAt = Date()
            for w in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap(\.windows) where !w.isHidden {
                MacWindowCapture.layOut([w])
                _ = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in
                    w.drawHierarchy(in: w.bounds, afterScreenUpdates: true)
                }
            }
        }
        return EditPresetsShown.last
    }
    private static var drawnAt = Date.distantPast

    static func dismissAll() {
        for w in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap(\.windows) {
            w.rootViewController?.presentedViewController?.dismiss(animated: false)
        }
    }

    /// The steps of the frame's history, after every call sent before.
    static func steps(_ m: AppServices, _ id: UUID) async -> [HistoryStepInfo] {
        await m.history.drained()
        return await MacHistoryCheck.listing(m, id)?.steps ?? []
    }

    struct Recorded: Codable { var warm: UUID; var cool: UUID; var warmLook: Adjustments; var a: UUID }

    static func look() -> Adjustments {
        var a = Adjustments()
        a.exposure = 0.4; a.contrast = 10; a.vignette.amount = -15       // Light
        a.temperature = 12; a.saturation = 6                            // Colour
        return a
    }

    // MARK: - first

    static func first(_ m: AppServices, _ r: MacHistoryCheck.Report, _ out: URL) async {
        let store = m.editPresets
        // F0 · no file.
        let loaded = await until(5) { store.loaded }
        r.check(loaded && store.presets.isEmpty && store.held.isEmpty && store.error == nil && store.canWrite
                && !FileManager.default.fileExists(atPath: url.path),
                "F0: with no edit-presets.json, an empty list, writable, nothing said (\(store.error ?? "-"))")
        // F1 · 2.4.2's combinations, renamed and not moved.
        r.check(m.presets.presets.map(\.name) == ["Fixture look"] && m.presets.canWrite && m.presets.error == nil,
                "F1: the library's Edit Combinations of 2.1.4/2.4.2 are all listed (\(m.presets.presets.map(\.name)))")
        let photos = await MacHistoryCheck.photographs(m, atLeast: 2)
        guard photos.count >= 2 else { r.check(false, "two photographs imported (\(photos.count))"); return }
        let a = photos[0].id, b = photos[1].id
        guard let page = await open(m, a, r, "A") else { return }
        r.check(shown()?.empty == true && shown()?.open == true && shown()?.rows.isEmpty == true,
                "F0: the empty line is drawn, the section open (\(String(describing: shown())))")
        // F2 · fold and open.
        let layout = AdjustLayout.shared
        layout.togglePresets()
        let folded = await until(3) { shown()?.open == false }
        layout.togglePresets()
        let reopened = await until(3) { shown()?.open == true }
        r.check(folded && reopened, "F2: the section folds and opens again")

        // F3 · Save.
        page.changeEdit { $0 = look() }
        let boxes = EditPresetGroup.marks.filter { !page.editGroupAtRest($0) }
        r.check(boxes == [.light, .colour], "F3: Save's boxes start ticked for the groups not at rest (\(boxes.map(\.rawValue)))")
        let saved = await store.save(name: "Warm", groups: Set(boxes), from: page.adjustments)
        let row = await until(3) { shown()?.rows.map(\.name) == ["Warm"] }
        let warm = store.presets.first { $0.name == "Warm" }
        // Three marks in 2.5.0, Light · Curve · Colour: the LUT's is held back (`FeatureFlags.luts`, DESIGN 2.5.0 §18).
        let marks = EditPresetGroup.marks.map { [EditPresetGroup.light, .colour].contains($0) }
        r.check(saved && row && shown()?.rows.first?.marks == marks && marks.count == (FeatureFlags.luts ? 4 : 3) && shown()?.rows.first?.help == "Replaces Light and Colour",
                "F3: the row is drawn with Light and Colour marked, and says so (\(shown()?.rows.map { "\($0.name) \($0.marks) \($0.help)" } ?? []))")
        r.check(FileManager.default.fileExists(atPath: url.path), "F3: edit-presets.json is written")
        await pause(0.8)
        MacWindowCapture.capture(named: "F3-row")
        NotificationCenter.default.post(name: EditPresetsShown.openSave, object: true)
        await pause(1.2)
        MacWindowCapture.capture(named: "F3-save-popover")
        NotificationCenter.default.post(name: EditPresetsShown.openSave, object: false)
        await pause(0.6)
        guard let warm else { r.check(false, "F3: Warm saved"); return }

        // F4 · apply: Light and Colour only.
        var mask = LocalLayer(name: "Sky", stage: .finished)
        mask.finished?.exposure = 0.3
        page.change { e in
            e.adjustments.exposure = -0.5; e.adjustments.tint = 30; e.adjustments.curves.parametric.rgb.shadows = 12
            e.layers = LocalLayers(items: [mask])
            e.repairs = [RepairLayer(name: "Dust")]
            e.lens.strength = 0.5
        }
        _ = await until(60) { !page.status.busy }
        let before = page.edit
        let n = await steps(m, a).count
        press(warm.id, shown: a)
        let landed = await until(3) { page.edit.adjustments.exposure == 0.4 }
        let after = page.edit
        let expected = warm.applied(to: before.adjustments)
        r.check(landed && after.adjustments == expected, "F4: a click applies the preset's Light and Colour")
        r.check(after.adjustments.curves == before.adjustments.curves && after.adjustments.tint == 0,
                "F4: Curve, which it does not hold, is as it was; Colour is the preset's whole (Tint back to its 0)")
        r.check(after.layers == before.layers && after.repairs == before.repairs && after.geometry == before.geometry
                && after.lens == before.lens && after.params == before.params && after.decode == before.decode,
                "F4: the mask layer, the repair layer, the crop and everything on the negative are untouched")
        let s4 = await steps(m, a)
        let last = s4.last
        r.check(s4.count == n + 1 && last?.origin == .editPreset && last?.label == .preset("Warm"),
                "F4: one step of history, Preset: Warm (\(s4.count - n) steps, \(last.map { "\($0.origin) \($0.label.text)" } ?? "-"))")
        if let last {
            let rows = MacHistoryPageModel.rows(HistoryListing(frame: a, base: last, steps: [last], cursorSeq: last.seq, baseIsEarlier: false))
            r.check(rows.first?.title == "Preset: Warm" && rows.first?.origin == L("Preset"),
                    "F4: the History page names it Preset: Warm, of Preset (\(rows.first?.title ?? "-"), \(rows.first?.origin ?? "-"))")
        }
        r.check(await until(5) { page.layer2.shownAdjustments == page.shownAdjustments && page.shownAdjustments == expected },
                "F4: the canvas's Layer 2 draws the preset")
        page.undo()
        let undone = await until(3) { page.edit.adjustments == before.adjustments }
        page.redo()
        let redone = await until(3) { page.edit.adjustments == expected }
        r.check(undone && redone, "F4: one Undo takes it back, one Redo applies it again")

        // F5 · while a develop runs.
        var curve = page.adjustments
        curve.curves.parametric.rgb.highlights = -25
        _ = await store.save(name: "Cool", groups: [.curve], from: curve)
        guard let cool = store.presets.first(where: { $0.name == "Cool" }) else { r.check(false, "F5: Cool saved"); return }
        let ev = page.edit.params.exposureCompensationEV + 0.3
        MacHistoryCheck.gesture(page) { $0.params.exposureCompensationEV = ev }
        let busy = page.status.busy
        press(cool.id, shown: a)
        _ = await until(90) { !page.status.busy }
        await pause(0.3)
        r.note("F5", ["busy_at_press": busy])
        r.check(page.edit.params.exposureCompensationEV == ev && page.edit.adjustments.curves == curve.curves
                && page.edit.adjustments.exposure == 0.4 && page.developed != nil,
                "F5: applied while a develop ran (busy \(busy)): the develop's exposure and the preset's curve both stand")
        r.check(await until(5) { page.layer2.shownAdjustments == page.shownAdjustments }, "F5: and the canvas draws it")

        // F6 · one name, twice.
        let refused = await store.save(name: "warm", groups: [.curve], from: page.adjustments)
        r.check(!refused && store.check(name: "warm") == .replaces(warm.id) && store.presets.count == 2,
                "F6: a save of a taken name is refused, and asks to replace that one")
        var other = page.adjustments; other.exposure = 1.0
        let replaced = await store.save(name: "Warm", groups: [.light, .colour], from: other, replacing: warm.id)
        r.check(replaced && store.presets.count == 2 && store.preset(warm.id)?.adjustments.exposure == 1.0,
                "F6: Replace keeps its id and takes the values")
        _ = await store.save(name: "Warm", groups: [.light, .colour], from: look(), replacing: warm.id)

        // F7 · the star.
        // What the section draws is recorded as its body makes it (`EditPresetsShown.record`), not by an `onChange`
        // action, which in this never-active app could run seconds after the rows were drawn (2 of 4 runs red here,
        // 2026-11-25, with the row already starred). The wait is on the state the check asserts.
        let madeBefore = EditPresetsShown.made
        let starred = await store.toggleFavourite(cool.id)
        _ = await until(3) { shown()?.rows.first?.favourite == true }
        r.note("F7", ["starred": starred, "store": store.listed.map { "\($0.name) \($0.favourite != nil)" },
                      "shown": shown()?.rows.map { "\($0.name) \($0.favourite)" } ?? [], "error": store.error ?? "-",
                      "bodies": EditPresetsShown.made - madeBefore])
        r.check(await until(3) { shown()?.rows.first?.name == "Cool" && shown()?.rows.first?.favourite == true },
                "F7: a starred preset stands first (\(shown()?.rows.map(\.name) ?? []))")

        // F8 · delete, Undo Delete.
        let deletedOK = await store.delete(warm.id)
        let gone = await until(10) { shown()?.rows.map(\.name) == ["Cool"] }
        let restoredOK = await store.restoreDeleted()
        let back = await until(10) { Set(shown()?.rows.map(\.name) ?? []) == ["Cool", "Warm"] }
        r.note("F8", ["deleted": deletedOK, "restored": restoredOK, "shown": shown()?.rows.map(\.name) ?? [],
                      "store": store.presets.map(\.name), "error": store.error ?? "-"])
        r.check(gone && back && store.preset(warm.id) != nil, "F8: Delete, then Undo Delete puts it back, the same preset")
        await pause(0.8)
        MacWindowCapture.capture(named: "F8-two-presets-starred")

        // F9 · the page moved to B between the click and the apply.
        let aEdit = page.edit
        guard let pageB = await open(m, b, r, "B") else { return }
        let bEdit = pageB.edit
        let stale = m.applyEditPreset(warm.id, to: page, shown: a)
        press(warm.id, shown: a)                                    // the click made on A, heard by B's section
        await pause(0.5)
        r.note("F9", ["stale_refusal": stale ?? "-", "a_held": m.openSession(a) != nil])
        r.check(stale != nil && m.library.frame(a)?.edit.adjustments == aEdit.adjustments && pageB.edit == bEdit,
                "F9: a click made on A applied after the page moved to B changes neither (\(stale ?? "applied"))")

        // F10 · an export reading B (trap 34).
        let run = MacExportRun.shared
        let long = ExportRecipe(format: .tiff, size: .full, colour: .proPhoto, destination: .files)
        let folder = out.appending(path: "export")
        let begun = run.start([a, a, b], recipe: long, folder: folder, exporter: m.exporter)
        _ = await until(5) { m.exporter.isExporting }
        let refusal = m.applyEditPreset(warm.id, to: pageB, shown: b)
        let held = m.exporter.isExporting
        r.note("F10", ["begun": begun, "exporting": held, "refusal": refusal ?? "-"])
        r.check(!held || (refusal == L("This picture is being exported. Its edit waits until the export is done.") && pageB.edit == bEdit),
                "F10: while an export reads B, a preset is refused with its reason and B is untouched (\(refusal ?? "applied"))")
        r.check(held, "F10: the export was still running when the preset was tried")
        run.stop()
        _ = await until(60) { !m.exporter.isExporting }
        let afterExport = m.applyEditPreset(warm.id, to: pageB, shown: b)
        r.check(afterExport == nil && pageB.edit.adjustments == warm.applied(to: bEdit.adjustments),
                "F10: once the export has ended, it applies (\(afterExport ?? "applied"))")

        // F11 · an Edit Combination's step.
        var nightLook = pageB.edit
        nightLook.params.exposureCompensationEV = 1.7
        _ = m.presets.save(name: "Night", clip: SettingsClip(groups: [.filmExposure], settings: nightLook, sourceName: ""))
        let nb = await steps(m, b).count
        // The export's own sheet (F10) is put away first: the Edit Combinations sheet is the one asked for.
        dismissAll()
        _ = await until(5) { MacImportDropCheck.covers().isEmpty }
        NotificationCenter.default.post(name: .spkDebugPresets, object: nil)
        let up = await until(5) { MacImportDropCheck.covers().contains { $0.hasPrefix("PresentationHostingController") } }
        await pause(0.6)
        NotificationCenter.default.post(name: MacDriver.presetApply, object: "Night")
        _ = await until(5) { pageB.edit.params.exposureCompensationEV == 1.7 }
        r.note("F11", ["sheet_up": up, "covers": MacImportDropCheck.covers(), "exposure": pageB.edit.params.exposureCompensationEV,
                       "combinations": m.presets.presets.map(\.name), "error": m.presets.error ?? "-"])
        let sb = await steps(m, b)
        let cl = sb.last
        let crow = cl.map { MacHistoryPageModel.rows(HistoryListing(frame: b, base: $0, steps: [$0], cursorSeq: $0.seq, baseIsEarlier: false)) }
        r.check(up && sb.count == nb + 1 && cl?.origin == .combination && cl?.label == .combination("Night")
                && crow?.first?.title == "Combination: Night" && crow?.first?.origin == L("Combination"),
                "F11: an Edit Combination's step is Combination: Night, of Combination (\(crow?.first.map { "\($0.title), \($0.origin)" } ?? "-"))")
        dismissAll()

        // F12 · left folded, for the relaunch; what it is to find.
        if layout.presetsOpen { layout.togglePresets() }
        UserDefaults.standard.synchronize()
        await pause(0.5)
        let rec = Recorded(warm: warm.id, cool: cool.id, warmLook: look(), a: a)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try? JSONEncoder().encode(rec).write(to: out.appending(path: "recorded.json"))
        r.check(!layout.presetsOpen, "F12: the section is left folded")
    }

    // MARK: - relaunch

    static func relaunch(_ m: AppServices, _ r: MacHistoryCheck.Report) async {
        let store = m.editPresets
        let dir = URL(fileURLWithPath: CommandLine.arguments[CommandLine.arguments.firstIndex(of: "--edit-presets-check")! + 1])
        let recURL = dir.deletingLastPathComponent().appending(path: "first/recorded.json")
        guard let data = try? Data(contentsOf: recURL), let rec = try? JSONDecoder().decode(Recorded.self, from: data) else {
            r.check(false, "R: the first run's record (\(recURL.path))"); return
        }
        _ = await until(5) { store.loaded }
        r.check(Set(store.presets.map(\.id)) == [rec.warm, rec.cool] && store.error == nil,
                "R1: the presets saved before the relaunch are there (\(store.presets.map(\.name)))")
        r.check(store.held.map(\.why) == [.newer, .newer] && Set(store.held.compactMap(\.name)) == ["From 2.7", "With grain"],
                "R1: the newer SpektraLab's two are held (\(store.held.map { "\($0.name ?? "-") \($0.why)" }))")
        r.check(!AdjustLayout.shared.presetsOpen, "R2: the section's fold is remembered")
        guard let page = await open(m, rec.a, r, "A") else { return }
        r.check(shown()?.open == false && shown()?.held.count == 2
                && shown()?.held.allSatisfy { $0.hasSuffix(L("Made by a newer SpektraLab")) } == true,
                "R1: the section lists them dimmed, made by a newer SpektraLab (\(shown()?.held ?? []))")
        AdjustLayout.shared.togglePresets()
        r.check(await until(3) { shown()?.open == true }, "R2: and opens")
        await pause(0.8)
        MacWindowCapture.capture(named: "R1-held-newer")
        let heldBefore = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any]
        page.changeEdit { $0 = Adjustments() }
        press(rec.warm, shown: rec.a)
        let applied = await until(3) { page.edit.adjustments == store.preset(rec.warm)?.applied(to: Adjustments()) }
        r.check(applied && page.edit.adjustments.exposure == rec.warmLook.exposure && page.edit.adjustments.temperature == rec.warmLook.temperature,
                "R3: after a relaunch the preset applies the values it was saved with")
        _ = await until(3) { store.preset(rec.warm)?.lastUsed != nil }
        await pause(0.5)
        let heldAfter = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any]
        func newer(_ o: [String: Any]?) -> [[String: Any]] {
            (o?["presets"] as? [[String: Any]] ?? []).filter { ["From 2.7", "With grain"].contains($0["name"] as? String ?? "") }
        }
        let a = newer(heldBefore), b = newer(heldAfter)
        r.check(a.count == 2 && (a as NSArray).isEqual(to: b), "R4: the held entries are written back exactly through the apply's write")
    }

    // MARK: - damaged

    static func damaged(_ m: AppServices, _ r: MacHistoryCheck.Report) async {
        let store = m.editPresets
        _ = await until(5) { store.loaded }
        let folder = url.deletingLastPathComponent()
        let aside = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("edit-presets.damaged-") }
        let kept = aside.first.flatMap { try? String(contentsOf: folder.appending(path: $0), encoding: .utf8) }
        r.check(aside.count == 1 && kept == "{\"version\": 1, \"presets\": [ not json", "D1: the damaged file is set aside beside itself, its bytes kept (\(aside))")
        r.check(store.presets.isEmpty && store.canWrite && store.error?.contains(aside.first ?? "?") == true,
                "D1: the list is empty and writable, and says what it kept (\(store.error ?? "-"))")
        let photos = await MacHistoryCheck.photographs(m, atLeast: 1)
        guard let a = photos.first?.id, await open(m, a, r, "A") != nil else { return }
        if !AdjustLayout.shared.presetsOpen { AdjustLayout.shared.togglePresets() }
        r.check(await until(3) { shown()?.empty == true && shown()?.error != nil }, "D1: the section shows the empty line and the note")
        await pause(0.8)
        MacWindowCapture.capture(named: "D1-damaged-empty")
        let ok = await store.save(name: "Fresh", groups: [.light], from: look())
        let listed = await until(3) { shown()?.rows.map(\.name) == ["Fresh"] }
        r.check(ok && listed, "D2: and a preset is saved again")
    }
}
#endif
