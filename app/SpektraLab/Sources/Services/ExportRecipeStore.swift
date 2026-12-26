//  ExportRecipeStore.swift — the saved export recipes, in a file of their own.
//
//  The desktop's `ExportRecipeStore` (`Export/ExportRecipe.swift` there, the
//  maintainer's), on the host: a JSON file beside the library's,
//  `export-recipes.json`, written whole and atomically at every change and
//  read once at launch. **Never fatal**: a file that cannot be read leaves the
//  built-in recipes in place and says so (`problem`); the file itself is not
//  touched until the user saves a recipe again, and is copied aside at the
//  read (`KeptFileAside`), so that save does not take the only copy.
//
//  What it keeps is the list. Which recipe Export opens with is the app's own
//  preference (`AppSettings.recipe`: the last one exported with), not part of
//  the list.
//
//  **What a later SpektraLab wrote is kept** (2026-11-25, as every store of
//  2.5.0 keeps it: `PresetStore`). Each entry is read alone; one that is not a
//  recipe at all is held and written back in its place; a recipe's field this
//  build does not know is written back as read; and a known field whose value
//  this build could not read (a size or a format of a later version, which reads
//  as the default) is written back as read until the person changes that field.
//  Until 2.5.0 the store re-encoded the list as it understood it, so a later
//  version's field or size was dropped at the next save, as 2.4.2 drops 2.5.0's
//  print size. A list with nothing unknown in it is written in exactly the bytes
//  it always was (`tools/export_selftest.swift`, `recipeKeepingChecks`).
//
//  No UIKit and no engine: `tools/selftest.sh` holds it on the Mac.

import Foundation
import Observation

@MainActor
@Observable
final class ExportRecipeStore {
    /// The recipes, in the order their chips are shown: the app's own first,
    /// then the user's as they were saved.
    private(set) var recipes: [ExportRecipe]
    /// Why the file could not be read or written, for a page to say; nil when
    /// all is well.
    private(set) var problem: String?

    @ObservationIgnored private let url: URL?
    /// Every entry of the file as read, in order: a recipe with the object it was read from and what it read as, or an
    /// entry that is not a recipe, held as it is. Empty for a file this store has not read.
    @ObservationIgnored private var entries: [Entry] = []

    private enum Entry {
        case recipe(ExportRecipe.ID, read: [String: Any], asRead: ExportRecipe)
        case held(Any)
    }

    static let fileName = "export-recipes.json"

    /// `url` nil keeps nothing: the snapshot harness, a test. `defaults` holds the
    /// once-only moves of a kept list (the app's own; nil for a test).
    init(url: URL?, defaults: UserDefaults? = nil) {
        self.url = url
        let loaded = Self.load(from: url)
        recipes = loaded.recipes
        problem = loaded.problem
        entries = loaded.entries
        if let defaults, loaded.problem == nil { moveToFull(defaults) }
    }

    /// The app's own recipes, kept at the 12 MP every recipe began at, to Full —
    /// once, so a built-in the user set to 12 MP afterwards keeps it
    /// (`ExportRecipe.movedToFullKey`). The user's own named recipes are theirs.
    private func moveToFull(_ defaults: UserDefaults) {
        guard !defaults.bool(forKey: ExportRecipe.movedToFullKey) else { return }
        defaults.set(true, forKey: ExportRecipe.movedToFullKey)
        let own = Set(ExportRecipe.builtIn.map(\.id))
        var moved = false
        for i in recipes.indices where own.contains(recipes[i].id) && recipes[i].size == ExportRecipe.formerDefaultSize {
            recipes[i].size = .full
            moved = true
        }
        if moved { save() }
    }

    private struct NotAList: Error {}

    private static func load(from url: URL?) -> (recipes: [ExportRecipe], problem: String?, entries: [Entry]) {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return (ExportRecipe.builtIn, nil, []) }
        do {
            guard let list = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [Any] else { throw NotAList() }
            var seen = Set<ExportRecipe.ID>()
            var read: [ExportRecipe] = []
            var entries: [Entry] = []
            for item in list {
                // Each entry alone: one this build cannot read as a recipe is held in its place, never the whole list lost.
                guard let object = item as? [String: Any], let bytes = try? JSONSerialization.data(withJSONObject: object),
                      var r = try? JSONDecoder().decode(ExportRecipe.self, from: bytes) else {
                    entries.append(.held(item))
                    continue
                }
                // One chip an id; and the preview size is a frame's state, never a recipe's.
                guard seen.insert(r.id).inserted else { continue }
                if r.size == .preview { r.size = ExportRecipe().size }
                read.append(r)
                entries.append(.recipe(r.id, read: object, asRead: r))
            }
            // A file that says "no recipes" leaves a sheet with nothing to choose.
            return (read.isEmpty ? ExportRecipe.builtIn : read, nil, entries)
        } catch {
            // Copied aside as well (`KeptFileAside`): the next recipe saved writes the list over the file.
            KeptFileAside.setAside(url, error: error)
            return (ExportRecipe.builtIn, L("The saved recipes could not be read, so the app's own are shown. The file has not been changed."), [])
        }
    }

    private func save() {
        guard let url else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let plain = try encoder.encode(recipes)
            let (bytes, written) = try kept(recipes, plain: plain)
            try (bytes ?? plain).write(to: url, options: .atomic)
            entries = written
            problem = nil
        } catch {
            problem = L("The recipes could not be saved: \(error.localizedDescription)")
        }
    }

    /// `list` written over what was read: each recipe's object as read, with the fields this build wrote that the person
    /// changed (or this build could read) put in, and every held entry in its place. `bytes` nil where that is exactly
    /// `plain`'s document (nothing unknown in the file): the store's own bytes are written then, so a list 2.4.2 wrote
    /// is written as it always was.
    private func kept(_ list: [ExportRecipe], plain: Data) throws -> (bytes: Data?, entries: [Entry]) {
        let objects = (try JSONSerialization.jsonObject(with: plain) as? [[String: Any]]) ?? []
        var read: [ExportRecipe.ID: (object: [String: Any], asRead: ExportRecipe)] = [:]
        for case .recipe(let id, let object, let asRead) in entries { read[id] = (object, asRead) }
        var fresh: [(ExportRecipe.ID, [String: Any], ExportRecipe)] = []
        var same = true
        for (r, object) in zip(list, objects) {
            guard let was = read[r.id] else { fresh.append((r.id, object, r)); continue }
            let merged = try Self.merge(was.object, written: object, asRead: was.asRead)
            same = same && (merged as NSDictionary).isEqual(to: object)
            fresh.append((r.id, merged, r))
        }
        // The held entries keep their places: the k-th recipe's place in the file is the k-th recipe place there was.
        var written: [Entry] = []
        var queue = fresh[...]
        for e in entries {
            switch e {
            case .held: written.append(e); same = false
            case .recipe: if case let (id, o, r)? = queue.popFirst() { written.append(.recipe(id, read: o, asRead: r)) }
            }
        }
        written += queue.map { .recipe($0.0, read: $0.1, asRead: $0.2) }
        guard !same else { return (nil, written) }
        let document: [Any] = written.map { e -> Any in
            switch e {
            case .recipe(_, let object, _): object
            case .held(let item): item
            }
        }
        return (try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys]), written)
    }

    /// One recipe's object: what was read, with each field this build writes put in where the person changed it since
    /// the read, or where this build reads the value read (`reads`). A field it cannot read (a later version's size or
    /// format, which read as the default) keeps the value read until the person changes that field. A key this build
    /// does not know stays as read.
    private static func merge(_ read: [String: Any], written: [String: Any], asRead: ExportRecipe) throws -> [String: Any] {
        func same(_ a: Any?, _ b: Any?) -> Bool {
            switch (a, b) {
            case (nil, nil): true
            case (let a?, let b?): (a as AnyObject).isEqual(b)
            default: false
            }
        }
        let before = (try JSONSerialization.jsonObject(with: JSONEncoder().encode(asRead)) as? [String: Any]) ?? [:]
        var out = read
        for key in Set(before.keys).union(written.keys) {
            let changed = !same(before[key], written[key])
            if changed || read[key].map({ reads(key, $0) }) ?? true { out[key] = written[key] }
        }
        return out
    }

    /// Whether this build reads `value` as the field `key` holds it, strictly, by the field's own type: a retired word the
    /// type reads as another (`ExportRecipe.Destination`'s "Photos") is read; a size or a format of a later version is
    /// not. A key not listed here is taken as read (the written value stands, as before 2.5.0's merge).
    private static func reads(_ key: String, _ value: Any) -> Bool {
        struct Box<T: Decodable>: Decodable { let v: T }
        func strictly<T: Decodable>(_: T.Type) -> Bool {
            guard let data = try? JSONSerialization.data(withJSONObject: ["v": value]) else { return false }
            return (try? JSONDecoder().decode(Box<T>.self, from: data)) != nil
        }
        switch ExportRecipe.CodingKeys(stringValue: key) {
        case .format?: return strictly(ExportRecipe.Format.self)
        case .size?: return strictly(ExportRecipe.Size.self)
        case .colour?: return strictly(ExportRecipe.Colour.self)
        case .destination?: return strictly(ExportRecipe.Destination.self)
        case .naming?: return strictly(ExportRecipe.Naming.self)
        case .jpegByteLimit?: return strictly(Int64.self)
        case .quality?, .ppi?: return strictly(Int.self)
        case .tagsResolution?: return strictly(Bool.self)
        case .title?: return strictly(String.self)
        case .id?: return strictly(UUID.self)
        case nil: return true
        }
    }

    // MARK: reading

    func recipe(_ id: ExportRecipe.ID) -> ExportRecipe? { recipes.first { $0.id == id } }

    /// The saved recipe that makes exactly what `settings` makes, if one does:
    /// the chip a sheet lights for the settings it shows.
    func saved(as settings: ExportRecipe) -> ExportRecipe? {
        recipe(settings.id).flatMap { $0.sameSettings(as: settings) ? $0 : nil } ?? recipes.first { $0.sameSettings(as: settings) }
    }

    /// Whether a recipe may be removed: never the last one.
    var canRemove: Bool { recipes.count > 1 }

    // MARK: changing

    /// Save `settings` as a new recipe under `title`, at the end of the list.
    /// A name already taken gets a number after it; an empty one leaves the
    /// recipe named for what it makes.
    @discardableResult
    func add(_ settings: ExportRecipe, named title: String) -> ExportRecipe {
        var recipe = settings
        recipe.id = UUID()
        recipe.title = ExportRecipe.cleanTitle(title).map(freeTitle)
        if recipe.size == .preview { recipe.size = ExportRecipe().size }
        recipes.append(recipe)
        save()
        return recipe
    }

    /// Put `settings` in place of what a recipe makes. Its name and its place
    /// in the list stay.
    func update(_ id: ExportRecipe.ID, with settings: ExportRecipe) {
        guard let i = recipes.firstIndex(where: { $0.id == id }) else { return }
        var recipe = settings
        recipe.id = id
        recipe.title = recipes[i].title
        if recipe.size == .preview { recipe.size = recipes[i].size }
        guard recipe != recipes[i] else { return }
        recipes[i] = recipe
        save()
    }

    /// An empty name gives the recipe back the name of what it makes.
    func rename(_ id: ExportRecipe.ID, to title: String) {
        guard let i = recipes.firstIndex(where: { $0.id == id }) else { return }
        let clean = ExportRecipe.cleanTitle(title)
        let next = clean == recipes[i].title ? clean : clean.map { freeTitle($0, besides: id) }
        guard next != recipes[i].title else { return }
        recipes[i].title = next
        save()
    }

    /// Remove a recipe. Refused for the last one: a sheet with no recipe has
    /// nothing to offer and no way back.
    @discardableResult
    func remove(_ id: ExportRecipe.ID) -> Bool {
        guard canRemove, let i = recipes.firstIndex(where: { $0.id == id }) else { return false }
        recipes.remove(at: i)
        save()
        return true
    }

    /// `title`, or `title 2`, `title 3`… where another recipe already has it.
    private func freeTitle(_ title: String) -> String { freeTitle(title, besides: nil) }

    private func freeTitle(_ title: String, besides id: ExportRecipe.ID?) -> String {
        let taken = Set(recipes.filter { $0.id != id }.map(\.name))
        guard taken.contains(title) else { return title }
        for n in 2...999 {
            let suffix = " \(n)"
            let next = String(title.prefix(ExportRecipe.longestTitle - suffix.count)) + suffix
            if !taken.contains(next) { return next }
        }
        return title
    }
}
