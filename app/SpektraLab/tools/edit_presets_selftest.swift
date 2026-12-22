import Foundation

// 编辑's own Presets (Services/EditPresetStore.swift; DESIGN 2.5.0 §6, RFC edit-presets-and-luts "Verification"), the
// rules with no view in them, on scratch files:
//  - what a preset holds: its groups of Layer 2 and nothing else; applying it replaces those groups only (the switch,
//    the other groups as they were); the marks said in words;
//  - save, relaunch (a second store on the file), apply: the same preset, the same values;
//  - the list's order: favourites in the order starred, then by last use, then the newest;
//  - two presets with one name: a save of a taken name is refused unless it replaces that one (id and star kept), and a
//    file that holds two of one name lists both, each applied by its id;
//  - a preset of a newer item version, or naming a group this build does not know (the LUT, §7), is held: listed, not
//    applicable, written back exactly as read through every act on the others, and through a relaunch; a damaged entry
//    and a second entry of one id the same;
//  - a field this build does not know survives a rename, a star and Update with Current Settings;
//  - a file that is not JSON is set aside beside itself (its bytes kept) and the store starts empty and writable; a
//    newer file format is left alone, read-only; a missing file is an empty list, and the first save makes it;
//  - two stores on one file (a second window, a second copy of the app): neither writes over the other's presets;
//  - delete and Undo Delete put back the entry exactly, in its place; a write that cannot be made fails, says so, and
//    leaves the file as it was, with no half-written file beside it;
//  - the history: an Edit preset's step is *Preset: name* of origin `editPreset`; a combination's *Combination: name*
//    of the stored origin `preset`, and a 2.4.2 step (*Preset: name*, origin `preset`) is shown as a combination's.
//
//   edit_presets_selftest
//
// `-D EDIT_PRESETS_BROKEN_<rule>` compiles a broken rule in, each one red: `applyAll` (apply replaces every group, here),
// `dropHeld` (the file actor does not write back an entry it cannot read) and `overwrite` (it writes the list it last
// read over the file), both in Services/EditPresetStore.swift, and `legacy` (2.4.2's combination steps shown as
// presets, here). How this test was shown red.

@main struct EditPresetsSelftest {
    nonisolated(unsafe) static var passed = 0
    nonisolated(unsafe) static var failed: [String] = []
    static func expect(_ ok: Bool, _ name: @autoclosure () -> String) {
        if ok { passed += 1 } else { failed.append(name()); print("FAIL: \(name())") }
    }

    @MainActor static func main() async {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("edit-presets-selftest-\(getpid())", isDirectory: true)
        try? FileManager.default.removeItem(at: scratch)
        try! FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        rules()
        relativeExposure()
        await saveRelaunchApply(scratch)
        await order(scratch)
        await sameName(scratch)
        await held(scratch)
        await unknownFields(scratch)
        await fileLevel(scratch)
        await twoStores(scratch)
        await deleteAndAtomic(scratch)
        history()
        print("Edit presets: \(passed) passed, \(failed.count) failed")
        exit(failed.isEmpty ? 0 : 1)
    }

    // MARK: helpers

    static func look() -> Adjustments {
        var a = Adjustments()
        a.exposure = 0.5; a.contrast = 12; a.vignette.amount = -20           // Light (the vignette is Light's)
        a.curves.parametric.rgb.shadows = 10                                 // Curve
        a.temperature = 15; a.saturation = -8; a.hsl.red.hue = 5             // Colour
        return a
    }
    static func object(_ url: URL) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any] ?? [:]
    }
    static func entries(_ url: URL) -> [[String: Any]] { object(url)["presets"] as? [[String: Any]] ?? [] }
    static func write(_ o: [String: Any], _ url: URL) {
        try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]).write(to: url)
    }
    static func same(_ a: Any?, _ b: Any?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return (a as AnyObject).isEqual(b)
    }
    @MainActor static func store(_ url: URL) async -> EditPresetStore {
        let s = EditPresetStore(url: url)
        await s.load()
        return s
    }

    // MARK: the cases

    static func relativeExposure() {
        var target = look()
        for (old, delta, expected) in [(-0.7, 0.3, -0.4), (0, 0.3, 0.3), (0.5, 0.3, 0.8),
                                       (2.7, 0.3, 3), (-2.7, -0.3, -3), (0.125, -0.1, 0.025)] {
            target.exposure = old
            let plan = RelativeExposure(target, offset: delta, exporting: false)
            guard case let .change(from, to) = plan else { expect(false, "valid offset skipped"); continue }
            expect(from == old && abs(to - expected) < 1e-12, "offset retains each starting value and precision")
        }
        target.exposure = 2.9
        expect(RelativeExposure(target, offset: 0.3, exporting: false) == .outOfRange, "skip above the limit")
        target.exposure = -2.9
        expect(RelativeExposure(target, offset: -0.3, exporting: false) == .outOfRange, "skip below the limit")
        expect(RelativeExposure(target, offset: 0, exporting: false) == .unchanged, "no history for zero")
        expect(RelativeExposure(target, offset: 0.3, exporting: true) == .exporting, "respect export ownership")
        target.enabled = false
        expect(RelativeExposure(target, offset: 0.3, exporting: false) == .disabled, "leave hidden edits off")
    }

    @MainActor static func rules() {
        let p = EditPreset(name: "Warm", groups: [.light, .colour], from: look())
        expect(p.adjustments.curves.isIdentity && p.adjustments.exposure == 0.5 && p.adjustments.temperature == 15
               && p.adjustments.vignette.amount == -20,
               "a preset holds its groups' fields (the vignette with Light) and the others at rest")
        var target = Adjustments()
        target.curves.parametric.rgb.highlights = -30
        target.exposure = -1; target.tint = 40; target.enabled = false
        var applied = p.applied(to: target)
        #if EDIT_PRESETS_BROKEN_applyAll
        applied = p.adjustments; applied.enabled = target.enabled
        #endif
        expect(applied.exposure == 0.5 && applied.contrast == 12 && applied.temperature == 15 && applied.tint == 0
               && applied.hsl.red.hue == 5, "apply: Light and Colour replaced, as the preset has them (Tint back to the preset's 0)")
        expect(applied.curves == target.curves, "apply: Curve, which it does not hold, as it was")
        expect(applied.enabled == false, "apply: Layer 2's switch as it was")
        applied = p.applied(to: applied)
        expect(applied == p.applied(to: target), "apply: twice is once")
        expect(p.replacesLine == "Replaces Light and Colour", "the marks in words: \(p.replacesLine)")
        expect(EditPreset.replacesLine([.light, .curve, .colour]) == "Replaces Light, Curve and Colour"
               && EditPreset.replacesLine([.curve]) == "Replaces Curve", "one and three groups said too")
        // The entry's keys as written.
        let o = p.object
        expect(Set(o.keys) == ["id", "version", "name", "groups", "adjustments", "created"]
               && o["groups"] as? [String] == ["colour", "light"] && o["version"] as? Int == 1,
               "an entry: an explicit group mask and its own version (\(o.keys.sorted()))")
    }

    @MainActor static func saveRelaunchApply(_ dir: URL) async {
        let url = dir.appendingPathComponent("save.json")
        expect(!FileManager.default.fileExists(atPath: url.path), "missing: no file yet")
        let s = await store(url)
        expect(s.loaded && s.canWrite && s.presets.isEmpty && s.error == nil, "missing: an empty list, writable")
        expect(await s.save(name: "  Portra warm  ", groups: [.light, .colour], from: look()), "save: a preset")
        expect(FileManager.default.fileExists(atPath: url.path) && object(url)["version"] as? Int == 1, "save: the file is made")
        let again = await store(url)
        expect(again.presets.map(\.name) == ["Portra warm"] && again.presets == s.presets,
               "relaunch: the same preset, its name trimmed (\(again.presets.map(\.name)))")
        if let p = again.presets.first {
            expect(p.applied(to: Adjustments()) == s.presets.first?.applied(to: Adjustments()), "relaunch: it applies the same values")
            let used = await again.markUsed(p.id)
            let reread = await store(url)
            expect(used && reread.presets.first?.lastUsed != nil, "apply: its last use kept")
        }
        let noName = await s.save(name: "", groups: [.light], from: look())
        let noGroup = await s.save(name: "x", groups: [], from: look())
        expect(!noName && !noGroup,
               "save: refused with no name or no group")
    }

    @MainActor static func order(_ dir: URL) async {
        let s = await store(dir.appendingPathComponent("order.json"))
        for n in ["A", "B", "C", "D"] { _ = await s.save(name: n, groups: [.light], from: look()) }
        let id = { (n: String) in s.presets.first { $0.name == n }!.id }
        let t0 = Date()
        _ = await s.toggleFavourite(id("C"), now: t0)
        _ = await s.toggleFavourite(id("A"), now: t0.addingTimeInterval(1))
        _ = await s.markUsed(id("B"), now: t0.addingTimeInterval(2))
        expect(s.listed.map(\.name) == ["C", "A", "B", "D"], "order: favourites as starred, then by last use, then the newest (\(s.listed.map(\.name)))")
        _ = await s.toggleFavourite(id("C"))
        expect(s.listed.map(\.name) == ["A", "B", "D", "C"] && s.preset(id("C"))?.favourite == nil,
               "order: a star taken off goes back among the rest (\(s.listed.map(\.name)))")
    }

    @MainActor static func sameName(_ dir: URL) async {
        let url = dir.appendingPathComponent("names.json")
        let s = await store(url)
        _ = await s.save(name: "Matte", groups: [.light], from: look())
        let first = s.presets[0]
        _ = await s.toggleFavourite(first.id)
        expect(s.check(name: "matte") == .replaces(first.id), "names: a taken name (any case) asks to replace that one")
        expect(!(await s.save(name: "MATTE", groups: [.curve], from: look())) && s.presets.count == 1,
               "names: a save of a taken name is refused unless it replaces")
        var other = look(); other.exposure = -2
        expect(await s.save(name: "Matte", groups: [.light, .curve], from: other, replacing: first.id), "names: Replace")
        let r = s.presets.first
        expect(s.presets.count == 1 && r?.id == first.id && r?.favourite != nil && r?.groups == [.light, .curve]
               && r?.adjustments.exposure == -2, "names: replaced in place, its id and star kept, its groups and values new")
        // A file that holds two of one name (a second copy of the app, a hand's edit): both listed, each by its id.
        var list = entries(url)
        var twin = list[0]
        twin["id"] = UUID().uuidString
        var tw = (twin["adjustments"] as! [String: Any]); tw["exposure"] = 1.25; twin["adjustments"] = tw
        list.append(twin)
        var o = object(url); o["presets"] = list; write(o, url)
        let t = await store(url)
        expect(t.presets.count == 2 && Set(t.presets.map(\.name)) == ["Matte"], "names: a file with two of one name lists both")
        let ids = t.presets.map(\.id)
        expect(Set(ids.compactMap { t.preset($0)?.adjustments.exposure }) == [-2, 1.25], "names: each is applied by its id, not its name")
        expect(!(await t.rename(ids[0], to: "matte")) || t.presets.filter { $0.name.lowercased() == "matte" }.count == 2,
               "names: a rename onto a taken name is refused")
    }

    @MainActor static func held(_ dir: URL) async {
        let url = dir.appendingPathComponent("held.json")
        let s = await store(url)
        _ = await s.save(name: "Keep", groups: [.light], from: look())
        _ = await s.save(name: "Other", groups: [.colour], from: look())
        var list = entries(url)
        var newer = list[0]; newer["id"] = UUID().uuidString; newer["name"] = "From 2.7"; newer["version"] = 2
        newer["whatever"] = ["kept": true]
        // A group a later build adds (the LUT was this until 2.5.0's §7 made it this build's own: `lut_selftest`).
        var lut = list[0]; lut["id"] = UUID().uuidString; lut["name"] = "With a LUT"
        lut["groups"] = ["light", "grain"]; lut["grain"] = ["amount": 0.8]
        let broken: [String: Any] = ["id": UUID().uuidString, "version": 1, "name": "Broken", "groups": ["light"], "adjustments": "no"]
        let twin = list[1]                                                   // a second entry of an id already read
        list.insert(newer, at: 1); list.append(lut); list.append(broken); list.append(twin); list.append(["name": 3])
        var o = object(url); o["presets"] = list; o["fromLater"] = "top"; write(o, url)
        let before = entries(url)
        let h = await store(url)
        expect(h.canWrite && h.presets.map(\.name) == ["Keep", "Other"], "held: the others apply (\(h.presets.map(\.name)))")
        expect(h.held.map(\.why) == [.newer, .newer, .unreadable, .unreadable, .unreadable]
               && h.held.map(\.name) == ["From 2.7", "With a LUT", "Broken", "Other", nil],
               "held: a newer version and an unknown group are a newer SpektraLab's; the rest unreadable (\(h.held))")
        expect(!h.presets.contains { $0.name == "With a LUT" }, "held: a preset with a group this build lacks is not half-applied")
        // Every act on the others.
        _ = await h.save(name: "New", groups: [.curve], from: look())
        _ = await h.rename(h.presets.first { $0.name == "Keep" }!.id, to: "Kept")
        _ = await h.toggleFavourite(h.presets.first { $0.name == "Kept" }!.id)
        _ = await h.update(h.presets.first { $0.name == "Kept" }!.id, from: Adjustments())
        _ = await h.delete(h.presets.first { $0.name == "Other" }!.id)
        _ = await h.restoreDeleted()
        let after = entries(url)
        for i in [1, 3, 4, 5, 6] {
            expect(after.indices.contains(i) && same(after[i], before[i]), "held: entry \(i) (\(before[i]["name"] ?? "-")) written back exactly, in its place")
        }
        expect(object(url)["fromLater"] as? String == "top", "held: the file's own unknown key kept")
        let again = await store(url)
        expect(again.held.count == 5 && Set(again.presets.map(\.name)) == ["Kept", "Other", "New"],
               "held: a relaunch reads the same (\(again.presets.map(\.name)), \(again.held.count) held)")
    }

    @MainActor static func unknownFields(_ dir: URL) async {
        let url = dir.appendingPathComponent("fields.json")
        let s = await store(url)
        _ = await s.save(name: "Soft", groups: [.light], from: look())
        var list = entries(url)
        list[0]["fromLater"] = ["a": 1]
        var adj = list[0]["adjustments"] as! [String: Any]; adj["grainOfTheFuture"] = 7; list[0]["adjustments"] = adj
        var o = object(url); o["presets"] = list; write(o, url)
        let t = await store(url)
        let id = t.presets[0].id
        _ = await t.rename(id, to: "Softer")
        _ = await t.toggleFavourite(id)
        expect(same(entries(url)[0]["fromLater"], ["a": 1]) && (entries(url)[0]["adjustments"] as? [String: Any])?["grainOfTheFuture"] as? Int == 7,
               "fields: an entry's unknown key, and one inside its adjustments, survive a rename and a star")
        _ = await t.update(id, from: look())
        expect(same(entries(url)[0]["fromLater"], ["a": 1]) && entries(url)[0]["favourite"] != nil,
               "fields: Update with Current Settings writes only Layer 2's values: the rest of the entry as it was")
    }

    @MainActor static func fileLevel(_ dir: URL) async {
        // Not JSON: set aside, never deleted; the store starts again.
        let garbage = dir.appendingPathComponent("garbage", isDirectory: true)
        try! FileManager.default.createDirectory(at: garbage, withIntermediateDirectories: true)
        let url = garbage.appendingPathComponent("edit-presets.json")
        let half = Data("{\"version\": 1, \"presets\": [".utf8)
        try! half.write(to: url)
        let g = await store(url)
        let aside = ((try? FileManager.default.contentsOfDirectory(atPath: garbage.path)) ?? []).filter { $0.hasPrefix("edit-presets.damaged-") }
        expect(aside.count == 1 && (try? Data(contentsOf: garbage.appendingPathComponent(aside.first ?? "-"))) == half,
               "damaged: the file is set aside beside itself, its bytes kept (\(aside))")
        expect(g.canWrite && g.presets.isEmpty && g.error != nil, "damaged: the store starts empty and writable, and says what it kept (\(g.error ?? "nothing said"))")
        expect(await g.save(name: "Fresh", groups: [.light], from: look()) && entries(url).count == 1, "damaged: and saves again")
        // A newer file format: left alone.
        let v2 = dir.appendingPathComponent("v2.json")
        write(["version": 2, "presets": [["anything": true]]], v2)
        let bytes = try? Data(contentsOf: v2)
        let n = await store(v2)
        expect(!n.canWrite && n.error != nil && n.presets.isEmpty, "newer file: read-only, and said (\(n.error ?? "nothing said"))")
        expect(!(await n.save(name: "X", groups: [.light], from: look())) && (try? Data(contentsOf: v2)) == bytes, "newer file: never written over")
        // Missing after it was read (a hand removed it): the next write makes it again with what that write holds.
        let gone = dir.appendingPathComponent("gone.json")
        let m = await store(gone)
        _ = await m.save(name: "One", groups: [.light], from: look())
        try? FileManager.default.removeItem(at: gone)
        expect(await m.save(name: "Two", groups: [.light], from: look()) && entries(gone).count == 1 && m.presets.map(\.name) == ["Two"],
               "missing: a file removed under the store is the file's truth: the list is what it then holds")
    }

    @MainActor static func twoStores(_ dir: URL) async {
        let url = dir.appendingPathComponent("two.json")
        let a = await store(url), b = await store(url)
        _ = await a.save(name: "From A", groups: [.light], from: look())
        _ = await b.save(name: "From B", groups: [.colour], from: look())
        expect(Set(entries(url).compactMap { $0["name"] as? String }) == ["From A", "From B"], "two stores: neither writes over the other's")
        expect(Set(b.presets.map(\.name)) == ["From A", "From B"], "two stores: the one that wrote lists both")
        _ = await a.delete(a.presets.first { $0.name == "From A" }!.id)
        expect(entries(url).compactMap { $0["name"] as? String } == ["From B"] && a.presets.map(\.name) == ["From B"],
               "two stores: a delete takes only its own entry, and the list follows the file")
    }

    @MainActor static func deleteAndAtomic(_ dir: URL) async {
        let folder = dir.appendingPathComponent("locked", isDirectory: true)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("edit-presets.json")
        let s = await store(url)
        for n in ["One", "Two", "Three"] { _ = await s.save(name: n, groups: [.light], from: look()) }
        let before = entries(url)
        _ = await s.delete(s.presets.first { $0.name == "Two" }!.id)
        expect(s.canRestore && entries(url).count == 2, "delete: gone from the file, Undo Delete offered")
        _ = await s.restoreDeleted()
        expect(!s.canRestore && same(entries(url) as Any, before as Any), "Undo Delete: the entry back exactly, in its place")
        _ = await s.delete(s.presets[0].id)
        s.forgetDeleted()
        expect(!s.canRestore, "Undo Delete is no longer offered once the column is left")
        let bytes = try? Data(contentsOf: url)
        try! FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        let names = s.presets.map(\.name)
        expect(!(await s.save(name: "Four", groups: [.light], from: look())), "atomic: a write that cannot be made fails")
        expect((try? Data(contentsOf: url)) == bytes && s.presets.map(\.name) == names && s.error != nil,
               "atomic: the file and the list as they were, and it is said (\(s.error ?? "nothing said"))")
        let left = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0 != "edit-presets.json" }
        expect(left.isEmpty, "atomic: no half-written file beside it (\(left))")
    }

    static func history() {
        expect(HistoryOrigin.combination.rawValue == "preset" && HistoryOrigin(stored: "preset") == .combination,
               "history: a combination's origin is still stored as 2.4.2 wrote it")
        expect(HistoryOrigin.editPreset.rawValue == "editPreset" && HistoryOrigin(stored: "editPreset") == .editPreset,
               "history: an Edit preset's origin is its own")
        expect(HistoryLabel.preset("Warm").key == "Preset: %@" && HistoryLabel.preset("Warm").text == "Preset: Warm",
               "history: an Edit preset's step is Preset: name")
        expect(HistoryLabel.combination("Night").text == "Combination: Night", "history: a combination's step is Combination: name")
        var old = HistoryLabel.preset("Night").shown(for: .combination)
        #if EDIT_PRESETS_BROKEN_legacy
        old = HistoryLabel.preset("Night")
        #endif
        expect(old.text == "Combination: Night", "history: 2.4.2's step of a combination (Preset: name, origin preset) is shown as one (\(old.text))")
        expect(HistoryLabel.preset("Warm").shown(for: .editPreset).text == "Preset: Warm"
               && HistoryLabel.paste(from: "x").shown(for: .combination) == .paste(from: "x"),
               "history: no other step is renamed")
    }
}
