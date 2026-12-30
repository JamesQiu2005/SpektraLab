//  PresetStore.swift — the Edit Combinations (编辑组合), in `look-presets.json` beside the library's files.
//
//  **Called 预设 / Presets until 2.5.0** (DESIGN 2.5.0 §6): a set of settings across Develop and Edit. Renamed where a
//  person or VoiceOver meets it; its file, its ids, its format and what it does are untouched, so the type names stay
//  (`LookPreset`, `PresetStore`), and a library saved by 2.4.2 opens with every one. 编辑's own Presets, Layer 2's
//  groups alone, are `EditPresetStore`.
//
//  **The base clip retains 2.4.2’s shape**: `{"version": 1, "presets": [{"id", "name", "clip"}, …]}`, written
//  whole, atomically, with sorted keys; the ids are the presets' own; a field this build does not know survives an edit
//  (each entry is merged over what was read). `tools/persisted_check.swift` holds it to 2.1.4's fixture.
//
//  **One preset is not the store** (2.5.0, bedrock §2.5: until then one preset of another schema made the whole store
//  unreadable and read-only, so a schema bump would have taken every saved look with it). Each entry is read alone:
//  - an entry of an older schema is read by `FrameEdit`'s own decoding, the path a frame's edit takes (its fields as
//    that schema read them, lifted to this one): it is an ordinary preset;
//  - an entry of a newer schema than this build knows (`FrameEdit.currentSchema`) is **held**: listed, not applicable,
//    and written back exactly as it was read, in its place — never rewritten, never dropped;
//  - an entry that does not read (damaged, or a second entry of an id already read) is held the same way, said as
//    unreadable.
//  Only a file that is not this format at all keeps the store from saving, as 2.4.2's did: a newer file format
//  (`version` above 1) or a file that is not JSON is left exactly as it is and the store is read-only, and says so
//  (`tools/v2_selftest.swift` pins both).

import Foundation
import Observation

struct LookPreset: Codable, Equatable, Identifiable, Sendable {
    /// The keys as they are written: renaming a property must not move its key.
    enum CodingKeys: String, CodingKey { case id = "id", name = "name", clip = "clip", lut = "lut" }
    var id = UUID()
    var name: String
    var clip: SettingsClip
    /// 2.4.2 decodes every group word strictly. Keep the optional reference beside the
    /// legacy clip so older apps can read and rewrite the other groups safely.
    var lut: LUTReference? = nil

    /// A batch must be able to skip the LUT alone without clearing a target's own choice.
    func resolvedClip(selected: Set<ClipboardGroup>?, availability: (String) -> LUTAvailability)
        -> (clip: SettingsClip, missingLUT: String?, loading: Bool) {
        var result = applicableClip
        if let selected { result.groups.formIntersection(ClipboardGroup.expanded(selected)) }
        guard result.groups.contains(.lut), let ref = result.settings.adjustments.lut else {
            return (result, nil, false)
        }
        switch availability(ref.id) {
        case .present: return (result, nil, false)
        case .loading: return (result, nil, true)
        case .missing:
            result.groups.remove(.lut)
            return (result, ref.name, false)
        }
    }

    var applicableClip: SettingsClip {
        var result = clip
        if FeatureFlags.luts, let lut {
            result.groups.insert(.lut)
            result.settings.adjustments.lut = lut
        }
        return result
    }
}

/// A saved preset this build keeps and lists but cannot apply (`PresetStore`'s header).
struct HeldPreset: Identifiable, Equatable, Sendable {
    enum Why: Equatable, Sendable {
        /// Saved by a newer SpektraLab: its edit's schema.
        case newer(schema: Int)
        /// It does not read as a preset.
        case unreadable
    }
    /// Its place in the file (an id it may not have, or may share).
    var id: Int
    /// Its own name where it has one.
    var name: String?
    var why: Why

    /// What the list says under its name.
    var line: String {
        switch why {
        case .newer: L("Made by a newer SpektraLab")
        case .unreadable: L("This combination could not be read")
        }
    }
}

@MainActor @Observable final class PresetStore {
    /// The presets that apply, in the file's order.
    private(set) var presets: [LookPreset] = []
    /// The ones kept but not applicable, in the file's order (`HeldPreset`).
    private(set) var held: [HeldPreset] = []
    private(set) var error: String?
    @ObservationIgnored private let url: URL?
    /// The file's top level as read, but its presets (written back as they were).
    @ObservationIgnored private var raw: [String: Any] = [:]
    /// Every entry of the file as read, in order: the applicable ones by id, the held ones as they are.
    @ObservationIgnored private var entries: [Entry] = []
    @ObservationIgnored private var writable = true
    @ObservationIgnored private var deleted: (LookPreset, Int)?
    @ObservationIgnored private var deletedRaw: [String: Any]?

    private enum Entry {
        case preset(UUID, [String: Any])
        case held(Any)
    }

    private struct File: Codable {
        var version = 1; var presets: [LookPreset]
        /// The keys as they are written: renaming a property must not move its key.
        enum CodingKeys: String, CodingKey { case version = "version", presets = "presets" }
    }

    init(url: URL?) {
        self.url = url
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
        guard let data = try? Data(contentsOf: url) else {
            writable = false; error = L("Combinations could not be read"); return
        }
        guard let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            // Not this format at all: nothing is written over it.
            writable = false; error = L("Combinations could not be read"); return
        }
        guard (top["version"] as? Int) == 1, let list = top["presets"] as? [Any] else {
            // Another format, a newer build's most likely: left as it is, and nothing is written over it.
            writable = false
            error = ((top["version"] as? Int) ?? 0) > 1 ? L("Combinations were saved by a newer SpektraLab") : L("Combinations could not be read")
            return
        }
        raw = top
        raw["presets"] = nil
        var seen = Set<UUID>()
        for (i, item) in list.enumerated() {
            let object = item as? [String: Any]
            let name = object?["name"] as? String
            let schema = ((object?["clip"] as? [String: Any])?["settings"] as? [String: Any])?["schemaVersion"] as? Int
            if let schema, schema > FrameEdit.currentSchema {
                held.append(HeldPreset(id: i, name: name, why: .newer(schema: schema)))
                entries.append(.held(item))
                continue
            }
            guard let object, let bytes = try? JSONSerialization.data(withJSONObject: object),
                  let preset = try? JSONDecoder().decode(LookPreset.self, from: bytes), seen.insert(preset.id).inserted else {
                held.append(HeldPreset(id: i, name: name, why: .unreadable))
                entries.append(.held(item))
                continue
            }
            presets.append(preset)
            entries.append(.preset(preset.id, object))
        }
    }

    var canWrite: Bool { writable }
    var canRestore: Bool { deleted != nil }
    func clearError() { error = nil }

    /// A name already taken, by a preset that applies or one held.
    private func taken(_ name: String, except id: UUID? = nil) -> Bool {
        presets.contains { $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
            || held.contains { $0.name.map { $0.localizedCaseInsensitiveCompare(name) == .orderedSame } ?? false }
    }

    @discardableResult func save(name: String, clip: SettingsClip) -> Bool {
        let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !name.isEmpty, !clip.groups.isEmpty else { return false }
        guard !taken(name) else { error = L("A combination with this name already exists"); return false }
        let lut = FeatureFlags.luts && clip.groups.contains(.lut) ? clip.settings.adjustments.lut : nil
        let base = clip.transferable
        guard !base.groups.isEmpty || lut != nil else { return false }
        return commit(presets + [LookPreset(name: name, clip: base, lut: lut)])
    }
    @discardableResult func rename(_ id: UUID, to name: String) -> Bool {
        let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !name.isEmpty, let i = presets.firstIndex(where: { $0.id == id }) else { return false }
        guard !taken(name, except: id) else { error = L("A combination with this name already exists"); return false }
        var next = presets; next[i].name = name
        return commit(next)
    }
    func delete(_ id: UUID) {
        guard let i = presets.firstIndex(where: { $0.id == id }) else { return }
        var next = presets; let removed = next.remove(at: i)
        let original = entries.lazy.compactMap { e -> [String: Any]? in
            if case .preset(let pid, let object) = e, pid == removed.id { object } else { nil }
        }.first
        if commit(next) { deleted = (removed, i); deletedRaw = original }
    }
    func restoreDeleted() {
        guard let (preset, index) = deleted else { return }
        guard !taken(preset.name) else { error = L("A combination with this name already exists"); return }
        var next = presets; next.insert(preset, at: min(index, next.count))
        if commit(next) { deleted = nil; deletedRaw = nil }
    }

    /// `next` written: each preset over what was read of it (a field this build does not know is kept), and every held
    /// entry exactly as it was read, in its place among them. Atomic: a write that fails leaves the file and the store as
    /// they were.
    private func commit(_ next: [LookPreset]) -> Bool {
        guard writable else { error = L("Combinations could not be read"); return false }
        do {
            let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(File(presets: next))) as! [String: Any]
            var old: [String: [String: Any]] = [:]
            for case .preset(let id, let object) in entries { old[id.uuidString] = object }
            if let deletedRaw, let id = deletedRaw["id"] as? String, old[id] == nil { old[id] = deletedRaw }
            var fresh: [(UUID, [String: Any])] = zip(next, encoded["presets"] as? [[String: Any]] ?? []).map { p, object in
                (p.id, Self.merge(old[p.id.uuidString] ?? [:], object))
            }
            // The held entries keep their places: the k-th preset's place in the file is the k-th preset place there was.
            var written: [Entry] = []
            for e in entries {
                switch e {
                case .held: written.append(e)
                case .preset: if !fresh.isEmpty { let (id, o) = fresh.removeFirst(); written.append(.preset(id, o)) }
                }
            }
            written += fresh.map { .preset($0.0, $0.1) }
            var merged = raw
            merged["version"] = 1
            merged["presets"] = written.map { e -> Any in
                switch e {
                case .preset(_, let object): object
                case .held(let item): item
                }
            }
            if let url {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONSerialization.data(withJSONObject: merged, options: [.sortedKeys]).write(to: url, options: .atomic)
            }
            entries = written; presets = next; error = nil; return true
        } catch { self.error = L("Combination could not be saved"); return false }
    }
    private static func merge(_ old: [String: Any], _ new: [String: Any]) -> [String: Any] {
        var out = old
        for (key, value) in new {
            if let a = old[key] as? [String: Any], let b = value as? [String: Any] { out[key] = merge(a, b) }
            else { out[key] = value }
        }
        return out
    }
}
