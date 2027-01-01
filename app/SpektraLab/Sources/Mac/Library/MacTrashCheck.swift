// tools/trash_check.sh mounts one disposable APFS volume and launches a private
// Debug app twice. Hold only our own files open to see their actual destinations.
#if DEBUG
import UIKit
import ObjectiveC
import Darwin
import Foundation

@MainActor
enum MacTrashCheck {
    private enum CheckError: Error { case fixture(Int), noReview, scope }
    private static let fm = FileManager.default
    private static let actions = native ? MacLibraryActions.shared : MacLibraryActions()
    private static var checks = 0
    private static var failures = 0

    private static func check(_ ok: Bool, _ what: String) {
        checks += 1
        if !ok { failures += 1 }
        print("trash-check: \(ok ? "ok" : "FAIL") \(what)")
    }

    private static func until(_ seconds: Double = 10, _ done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(60))
        }
        return done()
    }

    private static func capture(_ name: String) async {
        try? await Task.sleep(for: .milliseconds(550))
        MacWindowCapture.capture(named: "trash-\(name)")
    }

    private static func volume(_ url: URL) -> dev_t? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_dev : nil
    }

    static func startIfAsked(model: AppServices, arguments: [String] = CommandLine.arguments) {
        guard let at = arguments.firstIndex(of: "--trash-check"), at + 1 < arguments.count else { return }
        let root = URL(fileURLWithPath: arguments[at + 1]).resolvingSymlinksInPath()
        guard root.deletingLastPathComponent().path == "/Volumes", root.lastPathComponent.hasPrefix("spk-trash-"),
              let device = volume(root), device != volume(URL(fileURLWithPath: "/Volumes")),
              device == volume(root.appending(path: "a.jpg")),
              CatalogSourcesStore.root.resolvingSymlinksInPath().path.hasPrefix(root.path + "/Home/"),
              Bundle.main.bundleIdentifier?.hasPrefix("com.spektralab.mac.check.") == true,
              arguments.contains("--defaults-suite"), arguments.contains("--library-check-exit") else {
            print("trash-check: FAIL requires a disposable mounted test volume and isolated Debug app")
            exit(2)
        }
        Task {
            try? await Task.sleep(for: .seconds(2))
            let store = model.macLibrary
            await store.start()
            @MainActor func scenario(_ label: String, _ exercise: @MainActor () async throws -> Void) async {
                guard !actions.trashBusy else { check(false, "previous operation still running"); return }
                do { try await exercise() }
                catch {
                    check(false, "\(label) \(error), \(store.total) total, \(store.images.count) loaded, \(actions.refusal ?? "-")")
                    actions.cancelTrash()
                    actions.refusal = nil
                    actions.refusalTitle = nil
                    store.pageSize = 1000
                    await store.apply(MacImageQuery())
                }
            }
            if arguments.contains("--trash-reopen") {
                await scenario("relaunch") { try await reopen(store, root) }
            } else if native {
                await scenario("native Delete and Empty") { try await nativeMoves(store, root) }
                await scenario("native catalog") { try await nativeCopy(store, root, session: false) }
                await scenario("native session") { try await nativeCopy(store, root, session: true) }
            } else {
                await scenario("catalog") { try await local(model, root, folder: false) }
                await scenario("folder") { try await local(model, root, folder: true) }
                await scenario("schema 3") { try await upgrade(store, root) }
                await scenario("Capture One catalog") { try await linked(model, root, session: false) }
                await scenario("Capture One session") { try await linked(model, root, session: true) }
                await scenario("shared original") { try await referenced(model, root) }
                check(CatalogSourcesStore.missingDisk(of: URL(fileURLWithPath: "/Volumes/No Such Disk/a.jpg")) == "No Such Disk"
                      && CatalogSourcesStore.missingDisk(of: root.appending(path: "gone.jpg")) == nil,
                      "distinguish a disconnected disk from a missing file")
            }
            model.library.flush()
            await store.host.shutdown()
            print("trash-check: \(checks) checks, \(failures) failures")
            exit(failures == 0 ? 0 : 1)
        }
    }

    @MainActor private struct Witness {
        let file: FileHandle
        let data: Data
        let url: URL
        let root: URL

        init(_ url: URL, _ root: URL) throws {
            guard url.resolvingSymlinksInPath().path.hasPrefix(root.path + "/"),
                  volume(url) == volume(root) else { throw CheckError.fixture(#line) }
            self.url = url
            self.root = root
            data = try Data(contentsOf: url)
            file = try FileHandle(forReadingFrom: url)
        }

        func moved() -> Bool {
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(file.fileDescriptor, F_GETPATH, &path) == 0 else { return false }
            let target = path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            return target.hasPrefix(root.path + "/.Trashes/") && !fm.fileExists(atPath: url.path)
                && (try? file.readToEnd()) == data
        }
    }

    private static func trash(_ store: CatalogSourcesStore) throws -> MacCollection {
        guard let row = store.tree.fixed.first(where: { $0.kind == .trash }) else { throw CheckError.fixture(#line) }
        return row
    }

    private static func reviewed(_ store: CatalogSourcesStore, rows: [MacImage]? = nil, line: Int = #line) async throws -> TrashReview {
        try await settle()
        if let rows { actions.deleteKey(rows, store: store) }
        else { actions.askEmpty(try trash(store), store: store) }
        guard await until(10, { !actions.trashBusy }), let review = actions.trashReview else {
            print("trash-check: review from \(line) refused \(actions.refusal ?? "-"), \(store.total) rows")
            throw CheckError.noReview
        }
        return review
    }

    private static func settle() async throws {
        guard await until(30, { !actions.trashBusy }) else { throw CheckError.scope }
        try? await Task.sleep(for: .milliseconds(170))
    }

    private static func history(_ model: AppServices, _ id: UUID) async -> Int {
        let listing = try? await model.history.ask("trash check") { try await $0.listing(id) }
        return listing?.steps.count ?? 0
    }

    private static func local(_ model: AppServices, _ root: URL, folder: Bool) async throws {
        let store = model.macLibrary, browser = MacLibraryBrowser.shared
        let name = folder ? "Folder" : "Card"
        let card = root.appending(path: name)
        func path(_ n: Int) -> URL { card.appending(path: "\(n).jpg") }
        func present() -> [Int] { (1...6).filter { fm.fileExists(atPath: path($0).path) } }
        func rows(_ names: Int...) -> [MacImage] {
            store.images.filter { row in names.contains { row.fileName == "\($0).jpg" } }
        }
        try fm.createDirectory(at: card, withIntermediateDirectories: false)
        for n in 1...6 { try fm.copyItem(at: root.appending(path: "a.jpg"), to: path(n)) }
        if folder { _ = try await store.open(card) }
        else {
            let catalog = try await store.newCatalog(named: "Catalog", in: root)
            try await store.addFolder(card, to: catalog.id)
        }
        await store.select(collection: store.tree.defaultSelection)
        guard await until(20, { store.total == 6 && store.images.count == 6 }),
              let source = store.selectedSource, let batch = store.tree.fixed.first(where: { $0.kind == .recentImports })?.children.first,
              let two = rows(2).first else { throw CheckError.fixture(#line) }
        check(store.supportsSystemTrash && source.kind == (folder ? .folder : .catalog), "\(name) supports the filesystem operation")
        _ = try await store.newVariant(of: two.id, clone: false)
        guard await until(10, { rows(2).count == 2 }) else { throw CheckError.fixture(#line) }
        let ids = rows(2).map(\.id)
        let frames = Set(try await store.frames(for: ids, focus: nil).frames.values)
        guard frames.count == 2, let primary = frames.first else { throw CheckError.fixture(#line) }
        var edit = FrameEdit.default
        edit.adjustments.exposure = 0.75
        _ = model.pasteOntoLibrary(SettingsClip(groups: [.light], settings: edit, sourceName: "Trash", sourceAspect: 1.5), onto: frames)
        await model.history.drained()
        let steps = await history(model, primary)
        let before = try Data(contentsOf: path(2))
        await store.select(collection: batch.id)
        guard await until(20, { store.images.count == 7 }) else { throw CheckError.fixture(#line) }
        let all = store.images.map(\.id)
        actions.deleteKey(store.images, store: store)
        try await settle()
        check(store.total == 0 && store.tree.find(batch.id) == nil && store.selectedCollectionID == store.tree.defaultSelection &&
              present().count == 6 && actions.trashReview == nil, "\(name) first move flags every image once and hides the empty import")
        try await store.setTrashed(false, for: all)
        let restored = await history(model, primary)
        check(steps > 0 && restored == steps && rows(2).count == 2 && store.tree.find(batch.id)?.imageCount == 6 &&
              frames.allSatisfy { model.library.frame($0)?.edit.adjustments.exposure == 0.75 } &&
              (try? Data(contentsOf: path(2))) == before, "\(name) restores both variants, edits, history, import and original")
        actions.deleteKey(rows(1, 2, 3, 4, 5), store: store)
        try await settle()
        let collection = try trash(store)
        await store.select(collection: collection.id)
        guard await until(10, { store.total == 5 && rows(2).count == 2 }) else { throw CheckError.fixture(#line) }
        actions.putBack(rows(1), store: store)
        try await settle()
        check(store.total == 4 && present().count == 6, "\(name) Put Back leaves files in place")
        let cancelled = try await reviewed(store, rows: rows(2))
        if !folder { await capture("delete") }
        actions.cancelTrash()
        actions.confirmTrash(cancelled, store: store)
        check(!actions.trashBusy && present().count == 6 && store.total == 4, "\(name) cancelled requests cannot be replayed")

        let visit = try await reviewed(store)
        await store.select(source: source.id)
        actions.confirmTrash(visit, store: store)
        await store.select(collection: collection.id)
        check(!actions.trashBusy && store.total == 4 && present().count == 6, "\(name) reselecting a source cancels its old confirmation")
        let members = try await reviewed(store)
        let three = rows(3).map(\.id)
        guard let first = all.first(where: { $0.image == two.id.image }) else { throw CheckError.fixture(#line) }
        try await store.setTrashed(false, for: three)
        try await store.setTrashed(true, for: three)
        actions.confirmTrash(members, store: store)
        check(!actions.trashBusy && store.total == 4 && present().count == 6, "\(name) a restore and re-trash invalidates an equal count")
        // A change behind the store's back, with the same count and same
        // source visit, can only be caught by re-reading the actual members.
        if !folder {
            let h = try await store.handle(source)
            guard let original = rows(3).first, let restored = all.first(where: { id in
                !store.images.contains(where: { $0.id.image == id.image })
            }) else { throw CheckError.fixture(#line) }
            let old = try await reviewed(store)
            actions.cancelTrash()
            try await store.client.trash(h, images: [original.id.image], trashed: false)
            try await store.client.trash(h, images: [restored.image], trashed: true)
            do {
                try await store.moveToSystemTrash(old)
                check(false, "equal-count membership change should invalidate Empty")
            } catch {
                check((error as? MacLibraryError) == TrashScope.changed && present().count == 6,
                      "a different member at the same count blocks the entire stale Empty")
            }
            try await store.client.trash(h, images: [restored.image], trashed: false)
            try await store.client.trash(h, images: [original.id.image], trashed: true)
            let oldPath = try await reviewed(store, rows: rows(3))
            actions.cancelTrash()
            let locations = try await store.client.locations(h)
            guard let location = locations.first(where: { $0.path == card.path }) else { throw CheckError.fixture(#line) }
            let another = root.appending(path: "Relinked")
            try fm.createDirectory(at: another, withIntermediateDirectories: false)
            try fm.copyItem(at: path(3), to: another.appending(path: "3.jpg"))
            _ = try await store.client.relink(h, location: location.uuid, to: another)
            do {
                try await store.moveToSystemTrash(oldPath)
                check(false, "changed target path should invalidate Delete")
            } catch {
                check((error as? MacLibraryError) == TrashScope.changed && present().count == 6 &&
                      fm.fileExists(atPath: another.appending(path: "3.jpg").path),
                      "a live relink protects the original and its new namesake")
            }
            _ = try await store.client.relink(h, location: location.uuid, to: nil)
        }

        let stale = try await reviewed(store, rows: rows(2))
        browser.selectNone()
        browser.selection = [first]
        actions.confirmTrash(stale, store: store)
        check(!actions.trashBusy && present().count == 6, "\(name) a selection change invalidates Delete")
        browser.selectNone()
        let changed = try await reviewed(store, rows: rows(2))
        actions.cancelTrash()
        model.library.update(primary) { $0.edit.adjustments.exposure = 1.25 }
        do {
            try await store.moveToSystemTrash(changed)
            check(false, "\(name) changed edit should block a stale confirmation")
        } catch {
            check((error as? MacLibraryError) == TrashScope.changed && present().count == 6 &&
                  model.library.frame(primary)?.edit.adjustments.exposure == 1.25, "\(name) new edit cancels the stale Delete")
        }
        model.library.update(primary) { $0.edit.adjustments.exposure = 0.75 }

        let exporting = try await reviewed(store, rows: rows(2))
        actions.cancelTrash()
        model.exporter.start([primary], recipe: ExportRecipe.builtIn[0])
        do {
            try await store.moveToSystemTrash(exporting)
            check(false, "\(name) export should have refused the request")
        } catch {
            check(model.exporter.isExporting && present().count == 6 && frames.allSatisfy { model.library.frame($0) != nil },
                  "\(name) active export retains originals and both edits")
        }
        model.exporter.stop()
        model.exporter.clear()
        guard await until(20, { frames.allSatisfy { model.library.frame($0)?.develop.isBusy == false } }) else { throw CheckError.fixture(#line) }
        let witness = try Witness(path(2), root)
        let hidden = rows(3).map(\.id)
        var filter = MacImageQuery()
        filter.text = "2.jpg"
        await store.apply(filter)
        guard rows(2).count == 2 else { throw CheckError.fixture(#line) }
        browser.selection = Set(rows(2).map(\.id) + hidden)
        let visible = browser.picked(in: browser.visibleCaptures(store.images))
        browser.selection = Set(visible.map(\.id))
        let selection = try await reviewed(store, rows: visible)
        check(selection.items.count == 1 && selection.items[0].image == two.id.image,
              "\(name) one request for two visible variants despite a hidden selection")
        actions.confirmTrash(selection, store: store)
        try await settle()
        check(witness.moved() && present() == [1, 3, 4, 5, 6] && actions.refusal == nil &&
              frames.allSatisfy { model.library.frame($0) == nil },
              "\(name) only the chosen file reached .Trashes, exact bytes, its two frames retired")
        let gone = await history(model, primary)
        check(gone == 0, "\(name) history removed only after successful move")

        await store.select(collection: store.tree.defaultSelection)
        filter.text = "not-a-hit"
        await store.apply(filter)
        store.pageSize = 1
        let empty = try await reviewed(store)
        check(empty.items.count == 3 && store.images.isEmpty, "\(name) Empty pages through all three hidden rows")
        if !folder { await capture("empty") }
        let success = try Witness(path(3), root)
        let offline = root.appending(path: "\(name)-offline.jpg")
        let replaced = root.appending(path: "\(name)-saved.jpg")
        try fm.moveItem(at: path(4), to: offline)
        try fm.moveItem(at: path(5), to: replaced)
        try fm.copyItem(at: replaced, to: path(5))
        actions.confirmTrash(empty, store: store)
        try await settle()
        store.pageSize = 1000
        let moved = success.moved()
        let names = present()
        let kept = fm.contentsEqual(atPath: replaced.path, andPath: path(5).path)
        check(moved && names == [1, 5, 6] && kept,
              "\(name) partial success moved one original, retained missing and byte-identical replacement (\(names))")
        check(actions.refusal?.contains(L("Moved \(1) of \(3) originals to macOS Trash.")) == true,
              "\(name) partial notice states the verified count (\(actions.refusal ?? "-"))")
        if !folder { await capture("refused") }
        actions.refusal = nil
        actions.refusalTitle = nil
        await store.apply(MacImageQuery())
        await store.synchronize(source.id)
        await store.select(collection: collection.id)
        check(store.total == 2 && rows(4, 5).count == 2, "\(name) both refusals survive rescan")
        try fm.moveItem(at: offline, to: path(4))
        await store.synchronize(source.id)
        await store.select(collection: collection.id)
        let retry = try await reviewed(store, rows: rows(4))
        let retryFile = try Witness(path(4), root)
        actions.confirmTrash(retry, store: store)
        try await settle()
        check(store.total == 1 && rows(5).count == 1 && retryFile.moved() && actions.refusal == nil,
              "\(name) a reconnected original can be retried without deleting the replacement")
        await store.select(collection: store.tree.defaultSelection)
        try fm.copyItem(at: root.appending(path: "a.jpg"), to: path(2))
        await store.synchronize(source.id)
        let refreshed = await until(10, {
            store.total == 3 && rows(1, 2, 6).count == 3 && rows(2).first?.id.image != two.id.image && rows(2).first?.develop == nil
        })
        check(refreshed, "\(name) new file at old path gets a fresh row and no old edit (\(store.images.map(\.fileName)))")
        if !folder { try await recipes(model, root, inputs: rows(1, 6)) }
    }

    /// The two editable composites have a recipe of their own. Moving one
    /// must not move either input or leave a placement that recreates it.
    private static func recipes(_ model: AppServices, _ root: URL, inputs: [MacImage]) async throws {
        let store = model.macLibrary
        guard inputs.count == 2 else { throw CheckError.fixture(#line) }
        let frames = try await store.frames(for: inputs.map(\.id), focus: nil).frames
        guard let a = frames[inputs[0].id], let b = frames[inputs[1].id] else { throw CheckError.fixture(#line) }
        for double in [false, true] {
            let new = double ? model.makeDouble(a, b) : model.makePair(a, b)
            guard let id = new, let made = model.library.frame(id) else { throw CheckError.fixture(#line) }
            let file = double ? CatalogSourcesStore.doubleFile(made) : CatalogSourcesStore.pairFile(made)
            func placed() -> Bool {
                let record = double ? CatalogSourcesStore.readDoubleRecord() : CatalogSourcesStore.readPairRecord()
                return record.placed[id.uuidString] != nil
            }
            guard await until(20, { placed() && store.images.contains { $0.url.path == file.path } }),
                  let cell = store.images.first(where: { $0.url.path == file.path }),
                  await until(20, { model.library.frame(id)?.develop.isBusy == false }) else { throw CheckError.fixture(#line) }
            // These recipe writers replace their own file as edits are saved.
            if double { store.doubleKept(id) } else { store.pairKept(id) }
            actions.deleteKey([cell], store: store)
            try await settle()
            await store.select(collection: try trash(store).id)
            let review = try await reviewed(store, rows: store.images.filter { $0.id == cell.id })
            let witness = try Witness(file, root)
            actions.confirmTrash(review, store: store)
            try await settle()
            check(witness.moved() && model.library.frame(id) == nil && !placed() && actions.refusal == nil &&
                  inputs.allSatisfy { fm.fileExists(atPath: $0.url.path) } && frames.values.allSatisfy { model.library.frame($0) != nil },
                  "\(file.pathExtension) moved to .Trashes, placement retired, both inputs intact")
            await store.select(collection: store.tree.defaultSelection)
        }
    }

    /// Optional foreground-independent check. Only inspect and press a button
    /// in this process's own matching alert, without moving the user's pointer.
    private static var native: Bool { CommandLine.arguments.contains("--trash-native") }

    /// AppKit's own key-equivalent dispatch for the *alert panel*, not
    /// the main window's UIKeyCommand. Do not send an event outside the app.
    private static func escape(_ panel: NSObject) -> Bool {
        let make = NSSelectorFromString("keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:")
        let send = NSSelectorFromString("performKeyEquivalent:")
        typealias Make = @convention(c) (AnyClass, Selector, UInt, CGPoint, UInt, Double, Int, AnyObject?, NSString, NSString, Bool, UInt16) -> Unmanaged<NSObject>?
        typealias Send = @convention(c) (NSObject, Selector, NSObject) -> Bool
        guard let cls = NSClassFromString("NSEvent"), let method = class_getClassMethod(cls, make),
              let number = panel.value(forKey: "windowNumber") as? Int, panel.responds(to: send) else { return false }
        let key = unsafeBitCast(method_getImplementation(method), to: Make.self)
        guard let event = key(cls, make, 10, .zero, 0, ProcessInfo.processInfo.systemUptime, number, nil,
                              "\u{1b}", "\u{1b}", false, 53)?.takeUnretainedValue() else { return false }
        return unsafeBitCast(panel.method(for: send), to: Send.self)(panel, send, event)
    }

    static func pressAlert(_ choice: String, confirm: Bool, capture: String, usingEscape: Bool = false,
                           matching notice: String? = nil) -> Bool {
        guard let app = (NSClassFromString("NSApplication") as? NSObject.Type)?.value(forKey: "sharedApplication") as? NSObject,
              let all = app.value(forKey: "windows") as? [NSObject], let buttonClass = NSClassFromString("NSButton") else { return false }
        for window in all where window.value(forKey: "isVisible") as? Bool == true {
            guard let content = window.value(forKey: "contentView") as? NSObject else { continue }
            var buttons: [String: NSObject] = [:]
            var labels: [String] = []
            var views = [content]
            while let view = views.popLast() {
                if view.isKind(of: buttonClass), let title = view.value(forKey: "title") as? String {
                    buttons[title] = view
                }
                if view.responds(to: NSSelectorFromString("stringValue")), !view.isKind(of: buttonClass),
                   let label = view.value(forKey: "stringValue") as? String, !label.isEmpty, !label.hasPrefix("<NSImage") { labels.append(label) }
                views += (view.value(forKey: "subviews") as? [NSObject]) ?? []
            }
            if let notice, buttons.count != 1 || !labels.contains(notice) { continue }
            guard buttons[choice] != nil, let button = buttons[confirm ? choice : L("Cancel")] else {
                continue
            }
            if usingEscape {
                print("trash-check: native alert Escape")
                return escape(window)
            }
            print("trash-check: native \(type(of: window)) \(labels) \(buttons.keys.sorted()) pressed \(confirm ? choice : L("Cancel"))")
            capturePanel(content, name: capture)
            let selector = NSSelectorFromString("performClick:")
            guard button.responds(to: selector) else { return false }
            button.perform(selector, with: nil)
            return true
        }
        return false
    }

    /// Catalyst presents a native alert in a separate AppKit panel. Capture
    /// just its own content view, never the desktop or other apps' windows.
    private static func capturePanel(_ view: NSObject, name: String) {
        let args = CommandLine.arguments
        let make = NSSelectorFromString("bitmapImageRepForCachingDisplayInRect:")
        let cache = NSSelectorFromString("cacheDisplayInRect:toBitmapImageRep:")
        let png = NSSelectorFromString("representationUsingType:properties:")
        typealias Make = @convention(c) (NSObject, Selector, CGRect) -> Unmanaged<NSObject>?
        typealias Cache = @convention(c) (NSObject, Selector, CGRect, NSObject) -> Void
        typealias Encode = @convention(c) (NSObject, Selector, UInt, NSDictionary) -> Unmanaged<NSData>?
        guard let i = args.firstIndex(of: "--capture-window"), i+1 < args.count,
              view.responds(to: make), view.responds(to: cache),
              let bounds = (view.value(forKey: "bounds") as? NSValue)?.cgRectValue,
              let bitmap = unsafeBitCast(view.method(for: make), to: Make.self)(view, make, bounds)?.takeUnretainedValue(),
              bitmap.responds(to: png) else { return }
        unsafeBitCast(view.method(for: cache), to: Cache.self)(view, cache, bounds, bitmap)
        if let data = unsafeBitCast(bitmap.method(for: png), to: Encode.self)(bitmap, png, 4, [:])?.takeUnretainedValue() {
            let out = URL(fileURLWithPath: args[i+1]).appending(path: "panel-\(name)-\(Language.shared.current.rawValue).png")
            try? (data as Data).write(to: out)
        }
    }

    private static func nativeMoves(_ store: CatalogSourcesStore, _ root: URL) async throws {
        let folder = root.appending(path: "Native")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        for name in ["First.jpg", "Second.jpg"] {
            try fm.copyItem(at: root.appending(path: "a.jpg"), to: folder.appending(path: name))
        }
        _ = try await store.open(folder)
        guard await until(10, { store.images.count == 2 }) else { throw CheckError.fixture(#line) }
        try await store.setTrashed(true, for: store.images.map(\.id))
        await store.select(collection: try trash(store).id)
        guard await until(10, { store.images.count == 2 }),
              let first = store.images.first, let second = store.images.last else { throw CheckError.fixture(#line) }
        let a = try Witness(first.url, root), b = try Witness(second.url, root)
        try await nativeDelete(store, first)
        try await settle()
        let previous = try await reviewed(store, rows: [first])
        await capture("escape")
        let sent = pressAlert(L("Move to macOS Trash"), confirm: false, capture: "escape", usingEscape: true)
        let cancelled = await until(3, { !actions.trashModal && actions.trashReview == nil })
        check(sent && cancelled, "AppKit Escape cancels and releases the native alert")
        guard cancelled else { throw CheckError.noReview }
        actions.confirmTrash(previous, store: store)
        try await settle()
        check(!actions.trashBusy && fm.fileExists(atPath: first.url.path) && store.total == 2,
              "Escape prevents a delayed replay of the cancelled Delete")
        MacLibraryBrowser.shared.click(first.id, command: false, shift: false, in: store.images)
        let pressed = await MacHIDPost.key(keyCode: 51)
        let prompt = await until(4, { actions.trashReview?.items.first?.image == first.id.image })
        guard pressed && prompt else { throw CheckError.noReview }
        await capture("delete")
        let confirmed = pressAlert(L("Move to macOS Trash"), confirm: true, capture: "confirmed")
        let moved = await until(10, { !actions.trashBusy && actions.trashReview == nil && store.total == 1 })
        check(confirmed && moved && a.moved() && fm.fileExists(atPath: second.url.path),
              "native Move confirmed, only the chosen file reached .Trashes intact")
        guard moved else { throw CheckError.noReview }
        try await settle()
        actions.askEmpty(try trash(store), store: store)
        guard await until(4, { actions.trashReview?.scope.selected == nil && actions.trashReview?.items.count == 1 }) else {
            throw CheckError.noReview
        }
        await capture("empty")
        let emptied = pressAlert(L("Empty Trash"), confirm: true, capture: "empty")
        let done = await until(10, { !actions.trashBusy && actions.trashReview == nil && store.total == 0 })
        check(emptied && done && b.moved(), "native Empty confirmed, remaining file reached .Trashes intact")
    }

    private static func nativeCopy(_ store: CatalogSourcesStore, _ root: URL, session: Bool) async throws {
        let name = session ? "Session" : "Catalog"
        let url = root.appending(path: session ? "Linked/Session" : "Linked/Variants.cocatalog")
        let source = try await store.open(url)
        guard let photo = store.images.first else { throw CheckError.fixture(#line) }
        await store.select(collection: try trash(store).id)
        guard session ? store.images.isEmpty : !store.images.isEmpty else { throw CheckError.fixture(#line) }
        try await nativeLink(store, store.images.first ?? photo, session: session)
        try await settle()
        let destination = root.appending(path: session ? "Session Copy" : "Catalog Copy.spkcatalog")
        MacSavePanel.debugAnswer = destination
        defer { MacSavePanel.debugAnswer = nil }
        actions.askEmpty(try trash(store), store: store)
        guard let warning = actions.linkedWarning else { throw CheckError.noReview }
        await capture("linked-\(name)")
        let pressed = pressAlert(warning.copyLabel, confirm: true, capture: "linked-\(name)")
        let copied = await until(10, { !actions.trashBusy && actions.linkedWarning == nil && store.selectedSourceID != source.id })
        check(pressed && copied && store.selectedSource?.kind == (session ? .session : .catalog) &&
              store.selectedSource?.copiedFrom == nil && fm.fileExists(atPath: destination.path) &&
              !store.images.isEmpty && store.images.allSatisfy { $0.url.path.hasPrefix(destination.path + "/") },
              "native \(name) copy completed with its own originals")
    }

    private static func nativeDelete(_ store: CatalogSourcesStore, _ cell: MacImage) async throws {
        let browser = MacLibraryBrowser.shared
        let language = Language.shared.current
        defer { Language.shared.choose(language) }
        for locale in AppLanguage.allCases {
            Language.shared.choose(locale)
            browser.click(cell.id, command: false, shift: false, in: store.images)
            try await settle()
            let key = await MacHIDPost.key(keyCode: 51)
            let arrived = await until(2, { actions.trashReview != nil })
            check(key && arrived && actions.trashReview?.items.first?.image == cell.id.image,
                  "\(locale.rawValue) in-window Delete shows the intended file")
            guard arrived else { continue }
            try? await Task.sleep(for: .milliseconds(500))
            let pressed = pressAlert(L("Move to macOS Trash"), confirm: false, capture: "delete")
            let dismissed = await until(2, { actions.trashReview == nil })
            check(pressed && dismissed && fm.fileExists(atPath: cell.url.path), "\(locale.rawValue) Cancel on actual delete alert")
            if !dismissed { actions.cancelTrash() }
            try? await Task.sleep(for: .milliseconds(350))
        }
    }

    private static func nativeLink(_ store: CatalogSourcesStore, _ cell: MacImage, session: Bool) async throws {
        let browser = MacLibraryBrowser.shared, language = Language.shared.current
        let name = session ? "session" : "catalog"
        defer { Language.shared.choose(language) }
        for locale in AppLanguage.allCases {
            Language.shared.choose(locale)
            try await settle()
            if session { browser.selectNone() }
            else { browser.click(cell.id, command: false, shift: false, in: store.images) }
            try await settle()
            for menu in [false, true] {
                let delivered = menu ? await MacVariantActsCheck.press(L("Delete…")) : await MacHIDPost.key(keyCode: 51)
                let warned = await until(2, { actions.linkedWarning != nil })
                let route = menu ? "Image menu" : "Delete key"
                check(delivered && warned && actions.linkedWarning?.session == session && actions.trashReview == nil,
                      "\(locale.rawValue) \(route) protects the linked \(name)")
                guard let warning = actions.linkedWarning else { continue }
                try? await Task.sleep(for: .milliseconds(400))
                let pressed = pressAlert(warning.copyLabel, confirm: false, capture: "protect-\(name)")
                let dismissed = await until(2, { actions.linkedWarning == nil })
                check(pressed && dismissed && fm.fileExists(atPath: cell.url.path),
                      "\(locale.rawValue) \(route) Cancel keeps the linked \(name) intact")
                if !dismissed { actions.cancelTrash() }
                try? await Task.sleep(for: .milliseconds(350))
            }
        }
    }

    private static func upgrade(_ store: CatalogSourcesStore, _ root: URL) async throws {
        let source = try await store.open(root.appending(path: "Legacy.spkcatalog"))
        await store.select(collection: try trash(store).id)
        let handle = try await store.handle(source)
        let original = root.appending(path: "legacy.jpg")
        let cancel = try await reviewed(store)
        await capture("upgrade")
        actions.cancelTrash()
        let previous = try await store.client.info(handle)
        check(cancel.scope.upgrade && previous.schemaVersion == 3 && fm.fileExists(atPath: original.path),
              "schema 3 review and cancellation leave database and file untouched")
        let allow = try await reviewed(store)
        actions.confirmTrash(allow, store: store)
        try await settle()
        let updated = try await store.client.info(handle)
        print("trash-check: legacy schema \(updated.schemaVersion ?? -1) needsUpgrade \(store.needsLibraryUpgrade), total \(store.total), notice \(actions.refusal ?? "-")")
        check(updated.schemaVersion == 4 && !store.needsLibraryUpgrade && store.total == 1 && actions.refusal != nil &&
              fm.fileExists(atPath: original.path), "upgrade does not adopt an unverified legacy file")
        actions.refusal = nil
        actions.refusalTitle = nil
        let ids = store.images.map(\.id)
        try await store.setTrashed(false, for: ids)
        try await store.setTrashed(true, for: ids)
        let retry = try await reviewed(store)
        let file = try Witness(original, root)
        actions.confirmTrash(retry, store: store)
        try await settle()
        check(store.total == 0 && file.moved(), "explicitly re-flagged schema 4 original reaches macOS Trash")
    }

    private static func linked(_ model: AppServices, _ root: URL, session: Bool) async throws {
        let store = model.macLibrary
        let name = session ? "Session" : "Catalog"
        let url = root.appending(path: session ? "Linked/Session" : "Linked/Variants.cocatalog")
        let source = try await store.open(url)
        guard source.kind == (session ? .captureOneSession : .captureOneCatalog),
              let selected = store.images.first else { throw CheckError.fixture(#line) }
        let count = store.sources.count
        actions.deleteKey([selected], store: store)
        check(actions.linkedWarning?.source.id == source.id && actions.trashReview == nil,
              "\(name) Delete outside Trash also offers a copy")
        actions.cancelTrash()
        do {
            try await store.setTrashed(true, for: [selected.id])
            check(false, "\(name) linked write should be refused")
        } catch { check(true, "\(name) linked flag write refused by the store") }
        let row = try trash(store)
        await store.select(collection: row.id)
        guard session ? store.images.isEmpty : !store.images.isEmpty else { throw CheckError.fixture(#line) }
        actions.deleteKey(Array(store.images.prefix(1)), store: store)
        check(actions.linkedWarning?.session == session && actions.trashReview == nil,
              "Delete inside the linked \(name) Trash only offers a copy")
        actions.cancelTrash()
        actions.askEmpty(row, store: store)
        guard let warning = actions.linkedWarning else { throw CheckError.fixture(#line) }
        check(warning.session == session && actions.trashReview == nil,
              "\(name) linked Empty offers the correct independent copy even on empty session Trash")
        await capture("linked-\(name)")
        let destination = root.appending(path: session ? "Independent Session" : "Independent Catalog.spkcatalog")
        MacSavePanel.debugAnswer = destination
        defer { MacSavePanel.debugAnswer = nil }
        await store.select(source: source.id)
        actions.copyIndependent(warning, store: store)
        try await settle()
        check(store.sources.count == count && !fm.fileExists(atPath: destination.path),
              "\(name) stale copy prompt does not create or select another source")
        actions.askEmpty(try trash(store), store: store)
        guard let fresh = actions.linkedWarning else { throw CheckError.fixture(#line) }
        actions.copyIndependent(fresh, store: store)
        try await settle()
        guard let copy = store.selectedSource, copy.id != source.id, copy.kind == (session ? .session : .catalog) else {
            print("trash-check: copy error \(actions.refusal ?? "-")")
            throw CheckError.fixture(#line)
        }
        check(copy.copiedFrom == nil && !copy.isCopiedFromCaptureOne && store.sources.count == count + 1 &&
              store.sources.contains { $0.id == source.id } && store.supportsSystemTrash,
              "\(name) independent source owns files and has no Update link")
        let handle = try await store.handle(copy)
        var query = LibraryQuery()
        query.includeTrashed = true
        let listed = try await store.client.images(handle, query, offset: 0, limit: 100)
        check(listed.total == (session ? 2 : 3) && listed.images.allSatisfy { image in
            image.path.hasPrefix(destination.path + "/") && fm.contentsEqual(atPath: image.path, andPath: root.appending(path: "a.jpg").path)
        }, "\(name) independent library contains copies of every original, including Trash")
        await store.select(collection: try trash(store).id)
        guard let inside = store.images.first else { throw CheckError.fixture(#line) }
        let file = try Witness(inside.url, root)
        let selection = try await reviewed(store, rows: [inside])
        actions.confirmTrash(selection, store: store)
        try await settle()
        check(file.moved() && store.total == 0 && actions.refusal == nil,
              "\(name) deleting inside independent Trash moves only its own copy")
        if !session {
            let old = try await store.copyCaptureOne(source.id, to: root.appending(path: "Metadata.spkcatalog"))
            _ = try await store.updateFromCaptureOne(old.source.id)
            await store.select(collection: try trash(store).id)
            guard let referenced = store.images.first else { throw CheckError.fixture(#line) }
            let chosen = try await reviewed(store, rows: [referenced])
            actions.confirmTrash(chosen, store: store)
            try await settle()
            check(old.source.isCopiedFromCaptureOne && actions.refusal != nil && store.total == 1 &&
                  fm.fileExists(atPath: referenced.url.path), "metadata copy keeps Update, referenced original protected")
            actions.refusal = nil
            actions.refusalTitle = nil
        }
    }

    private static func referenced(_ model: AppServices, _ root: URL) async throws {
        let store = model.macLibrary
        let source = try await store.open(root.appending(path: "Linked/Photos"))
        guard source.kind == .folder, let other = store.images.first else { throw CheckError.fixture(#line) }
        try await store.setTrashed(true, for: [other.id])
        await store.select(collection: try trash(store).id)
        let review = try await reviewed(store)
        actions.confirmTrash(review, store: store)
        try await settle()
        check(actions.refusal != nil && store.total == 1 && fm.fileExists(atPath: other.url.path),
              "Finder folder cannot move an original referenced by a registered linked catalog")
        actions.refusal = nil
        actions.refusalTitle = nil

        // A different catalog can reference the linked file through a
        // symlinked directory. Its unrelated photo must still be movable.
        let alias = root.appending(path: "Alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: other.url.deletingLastPathComponent())
        let own = root.appending(path: "Unrelated.jpg")
        try fm.copyItem(at: root.appending(path: "a.jpg"), to: own)
        let local = try await store.newCatalog(named: "Overlap", in: root)
        let h = try await store.handle(local)
        let shared = alias.appending(path: other.fileName)
        _ = try await store.client.add(h, [LibraryClient.AddItem(url: shared), LibraryClient.AddItem(url: own)],
                                       copy: false, recentImport: false)
        await store.select(source: local.id)
        guard store.images.count == 2 else { throw CheckError.fixture(#line) }
        try await store.setTrashed(true, for: store.images.map(\.id))
        await store.select(collection: try trash(store).id)
        let mixed = try await reviewed(store)
        let witness = try Witness(own, root)
        let linked = root.appending(path: "Linked/Variants.cocatalog")
        let offline = root.appending(path: "Offline.cocatalog")
        try fm.moveItem(at: linked, to: offline)
        actions.confirmTrash(mixed, store: store)
        try await settle()
        try fm.moveItem(at: offline, to: linked)
        let moved = witness.moved(), kept = fm.fileExists(atPath: other.url.path)
        print("trash-check: alias protected \(kept), unrelated moved \(moved), total \(store.total), notice \(actions.refusal ?? "-")")
        check(actions.refusal != nil && store.total == 1 && moved && kept,
              "offline linked catalog protects an aliased original while an unrelated file still moves")
        actions.refusal = nil
        actions.refusalTitle = nil
    }

    private static func reopen(_ store: CatalogSourcesStore, _ root: URL) async throws {
        for name in ["Catalog", "Folder", "Independent Catalog", "Independent Session"] {
            guard let source = store.sources.first(where: { $0.name == name }) else { throw CheckError.fixture(#line) }
            await store.select(source: source.id)
            await store.synchronize(source.id)
            await store.select(collection: store.tree.defaultSelection)
            if name.hasPrefix("Independent") {
                check(source.copiedFrom == nil && store.total == (name == "Independent Session" ? 1 : 2) &&
                      store.images.allSatisfy { $0.url.path.hasPrefix(root.path + "/Independent") },
                      "\(name) relaunch still references only independent files")
                await store.select(collection: try trash(store).id)
                check(store.total == 0, "\(name) removed record stays gone")
            } else {
                check(Set(store.images.map(\.fileName)) == ["1.jpg", "2.jpg", "6.jpg"],
                      "\(name) relaunch restores exactly the expected three live rows")
                await store.select(collection: try trash(store).id)
                check(store.images.map(\.fileName) == ["5.jpg"], "\(name) same-name refusal retained after relaunch")
            }
        }
    }
}
#endif
