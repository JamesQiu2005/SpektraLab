//  PrintRecipeStore.swift — the print recipes (打印配方), in `print-recipes.json` beside the library's files.
//
//  A print recipe is a whole layout under a name (`PrintRecipe`, DESIGN 2.5.0 §8.2): the paper, its orientation, the
//  margins, the border, Fit or Fill, the position and the PPI. It is **kept apart** from a picture's edit (a sheet is
//  not a look) and from the export recipes (`export-recipes.json`, which 2.4.2 reads and writes: nothing of a sheet is
//  put in it, so a recipe kept by 2.4.2 opens and exports exactly as before, `tools/persisted_check.swift`).
//
//  **The file**: `{"version": 1, "recipes": [{"id", "name", "layout", "layout_version"}, …], "last": {…}}`, written whole
//  and atomically, sorted keys; `last` is the layout the page last exported with, which it opens with. No file: the
//  three the app comes with (`PrintRecipe.builtIn`), written the first time anything changes.
//
//  **One entry is not the store**, as `PresetStore` reads its presets since 2.5.0:
//  - an entry written by a newer layout (`layout_version` above this build's) is **held**: listed as made by a newer
//    SpektraLab, not offered, and written back exactly as it was read, in its place;
//  - an entry that does not read (not an object, no id, no name, a second entry of an id) is held the same way;
//  - a field of an entry this build does not know survives an edit (each entry is merged over what was read of it);
//  - a file of a newer version (`version` above 1) is left exactly as it is, whatever shape it has: the app's three are
//    offered and nothing is written over it, and the page says so;
//  - a file that is not this format at all (not JSON, no list) is copied aside first (`KeptFileAside`), the app's three
//    are offered, and the next change writes the list over it — unless no copy could be made, when nothing is.
//
//  Foundation only: `tools/print_layout_selftest.swift` holds it on the Mac with no app.

import Foundation
import Observation

/// A kept entry this build lists but does not offer (`PrintRecipeStore`'s header).
struct HeldPrintRecipe: Identifiable, Equatable, Sendable {
    enum Why: Equatable, Sendable {
        case newer(version: Int)
        case unreadable
    }
    /// Its place in the file.
    var id: Int
    var name: String?
    var why: Why

    var line: String {
        switch why {
        case .newer: L("Made by a newer SpektraLab")
        case .unreadable: L("This print recipe could not be read")
        }
    }
}

@MainActor @Observable final class PrintRecipeStore {
    static let fileName = "print-recipes.json"
    /// The file's format.
    static let version = 1
    /// A layout's, written beside each entry: an entry of a higher one is held, never read as this build's.
    static let layoutVersion = 1

    /// The recipes offered, in the file's order.
    private(set) var recipes: [PrintRecipe] = PrintRecipe.builtIn
    /// The entries kept but not offered, in the file's order.
    private(set) var held: [HeldPrintRecipe] = []
    /// The layout the page last exported with; nil before the first.
    private(set) var last: PrintLayout?
    /// Why the file could not be read or written, for the page to say; nil when all is well.
    private(set) var problem: String?

    @ObservationIgnored private let url: URL?
    @ObservationIgnored private var raw: [String: Any] = [:]
    @ObservationIgnored private var entries: [Entry] = []
    @ObservationIgnored private var writable = true
    /// Why nothing may be written (the file is a newer build's, or could not be read or kept aside): what a change says.
    @ObservationIgnored private var readOnlyWhy = ""

    private enum Entry {
        case recipe(UUID, [String: Any])
        case held(Any)
    }

    /// `url` nil keeps nothing (a check's, a test's).
    init(url: URL?) {
        self.url = url
        entries = recipes.map { .recipe($0.id, [:]) }
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
        guard let data = try? Data(contentsOf: url) else {
            writable = false
            problem = L("The print recipes could not be read, so the app's own are shown. The file has not been changed.")
            readOnlyWhy = problem ?? ""
            return
        }
        let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        // A newer build's file, whatever shape it has (its list may be under another key, or none): left as it is, and
        // nothing is written over it. Asked before the shape, or a newer format without `recipes` read as damaged, was
        // set aside and written over at the next change (2026-11-25 review).
        if let v = top?["version"] as? Int, v > Self.version, Self.brokenRule != "writes-newer" {
            writable = false
            problem = L("The print recipes were saved by a newer SpektraLab. They are kept as they are; the app's own are shown.")
            readOnlyWhy = problem ?? ""
            return
        }
        guard let top, let list = top["recipes"] as? [Any], top["version"] is Int else {
            // Not this format at all: a copy is kept aside, and the next change writes the list over it. Where no copy
            // could be made (a full disk, a folder that cannot be written), nothing is written over it either.
            if KeptFileAside.setAside(url, error: CocoaError(.fileReadCorruptFile)) == nil, Self.brokenRule != "overwrites-unkept" {
                writable = false
            }
            problem = L("The print recipes could not be read, so the app's own are shown. The file has not been changed.")
            readOnlyWhy = problem ?? ""
            return
        }
        raw = top
        raw["recipes"] = nil
        if let l = top["last"], let bytes = try? JSONSerialization.data(withJSONObject: l) {
            last = try? JSONDecoder().decode(PrintLayout.self, from: bytes)
        }
        var read: [PrintRecipe] = [], kept: [Entry] = [], seen = Set<UUID>()
        for (i, item) in list.enumerated() {
            let object = item as? [String: Any]
            let name = object?["name"] as? String
            if let v = object?["layout_version"] as? Int, v > Self.layoutVersion, Self.brokenRule != "reads-newer" {
                held.append(HeldPrintRecipe(id: i, name: name, why: .newer(version: v)))
                kept.append(.held(item))
                continue
            }
            guard let object, let id = (object["id"] as? String).flatMap(UUID.init(uuidString:)), seen.insert(id).inserted,
                  let clean = name.flatMap(PrintRecipe.cleanName), let layout = object["layout"] as? [String: Any],
                  let bytes = try? JSONSerialization.data(withJSONObject: layout),
                  let decoded = try? JSONDecoder().decode(PrintLayout.self, from: bytes) else {
                if Self.brokenRule == "drops-held" { continue }
                held.append(HeldPrintRecipe(id: i, name: name, why: .unreadable))
                kept.append(.held(item))
                continue
            }
            read.append(PrintRecipe(id: id, name: clean, layout: decoded))
            kept.append(.recipe(id, object))
        }
        recipes = read
        entries = kept
    }

    var canWrite: Bool { writable }
    func clearProblem() { problem = nil }
    func recipe(_ id: PrintRecipe.ID) -> PrintRecipe? { recipes.first { $0.id == id } }

    /// The recipe whose layout is exactly `layout`, the one with `id` first: the chip the page lights.
    func saved(as layout: PrintLayout, id: PrintRecipe.ID? = nil) -> PrintRecipe? {
        let l = layout.held
        if let id, let r = recipe(id), r.layout.held == l { return r }
        return recipes.first { $0.layout.held == l }
    }

    /// A name taken by a recipe offered or held, `id` aside.
    private func taken(_ name: String, except id: UUID? = nil) -> Bool {
        recipes.contains { $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
            || held.contains { $0.name.map { $0.localizedCaseInsensitiveCompare(name) == .orderedSame } ?? false }
    }

    /// "Name", or "Name 2", "Name 3" where it is taken.
    private func free(_ name: String, except id: UUID? = nil) -> String {
        guard taken(name, except: id) else { return name }
        for n in 2...999 {
            let candidate = String(name.prefix(ExportRecipe.longestTitle - 4)) + " \(n)"
            if !taken(candidate, except: id) { return candidate }
        }
        return name
    }

    /// `layout` saved under `name` at the end of the list; nil where it was not (no name, or the file cannot be written).
    @discardableResult func add(_ layout: PrintLayout, named name: String) -> PrintRecipe? {
        guard let clean = PrintRecipe.cleanName(name) else { return nil }
        let recipe = PrintRecipe(name: free(clean), layout: layout.held)
        return commit(recipes + [recipe]) ? recipe : nil
    }

    /// A recipe's layout replaced by `layout`; its name and its place stay.
    @discardableResult func update(_ id: PrintRecipe.ID, with layout: PrintLayout) -> Bool {
        guard let i = recipes.firstIndex(where: { $0.id == id }) else { return false }
        var next = recipes
        next[i].layout = layout.held
        guard next != recipes else { return true }
        return commit(next)
    }

    @discardableResult func rename(_ id: PrintRecipe.ID, to name: String) -> Bool {
        guard let clean = PrintRecipe.cleanName(name), let i = recipes.firstIndex(where: { $0.id == id }) else { return false }
        var next = recipes
        next[i].name = free(clean, except: id)
        guard next != recipes else { return true }
        return commit(next)
    }

    /// Never the last one: the row always has a chip.
    var canRemove: Bool { recipes.count > 1 }
    @discardableResult func remove(_ id: PrintRecipe.ID) -> Bool {
        guard canRemove, let i = recipes.firstIndex(where: { $0.id == id }) else { return false }
        var next = recipes
        next.remove(at: i)
        return commit(next)
    }

    /// The layout an export was made with, for the page to open with next time.
    func remember(_ layout: PrintLayout) {
        guard layout.held != last else { return }
        let before = last
        last = layout.held
        if !commit(recipes) { last = before }
    }

    /// `next` written: each recipe over what was read of it, every held entry exactly as read, in its place; `last`
    /// beside them. Atomic: a write that fails leaves the file and the store as they were.
    private func commit(_ next: [PrintRecipe]) -> Bool {
        guard writable else {
            problem = readOnlyWhy
            return false
        }
        do {
            let coder = JSONEncoder()
            func object<T: Encodable>(_ v: T) throws -> Any { try JSONSerialization.jsonObject(with: coder.encode(v)) }
            var old: [String: [String: Any]] = [:]
            for case .recipe(let id, let o) in entries { old[id.uuidString] = o }
            var fresh: [(UUID, [String: Any])] = try next.map { r in
                var o = try object(r) as? [String: Any] ?? [:]
                o["layout_version"] = Self.layoutVersion
                return (r.id, Self.brokenRule == "drops-unknown" ? o : Self.merge(old[r.id.uuidString] ?? [:], o))
            }
            // The held entries keep their places among the recipes'.
            var written: [Entry] = []
            for e in entries {
                switch e {
                case .held: written.append(e)
                case .recipe: if !fresh.isEmpty { let (id, o) = fresh.removeFirst(); written.append(.recipe(id, o)) }
                }
            }
            written += fresh.map { .recipe($0.0, $0.1) }
            var top = raw
            top["version"] = Self.version
            top["recipes"] = written.map { e -> Any in
                switch e {
                case .recipe(_, let o): o
                case .held(let item): item
                }
            }
            if let last { top["last"] = try object(last) }
            if let url {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONSerialization.data(withJSONObject: top, options: [.sortedKeys, .prettyPrinted]).write(to: url, options: .atomic)
            }
            entries = written
            recipes = next
            problem = nil
            return true
        } catch {
            problem = L("The print recipe could not be saved: \(error.localizedDescription)")
            return false
        }
    }

    /// A self-test's broken rule (`tools/print_layout_selftest.swift --self-test`); nil in the app, which never sets it.
    nonisolated(unsafe) static var brokenRule: String?

    private static func merge(_ old: [String: Any], _ new: [String: Any]) -> [String: Any] {
        var out = old
        for (key, value) in new {
            if let a = old[key] as? [String: Any], let b = value as? [String: Any] { out[key] = merge(a, b) } else { out[key] = value }
        }
        return out
    }
}
