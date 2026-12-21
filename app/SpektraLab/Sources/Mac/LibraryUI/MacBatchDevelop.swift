//  MacBatchDevelop.swift — Develop with Defaults across a scope (DESIGN 2.5.0 §5; docs/rfc/2026-11-22-batch-develop.md).
//
//  The Mac develops only when asked (the owner, 2026-10-24; D7: no automatic develop of new photos is built): this is
//  asking, for many pictures at once. A sheet names the scope — the chosen pictures, this folder or collection, the
//  whole catalog or session — counts it, and the batch develops what the one rule allows (`DevelopDefaultsRule`):
//  pictures never opened get a frame with Settings › Develop's film and paper, as Develop would make one; frames never
//  touched and never developed (or whose preview is missing) are developed as they are; everything edited is left
//  alone; what is not connected, cannot be read, or is a pair or a double exposure is counted and skipped.
//
//  - **Paged, never all at once.** A folder's or a catalog's pictures come from the helper a page at a time
//    (`MacLibraryData.scopePage`), never from the rows the browser happened to load; each page's frames are made
//    (`frames(forRows:)`, 500 at most) and developed before the next page is read, a few at a time (`inFlightLimit`),
//    so a catalog of 10,000 holds one page of rows and a handful of develops, never every frame it will touch.
//  - **The window stays free.** Nothing here moves the selection, the open frame or the canvas; each develop is the
//    library's own preview develop (`AppServices.develop`, `JobKind.importDevelop`, priority 5), behind everything the
//    open page asks. A frame open in Develop is left to its page.
//  - **Each picture is judged again just before it is touched**: a person may edit a picture while it waits.
//  - **Never twice.** A frame is handed to the queue once per batch (`submitted`); the queue drops a second job for the
//    same frame anyway (`RenderQueue.submit`), and the check counts both.
//  - **Stop** takes off what has not finished and keeps what has; **Try Again** develops the failures alone; running
//    the same scope again develops nothing the first run made (it is "already developed").
//  - **One batch at a time, never during an export**, and an export waits for it (`refusal`, `MacExportPage`): the rule
//    between batches is the Export page's own (`busy`). A change of catalog stops it; a quit loses nothing done (each
//    frame and its develop are the library's as soon as they land).

import Foundation
import Observation
import os

@MainActor
@Observable
final class MacBatchDevelop {
    static let shared = MacBatchDevelop()

    // MARK: scopes

    enum Scope: Equatable, Identifiable {
        /// The chosen pictures, as the grid had them.
        case chosen([MacImage])
        /// A folder (`folder` true) or another collection of the selected source.
        case collection(MacCollection.ID, name: String, folder: Bool)
        /// The whole selected source: a catalog, or a session.
        case catalog(name: String, session: Bool)

        var id: String {
            switch self {
            case .chosen: "chosen"
            case .collection(let id, _, _): "collection:" + id
            case .catalog: "catalog"
            }
        }
        /// The sheet's row.
        var title: String {
            switch self {
            case .chosen: L("Chosen pictures")
            case .collection(_, let name, let folder): folder ? L("This folder “\(name)”") : L("This collection “\(name)”")
            case .catalog(let name, let session): session ? L("Entire session “\(name)”") : L("Entire catalog “\(name)”")
            }
        }
    }

    /// The scopes a sheet offers for `chosen` in the store as it stands: the chosen pictures when there are any, the
    /// collection shown when it is one (not All Images, the Trash or a smart album the helper cannot evaluate), and
    /// the whole source. A scope that does not exist is absent.
    static func scopes(chosen: [MacImage], store: any MacLibraryData) -> [Scope] {
        var out: [Scope] = []
        if !chosen.isEmpty { out.append(.chosen(chosen)) }
        if let c = store.tree.find(store.selectedCollectionID), c.isSupported,
           ![.allImages, .trash, .inLibrary].contains(c.kind) {
            out.append(.collection(c.id, name: c.title, folder: c.kind == .folder))
        }
        if let s = store.selectedSource {
            out.append(.catalog(name: s.name, session: s.kind == .session || s.kind == .captureOneSession))
        }
        return out
    }

    /// How many pictures a scope holds, as its row says beside it (monospaced digits): nil where it is not known
    /// without walking it.
    static func size(_ scope: Scope, store: any MacLibraryData) -> Int? {
        switch scope {
        case .chosen(let rows): rows.count
        case .collection(let id, _, _): store.tree.find(id)?.imageCount
        case .catalog: store.tree.fixed.first { $0.kind == .allImages }?.imageCount ?? store.selectedSource?.imageCount
        }
    }

    // MARK: counts

    /// A scope counted by the rule: the sheet's lines, and the batch's skipped ones.
    struct Counts: Equatable, Sendable {
        var develop = 0, edited = 0, notConnected = 0, unreadable = 0, composite = 0, alreadyDeveloped = 0
        /// Only a run finds these, never the sheet: a picture open in Develop when its turn came, or opened there after it
        /// was handed to the queue (its page develops it, `OpenFrameSession.open` takes the queue's job); a row the
        /// scope gave twice (the same frame, handled once).
        var open = 0, repeated = 0
        var all: Int { develop + edited + notConnected + unreadable + composite + alreadyDeveloped + open + repeated }
        mutating func add(_ v: DevelopDefaultsRule.Verdict) {
            switch v {
            case .makeAndDevelop, .applyDefaults, .developAgain, .underWay: develop += 1
            case .edited: edited += 1
            case .alreadyDeveloped: alreadyDeveloped += 1
            case .notConnected: notConnected += 1
            case .unreadable: unreadable += 1
            case .composite: composite += 1
            }
        }
    }

    /// The defaults the batch gives a new frame, as the sheet shows them: Settings › Develop's, "Last Used" resolved.
    static func defaults(_ settings: AppSettings) -> DevelopDefaultsRule.Defaults {
        let s = settings.newFrameStocks
        return .init(film: s.film, paper: s.paper)
    }

    /// "Portra 400 on Portra Endura": the sheet's line.
    static func defaultsText(_ d: DevelopDefaultsRule.Defaults) -> String {
        let catalog = StockCatalog.shared
        guard !catalog.isSlide(d.film), let film = catalog.stock(d.film)?.shortName, let paper = catalog.stock(d.paper)?.shortName else {
            return catalog.pairText(film: d.film, paper: d.paper)
        }
        return L("\(film) on \(paper)")
    }

    /// The rule's facts for each row, as the library has them now. Rows of one page; the history is asked once for all.
    static func facts(_ rows: [MacImage], model: AppServices, defaults d: DevelopDefaultsRule.Defaults, unreadable: Set<MacImage.ID> = [])
        async -> [(row: MacImage, frame: LibraryFrame.ID?, facts: DevelopDefaultsRule.Facts)] {
        // A row's frame as the library knows it now (a row read before its frame was made says none: the store looks).
        let known = model.macLibrary.knownFrames(of: rows)
        let frames: [LibraryFrame.ID?] = rows.map { r in (r.develop?.frameID ?? known[r.id]).flatMap { model.library.frame($0)?.id } }
        let ids = frames.compactMap { $0 }
        // Steps of history for every frame of the page, in one call off the main actor. A store that does not answer
        // leaves every frame "edited": the batch never develops over what it cannot see.
        let steps: [LibraryFrame.ID: Int]
        if ids.isEmpty { steps = [:] } else {
            steps = (try? await model.history.ask("Develop with Defaults: which frames have history") { store in
                var out: [LibraryFrame.ID: Int] = [:]
                for id in ids { out[id] = try await store.listing(id)?.steps.count ?? 0 }
                return out
            }) ?? Dictionary(ids.map { ($0, Int.max) }, uniquingKeysWith: { a, _ in a })
        }
        return zip(rows, frames).map { r, id in
            var f = DevelopDefaultsRule.Facts()
            f.isComposite = r.kind == .pair || ["spektradouble", "spektrapair", "spektratrichrome"].contains(r.url.pathExtension.lowercased())
            f.isConnected = !r.isOffline
            f.isUnreadable = unreadable.contains(r.id)
            if let id, let frame = model.library.frame(id) {
                f.hasFrame = true
                f.isComposite = f.isComposite || frame.isComposite
                f.isConnected = frame.original.isAvailable && !r.isOffline
                f.historySteps = steps[id] ?? Int.max
                f.editChanged = DevelopDefaultsRule.changedSinceBirth(frame.edit, photo: frame.originalSize, isRAW: frame.isRAW)
                f.stocksDiffer = DevelopDefaultsRule.stocksDiffer(frame.edit, from: d, photo: frame.originalSize)
                f.everDeveloped = frame.developed != nil
                f.previewMissing = frame.shownDevelop == nil
                f.isBusy = frame.develop.isBusy
            }
            return (r, id, f)
        }
    }

    /// One page of a scope: its rows and where the next begins (nil, the end).
    static func page(_ scope: Scope, store: any MacLibraryData, offset: Int) async throws -> (rows: [MacImage], next: Int?) {
        switch scope {
        case .chosen(let rows):
            let page = Array(rows.dropFirst(offset).prefix(pageSize))
            let next = offset + page.count
            return (page, next < rows.count ? next : nil)
        case .collection(let id, _, _):
            let p = try await store.scopePage(collection: id, offset: offset, limit: pageSize)
            return (p.rows, p.next)
        case .catalog:
            let p = try await store.scopePage(collection: nil, offset: offset, limit: pageSize)
            return (p.rows, p.next)
        }
    }

    /// A page: what the helper lists at once and what a frame-making takes at once (`carryLimit`). A variant is a row
    /// of its own, so a page of 400 images can be more rows than that: they are made 500 at a time.
    #if DEBUG
    /// (A check makes it small, so a handful of pictures spans several pages.)
    static var pageSize = 400
    #else
    static let pageSize = 400
    #endif

    /// A scope counted, page by page; `progress` is told the count so far after each. Throws what the helper throws.
    static func count(_ scope: Scope, store: any MacLibraryData, model: AppServices, defaults d: DevelopDefaultsRule.Defaults,
                      progress: (Counts) -> Void = { _ in }) async throws -> Counts {
        var counts = Counts()
        var offset: Int? = 0
        while let o = offset {
            try Task.checkCancellation()
            let p = try await page(scope, store: store, offset: o)
            for item in await facts(p.rows, model: model, defaults: d) { counts.add(DevelopDefaultsRule.verdict(item.facts)) }
            progress(counts)
            offset = p.next
            // Let the window draw between pages.
            await Task.yield()
        }
        return counts
    }

    // MARK: the sheet

    /// What the sheet is asked for: its scopes, the one picked to begin with, and the defaults it resolved.
    struct Asking: Identifiable {
        let id = UUID()
        var scopes: [Scope]
        var defaults: DevelopDefaultsRule.Defaults
    }
    /// The sheet, while it is up (`MacLibraryDialogs`).
    var asking: Asking?
    @ObservationIgnored private(set) weak var store: (any MacLibraryData)?
    @ObservationIgnored private weak var model: AppServices?

    /// The menus' Develop with Defaults…: the sheet over the window, for `chosen` (none: the folder and the catalog).
    func ask(chosen: [MacImage], store: any MacLibraryData, model: AppServices) {
        guard !isRunning else { return }
        self.store = store
        self.model = model
        let scopes = Self.scopes(chosen: chosen, store: store)
        guard !scopes.isEmpty else { return }
        asking = Asking(scopes: scopes, defaults: Self.defaults(model.settings))
    }

    /// Why a batch cannot start now; nil, it can. The rule between batches is the Export page's (`busy`): one at a time.
    static func refusal(model: AppServices) -> String? {
        if MacExportRun.shared.isRunning || model.exporter.isExporting { return L("An export is running. Develop with Defaults can start when it has finished.") }
        if shared.isRunning { return L("Develop with Defaults is already running.") }
        if MacRelink.shared.running { return L("Missing originals are being relinked. Develop with Defaults can start when that has finished.") }
        return nil
    }

    // MARK: the batch

    enum Phase: Equatable { case idle, running, ended }
    struct Failure: Identifiable, Equatable {
        var id: MacImage.ID { row.id }
        var row: MacImage
        var reason: String
    }

    private(set) var phase = Phase.idle
    var isRunning: Bool { phase == .running }
    /// Pictures of the batch handled so far (developed, failed, or found edited or away when their turn came), and how
    /// many the sheet counted to develop.
    private(set) var done = 0
    private(set) var total = 0
    private(set) var developed = 0
    private(set) var failures: [Failure] = []
    /// What the run itself found to skip when it reached a picture (edited meanwhile, away, unreadable, open in Develop,
    /// a row given twice).
    private(set) var skipped = Counts()
    /// A develop the batch handed over and something else took off the queue (not Stop, not a page that opened it):
    /// neither developed nor failed.
    private(set) var interrupted = 0
    private(set) var wasStopped = false
    /// Why it stopped by itself (a change of catalog); nil for Stop or none.
    private(set) var stoppedBecause: String?
    /// The strip's line was dismissed (a click, or the next batch).
    var dismissed = false
    /// What the batch did not finish: after a Stop, every picture the sheet counted that is not developed, skipped or
    /// failed (not reached, taken off, or a develop someone else asked that the batch stopped watching); otherwise the
    /// develops something else took off. So the ended line adds up: developed + skipped + failed + stopped = the number
    /// the button said, while the scope is the one counted.
    var stopped: Int { wasStopped ? max(0, total - developed - skipped.all - failures.count) : interrupted }

    /// Frames handed to the queue by this batch, and how many times one was about to be handed again (none, ever).
    @ObservationIgnored private(set) var submitted: Set<LibraryFrame.ID> = []
    @ObservationIgnored private(set) var resubmissions = 0
    /// The most develops of the batch in the queue at once. Two keep the engine busy (one decodes while one renders)
    /// and leave every other job — the open page's, an export's — at most two preview develops to wait behind.
    static let inFlightLimit = 2
    /// The develops the batch watches: the ones it handed over, and the ones it found under way (`adopted`).
    @ObservationIgnored private var inFlight: [LibraryFrame.ID: MacImage] = [:]
    /// **The batch's own jobs**, by frame: the queue's id of each develop it submitted. Stop takes off these and nothing
    /// else — a develop a person asked (Develop Preview, an Edit preset applied from the grid, a paste) is theirs, even
    /// on a frame the batch handed over first: the queue drops the batch's queued job for the newer one
    /// (`RenderQueue.submit`), and Stop must not take the person's with it (2026-11-25: it cancelled every develop of
    /// the frame, and the tile read developed over the old picture).
    @ObservationIgnored private(set) var jobs: [LibraryFrame.ID: UUID] = [:]
    /// How each of the batch's jobs ended, as the queue said (a job the sweep sees idle before its outcome is told waits).
    @ObservationIgnored private var outcomes: [LibraryFrame.ID: JobOutcome] = [:]
    /// Frames found under way when their turn came (`Verdict.underWay`): someone else's develop, watched and counted,
    /// never stopped.
    @ObservationIgnored private(set) var adopted: Set<LibraryFrame.ID> = []
    /// The defaults the running batch gives the frames it makes: the sheet's, resolved once when it opened.
    @ObservationIgnored private var defaults: DevelopDefaultsRule.Defaults?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var source: MacSource.ID?
    @ObservationIgnored private let log = Logger(subsystem: "com.spektralab.mac", category: "batch-develop")
    #if DEBUG
    /// Called just before each frame is judged again for its turn (a check edits a frame here, as a person would).
    @ObservationIgnored var beforeTurn: ((LibraryFrame.ID) -> Void)?
    /// The rule re-checked before each frame; a check's switch puts back a batch that trusts its first count.
    @ObservationIgnored var rechecks = true
    /// The counts the sheet last showed.
    @ObservationIgnored var sheetCounts: Counts?
    /// The next this many pictures fail by a check's hand, not handed to the queue (Try Again's check).
    @ObservationIgnored var failNext = 0
    /// A check's broken rules (`--batch-develop-check-break`), each the defect as it was before 2026-11-25: `stopall`,
    /// Stop cancels every develop of a frame it watches; `stocks`, a frame the batch makes keeps the film and paper
    /// current when its page is reached; `counts`, an open frame counted developed, and a repeated row and a frame opened
    /// after hand-off not counted as skipped.
    @ObservationIgnored var broken: Set<String> = []
    #endif
    private func isBroken(_ rule: String) -> Bool {
        #if DEBUG
        return broken.contains(rule)
        #else
        return false
        #endif
    }

    /// Develop: the batch over `scope`, `expected` the sheet's count. Refused (nil returned is "started") during an
    /// export or another batch.
    @discardableResult
    func start(_ scope: Scope, expected: Int, defaults d: DevelopDefaultsRule.Defaults, store: any MacLibraryData, model: AppServices) -> String? {
        if let why = Self.refusal(model: model) { return why }
        self.store = store
        self.model = model
        asking = nil
        phase = .running
        done = 0; developed = 0; total = expected; failures = []; skipped = Counts(); interrupted = 0; wasStopped = false; stoppedBecause = nil
        dismissed = false
        submitted = []; resubmissions = 0; inFlight = [:]; jobs = [:]; outcomes = [:]; adopted = []
        defaults = d
        source = store.selectedSourceID
        log.info("begins: \(scope.id, privacy: .public), \(expected) to develop")
        worker = Task { [weak self] in await self?.run(scope, defaults: d, store: store, model: model) }
        return nil
    }

    /// Stop: what has not finished is taken off the queue; what is done stays.
    func stop() {
        guard isRunning else { return }
        wasStopped = true
        worker?.cancel()
        // What landed since the last look is counted as developed, not taken off.
        if let model { sweep(model) }
        finishStopping()
    }

    /// Try Again: the failures alone, judged again, with the defaults the batch had (the sheet's).
    func tryAgain() {
        guard !isRunning, !failures.isEmpty, let store, let model else { return }
        let rows = failures.map(\.row)
        start(.chosen(rows), expected: rows.count, defaults: defaults ?? Self.defaults(model.settings), store: store, model: model)
    }

    /// The end of a stopped batch: its own jobs taken off the queue, and nothing else. A frame it found under way keeps
    /// its develop; a frame whose batch job a person's develop replaced keeps the person's.
    private func finishStopping() {
        guard let model else { phase = .ended; return }
        for id in inFlight.keys {
            #if DEBUG
            if isBroken("stopall") {
                model.scheduler.cancelAll(frameID: id) { $0.kind == .importDevelop && $0.tier != .full }
                model.library.update(id) { if $0.develop.isBusy { $0.develop = .developed } }
                continue
            }
            #endif
            guard let job = jobs[id] else { continue }
            model.scheduler.cancel(job)
            // A develop of ours already rendering ends when the engine stops it: the ring comes off now — unless another
            // develop of the frame (a person's) is in the queue, whose ring it is.
            let others = model.scheduler.snapshot(frameID: id) { $0.kind == .importDevelop && $0.tier != .full && $0.id != job }
            if others == nil { model.library.update(id) { if $0.develop.isBusy { $0.develop = .developed } } }
        }
        inFlight = [:]
        phase = .ended
        log.info("stopped: \(self.done) of \(self.total), \(self.developed) developed, \(self.adopted.count) found under way left to run")
    }

    private func run(_ scope: Scope, defaults d: DevelopDefaultsRule.Defaults, store: any MacLibraryData, model: AppServices) async {
        var offset: Int? = 0
        do {
            while let o = offset {
                guard await stillOurs(store) else { return }
                let p = try await Self.page(scope, store: store, offset: o)
                offset = p.next
                // The page's pictures as the rule sees them now; frames made for the ones it may develop that have none.
                // Only what the rule allows is touched at all: an edited picture is never given a frame or a develop.
                let judged = await Self.facts(p.rows, model: model, defaults: d).filter { DevelopDefaultsRule.verdict($0.facts).develops }
                let toMake = judged.filter { $0.frame == nil }.map(\.row)
                var made: [MacImage.ID: LibraryFrame.ID] = [:]
                for start in stride(from: 0, to: toMake.count, by: CatalogSourcesStore.carryLimit) {
                    guard await stillOurs(store) else { return }
                    let chunk = Array(toMake[start..<min(start + CatalogSourcesStore.carryLimit, toMake.count)])
                    let before = Set(model.library.frames.map(\.id))
                    let chunkMade = try await store.frames(forRows: chunk)
                    // Made by this call: given the sheet's defaults (`giveDefaults`).
                    for id in Set(chunkMade.values) where !before.contains(id) { giveDefaults(id, d, model: model) }
                    made.merge(chunkMade) { a, _ in a }
                }
                for item in judged {
                    guard await stillOurs(store) else { return }
                    var row = item.row
                    let id = item.frame ?? made[row.id]
                    // A frame just made: the row says so, so the rule finds it when the turn comes.
                    if item.frame == nil, let id { row.develop = MacDevelopInfo(frameID: id, film: nil, paper: nil, state: .notDeveloped) }
                    await turn(row, frame: id, defaults: d, model: model)
                }
            }
            // Every picture handed over: wait for the last develops.
            while !inFlight.isEmpty {
                guard await stillOurs(store) else { return }
                sweep(model)
                try? await Task.sleep(for: .milliseconds(150))
            }
        } catch {
            if Task.isCancelled { return }
            log.error("stopped by the library: \(error.localizedDescription, privacy: .public)")
            stoppedBecause = L("The library could not be read: \(error.localizedDescription)")
            wasStopped = true
            finishStopping()
            return
        }
        phase = .ended
        log.info("ends: \(self.developed) developed, \(self.failures.count) failed, \(self.skipped.all) skipped, \(self.resubmissions) resubmissions")
    }

    /// **A frame the batch has just made takes the sheet's film and paper** (DESIGN 2.5.0 §5: "resolved once when the
    /// sheet opens"). The library makes a frame with Settings › Develop's pair as it is at that moment
    /// (`ImportService.frame`), and the batch makes a page's frames only when it reaches the page: with "Last Used" the
    /// default, a film chosen anywhere mid-batch went into every later page's new frames, whose turn then found stocks
    /// not the batch's — edited — and skipped them, on that run and every later one (2026-11-25). So a frame this batch
    /// made is given the snapshot as `DevelopDefaultsRule.applying` writes it: the film and paper, nothing else, no
    /// history step (no person chose it; the frame is as born with the sheet's pair). Only one no page holds and that is
    /// still as born: a frame a person reached first is theirs.
    private func giveDefaults(_ id: LibraryFrame.ID, _ d: DevelopDefaultsRule.Defaults, model: AppServices) {
        if isBroken("stocks") { return }
        guard let f = model.library.frame(id), model.openSession(id) == nil,
              !DevelopDefaultsRule.changedSinceBirth(f.edit, photo: f.originalSize, isRAW: f.isRAW),
              DevelopDefaultsRule.stocksDiffer(f.edit, from: d, photo: f.originalSize) else { return }
        model.library.update(id) { $0.edit = DevelopDefaultsRule.applying(d, to: $0.edit, photo: $0.originalSize) }
    }

    /// Whether the batch goes on: not cancelled, the catalog it began in still the one shown.
    private func stillOurs(_ store: any MacLibraryData) async -> Bool {
        if Task.isCancelled { return false }
        if store.selectedSourceID != source {
            stoppedBecause = L("Another catalog was opened: Develop with Defaults stopped.")
            wasStopped = true
            worker?.cancel()
            finishStopping()
            return false
        }
        return true
    }

    /// One picture's turn: judged again as it is now, then developed, skipped or counted. Every way out of it counts the
    /// picture once (`done`, and developed, skipped or failed — now, or when its develop ends), but a Stop's.
    private func turn(_ row: MacImage, frame id: LibraryFrame.ID?, defaults d: DevelopDefaultsRule.Defaults, model: AppServices) async {
        // Room in the queue first: the batch never has more than `inFlightLimit` develops waiting.
        while inFlight.count >= Self.inFlightLimit {
            sweep(model)
            if inFlight.count < Self.inFlightLimit || Task.isCancelled { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard !Task.isCancelled else { return }
        // No frame could be made of it: its file is away, or cannot be read.
        guard let id else {
            skipped.add(FileManager.default.fileExists(atPath: row.url.path) ? .unreadable : .notConnected)
            done += 1
            return
        }
        // A row the scope gave again (a page read twice as the catalog moved, the same frame listed twice): the frame is
        // handled once, and the row counted, so the batch's count is reached.
        if !isBroken("counts"), submitted.contains(id) || inFlight[id] != nil {
            if submitted.contains(id) { resubmissions += 1 }
            skipped.repeated += 1; done += 1
            return
        }
        #if DEBUG
        beforeTurn?(id)
        let recheck = rechecks
        #else
        let recheck = true
        #endif
        var verdict = DevelopDefaultsRule.Verdict.applyDefaults
        if recheck {
            // Judged again now: an edit made while it waited leaves it alone.
            let now = await Self.facts([row], model: model, defaults: d)
            verdict = now.first.map { DevelopDefaultsRule.verdict($0.facts) } ?? .unreadable
        }
        guard !Task.isCancelled else { return }
        switch verdict {
        case .edited, .alreadyDeveloped, .notConnected, .unreadable, .composite:
            skipped.add(verdict)
            done += 1
            return
        case .underWay:
            // Someone else's develop: watched, and counted when it ends; never taken off by Stop.
            inFlight[id] = row
            adopted.insert(id)
            return
        case .makeAndDevelop, .applyDefaults, .developAgain:
            break
        }
        guard let frame = model.library.frame(id) else { failures.append(Failure(row: row, reason: L("It left the library."))); done += 1; return }
        // Open in Develop: its page develops it, and leaves its picture behind when it closes. Skipped by the batch.
        if model.openSession(id) != nil {
            if isBroken("counts") { developed += 1 } else { skipped.open += 1 }
            done += 1
            return
        }
        #if DEBUG
        if failNext > 0 { let why = "a check's failure"; failNext -= 1; failures.append(Failure(row: row, reason: why)); done += 1; return }
        #endif
        guard submitted.insert(id).inserted else { resubmissions += 1; return }
        model.develop(id)
        if model.library.frame(id)?.develop.isBusy == true {
            inFlight[id] = row
            // The job just submitted is the newest preview develop of the frame in the queue (`AppServices.queueDevelop`
            // submits at once). None (an original that stays in Photos waits its turn first): not the batch's to stop.
            if let job = model.scheduler.snapshots.last(where: { $0.job.frameID == id && $0.job.kind == .importDevelop && $0.job.tier != .full })?.id {
                jobs[id] = job
                let scheduler = model.scheduler
                Task { [weak self] in
                    let outcome = await scheduler.outcome(of: job)
                    self?.outcomes[id] = outcome
                }
            }
        } else if !frame.original.isAvailable {
            skipped.add(.notConnected); done += 1
        } else {
            failures.append(Failure(row: row, reason: L("It could not be developed now.")))
            done += 1
        }
    }

    /// The develops in flight that have ended: developed, skipped (a page took it), taken off, or failed with why.
    private func sweep(_ model: AppServices) {
        for (id, row) in inFlight {
            guard let f = model.library.frame(id) else {
                inFlight[id] = nil; failures.append(Failure(row: row, reason: L("It left the library."))); done += 1; continue
            }
            guard !f.develop.isBusy else { continue }
            // One of the batch's own: its outcome is told first (the queue tells the frame's state before its waiters).
            let job = jobs[id]
            if job != nil, outcomes[id] == nil, !isBroken("counts") { continue }
            inFlight[id] = nil
            done += 1
            if case .failed(let why) = f.develop {
                failures.append(Failure(row: row, reason: why.isEmpty ? L("It could not be developed.") : L(shown: why)))
            } else if f.shownDevelop != nil {
                developed += 1
            } else if !isBroken("counts"), model.openSession(id) != nil {
                // Opened in Develop after it was handed over: the page took the queue's job (`OpenFrameSession.open`) and
                // develops it itself.
                skipped.open += 1
            } else if !isBroken("counts"), job != nil, outcomes[id] == .cancelled {
                interrupted += 1
            } else {
                failures.append(Failure(row: row, reason: L("It could not be developed.")))
            }
        }
    }

    // MARK: words

    /// The strip's line: "Developing 37 of 212", then "212 developed", "209 developed · 3 failed". Its parts add up to the
    /// number the button said: what the run skipped when it reached a picture (edited meanwhile, open in Develop, a row
    /// given twice) and what a Stop left are said too — "205 developed · 2 skipped · 3 failed · 2 stopped" — never folded
    /// into "developed" or left out (2026-11-25: an open frame read developed, and a repeated row was in no part).
    var line: String {
        switch phase {
        case .idle: return ""
        case .running: return L("Developing \(Fmt.thousands(min(done + 1, max(total, done + 1)))) of \(Fmt.thousands(max(total, done)))")
        case .ended:
            var s = L("\(Fmt.thousands(developed)) developed")
            if skipped.all > 0, !isBroken("counts") { s += " · " + L("\(Fmt.thousands(skipped.all)) skipped") }
            if !failures.isEmpty { s += " · " + L("\(Fmt.thousands(failures.count)) failed") }
            if stopped > 0, !isBroken("counts") { s += " · " + L("\(Fmt.thousands(stopped)) stopped") }
            else if wasStopped { s += " · " + L("stopped") }
            return s
        }
    }
    /// The ended line's parts, in the order it says them (a check adds them up against `total`).
    var parts: (developed: Int, skipped: Int, failed: Int, stopped: Int) { (developed, skipped.all, failures.count, stopped) }
    /// The same while running, in a narrow strip: "37 of 212".
    var shortLine: String { L("\(Fmt.thousands(min(done + 1, max(total, done + 1)))) of \(Fmt.thousands(max(total, done)))") }
    /// The ring's fraction while running.
    var fraction: Double { total > 0 ? min(Double(done) / Double(total), 1) : 0 }
    /// The strip shows the batch: running, or ended and not dismissed.
    var showsInStrip: Bool { phase == .running || (phase == .ended && !dismissed) }
}
