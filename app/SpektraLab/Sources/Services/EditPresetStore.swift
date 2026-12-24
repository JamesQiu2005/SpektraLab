//  EditPresetStore.swift — 编辑's own Presets (预设; DESIGN 2.5.0 §6, RFC edit-presets-and-luts), in
//  `edit-presets.json` beside the library's files.
//
//  What was called 预设 until 2.5.0 is a set of settings across Develop and Edit: it is **Edit Combinations**
//  (编辑组合) now, and keeps its file, its ids and its format (`PresetStore`, `look-presets.json`). A preset here holds
//  only Layer 2 (`Adjustments`) and only the groups it names — Light, Curve, Colour — and applying it replaces those
//  groups and nothing else: never a mask, a repair, the crop, or anything on the negative (the Lens section's soft filter
//  and aberrations are `FrameEdit.lens` and re-develop; the vignette is Layer 2's and travels with Light).
//
//  **The file** (`{"version": 1, "presets": [...]}`, sorted keys, written whole and atomically). Each entry:
//
//      {"id": UUID, "version": 1, "name": "Portra warm", "groups": ["colour", "light"], "adjustments": {…},
//       "created": <s since 2001>, "favourite": <s since 2001, absent unless starred>, "lastUsed": <s since 2001>}
//
//  - **An explicit group mask** (`groups`): the groups the preset replaces. Only their fields of `adjustments` are
//    read; the other groups are written at rest.
//  - **A per-item version** (`version`). A group added later is additive: a new word in `groups`, the item's version
//    unchanged. **The LUT** (§7, 2.5.0) is that group: `"lut"` in `groups`, and its reference (`Adjustments.lut`: the
//    asset's id, its name, on, intensity) inside `adjustments` under the key `lut`, which only a preset holding the group
//    carries (`held`). The build before it (2.5.0's first stage, 74e48d50) does not know the word `lut`, so it lists such
//    a preset as *Made by a newer SpektraLab* and never applies it — never half of it, Light without its LUT — and
//    never rewrites it; a preset without the LUT is the JSON that build wrote. A build that meets a group word it does not know, or
//    an item version above its own, holds that preset: listed, dimmed (*Made by a newer SpektraLab*), not applicable,
//    and never rewritten or dropped. A field this build does not know survives every edit of the preset (a rename, a
//    star, Update with Current Settings writes only the keys this build owns).
//  - **Edits are operations, not a list** (`EditPresetFile`): an add, a set of some of an entry's keys, a delete, an
//    undo of one. Each is applied to the file as it is on disk *at the write*, so two stores on one file (a second
//    window, a second copy of the app) never write over each other's presets, and an entry this build cannot read is
//    left exactly where and as it was.
//  - **Damaged**: a file that is not JSON is set aside beside itself (`edit-presets.damaged-<date>.json`, never deleted)
//    and the store starts empty and writable; one this build cannot read as a whole (a newer `version`) is left where
//    it is and the store is read-only, as the combination store is. A damaged entry is held, as a newer one is.
//  - **Off the main actor**: every read and write is the file actor's. The store publishes what the file holds after
//    each write, so what is listed is what is on disk.
//
//  No UIKit: `tools/edit_presets_selftest.swift` compiles this.

import Foundation
import Observation

/// A group of Layer 2 an Edit preset can hold, as it is written. `lut` since DESIGN 2.5.0 §7.
enum EditPresetGroup: String, CaseIterable, Codable, Sendable, Identifiable {
    case light = "light", curve = "curve", colour = "colour", lut = "lut"
    var id: String { rawValue }

    /// The part of Layer 2 it is.
    var tool: Adjustments.Tool {
        switch self {
        case .light: .light
        case .curve: .curve
        case .colour: .colour
        case .lut: .lut
        }
    }
    var title: String { tool.title }
    /// The row's marks, in their order: Light · Curve · Colour · LUT — the LUT's only while LUTs are offered
    /// (`FeatureFlags.luts`, off in 2.5.0: DESIGN §18), so the row has three marks, Save Preset three tick boxes, and
    /// "Replaces …" does not name it.
    static var marks: [EditPresetGroup] { FeatureFlags.luts ? [.light, .curve, .colour, .lut] : [.light, .curve, .colour] }
}

/// One of Edit's presets: a name, the groups it replaces, and Layer 2 as it was saved.
struct EditPreset: Codable, Identifiable, Equatable, Sendable {
    /// The item's format, as this build writes it.
    static let currentVersion = 1
    var id = UUID()
    var name: String
    var groups: Set<EditPresetGroup>
    /// Layer 2 as saved: the held groups' fields, every other group at rest.
    var adjustments: Adjustments
    var created = Date()
    /// Starred since (a favourite); nil when not.
    var favourite: Date?
    var lastUsed: Date?

    init(id: UUID = UUID(), name: String, groups: Set<EditPresetGroup>, from current: Adjustments, created: Date = Date()) {
        self.id = id
        self.name = name
        self.groups = groups
        self.adjustments = Self.held(groups, of: current)
        self.created = created
    }

    /// `current` with only `groups` kept: what a preset stores.
    static func held(_ groups: Set<EditPresetGroup>, of current: Adjustments) -> Adjustments {
        var out = Adjustments()
        for g in groups { out.take(g.tool, from: current) }
        return out
    }

    /// `target` with this preset's groups written into it, and nothing else of Layer 2 (its switch, the other groups).
    /// While LUTs are not offered a preset's LUT group is left out: nothing a person cannot see puts a LUT on a picture,
    /// and the target's own LUT stays as it is (DESIGN 2.5.0 §18). The preset keeps its group on disk.
    func applied(to target: Adjustments) -> Adjustments {
        var out = target
        for g in EditPresetGroup.allCases where groups.contains(g) && (g != .lut || FeatureFlags.luts) {
            out.take(g.tool, from: adjustments)
        }
        return out
    }

    /// The groups in the row's order.
    var orderedGroups: [EditPresetGroup] { EditPresetGroup.marks.filter(groups.contains) }

    /// "Replaces Light and Colour": the row's help and VoiceOver, saying its marks in words.
    var replacesLine: String { Self.replacesLine(orderedGroups) }
    static func replacesLine(_ groups: [EditPresetGroup]) -> String {
        let t = groups.map(\.title)
        let list: String
        switch t.count {
        case 0: list = ""
        case 1: list = t[0]
        case 2: list = L("\(t[0]) and \(t[1])")
        case 3: list = L("\(t[0]), \(t[1]) and \(t[2])")
        // A fourth group (the LUT, §7) reads as the first ones and the last.
        default: list = L("\(t.dropLast().joined(separator: ", ")) and \(t[t.count - 1])")
        }
        return L("Replaces \(list)")
    }

    // MARK: the entry as it is written

    /// The keys as they are written: renaming a property must not move its key.
    enum CodingKeys: String, CodingKey, CaseIterable {
        case id = "id", version = "version", name = "name", groups = "groups", adjustments = "adjustments"
        case created = "created", favourite = "favourite", lastUsed = "lastUsed"
    }

    /// The entry as this build writes it: every key it owns; `favourite` and `lastUsed` only where set.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(Self.currentVersion, forKey: .version)
        try c.encode(name, forKey: .name)
        try c.encode(groups.sorted { $0.rawValue < $1.rawValue }, forKey: .groups)
        try c.encode(adjustments, forKey: .adjustments)
        try c.encode(created, forKey: .created)
        try c.encodeIfPresent(favourite, forKey: .favourite)
        try c.encodeIfPresent(lastUsed, forKey: .lastUsed)
    }

    /// Strict: an entry of a newer version, with a group this build does not know, with no name or no group, is no
    /// preset of this build's (`read` says which it is).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .version)
        guard version <= Self.currentVersion else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: c, debugDescription: "a newer preset")
        }
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        groups = Set(try c.decode([EditPresetGroup].self, forKey: .groups))
        guard !name.isEmpty, !groups.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .groups, in: c, debugDescription: "no name or no group")
        }
        adjustments = Self.held(groups, of: try c.decode(Adjustments.self, forKey: .adjustments))
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? .distantPast
        favourite = try c.decodeIfPresent(Date.self, forKey: .favourite)
        lastUsed = try c.decodeIfPresent(Date.self, forKey: .lastUsed)
    }

    /// The entry as JSON.
    var object: [String: Any] {
        (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(self))) as? [String: Any] ?? [:]
    }

    /// Why an entry of the file is not a preset this build can apply, or the preset it is.
    enum Read { case preset(EditPreset), newer(name: String?), unreadable(name: String?) }

    static func read(_ item: Any) -> Read {
        guard let o = item as? [String: Any] else { return .unreadable(name: nil) }
        let name = o[CodingKeys.name.rawValue] as? String
        if let v = o[CodingKeys.version.rawValue] as? Int, v > currentVersion { return .newer(name: name) }
        // A group word this build does not know is a newer build's group (the LUT's, §7): held, never half-applied.
        if let words = o[CodingKeys.groups.rawValue] as? [String], words.contains(where: { EditPresetGroup(rawValue: $0) == nil }) {
            return .newer(name: name)
        }
        guard let bytes = try? JSONSerialization.data(withJSONObject: o),
              let p = try? JSONDecoder().decode(EditPreset.self, from: bytes) else { return .unreadable(name: name) }
        return .preset(p)
    }

    /// The list's order (DESIGN §6): favourites first, in the order they were starred; then the rest by last use, the
    /// most recent first, and those never used by when they were made, the newest first.
    static func ordered(_ list: [EditPreset]) -> [EditPreset] {
        let stars = list.filter { $0.favourite != nil }.sorted { ($0.favourite!, $0.name) < ($1.favourite!, $1.name) }
        let rest = list.filter { $0.favourite == nil }.sorted { a, b in
            switch (a.lastUsed, b.lastUsed) {
            case let (x?, y?): return x != y ? x > y : a.created > b.created
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil): return a.created != b.created ? a.created > b.created : a.name < b.name
            }
        }
        return stars + rest
    }
}

/// An entry of the file this build keeps and lists but cannot apply.
struct HeldEditPreset: Identifiable, Equatable, Sendable {
    enum Why: Equatable, Sendable { case newer, unreadable }
    /// Its place in the file.
    var id: Int
    var name: String?
    var why: Why
    var line: String {
        switch why {
        case .newer: L("Made by a newer SpektraLab")
        case .unreadable: L("This preset could not be read")
        }
    }
}

/// The file, read and written off the main actor (the store's header). Every write is of operations applied to the file
/// as it is on disk at that moment.
actor EditPresetFile {
    let url: URL
    init(url: URL) { self.url = url }

    /// The file's top level as this build makes it (`tools/persisted_names.py`'s root for `edit-presets.json`); a file
    /// read keeps every other key of its top level.
    struct Format: Codable {
        var version = 1
        var presets: [EditPreset]
        /// The keys as they are written: renaming a property must not move its key.
        enum CodingKeys: String, CodingKey { case version = "version", presets = "presets" }
    }

    /// One change of the file.
    enum Op: Sendable {
        /// A new entry (its JSON), at the end.
        case add(Data)
        /// Some keys of the entry `id` set (a value's JSON) or removed (nil); every other key as it is.
        case set(UUID, [String: Data?])
        case delete(UUID)
        /// An entry put back exactly as it was (its JSON), at its old place, unless one of its id is there.
        case restore(Data, at: Int)
    }

    /// What the file holds, as the store lists it.
    struct Snapshot: Sendable {
        var presets: [EditPreset] = []
        var held: [HeldEditPreset] = []
        /// The entries as they are, by id, for an undo of a delete (JSON).
        var raw: [UUID: Data] = [:]
        var places: [UUID: Int] = [:]
        var writable = true
        /// Said under the list: why it is read-only, or that a damaged file was set aside.
        var note: Note?
    }
    enum Note: Sendable, Equatable { case unreadable, newerFile, setAside(String), notSaved }

    private enum Loaded { case list([String: Any], [Any]), absent, newer, unreadable, damaged }

    private func load() -> Loaded {
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        guard let data = try? Data(contentsOf: url) else { return .unreadable }
        guard let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .damaged }
        let version = top["version"] as? Int ?? 0
        if version > 1 { return .newer }
        guard version == 1, let list = top["presets"] as? [Any] else { return .damaged }
        return .list(top, list)
    }

    /// The file read; a damaged one set aside (never deleted) and the store started empty.
    func read() -> Snapshot {
        switch load() {
        case .absent: return Snapshot()
        case .unreadable: return Snapshot(writable: false, note: .unreadable)
        case .newer: return Snapshot(writable: false, note: .newerFile)
        case .damaged:
            let aside = url.deletingLastPathComponent().appendingPathComponent(
                url.deletingPathExtension().lastPathComponent + ".damaged-" + Self.stamp() + ".json")
            do { try FileManager.default.moveItem(at: url, to: aside) } catch {
                return Snapshot(writable: false, note: .unreadable)
            }
            return Snapshot(note: .setAside(aside.lastPathComponent))
        case .list(_, let list): return remembered(Self.snapshot(list))
        }
    }

    static func stamp(_ d: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: d)
    }

    static func snapshot(_ list: [Any]) -> Snapshot {
        var s = Snapshot()
        var seen = Set<UUID>()
        for (i, item) in list.enumerated() {
            switch EditPreset.read(item) {
            case .preset(let p) where seen.insert(p.id).inserted:
                s.presets.append(p)
                s.raw[p.id] = try? JSONSerialization.data(withJSONObject: item)
                s.places[p.id] = i
            case .preset(let p): s.held.append(HeldEditPreset(id: i, name: p.name, why: .unreadable))
            case .newer(let name): s.held.append(HeldEditPreset(id: i, name: name, why: .newer))
            case .unreadable(let name): s.held.append(HeldEditPreset(id: i, name: name, why: .unreadable))
            }
        }
        return s
    }

    /// `ops` applied to the file as it is now, written atomically; what it then holds. A file that cannot be read as
    /// this format is not written over (`writable` false).
    func apply(_ ops: [Op]) -> Snapshot {
        var top: [String: Any] = ["version": 1]
        var list: [Any] = []
        switch load() {
        case .absent:
            top = ((try? JSONEncoder().encode(Format(presets: []))).flatMap { try? JSONSerialization.jsonObject(with: $0) }
                   as? [String: Any]) ?? top
        case .list(let t, let l): top = t; list = l
        case .unreadable: return Snapshot(writable: false, note: .unreadable)
        // Damaged since it was read: set aside as at a read, and this write not made (the list is then empty).
        case .damaged: return read()
        case .newer: return Snapshot(writable: false, note: .newerFile)
        }
        #if EDIT_PRESETS_BROKEN_dropHeld
        // `tools/edit_presets_selftest.swift`'s mutant: an entry this build cannot read is not written back.
        list = list.filter { if case .preset = EditPreset.read($0) { true } else { false } }
        #endif
        #if EDIT_PRESETS_BROKEN_overwrite
        // The mutant: the store's own list written over the file, as if no other store had written since this one read.
        list = list.filter { item in (((item as? [String: Any])?["id"] as? String).flatMap(UUID.init(uuidString:))).map(seen.contains) ?? true }
        #endif
        func index(_ id: UUID) -> Int? {
            list.firstIndex { (($0 as? [String: Any])?["id"] as? String).flatMap(UUID.init(uuidString:)) == id }
        }
        for op in ops {
            switch op {
            case .add(let data):
                if let o = try? JSONSerialization.jsonObject(with: data) { list.append(o) }
            case .set(let id, let keys):
                guard let i = index(id), var o = list[i] as? [String: Any] else { continue }
                for (k, v) in keys {
                    o[k] = v.flatMap { try? JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) }
                }
                list[i] = o
            case .delete(let id):
                if let i = index(id) { list.remove(at: i) }
            case .restore(let data, let at):
                // Only the store that deleted it offers it back, once: a held entry of the same id (a second entry of
                // one id) is no reason to drop it.
                guard let o = try? JSONSerialization.jsonObject(with: data) else { continue }
                list.insert(o, at: min(max(at, 0), list.count))
            }
        }
        top["version"] = 1
        top["presets"] = list
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: top, options: [.sortedKeys]).write(to: url, options: .atomic)
        } catch {
            var s = read(); s.note = .notSaved; return s
        }
        return remembered(Self.snapshot(list))
    }

    #if EDIT_PRESETS_BROKEN_overwrite
    private var seen = Set<UUID>()
    #endif
    /// What this file last read or wrote (the mutant above reads it).
    private func remembered(_ s: Snapshot) -> Snapshot {
        #if EDIT_PRESETS_BROKEN_overwrite
        seen.formUnion(s.presets.map(\.id))
        #endif
        return s
    }
}

@MainActor @Observable final class EditPresetStore {
    /// The presets that apply, in the file's order (`listed` is the list's).
    private(set) var presets: [EditPreset] = []
    private(set) var held: [HeldEditPreset] = []
    /// The file has been read (until then the section shows no empty line).
    private(set) var loaded = false
    private(set) var canWrite = true
    /// The line under the list: a refusal, a write that failed, a damaged file set aside.
    var error: String?
    /// The last preset deleted, offered back until the column is left (`forgetDeleted`).
    private(set) var deleted: (name: String, data: Data, at: Int)?

    @ObservationIgnored private let file: EditPresetFile?
    @ObservationIgnored private var raw: [UUID: Data] = [:]
    @ObservationIgnored private var places: [UUID: Int] = [:]
    /// Writes in order: each waits for the one before it.
    @ObservationIgnored private var queue: Task<Void, Never>?

    /// `url` nil: nothing is kept (a check's library, a snapshot).
    init(url: URL?) {
        file = url.map(EditPresetFile.init(url:))
        if file == nil { loaded = true }
    }

    /// The list in its shown order.
    var listed: [EditPreset] { EditPreset.ordered(presets) }
    var canRestore: Bool { deleted != nil }

    func preset(_ id: UUID) -> EditPreset? { presets.first { $0.id == id } }

    /// The file read, off the main actor.
    func load() async {
        guard let file else { loaded = true; return }
        let s = await file.read()
        take(s)
        loaded = true
    }

    private func take(_ s: EditPresetFile.Snapshot) {
        presets = s.presets; held = s.held; raw = s.raw; places = s.places; canWrite = s.writable
        switch s.note {
        case .unreadable?: error = L("Presets could not be read")
        case .newerFile?: error = L("Presets were saved by a newer SpektraLab")
        case .setAside(let name)?: error = L("The presets file was damaged. It was kept as \(name).")
        case .notSaved?: error = L("Preset could not be saved")
        case nil: break
        }
    }

    /// A name already taken, by a preset that applies or one held (case and width aside).
    func taken(_ name: String, except id: UUID? = nil) -> EditPreset? {
        let n = Self.clean(name)
        return presets.first { $0.id != id && $0.name.localizedCaseInsensitiveCompare(n) == .orderedSame }
    }
    func takenByHeld(_ name: String) -> Bool {
        let n = Self.clean(name)
        return held.contains { $0.name.map { $0.localizedCaseInsensitiveCompare(n) == .orderedSame } ?? false }
    }
    static func clean(_ name: String) -> String { String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80)) }

    /// Whether `save` would take this name: not empty, not used (a preset of that name is *replaced*, asked first; one
    /// held cannot be).
    enum NameCheck: Equatable { case empty, free, replaces(UUID), heldName }
    func check(name: String) -> NameCheck {
        let n = Self.clean(name)
        if n.isEmpty { return .empty }
        if let p = taken(n) { return .replaces(p.id) }
        if takenByHeld(n) { return .heldName }
        return .free
    }

    // MARK: acts (each one write; the list is the file's after it)

    /// A new preset of `groups` of `current`; with `replacing`, that one's groups and values instead (its id, star and
    /// place kept). Refused with no name, no group, or a name already used and not being replaced.
    @discardableResult
    func save(name: String, groups: Set<EditPresetGroup>, from current: Adjustments, replacing: UUID? = nil) async -> Bool {
        let n = Self.clean(name)
        guard canWrite, !n.isEmpty, !groups.isEmpty else { return false }
        switch check(name: n) {
        case .empty, .heldName: error = L("A preset with this name already exists"); return false
        case .replaces(let id) where id != replacing: error = L("A preset with this name already exists"); return false
        default: break
        }
        if let replacing, let old = preset(replacing) {
            var p = old
            p.name = n; p.groups = groups; p.adjustments = EditPreset.held(groups, of: current)
            return await write([set(p, [.name, .groups, .adjustments, .version])])
        }
        let p = EditPreset(name: n, groups: groups, from: current)
        guard let data = try? JSONEncoder().encode(p) else { return false }
        return await write([.add(data)])
    }

    /// Update with Current Settings: the preset's own groups, taken again from `current`.
    @discardableResult
    func update(_ id: UUID, from current: Adjustments) async -> Bool {
        guard var p = preset(id) else { return false }
        p.adjustments = EditPreset.held(p.groups, of: current)
        return await write([set(p, [.adjustments, .version])])
    }

    @discardableResult
    func rename(_ id: UUID, to name: String) async -> Bool {
        let n = Self.clean(name)
        guard !n.isEmpty, var p = preset(id) else { return false }
        guard taken(n, except: id) == nil, !takenByHeld(n) else { error = L("A preset with this name already exists"); return false }
        p.name = n
        return await write([set(p, [.name])])
    }

    /// The star: starred now, or not.
    @discardableResult
    func toggleFavourite(_ id: UUID, now: Date = Date()) async -> Bool {
        guard var p = preset(id) else { return false }
        p.favourite = p.favourite == nil ? now : nil
        return await write([set(p, [.favourite])])
    }

    /// Applied: its last use is now (the list's order).
    @discardableResult
    func markUsed(_ id: UUID, now: Date = Date()) async -> Bool {
        guard var p = preset(id) else { return false }
        p.lastUsed = now
        return await write([set(p, [.lastUsed])])
    }

    @discardableResult
    func delete(_ id: UUID) async -> Bool {
        guard let p = preset(id), let data = raw[id] else { return false }
        let at = places[id] ?? presets.count
        let ok = await write([.delete(id)])
        if ok { deleted = (p.name, data, at) }
        return ok
    }

    @discardableResult
    func restoreDeleted() async -> Bool {
        guard let d = deleted else { return false }
        let ok = await write([.restore(d.data, at: d.at)])
        if ok { deleted = nil }
        return ok
    }

    /// The column was left: Undo Delete is no longer offered.
    func forgetDeleted() { deleted = nil }

    /// Only `keys` of the entry, as this build writes them (absent where it writes none): every other key of it, one
    /// this build does not know included, stays as the file has it.
    private func set(_ p: EditPreset, _ keys: [EditPreset.CodingKeys]) -> EditPresetFile.Op {
        let o = p.object
        var out: [String: Data?] = [:]
        for k in keys {
            // `updateValue`: a key this build writes none of is sent as nil (removed), not left out of the op.
            out.updateValue(o[k.rawValue].flatMap { try? JSONSerialization.data(withJSONObject: $0, options: .fragmentsAllowed) },
                            forKey: k.rawValue)
        }
        return .set(p.id, out)
    }

    /// `ops` written by the file, after every write asked before them; the list is then what the file holds.
    private func write(_ ops: [EditPresetFile.Op]) async -> Bool {
        guard canWrite else { error = L("Presets could not be read"); return false }
        guard let file else {
            // Nothing kept: the ops applied to the list in memory, as the file would.
            apply(inMemory: ops); return true
        }
        let before = queue
        let job = Task { @MainActor [weak self] () -> Bool in
            await before?.value
            let s = await file.apply(ops)
            guard let self else { return false }
            self.error = nil
            self.take(s)
            return s.writable && s.note == nil
        }
        queue = Task { _ = await job.value }
        return await job.value
    }

    private func apply(inMemory ops: [EditPresetFile.Op]) {
        var list: [Any] = presets.map(\.object)
        for op in ops {
            switch op {
            case .add(let d): if let o = try? JSONSerialization.jsonObject(with: d) { list.append(o) }
            case .set(let id, let keys):
                guard let i = list.firstIndex(where: { (($0 as? [String: Any])?["id"] as? String) == id.uuidString }),
                      var o = list[i] as? [String: Any] else { continue }
                for (k, v) in keys { o[k] = v.flatMap { try? JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) } }
                list[i] = o
            case .delete(let id): list.removeAll { (($0 as? [String: Any])?["id"] as? String) == id.uuidString }
            case .restore(let d, let at): if let o = try? JSONSerialization.jsonObject(with: d) { list.insert(o, at: min(at, list.count)) }
            }
        }
        take(EditPresetFile.snapshot(list))
    }
}
