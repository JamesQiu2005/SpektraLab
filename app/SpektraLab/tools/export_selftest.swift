//  export_selftest.swift — the export's own arithmetic and its saved recipes, checked on this Mac.
//
//      tools/selftest.sh                # with the scheduler's checks
//      tools/selftest.sh --self-test    # the checks' own check: each broken rule must be caught
//
//  Two things an export gets wrong quietly, with no engine and no page needed to show it:
//
//  - **the recipes** (`Model/ExportRecipe.swift`, `Services/ExportRecipeStore.swift`): the four
//    containers and the four colour spaces, a recipe's name, what an older build's kept recipe reads
//    as, and the store's file — written whole, read back the same, never fatal when it cannot be read;
//  - **the plan** (`Engine/ExportPlan.swift`): how large the original is decoded for the size a recipe
//    names, what the file's pixels then are, and what the engine is told of the film's size when the
//    host has made the cut. A file a few pixels off its label, or a cropped frame developed as though
//    it filled the whole film, would be a picture nobody asked for.
//
//  - **the file** (`Engine/ExportWriter.swift`): every container in every colour space, written by
//    ImageIO on this Mac and read back — its kind, its pixels, its depth, the profile it carries, the
//    camera's metadata it brought along and the orientation it left behind. PNG and TIFF keep every
//    value they are handed, and are held to that.
//
//  Compiled with those sources and `Geometry.swift` alone: no engine, no UIKit.
//
//  AGENTS.md: a check that cannot fire is not a check. `--self-test` runs the same checks against a
//  rule broken on purpose, one at a time, and requires each run to fail.

import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct Checker {
    var passed = 0
    var failed = 0
    var quiet = false
    mutating func expect(_ ok: Bool, _ what: @autoclosure () -> String) {
        if ok { passed += 1 } else {
            failed += 1
            if !quiet { print("  FAILED: \(what())") }
        }
    }
}

/// What is wrong with a list of recipes as a store may hold it; empty when nothing is.
func faults(of recipes: [ExportRecipe]) -> [String] {
    var out: [String] = []
    if recipes.isEmpty { out.append("no recipe at all") }
    if Set(recipes.map(\.id)).count != recipes.count { out.append("two recipes with one id") }
    for r in recipes {
        if r.size == .preview { out.append("\(r.name): the preview size kept as a recipe's") }
        if !(1...100).contains(r.quality) { out.append("\(r.name): quality \(r.quality)") }
        if let t = r.title {
            if t.isEmpty || t != t.trimmingCharacters(in: .whitespaces) || t.count > ExportRecipe.longestTitle || t.contains("\n") {
                out.append("\"\(t)\": not a name a chip holds")
            }
        }
    }
    let named = recipes.compactMap(\.title)
    if Set(named).count != named.count { out.append("two recipes saved under one name") }
    return out
}

/// A name as the words a chip may show of it (`ExportRecipe.words`), held to what the recipes' row
/// needs of them: joined they are the name, none is a part of a word, and a mark between two words
/// is never left at a chip's edge by itself. `words` is the rule under test, so a broken one can be
/// put in its place.
func wordChecks(_ c: inout Checker, words: (String) -> [String]) {
    let built = ExportRecipe.Format.allCases.flatMap { f in ExportRecipe.Colour.allCases.map { ExportRecipe(format: f, colour: $0).name } }
    let names = built + ["＋ New", "Web", "Print lab", "Instagram  portrait", "小红书 竖图", "朋友圈九宫格", " led by a space", "ends with one ", "·", ""]
    for name in names {
        let w = words(name)
        c.expect(w.joined() == name, "\"\(name)\": its words, joined, are the name (\(w))")
        c.expect(w.allSatisfy { !$0.isEmpty }, "\"\(name)\": no word of it is empty")
        // A word ends where a space ends, or the name does: never inside a run of letters. Walked
        // only as far as the words lie inside the name: a rule that hands back an empty word, or
        // more than the name holds, has failed the two lines above.
        var end = name.startIndex
        for word in w.dropLast() {
            guard let next = name.index(end, offsetBy: word.count, limitedBy: name.endIndex), next > name.startIndex, next < name.endIndex else { break }
            end = next
            let before = name[name.index(before: end)], after = name[end]
            let latin = { (ch: Character) in ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-") }
            c.expect(!(latin(before) && latin(after)), "\"\(name)\": no word is cut (\(w))")
        }
        if name.contains(where: { $0.isLetter || $0.isNumber }) {
            c.expect(w.allSatisfy { $0.contains(where: { $0.isLetter || $0.isNumber }) }, "\"\(name)\": a mark is never a word by itself (\(w))")
        }
    }
    c.expect(words("JPEG · Display P3") == ["JPEG ", "· Display ", "P3"], "the mark between a format and its colour leads the colour")
    c.expect(words("TIFF 16-bit · ProPhoto") == ["TIFF ", "16-bit ", "· ProPhoto"], "\"16-bit\" is one word, and the chip that starts off the page can say \"TIFF 16-bit\"")
    c.expect(words("＋ New") == ["＋ New"], "the row's last chip is whole or not there")
    c.expect(words("Print lab") == ["Print ", "lab"] && words("Web") == ["Web"] && words("").isEmpty, "a saved name breaks at its spaces, and nowhere else")
}

/// The file's name (issue #111; 1.x's `NamingRule`): the parts on, in the chips' order, joined; never empty; never a
/// path; kept and read back as written, leniently.
func namingChecks(_ c: inout Checker) {
    typealias N = ExportRecipe.Naming
    let day = DateComponents(calendar: Calendar(identifier: .gregorian), timeZone: .current, year: 2026, month: 11, day: 3).date!
    let ctx = N.Context(originalName: "X-E5_0084", filmStock: "Pro_400H", printStock: "Crystal_Archive_Type_II", date: day)
    var n = N()
    c.expect(n.stem(ctx) == "X-E5_0084" && n.chosen == [.originalName], "a new recipe names a file by its original name alone")
    n.toggle(.originalName)
    c.expect(n.chosen == [.originalName], "the last part on stays on")
    c.expect(N.withStocks.stem(ctx) == "X-E5_0084_Pro_400H_Crystal_Archive_Type_II", "1.x's three: the original, the film, the paper")
    n = N.withStocks
    n.toggle(.date)
    c.expect(n.stem(ctx) == "X-E5_0084_Pro_400H_Crystal_Archive_Type_II_2026-11-03", "the date as 2026-11-03, after the paper")
    n.move(.date, before: .originalName)
    c.expect(n.chosen == [.date, .originalName, .filmStock, .printStock] && n.stem(ctx).hasPrefix("2026-11-03_X-E5"),
             "a chip dropped on the first takes its place, and the name follows the chips")
    n.shift(.date, by: 1)
    c.expect(n.order.prefix(2) == [.originalName, .date], "a chip moved one place later")
    n.separator = "-"
    c.expect(n.stem(ctx) == "X-E5_0084-2026-11-03-Pro_400H-Crystal_Archive_Type_II", "the separator joins the parts")
    var slide = ctx
    slide.printStock = ""
    c.expect(N.withStocks.stem(slide) == "X-E5_0084_Pro_400H", "a slide has no paper: no part, and no separator left behind")
    var nothing = N()
    nothing.toggle(.printStock); nothing.toggle(.originalName)
    c.expect(nothing.stem(slide) == "X-E5_0084", "every part on empty: the original name, never an empty one")
    var path = ctx
    path.filmStock = "a/b\\c:d"
    c.expect(!N.withStocks.stem(path).contains("/") && !N.withStocks.stem(path).contains(":") && !N.withStocks.stem(path).contains("\\"),
             "no path separator survives a stock's name")
    c.expect(N.token("Kodak Portra 400") == "Portra_400" && N.token("Fujifilm Pro 400H") == "Pro_400H"
             && N.token("Kodak Professional Portra Endura") == "Portra_Endura" && N.token("CineStill 800T") == "CineStill_800T",
             "a stock as a name carries it: no maker in front, underscores for spaces")
    var r = ExportRecipe(format: .jpeg, colour: .sRGB)
    r.naming = N.withStocks
    c.expect(r.fileName(ctx) == "X-E5_0084_Pro_400H_Crystal_Archive_Type_II.jpg", "the recipe's file name: the parts and the extension")
    r.size = .preview
    c.expect(r.fileName(ctx) == "X-E5_0084_Pro_400H_Crystal_Archive_Type_II_preview.jpg", "the preview's mark after the parts")
    // Kept and read back.
    let back = (try? JSONEncoder().encode(n)).flatMap { try? JSONDecoder().decode(N.self, from: $0) }
    c.expect(back == n, "a naming is written and read back the same")
    let odd = #"{"order":["date","dimensions","date"],"tokens":["counter"],"separator":"/"}"#
    let lenient = try? JSONDecoder().decode(N.self, from: Data(odd.utf8))
    c.expect(lenient?.order == [.date, .originalName, .filmStock, .printStock] && lenient?.chosen == [.originalName]
             && lenient?.separator == "", "a part this build does not know is dropped, none on is the original, a path separator is not one")
    var a = ExportRecipe(format: .jpeg, colour: .sRGB), b = a
    b.naming = N.withStocks
    c.expect(!a.sameSettings(as: b), "two recipes that name their files differently are different recipes")
    a.naming = N.withStocks
    c.expect(a.sameSettings(as: b), "and alike again when they name them alike")
}

@MainActor
func recipeChecks(_ c: inout Checker, scratch: URL) {
    // The owner's list, 2026-10-08: HEIF, JPG, PNG, TIFF; sRGB, Adobe RGB, Display P3, ProPhoto RGB.
    c.expect(Set(ExportRecipe.Format.allCases.map(\.fileExtension)) == ["jpg", "heic", "png", "tif"], "the four containers, by their extensions")
    c.expect(ExportRecipe.Colour.allCases.map(\.engineName) == ["sRGB", "Adobe RGB (1998)", "Display P3", "ProPhoto RGB"],
             "the four colour spaces, by the engine's own names for them, in the order they are offered")
    c.expect(ExportRecipe.Format.allCases.map(\.bitDepth) == [8, 8, 8, 16], "JPEG, HEIF and PNG are 8 bits a channel, TIFF 16")
    c.expect(ExportRecipe.Format.allCases.filter(\.takesQuality) == [.jpeg, .heif], "quality is JPEG's and HEIF's")
    for f in ExportRecipe.Format.allCases {
        for k in ExportRecipe.Colour.allCases {
            let r = ExportRecipe(format: f, colour: k)
            c.expect(r.name == f.title + " · " + k.rawValue && r.title == nil, "\(f.rawValue) in \(k.rawValue) is a recipe, named for what it makes")
            c.expect(r.mayBand == (k == .proPhoto && f != .tiff), "\(r.name): only ProPhoto in 8 bits is said to band")
        }
    }
    c.expect(ExportRecipe(format: .tiff, colour: .proPhoto).name == "TIFF 16-bit · ProPhoto", "a TIFF's name says its depth")
    c.expect(ExportRecipe(title: "Print lab", format: .tiff).name == "Print lab", "a saved name is the recipe's name")
    c.expect(faults(of: ExportRecipe.builtIn).isEmpty && ExportRecipe.builtIn.count == 5, "the app's own recipes: five, each with an id of its own")
    c.expect(ExportRecipe.builtIn.first.map { $0.format == .jpeg && $0.colour == .sRGB } == true, "the first is JPEG in sRGB, the file free writes")
    c.expect(Set(ExportRecipe.builtIn.map(\.format)) == Set(ExportRecipe.Format.allCases), "one of the app's own for each container")

    // A name as it is kept.
    c.expect(ExportRecipe.cleanTitle("  Web  ") == "Web" && ExportRecipe.cleanTitle(" \n ") == nil, "a name is trimmed, and nothing is no name")
    c.expect(ExportRecipe.cleanTitle(String(repeating: "x", count: 60))?.count == ExportRecipe.longestTitle, "a name no longer than a chip holds")
    c.expect(ExportRecipe.cleanTitle("two\nlines") == "two lines", "a name is one line")

    // A name as the words a chip shows of it while it is partly off the page.
    wordChecks(&c, words: ExportRecipe.words(of:))

    // The same file, whatever it is called.
    var a = ExportRecipe(format: .png, colour: .sRGB), b = ExportRecipe(title: "Other", format: .png, colour: .sRGB)
    b.quality = 60
    c.expect(a.sameSettings(as: b), "a PNG has no quality to differ by, nor does a name change what is made")
    a.format = .jpeg; b.format = .jpeg
    c.expect(!a.sameSettings(as: b), "two JPEGs of different quality are different files")
    b.quality = a.quality; b.destination = .share
    c.expect(!a.sameSettings(as: b), "the same file to another place is another recipe")

    // What an older build kept (`AppSettings.recipe`, before a recipe had an id or a name).
    let old = #"{"format":"TIFF","size":{"longEdge":{"_0":2048}},"colour":"ProPhoto","quality":90,"destination":"Files"}"#
    let read = try? JSONDecoder().decode(ExportRecipe.self, from: Data(old.utf8))
    c.expect(read?.format == .tiff && read?.size == .longEdge(2048) && read?.colour == .proPhoto && read?.quality == 90
             && read?.destination == .files && read?.title == nil, "a recipe kept by a build before recipes had names reads as it was")
    c.expect(read?.naming.chosen == [.originalName] && read?.naming.separator == "_",
             "a recipe kept before naming came back (issue #111) names its files as it always did: the original name alone")
    namingChecks(&c)
    // A window's recipe for the Photos library, which this app does not have: it saves to Files.
    let photos = #"{"format":"HEIF","colour":"Display P3","quality":80,"destination":"Photos"}"#
    let toFiles = try? JSONDecoder().decode(ExportRecipe.self, from: Data(photos.utf8))
    c.expect(toFiles?.destination == .files && toFiles?.format == .heif && toFiles?.quality == 80,
             "a recipe kept for Photos saves to Files, and keeps the rest")
    c.expect(ExportRecipe().destination == .files && ExportRecipe.Destination.allCases == [.files, .share],
             "a new recipe saves to Files; Files and Share are the places offered")
    let odd = #"{"format":"WEBP","colour":"Rec. 2020","quality":400,"title":"   "}"#
    let lenient = try? JSONDecoder().decode(ExportRecipe.self, from: Data(odd.utf8))
    c.expect(lenient?.format == .jpeg && lenient?.colour == .displayP3 && lenient?.quality == 100 && lenient?.title == nil,
             "a value this build does not know takes the default, and does not lose the rest")
    for r in ExportRecipe.builtIn + [ExportRecipe(title: "Mine", format: .heif, size: .full, colour: .adobeRGB, quality: 80, destination: .share)] {
        let back = (try? JSONEncoder().encode(r)).flatMap { try? JSONDecoder().decode(ExportRecipe.self, from: $0) }
        c.expect(back == r, "\(r.name) is written and read back the same")
    }

    // The store.
    let file = scratch.appendingPathComponent("recipes-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: file) }
    let store = ExportRecipeStore(url: file)
    c.expect(store.recipes == ExportRecipe.builtIn && store.problem == nil, "a store with no file has the app's own recipes")
    c.expect(!FileManager.default.fileExists(atPath: file.path), "and writes nothing until something is saved")
    var mine = ExportRecipe(format: .heif, size: .preview, colour: .adobeRGB, quality: 85, destination: .files)
    let saved = store.add(mine, named: "  Web  ")
    c.expect(saved.title == "Web" && saved.id != mine.id && store.recipes.last == saved && store.recipes.count == 6, "a recipe is saved under its name, at the end, with an id of its own")
    c.expect(saved.size != .preview, "the preview size is a frame's state and is not saved in a recipe")
    c.expect(store.add(mine, named: "Web").title == "Web 2" && store.add(mine, named: "Web").title == "Web 3", "a name already taken gets a number")
    c.expect(store.add(mine, named: "").title == nil, "saved with no name, a recipe is named for what it makes")
    c.expect(faults(of: store.recipes).isEmpty, "the list holds: \(faults(of: store.recipes))")
    mine.size = .longEdge(2048)
    c.expect(store.saved(as: mine) == nil, "settings no recipe has light no chip")
    mine.size = saved.size
    c.expect(store.saved(as: mine)?.id == saved.id, "settings a recipe has light its chip")
    var changed = saved
    changed.format = .tiff; changed.colour = .proPhoto; changed.title = "ignored"; changed.id = UUID()
    store.update(saved.id, with: changed)
    c.expect(store.recipe(saved.id)?.format == .tiff && store.recipe(saved.id)?.title == "Web" && store.recipes[5].id == saved.id,
             "an update changes what a recipe makes, and neither its name nor its place")
    store.rename(saved.id, to: "Web 2")
    c.expect(store.recipe(saved.id)?.title == "Web 2 2" || store.recipe(saved.id)?.title == "Web 4", "a rename onto a taken name gets a number too")
    store.rename(saved.id, to: "Lab")
    store.rename(saved.id, to: "Lab")
    c.expect(store.recipe(saved.id)?.title == "Lab", "a rename to its own name leaves it")
    store.rename(saved.id, to: " ")
    c.expect(store.recipe(saved.id)?.title == nil && store.recipe(saved.id)?.name == "TIFF 16-bit · ProPhoto", "a name emptied gives the recipe back the name of what it makes")
    c.expect(faults(of: store.recipes).isEmpty, "the list still holds: \(faults(of: store.recipes))")

    // Its file.
    let again = ExportRecipeStore(url: file)
    c.expect(again.recipes == store.recipes && again.problem == nil, "the file is read back as it was written")
    c.expect(store.remove(saved.id) && store.recipe(saved.id) == nil, "a recipe is removed")
    for r in store.recipes.dropLast() { store.remove(r.id) }
    c.expect(store.recipes.count == 1 && !store.canRemove && !store.remove(store.recipes[0].id) && store.recipes.count == 1,
             "the last recipe is never removed")
    c.expect(ExportRecipeStore(url: file).recipes == store.recipes, "and the file says the same")

    try? Data("{ not json".utf8).write(to: file)
    let broken = ExportRecipeStore(url: file)
    c.expect(broken.recipes == ExportRecipe.builtIn && broken.problem != nil, "a file that cannot be read leaves the app's own recipes, and says so")
    c.expect((try? String(contentsOf: file, encoding: .utf8)) == "{ not json", "and the file is left as it was found")
    try? Data("[]".utf8).write(to: file)
    c.expect(ExportRecipeStore(url: file).recipes == ExportRecipe.builtIn, "a file with no recipe in it is not a sheet with nothing to choose")
    let twice = #"[{"id":"5B1D0001-0000-4000-8000-53504B524543","format":"PNG"},{"id":"5B1D0001-0000-4000-8000-53504B524543","format":"TIFF"},{"format":"HEIF","size":{"preview":{}}}]"#
    try? Data(twice.utf8).write(to: file)
    let cleaned = ExportRecipeStore(url: file)
    c.expect(cleaned.recipes.count == 2 && cleaned.recipes[0].format == .png && faults(of: cleaned.recipes).isEmpty,
             "a file edited by hand: one chip an id, and no preview size: \(faults(of: cleaned.recipes))")
    c.expect(ExportRecipeStore(url: nil).recipes == ExportRecipe.builtIn, "a store that keeps nothing has the app's own")

    // 2026-10-20: a list kept from before, the app's own at the 12 MP they began at, moves to Full once;
    // a recipe the user named keeps its size, and a built-in set to 12 MP afterwards stays there.
    let suite = "spk.export-selftest.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    var kept = ExportRecipe.builtIn.map { r -> ExportRecipe in var r = r; r.size = .megapixels(12); return r }
    kept.append(ExportRecipe(title: "Post", format: .jpeg, size: .megapixels(12), colour: .sRGB, quality: 90, destination: .share))
    try? JSONEncoder().encode(kept).write(to: file)
    let moved = ExportRecipeStore(url: file, defaults: defaults)
    c.expect(moved.recipes.dropLast().allSatisfy { $0.size == .full } && moved.recipes.last?.size == .megapixels(12),
             "the app's own recipes kept at 12 MP move to Full; the user's own keeps 12 MP")
    c.expect(ExportRecipeStore(url: file).recipes == moved.recipes, "and the file says so")
    moved.update(ExportRecipe.builtIn[0].id, with: { var r = ExportRecipe.builtIn[0]; r.size = .megapixels(12); return r }())
    c.expect(ExportRecipeStore(url: file, defaults: defaults).recipe(ExportRecipe.builtIn[0].id)?.size == .megapixels(12),
             "once only: a built-in set to 12 MP afterwards stays at 12 MP")
    recipeKeepingChecks(&c, scratch: scratch)
}

/// 2026-11-25: the store keeps what a later SpektraLab wrote, as every store of 2.5.0 does (`PresetStore`): a field this
/// build does not know, a size or a format it cannot read, an entry that is not a recipe at all — each written back
/// exactly as read when something else in the list is saved, and replaced only where the person changes that field.
/// And a list with nothing unknown in it is written in the very bytes it always was (2.4.2's: `persisted_check`).
@MainActor
func recipeKeepingChecks(_ c: inout Checker, scratch: URL) {
    let file = scratch.appendingPathComponent("recipes-later-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: file) }
    func list() -> [Any] {
        (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [Any] ?? []
    }
    func object(_ id: String) -> [String: Any]? {
        list().compactMap { $0 as? [String: Any] }.first { ($0["id"] as? String) == id }
    }
    let a = "5B1D0001-0000-4000-8000-0000000000A1", b = "5B1D0001-0000-4000-8000-0000000000B2"
    let later = """
    [{"id":"\(a)","title":"Poster","format":"WEBP","size":{"poster":{"_0":{"sheet":"A0"}}},"colour":"sRGB","quality":90,\
    "destination":"Files","sharpen":{"amount":2}},\
    "a later entry that is not a recipe",\
    {"id":"\(b)","title":"Web","format":"JPEG","size":{"longEdge":{"_0":2048}},"colour":"sRGB","quality":85,"destination":"Files"}]
    """
    try? Data(later.utf8).write(to: file)
    let store = ExportRecipeStore(url: file)
    c.expect(store.problem == nil && store.recipes.count == 2, "a later build's list is read: its two recipes (\(store.recipes.count))")
    store.rename(UUID(uuidString: b)!, to: "Web small")
    let poster = object(a)
    c.expect(poster?["sharpen"] as? [String: Int] == ["amount": 2], "a field this build does not know is written back as read")
    c.expect((poster?["size"] as? [String: Any]).map { Array($0.keys) } == ["poster"],
             "a size this build cannot read is written back as read, never as this build's fallback (\(poster?["size"] ?? "none"))")
    c.expect(poster?["format"] as? String == "WEBP", "a format this build cannot read is written back as read")
    c.expect(list().count == 3 && list()[1] as? String == "a later entry that is not a recipe",
             "an entry that is not a recipe keeps its place in the list")
    c.expect(object(b)?["title"] as? String == "Web small", "and the change asked for is written")
    guard var posterNow = store.recipe(UUID(uuidString: a)!) else {
        c.expect(false, "the later build's Poster recipe is in the list")
        return
    }
    posterNow.size = .longEdge(4096)
    store.update(UUID(uuidString: a)!, with: posterNow)
    let changed = object(a)
    c.expect((changed?["size"] as? [String: Any]).map { Array($0.keys) } == ["longEdge"],
             "a size the person changes is theirs: one size, the new one (\(changed?["size"] ?? "none"))")
    c.expect(changed?["sharpen"] as? [String: Int] == ["amount": 2] && changed?["format"] as? String == "WEBP",
             "and what this build does not know stays beside it")
    c.expect(ExportRecipeStore(url: file).recipes.map(\.id) == store.recipes.map(\.id), "the file still reads as the same list")

    // A list with nothing unknown: the bytes are the ones this store has always written.
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    var kept = ExportRecipe.builtIn
    kept.append(ExportRecipe(title: "Post", format: .heif, size: .longEdge(2048), colour: .displayP3, quality: 80, destination: .share))
    try? encoder.encode(kept).write(to: file)
    let plain = ExportRecipeStore(url: file)
    plain.rename(kept.last!.id, to: "Post 2")
    plain.rename(kept.last!.id, to: "Post")
    c.expect((try? Data(contentsOf: file)) == (try? encoder.encode(kept)),
             "a 2.4.2 list saved again is the same bytes")
    plain.add(ExportRecipe(format: .png, size: .full, colour: .sRGB, quality: 100, destination: .files), named: "Lab")
    c.expect((try? Data(contentsOf: file)) == (try? encoder.encode(plain.recipes)), "and a recipe added is written as before")
}

// MARK: - the plan

/// The plan under test, so a broken one can be put in its place.
struct PlanRules {
    var name = "the app's"
    var make: (ExportPlan.Ask, (PixelSize) -> PixelSize?) -> ExportPlan = { ExportPlan.make($0, canvas: $1) }

    static let broken: [PlanRules] = [
        PlanRules(name: "the film's size left as the uncut frame's under the host's cut") { ask, canvas in
            var p = ExportPlan.make(ask, canvas: canvas); p.filmFormatMM = nil; return p
        },
        PlanRules(name: "the size worked out on the uncut picture") { ask, canvas in
            var whole = ask; whole.photo = .default
            let wrong = ExportPlan.make(whole, canvas: canvas)
            var p = ExportPlan.make(ask, canvas: canvas)
            guard ask.film == nil, !ask.photo.isIdentity else { return p }
            (p.decodeLongEdge, p.decoded) = (wrong.decodeLongEdge, wrong.decoded)
            let cut = HostCut.map(ask.photo, imageSize: CGSize(width: wrong.decoded.width, height: wrong.decoded.height)).size
            p.frame = PixelSize(width: Int(cut.width), height: Int(cut.height))
            (p.engineCanvas, p.output) = (p.frame, p.frame)
            return p
        },
        PlanRules(name: "the device's cap ignored") { ask, canvas in
            var free = ask; free.capMegapixels = 0
            return ExportPlan.make(free, canvas: canvas)
        },
        PlanRules(name: "a decode larger than the picture") { ask, canvas in
            var p = ExportPlan.make(ask, canvas: canvas)
            if case .megapixels(let mp) = ask.size, mp > ask.source.megapixels {
                p.decodeLongEdge = ask.source.longEdge * 2
                p.decoded = PixelSize(width: ask.source.width * 2, height: ask.source.height * 2)
            }
            return p
        },
        PlanRules(name: "the film's half turn forgotten") { ask, canvas in
            var p = ExportPlan.make(ask, canvas: canvas); p.turnsAfter = 0; p.engineCanvas = p.output; return p
        },
        PlanRules(name: "a cut too small for the engine's film sent to it all the same") { ask, canvas in
            var p = ExportPlan.make(ask, canvas: canvas)
            if p.engineCuts { p.engineCuts = false; p.cut = ask.photo; p.filmFormatMM = 1 }
            return p
        },
        PlanRules(name: "a phone's own 12 MP photo resampled to twelve million pixels") { ask, canvas in
            var p = ExportPlan.make(ask, canvas: canvas)
            if case .megapixels(let mp) = ask.size, ask.source.megapixels > mp, ask.source.megapixels <= mp * ExportPlan.nominalSlack {
                p.decoded = ask.source.scaled(toMegapixels: mp); p.decodeLongEdge = p.decoded.longEdge
                (p.frame, p.engineCanvas, p.output) = (p.decoded, p.decoded, p.decoded)
            }
            return p
        },
        PlanRules(name: "a 48 MP photo at 12 MP by a scale of 0.496, not every second pixel") { ask, canvas in
            var p = ExportPlan.make(ask, canvas: canvas)
            if case .megapixels(let mp) = ask.size, ask.film == nil, ask.photo.isIdentity, ask.source.megapixels > mp * 3.9 {
                p.decoded = ask.source.scaled(toMegapixels: mp); p.decodeLongEdge = p.decoded.longEdge
                (p.frame, p.engineCanvas, p.output) = (p.decoded, p.decoded, p.decoded)
            }
            return p
        },
        PlanRules(name: "the film laid round the whole picture, not round its framing") { ask, canvas in
            var p = ExportPlan.make(ask, canvas: canvas)
            if let film = ask.film, let whole = canvas(p.decoded) {
                p.output = whole
                p.engineCanvas = film.hostTurns % 2 == 0 ? whole : PixelSize(width: whole.height, height: whole.width)
            }
            return p
        },
    ]
}

/// A film that adds a fifth to the width and two fifths to the height of its
/// framing: nothing like a real one, and enough to tell a canvas from a frame.
func toyCanvas(_ framing: PixelSize) -> PixelSize? {
    PixelSize(width: Int((Double(framing.width) * 1.2).rounded()), height: Int((Double(framing.height) * 1.4).rounded()))
}

func planChecks(_ c: inout Checker, _ rules: PlanRules) {
    let phone48 = PixelSize(width: 8064, height: 6048), phone12 = PixelSize(width: 4032, height: 3024)
    func ask(_ source: PixelSize, _ size: ExportRecipe.Size, photo: Geometry = .default, film: ExportPlan.Ask.Film? = nil,
             mm: Double = 36, cap: Double = 48) -> ExportPlan.Ask {
        ExportPlan.Ask(source: source, photo: photo, film: film, filmFormatMM: mm, size: size, capMegapixels: cap)
    }
    func plan(_ a: ExportPlan.Ask) -> ExportPlan { rules.make(a, toyCanvas) }
    func cropped(_ x: Double, _ y: Double, _ w: Double, _ h: Double, turns: Int = 0, angle: Double = 0) -> Geometry {
        var g = Geometry()
        g.crop = CropRect(x: x, y: y, width: w, height: h)
        g.quarterTurns = turns
        g.angle = angle
        return g
    }
    /// What every plan holds to, whatever was asked.
    func holds(_ a: ExportPlan.Ask, _ p: ExportPlan, _ what: String) {
        c.expect(p.decoded.longEdge <= a.source.longEdge && p.decoded.megapixels <= a.source.megapixels + 1e-9,
                 "\(what): nothing is decoded larger than the picture (\(p.decoded.text) of \(a.source.text))")
        c.expect((p.decodeLongEdge ?? a.source.longEdge) == p.decoded.longEdge, "\(what): the decode is the long edge asked of the decoder")
        c.expect(abs(p.decoded.aspect - a.source.aspect) < 0.002, "\(what): the decode has the picture's shape")
        let whole = CGSize(width: p.decoded.width, height: p.decoded.height)
        if let cut = p.cut {
            let made = HostCut.map(cut, imageSize: whole).size
            c.expect(Int(made.width) == p.frame.width && Int(made.height) == p.frame.height, "\(what): the frame handed over is the host's cut of the decode")
            c.expect(!p.engineCuts, "\(what): one of the two cuts, not both")
        } else {
            c.expect(p.frame == p.decoded, "\(what): with no cut by the host the engine is handed the decode whole")
        }
        if a.film == nil {
            c.expect(p.engineCanvas == p.output && p.turnsAfter == 0, "\(what): a frame with no film is not turned by the host")
            // The same micrometres a pixel as the uncut frame at this size.
            let pitch = (p.filmFormatMM ?? a.filmFormatMM) / Double(p.frame.longEdge), uncut = a.filmFormatMM / Double(p.decoded.longEdge)
            c.expect(abs(pitch / uncut - 1) < 1e-9, "\(what): the film keeps its size under the cut (\(pitch * 1000) µm a pixel, \(uncut * 1000) uncut)")
            c.expect(ExportPlan.filmFormatRange.contains(p.filmFormatMM ?? a.filmFormatMM), "\(what): a film size the engine takes")
            let out = a.photo.outputSize(for: whole)
            c.expect(abs(Double(p.output.width) - out.width) <= 1 && abs(Double(p.output.height) - out.height) <= 1,
                     "\(what): the file is the picture as it is cut (\(p.output.text), the cut \(Int(out.width)) x \(Int(out.height)))")
        } else if let film = a.film {
            let framing = HostCut.map(film.framing, imageSize: whole).size
            let canvas = toyCanvas(PixelSize(width: Int(framing.width), height: Int(framing.height)))
            c.expect(p.output == canvas, "\(what): the file is the film round the framing")
            c.expect(p.cut == film.hostCut && p.filmFormatMM == nil && !p.engineCuts, "\(what): under a film edge the cut is the gate, and the gate's millimetres decide")
            let turned = film.hostTurns % 2 == 0 ? p.output : PixelSize(width: p.output.height, height: p.output.width)
            c.expect(p.engineCanvas == turned && p.turnsAfter == ((film.hostTurns % 4) + 4) % 4, "\(what): the engine makes the film turned back, and the host turns it forward")
        }
        c.expect(!ExportPlan.exceeds(max(p.decoded.megapixels, p.engineCanvas.megapixels), a.capMegapixels),
                 "\(what): nothing over this device's cap (\(p.decoded.megapixels) MP decoded, \(p.engineCanvas.megapixels) rendered, cap \(a.capMegapixels))")
        switch a.size {
        case .megapixels(let mp):
            c.expect(p.output.megapixels <= mp * ExportPlan.nominalSlack + 0.01, "\(what): no more than the size named (\(p.output.megapixels) MP for \(mp))")
        case .longEdge(let edge):
            c.expect(p.output.longEdge <= edge + 1, "\(what): no longer than the edge named (\(p.output.longEdge) for \(edge))")
        case .shortEdge(let edge):
            c.expect(min(p.output.width, p.output.height) <= edge + 1, "\(what): no longer than the short edge named (\(p.output) for \(edge))")
        case .full, .preview, .print: break
        }
    }

    // A host's own photos, whole.
    var a = ask(phone48, .megapixels(12))
    var p = plan(a)
    holds(a, p, "48 MP at 12 MP")
    c.expect(p.decodeLongEdge == 4032 && p.output == PixelSize(width: 4032, height: 3024) && p.cut == nil && p.filmFormatMM == nil && !p.isCapped,
             "a phone's 48 MP photo at 12 MP is every second pixel of it — its camera's own 12 MP — and cut by nobody, got \(p.decodeLongEdge.map(String.init) ?? "whole") \(p.output.text)")
    // A short edge (2026-10-20): the picture's short side at the pixels named, never more than it has.
    a = ask(phone48, .shortEdge(1080)); p = plan(a)
    holds(a, p, "48 MP at a short edge of 1,080")
    c.expect(min(p.output.width, p.output.height) <= 1080 && min(p.output.width, p.output.height) >= 1070 && !p.isCapped,
             "a short edge of 1,080 makes a file 1,080 px on its short side, near enough to be even: \(p.output.text)")
    a = ask(phone48, .shortEdge(99_999)); p = plan(a)
    c.expect(p.output == phone48 && p.decodeLongEdge == nil, "a short edge past the original's is the original, never larger: \(p.output.text)")
    a = ask(phone48, .longEdge(99_999)); p = plan(a)
    c.expect(p.output == phone48 && p.decodeLongEdge == nil, "so is a long edge past it: \(p.output.text)")
    // A 12 MP ceiling holds an edge past it (`ExportPlan.Ask.capMegapixels`).
    a = ask(phone48, .longEdge(8000), cap: 12); p = plan(a)
    c.expect(p.output.megapixels <= 12 * ExportPlan.nominalSlack && p.isCapped, "an edge past a 12 MP ceiling is held to it, and says so: \(p.output.text)")
    a = ask(PixelSize(width: 9504, height: 6336), .full, cap: 120); p = plan(a)
    c.expect(p.output == PixelSize(width: 9504, height: 6336) && !p.isCapped, "a 61 MP original goes out whole under the memory's ceiling: \(p.output.text)")
    a = ask(phone48, .megapixels(24)); p = plan(a)
    holds(a, p, "48 MP at 24 MP")
    c.expect(p.decodeLongEdge.map { $0 % 8 == 0 } ?? false && p.decoded.width % 2 == 0 && p.decoded.height % 2 == 0 && abs(p.output.megapixels - 24) < 0.2,
             "a size with no whole division is decoded where both sides are whole, even pixels: \(p.decoded.text)")
    a = ask(phone12, .megapixels(12)); p = plan(a)
    holds(a, p, "12 MP at 12 MP")
    c.expect(p.decodeLongEdge == nil && p.output == phone12, "a phone's own 12 MP photo is its own size at 12 MP, not resampled to twelve million pixels")
    a = ask(phone48, .full); p = plan(a)
    holds(a, p, "48 MP at full size")
    c.expect(p.decodeLongEdge == nil && p.output == phone48 && !p.isCapped, "a phone's own 48 MP photo at full size is every pixel of it, under a 48 MP cap")
    a = ask(phone12, .megapixels(48)); p = plan(a)
    holds(a, p, "12 MP at 48 MP")
    c.expect(p.output == phone12 && p.decodeLongEdge == nil, "a size larger than the picture is the picture's own: nothing is enlarged")
    a = ask(phone48, .longEdge(2048)); p = plan(a)
    holds(a, p, "48 MP at 2,048 px")
    c.expect(p.output == PixelSize(width: 2048, height: 1536), "a long edge is the file's long edge, got \(p.output.text)")
    a = ask(PixelSize(width: 11648, height: 8736), .full); p = plan(a)
    holds(a, p, "a 102 MP file at full size")
    c.expect(p.isCapped && abs(p.output.megapixels - 48) < 0.2, "a file past this device's cap is decoded at the cap, and says so (\(p.output.megapixels) MP)")
    a = ask(PixelSize(width: 11648, height: 8736), .megapixels(12)); p = plan(a)
    holds(a, p, "a 102 MP file at 12 MP")
    c.expect(!p.isCapped && abs(p.output.megapixels - 12) < 0.1, "at a size under the cap the cap is not what set it")
    a = ask(PixelSize(width: 2400, height: 1800), .preview); p = plan(a)
    holds(a, p, "the preview copy")
    c.expect(p.decodeLongEdge == 2400 && p.output == PixelSize(width: 2400, height: 1800), "an original that is away goes out at its preview copy's size, asked of the decoder as that")

    // A photo's own crop: cut by the host, the film's size following the cut.
    let half = cropped(0.25, 0, 0.5, 1)
    a = ask(phone48, .full, photo: half); p = plan(a)
    holds(a, p, "half of a 48 MP frame at full size")
    c.expect(p.cut == half && p.frame == PixelSize(width: 4032, height: 6048) && !p.engineCuts, "a crop is the host's cut, so the export can band")
    c.expect(p.filmFormatMM.map { abs($0 - 27) < 1e-9 } ?? false, "half the width of a 36 mm frame, upright, is 27 mm of film on its long edge, got \(p.filmFormatMM ?? 0)")
    a = ask(phone48, .megapixels(12), photo: half); p = plan(a)
    holds(a, p, "half of a 48 MP frame at 12 MP")
    c.expect(abs(p.output.megapixels - 12) < 0.05 && p.decoded.megapixels > 23, "12 MP of a cropped frame is 12 MP of the crop, decoded as large as that takes (\(p.output.text) from \(p.decoded.text))")
    a = ask(phone48, .longEdge(2048), photo: half); p = plan(a)
    holds(a, p, "half of a 48 MP frame at 2,048 px")
    c.expect(abs(p.output.longEdge - 2048) <= 1, "a long edge is the cut's long edge, got \(p.output.text)")
    a = ask(phone48, .full, photo: cropped(0, 0, 1, 1, turns: 1)); p = plan(a)
    holds(a, p, "a frame turned a quarter")
    c.expect(p.cut != nil && p.filmFormatMM == nil && p.output == PixelSize(width: 6048, height: 8064), "a turn alone is the host's too, and leaves the film its size")
    a = ask(phone48, .megapixels(12), photo: cropped(0.1, 0.2, 0.6, 0.5, turns: 3, angle: 2.5)); p = plan(a)
    holds(a, p, "a frame cropped, turned and straightened")
    a = ask(phone12, .full, photo: cropped(0.4, 0.4, 0.1, 0.1), mm: 17); p = plan(a)
    holds(a, p, "a tenth of a 17 mm frame")
    c.expect(p.engineCuts && p.cut == nil && p.filmFormatMM == nil && p.frame == phone12 && p.output.width < 420,
             "a cut the engine's film cannot follow (1.7 mm) is left to the engine, whole")
    for k in 0..<40 {
        // Cuts of every sort, at every size.
        let u = Double(k) / 39
        let g = cropped(0.05 + 0.3 * u, 0.4 * (1 - u), 0.25 + 0.4 * u, 0.3 + 0.25 * (1 - u), turns: k % 4, angle: k % 3 == 0 ? 0 : (u - 0.5) * 8)
        let sizes: [ExportRecipe.Size] = [.full, .megapixels(12), .megapixels(24), .longEdge(2048), .longEdge(1200)]
        a = ask(k % 2 == 0 ? phone48 : phone12, sizes[k % sizes.count], photo: g, mm: [36.0, 60, 24, 17][k % 4])
        holds(a, plan(a), "cut \(k)")
    }

    // A film edge: the cut is the gate, and the file the film round it.
    let framing = cropped(0, 0.0556, 1, 0.8889)                     // 3:2 out of 4:3
    for turns in 0..<4 {
        var back = framing
        back.quarterTurns = (4 - turns) % 4
        let film = ExportPlan.Ask.Film(framing: framing, hostCut: back, hostTurns: turns)
        for size in [ExportRecipe.Size.full, .megapixels(12), .longEdge(2048)] {
            a = ask(phone48, size, film: film); p = plan(a)
            holds(a, p, "a film turned \(turns), \(size.title)")
        }
        a = ask(phone48, .megapixels(12), film: film); p = plan(a)
        c.expect(abs(p.output.megapixels - 12) < 0.1, "12 MP of a frame in its film is 12 MP of film, got \(p.output.megapixels)")
        a = ask(phone48, .full, film: film); p = plan(a)
        c.expect(p.isCapped && p.engineCanvas.megapixels <= 48 * ExportPlan.nominalSlack, "the film round a 48 MP picture is past the cap, and is held to it (\(p.engineCanvas.megapixels) MP)")
    }
}

// MARK: - a print's size and its resolution (DESIGN 2.5.0 §8.1)

/// The print's rules under test, so a broken one can be put in its place: the plan, and a measure's field.
struct PrintRules {
    var name = "the app's"
    var plan: (ExportPlan.Ask) -> ExportPlan = { ExportPlan.make($0, canvas: toyCanvas) }
    var typed: (String, PrintSize.Unit, Double?) -> Double? = { PrintMeasure.typed($0, unit: $1, kept: $2) }

    static let broken: [PrintRules] = [
        PrintRules(name: "a print enlarged past the picture's own pixels (the PRD's upscale)", plan: { ask in
            var p = ExportPlan.make(ask, canvas: toyCanvas)
            if let box = ask.size.printSize, let ppi = ask.ppi, let w = box.widthMM, let h = box.heightMM {
                let long = PrintMeasure.pixels(max(w, h), ppi: ppi)
                if long > p.output.longEdge {
                    let s = Double(long) / Double(p.output.longEdge)
                    p.output = PixelSize(width: Int((Double(p.output.width) * s).rounded()), height: Int((Double(p.output.height) * s).rounded()))
                    p.resolution?.ppi = ppi
                }
            }
            return p
        }),
        PrintRules(name: "the measures not turned to the picture (10 × 8 is always 10 wide)", plan: { ask in
            guard let box = ask.size.printSize, let w = box.widthMM, let h = box.heightMM, ask.film == nil, ask.photo.isIdentity else {
                return ExportPlan.make(ask, canvas: toyCanvas)
            }
            let ppi = ask.ppi ?? 300, pic = ask.source
            let s = min(Double(PrintMeasure.pixels(w, ppi: ppi)) / Double(pic.width), Double(PrintMeasure.pixels(h, ppi: ppi)) / Double(pic.height))
            var literal = ask
            literal.size = .longEdge(Int((Double(pic.longEdge) * s).rounded()))
            var p = ExportPlan.make(literal, canvas: toyCanvas)
            p.resolution = ExportPlan.make(ask, canvas: toyCanvas).resolution
            return p
        }),
        PrintRules(name: "the tag left at the PPI asked when the picture has fewer pixels", plan: { ask in
            var p = ExportPlan.make(ask, canvas: toyCanvas)
            if let r = p.resolution { p.resolution?.ppi = r.asked }
            return p
        }),
        PrintRules(name: "a measure read again from its shown text, so a unit switched back and forth drifts", typed: { t, u, _ in
            Double(t.replacingOccurrences(of: ",", with: ".")).map { $0 * u.millimetres }
        }),
    ]
}

func printChecks(_ c: inout Checker, _ rules: PrintRules) {
    let inch = PrintMeasure.mmPerInch
    func ask(_ source: PixelSize, _ size: ExportRecipe.Size, ppi: Int? = 300, photo: Geometry = .default,
             film: ExportPlan.Ask.Film? = nil, cap: Double = 48, box: PrintSize? = nil) -> ExportPlan.Ask {
        var a = ExportPlan.Ask(source: source, photo: photo, film: film, filmFormatMM: 36, size: size, capMegapixels: cap)
        a.ppi = ppi
        a.box = box
        return a
    }
    func inches(_ w: Double?, _ h: Double?) -> PrintSize { PrintSize(widthMM: w.map { $0 * inch }, heightMM: h.map { $0 * inch }, unit: .inch) }
    /// What every print plan holds to: never more pixels than the picture's file at full size, its shape kept, and
    /// the file printing inside the measures at its tag (to half a pixel).
    func holds(_ a: ExportPlan.Ask, _ p: ExportPlan, _ what: String) {
        let full = ExportPlan.make({ var f = a; f.size = .full; f.ppi = nil; return f }(), canvas: toyCanvas).output
        c.expect(p.output.width <= full.width && p.output.height <= full.height,
                 "\(what): never larger than the picture (\(p.output.text) of \(full.text))")
        c.expect(abs(p.output.aspect - full.aspect) < 0.01, "\(what): the picture's shape kept (\(p.output.text), \(full.text))")
        guard let r = p.resolution, let box = a.size.printSize ?? a.box else { return }
        let (w, h) = PrintMeasure.sides(of: box, for: p.output)
        let slack = inch / Double(r.ppi)
        if let w { c.expect(r.printedWidthMM <= w + slack, "\(what): prints no wider than asked (\(r.printedWidthMM) of \(w) mm at \(r.ppi))") }
        if let h { c.expect(r.printedHeightMM <= h + slack, "\(what): prints no taller than asked (\(r.printedHeightMM) of \(h) mm at \(r.ppi))") }
        c.expect(abs(r.printedWidthMM - PrintMeasure.millimetres(p.output.width, ppi: r.ppi)) < 1e-9, "\(what): the printed size is the file's pixels at its tag")
    }
    let land = PixelSize(width: 6000, height: 4000), port = PixelSize(width: 4000, height: 6000)

    // The PRD's example: 10 × 8 in at 300 PPI is 3,000 × 2,400; a 3:2 picture fits it at 3,000 × 2,000.
    var a = ask(land, .print(inches(10, 8))); var p = rules.plan(a)
    holds(a, p, "a landscape 3:2 in 10 × 8 in")
    c.expect(p.output == PixelSize(width: 3000, height: 2000) && p.resolution?.ppi == 300 && p.resolution?.isLower == false,
             "a landscape picture in 10 × 8 in at 300 PPI is 3,000 × 2,000 px tagged 300: \(p.output.text) at \(p.resolution?.ppi ?? 0)")
    a = ask(port, .print(inches(10, 8))); p = rules.plan(a)
    holds(a, p, "a portrait 3:2 in 10 × 8 in")
    c.expect(p.output == PixelSize(width: 2000, height: 3000) && p.resolution?.ppi == 300,
             "the box turns to the picture: a portrait one is 10 in tall, 2,000 × 3,000: \(p.output.text)")
    a = ask(land, .print(inches(8, 10))); p = rules.plan(a)
    c.expect(p.output == PixelSize(width: 3000, height: 2000), "8 × 10 holds a landscape picture as 10 × 8 does: \(p.output.text)")
    a = ask(land, .print(inches(10, 5))); p = rules.plan(a)
    holds(a, p, "a 3:2 picture in a 2:1 box")
    c.expect(p.output.height == 1500 && p.output.width == 2250, "a box wider than the picture holds it by its short side: \(p.output.text)")
    // One measure: that side alone, the first the picture's width.
    a = ask(land, .print(inches(10, nil))); p = rules.plan(a)
    c.expect(p.output.width == 3000 && p.resolution?.ppi == 300, "a width alone sets the width (landscape): \(p.output.text)")
    a = ask(port, .print(inches(10, nil))); p = rules.plan(a)
    holds(a, p, "a width alone, portrait")
    c.expect(p.output.width == 3000 && p.output.height == 4500, "a width alone sets the width (portrait): \(p.output.text)")
    a = ask(land, .print(inches(nil, 4))); p = rules.plan(a)
    c.expect(p.output.height == 1200 && p.output.width == 1800, "a height alone sets the height: \(p.output.text)")
    // Both empty: refused, and nothing to fit.
    var refused = ExportRecipe(format: .tiff, size: .print(PrintSize(unit: .inch)), colour: .proPhoto, quality: 80)
    refused.ppi = 240
    c.expect(refused.isRefused && PrintMeasure.target(picture: land, box: PrintSize(), ppi: 300) == nil,
             "a print with neither measure is refused")
    let back = (try? JSONEncoder().encode(refused)).flatMap { try? JSONDecoder().decode(ExportRecipe.self, from: $0) }
    c.expect(back == refused && back?.ppi == 240 && back?.size.printSize?.unit == .inch, "and its values are kept, written and read back")

    // The original is smaller: its own size, tagged lower so it prints at the size asked (DESIGN §8.1's 240 PPI).
    let small = PixelSize(width: 2400, height: 1600)
    a = ask(small, .print(inches(10, 8))); p = rules.plan(a)
    holds(a, p, "a 2,400 px picture in 10 × 8 in")
    c.expect(p.output == small && p.decodeLongEdge == nil, "a picture smaller than the print is its own size, never enlarged: \(p.output.text)")
    c.expect(p.resolution?.ppi == 240 && p.resolution?.isLower == true && abs((p.resolution?.printedWidthMM ?? 0) - 254) < 1e-9,
             "and is tagged 240 PPI, so it prints 25.4 cm wide: \(p.resolution?.ppi ?? 0)")
    // This Mac's limit: held under the size asked, and the tag says what it then prints at.
    let big = PixelSize(width: 11648, height: 8736)
    a = ask(big, .print(inches(40, 30)), cap: 48); p = rules.plan(a)
    holds(a, p, "a 102 MP file at 40 × 30 in under a 48 MP cap")
    c.expect(p.isCapped && (p.resolution?.ppi ?? 999) < 300, "past this Mac's limit the file is the limit's and its tag is lower: \(p.output.text) at \(p.resolution?.ppi ?? 0)")
    // A cropped frame: the crop is what is fitted.
    var half = Geometry(); half.crop = CropRect(x: 0.25, y: 0, width: 0.5, height: 1)
    a = ask(PixelSize(width: 8064, height: 6048), .print(inches(6, 4)), photo: half); p = rules.plan(a)
    holds(a, p, "half of a 48 MP frame in 6 × 4 in")
    c.expect(p.output.height == 1800 && p.output.width < p.output.height && p.resolution?.ppi == 300,
             "a cropped frame is fitted as its crop, upright 4 × 6: \(p.output.text)")
    // A frame in its film edge: the file is the film, larger than the picture, and it is the film that is fitted.
    var framing = Geometry(); framing.crop = CropRect(x: 0, y: 0.0556, width: 1, height: 0.8889)
    let film = ExportPlan.Ask.Film(framing: framing, hostCut: framing, hostTurns: 0)
    a = ask(PixelSize(width: 8064, height: 6048), .print(inches(10, 8)), film: film); p = rules.plan(a)
    holds(a, p, "a frame in its film in 10 × 8 in")
    let filmFull = ExportPlan.make(ask(PixelSize(width: 8064, height: 6048), .full, ppi: nil, film: film), canvas: toyCanvas).output
    c.expect(abs(p.output.aspect - filmFull.aspect) < 0.01 && (p.output.longEdge == 3000 || p.output.shortEdge == 2400),
             "the film round the picture is what fits the print: \(p.output.text) of the film's \(filmFull.text)")
    // Absurd measures: a millimetre at 72 PPI is still a file of 16 px, and its tag says what that prints at; ten
    // metres at 1200 PPI is the picture's own size.
    a = ask(land, .print(PrintSize(widthMM: 1, heightMM: 1)), ppi: 72); p = rules.plan(a)
    holds(a, p, "a print a millimetre square")
    c.expect(p.output.shortEdge >= PrintMeasure.smallestEdge, "no side under 16 px: \(p.output.text)")
    a = ask(land, .print(PrintSize(widthMM: 10_000, heightMM: 10_000)), ppi: 1200); p = rules.plan(a)
    holds(a, p, "a print ten metres square")
    c.expect(p.output == land && (p.resolution?.ppi ?? 0) >= 1, "ten metres at 1200 PPI is the picture, tagged as low as it takes: \(p.resolution?.ppi ?? 0)")
    c.expect(PrintSize(widthMM: -4, heightMM: 1e9).held == PrintSize(widthMM: nil, heightMM: PrintMeasure.mmRange.upperBound),
             "a measure held: none below nothing, ten metres at most")
    // A batch of mixed shapes, one box.
    for (i, shape) in [land, port, PixelSize(width: 5000, height: 5000), PixelSize(width: 9000, height: 3000), PixelSize(width: 1200, height: 800)].enumerated() {
        a = ask(shape, .print(inches(7, 5))); p = rules.plan(a)
        holds(a, p, "shape \(i) (\(shape.text)) in 7 × 5 in")
    }
    // The original away: the preview copy's size, tagged to print at the measures.
    a = ask(PixelSize(width: 1600, height: 1067), .preview, box: inches(10, 8)); p = rules.plan(a)
    c.expect(p.output == PixelSize(width: 1600, height: 1067) && p.resolution?.ppi == 160, "the preview copy prints at the size asked, at its own PPI: \(p.resolution?.ppi ?? 0)")
    // Resolution alone: the pixels as they are, tagged at the PPI asked; off, no tag.
    a = ask(land, .longEdge(2048), ppi: 300); p = rules.plan(a)
    c.expect(p.output.longEdge == 2048 && p.resolution?.ppi == 300 && abs((p.resolution?.printedWidthMM ?? 0) - 2048 * inch / 300) < 1e-9,
             "a long edge tagged at 300 PPI prints 2,048 ÷ 300 in wide")
    a = ask(land, .longEdge(2048), ppi: nil); p = rules.plan(a)
    c.expect(p.resolution == nil, "Resolution off: no tag")

    // The unit: kept in millimetres, so switched back and forth it never moves a measure.
    for mm in [254.0, 203.2, 100, 123.45, 1, 9999.9, 88.9, 33.333] {
        var kept: Double? = mm
        for k in 0..<12 {
            let unit: PrintSize.Unit = k % 2 == 0 ? .inch : .cm
            kept = rules.typed(PrintMeasure.text(kept!, unit), unit, kept)
        }
        c.expect(kept == mm, "\(mm) mm shown in inches and centimetres six times each and left as shown is \(mm) mm, got \(kept ?? -1)")
    }
    c.expect(rules.typed("10", .inch, nil) == 254 && rules.typed("25,4", .cm, nil) == 254 && rules.typed("", .cm, 254) == nil,
             "typed: 10 in is 254 mm, a comma is a point, an emptied field leaves its side free")
    c.expect(rules.typed("x", .cm, 50) == 50 && rules.typed("0", .cm, 50) == nil && rules.typed("99999", .cm, nil) == PrintMeasure.mmRange.upperBound,
             "typed: not a number keeps the measure, nothing is free, past ten metres is held to it")
    c.expect(PrintMeasure.text(203.2, .cm) == "20.32" && PrintMeasure.text(254, .inch) == "10" && PrintMeasure.text(203.2, .inch) == "8",
             "a measure written in its unit with no zeros after the point")
    c.expect(PrintMeasure.pixels(254, ppi: 300) == 3000 && abs(PrintMeasure.millimetres(3000, ppi: 300) - 254) < 1e-9,
             "the one conversion: 254 mm at 300 PPI is 3,000 px, and back")

    // A recipe: a print saved, read back and planned again makes the same file; one kept by 2.4.2 reads as it was.
    var print = ExportRecipe(format: .jpeg, size: .print(inches(10, 8)), colour: .sRGB)
    print.ppi = 240
    let kept = (try? JSONEncoder().encode(print)).flatMap { try? JSONDecoder().decode(ExportRecipe.self, from: $0) }
    c.expect(kept == print && kept?.resolutionInEffect == 240, "a recipe with a print size is written and read back the same")
    if let kept {
        var a1 = ask(land, print.size, ppi: print.resolutionInEffect), a2 = ask(land, kept.size, ppi: kept.resolutionInEffect)
        a1.box = nil; a2.box = nil
        c.expect(rules.plan(a1) == rules.plan(a2), "and, read back, makes the same pixels and the same tag")
    }
    let old = #"{"id":"5B1D0001-0000-4000-8000-53504B524543","format":"JPEG","size":{"longEdge":{"_0":2048}},"colour":"Display P3","quality":95,"destination":"Files"}"#
    let read = try? JSONDecoder().decode(ExportRecipe.self, from: Data(old.utf8))
    c.expect(read?.ppi == 300 && read?.tagsResolution == false && read?.resolutionInEffect == nil, "a 2.4.2 recipe opens with no tag")
    let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
    let again = read.flatMap { try? enc.encode($0) }.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    c.expect(!again.contains("ppi") && !again.contains("resolution"), "and is written back without 2.5.0's keys: \(again)")
    let loud = try? JSONDecoder().decode(ExportRecipe.self, from: Data(#"{"ppi":5000,"resolution":true}"#.utf8))
    c.expect(loud?.ppi == 1200 && loud?.resolutionInEffect == 1200, "a PPI past 1200 is held to it")
    var tagged = ExportRecipe(); tagged.tagsResolution = true
    c.expect(!tagged.sameSettings(as: ExportRecipe()), "a recipe that tags its file is not the same as one that does not")
}

// MARK: - the file

/// The writer under test, so a broken one can be put in its place.
struct WriterRules {
    var name = "the app's"
    var write: (CGImage, ExportRecipe.Format, Int, URL, URL?) throws -> ExportWriter.Written = {
        try ExportWriter.write($0, format: $1, quality: $2, to: $3, metadataFrom: $4)
    }
    /// A write with 2.5.0's resolution tag, or none (nil), from the camera's file.
    var tagged: (CGImage, ExportRecipe.Format, URL, URL?, Int?) throws -> ExportWriter.Written = {
        try ExportWriter.write($0, format: $1, quality: 90, to: $2, metadataFrom: $3, ppi: $4)
    }

    static let broken: [WriterRules] = [
        WriterRules(name: "the resolution left out of the file, as 2.4.2 left it", tagged: { image, format, url, source, _ in
            try ExportWriter.write(image, format: format, quality: 90, to: url, metadataFrom: source)
        }),
        WriterRules(name: "a resolution written when none is asked (ImageIO's 72)", tagged: { image, format, url, source, ppi in
            try ExportWriter.write(image, format: format, quality: 90, to: url, metadataFrom: source, ppi: ppi ?? 72)
        }),
        WriterRules(name: "the picture's profile lost on the way to the file") { image, format, quality, url, source in
            let plain = image.copy(colorSpace: CGColorSpaceCreateDeviceRGB()) ?? image
            return try ExportWriter.write(plain, format: format, quality: quality, to: url, metadataFrom: source)
        },
        WriterRules(name: "the camera's metadata left behind") { image, format, quality, url, _ in
            try ExportWriter.write(image, format: format, quality: quality, to: url, metadataFrom: nil)
        },
        WriterRules(name: "every file a JPEG, whatever it is called") { image, format, quality, url, source in
            guard format != .jpeg, format != .tiff else { return try ExportWriter.write(image, format: format, quality: quality, to: url, metadataFrom: source) }
            var w = try ExportWriter.write(image, format: .jpeg, quality: quality, to: url, metadataFrom: source)
            w.url = url
            return w
        },
    ]
}

/// A picture of known values: a ramp in each channel, no two neighbours alike.
func ramp(_ space: CGColorSpace, bits: Int, width: Int = 96, height: Int = 64) -> CGImage? {
    let bytes = bits / 8 * 4
    var data = Data(count: width * height * bytes)
    data.withUnsafeMutableBytes { raw in
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * bytes
                let v = [x * 65535 / (width - 1), y * 65535 / (height - 1), (x + y) % 7 * 9000 + 1234, 65535]
                for k in 0..<4 {
                    if bits == 16 { raw.storeBytes(of: UInt16(v[k]).littleEndian, toByteOffset: i + k * 2, as: UInt16.self) }
                    else { raw.storeBytes(of: UInt8(v[k] >> 8), toByteOffset: i + k, as: UInt8.self) }
                }
            }
        }
    }
    guard let provider = CGDataProvider(data: data as CFData) else { return nil }
    let order = bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0
    return CGImage(width: width, height: height, bitsPerComponent: bits, bitsPerPixel: bits * 4, bytesPerRow: width * bytes, space: space,
                   bitmapInfo: CGBitmapInfo(rawValue: order | CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil,
                   shouldInterpolate: false, intent: .defaultIntent)
}

/// One pixel's three values as the file holds them, whatever layout the decoder hands back; nil
/// for a layout this does not know, which fails the check that asked.
func values(_ image: CGImage, _ x: Int, _ y: Int) -> [Int]? {
    guard let data = image.dataProvider?.data, let p = CFDataGetBytePtr(data) else { return nil }
    let bits = image.bitsPerComponent, step = image.bitsPerPixel / 8, wide = bits / 8
    guard bits == 8 || bits == 16, step >= 3 * wide, !image.bitmapInfo.contains(.byteOrder32Little) else { return nil }
    let alphaFirst = [.first, .premultipliedFirst, .noneSkipFirst].contains(image.alphaInfo) && step == 4 * wide
    let at = y * image.bytesPerRow + x * step + (alphaFirst ? wide : 0)
    return (0..<3).map { k in
        let i = at + k * wide
        if bits == 8 { return Int(p[i]) }
        return image.bitmapInfo.contains(.byteOrder16Little) ? Int(p[i + 1]) << 8 | Int(p[i]) : Int(p[i]) << 8 | Int(p[i + 1])
    }
}

func writerChecks(_ c: inout Checker, _ rules: WriterRules, scratch: URL) {
    let folder = scratch.appendingPathComponent("export-selftest-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }

    // A camera's file, with what a camera writes in it, on its side.
    let camera = folder.appendingPathComponent("camera.jpg")
    if let image = ramp(CGColorSpace(name: CGColorSpace.sRGB)!, bits: 8),
       let made = CGImageDestinationCreateWithURL(camera as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifFNumber: 2.8, kCGImagePropertyExifExposureTime: 0.004,
                                             kCGImagePropertyExifISOSpeedRatings: [200], kCGImagePropertyExifLensModel: "Selftest 35mm",
                                             kCGImagePropertyExifDateTimeOriginal: "2026:10:08 01:00:55"] as [CFString: Any],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "SPEKTRA", kCGImagePropertyTIFFModel: "Selftest",
                                             kCGImagePropertyTIFFSoftware: "A camera",
                                             // How a HEIC stores its pixels; an reference device's export carried these
                                             // into a JPEG until 2026-10-15, and one reader would not take it.
                                             kCGImagePropertyTIFFTileWidth: 768, kCGImagePropertyTIFFTileLength: 704] as [CFString: Any],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 31.23, kCGImagePropertyGPSLatitudeRef: "N",
                                            kCGImagePropertyGPSLongitude: 121.47, kCGImagePropertyGPSLongitudeRef: "E"] as [CFString: Any],
        ]
        CGImageDestinationAddImage(made, image, properties as CFDictionary)
        c.expect(CGImageDestinationFinalize(made), "the test's own camera file is written")
    }

    let spaces: [(ExportRecipe.Colour, CFString, [String])] = [
        (.sRGB, CGColorSpace.sRGB, ["sRGB"]), (.adobeRGB, CGColorSpace.adobeRGB1998, ["Adobe RGB"]),
        (.displayP3, CGColorSpace.displayP3, ["P3"]), (.proPhoto, CGColorSpace.rommrgb, ["ROMM", "ProPhoto"]),
    ]
    for format in ExportRecipe.Format.allCases {
        for (colour, name, words) in spaces {
            let what = "\(format.rawValue) in \(colour.rawValue)"
            guard let space = CGColorSpace(name: name), let image = ramp(space, bits: format.bitDepth) else {
                c.expect(false, "\(what): the test's own picture"); continue
            }
            let url = folder.appendingPathComponent("out-\(colour.rawValue).\(format.fileExtension)")
            guard let written = try? rules.write(image, format, 90, url, camera) else { c.expect(false, "\(what): written"); continue }
            c.expect(written.url == url && written.bytes > 0 && written.size == PixelSize(width: image.width, height: image.height),
                     "\(what): the file is where it was asked, at the picture's size")
            guard let file = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let found = CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [CFString: Any] else {
                c.expect(false, "\(what): read back"); continue
            }
            let kind = CGImageSourceGetType(file).flatMap { UTType($0 as String) }
            c.expect(kind?.conforms(to: ExportWriter.type(format)) == true, "\(what): the container is the one named, got \(kind?.identifier ?? "none")")
            c.expect((found[kCGImagePropertyDepth] as? NSNumber)?.intValue == format.bitDepth, "\(what): \(format.bitDepth) bits a channel")
            let profile = found[kCGImagePropertyProfileName] as? String ?? ""
            c.expect(words.contains { profile.contains($0) }, "\(what): the file carries its colour space's profile, got \"\(profile)\"")
            c.expect(((found[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) == 1, "\(what): the picture is upright, and the file says so")
            let exif = found[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
            let tiff = found[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            let gps = found[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]
            c.expect((exif[kCGImagePropertyExifFNumber] as? NSNumber).map { abs($0.doubleValue - 2.8) < 0.01 } ?? false
                     && (exif[kCGImagePropertyExifExposureTime] as? NSNumber).map { abs($0.doubleValue - 0.004) < 0.0001 } ?? false
                     && (exif[kCGImagePropertyExifLensModel] as? String) == "Selftest 35mm", "\(what): the exposure and the lens travel")
            c.expect((tiff[kCGImagePropertyTIFFMake] as? String) == "SPEKTRA" && (tiff[kCGImagePropertyTIFFModel] as? String) == "Selftest",
                     "\(what): the camera's name travels")
            // The source's coding tiles are the source's: a JPEG saying TileWidth/TileLength is
            // describing tiles it does not have (the owner's reference device, 2026-10-15: the one
            // export ChatGPT would not read, sized for a HEIC's 768 x 704 tiles).
            let sourceTIFF = (CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithURL(camera as CFURL, nil)!, 0, nil)
                              as? [CFString: Any])?[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            c.expect(sourceTIFF[kCGImagePropertyTIFFTileWidth] as? Int == 768 && sourceTIFF[kCGImagePropertyTIFFTileLength] as? Int == 704,
                     "the test's own camera file carries its coding tiles, so the check below can fire")
            let tiles = ((tiff[kCGImagePropertyTIFFTileWidth] as? NSNumber)?.intValue, (tiff[kCGImagePropertyTIFFTileLength] as? NSNumber)?.intValue)
            if format == .heif {
                // A HEIC's tiles are its own and true of it: its encoder's numbers, never the source's.
                c.expect(tiles.0 != 768 || tiles.1 != 704, "\(what): the source's coding tiles do not travel into the export")
            } else {
                c.expect(tiles.0 == nil && tiles.1 == nil, "\(what): the source's coding tiles do not travel into the export")
            }
            c.expect((tiff[kCGImagePropertyTIFFSoftware] as? String) == "SpektraLab", "\(what): the software named is this app")
            c.expect((gps[kCGImagePropertyGPSLatitude] as? NSNumber).map { abs($0.doubleValue - 31.23) < 0.01 } ?? false, "\(what): the place travels")
            if !format.takesQuality, let back = CGImageSourceCreateImageAtIndex(file, 0, nil) {
                // PNG and TIFF keep every value.
                var same = back.width == image.width && back.height == image.height
                for (x, y) in [(0, 0), (95, 0), (0, 63), (95, 63), (17, 5), (60, 41)] where same {
                    guard let a = values(image, x, y), let b = values(back, x, y) else { same = false; break }
                    same = a == b
                }
                c.expect(same, "\(what): the file's values are the picture's own, every one")
            }
        }
    }
    // Asked for a depth the picture is not at, the writer refuses: nothing is reduced behind anyone's back.
    if let sixteen = ramp(CGColorSpace(name: CGColorSpace.sRGB)!, bits: 16) {
        let url = folder.appendingPathComponent("wrong.jpg")
        var refused = false
        do { _ = try ExportWriter.write(sixteen, format: .jpeg, quality: 90, to: url) } catch ExportWriter.Failure.depth { refused = true } catch {}
        c.expect(refused && !FileManager.default.fileExists(atPath: url.path), "a 16-bit picture is not written as an 8-bit file: the depth is made by the transform")
    }
    // 2.5.0's resolution tag (DESIGN §8.1), in every container, read back from the file by ImageIO; and none without it.
    // The camera's file is first given a resolution of its own, which must never travel.
    let tagged = folder.appendingPathComponent("camera-300.jpg")
    if let image = ramp(CGColorSpace(name: CGColorSpace.sRGB)!, bits: 8),
       let made = CGImageDestinationCreateWithURL(tagged as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
        CGImageDestinationAddImage(made, image, [kCGImagePropertyDPIWidth: 300, kCGImagePropertyDPIHeight: 300] as CFDictionary)
        c.expect(CGImageDestinationFinalize(made), "the test's own camera file with a resolution of its own is written")
    }
    for format in ExportRecipe.Format.allCases {
        guard let image = ramp(CGColorSpace(name: CGColorSpace.displayP3)!, bits: format.bitDepth) else { continue }
        for ppi in [240, 72, 1200, nil] as [Int?] {
            let what = "\(format.rawValue) tagged \(ppi.map { "\($0) PPI" } ?? "with nothing")"
            let url = folder.appendingPathComponent("ppi-\(ppi ?? 0).\(format.fileExtension)")
            guard (try? rules.tagged(image, format, url, tagged, ppi)) != nil,
                  let file = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let found = CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [CFString: Any] else {
                c.expect(false, "\(what): written and read back"); continue
            }
            let read = ExportWriter.resolution(found)
            if let ppi {
                c.expect(read == ppi, "\(what): the file says \(ppi) PPI, read back \(read.map(String.init) ?? "none")")
                let tiff = found[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
                if format != .png {
                    c.expect((tiff[kCGImagePropertyTIFFResolutionUnit] as? NSNumber)?.intValue == 2, "\(what): its unit is the inch")
                }
            } else {
                let tiff = found[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
                c.expect(read == nil && tiff[kCGImagePropertyTIFFXResolution] == nil,
                         "\(what): no resolution at all, as before 2.5.0 (and not the camera's 300), read back \(read.map(String.init) ?? "none")")
            }
        }
    }
    c.expect(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).allSatisfy { !$0.contains(".partial-") },
             "nothing half-written is left beside the files")
}

/// Lists a store must never hold, each for `faults(of:)` to name.
func brokenLists() -> [(String, [ExportRecipe])] {
    let one = ExportRecipe.builtIn[0]
    var preview = one; preview.size = .preview
    var loud = one; loud.quality = 140
    var long = ExportRecipe.builtIn[1]; long.title = String(repeating: "n", count: ExportRecipe.longestTitle + 1)
    var padded = ExportRecipe.builtIn[1]; padded.title = " Web"
    var lineA = ExportRecipe.builtIn[1], lineB = ExportRecipe.builtIn[2]
    lineA.title = "Web"; lineB.title = "Web"
    return [("no recipe", []), ("one id twice", [one, one]), ("the preview size saved", [preview]), ("a quality past 100", [loud]),
            ("a name longer than a chip", [long]), ("a name with a space before it", [padded]), ("one name twice", [lineA, lineB])]
}

@main
struct ExportSelfTest {
    @MainActor
    static func main() {
        let scratch = FileManager.default.temporaryDirectory
        if CommandLine.arguments.contains("--self-test") {
            var caught = 0
            let lists = brokenLists()
            for (name, list) in lists {
                if faults(of: list).isEmpty { print("  NOT CAUGHT: \(name)") } else { caught += 1 }
            }
            let rules = PlanRules.broken
            for rule in rules {
                var c = Checker(quiet: true)
                planChecks(&c, rule)
                if c.failed == 0 { print("  NOT CAUGHT: \(rule.name)") } else { caught += 1 }
            }
            let prints = PrintRules.broken
            for rule in prints {
                var c = Checker(quiet: true)
                printChecks(&c, rule)
                if c.failed == 0 { print("  NOT CAUGHT: \(rule.name)") } else { caught += 1 }
            }
            let writers = WriterRules.broken
            for rule in writers {
                var c = Checker(quiet: true)
                writerChecks(&c, rule, scratch: scratch)
                if c.failed == 0 { print("  NOT CAUGHT: \(rule.name)") } else { caught += 1 }
            }
            // A name's words, broken four ways: cut inside a word, the mark left by itself, a letter
            // lost, and the name never broken at all (the chip that showed no words).
            let splitters: [(String, (String) -> [String])] = [
                ("a name cut inside its words", { name in stride(from: 0, to: name.count, by: 3).map { String(name.dropFirst($0).prefix(3)) } }),
                ("the mark between two words left a word of its own", { name in
                    name.split(separator: " ", omittingEmptySubsequences: false).enumerated().map { $0.offset == 0 ? String($0.element) : " " + $0.element }
                }),
                ("a name that loses its spaces", { name in name.split(separator: " ").map(String.init) }),
                ("a name never broken into words", { name in name.isEmpty ? [] : [name] }),
            ]
            for (name, split) in splitters {
                var c = Checker(quiet: true)
                wordChecks(&c, words: split)
                if c.failed == 0 { print("  NOT CAUGHT: \(name)") } else { caught += 1 }
            }
            let total = lists.count + rules.count + prints.count + writers.count + splitters.count
            print("export self-test: \(caught) of \(total) broken rules caught")
            exit(caught == total ? 0 : 1)
        }
        var c = Checker()
        hardwareChecks(&c, scratch: scratch)
        cloneChecks(&c, scratch: scratch)
        recipeChecks(&c, scratch: scratch)
        jpegLimitChecks(&c, scratch: scratch)
        planChecks(&c, PlanRules())
        printChecks(&c, PrintRules())
        writerChecks(&c, WriterRules(), scratch: scratch)
        print("export checks: \(c.passed) passed, \(c.failed) failed")
        exit(c.failed == 0 ? 0 : 1)
    }
}

func jpegLimitChecks(_ c: inout Checker, scratch: URL) {
    let dir = scratch.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("test.jpg")
    do {
        let plain = ExportRecipe()
        var recipe = plain
        let kb = ExportRecipe.LimitUnit.kb, mb = ExportRecipe.LimitUnit.mb
        c.expect(kb.bytes(125.5) == 125_500 && mb.bytes(1.25) == 1_250_000, "decimal KB and MB")
        c.expect([1, 983_125, 2_000_000, 9_999_999_999].allSatisfy { (n: Int64) in
            [kb, mb].allSatisfy { unit in unit.bytes(PrintMeasure.decimal(unit.text(n)) ?? 0) == n }
        }, "unit changes retain the inclusive byte count")
        recipe.jpegByteLimit = 2_000_000
        var printRecipe = recipe
        printRecipe.format = .tiff
        c.expect(printRecipe.byteLimitInEffect == nil && printRecipe.limitSuffix.isEmpty, "no TIFF cap")
        let saved = try JSONDecoder().decode(ExportRecipe.self, from: JSONEncoder().encode(recipe))
        c.expect(saved == recipe && !saved.sameSettings(as: plain), "JPEG limit survives saving and distinguishes recipes")
        guard let image = ramp(CGColorSpace(name: CGColorSpace.displayP3)!, bits: 8, width: 2048, height: 1536)
        else { c.expect(false, "JPEG test image"); return }
        func write(_ quality: Int, _ limit: Int64? = nil) throws -> ExportWriter.Written {
            try ExportWriter.write(image, format: .jpeg, quality: quality, to: url, ppi: 300, jpegByteLimit: limit)
        }
        let high = try write(100)
        let low = try write(50)
        let limit = min(2_000_000, (high.bytes + low.bytes) / 2)
        let fitted = try write(50, limit)
        let data = try Data(contentsOf: url)
        c.expect(high.bytes > limit && fitted.bytes <= limit && fitted.bytes == data.count && fitted.bytes > low.bytes,
                 "fit between the floor and 100 by measuring the whole JPEG")
        let source = CGImageSourceCreateWithData(data as CFData, nil)!
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)! as! [CFString: Any]
        let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        c.expect(decoded.width == image.width && decoded.height == image.height && decoded.colorSpace?.name == image.colorSpace?.name
                 && ExportWriter.resolution(props) == 300, "size, profile and PPI kept")
        do {
            _ = try write(50, low.bytes - 1)
            c.expect(false, "cannot lower quality past the floor")
        } catch ExportWriter.Failure.jpegLimit {
            let kept = try Data(contentsOf: url)
            let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            c.expect(kept == data && names == [url.lastPathComponent], "failed fit preserves destination without debris")
        }
        let exact = try write(100, high.bytes)
        c.expect(exact.bytes == high.bytes, "inclusive byte limit")
        // A grain-heavy frame cannot always meet a submission limit at the chosen quality.
        var random: UInt32 = 41
        var pixels = Data(count: image.width * image.height * 4)
        pixels.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            for i in 0..<raw.count {
                random = random &* 1664525 &+ 1013904223
                raw[i] = UInt8(random >> 24)
            }
        }
        let grain = CGImage(width: image.width, height: image.height, bitsPerComponent: 8, bitsPerPixel: 32,
                            bytesPerRow: image.width * 4, space: image.colorSpace!, bitmapInfo: image.bitmapInfo,
                            provider: CGDataProvider(data: pixels as CFData)!, decode: nil, shouldInterpolate: false,
                            intent: .defaultIntent)!
        let rejected = dir.appendingPathComponent("grain.jpg")
        do {
            _ = try ExportWriter.write(grain, format: .jpeg, quality: 95, to: rejected, jpegByteLimit: 2_000_000)
            c.expect(false, "grain at quality 95 cannot fit two million bytes")
        } catch ExportWriter.Failure.jpegLimit {
            c.expect(!FileManager.default.fileExists(atPath: rejected.path), "no reduced-size substitute for grain")
        }
        print("JPEG bytes at 50, 100, limit, delivered:", low.bytes, high.bytes, limit, fitted.bytes)
    } catch { c.expect(false, "JPEG limit \(error)") }
}

func hardwareChecks(_ c: inout Checker, scratch: URL) {
    typealias Device = ExportHardware
    let file = scratch.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    func host(_ registryID: UInt64 = 20, schema: Int = 1, os: String = "A", build: String = "1",
              memory: UInt64 = 32 << 30) -> Device.Identity {
        Device.Identity(schema: schema, model: "Mac", registryID: registryID, gpu: "Metal", os: os,
                        build: build, processors: 12, memory: memory)
    }
    func sample(_ identity: Device.Identity, cores: Int = 10, bytes: Int = 4 << 30) -> Device.Profile {
        Device.Profile(identity: identity, performanceCores: cores, unified: true, maxBufferLength: bytes)
    }
    let identity = host(), profile = sample(identity)
    var probes = 0
    for _ in 1...3 {
        let made = Device.resolve(identity, at: file) { probes += 1; return profile }
        c.expect(made == profile, "resolve the hardware from the probe or the private cache")
    }
    c.expect(probes == 1, "the next process can read the profile without probing again")
    for changed in [host(25), host(schema: 0), host(os: "B"), host(build: "2")] {
        c.expect(Device.resolve(changed, at: file) { nil } == nil, "a stale profile cannot be reused")
    }
    for invalid in [sample(identity, cores: -1), sample(identity, cores: 13), sample(identity, bytes: Int.max)] {
        try? JSONEncoder().encode(invalid).write(to: file)
        c.expect(Device.resolve(identity, at: file) { nil } == nil, "impossible limits are rejected")
    }
    for bytes in [Data("{".utf8), Data(repeating: 0, count: 4097)] {
        try? bytes.write(to: file)
        c.expect(Device.resolve(identity, at: file) { nil } == nil, "corrupt or oversized cache is not a limit")
    }
    c.expect(Device.resolve(identity, at: file) { profile } == profile, "fresh capabilities repair a corrupt cache")
    c.expect(profile.hasRoom(active: 12, headroom: 6 << 30, healthy: true) &&
             !profile.hasRoom(active: 12, headroom: 6 << 30, healthy: false) &&
             !profile.hasRoom(active: 12, headroom: 5 << 30, healthy: true) &&
             !profile.hasRoom(active: 4, headroom: 6 << 30, healthy: true), "RAW reuse needs both CPU and live headroom")
    c.expect(profile.workers(active: 12, headroom: 8 << 30, healthy: true) == 8, "bound the number of strips")
    c.expect(profile.workers(active: 2, headroom: 8 << 30, healthy: true) == 1, "leave an active processor free")
    c.expect(profile.workers(active: 12, headroom: 1 << 30, healthy: true) == 1, "no extra load on low memory")
    c.expect(profile.workers(active: 12, headroom: 8 << 30, healthy: false) == 1, "pressure overrides a saved plan")
    c.expect(profile.canReadAhead(active: 12, headroom: 8 << 30, healthy: true), "room for one RAW draft during an export")
    c.expect(!profile.canReadAhead(active: 12, headroom: (8 << 30) - 1, healthy: true), "a full render needs its reserve")
    c.expect(!profile.canReadAhead(active: 12, headroom: 16 << 30, healthy: false), "stop reading ahead on pressure")
    c.expect(!profile.canReadAhead(active: 6, headroom: 16 << 30, healthy: true), "a busy smaller machine stays serial")
    c.expect(!sample(identity, cores: 4).canReadAhead(active: 12, headroom: 16 << 30, healthy: true), "check performance cores")
    for gib in [16, 24] {
        c.expect(!sample(host(memory: UInt64(gib) << 30)).canReadAhead(active: 12, headroom: 10 << 30, healthy: true),
                 "leave a smaller Mac's memory to the render")
    }
}

func cloneChecks(_ c: inout Checker, scratch: URL) {
    let burst = ExportClone.Budget(descriptorLimit: 256, availableBytes: 160 << 30)
    c.expect(burst.allows(count: 23, size: 110 << 20), "fit a repeat batch of distinct JPEGs")
    c.expect(burst.allows(count: 6, size: 1200 << 20), "fit several full 16-bit TIFFs when space permits")
    c.expect(burst.allows(count: 32, size: 2 << 30) && !burst.allows(count: 33, size: 1) &&
             !burst.allows(count: 1, size: (2 << 30) + 1), "bound descriptor count and bytes independently")
    let small = ExportClone.Budget(descriptorLimit: 64, availableBytes: 8 << 30)
    c.expect(small.entries == 8 && small.bytes == 128 << 20, "reserve space and descriptors on limited systems")
    c.expect(!small.allows(count: 9, size: 1) && !small.allows(count: 1, size: (128 << 20) + 1),
             "a smaller budget cannot use spare bytes to borrow extra descriptors or vice versa")
    c.expect(!ExportClone.Budget(descriptorLimit: 0, availableBytes: .max).allows(count: 1, size: 1) &&
             !ExportClone.Budget(descriptorLimit: .max, availableBytes: 0).allows(count: 1, size: 1),
             "unavailable limits disable reuse")
    let unlimited = ExportClone.Budget(descriptorLimit: .max, availableBytes: .max)
    c.expect(unlimited.entries == 32 && unlimited.bytes == 2 << 30, "unlimited reports still respect both caps")
    let fm = FileManager.default
    let dir = scratch.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? fm.removeItem(at: dir) }
    let input = dir.appending(path: "original"), output = dir.appending(path: "output")
    let next = dir.appending(path: "next"), changed = dir.appending(path: "changed")
    let bytes = Data("encoded".utf8)
    do {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("original".utf8).write(to: input)
        try bytes.write(to: output)
        guard let revision = ExportRevision(input),
              let copy = ExportClone(output, bytes: Int64(bytes.count)) else {
            print("export checks: scratch volume cannot reuse APFS clones")
            return
        }
        c.expect(revision.stamp == ExportRevision.fileStamp(input), "the zoom's stamp describes the same original")
        c.expect(ExportRevision.availableForDraft(input), "a regular local APFS input is eligible for a draft")
        var placeholder = stat()
        placeholder.st_mode = mode_t(S_IFREG)
        placeholder.st_size = 1234
        c.expect(ExportRevision.isResident(placeholder), "a regular file is resident")
        placeholder.st_flags |= UInt32(SF_DATALESS)
        c.expect(!ExportRevision.isResident(placeholder), "a cloud placeholder must not be downloaded ahead of time")
        try Data("edited!".utf8).write(to: output)
        c.expect(copy.copy(to: next, from: revision) && (try? Data(contentsOf: next)) == bytes,
                 "the private file cannot be edited through the delivered file")
        c.expect(!copy.copy(to: next, from: revision), "a clone never replaces an existing file")
        let attributes = try fm.attributesOfItem(atPath: input.path)
        let file = try FileHandle(forWritingTo: input)
        try file.write(contentsOf: Data("revision".utf8))
        try file.close()
        try fm.setAttributes([.modificationDate: attributes[.modificationDate]!], ofItemAtPath: input.path)
        c.expect(!revision.current && !copy.copy(to: changed, from: revision),
                 "same inode, size and restored modification date are insufficient")
        let updated = ExportRevision(input)
        try fm.moveItem(at: input, to: changed)
        c.expect(updated?.current == false, "a moved original is unavailable")
        try fm.copyItem(at: changed, to: input)
        c.expect(updated?.current == false && updated?.stamp != ExportRevision.fileStamp(input),
                 "a same-name replacement is a different original for both the zoom and the export")
        if getuid() != 0 {
            try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: input.path)
            c.expect(ExportRevision(input) == nil, "a file the process can stat but can no longer read cannot be reused")
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path)
        }
        let link = dir.appending(path: "link")
        try fm.createSymbolicLink(at: link, withDestinationURL: input)
        c.expect(ExportRevision(link) == nil, "a symbolic link is never trusted as a regular original")
        c.expect(!ExportRevision.availableForDraft(link), "a link cannot start a draft of the next file")
    } catch {
        c.expect(false, "APFS scratch check failed: \(error)")
    }
}
