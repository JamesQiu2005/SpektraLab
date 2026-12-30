import Foundation

// The saved looks' store (Services/PresetStore.swift; bedrock §2.5, "pre-existing fragility"): one preset of another
// schema made the whole store unreadable and read-only, so any schema bump would have taken every saved look. Held here,
// on scratch copies of what 2.4.2's store writes:
//  - a preset of an older schema loads, through `FrameEdit`'s own decoding (a frame's edit's path), and applies;
//  - one of a newer schema is listed and not applicable, and written back exactly as read, in its place, through a save,
//    a rename, a delete and its undo, and a relaunch;
//  - a damaged entry, or a second entry of one id, is held the same way and takes nothing else with it;
//  - a newer file format, or a file that is not JSON, is left alone and the store is read-only (as 2.4.2's);
//  - a write that fails leaves the file and the store as they were (atomic), and an unknown field survives an edit.
//
//   preset_store_selftest
//
// `-D PRESET_STORE_2_4_2` compiles it against 2.4.2's store (`git show <2.4.2>:…/PresetStore.swift`), which lists nothing
// it holds: how this test was shown red.

#if PRESET_STORE_2_4_2
struct HeldPreset: Equatable, CustomStringConvertible {
    enum Why: Equatable { case newer(schema: Int), unreadable }
    var id: Int; var name: String?; var why: Why
    var description: String { "\(name ?? "-") \(why)" }
}
extension PresetStore { var held: [HeldPreset] { [] } }
#endif

@main struct PresetStoreSelftest {
    nonisolated(unsafe) static var passed = 0
    nonisolated(unsafe) static var failed: [String] = []
    static func expect(_ ok: Bool, _ name: String) {
        if ok { passed += 1 } else { failed.append(name); print("FAIL: \(name)") }
    }

    @MainActor static func main() {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("preset-store-selftest-\(getpid())", isDirectory: true)
        try? FileManager.default.removeItem(at: scratch)
        try! FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let base = written(scratch)
        older(scratch, base)
        newer(scratch, base)
        damaged(scratch, base)
        fileLevel(scratch, base)
        atomic(scratch, base)
        downgrade(scratch)
        print("Preset store: \(passed) passed, \(failed.count) failed")
        exit(failed.isEmpty ? 0 : 1)
    }

    // MARK: the file as the store writes it

    static func clip(_ ev: Double) -> SettingsClip {
        var e = FrameEdit()
        e.params.exposureCompensationEV = ev
        return SettingsClip(groups: [.filmExposure], settings: e, sourceName: "")
    }

    /// Two presets saved by the store itself: the file's bytes, which the cases below edit.
    @MainActor static func written(_ dir: URL) -> [String: Any] {
        let url = dir.appendingPathComponent("base.json")
        let s = PresetStore(url: url)
        expect(s.save(name: "First", clip: clip(0.5)) && s.save(name: "Second", clip: clip(-0.5)), "the store saves two presets")
        let reread = PresetStore(url: url)
        expect(reread.presets.map(\.name) == ["First", "Second"] && reread.held.isEmpty && reread.canWrite && reread.error == nil,
               "what it saves it reads back, writable (\(reread.presets.map(\.name)), \(reread.held.count) held)")
        return object(url)
    }

    /// What 2.4.2 reads back (2026-11-25 review): its `SettingsClip` decodes `groups` strictly, so one group word it does
    /// not know fails its read of the whole `look-presets.json` (every combination gone, the store read-only). A
    /// combination saved here, from a clip that names every group a paste may, writes only 2.4.2's words, and carries no
    /// photograph's repairs.
    @MainActor static func downgrade(_ dir: URL) {
        // `ClipboardGroup`'s raw values at spektralab-v2.4.2 (Sources/Model/SettingsClipboard.swift there), as literals.
        let known242: Set<String> = ["filmAndPaper", "exposure", "whiteBalance", "filmEffects", "printEffects", "scenePlacement", "light", "curve", "colour", "filmExposure",
                                     "format", "decode", "enlarger", "couplers", "preflash", "filmEdgeAndDateBack", "hdr",
                                     "lens", "watermark", "decodeTemperature", "decodeTint", "decodeCurve"]
        var e = FrameEdit()
        e.repairs = [RepairLayer()]
        e.adjustments.lut = LUTReference(id: String(repeating: "a", count: 32), name: "Warm", intensity: 43)
        let url = dir.appendingPathComponent("downgrade.json")
        let s = PresetStore(url: url)
        expect(s.save(name: "Everything", clip: SettingsClip(groups: Set(ClipboardGroup.allCases), settings: e, sourceName: "")),
               "downgrade: a combination of every group is saved")
        let written = entries(object(url)).first
        let reference = written?["lut"] as? [String: Any]
        expect(reference?["intensity"] as? Double == 43, "LUT survives outside the strict legacy group list")
        let reopened = PresetStore(url: url)
        expect(reopened.presets.first?.applicableClip.settings.adjustments.lut == e.adjustments.lut, "reopen a mixed combination")
        expect(reopened.save(name: "Only", clip: SettingsClip(groups: [.lut], settings: e, sourceName: "")), "save a LUT alone")
        let only = PresetStore(url: url).presets.last
        expect(only?.clip.groups.isEmpty == true && only?.applicableClip.groups == [.lut]
               && only?.applicableClip.settings.adjustments.lut == e.adjustments.lut, "LUT alone survives a relaunch")
        let absent = only?.resolvedClip(selected: nil) { _ in .missing }
        expect(absent?.clip.groups.isEmpty == true && absent?.missingLUT == "Warm", "skip an unavailable LUT alone")
        let mixed = reopened.presets.first
        let available = mixed?.resolvedClip(selected: [.lut, .light]) { _ in .present }
        expect(available?.clip.groups == [.lut, .light], "intersect with checked groups")
        let excluded = mixed?.resolvedClip(selected: [.light]) { _ in .missing }
        let ev = RelativeExposure(tenths: 3)
        let moved = ev.applied(to: -0.285)
        expect(abs(moved.value - 0.015) < 1e-12 && !moved.clipped, "relative EV preserves sub-hundredth offsets")
        expect(ev.applied(to: 2.8) == (3, true) && ev.applied(to: 2.7) == (3, false), "count clipped highlights only")
        expect(RelativeExposure(tenths: -2).applied(to: -2.97) == (-3, true), "clip at minimum EV")
        expect(excluded?.clip.groups == [.light] && excluded?.missingLUT == nil, "an unchecked LUT raises no warning")
        expect(mixed?.resolvedClip(selected: nil) { _ in .loading }.loading == true, "wait for the library")
        let groups = ((written?["clip"] as? [String: Any])?["groups"] as? [String]) ?? []
        let unknown = Set(groups).subtracting(known242)
        expect(!groups.isEmpty && unknown.isEmpty, "downgrade: every group word written is one 2.4.2 reads (not: \(unknown.sorted()))")
        expect(PresetStore(url: url).presets.first?.clip.settings.repairs.isEmpty == true, "downgrade: no photograph's repairs in a combination")
    }

    static func object(_ url: URL) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any] ?? [:]
    }
    static func entries(_ o: [String: Any]) -> [[String: Any]] { o["presets"] as? [[String: Any]] ?? [] }
    static func write(_ o: [String: Any], _ url: URL) {
        try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]).write(to: url)
    }
    static func same(_ a: Any?, _ b: Any?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return (a as AnyObject).isEqual(b)
    }
    /// The file with `change` made to its `i`-th entry, at `name`.
    static func file(_ base: [String: Any], _ dir: URL, _ name: String, _ change: (inout [[String: Any]]) -> Void) -> URL {
        var o = base
        var list = entries(base)
        change(&list)
        o["presets"] = list
        let url = dir.appendingPathComponent(name)
        write(o, url)
        return url
    }
    static func schema(_ entry: inout [String: Any], _ v: Int) {
        var clip = entry["clip"] as! [String: Any]
        var settings = clip["settings"] as! [String: Any]
        settings["schemaVersion"] = v
        if v < FrameEdit.currentSchema { settings["adjustments"] = nil }      // schema 4 added it (FrameEdit.init(from:))
        if v > FrameEdit.currentSchema { settings["aFieldOfTheFuture"] = ["kept": true, "n": 3] }
        clip["settings"] = settings
        entry["clip"] = clip
    }

    // MARK: the cases

    @MainActor static func older(_ dir: URL, _ base: [String: Any]) {
        let url = file(base, dir, "older.json") { schema(&$0[0], FrameEdit.currentSchema - 1) }
        let s = PresetStore(url: url)
        expect(s.error == nil && s.canWrite, "older: the store reads and stays writable (\(s.error ?? "no error"))")
        expect(s.presets.map(\.name) == ["First", "Second"] && s.held.isEmpty, "older: a preset of schema \(FrameEdit.currentSchema - 1) loads and applies (\(s.presets.map(\.name)))")
        expect(s.presets.first?.clip.settings.schemaVersion == FrameEdit.currentSchema
               && s.presets.first?.clip.settings.params.exposureCompensationEV == 0.5,
               "older: read through FrameEdit's own decoding, lifted to schema \(FrameEdit.currentSchema), its settings kept")
    }

    @MainActor static func newer(_ dir: URL, _ base: [String: Any]) {
        let future = FrameEdit.currentSchema + 1
        let url = file(base, dir, "newer.json") { schema(&$0[1], future) }
        let held = entries(object(url))[1]
        let s = PresetStore(url: url)
        expect(s.error == nil && s.canWrite, "newer: one preset of schema \(future) leaves the store readable and writable (\(s.error ?? "no error"))")
        expect(s.presets.map(\.name) == ["First"], "newer: the others apply (\(s.presets.map(\.name)))")
        expect(s.held.count == 1 && s.held.first?.name == "Second" && s.held.first?.why == .newer(schema: future),
               "newer: it is listed by its name, as made by a newer SpektraLab (\(s.held))")
        expect(!s.presets.contains { $0.name == "Second" }, "newer: it is not applicable")
        // Through every write the store makes.
        expect(s.save(name: "Third", clip: clip(1)), "newer: a preset is saved beside it")
        var list = entries(object(url))
        expect(list.count == 3 && same(list[1], held), "newer: the save writes it back exactly as read, in its place (\(list.map { $0["name"] ?? "?" }))")
        expect(!s.save(name: "second", clip: clip(2)), "newer: its name is not taken twice")
        if let first = s.presets.first(where: { $0.name == "First" }) {
            expect(s.rename(first.id, to: "Renamed"), "newer: another preset renamed")
            s.delete(first.id)
            s.restoreDeleted()
        }
        list = entries(object(url))
        expect(list.contains { same($0, held) }, "newer: through a rename, a delete and its undo it is there as read")
        expect(Set(list.compactMap { $0["name"] as? String }) == ["Renamed", "Second", "Third"], "newer: and the others as edited (\(list.compactMap { $0["name"] as? String }))")
        let again = PresetStore(url: url)
        expect(again.held.map(\.name) == ["Second"] && Set(again.presets.map(\.name)) == ["Renamed", "Third"], "newer: a relaunch reads the same")
    }

    @MainActor static func damaged(_ dir: URL, _ base: [String: Any]) {
        let url = file(base, dir, "damaged.json") { list in
            var broken = list[0]
            broken["clip"] = "not a clip"
            list.insert(broken, at: 0)
            list.append(list[1])                    // a second entry of the same id
            list.append(["name": 7])                // not a preset at all
        }
        let before = entries(object(url))
        let s = PresetStore(url: url)
        expect(s.error == nil && s.canWrite, "damaged: the store reads and stays writable (\(s.error ?? "no error"))")
        expect(s.presets.map(\.name) == ["First", "Second"], "damaged: the readable presets apply (\(s.presets.map(\.name)))")
        expect(s.held.map(\.why) == [.unreadable, .unreadable, .unreadable] && s.held.map(\.id) == [0, 3, 4],
               "damaged: the three that do not read are held, in their places (\(s.held))")
        expect(s.save(name: "Third", clip: clip(1)), "damaged: the store saves")
        let after = entries(object(url))
        expect(after.count == 6 && same(after[0], before[0]) && same(after[3], before[3]) && same(after[4], before[4]),
               "damaged: they are written back exactly as read, in their places")
    }

    @MainActor static func fileLevel(_ dir: URL, _ base: [String: Any]) {
        var o = base
        o["version"] = 2
        let url = dir.appendingPathComponent("version2.json")
        write(o, url)
        let bytes = try? Data(contentsOf: url)
        let s = PresetStore(url: url)
        expect(!s.canWrite && s.error != nil, "a newer file format: read-only, and said (\(s.error ?? "nothing said"))")
        expect(!s.save(name: "New", clip: clip(1)) && (try? Data(contentsOf: url)) == bytes, "a newer file format: never written over")

        let garbage = dir.appendingPathComponent("garbage.json")
        let half = Data("{\"version\": 1, \"presets\": [".utf8)
        try! half.write(to: garbage)
        let g = PresetStore(url: garbage)
        expect(!g.canWrite && g.error != nil && !g.save(name: "New", clip: clip(1)) && (try? Data(contentsOf: garbage)) == half,
               "a file that is not JSON: read-only, said, and never written over")
    }

    @MainActor static func atomic(_ dir: URL, _ base: [String: Any]) {
        // An unknown field, at the top and in an entry, survives an edit.
        var o = base
        o["fromLater"] = "kept"
        var list = entries(base)
        list[0]["note"] = "a field of a later build"
        o["presets"] = list
        let folder = dir.appendingPathComponent("locked", isDirectory: true)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("look-presets.json")
        write(o, url)
        let s = PresetStore(url: url)
        expect(s.save(name: "Third", clip: clip(1)), "atomic: a save")
        let saved = object(url)
        expect(saved["fromLater"] as? String == "kept" && entries(saved).first?["note"] as? String == "a field of a later build",
               "atomic: an unknown field survives an edit")
        // The folder made read-only: the write fails, and nothing moves.
        let bytes = try? Data(contentsOf: url)
        try! FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        let names = s.presets.map(\.name)
        expect(!s.save(name: "Fourth", clip: clip(2)), "atomic: a write that cannot be made fails")
        expect((try? Data(contentsOf: url)) == bytes && s.presets.map(\.name) == names && s.error != nil,
               "atomic: the file and the store are as they were, and it is said")
        let left = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0 != "look-presets.json" }
        expect(left.isEmpty, "atomic: no half-written file is left beside it (\(left))")
    }
}
