//  keeps_2_5_0_check.swift — a 2.5.0 library's files, opened and saved by this build, lose nothing (2.4.3).
//
//      python3 tools/gate.py selftest --only keeps_2_5_0_check
//      build/tools/keeps_2_5_0_check tools/persisted_2.5.0      # alone, once built
//
//  `tools/persisted_2.5.0/` holds files 2.5.0's own types and stores wrote (its README; `writer.swift` is how), each
//  with every field 2.5.0 added to a file 2.4.2 also reads and writes back. For each one this check does what the app
//  does on a save that changes something else — through the app's own reader and writer where it has one
//  (`LibraryPersistence.load` and `saveNow`, `PresetStore`, `ExportRecipeStore`, `ClipboardGroup.remember`,
//  `AppSettings`), through the type's own coder where the file is an edit written whole (a history step, a clip, a
//  pair) — and holds the file as written to the file as read, value for value: every key 2.5.0 wrote is there, with
//  its value. It names root types and readers only, never one of 2.5.0's fields, so it compiles on 2.4.2's tree as
//  well, where it is red (`--only` that tree's sources: 2.4.2 drops the LUT, Grain Softness, 色差, the repairs in an
//  edit, the crop reader's version, the print size and its tag, and three Copy Settings groups).
//
//  What it does not ask: that this build *applies* any of it (it does not: `KeptKeys`), nor the files 2.4.2 never
//  opens (`repairs.json`, `edit-presets.json`, `LUTs/`, `print-recipes.json`, `LensProfiles/camera-defaults.json`).
//  The fixture is copied to a scratch folder first (a test owns its inputs, AGENTS.md trap 24); the defaults are a
//  suite of the check's own, removed at the end. **Never regenerate the fixture to make this check pass.**

import Foundation

@MainActor
enum Keeps250 {
    static var failures = 0
    static var passes = 0

    static func expect(_ ok: Bool, _ what: String) {
        if ok { passes += 1; print("  ok    \(what)") } else { failures += 1; print("  FAIL  \(what)") }
    }

    /// Strings in an array compared as a set (`Set<ClipboardGroup>` is written in per-process order).
    static func canonical(_ v: Any) -> Any {
        if let d = v as? [String: Any] { return d.mapValues(canonical) }
        if let a = v as? [Any] {
            if let s = a as? [String] { return s.sorted() }
            return a.map(canonical)
        }
        return v
    }

    /// Every place two documents differ, as paths: a key lost, a key made, a value moved.
    static func diffs(_ a: Any, _ b: Any, _ path: String = "$") -> [String] {
        switch (a, b) {
        case let (x as [String: Any], y as [String: Any]):
            return Set(x.keys).union(y.keys).sorted().flatMap { k -> [String] in
                guard let xv = x[k] else { return ["\(path).\(k): made by the save"] }
                guard let yv = y[k] else { return ["\(path).\(k): lost"] }
                return diffs(xv, yv, "\(path).\(k)")
            }
        case let (x as [Any], y as [Any]):
            guard x.count == y.count else { return ["\(path): \(x.count) items became \(y.count)"] }
            return zip(x, y).enumerated().flatMap { i, p in diffs(p.0, p.1, "\(path)[\(i)]") }
        case let (x as NSNumber, y as NSNumber):
            return x == y ? [] : ["\(path): \(x) became \(y)"]
        case let (x as String, y as String):
            return x == y ? [] : ["\(path): \"\(x)\" became \"\(y)\""]
        case (is NSNull, is NSNull):
            return []
        default:
            return ["\(path): \(type(of: a)) became \(type(of: b))"]
        }
    }

    static func json(_ data: Data) throws -> Any {
        canonical(try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
    }

    /// The file as written against the file as read: one line, and each place they differ beneath it.
    static func same(_ name: String, before: Data, after: Data?) {
        guard let after else { expect(false, "\(name): written back (no file after the save)"); return }
        do {
            let d = diffs(try json(before), try json(after))
            expect(d.isEmpty, "\(name): every key 2.5.0 wrote is kept, with its value" + (d.isEmpty ? "" : " (\(d.count) differ)"))
            for line in d.prefix(24) { print("          \(line)") }
        } catch {
            expect(false, "\(name): reads as JSON after the save (\(error))")
        }
    }

    static func run(_ fixture: URL) throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("keeps-2.5.0-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        func copy(_ name: String) throws -> (URL, Data) {
            let url = scratch.appendingPathComponent(name)
            let data = try Data(contentsOf: fixture.appendingPathComponent(name))
            try data.write(to: url)
            return (url, data)
        }

        // library.json and variants.json: read by the library, every frame through `LibraryFrame` (what the app holds),
        // written again as a change to the library writes it.
        print("library.json, variants.json (LibraryPersistence.load, then saveNow)")
        let (libraryURL, library) = try copy("library.json")
        let (variantsURL, variants) = try copy("variants.json")
        let persistence = LibraryPersistence(url: libraryURL)
        if let stored = persistence.load() {
            expect(stored.frames.count == 4, "the library reads: its 3 frames and the variant's (\(stored.frames.count))")
            persistence.saveNow(stored.frames.map(\.frame), folders: (stored.folders ?? []).map(\.folder), selectedID: stored.selectedID)
            same("library.json", before: library, after: try? Data(contentsOf: libraryURL))
            same("variants.json", before: variants, after: try? Data(contentsOf: variantsURL))
        } else {
            expect(false, "the library reads (load returned nothing)")
        }

        // An edit and a pair written whole: what a history step, a clip, a preset's clip and a pair's recipe hold.
        let sorted = JSONEncoder()
        sorted.outputFormatting = [.sortedKeys]
        print("frame-edit.json, pair.spektrapair (the types' own coders)")
        let (_, edit) = try copy("frame-edit.json")
        same("frame-edit.json", before: edit, after: (try? JSONDecoder().decode(FrameEdit.self, from: edit)).flatMap { try? sorted.encode($0) })
        let (_, pair) = try copy("pair.spektrapair")
        same("pair.spektrapair", before: pair, after: (try? JSONDecoder().decode(HalfFramePair.self, from: pair)).flatMap { try? sorted.encode($0) })

        // The two stores: a rename, and the name put back.
        print("look-presets.json, export-recipes.json (the stores, a rename and back)")
        let (presetsURL, presets) = try copy("look-presets.json")
        let presetStore = PresetStore(url: presetsURL)
        if let p = presetStore.presets.first {
            presetStore.rename(p.id, to: p.name + " 2")
            presetStore.rename(p.id, to: p.name)
            same("look-presets.json", before: presets, after: try? Data(contentsOf: presetsURL))
        } else {
            expect(false, "look-presets.json: its preset reads (\(presetStore.error ?? "none listed"))")
        }
        let (recipesURL, recipes) = try copy("export-recipes.json")
        let recipeStore = ExportRecipeStore(url: recipesURL)
        if let r = recipeStore.recipes.last {
            recipeStore.rename(r.id, to: r.name + " 2")
            recipeStore.rename(r.id, to: r.name)
            same("export-recipes.json", before: recipes, after: try? Data(contentsOf: recipesURL))
        } else {
            expect(false, "export-recipes.json: its recipes read (\(recipeStore.problem ?? "none listed"))")
        }

        // The defaults: Copy Settings' kept groups after a copy with the same boxes, and the recipe Export opens with
        // after another setting is saved.
        print("defaults: clipboard.groups, settings.recipe")
        let suite = "spektralab.keeps-2.5.0.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let (_, groupsData) = try copy("clipboard-groups.json")
        let groups = (try JSONSerialization.jsonObject(with: groupsData) as? [String]) ?? []
        defaults.set(groups, forKey: ClipboardGroup.rememberedKey)
        ClipboardGroup.remember(ClipboardGroup.remembered(in: defaults), in: defaults)
        let after = defaults.stringArray(forKey: ClipboardGroup.rememberedKey).flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        same("clipboard.groups", before: groupsData, after: after)
        let (_, recipe) = try copy("settings-recipe.json")
        defaults.set(recipe, forKey: "settings.recipe")
        let settings = AppSettings(defaults: defaults)
        settings.proControl.toggle()
        same("settings.recipe", before: recipe, after: defaults.data(forKey: "settings.recipe"))
    }

    static func main() {
        let args = CommandLine.arguments
        let fixture = URL(fileURLWithPath: args.count > 1 ? args[1] : "tools/persisted_2.5.0", isDirectory: true)
        do { try run(fixture) } catch {
            print("keeps_2_5_0_check: FAIL the fixture could not be read: \(error)")
            exit(1)
        }
        print("keeps_2_5_0_check: \(passes) passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}

@main
struct Keeps250Main {
    @MainActor static func main() { Keeps250.main() }
}
