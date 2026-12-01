//  LUTStore.swift — the managed LUTs (DESIGN 2.5.0 §7, RFC edit-presets-and-luts): imported `.cube` files, kept by
//  the app, in `<root>/LUTs/`.
//
//  - **What is kept**: each accepted table normalised (`CubeLUT`, `Model/CubeLUT.swift`) as `<id>.spklut`, where `id` is
//    the hash of the table's content — the same table imported twice is one asset whatever its file's name, and a
//    table removed and imported again comes back under its old id, so every edit and preset that names it heals —
//    and an index, `index.json`, of what the person calls each one and what it expects:
//
//        {"version": 1, "luts": [{"id": "<32 hex>", "name": "Kodak 2383 D65", "size": 33, "encoding": "srgb",
//                                  "imported": <s since 2001>, "file": "Kodak 2383 D65.cube"}]}
//
//    The original file is read once, at its import, and never again.
//  - **The index** is written whole and atomically, sorted keys, by a file actor that applies each change to the file
//    as it is on disk at that moment (the pattern of `EditPresetFile`): two windows or two copies of the app never write
//    over each other's LUTs, and an entry this build cannot read (a newer build's, a damaged one) is kept where and as it
//    was and is not listed. A file that is not JSON is set aside beside itself (`index.damaged-<date>.json`, never
//    deleted) and the store starts empty; a newer `version` is left alone and the store is read-only.
//  - **Missing**: an index entry whose table file is not on disk (deleted by hand, damaged: its hash is checked when a
//    pass reads it) is the missing state, never a crash. A reference to an id the index does not have is missing too.
//    The picture is drawn without the LUT and every surface says so (the tool, a preset's mark, an export's summary).
//  - **Off the main actor**: every read, parse and write; the store publishes what the file holds after each change and
//    hands the passes their view of it (`LUTRegistry`).
//
//  No UIKit: `tools/lut_selftest.swift` compiles this.

import Foundation
import Observation

/// One managed LUT as the index lists it.
struct LUTAsset: Codable, Identifiable, Equatable, Sendable {
    /// The keys as they are written: renaming a property must not move its key.
    enum CodingKeys: String, CodingKey, CaseIterable {
        case id = "id", name = "name", size = "size", encoding = "encoding", imported = "imported", file = "file"
    }
    /// The table's content hash (`CubeLUT.id`).
    var id: String
    var name: String
    /// N, of N × N × N.
    var size: Int
    var encoding: LUTEncoding
    var imported: Date
    /// The name of the file it was imported from (display only; never read again).
    var file: String?

    var sizeText: String { "\(size) × \(size) × \(size)" }
    /// "33 × 33 × 33 · sRGB": the manager's second column.
    var detail: String { sizeText + Fmt.dot + encoding.title }

    init(id: String, name: String, size: Int, encoding: LUTEncoding, imported: Date = Date(), file: String? = nil) {
        self.id = id; self.name = name; self.size = size; self.encoding = encoding; self.imported = imported; self.file = file
    }

    /// Strict: an entry with an encoding or a size this build does not know is no entry of this build's (kept, not listed).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        size = try c.decode(Int.self, forKey: .size)
        encoding = try c.decode(LUTEncoding.self, forKey: .encoding)
        imported = try c.decodeIfPresent(Date.self, forKey: .imported) ?? .distantPast
        file = try c.decodeIfPresent(String.self, forKey: .file)
        guard id.count == 32, id.allSatisfy(\.isHexDigit), CubeLUT.sizes.contains(size), !name.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: c, debugDescription: "not a LUT of this build's")
        }
    }

    var object: [String: Any] {
        (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(self))) as? [String: Any] ?? [:]
    }
}

/// The index and the tables, read and written off the main actor.
actor LUTFiles {
    let folder: URL
    var index: URL { folder.appendingPathComponent("index.json") }
    init(folder: URL) { self.folder = folder }

    static let version = 1
    nonisolated static func tableName(_ id: String) -> String { id + ".spklut" }
    nonisolated func tableURL(_ id: String) -> URL { folder.appendingPathComponent(Self.tableName(id)) }

    /// The index's top level as this build makes it (`tools/persisted_names.py`'s root for `LUTs/index.json`).
    struct Format: Codable {
        var version = 1
        var luts: [LUTAsset]
        /// The keys as they are written: renaming a property must not move its key.
        enum CodingKeys: String, CodingKey { case version = "version", luts = "luts" }
    }

    struct Snapshot: Sendable {
        var assets: [LUTAsset] = []
        /// The ids whose table is on disk.
        var present: Set<String> = []
        /// Entries kept in the file and not listed (a newer build's, a damaged one).
        var held = 0
        var writable = true
        var note: Note?
    }
    enum Note: Sendable, Equatable { case unreadable, newerFile, setAside(String), notSaved }

    enum Op: Sendable {
        /// A new entry, or (same id) the entry as given: its table already written.
        case put(LUTAsset)
        /// Some keys of an entry set; every other key as it is.
        case set(String, [String: Data])
        case remove(String)
    }

    private enum Loaded { case list([String: Any], [Any]), absent, newer, unreadable, damaged }

    private func load() -> Loaded {
        guard FileManager.default.fileExists(atPath: index.path) else { return .absent }
        guard let data = try? Data(contentsOf: index) else { return .unreadable }
        guard let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .damaged }
        let version = top["version"] as? Int ?? 0
        if version > Self.version { return .newer }
        guard version == Self.version, let list = top["luts"] as? [Any] else { return .damaged }
        return .list(top, list)
    }

    static func entry(_ item: Any) -> LUTAsset? {
        guard let o = item as? [String: Any], let bytes = try? JSONSerialization.data(withJSONObject: o) else { return nil }
        return try? JSONDecoder().decode(LUTAsset.self, from: bytes)
    }

    private func snapshot(_ list: [Any]) -> Snapshot {
        var s = Snapshot()
        var seen = Set<String>()
        for item in list {
            guard let a = Self.entry(item), seen.insert(a.id).inserted else { s.held += 1; continue }
            s.assets.append(a)
            // Present is a copy that reads back as its id (a damaged copy is the missing state, as one deleted is): a
            // file that merely exists was listed as there, drawn by no pass, and its import again refused as a duplicate.
            if let data = try? Data(contentsOf: tableURL(a.id)), CubeLUT.read(data, expecting: a.id) != nil { s.present.insert(a.id) }
        }
        return s
    }

    func read() -> Snapshot {
        switch load() {
        case .absent: return Snapshot()
        case .unreadable: return Snapshot(writable: false, note: .unreadable)
        case .newer: return Snapshot(writable: false, note: .newerFile)
        case .damaged:
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss"
            let aside = folder.appendingPathComponent("index.damaged-" + f.string(from: Date()) + ".json")
            do { try FileManager.default.moveItem(at: index, to: aside) } catch { return Snapshot(writable: false, note: .unreadable) }
            return Snapshot(note: .setAside(aside.lastPathComponent))
        case .list(_, let list): return snapshot(list)
        }
    }

    /// `table` written as `id`'s managed copy, atomically (a copy already there is the same bytes: its name is its hash).
    func write(_ table: CubeLUT) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = tableURL(table.id)
        let bytes = table.normalisedBytes
        if let there = try? Data(contentsOf: url), there == bytes { return }
        try bytes.write(to: url, options: .atomic)
    }

    /// `ops` applied to the index as it is now, written atomically; what it then holds. A table removed goes with its
    /// entry.
    func apply(_ ops: [Op]) -> Snapshot {
        var top: [String: Any] = ["version": Self.version]
        var list: [Any] = []
        switch load() {
        case .absent: break
        case .list(let t, let l): top = t; list = l
        case .unreadable: return Snapshot(writable: false, note: .unreadable)
        case .damaged: return read()
        case .newer: return Snapshot(writable: false, note: .newerFile)
        }
        func place(_ id: String) -> Int? { list.firstIndex { ($0 as? [String: Any])?["id"] as? String == id } }
        var removed: [String] = []
        for op in ops {
            switch op {
            case .put(let a):
                if let i = place(a.id), var o = list[i] as? [String: Any] {
                    for (k, v) in a.object { o[k] = v }
                    list[i] = o
                } else { list.append(a.object) }
            case .set(let id, let keys):
                guard let i = place(id), var o = list[i] as? [String: Any] else { continue }
                for (k, v) in keys { o[k] = try? JSONSerialization.jsonObject(with: v, options: .fragmentsAllowed) }
                list[i] = o
            case .remove(let id):
                if let i = place(id) { list.remove(at: i); removed.append(id) }
            }
        }
        top["version"] = Self.version
        top["luts"] = list
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: top, options: [.sortedKeys]).write(to: index, options: .atomic)
        } catch {
            var s = read(); s.note = .notSaved; return s
        }
        for id in removed { try? FileManager.default.removeItem(at: tableURL(id)) }
        return snapshot(list)
    }

    /// The bytes the folder holds (Settings › Storage).
    func bytes() -> Int64 {
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
}

/// What one file of an import came to.
struct LUTImportOutcome: Identifiable, Equatable, Sendable {
    var id = UUID()
    /// The file's name.
    var file: String
    enum Result: Equatable, Sendable { case added(LUTAsset), restored(LUTAsset), refused(LUTRefusal) }
    var result: Result

    /// The list's line: the file, and what became of it.
    var line: String {
        switch result {
        case .added: L("Imported", as: "a LUT file's outcome")   // 已导入: the bare key is a gallery's name (导入)
        case .restored: L("Imported again: pictures and presets that use it have it back")
        case .refused(let why): why.line
        }
    }
    var refused: Bool { if case .refused = result { true } else { false } }
}

/// What a reference finds: nothing chosen, the asset, that it is missing (with the name it was chosen under), or — the
/// library not read yet, the first moments of a launch — that it is not known yet, which nothing treats as missing
/// (2026-11-25: before the list was read every LUT read as missing).
enum LUTState: Equatable {
    case none
    case available(LUTAsset)
    case missing(name: String)
    case loading(name: String)
}

@MainActor @Observable final class LUTLibrary {
    /// The app's (AppServices sets its folder at launch); a check's or a snapshot's lives in a scratch folder.
    static let shared = LUTLibrary(folder: nil)

    /// The LUTs, by name.
    private(set) var assets: [LUTAsset] = []
    /// The ids whose table is on disk.
    private(set) var present: Set<String> = []
    private(set) var loaded = false
    private(set) var canWrite = true
    /// The line under the list: a refusal of the file, a write that failed, a damaged index set aside.
    var error: String?
    /// The last import's lines, kept until dismissed (DESIGN §7: "a list that stays until dismissed").
    var outcomes: [LUTImportOutcome] = []
    private(set) var importing = false
    /// Bytes the folder holds, measured at each change (Settings › Storage).
    private(set) var bytes: Int64 = 0

    @ObservationIgnored private(set) var files: LUTFiles
    @ObservationIgnored private var queue: Task<Void, Never>?
    @ObservationIgnored let registry: LUTRegistry

    nonisolated static func folder(in root: URL) -> URL { root.appendingPathComponent("LUTs", isDirectory: true) }
    /// Posted after every change of the list (the passes' view of it is already the new one).
    nonisolated static let changed = Notification.Name("spk.luts.changed")

    /// `folder` nil: a scratch folder of its own, gone with the run (a check's library, the snapshot harness's).
    init(folder: URL?, registry: LUTRegistry = .shared) {
        let f = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("luts-\(UUID().uuidString)", isDirectory: true)
        files = LUTFiles(folder: f)
        self.registry = registry
    }

    /// Where the library is kept from now on (the app's root at launch), read again.
    func use(folder: URL) async {
        files = LUTFiles(folder: folder)
        loaded = false
        await load()
    }

    var folder: URL { files.folder }

    func load() async {
        let s = await files.read()
        // Loaded before the list is published: a surface that draws again on `changed` finds no reference "loading".
        loaded = true
        take(s)
    }

    #if DEBUG
    /// A check's: the library as a launch has it before its list is read (`MacLUTCheck` L8).
    func beginLoadingForCheck() { loaded = false; assets = []; present = []; registry.beginLoading() }
    #endif

    private func take(_ s: LUTFiles.Snapshot) {
        assets = s.assets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        present = s.present
        canWrite = s.writable
        switch s.note {
        case .unreadable?: error = L("LUTs could not be read")
        case .newerFile?: error = L("LUTs were saved by a newer SpektraLab")
        case .setAside(let name)?: error = L("The LUT list was damaged. It was kept as \(name).")
        case .notSaved?: error = L("The LUT could not be saved")
        case nil: break
        }
        var entries: [String: LUTRegistry.Entry] = [:]
        for a in assets where present.contains(a.id) { entries[a.id] = .init(encoding: a.encoding, file: files.tableURL(a.id)) }
        registry.set(entries)
        // The pages draw again: a LUT come back, gone, or of another encoding is another picture (`Layer2Live`).
        NotificationCenter.default.post(name: LUTLibrary.changed, object: nil)
        let f = files
        Task { [weak self] in
            let b = await f.bytes()
            self?.bytes = b
        }
    }

    func asset(_ id: String) -> LUTAsset? { assets.first { $0.id == id } }

    /// What `ref` finds: an asset whose table is there, missing, or not known yet (the list not read).
    func state(of ref: LUTReference?) -> LUTState {
        guard let ref else { return .none }
        if let a = asset(ref.id), present.contains(a.id) { return .available(a) }
        #if !LUT_BROKEN_loading
        // `tools/lut_selftest.swift`'s mutant: a library not read yet calls every reference missing.
        var broken = false
        #if DEBUG
        broken = LUTRegistry.brokenLoading
        #endif
        if !loaded, !broken { return .loading(name: ref.name) }
        #endif
        return .missing(name: asset(ref.id)?.name ?? ref.name)
    }

    func isMissing(_ ref: LUTReference?) -> Bool { if case .missing = state(of: ref) { true } else { false } }

    // MARK: acts

    /// The files at `urls`, each read and checked off the main actor, declared as `encoding`: each joins the list or is
    /// refused, one line each (`outcomes`). A table already here is refused as a duplicate — unless its copy is missing,
    /// when it is put back (every reference to it heals).
    @discardableResult
    func importFiles(_ urls: [URL], encoding: LUTEncoding) async -> [LUTImportOutcome] {
        guard canWrite else { error = L("LUTs could not be read"); return [] }
        importing = true
        defer { importing = false }
        var out: [LUTImportOutcome] = []
        var batch: [String: String] = [:]          // id → the name it took in this batch
        for url in urls {
            let file = url.lastPathComponent
            let scoped = url.startAccessingSecurityScopedResource()
            let parsed: Result<CubeLUT, LUTRefusal> = await Task.detached(priority: .userInitiated) {
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do { return .success(try CubeParser.parse(contentsOf: url)) } catch let r as LUTRefusal { return .failure(r) } catch {
                    return .failure(.unreadable)
                }
            }.value
            switch parsed {
            case .failure(let r): out.append(LUTImportOutcome(file: file, result: .refused(r)))
            case .success(let table):
                #if LUT_BROKEN_dedupe
                // `tools/lut_selftest.swift`'s mutant: assets told apart by their file's name, not their content.
                let id = CubeLUT.hash(of: Data(file.utf8))
                #else
                let id = table.id
                #endif
                if let name = batch[id] { out.append(LUTImportOutcome(file: file, result: .refused(.duplicate(name: name)))); continue }
                if let there = asset(id), present.contains(id) {
                    out.append(LUTImportOutcome(file: file, result: .refused(.duplicate(name: there.name)))); continue
                }
                do { try await files.write(table) } catch {
                    out.append(LUTImportOutcome(file: file, result: .refused(.unreadable))); continue
                }
                if let there = asset(id) {
                    // Its copy was missing: back, under its own name and encoding.
                    present.insert(id)
                    await write([.put(there)])
                    out.append(LUTImportOutcome(file: file, result: .restored(there)))
                    batch[id] = there.name
                } else {
                    let name = Self.name(for: url)
                    let a = LUTAsset(id: id, name: name, size: table.size, encoding: encoding, file: file)
                    await write([.put(a)])
                    out.append(LUTImportOutcome(file: file, result: .added(a)))
                    batch[id] = name
                }
            }
        }
        outcomes = out
        return out
    }

    /// The name a file gives its LUT: its own, without `.cube`.
    static func name(for url: URL) -> String {
        let stem = url.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return String((stem.isEmpty ? "LUT" : stem).prefix(80))
    }

    @discardableResult
    func rename(_ id: String, to name: String) async -> Bool {
        let n = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !n.isEmpty, asset(id) != nil else { return false }
        return await write([.set(id, ["name": try! JSONSerialization.data(withJSONObject: n, options: .fragmentsAllowed)])])
    }

    @discardableResult
    func setEncoding(_ id: String, _ e: LUTEncoding) async -> Bool {
        guard asset(id) != nil else { return false }
        return await write([.set(id, ["encoding": try! JSONSerialization.data(withJSONObject: e.rawValue, options: .fragmentsAllowed)])])
    }

    /// Removed: its entry and its copy. Pictures and presets that name it keep their reference, drawn without it and
    /// saying so; importing the same table again brings every one of them back. **Refused while an export runs**
    /// (`removeRefusal`, the app's: an export resolves each file's LUT when the file starts, and a table taken away under
    /// it would leave a batch of files with and without it and a summary that cannot say which): the line is `error`.
    @discardableResult
    func remove(_ id: String) async -> Bool {
        if let why = removeRefusal?() { error = why; return false }
        return await write([.remove(id)])
    }

    /// Why Remove cannot happen now (an export is running); nil, it can. Set by the app (`AppServices`).
    @ObservationIgnored var removeRefusal: (@MainActor () -> String?)?

    func dismissOutcomes() { outcomes = [] }

    private func write(_ ops: [LUTFiles.Op]) async -> Bool {
        guard canWrite else { error = L("LUTs could not be read"); return false }
        let before = queue
        let f = files
        let job = Task { @MainActor [weak self] () -> Bool in
            await before?.value
            let s = await f.apply(ops)
            guard let self else { return false }
            self.error = nil
            self.take(s)
            return s.writable && s.note == nil
        }
        queue = Task { _ = await job.value }
        return await job.value
    }

    #if DEBUG
    /// The snapshot harness's list (`Review250Snapshots`): drawn as a library holding `assets` would be, `missing` among
    /// them without their tables, and an import's lines. Nothing is written and the passes are not told.
    func showForSnapshot(_ assets: [LUTAsset], missing: Set<String> = [], outcomes: [LUTImportOutcome] = []) {
        self.assets = assets
        present = Set(assets.map(\.id)).subtracting(missing)
        self.outcomes = outcomes
        loaded = true
    }
    #endif
}

// MARK: an HDR picture (D6: `Layer2LUT.swift` says why)

extension FrameEdit {
    /// Whether this frame's picture is an HDR picture, on which a LUT is not applied (the header's HDR, D6): Enable HDR
    /// on, its film applied, on a system that makes gain maps (`HDRGainMap.supported`'s rule, said again here so the
    /// self-tests need no HDR file).
    var holdsLUTForHDR: Bool {
        guard hdr, appliesFilm else { return false }
        if #available(iOS 18.0, macOS 15.0, macCatalyst 18.0, *) { return true }
        return false
    }

    /// Layer 2 as it is drawn on this frame: its own, with the LUT left out of an HDR picture.
    func drawn(_ a: Adjustments) -> Adjustments {
        guard a.lut != nil, holdsLUTForHDR else { return a }
        var out = a
        out.lut = nil
        return out
    }
    var drawnAdjustments: Adjustments { drawn(adjustments) }
}
