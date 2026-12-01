//  MacPairEntryCheck.swift — a debug build's proof of 2.5.0's half-frame pair entry (design/2.5.0/DESIGN.md §4;
//  docs/prd/2026-11-22-half-frame-pairing.md, Acceptance; docs/rfc/2026-11-22-half-frame-pair-entry.md, Verification) in
//  the running app, on a scratch catalog of three folders and an album. `tools/pair_entry_check.sh` runs it twice under
//  one scratch home: run 1 does everything below, run 2 relaunches and finds the pair as run 1 left it.
//
//      CFFIXED_USER_HOME=<scratch> SpektraLab --library real --defaults-suite <suite> --pair-entry-check <dir> \
//          --pair-entry-files <a.jpg> <b.jpg> [--pair-entry-relaunch <run 1's dir>] --library-check-exit
//
//  The picker is its model (`MacPairPickerModel`), started as the sheet starts it; the drop is `MacPairFill.drop`
//  handed a payload as the target hands it one (`MacPictureDragging.payload`, from a grid row). No pointer event is
//  posted: on a Mac at the login window they never arrive. What only a hand can confirm is said in the report's `hand`.
//
//  S. Scopes: a physical folder (This Folder, the browser's order, the anchor found and scrolled to, a picture never
//     developed listed); the browser's search and filter not applied; Entire Catalog; All Images (the anchor's own
//     folder); an album (This Collection), and one not holding the anchor; an empty scope; no usable scope; paging.
//  M. Make Half-Frame Pair on one picture: nothing made until the choice; the anchor stays the first hole.
//  D. The drop: each refusal (two pictures, a piece, another catalog, a file gone, a filled half, an export holding the
//     pair, trap 34), a fill of a picture never developed (its frame made only now) as one step of Undo and Redo, two
//     drops racing for one half, the import drop's verdict on the app's own drag.
//  A. The canvas against the export of the pair after the drop (trap 33).
//  R. (run 2) the pair and its holes as run 1 left them, after a relaunch.

#if DEBUG
import Foundation
import ImageIO
import UIKit

@MainActor
enum MacPairEntryCheck {
    typealias Report = MacVariantCheck.Report

    struct Made: Codable { var pair: UUID; var left: UUID; var right: UUID }

    static func startIfAsked(model: AppServices, arguments: [String] = CommandLine.arguments) {
        guard let i = arguments.firstIndex(of: "--pair-entry-check"), i + 1 < arguments.count else { return }
        let out = URL(fileURLWithPath: arguments[i + 1], isDirectory: true)
        let files = arguments.firstIndex(of: "--pair-entry-files").map { arguments[($0 + 1)...].prefix { !$0.hasPrefix("--") }.map { URL(fileURLWithPath: $0) } } ?? []
        let relaunch = arguments.firstIndex(of: "--pair-entry-relaunch").flatMap { $0 + 1 < arguments.count ? URL(fileURLWithPath: arguments[$0 + 1]) : nil }
        let exits = arguments.contains("--library-check-exit")
        Task {
            try? await Task.sleep(for: .seconds(2))
            let r = Report()
            let t0 = Date()
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            if let relaunch { await reopen(model, r, run1: relaunch) } else { await run(model, r, out: out, files: files) }
            let report: [String: Any] = ["steps": r.steps, "failures": r.failures, "checks": r.checks, "passed": r.failures.isEmpty,
                                         "hand": hand, "seconds": Date().timeIntervalSince(t0)]
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: out.appending(path: "report.json"))
            }
            print("pair-entry-check: \(r.checks) checks, \(r.failures.count) failures")
            if exits {
                await model.history.drained()
                model.library.flush()
                await model.macLibrary.host.shutdown()
                exit(r.failures.isEmpty && r.checks > 0 ? 0 : 1)
            }
        }
    }

    /// What this check cannot drive: a hand at the keyboard and the pointer confirms these.
    static let hand = [
        "a real drag from the library grid (图库) and from the develop page's browser onto the canvas's left and right empty half, and onto the 图层 panel's empty row and its page",
        "the white 2-pt frame and 'Drop to fill the … half' following the pointer, half to half; no frame over a filled half or the film between",
        "the reason under the pointer for two pictures, a pair's row, an offline picture",
        "a drag cancelled (Esc, or let go off the halves) changes nothing; the import page does not open for a drag begun in the grid",
        "the picker opens scrolled to the anchor with its neighbours in view, the anchor dimmed and captioned 'This picture'",
        "Return and Escape on the picker; focus back on the grid after it closes; VoiceOver reads each cell's name and caption",
    ]

    static func until(_ s: Double, _ done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(s)
        while Date() < end { if done() { return true }; try? await Task.sleep(for: .milliseconds(100)) }
        return done()
    }

    static func picker(_ store: CatalogSourcesStore, _ anchor: MacPairAnchor) async -> MacPairPickerModel {
        let m = MacPairPickerModel(store: store, anchor: anchor)
        await m.start()
        return m
    }

    static func names(_ rows: [MacImage]) -> [String] { rows.map(\.fileName) }

    /// How many controllers are presented over the window's root (a sheet up is one).
    static func presented() -> Int {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first else { return -1 }
        var n = 0
        var top = window.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { n += 1; top = next }
        return n
    }

    static func run(_ model: AppServices, _ r: Report, out: URL, files: [URL]) async {
        let store = model.macLibrary
        let fm = FileManager.default
        guard let a = files.first, let b = files.dropFirst().first else { return r.check(false, "two pictures (--pair-entry-files)") }
        await store.start()
        r.check(ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] != nil && model.defaults !== UserDefaults.standard,
                "the run's home and settings are the check's own")
        let work = out.appending(path: "work")
        try? fm.removeItem(at: work)
        let roll1 = work.appending(path: "Roll1"), roll2 = work.appending(path: "Roll2"), solo = work.appending(path: "Solo")
        do {
            for d in [roll1, roll2, solo] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
            for (i, from) in [a, b, a, b].enumerated() { try fm.copyItem(at: from, to: roll1.appending(path: "r1-\(i + 1).jpg")) }
            try fm.copyItem(at: a, to: roll2.appending(path: "r2-1.jpg"))
            try fm.copyItem(at: b, to: roll2.appending(path: "r2-2.jpg"))
            try fm.copyItem(at: a, to: solo.appending(path: "solo.jpg"))
            let cat = try await store.newCatalog(named: "Pairs", in: work)
            for d in [roll1, roll2, solo] { try await store.addFolder(d, to: cat.id) }
        } catch { return r.check(false, "the scratch catalog: \(error.localizedDescription)") }
        _ = await until(30) { store.total == 7 }
        // The browser's order is file name, descending: the picker must follow it, not the helper's default.
        var q = store.query
        q.sort = .fileName; q.descending = true; q.includeSubfolders = false
        await store.apply(q)
        await store.refreshTree()
        guard let f1 = store.folderCollection(at: roll1), let f2 = store.folderCollection(at: roll2), let fs = store.folderCollection(at: solo) else {
            return r.check(false, "the three folders are in the tree")
        }
        await store.select(collection: f1.id)
        _ = await until(20) { store.images.count == 4 }
        func cell(_ name: String) -> MacImage? { store.images.first { $0.fileName == name } }
        guard let r12 = cell("r1-2.jpg") else { return r.check(false, "Roll1 is listed") }
        let browserOrder = names(store.images)

        // S. A physical folder.
        MacPairPickerProbe.scrolledTo = nil
        var p = await picker(store, MacPairAnchor(image: r12.id, url: r12.url))
        r.note("S1 a folder", ["rows": names(p.rows), "browser": browserOrder, "subtitle": p.subtitle, "pages": p.pagesAsked])
        r.check(p.plan?.near?.id == f1.id && p.scope == .near && p.plan?.nearSwitchTitle == L("This Folder"),
                "S1: from a folder holding the anchor, the picker opens on This Folder, that folder")
        r.check(names(p.rows) == browserOrder && browserOrder == ["r1-4.jpg", "r1-3.jpg", "r1-2.jpg", "r1-1.jpg"],
                "S1: its rows are the browser's order (name, descending): \(names(p.rows))")
        r.check(p.anchorRow == r12.id && p.isAnchor(r12) && !p.pickable(r12), "S1: the anchor is found, marked and cannot be picked")
        r.check(p.rows.contains { $0.develop == nil && p.pickable($0) }, "S1: a picture never developed is listed and can be picked")
        r.check(p.subtitle == "Roll1 · 4 pictures", "S1: the subtitle is the folder and its count (\(p.subtitle))")
        // The sheet itself, as Make Half-Frame Pair presents it, captured by the window server where it can be.
        MacPairPickerModel.shown = nil
        MacPairPickerProbe.scrolledTo = nil
        MacLibraryActions.shared.pairSecond = .init(first: r12)
        _ = await until(10) { MacPairPickerModel.shown?.ready == true }
        let shot = await MacVariantActsCheck.capture("picker-folder", out: out)
        // Where the window server cannot be asked (a Mac at the login window), the sheet's own view drawn offscreen.
        MacSettingsCheck.snapshot("picker-folder-offscreen", out: out)
        r.note("S1 the sheet", ["capture": shot ?? "none (no window capture in this session)",
                                "offscreen": out.appending(path: "picker-folder-offscreen.png").path,
                                "scrolled_to_anchor": MacPairPickerProbe.scrolledTo == r12.id])
        r.check(MacPairPickerProbe.scrolledTo == r12.id, "S1: the sheet as presented scrolls to the anchor's cell")
        MacLibraryActions.shared.pairSecond = nil
        let gone = await until(5) { presented() == 0 }
        r.note("S1 the sheet closed", ["presented_after": presented(), "gone": gone])

        // S2. The browser's search and filter do not narrow the scope.
        var searched = store.query
        searched.text = "r1-3"; searched.minimumRating = 3
        await store.apply(searched)
        _ = await until(10) { store.images.count == 0 }
        let filteredCount = store.images.count
        p = await picker(store, MacPairAnchor(image: r12.id, url: r12.url))
        r.check(filteredCount == 0 && p.rows.count == 4 && p.total == 4,
                "S2: with a search and a 3★ filter the browser shows \(filteredCount); the folder still has \(p.rows.count) of \(p.total ?? -1)")
        await store.apply(q)
        _ = await until(10) { store.images.count == 4 }

        // S3. Entire Catalog.
        await p.choose(.entire)
        r.check(p.scope == .entire && p.total == 7 && p.rows.count == 7 && p.subtitle.hasPrefix("Pairs"),
                "S3: Entire Catalog shows every picture of the catalog (\(p.rows.count) of \(p.total ?? -1)), named for it")

        // S4. All Images: the anchor's own folder.
        await store.select(collection: store.tree.defaultSelection)
        _ = await until(10) { store.images.count == 7 }
        guard let r21 = cell("r2-1.jpg") else { return r.check(false, "All Images lists Roll2") }
        p = await picker(store, MacPairAnchor(image: r21.id, url: r21.url))
        r.check(p.plan?.near?.id == f2.id && names(p.rows) == ["r2-2.jpg", "r2-1.jpg"],
                "S4: from All Images the picker opens on the anchor's own folder (\(p.plan?.near?.title ?? "none"): \(names(p.rows)))")

        // S5. An album: This Collection; and one that does not hold the anchor.
        do {
            guard let s = store.selectedSource else { throw MacLibraryError.noSource }
            let h = try await store.handle(s)
            let made = try await store.client.newAlbum(h, name: "Best")
            guard let album = made.collection, let r11 = cell("r1-1.jpg") else { throw MacLibraryError.noSource }
            try await store.client.addToAlbum(h, album: album, images: [r12.id.image, r21.id.image])
            await store.refreshTree()
            await store.select(collection: album)
            _ = await until(10) { store.images.count == 2 }
            p = await picker(store, MacPairAnchor(image: r12.id, url: r12.url))
            r.check(p.plan?.near == .collection(id: album, title: "Best") && p.plan?.nearSwitchTitle == L("This Collection") && p.rows.count == 2,
                    "S5: from an album holding the anchor, This Collection (\(names(p.rows)))")
            p = await picker(store, MacPairAnchor(image: r11.id, url: r11.url))
            r.check(p.plan?.near?.id == f1.id, "S5: an album without the anchor opens the anchor's folder instead (\(p.plan?.near?.title ?? "none"))")
        } catch { r.check(false, "S5: the album: \(error.localizedDescription)") }

        // S6. An empty scope, and none usable.
        await store.select(collection: fs.id)
        _ = await until(10) { store.images.count == 1 }
        if let soloCell = cell("solo.jpg") {
            p = await picker(store, MacPairAnchor(image: soloCell.id, url: soloCell.url))
            r.check(p.isEmpty && p.plan?.near?.id == fs.id
                    && MacPairScopeRule.emptyWords(p.plan?.near, isSession: false) == L("No other pictures in this folder."),
                    "S6: a folder holding only the anchor says so, and offers the catalog")
            await p.choose(.entire)
            r.check(!p.isEmpty && p.rows.count == 7, "S6: Show Entire Catalog lists the others (\(p.rows.count))")
            _ = await until(5) { presented() == 0 }
            MacPairPickerModel.shown = nil
            MacLibraryActions.shared.pairSecond = .init(first: soloCell)
            _ = await until(10) { MacPairPickerModel.shown?.ready == true && presented() > 0 }
            try? await Task.sleep(for: .milliseconds(1500))
            MacSettingsCheck.snapshot("picker-empty-offscreen", out: out)
            r.check(MacPairPickerModel.shown?.isEmpty == true, "S6: the sheet as presented on a folder holding only the anchor is the empty scope")
            MacLibraryActions.shared.pairSecond = nil
            _ = await until(5) { presented() == 0 }
        } else { r.check(false, "S6: Solo is listed") }
        await store.select(collection: store.tree.defaultSelection)
        _ = await until(10) { store.images.count == 7 }
        p = await picker(store, .none)
        r.check(p.plan?.near == nil && p.plan?.nearSwitchTitle == nil && p.scope == .entire && p.rows.count == 7,
                "S6: no anchor and no folder or collection to stand in: no switch, the whole catalog")

        // S7. Paging: two images a page; the anchor fourth in the catalog's order.
        MacPairPickerModel.pageSize = 2
        if store.images.count == 7 {
            let target = store.images[3]
            p = await picker(store, MacPairAnchor(image: target.id, url: target.url))
            let before = p.pagesAsked
            await p.choose(.entire)
            let seek = p.pagesAsked - before, loadedAtOpen = p.rows.count, moreAtOpen = p.hasMore
            await p.loadMore()
            r.check(p.anchorRow == target.id && seek == 2 && loadedAtOpen == 4 && moreAtOpen && p.rows.count == 6,
                    "S7: pages of 2: \(seek) pages read to reach the anchor (4th), \(loadedAtOpen) rows at open, \(p.rows.count) after one more page")
        } else { r.check(false, "S7: All Images lists 7 (\(store.images.count))") }
        MacPairPickerModel.pageSize = 500

        // M. Make Half-Frame Pair on one picture.
        let actions = MacLibraryActions.shared
        let framesBefore = model.library.frames.count
        await store.select(collection: f1.id)
        _ = await until(10) { store.images.count == 4 }
        guard let anchorRow = cell("r1-2.jpg"), let partner = cell("r1-3.jpg") else { return r.check(false, "M: Roll1 listed") }
        actions.makePair([anchorRow], store: store, model: model)
        r.check(actions.pairSecond?.first.id == anchorRow.id && model.library.frames.count == framesBefore && anchorRow.develop == nil,
                "M: one picture asks for the second (the picker), and makes nothing yet: \(model.library.frames.count - framesBefore) frames made")
        guard let second = try? await store.frames(for: [partner.id], focus: partner.id).frames[partner.id] else { return r.check(false, "M: the second's frame") }
        let made = await actions.makePair(from: anchorRow, with: second, store: store, model: model)
        _ = await until(5) { MacShellPath.develop(model.router.path) != nil }
        guard made, case .develop(let pairID)? = MacShellPath.develop(model.router.path), let pair = model.library.frame(pairID)?.pair,
              let first = store.frames(anchorRow) else {
            return r.check(false, "M: the pair was made and its darkroom opened")
        }
        r.check(pair.left?.frame == first && pair.right?.frame == second && pair.origin == first,
                "M: the anchor is the pair's first hole and its origin, the chosen frame the second")
        // A piece is never offered, once its row has landed in the catalog.
        _ = await until(10) {
            Task { await store.reload(keepingRows: true) }
            return store.images.contains { $0.kind == .pair }
        }
        // The 图层 route's anchor: the pair's other frame, by its frame and its file as `LayerSheets` hands them.
        p = await picker(store, MacPairAnchor(frame: first, url: model.library.frame(first)?.picture.fileURL))
        r.check(p.plan?.near?.id == f1.id && p.anchorRow != nil,
                "M: Add Frame beside the pair's other frame opens on that frame's folder (\(p.plan?.near?.title ?? "none")), its cell found")
        await p.choose(.entire)
        r.check(p.rows.count >= 7 && !p.rows.contains { $0.kind == .pair || p.isPiece($0) },
                "M: the pair's own row is not offered in the picker (\(p.rows.count) rows of \(p.total ?? -1) images)")

        // D. The drop. The right half emptied (Remove Photograph), on the pair's page.
        let session = model.session(for: pairID)
        session.enter(); session.open()
        model.changePair(pairID) { piece, look in piece.fill(.right, with: nil, look: &look.params) }
        _ = await until(5) { model.library.frame(pairID)?.pair?.right == nil }
        guard let r14 = cell("r1-4.jpg"), let r22Gone = store.images.first(where: { $0.fileName == "r1-1.jpg" }) else { return r.check(false, "D: rows") }
        func payload(_ rows: [MacImage], selection: Set<MacImage.ID> = []) -> MacPictureDrag {
            MacPictureDragging.payload(rows[0], rows: store.images, selection: selection.isEmpty ? [rows[0].id] : selection, library: model.library)
        }
        // The window's import drop is never this drag's.
        r.check(MacDropOffer.verdict(local: true, items: [[MacPictureDrag.typeIdentifier]]) == .inApp
                && MacDropOffer.verdict(local: false, items: [[MacPictureDrag.typeIdentifier]]) != .files,
                "D: the window's import drop takes no drag of the app's own type")
        let two = payload([r14], selection: [r14.id, partner.id])
        r.check(two.pictures.count == 2, "D: a cell among two chosen drags both")
        var said = await MacPairFill.drop(two, on: pairID, .right, model: model)
        r.check(said == .notOne, "D: two pictures: refused, 'Drop one picture' (\(said.map { "\($0)" } ?? "filled"))")
        var piece = payload([r14]); piece.pictures[0].composite = true
        said = await MacPairFill.drop(piece, on: pairID, .right, model: model)
        r.check(said == .composite, "D: a pair or a double: refused")
        var foreign = payload([r14]); foreign.source = UUID()
        said = await MacPairFill.drop(foreign, on: pairID, .right, model: model)
        r.check(said == .otherCatalog, "D: a picture of another catalog: refused")
        said = await MacPairFill.drop(payload([r14]), on: pairID, .left, model: model)
        r.check(said == .filled, "D: the filled half takes no drop")
        // A file gone since the grid listed it (the cell still says it is there): refused once resolved.
        try? fm.removeItem(at: r22Gone.url)
        said = await MacPairFill.drop(payload([r22Gone]), on: pairID, .right, model: model)
        r.check(said == .notConnected, "D: a picture whose file has gone: refused after the resolve, 'not connected' (\(said.map { "\($0)" } ?? "filled"))")
        r.check(model.library.frame(pairID)?.pair?.right == nil, "D: none of the refusals changed the pair")

        // The fill: a picture never developed, as one step of Undo.
        await model.history.drained()
        let stepsBefore = await steps(model, pairID)
        let editBefore = session.edit
        let r14HadFrame = r14.develop != nil
        said = await MacPairFill.drop(payload([r14]), on: pairID, .right, model: model)
        await model.history.drained()
        let stepsAfter = await steps(model, pairID)
        let filledWith = model.library.frame(pairID)?.pair?.right?.frame
        let r14Frame = store.frames(r14)
        r.check(said == nil && filledWith != nil && filledWith == r14Frame && !r14HadFrame,
                "D: r1-4, never developed, fills the right half; its frame made only now")
        r.check(model.library.frame(pairID)?.pair?.left?.frame == first, "D: the first picture stays where it was")
        r.check(stepsAfter == stepsBefore + 1, "D: one step of history (\(stepsBefore) → \(stepsAfter))")
        session.undo()
        _ = await until(3) { model.library.frame(pairID)?.pair?.right == nil }
        r.check(model.library.frame(pairID)?.pair?.right == nil && session.edit == editBefore, "D: one Undo returns to the empty half")
        session.redo()
        _ = await until(3) { model.library.frame(pairID)?.pair?.right != nil }
        r.check(model.library.frame(pairID)?.pair?.right?.frame == r14Frame, "D: Redo fills it again")

        // Two drops racing for one half: the first to be resolved fills it, the second is refused as filled.
        session.undo()
        _ = await until(3) { model.library.frame(pairID)?.pair?.right == nil }
        guard let r13 = cell("r1-3.jpg") else { return r.check(false, "D: r1-3") }
        let slow: MacPairFill.Resolve = { id in try? await Task.sleep(for: .milliseconds(600)); return try await store.frames(for: [id], focus: id).frames[id] }
        let quick: MacPairFill.Resolve = { id in try? await Task.sleep(for: .milliseconds(150)); return try await store.frames(for: [id], focus: id).frames[id] }
        async let one = MacPairFill.drop(payload([r13]), on: pairID, .right, model: model, resolve: slow)
        async let other = MacPairFill.drop(payload([r14]), on: pairID, .right, model: model, resolve: quick)
        let (late, early) = await (one, other)
        r.check(early == nil && late == .filled && model.library.frame(pairID)?.pair?.right?.frame == r14Frame,
                "D: two drops race for the right half: the first resolved fills it, the other is refused (\(late.map { "\($0)" } ?? "filled too"))")

        // Trap 34: an export batch holding the pair refuses the fill.
        session.undo()
        _ = await until(3) { model.library.frame(pairID)?.pair?.right == nil }
        var recipe = ExportRecipe(); recipe.format = .png; recipe.size = .longEdge(2400)
        let held = [first, second, first, second, pairID]
        model.exporter.start(held, recipe: recipe)
        _ = await until(5) { model.exporter.isExporting }
        let holds = model.historyRefusal(pairID) != nil
        said = await MacPairFill.drop(payload([r14]), on: pairID, .right, model: model)
        r.check(!holds || (said == .exporting && model.library.frame(pairID)?.pair?.right == nil),
                "D: while an export batch holds the pair the drop is refused (held \(holds), \(said.map { "\($0)" } ?? "filled"))")
        if !holds { r.note("D: the export finished before the drop could be tried; trap 34's case was not reached") }
        _ = await until(120) { model.exporter.batch?.finished ?? true }
        said = await MacPairFill.drop(payload([r14]), on: pairID, .right, model: model)
        r.check(said == nil, "D: once the batch has ended the same drop fills the half")

        // A. The canvas against the export of the pair after the drop (trap 33).
        // The fill's one develop: let it land (a 2-frame JPEG pair is well under a second here).
        try? await Task.sleep(for: .seconds(3))
        for _ in 0..<300 where session.developedCGImage == nil { try? await Task.sleep(for: .milliseconds(100)) }
        if let canvas = session.developedCGImage {
            let edge = max(canvas.width, canvas.height)
            try? UIImage(cgImage: canvas).pngData()?.write(to: out.appending(path: "canvas.png"))
            if let file = await exported(model, pairID, longEdge: edge, as: out.appending(path: "export.png")) {
                let d = difference(canvas, file)
                r.check(d.mean <= 3 && d.worst <= 10, String(format: "A: the canvas is the export of the pair (16x16 block means: mean %.2f, worst %.2f codes; %dx%d against %dx%d)",
                                                             d.mean, d.worst, canvas.width, canvas.height, file.width, file.height))
            } else { r.check(false, "A: the export of the pair after the drop landed") }
        } else { r.check(false, "A: the pair's page developed") }

        // For the relaunch.
        if let p = model.library.frame(pairID)?.pair, let left = p.left?.frame, let right = p.right?.frame,
           let data = try? JSONEncoder().encode(Made(pair: pairID, left: left, right: right)) {
            try? data.write(to: out.appending(path: "made.json"))
        }
        model.library.flush()
    }

    static func reopen(_ model: AppServices, _ r: Report, run1: URL) async {
        guard let data = try? Data(contentsOf: run1.appending(path: "made.json")), let made = try? JSONDecoder().decode(Made.self, from: data) else {
            return r.check(false, "R: run 1's record")
        }
        _ = await until(20) { model.library.frame(made.pair) != nil }
        let pair = model.library.frame(made.pair)?.pair
        r.check(pair?.left?.frame == made.left && pair?.right?.frame == made.right,
                "R: after a relaunch the pair holds the frame dropped in, in the half it was dropped on")
        let session = model.session(for: made.pair)
        session.enter(); session.open()
        r.check(!session.canUndo || session.edit.params.pairSplit == pair?.split, "R: the pair's page opens on the pair as kept")
    }

    // MARK: - small things

    static func steps(_ model: AppServices, _ id: UUID) async -> Int {
        (try? await model.history.ask("pair entry check") { try await $0.listing(id) })?.steps.count ?? 0
    }

    private static func exported(_ model: AppServices, _ id: LibraryFrame.ID, longEdge: Int, as file: URL) async -> CGImage? {
        var recipe = ExportRecipe()
        recipe.format = .png
        recipe.size = .longEdge(longEdge)
        model.exporter.start([id], recipe: recipe)
        for _ in 0..<1200 {
            if let b = model.exporter.batch, b.finished { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let url = model.exporter.batch?.files.first,
              let src = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.copyItem(at: url, to: file)
        return image
    }

    /// Two pictures as 16 x 16 block means in sRGB codes (`MacLayersCheck`'s measure): the mean difference, the worst block's.
    private static func difference(_ a: CGImage, _ b: CGImage) -> (mean: Double, worst: Double) {
        func blocks(_ image: CGImage, side: Int = 16) -> [Double]? {
            var px = [UInt8](repeating: 0, count: side * side * 4)
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: &px, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return (0..<(side * side)).flatMap { [Double(px[4 * $0]), Double(px[4 * $0 + 1]), Double(px[4 * $0 + 2])] }
        }
        guard let x = blocks(a), let y = blocks(b) else { return (255, 255) }
        var sum = 0.0, worst = 0.0
        for i in 0..<(x.count / 3) {
            let d = (abs(x[3 * i] - y[3 * i]) + abs(x[3 * i + 1] - y[3 * i + 1]) + abs(x[3 * i + 2] - y[3 * i + 2])) / 3
            sum += d; worst = max(worst, d)
        }
        return (sum / Double(x.count / 3), worst)
    }
}

private extension CatalogSourcesStore {
    /// A row's frame, as the store's index has it now (the row read before the frame was made says none).
    func frames(_ row: MacImage) -> LibraryFrame.ID? {
        refreshDevelopInfo()
        return images.first { $0.id == row.id }?.develop?.frameID
    }
}
#endif
