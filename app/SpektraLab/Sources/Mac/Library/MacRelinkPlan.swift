//  MacRelinkPlan.swift — Locate Missing Originals' rules (design/2.5.0/DESIGN.md §3), with nothing of the app in them:
//  which folder a missing picture is located by, what a folder's relink moves, what is refused before anything is
//  written, and what the chosen folder holds. `MacRelink.swift` asks the helper and the frames; `tools/relink_selftest.swift`
//  holds these rules alone and is red on each one broken.
//
//  What the helper does (spklib `Library::relink_location`, read 2026-11-25), and so what is left to this file:
//  - It checks only that the location is in the library, that it is `absolute` (a location inside the library moves
//    with it), and that the new path is a folder. **It never looks for a picture**: a folder of anything at all is
//    accepted. So the app looks first, at each picture's own name under the chosen folder (`verify`), and a folder in
//    which none is found is refused here.
//  - One call is one SQLite transaction over SpektraLab's own column (`relinked_dir`): Capture One's root and path are
//    never written, and a failed call changes nothing.
//  - With `all_matching` (its default) it also moves every location under the *changed prefix*: the trailing names the
//    old and the new folder share are stripped first, so `/Users/a/Pictures/Trip` → `/Volumes/B/Pictures/Trip` moves
//    everything under `/Users/a`, connected or not. The app always sends `all_matching: false` and moves the folder and
//    the folders inside it itself, one location at a time (`moves`): a person's choice of one folder moves that folder.
//  - It does not refuse a folder that is already another location's, the old folder itself, or one inside the old
//    folder; two locations of one folder would list each picture twice. Those are refused here (`refusal`).
//
//  Paths are compared as the store joins frames to rows: standardised and in Unicode's composed form (`key`), so a
//  name typed on another file system (decomposed accents, Korean, Japanese) is the same folder.

import Foundation

enum MacRelinkPlan {
    /// A location as `locations.list` gives it.
    struct Location: Sendable, Equatable {
        var uuid: String
        /// Resolved: the folder the helper reads it at now.
        var dir: String
        var online: Bool
        var relinked: Bool
        /// Only an absolute location can be relinked (`base` == "absolute").
        var absolute: Bool
        var imageCount: Int
    }

    /// One location's change: `from` its folder now, `to` the chosen one's counterpart.
    struct Move: Sendable, Equatable {
        var location: String
        var from: String
        var to: String
    }

    /// What is refused before the helper is asked.
    enum Refusal: Equatable, Sendable {
        /// The chosen folder is where the folder is listed now.
        case sameFolder
        /// The chosen folder is inside the folder's old place.
        case insideOldFolder
        /// A location inside the library (a session's own folders, a catalog's Originals) moves with the library.
        case inLibrary
        /// A folder the move would land on is already another location of this library.
        case belongsToAnother(String)
        /// The chosen folder is not a folder (gone since it was chosen: a disk ejected).
        case notAFolder
        /// The folder is connected again: nothing to relink.
        case connected
    }

    /// What the chosen folder holds of a folder's pictures.
    struct Finding: Sendable, Equatable {
        var found: Int
        var total: Int
        /// The first few names not found, for the log.
        var notFound: [String]
        var missing: Int { total - found }
    }

    /// A picture of the folder, as the helper lists it: its folder now and its own name.
    struct Picture: Sendable, Equatable {
        var dir: String
        var name: String
    }

    // MARK: paths

    static func key(_ path: String) -> String {
        var p = (path as NSString).standardizingPath.precomposedStringWithCanonicalMapping
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// `child` strictly inside `ancestor`.
    static func isUnder(_ ancestor: String, _ child: String) -> Bool {
        let a = key(ancestor), c = key(child)
        guard a != c else { return false }
        if a == "/" { return c.hasPrefix("/") && c.count > 1 }
        return c.hasPrefix(a + "/")
    }

    /// `path` under `from`, put under `to` instead: the same path below.
    static func moved(_ path: String, from: String, to: String) -> String {
        let p = key(path), f = key(from)
        guard p != f else { return key(to) }
        guard isUnder(f, p) else { return p }
        let rest = String(p.dropFirst(f == "/" ? 1 : f.count + 1))
        return (key(to) as NSString).appendingPathComponent(rest)
    }

    // MARK: rows

    /// The location of the folder `dir`, if the library has one there.
    static func location(ofDir dir: String, in locations: [Location]) -> Location? {
        let k = key(dir)
        return locations.first { key($0.dir) == k }
    }

    /// The row a missing picture in `dir` is located by: its folder's location, lifted to the outermost location above it
    /// that is not connected either, so that pictures in `Trip/Day 1` and `Trip/Day 2` are one row, `Trip`, and choosing
    /// where `Trip` is now finds both. Nil where its folder is no location (a picture the library has no folder for).
    static func row(forDir dir: String, in locations: [Location]) -> Location? {
        guard var best = location(ofDir: dir, in: locations) else { return nil }
        for l in locations where !l.online && l.absolute && isUnder(l.dir, best.dir) && isUnder(l.dir, dir) {
            if key(l.dir).count < key(best.dir).count { best = l }
        }
        return best
    }

    /// A folder's location and every location inside it, the folder first, then outward-in by depth: what one relink of
    /// it moves. A location inside it that is connected (relinked elsewhere already resolves elsewhere and is not
    /// inside) moves too: it is a folder under the old one that the person moved with it.
    static func family(of root: Location, in locations: [Location]) -> [Location] {
        let inside = locations.filter { $0.uuid != root.uuid && $0.absolute && isUnder(root.dir, $0.dir) }
            .sorted { key($0.dir).count < key($1.dir).count }
        return [root] + inside
    }

    /// The moves of relinking `root` to `newRoot`: the folder itself, and each folder inside it whose counterpart under
    /// `newRoot` is a folder (`isDirectory`). One that is not there is left where it was, missing as before, never pointed
    /// at a place that does not exist.
    static func moves(root: Location, to newRoot: String, in locations: [Location], isDirectory: (String) -> Bool) -> [Move] {
        var out: [Move] = []
        for l in family(of: root, in: locations) {
            let to = moved(l.dir, from: root.dir, to: newRoot)
            if l.uuid != root.uuid, !isDirectory(to) { continue }
            out.append(Move(location: l.uuid, from: key(l.dir), to: to))
        }
        return out
    }

    /// Why `root` cannot be relinked to `newRoot`, before anything is written; nil, it can.
    static func refusal(root: Location, to newRoot: String, in locations: [Location], isDirectory: (String) -> Bool) -> Refusal? {
        if root.online { return .connected }
        if !root.absolute { return .inLibrary }
        if key(newRoot) == key(root.dir) { return .sameFolder }
        if isUnder(root.dir, newRoot) { return .insideOldFolder }
        guard isDirectory(newRoot) else { return .notAFolder }
        let mine = Set(family(of: root, in: locations).map(\.uuid))
        let others = Dictionary(locations.filter { !mine.contains($0.uuid) }.map { (key($0.dir), $0.dir) }, uniquingKeysWith: { a, _ in a })
        for m in moves(root: root, to: newRoot, in: locations, isDirectory: isDirectory) {
            if let taken = others[key(m.to)] { return .belongsToAnother(taken) }
        }
        return nil
    }

    // MARK: verifying

    /// Where a picture is read after `moves`; nil where its folder is not moved (it stays where it was).
    static func newPath(of p: Picture, moves: [Move]) -> String? {
        let k = key(p.dir)
        guard let m = moves.first(where: { $0.from == k }) else { return nil }
        return (m.to as NSString).appendingPathComponent(p.name)
    }

    /// The folder's pictures looked for at their own names under the moves (`exists`: a file is there). Nil if cancelled.
    /// A picture whose folder inside is not there counts as not found. Off the main actor: a folder of thousands is a
    /// thousand `stat`s, and the caller's task can be cancelled between any two.
    static func verify(_ pictures: [Picture], moves: [Move], exists: (String) -> Bool, cancelled: () -> Bool = { false }) -> Finding? {
        var found = 0
        var notFound: [String] = []
        for (i, p) in pictures.enumerated() {
            if i % 64 == 0, cancelled() { return nil }
            if let path = newPath(of: p, moves: moves), exists(path) {
                found += 1
            } else if notFound.count < 20 {
                notFound.append(p.name)
            }
        }
        return Finding(found: found, total: pictures.count, notFound: notFound)
    }
}
