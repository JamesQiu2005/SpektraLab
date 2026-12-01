// relink_selftest.swift — Locate Missing Originals' rules (Sources/Mac/Library/MacRelinkPlan.swift; design/2.5.0/DESIGN.md
// §3), alone: which folder a missing picture is located by, what one folder's relink moves, what is refused before the
// helper is asked, and what a chosen folder is found to hold, on a real folder tree in a scratch directory (names that
// need escaping, decomposed Unicode, nested folders, thousands of pictures, cancellation).
//
// The app's own check (`tools/relink_check.sh`, `MacRelinkCheck`) runs the same rules against the helper and the frames.

import Foundation

@main enum RelinkSelftest {
    static var count = 0
    static func hold(_ ok: Bool, _ what: String) {
        guard ok else { print("FAIL: \(what)"); exit(1) }
        count += 1
    }

    typealias P = MacRelinkPlan
    static func loc(_ uuid: String, _ dir: String, online: Bool = false, absolute: Bool = true, relinked: Bool = false, n: Int = 1) -> P.Location {
        P.Location(uuid: uuid, dir: dir, online: online, relinked: relinked, absolute: absolute, imageCount: n)
    }

    static func main() {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("relink-selftest-\(getpid())")
        try? fm.removeItem(at: scratch)
        defer { try? fm.removeItem(at: scratch) }

        // Paths: one folder whatever the form it is written in.
        let nfc = "/Volumes/Disk/Caf\u{E9}", nfd = "/Volumes/Disk/Cafe\u{301}"
        hold(P.key(nfc) == P.key(nfd), "a decomposed name is the same folder")
        hold(P.key("/a/b/") == "/a/b" && P.key("/a//b") == "/a/b" && P.key("/") == "/", "trailing and doubled slashes are one folder")
        hold(P.isUnder("/a/b", "/a/b/c") && !P.isUnder("/a/b", "/a/bc") && !P.isUnder("/a/b", "/a/b"),
             "inside is strictly inside, by whole names")
        hold(P.isUnder("/", "/a") && !P.isUnder("/a", "/"), "everything is inside the root")
        hold(P.moved("/old/Trip/Day 1", from: "/old/Trip", to: "/new/Trip") == "/new/Trip/Day 1", "a folder inside moves with it")
        hold(P.moved("/old/Trip", from: "/old/Trip", to: "/new/T") == "/new/T", "the folder itself moves to the chosen one")
        hold(P.moved("/old/Tripod", from: "/old/Trip", to: "/new") == "/old/Tripod", "a folder beside it with a longer name stays")

        // Rows: a missing picture is located by the outermost missing folder above it.
        let trip = loc("trip", "/Volumes/Old SSD/Trip", n: 2)
        let day1 = loc("day1", "/Volumes/Old SSD/Trip/Day 1", n: 5)
        let day2 = loc("day2", "/Volumes/Old SSD/Trip/Day 2", n: 4)
        let beside = loc("beside", "/Volumes/Old SSD/Tripod", n: 3)
        let here = loc("here", "/Users/me/Pictures", online: true, n: 7)
        let inside = loc("inside", "/Users/me/Pictures/2026", online: true, n: 1)
        let pkg = loc("pkg", "/Users/me/Cat.spkcatalog/Originals", absolute: false, n: 1)
        let all = [trip, day1, day2, beside, here, inside, pkg]
        hold(P.row(forDir: "/Volumes/Old SSD/Trip/Day 1", in: all)?.uuid == "trip", "a picture in Trip/Day 1 is located by Trip")
        hold(P.row(forDir: "/Volumes/Old SSD/Tripod", in: all)?.uuid == "beside", "a folder beside is its own row")
        hold(P.row(forDir: "/Users/me/Pictures/2026", in: all)?.uuid == "inside", "a connected folder is never lifted to its parent")
        hold(P.row(forDir: "/nowhere", in: all) == nil, "a folder the library has no location for has no row")
        hold(P.row(forDir: "/Volumes/Old SSD/Trip/Day 1/", in: all)?.uuid == "trip", "a trailing slash finds the same row")
        hold(P.family(of: trip, in: all).map(\.uuid) == ["trip", "day1", "day2"], "a folder's family is itself, then the folders inside it")
        hold(!P.family(of: trip, in: all).contains { $0.uuid == "beside" }, "Tripod is not inside Trip")

        // The disk, as the person moved it: /New/Trip with Day 1 and not Day 2; and other folders.
        let newTrip = scratch.appendingPathComponent("New Disk/Trip")
        let odd = "Day 1"
        try! fm.createDirectory(at: newTrip.appendingPathComponent(odd), withIntermediateDirectories: true)
        let taken = scratch.appendingPathComponent("Taken")
        try! fm.createDirectory(at: taken.appendingPathComponent("Day 1"), withIntermediateDirectories: true)
        func isDir(_ p: String) -> Bool { var d: ObjCBool = false; return fm.fileExists(atPath: p, isDirectory: &d) && d.boolValue }
        let moves = P.moves(root: trip, to: newTrip.path, in: all, isDirectory: isDir)
        hold(moves.map(\.location) == ["trip", "day1"], "Day 2, not there under the chosen folder, is not moved (\(moves.map(\.location)))")
        hold(moves.first?.to == P.key(newTrip.path) && moves.last?.to == P.key(newTrip.appendingPathComponent(odd).path),
             "each folder moves to its own counterpart")

        // Refused before the helper is asked.
        hold(P.refusal(root: trip, to: newTrip.path, in: all, isDirectory: isDir) == nil, "the moved folder can be relinked")
        hold(P.refusal(root: here, to: newTrip.path, in: all, isDirectory: isDir) == .connected, "a connected folder is not relinked")
        hold(P.refusal(root: pkg, to: newTrip.path, in: all, isDirectory: isDir) == .inLibrary, "a folder inside the library moves with it")
        hold(P.refusal(root: trip, to: "/Volumes/Old SSD/Trip/", in: all, isDirectory: { _ in true }) == .sameFolder,
             "the old place itself is refused")
        hold(P.refusal(root: trip, to: "/Volumes/Old SSD/Trip/Day 9", in: all, isDirectory: { _ in true }) == .insideOldFolder,
             "a folder inside the old place is refused")
        hold(P.refusal(root: trip, to: scratch.appendingPathComponent("gone").path, in: all, isDirectory: isDir) == .notAFolder,
             "a folder that is not there is refused")
        // Taken: the chosen folder is another location's, or one of the folders inside it would land on one.
        let takenLoc = loc("taken", taken.path, online: true, n: 9)
        let takenDay = loc("takenDay", taken.appendingPathComponent("Day 1").path, online: true, n: 2)
        hold(P.refusal(root: trip, to: taken.path, in: all + [takenLoc], isDirectory: isDir) == .belongsToAnother(taken.path),
             "a folder already in the catalog is refused")
        hold(P.refusal(root: trip, to: taken.path, in: all + [takenDay], isDirectory: isDir) == .belongsToAnother(takenDay.dir),
             "a folder inside that would land on another location is refused")
        hold(P.refusal(root: trip, to: newTrip.path, in: all + [takenLoc, takenDay], isDirectory: isDir) == nil,
             "another location elsewhere refuses nothing")
        // Back to where it first was: a folder relinked once, its new place gone, chosen at its first place again.
        let wasMoved = loc("was", newTrip.path + "-gone", relinked: true)
        hold(P.refusal(root: wasMoved, to: newTrip.path, in: [wasMoved], isDirectory: isDir) == nil, "relinking back to an earlier place is allowed")

        // Verifying: each picture at its own name.
        let names = ["DSC_0001.NEF", "a b %20 #?.ARW", "Caf\u{E9} \u{65E5}\u{672C}.DNG", "x'y\"z.jpg"]
        for n in names { fm.createFile(atPath: newTrip.appendingPathComponent(n).path, contents: Data([1])) }
        fm.createFile(atPath: newTrip.appendingPathComponent(odd).appendingPathComponent("d1.NEF").path, contents: Data([1]))
        var pics = names.map { P.Picture(dir: trip.dir, name: $0) }
        pics.append(.init(dir: day1.dir, name: "d1.NEF"))
        pics.append(.init(dir: day1.dir, name: "gone.NEF"))
        pics.append(.init(dir: day2.dir, name: "d2.NEF"))
        let f = P.verify(pics, moves: moves, exists: { fm.fileExists(atPath: $0) })!
        hold(f.found == 5 && f.total == 7 && f.missing == 2, "5 of 7 found: escaping names, nested; a gone one and Day 2's stay missing (\(f))")
        hold(Set(f.notFound) == ["gone.NEF", "d2.NEF"], "the ones not found are named")
        // Decomposed in the catalog, composed on disk (or the other way): found.
        let decomposed = P.Picture(dir: trip.dir, name: "Cafe\u{301} \u{65E5}\u{672C}.DNG")
        hold(P.verify([decomposed], moves: moves, exists: { fm.fileExists(atPath: $0) })?.found == 1, "a decomposed name is found")
        hold(P.verify(pics, moves: [], exists: { _ in true })?.found == 0, "with no move nothing is found")
        hold(P.newPath(of: pics[0], moves: moves) == P.key(newTrip.path) + "/DSC_0001.NEF", "a picture's new place is its folder's")

        // Thousands, off the main thread, and cancelled half way.
        let many = (0..<6000).map { P.Picture(dir: trip.dir, name: String(format: "IMG_%05d.CR3", $0)) }
        for p in many.prefix(3000) { fm.createFile(atPath: newTrip.appendingPathComponent(p.name).path, contents: nil) }
        let t0 = Date()
        let big = P.verify(many, moves: moves, exists: { fm.fileExists(atPath: $0) })!
        let took = Date().timeIntervalSince(t0)
        hold(big.found == 3000 && big.total == 6000 && big.notFound.count == 20, "3,000 of 6,000 found, the first 20 missing named")
        var asked = 0
        let stopped = P.verify(many, moves: moves, exists: { _ in true }, cancelled: { asked += 1; return asked > 10 })
        hold(stopped == nil && asked == 11, "a cancelled look stops between pictures and finds nothing (\(asked))")
        print("relink_selftest: \(count) checks passed (6,000 pictures looked for in \(String(format: "%.2f", took)) s)")
    }
}
