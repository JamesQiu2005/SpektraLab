//  MacLibraryActions.swift — the two library actions both Mac pages offer, in one place (the owner,
//  2026-10-26: the develop page's browser must offer Remove and 组成半格组 as the library's grid does).
//
//  The develop page draws the library's own browser, so its context menu is the library's. Two of its
//  items are acts on the app's library rather than on the page, and they ask questions: Remove's
//  confirmation and a pair's second frame. Their wording and their flows live here once; each page shows the
//  same two presentations (`macLibraryDialogs`), and both pages reach the same object.
//
//  Mac only: the window's library keeps its own (`LibraryScreen`).

import SwiftUI

@MainActor @Observable
final class MacLibraryActions {
    static let shared = MacLibraryActions()

    /// Why something was refused: a pair that cannot be made, a picture that cannot be opened.
    var refusal: String?
    /// The refusal's title, where it is not "This picture cannot be opened" (a paste's); cleared with it.
    var refusalTitle: String?
    /// The frames Remove is about to take, and whether it is asking yet.
    private(set) var removing: Set<LibraryFrame.ID> = []
    var confirmingRemoval = false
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

    /// Remove, asked first.
    func ask(_ ids: Set<LibraryFrame.ID>) {
        guard !ids.isEmpty else { return }
        removing = ids
        confirmingRemoval = true
    }

    func remove(_ model: AppServices, _ library: FrameCatalog) {
        let frames = removing
        removing = []
        // Removing a frame also discards its history and preview. For a catalog
        // selection wait for the move to succeed, even if the dialog is gone.
        let removeFrames = {
            model.remove(frames)
            if library.isEmpty { library.endSelecting() }
        }
        if leaving.isEmpty { removeFrames() }
        else { trash(leaving, store: leavingStore, then: removeFrames) }
        leaving = []
        leavingStore = nil
        sayKept()
    }

    /// 从 SpektraLab 中移除 (the owner, 2026-10-27): every chosen picture goes into its source's 回收站. One
    /// SpektraLab has edited also loses its frame, its edit and preview, so that is asked first (Remove's
    /// confirmation); one it has not has nothing of SpektraLab's to lose and goes at once.
    private(set) var leaving: [MacImage.ID] = []
    private var leavingStore: (any MacLibraryData)?
    func removeFromSpektraLab(_ images: [MacImage], frames: Set<LibraryFrame.ID>, store: any MacLibraryData) {
        guard !images.isEmpty else { return }
        // Capture One's own pictures stay where Capture One has them (2026-11-16): what SpektraLab has of them (a
        // frame) goes, and then it says why they are still listed, rather than doing nothing without a word.
        let held = Self.captureOnes(images, store: store)
        kept = held.isEmpty ? nil : (held.count, Self.keptWords(held, store: store))
        if frames.isEmpty { trash(images.map(\.id), store: store); sayKept(); return }
        leaving = images.map(\.id)
        leavingStore = store
        ask(frames)
    }

    /// Why Remove from SpektraLab has nothing to do for `images`, or nil (2026-11-16): every one is Capture One's
    /// own (`MacSource.isCaptureOnes`) and none has a frame of SpektraLab's. The picture's menu greys the item with
    /// this under it, as it greys Capture One's read-only edits (Delete Variant's).
    static func removeRefusal(_ images: [MacImage], frames: Set<LibraryFrame.ID>, store: any MacLibraryData) -> String? {
        guard !images.isEmpty, frames.isEmpty else { return nil }
        let held = captureOnes(images, store: store)
        return held.count == images.count ? keptWords(held, store: store) : nil
    }

    /// The chosen pictures Capture One holds: SpektraLab cannot take them out of its catalog or session.
    static func captureOnes(_ images: [MacImage], store: any MacLibraryData) -> [MacImage] {
        images.filter { i in store.sources.first { $0.id == i.id.source }?.isCaptureOnes(i) == true }
    }

    /// Why they stay, and the way that works: in Capture One; for a catalog, its copy into SpektraLab.
    private static func keptWords(_ held: [MacImage], store: any MacLibraryData) -> String {
        let session = held.contains { i in store.sources.first { $0.id == i.id.source }?.kind == .captureOneSession }
        return session
            ? L("SpektraLab never changes a Capture One session, so its pictures stay. Remove them in Capture One.")
            : L("SpektraLab never changes a Capture One catalog, so its pictures stay. Remove them in Capture One, or use Copy to SpektraLab Catalog… to manage them in SpektraLab.")
    }

    /// Capture One's pictures among the last removal, and why they stay: said once the removal is done.
    @ObservationIgnored private var kept: (count: Int, words: String)?
    private func sayKept() {
        guard let kept else { return }
        self.kept = nil
        refusalTitle = kept.count == 1 ? L("This picture stays in Capture One") : L("\(kept.count) pictures stay in Capture One")
        refusal = kept.words
    }

    func cancelRemoval() { leaving = []; leavingStore = nil; removing = []; kept = nil }

    private func trash(_ ids: [MacImage.ID], store: (any MacLibraryData)?, then done: @escaping @MainActor () -> Void = {}) {
        guard let store, !ids.isEmpty else { return }
        Task {
            do {
                try await store.setTrashed(true, for: ids)
                done()
            } catch { refusal = error.localizedDescription }
        }
    }

    /// 放回: out of 回收站, as it was.
    func putBack(_ images: [MacImage], store: any MacLibraryData) {
        Task {
            do { try await store.setTrashed(false, for: images.map(\.id)) } catch { refusal = error.localizedDescription }
        }
    }

    /// 移到废纸篓, from 回收站 only, asked first: the files go to the system's Trash.
    private(set) var discarding: [MacImage.ID] = []
    private var discardingStore: (any MacLibraryData)?
    var confirmingDiscard = false
    func askDiscard(_ images: [MacImage], store: any MacLibraryData) {
        guard !images.isEmpty else { return }
        discarding = images.map(\.id)
        discardingStore = store
        confirmingDiscard = true
    }

    func discard() {
        let ids = discarding, store = discardingStore
        discarding = []
        guard let store else { return }
        Task {
            do { try await store.moveToSystemTrash(ids) } catch { refusal = error.localizedDescription }
        }
    }

    /// The words are the dialogs' (`RemovalWords`, through the environment's library).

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

    // A saved combination changes only its groups. Keep one batch undo, scoped to the
    // source and guarded against later edits to those groups on any target.
    private struct CombinationChange {
        let image: MacImage.ID
        let frame: LibraryFrame.ID
        let before: FrameEdit
        let after: FrameEdit
    }

    private var lastCombination: (preset: LookPreset, changes: [CombinationChange])?
    private(set) var applyingCombination = false

    func canUndoCombination(in source: MacSource.ID?) -> Bool {
        guard let first = lastCombination?.changes.first else { return false }
        return !applyingCombination && first.image.source == source
    }

    /// Snapshot both exporters once per synchronous validation pass, even for a large selection.
    private func exporting(_ model: AppServices) -> Set<LibraryFrame.ID> {
        var held = Set<LibraryFrame.ID>()
        if model.exporter.isExporting {
            for item in model.exporter.batch?.items ?? [] { held.insert(item.id) }
        }
        let run = MacExportRun.shared
        if run.isRunning { held.formUnion(run.lines.compactMap(\.frameID)) }
        return held
    }

    private func editable(_ image: MacImage.ID, frame id: LibraryFrame.ID, model: AppServices,
                          held: Set<LibraryFrame.ID>) -> FrameEdit? {
        let run = MacExportRun.shared
        guard image.source == model.macLibrary.selectedSourceID,
              let frame = model.library.frame(id), !frame.isComposite, !held.contains(id),
              !(run.isRunning && run.pictureIDs.contains(image)) else { return nil }
        return model.openSession(id)?.edit ?? frame.edit
    }

    private func refuseCombination(_ message: String) -> Bool {
        refusalTitle = L("Edit Combinations")
        refusal = message
        return false
    }

    @discardableResult
    func applyCombination(_ preset: LookPreset, to images: [MacImage], store: any MacLibraryData, model: AppServices) async -> Bool {
        guard !applyingCombination, images.count > 1 else { return false }
        applyingCombination = true
        defer { applyingCombination = false }
        guard model.presets.presets.contains(preset) else {
            return refuseCombination(L("The combination changed. Choose it again."))
        }
        let ids = images.map(\.id)
        let unavailable = L("A picture is unavailable or being exported. No edits were changed.")
        guard ids.allSatisfy({ $0.source == store.selectedSourceID }) else { return refuseCombination(unavailable) }
        if let missing = preset.clip.missingMaterialsLine { return refuseCombination(missing) }
        var frames: [MacImage.ID: LibraryFrame.ID] = [:]
        do {
            let limit = CatalogSourcesStore.carryLimit
            for start in stride(from: 0, to: ids.count, by: limit) {
                let batch = Array(ids[start..<min(start + limit, ids.count)])
                let made = try await store.frames(for: batch, focus: nil)
                frames.merge(made.frames) { first, _ in first }
            }
        } catch { return refuseCombination(error.localizedDescription) }

        // Frame creation suspends. Re-read the preset, the source and the export holds
        // before committing any edits, then perform the entire write without suspending.
        guard model.presets.presets.contains(preset) else {
            return refuseCombination(L("The combination changed. Choose it again."))
        }
        if let missing = preset.clip.missingMaterialsLine { return refuseCombination(missing) }
        var seen = Set<LibraryFrame.ID>()
        let held = exporting(model)
        var changes: [CombinationChange] = []
        for image in ids {
            guard let id = frames[image], let before = editable(image, frame: id, model: model, held: held)
            else { return refuseCombination(unavailable) }
            guard seen.insert(id).inserted, let frame = model.library.frame(id) else { continue }
            let after = preset.clip.applied(to: before, picture: frame.originalSize)
            if after != before {
                changes.append(.init(image: image, frame: id, before: before, after: after))
            }
        }
        for change in changes {
            model.change(change.frame, as: .combination, .combination(preset.name)) { $0 = change.after }
        }
        if !changes.isEmpty {
            lastCombination = (preset, changes)
            model.macLibrary.refreshDevelopInfo()
        }
        say(Notice(said: L("Applied combination to \(changes.count) pictures")), for: .seconds(3))
        return true
    }

    @discardableResult
    func undoCombination(_ model: AppServices) -> Bool {
        guard !applyingCombination, let (preset, changes) = lastCombination else { return false }
        let conflict = L("A picture changed or is being exported. Nothing was undone.")
        let held = exporting(model)
        var restores: [(LibraryFrame.ID, FrameEdit)] = []
        for change in changes {
            guard let current = editable(change.image, frame: change.frame, model: model, held: held) else {
                return refuseCombination(conflict)
            }
            // A transfer can assign new repair and watermark IDs. Restore the exact snapshots
            // instead of pasting a second time. Preserve unrelated edits to Layer 2.
            var expected = change.after
            var restored = change.before
            // A background RAW develop can fill in camera and meter readings after the paste.
            // Keep camera values only on axes that remain As Shot, never over a custom value.
            expected.decode.keepCamera(of: current.decode)
            restored.decode.keepCamera(of: current.decode)
            expected.rawExposureFacts = current.rawExposureFacts
            restored.rawExposureFacts = current.rawExposureFacts
            expected.solvedEV = current.solvedEV
            if restored.params.autoExposure == current.params.autoExposure,
               restored.params.autoExposureMethod == current.params.autoExposureMethod {
                restored.solvedEV = current.solvedEV
            }
            expected.adjustments = current.adjustments
            restored.adjustments = current.adjustments
            for tool in preset.clip.groups.compactMap(\.layer2Tool) {
                expected.adjustments.take(tool, from: change.after.adjustments)
                restored.adjustments.take(tool, from: change.before.adjustments)
            }
            guard expected == current else { return refuseCombination(conflict) }
            restores.append((change.frame, restored))
        }
        for (id, edit) in restores {
            model.change(id, as: .combination, HistoryLabel("Undo Edit Combination")) { $0 = edit }
        }
        lastCombination = nil
        model.macLibrary.refreshDevelopInfo()
        say(Notice(said: L("Undo Edit Combination")), for: .seconds(3))
        return true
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
            await self?.make(frameless, clip: clip, pasted: pasted, store: store, model: model, stops: generation)
        }
    }

    /// The frames of `images`, made `carryLimit` at a time, each batch pasted onto as it arrives.
    private func make(_ images: [MacImage], clip: SettingsClip, pasted: Pasted, store: any MacLibraryData, model: AppServices, stops generation: Int) async {
        var total = pasted
        var offline = 0, unreadable = 0
        var failure: String?
        var start = 0
        while start < images.count {
            let batch = Array(images[start..<min(start + CatalogSourcesStore.carryLimit, images.count)])
            start += batch.count
            do {
                let made = try await store.frames(for: batch.map(\.id), focus: nil).frames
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

/// Both presentations, once: the refusal alert and Remove's confirmation, for whichever Mac page draws
/// the library's browser (`MacLibraryPage`, the develop page). What they are about is `RemovalWords`'.
struct MacLibraryDialogs: ViewModifier {
    @Environment(AppServices.self) private var model
    @Environment(FrameCatalog.self) private var library
    private var actions: MacLibraryActions { MacLibraryActions.shared }

    func body(content: Content) -> some View {
        @Bindable var offset = MacRelativeExposure.shared
        content
            .alert(actions.refusalTitle ?? L("This picture cannot be opened"),
                   isPresented: Binding(get: { actions.refusal != nil },
                                        set: { if !$0 { actions.refusal = nil; actions.refusalTitle = nil } })) {
                Button(L("OK"), role: .cancel) {}
            } message: {
                Text(actions.refusal.map { L(shown: $0) } ?? "")
            }
            .confirmationDialog(RemovalWords.title(actions.removing, library: library),
                                isPresented: Binding(get: { actions.confirmingRemoval },
                                                     set: { actions.confirmingRemoval = $0 }),
                                titleVisibility: .visible) {
                Button(L("Remove from SpektraLab"), role: .destructive) { actions.remove(model, library) }
                Button(L("Cancel"), role: .cancel) { actions.cancelRemoval() }
            } message: {
                Text(RemovalWords.message(actions.removing, library: library))
            }
            .confirmationDialog(actions.discarding.count == 1 ? L("Move this picture to the Trash?")
                                                              : L("Move \(actions.discarding.count) pictures to the Trash?"),
                                isPresented: Binding(get: { actions.confirmingDiscard },
                                                     set: { actions.confirmingDiscard = $0 }),
                                titleVisibility: .visible) {
                Button(L("Move to Trash"), role: .destructive) { actions.discard() }
                Button(L("Cancel"), role: .cancel) {}
            } message: {
                Text(L("The files go to the system's Trash, where Finder can still put them back."))
            }
            // Delete Variant's question (MacVariantActions.swift), on the same pages.
            .modifier(MacVariantDialogs())
            .sheet(item: $offset.asking) { request in
                MacRelativeExposureSheet(request: request).appEnvironment(model)
            }
            // Develop with Defaults' sheet (DESIGN 2.5.0 §5).
            .sheet(item: Binding(get: { MacBatchDevelop.shared.asking }, set: { MacBatchDevelop.shared.asking = $0 })) { asking in
                MacBatchDevelopSheet(asking: asking).appEnvironment(model)
            }
            // Locate Missing Originals (DESIGN 2.5.0 §3), when the grid's or the develop browser's menu asked for it.
            .sheet(item: Binding(get: { MacRelink.shared.asking?.place == .library ? MacRelink.shared.asking : nil },
                                 set: { if $0 == nil, MacRelink.shared.asking?.place == .library { MacRelink.shared.close() } })) { asking in
                MacLocateSheet(asking: asking).appEnvironment(model)
            }
            .onAppear { MacRelink.shared.model = model }
    }
}

extension View {
    /// The library's two questions, drawn by whichever Mac page shows its browser.
    func macLibraryDialogs() -> some View { modifier(MacLibraryDialogs()) }
}
