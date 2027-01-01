// The grid, browser, Image menu and keyboard share the same library actions
// and presentations. Only a confirmed action *inside* Trash can move originals.

import SwiftUI

@MainActor @Observable
final class MacLibraryActions {
    static let shared = MacLibraryActions()

    var upgradeChange: LibraryAdjustment?
    var clockSelection: ClockSelection?
    var batchSelection: BatchEditSelection?

    func pasteCombination(_ clip: SettingsClip, frames: [LibraryFrame.ID], model: AppServices) {
        _ = paste(clip, onto: frames, model: model, stops: stops)
    }

    func completedBatch(_ count: Int, previews: [LibraryFrame.ID], model: AppServices) {
        feed(previews, model: model)
        say(Notice(said: L("Updated \(count) pictures")), for: .seconds(3))
    }

    /// Why something was refused: a pair that cannot be made, a picture that cannot be opened.
    var refusal: String?
    /// The refusal's title, where it is not "This picture cannot be opened" (a paste's); cleared with it.
    var refusalTitle: String?
    /// A pair just made: its frame, until its row lands in the library and is chosen there.
    var landing: LibraryFrame.ID?
    /// A double exposure's second exposure is being asked for, over the library (`SecondExposurePicker`).
    struct SecondExposure: Identifiable, Equatable {
        var first: LibraryFrame.ID
        var id: LibraryFrame.ID { first }
    }
    var secondExposure: SecondExposure?

    /// Keep fast, distinct keystrokes in order while the helper writes. Only the
    /// successful write of the current cell can give the next key a target.
    private final class RatingRun {
        var pending: [Int] = []
        var current: MacImage.ID
        var selectionRevision: UInt64
        let source: MacSource.ID?
        let collection: MacCollection.ID?
        let query: MacImageQuery

        @MainActor init(_ id: MacImage.ID, _ store: CatalogSourcesStore) {
            current = id
            selectionRevision = MacLibraryBrowser.shared.selectionRevision
            source = store.selectedSourceID
            collection = store.selectedCollectionID
            query = store.query
        }

        @MainActor func matches(_ store: CatalogSourcesStore) -> Bool {
            source == store.selectedSourceID && collection == store.selectedCollectionID
                && query == store.query && selectionRevision == MacLibraryBrowser.shared.selectionRevision
                && MacLibraryBrowser.shared.selection == [current]
                && !MacLibraryBrowser.shared.modal && !MacShortcutRegistry.shared.typing
        }
    }
    @ObservationIgnored private var ratingRun: RatingRun?

    func rate(_ stars: Int, ids: [MacImage.ID], model: AppServices) {
        let store = model.macLibrary
        guard let id = ids.first else { return }
        let run = RatingRun(id, store)
        guard model.settings.advanceAfterRating, ids.count == 1, run.matches(store) else {
            ratingRun = nil
            Task {
                do { try await store.setRating(stars, for: ids) }
                catch { refusal = error.localizedDescription }
            }
            return
        }
        if let active = ratingRun, active.matches(store) {
            active.pending.append(stars)
            return
        }
        ratingRun = run
        Task {
            defer { if ratingRun === run { ratingRun = nil } }
            let browser = MacLibraryBrowser.shared
            @MainActor func stillHere() -> Bool {
                ratingRun === run && model.settings.advanceAfterRating && run.matches(store)
            }
            // The first rating was explicitly addressed to this cell. Moving
            // elsewhere cancels navigation and queued keys, never that write.
            var queued: Int?
            while true {
                if stillHere(), store.images.last?.id == run.current, store.hasMore {
                    await store.loadMore()
                }
                let step = RatingAdvance(order: store.images.map(\.id), selected: [run.current],
                                         enabled: stillHere(), typing: browser.typing)
                // Paging can suspend after a queued key has acquired a target.
                guard queued == nil || step != nil else { return }
                let value = queued ?? stars
                do { try await store.setRating(value, for: [run.current]) }
                catch { refusal = error.localizedDescription; return }
                guard let step, stillHere() else { return }
                if !run.query.acceptsRating(value) {
                    await store.reload(keepingRows: true)
                    guard stillHere() else { return }
                }
                let visible = Set(store.images.map(\.id))
                guard let next = step.next(in: visible) else {
                    if !visible.contains(run.current) { browser.collectionChanged() }
                    return
                }
                browser.click(next, command: false, shift: false, in: store.images)
                browser.scrollTarget = next
                run.current = next
                run.selectionRevision = browser.selectionRevision
                guard !run.pending.isEmpty else { return }
                queued = run.pending.removeFirst()
            }
        }
    }

    // MARK: SpektraLab Trash

    struct LinkedWarning: Identifiable {
        let id = UUID()
        let source: MacSource
        let revision: Int
        var session: Bool { source.kind == .captureOneSession }
        var copyLabel: String {
            session ? L("Copy as Independent Session…") : L("Copy as Independent Catalog…")
        }
        var explanation: String {
            session
                ? L("SpektraLab can’t delete pictures from a linked Capture One session. Make an independent SpektraLab session with copies of all originals. The linked session stays unchanged.")
                : L("SpektraLab can’t delete pictures from a linked Capture One catalog. Make an independent SpektraLab catalog with copies of all originals. The linked catalog stays unchanged.")
        }
    }

    private(set) var linkedWarning: LinkedWarning?
    private(set) var trashReview: TrashReview?
    private(set) var trashBusy = false
    private(set) var presentedTrash: UUID?
    var trashModal: Bool { trashBusy || trashReview != nil || linkedWarning != nil }

    /// Every destructive entry point, including Empty on a linked session's
    /// empty Trash row, offers a copy. A linked source never gets a write.
    private func protectLinked(_ store: any MacLibraryData) -> Bool {
        guard let source = store.selectedSource, source.isReadOnly else { return false }
        linkedWarning = LinkedWarning(source: source, revision: store.sourceRevision)
        presentedTrash = linkedWarning?.id
        return true
    }

    /// Catalyst writes false before delivering a button's action. Hide
    /// only that alert. The action still needs its request and visit token.
    func hideTrash(_ id: UUID?) {
        if presentedTrash == id { presentedTrash = nil }
    }

    func cancelTrash(_ id: UUID? = nil) {
        guard id == nil || trashReview?.id == id || linkedWarning?.id == id else { return }
        presentedTrash = nil
        trashReview = nil
        linkedWarning = nil
    }

    func copyIndependent(_ warning: LinkedWarning, store: any MacLibraryData) {
        guard warning.id == linkedWarning?.id, !trashBusy else { return }
        cancelTrash()
        trashBusy = true
        Task {
            defer { trashBusy = false }
            if let why = await MacCatalogActions.copyIndependent(store, warning.source, revision: warning.revision) {
                refusalTitle = L("The independent copy could not be made")
                refusal = why
            }
        }
    }

    /// One routing decision for the context menu, Image menu and Delete key.
    /// No destructive operation outside the current Trash collection.
    func deleteKey(_ rows: [MacImage], store: any MacLibraryData) {
        let inside = store.tree.find(store.selectedCollectionID)?.kind == .trash
        guard !trashModal, rows.allSatisfy({ $0.id.source == store.selectedSourceID }) else { return }
        if rows.isEmpty {
            if inside && store.images.isEmpty { _ = protectLinked(store) }
            return
        }
        guard !protectLinked(store) else { return }
        if inside {
            let count = Set(rows.map(\.id.image)).count
            review(rows, count: count, store: store)
        } else {
            move(rows, trashed: true, store: store)
        }
    }

    func putBack(_ rows: [MacImage], store: any MacLibraryData) {
        guard !trashModal, !rows.isEmpty, !protectLinked(store) else { return }
        move(rows, trashed: false, store: store)
    }

    /// The first move is only a flag. Keep every variant, edit, history,
    /// album membership and file until the user confirms a system move.
    private func move(_ rows: [MacImage], trashed: Bool, store: any MacLibraryData) {
        let visit = LibraryVisit(source: rows.first?.id.source, revision: store.sourceRevision)
        let mutation = store.trashRevision
        let ids = Set(rows.map(\.id))
        guard visit.matches(store.selectedSourceID, store.sourceRevision),
              rows.allSatisfy({ $0.id.source == visit.source && $0.isTrashed != trashed }),
              ids.isSubset(of: MacLibraryBrowser.shared.visibleCaptures(store.images).map(\.id)) else {
            refusal = TrashScope.changed.localizedDescription
            return
        }
        trashBusy = true
        Task {
            defer { trashBusy = false }
            guard visit.matches(store.selectedSourceID, store.sourceRevision), mutation == store.trashRevision else { return }
            do { try await store.setTrashed(trashed, for: Array(ids)) }
            catch {
                if visit.matches(store.selectedSourceID, store.sourceRevision) { refusal = error.localizedDescription }
            }
        }
    }

    func askEmpty(_ row: MacCollection, store: any MacLibraryData) {
        guard !trashModal, row.kind == .trash, row.id == store.tree.fixed.first(where: { $0.kind == .trash })?.id,
              !protectLinked(store), let count = row.imageCount, count > 0 else { return }
        review(nil, count: count, store: store)
    }

    private func review(_ rows: [MacImage]?, count: Int, store: any MacLibraryData) {
        guard store.supportsSystemTrash else {
            refusalTitle = L("Some pictures could not be deleted")
            refusal = L("Update SpektraLab to move originals to macOS Trash.")
            return
        }
        guard let scope = TrashScope(store, selected: rows, count: count) else { return }
        trashBusy = true
        Task {
            defer { trashBusy = false }
            do {
                let review = try await store.reviewTrash(scope)
                if scope.matches(store) {
                    trashReview = review
                    presentedTrash = review.id
                }
            } catch {
                if scope.matches(store) {
                    refusalTitle = L("Some pictures could not be deleted")
                    refusal = error.localizedDescription
                }
            }
        }
    }

    func confirmTrash(_ review: TrashReview, store: any MacLibraryData) {
        guard review.id == trashReview?.id, !trashBusy else { return }
        cancelTrash()
        guard review.scope.matches(store) else { return }
        trashBusy = true
        Task {
            defer { trashBusy = false }
            do { try await store.moveToSystemTrash(review) }
            catch {
                refusalTitle = L("Some pictures could not be deleted")
                refusal = error.localizedDescription
            }
        }
    }

    private var albumStore: (any MacLibraryData)?
    private var albumRevision = 0
    private var albumID: MacCollection.ID?
    var confirmingAlbum = false
    func askDeleteAlbum(_ row: MacCollection, store: any MacLibraryData) {
        albumID = row.id
        albumStore = store
        albumRevision = store.sourceRevision
        confirmingAlbum = true
    }
    func deleteAlbum() {
        guard let id = albumID, let store = albumStore else { return }
        let revision = albumRevision
        albumStore = nil
        Task {
            do { try await store.deleteAlbum(id, revision: revision) }
            catch { refusal = error.localizedDescription }
        }
    }

    /// A half-frame pair's second frame is being asked for, over the library (`MacPairPicker`, 2.5.0 DESIGN §4): Make
    /// Half-Frame Pair on one picture. Nothing is made until it is answered: not the pair, not either frame.
    struct PairSecond: Identifiable, Equatable {
        var first: MacImage
        var id: MacImage.ID { first.id }
    }
    var pairSecond: PairSecond?

    /// 组成半格组 Make Half-Frame Pair, from a picture's menu (`MacLibraryPage.makePair` until
    /// 2026-10-26): the frames of the chosen pictures (made for those without, as Develop makes them),
    /// then `AppServices.makePair`. Two fill the holes in the library's order
    /// and the pair lands as a row beside them, chosen (`landing`); one asks for the second near it
    /// (`pairSecond`, `MacPairPicker`: the library's own rows, its folder first), which then opens the pair's darkroom.
    func makePair(_ images: [MacImage], store: any MacLibraryData, model: AppServices) {
        guard (1...2).contains(images.count), !images.contains(where: { $0.kind == .pair }) else { return }
        if images.count == 1, let first = images.first {
            pairSecond = PairSecond(first: first)
            return
        }
        Task {
            do {
                let (frames, _) = try await store.frames(for: images.map(\.id), focus: images[0].id)
                let ids = images.compactMap { frames[$0.id] }
                guard !ids.isEmpty, !ids.contains(where: { model.library.frame($0)?.isComposite != false }) else { return }
                if ids.count > 1 {
                    guard let pair = model.makePair(ids[0], ids[1]) else {
                        refusal = L("This half-frame pair could not be made.")
                        return
                    }
                    // The first picked is the left frame (R6): `makePair` lays two by the library's order.
                    if model.library.frame(pair)?.pair?.left?.frame != ids[0], ids[0] != ids[1] {
                        model.changePair(pair) { piece, look in piece.swap(look: &look.params) }
                    }
                    landing = pair
                }
            } catch {
                refusal = error.localizedDescription
            }
        }
    }

    /// The second frame was chosen for a pair that begins with `first` (`pairSecond`): `first`'s frame made, as
    /// Develop makes one, then the pair, which keeps `first` in its first hole (`PairWay.make`) and opens its darkroom.
    /// True when the pair was made.
    @discardableResult
    func makePair(from first: MacImage, with second: LibraryFrame.ID, store: any MacLibraryData, model: AppServices) async -> Bool {
        pairSecond = nil
        do {
            guard let made = try await store.frames(for: [first.id], focus: first.id).frames[first.id],
                  model.library.frame(made)?.isComposite == false,
                  PairWay.make(made, with: second, keepFilmEdge: false, model: model) != nil else {
                refusal = L("This half-frame pair could not be made.")
                return false
            }
            return true
        } catch {
            refusal = error.localizedDescription
            return false
        }
    }

    /// **合成 › 多重曝光** (PRD-D §3.6, LAYERS-SPEC §6.1): the chosen pictures' frames, then `AppServices.makeDouble`.
    /// `images` come **in the order they were picked** (`MacLibraryBrowser.picked`, R6): two make the double at
    /// once, the first picked its bottom, and it lands as a row, chosen; one asks for the second exposure
    /// (`secondExposure`, `SecondExposurePicker`), the double then beginning with it.
    func makeDouble(_ images: [MacImage], store: any MacLibraryData, model: AppServices) {
        guard (1...2).contains(images.count), !images.contains(where: { $0.kind == .pair }) else { return }
        Task {
            do {
                let (frames, _) = try await store.frames(for: images.map(\.id), focus: images[0].id)
                let ids = images.compactMap { frames[$0.id] }
                guard let first = ids.first, !ids.contains(where: { model.library.frame($0)?.isComposite != false }) else { return }
                if ids.count > 1 {
                    guard let double = model.makeDouble(ids[0], ids[1], keepsOrder: true) else {
                        refusal = L("This double exposure could not be made.")
                        return
                    }
                    await land(double, store: store)
                } else {
                    secondExposure = SecondExposure(first: first)
                }
            } catch {
                refusal = error.localizedDescription
            }
        }
    }

    /// The second exposure was chosen for a double that begins with `first`: made, and landed.
    func makeDouble(from first: LibraryFrame.ID, with second: LibraryFrame.ID, model: AppServices) {
        secondExposure = nil
        guard let double = model.makeDouble(first, second, beginsWithFirst: true) else {
            refusal = L("This double exposure could not be made.")
            return
        }
        Task { await land(double, store: MacLibraryUI.store(model)) }
    }

    /// A double just made is chosen where its row is. Its row is the helper's, in the catalog (`placeDouble`):
    /// a collection that does not hold it — an import's session, a filter — never shows it, and a piece made
    /// and nowhere to be seen reads as nothing having happened. Waited for a moment; then All Images.
    private func land(_ double: LibraryFrame.ID, store: any MacLibraryData) async {
        landing = double
        for _ in 0..<12 {
            try? await Task.sleep(for: .milliseconds(250))
            if landing == nil { return }
            if store.images.contains(where: { $0.develop?.frameID == double }) { return }
        }
        if store.selectedCollectionID != store.tree.defaultSelection { await store.select(collection: store.tree.defaultSelection) }
    }

    /// The library a pair's frames are judged by (`model.library`, the app's one store).
    private func isPair(_ id: LibraryFrame.ID, _ model: AppServices) -> Bool? {
        model.library.frame(id)?.isPair
    }

    // MARK: Copy and Paste Settings (the owner, 2026-11-05)

    /// ⌘C: the frame's settings into the clipboard with the groups last ticked on the Copy Settings sheet
    /// (`ClipboardGroup.remembered`), and no sheet. Capture One's ⇧⌘C copies at once too, with the groups
    /// its Adjustments Clipboard tool has ticked; here the ticks are changed on the sheet, which ⇧⌘C and
    /// the menus' Copy Settings open.
    func copySettings(of frameID: LibraryFrame.ID, model: AppServices) {
        model.copySettings(of: frameID, groups: ClipboardGroup.remembered())
    }

    /// What the last paste onto pictures that are not open says, for a while: in the sidebar's activity
    /// line (图库) and in the info strip under the picture while several are chosen (all three modes).
    /// Their tiles keep their old develop until each is opened or exported (the Mac's rule, below), so
    /// without it a paste of Light alone onto nine frames changes nothing on screen (the review, 2026-11-05).
    private(set) var notice: Notice?
    /// A notice: what was done, and what to expect of it, which a narrow strip leaves off whole.
    struct Notice: Equatable {
        var said: String
        var more: String?
        var line: String { more.map { said + " " + $0 } ?? said }
    }
    private var noticeShown: Task<Void, Never>?
    /// A paste that is making frames, until it has pasted onto them. Another paste waits behind it for the
    /// pictures that still have no frame (`pasteSettings`).
    private var making: Task<Void, Never>?
    /// How many pictures the pastes in flight are making frames for (the notice's "Pasting…" line).
    private var makingCount = 0

    /// Paste Settings onto every one of `images` (the owner, 2026-11-05: "if multiple images is selected,
    /// pasting would mean pasting the copied setting to all selected images"), from a cell's menu or ⌘V,
    /// in 图库, 冲洗 and 编辑 alike. The clip is the one held at the press, whenever the paste lands.
    ///
    /// - The pictures that have a frame are pasted onto at once, in this event.
    /// - A picture SpektraLab has never opened has no frame to hold an edit: one is made for it, as
    ///   Develop and Export make theirs (`MacLibraryData.frames(for:focus:)`, one arrival, nothing
    ///   queued), `CatalogSourcesStore.carryLimit` at a time — a carry's limit, so ⌘A ⌘V over a catalog of
    ///   800 never-opened pictures pastes onto all 800 (the review, 2026-11-05: it pasted onto none, and
    ///   said Develop's "Choose 500 pictures…"). Each batch is pasted onto as its frames arrive.
    /// - One paste makes frames at a time: a second one (⌘V again while 200 RAWs are probed, the menu and
    ///   then the key) waits for the first and finds the frames it made, so no file gets two frames.
    /// - An offline picture without a frame is left out, and one that cannot be read; each said so.
    /// - A frame whose develop page is open is pasted through its session, so the page moves with it and
    ///   one Undo takes it back (the bar's Paste); every other is pasted in the library, which saves it.
    /// - Each frame pasted onto outside a page has its preview developed again (the owner, 2026-11-05:
    ///   a tile that kept the old picture until it was opened "would make user wonder what is actually
    ///   happening"). A paste is a person's act on those frames, `DevelopCause.asked` — the 2026-10-24
    ///   rule is against develops nobody asked for (an import, a launch, a sweep), not against this.
    ///   One `importDevelop` at the preview tier each, in the order pasted, priority 5: behind the
    ///   page's edits, Edit's render, an export and the cards; one at a time, each yielding to a page
    ///   edit (`RenderQueue`). Opening one cancels its own (`OpenFrameSession.open`); a second paste
    ///   replaces the queued ones; Stop on the activity line takes them out (`stopPreviews`).
    func pasteSettings(onto images: [MacImage], store: any MacLibraryData, model: AppServices) {
        guard let clip = model.library.clipboard, !images.isEmpty else { return }
        if let line = clip.missingMaterialsLine {
            refusalTitle = L("Settings cannot be pasted")
            refusal = line
            return
        }
        let visit = LibraryVisit(source: images.first?.id.source, revision: store.sourceRevision)
        guard visit.matches(store.selectedSourceID, store.sourceRevision),
              images.allSatisfy({ $0.id.source == visit.source }) else { return }
        let locks = LibraryLocks(model)
        guard !images.contains(where: { locks.contains(picture: $0.id, frame: $0.develop?.frameID) }) else {
            refusalTitle = L("Settings cannot be pasted")
            refusal = L("Wait for export to finish.")
            return
        }
        var known: [LibraryFrame.ID] = []
        var frameless: [MacImage] = []
        for image in images {
            if let id = image.develop?.frameID, model.library.frame(id) != nil { known.append(id) } else { frameless.append(image) }
        }
        // The ones that have their frame (every one, the usual case in 冲洗/编辑): now.
        let generation = stops
        let pasted = paste(clip, onto: known, model: model, stops: generation)
        guard !frameless.isEmpty else { tell(pasted); return }
        let before = making
        makingCount += frameless.count
        say(Notice(said: L("Pasting settings onto \(makingCount) pictures…")), for: nil)
        making = Task { [weak self] in
            await before?.value
            await self?.make(frameless, visit: visit, clip: clip, pasted: pasted, store: store, model: model, stops: generation)
        }
    }

    /// The frames of `images`, made `carryLimit` at a time, each batch pasted onto as it arrives.
    private func make(_ images: [MacImage], visit: LibraryVisit, clip: SettingsClip, pasted: Pasted, store: any MacLibraryData, model: AppServices, stops generation: Int) async {
        var total = pasted
        var offline = 0, unreadable = 0
        var failure: String?
        var start = 0
        while start < images.count {
            guard visit.matches(store.selectedSourceID, store.sourceRevision) else { break }
            let batch = Array(images[start..<min(start + CatalogSourcesStore.carryLimit, images.count)])
            start += batch.count
            do {
                let made = try await store.frames(for: batch.map(\.id), focus: nil).frames
                guard visit.matches(store.selectedSourceID, store.sourceRevision) else { break }
                let locks = LibraryLocks(model)
                guard !batch.contains(where: { locks.contains(picture: $0.id, frame: made[$0.id]) }) else {
                    failure = L("Wait for export to finish.")
                    break
                }
                total += paste(clip, onto: batch.compactMap { made[$0.id] }, model: model, stops: generation)
                // Left out: offline when its file is not there, unreadable when it is (`adoptLibraryFiles`
                // makes no frame of a file it cannot probe).
                for image in batch where made[image.id] == nil {
                    if FileManager.default.fileExists(atPath: image.url.path) { unreadable += 1 } else { offline += 1 }
                }
            } catch {
                failure = error.localizedDescription
                break
            }
        }
        makingCount -= images.count
        tell(total)
        let lines = [failure,
                     offline > 0 ? L("\(offline) of the pictures are offline: they kept their settings.") : nil,
                     unreadable > 0 ? L("\(unreadable) of the pictures could not be read: they kept their settings.") : nil]
            .compactMap { $0 }
        if !lines.isEmpty {
            refusalTitle = L("Settings cannot be pasted")
            refusal = lines.joined(separator: "\n")
        }
    }

    /// How many frames one paste reached, how many of them through their open page, and how many previews
    /// it owes again (fed to the queue a few at a time, `feed`).
    struct Pasted {
        var frames = 0, paged = 0, developing = 0
        static func += (a: inout Pasted, b: Pasted) { a.frames += b.frames; a.paged += b.paged; a.developing += b.developing }
    }

    /// `stops`: how many Stops there had been when the paste was pressed. A Stop since leaves the rest of
    /// it undeveloped (a paste of 800 making its frames 500 at a time fed its second batch after a Stop):
    /// those frames are pasted, and marked out of date (`MacPreviewStaleness`) for Develop Previews.
    private func paste(_ clip: SettingsClip, onto frames: [LibraryFrame.ID], model: AppServices, stops generation: Int) -> Pasted {
        guard !frames.isEmpty else { return Pasted() }
        var library: Set<LibraryFrame.ID> = []
        for id in frames {
            if let session = model.openSession(id) {
                // Through the open page: one step of its history (PRD-F §3.3).
                session.recording(.paste, .paste(from: clip.sourceName)) { model.applyLook(clip, to: session) }
            } else { library.insert(id) }
        }
        let before = Dictionary(library.compactMap { id in model.library.frame(id).map { (id, $0.edit) } }, uniquingKeysWith: { a, _ in a })
        // One step of history on each frame the paste changed (`pasteOntoLibrary`).
        let redo = Set(model.pasteOntoLibrary(clip, onto: library))
        // What must be developed again: what `paste` says (a film-side change), and a frame with no develop
        // of its own whose edit the paste changed at all — Edit's layer alone has nothing to lie on there
        // (`Layer2Copies` copies a develop). In the order pasted (the grid's), so the tiles fill in order.
        var owed: [LibraryFrame.ID] = []
        var seen: Set<LibraryFrame.ID> = []
        for id in frames where library.contains(id) && seen.insert(id).inserted {
            // A pair too: `prepare` develops its two frames' piece, as the window's Select paste does.
            guard let f = model.library.frame(id) else { continue }
            let changed = before[id].map { $0 != f.edit } ?? false
            if redo.contains(id) || (changed && f.shownDevelop == nil) { owed.append(id) }
        }
        if generation != stops { owed = [] }
        feed(owed, model: model)
        #if DEBUG
        NSLog("[clipboard] pasted onto %ld frames (%ld through a page), %ld previews owed", frames.count, frames.count - library.count, owed.count)
        #endif
        return Pasted(frames: Set(frames).count, paged: frames.count - library.count, developing: owed.count)
    }

    /// Previews owed by pastes, not yet handed to the queue, in order.
    private var owedPreviews: [LibraryFrame.ID] = []
    private var feeding: Task<Void, Never>?
    /// Owed previews the queue could not take (the original away or unreadable), since the feed began.
    private var feedRefused = 0

    /// The owed previews into the queue, `chunk` at a time with the main thread let go between: preparing
    /// one develop (its wire, its decode, its stamp) takes about 2.4 ms here (measured 2026-11-05, 500 in
    /// 1.2 s), so ⌘A ⌘V over 2,000 pictures handed over at once held the window for some 5 s.
    private func feed(_ ids: [LibraryFrame.ID], model: AppServices) {
        guard !ids.isEmpty else { return }
        owedPreviews.removeAll { ids.contains($0) }
        owedPreviews.append(contentsOf: ids)
        guard feeding == nil else { return }
        feedRefused = 0
        feeding = Task { [weak self] in
            let chunk = 16
            while let self, !self.owedPreviews.isEmpty {
                let next = Array(self.owedPreviews.prefix(chunk))
                self.owedPreviews.removeFirst(next.count)
                for id in next {
                    // Opened meanwhile: its page develops it (and cancels the library's, `OpenFrameSession.open`);
                    // opened and closed meanwhile, its page may have left a picture of this edit already.
                    guard let f = model.library.frame(id), model.openSession(id) == nil, model.darkroom.needsDevelop(f) else { continue }
                    model.develop(id)
                    if model.library.frame(id)?.develop.isBusy != true { self.feedRefused += 1 }
                }
                try? await Task.sleep(for: .milliseconds(4))
            }
            guard let self else { return }
            self.feeding = nil
            let refused = self.feedRefused
            #if DEBUG
            NSLog("[clipboard] previews fed, %ld could not be developed", refused)
            #endif
            if refused > 0 {
                self.say(Notice(said: refused == 1 ? L("1 could not be developed now: it keeps its earlier preview.")
                                                   : L("\(refused) could not be developed now: they keep their earlier preview.")),
                         for: .seconds(8))
            }
        }
    }

    /// Stop on the activity line: every preview develop still to run or running is taken out (the
    /// Mac's full-size renders of the page and its neighbours are not touched). Their tiles keep the
    /// preview they had, marked out of date (`MacPreviewStaleness`).
    func stopPreviews(model: AppServices) {
        stops += 1
        owedPreviews.removeAll()
        model.stopPreviewDevelops()
        // The notice no longer says they are developing.
        if let n = notice, n.more != nil { say(Notice(said: n.said, more: L("Stopped: their previews keep the earlier picture.")), for: .seconds(8)) }
    }

    /// How many times Stop was pressed (`paste`'s `stops`).
    private var stops = 0

    /// **Develop Previews** (a picture's menu): the chosen pictures whose preview is not of their edit
    /// (after a Stop, or a paste the app was quit during), developed again; a page's own frame is left to
    /// its page. How many were asked.
    @discardableResult
    func developPreviews(of frames: [LibraryFrame.ID], model: AppServices) -> Int {
        let owed = frames.filter { id in
            model.library.frame(id).map { !$0.develop.isBusy && model.openSession(id) == nil && model.darkroom.needsDevelop($0) } ?? false
        }
        // Through the feed, as a paste's: 500 at once held the window for over a second.
        feed(owed, model: model)
        return owed.count
    }

    /// The notice of a paste that reached frames outside their page; none when the page itself shows it.
    private func tell(_ landed: Pasted) {
        // Pastes that overlap (one still making frames when another lands) are told as one, when the
        // last lands: neither's count is lost.
        told += landed
        if makingCount > 0 { say(Notice(said: L("Pasting settings onto \(makingCount) pictures…")), for: nil); return }
        let pasted = told
        told = Pasted()
        guard pasted.frames > pasted.paged else {
            if notice != nil { say(nil, for: nil) }
            return
        }
        let said = pasted.frames == 1 ? L("Settings pasted onto 1 picture.") : L("Settings pasted onto \(pasted.frames) pictures.")
        var more: [String] = []
        let outside = pasted.frames - pasted.paged
        if pasted.developing > 0 {
            more.append(pasted.developing == outside ? (outside == 1 ? L("Its preview is developing.") : L("Their previews are developing."))
                        : pasted.developing == 1 ? L("1 preview is developing.") : L("\(pasted.developing) previews are developing."))
        }
        say(Notice(said: said, more: more.isEmpty ? nil : more.joined(separator: " ")), for: .seconds(8))
    }

    /// What the pastes landed since the notice last said so (`tell`).
    private var told = Pasted()

    /// `line` in the notice, for `time` (nil: until it is said otherwise).
    private func say(_ line: Notice?, for time: Duration?) {
        noticeShown?.cancel()
        notice = line
        guard let time, line != nil else { return }
        noticeShown = Task { [weak self] in
            try? await Task.sleep(for: time)
            guard !Task.isCancelled, let self, self.notice == line else { return }
            self.notice = nil
        }
    }

    #if DEBUG
    var advancingRating: Bool { ratingRun != nil }

    /// A check waits for the pastes in flight (`--clipboard-check`).
    func pastesLanded() async { await making?.value; await feeding?.value }
    #endif
}

/// Shared by the cell menu and the Image menu. The action on a linked
/// source stays available so it can explain protection and offer a copy.
struct TrashMenuItems: View {
    let chosen: [MacImage]
    let store: any MacLibraryData

    var body: some View {
        let actions = MacLibraryActions.shared
        let visit = LibraryVisit(source: store.selectedSourceID, revision: store.sourceRevision)
        let inTrash = store.tree.find(store.selectedCollectionID)?.kind == .trash
        let linked = store.selectedSource?.isReadOnly == true
        let mutation = store.trashRevision
        let selection = MacLibraryBrowser.shared.selectionRevision
        let current = {
            visit.matches(store.selectedSourceID, store.sourceRevision) &&
            mutation == store.trashRevision && selection == MacLibraryBrowser.shared.selectionRevision
        }
        let explainEmpty = linked && inTrash && store.images.isEmpty
        let disabled = (chosen.isEmpty && !explainEmpty) || actions.trashModal || !current()
        if inTrash {
            Button {
                if current() { actions.putBack(chosen, store: store) }
            } label: { Label(L("Put Back"), systemImage: "arrow.uturn.backward") }
            .disabled(disabled || linked)
            Button(role: .destructive) {
                guard current(), store.tree.find(store.selectedCollectionID)?.kind == .trash else { return }
                actions.deleteKey(chosen, store: store)
            } label: { Label(L("Delete…"), systemImage: "trash") }
            .disabled(disabled || (!linked && !store.supportsSystemTrash))
            if !linked && !store.supportsSystemTrash { Text(L("Update SpektraLab to move originals to macOS Trash.")) }
        } else {
            Button {
                guard current(), store.tree.find(store.selectedCollectionID)?.kind != .trash else { return }
                actions.deleteKey(chosen, store: store)
            } label: { Label(L("Move to SpektraLab Trash"), systemImage: "trash") }
            .disabled(disabled)
        }
    }
}

private extension TrashReview {
    var title: String {
        if scope.selected == nil {
            return scope.count == 1 ? L("Empty SpektraLab Trash for \(sourceName)?")
                                     : L("Delete all \(scope.count) pictures in \(sourceName)’s Trash?")
        }
        return scope.count == 1 ? L("Delete \((items[0].path as NSString).lastPathComponent)?")
                                 : L("Delete \(scope.count) pictures?")
    }

    var message: String {
        var lines = [L("Original files will move to macOS Trash. All their variants and edits will be removed from this library. Restoring files in Finder won’t restore these edits.")]
        if scope.selected == nil { lines.append(L("This includes pictures hidden by filters.")) }
        if scope.upgrade { lines.append(L("This also upgrades the library. Older versions cannot open it. Back it up first.")) }
        return lines.joined(separator: " ")
    }
}

/// Native alerts keep Cancel available to the keyboard and never make the
/// destructive choice the default. Each button retires only its own request.
private struct TrashDialogs: ViewModifier {
    @Environment(AppServices.self) private var model
    private var actions: MacLibraryActions { .shared }

    func body(content: Content) -> some View {
        let reviewed = actions.trashReview?.id, linked = actions.linkedWarning?.id
        content
            .alert(actions.trashReview?.title ?? "", isPresented: Binding(
                get: { reviewed != nil && actions.presentedTrash == reviewed }, set: { if !$0 { actions.hideTrash(reviewed) } }
            ), presenting: actions.trashReview) { review in
                Button(review.scope.selected == nil ? L("Empty Trash") : L("Move to macOS Trash"), role: .destructive) {
                    actions.confirmTrash(review, store: model.macLibrary)
                }
                Button(L("Cancel"), role: .cancel) { actions.cancelTrash(review.id) }
            } message: { review in Text(review.message) }
            .alert(L("Capture One originals are protected"), isPresented: Binding(
                get: { linked != nil && actions.presentedTrash == linked }, set: { if !$0 { actions.hideTrash(linked) } }
            ), presenting: actions.linkedWarning) { warning in
                Button(warning.copyLabel) { actions.copyIndependent(warning, store: model.macLibrary) }
                Button(L("Cancel"), role: .cancel) { actions.cancelTrash(warning.id) }
            } message: { warning in Text(warning.explanation) }
    }
}

struct MacLibraryDialogs: ViewModifier {
    @Environment(AppServices.self) private var model
    private var actions: MacLibraryActions { MacLibraryActions.shared }

    func body(content: Content) -> some View {
        content
            .disabled(model.exporter.movingOriginals)
            .alert(actions.refusalTitle ?? L("This picture cannot be opened"),
                   isPresented: Binding(get: { actions.refusal != nil },
                                        set: { if !$0 { actions.refusal = nil; actions.refusalTitle = nil } })) {
                Button(L("OK"), role: .cancel) {}
            } message: {
                Text(actions.refusal.map { L(shown: $0) } ?? "")
            }
            .modifier(TrashDialogs())
            .confirmationDialog(L("Delete this album?"),
                                isPresented: Binding(get: { actions.confirmingAlbum }, set: { actions.confirmingAlbum = $0 }),
                                titleVisibility: .visible) {
                Button(L("Delete Album"), role: .destructive) { actions.deleteAlbum() }
                Button(L("Cancel"), role: .cancel) {}
            } message: {
                Text(L("The pictures and their edits stay in this library."))
            }
            .confirmationDialog(L("Upgrade this library?"),
                                isPresented: Binding(get: { actions.upgradeChange != nil },
                                                     set: { if !$0 { actions.upgradeChange = nil } }),
                                titleVisibility: .visible, presenting: actions.upgradeChange) { change in
                Button(L("Upgrade and Apply")) {
                    model.macLibrary.adjustmentHistory.submit(change, store: model.macLibrary, allowUpgrade: true)
                }
                Button(L("Cancel"), role: .cancel) {}
            } message: { _ in
                Text(L("This also upgrades the library. Older versions cannot open it. Back it up first."))
            }
            .sheet(item: Binding(get: { actions.clockSelection }, set: { actions.clockSelection = $0 })) { chosen in
                CameraClockSheet(selection: chosen, store: model.macLibrary)
            }
            .sheet(item: Binding(get: { actions.batchSelection }, set: { actions.batchSelection = $0 })) { chosen in
                BatchEditSheet(selection: chosen, model: model)
            }
            // Delete Variant's question (MacVariantActions.swift), on the same pages.
            .modifier(MacVariantDialogs())
            // Develop with Defaults' sheet (DESIGN 2.5.0 §5).
            .sheet(item: Binding(get: { MacBatchDevelop.shared.asking }, set: { MacBatchDevelop.shared.asking = $0 })) { asking in
                MacBatchDevelopSheet(asking: asking).appEnvironment(model)
            }
            // Locate Missing Originals (DESIGN 2.5.0 §3) is a window of its own (MacLocateWindow.swift).
            .onAppear { MacRelink.shared.model = model }
    }
}

extension View {
    /// The library's two questions, drawn by whichever Mac page shows its browser.
    func macLibraryDialogs() -> some View { modifier(MacLibraryDialogs()) }
}
