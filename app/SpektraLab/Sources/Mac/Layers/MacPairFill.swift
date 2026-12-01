//  MacPairFill.swift — the one way a frame gets into a half-frame pair's hole on the Mac: Add Frame's picker, the
//  pair's second frame from Make Half-Frame Pair, and a picture dropped on the empty half (design/2.5.0/DESIGN.md §4).
//
//  **One mutation.** Every fill is `AppServices.changePair { piece.fill(side, …) }`, called once: one step of Undo on
//  the page (or the library's history with none open), one develop asked, the pair's file written once
//  (`CatalogSourcesStore.pairKept`). The picker and the drop differ only in what they resolve first.
//
//  **A drop is a function of its payload** (`drop`): everything after "this payload arrived over this half" runs here,
//  so `MacPairEntryCheck` can hand it a payload and read what happened, where no pointer can be posted. The drop's
//  eligibility (`MacPairDropRule`) is asked twice: before the asynchronous resolve (the picture's frame, made for a
//  picture never opened, as Develop makes one) and again after it, on the main actor with no suspension between the
//  check and the fill. So of two drops racing for one half the first fills it and the second is refused as filled;
//  a pair closed or removed meanwhile, a source changed, an export begun (AGENTS.md trap 34) all refuse it then.

import Foundation

@MainActor
enum MacPairFill {
    /// `photo` into `pairID`'s `side`. `emptyOnly`: the half must be empty (a drop, Add Frame); false lets the picker's
    /// Replace put another frame in its place. Nil when filled; the refusal otherwise, with nothing changed.
    @discardableResult
    static func fill(_ pairID: LibraryFrame.ID, _ side: HalfFramePair.Side, with photo: LibraryFrame.ID, model: AppServices,
                     emptyOnly: Bool) -> MacPairDropRefusal? {
        guard let pair = model.library.frame(pairID)?.pair else { return .noPair }
        if emptyOnly, pair[side] != nil { return .filled }
        // Trap 34: an export batch reading the pair must not have its piece moved under the file being written.
        if model.historyRefusal(pairID) != nil { return .exporting }
        guard let frame = model.library.frame(photo) else { return .unreadable(L("This picture cannot be opened")) }
        guard !frame.isComposite else { return .composite }
        model.changePair(pairID) { piece, look in
            piece.fill(side, with: PairStart.hole(for: frame), look: &look.params)
        }
        return nil
    }

    /// The half `side` of `pairID` as a drag over it finds it now. `source`: the library the pair belongs to — its row's
    /// (`homes`), else the one the browser shows.
    static func target(_ pairID: LibraryFrame.ID, _ side: HalfFramePair.Side, model: AppServices) -> MacPairDropTarget {
        let pair = model.library.frame(pairID)?.pair
        let store = model.macLibrary
        return MacPairDropTarget(pairExists: pair != nil, slotEmpty: pair.map { $0[side] == nil } ?? false,
                                 source: homes[pairID] ?? store.selectedSourceID,
                                 exportHolds: model.historyRefusal(pairID) != nil)
    }

    /// Why `drag` cannot fill the half now, or nil: what the half draws while the drag is over it.
    static func hover(_ drag: MacPictureDrag?, on pairID: LibraryFrame.ID, _ side: HalfFramePair.Side, model: AppServices) -> MacPairDropRefusal? {
        learnHome(pairID)
        return MacPairDropRule.refusal(drag, target: target(pairID, side, model: model))
    }

    /// What a drop did: nil when it filled the half, the refusal otherwise.
    typealias Resolve = @MainActor (MacImage.ID) async throws -> LibraryFrame.ID?

    /// **The drop**: `drag` arrived over `pairID`'s `side`. The picture's frame is resolved (made, for a picture never
    /// opened in Develop), then the half is asked again and filled. `resolve` is the store's `frames(for:focus:)` unless
    /// a check hands another (one that waits, to race two drops).
    @discardableResult
    static func drop(_ drag: MacPictureDrag?, on pairID: LibraryFrame.ID, _ side: HalfFramePair.Side, model: AppServices,
                     resolve: Resolve? = nil) async -> MacPairDropRefusal? {
        if let refusal = MacPairDropRule.refusal(drag, target: target(pairID, side, model: model)) { return say(refusal, pairID, side) }
        guard let drag, let picture = drag.pictures.first else { return say(.notOne, pairID, side) }
        await loadHome(pairID)
        let id = MacImage.ID(source: drag.source, image: picture.image, variant: picture.variant)
        let frame: LibraryFrame.ID?
        do {
            frame = try await (resolve ?? { id in try await model.macLibrary.frames(for: [id], focus: id).frames[id] })(id)
        } catch MacLibraryError.offline(_) {
            return say(.notConnected, pairID, side)
        } catch {
            return say(.unreadable(error.localizedDescription), pairID, side)
        }
        // Asked again, after the wait: no suspension from here to the fill.
        if let refusal = MacPairDropRule.refusal(drag, target: target(pairID, side, model: model)) { return say(refusal, pairID, side) }
        guard let frame else { return say(.unreadable(L("This picture cannot be opened")), pairID, side) }
        let refused = fill(pairID, side, with: frame, model: model, emptyOnly: true)
        Log.note(.library, "mac pair: dropped", ["pair": pairID.uuidString, "side": side == .left ? "left" : "right",
                                                 "filled": refused == nil, "refused": refused.map { "\($0)" } ?? ""])
        return refused
    }

    private static func say(_ refusal: MacPairDropRefusal, _ pairID: LibraryFrame.ID, _ side: HalfFramePair.Side) -> MacPairDropRefusal {
        Log.note(.library, "mac pair: drop refused", ["pair": pairID.uuidString, "side": side == .left ? "left" : "right", "why": "\(refusal)"])
        return refusal
    }

    // MARK: the library a pair belongs to

    /// Each pair's library, as its row's record says (`MacLibrary/pairs.json`, `MacPairRows.swift`): read off the main
    /// actor, once a pair is first asked about, so a drag's hover reads only memory.
    private(set) static var homes: [LibraryFrame.ID: MacSource.ID] = [:]
    private static var learning: Set<LibraryFrame.ID> = []

    private static func learnHome(_ pairID: LibraryFrame.ID) {
        guard homes[pairID] == nil, learning.insert(pairID).inserted else { return }
        Task { await loadHome(pairID) }
    }

    private static func loadHome(_ pairID: LibraryFrame.ID) async {
        guard homes[pairID] == nil else { return }
        let key = pairID.uuidString
        let source = await Task.detached(priority: .userInitiated) { CatalogSourcesStore.readPairRecord().placed[key]?.source }.value
        if let source { homes[pairID] = source }
        learning.remove(pairID)
    }
}
