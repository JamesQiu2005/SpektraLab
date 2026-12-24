//  MacBatchDevelopCheck.swift — a debug build's proof of Develop with Defaults (DESIGN 2.5.0 §5), in the running app.
//
//      CFFIXED_USER_HOME=<scratch> SpektraLab --library real --defaults-suite <name> \
//          --batch-develop-check <dir> --batch-develop-check-files <RAW> <RAW> … [--batch-develop-check-break recheck]
//      … --batch-develop-measure <dir> --batch-develop-measure-folder <folder>      (the memory and the pace)
//
//  `tools/batch_develop_check.sh` runs it on copies of the first RAWs of `curated_RAW_test` in a
//  catalog made for it. Writes `<dir>/report.json` and exits 0 when every check passes. The steps:
//  A. **The count**: a catalog of the copies, one edited through its history (a person's Exposure), one with only a
//     quarter turn and no history, one whose file is removed: the sheet's counts for the whole catalog, a folder and the
//     chosen pictures are what the rule says, and counting moves nothing (no frame is made, no develop asked).
//  B. **The batch**: a frame open in Develop and a selection in the browser before it starts; while it runs one picture
//     still waiting is edited (as a person would, through its history): it must be left alone. Afterwards: every other
//     eligible picture developed, the edited ones' edits and history untouched and never handed to the queue, never two
//     jobs for one frame in the queue (the scheduler sampled), never more than `inFlightLimit` of the batch's at once,
//     the selection and the open frame where they were, and the open page's own develop served while the batch ran.
//  C. **Again, Stop, Try Again**: the same scope run again develops nothing; a batch stopped half way keeps what it
//     developed and leaves nothing queued; run again it develops only the rest; a failure is tried again alone.
//  D. **Contention**: refused while an export runs, and an export refused while it runs; a change of catalog stops it.
//  E. **The same picture as Develop**: an untouched RAW developed by the batch and a copy of it opened by hand in
//     Develop, under Apple's decoder and LibRaw's: the same edit but for the grain's seed, the same decoder in the
//     stamp, and the two pictures alike cell by cell.
//
//  `--batch-develop-check-break recheck` puts back a batch that trusts its first count (no judging again before each
//  picture): B must be red. Not in a release build.

#if DEBUG
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UIKit

@MainActor
enum MacBatchDevelopCheck {
    static func startIfAsked(model: AppServices, arguments: [String] = CommandLine.arguments) {
        if let i = arguments.firstIndex(of: "--batch-develop-measure"), i + 1 < arguments.count {
            Task { await measure(model, out: URL(fileURLWithPath: arguments[i + 1])) }
            return
        }
        guard let i = arguments.firstIndex(of: "--batch-develop-check") else { return }
        setvbuf(stdout, nil, _IOLBF, 0)
        guard i + 1 < arguments.count, arguments[i + 1].hasPrefix("/") else {
            print("batch-develop-check: FAIL --batch-develop-check takes an absolute folder"); exit(2)
        }
        let out = URL(fileURLWithPath: arguments[i + 1])
        let files = arguments.firstIndex(of: "--batch-develop-check-files").map { arguments[($0 + 1)...].prefix { !$0.hasPrefix("--") }.map { URL(fileURLWithPath: $0) } } ?? []
        let broken = arguments.firstIndex(of: "--batch-develop-check-break").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
        if broken == "recheck" { MacBatchDevelop.shared.rechecks = false }
        if let broken, ["stopall", "stocks", "counts"].contains(broken) { MacBatchDevelop.shared.broken = [broken] }
        // `--batch-develop-check-only own`: step F alone (the self-test's runs for the rules F holds).
        let onlyOwn = arguments.firstIndex(of: "--batch-develop-check-only").map { $0 + 1 < arguments.count && arguments[$0 + 1] == "own" } ?? false
        Task {
            try? await Task.sleep(for: .seconds(2))
            let r = MacHistoryCheck.Report()
            r.prefix = "batch-develop-check"
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            if ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"]?.isEmpty == false {
                if let broken { r.note("broken", ["rule": broken]) }
                await run(model, r, out: out, files: files, onlyOwn: onlyOwn)
            } else {
                r.check(false, "CFFIXED_USER_HOME is set: refused to run")
            }
            let report: [String: Any] = ["steps": r.steps, "failures": r.failures, "checks": r.checks, "passed": r.failures.isEmpty]
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: out.appending(path: "report.json"))
            }
            print("batch-develop-check: wrote \(out.appending(path: "report.json").path), \(r.checks) checks, \(r.failures.count) failures")
            model.library.flush()
            await model.macLibrary.host.shutdown()
            exit(r.failures.isEmpty ? 0 : 1)
        }
    }

    private static func until(_ s: Double, every ms: Int = 100, _ done: () -> Bool) async -> Bool { await MacHistoryCheck.until(s, every: ms, done) }
    private static func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    /// The batch to its end, the scheduler sampled meanwhile: the most jobs of one frame at once, and of the batch's.
    private static func runToEnd(_ model: AppServices, seconds: Double = 600, during: ((Int) -> Void)? = nil) async -> (perFrame: Int, batch: Int) {
        var perFrame = 0, batchMost = 0, tick = 0
        let b = MacBatchDevelop.shared
        let end = Date().addingTimeInterval(seconds)
        while b.isRunning, Date() < end {
            let jobs = model.scheduler.snapshots.filter { $0.job.kind == .importDevelop }
            let byFrame = Dictionary(grouping: jobs, by: { $0.job.frameID })
            perFrame = max(perFrame, byFrame.values.map(\.count).max() ?? 0)
            batchMost = max(batchMost, jobs.filter { b.submitted.contains($0.job.frameID) }.count)
            during?(tick); tick += 1
            try? await Task.sleep(for: .milliseconds(40))
        }
        return (perFrame, batchMost)
    }

    private static func steps(_ model: AppServices, _ id: LibraryFrame.ID) async -> Int {
        (try? await model.history.ask("batch-develop-check") { try await $0.listing(id)?.steps.count ?? 0 }) ?? -1
    }

    /// The ended line's parts add up to the batch's count (DESIGN 2.5.0 §5: done + skipped + failed + stopped = the number
    /// the button said).
    private static func addsUp(_ r: MacHistoryCheck.Report, _ step: String) {
        let b = MacBatchDevelop.shared, p = b.parts
        r.check(p.developed + p.skipped + p.failed + p.stopped == b.total,
                "\(step): the line adds up: \(p.developed) developed + \(p.skipped) skipped + \(p.failed) failed + \(p.stopped) stopped = \(b.total) (\(b.line))")
    }

    private static func run(_ model: AppServices, _ r: MacHistoryCheck.Report, out: URL, files: [URL], onlyOwn: Bool = false) async {
        let store = model.macLibrary
        let library = model.library
        let fm = FileManager.default
        let b = MacBatchDevelop.shared
        guard files.count >= 2 else { r.check(false, "at least two RAWs given (\(files.count))"); return }
        await store.start()
        if model.macLibrary.move.showsPage { model.macLibrary.move.notNow(); await pause(1) }
        do {
            // A. Ten pictures: the RAWs given, copied round. Three more for E: a twin of the first under each decoder.
            let work = out.appending(path: "work")
            try? fm.removeItem(at: work)
            if onlyOwn {
                try fm.createDirectory(at: work, withIntermediateDirectories: true)
                let cat = try await store.newCatalog(named: "Batch", in: work)
                try await own(model, r, work: work, catalog: cat.id, files: files)
                try? fm.removeItem(at: work)
                return
            }
            let card = work.appending(path: "Card")
            let sub = card.appending(path: "Sub")
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            var names: [String] = []
            for k in 0..<10 {
                let src = files[k % files.count]
                let name = String(format: "p%02d-%@", k, src.lastPathComponent)
                try fm.copyItem(at: src, to: (k >= 7 ? sub : card).appending(path: name))
                names.append(name)
            }
            let cat = try await store.newCatalog(named: "Batch", in: work)
            try await store.addFolder(card, to: cat.id)
            _ = await until(120) { store.images.count >= 10 }
            await store.select(collection: store.tree.defaultSelection)
            await store.loadAll()
            _ = await until(60) { store.images.count >= 10 }
            func row(_ n: String) -> MacImage? { store.images.first { $0.fileName == n } }
            let rows = names.compactMap(row)
            r.note("A: the catalog", ["rows": rows.count, "framed": rows.filter { $0.develop != nil }.count])
            r.check(rows.count == 10 && rows.allSatisfy { $0.develop == nil }, "A: ten pictures, none with a frame")
            guard rows.count == 10 else { return }
            // p00: edited through its history; p01: a quarter turn and nothing in its history; p02: its file removed.
            let made = try await store.frames(forRows: [rows[0], rows[1]])
            guard let e1 = made[rows[0].id], let e2 = made[rows[1].id] else { r.check(false, "A: frames for the two edited"); return }
            model.change(e1, as: .develop, .adjustment) { $0.params.exposureCompensationEV = 0.7 }
            library.update(e2) { $0.edit.geometry.quarterTurns = 1 }
            await MacMasksCheck.settle(model)
            let e1Edit = library.frame(e1)?.edit, e2Edit = library.frame(e2)?.edit
            let e1Steps = await steps(model, e1), e2Steps = await steps(model, e2)
            try fm.removeItem(at: card.appending(path: names[2]))
            let d = MacBatchDevelop.defaults(model.settings)
            let catalogScope = MacBatchDevelop.Scope.catalog(name: "Batch", session: false)
            let framesBefore = library.frames.count
            let jobsBefore = model.scheduler.snapshots.count
            let all = try await MacBatchDevelop.count(catalogScope, store: store, model: model, defaults: d)
            r.note("A: the whole catalog counted", ["counts": "\(all)", "history_e1": e1Steps, "history_e2": e2Steps])
            r.check(all.develop == 7 && all.edited == 2 && all.notConnected == 1 && all.all == 10,
                    "A: the catalog: 7 to develop, 2 edited (one by history \(e1Steps), one by a turn alone \(e2Steps)), 1 not connected")
            r.check(library.frames.count == framesBefore && model.scheduler.snapshots.count <= jobsBefore,
                    "A: counting makes no frame and asks no develop")
            if let folder = store.tree.all.first(where: { $0.kind == .folder && $0.folder?.lastPathComponent == "Sub" }) {
                let c = try await MacBatchDevelop.count(.collection(folder.id, name: folder.title, folder: true), store: store, model: model, defaults: d)
                r.check(c.develop == 3 && c.all == 3, "A: the folder Sub: its 3 pictures, whatever the browser loaded (\(c))")
            } else {
                r.note("A: no folder row named Sub", ["folders": store.tree.all.filter { $0.kind == .folder }.map(\.title)])
            }
            let chosen = try await MacBatchDevelop.count(.chosen([rows[0], rows[3]]), store: store, model: model, defaults: d)
            r.check(chosen.develop == 1 && chosen.edited == 1, "A: two chosen, one edited: 1 to develop (\(chosen))")
            r.check(MacBatchDevelop.scopes(chosen: [rows[3]], store: store).first == .chosen([rows[3]]),
                    "A: with a picture chosen the sheet's first scope is the chosen pictures")

            // The sheet, as the grid's menu opens it on two chosen pictures, drawn for a person to read.
            b.sheetCounts = nil
            b.ask(chosen: [rows[0], rows[3], rows[4]], store: store, model: model)
            let counted = await until(60) { b.sheetCounts != nil }
            await pause(0.8)
            if let page = MacExportPreviewCheck.drawnPage() { MacExportPreviewCheck.write(page, out.appending(path: "sheet.png")) }
            r.check(counted && b.sheetCounts?.develop == 2 && b.sheetCounts?.edited == 1,
                    "A: the sheet counts the chosen pictures: 2 to develop, 1 edited (\(b.sheetCounts.map { "\($0)" } ?? "not counted"))")
            b.asking = nil
            await pause(0.8)

            // B. The batch, a frame open in Develop (the edited one) and a selection held.
            guard let page = await MacMasksCheck.develop(model, e1) else { r.check(false, "B: Develop opens on the edited picture"); return }
            let browser = MacLibraryBrowser.shared
            browser.selection = [rows[0].id, rows[4].id]
            browser.focus = rows[0].id
            let selection = browser.selection, focus = browser.focus
            // The fourth picture to be developed is edited by a person while it waits (its turn's own hook).
            var editedMeanwhile: LibraryFrame.ID?
            var turns = 0
            b.beforeTurn = { id in
                turns += 1
                guard turns == 4, editedMeanwhile == nil else { return }
                editedMeanwhile = id
                model.change(id, as: .develop, .adjustment) { $0.params.exposureCompensationEV = -0.5 }
            }
            let stampBefore = page.developed?.stamp
            r.check(b.start(catalogScope, expected: all.develop, defaults: d, store: store, model: model) == nil, "B: the batch starts")
            // The open page's own develop while the batch runs: asked, and timed to its landing.
            var pageAsked: Date?, pageLanded: Double?
            let sampled = await runToEnd(model) { tick in
                if tick == 10 { pageAsked = Date(); MacHistoryCheck.gesture(page) { $0.params.exposureCompensationEV = 0.9 } }
                // The window as it stands while the batch runs: Develop's page, its strip with the batch's part at the end.
                if tick == 30, let p = MacExportPreviewCheck.drawnPage() { MacExportPreviewCheck.write(p, out.appending(path: "window-during-batch.png")) }
                if let a = pageAsked, pageLanded == nil, page.developed?.stamp != stampBefore, !page.isCatchingUp { pageLanded = Date().timeIntervalSince(a) }
            }
            b.beforeTurn = nil
            await MacMasksCheck.settle(model)
            r.note("B: the batch", ["line": b.line, "developed": b.developed, "done": b.done, "total": b.total, "skipped": "\(b.skipped)",
                                    "failures": b.failures.map { "\($0.row.fileName): \($0.reason)" }, "submitted": b.submitted.count,
                                    "resubmissions": b.resubmissions, "most_jobs_one_frame": sampled.perFrame, "most_batch_jobs": sampled.batch,
                                    "page_develop_s": pageLanded ?? -1])
            r.check(b.phase == .ended && b.developed == 6 && b.failures.isEmpty && b.skipped.edited == 1,
                    "B: six developed, the one edited while it waited left alone (\(b.line), skipped \(b.skipped))")
            addsUp(r, "B")
            if let m = editedMeanwhile, let f = library.frame(m) {
                r.check(!b.submitted.contains(m) && f.edit.params.exposureCompensationEV == -0.5,
                        "B: the picture edited while it waited was never handed to the queue, and keeps its edit")
            } else { r.check(false, "B: a picture was edited while it waited") }
            // (The open one's Film Exp. Comp. was moved on its page meanwhile, by the check, as a person would.)
            r.check(library.frame(e2)?.edit == e2Edit && library.frame(e1)?.edit.params.exposureCompensationEV == 0.9
                    && !b.submitted.contains(e1) && !b.submitted.contains(e2),
                    "B: the two edited before it began keep their edits and were never handed to the queue")
            _ = e1Edit
            let e2After = await steps(model, e2)
            r.check(e2After == e2Steps, "B: and their history is as it was (\(e2After) / \(e2Steps))")
            r.check(sampled.perFrame <= 1 && b.resubmissions == 0, "B: never two develops of one frame (\(sampled.perFrame) at most; \(b.resubmissions) asked twice)")
            r.check(sampled.batch <= MacBatchDevelop.inFlightLimit, "B: never more than \(MacBatchDevelop.inFlightLimit) of the batch's develops queued (\(sampled.batch))")
            r.check(browser.selection == selection && browser.focus == focus && model.openSession(e1) != nil,
                    "B: the selection, the focus and the open frame are where they were")
            r.check(pageLanded.map { $0 < 30 } ?? false, "B: the open page's own develop was served while the batch ran (\(pageLanded ?? -1) s)")
            let developedRows = rows.enumerated().filter { ![0, 1, 2].contains($0.offset) }.map(\.element)
            let framed = try await store.frames(forRows: developedRows)
            let batchFrames = developedRows.compactMap { framed[$0.id] }.filter { $0 != editedMeanwhile }
            let withPreview = batchFrames.filter { library.frame($0)?.shownDevelop != nil }.count
            r.check(withPreview == 6, "B: the six the batch developed have a preview of their own (\(withPreview))")
            // Each one the batch developed is still untouched by the rule's reading: where it is not, what differs.
            for id in batchFrames {
                guard let f = library.frame(id) else { continue }
                let c = DevelopDefaultsRule.compared(f.edit, photo: f.originalSize, isRAW: f.isRAW)
                let differs = differences(c.edit, c.born)
                let n = await steps(model, id)
                if !differs.isEmpty || n > 0 { r.note("B: a developed frame reads as edited", ["file": f.fileName, "differs": differs, "steps": n]) }
                r.check(differs.isEmpty && n == 0, "B: \(f.fileName), developed by the batch, is still untouched (\(differs), \(n) steps)")
            }
            model.router.toLibrary()
            await MacMasksCheck.settle(model)

            // C. Again: nothing; Stop half way; Try Again.
            let again = try await MacBatchDevelop.count(catalogScope, store: store, model: model, defaults: d)
            r.check(again.develop == 0 && again.alreadyDeveloped == 6, "C: run again, the scope has nothing to develop (\(again))")
            // Six fresh copies in a folder of their own, a second catalog's worth of pictures for Stop.
            let more = work.appending(path: "More")
            try fm.createDirectory(at: more, withIntermediateDirectories: true)
            for k in 0..<6 { try fm.copyItem(at: files[k % files.count], to: more.appending(path: String(format: "s%02d-%@", k, files[k % files.count].lastPathComponent))) }
            try await store.addFolder(more, to: cat.id)
            await store.select(collection: store.tree.defaultSelection)
            _ = await until(120) { store.images.count >= 16 }
            let fresh = try await MacBatchDevelop.count(catalogScope, store: store, model: model, defaults: d)
            b.start(catalogScope, expected: fresh.develop, defaults: d, store: store, model: model)
            // The strip while it runs, beside 修复's line and its Develop Now, at three widths: drawn for a person to read.
            let repairLine = "3 repairs not developed yet"   // 修复's line, as long as its English is
            for w in [380.0, 520.0, 760.0] {
                let strip = MacInfoStrip(image: MacInfoStrip.Item(rows[3]), chosen: 1, status: (repairLine, false),
                                         action: .init(title: L("Develop Now"), enabled: true, id: "check.develop-now", run: {}))
                    .appEnvironment(model)
                    .frame(width: w, height: MacInfoStrip.height)
                let host = UIHostingController(rootView: strip)
                host.view.frame = CGRect(x: 0, y: 0, width: w, height: MacInfoStrip.height)
                // Drawn in the window (a view out of one draws nothing), for a moment, then taken out.
                let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }.first
                window?.addSubview(host.view)
                host.view.layoutIfNeeded()
                await pause(0.4)
                let picture = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                    _ = host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
                }
                host.view.removeFromSuperview()
                try? picture.pngData()?.write(to: out.appending(path: "strip-\(Int(w)).png"))
                // What the strip fits at this width, asked of its own rule (the window's strip draws too, and last).
                let (fit, compact) = MacInfoStrip.fitted(MacInfoStrip.Item(rows[3]), status: (repairLine, false),
                                                         action: L("Develop Now"), width: w)
                r.note("C: the strip at \(Int(w)) points", ["line": compact ? b.shortLine : b.line, "repair_line": fit.status ?? "none",
                                                            "develop_now": fit.action, "rating": fit.rating, "compact": compact,
                                                            "batch_width": MacBatchDevelopStatus.width(compact: compact)])
                // 380 scene points (about 290 Mac points) is narrower than any canvas the window allows: there 修复's line
                // goes whole and the batch's part stays (noted, not held).
                if w >= 520 {
                    r.check(fit.action && fit.status == repairLine,
                            "C: at \(Int(w)) points 修复's line and Develop Now stand whole beside the batch's line (compact \(compact), rating \(fit.rating))")
                }
            }
            _ = await until(300, every: 50) { b.developed >= 2 }
            b.stop()
            await pause(0.5)
            let kept = b.developed
            let busy = library.frames.filter { $0.develop.isBusy }.count
            let batchJobs = model.scheduler.snapshots.filter { $0.job.kind == .importDevelop }.count
            let left = model.scheduler.snapshots.filter { $0.job.kind == .importDevelop }
                .map { "; \(library.frame($0.job.frameID)?.fileName ?? "?") \($0.job.tier) \(b.jobs.values.contains($0.id) ? "the batch's own" : "not the batch's"), \($0.state)" }.joined()
            r.check(b.phase == .ended && b.wasStopped && busy == 0 && batchJobs == 0,
                    "C: Stop: ended, nothing queued or busy (\(busy) busy, \(batchJobs) jobs\(left))")
            // What was running when Stop came ends between two bands of its decode, not at its end.
            _ = await until(5, every: 10) { model.scheduler.isIdle }
            let took = ((model.scheduler.engine as? SpkEngine)?.takeCancelLatencies() ?? []).map { ($0 * 1000).rounded() }
            r.note("C: Stop", ["job_ended_after_ms": took])
            addsUp(r, "C: Stop")
            // A develop already rendering when Stop came may still land: it is kept too, as done.
            await pause(3)
            let firstRun = b.submitted
            let landedFrames = Set(firstRun.filter { library.frame($0)?.shownDevelop != nil })
            let landed = landedFrames.count
            let rest = try await MacBatchDevelop.count(catalogScope, store: store, model: model, defaults: d)
            r.check(rest.develop == fresh.develop - landed && kept <= landed && kept >= 2,
                    "C: what Stop kept is kept: \(kept) counted, \(landed) with a preview, \(rest.develop) of \(fresh.develop) left")
            // The rest, one of them failing by the check's hand (`failNext`), so Try Again has something to try.
            b.failNext = 1
            b.start(catalogScope, expected: rest.develop, defaults: d, store: store, model: model)
            _ = await runToEnd(model)
            let resubmitted = b.submitted.intersection(landedFrames)
            r.check(resubmitted.isEmpty && b.developed == rest.develop - 1 && b.failures.count == 1,
                    "C: run again, only the rest is developed (\(b.developed) of \(rest.develop), one failed: \(b.failures.count); \(resubmitted.count) again)")
            addsUp(r, "C: the rest")
            let developedBefore = Set(b.submitted)
            b.tryAgain()
            _ = await runToEnd(model)
            r.check(b.developed == 1 && b.failures.isEmpty && b.submitted.isDisjoint(with: developedBefore),
                    "C: Try Again develops the failure alone (\(b.line), \(b.submitted.count) handed over)")
            addsUp(r, "C: Try Again")

            // F. A person's own develops, a film chosen mid-batch, the counts (2026-11-25's review).
            try await own(model, r, work: work, catalog: cat.id, files: files)

            // D. Contention.
            var recipe = ExportRecipe(format: .jpeg, size: .longEdge(512), colour: .sRGB, destination: .files)
            recipe.quality = 80
            if let one = framed.values.first {
                model.exporter.start([one], recipe: recipe)
                let refused = MacBatchDevelop.refusal(model: model)
                r.check(model.exporter.isExporting && refused != nil, "D: refused while an export runs (\(refused ?? "not refused"))")
                _ = await until(120) { !model.exporter.isExporting }
                model.exporter.clear()
            }
            // An export refused while a batch runs: four more pictures keep it busy.
            let late = work.appending(path: "Late")
            try fm.createDirectory(at: late, withIntermediateDirectories: true)
            for k in 0..<4 { try fm.copyItem(at: files[k % files.count], to: late.appending(path: String(format: "l%02d-%@", k, files[k % files.count].lastPathComponent))) }
            try await store.addFolder(late, to: cat.id)
            await store.select(collection: store.tree.defaultSelection)
            _ = await until(120) { store.images.count >= 20 }
            let lateCount = try await MacBatchDevelop.count(catalogScope, store: store, model: model, defaults: d)
            b.start(catalogScope, expected: lateCount.develop, defaults: d, store: store, model: model)
            let exportRefused = !MacExportRun.shared.start(Array(framed.values.prefix(1)), recipe: recipe, folder: work, exporter: model.exporter)
            r.check(b.isRunning && exportRefused, "D: an export is refused while the batch runs")
            // A change of catalog stops it cleanly.
            let other = try await store.newCatalog(named: "Other", in: work)
            await store.select(source: other.id)
            _ = await until(30) { !b.isRunning }
            await pause(0.5)
            let busyAfter = library.frames.filter { $0.develop.isBusy }.count
            r.check(!b.isRunning && b.wasStopped && b.stoppedBecause != nil && busyAfter == 0,
                    "D: another catalog opened: the batch stopped, nothing left busy (\(b.stoppedBecause ?? "no reason"))")
            await store.select(source: cat.id)
            _ = await until(60) { store.images.count >= 20 }

            // E. The same picture as Develop, under each decoder.
            for decoder in [RawDecoderChoice.system, .libraw] {
                model.settings.rawDecoder = decoder
                let a = work.appending(path: "Twin-\(decoder.rawValue)")
                try fm.createDirectory(at: a, withIntermediateDirectories: true)
                let raw = files[0]
                try fm.copyItem(at: raw, to: a.appending(path: "batch-" + raw.lastPathComponent))
                try fm.copyItem(at: raw, to: a.appending(path: "hand-" + raw.lastPathComponent))
                try await store.addFolder(a, to: cat.id)
                await store.select(collection: store.tree.defaultSelection)
                await store.loadAll()
                guard await until(120, { store.images.contains { $0.fileName == "hand-" + raw.lastPathComponent && $0.url.path.contains(a.lastPathComponent) } }),
                      let byBatch = store.images.first(where: { $0.fileName == "batch-" + raw.lastPathComponent && $0.url.path.contains(a.lastPathComponent) }),
                      let byHand = store.images.first(where: { $0.fileName == "hand-" + raw.lastPathComponent && $0.url.path.contains(a.lastPathComponent) }) else {
                    r.check(false, "E \(decoder.rawValue): the twins are listed"); continue
                }
                b.start(.chosen([byBatch]), expected: 1, defaults: d, store: store, model: model)
                _ = await runToEnd(model)
                let hand = try await store.frames(forRows: [byHand])
                guard let h = hand[byHand.id], let page = await MacMasksCheck.develop(model, h) else { r.check(false, "E \(decoder.rawValue): Develop opens the twin"); continue }
                _ = page
                model.router.toLibrary()
                await MacMasksCheck.settle(model)
                let batched = try await store.frames(forRows: [byBatch])
                guard let bf = batched[byBatch.id].flatMap({ library.frame($0) }), let hf = library.frame(h) else { r.check(false, "E: both frames"); continue }
                var be = bf.edit, he = hf.edit
                be.frameSeed = 0; he.frameSeed = 0
                be.solvedEV = nil; he.solvedEV = nil
                be.rawExposureFacts = nil; he.rawExposureFacts = nil
                be.lens = he.lens; be.decode.lensProfile = he.decode.lensProfile
                let bStamp = bf.shownDevelop?.stamp ?? "", hStamp = hf.shownDevelop?.stamp ?? ""
                let compare = cells(bf.shownDevelop?.picture.fileURL, hf.shownDevelop?.picture.fileURL)
                let codes: Double = compare.map { ($0 * 100).rounded() / 100 } ?? -1
                let facts: [String: Any] = ["batch_stamp": String(bStamp.prefix(200)), "hand_stamp": String(hStamp.prefix(200)), "codes": codes]
                r.note("E \(decoder.rawValue)", facts)
                r.check(be == he, "E \(decoder.rawValue): the batch's frame has the edit Develop makes, but for the grain's seed")
                let bLib = bStamp.lowercased().contains("libraw"), hLib = hStamp.lowercased().contains("libraw")
                let same = bLib == hLib && !bStamp.isEmpty
                r.check(same, "E \(decoder.rawValue): developed by the same decoder (LibRaw in the batch's stamp \(bLib), in Develop's \(hLib))")
                r.check((compare ?? 99) < 6, "E \(decoder.rawValue): the two pictures alike cell by cell (\(compare ?? -1) codes)")
            }
            model.settings.rawDecoder = .system
            try? fm.removeItem(at: work)
        } catch {
            r.check(false, "the run threw: \(error.localizedDescription)")
        }
    }

    /// **F. What a batch must never undo, and what it must say** (the review of 2026-11-25), on eight fresh copies:
    /// - F1: a develop a person asked survives Stop — one the batch found under way (a Develop Preview of P queued behind
    ///   two more of the person's), and one asked of a frame the batch had already handed over (Q, as an Edit preset
    ///   applied from the grid asks it): both land, of their edits. (`--batch-develop-check-break stopall` must be red.)
    /// - F2: a film chosen elsewhere mid-batch ("Last used" the default) is not what the frames the batch makes later
    ///   take: with pages of two, every picture of the later pages is developed, with the sheet's film and paper.
    ///   (`stocks` must be red.)
    /// - F3: the line adds up: a frame opened in Develop after it was handed over is skipped (its page develops it), not
    ///   failed; a row given twice is counted once as developed and once as skipped. (`counts` must be red.)
    private static func own(_ model: AppServices, _ r: MacHistoryCheck.Report, work: URL, catalog: MacSource.ID, files: [URL]) async throws {
        let store = model.macLibrary, library = model.library, fm = FileManager.default
        let b = MacBatchDevelop.shared
        let ownDir = work.appending(path: "Own"), freshDir = work.appending(path: "Fresh")
        try fm.createDirectory(at: ownDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: freshDir, withIntermediateDirectories: true)
        let ownNames = ["x0", "x1", "p", "q"].enumerated().map { k, n in "own-\(n)-" + files[k % files.count].lastPathComponent }
        let freshNames = (0..<4).map { "fresh-f\($0)-" + files[$0 % files.count].lastPathComponent }
        for (k, n) in ownNames.enumerated() { try fm.copyItem(at: files[k % files.count], to: ownDir.appending(path: n)) }
        for (k, n) in freshNames.enumerated() { try fm.copyItem(at: files[k % files.count], to: freshDir.appending(path: n)) }
        let before = store.images.count
        try await store.addFolder(ownDir, to: catalog)
        try await store.addFolder(freshDir, to: catalog)
        await store.select(collection: store.tree.defaultSelection)
        await store.loadAll()
        _ = await until(120) { store.images.count >= before + 8 }
        func row(_ n: String) -> MacImage? { store.images.first { $0.fileName == n } }
        let ownRows = ownNames.compactMap(row), fresh = freshNames.compactMap(row)
        guard ownRows.count == 4, fresh.count == 4 else { r.check(false, "F: eight fresh pictures listed (\(ownRows.count) + \(fresh.count))"); return }
        let framed = try await store.frames(forRows: ownRows)
        guard let x0 = framed[ownRows[0].id], let x1 = framed[ownRows[1].id], let p = framed[ownRows[2].id], let q = framed[ownRows[3].id] else {
            r.check(false, "F: frames for the person's four"); return
        }
        let d = MacBatchDevelop.defaults(model.settings)
        func busy(_ id: LibraryFrame.ID) -> Bool { library.frame(id)?.develop.isBusy == true }
        func ofItsEdit(_ id: LibraryFrame.ID) -> Bool {
            guard let f = library.frame(id), let shown = f.shownDevelop else { return false }
            return shown.stamp == model.darkroom.stamp(f, edit: f.edit, longEdge: f.previewDevelopLongEdge(f.edit))
        }

        // F1. The person's develops: two to keep the queue busy, then P's.
        model.develop(x0); model.develop(x1); model.develop(p)
        r.check(busy(p), "F1: the person's Develop Preview of P is queued before the batch begins")
        b.start(.chosen([ownRows[2], ownRows[3]]), expected: 2, defaults: d, store: store, model: model)
        let handed = await until(60, every: 20) { b.jobs[q] != nil || !b.isRunning }
        r.check(handed && b.adopted.contains(p), "F1: the batch found P under way and handed Q over (P adopted \(b.adopted.contains(p)), Q's job \(b.jobs[q] != nil))")
        // Q asked again by the person while the batch's develop of it waits (an Edit preset applied from the grid).
        model.develop(q)
        b.stop()
        let pLives = model.scheduler.snapshot(frameID: p) { $0.kind == .importDevelop && $0.tier != .full } != nil || ofItsEdit(p)
        let qLives = model.scheduler.snapshot(frameID: q) { $0.kind == .importDevelop && $0.tier != .full } != nil || ofItsEdit(q)
        r.check(pLives && qLives, "F1: Stop left the person's develops in the queue (P \(pLives), Q \(qLives))")
        addsUp(r, "F1: Stop")
        _ = await until(180, every: 200) { !busy(p) && !busy(q) && !busy(x0) && !busy(x1) }
        await MacMasksCheck.settle(model)
        r.check(ofItsEdit(p) && ofItsEdit(q),
                "F1: P and Q, developed as the person asked, show a picture of their edits (P \(ofItsEdit(p)), Q \(ofItsEdit(q)))")

        // F2 + F3. Pages of two; the first turn chooses another film as "Last used" (a person picking a film elsewhere).
        let wasFilm = model.settings.newFrameFilm, wasLast = model.settings.lastFilm
        model.settings.newFrameFilm = nil
        let d2 = MacBatchDevelop.defaults(model.settings)
        let elsewhere = d2.film == "kodak_ektar_100" ? "kodak_gold_200" : "kodak_ektar_100"
        MacBatchDevelop.pageSize = 2
        defer { MacBatchDevelop.pageSize = 400; model.settings.newFrameFilm = wasFilm; model.settings.lastFilm = wasLast }
        // Two of the person's develops first, so the batch's wait in the queue long enough to be opened and repeated.
        model.develop(x0); model.develop(x1)
        let scope = MacBatchDevelop.Scope.chosen([fresh[0], fresh[1], fresh[1], fresh[2], fresh[3]])
        let counted = try await MacBatchDevelop.count(scope, store: store, model: model, defaults: d2)
        r.check(counted.develop == 5, "F2: five rows to develop, one of them twice (\(counted))")
        var chose = false
        b.beforeTurn = { _ in if !chose { chose = true; model.settings.lastFilm = elsewhere } }
        b.start(scope, expected: counted.develop, defaults: d2, store: store, model: model)
        // F3: the first fresh picture opened in Develop once the batch has handed it over.
        var f0: LibraryFrame.ID?
        let reached = await until(120, every: 20) {
            f0 = store.knownFrames(of: [fresh[0]])[fresh[0].id]
            return f0.map { b.jobs[$0] != nil } ?? false || !b.isRunning
        }
        if reached, let f0, b.isRunning {
            model.router.toDevelop(f0)
            _ = await until(30) { model.openSession(f0) != nil }
        } else { r.check(false, "F3: the batch handed the first fresh picture over while it ran") }
        _ = await runToEnd(model, seconds: 300)
        b.beforeTurn = nil
        model.router.toLibrary()
        await MacMasksCheck.settle(model)
        r.note("F: the batch", ["line": b.line, "developed": b.developed, "skipped": "\(b.skipped)", "stopped": b.stopped,
                                "failures": b.failures.map { "\($0.row.fileName): \($0.reason)" }, "chose": chose])
        let later = try await store.frames(forRows: [fresh[2], fresh[3]])
        let stocks = [fresh[2], fresh[3]].map { later[$0.id].flatMap { library.frame($0) }.map { "\($0.edit.params.filmStock) on \($0.edit.params.printStock)" } ?? "none" }
        let want = DevelopDefaultsRule.applying(d2, to: .default, photo: PixelSize(width: 6000, height: 4000)).params
        r.check(chose && stocks.allSatisfy { $0 == "\(want.filmStock) on \(want.printStock)" },
                "F2: the frames the batch made after a film was chosen elsewhere hold the sheet's pair (\(stocks), the sheet's \(want.filmStock) on \(want.printStock))")
        r.check(b.skipped.edited == 0 && b.developed == 3,
                "F2: every later picture developed, none taken for edited (\(b.developed) developed, \(b.skipped.edited) edited)")
        r.check(b.failures.isEmpty && b.skipped.open == 1,
                "F3: the picture opened in Develop after hand-off is skipped, not failed (\(b.skipped.open) open, failures \(b.failures.map(\.reason)))")
        r.check(b.skipped.repeated == 1, "F3: the row given twice is counted once as skipped (\(b.skipped.repeated))")
        addsUp(r, "F3")
    }

    /// Where two edits differ, as their JSON's paths.
    private static func differences(_ a: FrameEdit, _ b: FrameEdit) -> [String] {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let da = try? enc.encode(a), let db = try? enc.encode(b),
              let ja = try? JSONSerialization.jsonObject(with: da), let jb = try? JSONSerialization.jsonObject(with: db) else { return ["unencodable"] }
        var out: [String] = []
        func text(_ v: Any?) -> String { v.map { "\($0)" } ?? "nil" }
        func walk(_ x: Any?, _ y: Any?, _ path: String) {
            if let dx = x as? [String: Any], let dy = y as? [String: Any] {
                for k in Set(dx.keys).union(dy.keys).sorted() { walk(dx[k], dy[k], path + "." + k) }
            } else if let ax = x as? [Any], let ay = y as? [Any], ax.count == ay.count {
                for i in ax.indices { walk(ax[i], ay[i], path + "[\(i)]") }
            } else if text(x) != text(y) {
                out.append("\(path): \(text(x)) / \(text(y))")
            }
        }
        walk(ja, jb, "")
        return out
    }

    /// Two pictures' mean difference in 8-bit sRGB codes over 48 × 32 cells (grain averages out within a cell).
    private static func cells(_ a: URL?, _ b: URL?) -> Double? {
        func load(_ u: URL?) -> [UInt8]? {
            guard let u, let s = CGImageSourceCreateWithURL(u as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(s, 0, nil) else { return nil }
            var buf = [UInt8](repeating: 0, count: 48 * 32 * 4)
            let ok = buf.withUnsafeMutableBytes { raw -> Bool in
                guard let ctx = CGContext(data: raw.baseAddress, width: 48, height: 32, bitsPerComponent: 8, bytesPerRow: 48 * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
                ctx.interpolationQuality = .high
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: 48, height: 32))
                return true
            }
            return ok ? buf : nil
        }
        guard let x = load(a), let y = load(b) else { return nil }
        var sum = 0.0
        for i in stride(from: 0, to: x.count, by: 4) { for k in 0..<3 { sum += abs(Double(x[i + k]) - Double(y[i + k])) } }
        return sum / Double(48 * 32 * 3)
    }

    // MARK: - the memory and the pace

    /// `--batch-develop-measure <dir> --batch-develop-measure-folder <folder>`: the folder linked into a new catalog (read in
    /// place), the whole catalog developed by one batch, the footprint sampled every two seconds (`MemoryProbe`, the
    /// physical footprint `footprint -p` reports) and the pace written to `<dir>/measure.json`.
    private static func measure(_ model: AppServices, out: URL) async {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "--batch-develop-measure-folder"), i + 1 < a.count else { print("batch-develop-measure: no folder"); exit(2) }
        let folder = URL(fileURLWithPath: a[i + 1])
        try? await Task.sleep(for: .seconds(2))
        let store = model.macLibrary
        await store.start()
        if store.move.showsPage { store.move.notNow() }
        let work = out.appending(path: "work")
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        do {
            let cat = try await store.newCatalog(named: "Measure", in: work)
            try await store.addFolder(folder, to: cat.id)
            _ = await until(600, every: 500) { (store.tree.fixed.first { $0.kind == .allImages }?.imageCount ?? 0) > 0 && store.activity.working == nil }
            await store.select(collection: store.tree.defaultSelection)
            let d = MacBatchDevelop.defaults(model.settings)
            let scope = MacBatchDevelop.Scope.catalog(name: "Measure", session: false)
            // The main actor while counting: a tick every 5 ms, and the longest it waited for its turn.
            final class Tick { var longest = 0.0; var on = true }
            let tick = Tick()
            let ticker = Task { @MainActor in
                var last = Date()
                while tick.on {
                    try? await Task.sleep(for: .milliseconds(5))
                    let now = Date()
                    tick.longest = max(tick.longest, now.timeIntervalSince(last))
                    last = now
                }
            }
            let t0 = Date()
            let c = try await MacBatchDevelop.count(scope, store: store, model: model, defaults: d)
            let countS = Date().timeIntervalSince(t0)
            tick.on = false
            await ticker.value
            let longest = tick.longest
            print("batch-develop-measure: the main actor's longest wait while counting \(Int(longest * 1000)) ms")
            print("batch-develop-measure: counted \(c.all) in \(countS) s: \(c)")
            let before = MemoryProbe.footprint()
            let started = Date()
            MacBatchDevelop.shared.start(scope, expected: c.develop, defaults: d, store: store, model: model)
            var samples: [[String: Any]] = []
            var peak = before
            while MacBatchDevelop.shared.isRunning {
                try? await Task.sleep(for: .seconds(2))
                let f = MemoryProbe.footprint()
                peak = max(peak, f)
                let s = Date().timeIntervalSince(started)
                samples.append(["s": (s * 10).rounded() / 10, "footprint_mb": f / 1_048_576, "done": MacBatchDevelop.shared.done])
                print("batch-develop-measure: \(Int(s)) s, \(MacBatchDevelop.shared.done) of \(c.develop), footprint \(f / 1_048_576) MB")
            }
            let seconds = Date().timeIntervalSince(started)
            let b = MacBatchDevelop.shared
            let result: [String: Any] = ["pictures": c.all, "counted": "\(c)", "count_s": countS, "count_main_longest_ms": Int(longest * 1000), "developed": b.developed,
                                         "failed": b.failures.map { "\($0.row.fileName): \($0.reason)" }, "skipped_at_turn": "\(b.skipped)", "seconds": seconds,
                                         "frames_per_minute": Double(b.developed) / max(seconds, 1) * 60,
                                         "footprint_before_mb": before / 1_048_576, "footprint_peak_mb": peak / 1_048_576,
                                         "samples": samples, "pid": ProcessInfo.processInfo.processIdentifier]
            if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: out.appending(path: "measure.json"))
            }
            print("batch-develop-measure: \(b.developed) developed in \(Int(seconds)) s, peak \(peak / 1_048_576) MB")
        } catch {
            print("batch-develop-measure: FAIL \(error.localizedDescription)")
        }
        model.library.flush()
        await store.host.shutdown()
        exit(0)
    }
}
#endif
