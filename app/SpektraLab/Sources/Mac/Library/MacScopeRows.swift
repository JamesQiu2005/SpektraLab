//  MacScopeRows.swift — a folder's or a collection's rows read on their own, for the half-frame pair's picker
//  (design/2.5.0/DESIGN.md §4; `Mac/Layers/MacPairPicker.swift`).
//
//  The browser's rows (`images`) are the selected collection **as filtered and searched**, paged by 1,000. The pair's
//  picker needs a scope that is a real folder or collection of the source, whatever the browser's filter says, and in
//  the browser's order: so it asks the helper itself, with the browser's sort, direction and Include Subfolders and
//  none of its filters, a page at a time. Nothing here touches the browser's own rows, its query or its generation:
//  the picker reading the folder never moves the grid.

import Foundation

extension CatalogSourcesStore {
    /// A scope of the source the browser shows: one collection, or the whole source (`collection` nil), in the browser's
    /// order.
    struct ScopeQuery: Equatable, Sendable {
        var source: MacSource.ID
        var collection: MacCollection.ID?
        var recursive: Bool
        var sort: MacImageQuery.Sort
        var descending: Bool
    }

    /// The scope `collection` of the shown source, ordered as the browser orders (nil: the whole source). Nil where the
    /// source has no helper library behind it.
    func scopeQuery(collection: MacCollection.ID?) -> ScopeQuery? {
        guard let s = selectedSource, s.isHelperBacked else { return nil }
        // A volume's row is one the tree makes up (`volume:`): the helper has no such collection, so it is no scope.
        if let collection, collection.hasPrefix("volume:") { return nil }
        return ScopeQuery(source: s.id, collection: collection, recursive: query.includeSubfolders, sort: query.sort,
                          descending: query.descending)
    }

    private func libraryQuery(_ q: ScopeQuery) -> LibraryQuery {
        var l = LibraryQuery()
        l.collection = q.collection
        l.recursive = q.recursive
        l.sort = LibraryQuery.Sort(rawValue: q.sort.rawValue) ?? .captured
        l.descending = q.descending
        l.full = true
        l.checkFiles = true
        return l
    }

    /// One page of a scope: its cells (one per variant, as the grid lays them, none left out by a filter), how many of
    /// the helper's images they are (the next page's offset moves by that), and the scope's count of images.
    func scopePage(_ q: ScopeQuery, offset: Int, limit: Int) async throws -> (cells: [MacImage], images: Int, total: Int) {
        guard let s = sources.first(where: { $0.id == q.source }) else { throw MacLibraryError.noSource }
        let h = try await handle(s)
        let page = try await client.images(h, libraryQuery(q), offset: offset, limit: limit)
        refreshFrameIndex()
        let cells = page.images.flatMap { i -> [MacImage] in
            guard i.variants.count > 1 else { return [row(i, variant: i.variants.first, number: 1, source: s, many: false)] }
            return i.variants.enumerated().map { row(i, variant: $0.element, number: $0.offset + 1, source: s, many: true) }
        }
        return (cells, page.images.count, page.total)
    }

    /// Whether the scope holds the helper's image `image`.
    func scopeHolds(_ q: ScopeQuery, image: String) async throws -> Bool {
        guard let s = sources.first(where: { $0.id == q.source }) else { return false }
        let h = try await handle(s)
        var l = libraryQuery(q)
        l.images = [image]
        l.full = false
        return try await client.images(h, l, offset: 0, limit: 1).total > 0
    }

    /// The shown source's image at `url` (its helper uuid), or nil where the source holds no such file.
    func helperImage(at url: URL) async throws -> String? {
        guard let s = selectedSource, s.isHelperBacked else { return nil }
        let h = try await handle(s)
        return try await client.lookup(h, paths: [url]).results.first { $0.found }?.match?.image
    }

    /// The folder of the shown source's tree whose folder is `folder` itself (not one above it): the anchor's own.
    func folderCollection(at folder: URL) -> MacCollection? {
        let want = (folder.standardizedFileURL.path as NSString).standardizingPath
        func find(_ rows: [MacCollection]) -> MacCollection? {
            for c in rows {
                if c.kind == .folder, !c.id.hasPrefix("volume:"),
                   let p = c.folder.map({ ($0.standardizedFileURL.path as NSString).standardizingPath }), p == want { return c }
                if let hit = find(c.children) { return hit }
            }
            return nil
        }
        return find(tree.folders)
    }
}
