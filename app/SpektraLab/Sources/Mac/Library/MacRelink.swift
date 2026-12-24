//  MacRelink.swift — Locate Missing Originals (design/2.5.0/DESIGN.md §3; docs/prd/2026-11-21-library.md, "Relink
//  missing originals"; docs/rfc/2026-11-22-library-lifecycle-and-relink.md): a folder of originals moved, or a disk
//  mounted under another name, is shown where it is now, **by folder**, through the helper's own `location.relink`.
//  The rules are `MacRelinkPlan`; this file asks the helper and moves the frames. The window is
//  `Mac/LibraryUI/MacLocateWindow.swift`.
//
//  What a relink rewrites, and what it never touches:
//  - **The helper's row keeps its identity.** `location.relink` changes SpektraLab's own column of the folder's location
//    (`relinked_dir`), nothing else: every image keeps its uuid, its variants, their ratings and labels, its albums and
//    keywords, its edit in the helper. Capture One's own columns are never written, and a Capture One catalog or session
//    is refused before the sheet opens (its mirror is read again from Capture One, which is where it is located).
//  - **The frames follow the files.** The app's edit of a picture is its frame (`FrameCatalog`), joined to the row by
//    the file's path (`CatalogSourcesStore.frameID`). A relink that moved the rows and not the frames would show every
//    picture of the folder as never opened: so each frame whose file was in a moved folder is pointed at the same name in
//    the new folder, its id unchanged — and with it its history (keyed by frame), its kept develops and previews (by
//    frame and stamp, and the stamp holds no path), its masks, its place in a pair or a double exposure (by frame id).
//    What is keyed by path is a cache and is made again once: the RAW's proxy (`RawProxyName`, file + decode), the
//    file's thumbnail (`f:<path>`). The old ones are tidied as any no frame names.
//  - **Verified before written.** The chosen folder is looked in first, off the main actor, for each picture's own name
//    (`MacRelinkPlan.verify`); none found is refused. At Relink everything is asked again: the locations as the helper
//    has them now, the chosen folder still a folder, the folder still missing, no job holding the library.
//  - **One folder at a time, and journalled.** Before the helper is asked, the relink is written to
//    `MacLibrary/relinks.json`; after it, the frames are moved and the library written, and the entry goes. A launch
//    that finds an entry (the app quit or crashed between the two) asks the helper where the location is now and moves
//    the frames to match: the frames always follow what the helper holds, never what was meant (`recoverRelinks`).
//  - **A failure leaves the folder where it was.** The folder's own location is moved first; then each folder inside it
//    (each one a location of its own, which `all_matching: false` does not move). If one of those fails, the ones moved
//    are put back (`path: null`, the helper's undo, for a location that was not relinked before). Whatever the helper
//    then holds, the frames are moved to match it, and the row says what happened.

import Foundation
import Observation

/// One relink, written before the helper is asked and removed once the frames follow it.
struct MacRelinkJournal: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        /// The keys as they are written: renaming a property must not move its key.
        enum CodingKeys: String, CodingKey { case id = "id", source = "source", moves = "moves", at = "at" }
        var id = UUID()
        var source: MacSource.ID
        var moves: [Move]
        var at = Date()
    }
    struct Move: Codable, Equatable, Sendable {
        enum CodingKeys: String, CodingKey { case location = "location", from = "from", to = "to" }
        var location: String
        var from: String
        var to: String
    }
    /// The keys as they are written: renaming a property must not move its key.
    enum CodingKeys: String, CodingKey { case version = "version", entries = "entries" }
    var version = 1
    var entries: [Entry] = []

    nonisolated static var url: URL { CatalogSourcesStore.root.appending(path: "MacLibrary/relinks.json") }

    /// The journal as kept; empty where there is none. One a later build wrote (a higher version) or that does not read
    /// is set aside and never written over (`KeptFileAside`), and nothing is recovered from it.
    nonisolated static func read() -> MacRelinkJournal? {
        guard let data = try? Data(contentsOf: url) else { return MacRelinkJournal() }
        do {
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            let j = try dec.decode(MacRelinkJournal.self, from: data)
            guard j.version <= 1 else {
                KeptFileAside.setAside(url, error: CocoaError(.fileReadCorruptFile))
                return nil
            }
            return j
        } catch {
            KeptFileAside.setAside(url, error: error)
            return nil
        }
    }

    /// Written whole and atomically; an empty journal is no file.
    nonisolated static func write(_ j: MacRelinkJournal) throws {
        let fm = FileManager.default
        if j.entries.isEmpty {
            if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
            return
        }
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(j).write(to: url, options: .atomic)
    }
}

/// What a relink of one folder came to.
enum MacRelinkOutcome: Equatable, Sendable {
    /// Every location moved; `frames` were pointed at the new folder.
    case relinked(frames: Int)
    /// Refused before the helper was asked, or the helper refused and nothing moved: the folder is where it was.
    case refused(String)
    /// Some of the folder's locations moved and could not be put back: what the helper holds, said.
    case partly(String)
}

extension CatalogSourcesStore {
    // MARK: reading

    /// The source's locations, as the plan reads them, and its handle.
    func relinkLocations(_ s: MacSource) async throws -> (handle: String, locations: [MacRelinkPlan.Location]) {
        let h = try await handle(s)
        let list = try await client.locations(h)
        return (h, list.map {
            MacRelinkPlan.Location(uuid: $0.uuid, dir: $0.path ?? "", online: $0.online, relinked: $0.relinked ?? false,
                                   absolute: ($0.base ?? "absolute") == "absolute", imageCount: $0.imageCount ?? 0)
        }.filter { !$0.dir.isEmpty })
    }

    /// Every picture in the folders of `family`, trashed ones too (a relink moves them with the folder): the helper's
    /// list, a page at a time, filtered by folder. Cancellable between pages.
    func relinkPictures(_ handle: String, family: [MacRelinkPlan.Location]) async throws -> [MacRelinkPlan.Picture] {
        let dirs = Set(family.map { MacRelinkPlan.key($0.dir) })
        var q = LibraryQuery()
        q.includeTrashed = true
        q.checkFiles = false
        q.sort = .added
        var out: [MacRelinkPlan.Picture] = []
        var offset = 0
        while true {
            try Task.checkCancellation()
            let page = try await client.images(handle, q, offset: offset, limit: 1000)
            for i in page.images {
                let dir = (i.path as NSString).deletingLastPathComponent
                if dirs.contains(MacRelinkPlan.key(dir)) { out.append(.init(dir: dir, name: (i.path as NSString).lastPathComponent)) }
            }
            offset += page.images.count
            if page.images.isEmpty || offset >= page.total { break }
        }
        return out
    }

    // MARK: writing

    /// Relinks `root` of source `id` to `newRoot`: asks everything again, writes the journal, moves each location, moves
    /// the frames to whatever the helper then holds, and reads the library again. Never throws: what happened is the
    /// outcome.
    func relinkFolder(source id: MacSource.ID, root rootUUID: String, to newRoot: URL) async -> MacRelinkOutcome {
        guard let s = sources.first(where: { $0.id == id }) else { return .refused(L("This catalog is no longer in the list.")) }
        if let why = MacRelink.refusal(for: s) { return .refused(why) }
        if let model, let why = MacRelink.jobRefusal(model: model) { return .refused(why) }
        let scoped = newRoot.startAccessingSecurityScopedResource()
        defer { if scoped { newRoot.stopAccessingSecurityScopedResource() } }
        let handle: String
        let locations: [MacRelinkPlan.Location]
        do {
            (handle, locations) = try await relinkLocations(s)
        } catch {
            return .refused(L("The catalog could not be read: \(error.localizedDescription)"))
        }
        guard let root = locations.first(where: { $0.uuid == rootUUID }) else {
            return .refused(L("This folder is no longer in the catalog."))
        }
        let target = newRoot.standardizedFileURL.path
        // Asked again now, off the main actor (a folder that went since it was looked in is refused here).
        let plan: (refusal: MacRelinkPlan.Refusal?, moves: [MacRelinkPlan.Move]) = await Task.detached(priority: .userInitiated) {
            if let why = MacRelinkPlan.refusal(root: root, to: target, in: locations, isDirectory: MacRelink.isDirectory) { return (why, []) }
            return (nil, MacRelinkPlan.moves(root: root, to: target, in: locations, isDirectory: MacRelink.isDirectory))
        }.value
        if let why = plan.refusal { return .refused(MacRelink.words(why)) }
        let moves = plan.moves
        // The journal first: a quit between the helper's write and the frames' is put right at the next launch.
        let entry = MacRelinkJournal.Entry(source: s.id, moves: moves.map { .init(location: $0.location, from: $0.from, to: $0.to) })
        do {
            var j = MacRelinkJournal.read() ?? MacRelinkJournal()
            j.entries.append(entry)
            try MacRelinkJournal.write(j)
        } catch {
            return .refused(L("Nothing was changed: SpektraLab could not write down the relink first (\(error.localizedDescription))."))
        }
        Log.note(.library, "relink: begins", ["source": s.id.uuidString, "folder": root.dir, "to": target, "locations": moves.count])
        var done: [MacRelinkPlan.Move] = []
        var failure: Error?
        for m in moves {
            #if DEBUG
            if MacRelink.failAfter.map({ done.count >= $0 }) == true {
                failure = LibraryError(.io, "a check's failure after \(done.count) of \(moves.count)")
                break
            }
            #endif
            do {
                try await client.relink(handle, location: m.location, to: URL(fileURLWithPath: m.to), allMatching: MacRelink.broken("all-matching"))
                done.append(m)
            } catch {
                failure = error
                break
            }
        }
        #if DEBUG
        // A check's quit between the helper's write and the frames' (`recoverRelinks` puts it right at the next launch).
        if MacRelink.quitAfterHelper, failure == nil { MacRelink.quitNow?() }
        #endif
        var undone = true
        if failure != nil, !done.isEmpty {
            // Put back what moved: the helper's undo clears SpektraLab's column, which is where a location that was never
            // relinked is. One that was relinked before cannot be put back where it was (its folder is not there).
            for m in done.reversed() {
                let was = locations.first { $0.uuid == m.location }
                if was?.relinked == false, (try? await client.relink(handle, location: m.location, to: nil)) != nil { continue }
                undone = false
            }
        }
        // Whatever the helper holds now, the frames follow it.
        let (held, frames) = await settleFrames(source: s, handle: handle, moves: moves)
        removeJournal(entry.id)
        await relinked(s, rootMoved: held.contains { $0.location == root.uuid } ? target : nil, oldRoot: root.dir)
        if let failure {
            Log.warn(.library, "relink: failed", ["folder": root.dir, "moved": done.count, "of": moves.count, "undone": undone,
                                                  "error": failure.localizedDescription])
            if held.isEmpty {
                return .refused(L("The catalog could not be changed, so the folder is where it was: \(failure.localizedDescription)"))
            }
            return .partly(L("Only \(held.count) of this folder's \(moves.count) folders were relinked, and they could not be put back: \(failure.localizedDescription)"))
        }
        Log.note(.library, "relink: done", ["folder": root.dir, "to": target, "locations": held.count, "frames": frames])
        return .relinked(frames: frames)
    }

    /// The moves the helper holds now (each location's folder is its `to`), and the frames pointed at them.
    func settleFrames(source s: MacSource, handle: String, moves: [MacRelinkPlan.Move]) async -> (held: [MacRelinkPlan.Move], frames: Int) {
        let now = (try? await client.locations(handle)) ?? []
        let at = Dictionary(now.map { ($0.uuid, MacRelinkPlan.key($0.path ?? "")) }, uniquingKeysWith: { a, _ in a })
        let held = moves.filter { at[$0.location] == MacRelinkPlan.key($0.to) }
        if MacRelink.broken("frames") { return (held, 0) }
        return (held, await repointFrames(held))
    }

    /// Every frame whose file is in a moved folder, pointed at the same name in its new folder, its id and everything
    /// keyed by it unchanged. Whether each file is there is asked off the main actor; the frames are changed in one batch
    /// and the library written at once. Returns how many frames moved.
    func repointFrames(_ moves: [MacRelinkPlan.Move]) async -> Int {
        guard let model, !moves.isEmpty else { return 0 }
        let to = Dictionary(moves.map { ($0.from, $0.to) }, uniquingKeysWith: { a, _ in a })
        var wanted: [(id: LibraryFrame.ID, new: URL)] = []
        for f in model.library.frames where !f.isComposite && !f.isDemo {
            guard let url = f.picture.fileURL,
                  let dir = to[MacRelinkPlan.key(url.deletingLastPathComponent().path)] else { continue }
            wanted.append((f.id, URL(fileURLWithPath: dir).appendingPathComponent(url.lastPathComponent)))
        }
        guard !wanted.isEmpty else { return 0 }
        let urls = wanted.map(\.new)
        let facts: [(there: Bool, volume: String?)] = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var volumes: [String: String?] = [:]
            return urls.map { u in
                let dir = u.deletingLastPathComponent().path
                if volumes[dir] == nil {
                    volumes[dir] = .some((try? u.deletingLastPathComponent().resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName)
                }
                return (fm.fileExists(atPath: u.path), volumes[dir] ?? nil)
            }
        }.value
        let library = model.library
        library.batch {
            for (w, fact) in zip(wanted, facts) {
                library.update(w.id) { f in
                    f.picture = .file(w.new)
                    f.original = fact.there ? .available : .missing
                    if case .linkedFolder(let disk, _) = f.source {
                        f.source = .linkedFolder(disk: fact.volume ?? disk, path: w.new.deletingLastPathComponent().lastPathComponent)
                    }
                }
            }
        }
        library.flush()
        framesRepointed()
        // A RAW frame made before 2026-10-12 may hold its embedded preview's size; its file is here again now.
        let raws = zip(wanted, facts).filter { $0.1.there && model.library.frame($0.0.id)?.isRAW == true }.map(\.0.id)
        if !raws.isEmpty {
            Task { [weak model] in for id in raws { _ = await model?.originals.holdToItsFile(id) } }
        }
        return wanted.count
    }

    private func removeJournal(_ id: UUID) {
        guard var j = MacRelinkJournal.read() else { return }
        j.entries.removeAll { $0.id == id }
        do { try MacRelinkJournal.write(j) } catch {
            Log.warn(.library, "relink: journal entry not removed", ["error": error.localizedDescription])
        }
    }

    /// After a relink, whatever came of it: a Finder folder source's own folder follows its location, and the shown
    /// library — tree, rows, kept folders — is read again from the store.
    private func relinked(_ s: MacSource, rootMoved newRoot: String?, oldRoot: String) async {
        if let newRoot, s.kind == .folder, let p = s.path, MacRelinkPlan.key(p) == MacRelinkPlan.key(oldRoot) {
            sourceFolderMoved(s.id, to: newRoot)
        }
        framesRepointed()
        if s.id == selectedSourceID {
            await refreshTree()
            await reload()
        }
    }

    /// The journal's entries the last launch left: each source's locations asked as they are now, and the frames moved
    /// to match; an entry whose source cannot be opened now is kept for the next launch.
    func recoverRelinks() async {
        guard !MacRelink.broken("journal"), let j = MacRelinkJournal.read(), !j.entries.isEmpty else { return }
        var kept: [MacRelinkJournal.Entry] = []
        for e in j.entries {
            guard let s = sources.first(where: { $0.id == e.source }) else { continue }
            do {
                let h = try await handle(s)
                let moves = e.moves.map { MacRelinkPlan.Move(location: $0.location, from: $0.from, to: $0.to) }
                let (held, frames) = await settleFrames(source: s, handle: h, moves: moves)
                if let root = moves.first, held.contains(where: { $0.location == root.location }), s.kind == .folder,
                   let p = s.path, MacRelinkPlan.key(p) == root.from {
                    sourceFolderMoved(s.id, to: root.to)
                }
                Log.note(.library, "relink: recovered at launch", ["source": s.id.uuidString, "held": held.count, "of": moves.count,
                                                                 "frames": frames])
            } catch {
                kept.append(e)
                Log.warn(.library, "relink: not recovered yet", ["source": s.id.uuidString, "error": error.localizedDescription])
            }
        }
        do { try MacRelinkJournal.write(MacRelinkJournal(entries: kept)) } catch {
            Log.warn(.library, "relink: journal not written", ["error": error.localizedDescription])
        }
    }
}

/// The sheet's model (DESIGN §3): who asked, its rows, each row's state; the refusals before it opens.
@MainActor
@Observable
final class MacRelink {
    static let shared = MacRelink()

    /// Where it was asked for: the library (the grid and the develop browser) or Settings.
    enum Place: Equatable { case library, settings }

    struct Asking: Identifiable, Equatable {
        let id = UUID()
        var place: Place
        var source: MacSource.ID
        var sourceName: String
        /// The chosen pictures' counts for the header; nil when opened on one folder from Settings.
        var chosen: Int?
        var missing: Int
    }

    struct Row: Identifiable, Equatable {
        enum State: Equatable {
            case notLocated
            case looking(URL)
            /// The chosen folder and what it holds.
            case found(URL, MacRelinkPlan.Finding)
            /// The chosen folder holds none of them, or is refused: the sentence.
            case refused(URL?, String)
            case relinking(URL)
            case relinked(URL, MacRelinkPlan.Finding?)
            /// The helper's refusal, or a part that could not be put back.
            case failed(URL, String)
        }
        var id: String { location.uuid }
        var location: MacRelinkPlan.Location
        /// Of the chosen pictures, how many are in this folder (nil from Settings).
        var chosen: Int?
        /// Pictures in the folder and the folders inside it, as the helper counts them.
        var pictures: Int
        /// A sentence instead of Choose Folder…: the folder cannot be located this way.
        var blocked: String?
        var state: State = .notLocated

        var isRelinkable: Bool { if case .found(_, let f) = state { f.found > 0 } else { false } }
        var isFinished: Bool {
            switch state { case .relinked, .failed: true; default: false }
        }
    }

    var asking: Asking?
    private(set) var rows: [Row] = []
    private(set) var running = false
    @ObservationIgnored weak var model: AppServices?
    @ObservationIgnored private var looking: [String: Task<Void, Never>] = [:]
    /// The pictures of each row's folders, read once when the sheet opens a row's panel.
    @ObservationIgnored private var pictures: [String: [MacRelinkPlan.Picture]] = [:]
    @ObservationIgnored private var locations: [MacRelinkPlan.Location] = []

    #if DEBUG
    /// A check's: the helper's calls after this many fail (`relinkFolder`'s put-back is what is shown).
    @ObservationIgnored static var failAfter: Int?
    /// A check's: quit right after the helper wrote, before the frames moved (the journal's recovery is what is shown).
    @ObservationIgnored static var quitAfterHelper = false
    @ObservationIgnored static var quitNow: (() -> Void)?
    /// A check's answer instead of Finder's panel (taken once): the folder chosen, or nil for Cancel.
    @ObservationIgnored static var debugChoice: URL??
    /// A check's broken rule (`--relink-check-break`): `frames` (the frames do not follow), `verify` (nothing is looked
    /// for), `all-matching` (the helper's default, which moves the folders beside it), `journal` (no recovery at launch).
    nonisolated(unsafe) static var breakRule: String?
    #endif

    /// Whether a check has broken `rule` (never in a release build).
    nonisolated static func broken(_ rule: String) -> Bool {
        #if DEBUG
        return breakRule == rule
        #else
        return false
        #endif
    }

    // MARK: rules

    nonisolated static func isDirectory(_ path: String) -> Bool {
        var d: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &d) && d.boolValue
    }

    /// Why a source's pictures are not located here: Capture One's are located in Capture One.
    static func refusal(for s: MacSource) -> String? {
        switch s.kind {
        case .captureOneCatalog, .captureOneSession: L("Locate these pictures in Capture One, then choose Read Again.")
        case .appLibrary: L("These pictures are in a folder linked by an earlier SpektraLab: reconnect it in Settings › Library, under Folders linked as frames.")
        case .catalog, .session, .folder: nil
        }
    }

    /// The rule between the library's jobs (`MacBatchDevelop.refusal`'s): one owns the library at a time.
    static func jobRefusal(model: AppServices) -> String? {
        if MacExportRun.shared.isRunning || model.exporter.isExporting {
            return L("An export is running. Missing originals can be located when it has finished.")
        }
        if MacImportDrop.running { return L("An import is running. Missing originals can be located when it has finished.") }
        if MacBatchDevelop.shared.isRunning {
            return L("Develop with Defaults is running. Missing originals can be located when it has finished.")
        }
        return nil
    }

    static func words(_ r: MacRelinkPlan.Refusal) -> String {
        switch r {
        case .sameFolder: L("This is where the folder was. Choose where it is now.")
        case .insideOldFolder: L("The chosen folder is inside the folder’s old place. Choose where the folder is now.")
        case .inLibrary: L("This folder is inside the catalog and moves with it.")
        case .belongsToAnother(let p): L("The chosen folder is already in this catalog as another folder: \(p)")
        case .notAFolder: L("The chosen folder is not there any more.")
        case .connected: L("This folder is connected again: nothing to relink.")
        }
    }

    /// The sentence of a row whose picture is missing from a folder that is connected: 2.5.0 relinks whole folders.
    static var fileAlone: String {
        L("This folder is connected; its missing pictures were moved or renamed on their own. SpektraLab relinks whole folders: put them back in this folder, or import them from where they are now.")
    }

    // MARK: asking

    /// The grid's and the develop browser's item: the chosen pictures' missing ones, by folder. Refusals go to the
    /// library's alert, as the design says, before any sheet.
    func ask(chosen: [MacImage], store: any MacLibraryData, model: AppServices) {
        self.model = model
        let actions = MacLibraryActions.shared
        func refuse(_ why: String) {
            actions.refusalTitle = L("These pictures cannot be located here")
            actions.refusal = why
        }
        guard !running else { MacLocateWindow.front(); return }
        let missing = chosen.filter { $0.isOffline && $0.kind != .pair }
        guard !missing.isEmpty, let store = store as? CatalogSourcesStore,
              let s = store.sources.first(where: { $0.id == missing[0].id.source }) else { return }
        if let why = Self.refusal(for: s) { refuse(why); return }
        if let why = Self.jobRefusal(model: model) { refuse(why); return }
        Task {
            do {
                let (_, locs) = try await store.relinkLocations(s)
                var counts: [String: Int] = [:]
                var roots: [String: MacRelinkPlan.Location] = [:]
                var lost = 0
                // An image's cells (variants) are one original: counted once.
                for image in Dictionary(grouping: missing, by: \.id.image).values.compactMap(\.first) {
                    guard let root = MacRelinkPlan.row(forDir: image.url.deletingLastPathComponent().path, in: locs) else { lost += 1; continue }
                    counts[root.uuid, default: 0] += 1
                    roots[root.uuid] = root
                }
                let images = Set(missing.map(\.id.image)).count
                guard !roots.isEmpty else {
                    refuse(L("The catalog has no folder for these pictures, so they cannot be located by folder."))
                    return
                }
                if lost > 0 { Log.note(.library, "relink: pictures with no folder", ["count": lost]) }
                open(Asking(place: .library, source: s.id, sourceName: s.name, chosen: Set(chosen.map(\.id.image)).count, missing: images),
                     rows: roots.values.sorted { $0.dir.localizedStandardCompare($1.dir) == .orderedAscending }
                        .map { r in row(r, chosen: counts[r.uuid], in: locs) },
                     locations: locs)
            } catch {
                refuse(L("The catalog could not be read: \(error.localizedDescription)"))
            }
        }
    }

    /// Settings › Library's Locate… on one kept folder that is not connected (`MacLocateMissingOriginals.openFolder`).
    func ask(source id: MacSource.ID, folder: MacWatchedFolder) {
        guard !running else { MacLocateWindow.front(); return }
        guard let model, let store = Optional(model.macLibrary),
              let s = store.sources.first(where: { $0.id == id }) else { return }
        if let why = Self.refusal(for: s) ?? Self.jobRefusal(model: model) { settingsRefusal = why; return }
        Task {
            do {
                let (_, locs) = try await store.relinkLocations(s)
                guard let root = MacRelinkPlan.location(ofDir: folder.url.path, in: locs) else {
                    settingsRefusal = L("This folder is no longer in the catalog.")
                    return
                }
                open(Asking(place: .settings, source: s.id, sourceName: s.name, chosen: nil, missing: 0),
                     rows: [row(root, chosen: nil, in: locs)], locations: locs)
            } catch {
                settingsRefusal = L("The catalog could not be read: \(error.localizedDescription)")
            }
        }
    }

    /// Settings' own alert (its window has no library alert).
    var settingsRefusal: String?

    private func row(_ root: MacRelinkPlan.Location, chosen: Int?, in locs: [MacRelinkPlan.Location]) -> Row {
        let family = MacRelinkPlan.family(of: root, in: locs)
        return Row(location: root, chosen: chosen, pictures: family.reduce(0) { $0 + $1.imageCount },
                   blocked: root.online ? Self.fileAlone : (!root.absolute ? Self.words(.inLibrary) : nil))
    }

    /// Asked again while the window is open, it is about what was asked last.
    private func open(_ a: Asking, rows: [Row], locations: [MacRelinkPlan.Location]) {
        guard !running else { MacLocateWindow.front(); return }
        for t in looking.values { t.cancel() }
        looking = [:]
        self.rows = rows
        self.locations = locations
        pictures = [:]
        asking = a
        MacLocateWindow.front()
        Log.note(.library, "relink: asked", ["rows": rows.count, "place": a.place == .library ? "library" : "settings"])
    }

    func close() {
        for t in looking.values { t.cancel() }
        looking = [:]
        asking = nil
        rows = []
        pictures = [:]
    }

    // MARK: a row

    /// Choose Folder… / Change…: Finder's panel, then the folder looked in.
    func choose(_ rowID: String) {
        Task {
            #if DEBUG
            if let answer = Self.debugChoice {
                Self.debugChoice = nil
                if let url = answer { look(rowID, in: url) }
                return
            }
            #endif
            guard let url = await MacOpenPanel.chooseFolder(over: MacLocateWindow.window) else { return }
            look(rowID, in: url)
        }
    }

    /// The chosen folder looked in for the row's pictures, off the main actor; a second choice cancels the first.
    func look(_ rowID: String, in url: URL) {
        guard let i = rows.firstIndex(where: { $0.id == rowID }), let a = asking, let model else { return }
        looking[rowID]?.cancel()
        let root = rows[i].location
        let locs = locations
        rows[i].state = .looking(url)
        looking[rowID] = Task {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let target = url.standardizedFileURL.path
            do {
                guard let store = Optional(model.macLibrary),
                      let s = store.sources.first(where: { $0.id == a.source }) else { return }
                let pics: [MacRelinkPlan.Picture]
                if let known = pictures[rowID] { pics = known } else {
                    let h = try await store.handle(s)
                    pics = try await store.relinkPictures(h, family: MacRelinkPlan.family(of: root, in: locs))
                    pictures[rowID] = pics
                }
                let answer: (MacRelinkPlan.Refusal?, MacRelinkPlan.Finding?) = await Task.detached(priority: .userInitiated) {
                    if let why = MacRelinkPlan.refusal(root: root, to: target, in: locs, isDirectory: MacRelink.isDirectory) { return (why, nil) }
                    let moves = MacRelinkPlan.moves(root: root, to: target, in: locs, isDirectory: MacRelink.isDirectory)
                    let fm = FileManager.default
                    let looks = !MacRelink.broken("verify")
                    return (nil, MacRelinkPlan.verify(pics, moves: moves, exists: { looks ? fm.fileExists(atPath: $0) : true },
                                                      cancelled: { Task.isCancelled }))
                }.value
                guard !Task.isCancelled, let j = rows.firstIndex(where: { $0.id == rowID }) else { return }
                if let why = answer.0 {
                    rows[j].state = .refused(url, Self.words(why))
                } else if let f = answer.1 {
                    rows[j].state = f.found == 0 ? .refused(url, L("None of this folder’s pictures are in the chosen folder.")) : .found(url, f)
                    Log.note(.library, "relink: looked", ["folder": root.dir, "in": target, "found": f.found, "of": f.total,
                                                          "first_not_found": f.notFound.prefix(5).joined(separator: ", ")])
                }
            } catch {
                guard !Task.isCancelled, let j = rows.firstIndex(where: { $0.id == rowID }) else { return }
                rows[j].state = .refused(url, L("The catalog could not be read: \(error.localizedDescription)"))
            }
            looking[rowID] = nil
        }
    }

    // MARK: relinking

    var relinkable: Int { rows.filter(\.isRelinkable).count }
    /// Every row that could be relinked has been tried.
    var isDone: Bool { rows.contains(where: \.isFinished) && relinkable == 0 && !running }

    /// Relink N Folders: each found row on its own, one after another; each row then says what came of it.
    func relinkAll() async {
        guard let a = asking, let model, !running else { return }
        running = true
        defer { running = false }
        let store = model.macLibrary
        for id in rows.filter(\.isRelinkable).map(\.id) {
            guard let i = rows.firstIndex(where: { $0.id == id }), case .found(let url, let finding) = rows[i].state else { continue }
            rows[i].state = .relinking(url)
            let outcome = await store.relinkFolder(source: a.source, root: id, to: url)
            guard let j = rows.firstIndex(where: { $0.id == id }) else { continue }
            switch outcome {
            case .relinked: rows[j].state = .relinked(url, finding)
            case .refused(let why), .partly(let why): rows[j].state = .failed(url, why)
            }
            // The next row's locations as the helper has them now (a row relinked onto another's new folder is refused).
            if let s = store.sources.first(where: { $0.id == a.source }), let fresh = try? await store.relinkLocations(s).locations {
                locations = fresh
            }
        }
    }
}
