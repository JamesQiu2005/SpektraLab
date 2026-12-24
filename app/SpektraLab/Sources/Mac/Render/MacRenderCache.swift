//  MacRenderCache.swift — the Mac's full-size renders around what a person is looking at.
//
//  The owner, 2026-10-24: "the desktop scheduler is solid enough; minimum or no change at all should be made
//  to it. What changes is the external cache system around it, and what is put into the scheduler." So this
//  file decides only **what is submitted, and when**; the scheduler orders it (`JobKind`'s priorities) and
//  the renders' book keeps it (`WorkingCopies.fullLimit`, an LRU by bytes on disk). Nothing here renders.
//
//  **The develop page's neighbours, made ahead** (`developing`). While a person inspects a frame at full
//  size in Develop — its page has asked for its full render (`FullView`) — the filmstrip's frames beside it
//  are rendered too, so that stepping to one and zooming shows it at once, and its export reads it
//  (`EngineHost.cached`):
//
//  - **after the current one, never before**: a prefetch is submitted only once the current frame's own
//    render is on disk (or it has none to have), and **one at a time**: the next when the last has ended;
//  - **below the current one**: as an `importDevelop` (priority 5), where the page's edits are 1, its zoom
//    and exports 3 and its cards 4 — so a running prefetch gives way to any of them (the scheduler's own
//    `yield`) and a queued one waits for them;
//  - **the nearest first**, in the way the person is going: +1, −1, +2, −2 (or the other way round after a
//    step back), two each side — **on a Mac with 16 GB or less, +1 only** (`PrefetchPolicy`, the owner,
//    2026-11-13: each is a full-size decode and render, 0.9–6.3 GB, and on such a Mac the four back to back are
//    swap);
//  - **only with room on the host**: none where the host's headroom, once the prefetch's price is paid, would
//    be under `PrefetchPolicy.floorBytes` (the same rule above and below 16 GB);
//  - **cancelled when the person moves on** (`developing` with another frame): a prefetch that has not
//    started goes, and so does one under way for a frame no longer beside the current one; one for the
//    frame stepped to is left, and is that page's when it asks (`FullRenderJobs.promote`: taken over
//    under way, asked again at the page's standing if it has not started);
//  - **within the renders' limit**: a neighbour is not made where its render would not fit beside the
//    current one's and the neighbours' already kept (`fits`) — a prefetch that pushed out the render it
//    was made beside would be work thrown away;
//  - **only while inspecting**: a person who never zooms past the preview pays for nothing.
//
//  **The neighbours' decodes, before they are stepped to** (`considerOpens`, 2026-12-22). A RAW's first open decodes its
//  file, 0.55–1.1 s of the 1.5–1.75 s until its first picture; every later one reads the decode kept on disk (`RawProxy`)
//  in 20 ms. So while the develop page rests on a frame, the decodes of the frames beside it are made and kept: +1, −1 (+1
//  alone on a Mac of 16 GB or less), one at a time, only with the scheduler idle and only with room on the host
//  (`PrefetchPolicy.allows`), and given up between two bands (25–50 ms) the moment anything is asked of the engine. Nothing
//  is developed (the owner, 2026-10-24: a develop is a person's act); what stays is 22–31 MB of disk a frame, under the
//  working copies' own limit, the one read longest ago going first (Settings › Storage).
//
//  **The Light Table's films** (`attach`): a film shown larger than its kept develop, or with none, is read
//  from its full render where one is kept (`fullRef`), and otherwise one `fullView` job is asked for it,
//  once (`tableWants`); a frame with no more to it than its preview and nothing kept has its preview
//  develop asked instead. The film wears the develop ring meanwhile (`LightTableController.making`). A film
//  taken off, or the table closed, cancels its job if it has not started (`tableLetsGo`).
//
//  **What the renders' limit may not take** (`pinned`): the current Develop frame's render.

#if SPK_ENGINE
import Foundation
import os

@MainActor
final class MacRenderCache {
    private weak var model: AppServices?
    private let log = Logger(subsystem: "com.spektralab.mac", category: "rendercache")

    // MARK: Develop

    /// The frame on the develop page, and the filmstrip it is in.
    private(set) var current: LibraryFrame.ID?
    /// The filmstrip as the page has it now (read when it is needed: the strip is filled after the page appears).
    private var stripOf: () -> [LibraryFrame.ID] = { [] }
    private var strip: [LibraryFrame.ID] { stripOf() }
    /// +1 after a step forward, −1 after a step back.
    private var direction = 1
    /// The person has zoomed past the preview during this visit to Develop.
    private(set) var inspecting = false
    /// The one prefetch under way or queued.
    private(set) var prefetch: (frame: LibraryFrame.ID, job: UUID)?
    /// The decode being made ahead (`considerOpens`), and the word that stops it.
    private var opening: (frame: LibraryFrame.ID, stop: Locked<Bool>)?
    private var opens: Task<Void, Never>?
    /// The frames whose decodes were made ahead, and those that could not be: not asked again this launch.
    private(set) var openedAhead: Set<LibraryFrame.ID> = []
    private var opensGivenUp: Set<LibraryFrame.ID> = []
    /// How long the page rests before a neighbour's decode is begun.
    static let opensAfter = 0.4
    #if DEBUG
    /// `--perf-check-break cold-neighbours`: no decode is made ahead, as before.
    static var opensNone = false
    #endif

    /// How far each side the neighbours are made, where the Mac's memory allows (`policy`).
    var reach = 2
    /// Which of them, by this Mac's memory, and whether the host has room for one now (`PrefetchPolicy`).
    var policy = PrefetchPolicy.current()

    /// What was decided, for the check (`MacRenderCheck`) and the log.
    struct Event: Sendable {
        let at: Date
        let what: String
        let frame: LibraryFrame.ID?
        let job: UUID?
    }
    private(set) var events: [Event] = []

    // MARK: the Light Table

    private weak var table: LightTableController?
    /// Each film's job asked by the table, by frame.
    private(set) var tableJobs: [LibraryFrame.ID: UUID] = [:]
    private struct ContactSheetHold {
        let frames: Set<LibraryFrame.ID>
        var names: Set<String>
    }
    private var contactSheets: [UUID: ContactSheetHold] = [:]
    /// Films whose preview develop the table asked for (no full render to be had).
    private var tableDevelops: Set<LibraryFrame.ID> = []
    /// Renders asked for and not made (failed, or cancelled): not asked again while the table is open.
    private var tableGaveUp: Set<String> = []
    private var ringWatch: Task<Void, Never>?
    /// The pass that reads a kept render for the table (`FullDetail.shared`).
    private(set) var pass: FullDetail?
    private var ended: NSObjectProtocol?

    init(model: AppServices) {
        self.model = model
        FullView.onState = { [weak self] frame, state in self?.pageRender(frame, state) }
        LightTableFullRead.onRead = { [weak model] url, bytes in model?.originals.copies.noteFull(url, bytes: bytes) }
        ended = NotificationCenter.default.addObserver(forName: .spkFullRenderEnded, object: nil, queue: .main) { [weak self] note in
            guard let frame = note.userInfo?["frame"] as? UUID, let job = note.userInfo?["job"] as? UUID,
                  let name = note.userInfo?["name"] as? String else { return }
            let made = note.userInfo?["made"] as? Bool ?? false
            MainActor.assumeIsolated { self?.renderEnded(frame, job: job, name: name, made: made) }
        }
    }

    private func event(_ what: String, _ frame: LibraryFrame.ID? = nil, job: UUID? = nil) {
        events.append(Event(at: Date(), what: what, frame: frame, job: job))
        if events.count > 400 { events.removeFirst(events.count - 400) }
        log.info("\(what, privacy: .public)")
    }

    private func made(_ id: LibraryFrame.ID) -> (LibraryFrame, FullRenderJobs.Made)? {
        guard let model, let f = model.library.frame(id), let m = FullRenderJobs.made(f, darkroom: model.darkroom) else { return nil }
        return (f, m)
    }

    /// Full renders in use by Develop and active contact sheets.
    var pinned: Set<String> {
        var names = Set(contactSheets.values.flatMap(\.names))
        if let current, let (_, m) = made(current) { names.insert(m.ask.url.lastPathComponent) }
        return names
    }

    // MARK: - Develop

    /// The page host that last said what it shows: a host that goes after another has come says nothing.
    private var host: UUID?

    /// The develop page shows `id` (nil: Develop has closed), in the filmstrip `strip`. `host` is the page's
    /// host: a host's going (`id` nil) is heard only from the host that spoke last — SwiftUI may bring the
    /// next one before the last one has gone.
    func developing(_ id: LibraryFrame.ID?, strip: @escaping () -> [LibraryFrame.ID], host: UUID? = nil) {
        if let host {
            if id == nil, self.host != nil, self.host != host { return }
            self.host = id == nil ? nil : host
        }
        guard let id else {
            if let p = prefetch { cancelPrefetch(p, why: "Develop closed") }
            opens?.cancel(); opens = nil
            opening?.stop.withLock { $0 = true }
            if current != nil { event("Develop closed", current) }
            current = nil
            inspecting = false
            stripOf = { [] }
            return
        }
        stripOf = strip
        guard id != current else { consider(); considerOpens(); return }
        let ids = strip()
        if let old = current, let i = ids.firstIndex(of: old), let j = ids.firstIndex(of: id) { direction = j >= i ? 1 : -1 }
        current = id
        event("the develop page is on a frame (a strip of \(ids.count))", id)
        // Moving on: a prefetch that has not started goes, and one under way for a frame no longer beside.
        // One for the frame stepped to is its page's now, started or not (`FullRenderJobs.promote`).
        if let p = prefetch, p.frame != id, let model {
            let running = FullRenderJobs.isRunning(p.job, in: model.scheduler)
            if !running || !neighbours(of: id).contains(p.frame) {
                cancelPrefetch(p, why: running ? "moved away from it" : "moved on before it started")
            }
        }
        consider()
        considerOpens()
    }

    /// The decodes of the frames beside the current one, made ahead (the header's note).
    func considerOpens() {
        #if DEBUG
        if Self.opensNone { return }
        #endif
        guard opens == nil, current != nil else { return }
        opens = Task { [weak self] in
            var rested = 0.0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, let model = self.model, let current = self.current, !Task.isCancelled else { return }
                rested = model.scheduler.isIdle && model.openSession(current)?.isDragging != true ? rested + 0.05 : 0
                guard rested >= Self.opensAfter else { continue }
                // The zoom's own pass, once a launch: its kernels were compiled in the first zoom's wait (0.6 s of it).
                FullDetail.prepare(model.darkroom)
                guard let next = self.nextOpen(beside: current) else { self.opens = nil; return }
                let price = model.scheduler.costModel.estimate(
                    RenderJob(frameID: next.id, kind: .importDevelop, tier: .preview, canvas: next.canvas(next.edit), decodesOriginal: true,
                              original: model.darkroom.decodeSize(next), rawDecode: true), mode: .whole).phoneBytes
                guard self.policy.allows(cost: price, headroom: model.scheduler.readMemory().phoneHeadroom) else {
                    self.event("decode ahead skipped: no room on the host", next.id)
                    self.opens = nil
                    return
                }
                let stop = Locked<Bool>(false)
                self.opening = (next.id, stop)
                // Anything asked of the engine meanwhile has the GPU: the decode is given up, and begun again at the next rest.
                let watch = Task { [weak self] in
                    while !Task.isCancelled {
                        if model.scheduler.isIdle == false || self?.current != current { stop.withLock { $0 = true }; return }
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                }
                let made = await model.darkroom.makeProxy(next) { stop.withLock { $0 } }
                watch.cancel()
                self.opening = nil
                if made {
                    self.openedAhead.insert(next.id)
                    self.event("decode made ahead", next.id)
                } else if !stop.withLock({ $0 }) {
                    self.opensGivenUp.insert(next.id)
                }
                rested = 0
            }
        }
    }

    /// The nearest frame beside `id` whose first open would decode its RAW.
    private func nextOpen(beside id: LibraryFrame.ID) -> LibraryFrame? {
        guard let model, let i = strip.firstIndex(of: id) else { return nil }
        for d in policy.offsets(direction: direction, reach: 1) where strip.indices.contains(i + d) {
            guard let f = model.library.frame(strip[i + d]), !opensGivenUp.contains(f.id), !f.isComposite, f.edit.appliesFilm,
                  model.darkroom.decodesRAW(f, edit: f.edit) else { continue }
            return f
        }
        return nil
    }

    /// The frames beside `id` in the strip that are made ahead, nearest first, the way the person is going
    /// first: +1, −1, +2, −2 — or +1 alone on a Mac with 16 GB or less (`policy`).
    func neighbours(of id: LibraryFrame.ID) -> [LibraryFrame.ID] {
        guard let i = strip.firstIndex(of: id) else { return [] }
        return policy.offsets(direction: direction, reach: reach).compactMap { d in strip.indices.contains(i + d) ? strip[i + d] : nil }
    }

    /// A page's full render changed state: zoomed, the visit is an inspection; here, the neighbours follow.
    private func pageRender(_ frame: LibraryFrame.ID, _ state: FullView.State) {
        guard frame == current else { return }
        switch state {
        case .rendering, .waiting:
            if !inspecting { event("inspecting at full size", frame) }
            inspecting = true
        case .ready:
            if !inspecting { event("inspecting at full size", frame) }
            inspecting = true
            consider()
        case .off, .failed:
            break
        }
    }

    private func cancelPrefetch(_ p: (frame: LibraryFrame.ID, job: UUID), why: String) {
        guard let model else { return }
        prefetch = nil
        model.scheduler.cancel(p.job)
        event("prefetch cancelled: \(why)", p.frame, job: p.job)
    }

    /// Whether a render of `bytes` fits in the renders' limit beside the current one's and the
    /// neighbours' already kept.
    private func fits(_ bytes: Int64, beside: [LibraryFrame.ID]) -> Bool {
        guard let model else { return false }
        let copies = model.originals.copies
        var kept: Int64 = 0
        for id in beside {
            guard let (_, m) = made(id) else { continue }
            kept += copies.fulls[m.ask.url.lastPathComponent]?.bytes ?? 0
        }
        return kept + bytes <= copies.fullLimit
    }

    /// The next prefetch, if one is due: inspecting, nothing under way, the current frame's own render here.
    func consider() {
        guard let model, inspecting, prefetch == nil, let current, model.darkroom.makesPictures else { return }
        if let (_, m) = made(current), FullRenderJobs.reader(m) == nil { return }      // the current one first
        let around = neighbours(of: current)
        for id in around {
            guard let (f, m) = made(id) else { continue }
            if FullRenderJobs.reader(m) != nil || FullRenderJobs.flight(m.ask) != nil { continue }
            guard fits(m.estimatedBytes, beside: [current] + around) else {
                event("prefetch skipped: no room in the renders' limit", id)
                continue
            }
            // The host, as the scheduler reads it, against what this prefetch is priced at: a speculative render
            // never takes the host under the floor (`PrefetchPolicy.allows`); it is asked again at the next step.
            let price = model.scheduler.costModel.estimate(FullRenderJobs.job(f, m, kind: .importDevelop), mode: .whole).phoneBytes
            let headroom = model.scheduler.readMemory().phoneHeadroom
            guard policy.allows(cost: price, headroom: headroom) else {
                event("prefetch skipped: the host has \(headroom >> 20) MB, the render is priced at \(price >> 20) MB", id)
                return
            }
            guard let job = FullRenderJobs.submit(f, m, kind: .importDevelop, asker: .prefetch,
                                                  scheduler: model.scheduler, darkroom: model.darkroom) else { continue }
            prefetch = (id, job)
            event("prefetch submitted", id, job: job)
            return
        }
    }

    /// Why no prefetch is under way, for the check and the log.
    func diagnosis() -> [String: Any] {
        guard let model, let current else { return ["current": "none"] }
        var out: [String: Any] = ["inspecting": inspecting, "strip": strip.count, "prefetch": prefetch != nil]
        if let (_, m) = made(current) {
            out["current_made"] = m.ask.url.lastPathComponent
            out["current_on_disk"] = FullRenderJobs.reader(m) != nil
            out["current_file_exists"] = FileManager.default.fileExists(atPath: m.ask.url.path)
        } else { out["current_made"] = "none" }
        out["neighbours"] = neighbours(of: current).map { id -> [String: Any] in
            guard let (_, m) = made(id) else { return ["made": "none", "frame": model.library.frame(id)?.fileName ?? "?"] }
            return ["frame": model.library.frame(id)?.fileName ?? "?", "on_disk": FullRenderJobs.reader(m) != nil,
                    "in_flight": FullRenderJobs.flight(m.ask) != nil, "mb": m.estimatedBytes >> 20]
        }
        out["files"] = model.originals.copies.fulls.keys.sorted()
        out["carried"] = MacDevelopCarry.shared.frames.count
        out["carried_has_current"] = MacDevelopCarry.shared.frames.contains(current)
        return out
    }

    private func renderEnded(_ frame: LibraryFrame.ID, job: UUID, name: String, made: Bool) {
        if let p = prefetch, p.job == job {
            prefetch = nil
            event(made ? "prefetch made" : "prefetch ended unmade", frame, job: p.job)
            consider()
        }
        if tableJobs[frame] == job {
            tableJobs[frame] = nil
            if !made { tableGaveUp.insert(name) }
            event(made ? "table render made" : "table render ended unmade", frame, job: job)
            table?.rendersChanged()
            updateRings()
        }
    }

    // MARK: - the Light Table

    /// The table's page opened: its films read what is kept, and ask for what is not.
    func attach(_ c: LightTableController) {
        table = c
        tableGaveUp = []
        c.canMakeFull = { [weak self] f in self?.model.map { FullRenderJobs.made(f, darkroom: $0.darkroom) != nil } ?? false }
        c.fullRender = { [weak self] f in self?.fullRef(f) }
        c.wantsFull = { [weak self] ids in self?.tableWants(ids) }
        c.letsGo = { [weak self] ids in self?.tableLetsGo(ids) }
        c.makesFullForExport = { [weak self] ids, cancel in await self?.makeAndWait(ids, cancel: cancel) }
        c.holdsFullForExport = { [weak self] ids in self?.holdForContactSheet(ids) ?? {} }
        if pass == nil, let model {
            Task { [weak self, weak c] in
                guard let made = try? await FullDetail.shared(model.darkroom) else { return }
                self?.pass = made
                c?.rendersChanged()
            }
        }
    }

    /// A frame's full render kept on disk, as the table reads it; nil where there is none, or before the
    /// pass that reads it is made.
    func fullRef(_ f: LibraryFrame) -> LightTableFullRef? {
        guard let pass, let model, let m = FullRenderJobs.made(f, darkroom: model.darkroom), let reader = FullRenderJobs.reader(m) else { return nil }
        let finished = reader.header.finished
        return LightTableFullRef(url: m.ask.url, stamp: m.ask.stamp, adjustments: f.edit.adjustments,
                                 bytes: Int64(reader.header.fileBytes), longEdge: max(finished.width, finished.height), pass: pass,
                                 marks: WatermarkComposite.Laid(f.edit, isComposite: f.isComposite))
    }

    /// Films on the table with nothing kept as large as they are shown: one job each, the first time.
    func tableWants(_ ids: Set<LibraryFrame.ID>) {
        guard let model, model.darkroom.makesPictures else { return }
        var asked = false
        for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard tableJobs[id] == nil, let f = model.library.frame(id) else { continue }
            if let m = FullRenderJobs.made(f, darkroom: model.darkroom) {
                let name = m.ask.url.lastPathComponent
                for token in Array(contactSheets.keys) where contactSheets[token]?.frames.contains(id) == true {
                    contactSheets[token]?.names.insert(name)
                }
                if FullRenderJobs.reader(m) != nil { table?.rendersChanged(); continue }      // kept meanwhile
                if tableGaveUp.contains(name) { continue }
                guard let job = FullRenderJobs.submit(f, m, kind: .fullView, asker: .table,
                                                      scheduler: model.scheduler, darkroom: model.darkroom) else {
                    tableGaveUp.insert(name)
                    continue
                }
                tableJobs[id] = job
                event("table render asked", id, job: job)
                asked = true
            } else if !f.develop.isBusy, !tableDevelops.contains(id), model.openSession(id) == nil,
                      model.darkroom.needsDevelop(f) {
                // No more to it than its preview, and nothing kept (or a develop whose file is missing,
                // `DevelopedPicture.isMissing`, or one of an edit it no longer has: a paste onto it, the
                // stale test Export uses since 2026-11-05): its own develop, asked for this one frame.
                tableDevelops.insert(id)
                model.develop(id)
                event("table develop asked", id)
                asked = true
            }
        }
        if asked { updateRings() }
    }

    /// Films off the table, or the table closed: their jobs that have not started go.
    func tableLetsGo(_ ids: Set<LibraryFrame.ID>) {
        guard let model else { return }
        for id in ids {
            guard let job = tableJobs[id], !FullRenderJobs.isRunning(job, in: model.scheduler) else { continue }
            tableJobs[id] = nil
            model.scheduler.cancel(job)
            event("table render cancelled: off the table before it started", id, job: job)
        }
        tableDevelops.subtract(ids)
        updateRings()
    }

    private func holdForContactSheet(_ ids: Set<LibraryFrame.ID>) -> () -> Void {
        let token = UUID()
        let names = Set(ids.compactMap { made($0)?.1.ask.url.lastPathComponent })
        contactSheets[token] = ContactSheetHold(frames: ids, names: names)
        return { [weak self] in
            guard let self else { return }
            self.contactSheets[token] = nil
            self.model?.originals.copies.trimFull()
            self.table?.rendersChanged()
        }
    }

    /// The sheet can stop waiting while the table's render jobs continue.
    func makeAndWait(_ ids: Set<LibraryFrame.ID>, cancel: LightTableExportCancel) async {
        guard let model else { return }
        tableWants(ids)
        let previewDeadline = ContinuousClock.now.advanced(by: .seconds(60))
        while !cancel.isCancelled, !Task.isCancelled {
            let rendering = ids.contains { tableJobs[$0] != nil }
            let developing = ContinuousClock.now < previewDeadline &&
                ids.contains { model.library.frame($0)?.develop.isBusy == true }
            guard rendering || developing else { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// The rings: each film's job, how far it is, read from the scheduler while any is under way.
    private func updateRings() {
        ringWatch?.cancel()
        ringWatch = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let model = self.model else { return }
                var making: [LibraryFrame.ID: Double] = [:]
                for (frame, job) in self.tableJobs {
                    let s = model.scheduler.snapshots.first { $0.id == job }
                    if case .running(let p)? = s?.state { making[frame] = p.fraction } else { making[frame] = -1 }
                }
                for frame in self.tableDevelops {
                    switch model.library.frame(frame)?.develop {
                    case .developing(let p)?: making[frame] = p
                    case .queued?, .waiting?: making[frame] = -1
                    default: break
                    }
                }
                self.table?.setMaking(making)
                if making.isEmpty { self.tableDevelops = []; return }
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }
}
#endif
