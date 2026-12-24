//  MacRelinkCheck.swift — a debug build's proof of Locate Missing Originals (design/2.5.0/DESIGN.md §3,
//  `Mac/Library/MacRelink.swift`), in the running app, against the helper the app bundles.
//
//      CFFIXED_USER_HOME=<scratch> SpektraLab --library real --defaults-suite <name> \
//          --relink-check <dir> --relink-check-phase 1|2 --relink-check-files <RAW> <RAW> <RAW> <RAW> \
//          [--relink-check-break frames|verify|all-matching|journal]
//
//  `tools/relink_check.sh` runs phase 1, then phase 2 in the same scratch home: the relaunch. Each writes
//  `<dir>/report-<phase>.json` and exits 0 when every check passes. Phase 1:
//  A. **A catalog of real pictures**: copies of the first RAWs of `curated_RAW_test` in `Old Disk/Trip` (one with a name that needs
//     escaping) and `Trip/Day 2` (nested), `Old Disk/Other` beside it, `Fail` (and `Fail/Sub`), `Crash`, and `Many`
//     (2,000 small JPEGs), each kept in step. Frames made; two edited through their history, one rated, one labelled,
//     two in an album, one with a second variant (Clone Variant), two made a half-frame pair, one developed and kept.
//  B. **Moved on disk**: `Trip`, `Fail`, `Crash` and `Many` moved to `New Disk/` (one picture of Trip deleted first);
//     Other stays. The rows read not connected; the menu's item is offered on them and not on Other's.
//  C. **Refused before the sheet**: during Develop with Defaults (the rule between jobs), a Capture One source.
//  D. **The window**: one row for Trip (Day 2 is inside it); the chosen folder looked in: an empty folder (none found,
//     refused), the old place, a folder inside it, a folder that is another location of the catalog (each refused before
//     the helper is asked), then the right one: 4 of 5 found, 1 will stay missing. Drawn.
//  E. **Relinked**: Trip and Day 2 moved, Other not (the helper's `all_matching` default would have moved it); every
//     picture's image uuid, variants, rating, label, albums; every frame's id, edit, history and file; the pair's frames;
//     the kept develop still current (the stamp holds no path); the rows, the tree and the join read again; no journal.
//  F. **Again**: a second relink of the connected folder refused; moved back to its first place and relinked there, then
//     forward again; a folder that is no longer in the catalog (a stale row) refused.
//  G. **A failure half way**: Fail's second location's call fails: the first is put back, the frames do not move, the row
//     says so; then it relinks.
//  H. **Thousands, and Settings' way in**: Many from Settings' Locate…: looked in off the main actor (the main actor's
//     longest stall sampled), cancelled half way (nothing changes), looked in again and relinked.
//  I. **A quit between the helper and the frames**: Crash relinked with the app quitting right after the helper wrote.
//  Phase 2 (the relaunch): the journal's entry recovered (Crash's frame follows its file), and every identity of A read
//  again from the stores as they were written; then a relinked RAW developed and exported, and the export's decode read
//  the file at its new place (the old one is not there).
//
//  `--relink-check-break` puts back a broken rule (MacRelink.broken): each must turn its phase red. Not in a release build.

#if DEBUG
import CoreGraphics
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

@MainActor
enum MacRelinkCheck {
    typealias Report = MacHistoryCheck.Report

    static func startIfAsked(model: AppServices, arguments: [String] = CommandLine.arguments) {
        guard let i = arguments.firstIndex(of: "--relink-check") else { return }
        setvbuf(stdout, nil, _IOLBF, 0)
        guard i + 1 < arguments.count, arguments[i + 1].hasPrefix("/") else {
            print("relink-check: FAIL --relink-check takes an absolute folder"); exit(2)
        }
        let out = URL(fileURLWithPath: arguments[i + 1])
        let phase = arguments.firstIndex(of: "--relink-check-phase").flatMap { Int(arguments[$0 + 1]) } ?? 1
        let files = arguments.firstIndex(of: "--relink-check-files").map { arguments[($0 + 1)...].prefix { !$0.hasPrefix("--") }.map { URL(fileURLWithPath: $0) } } ?? []
        MacRelink.breakRule = arguments.firstIndex(of: "--relink-check-break").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
        Task {
            try? await Task.sleep(for: .seconds(2))
            let r = Report()
            r.prefix = "relink-check"
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            if let b = MacRelink.breakRule { r.note("broken", ["rule": b]) }
            func finish() {
                let report: [String: Any] = ["phase": phase, "steps": r.steps, "failures": r.failures, "checks": r.checks, "passed": r.failures.isEmpty]
                if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                    try? data.write(to: out.appending(path: "report-\(phase).json"))
                }
                print("relink-check: phase \(phase): \(r.checks) checks, \(r.failures.count) failures")
            }
            guard ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"]?.isEmpty == false else {
                r.check(false, "CFFIXED_USER_HOME is set: refused to run")
                finish(); exit(1)
            }
            // I's quit: what phase 1 found is written, and the app leaves at once as a crash would, the frames not moved
            // and the library not written again.
            MacRelink.quitNow = {
                r.note("I: the app quits right after the helper wrote")
                finish()
                exit(r.failures.isEmpty ? 0 : 1)
            }
            if phase == 1 { await one(model, r, out: out, files: files) } else { await two(model, r, out: out) }
            finish()
            model.library.flush()
            await model.macLibrary.host.shutdown()
            exit(r.failures.isEmpty ? 0 : 1)
        }
    }

    // MARK: what is compared across the relaunch

    struct Snap: Codable {
        struct Frame: Codable, Equatable { var path: String; var edit: String; var steps: Int; var variant: String? }
        struct Image: Codable, Equatable {
            var path: String; var variants: [String]; var ratings: [Int]; var labels: [Int?]; var albums: [String]
        }
        var source: UUID
        var frames: [String: Frame] = [:]
        var images: [String: Image] = [:]
        var pair: String?
        var pairFrames: [String] = []
        /// The frame a quit left behind (I), and where its file is now.
        var crashFrame: String?
        var crashPath: String?
        /// A relinked RAW's frame for phase 2's develop and export, and its old place.
        var exportFrame: String?
        var exportOld: String?
    }

    static func editText(_ e: FrameEdit) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return (try? enc.encode(e)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    static func steps(_ model: AppServices, _ id: UUID) async -> Int {
        (try? await model.history.ask("relink-check") { try await $0.listing(id)?.steps.count ?? 0 }) ?? -1
    }

    static func frameSnap(_ model: AppServices, _ ids: [LibraryFrame.ID]) async -> [String: Snap.Frame] {
        var out: [String: Snap.Frame] = [:]
        for id in ids {
            guard let f = model.library.frame(id) else { continue }
            out[id.uuidString] = .init(path: f.picture.fileURL?.path ?? "", edit: editText(f.edit), steps: await steps(model, id),
                                       variant: f.variant)
        }
        return out
    }

    static func imageSnap(_ store: CatalogSourcesStore, _ s: MacSource, _ images: [String]) async -> [String: Snap.Image] {
        var out: [String: Snap.Image] = [:]
        guard let h = try? await store.handle(s) else { return out }
        for u in images {
            guard let d = try? await store.client.image(h, u) else { continue }
            out[u] = .init(path: d.path, variants: d.variants.map(\.uuid), ratings: d.variants.map { $0.rating ?? 0 },
                           labels: d.variants.map(\.colorTag), albums: (d.albums ?? []).compactMap(\.name).sorted())
        }
        return out
    }

    static func snapURL(_ out: URL) -> URL { out.appending(path: "identity.json") }

    // MARK: helpers

    private static func until(_ s: Double, every ms: Int = 100, _ done: () -> Bool) async -> Bool { await MacHistoryCheck.until(s, every: ms, done) }
    private static func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    /// A 32 px JPEG, for Many.
    static func tinyJPEG(_ url: URL, shade: Int) {
        let w = 32, h = 24
        var px = [UInt8](repeating: UInt8(shade % 255), count: w * h * 4)
        for i in stride(from: 3, to: px.count, by: 4) { px[i] = 255 }
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let image = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    }

    static func locations(_ store: CatalogSourcesStore, _ s: MacSource) async -> [MacRelinkPlan.Location] {
        (try? await store.relinkLocations(s).locations) ?? []
    }

    static func loc(_ all: [MacRelinkPlan.Location], _ path: URL) -> MacRelinkPlan.Location? {
        MacRelinkPlan.location(ofDir: path.path, in: all)
    }

    /// The source's rows, every page, from All Images.
    static func rows(_ store: CatalogSourcesStore) async -> [MacImage] {
        await store.select(collection: store.tree.defaultSelection)
        await store.loadAll()
        return store.images
    }

    /// The sheet's row reaching a state.
    static func rowState(_ id: String) -> MacRelink.Row.State? { MacRelink.shared.rows.first { $0.id == id }?.state }
    static func settled(_ id: String) -> Bool {
        switch rowState(id) { case .looking?, .relinking?, nil: false; default: true }
    }

    // MARK: phase 1

    static func one(_ model: AppServices, _ r: Report, out: URL, files: [URL]) async {
        let store = model.macLibrary
        let library = model.library
        let fm = FileManager.default
        let relink = MacRelink.shared
        relink.model = model
        guard files.count >= 4 else { r.check(false, "four RAWs given (\(files.count))"); return }
        await store.start()
        if store.move.showsPage { store.move.notNow(); await pause(1) }
        do {
            // A. The folders, the catalog, the edits.
            let work = out.appending(path: "work")
            try? fm.removeItem(at: work)
            let old = work.appending(path: "Old Disk"), new = work.appending(path: "New Disk")
            let trip = old.appending(path: "Trip"), day2 = trip.appending(path: "Day 2"), other = old.appending(path: "Other")
            let fail = old.appending(path: "Fail"), failSub = fail.appending(path: "Sub"), crash = old.appending(path: "Crash")
            let many = old.appending(path: "Many")
            for d in [day2, other, failSub, crash, many, new] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
            let odd = "a b #%&'[1] été.\(files[0].pathExtension)"
            let place: [(URL, URL)] = [
                (files[0], trip.appending(path: "t0.\(files[0].pathExtension)")),
                (files[1], trip.appending(path: "t1.\(files[1].pathExtension)")),
                (files[0], trip.appending(path: odd)),
                (files[1], trip.appending(path: "gone.\(files[1].pathExtension)")),
                (files[2], day2.appending(path: "d2.\(files[2].pathExtension)")),
                (files[3], other.appending(path: "o.\(files[3].pathExtension)")),
                (files[0], fail.appending(path: "f.\(files[0].pathExtension)")),
                (files[1], failSub.appending(path: "fs.\(files[1].pathExtension)")),
                (files[0], crash.appending(path: "c.\(files[0].pathExtension)")),
            ]
            for (from, to) in place { try fm.copyItem(at: from, to: to) }
            let manyCount = 2000
            for k in 0..<manyCount { tinyJPEG(many.appending(path: String(format: "m%04d.jpg", k)), shade: k) }
            let made = try await store.newCatalog(named: "Relink", in: work)
            for d in [trip, other, fail, crash, many] { try await store.addFolder(d, to: made.id) }
            guard let s = store.sources.first(where: { $0.id == made.id }) else { r.check(false, "A: the catalog is listed"); return }
            await store.select(source: s.id)
            var all = await rows(store)
            _ = await until(60) { store.images.count >= place.count + manyCount }
            all = await rows(store)
            func row(_ name: String) -> MacImage? { all.first { $0.fileName == name && $0.variant == nil } ?? all.first { $0.fileName == name } }
            let names = place.map(\.1.lastPathComponent)
            let picked = names.compactMap(row)
            r.note("A: the catalog", ["rows": all.count, "pictures": picked.count])
            r.check(picked.count == place.count, "A: the nine pictures and \(manyCount) small ones are rows (\(all.count))")
            guard picked.count == place.count else { return }
            let t0 = picked[0], t1 = picked[1], tOdd = picked[2], d2 = picked[4], o = picked[5], c = picked[8]
            let framed = try await store.frames(forRows: picked)
            guard let f0 = framed[t0.id], let f1 = framed[t1.id], let fOdd = framed[tOdd.id], let fd2 = framed[d2.id],
                  let fo = framed[o.id], let fc = framed[c.id], let ff = framed[picked[6].id] else {
                r.check(false, "A: frames made for the pictures"); return
            }
            model.change(f0, as: .develop, .adjustment) { $0.params.exposureCompensationEV = 0.7 }
            model.change(f1, as: .develop, .adjustment) { $0.geometry.quarterTurns = 1 }
            model.change(fc, as: .develop, .adjustment) { $0.params.exposureCompensationEV = -0.3 }
            try await store.setRating(4, for: [t0.id])
            try await store.setColorLabel(.red, for: [t1.id])
            let h = try await store.handle(s)
            let album = try await store.client.newAlbum(h, name: "Keepers")
            guard let albumID = album.collection else { r.check(false, "A: the album is made"); return }
            try await store.client.addToAlbum(h, album: albumID, images: [t0.id.image, d2.id.image])
            let variant = try await store.newVariant(of: t0.id, clone: true)
            guard let pair = model.makePair(f1, fd2) else { r.check(false, "A: the half-frame pair is made"); return }
            model.develop(f0)
            _ = await until(180) { library.frame(f0)?.shownDevelop != nil && library.frame(f0)?.develop.isBusy == false }
            await MacMasksCheck.settle(model)
            library.flush()
            let kept = library.frame(f0)?.shownDevelop?.stamp
            r.check(kept != nil, "A: one picture developed and its develop kept")
            let frameIDs = [f0, f1, fOdd, fd2, fo, fc, ff, variant.frame]
            var snap = Snap(source: s.id)
            snap.frames = await frameSnap(model, frameIDs)
            snap.images = await imageSnap(store, s, picked.map(\.id.image))
            snap.pair = pair.uuidString
            snap.pairFrames = library.frame(pair)?.composedOf.map(\.uuidString) ?? []
            r.note("A: the identities", ["frames": snap.frames.count, "images": snap.images.count, "history_f0": snap.frames[f0.uuidString]?.steps ?? -1,
                                         "variant": variant.variant, "pair": snap.pairFrames])
            r.check(snap.frames[f0.uuidString]?.steps ?? 0 > 0 && snap.images[t0.id.image]?.variants.count == 2
                    && snap.images[t0.id.image]?.albums.contains("Keepers") == true && snap.pairFrames.count == 2,
                    "A: an edit with history, a second variant, an album and a pair to keep")

            // B. Moved on disk.
            try fm.removeItem(at: trip.appending(path: "gone.\(files[1].pathExtension)"))
            for d in [trip, fail, crash, many] { try fm.moveItem(at: d, to: new.appending(path: d.lastPathComponent)) }
            let nTrip = new.appending(path: "Trip"), nFail = new.appending(path: "Fail"), nCrash = new.appending(path: "Crash")
            let nMany = new.appending(path: "Many")
            all = await rows(store)
            let tripRows = all.filter { $0.url.path.contains("/Old Disk/Trip/") }
            let otherRows = all.filter { $0.url.path.contains("/Old Disk/Other/") }
            r.check(!tripRows.isEmpty && tripRows.allSatisfy(\.isOffline) && otherRows.allSatisfy { !$0.isOffline },
                    "B: the moved folder's pictures read not connected, the one beside it connected (\(tripRows.filter(\.isOffline).count) of \(tripRows.count))")
            r.check(MacLocateItem.offers(tripRows) && !MacLocateItem.offers(otherRows) && MacLocateItem.offers(otherRows + [tripRows[0]]),
                    "B: Locate Missing Originals… is offered where a chosen picture is missing, and only there")

            // C. Refused before the sheet: during Develop with Defaults, and for Capture One.
            let batch = MacBatchDevelop.shared
            let started = batch.start(.chosen(otherRows), expected: otherRows.count, defaults: MacBatchDevelop.defaults(model.settings),
                                      store: store, model: model)
            if started == nil, batch.isRunning {
                MacLibraryActions.shared.refusal = nil
                relink.ask(chosen: tripRows, store: store, model: model)
                let during = await store.relinkFolder(source: s.id, root: "any", to: nTrip)
                r.check(relink.asking == nil && MacLibraryActions.shared.refusal == L("Develop with Defaults is running. Missing originals can be located when it has finished.")
                        && during == .refused(L("Develop with Defaults is running. Missing originals can be located when it has finished.")),
                        "C: refused while Develop with Defaults runs, with the reason (\(MacLibraryActions.shared.refusal ?? "none"))")
                batch.stop()
                MacLibraryActions.shared.refusal = nil
                MacLibraryActions.shared.refusalTitle = nil
            } else {
                r.check(false, "C: a Develop with Defaults batch starts for the refusal (\(started ?? "not running"))")
            }
            _ = await until(30) { !batch.isRunning }
            await MacMasksCheck.settle(model)
            var c1 = s
            c1.kind = .captureOneCatalog
            r.check(MacRelink.refusal(for: c1) == L("Locate these pictures in Capture One, then choose Read Again."),
                    "C: a Capture One catalog is sent to Capture One's Locate")

            // D. The window.
            relink.ask(chosen: tripRows + otherRows, store: store, model: model)
            _ = await until(20) { relink.asking != nil }
            var locs = await locations(store, s)
            guard let tripLoc = loc(locs, trip) else { r.check(false, "D: the helper has Trip's location"); return }
            r.check(relink.asking?.missing == Set(tripRows.map(\.id.image)).count && relink.rows.map(\.id) == [tripLoc.uuid]
                    && relink.rows.first?.chosen == Set(tripRows.map(\.id.image)).count,
                    "D: one row, Trip, for the missing pictures in Trip and Trip/Day 2 (\(relink.rows.map(\.location.dir)))")
            await pause(0.8)
            if let page = MacExportPreviewCheck.drawnPage(of: MacLocateWindow.window) { MacExportPreviewCheck.write(page, out.appending(path: "sheet-asked.png")) }
            func look(_ url: URL) async -> MacRelink.Row.State? {
                relink.look(tripLoc.uuid, in: url)
                _ = await until(30, every: 20) { settled(tripLoc.uuid) }
                return rowState(tripLoc.uuid)
            }
            let empty = work.appending(path: "Empty")
            try fm.createDirectory(at: empty, withIntermediateDirectories: true)
            r.check(await look(empty) == .refused(empty, L("None of this folder’s pictures are in the chosen folder.")),
                    "D: a folder holding none of them is refused (\(String(describing: rowState(tripLoc.uuid))))")
            r.check(await look(trip) == .refused(trip, MacRelink.words(.sameFolder)), "D: the old place is refused")
            r.check(await look(trip.appending(path: "Day 2")) == .refused(trip.appending(path: "Day 2"), MacRelink.words(.insideOldFolder)),
                    "D: a folder inside the old place is refused")
            if case .refused(_, let why)? = await look(other) {
                r.check(why == MacRelink.words(.belongsToAnother(other.path)), "D: a folder that is another location of the catalog is refused (\(why))")
            } else { r.check(false, "D: a folder that is another location of the catalog is refused (\(String(describing: rowState(tripLoc.uuid))))") }
            let found = await look(nTrip)
            r.check(found == .found(nTrip, .init(found: 4, total: 5, notFound: ["gone.\(files[1].pathExtension)"])),
                    "D: the right folder: 4 of 5 found, the deleted one will stay missing (\(String(describing: found)))")
            r.check(relink.relinkable == 1, "D: Relink 1 Folder is enabled")
            await pause(0.8)
            if let page = MacExportPreviewCheck.drawnPage(of: MacLocateWindow.window) { MacExportPreviewCheck.write(page, out.appending(path: "sheet-found.png")) }

            // E. Relinked.
            await relink.relinkAll()
            r.check(rowState(tripLoc.uuid).map { if case .relinked = $0 { true } else { false } } == true && relink.isDone,
                    "E: the row reads Relinked and the button Done (\(String(describing: rowState(tripLoc.uuid))))")
            await pause(0.8)
            if let page = MacExportPreviewCheck.drawnPage(of: MacLocateWindow.window) { MacExportPreviewCheck.write(page, out.appending(path: "sheet-relinked.png")) }
            relink.close()
            await pause(0.5)
            locs = await locations(store, s)
            let now = Dictionary(locs.map { ($0.uuid, $0) }, uniquingKeysWith: { a, _ in a })
            r.check(now[tripLoc.uuid]?.dir == MacRelinkPlan.key(nTrip.path) && now[tripLoc.uuid]?.online == true,
                    "E: Trip's location is its new folder (\(now[tripLoc.uuid]?.dir ?? "gone"))")
            r.check(loc(locs, nTrip.appending(path: "Day 2"))?.online == true && loc(locs, day2) == nil,
                    "E: Trip/Day 2 moved with it")
            r.check(loc(locs, other)?.online == true && loc(locs, other)?.relinked == false && loc(locs, new.appending(path: "Other")) == nil,
                    "E: Other, beside it, did not move (the helper's all_matching would have moved it)")
            r.check(loc(locs, fail)?.relinked == false && loc(locs, crash)?.relinked == false, "E: the other missing folders did not move")
            await identity(model, store, s, snap, r, "E", expect: { old in
                old.replacingOccurrences(of: trip.path + "/", with: nTrip.path + "/")
            })
            r.check(library.frame(f0)?.shownDevelop?.stamp == kept && model.darkroom.needsDevelop(library.frame(f0)!) == false,
                    "E: the kept develop is still the frame's current one (its stamp holds no path)")
            all = await rows(store)
            let after = all.filter { $0.url.path.hasPrefix(nTrip.path + "/") }
            r.check(Set(after.map(\.id.image)).count == 5 && after.filter { $0.fileName != "gone.\(files[1].pathExtension)" }.allSatisfy { !$0.isOffline }
                    && after.first(where: { $0.fileName == "t0.\(files[0].pathExtension)" && $0.isPrimaryVariant })?.develop?.frameID == f0
                    && after.first(where: { $0.variant == variant.variant })?.develop?.frameID == variant.frame,
                    "E: the grid reads the rows again: at the new place, connected, joined to their frames (\(after.count) cells)")
            r.check(store.tree.all.contains { $0.kind == .folder && $0.folder?.path == nTrip.path }
                    && !store.tree.all.contains { $0.kind == .folder && $0.folder?.path == trip.path },
                    "E: the tree reads the folder at its new place")
            r.check(!fm.fileExists(atPath: MacRelinkJournal.url.path), "E: no journal entry is left")
            r.check(store.watchedFolders.contains { $0.url.path == nTrip.path && $0.isOnline },
                    "E: the kept folder is connected at its new place")

            // F. Again: connected; back to the first place; forward; a stale row.
            let again = await store.relinkFolder(source: s.id, root: tripLoc.uuid, to: nTrip)
            r.check(again == .refused(MacRelink.words(.connected)) && !MacLocateItem.offers(after.filter { !$0.isOffline }),
                    "F: a second relink of the connected folder is refused, and not offered (\(again))")
            try fm.moveItem(at: nTrip, to: trip)
            let back = await store.relinkFolder(source: s.id, root: tripLoc.uuid, to: trip)
            r.check(back == .relinked(frames: 6) && library.frame(f0)?.picture.fileURL?.path == trip.appending(path: "t0.\(files[0].pathExtension)").path,
                    "F: moved back, it relinks to its first place (\(back))")
            try fm.moveItem(at: trip, to: nTrip)
            let forward = await store.relinkFolder(source: s.id, root: tripLoc.uuid, to: nTrip)
            r.check(forward == .relinked(frames: 6), "F: and forward again (\(forward))")
            let stale = await store.relinkFolder(source: s.id, root: "no-such-location", to: nTrip)
            r.check(stale == .refused(L("This folder is no longer in the catalog.")), "F: a stale row is refused (\(stale))")

            // G. A failure half way: Fail and Fail/Sub, the second call failing.
            locs = await locations(store, s)
            guard let failLoc = loc(locs, fail), let subLoc = loc(locs, failSub) else { r.check(false, "G: Fail's locations"); return }
            let ffPath = library.frame(ff)?.picture.fileURL?.path
            MacRelink.failAfter = 1
            let half = await store.relinkFolder(source: s.id, root: failLoc.uuid, to: nFail)
            locs = await locations(store, s)
            r.check(half.isRefused && loc(locs, fail)?.relinked == false && loc(locs, failSub)?.relinked == false
                    && library.frame(ff)?.picture.fileURL?.path == ffPath,
                    "G: the second call failing, the first is put back and the frames stay (\(half))")
            MacRelink.failAfter = 0
            let none = await store.relinkFolder(source: s.id, root: failLoc.uuid, to: nFail)
            let afterNone = await locations(store, s)
            r.check(none.isRefused && loc(afterNone, fail)?.relinked == false, "G: the first call failing, nothing moves (\(none))")
            MacRelink.failAfter = nil
            let ok = await store.relinkFolder(source: s.id, root: failLoc.uuid, to: nFail)
            let afterOK = await locations(store, s)
            r.check(ok == .relinked(frames: 2) && loc(afterOK, nFail.appending(path: "Sub"))?.uuid == subLoc.uuid,
                    "G: then it relinks, Sub with it (\(ok))")

            // H. Many from Settings' Locate…: thousands looked for off the main actor, cancelled, looked for again.
            locs = await locations(store, s)
            guard let manyLoc = loc(locs, many), let open = MacLocateMissingOriginals.openFolder else { r.check(false, "H: Many's location and Locate…"); return }
            // The page as a person meets it (the review of 2026-11-25): Settings › Library with Many not connected and its
            // Locate… beside it, drawn as the window holds it, for a person to read (not a check).
            SettingsRequest.next = .sources
            model.router.show(.settings)
            await pause(3)
            MacSettingsCheck.snapshot("settings-library-locate", out: out)
            model.router.dismissCover()
            _ = await until(10) { model.router.cover == nil }
            open(s.id, MacWatchedFolder(id: "x", url: many, collectionID: nil, isOnline: false, imageCount: manyCount, syncedAt: nil))
            _ = await until(20) { relink.asking != nil }
            r.check(relink.asking?.place == .settings && relink.rows.map(\.id) == [manyLoc.uuid], "H: Settings' Locate… opens the window on its folder")
            relink.look(manyLoc.uuid, in: nMany)
            relink.close()   // half way: cancelled with the window
            await pause(1)
            let afterClose = await locations(store, s)
            r.check(loc(afterClose, many)?.relinked == false && relink.asking == nil, "H: closed while it looks, nothing changes")
            open(s.id, MacWatchedFolder(id: "x", url: many, collectionID: nil, isOnline: false, imageCount: manyCount, syncedAt: nil))
            _ = await until(20) { relink.asking != nil }
            var longest = 0.0
            var last = Date()
            relink.look(manyLoc.uuid, in: nMany)
            while !settled(manyLoc.uuid) {
                try? await Task.sleep(for: .milliseconds(5))
                longest = max(longest, Date().timeIntervalSince(last))
                last = Date()
            }
            r.note("H: looked for \(manyCount)", ["longest_main_stall_ms": Int(longest * 1000), "load": load()])
            r.check(rowState(manyLoc.uuid) == .found(nMany, .init(found: manyCount, total: manyCount, notFound: [])),
                    "H: \(manyCount) of \(manyCount) found (\(String(describing: rowState(manyLoc.uuid))))")
            r.check(longest < 0.5, "H: the main actor was never held for the look (longest gap \(Int(longest * 1000)) ms)")
            await relink.relinkAll()
            relink.close()
            let afterMany = await locations(store, s)
            r.check(loc(afterMany, nMany)?.uuid == manyLoc.uuid, "H: Many relinked")

            // I. A quit between the helper's write and the frames'.
            locs = await locations(store, s)
            guard let crashLoc = loc(locs, crash) else { r.check(false, "I: Crash's location"); return }
            // As they are now, at their new places, and Crash's as it will be once the next launch has recovered it.
            snap.frames = await frameSnap(model, frameIDs)
            snap.images = await imageSnap(store, s, Array(snap.images.keys))
            snap.crashFrame = fc.uuidString
            snap.crashPath = nCrash.appending(path: "c.\(files[0].pathExtension)").path
            snap.frames[fc.uuidString]?.path = snap.crashPath ?? ""
            snap.images[c.id.image]?.path = snap.crashPath ?? ""
            snap.exportFrame = f1.uuidString
            snap.exportOld = trip.appending(path: "t1.\(files[1].pathExtension)").path
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(snap).write(to: snapURL(out))
            library.flush()
            MacRelink.quitAfterHelper = true
            _ = await store.relinkFolder(source: s.id, root: crashLoc.uuid, to: nCrash)
            r.check(false, "I: the app quit right after the helper wrote")
        } catch {
            r.check(false, "phase 1 stopped: \(error.localizedDescription)")
        }
    }

    nonisolated static func load() -> String {
        var l = [Double](repeating: 0, count: 3)
        return getloadavg(&l, 3) == 3 ? String(format: "%.1f %.1f %.1f", l[0], l[1], l[2]) : ""
    }

    /// Every frame and picture of `snap` as the stores hold them now: the same ids, edits, histories and variants, at
    /// the paths `expect` maps their old ones to.
    static func identity(_ model: AppServices, _ store: CatalogSourcesStore, _ s: MacSource, _ snap: Snap, _ r: Report, _ step: String,
                         expect: (String) -> String) async {
        let ids = snap.frames.keys.compactMap(UUID.init(uuidString:))
        let now = await frameSnap(model, ids)
        var wrong: [String] = []
        for (id, was) in snap.frames {
            guard let f = now[id] else { wrong.append("\(id): gone"); continue }
            if f.path != expect(was.path) { wrong.append("\(id): at \(f.path), not \(expect(was.path))") }
            if f.edit != was.edit { wrong.append("\(id): edit changed") }
            if f.steps != was.steps { wrong.append("\(id): history \(was.steps) → \(f.steps)") }
            if f.variant != was.variant { wrong.append("\(id): variant changed") }
        }
        r.check(wrong.isEmpty, "\(step): every frame keeps its id, edit, history and variant, its file at the new place (\(wrong.prefix(4)))")
        let images = await imageSnap(store, s, Array(snap.images.keys))
        var off: [String] = []
        for (u, was) in snap.images {
            guard let i = images[u] else { off.append("\(u): gone"); continue }
            if i.path != expect(was.path) { off.append("\(u): at \(i.path)") }
            if i.variants != was.variants || i.ratings != was.ratings || i.labels != was.labels || i.albums != was.albums {
                off.append("\(u): variants, ratings, labels or albums changed")
            }
        }
        r.check(off.isEmpty && images.count == snap.images.count,
                "\(step): every picture keeps its uuid, variants, rating, label and albums (\(off.prefix(4)))")
        if let p = snap.pair.flatMap(UUID.init(uuidString:)) {
            let pieces = model.library.frame(p)?.composedOf.map(\.uuidString) ?? []
            r.check(pieces == snap.pairFrames, "\(step): the half-frame pair holds the same two frames")
        }
        model.macLibrary.refreshDevelopInfo()
    }

    // MARK: phase 2, the relaunch

    static func two(_ model: AppServices, _ r: Report, out: URL) async {
        let store = model.macLibrary
        let library = model.library
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: snapURL(out)), let snap = try? JSONDecoder().decode(Snap.self, from: data) else {
            r.check(false, "2: phase 1's identities are there to compare"); return
        }
        await store.start()   // the journal's entry recovered here (`recoverRelinks`)
        if store.move.showsPage { store.move.notNow(); await pause(1) }
        guard let s = store.sources.first(where: { $0.id == snap.source }) else { r.check(false, "2: the catalog is listed again"); return }
        await store.select(source: s.id)
        r.check(!fm.fileExists(atPath: MacRelinkJournal.url.path), "2: the journal's entry was recovered and removed")
        if let id = snap.crashFrame.flatMap(UUID.init(uuidString:)), let path = snap.crashPath {
            r.check(library.frame(id)?.picture.fileURL?.path == path && library.frame(id)?.original == .available,
                    "2: the frame of the folder relinked as the app quit follows its file (\(library.frame(id)?.picture.fileURL?.path ?? "gone"))")
        }
        await identity(model, store, s, snap, r, "2", expect: { $0 })
        let all = await rows(store)
        r.check(all.filter { $0.url.path.contains("/New Disk/") && !$0.fileName.hasPrefix("gone") }.allSatisfy { !$0.isOffline }
                && all.contains { $0.fileName.hasPrefix("c.") && !$0.isOffline },
                "2: every relinked picture is connected after the relaunch")
        // A relinked RAW developed and exported: its decode reads the file at its new place.
        guard let id = snap.exportFrame.flatMap(UUID.init(uuidString:)), let f = library.frame(id), let new = f.picture.fileURL else {
            r.check(false, "2: the relinked RAW's frame"); return
        }
        r.check(!fm.fileExists(atPath: snap.exportOld ?? "/") && fm.fileExists(atPath: new.path), "2: the old place is empty, the new one holds the file")
        let before = EngineHost.rawDecodes.withLock { $0.count }
        guard await MacExportPreviewRawCheck.openPage(model, [id], r, "2") else { return }
        var recipe = ExportRecipe(format: .jpeg, size: .longEdge(1024), colour: .sRGB, destination: .files)
        recipe.quality = 90
        let file = await MacExportPreviewRawCheck.export(model, recipe: recipe)
        let decodes = EngineHost.rawDecodes.withLock { Array($0.dropFirst(before)) }
        r.note("2: the export", ["file": file.url?.lastPathComponent ?? file.why, "decodes": decodes.map { "\($0.purpose): \($0.path)" }])
        r.check(file.image != nil, "2: the relinked RAW is exported (\(file.why))")
        r.check(decodes.contains { $0.purpose == "export" } && decodes.allSatisfy { $0.path == new.path },
                "2: every decode, the export's among them, read the file at its new place")
        if let url = file.url { try? fm.copyItem(at: url, to: out.appending(path: "relinked-export.jpg")) }
        model.router.dismissAllSheets()
    }
}

extension MacRelinkOutcome {
    var isRefused: Bool { if case .refused = self { true } else { false } }
}
#endif
