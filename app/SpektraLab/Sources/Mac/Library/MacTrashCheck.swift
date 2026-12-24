//  MacTrashCheck.swift — a debug build's proof of the 废纸篓's two ways out (the owner, 2026-12-24), in the running app:
//  放回原处 and 删除… on a picture in it, 倾倒全部… on the row. `tools/trash_check.sh` runs it.
//
//      CFFIXED_USER_HOME=<scratch> SpektraLab --library real --defaults-suite <suite> --trash-check <dir> \
//          --trash-check-file <a.jpg> --trash-check-disk </Volumes/scratch disk> [--library-check-exit]
//
//  The pictures are copies on a disk image of the check's own, whose Trash goes with it: the person's is never touched.
//  Once in a SpektraLab catalog and once in a folder opened by itself. Not in a release build.

#if DEBUG
import Foundation

@MainActor
enum MacTrashCheck {
    static func startIfAsked(model: AppServices, arguments: [String] = CommandLine.arguments) {
        func path(_ flag: String) -> URL? {
            arguments.firstIndex(of: flag).flatMap { $0 + 1 < arguments.count ? URL(fileURLWithPath: arguments[$0 + 1]) : nil }
        }
        guard let out = path("--trash-check"), let picture = path("--trash-check-file"), let disk = path("--trash-check-disk") else { return }
        Task {
            try? await Task.sleep(for: .seconds(2))
            var failures = 0, checks = 0
            func check(_ ok: Bool, _ what: String) { checks += 1; if !ok { failures += 1 }; print("trash-check: \(ok ? "ok" : "FAIL") \(what)") }
            await model.macLibrary.start()
            for folder in [false, true] {
                do { try await run(model, picture, disk.appending(path: folder ? "Folder" : "Catalog"), out, folder: folder, check) }
                catch { check(false, "\(folder ? "folder" : "catalog"): \(error.localizedDescription)") }
            }
            check(CatalogSourcesStore.missingDisk(of: URL(fileURLWithPath: "/Volumes/No Such Disk/a/b.jpg")) == "No Such Disk"
                  && CatalogSourcesStore.missingDisk(of: disk.appending(path: "gone.jpg")) == nil
                  && CatalogSourcesStore.missingDisk(of: picture) == nil, "a picture on a disk that is not connected is told from one that is gone")
            print("trash-check: \(checks) checks, \(failures) failures")
            if arguments.contains("--library-check-exit") {
                model.library.flush()
                await model.macLibrary.host.shutdown()
                exit(failures == 0 ? 0 : 1)
            }
        }
    }

    private static func until(_ seconds: Double = 20, _ done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if done() { return true }; try? await Task.sleep(for: .milliseconds(100)) }
        return done()
    }

    private static func run(_ model: AppServices, _ picture: URL, _ card: URL, _ out: URL, folder: Bool, _ check: (Bool, String) -> Void) async throws {
        let store = model.macLibrary, actions = MacLibraryActions.shared, fm = FileManager.default, what = folder ? "folder" : "catalog"
        try fm.createDirectory(at: card, withIntermediateDirectories: true)
        for k in 1...6 { try fm.copyItem(at: picture, to: card.appending(path: "\(k).jpg")) }
        func there() -> [Int] { (1...6).filter { fm.fileExists(atPath: card.appending(path: "\($0).jpg").path) } }
        if folder {
            let s = try await store.open(card)
            if store.selectedSourceID != s.id { await store.select(source: s.id) }
        } else {
            let cat = try await store.newCatalog(named: "Trash", in: out)
            try await store.addFolder(card, to: cat.id)
        }
        await store.select(collection: store.tree.defaultSelection)
        guard await until(30, { store.total == 6 }) else { return check(false, "\(what): six pictures are listed (\(store.total))") }
        check(store.selectedSource?.kind == (folder ? .folder : .catalog) && store.selectedSource?.deletesFiles == true, "\(what): its pictures can be deleted")
        func trash() -> MacCollection? { store.tree.fixed.first { $0.kind == .trash } }
        func named(_ n: Int...) -> [MacImage] { store.images.filter { i in n.contains { "\($0).jpg" == i.fileName } } }
        try await store.setTrashed(true, for: named(1, 2, 3, 4, 5).map(\.id))
        check(await until { trash()?.imageCount == 5 && store.total == 1 } && there().count == 6, "\(what): five in the Trash, every file where it was")
        guard let row = trash() else { return check(false, "\(what): a Trash row") }
        await store.select(collection: row.id)
        _ = await until { store.total == 5 }
        MacWindowCapture.capture(named: "trash-\(what)")
        // 放回原处.
        actions.putBack(named(1), store: store)
        check(await until { trash()?.imageCount == 4 && store.total == 4 } && there().count == 6, "\(what): Put Back takes it out, its file untouched")
        // 删除….
        actions.askDiscard(named(2), store: store)
        check(actions.confirmingDiscard && there().count == 6, "\(what): Delete asks first")
        actions.confirmingDiscard = false
        actions.discard()
        check(await until { trash()?.imageCount == 3 && store.total == 3 } && there() == [1, 3, 4, 5, 6], "\(what): then its file goes, and no other (\(there()))")
        // 倾倒全部…, from another collection, with a search that hides every one of them.
        var q = store.query; q.text = "nothing has this name"
        await store.select(collection: store.tree.defaultSelection)
        await store.apply(q)
        actions.askEmpty(trash()?.imageCount ?? 0, store: store)
        check(actions.confirmingEmpty && actions.emptying == 3 && there().count == 5, "\(what): Empty Trash asks first, for three")
        actions.confirmingEmpty = false
        actions.empty()
        check(await until { (trash()?.imageCount ?? 0) == 0 && there().count == 2 } && there() == [1, 6], "\(what): then all of it goes, and nothing else (\(there()))")
        q.text = ""
        await store.apply(q)
        check(await until { store.total == 2 } && actions.refusal == nil, "\(what): the two that were never deleted are listed (\(store.total))")
    }
}
#endif
