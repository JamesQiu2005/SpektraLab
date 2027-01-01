//  CatalogSourcesStore.swift — the Mac's library data (MAC-LIBRARY-DATA.md), behind `MacLibraryData`.
//
//  Every source but the window library's own frames is a library of the helper (`spklib-host`,
//  `LibraryHost`/`LibraryClient`): a SpektraLab catalog or session is one itself; a Capture One
//  catalog is mirrored from a snapshot (`capture_one.link`); a Capture One session and a Finder
//  folder are each a catalog of the app's own under `Libraries/Sources/` that references the folder
//  and keeps it in step (`folders.add` / `folders.sync`). The helper never opens an image, so the
//  files a folder sync finds are described here, from their headers (`images.describe`).
//
//  The kept part is small: the list of sources (`MacLibrary/sources.json` under the app's root). The
//  rest — collections, rows, facets — is asked of the helper when a source or collection is selected.
//
//  Edits are not the helper's: a picture's look is its frame's in the app's library (`FrameCatalog`),
//  made the first time it is opened in Develop and found again by its file's path. That join is what
//  gives a row its film, paper and develop state.

import Foundation
import ImageIO
import Observation
import UIKit
import UniformTypeIdentifiers

@MainActor
@Observable
final class CatalogSourcesStore: MacLibraryData {
    // MARK: what a view reads

    private(set) var sources: [MacSource] = []
    private(set) var selectedSourceID: MacSource.ID? {
        didSet { sourceRevision &+= 1 }
    }
    private(set) var sourceRevision = 0
    // Restoring and trashing the same item again still invalidates an old confirmation.
    private(set) var trashRevision = 0
    private(set) var supportsSystemTrash = false
    private(set) var supportsAdjustments = false
    private(set) var needsLibraryUpgrade = false
    let adjustmentHistory = MacLibraryHistory()
    private(set) var tree: MacCollectionTree = .empty
    private(set) var selectedCollectionID: MacCollection.ID?
    private(set) var watchedFolders: [MacWatchedFolder] = []
    private(set) var query = MacImageQuery.remembered()
    private(set) var images: [MacImage] = []
    private(set) var total = 0
    /// Whether the helper has images the loaded cells are not of yet: `total` counts images and `images` holds a cell
    /// per variant (PRD-G), so the two are not compared.
    var hasMore: Bool { loadedImageCount < total }
    /// How many of the helper's images the loaded cells are: an image's cells are adjacent, so each run of one image
    /// counts once (a filter never hides every cell of an image it matched, `cells`). The next page's offset.
    var loadedImageCount: Int {
        var n = 0
        for i in images.indices where i == 0 || images[i].id.image != images[i - 1].id.image { n += 1 }
        return n
    }
    private(set) var facets: MacFacets = .empty
    private(set) var activity = MacLibraryActivity()

    var selectedSource: MacSource? { sources.first { $0.id == selectedSourceID } }

    /// The once-only move of the app library's frames into a `.spkcatalog` (`Sources/Mac/Migration/`).
    @ObservationIgnored private(set) lazy var move = MacLibraryMove(store: self, model: model)

    /// Rows asked of the helper at a time. 1,000 full rows of the owner's catalog are ~20 ms in the helper.
    var pageSize = 1000

    // MARK: plumbing

    @ObservationIgnored private(set) weak var model: AppServices?
    @ObservationIgnored let host: LibraryHost
    @ObservationIgnored var client: LibraryClient { LibraryClient(host: host) }
    /// Open handles, by source, and the helper launch they belong to: a restarted helper knows none.
    @ObservationIgnored private var handles: [MacSource.ID: (handle: String, launch: Int)] = [:]
    /// Bumped by each new selection or query, so a slow answer to an old one is dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var metadataRevision = 0
    @ObservationIgnored private var originalCheckRevision = 0
    @ObservationIgnored private var started = false
    @ObservationIgnored private var describing: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var lastAutoSync: [MacSource.ID: Date] = [:]
    /// The one refresh a disk mounting or ejecting asks for (`disksChanged`).
    @ObservationIgnored private var diskSync: Task<Void, Never>?
    /// The session the last carry into Develop was kept as (`keepCarried`), and the task making it.
    @ObservationIgnored private var carried: (handle: String, folder: URL)?
    @ObservationIgnored private var carrying: Task<Void, Never>?
    /// The app library's frames by what joins them to a cell (PRD-G, 2026-11-13): a frame of an image's primary variant
    /// (`LibraryFrame.variant` nil, every frame before 2.4.0) by its file's path, NFC; a frame of another variant by
    /// `path#variant uuid` (`variantKey`). Rebuilt when the frames change. **One frame per (file, variant)**:
    /// `frames(for:)`'s one-at-a-time making and `ImportService.adoptLibraryFiles`' lookup keep it so.
    @ObservationIgnored private var frameIndex: [String: LibraryFrame.ID] = [:]
    /// The catalog paths and their local aliases for frames of any variant: what "Developed" looks up (`developedImages`).
    @ObservationIgnored private var framedPaths: Set<String> = []
    /// `key(path)` once per path (2026-11-05): the develop column is read again on every develop's state
    /// change (`refreshDevelopInfo`), and standardising and normalising every path of the library each
    /// time was most of the main thread while a paste's 500 previews were queued.
    @ObservationIgnored private var keys: [String: String] = [:]
    private func keyed(_ path: String) -> String {
        if let k = keys[path] { return k }
        let k = Self.key(path)
        keys[path] = k
        return k
    }
    @ObservationIgnored private var frameIndexCount = -1
    /// Pairs whose row is being added (`MacPairRows.swift`): one `images.add` each, however often kept.
    @ObservationIgnored var pairPlacing: Set<LibraryFrame.ID> = []
    /// The helper uuids of a source's pictures that have a frame, as of a frame count.
    @ObservationIgnored private var developedCache: [MacSource.ID: (frames: Int, images: [String])] = [:]

    /// `Application Support/<bundle id>/`: the sources list in `MacLibrary/`, the helper's store in `Libraries/`.
    nonisolated static var root: URL { ImportService.root }
    nonisolated static var registryURL: URL { root.appending(path: "MacLibrary/sources.json") }
    /// Where the app keeps the catalogs it makes for a Capture One session or a linked folder.
    nonisolated static var ownLibraries: URL { LibraryHost.defaultStore.appending(path: "Sources") }
    /// The id of the app library's source: fixed, so a selection of it is kept across launches.
    nonisolated static let appLibraryID = UUID(uuidString: "5B4C1A00-0000-4000-8000-000000000001")!

    init(model: AppServices?, host: LibraryHost = CaptureOneSource.host) {
        self.model = model
        self.host = host
    }

    // MARK: - start

    func start() async {
        guard !started else { return }
        started = true
        Self.clearCarried()
        load()
        // The SpektraLab Library is the person's catalogs (the owner, 2026-10-24: "fully managed by a
        // .cocatalog-style .spkcatalog"; "we do not limit where this .spkcatalog is stored"). The app
        // library's frames are no longer a source of their own: their files move once into a catalog
        // (`MacLibraryMove`), and their edits stay where they are, found again by path.
        if sources.contains(where: { $0.kind == .appLibrary }) {
            sources.removeAll { $0.kind == .appLibrary }
            if selectedSourceID == Self.appLibraryID { selectedSourceID = nil }
            save()
        }
        // On activation the selected source is looked at again (cheap when nothing changed).
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.autoSync() }
            }
        })
        // A disk mounted or ejected (a cable, Finder's Eject, a server): one look at the selected source.
        if let centre = Self.workspaceCentre {
            for name in ["NSWorkspaceDidMountNotification", "NSWorkspaceDidUnmountNotification"] {
                observers.append(centre.addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.disksChanged() }
                })
            }
        } else {
            Log.warn(.library, "mac library: no NSWorkspace, so a disk coming back is seen only on activation")
        }
        // The last one opened is reopened (`readRegistry`, 2026-10-24); with none kept, the one opened last.
        let first = selectedSourceID.flatMap { id in sources.first { $0.id == id } }
            ?? sources.max { ($0.openedAt ?? $0.addedAt) < ($1.openedAt ?? $1.addedAt) }
        move.evaluate()
        // A relink the last launch wrote to its library but did not finish pointing the frames at (`MacRelink.swift`).
        await recoverRelinks()
        if let first { await select(source: first.id) }
        // Half-frame pairs: each a row, pointing at its file in the app's own storage (`MacPairRows.swift`).
        await placePairs()
        // Double exposures: each a row too, pointing at its recipe (`MacDoubleRows.swift`).
        await placeDoubles()
    }

    // MARK: - the kept list

    private struct Registry: Codable {
        /// The keys as they are written: renaming a property must not move its key.
        enum CodingKeys: String, CodingKey { case version = "version", sources = "sources", selected = "selected" }
        var version = 1
        var sources: [MacSource]
        var selected: UUID?
    }

    /// The kept list, read as `save` writes it: dates in ISO 8601. (Until 2026-10-24 it was read with
    /// the default decoder, which wants numbers, so every launch failed to read it, started from the app
    /// library alone and wrote that over the list: the owner's "instead of opening the app's own library
    /// by default, we open whatever the user opened last time".) A list that cannot be read is never
    /// written over: it is set aside beside itself (`sources.unreadable-<time>.json`) and the log says so.
    private func load() {
        guard let data = try? Data(contentsOf: Self.registryURL) else { return }
        do {
            (sources, selectedSourceID) = try Self.readRegistry(data)
        } catch {
            KeptFileAside.setAside(Self.registryURL, error: error)   // and the log says so
        }
    }

    /// The kept list as a launch reads it: the one reader, `load`'s and `--library-check`'s.
    nonisolated static func readRegistry(_ data: Data) throws -> (sources: [MacSource], selected: UUID?) {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let r = try dec.decode(Registry.self, from: data)
        return (r.sources, r.selected)
    }

    func save() {
        let r = Registry(sources: sources, selected: selectedSourceID)
        do {
            try FileManager.default.createDirectory(at: Self.registryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            enc.dateEncodingStrategy = .iso8601
            try enc.encode(r).write(to: Self.registryURL, options: .atomic)
        } catch {
            Log.warn(.library, "mac library: sources not kept", ["error": error.localizedDescription])
        }
    }

    private func update(_ id: MacSource.ID, _ change: (inout MacSource) -> Void) {
        guard let i = sources.firstIndex(where: { $0.id == id }) else { return }
        change(&sources[i])
    }

    private func source(_ id: MacSource.ID?) throws -> MacSource {
        guard let s = sources.first(where: { $0.id == (id ?? selectedSourceID) }) else { throw MacLibraryError.noSource }
        return s
    }

    // MARK: - handles

    /// The helper's handle for a source, opening (or linking, or making) its library on first use and
    /// after the helper restarted.
    func handle(_ s: MacSource) async throws -> String {
        try await host.start()
        let launch = await host.launches
        if let h = handles[s.id], h.launch == launch { return h.handle }
        let c = client
        let handle: String
        switch s.kind {
        case .appLibrary:
            throw MacLibraryError.notSupported("The app library has no helper library.")
        case .catalog, .session:
            guard let path = s.libraryPath ?? s.path else { throw MacLibraryError.noSource }
            guard FileManager.default.fileExists(atPath: path) else { throw MacLibraryError.offline(s.name) }
            let h = try await c.open(URL(fileURLWithPath: path))
            handle = h.library
            let copied = Self.copiedFrom(h.info)
            let catalogUUID = s.kind == .catalog ? h.info.uuid : nil
            let changed = sources.first { $0.id == s.id }.map {
                $0.copiedFrom != copied || $0.catalogUUID != catalogUUID
            } ?? false
            update(s.id) { $0.imageCount = h.info.counts.images; $0.copiedFrom = copied; $0.catalogUUID = catalogUUID }
            if changed { save() }
        case .captureOneCatalog:
            guard let path = s.path else { throw MacLibraryError.noSource }
            guard FileManager.default.fileExists(atPath: path) else { throw MacLibraryError.offline(s.name) }
            // Opens the mirror and syncs it (a skip when Capture One has not written since). While Capture
            // One is writing, the mirror as last read is opened instead, and the source says it is busy.
            let link: LibraryLink
            do {
                link = try await c.linkCaptureOne(URL(fileURLWithPath: path))
            } catch let e as LibraryError where e.code == .sourceBusy {
                guard let mirror = s.libraryPath, FileManager.default.fileExists(atPath: mirror) else { throw e }
                let h = try await c.open(URL(fileURLWithPath: mirror))
                handles[s.id] = (h.library, launch)
                update(s.id) { $0.status = .busy }
                return h.library
            }
            handle = link.library
            update(s.id) {
                $0.libraryPath = link.info.path
                $0.imageCount = link.info.counts.images
                $0.format = link.info.origin.format
                $0.syncedAt = Self.utc(link.info.origin.syncedAt)
            }
            lastAutoSync[s.id] = Date()
            save()
        case .captureOneSession, .folder:
            guard let lib = s.libraryPath, let path = s.path else { throw MacLibraryError.noSource }
            if FileManager.default.fileExists(atPath: lib) {
                handle = try await c.open(URL(fileURLWithPath: lib)).library
            } else {
                // Made again (a removed store, a first open on another Mac): the folder is the truth.
                let made = try await c.create(at: URL(fileURLWithPath: lib), kind: .catalog, name: s.name)
                handle = made.library
                _ = try await c.addFolder(handle, URL(fileURLWithPath: path), skip: Self.skips(s.kind))
                update(s.id) { $0.libraryPath = made.info.path }
                save()
            }
        }
        handles[s.id] = (handle, launch)
        return handle
    }

    /// Folder names a kept folder never walks: a Capture One session's per-folder caches.
    private nonisolated static func skips(_ kind: MacSource.Kind) -> [String] {
        kind == .captureOneSession ? ["CaptureOne"] : []
    }

    // MARK: - selecting

    func select(source id: MacSource.ID) async {
        guard let s = sources.first(where: { $0.id == id }), s.kind != .appLibrary else { return }
        selectedSourceID = id
        supportsSystemTrash = false
        supportsAdjustments = false
        query.rejectedOnly = false
        adjustmentHistory.reset()
        needsLibraryUpgrade = false
        update(id) { $0.openedAt = Date() }
        save()
        generation += 1
        tree = .empty
        images = []
        keys = [:]      // the last source's row paths (`keyed`); the frames' come back on the next index
        total = 0
        facets = .empty
        watchedFolders = []
        selectedCollectionID = nil
        activity.problem = nil
        await working("Opening \(s.name)…") {
            do {
                let handle = try await self.handle(s)
                if s.managesRecords {
                    let capable = try? await self.client.libraryCapabilities()
                    let schema = try await self.client.info(handle).schemaVersion
                    guard self.selectedSourceID == s.id else { return }
                    self.supportsSystemTrash = capable?.systemTrash == true && (schema == 3 || schema == 4)
                    self.supportsAdjustments = capable?.adjustment == true && schema != nil
                    self.needsLibraryUpgrade = schema == 3
                }
                try await self.rebindManagedOriginals(s, handle: handle)
                self.update(id) { $0.status = .ready }
            } catch {
                self.failed(s, error)
            }
        }
        guard selectedSource?.status == .ready else { return }
        await refreshTree()
        selectedCollectionID = tree.defaultSelection
        await reload()
        // A kept folder is looked at once it is on screen, then its new files are described.
        if s.kind != .captureOneCatalog { await synchronize(id, checkingOriginals: false) }
    }

    func select(collection id: MacCollection.ID?) async {
        trashRevision &+= 1
        selectedCollectionID = id
        await reload()
    }

    func apply(_ q: MacImageQuery) async {
        if query != q { trashRevision &+= 1 }
        query = q
        q.remember()
        await reload()
    }

    // MARK: - the tree

    func refreshTree() async {
        guard let s = selectedSource, s.isHelperBacked else { return }
        do {
            let h = try await handle(s)
            let list = try await client.collections(h)
            guard s.id == selectedSourceID else { return }
            let oldBatch = tree.fixed.first { $0.kind == .recentImports }?.children.contains { $0.id == selectedCollectionID } == true
            tree = Self.tree(from: list, captureOne: s.isReadOnly)
            if oldBatch && tree.find(selectedCollectionID) == nil {
                selectedCollectionID = tree.defaultSelection
                await reload()
                guard s.id == selectedSourceID else { return }
            }
            if s.acceptsFolders || s.kind == .folder || s.kind == .captureOneSession {
                let folders = try await client.watchedFolders(h).map {
                    MacWatchedFolder(id: $0.folder, url: URL(fileURLWithPath: $0.path), collectionID: $0.collection,
                                     isOnline: $0.online, imageCount: $0.imageCount, syncedAt: Self.utc($0.syncedAt))
                }
                guard s.id == selectedSourceID else { return }
                watchedFolders = folders
                if s.kind == .folder || s.kind == .captureOneSession {
                    let online = watchedFolders.allSatisfy(\.isOnline)
                    update(s.id) { $0.status = online ? .ready : .offline }
                }
            }
            update(s.id) { $0.imageCount = list.first { $0.kind == "all_images" }?.imageCount ?? $0.imageCount }
        } catch {
            failed(s, error)
        }
    }

    /// Capture One's Library tool from the helper's flat list: the root's fixed rows, then the user's
    /// collections, then the folders. Roles come from `kind`, never from names.
    ///
    /// **One shape for every catalog** (the owner, 2026-10-24: "they are all primary source of truth and
    /// should not involve any difference on the user side, based on the Capture One style UI"). A
    /// Capture One mirror and a SpektraLab catalog are laid out by the same two rules, whatever their
    /// rows' origin: two fixed rows of one kind are one row (a mirror's Recent Imports are Capture One's
    /// and SpektraLab's, `new_recent_import`), and every folder hangs under its volume as Capture One's do
    /// ("disk" › "pictures", "/" › "Users"): a folder whose volume has no row of its own gets one made
    /// (`volume:` ids, never sent to the helper; a row with no pictures of its own only opens and closes).
    nonisolated static func tree(from list: [LibraryCollection], captureOne: Bool) -> MacCollectionTree {
        var nodes: [String: MacCollection] = [:]
        var order: [String] = []
        for c in list where c.kind != "root" {
            nodes[c.uuid] = MacCollection(
                id: c.uuid, parentID: c.parent, kind: .init(helper: c.kind),
                title: c.title ?? c.name, imageCount: c.imageCount, createdAt: utc(c.createdAt),
                folder: c.folder.map { URL(fileURLWithPath: $0) }, isEditable: c.editable, isCaptureOne: c.isCaptureOne,
                isSupported: !(c.kind == "smart_album" && c.isCaptureOne))
            order.append(c.uuid)
        }
        let position = Dictionary(list.map { ($0.uuid, $0.position ?? .greatestFiniteMagnitude) }, uniquingKeysWith: { a, _ in a })
        var kids: [String: [String]] = [:]
        var tops: [String] = []
        for id in order {
            let n = nodes[id]!
            if let p = n.parentID, let parent = nodes[p], parentAccepts(parent.kind, child: n.kind) {
                kids[p, default: []].append(id)
            } else {
                tops.append(id)
            }
        }
        func sorted(_ ids: [String], under parent: MacCollection.Kind?) -> [String] {
            ids.sorted { a, b in
                let x = nodes[a]!, y = nodes[b]!
                // Recent imports and captures: newest first, whatever the positions say.
                if parent == .recentImports || parent == .recentCaptures, let s = x.createdAt, let t = y.createdAt {
                    // Made in one second (the move of the app library makes several): the later made is the newer.
                    if s != t { return s > t }
                    let pa = position[a] ?? 0, pb = position[b] ?? 0
                    if pa != pb { return pa > pb }
                }
                if x.kind == .folder && y.kind == .folder { return x.title.localizedStandardCompare(y.title) == .orderedAscending }
                let pa = position[a] ?? .greatestFiniteMagnitude, pb = position[b] ?? .greatestFiniteMagnitude
                return pa != pb ? pa < pb : x.title.localizedStandardCompare(y.title) == .orderedAscending
            }
        }
        func build(_ id: String) -> MacCollection {
            var n = nodes[id]!
            n.children = sorted(kids[id] ?? [], under: n.kind).map(build)
            // Only the SDK's unfiltered zero hides an import. Keep its membership for Put Back.
            if !captureOne && n.kind == .recentImports {
                n.children.removeAll { $0.kind == .album && !$0.isCaptureOne && $0.imageCount == 0 }
            }
            return n
        }
        var out = MacCollectionTree()
        for id in sorted(tops, under: nil) {
            let n = build(id)
            if n.kind.isFixed { out.fixed.append(n) }
            else if n.kind == .folder { out.folders.append(n) }
            else { out.user.append(n) }
        }
        // Capture One's own order for its fixed rows is its positions; SpektraLab's are the same order.
        let rank: [MacCollection.Kind: Int] = [.allImages: 0, .recentImports: 1, .recentCaptures: 2, .inLibrary: 3, .trash: 4]
        out.fixed = mergedFixed(out.fixed) { kids in sorted(kids.map(\.id), under: .recentImports).compactMap { id in kids.first { $0.id == id } } }
        out.fixed.sort { (rank[$0.kind] ?? 9) < (rank[$1.kind] ?? 9) }
        out.folders = underVolumes(out.folders)
        return out
    }

    /// Two fixed rows of one kind as one: the first one's id (Capture One's, where there is one, as the
    /// helper lists it first), the children of both, newest first, and the count of both.
    private nonisolated static func mergedFixed(_ rows: [MacCollection], newestFirst: ([MacCollection]) -> [MacCollection]) -> [MacCollection] {
        var out: [MacCollection] = []
        for r in rows {
            if let i = out.firstIndex(where: { $0.kind == r.kind }) {
                out[i].children = newestFirst(out[i].children + r.children)
                if let a = out[i].imageCount, let b = r.imageCount { out[i].imageCount = a + b }
            } else {
                out.append(r)
            }
        }
        return out
    }

    /// The volume a folder is on, as Capture One names it: `/Volumes/disk` "disk", anything else "/".
    nonisolated static func volume(of path: String) -> (path: String, title: String) {
        let parts = (path as NSString).standardizingPath.split(separator: "/", omittingEmptySubsequences: true)
        if parts.count >= 2, parts[0] == "Volumes" { return ("/Volumes/\(parts[1])", String(parts[1])) }
        return ("/", "/")
    }

    /// The top folders, each under its volume's row: the folder row that is the volume, or one made.
    private nonisolated static func underVolumes(_ tops: [MacCollection]) -> [MacCollection] {
        var volumes: [MacCollection] = []
        var loose: [MacCollection] = []
        for f in tops {
            if let p = f.folder?.path, volume(of: p).path == (p as NSString).standardizingPath { volumes.append(f) } else { loose.append(f) }
        }
        for f in loose {
            let v = volume(of: f.folder?.path ?? "/")
            if let i = volumes.firstIndex(where: { ($0.folder?.path).map { ($0 as NSString).standardizingPath } == v.path }) {
                volumes[i].children.append(f)
            } else {
                volumes.append(MacCollection(id: "volume:\(v.path)", parentID: nil, kind: .folder, title: v.title, imageCount: 0,
                                             folder: URL(fileURLWithPath: v.path), isEditable: false, isCaptureOne: false,
                                             children: [f]))
            }
        }
        func byName(_ a: MacCollection, _ b: MacCollection) -> Bool { a.title.localizedStandardCompare(b.title) == .orderedAscending }
        for i in volumes.indices { volumes[i].children.sort(by: byName) }
        // The start-up disk first, as Capture One lists it, then the others by name.
        return volumes.sorted { a, b in
            let x = a.folder?.path == "/", y = b.folder?.path == "/"
            return x != y ? x : byName(a, b)
        }
    }

    /// Folders nest under folders; everything else under its parent unless that parent is a folder.
    private nonisolated static func parentAccepts(_ parent: MacCollection.Kind, child: MacCollection.Kind) -> Bool {
        child == .folder ? parent == .folder : parent != .folder
    }

    // MARK: - rows

    func reload(keepingRows: Bool = false) async {
        generation += 1
        let g = generation
        let revision = metadataRevision
        let wanted = keepingRows ? max(pageSize, loadedImageCount) : pageSize
        if !keepingRows { images = []; total = 0 }
        guard let s = selectedSource, s.isHelperBacked else { return }
        do {
            let h = try await handle(s)
            let q = try await libraryQuery(s, h)
            let page = try await client.images(h, q, offset: 0, limit: pageSize)
            guard g == generation else { return }
            var loaded = page.images
            let count = min(wanted, page.total)
            while loaded.count < count {
                let next = try await client.images(h, q, offset: loaded.count, limit: min(pageSize, count - loaded.count))
                guard g == generation else { return }
                guard !next.images.isEmpty else { break }
                loaded += next.images
            }
            // A header refresh may have read the page before an accepted metadata edit. Read again
            // instead of letting its older snapshot replace the rating/label the person just chose.
            guard revision == metadataRevision else { await reload(keepingRows: true); return }
            refreshFrameIndex()
            images = loaded.flatMap { cells($0, source: s) }
            noteVariantNumbers()
            total = page.total
            let f = try await client.facets(h, q)
            guard g == generation else { return }
            guard revision == metadataRevision else { await refreshFacets(); return }
            facets = await facetsFrom(f, source: s, handle: h, base: q)
        } catch {
            if g == generation { failed(s, error) }
        }
    }

    /// The page being read, if one is (it clears itself when done). Two `loadMore`s at once read the same offset and both
    /// appended it — every cell of that page twice (measured 2026-11-13, `MacVariantActsCheck` L: the grid's last cell's
    /// `onAppear` and a caller's loop together; `main`'s `offset: images.count` had the same race). So a second waits for
    /// the page under way, then reads the one after it.
    @ObservationIgnored private var paging: Task<Void, Never>?

    func loadMore() async {
        while let under = paging { await under.value }
        let page = Task { [weak self] in
            await self?.loadNextPage()
            self?.paging = nil
        }
        paging = page
        await page.value
    }

    private func loadNextPage() async {
        guard let s = selectedSource, s.kind != .appLibrary, hasMore else { return }
        let g = generation
        let revision = metadataRevision
        do {
            let h = try await handle(s)
            let q = try await libraryQuery(s, h)
            let page = try await client.images(h, q, offset: loadedImageCount, limit: pageSize)
            guard g == generation else { return }
            guard revision == metadataRevision else { await reload(keepingRows: true); return }
            refreshFrameIndex()
            images += page.images.flatMap { cells($0, source: s) }
            noteVariantNumbers()
            total = page.total
        } catch {
            failed(s, error)
        }
    }

    func loadAll() async {
        var before = -1
        while hasMore, loadedImageCount != before {
            before = loadedImageCount
            await loadMore()
        }
    }

    // MARK: Develop with Defaults' scopes (DESIGN 2.5.0 §5)

    func knownFrames(of rows: [MacImage]) -> [MacImage.ID: LibraryFrame.ID] {
        refreshFrameIndex()
        var out: [MacImage.ID: LibraryFrame.ID] = [:]
        for r in rows {
            if r.id.source == Self.appLibraryID, let f = UUID(uuidString: r.id.image) { out[r.id] = f; continue }
            if let f = r.develop?.frameID ?? frameID(of: r) { out[r.id] = f }
        }
        return out
    }

    func scopePage(collection: MacCollection.ID?, offset: Int, limit: Int) async throws -> (rows: [MacImage], total: Int, next: Int?) {
        let s = try source(selectedSourceID)
        guard s.isHelperBacked else {
            // The app's own library: its frames, every one (it is all loaded, and has no folders of its own).
            guard let model else { return ([], 0, nil) }
            let all = model.library.frames
            let page = all.dropFirst(offset).prefix(limit).map { Self.row($0, source: s.id) }
            let next = offset + page.count
            return (Array(page), all.count, next < all.count ? next : nil)
        }
        let h = try await handle(s)
        var q = LibraryQuery()
        // The collection as it is, not as the browser shows it: no search, no filter, no developed-only. A folder's
        // subfolders as the browser takes them.
        q.collection = collection
        q.recursive = query.includeSubfolders
        q.sort = .added
        q.full = true
        q.checkFiles = true
        let page = try await client.images(h, q, offset: offset, limit: limit)
        // Every variant of an image is a picture of its own (PRD-G), whatever the browser's filters show of them.
        let rows = page.images.flatMap { i -> [MacImage] in
            guard i.variants.count > 1 else { return [row(i, variant: i.variants.first, number: 1, source: s, many: false)] }
            return i.variants.enumerated().map { row(i, variant: $0.element, number: $0.offset + 1, source: s, many: true) }
        }
        let next = offset + page.images.count
        return (rows, page.total, page.images.isEmpty || next >= page.total ? nil : next)
    }

    /// The UI's query as the helper's, scoped to the selected collection.
    private func libraryQuery(_ s: MacSource, _ h: String) async throws -> LibraryQuery {
        var q = LibraryQuery()
        let selected = tree.find(selectedCollectionID)
        q.collection = selected?.kind == .allImages ? nil : selectedCollectionID
        q.recursive = query.includeSubfolders
        q.sort = LibraryQuery.Sort(rawValue: query.sort.rawValue) ?? .captured
        q.descending = query.descending
        q.text = query.text
        q.rejectedOnly = query.rejectedOnly && supportsAdjustments && !needsLibraryUpgrade
        q.ratings = query.ratings.sorted()
        q.minRating = query.minimumRating
        q.colorTags = query.colorLabels.sorted()
        q.kinds = query.kinds.map(\.rawValue).sorted()
        q.capturedFrom = query.capturedFrom
        q.capturedTo = query.capturedTo
        q.cameraModels = Array(query.cameras)
        q.lenses = Array(query.lenses)
        q.keywords = query.keywords.sorted()
        q.full = true
        q.checkFiles = true
        if query.developedOnly { q.images = try await developedImages(h) }
        return q
    }

    /// The helper's uuids of the pictures in this library SpektraLab has a frame of: its paths looked up.
    private func developedImages(_ h: String) async throws -> [String] {
        refreshFrameIndex()
        let sid = selectedSourceID ?? Self.appLibraryID
        if let c = developedCache[sid], c.frames == frameIndexCount { return c.images }
        let paths = framedPaths.map { URL(fileURLWithPath: $0) }
        guard !paths.isEmpty else { return [] }
        var out: [String] = []
        for chunk in stride(from: 0, to: paths.count, by: 500) {
            let r = try await client.lookup(h, paths: Array(paths[chunk..<min(chunk + 500, paths.count)]))
            out += r.results.compactMap { $0.found ? $0.match?.image : nil }
        }
        out = Array(Set(out))
        developedCache[sid] = (frameIndexCount, out)
        return out
    }

    /// An image's cells (PRD-G §2): one per present variant, in `variants[]`' order (the helper's, by position), side by
    /// side in the image's sort place whatever the sort — Capture One's browser. Each is numbered by its index there.
    /// Under a rating or colour filter only the variants that match it are shown, as Capture One filters variants: the
    /// helper matches an image when one of its variants matches (spklib 0.4.0) and lists all of them; the row carries
    /// each variant's rating and tag, so the rest are left out here. A filter the row cannot judge per variant (a
    /// keyword, a smart album's criteria) shows them all, and an image is never left with no cell.
    private func cells(_ i: LibraryImage, source s: MacSource) -> [MacImage] {
        guard i.variants.count > 1 else { return [row(i, variant: i.variants.first, number: 1, source: s, many: false)] }
        let all = Array(i.variants.enumerated())
        let shown = all.filter { query.shows($0.element) }
        return (shown.isEmpty ? all : shown).map { row(i, variant: $0.element, number: $0.offset + 1, source: s, many: true) }
    }

    /// One cell: the image's, with the variant's own rating, label and frame. `many`: the image has more than one, and
    /// the cell's id names its variant.
    func row(_ i: LibraryImage, variant v: LibraryVariant?, number: Int, source s: MacSource, many: Bool) -> MacImage {
        let url = i.url
        return MacImage(
            id: .init(source: s.id, image: i.uuid, variant: many ? v?.uuid : nil), url: url, fileName: i.fileName,
            kind: MacImage.FileKind(rawValue: i.kind) ?? .other, capturedLocal: i.capturedLocal,
            captureDate: Self.wallClock(i.capturedLocal), isRejected: v?.rejected == true, clockOffset: i.clockOffset ?? 0, rating: v?.rating ?? i.rating,
            colorLabel: (v?.colorTag ?? i.colorTag).flatMap(MacColorLabel.init(rawValue:)),
            cameraMake: i.camera?.make, cameraModel: i.camera?.model, lens: i.camera?.lens,
            exposure: Self.exposureText(i.exposure),
            pixelSize: i.width.flatMap { w in i.height.map { PixelSize(width: w, height: $0) } },
            isOffline: i.exists == false, isTrashed: i.trashed, isRemoved: i.originState == "removed",
            fromCaptureOne: i.isCaptureOne, primaryVariant: i.variants.first?.uuid, variantCount: max(1, i.variants.count),
            variant: v?.uuid, variantNumber: number,
            develop: developInfo(path: url.path, variant: v?.uuid, primary: number == 1))
    }

    private func facetsFrom(_ f: LibraryFacets, source s: MacSource, handle h: String, base: LibraryQuery) async -> MacFacets {
        var out = MacFacets()
        out.total = f.total
        out.rejected = f.rejected ?? 0
        out.ratings = f.rating.compactMap { c in c.value.int.map { .init(value: $0, count: c.count) } }
        out.colorLabels = f.colorTag.compactMap { c in c.value.int.map { .init(value: $0, count: c.count) } }
        out.kinds = f.kind.compactMap { c in c.value.string.map { .init(value: $0, count: c.count) } }
        out.years = f.captured.years.compactMap { c in c.value.string.map { .init(value: $0, count: c.count) } }
        out.months = f.captured.months.compactMap { c in c.value.string.map { .init(value: $0, count: c.count) } }
        out.days = f.captured.days.compactMap { c in c.value.string.map { .init(value: $0, count: c.count) } }
        out.undated = f.captured.undated
        out.cameras = f.camera.map { .init(value: $0.value.string, count: $0.count) }
        for c in f.camera { if let m = c.value.string, let make = c.make { out.cameraMakes[m] = make } }
        out.lenses = f.lens.map { .init(value: $0.value.string, count: $0.count) }
        out.keywords = f.keyword.compactMap { c in c.value.string.map { .init(value: $0, count: c.count) } }
        out.undescribed = f.undescribed
        // "Developed" is the app's knowledge: its frames among this scope, counted by the helper.
        var dq = base
        dq.images = (try? await developedImages(h)) ?? []
        out.developed = dq.images?.isEmpty == false ? ((try? await client.facets(h, dq))?.total ?? 0) : 0
        return out
    }

    // MARK: - the join with the app's library

    func refreshFrameIndex() {
        guard let frames = model?.library.frames else { return }
        guard frames.count != frameIndexCount else { return }
        var index: [String: LibraryFrame.ID] = [:]
        var paths: Set<String> = []
        for f in frames {
            // A pair's row is its file in the app's storage (`MacPairRows.swift`); its picture is its guide.
            if f.isPair { let k = keyed(Self.pairFile(f).path); index[k] = f.id; paths.insert(k); continue }
            // A double exposure's row is its recipe the same way (`MacDoubleRows.swift`).
            if f.isDouble { let k = keyed(Self.doubleFile(f).path); index[k] = f.id; paths.insert(k); continue }
            guard let url = f.picture.fileURL else { continue }
            let k = keyed(url.path)
            index[f.variant.map { Self.variantKey(k, $0) } ?? k] = f.id
            // images.lookup compares catalog paths literally. A local /private/tmp path
            // can be shortened to /tmp by Foundation, so keep its original spelling too.
            paths.insert(url.path)
            paths.insert(k)
        }
        frameIndex = index
        framedPaths = paths
        frameIndexCount = frames.count
    }

    /// The index's key of a variant's frame: the file's key, then its variant uuid.
    nonisolated static func variantKey(_ fileKey: String, _ variant: String) -> String { fileKey + "#" + variant }

    /// **The join** (PRD-G §2): the frame of a file's variant — the one made for that variant, else, for the image's
    /// primary variant only, the file's frame with no variant (every frame of 2.3.x, and a file two libraries share).
    /// Another variant without a frame of its own has none: it never shows, opens or pastes onto the primary's edit.
    /// Call `refreshFrameIndex` first.
    private func frameID(path: String, variant: String?, primary: Bool) -> LibraryFrame.ID? {
        let k = keyed(path)
        if let variant, let id = frameIndex[Self.variantKey(k, variant)] { return id }
        return primary ? frameIndex[k] : nil
    }

    /// A cell's frame, by its file and its variant.
    private func frameID(of row: MacImage) -> LibraryFrame.ID? {
        frameID(path: row.url.path, variant: row.variant, primary: row.isPrimaryVariant)
    }

    private func developInfo(path: String, variant: String?, primary: Bool) -> MacDevelopInfo? {
        guard let id = frameID(path: path, variant: variant, primary: primary), let f = model?.library.frame(id) else { return nil }
        return Self.developInfo(f)
    }

    nonisolated static func developInfo(_ f: LibraryFrame) -> MacDevelopInfo {
        let catalog = StockCatalog.shared
        let state: MacDevelopInfo.State
        switch f.develop {
        case .failed: state = .failed
        case .queued, .developing, .waiting: state = .inQueue
        // A develop whose file is missing (`DevelopedPicture.isMissing`) reads not developed: it is made again.
        case .developed: state = f.shownDevelop != nil || f.isDemo ? .developed : .notDeveloped
        }
        return MacDevelopInfo(frameID: f.id,
                              film: f.appliesFilm ? catalog.stock(f.edit.params.filmStock)?.name : nil,
                              // The Digital Intermediate takes the paper's place (2.2.1): it is what the frame is "on".
                              paper: !f.appliesFilm ? nil
                                  : f.edit.params.digitalIntermediateActive(filmIsPositive: catalog.isSlide(f.edit.params.filmStock))
                                  ? L("Digital Intermediate")
                                  // Nothing is printed on a scanned film, a slide or a negative set to No Paper.
                                  : catalog.isScanned(f.edit.params) ? L("Scanned") : catalog.stock(f.edit.params.printStock)?.name,
                              state: state)
    }

    /// Bumped each time a folder is relinked (`MacRelink.swift`): what Settings › Library reads its folders again on.
    private(set) var relinks = 0

    /// Frames were pointed at their files' new folder (Locate Missing Originals): the join's memos are of the old paths.
    /// The index is keyed by path and rebuilt by frame count, which a relink does not change; the developed lookup is
    /// kept by frame count too.
    func framesRepointed() {
        trashRevision &+= 1
        frameIndexCount = -1
        developedCache = [:]
        keys = [:]
        relinks += 1
        refreshFrameIndex()
    }

    /// A Finder folder source's own folder, where its location was relinked: the row and the sources list say where it is
    /// now (its library is unchanged).
    func sourceFolderMoved(_ id: MacSource.ID, to path: String) {
        update(id) { $0.path = path }
        save()
    }

    /// Re-reads the develop column of the loaded rows: after a return from Develop, say.
    func refreshDevelopInfo() {
        frameIndexCount = -1
        refreshFrameIndex()
        // Only the rows that changed: writing an equal value still tells every view of `images` to draw again.
        for i in images.indices where selectedSource?.kind != .appLibrary {
            let info = developInfo(path: images[i].url.path, variant: images[i].variant, primary: images[i].isPrimaryVariant)
            if images[i].develop != info { images[i].develop = info }
        }
        noteVariantNumbers()
    }

    /// The number each loaded cell's frame has among its image's variants, kept for the launch: an export names a
    /// variant beyond the first by it (`variantNumber(of:)`), also after another source has been selected.
    @ObservationIgnored private var variantNumbers: [LibraryFrame.ID: Int] = [:]

    private func noteVariantNumbers() {
        for c in images { if let f = c.develop?.frameID { variantNumbers[f] = c.variantCount > 1 ? c.variantNumber : 1 } }
    }

    /// A frame's number among its image's variants (PRD-G §3: an export names the second `<name>-2`): from the cells
    /// loaded now, else as they last were in this launch. Nil for a frame no cell has joined this launch (a frame of
    /// the app's own, an agent's), which is named as before.
    func variantNumber(of frame: LibraryFrame.ID) -> Int? {
        if let c = images.first(where: { $0.develop?.frameID == frame }) { return c.variantCount > 1 ? c.variantNumber : 1 }
        return variantNumbers[frame]
    }

    nonisolated static func key(_ path: String) -> String {
        (path as NSString).standardizingPath.precomposedStringWithCanonicalMapping
    }

    // MARK: - adding sources

    func newCatalog(named name: String, in folder: URL) async throws -> MacSource {
        try await create(name: name, in: folder, kind: .catalog)
    }

    func newSession(named name: String, in folder: URL) async throws -> MacSource {
        try await create(name: name, in: folder, kind: .session)
    }

    private func create(name: String, in folder: URL, kind: LibraryKind) async throws -> MacSource {
        let target = folder.appending(path: name)
        let made = try await client.create(at: target, kind: kind, name: name)
        let s = MacSource(id: UUID(), kind: kind == .session ? .session : .catalog, name: name, path: made.info.path,
                          libraryPath: made.info.path, addedAt: Date(), catalogUUID: kind == .catalog ? made.info.uuid : nil)
        sources.append(s)
        handles[s.id] = (made.library, await host.launches)
        save()
        await select(source: s.id)
        return s
    }

    func open(_ picked: URL) async throws -> MacSource {
        let url = MacLibraryDocuments.sourceURL(picked)
        let path = url.standardizedFileURL.path
        if let known = sources.first(where: { $0.path.map(Self.key) == Self.key(path) }) {
            await select(source: known.id)
            return known
        }
        let fm = FileManager.default
        var s: MacSource
        let ext = url.pathExtension.lowercased()
        let names = (try? fm.contentsOfDirectory(atPath: path)) ?? []
        if ext == "spkcatalog" || names.contains("Library.spkdb") {
            let h = try await client.open(url)
            let matches = sources.filter { $0.kind == .catalog && $0.catalogUUID == h.info.uuid }
            if matches.count == 1, let existing = matches.first, let previous = existing.path,
               !fm.fileExists(atPath: previous) {
                update(existing.id) {
                    $0.path = h.info.path
                    $0.libraryPath = h.info.path
                    $0.name = h.info.name
                    $0.previousCatalogPaths = ($0.previousCatalogPaths ?? []).filter { $0 != previous } + [previous]
                }
                handles[existing.id] = (h.library, await host.launches)
                await select(source: existing.id)
                return try source(existing.id)
            }
            s = MacSource(id: UUID(), kind: .catalog, name: h.info.name, path: h.info.path, libraryPath: h.info.path,
                          addedAt: Date(), catalogUUID: h.info.uuid)
        } else if picked.pathExtension.lowercased() == "spksession" || names.contains(where: { $0.lowercased().hasSuffix(".spksession") }) {
            let h = try await client.open(url)
            s = MacSource(id: UUID(), kind: .session, name: h.info.name, path: h.info.path, libraryPath: h.info.path, addedAt: Date())
        } else if let c1 = CaptureOneSource.kind(of: url) {
            let folder = ext == "cosessiondb" ? url.deletingLastPathComponent() : url
            let name = CaptureOneSource.name(of: folder, c1)
            if c1 == .catalog {
                let probe = try await client.probeCaptureOne(folder)
                guard probe.supported else { throw LibraryError(.unsupported, probe.reason ?? "Made by a newer Capture One") }
                s = MacSource(id: UUID(), kind: .captureOneCatalog, name: name, path: folder.path, addedAt: Date())
                s.format = probe.format
            } else {
                s = try await ownLibrary(.captureOneSession, folder: folder, name: name)
            }
        } else {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                throw MacLibraryError.notSupported("Not a library or a folder: \(url.lastPathComponent)")
            }
            s = try await ownLibrary(.folder, folder: url, name: url.lastPathComponent)
        }
        sources.append(s)
        save()
        await select(source: s.id)
        return sources.first { $0.id == s.id } ?? s
    }

    /// Rebind only files under a known former Originals root that the moved catalog now lists
    /// at its new root. Keep the original frame IDs, which own the edits and their history.
    private func rebindManagedOriginals(_ source: MacSource, handle: String) async throws {
        guard let past = source.previousCatalogPaths, let current = source.url, let library = model?.library else { return }
        let fm = FileManager.default
        let registered = Set(sources.compactMap(\.path).map(Self.key))
        let roots = past.filter { !registered.contains(Self.key($0)) && !fm.fileExists(atPath: $0) }.map {
            URL(fileURLWithPath: $0).appending(path: "Originals").standardizedFileURL.pathComponents
        }
        guard !roots.isEmpty else { return }
        let originals = current.appending(path: "Originals")
        let candidates = library.frames.compactMap { frame -> (LibraryFrame.ID, URL, URL)? in
            guard let url = frame.picture.fileURL else { return nil }
            let parts = url.standardizedFileURL.pathComponents
            guard let root = roots.first(where: { parts.starts(with: $0) && parts.count > $0.count }) else { return nil }
            let newURL = parts.dropFirst(root.count).reduce(originals) { $0.appending(path: String($1)) }
            return (frame.id, url, newURL)
        }
        guard !candidates.isEmpty else { return }
        let paths = Array(Set(candidates.map { $0.2 }))
        var confirmed: Set<String> = []
        for start in stride(from: 0, to: paths.count, by: 500) {
            let batch = Array(paths[start..<min(start + 500, paths.count)])
            let looked = try await client.lookup(handle, paths: batch)
            confirmed.formUnion(looked.results.filter(\.found).map { Self.key($0.path) })
        }
        guard selectedSourceID == source.id, try self.source(source.id).url == current else { return }
        var occupied = Set(library.frames.compactMap { frame in
            frame.picture.fileURL.map { LibraryFileVariant(url: $0.standardizedFileURL, variant: frame.variant) }
        })
        library.batch {
            for (id, old, new) in candidates {
                guard confirmed.contains(Self.key(new.path)), fm.fileExists(atPath: new.path),
                      let frame = library.frame(id), frame.picture.fileURL == old,
                      occupied.insert(LibraryFileVariant(url: new.standardizedFileURL, variant: frame.variant)).inserted else { continue }
                library.update(id) { $0.picture = .file(new); $0.original = .available }
            }
        }
        frameIndexCount = -1
        developedCache.removeValue(forKey: source.id)
    }

    /// A Capture One session or a Finder folder: a catalog of the app's own that references the folder.
    private func ownLibrary(_ kind: MacSource.Kind, folder: URL, name: String) async throws -> MacSource {
        let id = UUID()
        let lib = Self.ownLibraries.appending(path: id.uuidString + ".spkcatalog")
        try FileManager.default.createDirectory(at: Self.ownLibraries, withIntermediateDirectories: true)
        let made = try await client.create(at: lib, kind: .catalog, name: name)
        let added = try await working("Reading \(name)…") {
            try await self.client.addFolder(made.library, folder, skip: Self.skips(kind))
        }
        var s = MacSource(id: id, kind: kind, name: name, path: folder.path, libraryPath: made.info.path, addedAt: Date())
        s.imageCount = added.sync.added
        handles[id] = (made.library, await host.launches)
        return s
    }

    func addFolder(_ url: URL, to id: MacSource.ID?) async throws {
        let s = try source(id)
        guard s.acceptsFolders else { throw s.isReadOnly ? MacLibraryError.readOnly : MacLibraryError.notSupported("Folders are added to a SpektraLab catalog or session.") }
        let h = try await handle(s)
        let r = try await working("Adding \(url.lastPathComponent)…") {
            try await self.client.addFolder(h, url)
        }
        activity.lastSync = Self.say(r.sync)
        if s.id == selectedSourceID {
            await refreshTree()
            await reload()
            describeSoon(s)
        }
    }

    func stopWatching(_ folder: MacWatchedFolder.ID) async throws {
        let s = try source(nil)
        let h = try await handle(s)
        try await client.removeFolder(h, folder: folder)
        await refreshTree()
    }

    func importFiles(_ urls: [URL], into id: MacSource.ID?, mode: MacImportMode?) async throws -> Int {
        let s = try source(id)
        guard s.acceptsImports else { throw s.isReadOnly ? MacLibraryError.readOnly : MacLibraryError.notSupported("Import into a SpektraLab catalog or session.") }
        let h = try await handle(s)
        let mode = mode ?? s.defaultImport
        // The header is read here and passed in: the helper never opens a picture.
        let items = await Task.detached(priority: .userInitiated) {
            urls.map { url -> LibraryClient.AddItem in
                let d = MacHeaders.read(url)
                return LibraryClient.AddItem(url: url, capturedLocal: d.capturedLocal, width: d.width, height: d.height,
                                             cameraMake: d.cameraMake, cameraModel: d.cameraModel, lens: d.lens)
            }
        }.value
        let r = try await working("Importing \(urls.count) files…") {
            try await self.client.add(h, items, copy: mode == .copy)
        }
        if s.id == selectedSourceID {
            await refreshTree()
            await reload()
        }
        return r.added
    }

    func remove(source id: MacSource.ID) {
        guard id != Self.appLibraryID else { return }
        if let h = handles[id] { Task { [client] in try? await client.close(h.handle) } }
        handles[id] = nil
        sources.removeAll { $0.id == id }
        if selectedSourceID == id {
            selectedSourceID = nil
            tree = .empty
            images = []
            keys = [:]
            total = 0
            facets = .empty
        }
        save()
    }

    // MARK: - keeping in step

    func synchronize(_ id: MacSource.ID?) async {
        guard let id = id ?? selectedSourceID else { return }
        await model?.library.recheckFolders()
        await synchronize(id, checkingOriginals: true)
    }

    private func synchronize(_ id: MacSource.ID, checkingOriginals: Bool) async {
        guard let s = try? source(id), s.kind != .appLibrary else { return }
        lastAutoSync[s.id] = Date()
        do {
            let h = try await handle(s)
            var changed = false
            switch s.kind {
            case .captureOneCatalog:
                let r = try await working("Reading \(s.name)…") { try await self.client.sync(h) }
                changed = r.changedAnything
                activity.lastSync = r.skipped == true ? "Capture One: unchanged" : "Capture One: \(r.images?.added ?? 0) added, \(r.images?.updated ?? 0) changed, \(r.images?.removed ?? 0) removed"
                update(s.id) { $0.syncedAt = Date(); $0.status = .ready }
            default:
                let r = try await working("Looking at \(s.name)…") { try await self.client.syncFolders(h) }
                changed = r.changedAnything
                let all = r.folders + (r.session.map { [$0] } ?? [])
                activity.lastSync = all.map(Self.say).joined(separator: "; ")
                let offline = all.contains { $0.offline == true }
                update(s.id) { $0.syncedAt = Date(); $0.status = offline ? .offline : .ready }
                describeSoon(s)
            }
            if changed || checkingOriginals {
                guard s.id == selectedSourceID else { return }
                await refreshTree()
                guard s.id == selectedSourceID else { return }
                if changed {
                    await reload(keepingRows: true)
                } else {
                    await refreshLoadedOriginals(s.id)
                }
            }
        } catch {
            failed(s, error)
        }
    }

    /// A referenced file can disappear without changing any catalog row. Update only availability,
    /// so the pages on screen, their selection and any metadata edits made during the check are kept.
    private func refreshLoadedOriginals(_ id: MacSource.ID) async {
        let g = generation
        originalCheckRevision += 1
        let revision = originalCheckRevision
        let urls = Set(images.map(\.url))
        let offline = await Task.detached(priority: .userInitiated) {
            Dictionary(uniqueKeysWithValues: urls.map { ($0, !FileManager.default.fileExists(atPath: $0.path)) })
        }.value
        guard id == selectedSourceID, g == generation, revision == originalCheckRevision else { return }
        for i in images.indices {
            if let isOffline = offline[images[i].url], images[i].isOffline != isOffline {
                images[i].isOffline = isOffline
            }
        }
    }

    /// On activation: the selected source, at most once a minute.
    private func autoSync() async {
        guard let s = selectedSource, s.isHelperBacked else { return }
        if let last = lastAutoSync[s.id], Date().timeIntervalSince(last) < 60 { refreshDevelopInfo(); return }
        await synchronize(s.id, checkingOriginals: false)
        refreshDevelopInfo()
    }

    /// A disk came or went: one refresh, a second after the burst settles (a disk with three volumes
    /// mounts three times). A source that never opened (its disk away at launch, so no tree) is opened
    /// again; an open one is synced and its tree and rows read again, so their offline marks follow
    /// the disk even when the sync itself changed nothing. The app library's linked folders are asked
    /// again too.
    private func disksChanged() {
        diskSync?.cancel()
        diskSync = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            Log.note(.library, "mac library: a disk came or went", ["source": self.selectedSource?.kind.rawValue ?? "none"])
            await self.model?.library.recheckFolders()
            guard let s = self.selectedSource else { return }
            if self.tree.all.isEmpty {
                await self.select(source: s.id)
            } else {
                await self.synchronize(s.id, checkingOriginals: false)
                guard s.id == self.selectedSourceID else { return }
                await self.refreshTree()
                guard s.id == self.selectedSourceID else { return }
                await self.reload(keepingRows: true)
            }
        }
    }

    /// AppKit's `NSWorkspace.shared.notificationCenter`, reached through the runtime (UIKit has no
    /// word for a disk mounting), as `MacScrollMonitor` reaches `NSEvent`. Nil if AppKit says no.
    private static var workspaceCentre: NotificationCenter? {
        let shared = NSSelectorFromString("sharedWorkspace")
        guard let cls: AnyClass = NSClassFromString("NSWorkspace"),
              let method = class_getClassMethod(cls, shared) else { return nil }
        typealias Get = @convention(c) (AnyClass, Selector) -> NSObject?
        let workspace = unsafeBitCast(method_getImplementation(method), to: Get.self)(cls, shared)
        return workspace?.value(forKey: "notificationCenter") as? NotificationCenter
    }

    /// The files a folder sync added are described from their headers, a hundred at a time, in the
    /// background; the rows and facets fill in as it goes.
    private func describeSoon(_ s: MacSource) {
        guard describing == nil else { return }
        describing = Task { [weak self] in
            defer { self?.describing = nil }
            guard let self else { return }
            var done = 0
            do {
                let h = try await self.handle(s)
                var q = LibraryQuery()
                q.described = false
                q.checkFiles = false
                q.sort = .added
                while !Task.isCancelled {
                    let page = try await self.client.images(h, q, offset: 0, limit: 100)
                    if page.images.isEmpty { break }
                    let items = await Task.detached(priority: .utility) {
                        page.images.map { i -> LibraryDescription in
                            var d = MacHeaders.read(i.url)
                            d.image = i.uuid
                            return d
                        }
                    }.value
                    let n = try await self.client.describe(h, items)
                    if n == 0 { break }
                    done += n
                }
            } catch {
                Log.warn(.library, "mac library: describe stopped", ["error": error.localizedDescription])
            }
            if done > 0 {
                Log.note(.library, "mac library: described", ["images": done])
                if s.id == self.selectedSourceID { await self.reload(keepingRows: true) }
            }
        }
    }

    // MARK: - one picture

    func detail(of id: MacImage.ID) async throws -> MacImageDetail {
        let s = try source(id.source)
        if s.kind == .appLibrary {
            guard let uuid = UUID(uuidString: id.image), let f = model?.library.frame(uuid) else { throw LibraryError(.notFound, "No such frame") }
            return MacImageDetail(image: Self.row(f, source: s.id), fileSize: nil, albums: [], variants: [])
        }
        let h = try await handle(s)
        let d = try await client.image(h, id.image)
        refreshFrameIndex()
        // The cell's own variant: the one its id names (a deleted one is not there to read), else the primary.
        let index: Int
        if let named = id.variant {
            guard let i = d.variants.firstIndex(where: { $0.uuid == named }) else { throw LibraryError(.notFound, "No such variant") }
            index = i
        } else {
            index = 0
        }
        let v = d.variants.indices.contains(index) ? d.variants[index] : nil
        let image = MacImage(
            id: id, url: URL(fileURLWithPath: d.path), fileName: d.fileName, kind: MacImage.FileKind(rawValue: d.kind) ?? .other,
            capturedLocal: d.capturedLocal, captureDate: Self.wallClock(d.capturedLocal), isRejected: v?.rejected == true, clockOffset: d.clockOffset ?? 0, rating: v?.rating ?? 0,
            colorLabel: v?.colorTag.flatMap(MacColorLabel.init(rawValue:)), cameraMake: d.camera?.make,
            cameraModel: d.camera?.model, lens: d.camera?.lens, exposure: Self.exposureText(d.exposure),
            pixelSize: d.width.flatMap { w in d.height.map { PixelSize(width: w, height: $0) } },
            isOffline: d.exists == false, isTrashed: false, isRemoved: false, fromCaptureOne: d.origin == "capture_one",
            primaryVariant: d.variants.first?.uuid, variantCount: max(1, d.variants.count),
            variant: v?.uuid, variantNumber: index + 1,
            develop: developInfo(path: d.path, variant: v?.uuid, primary: index == 0))
        return MacImageDetail(
            image: image, fileSize: d.fileSize, albums: (d.albums ?? []).compactMap(\.name),
            variants: d.variants.map {
                .init(id: $0.uuid, position: $0.position, rating: $0.rating ?? 0,
                      colorLabel: $0.colorTag.flatMap(MacColorLabel.init(rawValue:)), captureOneRating: $0.captureOne?.rating,
                      captureOneColorLabel: $0.captureOne?.colorTag.flatMap(MacColorLabel.init(rawValue:)))
            })
    }

    func setRating(_ rating: Int?, for ids: [MacImage.ID]) async throws {
        try await setMeta(ids, patch: rating.map { r in { $0.rating = r } }) { c, h, variants in
            try await c.setMeta(h, variants: variants, rating: .some(rating))
        }
    }

    func setColorLabel(_ label: MacColorLabel?, for ids: [MacImage.ID]) async throws {
        try await setMeta(ids, patch: label == nil ? nil : { $0.colorLabel = label == .unlabelled ? nil : label }) { c, h, variants in
            try await c.setMeta(h, variants: variants, colorTag: .some(label?.rawValue))
        }
    }

    func adjust(_ change: LibraryAdjustment, reverse: Bool = false, allowUpgrade: Bool = false) async throws {
        guard let s = selectedSource, s.managesRecords, supportsAdjustments,
              sourceRevision == change.revision, s.id == change.source else { throw MacLibraryError.readOnly }
        let h = try await handle(s)
        guard change.revision == sourceRevision else { throw MacLibraryError.noSource }
        if needsLibraryUpgrade {
            guard allowUpgrade else { throw MacLibraryError.readOnly }
            try await client.upgrade(h)
            guard change.revision == sourceRevision else { throw MacLibraryError.noSource }
            needsLibraryUpgrade = false
        }
        try await client.adjust(h, kind: change.kind.rawValue,
                                changes: change.values.map { (id, from, to) in reverse ? (id, to, from) : (id, from, to) })
        if sourceRevision == change.revision { await reload(keepingRows: true) }
    }

    func setTrashed(_ trashed: Bool, for ids: [MacImage.ID]) async throws {
        guard model?.exporter.movingOriginals != true else { throw TrashScope.changed }
        guard let first = ids.first else { return }
        let s = try source(first.source)
        guard s.managesRecords, ids.allSatisfy({ $0.source == s.id }) else { throw MacLibraryError.readOnly }
        let revision = sourceRevision
        trashRevision &+= 1
        let h = try await handle(s)
        guard revision == sourceRevision else { throw MacLibraryError.noSource }
        try await client.trash(h, images: Array(Set(ids.map(\.image))), trashed: trashed)
        guard selectedSourceID == s.id, revision == sourceRevision else { return }
        await refreshTree()
        guard revision == sourceRevision else { return }
        await reload()
    }

    func deleteAlbum(_ album: MacCollection.ID, revision: Int) async throws {
        let s = try source(selectedSourceID)
        guard s.managesRecords, let row = tree.find(album), row.isEditable, row.kind == .album,
              tree.find(row.parentID)?.kind.isFixed != true else { throw MacLibraryError.readOnly }
        let h = try await handle(s)
        guard revision == sourceRevision else { return }
        try await client.deleteAlbum(h, album: album)
        guard revision == sourceRevision else { return }
        let selected = selectedCollectionID == album
        await refreshTree()
        if selected && revision == sourceRevision { await select(collection: tree.defaultSelection) }
    }

    /// Snapshot the unfiltered collection *before* showing Empty. Re-read on
    /// confirmation, even if the count is unchanged. For Delete, scope each
    /// lookup to the selected image IDs. The UI may only show some variants.
    func reviewTrash(_ scope: TrashScope) async throws -> TrashReview {
        guard scope.matches(self), let s = selectedSource, s.managesRecords, supportsSystemTrash,
              let trash = tree.fixed.first(where: { $0.kind == .trash }) else { throw TrashScope.changed }
        let h = try await handle(s)
        var query = LibraryQuery()
        query.collection = trash.id
        query.sort = .added
        query.checkFiles = false
        let selected = scope.selected.map { Set($0.keys.map(\.image)).sorted() }
        var items: [TrashReview.Item] = []
        var seen = Set<String>()
        for start in stride(from: 0, to: selected?.count ?? 1, by: 500) {
            query.images = selected.map { Array($0[start..<min(start + 500, $0.count)]) }
            var offset = 0
            let expected = query.images?.count ?? scope.count
            while offset < expected {
                guard scope.matches(self) else { throw TrashScope.changed }
                let page = try await client.images(h, query, offset: offset, limit: min(pageSize, 1000))
                guard scope.matches(self), page.total == expected, !page.images.isEmpty else { throw TrashScope.changed }
                refreshFrameIndex()
                for row in page.images {
                    guard row.trashed, seen.insert(row.uuid).inserted else { throw TrashScope.changed }
                    var frames: [LibraryFrame.ID: FrameEdit] = [:]
                    for (index, variant) in row.variants.enumerated() {
                        if let id = frameID(path: row.path, variant: variant.uuid, primary: index == 0),
                           let frame = model?.library.frame(id) { frames[id] = frame.edit }
                    }
                    items.append(.init(image: row.uuid, path: row.path, variants: row.variants, frames: frames))
                }
                offset += page.images.count
            }
        }
        guard items.count == scope.count else { throw TrashScope.changed }
        if let selected = scope.selected {
            let paths = Dictionary(uniqueKeysWithValues: items.map { ($0.image, $0.path) })
            guard selected.allSatisfy({ paths[$0.key.image] == $0.value }) else { throw TrashScope.changed }
        }
        return TrashReview(scope: scope, items: items, sourceName: s.name)
    }

    /// A Finder folder may reference the same original as a linked catalog,
    /// outside its .cocatalog package. Look in local mirrors in batches. No
    /// Capture One database is opened, even when its volume is absent.
    private func linkedOriginals(_ items: [TrashReview.Item]) async throws -> Set<String> {
        func registered() -> Set<String> {
            Set(sources.filter { $0.kind == .captureOneCatalog }.compactMap(\.libraryPath))
        }
        let mirrors = registered()
        guard !mirrors.isEmpty else { return [] }
        var handles: [String] = []
        for path in mirrors {
            let mirror = try await client.open(URL(fileURLWithPath: path))
            guard mirror.info.origin.kind == "capture_one.catalog" else { throw TrashScope.changed }
            handles.append(mirror.library)
        }
        var protected = Set<String>()
        for start in stride(from: 0, to: items.count, by: 500) {
            let batch = items[start..<min(start + 500, items.count)].map { ($0.image, $0.path) }
            // Resolve aliases off the main actor. Only the lookup gets these
            // extra paths. The actual move always takes the exact reviewed one.
            let paths = await Task.detached(priority: .utility) {
                batch.flatMap { image, path -> [(String, URL)] in
                    var names: Set<String> = [path]
                    if let buffer = realpath(path, nil) {
                        defer { free(buffer) }
                        let absolute = String(cString: buffer)
                        names.insert(absolute)
                        if absolute.hasPrefix("/private/var/") || absolute.hasPrefix("/private/tmp/") {
                            names.insert(String(absolute.dropFirst("/private".count)))
                        }
                    }
                    return names.map { (image, URL(fileURLWithPath: $0, isDirectory: false)) }
                }
            }.value
            for mirror in handles {
                guard !Task.isCancelled else { throw TrashScope.changed }
                let results = try await client.lookup(mirror, paths: paths.map(\.1)).results
                guard results.count == paths.count else { throw TrashScope.changed }
                for (item, row) in zip(paths, results) where row.found { protected.insert(item.0) }
            }
        }
        guard registered() == mirrors else { throw TrashScope.changed }
        return protected
    }

    func moveToSystemTrash(_ review: TrashReview) async throws {
        let scope = review.scope
        guard let model, scope.matches(self), let s = selectedSource, s.managesRecords, supportsSystemTrash else {
            throw TrashScope.changed
        }
        func checkVisit() throws {
            guard scope.matches(self), !Task.isCancelled else { throw TrashScope.changed }
            guard !MacExportRun.shared.isRunning, !model.exporter.isExporting else {
                throw MacLibraryError.notSupported(L("Wait for export to finish."))
            }
            guard !MacBatchDevelop.shared.isRunning, !adjustmentHistory.busy, !MacVariantActions.shared.busy else {
                throw TrashScope.changed
            }
        }
        try checkVisit()
        guard !model.exporter.movingOriginals else { throw TrashScope.changed }
        let h = try await handle(s)
        let protected = try await linkedOriginals(review.items)
        try checkVisit()
        if needsLibraryUpgrade {
            guard scope.upgrade else { throw TrashScope.changed }
            try await client.upgrade(h)
            try checkVisit()
            needsLibraryUpgrade = false
        }
        let current = try await reviewTrash(scope)
        try checkVisit()
        guard current.items == review.items, !model.exporter.movingOriginals else { throw TrashScope.changed }
        model.exporter.movingOriginals = true
        defer { model.exporter.movingOriginals = false }

        var removed = 0, failures = Set<String>()
        var retire = Set<LibraryFrame.ID>()
        var failed: Error?
        do {
            // No request can expand the confirmed set. The SDK verifies each
            // path, identity, origin and live Trash flag under its writer lock.
            for start in stride(from: 0, to: review.items.count, by: 500) {
                try checkVisit()
                let batch = review.items[start..<min(start + 500, review.items.count)].filter { item in
                    if protected.contains(item.image) { failures.insert("read_only"); return false }
                    for (id, edit) in item.frames {
                        guard let frame = model.library.frame(id), frame.edit == edit, model.openSession(id) == nil,
                              !frame.develop.isBusy else { failures.insert("editing"); return false }
                    }
                    return true
                }
                guard !batch.isEmpty else { continue }
                let result = try await client.moveToSystemTrash(h, items: batch.map { ($0.image, $0.path) })
                let refused = Set(result.refused.map(\.image))
                failures.formUnion(result.refused.map(\.code))
                guard refused.count == result.refused.count, refused.isSubset(of: batch.map(\.image)),
                      result.removed == batch.count - refused.count,
                      result.filesMoved == (result.removed > 0 || result.refused.contains { $0.code == "check_trash" }) else {
                    throw MacLibraryError.notSupported(L("Check macOS Trash and the original locations before trying again."))
                }
                removed += result.removed
                for item in batch where !refused.contains(item.image) { retire.formUnion(item.frames.keys) }
            }
        } catch { failed = error }
        if !retire.isEmpty {
            // Generated recipes have one placement, and their frame's picture
            // is an app preview rather than the descriptor moved by the helper.
            let recipes = retire.filter { model.library.frame($0)?.isComposite == true }
            let safe = await unsharedFrames(retire.subtracting(recipes), except: scope.source).union(recipes)
            let unchanged = Set(review.items.flatMap { item in
                item.frames.compactMap { id, edit in
                    model.library.frame(id)?.edit == edit && model.openSession(id) == nil ? id : nil
                }
            })
            let done = safe.intersection(unchanged)
            if !done.isEmpty {
                model.remove(done, movedToTrash: true)
                frameIndexCount = -1
            }
        }
        developedCache[scope.source] = nil
        if selectedSourceID == scope.source {
            await refreshTree()
            if selectedSourceID == scope.source { await reload() }
        }
        if !failures.isEmpty || failed != nil {
            let uncertain = failures.contains("check_trash") || failed != nil
            var notes = uncertain ? [L("Check macOS Trash and the original locations before trying again.")]
                                  : [L("Moved \(removed) of \(scope.count) originals to macOS Trash.")]
            if failures.contains("read_only") { notes.append(L("Protected originals, including those linked to Capture One, stay in place.")) }
            if failures.contains("editing") { notes.append(L("Finish editing or developing these pictures first.")) }
            if failures.contains("identity_unavailable") {
                notes.append(L("Reconnect the disk, put the pictures back, then move them to Trash again."))
            }
            if !failures.isDisjoint(with: ["unavailable", "changed", "not_found", "not_trashed"]) {
                notes.append(L("Some originals changed or are unavailable. Check their locations and reconnect any missing disks."))
            }
            if !failures.isDisjoint(with: ["trash_failed", "record_failed"]) {
                notes.append(L("The move failed. Check disk space and permissions. The affected records are still in SpektraLab Trash."))
            }
            throw MacLibraryError.notSupported(notes.joined(separator: " "))
        }
    }

    /// The name of the disk `url` is on, where that disk is not connected.
    nonisolated static func missingDisk(of url: URL) -> String? {
        let parts = url.standardizedFileURL.pathComponents
        guard parts.count > 2, parts[1] == "Volumes", !FileManager.default.fileExists(atPath: "/Volumes/" + parts[2]) else { return nil }
        return parts[2]
    }

    /// `meta.set` on the cells' own variants (PRD-G: a rating or a label is a variant's, as in Capture One; the other
    /// variants of the image keep theirs). On a Capture One catalog it writes SpektraLab's override in
    /// the mirror (`COALESCE(override, Capture One's)`; a sync never touches it), never Capture One's file;
    /// the app library has no ratings. With a `patch` the loaded rows are changed in place and only the
    /// facets are asked again, so a key held over the grid does not empty and refill it; without one (a
    /// value handed back to Capture One, which only the helper knows) the page is read again.
    private func setMeta(_ ids: [MacImage.ID], patch: ((inout MacImage) -> Void)?,
                         _ body: (LibraryClient, String, [String]) async throws -> Void) async throws {
        guard let first = ids.first else { return }
        let s = try source(first.source)
        guard s.isHelperBacked else { throw MacLibraryError.readOnly }
        let h = try await handle(s)
        let wanted = Set(ids)
        let loaded = images.filter { wanted.contains($0.id) }
        var variants = loaded.compactMap(\.variant)
        // A picture that is not among the loaded rows (an agent's call names any picture of the source,
        // `AgentExecutor`; the window's own keys only ever name loaded ones): its variant — the one its id names,
        // else its first — is asked of the helper, as Info's panel asks it.
        let unloaded = wanted.subtracting(loaded.map(\.id))
        for id in unloaded where id.source == s.id {
            if let v = try await detail(of: id).image.variant { variants.append(v) }
        }
        guard !variants.isEmpty else { return }
        try await body(client, h, variants)
        metadataRevision += 1
        guard let patch else { await reload(keepingRows: true); return }
        for i in images.indices where wanted.contains(images[i].id) { patch(&images[i]) }
        await refreshFacets()
    }

    /// The facets of the scope as it stands, the rows left as they are.
    private func refreshFacets() async {
        guard let s = selectedSource, s.kind != .appLibrary else { return }
        let g = generation
        do {
            let h = try await handle(s)
            let q = try await libraryQuery(s, h)
            let f = try await client.facets(h, q)
            guard g == generation else { return }
            facets = await facetsFrom(f, source: s, handle: h, base: q)
        } catch {
            Log.warn(.library, "mac library: facets not read", ["error": error.localizedDescription])
        }
    }

    // MARK: - into Develop

    /// The most pictures one carry takes into Develop: each becomes a frame, developed only when it is opened
    /// (2026-10-24: an arrival queues nothing on the Mac, `AppServices.develop`).
    nonisolated static let carryLimit = 500

    func openInDevelop(_ id: MacImage.ID) async throws {
        try await openInDevelop([id], focus: id)
    }

    /// Develop on `focus`, its filmstrip the pictures `ids` in that order (the grid's selection, a
    /// collection) instead of the whole app library (`MacDevelopCarry`, read by `DevelopWindowContent`). A
    /// picture without a frame is made one, all of them in one arrival; one that is offline is left out,
    /// unless it is `focus`. The set is also kept as a small session of the app's own (`keepCarried`).
    func openInDevelop(_ ids: [MacImage.ID], focus: MacImage.ID) async throws {
        guard let model else { return }
        do {
            try await openCarried(ids, focus: focus, model: model)
        } catch {
            // No page opened: the mode row's wish (编辑, say) is not left armed for the next one
            // (`MacDevelopWanted`, the owner, 2026-10-26).
            MacDevelopWanted.surface = nil
            throw error
        }
    }

    private func openCarried(_ ids: [MacImage.ID], focus: MacImage.ID, model: AppServices) async throws {
        var seen = Set<MacImage.ID>()
        let ids = (ids.contains(focus) ? ids : [focus] + ids).filter { seen.insert($0).inserted }
        let (frames, files) = try await frames(for: ids, focus: focus)
        guard let open = frames[focus] else { throw LibraryError(.notFound, "No such frame") }
        MacDevelopCarry.shared.frames = ids.compactMap { frames[$0] }
        keepCarried(files)
        model.router.toLibrary()
        model.router.open(.develop(open))
    }

    /// The frames of the pictures `ids` (of one source), made for those without, in one arrival — what
    /// Develop and Export take. One that is offline and has no frame is left out, unless it is `focus`,
    /// which throws. At most `carryLimit`. With each frame, the files that have one, in `ids`' order.
    /// The last frame-making's turn (`frames(for:)`): the next one waits for it.
    @ObservationIgnored private var framingTail: Task<Void, Never>?

    func frames(for ids: [MacImage.ID], focus: MacImage.ID? = nil) async throws -> (frames: [MacImage.ID: LibraryFrame.ID], files: [URL]) {
        guard let model, let first = focus ?? ids.first else { return ([:], []) }
        guard ids.count <= Self.carryLimit else { throw MacLibraryError.tooMany }
        let s = try source(first.source)
        var frames: [MacImage.ID: LibraryFrame.ID] = [:]
        if s.kind == .appLibrary {
            for id in ids { if let f = UUID(uuidString: id.image) { frames[id] = f } }
            return (frames, ids.compactMap { frames[$0].flatMap { model.library.frame($0)?.picture.fileURL } })
        }
        // One frame-making at a time, store-wide, in the order asked (2026-11-05): a paste making frames
        // for 200 RAWs and a Return into Develop on the same pictures each read the frame index, await
        // the probe, then make frames, so two at once made two LibraryFrames for one file. The second
        // waits here and then finds the first's frames in the refreshed index. Since variants (PRD-G) the
        // same holds per (file, variant): one frame for each, never two.
        return try await framing(s, focus: focus) { [self] in
            let loaded = Dictionary(images.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var rows: [MacImage] = []
            for id in ids {
                if let row = loaded[id] { rows.append(row) } else if id == focus { rows.append(try await detail(of: id).image) }
            }
            return rows
        }
    }

    func frames(forRows rows: [MacImage]) async throws -> [MacImage.ID: LibraryFrame.ID] {
        guard let first = rows.first else { return [:] }
        guard rows.count <= Self.carryLimit else { throw MacLibraryError.tooMany }
        let s = try source(first.id.source)
        if s.kind == .appLibrary {
            var frames: [MacImage.ID: LibraryFrame.ID] = [:]
            for r in rows { if let f = UUID(uuidString: r.id.image) { frames[r.id] = f } }
            return frames
        }
        return try await framing(s, focus: nil) { rows }.frames
    }

    /// The frames of `rows`, made for those without: one frame-making at a time, store-wide (`framingTail`). `rows` is
    /// asked once this one's turn has come, so it reads the library as the frame-making before it left it.
    private func framing(_ s: MacSource, focus: MacImage.ID?, rows made: () async throws -> [MacImage]) async throws
        -> (frames: [MacImage.ID: LibraryFrame.ID], files: [URL]) {
        guard let model else { return ([:], []) }
        var frames: [MacImage.ID: LibraryFrame.ID] = [:]
        let previous = framingTail
        let (held, release) = AsyncStream<Void>.makeStream()
        framingTail = Task { await previous?.value; for await _ in held {} }
        defer { release.finish() }
        await previous?.value
        let rows = try await made()
        refreshFrameIndex()
        var adopt: [MacImage] = []
        for r in rows {
            if let known = r.develop?.frameID ?? frameID(of: r) {
                frames[r.id] = known
            } else if FileManager.default.fileExists(atPath: r.url.path) {
                adopt.append(r)
            } else if r.id == focus {
                throw MacLibraryError.offline(r.fileName)
            }
        }
        if !adopt.isEmpty {
            // Info's "Original" row: the source, then the folder the file is in. Per (file, variant): the primary's frame
            // has no variant (the file's own, as before 2.4.0), another variant's is made with its uuid.
            let made = await ImportService(model: model).adoptLibraryFiles(adopt.map {
                (url: $0.url, variant: $0.isPrimaryVariant ? nil : $0.variant, disk: s.name,
                 path: $0.url.deletingLastPathComponent().lastPathComponent)
            })
            for r in adopt {
                if let f = made[LibraryFileVariant(url: r.url, variant: r.isPrimaryVariant ? nil : r.variant)] { frames[r.id] = f }
            }
            // Made from a catalog's picture: in a catalog already, so never the move's to offer.
            move.noteInCatalog(Array(made.values))
            refreshDevelopInfo()
        }
        // Their develops are kept with this library from now on, as Capture One keeps a catalog's previews
        // in the catalog (`MacLibraryPreviews.swift`).
        model.housePreviews(Array(frames.values), from: s)
        if let focus, frames[focus] == nil { throw MacLibraryError.unreadable(rows.first { $0.id == focus }?.fileName ?? "") }
        return (frames, rows.filter { frames[$0.id] != nil }.map(\.url))
    }

    /// The most the Light Table holds (`LightTableModel`'s 99).
    nonisolated static let tableLimit = 99

    /// The Light Table from the library (its header's loupe, a picture's menu; the owner, 2026-10-24:
    /// "Where should we enter the Light Table? It should be in the library page somewhere"). Of the
    /// chosen pictures, the ones the table takes (`MacLightTableCarry.takes`: "only those with edit
    /// history in SpektraLab, and those that have film size records") are carried and laid on it when its
    /// page opens; the others are left where they are, and no frame is made for any of them. With
    /// nothing chosen the table opens as it was left; with nothing it takes, it does not open.
    func putOnLightTable(_ ids: [MacImage.ID]) async throws {
        guard let model else { return }
        if !ids.isEmpty {
            refreshFrameIndex()
            let loaded = Dictionary(images.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let frames = ids.compactMap { id -> LibraryFrame.ID? in
                if id.source == Self.appLibraryID { return UUID(uuidString: id.image) }
                guard let row = loaded[id] else { return nil }
                return row.develop?.frameID ?? frameID(of: row)
            }
            let taken = frames.filter { model.library.frame($0).map(MacLightTableCarry.takes) ?? false }
            guard !taken.isEmpty else { throw MacLibraryError.notForTable }
            guard taken.count <= Self.tableLimit else { throw MacLibraryError.tooManyForTable }
            MacLightTableCarry.shared.frames = taken
        }
        model.router.toLibrary()
        model.router.open(.lightTable)
    }

    /// Where the carried sets are kept: `Libraries/Carried/`, the last one only.
    nonisolated static var carriedRoot: URL { LibraryHost.defaultStore.appending(path: "Carried") }

    /// The carried set as a small SpektraLab session of the app's own, `Libraries/Carried/<time>/`, its
    /// pictures by reference (nothing is copied into its `Capture/`). The one before is closed and deleted.
    /// Develop does not wait for it; a session that cannot be made is said in the log and nothing else.
    private func keepCarried(_ files: [URL]) {
        let previous = carried
        carried = nil
        carrying?.cancel()
        carrying = Task { [weak self] in
            guard let self else { return }
            if let previous {
                try? await self.client.close(previous.handle)
                try? FileManager.default.removeItem(at: previous.folder)
            }
            MacDevelopCarry.shared.session = nil
            guard !files.isEmpty, !Task.isCancelled else { return }
            let name = Self.carriedStamp.string(from: Date())
            let folder = Self.carriedRoot.appending(path: name)
            do {
                try FileManager.default.createDirectory(at: Self.carriedRoot, withIntermediateDirectories: true)
                let made = try await self.client.create(at: folder, kind: .session, name: name)
                self.carried = (made.library, folder)
                _ = try await self.client.add(made.library, files.map { LibraryClient.AddItem(url: $0) }, copy: false)
                MacDevelopCarry.shared.session = URL(fileURLWithPath: made.info.path)
                Log.note(.library, "mac library: carried into Develop", ["images": files.count])
            } catch {
                Log.warn(.library, "mac library: carried session not made", ["error": error.localizedDescription])
            }
        }
    }

    /// The carried sessions a last launch left: deleted at start, before any is made.
    private nonisolated static func clearCarried() {
        try? FileManager.default.removeItem(at: carriedRoot)
    }

    private static let carriedStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f
    }()

    // MARK: - variants (PRD-G part 1: the model and these calls; the acts, menus and badges are part 2's)

    /// What New Variant or Clone Variant made: the new cell, its frame and the helper's variant.
    struct MadeVariant: Sendable, Equatable {
        let cell: MacImage.ID
        let frame: LibraryFrame.ID
        let variant: String
    }

    /// **New Variant** (`clone` false) or **Clone Variant** (`clone` true) of the cell `id` (PRD-G §3), Capture One's
    /// two: `variant.create {image, from_variant?}`, then the new variant's frame —
    /// - New: the edit a fresh open gets (`ImportService.adoptLibraryFiles`: Settings' new-frame rule, the RAW
    ///   defaults), not the photograph's untouched decode (§7.2);
    /// - Clone: a copy of the cell's frame's edit, the whole of it (`ImportService.cloneFrame`, §7.3); a cell with no
    ///   frame yet is given its own first (what opening it makes), so the clone is equal to what it shows. Its preview
    ///   is developed at once, as a paste's is (`AppServices.develop`, the preview tier), so its tile is not stale.
    ///
    /// Either has **no history** (`AppServices.history` is keyed by frame id, and a new frame has none: PRD-F §8.6),
    /// and its previews are kept with this library (`housePreviews`). The rows are read again; the new cell is
    /// `MadeVariant.cell`, after its image's other cells. Nothing is selected or opened here.
    ///
    /// Refused: a half-frame pair's or a double exposure's row (`notForVariants`, §7.5), a picture with no helper
    /// variant (the app library, `readOnly`), an offline or unreadable file (the helper's new variant is deleted again,
    /// so no cell is left without a frame it could make).
    func newVariant(of id: MacImage.ID, clone: Bool) async throws -> MadeVariant {
        guard let model else { throw MacLibraryError.noSource }
        let revision = sourceRevision
        let s = try source(id.source)
        guard s.isHelperBacked, s.kind != .appLibrary else { throw MacLibraryError.readOnly }
        let row = try await self.row(id)
        guard let from = row.variant else { throw MacLibraryError.readOnly }
        refreshFrameIndex()
        let had = row.develop?.frameID ?? frameID(of: row)
        if row.kind == .pair || had.flatMap({ model.library.frame($0)?.isComposite }) == true { throw MacLibraryError.notForVariants }
        guard FileManager.default.fileExists(atPath: row.url.path) else { throw MacLibraryError.offline(row.fileName) }
        // The clone's original: the cell's frame, made first where it has none (one at a time, `frames(for:)`).
        var original: LibraryFrame.ID?
        if clone { original = try await frames(for: [id], focus: id).frames[id] }
        let h = try await handle(s)
        guard revision == sourceRevision else { throw MacLibraryError.noSource }
        let made: LibraryNewVariant
        do { made = try await client.newVariant(h, image: id.image, from: clone ? from : nil) } catch { throw Self.variantError(error) }
        let service = ImportService(model: model)
        let frame: LibraryFrame.ID?
        if let original {
            frame = service.cloneFrame(of: original, variant: made.variant)
        } else {
            frame = await service.adoptLibraryFile(row.url, variant: made.variant, disk: s.name,
                                                   path: row.url.deletingLastPathComponent().lastPathComponent)
        }
        guard let frame else {
            _ = try? await client.deleteVariant(h, variant: made.variant)
            await reload(keepingRows: true)
            throw MacLibraryError.unreadable(row.fileName)
        }
        move.noteInCatalog([frame])
        model.housePreviews([frame], from: s)
        if clone { model.develop(frame) }
        Log.note(.library, "mac library: variant made", ["clone": clone, "position": made.position])
        refreshDevelopInfo()
        await reload(keepingRows: true)
        return MadeVariant(cell: MacImage.ID(source: s.id, image: id.image, variant: made.variant), frame: frame, variant: made.variant)
    }

    /// **Delete Variant** (PRD-G §3): the helper's `variant.delete`, then the variant's frame with everything the app
    /// kept of it — its queued work, develops, previews, full renders, edit history and the RAW proxy no other frame
    /// names (`AppServices.remove`). Never the file, never the image (its other variants, its albums). The image is read
    /// again after: the next variant may now be its primary (spklib 0.4.0). Refused for the image's last variant
    /// (`lastVariant`: Move to Trash deals with the image), for one of Capture One's in a mirror (`readOnly`), for a
    /// pair's or a double's row.
    ///
    /// A frame a half-frame pair or a double exposure is made of is **kept** (PRD-G §3: "the pair keeps the frame it
    /// was made from"): only the helper's row goes, and the piece still develops from it.
    func deleteVariant(_ id: MacImage.ID) async throws {
        guard let model else { throw MacLibraryError.noSource }
        let revision = sourceRevision
        let s = try source(id.source)
        guard s.isHelperBacked, s.kind != .appLibrary else { throw MacLibraryError.readOnly }
        let row = try await self.row(id)
        guard row.kind != .pair, let variant = row.variant else { throw MacLibraryError.notForVariants }
        guard row.variantCount > 1 else { throw MacLibraryError.lastVariant }
        refreshFrameIndex()
        let frame = row.develop?.frameID ?? frameID(of: row)
        if let frame, model.library.frame(frame)?.isComposite == true { throw MacLibraryError.notForVariants }
        let h = try await handle(s)
        guard revision == sourceRevision else { throw MacLibraryError.noSource }
        guard !LibraryLocks(model).contains(picture: id, frame: frame) else { throw BatchEditError.changed }
        do { _ = try await client.deleteVariant(h, variant: variant) } catch { throw Self.variantError(error) }
        if let frame {
            // A mirror and its independent copy may share even a secondary
            // variant UUID. Keep the frame on an inconclusive lookup, too.
            let removable = await unsharedFrames([frame], except: s.id)
            guard sourceRevision == revision else { return }
            if !removable.isEmpty && !LibraryLocks(model).contains(picture: id, frame: frame) {
                model.remove([frame])
            } else if model.library.frame(frame)?.variant == nil {
                await frameForNewPrimary(of: id.image, row: row, source: s, handle: h, model: model)
            }
        }
        guard sourceRevision == revision else { return }
        Log.note(.library, "mac library: variant deleted", ["frame": frame != nil])
        refreshDevelopInfo()
        await reload(keepingRows: true)
    }

    /// The file's frame was kept for another library, so this image's next variant — its primary now — would join it by
    /// the path (`frameID(path:variant:primary:)`) and show that library's edit as its own. Where it has no frame of its
    /// own (one of Capture One's never opened), it is given one now, stamped with its variant, with the edit a fresh open
    /// gets — before the delete returns, so no cell ever joins the other library's frame. A file that cannot be read gets
    /// none (said in the log).
    private func frameForNewPrimary(of image: String, row: MacImage, source s: MacSource, handle h: String, model: AppServices) async {
        guard let next = try? await client.image(h, image).variants.first?.uuid else { return }
        frameIndexCount = -1
        refreshFrameIndex()
        guard frameIndex[Self.variantKey(keyed(row.url.path), next)] == nil else { return }
        let made = await ImportService(model: model).adoptLibraryFile(row.url, variant: next, disk: s.name,
                                                                      path: row.url.deletingLastPathComponent().lastPathComponent)
        if let made {
            move.noteInCatalog([made])
            model.housePreviews([made], from: s)
            Log.note(.library, "mac library: the image's new primary given a frame of its own")
        } else {
            Log.warn(.library, "mac library: the image's new primary could not be given a frame of its own", ["file": row.fileName])
        }
    }

    /// Two catalogs can use the same path and variant UUID (a linked catalog and its copy).
    /// A piece or another catalog still owns its frame, even when the current record is removed.
    func unsharedFrames(_ ids: Set<LibraryFrame.ID>, except source: MacSource.ID) async -> Set<LibraryFrame.ID> {
        guard let model else { return [] }
        let registeredSources = Set(sources.map(\.id))
        let used = Set(model.library.frames.flatMap(\.composedOf))
        var result = ids.subtracting(used)
        let files = Dictionary(grouping: result.compactMap { id -> (String, LibraryFrame.ID)? in
            guard let url = model.library.frame(id)?.picture.fileURL else { return nil }
            return (Self.key(url.path), id)
        }, by: { $0.0 })
        let paths = Array(files.keys)
        for other in sources where other.id != source && other.isHelperBacked && !paths.isEmpty {
            do {
                let h: String
                if other.kind == .captureOneCatalog, let path = other.libraryPath {
                    h = try await client.open(URL(fileURLWithPath: path)).library
                } else { h = try await handle(other) }
                for start in stride(from: 0, to: paths.count, by: 500) {
                    let urls = paths[start..<min(start + 500, paths.count)].map { URL(fileURLWithPath: $0) }
                    let rows = try await client.lookup(h, paths: urls).results
                    guard rows.count == urls.count else { return [] }
                    for (url, row) in zip(urls, rows) where row.found {
                        for item in files[Self.key(url.path)] ?? [] { result.remove(item.1) }
                    }
                }
            } catch { return [] }
        }
        guard registeredSources == Set(sources.map(\.id)) else { return [] }
        return result.subtracting(model.library.frames.flatMap(\.composedOf))
    }

    private func row(_ id: MacImage.ID) async throws -> MacImage {
        if let r = images.first(where: { $0.id == id }) { return r }
        return try await detail(of: id).image
    }

    /// The helper's refusals of a variant call, as the library says them.
    private nonisolated static func variantError(_ error: Error) -> Error {
        switch (error as? LibraryError)?.code {
        case .lastVariant?: MacLibraryError.lastVariant
        case .readOnly?: MacLibraryError.readOnly
        default: error
        }
    }

    // MARK: - a frame as a row

    /// A frame of the app's library as a row (Develop's Export, `MacExportPage`): no catalog behind it.
    nonisolated static func row(_ f: LibraryFrame, source: MacSource.ID) -> MacImage {
        let local = wallClockString(f.captureDate)
        return MacImage(
            id: .init(source: source, image: f.id.uuidString), url: f.picture.fileURL ?? URL(fileURLWithPath: "/"),
            fileName: f.fileName, kind: f.isRAW ? .raw : .raster, capturedLocal: local, captureDate: f.captureDate,
            rating: 0, colorLabel: nil, cameraMake: nil, cameraModel: f.camera, lens: nil, exposure: f.exposure,
            pixelSize: f.originalSize, isOffline: !f.original.isAvailable, isTrashed: false, isRemoved: false,
            fromCaptureOne: false, primaryVariant: nil, variantCount: 1, develop: developInfo(f))
    }

    // MARK: - small things

    func working<T>(_ what: String, _ body: () async throws -> T) async rethrows -> T {
        activity.working = what
        defer { activity.working = nil }
        return try await body()
    }

    private func failed(_ s: MacSource, _ error: Error) {
        let status: MacSource.Status
        switch (error as? LibraryError)?.code {
        case .sourceBusy?: status = .busy
        case .inUse?: status = .inUse
        case .notFound?: status = .offline
        default:
            if case MacLibraryError.offline? = error as? MacLibraryError { status = .offline }
            else { status = .failed(error.localizedDescription) }
        }
        update(s.id) { $0.status = status }
        activity.problem = "\(s.name): \(error.localizedDescription)"
        Log.warn(.library, "mac library: source refused", ["kind": s.kind.rawValue, "error": error.localizedDescription])
    }

    nonisolated static func say(_ r: LibraryFolderSync) -> String {
        if r.offline == true { return "\((r.path as NSString?)?.lastPathComponent ?? "folder"): not connected" }
        return "\((r.path as NSString?)?.lastPathComponent ?? "folder"): \(r.added ?? 0) new, \(r.moved ?? 0) moved, \(r.removed ?? 0) gone"
    }

    nonisolated static func utc(_ s: String?) -> Date? {
        guard let s else { return nil }
        return try? Date(s, strategy: .iso8601)
    }

    /// "2024-01-08T23:39:04" (the camera's wall clock) as that wall clock in this Mac's time zone.
    nonisolated static func wallClock(_ s: String?) -> Date? {
        guard let s else { return nil }
        return wallClockFormatter.date(from: s)
    }

    nonisolated static func wallClockString(_ d: Date) -> String { wallClockFormatter.string(from: d) }

    /// One formatter for every row: making one per row was most of a 9,658-row listing's time.
    /// (DateFormatter is thread-safe since macOS 10.9 / the operating system 7.)
    nonisolated private static let wallClockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }()

    nonisolated static func exposureText(_ e: LibraryImage.Exposure?) -> String? {
        guard let e else { return nil }
        var parts: [String] = []
        if let t = e.shutter, t > 0 { parts.append(t < 1 ? "1/\(Int((1 / t).rounded())) s" : String(format: "%g s", (t * 10).rounded() / 10)) }
        if let f = e.aperture, f > 0 { parts.append(String(format: "f/%g", (f * 10).rounded() / 10)) }
        if let iso = e.iso, iso > 0 { parts.append("ISO \(Int(iso))") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - the import flow (Sources/Mac/Import, 2026-10-24)

extension CatalogSourcesStore {
    /// Every file the library holds, its trash included (the helper's own check counts a trashed file as
    /// there), as paths and as names with sizes. Pages of 5,000 full rows: the owner's 9,658-image mirror
    /// lists in 175 ms (MAC-LIBRARY-DATA §5).
    func existingFiles(in id: MacSource.ID) async throws -> MacImportExisting {
        let s = try source(id)
        guard s.isHelperBacked else { throw MacLibraryError.notSupported("Import into a SpektraLab catalog or session.") }
        let h = try await handle(s)
        var q = LibraryQuery()
        q.full = true
        q.checkFiles = false
        q.includeTrashed = true
        q.sort = .added
        var out = MacImportExisting()
        var offset = 0
        while true {
            let page = try await client.images(h, q, offset: offset, limit: 5000)
            for i in page.images {
                out.paths.insert(Self.key(i.path))
                if let size = i.fileSize { out.namesAndSizes.insert(MacImportExisting.nameAndSize(i.fileName, size)) }
            }
            offset += page.images.count
            if page.images.isEmpty || offset >= page.total { break }
        }
        return out
    }

    /// One `images.add` of an import in chunks. The first chunk that adds anything makes the import's
    /// Recent Imports album; later chunks pass it as `collection` with `recent_import: false`, so one
    /// import is one album however many chunks it takes (the owner: "import in batches").
    func importChunk(_ files: [MacImportFile], into id: MacSource.ID, copyIntoLibrary: Bool,
                     album: String?) async throws -> MacImportChunk {
        let s = try source(id)
        guard s.acceptsImports else { throw s.isReadOnly ? MacLibraryError.readOnly : MacLibraryError.notSupported("Import into a SpektraLab catalog or session.") }
        let h = try await handle(s)
        let items = files.map { f -> LibraryClient.AddItem in
            let d = f.header
            return LibraryClient.AddItem(url: f.url, capturedLocal: d?.capturedLocal, width: d?.width, height: d?.height,
                                         cameraMake: d?.cameraMake, cameraModel: d?.cameraModel, lens: d?.lens,
                                         iso: d?.iso, aperture: d?.aperture, shutter: d?.shutter, focalLength: d?.focalLength)
        }
        let r = try await client.add(h, items, copy: copyIntoLibrary, collection: album, recentImport: album == nil)
        var out = MacImportChunk(added: r.added, album: album ?? r.recentImport)
        for item in r.results {
            let path = item.path ?? ""
            if let e = item.error { out.failed[path] = e }
            else if item.existing == true { out.existing += 1 }
            else if let image = item.image { out.images[path] = image }
        }
        return out
    }

    /// The library shows what arrived: the destination selected (its tree read again if it already was)
    /// and the import's Recent Imports album chosen in it.
    func showImport(in id: MacSource.ID, album: String?) async {
        if selectedSourceID != id { await select(source: id) } else { await refreshTree() }
        if let album, tree.find(album) != nil { await select(collection: album) } else { await reload() }
    }
}

// MARK: - the SpektraLab Library as catalogs (2026-10-24)

extension CatalogSourcesStore {
    /// `library.info`'s `copied_from` (spklib 0.3.0) as the source keeps it.
    nonisolated static func copiedFrom(_ info: LibraryInfo) -> MacCopiedFrom? {
        guard let c = info.copiedFrom else { return nil }
        return MacCopiedFrom(path: c.path, format: c.format, copiedAt: utc(c.copiedAt), updatedAt: utc(c.updatedAt))
    }

    /// `url` as a catalog's package: `.spkcatalog` added when the panel's name has none.
    nonisolated static func catalogURL(_ url: URL) -> URL {
        url.pathExtension.lowercased() == "spkcatalog" ? url : url.appendingPathExtension("spkcatalog")
    }

    /// A new, empty catalog at `url`, put on the list; selected unless `select` is false (the move selects
    /// its catalog only once it is full). With its handle, which the caller may use at once.
    func makeCatalog(at url: URL, select: Bool) async throws -> (source: MacSource, handle: String) {
        let url = Self.catalogURL(url)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let made = try await client.create(at: url, kind: .catalog, name: url.deletingPathExtension().lastPathComponent)
        let s = MacSource(id: UUID(), kind: .catalog, name: made.info.name, path: made.info.path,
                          libraryPath: made.info.path, addedAt: Date(), catalogUUID: made.info.uuid)
        sources.append(s)
        handles[s.id] = (made.library, await host.launches)
        save()
        if select { await self.select(source: s.id) }
        return (s, made.library)
    }

    func newCatalog(at url: URL) async throws -> MacSource {
        try await makeCatalog(at: url, select: true).source
    }

    func copyCaptureOne(_ id: MacSource.ID, to url: URL) async throws -> MacCopyReport {
        let s = try source(id)
        guard s.kind == .captureOneCatalog, let from = s.url else {
            throw MacLibraryError.notSupported("Only a Capture One catalog is copied into a SpektraLab catalog.")
        }
        let target = Self.catalogURL(url)
        // The mirror first, synced, so the copy carries SpektraLab's ratings and labels as they stand.
        let mirror = try? await handle(s)
        let name = target.deletingPathExtension().lastPathComponent
        let made = try await working("Copying \(s.name) into \(name)…") {
            try await self.client.copyCaptureOne(from, to: target, name: name, mirror: mirror)
        }
        var copy = MacSource(id: UUID(), kind: .catalog, name: made.info.name, path: made.info.path,
                             libraryPath: made.info.path, addedAt: Date(), catalogUUID: made.info.uuid)
        copy.copiedFrom = Self.copiedFrom(made.info) ?? MacCopiedFrom(path: from.path, format: s.format, copiedAt: Date())
        copy.imageCount = made.info.counts.images
        sources.append(copy)
        handles[copy.id] = (made.library, await host.launches)
        save()
        let r = made.report
        activity.lastSync = "\(copy.name): \(r.images ?? 0) images, \(r.collections ?? 0) collections copied from \(s.name)"
        Log.note(.library, "mac library: Capture One catalog copied", ["images": r.images ?? -1, "collections": r.collections ?? -1,
                                                                        "ms": r.ms ?? -1, "warnings": r.warnings?.count ?? 0])
        await select(source: copy.id)
        return MacCopyReport(source: sources.first { $0.id == copy.id } ?? copy, images: r.images ?? 0, variants: r.variants ?? 0,
                             collections: r.collections ?? 0, folders: r.folders ?? 0, keywords: r.keywords ?? 0,
                             albumMembers: r.albumMembers ?? 0, warnings: r.warnings ?? [], ms: r.ms ?? 0)
    }

    /// Keep the metadata-only copy (and its Update link) separate. Here
    /// the helper snapshots the selected mirror and copies all the files.
    func copyIndependent(_ source: MacSource, revision: Int, to url: URL) async throws {
        let visit = LibraryVisit(source: source.id, revision: revision)
        guard visit.matches(selectedSourceID, sourceRevision), let from = source.url,
              selectedSource?.url == from, source.isReadOnly else { throw MacLibraryError.noSource }
        guard try await client.libraryCapabilities().independentCopy else {
            throw MacLibraryError.notSupported(L("Update SpektraLab to make independent copies."))
        }
        let mirror = try await handle(source)
        let session = source.kind == .captureOneSession
        let target = session ? url : Self.catalogURL(url)
        let name = (session ? target : target.deletingPathExtension()).lastPathComponent
        let kind: LibraryKind = session ? .session : .catalog
        guard visit.matches(selectedSourceID, sourceRevision), selectedSource?.url == from else { throw MacLibraryError.noSource }
        let made = try await working(L("Copying \(source.name) and its originals…")) {
            try await self.client.copyIndependent(from, to: target, kind: kind, name: name, mirror: mirror)
        }
        guard made.info.kind == kind, made.info.origin.kind == "none", made.info.copiedFrom == nil else {
            throw MacLibraryError.readOnly
        }
        let copy = MacSource(id: UUID(), kind: session ? .session : .catalog, name: made.info.name,
                             path: made.info.path, libraryPath: made.info.path, addedAt: Date(),
                             catalogUUID: session ? nil : made.info.uuid, imageCount: made.info.counts.images)
        sources.append(copy)
        handles[copy.id] = (made.library, await host.launches)
        save()
        if visit.matches(selectedSourceID, sourceRevision) { await select(source: copy.id) }
    }

    func updateFromCaptureOne(_ id: MacSource.ID?) async throws -> MacUpdateReport {
        let s = try source(id)
        guard s.kind == .catalog else { throw MacLibraryError.notSupported("Only a catalog copied from Capture One is updated from it.") }
        let h = try await handle(s)
        // The Capture One catalog where the copy says it is; if it moved, the Capture One source's own path.
        var moved: URL?
        if let p = s.copiedFrom?.path, !FileManager.default.fileExists(atPath: p),
           let known = sources.first(where: { $0.kind == .captureOneCatalog && $0.copiedFromMatch(s) }), let u = known.url {
            moved = u
        }
        let r = try await working("Updating \(s.name) from Capture One…") {
            try await self.client.updateFromCaptureOne(h, source: moved)
        }
        var out = MacUpdateReport()
        out.skipped = r.skipped == true
        let i = r.images ?? LibraryCounts()
        out.added = i["added"]; out.updated = i["updated"]; out.unchanged = i["unchanged"]; out.gone = i["gone"]
        out.collections = (r.collections?.sum ?? 0) - (r.collections?["unchanged"] ?? 0)
        out.folders = (r.folders?.sum ?? 0) - (r.folders?["unchanged"] ?? 0)
        out.members = (r.members?.sum ?? 0) - (r.members?["unchanged"] ?? 0)
        out.conflictsKept = r.conflictsKept ?? 0
        out.warnings = r.warnings ?? []
        out.ms = r.ms ?? 0
        activity.lastSync = out.skipped ? "\(s.name): Capture One unchanged since the last update"
            : "\(s.name) from Capture One: \(out.added) added, \(out.updated) changed, \(out.gone) gone"
                + (out.conflictsKept > 0 ? ", \(out.conflictsKept) kept as SpektraLab's" : "")
        if let info = try? await client.info(h) {
            update(s.id) { $0.copiedFrom = Self.copiedFrom(info) ?? $0.copiedFrom; $0.imageCount = info.counts.images }
            save()
        }
        Log.note(.library, "mac library: updated from Capture One", ["skipped": out.skipped, "added": out.added,
                                                                      "updated": out.updated, "gone": out.gone, "ms": out.ms])
        if r.changedAnything, s.id == selectedSourceID {
            await refreshTree()
            await select(collection: selectedCollectionID ?? tree.defaultSelection)
        }
        return out
    }
}

private extension MacSource {
    /// A Capture One catalog source that is where a copy came from, by its path's name (a moved catalog
    /// keeps its name).
    func copiedFromMatch(_ copy: MacSource) -> Bool {
        guard let from = copy.copiedFrom?.path, let mine = path else { return false }
        return (from as NSString).lastPathComponent == (mine as NSString).lastPathComponent
    }
}

// MARK: - reading a header

/// What a file's header says, for `images.describe` and `images.add`: ImageIO's properties of its
/// first image, no pixel decoded. A RAW's own size is its decoder's (`ImportService.rawSize`, 35-70 ms a
/// file), so it is left out here; the frame reads it when the picture is opened in Develop.
enum MacHeaders {
    nonisolated static func read(_ url: URL) -> LibraryDescription {
        readIfReadable(url) ?? LibraryDescription(image: "")
    }

    /// The same, or nil when ImageIO cannot read the file at all: the import page's scan confirms a
    /// picture this way, at no cost beyond the header it reads anyway (2026-10-24).
    nonisolated static func readIfReadable(_ url: URL) -> LibraryDescription? {
        var d = LibraryDescription(image: "")
        var readable = false
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  CGImageSourceGetType(source) != nil, CGImageSourceGetCount(source) > 0,
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return }
            readable = true
            let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
            let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            let aux = props[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
            if let s = exif[kCGImagePropertyExifDateTimeOriginal] as? String, s.count >= 19 {
                // "2024:01:08 23:39:04" -> "2024-01-08T23:39:04": the wall clock, as Capture One keeps it.
                var c = Array(s.prefix(19))
                c[4] = "-"; c[7] = "-"; c[10] = "T"
                d.capturedLocal = String(c)
            }
            func clean(_ v: Any?) -> String? {
                let s = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return s?.isEmpty == false ? s : nil
            }
            d.cameraMake = clean(tiff[kCGImagePropertyTIFFMake])
            d.cameraModel = clean(tiff[kCGImagePropertyTIFFModel])
            d.lens = clean(exif[kCGImagePropertyExifLensModel]) ?? clean(aux[kCGImagePropertyExifAuxLensModel])
            d.iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first?.intValue
            d.aperture = (exif[kCGImagePropertyExifFNumber] as? NSNumber)?.doubleValue
            d.shutter = (exif[kCGImagePropertyExifExposureTime] as? NSNumber)?.doubleValue
            d.focalLength = (exif[kCGImagePropertyExifFocalLength] as? NSNumber)?.doubleValue
            let type = (CGImageSourceGetType(source) as String?).flatMap { UTType($0) } ?? UTType(filenameExtension: url.pathExtension)
            if type?.conforms(to: .rawImage) != true,
               var w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
               var h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, w > 0, h > 0 {
                if let o = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue, (5...8).contains(o) { swap(&w, &h) }
                d.width = w
                d.height = h
            }
        }
        return readable ? d : nil
    }
}
/// The frames the Mac library hands the Light Table, laid on it once when its page opens
/// (`LightTablePane.layCarried`).
@MainActor
final class MacLightTableCarry {
    static let shared = MacLightTableCarry()
    var frames: [LibraryFrame.ID] = []

    /// What may lie on the table, the one filter (the owner, 2026-10-24): a frame of SpektraLab's whose
    /// film's size is known, so it lies at its true millimetres. Known means SpektraLab has developed it
    /// (the owner: "even without the overscan, if you have the grain ever calculated, then you should
    /// know the size of the image": every develop sends `film_format_mm`, the size its grain was made at),
    /// or it carries the size itself: a film edge on (its format) or a half-frame pair. A picture only
    /// listed, or a frame never developed, has none.
    static func takes(_ frame: LibraryFrame) -> Bool {
        frame.isComposite || frame.edit.filmEdge.active || frame.developed != nil
    }

    func take() -> [LibraryFrame.ID] {
        defer { frames = [] }
        return frames
    }
}

/// What the Mac library last carried into Develop: the filmstrip's frames, in the grid's order, and the
/// session they were kept as. `DevelopWindowContent` takes it in place of the whole app library when the
/// frame it opens on is one of them; any other frame opens on the app library's strip, as before.
@MainActor
@Observable
final class MacDevelopCarry {
    static let shared = MacDevelopCarry()
    var frames: [LibraryFrame.ID] = []
    /// `Libraries/Carried/<time>/<time>.spksession`, once the helper has made it.
    var session: URL?

    /// The carried strip if `id` is on it.
    func strip(opening id: LibraryFrame.ID?) -> [LibraryFrame.ID]? {
        guard let id, frames.contains(id) else { return nil }
        return frames
    }
}
/// The order is the person's last choice, not 拍摄日期 ascending every launch (the owner, 2026-10-27).
extension MacImageQuery {
    private static let sortKey = "mac.library.sort", descendingKey = "mac.library.descending"

    static func remembered(_ defaults: UserDefaults = .standard) -> MacImageQuery {
        var q = MacImageQuery()
        if let raw = defaults.string(forKey: sortKey), let s = Sort(rawValue: raw) { q.sort = s }
        q.descending = defaults.bool(forKey: descendingKey)
        return q
    }

    func remember(_ defaults: UserDefaults = .standard) {
        defaults.set(sort.rawValue, forKey: Self.sortKey)
        defaults.set(descending, forKey: Self.descendingKey)
    }
}
