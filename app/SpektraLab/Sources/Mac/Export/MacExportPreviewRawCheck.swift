//  MacExportPreviewRawCheck.swift — the Export page's preview of a RAW across a change of Settings › Develop › RAW decoder
//  (docs/rfc/2026-11-22-libraw-export-preview.md), in the running app: the R steps of `--export-preview-check`
//  (`MacExportPreviewCheck`), run when the launch imported a RAW beside the JPEG (`tools/export_preview_check.sh` copies one
//  of curated_RAW_test; without them it says SKIPPED, trap 26).
//
//  The report (2026-11-22): "Export preview cannot render after switching the decoder to LibRaw". The steps, on one RAW
//  with a crop and a quarter turn (so the file and the preview are compared through Develop's geometry), LibRaw executed
//  for real by the helper the app bundles:
//  R1. **The library, the page closed, Apple → LibRaw** (Apple's develop kept: a warm Apple cache, a cold LibRaw one).
//  R2. **The page open, LibRaw → Apple**: the decoder moved under the page, as Settings' control moves it.
//  R3. **The page open, Apple → LibRaw again**: LibRaw's proxy is kept (a warm LibRaw cache).
//  R4. **Busy when the page asks**: the frame's develop under way under one decoder when the decoder moves and the page
//      opens; the develop lands under the decoder it was asked with, and the page asks again for the current one.
//  R5. **Develop open on the frame**: the decoder moves under the page, and Export is opened while the page develops
//      again: the preview is pending (never the old decoder's picture as if current), then the current one.
//  R6. **Cancelled after a frame switch**: the page of two pictures, the RAW's develop asked, the focus moved to the JPEG
//      and the develops stopped (the Mac's Stop); the RAW in front again is asked again.
//  R7. **The helper unavailable, then failing**: the develop fails on the page, said in LibRaw's words with Try Again,
//      and nothing is kept, keyed or labelled as LibRaw's; the export of it fails and writes no file; the helper back,
//      Try Again develops it.
//  In each, where the page settles: the viewer's picture against the file the page's own Export writes (the bars of
//  `MacExportPreviewCheck.held`, and closer to this decoder's file than to the other decoder's), and every RAW decode
//  the app made, by what it was keyed under: a key that names LibRaw was decoded by LibRaw, one that does not by Apple
//  (`EngineHost.rawDecodes`).
//
//  Not in a release build.

#if DEBUG
import CoreGraphics
import Foundation
import ImageIO
import UIKit

@MainActor
enum MacExportPreviewRawCheck {
    /// How long a settle may take: a LibRaw decode of the E-300's 8 MP is about a second here, a 45 MP one several.
    static let settleSeconds = 90.0
    /// The cells' mean difference, preview against file, for a RAW: within this. `MacExportPreviewCheck.codesBar` (6) is
    /// the JPEG's, and the other decoder's picture passes it: measured 2026-11-24 on the E-300 (Mac mini M6), the preview
    /// against its own decoder's file 0.75–1.3 codes, against the other decoder's 5.9, the two files 8.4–8.6 apart.
    static let codesBar = 3.0

    typealias Report = MacHistoryCheck.Report

    static func run(_ model: AppServices, _ r: Report, out: URL, jpeg: UUID) async {
        guard let raw = model.library.frames.first(where: { $0.isRAW && !$0.isComposite && !$0.fileName.contains("refused") }) else {
            r.note("R: SKIPPED", ["why": "no RAW was imported (none in curated_RAW_test)"])
            return
        }
        r.note("R: the RAW", ["file": raw.fileName, "helper": LibRawDecode.executable.path, "available": LibRawDecode.isAvailable,
                              "libraw": LibRawDecode.version ?? "none"])
        r.check(LibRawDecode.isAvailable && LibRawDecode.version != nil, "R: the app bundles LibRaw's helper and it answers")
        guard LibRawDecode.isAvailable else { return }
        // Exercise the same guard even on machines that opt out of reading ahead.
        if let url = raw.developSource, let revision = ExportRevision(url) {
            let decode = raw.edit.decode
            let draft = EngineRouter.ExportProbe(id: raw.id, revision: revision, decode: decode,
                                                  black: RawBlack.Reading(), lens: nil)
            var edited = decode
            edited.temperature += 250
            r.check(draft.matches(raw.id, revision: revision, decode: decode), "R: accept the measured RAW")
            r.check(!draft.matches(jpeg, revision: revision, decode: decode), "R: reject another frame's draft")
            r.check(!draft.matches(raw.id, revision: revision, decode: edited), "R: reject a prior decode's draft")
            if let file = model.library.frame(jpeg)?.developSource, let other = ExportRevision(file) {
                r.check(!draft.matches(raw.id, revision: other, decode: decode), "R: reject a different original")
            }
        }
        let was = model.settings.rawDecoder
        defer { choose(model, was) }
        model.router.dismissAllSheets()
        model.router.toLibrary()
        await MacMasksCheck.pause(0.8)
        // Develop's crop and a quarter turn: the file and the viewer are compared through the frame's geometry.
        model.library.update(raw.id) {
            $0.edit.geometry.crop = CropRect(x: 0.08, y: 0.1, width: 0.8, height: 0.75)
            $0.edit.geometry.quarterTurns = 1
        }
        var recipe = ExportRecipe(format: .jpeg, size: .longEdge(1024), colour: .sRGB, destination: .files)
        recipe.quality = 95
        model.settings.recipe = recipe
        let files = Files(out: out)

        // R1. The library, the page closed: Apple's develop kept, then LibRaw chosen and the page opened.
        choose(model, .system)
        model.develop(raw.id)
        let apple = await current(model, raw.id)
        r.check(apple, "R1: Apple's develop of the frame is kept before the switch")
        choose(model, .libraw)
        guard await openPage(model, [raw.id], r, "R1") else { return }
        await agree(model, r, "R1 library, closed page, Apple → LibRaw (cold LibRaw)", raw.id, recipe: recipe, files: files, decoder: .libraw)

        // R2. The page open, LibRaw → Apple.
        choose(model, .system)
        await pendingOrCurrent(model, r, "R2", raw.id)
        await agree(model, r, "R2 page open, LibRaw → Apple (warm Apple)", raw.id, recipe: recipe, files: files, decoder: .system)

        // R3. The page open, Apple → LibRaw again: LibRaw's proxy is kept.
        choose(model, .libraw)
        await pendingOrCurrent(model, r, "R3", raw.id)
        await agree(model, r, "R3 page open, Apple → LibRaw (warm LibRaw)", raw.id, recipe: recipe, files: files, decoder: .libraw)
        model.router.dismissAllSheets()
        await MacMasksCheck.settle(model)

        // R4. Busy when the page asks: a develop under Apple under way, LibRaw chosen, the page opened at once.
        choose(model, .system)
        model.library.update(raw.id) { $0.edit.decode.lensCorrection.toggle() }     // a develop neither decoder has kept
        model.develop(raw.id)
        _ = await MacMasksCheck.until(10, every: 5) { model.library.frame(raw.id)?.develop.isBusy == true }
        let busy = model.library.frame(raw.id)?.develop.isBusy == true
        choose(model, .libraw)
        guard await openPage(model, [raw.id], r, "R4") else { return }
        r.note("R4: the frame when the page opened", ["busy": busy])
        await agree(model, r, "R4 busy when asked, Apple's develop under way → LibRaw", raw.id, recipe: recipe, files: files, decoder: .libraw)
        model.router.dismissAllSheets()
        await MacMasksCheck.settle(model)

        // R5. Develop open on the frame: Apple chosen under it, Export opened while it develops again.
        guard let page = await MacMasksCheck.develop(model, raw.id) else { r.check(false, "R5: Develop opens on the RAW"); return }
        let before = page.developed?.stamp
        choose(model, .system)
        let sawPending = await openPage(model, [raw.id], r, "R5") ? await pendingWhileSessionDevelops(model, page, before: before) : nil
        r.check(sawPending != false, "R5: while Develop develops again for Apple, the preview is pending, not LibRaw's picture as current"
                + (sawPending == nil ? " (the develop had landed before the page was drawn)" : ""))
        _ = await MacMasksCheck.until(settleSeconds, every: 100) { page.developed?.stamp != before }
        await MacMasksCheck.settle(model)
        await agree(model, r, "R5 Develop open, LibRaw → Apple", raw.id, recipe: recipe, files: files, decoder: .system, session: page)
        model.router.dismissAllSheets()
        await MacMasksCheck.pause(0.5)
        model.router.toLibrary()
        _ = await MacMasksCheck.until(20) { model.openSession(raw.id) == nil }
        await MacMasksCheck.settle(model)

        // R6. Cancelled after a frame switch: two pictures, the RAW's develop stopped while the JPEG is in front.
        choose(model, .libraw)
        model.library.update(raw.id) { $0.edit.decode.lensCorrection.toggle() }
        guard await openPage(model, [raw.id, jpeg], r, "R6") else { return }
        _ = await MacMasksCheck.until(10, every: 5) { model.library.frame(raw.id)?.develop.isBusy == true }
        // Each step drawn before the next, as a person's clicks are: the JPEG in front, the develops stopped, the RAW back.
        MacExportPage.focusHook?(1)
        model.stopPreviewDevelops()
        _ = await MacMasksCheck.until(10) { model.library.frame(raw.id)?.develop.isBusy == false }
        await MacMasksCheck.pause(0.5)
        let stale = model.library.frame(raw.id).map(model.darkroom.needsDevelop) ?? false
        let staysStopped = model.library.frame(raw.id)?.develop.isBusy == false
        r.note("R6: stopped", ["needs_develop": stale])
        r.check(stale && staysStopped, "R6: the RAW's develop was stopped before it landed (else this step tests nothing), and the page does not undo the Stop by itself")
        MacExportPage.focusHook?(0)
        await agree(model, r, "R6 cancelled after a frame switch, the RAW in front again", raw.id, recipe: recipe, files: files, decoder: .libraw)
        model.router.dismissAllSheets()
        await MacMasksCheck.settle(model)

        // R7. The helper unavailable, then failing; then back, and Try Again.
        for (name, path) in [("missing", "/no-such-helper/spkraw-host"), ("failing", "/usr/bin/false")] {
            setenv("SPEKTRALAB_RAW_HOST", path, 1)
            model.library.update(raw.id) { $0.edit.decode.whiteBalance = $0.edit.decode.whiteBalance == .daylight ? .cloudy : .daylight }
            let keptBefore = model.library.frame(raw.id)?.developed?.stamp
            let decodesBefore = EngineHost.rawDecodes.withLock { $0.count }
            guard await openPage(model, [raw.id], r, "R7 \(name)") else { break }
            _ = await MacMasksCheck.until(settleSeconds, every: 100) {
                guard let f = model.library.frame(raw.id) else { return false }
                if case .failed = f.develop { return true }
                return !f.develop.isBusy && !model.darkroom.needsDevelop(f)
            }
            await MacMasksCheck.pause(0.6)
            let f = model.library.frame(raw.id)
            let failed: Bool = { if case .failed = f?.develop { true } else { false } }()
            let status = MacShownFrame.viewerStatus?.text ?? ""
            r.note("R7 \(name): the develop", ["state": "\(f?.develop ?? .developed)", "status": status])
            r.check(failed, "R7 \(name): with the helper \(name), LibRaw's develop fails (not Apple's picture under LibRaw's key)")
            r.check(f?.developed?.stamp == keptBefore, "R7 \(name): nothing is kept under LibRaw's key")
            r.check(status.contains("LibRaw"), "R7 \(name): the page says it in LibRaw's words (\"\(status)\")")
            r.check(MacExportPage.retryHook != nil, "R7 \(name): the page offers Try Again")
            let since = EngineHost.rawDecodes.withLock { Array($0.dropFirst(decodesBefore)) }
            r.check(!since.contains { $0.keyIsLibRaw }, "R7 \(name): no decode is kept under LibRaw's key (\(since.map(\.how)))")
            if let p = MacExportPreviewCheck.drawnPage() { MacExportPreviewCheck.write(p, out.appending(path: "R7-\(name)-page.png")) }
            // The export of it: no file, its line in LibRaw's words.
            let exported = await export(model, recipe: recipe)
            r.check(exported.url == nil, "R7 \(name): the export writes no file (\(exported.url?.lastPathComponent ?? "none"))")
            r.check(exported.why.contains("LibRaw"), "R7 \(name): the export's line says LibRaw could not decode it (\"\(exported.why)\")")
            if name == "missing" { model.router.dismissAllSheets(); await MacMasksCheck.settle(model) }
        }
        unsetenv("SPEKTRALAB_RAW_HOST")
        if let retry = MacExportPage.retryHook {
            retry(raw.id)
            await agree(model, r, "R7 the helper back, Try Again", raw.id, recipe: recipe, files: files, decoder: .libraw)
        }
        model.router.dismissAllSheets()
        await MacMasksCheck.settle(model)

        // Every RAW decode of the run, by its key.
        let all = EngineHost.rawDecodes.withLock { $0 }.filter { $0.file == raw.picture.fileURL?.lastPathComponent || $0.file == raw.fileName }
        let wrong = all.filter { $0.keyIsLibRaw != $0.madeByLibRaw }
        r.note("R: decodes", ["count": all.count, "libraw": all.filter(\.madeByLibRaw).count,
                              "mislabelled": wrong.map { "\($0.purpose) \($0.size.width)x\($0.size.height) key-libraw=\($0.keyIsLibRaw) by \($0.how)" }])
        r.check(!all.isEmpty && wrong.isEmpty, "R: every RAW decode is the decoder its key names (\(wrong.count) of \(all.count) are not)")

        // R8. A file LibRaw refuses, LibRaw chosen (2.5.0).
        await refused(model, r, out: out, recipe: recipe)
    }

    /// **R8. A file LibRaw refuses** (IMG_9826.DNG, an iPhone's ProRAW: "Unsupported file format"), with
    /// LibRaw chosen in Settings: developed by Apple's decoder under Apple's keys — its decodes, its kept develop's stamp,
    /// its proxy and its header, the staleness memo, the export — and said once, under Decode's title; Settings switched
    /// to Apple then reuses those pixels (no decode). A second copy (another file, never asked about) with the helper
    /// missing is still the failure of a broken installation, nothing remembered; the helper back, it is Apple's too.
    static func refused(_ model: AppServices, _ r: Report, out: URL, recipe: ExportRecipe) async {
        let pair = model.library.frames.filter { $0.isRAW && !$0.isComposite && $0.fileName.contains("refused") }
            .sorted { $0.fileName < $1.fileName }
        guard pair.count == 2, let x = pair.first, let y = pair.last, let fx = x.developSource, let fy = y.developSource else {
            r.note("R8: SKIPPED", ["why": "no RAW that LibRaw refuses was imported (IMG_9826.DNG)", "frames": pair.count])
            return
        }
        model.router.dismissAllSheets()
        await MacMasksCheck.settle(model)
        choose(model, .libraw)
        r.check(!LibRawVerdicts.known(fx) && RawDecoderChoice.forFile(fx) == .libraw,
                "R8: before LibRaw is asked, the file is Settings' (LibRaw's)")
        let before = EngineHost.rawDecodes.withLock { $0.count }
        let twins = EngineHost.twinsTaken.withLock { $0 }
        model.develop(x.id)
        _ = await MacMasksCheck.until(settleSeconds, every: 100) {
            guard let f = model.library.frame(x.id) else { return false }
            if case .failed = f.develop { return true }
            return !f.develop.isBusy && f.shownDevelop != nil
        }
        await MacMasksCheck.settle(model)
        guard let f = model.library.frame(x.id) else { return }
        let failed: Bool = { if case .failed = f.develop { true } else { false } }()
        r.note("R8: the develop", ["state": "\(f.develop)", "twins": EngineHost.twinsTaken.withLock { $0 } - twins])
        r.check(!failed && f.shownDevelop != nil, "R8: LibRaw chosen, the file LibRaw refuses is developed, not failed (\(f.develop))")
        r.check(LibRawVerdicts.refuses(fx) && RawDecoderChoice.forFile(fx) == .system,
                "R8: the refusal is remembered by the file: its decoder is Apple's")
        r.check(EngineHost.twinsTaken.withLock { $0 } - twins == 1, "R8: the job met the refusal once and went on as Apple's")
        let mine = { (d: EngineHost.RAWDecode) in d.path == fx.path }
        let since = EngineHost.rawDecodes.withLock { Array($0.dropFirst(before)) }.filter(mine)
        r.check(!since.isEmpty && since.allSatisfy { !$0.keyIsLibRaw && !$0.madeByLibRaw },
                "R8: every decode of it is Apple's, under Apple's keys (\(since.map { "\($0.purpose) key-libraw=\($0.keyIsLibRaw) by \($0.how)" }))")
        let edge = f.previewDevelopLongEdge(f.edit)
        let apple = RawDecoderChoice.keyed(as: .system) { model.darkroom.stamp(f, edit: f.edit, longEdge: edge) }
        let libraw = RawDecoderChoice.keyed(as: .libraw) { model.darkroom.stamp(f, edit: f.edit, longEdge: edge) }
        r.check(apple != nil && apple != libraw && f.shownDevelop?.stamp == apple,
                "R8: the kept develop's stamp is Apple's (and Apple's is not LibRaw's)")
        r.check(!model.darkroom.needsDevelop(f) && !MacPreviewStaleness.outOfDate(f, model: model),
                "R8: it is current, and the strip's line does not say it is out of date")
        if let ask = RawDecoderChoice.keyed(as: .system, { model.darkroom.proxy(f, decode: f.edit.decode) }) {
            let how = RawProxy.read(ask.url)?.header.how
            r.check(how != nil && !RawExposure.madeBy(.libraw, how: how ?? ""), "R8: its proxy is Apple's, named and made (\(how ?? "none"))")
        }
        // Said once, under Decode's title.
        DecodeSection.appleNoteDrawn = []
        if let page = await MacMasksCheck.develop(model, x.id) {
            page.pageNavigation.step = .filmAndPaper
            let said = await MacMasksCheck.until(10) { DecodeSection.appleNoteDrawn.contains(x.id) }
            r.check(said, "R8: Develop says, under Decode's title, that Apple's decoder decoded it")
            await MacMasksCheck.pause(0.6)
            MacWindowCapture.capture(named: "R8-decoded-by-apple")
            if let p = MacExportPreviewCheck.drawnPage() { MacExportPreviewCheck.write(p, out.appending(path: "R8-develop.png")) }
            model.router.toLibrary()
            _ = await MacMasksCheck.until(20) { model.openSession(x.id) == nil }
            await MacMasksCheck.settle(model)
        } else { r.check(false, "R8: Develop opens on the refused file") }
        // The export, LibRaw chosen: Apple's file.
        let exportBefore = EngineHost.rawDecodes.withLock { $0.count }
        if await openPage(model, [x.id], r, "R8") {
            _ = await current(model, x.id)
            let file = await export(model, recipe: recipe)
            let decodes = EngineHost.rawDecodes.withLock { Array($0.dropFirst(exportBefore)) }.filter { mine($0) && $0.purpose == "export" }
            r.check(file.image != nil, "R8: exported (\(file.why))")
            r.check(!decodes.isEmpty && decodes.allSatisfy { !$0.keyIsLibRaw && !$0.madeByLibRaw },
                    "R8: the export's decode is Apple's under Apple's keys (\(decodes.map(\.how)))")
            if let url = file.url { try? FileManager.default.copyItem(at: url, to: out.appending(path: "R8-file.jpg")) }
        }
        model.router.dismissAllSheets()
        await MacMasksCheck.settle(model)
        // Settings to Apple: the same pixels, nothing decoded again.
        let switchBefore = EngineHost.rawDecodes.withLock { $0.count }
        let stampBefore = model.library.frame(x.id)?.shownDevelop?.stamp
        choose(model, .system)
        await MacMasksCheck.pause(1.5)
        await MacMasksCheck.settle(model)
        let after = model.library.frame(x.id)
        let again = EngineHost.rawDecodes.withLock { Array($0.dropFirst(switchBefore)) }.filter(mine)
        r.check(after.map { !model.darkroom.needsDevelop($0) } == true && after?.shownDevelop?.stamp == stampBefore && again.isEmpty,
                "R8: switched to Apple, its develop is already Apple's: kept as it was, nothing decoded again (\(again.count) decodes)")
        choose(model, .libraw)
        // A broken installation is not a refusal: another file, never asked, with the helper missing.
        setenv("SPEKTRALAB_RAW_HOST", "/no-such-helper/spkraw-host", 1)
        let twinsBefore = EngineHost.twinsTaken.withLock { $0 }
        model.develop(y.id)
        _ = await MacMasksCheck.until(settleSeconds, every: 100) {
            guard let g = model.library.frame(y.id) else { return false }
            if case .failed = g.develop { return true }
            return !g.develop.isBusy && g.shownDevelop != nil
        }
        let g = model.library.frame(y.id)
        var why = ""
        if case .failed(let m)? = g?.develop { why = m }
        r.check(LibRawFailure.of(why) == .missing && g?.shownDevelop == nil,
                "R8: with the helper missing, a file never asked about fails as a missing helper, with no picture (\(why))")
        r.check(!LibRawVerdicts.known(fy) && RawDecoderChoice.forFile(fy) == .libraw && EngineHost.twinsTaken.withLock { $0 } == twinsBefore,
                "R8: and nothing is remembered of it, and no Apple twin stands in")
        unsetenv("SPEKTRALAB_RAW_HOST")
        model.develop(y.id)
        let back = await current(model, y.id)
        r.check(back && LibRawVerdicts.refuses(fy), "R8: the helper back, it is refused by LibRaw and developed by Apple")
        model.router.dismissAllSheets()
        await MacMasksCheck.settle(model)
    }

    // MARK: - the steps' parts

    /// As Settings › Develop's RAW decoder does it (`MacSettingsDevelop`).
    static func choose(_ model: AppServices, _ d: RawDecoderChoice) {
        guard model.settings.rawDecoder != d else { return }
        model.settings.rawDecoder = d
        model.rawDecoderChanged()
    }

    /// The frame's kept develop is the one its edit makes now, under the decoder now chosen.
    static func current(_ model: AppServices, _ id: UUID, seconds: Double = settleSeconds) async -> Bool {
        await MacMasksCheck.until(seconds, every: 100) {
            guard let f = model.library.frame(id) else { return false }
            return !f.develop.isBusy && f.shownDevelop != nil && !model.darkroom.needsDevelop(f)
        }
    }

    static func openPage(_ model: AppServices, _ ids: [UUID], _ r: Report, _ step: String) async -> Bool {
        if !model.router.sheets.isEmpty { model.router.dismissAllSheets(); await MacMasksCheck.pause(0.6) }
        let shown = MacExportCheck.pagesShown.count
        model.router.present(.export(ids))
        let appeared = await MacHistoryCheck.until(30) { MacExportCheck.pagesShown.count > shown }
        r.check(appeared, "\(step): the Export page opens")
        _ = await MacHistoryCheck.until(10, every: 50) { MacShownFrame.viewerRect.width > 8 }
        return appeared
    }

    /// Right after the decoder moved under an open page: the preview is pending (the develop ring, or the line saying
    /// it is out of date) until the current develop lands — never the other decoder's as if it were current.
    static func pendingOrCurrent(_ model: AppServices, _ r: Report, _ step: String, _ id: UUID) async {
        await MacMasksCheck.pause(0.4)
        guard let f = model.library.frame(id) else { return }
        let stale = model.darkroom.needsDevelop(f)
        let status = MacShownFrame.viewerStatus
        r.note("\(step): just after the switch", ["needs_develop": stale, "busy": f.develop.isBusy, "status": status?.text ?? "-"])
        r.check(!stale || f.develop.isBusy || status?.busy == true || status?.text == L("Preview out of date"),
                "\(step): the other decoder's picture is not shown as current (\"\(status?.text ?? "-")\")")
    }

    /// Develop develops again under the page: sampled until its develop lands. True: the viewer said pending throughout;
    /// false: it said the old picture was current; nil: nothing was sampled before the develop landed.
    static func pendingWhileSessionDevelops(_ model: AppServices, _ page: OpenFrameSession, before: String?) async -> Bool? {
        var sampled = false
        let end = Date().addingTimeInterval(settleSeconds)
        while Date() < end, page.developed?.stamp == before {
            try? await Task.sleep(for: .milliseconds(30))
            guard page.developed?.stamp == before, let s = MacShownFrame.viewerStatus else { continue }
            sampled = true
            if !s.busy { return false }
        }
        return sampled ? true : nil
    }

    /// The files each decoder's export made, for the comparison across decoders.
    final class Files {
        let out: URL
        var last: [RawDecoderChoice: CGImage] = [:]
        init(out: URL) { self.out = out }
    }

    /// The page's own Export pressed: its file, or why its line has none.
    static func export(_ model: AppServices, recipe: ExportRecipe) async -> (url: URL?, image: CGImage?, why: String) {
        let exported = URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Exported")
        try? FileManager.default.removeItem(at: exported)
        guard MacExportCheck.pressFront(recipe: recipe) else { return (nil, nil, "no page to press") }
        _ = await MacHistoryCheck.until(5, every: 20) { MacExportRun.shared.isRunning }
        _ = await MacHistoryCheck.until(300, every: 100) { !MacExportRun.shared.isRunning }
        switch MacExportRun.shared.lines.first?.state {
        case .saved(let url)?:
            let image = CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
            return (url, image, "")
        case .failed(let why)?, .leftOut(let why)?: return (nil, nil, why)
        case let s: return (nil, nil, "\(String(describing: s))")
        }
    }

    /// Where a step settles: the frame current, the viewer's picture against the page's file, the file closer to this
    /// decoder's than to the other's, and the decodes behind both made by `decoder`.
    static func agree(_ model: AppServices, _ r: Report, _ step: String, _ id: UUID, recipe: ExportRecipe, files: Files,
                      decoder: RawDecoderChoice, session: OpenFrameSession? = nil) async {
        let settled = session != nil ? true : await current(model, id)
        let f = model.library.frame(id)
        r.check(settled, "\(step): the page's frame is developed for the edit and decoder now chosen (state \(f.map { "\($0.develop)" } ?? "-"), needs develop \(f.map(model.darkroom.needsDevelop) ?? true))")
        await MacMasksCheck.pause(1.0)
        let pageWidth = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first?.bounds.width }.first ?? 0
        let page = MacExportPreviewCheck.drawnPage()
        let preview = page.flatMap { MacExportPreviewCheck.viewer(of: $0, pageWidth: pageWidth) }
        let tag = step.prefix(2)
        if let preview { MacExportPreviewCheck.write(preview, files.out.appending(path: "\(tag)-preview.png")) }
        let status = MacShownFrame.viewerStatus?.text ?? "-"
        let decodes = EngineHost.rawDecodes.withLock { $0.count }
        let file = await export(model, recipe: recipe)
        let exportDecodes = EngineHost.rawDecodes.withLock { Array($0.dropFirst(decodes)) }.filter { $0.purpose == "export" }
        if let url = file.url { try? FileManager.default.copyItem(at: url, to: files.out.appending(path: "\(tag)-file.jpg")) }
        r.check(file.image != nil, "\(step): the file is written (\(file.why))")
        r.check(exportDecodes.isEmpty || exportDecodes.allSatisfy { $0.madeByLibRaw == (decoder == .libraw) },
                "\(step): the file was decoded by \(decoder == .libraw ? "LibRaw" : "Apple") (\(exportDecodes.map(\.how)))")
        guard let preview, let image = file.image, let c = MacExportPreviewCheck.compare(preview: preview, file: image) else {
            r.check(false, "\(step): the viewer's picture and the file are both there to compare"); return
        }
        r.note("\(step): preview against the file", ["stops": (c.stops * 1000).rounded() / 1000, "codes": (c.codes * 100).rounded() / 100,
                                                     "status": status])
        r.check(abs(c.stops) <= MacExportPreviewCheck.stopsBar && c.codes <= codesBar,
                "\(step): the preview is the file (\(String(format: "%+.3f", c.stops)) stop, \(String(format: "%.2f", c.codes)) codes)")
        // Closer to this decoder's file than to the other's, where the other's is known and the two files differ.
        let other: RawDecoderChoice = decoder == .libraw ? .system : .libraw
        if let theirs = files.last[other], let x = MacExportPreviewCheck.compare(preview: preview, file: theirs),
           let apart = MacExportPreviewCheck.compare(preview: image, file: theirs) {
            r.note("\(step): against the other decoder's file", ["codes_preview": (x.codes * 100).rounded() / 100,
                                                                 "codes_files_apart": (apart.codes * 100).rounded() / 100])
            if apart.codes > codesBar {
                r.check(x.codes > c.codes, "\(step): the preview is this decoder's picture, not the other's (\(String(format: "%.2f", c.codes)) against \(String(format: "%.2f", x.codes)) codes)")
            }
        }
        files.last[decoder] = image
    }
}
#endif
