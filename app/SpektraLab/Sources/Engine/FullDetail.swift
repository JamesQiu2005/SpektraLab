//  FullDetail.swift — the develop page zoomed past its preview: the full render, the part of it on screen.
//
//  The page's picture is the engine's render at the preview's size (2,400 px).
//  Zoomed past one of its pixels to one of the screen's, it was drawn larger
//  than it was made: a 45 MP RAW looked like a 4 MP one. Now, from that zoom
//  on (`DevelopCanvas`), the frame's render at full size is asked for once
//  (`FullView.want`) — an export's at Full, through the one scheduler, kept on
//  disk (`FullRender`) — and the part of it on screen is laid over the preview.
//
//  **What the page holds for it is the screen's pixels, not the picture's.**
//  The part on screen is read from disk by the tiles it touches — from the
//  half size when it is shown at half or less — and made the screen's size in
//  one pass on the GPU (`spkFullDetail`): averaged over each screen pixel's
//  footprint, out of the engine's working space into Display P3 by the
//  engine's own output transform, and Edit's Light, Curve and Colour laid on as
//  the export lays them (`Layer2Export`: the same functions, the vignette over
//  the whole picture before the host's turn). At 1,180 × 1,250 screen pixels
//  that is a read of at most four times them (the half size's own rounding)
//  and a picture of them: 25-50 MB for a moment, 12 MB kept while shown.
//
//  - **Edited, it is let go at once**: any change the render is of (film,
//    paper, exposure, crop of the picture, film edge, decode) cancels the job
//    and takes the detail off (`editChanged`); a change of Edit's layer or of
//    Edit's crop does not — the render is the same, and the detail is drawn
//    again with the new layer.
//  - **Kept with the last ones looked at** (2026-10-24; until then one at a time): the renders have a
//    limit of their own, the one used longest ago going first, never the one this page shows or is
//    making (`WorkingCopies.fullLimit`, `pinnedName`).
//  - **Made once, whoever asks** (`FullRenderJobs`): a render the Light Table or the Mac's prefetch is
//    already making is the page's when its zoom asks for it — taken over where it is under way, asked
//    again at the page's standing where it has not started.
//
//  Not measured on a host yet: a simulator's times are this Mac's.

#if SPK_ENGINE
import CoreGraphics
import Foundation
import Metal
import Observation
import os

@MainActor
@Observable
final class FullView {
    enum State: Equatable {
        /// Not asked for, or not to be had (a pair, a frame no larger than its preview).
        case off
        /// The render is on its way: 0…1.
        case rendering(Double)
        /// It waits its turn: why, in English (shown through `L(shown:)`).
        case waiting(String)
        case ready
        case failed
    }

    /// The part of the finished picture on screen, at its own pixels.
    struct Detail {
        let image: CGImage
        /// Where it is on the finished picture: normalised, top-left origin.
        let rect: CGRect
        let adjustments: Adjustments
        /// The 成片 layers it carries (PRD-E): the page shows it only while they are the edit's.
        let layers: FinishedLayers?
        /// The 成片 watermarks drawn over it (PRD-8): the page shows it only while they are the edit's.
        var marks: WatermarkComposite.Laid? = nil
    }

    /// What the canvas asks to see.
    struct Ask: Equatable {
        /// On the finished picture: normalised, top-left origin.
        var rect: CGRect
        /// The screen's pixels it covers.
        var pixels: PixelSize
        var adjustments: Adjustments
        /// The edit's 成片 layers (`AppServices.finishedLayers`): nil, today's pass.
        var layers: FinishedLayers? = nil
        /// The photograph's 成片 watermarks (`WatermarkComposite.Laid`): nil, none — and while the canvas draws them.
        var marks: WatermarkComposite.Laid? = nil
    }

    let frameID: LibraryFrame.ID
    private(set) var state: State = .off {
        didSet { if state != oldValue { Self.onState?(frameID, state) } }
    }
    /// Every page's render changing state: the Mac's prefetch starts when the page's own is here.
    @ObservationIgnored static var onState: (@MainActor (LibraryFrame.ID, State) -> Void)?
    private(set) var detail: Detail?

    @ObservationIgnored private let library: FrameCatalog
    @ObservationIgnored private let scheduler: RenderQueue
    @ObservationIgnored private let darkroom: EngineRouter?
    @ObservationIgnored private var kept: (ask: FullRender.Ask, reader: FullRender.Reader)?
    @ObservationIgnored private var job: (id: UUID, stamp: String)?
    @ObservationIgnored private var watcher: Task<Void, Never>?
    @ObservationIgnored private var bringing: Task<Void, Never>?
    @ObservationIgnored private var asked: Ask?
    @ObservationIgnored private var drawing = false
    @ObservationIgnored private var zoomed = false
    @ObservationIgnored private var again: Task<Void, Never>?
    @ObservationIgnored private let log = Logger(subsystem: "com.spektralab.mac", category: "fullview")
    /// 修复 owns the page's canvas (`OpenFrameSession.heldRepairs`): the repairs the zoom's render is of meanwhile — the
    /// page's picture's — so a mark asks for no full render and the detail on screen stays; nil, the edit's own.
    @ObservationIgnored private var heldRepairs: [RepairLayer]?

    init(frameID: LibraryFrame.ID, library: FrameCatalog, scheduler: RenderQueue, darkroom: EngineRouter?) {
        self.frameID = frameID
        self.library = library
        self.scheduler = scheduler
        self.darkroom = darkroom
        // A page opened on the frame asks again for a render that failed before (`FullRenderJobs.failures`).
        FullRenderJobs.forgetFailures(of: frameID)
    }

    /// Whether a frame has more to show than its preview: a photograph whose
    /// original is a quarter larger or more, that the engine develops.
    static func hasMore(_ frame: LibraryFrame) -> Bool {
        // Not a piece made of frames — a pair, or a double exposure (RFC-048 §6): its full render is an export's.
        !frame.isComposite && !frame.isDemo && frame.originalSize.longEdge * 4 > frame.previewSize.longEdge * 5
    }

    /// The render this page shows or is making, by its file's name: the one the renders' limit never
    /// takes (`WorkingCopies.fullInUse`).
    var pinnedName: String? { kept?.ask.url.lastPathComponent ?? jobName }
    @ObservationIgnored private var jobName: String?

    // MARK: the part on screen, without the whole (2026-12-22)
    //
    // At 100 % a window shows two or three of a frame's 45 megapixels, and the zoom waited for all of them: 3.3 s the first
    // time, 1.4 s after every edit, 5.4-5.8 GB at the peak and 456 MB written. Now the engine renders what is looked at
    // (`SpkEngine.renderRegion`): the same nodes with the same numbers on the part and the context its blurs reach for, equal
    // to the whole render within the parity bar. The whole one is still what is shown where it is on disk already, where the
    // frame is shown at half its pixels or less (most of it is on screen then), and where the edit reads the whole frame.

    /// The part last made, and the render it is of.
    @ObservationIgnored private var part: (ask: FullRender.Ask, part: FullPart)?
    @ObservationIgnored private var partJob: (id: UUID, stamp: String, at: PixelRect, wide: Bool)?
    /// The render whose part the engine refused: made whole.
    @ObservationIgnored private var refusedStamp: String?
    @ObservationIgnored private var slow: Task<Void, Never>?
    /// How long a part and its source are held after the canvas is back within its preview (`unwant`).
    static let holdsPartFor = 10.0
    @ObservationIgnored private var leaving: Task<Void, Never>?
    /// How long a part may take before the page says it is developing: a part is 0.15-0.3 s, and words that come and go
    /// inside that are a flicker.
    static let saysAfter = 0.5
    #if DEBUG
    /// `--perf-check-break whole-zoom`: every zoom renders the whole frame, as before.
    @ObservationIgnored static var wholeOnly = false
    #endif

    /// The canvas rests on `ask`: the part of it at the render's own pixels.
    func look(at ask: Ask) {
        zoomed = true
        leaving?.cancel(); leaving = nil
        guard !underHand else { return }
        guard let found = partable(ask) else {
            dropPart()
            want()
            show(ask)
            return
        }
        asked = ask
        let (frame, made, at, header) = found
        // What is on the page already.
        if detail != nil, drawnOf == made.ask, drawnAsk == ask { state = .ready; return }
        widening?.cancel(); widening = nil
        if let part, part.ask == made.ask, part.part.at.contains(at) {
            state = .ready
            draw()
            widen(at)
            return
        }
        if let partJob, partJob.stamp == made.ask.stamp {
            // One at a time: the newest is asked when it lands. One made for the pans to come gives way to what is looked at.
            if !partJob.wide || partJob.at.contains(at) { return }
        }
        guard halo?.stamp == made.ask.stamp else { askHalo(frame, made); return }
        submitPart(frame, made, at: at, header: header)
    }

    /// How far the render's parts reach past themselves, asked of the engine once a render: what a part opens, and so its
    /// price, is mostly that. The canvas's newest place is looked at when the answer is here.
    @ObservationIgnored private var halo: (stamp: String, pixels: Int)?
    @ObservationIgnored private var askingHalo: String?

    private func askHalo(_ frame: LibraryFrame, _ made: FullRenderJobs.Made) {
        let stamp = made.ask.stamp
        guard askingHalo != stamp, let darkroom else { return }
        askingHalo = stamp
        Task { [weak self] in
            let pixels = await darkroom.partHalo(frame, plan: made.plan)
            guard let self, self.askingHalo == stamp else { return }
            self.askingHalo = nil
            if let pixels { self.halo = (stamp, pixels) } else { self.refusedStamp = stamp }
            if self.zoomed, let asked = self.asked { self.look(at: asked) }
        }
    }

    /// What the engine holds open for this page's parts, once one is made: a smaller part of it develops all of it again.
    @ObservationIgnored private var heldOpen: PixelSize?

    // **The pans to come.** The part on screen is made first; once the canvas has rested on it, the part is made again with
    // half a window more on each side, and a pan within that is a pass of 10 ms over pixels already here. Asked again when a
    // pan has used most of a side up. Its pixels are 8 bytes each, `widest` at most, and go with the zoom.
    static let widensAfter = 0.35
    static let widest = 16_000_000
    @ObservationIgnored private var widening: Task<Void, Never>?

    private func widen(_ at: PixelRect) {
        guard partJob == nil, let part else { return }
        // Nothing follows: the render's buffers go back (a second after the last, not the engine's own sixty).
        defer { if widening == nil { settle() } }
        let h = part.part.header, held = part.part.at
        // The margin wanted, and what is left of it: a side at the frame's edge has all it can have.
        let mx = at.width / 2, my = at.height / 2
        func short(_ have: Int, _ edge: Int, _ want: Int) -> Bool { have < want / 2 && have < edge }
        guard short(at.x - held.x, at.x, mx) || short(held.maxX - at.maxX, h.width - at.maxX, mx)
                || short(at.y - held.y, at.y, my) || short(held.maxY - at.maxY, h.height - at.maxY, my) else { return }
        let x0 = max(0, at.x - mx), y0 = max(0, at.y - my)
        let wide = PixelRect(x: x0, y: y0, width: min(h.width, at.maxX + mx) - x0, height: min(h.height, at.maxY + my) - y0)
        guard wide != held, wide.width * wide.height <= Self.widest else { return }
        widening = Task { [weak self] in
            guard await self?.rested() == true, let self else { return }
            guard self.zoomed, !self.underHand, self.partJob == nil,
                  let asked = self.asked, let (frame, made, now, header) = self.partable(asked), now == at else {
                _ = await self.darkroom?.trimEngine()
                return
            }
            self.submitPart(frame, made, at: wide, header: header, wide: true)
        }
    }

    /// Whether `ask` is a pass over pixels already here: nothing to render, nothing to wait for.
    func holds(_ ask: Ask) -> Bool {
        guard !underHand else { return false }
        if kept != nil { return true }
        guard let part, let reach = FullDetail.reach(part.part.header, rect: ask.rect, pixels: ask.pixels, own: true) else { return false }
        return part.part.at.contains(reach.at)
    }

    /// The picture is in a hand at 100 %: the part under it as it goes, from the pixels here. Asks the engine for nothing.
    func follow(_ ask: Ask) {
        guard zoomed, ask != asked, holds(ask) else { return }
        widening?.cancel(); widening = nil
        asked = ask
        draw()
    }

    /// The part of the render `ask` reads, where it can be made alone.
    private func partable(_ ask: Ask) -> (LibraryFrame, FullRenderJobs.Made, PixelRect, FullRender.Header)? {
        #if DEBUG
        if Self.wholeOnly { return nil }
        #endif
        guard let darkroom, var frame = library.frame(frameID) else { return nil }
        if let heldRepairs { frame.edit.repairs = heldRepairs }
        guard let made = FullRenderJobs.made(frame, darkroom: darkroom), made.ask.stamp != refusedStamp, kept?.ask != made.ask,
              darkroom.makesParts(frame, plan: made.plan, isRAW: made.isRAW), !darkroom.isAway(frame),
              FullRenderJobs.reader(made) == nil else { return nil }
        let size = made.plan.engineCanvas
        let header = FullRender.Header(width: size.width, height: size.height, tile: FullRender.tile, stamp: made.ask.stamp,
                                       turnsAfter: made.plan.turnsAfter)
        // The pass averages four pixels a side at most.
        guard let reach = FullDetail.reach(header, rect: ask.rect, pixels: ask.pixels, own: true), reach.step <= 4 else { return nil }
        return (frame, made, reach.at, header)
    }

    private func settle() {
        widening = Task { [weak self] in
            guard await self?.rested() == true, let self, self.partJob == nil else { return }
            _ = await self.darkroom?.trimEngine()
        }
    }

    /// `widensAfter` of rest, and then the queue's: the next frame's decode, made ahead at the same rest, is let finish. (Given
    /// up where the queue was busy at that moment, the pans' margin was never made and 2.7 GB of idle buffers stayed.) False
    /// where something else is asked meanwhile.
    private func rested() async -> Bool {
        repeat { try? await Task.sleep(for: .seconds(Self.widensAfter)) } while !Task.isCancelled && !scheduler.isIdle
        return !Task.isCancelled
    }

    private func submitPart(_ frame: LibraryFrame, _ made: FullRenderJobs.Made, at: PixelRect, header: FullRender.Header, wide: Bool = false) {
        guard let darkroom else { return }
        cancelJob()
        cancelPart()
        FullDetail.prepare(darkroom)
        // Priced by what it opens (`CostModel`): the part and the context round it, or the larger one the engine has open.
        let reach = halo?.stamp == made.ask.stamp ? halo?.pixels ?? 0 : max(header.width, header.height)
        let x0 = max(0, at.x - reach), y0 = max(0, at.y - reach)
        let around = PixelRect(x: x0, y: y0, width: min(header.width, at.maxX + reach) - x0, height: min(header.height, at.maxY + reach) - y0)
        let opens = heldOpen.map { $0.width * $0.height > around.width * around.height ? $0 : around.size } ?? around.size
        let layers = SceneLayerWire.priced(frame.edit.layers, source: frame.originalSize)
        var job = RenderJob(frameID: frame.id, kind: .fullView, tier: .full, canvas: at.size, what: L("Full size"),
                            decodesOriginal: true, bandable: false, original: made.plan.decoded, opens: opens,
                            scenePlanes: layers.planes, scenePlaneBytes: layers.bytes)
        job.partHeals = darkroom.partHeals(frame, plan: made.plan, part: around)
        // The pans' margin is nobody's wait: made where there is room for it now, and nothing is given back for it.
        if wide, !scheduler.budgetNow().budget.fits(scheduler.costModel.estimate(job, mode: .whole)) {
            Task { _ = await darkroom.trimEngine() }
            return
        }
        guard darkroom.prepareRegion(job, frame: frame, plan: made.plan, source: made.source, isRAW: made.isRAW, ask: made.ask,
                                     region: RegionAsk(keep: at, frame: made.plan.engineCanvas, last: wide)) else {
            refusedStamp = made.ask.stamp
            if let asked { look(at: asked) }
            return
        }
        let id = scheduler.submit(job)
        partJob = (id, made.ask.stamp, at, wide)
        holdsSource = true
        if detail == nil {
            slow = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.saysAfter))
                guard !Task.isCancelled, let self, self.partJob?.id == id else { return }
                self.state = .rendering(0)
            }
        }
        Task { [weak self] in
            guard let self else { return }
            let outcome = await self.scheduler.outcome(of: id)
            let pixels = darkroom.takeRegion(id)
            darkroom.forget(id)
            guard self.partJob?.id == id else { return }
            self.partJob = nil
            self.slow?.cancel(); self.slow = nil
            guard self.zoomed else { return }
            switch outcome {
            case .finished:
                guard let pixels else { self.state = .failed; return }
                self.heldOpen = opens
                self.part = (made.ask, FullPart(header: header, at: pixels.at ?? at, pixels: pixels))
                self.state = .ready
                if let asked = self.asked { self.look(at: asked) }          // drawn; or the canvas has moved on meanwhile
            case .failed where wide:
                break                   // the part on screen stands
            case .failed(let message):
                // The wire reads the whole frame, or the part could not be made: the whole render is, and says why it fails.
                self.log.info("the zoom's part was not made (\(message, privacy: .public)): the whole frame is rendered")
                self.refusedStamp = made.ask.stamp
                if let asked = self.asked { self.look(at: asked) } else { self.want() }
            case .cancelled:
                if self.state != .ready { self.state = .off }
            }
        }
    }

    private func cancelPart() {
        slow?.cancel(); slow = nil
        widening?.cancel(); widening = nil
        if let partJob { scheduler.cancel(partJob.id) }
        partJob = nil
    }

    /// The part goes: its pixels, its job, and the session the engine holds it with.
    private func dropPart() {
        cancelPart()
        part = nil
        heldOpen = nil
        guard holdsSource else { return }
        holdsSource = false
        darkroom?.dropRegion(frameID)
    }
    /// The engine may hold a part's source for this page.
    @ObservationIgnored private var holdsSource = false

    /// The canvas is zoomed past its preview: the full render is found, or
    /// asked for. Again and again as the canvas settles: asked once a render.
    func want() {
        zoomed = true
        guard !underHand else { return }
        guard let darkroom, var frame = library.frame(frameID) else { state = .off; return }
        if let heldRepairs { frame.edit.repairs = heldRepairs }
        guard let made = FullRenderJobs.made(frame, darkroom: darkroom) else {
            state = .off
            return
        }
        let ask = made.ask
        if kept?.ask == ask { state = .ready; draw(); return }
        if let reader = FullRender.Reader(ask.url, stamp: ask.stamp) {
            take(ask, reader)
            return
        }
        if job?.stamp == ask.stamp || bringing != nil { return }       // on its way
        // The same render failed when last asked, and the edit has not moved its stamp: it would fail again, a decode of
        // the whole original each zoom (`FullRenderJobs.failures`). Asked again once the edit changes or the page reopens.
        if FullRenderJobs.failure(made) != nil { state = .failed; return }
        noteMiss(ask)
        cancelJob()
        FullDetail.prepare(darkroom)
        // An original that stays in Photos is brought first: a render at full size is of the file itself.
        if darkroom.isAway(frame) {
            state = .waiting("Reading the original from Photos")
            bringing = Task { [weak self] in
                let brought = await darkroom.bring(frame, asked: true)
                guard let self, !Task.isCancelled else { return }
                self.bringing = nil
                if brought == .here { self.want() } else { self.state = .failed }
            }
            return
        }
        submit(frame, made)
    }

    /// Why the zoom is about to make a render rather than read one, in the log (PRD-A A1, 2026-11-09: "a
    /// full-size render runs again every time" could not be reproduced here; the next one names its
    /// step). A render of this frame under another name on disk is a stamp that moved — an edit, a new
    /// engine, or a key that drifts — and its name says which file; none at all is a first render, or one
    /// the renders' limit took.
    private func noteMiss(_ ask: FullRender.Ask) {
        let folder = ask.url.deletingLastPathComponent()
        let mine = frameID.uuidString
        let others = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasPrefix(mine) && $0.hasSuffix(FullRender.suffix) && $0 != ask.url.lastPathComponent }
        let reason = FileManager.default.fileExists(atPath: ask.url.path) ? "its file is not whole or of another stamp"
            : others.isEmpty ? "no render of this frame is kept" : "this frame's renders on disk are of another stamp"
        log.info("full render not kept: \(reason, privacy: .public); asked \(ask.url.lastPathComponent, privacy: .public); kept \(others.joined(separator: ","), privacy: .public)")
        Log.note(.develop, "full render not kept", ["reason": reason, "frame": String(mine.prefix(8)).lowercased(), "others": others.count])
    }

    /// The canvas is back within its preview: nothing more is asked for. A
    /// render under way goes on — it is the zoom's next time — and is kept.
    func unwant() {
        zoomed = false
        asked = nil
        detail = nil
        again?.cancel()
        cancelPart()
        // Back to fit and in again is one gesture to a person: the part and its source are held that long, and no longer.
        leaving?.cancel()
        if part != nil || holdsSource {
            leaving = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.holdsPartFor))
                guard !Task.isCancelled, let self, !self.zoomed else { return }
                self.dropPart()
            }
        }
        if kept == nil, job == nil, state != .off { state = .off }
    }

    /// A slider that changes what the render is of is held (`OpenFrameSession.move`): the detail, of the picture before,
    /// comes off so the develops show as they land, and nothing is asked for until it lifts (`editChanged`). The canvas
    /// asks again whenever the state moves (its `DetailKey`), and the library's edit is still the one before the drag:
    /// answered, it would lay that picture's detail over the develops that follow the hand.
    @ObservationIgnored private var underHand = false

    func editMoving() {
        underHand = true
        letGo()
    }

    private func letGo() {
        cancelJob()
        // The picture goes; the source it was rendered from stays with the engine, which the next one is made of.
        cancelPart()
        part = nil
        refusedStamp = nil
        bringing?.cancel(); bringing = nil
        again?.cancel()
        kept = nil
        detail = nil
        state = .off
    }

    /// How long the edit rests before the zoom's render is asked for again: as long as a film-side edit does before it
    /// develops (`OpenFrameSession.filmSidePause`). 0.8 s until 2026-12-22, when a render could not be stopped for a newer
    /// edit; now one is (`cancelJob`). A tap never waited it out — the canvas asks again 0.12 s after the state moves — but
    /// a slider's lift did, its detail being off already.
    static let editPause = 0.15

    /// The edit changed what the render is of: the job goes, the detail comes
    /// off, and — still zoomed — it is asked for again once the edit rests.
    func editChanged() {
        underHand = false
        letGo()
        guard zoomed else { return }
        again = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.editPause * 1_000_000_000))
            guard !Task.isCancelled, let self, self.zoomed else { return }
            if let asked = self.asked { self.look(at: asked) } else { self.want() }
        }
    }

    /// The render is of other pixels, with no edit to say so: a late answer about the file (its black level, its lens), the RAW
    /// decoder, the crop's rule (`OpenFrameSession.sourceChanged`). Asked again as for an edit; the engine's kept source is of
    /// the old answer by its key, and goes when the next part is asked. Under a held slider the detail is off already and the
    /// lift asks. Until 2026-12-23 nobody told the zoom, and a part made before the answer lay over the picture developed after
    /// it until the canvas moved.
    func sourceChanged() {
        #if DEBUG
        if Self.keepsLate { return }
        #endif
        guard !underHand else { return }
        editChanged()
    }
    #if DEBUG
    /// `--perf-check-break late-source`: the zoom is not told.
    @ObservationIgnored static var keepsLate = false
    /// The render the detail on the page is of.
    var shownStamp: String? { detail == nil ? nil : drawnOf?.stamp }
    #endif

    /// 修复 took the canvas (`repairs`), moved what it holds (Develop Now), or gave it back (nil): where that moves what the
    /// render is of, it is asked again as for an edit (`editChanged`); a mark made meanwhile moves nothing here.
    func holdRepairs(_ repairs: [RepairLayer]?) {
        guard repairs != heldRepairs else { return }
        let was = heldRepairs
        heldRepairs = repairs
        let own = library.frame(frameID)?.edit.repairs ?? []
        if (was ?? own) != (repairs ?? own) { editChanged() }
    }

    /// The page closed: everything goes but the file.
    func close() {
        underHand = false
        unwant()
        leaving?.cancel(); leaving = nil
        dropPart()
        cancelJob()
        bringing?.cancel(); bringing = nil
        kept = nil
        state = .off
    }

    /// The part of the picture to show: drawn when the render is here, the
    /// latest asked for winning over any asked meanwhile.
    func show(_ ask: Ask) {
        guard ask != asked else { return }
        asked = ask
        draw()
    }

    // MARK: the render

    private func take(_ ask: FullRender.Ask, _ reader: FullRender.Reader) {
        kept = (ask, reader)
        state = .ready
        darkroom?.originals?.copies.noteProxy(ask.url, bytes: Int64(reader.header.fileBytes))
        draw()
    }

    private func submit(_ frame: LibraryFrame, _ made: FullRenderJobs.Made) {
        guard let darkroom else { return }
        let ask = made.ask, plan = made.plan
        // One the Light Table or a prefetch is making already is this page's (`FullRenderJobs.promote`).
        guard let id = FullRenderJobs.promote(frame, made, scheduler: scheduler, darkroom: darkroom) else {
            state = .failed
            return
        }
        self.job = (id, ask.stamp)
        jobName = ask.url.lastPathComponent
        state = .rendering(0)
        log.info("asked for the full render of a frame: \(plan.engineCanvas.width) x \(plan.engineCanvas.height)")
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if let s = self.scheduler.snapshots.first(where: { $0.id == id }) {
                    switch s.state {
                    case .running(let p): self.state = .rendering(p.fraction)
                    case .waiting(let why): self.state = .waiting(why.text)
                    default: break
                    }
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        Task { [weak self] in
            guard let self else { return }
            let outcome = await self.scheduler.outcome(of: id)
            guard self.job?.id == id else { return }
            self.job = nil
            self.jobName = nil
            self.watcher?.cancel(); self.watcher = nil
            switch outcome {
            case .finished:
                if let reader = FullRender.Reader(ask.url, stamp: ask.stamp) { self.take(ask, reader) } else { self.state = .failed }
            case .failed(let message):
                self.log.error("the full render failed: \(message, privacy: .public)")
                self.state = .failed
            case .cancelled:
                self.state = .off
            }
        }
    }

    private func cancelJob() {
        watcher?.cancel(); watcher = nil
        if let job { scheduler.cancel(job.id) }
        job = nil
        jobName = nil
    }

    /// A memory warning, the page not on screen: the part of the picture it holds goes (it is drawn
    /// again from the file when the page asks).
    func releaseDetail() {
        detail = nil
        asked = nil
        dropPart()
    }

    /// What the page holds of its render in memory: its detail's pixels.
    var heldBytes: Int { (detail.map { $0.image.bytesPerRow * $0.image.height } ?? 0) + (part?.part.bytes ?? 0) }

    // MARK: the detail

    /// What the detail on screen was made of, and for what: the canvas asks again as the state moves.
    @ObservationIgnored private var drawnOf: FullRender.Ask?
    @ObservationIgnored private var drawnAsk: Ask?

    private func draw() {
        guard !drawing, let ask = asked, let darkroom else { return }
        let from: FullDetail.Pixels, of: FullRender.Ask
        if let kept {
            (from, of) = (.kept(kept.reader), kept.ask)
        } else if let part, let reach = FullDetail.reach(part.part.header, rect: ask.rect, pixels: ask.pixels, own: true),
                  part.part.at.contains(reach.at) {
            (from, of) = (.part(part.part), part.ask)
        } else { return }
        if detail != nil, drawnOf == of, drawnAsk == ask { return }
        drawing = true
        Task { [weak self] in
            let made: CGImage?
            do {
                let renderer = try await FullDetail.shared(darkroom)
                // The layers' planes first, off the main actor (`MaskBaker`, kept by key): no detail is drawn without
                // them — the one shown stays until this one is made (RFC-052 §7).
                let planes = try await ask.layers?.planes(device: renderer.device)
                made = try await Task.detached(priority: .userInitiated) {
                    try renderer.render(from, rect: ask.rect, pixels: ask.pixels, adjustments: ask.adjustments,
                                        layers: ask.layers, planes: planes ?? [], marks: ask.marks)
                }.value
            } catch {
                self?.log.error("the detail could not be made: \(String(describing: error), privacy: .public)")
                made = nil
            }
            guard let self else { return }
            self.drawing = false
            // Still the render, and still zoomed: shown. The canvas may have moved on meanwhile.
            if let made, self.kept?.ask == of || self.part?.ask == of, self.asked != nil {
                self.drawnOf = of
                self.drawnAsk = ask
                // Shown at half its pixels or less a part is most of the frame, up to 360 MB: the page keeps what is on the
                // screen, and a pan prints it again from the negative the engine has.
                if let p = self.part, p.part.at.width * p.part.at.height > Self.widest { self.part = nil }
                self.detail = Detail(image: made, rect: FullDetail.covered(from.header, rect: ask.rect, pixels: ask.pixels) ?? ask.rect, adjustments: ask.adjustments, layers: ask.layers, marks: ask.marks)
            }
            // Asked for another place meanwhile. Its pixels may have gone with the part just let go: then it is looked at
            // anew, or the detail would stay at the place before.
            if let next = self.asked, next != ask {
                if self.part == nil, self.kept == nil { self.look(at: next) } else { self.draw() }
            }
        }
    }
}

/// A part of a frame's full render, as the engine made it for the zoom (`SpkEngine.renderRegion`): its pixels, in the
/// working space, and where they are on the render.
struct FullPart: @unchecked Sendable {
    let header: FullRender.Header
    let at: PixelRect
    let pixels: RenderedPixels
    var bytes: Int { pixels.rowStridePixels * pixels.size.height * 8 }
}

/// The pass that makes the part on screen of a full render (`spkFullDetail`). One for the app.
final class FullDetail: @unchecked Sendable {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    /// With 成片 layers (`Layer2Local`): `spkFullDetailLocal`, the mask read at the pixel's place on the render, before
    /// the host's turn — where the vignette is read — through `FinishedLayers.matrix(turnsAfter:)`.
    private let localPipeline: MTLComputePipelineState
    private let setup: OutputTransformer.Setup
    /// The same two kernels with Edit's LUT as Layer 2's last step (`Layer2Kernel.lutDefine`), compiled the first time a
    /// LUT is zoomed into; by `local`. Until 2026-11-25 the detail had no LUT step at all, so zooming past the preview
    /// showed the frame without its LUT while the fit view, the copies and the export had it.
    private var lutPipelines: [Bool: MTLComputePipelineState] = [:]
    private let lutLock = NSLock()
    /// Where the LUT's table and block go: after the local kernel's planes (`L2_LUT_ARGS(17, 18)`), as `Layer2Export`.
    static let lutIndex = 17

    @MainActor private static var made: FullDetail?
    @MainActor private static var making: Task<FullDetail, Error>?

    /// The pass, made once: its kernel compiled with safe math, and the
    /// engine's numbers for Display P3 asked of the engine.
    @MainActor static func shared(_ darkroom: EngineRouter) async throws -> FullDetail {
        if let made { return made }
        if let making { return try await making.value }
        let task = Task { @MainActor () throws -> FullDetail in
            guard let device = darkroom.device, let data = try await darkroom.pageTransform() else {
                throw EngineError.failed("no engine for the full render's detail")
            }
            // Off the main actor: the two kernels compiled there held the page still for 640 ms at the first zoom of a new
            // install (Metal keeps them on disk afterwards).
            return try await Task.detached(priority: .userInitiated) { try FullDetail(device: device, data: data) }.value
        }
        making = task
        do {
            let pass = try await task.value
            made = pass
            making = nil
            return pass
        } catch {
            making = nil
            throw error
        }
    }

    /// The pass made ready beside the render it will read. Asked only when the render was here, its transform waited on the
    /// engine's queue behind the neighbour's prefetch, which starts the moment the render is kept: the first detail of a
    /// launch came 2 s after its render was on disk (45 MP, `tools/perf_check.sh`, 2026-12-22). Asked before the render is
    /// submitted, it is answered first.
    @MainActor static func prepare(_ darkroom: EngineRouter) {
        guard made == nil, making == nil else { return }
        Task { _ = try? await shared(darkroom) }
    }

    init(device: MTLDevice, data: SpkEngine.OutputTransformData) throws {
        self.device = device
        guard let queue = device.makeCommandQueue() else { throw EngineError.failed("no command queue for the detail") }
        self.queue = queue
        setup = try OutputTransformer(device: device).setup(data)
        let library = try device.makeLibrary(source: OutputTransformer.source + "\n" + Layer2Kernel.functions + "\n" + Self.kernel,
                                             options: Layer2Kernel.options())
        guard let function = library.makeFunction(name: "spkFullDetail") else { throw EngineError.failed("the detail's kernel is missing") }
        pipeline = try device.makeComputePipelineState(function: function)
        // The local variant in a library of its own: today's kernel is compiled from today's source alone.
        let local = try device.makeLibrary(source: OutputTransformer.source + "\n" + Layer2Kernel.functions + "\n" + Layer2Local.functions
                                           + "\n" + Self.kernel + "\n" + Self.localKernel, options: Layer2Kernel.options())
        guard let lf = local.makeFunction(name: "spkFullDetailLocal") else { throw EngineError.failed("the detail's local kernel is missing") }
        localPipeline = try device.makeComputePipelineState(function: lf)
    }

    /// The LUT's variant of the detail's kernel (`local`: of the local one), compiled once.
    private func lutState(local: Bool) throws -> MTLComputePipelineState {
        lutLock.lock(); defer { lutLock.unlock() }
        if let made = lutPipelines[local] { return made }
        let text = Layer2Kernel.lutDefine + OutputTransformer.source + "\n" + Layer2Kernel.functions
            + (local ? "\n" + Layer2Local.functions : "") + "\n" + Self.kernel + (local ? "\n" + Self.localKernel : "")
        let library = try device.makeLibrary(source: text, options: Layer2Kernel.options())
        guard let function = library.makeFunction(name: local ? "spkFullDetailLocal" : "spkFullDetail") else {
            throw EngineError.failed("the detail's kernel with a LUT is missing")
        }
        let made = try device.makeComputePipelineState(function: function)
        lutPipelines[local] = made
        return made
    }

    /// The part `rect` (normalised, of the finished picture) of the render
    /// `reader` holds, `pixels` large at most — never larger than the render
    /// has it — in Display P3, 16 bits a channel, with `adjustments` laid on, and `layers` (their `planes`, baked)
    /// where there are.
    func render(_ reader: FullRender.Reader, rect: CGRect, pixels: PixelSize, adjustments: Adjustments,
                layers: FinishedLayers? = nil, planes: [MaskPlane] = [], marks: WatermarkComposite.Laid? = nil) throws -> CGImage {
        try render(.kept(reader), rect: rect, pixels: pixels, adjustments: adjustments, layers: layers, planes: planes, marks: marks)
    }

    /// Where the detail's pixels come from: the whole render, on disk, or a part of it as the engine made it.
    enum Pixels {
        case kept(FullRender.Reader)
        case part(FullPart)
        var header: FullRender.Header {
            switch self {
            case .kept(let r): r.header
            case .part(let p): p.header
            }
        }
    }

    /// What of the render the part `rect` of the finished picture reads, shown `pixels` large: the footprint of a screen's
    /// pixel (`step`, in the render's), the size it is read at, and the rectangle there, two pixels round it.
    struct Reach {
        let r: CGRect, step: CGFloat, level: Int, at: PixelRect
    }
    /// `own`: read at the render's own size whatever `step` is, as a part is, which has no half size.
    static func reach(_ h: FullRender.Header, rect: CGRect, pixels: PixelSize, own: Bool = false) -> Reach? {
        let (fw, fh) = h.finished
        // On the finished picture, in its pixels.
        let r = CGRect(x: rect.minX * CGFloat(fw), y: rect.minY * CGFloat(fh), width: rect.width * CGFloat(fw), height: rect.height * CGFloat(fh))
            .intersection(CGRect(x: 0, y: 0, width: fw, height: fh))
        guard r.width >= 1, r.height >= 1, pixels.width > 0, pixels.height > 0 else { return nil }
        // The screen's pixels, or the render's where it has fewer.
        let step = max(r.width / CGFloat(pixels.width), r.height / CGFloat(pixels.height), 1)
        let level = step >= 2 && !own ? 1 : 0
        let scale = CGFloat(1 << level)
        // Where it is on the render, before the host's turn, and on the level read.
        let W = CGFloat(h.width), H = CGFloat(h.height)
        func onRender(_ p: CGPoint) -> CGPoint {
            switch h.turnsAfter % 4 {
            case 1: CGPoint(x: p.y, y: H - p.x)
            case 2: CGPoint(x: W - p.x, y: H - p.y)
            case 3: CGPoint(x: W - p.y, y: p.x)
            default: p
            }
        }
        let corners = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)].map(onRender)
        let (lw, lh) = h.size(level: level)
        let x0 = max(0, Int(floor(corners.map(\.x).min()! / scale)) - 2), y0 = max(0, Int(floor(corners.map(\.y).min()! / scale)) - 2)
        let x1 = min(lw, Int(ceil(corners.map(\.x).max()! / scale)) + 2), y1 = min(lh, Int(ceil(corners.map(\.y).max()! / scale)) + 2)
        guard x1 > x0, y1 > y0 else { return nil }
        return Reach(r: r, step: step, level: level, at: PixelRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
    }

    /// Where a detail of `rect` is on the finished picture: its own pixels', a whole number of steps, which is up to a step
    /// more than was asked. Placed at what was asked, the tile was drawn up to half a point off the picture under it.
    static func covered(_ h: FullRender.Header, rect: CGRect, pixels: PixelSize) -> CGRect? {
        guard let reach = reach(h, rect: rect, pixels: pixels) else { return nil }
        let (fw, fh) = h.finished
        let ow = max(1, (reach.r.width / reach.step).rounded(.up)), oh = max(1, (reach.r.height / reach.step).rounded(.up))
        return CGRect(x: reach.r.minX / CGFloat(fw), y: reach.r.minY / CGFloat(fh),
                      width: ow * reach.step / CGFloat(fw), height: oh * reach.step / CGFloat(fh))
    }

    func render(_ from: Pixels, rect: CGRect, pixels: PixelSize, adjustments: Adjustments,
                layers: FinishedLayers? = nil, planes: [MaskPlane] = [], marks: WatermarkComposite.Laid? = nil) throws -> CGImage {
        let h = from.header
        let (fw, fh) = h.finished
        var own = false
        if case .part = from { own = true }
        guard let reach = Self.reach(h, rect: rect, pixels: pixels, own: own) else { throw EngineError.failed("nothing of the picture to show") }
        let r = reach.r, step = reach.step, at = reach.at
        let W = CGFloat(h.width), H = CGFloat(h.height)
        let ow = max(1, Int((r.width / step).rounded(.up))), oh = max(1, Int((r.height / step).rounded(.up)))
        // Into a surface the page's layer is handed as it is (`PictureSurface`), where there is one to be had.
        let glass = PictureSurface(device, width: ow, height: oh)
        guard let out = glass?.buffer ?? device.makeBuffer(length: ow * oh * 8, options: .storageModeShared) else {
            throw EngineError.resource("no memory for the detail")
        }
        // The pixels read, where they begin in their buffer and how long a row of them is there.
        let region: MTLBuffer, regionOffset: Int, stride: Int, x0 = at.x, y0 = at.y, rw = at.width, rh = at.height
        let scale = CGFloat(1 << reach.level)
        switch from {
        case .kept(let reader):
            guard let read = device.makeBuffer(length: rw * rh * 8, options: .storageModeShared) else {
                throw EngineError.resource("no memory for the detail")
            }
            try reader.region(level: reach.level, x: x0, y: y0, width: rw, height: rh, into: read.contents().assumingMemoryBound(to: UInt16.self))
            (region, regionOffset, stride) = (read, 0, rw)
        case .part(let part):
            // The engine's own buffer, read where it is: nothing is copied between its last kernel and this one.
            guard reach.level == 0, part.at.contains(at), let buffer = part.pixels.texture.buffer else {
                throw EngineError.failed("the part does not hold the detail")
            }
            stride = part.pixels.rowStridePixels
            regionOffset = part.pixels.texture.bufferOffset + ((y0 - part.at.y) * stride + (x0 - part.at.x)) * 8
            region = buffer
        }

        // The map, as the kernel's `FullDetailMap` lays it out: eight floats, then eight words.
        var map: [UInt8] = []
        for f in [Float(r.minX), Float(r.minY), Float(step), Float(W), Float(H), Float(x0), Float(y0), Float(scale)] {
            withUnsafeBytes(of: f) { map.append(contentsOf: $0) }
        }
        // A layer without its plane is no picture, never the picture without the layer.
        var local: Layer2LocalPass?
        if let layers {
            guard planes.count == layers.layers.count else { throw EngineError.failed("the detail's layers have no planes") }
            local = Layer2LocalPass(layers, planes: planes, adjustments: adjustments, matrix: layers.matrix(turnsAfter: h.turnsAfter))
        }
        let applies = local == nil ? adjustments.isActive : adjustments.enabled
        for u in [UInt32(rw), UInt32(rh), UInt32(ow), UInt32(oh), UInt32(h.turnsAfter % 4), applies ? 1 : 0, UInt32(stride), UInt32(glass?.rowPixels ?? ow)] as [UInt32] {
            withUnsafeBytes(of: u) { map.append(contentsOf: $0) }
        }
        var u = adjustments.uniforms()
        let tables = adjustments.curves.tables()
        guard let curves = device.makeBuffer(bytes: tables, length: tables.count * 4, options: .storageModeShared),
              let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else {
            throw EngineError.resource("no memory for the detail")
        }
        // Edit's LUT, the last step of Layer 2 here as on every surface (`Layer2LUTPass`); nil: today's kernels.
        var lut = applies ? Layer2LUTPass.resolve(adjustments, device: device) : nil
        #if DEBUG
        if Layer2LUT.brokenZoom { lut = nil }        // `tools/lut_check.sh --self-test`: a zoom that drops the LUT
        #endif
        let state = try lut != nil ? lutState(local: local != nil) : local == nil ? pipeline : localPipeline
        encoder.setComputePipelineState(state)
        encoder.setBuffer(region, offset: regionOffset, index: 0)
        encoder.setBytes(setup.uniforms, length: setup.uniforms.count, index: 1)
        encoder.setBuffer(setup.cmax, offset: 0, index: 2)
        encoder.setBuffer(out, offset: 0, index: 3)
        encoder.setBytes(&u, length: MemoryLayout<Layer2Uniforms>.stride, index: 4)
        encoder.setBuffer(curves, offset: 0, index: 5)
        encoder.setBytes(map, length: map.count, index: 6)
        local?.bind(encoder, at: 7)
        lut?.bind(encoder, at: Self.lutIndex)
        let tw = state.threadExecutionWidth, th = max(1, state.maxTotalThreadsPerThreadgroup / tw)
        encoder.dispatchThreadgroups(MTLSize(width: (ow + tw - 1) / tw, height: (oh + th - 1) / th, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error { throw EngineError.failed("the detail's pass failed: \(error.localizedDescription)") }

        guard let image = glass?.image(space: OutputTransformer.Target.displayP3.colorSpace) ?? Self.picture(over: out, width: ow, height: oh) else {
            throw EngineError.failed("the detail could not be made")
        }
        guard let marks else { return image }
        // 水印 over the part (RFC-067 §4.3): the marks laid on the finished picture through Edit's crop, then onto this
        // part of it — a finished pixel x is the detail's (x − r.minX) / step (the kernel's own sampling) — drawn into
        // the detail's own buffer, and noted for its HDR.
        PictureMemory.owns(image, bytes: out.contents())
        let toPart = CGAffineTransform(translationX: -r.minX, y: -r.minY).concatenating(CGAffineTransform(scaleX: 1 / step, y: 1 / step))
        return WatermarkComposite.onPage(image, laid: marks,
                                         placing: marks.placing(picture: CGSize(width: fw, height: fh)).then(toPart))
    }

    /// The detail over a buffer of its own: the image holds it for as long as it lives; nothing is copied.
    private static func picture(over out: MTLBuffer, width: Int, height: Int) -> CGImage? {
        let held = Unmanaged.passRetained(out as AnyObject)
        guard let provider = CGDataProvider(dataInfo: held.toOpaque(), data: out.contents(), size: width * height * 8,
                                            releaseData: { info, _, _ in if let info { Unmanaged<AnyObject>.fromOpaque(info).release() } }) else {
            held.release()
            return nil
        }
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: width * 8,
                       space: OutputTransformer.Target.displayP3.colorSpace, bitmapInfo: info, provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// One screen pixel: the render's pixels under its footprint, averaged
    /// (from the half size where the footprint is two or more), out of the
    /// working space by the output transform, held to 16 bits as the page's
    /// picture is, and Edit's layer laid on at the pixel's place in the whole
    /// render (`l2Exported`'s steps, from a buffer and not a texture).
    static let kernel = #"""
    struct FullDetailMap {
        float originX; float originY; float step; float renderW;
        float renderH; float regionX; float regionY; float levelScale;
        uint regionW; uint regionH; uint outW; uint outH;
        uint turns; uint layer2; uint rowPixels; uint outRow;
    };

    // A point of the finished picture on the render: the host's clockwise turns undone.
    static inline float2 fdOnRender(float2 f, uint k, float W, float H) {
        if (k == 1u) return float2(f.y, H - f.x);
        if (k == 2u) return float2(W - f.x, H - f.y);
        if (k == 3u) return float2(W - f.y, f.x);
        return f;
    }

    kernel void spkFullDetail(device const ushort *src [[buffer(0)]],
                              constant OutputTransformUniforms &toPage [[buffer(1)]],
                              device const float *cmax [[buffer(2)]],
                              device ushort *dst [[buffer(3)]],
                              constant Layer2Uniforms &u [[buffer(4)]],
                              device const float *curves [[buffer(5)]],
                              constant FullDetailMap &m [[buffer(6)]],
                              L2_LUT_ARGS(17, 18)
                              uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= m.outW || gid.y >= m.outH) return;
        float2 f = float2(m.originX, m.originY) + (float2(gid) + 0.5f) * m.step;
        float2 c = fdOnRender(f, m.turns, m.renderW, m.renderH);
        float2 l = c / m.levelScale - float2(m.regionX, m.regionY);
        float r = max(0.5f * m.step / m.levelScale, 0.5f);
        float x0 = l.x - r, x1 = l.x + r, y0 = l.y - r, y1 = l.y + r;
        int ix0 = max(int(floor(x0)), 0), ix1 = min(int(ceil(x1)) - 1, int(m.regionW) - 1);
        int iy0 = max(int(floor(y0)), 0), iy1 = min(int(ceil(y1)) - 1, int(m.regionH) - 1);
        ix1 = min(ix1, ix0 + 4); iy1 = min(iy1, iy0 + 4);
        float3 sum = float3(0.0f); float wsum = 0.0f;
        for (int y = iy0; y <= iy1; y++) {
            float wy = min(y1, float(y + 1)) - max(y0, float(y));
            if (wy <= 0.0f) continue;
            for (int x = ix0; x <= ix1; x++) {
                float wx = min(x1, float(x + 1)) - max(x0, float(x));
                if (wx <= 0.0f) continue;
                uint i = (uint(y) * m.rowPixels + uint(x)) * 4u;
                sum += float3(float(src[i]), float(src[i + 1u]), float(src[i + 2u])) / 65535.0f * (wx * wy);
                wsum += wx * wy;
            }
        }
        float3 working = wsum > 0.0f ? sum / wsum : float3(0.0f);
        float3 p = spkTransformed(working, toPage, cmax);
        p = select(p, float3(0.0f), isnan(p));
        p = floor(saturate(p) * 65535.0f + 0.5f) / 65535.0f;
        if (m.layer2 != 0u) {
            p = l2Apply(p, c / float2(m.renderW, m.renderH), u, curves);
            L2_LUT_STEP(p, u)
        }
        uint o = (gid.y * m.outRow + gid.x) * 4u;
        dst[o]      = to16(p.x);
        dst[o + 1u] = to16(p.y);
        dst[o + 2u] = to16(p.z);
        dst[o + 3u] = (ushort)65535;
    }
    """#

    /// `spkFullDetail` with the 成片 layers: the block at 7, the planes at 8–15; the same footprint average and
    /// transform, the mask read where the vignette is (the pixel's place on the render, before the host's turn).
    static let localKernel = #"""
    kernel void spkFullDetailLocal(device const ushort *src [[buffer(0)]],
                                   constant OutputTransformUniforms &toPage [[buffer(1)]],
                                   device const float *cmax [[buffer(2)]],
                                   device ushort *dst [[buffer(3)]],
                                   constant Layer2Uniforms &u [[buffer(4)]],
                                   device const float *curves [[buffer(5)]],
                                   constant FullDetailMap &m [[buffer(6)]],
                                   constant Layer2LocalBlock &L [[buffer(7)]],
                                   L2_PLANE_PARAMS(8, 9, 10, 11, 12, 13, 14, 15),
                                   L2_LUT_ARGS(17, 18)
                                   uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= m.outW || gid.y >= m.outH) return;
        float2 f = float2(m.originX, m.originY) + (float2(gid) + 0.5f) * m.step;
        float2 c = fdOnRender(f, m.turns, m.renderW, m.renderH);
        float2 l = c / m.levelScale - float2(m.regionX, m.regionY);
        float r = max(0.5f * m.step / m.levelScale, 0.5f);
        float x0 = l.x - r, x1 = l.x + r, y0 = l.y - r, y1 = l.y + r;
        int ix0 = max(int(floor(x0)), 0), ix1 = min(int(ceil(x1)) - 1, int(m.regionW) - 1);
        int iy0 = max(int(floor(y0)), 0), iy1 = min(int(ceil(y1)) - 1, int(m.regionH) - 1);
        ix1 = min(ix1, ix0 + 4); iy1 = min(iy1, iy0 + 4);
        float3 sum = float3(0.0f); float wsum = 0.0f;
        for (int y = iy0; y <= iy1; y++) {
            float wy = min(y1, float(y + 1)) - max(y0, float(y));
            if (wy <= 0.0f) continue;
            for (int x = ix0; x <= ix1; x++) {
                float wx = min(x1, float(x + 1)) - max(x0, float(x));
                if (wx <= 0.0f) continue;
                uint i = (uint(y) * m.rowPixels + uint(x)) * 4u;
                sum += float3(float(src[i]), float(src[i + 1u]), float(src[i + 2u])) / 65535.0f * (wx * wy);
                wsum += wx * wy;
            }
        }
        float3 working = wsum > 0.0f ? sum / wsum : float3(0.0f);
        float3 p = spkTransformed(working, toPage, cmax);
        p = select(p, float3(0.0f), isnan(p));
        p = floor(saturate(p) * 65535.0f + 0.5f) / 65535.0f;
        float2 uv = c / float2(m.renderW, m.renderH);
        if (m.layer2 != 0u) {
            p = l2LocalApply(p, uv, uv, u, curves, L, L2_PLANES);
            L2_LUT_STEP(p, u)
        }
        uint o = (gid.y * m.outRow + gid.x) * 4u;
        dst[o]      = to16(p.x);
        dst[o + 1u] = to16(p.y);
        dst[o + 2u] = to16(p.z);
        dst[o + 3u] = (ushort)65535;
    }
    """#
}
#endif
