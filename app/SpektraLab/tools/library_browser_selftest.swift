import Foundation

@main enum LibraryBrowserSelftest {
    static func main() {
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        var count = 0
        func hold(_ ok: Bool, _ what: String) {
            guard ok else { print("FAIL: \(what)"); exit(1) }
            count += 1
        }
        let locks = LibraryLocks(activeFrames: [a], queuedFrames: [b], queuedPictures: Set([c]))
        hold(locks.contains(picture: d, frame: a), "an agent preview can read the frame without a user batch")
        hold(locks.contains(picture: d, frame: b), "a second source may share the queued frame")
        hold(locks.contains(picture: c, frame: nil), "the export queue owns the picture before making its frame")
        hold(!locks.contains(picture: d, frame: nil), "unrelated unmaterialized pictures remain editable")
        let visit = LibraryVisit(source: a, revision: 10)
        hold(visit.matches(a, 10), "same source and revision")
        hold(!visit.matches(a, 12) && !visit.matches(b, 10), "switching away and back invalidates a pending action")
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = root.appendingPathComponent("Pairs", isDirectory: true)
        try! fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let recipe = folder.appendingPathComponent("A.spektrapair")
        let other = root.appendingPathComponent("B.spektrapair")
        let originalURL = folder.appendingPathComponent("C.NEF")
        let data = try! JSONSerialization.data(withJSONObject: ["spektralab": ["kind":"half_frame_pair","pair":a.uuidString]])
        for file in [recipe, other, originalURL] { try! data.write(to: file) }
        func clean(_ file: URL, _ frame: UUID) -> Bool {
            LibraryRecipe.pair.remove(file, folder: folder, id: frame.uuidString)
            return !fm.fileExists(atPath: file.path)
        }
        hold(!clean(other, a), "a stale outside path stays untouched")
        hold(!clean(originalURL, a), "an original in the recipe folder stays untouched")
        hold(!clean(recipe, b), "another frame owns the replacement")
        hold(clean(recipe, a), "a verified local recipe is removed")
        try! Data("picture".utf8).write(to: recipe)
        hold(!clean(recipe, a), "a non-recipe replacement survives")
        var browser = LibraryBrowser(selectedID: b)
        browser.start([a, b, c])
        hold(browser.selectedID == b, "one tap opens the chosen frame")
        browser.start([d, c])
        hold(browser.ids == [a, b, c] && browser.selectedID == b, "returning from Develop preserves browsing context")
        browser.select(c)
        hold(browser.selectedID == c, "swiping selects a neighbour")
        browser.select(d)
        hold(browser.selectedID == c, "a different collection cannot replace the selected frame")
        browser.reconcile([a, b, d])
        hold(browser.ids == [a, b] && browser.selectedID == b, "deleting the last frame selects the preceding neighbour")
        browser.reconcile([a, d])
        hold(browser.selectedID == a, "deleting again stays in the original collection")
        browser.reconcile([d])
        hold(browser.ids.isEmpty && browser.selectedID == nil, "an exhausted visit closes instead of opening an unrelated frame")
        var first = LibraryBrowser(selectedID: a)
        first.start([a, b, c]); first.reconcile([b, c])
        hold(first.selectedID == b, "deleting the first frame selects the next neighbour")
        var stale = LibraryBrowser(selectedID: d)
        stale.start([a, b]); hold(stale.selectedID == a, "a stale selection resolves inside the active collection")
        var batch = LibraryBrowser(selectedID: b)
        batch.start([a, b, c, d]); batch.reconcile([c, d])
        hold(batch.selectedID == c, "batch deletion chooses the next surviving neighbour in the original order")
        // Each successful rating removes the current cell from the unrated shelf.
        // The identity is a cell (including its variant), not an index into the new rows.
        let original = Array((0..<20).reversed())
        var unrated = original
        var current: Int? = original.first
        var rated: [Int] = []
        while let id = current, rated.count <= original.count {
            let step = RatingAdvance(order: unrated, selected: [id], enabled: true, typing: false)
            rated.append(id)
            unrated.removeAll { $0 == id }
            current = step?.next(in: Set(unrated))
        }
        hold(rated == original && unrated.isEmpty, "rate twenty once each, in the original descending order")
        let advance = RatingAdvance(order: [a, b, c, d], selected: [b], enabled: true, typing: false)
        hold(advance?.next(in: [d, a, c]) == c, "a resort does not change the next cell")
        hold(advance?.next(in: [a, d]) == d, "skip a neighbour that left the filter")
        hold(advance?.next(in: [a, b]) == nil, "stop instead of wrapping at the end")
        hold(RatingAdvance(order: [a, b], selected: [a, b], enabled: true, typing: false) == nil, "never advance a batch")
        hold(RatingAdvance(order: [a, b], selected: [a], enabled: true, typing: true) == nil, "a field keeps the keys")
        hold(RatingAdvance(order: [a, b], selected: [a], enabled: false, typing: false) == nil, "off keeps the selection")
        hold(RatingAdvance(order: [a, b], selected: [c], enabled: true, typing: false) == nil, "ignore stale selection")
        print("library browser: \(count) passed, 0 skipped")
    }
}
