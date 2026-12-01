//  MacSourceFolders.swift — the folders any SpektraLab catalog or session keeps in step, for Settings › Library
//  (design/2.5.0/DESIGN.md §2: "Folders kept in step is listed for every catalog or session that has any, not only
//  the one the library shows").
//
//  The store holds the shown source's folders (`watchedFolders`, read with its tree). Another catalog's are asked of
//  its own library here, once a page asks, with nothing selected and nothing else read: the helper opens the library
//  as it would to show it (`handle`), lists its folders (`folders.list`) and keeps the handle, as any source shown
//  once keeps its. A source that is away, in another SpektraLab or failed is not opened for it: its folders are not
//  known until it is shown, and the page lists none for it.

import Foundation

extension CatalogSourcesStore {
    /// The folders `id` keeps in step; nil where it keeps none of its own (not a SpektraLab catalog or session) or
    /// they cannot be read now.
    func keptFolders(of id: MacSource.ID) async -> [MacWatchedFolder]? {
        guard let s = sources.first(where: { $0.id == id }), s.acceptsFolders else { return nil }
        if id == selectedSourceID { return watchedFolders }
        switch s.status {
        case .offline, .inUse, .failed: return nil
        case .unknown, .ready, .busy: break
        }
        do {
            let h = try await handle(s)
            return try await client.watchedFolders(h).map {
                MacWatchedFolder(id: $0.folder, url: URL(fileURLWithPath: $0.path), collectionID: $0.collection,
                                 isOnline: $0.online, imageCount: $0.imageCount, syncedAt: Self.utc($0.syncedAt))
            }
        } catch {
            Log.note(.library, "mac settings: kept folders not read", ["source": s.id.uuidString, "error": error.localizedDescription])
            return nil
        }
    }
}
