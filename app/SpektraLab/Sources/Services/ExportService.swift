//  ExportService.swift — taking pictures out: one job per frame, through the scheduler.
//
//  Export develops again from the original, at the size the recipe names
//  (E1, E2). Each frame is one `.export` job: full tier, the original decoded
//  first, in whatever mode the scheduler finds memory for — and if it finds
//  none, the job waits and the sheet says why. It keeps going when the sheet
//  is closed; Exporting shows the engine's own stages (Decode, Film, Print,
//  Scan, Save).
//
//  **An export ends in a file** (2026-10-08; the owner: "real export must
//  happen"). What a frame's job is made of is worked out first (`ExportPlan`):
//  how large the original is decoded for the size the recipe names, what the
//  host cuts of it, what the engine renders. The engine's host then takes the
//  render into the recipe's colour space, at the file's depth, and writes it
//  (`EngineHost.deliver`, `ExportWriter`) into a folder of the batch's own
//  under the app's temporary files; and from there the file goes where the
//  recipe sends it — added to Photos here, handed to the system's own sheet
//  for Files and for Share when the batch ends (`ExportingSheet`).
//
//  - **The size on the sheet is the file's.** `outputSize` is the plan's, and
//    once a file is written the item carries the size read back from it.
//  - **A frame whose original cannot be read goes out at its preview copy's
//    size, named as that** (`exportsPreview`): an original that is away.
//    Never called full (AGENTS.md).
//  - **An original that stays in Photos is brought here first** (`Originals`,
//    the working copies): as its frame's turn comes, not for the whole batch
//    at once, so a batch holds one original at a time. One that cannot be
//    brought is not saved, and its row says why.
//  - **Nothing is said to be saved that was not.** A file that could not be
//    written is `notSaved`, with why.
//
//  Over the simulated engine — the drawings' own library — an export keeps
//  the measured engine's time and walks its stages, with no pixels to save;
//  the sheet says so (`wroteFiles`).

import Darwin
import Foundation
import Observation
import os

@MainActor
@Observable
final class ExportService {
    struct Item: Identifiable, Equatable, Sendable {
        enum State: Equatable, Sendable {
            case waiting(WaitReason)
            case running(RenderProgress)
            /// Developed, and — where files are written — the file is where
            /// the recipe sends it, or ready for the system's sheet to take.
            case done
            case stopped
            /// The develop itself failed.
            case failed(String)
            /// Developed, and no file where it was to go: why, in the page's words.
            case notSaved(String)
        }
        let id: LibraryFrame.ID
        var fileName: String
        var size: PixelSize
        var picture: PictureRef
        var state: State = .waiting(.queued)
        /// The frame's full size was larger than this device develops: the file
        /// says the size it was made at, and is never called full.
        var cappedFrom: PixelSize?
        /// What held it there: free's 12 MP, or this device's memory.
        var limit: Limit? = nil
        /// The file, once written, while it is still the app's to hand on
        /// (Files, Share). Nil once Photos has taken it.
        var file: URL?
        /// The name of the LUT this file was made without because its table was missing when the file started (DESIGN
        /// 2.5.0 §7: the export's summary says so). Recorded as the file is ordered, never worked out later from the
        /// library as it is then (2026-11-25: a LUT removed after a batch made the summary say the batch lacked it).
        var withoutLUT: String?
        var blockedLUT: LUTReference?
    }

    struct Batch: Equatable, Sendable {
        /// A watcher follows exactly this batch, including when a simulation writes no files.
        let token = UUID()
        var recipe: ExportRecipe
        var items: [Item]
        /// Print Layout's sheet (DESIGN 2.5.0 §8.2): each picture laid on one, as `sheet(_:_:layout:)` plans it. Nil: a
        /// file of the picture alone, as every export before 2.5.0.
        var layout: PrintLayout? = nil
        var index = 0
        /// Where this batch's files are written. Nil for a batch that writes
        /// none (the snapshot harness's, the simulation's).
        var folder: URL? = nil
        var current: Item? { items.indices.contains(index) ? items[index] : nil }
        /// "1 of 1".
        var countText: String { L("\(min(index + 1, items.count)) of \(items.count)") }
        var finished: Bool { items.allSatisfy { if case .waiting = $0.state { false } else if case .running = $0.state { false } else { true } } }
        /// The files still the app's to hand on: what Files or Share takes.
        var files: [URL] { items.compactMap { $0.state == .done ? $0.file : nil } }
    }

    /// A frame's film edge, as an export needs it: the cut, the turn, and the
    /// film's canvas round a framing of any size. The app's model answers, as
    /// it owns the film's layout (`AppServices.exportFilm`).
    struct Film {
        var ask: ExportPlan.Ask.Film
        var canvas: (PixelSize) -> PixelSize?
    }

    /// What one frame's export is made of.
    struct Prepared {
        var plan: ExportPlan
        /// The recipe's size, or the preview copy's where that is all there is.
        var size: ExportRecipe.Size
        /// The file to decode; nil where there is none to read.
        var source: URL?
        var isRAW: Bool
        var fromPreview: Bool
    }

    @ObservationIgnored private let library: FrameCatalog
    @ObservationIgnored private let scheduler: RenderQueue
    @ObservationIgnored private let darkroom: EngineRouter?
    @ObservationIgnored private var jobs: [UUID: LibraryFrame.ID] = [:]
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var planned: (frame: LibraryFrame, size: ExportRecipe.Size, ppi: Int?, box: PrintSize?, cap: Double, cropIsFrame: Bool,
                                               made: Prepared)?
    /// Settings' *Crop re-maps the frame* (`AppSettings.cropRemapsFrame`), set by the app's model: the
    /// film's size the plan follows the cut from is the one the develop page was sent
    /// (`FrameEdit.wireFilmFormatMM`), so an export is at the page's pitch.
    @ObservationIgnored var cropIsFrame: () -> Bool = { false }
    @ObservationIgnored private let log = Logger(subsystem: "com.spektralab.mac", category: "export")

    private(set) var batch: Batch? { didSet { changes?.yield(()) } }
    @ObservationIgnored private var changes: AsyncStream<Void>.Continuation?

    /// One Mac delivery follows this batch. Buffer just a wakeup, never a copy
    /// of each progress snapshot. A new batch also wakes the previous reader.
    func batchChanges() -> AsyncStream<Void> {
        let (stream, next) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        changes?.finish()
        changes = next
        next.yield(())
        return stream
    }
    /// An agent's preview under way (`withPreview`): a service of its own, so the last export's result stays.
    private var preview: ExportService?
    /// This service makes an agent's preview: the picture alone. None of the original's camera metadata, which holds
    /// where it was taken (an agent hands the JPEG to its model), and no HDR gain map (the preview is SDR).
    @ObservationIgnored private var picturesOnly = false
    /// Whether an export here ends in a file: where the engine makes pictures.
    var wroteFiles: Bool { scheduler.engine.makesPictures }

    /// `darkroom` nil is a service with no engine to hand anything to (a test).
    init(library: FrameCatalog, scheduler: RenderQueue, darkroom: EngineRouter? = nil) {
        self.library = library
        self.scheduler = scheduler
        self.darkroom = darkroom
        Task.detached(priority: .utility) { Self.discardAbandonedBatches() }
    }

    /// An export, or an agent's preview, is under way: nothing else may start, and no frame it reads may change.
    var isExporting: Bool { preview != nil || hasBatchUnderWay }
    /// The library holds this only while the helper moves confirmed originals and retires their frames.
    var movingOriginals = false
    /// The person's own batch is under way: what the Exporting sheet shows. An agent's preview is not one.
    var hasBatchUnderWay: Bool { batch?.finished == false }

    var activeFrameIDs: [LibraryFrame.ID] {
        if let preview { return preview.activeFrameIDs }
        guard let batch, !batch.finished else { return [] }
        return batch.items.map(\.id)
    }

    /// The older shared Exports directory can be cleared by an older copy of the app at launch.
    private nonisolated static var scratchRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("SpektraLab-Exports", isDirectory: true)
    }

    /// Only remove a batch when its owning process has gone. An open Share can still need
    /// its files even after the render itself finished.
    private nonisolated static func discardAbandonedBatches() {
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(at: scratchRoot, includingPropertiesForKeys: nil)) ?? []
        for folder in folders {
            let name = folder.lastPathComponent.split(separator: "-", maxSplits: 1)
            guard name.count == 2, let owner = pid_t(name[0]), owner > 0, UUID(uuidString: String(name[1])) != nil,
                  kill(owner, 0) == -1, errno == ESRCH else { continue }
            try? fm.removeItem(at: folder)
        }
    }

    /// The film a frame is exported in, when it wears a film edge. Set by the
    /// app's model.
    @ObservationIgnored var film: (LibraryFrame) -> Film? = { _ in nil }
    /// A frame's 成片 layers (`AppServices.finishedLayers`), captured into its order at submit: the file is the page's
    /// picture, layers and all (PRD-E). Set by the app's model.
    @ObservationIgnored var finishedLayers: (LibraryFrame) -> FinishedLayers? = { _ in nil }

    /// A frame's number among its image's variants (PRD-G §3), for its file's name (`Naming.Context.variant`). Set by
    /// the app's model: the library knows it, a frame does not.
    @ObservationIgnored var variantNumber: (LibraryFrame.ID) -> Int? = { _ in nil }

    // MARK: what an export will make

    /// A frame the app can only export from its preview copy: its original is
    /// away. (One that stays in Photos is not away: it is brought into the
    /// working copies as its export begins, `run`.)
    func exportsPreview(_ frame: LibraryFrame) -> Bool {
        !frame.original.isAvailable
    }

    /// The frame whose original an export is reading now: its working copy is
    /// not cleared from under it (`WorkingCopies.inUse`).
    var reading: LibraryFrame.ID? { preview?.reading ?? (batch?.finished == false ? batch?.current?.id : nil) }

    /// What `recipe` makes of `frame` on this device, worked out before
    /// anything is decoded.
    func prepared(_ frame: LibraryFrame, _ recipe: ExportRecipe, ceiling: Double? = nil) -> Prepared {
        let fromPreview = exportsPreview(frame)
        let size = fromPreview ? ExportRecipe.Size.preview : recipe.size
        // This device's ceiling: a long or short edge is held to it.
        let cap = ceiling ?? DevicePolicy.current.developCapMegapixels
        let cropIsFrame = self.cropIsFrame()
        // The tag as the recipe asks it, and a print's measures where the preview copy's size stands in for them.
        let ppi = recipe.resolutionInEffect, box = recipe.size.printSize
        if let planned, planned.frame == frame, planned.size == size, planned.ppi == ppi, planned.box == box, planned.cap == cap,
           planned.cropIsFrame == cropIsFrame { return planned.made }
        let filmFormatMM = frame.isPair ? frame.edit.params.filmFormatMM
            : frame.edit.wireFilmFormatMM(photo: frame.originalSize, cropIsFrame: cropIsFrame)
        var ask = ExportPlan.Ask(source: fromPreview ? frame.previewSize : frame.originalSize, photo: frame.edit.geometry,
                                 filmFormatMM: filmFormatMM, size: size,
                                 capMegapixels: cap)
        ask.ppi = ppi
        ask.box = box
        // Edit's crop of the finished picture; a pair's is its own page's, and has none.
        if !frame.isPair { ask.printCrop = frame.edit.printCrop }
        var canvas: (PixelSize) -> PixelSize? = { _ in nil }
        if let film = film(frame) {
            ask.film = film.ask
            canvas = film.canvas
        }
        // A pair is exported from its two frames' own files (`EngineRouter.exportSource`); a photograph
        // from its original — a Photos frame's working copy, where that has been brought (`run`) —
        // or, while the original is away, from the picture the frame keeps.
        // A double exposure is made of photographs as a pair is, and asks the router too — never its guide's file.
        let source = frame.isComposite ? darkroom?.exportSource(frame)
            : frame.isDemo ? nil : (fromPreview ? nil : frame.developSource) ?? frame.picture.fileURL
        let made = Prepared(plan: ExportPlan.make(ask, canvas: canvas), size: size,
                            source: source.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil },
                            isRAW: fromPreview ? false : frame.developsFromRAW, fromPreview: fromPreview)
        planned = (frame, size, ppi, box, cap, cropIsFrame, made)
        return made
    }

    /// The size a recipe makes from a frame on this device: the file's
    /// pixels. A frame in its film exports the film: the border is part of
    /// the file.
    func outputSize(_ frame: LibraryFrame, _ recipe: ExportRecipe) -> PixelSize { prepared(frame, recipe).plan.output }

    /// What a Print Layout export makes of `frame` (DESIGN 2.5.0 §8.2): the sheet's one plan (`PrintSheetPlan`), and the
    /// recipe its picture is rendered with — the ordinary export of the frame (its crop, turn, film edge and date back,
    /// Edit's layer and layers, its watermarks: `EngineHost.deliver`), at the long edge its place on the sheet asks, no
    /// tag of its own, and never larger than the picture (`ExportPlan`). The sheet is at most this Mac's develop limit
    /// (`DevicePolicy.developCapMegapixels`): larger is refused, said.
    func sheet(_ frame: LibraryFrame, _ recipe: ExportRecipe, layout: PrintLayout) -> (plan: PrintSheetPlan, picture: ExportRecipe) {
        var whole = recipe
        whole.size = .full
        whole.tagsResolution = false
        // The finished picture at full size: what the plan lays out (its shape, and the pixels it has).
        let picture = prepared(frame, whole).plan.output
        let plan = PrintSheetPlan.make(layout, picture: picture, limitMegapixels: DevicePolicy.current.developCapMegapixels)
        var made = whole
        if plan.refusal == nil, plan.needed.longEdge > 0 { made.size = .longEdge(plan.needed.longEdge) }
        return (plan, made)
    }

    /// This device's cap, not the recipe, sets the file's size.
    func isCapped(_ frame: LibraryFrame, _ recipe: ExportRecipe) -> Bool { prepared(frame, recipe).plan.isCapped }

    /// What held the file under the size the recipe names, where something did:
    /// this device's memory.
    enum Limit { case device }
    func limit(_ frame: LibraryFrame, _ recipe: ExportRecipe) -> Limit? {
        isCapped(frame, recipe) ? .device : nil
    }

    // MARK: running

    /// One frame rendered as an export renders it, read by `read`, and its file thrown away: `render_preview`
    /// (`AgentExecutor`). `batch`, the person's last export, is not touched. Nil when an export is under way.
    func withPreview<Result>(_ frameID: LibraryFrame.ID, recipe: ExportRecipe,
                             read: (Item) throws -> Result) async rethrows -> Result? {
        guard !movingOriginals, !isExporting else { return nil }
        let service = ExportService(library: library, scheduler: scheduler, darkroom: darkroom)
        service.film = film
        service.finishedLayers = finishedLayers
        service.cropIsFrame = cropIsFrame
        service.variantNumber = variantNumber
        service.picturesOnly = true
        preview = service
        defer {
            service.stop()
            service.clear()
            preview = nil
        }
        service.start([frameID], recipe: recipe)
        await service.worker?.value
        return try service.batch?.items.first.map(read)
    }

    /// `layout` lays each picture on a sheet of its own (Print Layout); nil writes the picture alone, as before 2.5.0.
    func start(_ frameIDs: [LibraryFrame.ID], recipe: ExportRecipe, sheet layout: PrintLayout? = nil,
               requireLUTs: Bool = false, restored: [LibraryFrame.ID: LUTReference] = [:],
               expectedEdits: [LibraryFrame.ID: ExportEditSnapshot] = [:]) {
        // A print size with neither measure makes nothing (the Size page says why): refused here too. A sheet's picture
        // is sized by the sheet, so the recipe's own size is not asked.
        guard !movingOriginals, preview == nil, !frameIDs.isEmpty, layout != nil || !recipe.isRefused else { return }
        stop()
        discardFiles()
        let items = plannedItems(frameIDs, recipe: recipe, sheet: layout, on: Date())
        guard !items.isEmpty else { return }
        let folder = wroteFiles ? Self.scratchRoot.appendingPathComponent("\(getpid())-\(UUID().uuidString)", isDirectory: true) : nil
        batch = Batch(recipe: recipe, items: items, layout: layout?.held, folder: folder)
        worker = Task { [weak self] in await self?.run(requireLUTs: requireLUTs, restored: restored, expectedEdits: expectedEdits) }
    }

    /// The second file must describe the same edit as the first, even after a retry.
    func edits(for ids: [LibraryFrame.ID]) -> [LibraryFrame.ID: ExportEditSnapshot] {
        var result: [LibraryFrame.ID: ExportEditSnapshot] = [:]
        for id in ids { result[id] = library.frame(id).map { ExportEditSnapshot($0.edit) } }
        return result
    }

    /// One shared date keeps both formats together, even across midnight.
    func plannedItems(_ frameIDs: [LibraryFrame.ID], recipe: ExportRecipe, sheet layout: PrintLayout? = nil,
                      on today: Date) -> [Item] {
        var taken = Set<String>()
        return frameIDs.compactMap { id in
            guard let f = library.frame(id) else { return nil }
            // A sheet: its picture as the sheet asks it, and the file the sheet's pixels.
            let sheet = layout.map { self.sheet(f, recipe, layout: $0) }
            let made = prepared(f, sheet?.picture ?? recipe)
            // An original that cannot be read exports at the preview size, named as such.
            var r = recipe
            r.size = sheet == nil ? made.size : (made.fromPreview ? .preview : .full)
            let name = r.fileName(StockCatalog.shared.namingContext(originalName: f.stem, params: f.edit.params, date: today,
                                                                    variant: variantNumber(id)))
            if let sheet {
                return Item(id: id, fileName: Self.free(name, among: &taken), size: sheet.plan.sheet, picture: f.picture)
            }
            return Item(id: id, fileName: Self.free(name, among: &taken), size: made.plan.output, picture: f.picture,
                        cappedFrom: made.plan.isCapped ? f.originalSize : nil, limit: limit(f, r))
        }
    }

    /// Two frames of one name in a batch are two files: "IMG_0001.jpg", "IMG_0001-2.jpg".
    private static func free(_ name: String, among taken: inout Set<String>) -> String {
        var candidate = name, n = 1
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        while !taken.insert(candidate.lowercased()).inserted {
            n += 1
            candidate = "\(stem)-\(n)" + (ext.isEmpty ? "" : "." + ext)
        }
        return candidate
    }

    /// Stop: the frame under way is cancelled and the rest are not started.
    func stop() {
        preview?.stop()
        worker?.cancel(); worker = nil
        for id in jobs.keys { scheduler.cancel(id) }
        jobs = [:]
        guard var b = batch else { return }
        for i in b.items.indices {
            switch b.items[i].state {
            case .waiting, .running: b.items[i].state = .stopped
            default: break
            }
        }
        batch = b
    }

    /// The sheet is done with the batch: its files, wherever they have not
    /// been taken, go with it.
    func clear() {
        guard batch?.finished != false else { return }
        discardFiles()
        batch = nil
    }

    private func discardFiles() {
        guard let folder = batch?.folder else { return }
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: folder) }
    }

    private func run(requireLUTs: Bool, restored: [LibraryFrame.ID: LUTReference],
                     expectedEdits: [LibraryFrame.ID: ExportEditSnapshot]) async {
        guard let count = batch?.items.count, let recipe = batch?.recipe else { return }
        let folder = batch?.folder
        var verifiedTables = Set<String>()
        var nextProbe: EngineRouter.ExportProbe?
        for i in 0..<count {
            guard !Task.isCancelled, let item = batch?.items[i] else { return }
            let proposed = nextProbe
            nextProbe = nil
            batch?.index = i
            guard var frame = library.frame(item.id) else {
                set(i, .notSaved("Nothing to develop it from"))
                continue
            }
            let began = Date()
            var fetched: Double?
            // An original that stays in Photos is brought here before its export is planned from it.
            if let darkroom, darkroom.isAway(frame) {
                let brought = await darkroom.bring(frame, asked: true)
                guard !Task.isCancelled else { return }
                fetched = Date().timeIntervalSince(began)
                guard brought == .here, let now = library.frame(item.id) else {
                    set(i, .notSaved(brought.words))
                    Log.exported(frame, recipe: recipe, made: nil, outcome: "not saved", why: brought.words,
                                 seconds: Date().timeIntervalSince(began), brought: fetched)
                    continue
                }
                frame = now
            }
            // A RAW is held to its file before its export is planned from it. A frame a build
            // before 2026-10-12 took for its embedded preview's size was written at that size —
            // 1,616 x 1,080 of a 33 MP file — while the whole RAW was decoded with a plan for the
            // small one, 4 GB where half a gigabyte was planned (`Originals.holdToItsFile`).
            if let darkroom, await darkroom.prepareExportSource(frame, idle: scheduler.isIdle, proposed: proposed) {
                guard !Task.isCancelled else { return }
                if let now = library.frame(item.id) { frame = now }
                // The corrected frame can carry different decode settings.
                _ = await darkroom.resolveLens(frame)
            }
            guard !Task.isCancelled else { return }
            if let expected = expectedEdits[item.id], frame.edit != expected.edit {
                set(i, .notSaved(L("The edit changed. Start a new export to use it.")))
                continue
            }
            // Planned afresh: what the sheet planned may be of a file that was not here then.
            planned = nil
            // Print Layout: the sheet's plan of this picture as it is now, and the picture's render as the sheet asks it.
            let sheet = batch?.layout.map { self.sheet(frame, recipe, layout: $0) }
            let made = prepared(frame, sheet?.picture ?? recipe)
            if let refusal = sheet?.plan.refusal {
                // A layout that cannot be made for this picture (no room, a sheet past this Mac's limit): said on its line.
                set(i, .notSaved(refusal.text))
                Log.exported(frame, recipe: recipe, made: made, outcome: "not saved", why: refusal.text,
                             seconds: Date().timeIntervalSince(began), brought: fetched)
                continue
            }
            // Enable HDR (the export round, D8): a gain map of the curve the export's own
            // render gives, or a slide's second rendition (`HDRGain`); neither, no map, and the log says why.
            // A print sheet is always SDR (DESIGN 2.5.0 §8.2): no map, whatever the frame says.
            let plannedHDR = frame.filmedEdit.holdsLUTForHDR
            let hdr = sheet == nil && !picturesOnly ? HDRGain.export(for: frame.filmedEdit, format: recipe.format) : (map: false, slideHeadroom: nil, why: nil)
            if let why = hdr.why { log.info("\(item.fileName, privacy: .public): HDR on, no gain map: \(why, privacy: .public)") }
            // A pair's frames are not rendered twice: its map is the curve's.
            let slideHeadroom = frame.pair == nil ? hdr.slideHeadroom : nil
            // The log's line for this item, once it has ended.
            func noted(_ outcome: String, _ why: String? = nil, file: URL? = nil, hdr: String? = nil) {
                Log.exported(frame, recipe: recipe, made: made, outcome: outcome, why: why,
                             seconds: Date().timeIntervalSince(began), file: file, brought: fetched, hdr: hdr)
            }
            // A frame the host cuts renders in bands like any other; one whose
            // cut is left to the engine is one piece: planned whole, or it waits.
            // A pair whose frames print as their own is that many prints more of the same negative.
            var job = RenderJob(frameID: item.id, kind: .export, tier: made.fromPreview ? .preview : .full,
                                canvas: made.plan.engineCanvas, what: item.fileName, decodesOriginal: true,
                                bandable: !made.plan.engineCuts, original: made.plan.decoded,
                                printLayers: darkroom?.printLayers(frame, edit: frame.edit) ?? 0,
                                // 135 Full Width's frame has more pixels than its film (`ExportPlan.opens`).
                                opens: made.plan.opens,
                                gainMap: hdr.map, gainMaps: recipe.hdrLayoutInEffect == .iso ? 1 : 2,
                                hdrRendition: slideHeadroom != nil,
                                scenePlanes: frame.isComposite ? 0 : SceneLayerWire.priced(frame.edit.layers, source: frame.originalSize).planes,
                                scenePlaneBytes: frame.isComposite ? 0 : SceneLayerWire.priced(frame.edit.layers, source: frame.originalSize).bytes)
            // The sheet a Print Layout export makes beside its picture, on the job's price.
            if let sheet { job.sheetBytes = PrintSheetComposer.bytes(sheet.plan, bits: recipe.format.bitDepth) }
            if let folder {
                guard let source = made.source, let darkroom else {
                    // A pair with an empty hole, or one whose frame has left the library, is
                    // not exported (the desktop's answer B9), and says which it is.
                    // A double exposure with a layer empty, or its photographs gone, the same (R10, gap G2).
                    let why = frame.pair.flatMap { PairWords.exportRefusal($0) { [library] in library.frame($0.frame) != nil } }
                        ?? frame.double.flatMap { DoubleWords.exportRefusal($0) { [library] in library.frame($0) != nil } }
                    set(i, .notSaved(why ?? "Nothing to develop it from"))
                    noted("not saved", why ?? "Nothing to develop it from")
                    continue
                }
                // **The file's LUT, resolved now** (DESIGN 2.5.0 §7): the library read first if a launch has not yet read
                // it, then the table there or missing. Missing, the file is made without it and says so (`withoutLUT`);
                // there, it stays there for the file: Remove is refused while an export runs (`LUTLibrary.removeRefusal`).
                for _ in 0..<200 where LUTRegistry.shared.isLoading { try? await Task.sleep(for: .milliseconds(50)) }
                // Stopped while it waited (a cancelled sleep returns at once): nothing of this batch is submitted, and
                // its row may be a replacement batch's by now (`MacExportCheck` F).
                guard !Task.isCancelled else { return }
                let drawn = frame.edit.drawnAdjustments
                let required = frame.edit.requiredExportLUT
                if let ref = required, verifiedTables.insert(ref.id).inserted {
                    await LUTLibrary.shared.verifyCopy(ref.id)
                    guard !Task.isCancelled else { return }
                }
                // A skipped file has no look to freeze. Only pin the pair's LUT and HDR
                // once it is actually eligible to render, including after a restore.
                if let expected = restored[item.id], required?.id != expected.id {
                    let why = L("LUT changed since export")
                    set(i, .notSaved(why))
                    noted("not saved", why)
                    continue
                }
                let missing = required.flatMap { LUTRegistry.shared.availability($0.id) == .present ? nil : $0 }
                if requireLUTs, let ref = missing {
                    let why = LUTRegistry.shared.isLoading ? L("Loading LUTs") : L("Missing: \(ref.name)")
                    batch?.items[i].blockedLUT = ref
                    set(i, .notSaved(why))
                    noted("not saved", why)
                    continue
                }
                // The default can change while a table loads. Keep the gain-map plan, drawn
                // adjustments and both files of a pair on the same effective HDR setting.
                if let expected = expectedEdits[item.id],
                   plannedHDR != frame.filmedEdit.holdsLUTForHDR ||
                   drawn != frame.edit.drawnAdjustments ||
                   !expected.accepts(frame.edit, effectiveHDR: plannedHDR) {
                    set(i, .notSaved(L("The edit changed. Start a new export to use it.")))
                    continue
                }
                var adjustments = frame.edit.editPassActs ? drawn : nil
                if let ref = missing {
                    adjustments?.lut = nil
                    setWithoutLUT(i, ref.name)
                }
                // Every export bakes Edit's Light, Curve and Colour (design/v5 §3.5): the frame's layer as it stands.
                let order = ExportOrder(format: recipe.format, colour: recipe.colour, quality: recipe.quality,
                                        url: folder.appendingPathComponent(item.fileName), metadataFrom: picturesOnly ? nil : source,
                                        adjustments: adjustments,
                                        layers: frame.edit.editPassActs ? finishedLayers(frame) : nil,
                                        printCrop: made.plan.printCrop, gainMap: hdr.map, slideHeadroom: slideHeadroom,
                                        hdrLayout: recipe.hdrLayoutInEffect, ppi: sheet?.plan.ppi ?? made.plan.resolution?.ppi,
                                        sheet: sheet?.plan, jpegByteLimit: recipe.byteLimitInEffect)
                // Only complete, standalone SDR Files exports with no mutable
                // external resources may offer their encoding for exact reuse.
                let reuse = !picturesOnly && !made.fromPreview && !made.plan.isCapped && !frame.isComposite &&
                    recipe.destination == .files && recipe.size == .full && sheet == nil && !plannedHDR &&
                    required == nil && !requireLUTs && expectedEdits.isEmpty && frame.edit.layers == nil &&
                    frame.edit.watermarks.isEmpty && frame.developSource == source
                darkroom.prepareExport(job, frame: frame, source: source, isRAW: made.isRAW, plan: made.plan, order: order,
                                       reusable: reuse ? recipe : nil)
            }
            jobs[job.id] = item.id
            scheduler.submit(job) { [weak self] snapshot in
                guard let self, self.jobs[snapshot.id] != nil else { return }
                switch snapshot.state {
                case .running(let p): self.set(i, .running(p))
                case .waiting(let why): self.set(i, .waiting(why))
                case .queued: self.set(i, .waiting(.queued))
                default: break
                }
            }
            let outcome: JobOutcome
            // Only a single ordinary JPEG job already running whole. The child
            // ends in this iteration. Stop cancels it with the batch, and the
            // next iteration still reads that photo, edit and original afresh.
            if !Task.isCancelled, i + 1 < count, folder != nil, darkroom != nil,
               !picturesOnly, !requireLUTs, expectedEdits.isEmpty, sheet == nil,
               recipe.destination == .files, recipe.size == .full, recipe.format == .jpeg,
               !plannedHDR, !frame.isComposite, frame.edit.layers == nil,
               frame.originalSize.megapixels <= 60, scheduler.snapshots.count == 1,
               let active = scheduler.snapshots.first, active.id == job.id, active.mode == .whole,
               case .running = active.state, let next = batch?.items[i + 1], let upcoming = library.frame(next.id) {
                async let pending = EngineRouter.readExportProbe(upcoming)
                outcome = await scheduler.outcome(of: job.id)
                nextProbe = await pending
            } else {
                outcome = await scheduler.outcome(of: job.id)
            }
            jobs[job.id] = nil
            let file = darkroom?.takeExport(job.id)
            darkroom?.forget(job.id)
            // Stop already marked this batch's rows. A replacement batch may
            // own the same row indices by the time the old job returns.
            if Task.isCancelled {
                if case .written(let written)? = file { try? FileManager.default.removeItem(at: written.url) }
                noted("stopped")
                return
            }
            switch outcome {
            case .finished:
                guard folder != nil else { set(i, .done); continue }       // the simulation: its time, and no file
                switch file {
                case .written(let written):
                    batch?.items[i].size = written.size
                    batch?.items[i].file = written.url
                    // Files and Share are the system's own sheets, shown over Exporting when the batch
                    // has ended, so the file waits in the batch's folder.
                    set(i, .done)
                    noted("saved", file: written.url, hdr: written.hdr)
                case .failed(let why):
                    set(i, .notSaved(why))
                    noted("not saved", why)
                case nil:
                    set(i, .notSaved("The file was not written"))
                    noted("not saved", "The file was not written")
                }
            case .cancelled:
                if let written = file, case .written(let w) = written { try? FileManager.default.removeItem(at: w.url) }
                // Cancellation from outside the service also ends all the
                // waiting slots. No later job will run to settle them.
                stop()
                noted("stopped")
                return
            case .failed(let message):
                // The engine's words may name a profile: they go to the log, not to the page.
                log.error("the export of \(item.fileName, privacy: .public) failed: \(message, privacy: .public)")
                // A LibRaw decode that did not happen is said, in its words (`LibRawFailure`): no file, never Apple's in its place.
                set(i, .failed(LibRawFailure.of(message) != nil ? message : ""))
                noted("failed", message)
            }
        }
        // Nothing of the batch is being read any more: the working copies go back within their limit.
        darkroom?.originals?.copies.trim()
    }

    private func set(_ i: Int, _ state: Item.State) {
        guard var b = batch, b.items.indices.contains(i), b.items[i].state != state else { return }
        b.items[i].state = state
        batch = b
    }

    private func setWithoutLUT(_ i: Int, _ name: String) {
        guard var b = batch, b.items.indices.contains(i) else { return }
        b.items[i].withoutLUT = name
        batch = b
    }
}

extension FrameEdit {
    /// A missing table does not draw, but its enabled reference still matters to delivery.
    var requiredExportLUT: LUTReference? {
        let a = drawnAdjustments
        guard a.enabled, let ref = a.lut, ref.acts else { return nil }
        return ref
    }
}
