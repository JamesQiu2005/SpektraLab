//  EngineHost.swift — what the engine asks its host for: this app's `FrameSource`.
//
//  `SpkEngine` runs a job on its own queue and asks three things of its host
//  (`FrameSource`): the frame's pixels, its settings in wire names, and what
//  to do with the result. The pages live on the main actor and a frame's edit
//  moves under a finger, so none of that can be read when the engine asks.
//  **Each job's answers are captured when the job is submitted** (`Request`,
//  made on the main actor by `EngineRouter.prepare`) and kept here until the job
//  has ended — a job that gives way runs again from the start with the same
//  id, and asks again.
//
//  What happens to a result:
//
//  - **the canvas** (`.canvas`): out of the working space into Display P3
//    (`OutputTransformer`), and to the develop page as a picture in memory;
//  - **a frame's own develop** (`.keep`: a shot, an import): the same picture,
//    written beside the preview copies (`DevelopedPicture`), which is what the
//    library reads.
//
//  **With a film edge the frame handed over is already cut** (`Request.cut`,
//  made by `FrameDecoder`): the engine takes its frame as the gate and sets
//  the film's millimetres from it, so the picture is cut to the film's
//  framing before the engine sees it and the wire carries no cut
//  (`EngineWire`). The engine keeps the source a session was opened with, so
//  a job whose pixels would be others — another framing, another white
//  balance of a RAW — says so (`sourceKey`) and its frame is opened again.
//
//  **A film turned half round is turned here.** The engine reads a film's
//  direction from the frame it is handed, which gives it two of the four
//  turns; for the other two the picture goes in turned back (in the same cut,
//  `FrameEdit.hostCut`) and the canvas that comes out is turned forward by
//  the same whole quarter turns (`Request.turnsAfter`, `turned`): pixels
//  moved, none resampled.
//
//  **A half-frame pair's frame is made here** (`Request.piece`, `PieceAsk`):
//  two pictures laid on one piece of film by `FrameDecoder`, each under its
//  hole and each exposed by itself. A picture whose meter has not read yet is
//  read during that decode, by the engine's own meter on that picture alone
//  (`SpkEngine.meterOnQueue`), and the reading is handed back (`.metered`) to
//  be kept in the pair — so it is read once, and the picture does not pump.
//
//  **A double exposure's frame is made the same way** (RFC-048): its two
//  exposures' light **added** over the whole frame (`PieceAsk.Lay.add`,
//  `PieceAdder`), each metered alone from a small render of its own, the
//  reading handed back the same way (`.metered`, its index the exposure's
//  position) and kept in the double (`EngineRouter.onDoubleMetered`). It is one
//  frame in one gate: no gates are asked of the engine and no print is cut in.
//
//  **A frame of a pair that prints as its own is cut in here**
//  (`Request.layers`, `PrintLayers.swift`). The engine prints the piece once
//  for the film; for each such frame it is then asked for another print of
//  the same negative with that frame's rows (`printLayers`), and that print
//  is taken into the result inside the frame's rectangle (`cut`), before the
//  result is made a picture. On a strip the frame is where the engine put its
//  gate, so the engine is asked (`wantsFilmGeometry`) — and for the develop
//  page's canvas the two gates go to the page too (`.gates`), which has no
//  other way to know where a touch on the film lands.
//
//  - **Enable HDR's curve** (HDR port, 2026-11-06, API-SPEC §19.2): a canvas job asks the engine for its
//    session's curve after the render (`Request.hdrCurve`, `SpkEngine`), and the answer goes to the page
//    just before the picture it is of (`.hdrCurve`, then `.canvas`), so the page draws that picture's HDR
//    with no engine in the way. A slide's export may ask for a second rendition (`Request.slideHDR`): its ratio over the picture is kept here for the export's file (`takeSlideMap`).
//  - **An export's gain map** (the export round, D8): an export of a frame with Enable HDR on asks its own
//    render's session for the curve (`Request.hdrCurve`, as the canvas does), so the file's map is the gain of
//    the develop it is written from — never a page's curve, and never a kept full render's, which has no
//    session (`cached` steps aside for it). The map is made of the finished picture (Layer 2 and the crop on
//    it, as the base is), and a map that cannot be made or written leaves today's file, said in the log.
//
//  - **an export** (`.export`): out of the working space into the recipe's
//    own colour space, at the file's own depth — 8 bits written by the
//    transform's kernel for JPEG, HEIF and PNG, 16 for TIFF — and into the
//    file (`ExportWriter`). A frame with Edit's Light, Curve or Colour on it
//    goes through the same transform with the page's Layer 2 pass inside it
//    (`Layer2Export`), in one kernel: no picture more is held. What became of it is kept here until the export
//    asks (`takeExport`): the job has finished by then, and a delivery that
//    hops to the main actor may not have.

#if SPK_ENGINE
import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers
import os

final class EngineHost: FrameSource, @unchecked Sendable {
    /// `card`: a card of Develop's strips (`StockPreviews`), its key.
    /// `fullView`: the develop page's zoom — the render kept on disk (`FullRender`), nothing else made of it.
    /// `alone`: one exposure of a double exposure by itself (`EngineRouter.prepareAlone`, PRD 2 D12): the
    /// page's picture, kept in memory for the page to take when the job has ended (`takeCard`), never
    /// the page's canvas nor the frame's develop.
    /// `region`: the zoom's part of the frame (`SpkEngine.renderRegion`), kept in memory for the page to take (`takeRegion`).
    enum Purpose: Sendable { case canvas, keep, export(ExportOrder), card(String), fullView(FullRender.Ask), alone, region(RegionAsk) }

    /// A strip's picture, decoded once and handed to each of its cards' opens
    /// (`StripSource`). The engine borrows the buffer for the open and keeps
    /// its own copy, so one buffer serves every card.
    final class StripDecode {
        let frame: DecodedFrame
        init(_ frame: DecodedFrame) { self.frame = frame }
    }

    /// A strip that takes the page's own decode of the same pixels (`pixels`),
    /// made `longEdge` on its long side, as its decode (`word`): the page's
    /// develop decodes the file anyway, and a RAW's decode is seconds.
    struct Feed {
        let source: StripSource
        let pixels: String
        let word: String
        let longEdge: Int
        /// The frame the strip's cards are priced to open (`CardPlan.opens`):
        /// what the page's decode is made. The page's decode is already cut,
        /// so its long edge is not the strip's decode's long edge whenever the
        /// cut is narrower than the picture.
        let size: PixelSize
    }

    /// One job's answers, captured when it was submitted.
    struct Request: Sendable {
        /// An export's 水印 marks over its finished picture (`EngineRouter.prepareExport`, `WatermarkRules.finished`).
        var watermarks: [WatermarkPlacement] = []
        /// 水印's 底片 marks, laid into this job's source before the engine opens it (`WatermarkBase.swift`): a single
        /// photograph's, the film on. In `sourceKey` (other pixels for the engine), never in `decodeKey`.
        var base: WatermarkComposite.Base? = nil
        /// The page's develop under a gesture on its 底片 marks (`OpenFrameSession.developTarget`): the edit without them,
        /// opened from the page's kept clean decode as it is, and that decode kept for the lift's develop (the owner's
        /// hand test, 2026-11-16: the old place of a dragged 底片 mark stayed in the picture under the overlay).
        var keepsBaseSource = false
        /// 修复's repairs (`RepairPass`), healed into this job's source before its 底片 marks and before the engine opens it:
        /// a single photograph's. In `sourceKey` (other pixels for the engine), never in `decodeKey`.
        var repair: RepairPass.Ask? = nil
        var frameID: UUID
        /// The file to develop from: the original — a Photos frame's working copy of it.
        var source: URL
        var isRAW: Bool
        var decode: DecodeSettings
        /// The decode's long edge; nil is the file's own size (a full-size job).
        var longEdge: Int?
        /// The host's own cut of the decode — a film edge's framing
        /// (`FrameEdit.hostCut`); nil hands the engine the whole decode.
        var cut: Geometry?
        /// The whole wire (`FrameEdit.engineWire`).
        var wire: [String: ParamValue]
        /// Quarter turns, clockwise, to give the engine's canvas before it is
        /// a picture: a film's half turn (`FrameEdit.hostTurns`).
        var turnsAfter = 0
        /// What the picture is made from (`DevelopStamp`).
        var stamp: String
        var purpose: Purpose
        /// A half-frame pair: the frame is this piece, composed by the host,
        /// and `source`, `isRAW`, `decode`, `longEdge` and `cut` are not read
        /// (each picture of the piece has its own). `frameID` is the pair's.
        var piece: PieceAsk? = nil
        /// A half-frame pair's frames that print as their own: each is
        /// printed again from the job's negative and cut into its picture
        /// (`PrintLayer`). Not pixels of the source, so not in `sourceKey`: a
        /// frame's print changed is a reprint, not another open.
        var layers: [PrintLayer] = []
        /// A strip's card: the picture its cards share, and whether this job
        /// was priced to decode it. One that was not, and finds it given back,
        /// fails rather than decode unpriced (`StockPreviews` asks again).
        var strip: StripSource? = nil
        var decodesStrip = false
        /// Canonical 1600 px pair composition, independent of canvas tier.
        var stripPixels: String? = nil
        /// A trim after preparation invalidates late decode completion.
        var sourceGeneration: Int? = nil
        /// A RAW's proxy at the frame's preview size (`RawProxy`): a decode no
        /// larger than it is made from it. Nil for every other job.
        var proxy: RawProxy.Ask? = nil
        /// An export's own render, kept on disk by the page's zoom (`FullRender`):
        /// where it is there and of this request's stamp, the export is made from
        /// it and the engine is not run (`cached`).
        var fullRender: FullRender.Ask? = nil
        var exportSnapshot: ExportReuse.Snapshot? = nil
        /// Apply Film Emulation off: the cut Apple's decode is given (`DigitalDecode`) — the whole of the
        /// frame's geometry, the engine taking none of it. Nil: the film, through the engine.
        var digital: Geometry? = nil
        /// How large that cut comes out of the job's decode, for a job below the full tier's plan: the page's canvas is
        /// priced at the preview's shape, and a cropped picture scaled to it was stretched (2026-12-23). Nil: the job's
        /// canvas, which an export's plan has made the cut's.
        var digitalFrame: PixelSize? = nil
        /// What prints on the film all the same (`FilmPlate`): the film edge, the date, the leak, laid round and over
        /// Apple's decode. Nil with the film applied, or where nothing prints.
        var plate: FilmPlate.Ask? = nil
        /// Enable HDR's curve: the request `spk_session_hdr_curve` is asked with after the render
        /// (`HDRSessionCurve.request`), its answer delivered before the picture (`.hdrCurve`), or for an export
        /// its file's map's curve (`ExportOrder.gainMap`). The develop
        /// page's canvas asks with every develop of a film (`EngineRouter.prepare`); nil asks nothing.
        var hdrCurve: String? = nil
        /// A slide's Enable HDR on an export (`HDRGain`): the second rendition the engine renders after the
        /// job's own, whose ratio over it is the file's map. Nil for everything else.
        var slideHDR: HDRGain.SlideRendition? = nil
        /// PRD-E's 场景 layers (RFC-052 §6.4): what `spk_set_scene_layers` is handed for this job — the layers'
        /// value, the matrix, the stamp the wire names (`scene_layers`) — captured here with the rest of the job's
        /// answers, so its planes are made from the edit this job was submitted with (`SceneLayerWire.planes`). Nil:
        /// no layer can act, and the wire has no `scene_layers`.
        var sceneLayers: SceneLayerWire.Ask? = nil
        /// 镜头校正 as this request's keys name it (`stamp`, `sourceKey`, `pixelsKey`, its proxy's name), taken once when
        /// it was made (`EngineRouter.prepare`): every decode of the request is made with it (`DecodeAsk.lens`,
        /// `DigitalDecode.render`), so a resolution that settles between the two never puts a picture of one corrector
        /// under a key that names another. Nil (a piece's, whose pictures carry their own; a request no key named a
        /// lens for) asks the resolver.
        var lens: LensResolution? = nil
        /// Settings' RAW decoder as this request's keys name it (`stamp`, `sourceKey`, `pixelsKey`, its proxy's name, all of
        /// which read `RawDecoderChoice.current` as the request is made): taken then, and every decode of the request is
        /// made with it (`DecodeAsk.decoder`). Read at the decode instead, a develop asked under Apple that ran after the
        /// switch to LibRaw kept LibRaw's picture, and its proxy on disk, under Apple's keys (2026-11-24, the export
        /// preview check's R4 and R5).
        var decoder = RawDecoderChoice.keying
        /// **The same request under Apple's keys** (2.5.0), made with it where LibRaw has not been asked about its RAW yet
        /// (`EngineRouter`, `LibRawVerdicts.known`): if LibRaw refuses the file, the job goes on as this — Apple's decode,
        /// Apple's stamp, proxy and keys — instead of failing; the refusal is remembered, so the next request of the file is
        /// Apple's from the start. Never for a helper that is missing or failed (`LibRawFailure.missing`, `.helper`).
        var ifRefused: Twin? = nil
        final class Twin: @unchecked Sendable {
            let request: Request
            init(_ request: Request) { self.request = request }
        }
        /// The decoder the request's decodes are made with: `decoder`.
        var decodesWith: RawDecoderChoice {
            #if DEBUG
            // `--export-preview-check-break decoder`: 2.4.2's, Settings as it stands when the decode runs.
            if EngineHost.readsDecoderLate { return .current }
            #endif
            return decoder
        }

        /// Whether this request hands the engine (or Apple's decode) the 场景 set its wire names, as `sceneLayers(_:)`
        /// and `digital(_:device:)` will read it (`SceneLayerWire.carries`): a piece is handed none.
        var carriesItsSceneSet: Bool {
            var named: String?
            if case .string(let s) = wire["scene_layers"] { named = s }
            return SceneLayerWire.carries(named: named, ask: piece == nil ? sceneLayers : nil, throughEngine: digital == nil)
        }

        /// Whether the engine draws the film round the frame: the canvas is
        /// then the film, and a pair's frames are where its gates are.
        var wearsFilm: Bool { wire["overscan_active"] == .bool(true) }

        /// What the frame's pixels are made of, as a word: the file, how it is
        /// decoded and how the host cuts it. The decode's settings change a
        /// RAW's pixels and nothing else's (as in `DevelopStamp`), the app's lens correction among them
        /// (`LensCorrection.word`).
        static func sourceKey(source: URL, isRAW: Bool, decode: DecodeSettings, longEdge: Int?, cut: Geometry?,
                              lens: LensResolution? = nil) -> String {
            [source.path, isRAW ? "raw " + decode.pixelsKey(source: source, lens: lens) : "", longEdge.map { "\($0)" } ?? "whole", cut?.cutKey ?? ""]
                .joined(separator: "|")
        }
        /// The same pixels at any size: the file, its decode, the host's cut.
        static func pixelsKey(source: URL, isRAW: Bool, decode: DecodeSettings, cut: Geometry?, lens: LensResolution? = nil) -> String {
            [source.path, isRAW ? "raw " + decode.pixelsKey(source: source, lens: lens) : "", cut?.cutKey ?? ""].joined(separator: "|")
        }
        var pixelsKey: String { Self.pixelsKey(source: source, isRAW: isRAW, decode: decode, cut: cut, lens: lens) }
        /// What the decode is, before anything is laid in it: what a strip keeps its decode under, and the page's kept
        /// decode (`BaseSource`).
        var decodeKey: String {
            piece?.key ?? Self.sourceKey(source: source, isRAW: isRAW, decode: decode, longEdge: longEdge, cut: cut, lens: lens)
        }
        /// What the engine is handed: the decode, the repairs healed in it, and the 底片 marks laid in it (`Base.sourceWord`;
        /// nothing without).
        var sourceKey: String { decodeKey + (repair?.sourceWord ?? "") + (base?.sourceWord(wire: wire) ?? "") }
        /// Whether anything is laid into the decode before the engine: repairs or 底片 marks.
        var laysSource: Bool { base != nil || repair != nil }
    }

    enum Delivery: @unchecked Sendable {
        /// The develop page's picture, already in Display P3.
        case canvas(job: UUID, frame: UUID, image: CGImage, stamp: String)
        /// A frame's own develop, written.
        case kept(job: UUID, frame: UUID, picture: DevelopedPicture)
        /// The camera's own white balance, read from a RAW at its decode.
        case asShot(frame: UUID, temperature: Double, tint: Double)
        case rawExposure(frame: UUID, facts: RawExposureFacts)
        /// What the engine's meter chose for one picture of a pair alone, and
        /// what it was read for (`PieceAsk.Exposure.metered`). `index` is the
        /// hole: 0 the first, 1 the second.
        case metered(pair: UUID, index: Int, ev: Double, key: String)
        /// Where the engine put a pair's two frames on the strip it has just
        /// developed for the develop page: each gate's rectangle, normalised
        /// to the canvas with a top-left origin, the first frame's first
        /// (`FilmGates`). Sent before that develop's `.canvas`.
        case gates(frame: UUID, rects: [CGRect])
        /// A decode read a RAW's proxy, or wrote it (`RawProxy`): for the book.
        case proxy(frame: UUID, event: RawProxy.Event)
        /// The page's full render is on disk (`FullRender`).
        case fullView(job: UUID, frame: UUID, ask: FullRender.Ask, bytes: Int64)
        /// Enable HDR's curve of the session that made the develop page's next picture (`stamp`): sent just
        /// before that picture's `.canvas`.
        case hdrCurve(frame: UUID, stamp: String, answer: HDRSessionCurve.Answer)
        /// The render finished and its picture could not be made or written.
        case failed(job: UUID, frame: UUID, message: String)
    }

    let device: MTLDevice
    /// The engine, for the output transform's numbers. Set once, before any job.
    weak var engine: SpkEngine?
    /// Called on the engine's queue; whoever sets it hops to where it lives.
    var onDelivery: (@Sendable (Delivery) -> Void)?

    private let lock = NSLock()
    private var requests: [UUID: Request] = [:]
    private var exports: [UUID: ExportOutcome] = [:]
    private let reuse = ExportReuse()
    private var cards: [UUID: CGImage] = [:]
    private var regions: [UUID: RenderedPixels] = [:]
    private var feeds: [UUID: Feed] = [:]
    /// A slide's export's map, made of its two renditions (`takeHDRRendition`), until the export takes it.
    enum SlideMap: @unchecked Sendable {
        case made(HDRGain.SlideRendition, HDRGainMap.Attachment)
        /// Nothing past a knee: no map is better than a map of zeros.
        case noGain
        /// The rendition could not be made: the curve stands in.
        case failed(String)
    }
    private var slideMaps: [UUID: SlideMap] = [:]
    private let decoder: FrameDecoder
    /// 修复's decode made ahead (`keepPageSource`), off the engine's queue: a decoder of its own, and one at a time.
    private let aheadDecoder: FrameDecoder
    private let aheadLock = NSLock()
    private let proxyDecoder: FrameDecoder
    private let proxyLock = NSLock()
    private var transformer: OutputTransformer?
    /// The export's Layer 2 pass, made when an export first carries an edit.
    private var layer2: Layer2Export?
    /// For carrying a cut into a texture that is a copy of its result
    /// (`carry`): the the operating system simulator's. Made when first needed, on the engine's
    /// queue, and never on a device.
    private var copyQueue: MTLCommandQueue?
    private let log = Logger(subsystem: "com.spektralab.mac", category: "engine")

    init(device: MTLDevice) {
        self.device = device
        decoder = FrameDecoder(device: device)
        aheadDecoder = FrameDecoder(device: device)
        proxyDecoder = FrameDecoder(device: device)
    }

    // MARK: the requests (any thread)

    func register(_ jobID: UUID, _ request: Request) {
        lock.lock()
        var prepared = request
        prepared.sourceGeneration = request.strip?.generation ?? feeds[request.frameID]?.source.generation
        requests[jobID] = prepared
        lock.unlock()
        #if DEBUG
        Self.registered?(request)
        #endif
    }

    /// The request registered for `jobID` (`EngineRouter.withTwin` reads the Apple one it just made).
    func registeredRequest(_ jobID: UUID) -> Request? { request(jobID) }

    /// The Apple twin of `jobID`'s request (`Request.ifRefused`), attached once the file's own request is registered.
    func attachTwin(_ jobID: UUID, _ twin: Request) {
        lock.lock()
        if requests[jobID] != nil { requests[jobID]?.ifRefused = Request.Twin(twin) }
        lock.unlock()
    }

    #if DEBUG
    /// A check's: told of every request as it is registered, before its job can start (`MacLensCheck` settles a lens
    /// resolution there, the moment the model stage's race needs).
    nonisolated(unsafe) static var registered: ((Request) -> Void)?
    #endif

    /// **What `job`'s 底片 pass holds** (`WatermarkComposite.held`, the scheduler's `marks` hook): its marks on its picture,
    /// and the copy of a kept decode it lays them into — a card's of the strip's, the page's of its own. 0 without marks.
    func baseBytes(_ job: RenderJob) -> UInt64 {
        guard let r = request(job.id), r.laysSource else { return 0 }
        let copies: Bool
        switch r.purpose {
        case .canvas, .card: copies = true
        default: copies = false
        }
        guard let base = r.base else {
            // 修复 alone: the copy of a kept decode it heals (a canvas's, a card's), 16 B a pixel; the pass's own arrays are
            // a repair's box at a time (kilobytes).
            return copies ? UInt64(job.pricedOpen.width) * UInt64(job.pricedOpen.height) * 16 : 0
        }
        return WatermarkComposite.held(base.marks.placements, meters: WatermarkComposite.meters(r.wire), canvas: job.pricedOpen,
                                       copies: copies && r.digital == nil ? job.pricedOpen : nil)     // Apple's decode is written in place
    }

    /// The job has ended, however: its answers are no longer needed.
    func forget(_ jobID: UUID) {
        lock.lock(); requests[jobID] = nil; slideMaps[jobID] = nil; regions[jobID] = nil; lock.unlock()
    }

    private func request(_ jobID: UUID) -> Request? {
        lock.lock(); defer { lock.unlock() }
        return requests[jobID]
    }

    /// What became of an export job's file, once: nil for a job that never
    /// reached its delivery (cancelled, failed in the engine), or was not an
    /// export. Set before the job's `run` returns, so whoever waited for the
    /// job's end finds it here.
    func takeExport(_ jobID: UUID) -> ExportOutcome? {
        lock.lock(); defer { lock.unlock() }
        return exports.removeValue(forKey: jobID)
    }

    private func exported(_ jobID: UUID, _ outcome: ExportOutcome) {
        lock.lock(); exports[jobID] = outcome; lock.unlock()
    }

    /// A card's picture, once: nil for a job that never reached its delivery.
    /// Set before the job's `run` returns.
    func takeCard(_ jobID: UUID) -> CGImage? {
        lock.lock(); defer { lock.unlock() }
        return cards.removeValue(forKey: jobID)
    }

    /// A part of a frame's pixels, once, as `takeCard`.
    func takeRegion(_ jobID: UUID) -> RenderedPixels? {
        lock.lock(); defer { lock.unlock() }
        return regions.removeValue(forKey: jobID)
    }

    /// A frame's proxy made before it is opened (`EngineRouter.makeProxy`), off the engine's queue and with a decoder of its
    /// own: 修复's (`aheadDecoder`) is waited on. Between bands `cancelled` is asked, and what was made so far goes.
    func makeProxy(_ ask: DecodeAsk, frame: UUID, cancelled: @escaping () -> Bool) -> Bool {
        proxyLock.lock(); defer { proxyLock.unlock() }
        guard !cancelled() else { return false }
        let event = autoreleasepool { (try? proxyDecoder.makeProxy(ask, cancelled: cancelled)) ?? nil }
        guard let event else { return false }
        onDelivery?(.proxy(frame: frame, event: event))
        return true
    }

    func region(_ job: RenderJob) -> RegionAsk? {
        guard let r = request(job.id), case .region(let ask) = r.purpose else { return nil }
        return ask
    }

    func decodeRegion(_ job: RenderJob, part: @escaping (PixelSize) throws -> PixelRect) throws -> DecodedFrame {
        guard let r = request(job.id) else { throw EngineError.failed("no frame was handed over for this job") }
        let started = DispatchTime.now().uptimeNanoseconds
        var ask = DecodeAsk(url: r.source, isRAW: r.isRAW, settings: r.decode, longEdge: r.longEdge,
                            cut: r.cut, lens: r.lens, decoder: r.decodesWith)
        if let repair = r.repair, case .region(let region) = r.purpose {
            // 修复's repairs, healed on the part as on the frame (`PartHealer`).
            let at = try part(region.frame)
            let (frame, stats) = try PartHealer.frame(repair, part: at, frame: region.frame, device: device) { rect, plane in
                _ = try decoder.decode(ask, part: rect, onto: plane, frame: region.frame, cancelled: cancelled(job))
            }
            let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
            log.info("decoded a part of \(r.source.lastPathComponent, privacy: .public), \(at.width) x \(at.height), \(stats.healed) of \(repair.repairs.count) repair(s) healed on it, in \(ms, format: .fixed(precision: 0)) ms")
            return frame
        }
        ask.part = part
        let (frame, report) = try decoder.decode(ask, cancelled: cancelled(job))
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
        log.info("decoded a part of \(r.source.lastPathComponent, privacy: .public) by \(report.how, privacy: .public): \(frame.size.width) x \(frame.size.height) in \(ms, format: .fixed(precision: 0)) ms")
        return frame
    }

    func partsOver() { decoder.letGo() }

    /// The strip of a frame that takes the page's decode (`Feed`); nil: none does.
    func feed(_ feed: Feed?, for frame: UUID) {
        lock.lock(); feeds[frame] = feed; lock.unlock()
    }

    private func feed(for frame: UUID) -> Feed? {
        lock.lock(); defer { lock.unlock() }
        return feeds[frame]
    }

    /// The page's decode, made the strip's size and kept as its decode, where a
    /// strip of the frame takes it and does not hold it yet. On the engine's
    /// queue, inside the page's job, before the decode's buffer goes: a scale
    /// on the CPU (the strip's size is 29 MB, the page's frame is read once).
    private func feedStrip(_ r: Request, _ frame: DecodedFrame, generation: Int?) {
        guard let generation, case .canvas = r.purpose, let f = feed(for: r.frameID),
              generation == f.source.generation, f.pixels == (r.stripPixels ?? r.pixelsKey),
              !f.source.holds(f.word), case let pageEdge = frame.size.longEdge, pageEdge > 0 else { return }
        let started = DispatchTime.now().uptimeNanoseconds
        // The size the cards are priced to open, never larger than the page's own: a film's
        // framing a hair narrower than the picture made a cut 1609 × 1079 where 1600 × 1073 was
        // priced, and every card of the frame was refused (the owner's reference device, 2026-10-20).
        let w = max(1, min(f.size.width, frame.size.width)), h = max(1, min(f.size.height, frame.size.height))
        guard frame.channels == 4, let buffer = device.makeBuffer(length: w * h * 16, options: .storageModeShared) else { return }
        var from = vImage_Buffer(data: frame.buffer.contents(), height: vImagePixelCount(frame.size.height),
                                 width: vImagePixelCount(frame.size.width), rowBytes: frame.size.width * 16)
        var to = vImage_Buffer(data: buffer.contents(), height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 16)
        guard vImageScale_ARGBFFFF(&from, &to, nil, vImage_Flags(kvImageHighQualityResampling)) == kvImageNoError else { return }
        f.source.keep(StripDecode(DecodedFrame(buffer: buffer, size: PixelSize(width: w, height: h), channels: 4)), for: f.word, bytes: w * h * 16, expectedGeneration: generation)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
        log.info("the page's decode made a strip's: \(frame.size.width) x \(frame.size.height) to \(w) x \(h) in \(ms, format: .fixed(precision: 1)) ms")
    }

    // MARK: FrameSource (the engine's queue)

    /// Whether the job was cancelled, for its decode to ask between bands: a RAW's first is 0.4-0.9 s, and a job stopped in it
    /// held the queue to its end.
    private func cancelled(_ job: RenderJob) -> () -> Bool {
        let engine = self.engine
        return { engine?.isCancelled(job.id) == true }
    }

    /// `r`'s frame decoded; where LibRaw refuses the file and the request has its Apple twin, the job becomes the twin
    /// (registered in its place, so its delivery carries Apple's stamp) and the frame is Apple's decode.
    private func decodeFrame(_ job: RenderJob, _ r: inout Request) throws -> (DecodedFrame, DecodeReport) {
        func ask(_ q: Request) -> DecodeAsk {
            DecodeAsk(url: q.source, isRAW: q.isRAW, settings: q.decode, longEdge: q.longEdge, cut: q.cut, proxy: q.proxy,
                      lens: q.lens, decoder: q.decodesWith)
        }
        do {
            return try decoder.decode(ask(r), cancelled: cancelled(job))
        } catch EngineError.failed(let message) where LibRawFailure.of(message) == .refused && r.ifRefused != nil {
            guard let twin = r.ifRefused?.request, !Self.noTwin else { throw EngineError.failed(message) }
            lock.lock()
            var swapped = twin
            swapped.sourceGeneration = r.sourceGeneration
            requests[job.id] = swapped
            lock.unlock()
            r = swapped
            let name = swapped.source.lastPathComponent
            log.info("LibRaw refused \(name, privacy: .public): the job goes on as Apple's decode, under Apple's keys")
            #if DEBUG
            Self.twinsTaken.withLock { $0 += 1 }
            #endif
            return try decoder.decode(ask(r), cancelled: cancelled(job))
        }
    }
    /// How many jobs went on as their Apple twin (a check's count).
    static let twinsTaken = Locked<Int>(0)
    /// A check's switch (`--export-preview-check-break refusal`): the twin is never taken, as tonight's first fix had it.
    nonisolated(unsafe) static var noTwin = false

    func decode(_ job: RenderJob, device: MTLDevice) throws -> DecodedFrame {
        guard var r = request(job.id) else { throw EngineError.failed("no frame was handed over for this job") }
        if job.kind == .export, let kept = reuse.takeDecode(job) { return kept }
        let generation = r.sourceGeneration ?? feed(for: r.frameID)?.source.generation
        if let piece = r.piece {
            if let strip = r.strip {
                if let kept = strip.take(r.decodeKey) as? StripDecode {
                    var said = kept.frame; said.how = "the strip's composed decode"
                    return said
                }
                guard r.decodesStrip else { throw EngineError.resource(StripSource.givenBack) }
            }
            let (frame, report) = try decoder.decode(piece, meter: { picture, asked in
                guard let engine = self.engine else { throw EngineError.failed("the engine has gone") }
                return try engine.meterOnQueue(picture, wire: asked.meterWire)
            }, cancelled: cancelled(job))
            for reading in report.readings {
                onDelivery?(.metered(pair: r.frameID, index: reading.index, ev: reading.ev, key: reading.key))
            }
            // A pair's holes are first and second; a double exposure's exposures bottom and top.
            let names = piece.adds ? ("bottom", "top") : ("first", "second")
            let stops = report.stops.sorted { $0.key < $1.key }
                .map { "\($0.key == 0 ? names.0 : names.1) \(String(format: "%+.2f", $0.value)) EV" }.joined(separator: ", ")
            log.info("composed a piece of \(piece.pictures.count) by \(report.how.joined(separator: ", "), privacy: .public): \(frame.size.width) x \(frame.size.height); \(stops, privacy: .public)\(report.readings.isEmpty ? "" : "; metered \(report.readings.count)", privacy: .public)")
            var said = frame
            said.how = Self.recorded(report.how.joined(separator: ", "))
            if let strip = r.strip, let generation {
                strip.keep(StripDecode(said), for: r.decodeKey, bytes: frame.size.width * frame.size.height * 16, expectedGeneration: generation)
            }
            feedStrip(r, said, generation: generation)
            return said
        }
        if let strip = r.strip {
            // A strip's card: the picture its cards share, decoded by the first that was priced to.
            if let kept = strip.take(r.decodeKey) as? StripDecode {
                var said = kept.frame
                said.how = "the strip's decode"
                // 底片 marks go into the card's own copy: the strip's decode is every card's.
                return try laidOnCopy(r, said)
            }
            // A RAW whose proxy is here opens from it for the price of an open: no decode of the file.
            guard r.decodesStrip || r.proxy.map({ FileManager.default.fileExists(atPath: $0.url.path) }) == true else {
                throw EngineError.resource(StripSource.givenBack)
            }
            let (frame, report) = try decodeFrame(job, &r)
            if let facts = report.rawExposure { onDelivery?(.rawExposure(frame: r.frameID, facts: facts)) }
            if let event = report.proxy { onDelivery?(.proxy(frame: r.frameID, event: event)) }
            if let generation {
                strip.keep(StripDecode(frame), for: r.decodeKey, bytes: frame.size.width * frame.size.height * 16, expectedGeneration: generation)
            }
            log.info("decoded \(r.source.lastPathComponent, privacy: .public) for a strip by \(report.how, privacy: .public): \(frame.size.width) x \(frame.size.height)")
            var said = frame
            said.how = Self.recorded(report.how)
            return try laidOnCopy(r, said)
        }
        // 水印 (底片) on the page: the frame's clean decode is kept while its develop carries base marks, so a mark moved
        // opens the frame again from it — the engine keeps the source it was opened with — and nothing is decoded.
        // 修复's repairs the same: a repair added or deleted heals the kept decode's copy again, with no decode.
        if r.laysSource, case .canvas = r.purpose, let kept = keptBaseSource(r) {
            var said = try laidOnCopy(r, kept)
            said.how = "the kept decode"
            log.info("the page's kept decode, \(kept.size.width) x \(kept.size.height), opened again for its repairs and 底片 marks: no decode")
            return said
        }
        // Under a gesture on a 底片 mark the page develops the frame without its 底片 marks: the kept decode is that, clean;
        // the engine copies what it is handed at its open, so it is handed as it is, and kept for the lift.
        if !r.laysSource, r.keepsBaseSource, case .canvas = r.purpose, var kept = keptBaseSource(r) {
            kept.how = "the kept decode"
            log.info("the page's kept decode, \(kept.size.width) x \(kept.size.height), opened clean under a 底片 mark's gesture: no decode")
            return kept
        }
        let (frame, report) = try decodeFrame(job, &r)
        #if DEBUG
        if case .canvas = r.purpose { countDecode(r.frameID) }
        #endif
        if let facts = report.rawExposure { onDelivery?(.rawExposure(frame: r.frameID, facts: facts)) }
        if let event = report.proxy { onDelivery?(.proxy(frame: r.frameID, event: event)) }
        if let wb = report.asShot, r.decode.readsCamera {
            onDelivery?(.asShot(frame: r.frameID, temperature: wb.temperature, tint: wb.tint))
        }
        feedStrip(r, frame, generation: generation)
        #if DEBUG
        if r.isRAW { Self.noteRAWDecode(r, how: report.how, size: frame.size) }
        #endif
        log.info("decoded \(r.source.lastPathComponent, privacy: .public) by \(report.how, privacy: .public): \(frame.size.width) x \(frame.size.height)\(r.cut == nil ? "" : ", cut to the film's framing", privacy: .public)")
        var said = frame
        said.how = Self.recorded(report.how)
        guard r.laysSource else {
            if case .canvas = r.purpose { keepBaseSource(r, r.keepsBaseSource ? frame : nil) }
            return said
        }
        if case .canvas = r.purpose {
            // The page's: this decode kept clean, the repairs and the marks laid into the job's own copy of it.
            keepBaseSource(r, frame)
            var laid = try laidOnCopy(r, frame)
            laid.how = said.how
            return laid
        }
        // Anything else (a frame's own develop, an export, the zoom's full render): the decode is this job's own, made for
        // it by the decoder, and the engine copies it at its open — the repairs and the marks go into it in place, no second
        // source.
        laySource(r, into: frame)
        return said
    }

    /// **What is laid into a decode before the engine**, in place, in order: 修复's repairs (`RepairPass`: the defects of
    /// the capture, healed on the scene), then 水印's 底片 marks (a mark is never healed away). `clean`: the frame before
    /// either (the kept decode a copy was made of), which the meter of a base-marked develop reads.
    private func laySource(_ r: Request, into frame: DecodedFrame, clean: DecodedFrame? = nil) {
        if let repair = r.repair { heal(repair, into: frame) }
        if let base = r.base { lay(base, into: frame, r, clean: clean) }
    }

    /// **The repair pass** into `frame`, in place (`RepairPass.heal`), timed for the log.
    private func heal(_ repair: RepairPass.Ask, into frame: DecodedFrame) {
        let started = DispatchTime.now().uptimeNanoseconds
        let stats = RepairPass.heal(repair, into: frame.buffer.contents().assumingMemoryBound(to: Float.self),
                                    width: frame.size.width, height: frame.size.height, channels: frame.channels)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
        log.info("修复: \(stats.healed) of \(repair.repairs.count) repair(s) healed into \(frame.size.width) x \(frame.size.height) (\(stats.fromPatch) from a patch, \(stats.membrane) from the edge), \(ms, format: .fixed(precision: 1)) ms")
    }

    // MARK: 水印's 底片 pass (`WatermarkBase.swift`)

    /// The page's clean decode while its develop carries 底片 marks or 修复 holds it, **whose frame it is** (`owner`) and
    /// what it is of (`Request.decodeKey`). One slot, on the engine's queue; let go by its own page's canvas job without
    /// base marks, by another decode its page keeps, or when its page closes.
    ///
    /// **Every keep and every drop names its frame** (2026-11-25): the slot was one for all frames and was dropped without
    /// asking whose it was, so a decode made ahead for frame A that landed after A closed was kept for nobody (A's 37 MB
    /// until the next canvas develop), and A's late "let go" — or A's page closing after B's opened — dropped B's kept
    /// decode, which B then made again (one more 45 MP decode). Now a decode is kept only for a frame whose page is open
    /// (`openPages`), and a drop takes the slot only when it is that frame's.
    private var baseSource: (owner: UUID, key: String, frame: DecodedFrame)?
    /// The frames whose develop page is open now (`EngineRouter.openEditing` / `closeEditing`), by how many pages hold
    /// each (two windows on one frame).
    private var openPages: [UUID: Int] = [:]
    /// The meter's reading of a frame before its marks, by what it read (`meterKey`).
    private var baseReadings: [String: Double] = [:]
    #if DEBUG
    /// `tools/repair_check.sh --self-test`'s `owner`: the slot as it was before 2026-11-25 — kept and dropped whatever
    /// frame it is of.
    nonisolated(unsafe) static var slotIgnoresOwner = false
    /// A check's: seconds a decode made ahead takes longer to land, so a page switch overtakes it on any Mac.
    nonisolated(unsafe) static var aheadLandsLater: TimeInterval = 0
    #endif
    private var ownerless: Bool {
        #if DEBUG
        return Self.slotIgnoresOwner
        #else
        return false
        #endif
    }

    /// `r`'s frame's kept decode of `r`'s pixels, if the slot holds it.
    private func keptBaseSource(_ r: Request) -> DecodedFrame? {
        lock.lock(); defer { lock.unlock() }
        guard let b = baseSource, b.key == r.decodeKey, b.owner == r.frameID || ownerless else { return nil }
        return b.frame
    }

    /// A canvas job's decode kept for its page (`frame`), or its page's slot let go (nil). A job whose page has closed keeps
    /// nothing and lets go of nothing: the slot is another page's by then.
    private func keepBaseSource(_ r: Request, _ frame: DecodedFrame?) {
        lock.lock(); defer { lock.unlock() }
        guard ownerless || openPages[r.frameID] != nil else { return }
        if let frame { baseSource = (owner: r.frameID, key: r.decodeKey, frame: frame) }
        else if ownerless || baseSource?.owner == r.frameID { baseSource = nil }
    }

    /// A develop page opened on `frame` (`EngineRouter.openEditing`): a decode kept for it from now on is its.
    func pageOpened(_ frame: UUID) {
        lock.lock(); openPages[frame, default: 0] += 1; lock.unlock()
    }

    /// The page's frame went (`EngineRouter.closeEditing`): its kept decode goes with it — its own, never another page's.
    func dropBaseSource(of frame: UUID, closing: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        if closing, let n = openPages[frame] { openPages[frame] = n > 1 ? n - 1 : nil }
        // Another page still on the frame (a second window) keeps it.
        if closing, openPages[frame] != nil, !ownerless { return }
        if keptPlates?.owner == frame { keptPlates = nil }
        guard ownerless || baseSource?.owner == frame else { return }
        baseSource = nil; baseReadings = [:]
    }

    /// **修复 entered** (DESIGN 2.5.0 §1, bedrock §2.3): the page's clean decode made and kept now, for the request
    /// registered as `jobID` (`EngineRouter.keepPageSource`, which registered it as the page's next develop would be),
    /// so the first develop that heals a repair opens from it instead of decoding the file again — a frame with no
    /// repair and no 底片 mark keeps none (`decode`). Off the engine's queue and off the main actor; nothing is decoded
    /// where the decode is kept already, or for a piece or a strip. True when the decode is kept when it returns.
    func keepPageSource(_ jobID: UUID) -> Bool {
        guard let r = request(jobID), r.piece == nil, r.strip == nil, case .canvas = r.purpose else { return false }
        if keptBaseSource(r) != nil { return true }
        // Its own decoder, one at a time: the engine's queue may be decoding with the page's meanwhile, and a
        // decoder's Core Image context is made on first use and cleared after each decode.
        aheadLock.lock(); defer { aheadLock.unlock() }
        if keptBaseSource(r) != nil { return true }
        // Its page closed while it waited its turn: nothing to decode for (and a page reopened on it meanwhile is open
        // again, and is served).
        lock.lock(); let open = openPages[r.frameID] != nil || ownerless; lock.unlock()
        guard open else { return false }
        #if DEBUG
        lock.lock(); aheadBegun[r.frameID, default: 0] += 1; lock.unlock()
        #endif
        guard let decoded = try? aheadDecoder.decode(DecodeAsk(url: r.source, isRAW: r.isRAW, settings: r.decode,
                                                              longEdge: r.longEdge, cut: r.cut, proxy: r.proxy, lens: r.lens,
                                                              decoder: r.decodesWith)) else {
            return false
        }
        let (frame, report) = decoded
        #if DEBUG
        // A check's slower Mac: the decode lands this much later (`MacRepairBurstCheck.quickSwitch`), after a switch.
        if Self.aheadLandsLater > 0 { Thread.sleep(forTimeInterval: Self.aheadLandsLater) }
        countDecode(r.frameID)
        #endif
        if let event = report.proxy { onDelivery?(.proxy(frame: r.frameID, event: event)) }
        var said = frame
        said.how = Self.recorded(report.how)
        // Kept only for a page still open on the frame (it may have closed while the file was decoded: a quick switch), and
        // only where the slot is free or the frame's own of other pixels; another page's decode kept meanwhile is theirs.
        lock.lock()
        let pageOpen = openPages[r.frameID] != nil || ownerless
        let free = ownerless ? (baseSource == nil || baseSource?.key == r.decodeKey)
            : pageOpen && (baseSource == nil || baseSource?.owner == r.frameID || baseSource.map { openPages[$0.owner] == nil } == true)
        if free { baseSource = (owner: r.frameID, key: r.decodeKey, frame: said) }
        lock.unlock()
        log.info("修复: the page's clean decode kept ahead, \(frame.size.width) x \(frame.size.height)\(free ? "" : pageOpen ? " (another page's was kept meanwhile; dropped)" : " (its page closed meanwhile; dropped)", privacy: .public)")
        return free
    }

    #if DEBUG
    /// The canvas's decodes of each frame's file since launch (the page's open, a develop from other pixels, 修复's
    /// decode kept ahead): a check counts the decodes an act cost by it (`MacRepairCheck`). A develop opened from the
    /// kept decode is not one.
    private var canvasDecodes: [UUID: Int] = [:]
    private func countDecode(_ frame: UUID) { lock.lock(); canvasDecodes[frame, default: 0] += 1; lock.unlock() }
    func canvasDecodeCount(_ frame: UUID) -> Int { lock.lock(); defer { lock.unlock() }; return canvasDecodes[frame] ?? 0 }
    /// 修复's decodes ahead begun for each frame (`keepPageSource`, past its checks): a check switches frames once one has.
    private var aheadBegun: [UUID: Int] = [:]
    func aheadBegunCount(_ frame: UUID) -> Int { lock.lock(); defer { lock.unlock() }; return aheadBegun[frame] ?? 0 }
    #endif

    /// Bytes the host keeps for the page's 底片 marks now (a check's, and the book's).
    var baseSourceBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return baseSource.map { $0.frame.size.width * $0.frame.size.height * 16 } ?? 0
    }
    /// The same, kept for `frame` (a check's: nothing is kept for a closed frame).
    func baseSourceBytes(of frame: UUID) -> Int {
        lock.lock(); defer { lock.unlock() }
        guard let b = baseSource, b.owner == frame else { return 0 }
        return b.frame.size.width * b.frame.size.height * 16
    }

    /// `frame` as the engine is to be handed it for `r`: as it is without base marks; else a copy of it — the job's own
    /// working copy, priced (`WatermarkComposite.held(copies:)`) — with the marks laid in.
    private func laidOnCopy(_ r: Request, _ frame: DecodedFrame) throws -> DecodedFrame {
        guard r.laysSource else { return frame }
        let bytes = frame.size.width * frame.size.height * frame.channels * 4
        guard let buffer = device.makeBuffer(length: bytes, options: .storageModeShared) else {
            throw EngineError.resource("no \(bytes >> 20) MB buffer for the 底片 marks' copy of the decode")
        }
        memcpy(buffer.contents(), frame.buffer.contents(), bytes)
        let copy = DecodedFrame(buffer: buffer, size: frame.size, channels: frame.channels, how: frame.how)
        laySource(r, into: copy, clean: frame)
        return copy
    }

    /// What the meter's reading of a frame is kept under: the decode, and what of the wire the meter reads it by.
    private static func meterKey(_ r: Request) -> String {
        let cut = WatermarkComposite.engineCut(wire: r.wire).cutKey
        return r.decodeKey + "|" + (r.wire["auto_exposure_method"]?.stringValue ?? "-") + "|" + cut
    }

    /// **The 底片 pass** into `frame`, in place: the white laid by this develop's exposure — Film Exposure and, with the
    /// meter on, the engine's own meter's reading of `clean` (the frame before any mark: `frame` itself where it is) from
    /// a copy at most 1,024 px long, kept for this job's wire (`params`).
    private func lay(_ base: WatermarkComposite.Base, into frame: DecodedFrame, _ r: Request, clean: DecodedFrame? = nil) {
        let started = DispatchTime.now().uptimeNanoseconds
        var meter: Double?
        if WatermarkComposite.meters(r.wire) {
            let key = Self.meterKey(r)
            lock.lock(); meter = baseReadings[key]; lock.unlock()
            if meter == nil {
                meter = meterAlone(clean ?? frame, wire: r.wire)
                if let meter { lock.lock(); baseReadings[key] = meter; lock.unlock() }
                else { log.error("水印 底片: the meter gave no reading; the mark's white is laid as if it read 0, and the engine meters") }
            }
        }
        let ev = WatermarkComposite.exposureEV(wire: r.wire, meter: meter)
        let whiteEV = WatermarkComposite.whiteEV(wire: r.wire)
        let placing = WatermarkComposite.basePlacing(decoded: CGSize(width: frame.size.width, height: frame.size.height),
                                                     engineCut: WatermarkComposite.engineCut(wire: r.wire), turnsAfter: r.turnsAfter)
        let n = WatermarkComposite.base(base.marks, into: frame.buffer.contents().assumingMemoryBound(to: Float.self),
                                        width: frame.size.width, height: frame.size.height, channels: frame.channels,
                                        placing: placing, white: WatermarkComposite.baseWhite(exposureEV: ev, whiteEV: whiteEV))
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
        let metered = meter.map { String(format: " (the meter %+.2f, read before the mark)", $0) } ?? ""
        log.info("水印 底片: \(n) mark(s) into \(clean == nil ? "the decode, in place" : "the job's copy of the decode", privacy: .public), \(frame.size.width) x \(frame.size.height), white +\(whiteEV, format: .fixed(precision: 1)) EV over grey exposed \(ev, format: .fixed(precision: 2)) EV\(metered, privacy: .public), \(ms, format: .fixed(precision: 1)) ms")
    }

    /// What the engine's meter reads of `frame` alone, before anything is laid in it: a copy at most 1,024 px on its long
    /// side (the frame itself where it is no larger), opened in a session of its own (`SpkEngine.meterOnQueue`) with this
    /// job's wire, its own exposure, film edge and date off. Nil where it cannot be read.
    private func meterAlone(_ frame: DecodedFrame, wire: [String: ParamValue]) -> Double? {
        guard let engine, frame.channels == 4 else { return nil }
        let alone = WatermarkComposite.meterWire(wire)
        let side = WatermarkComposite.meterSide
        guard frame.size.longEdge > side else { return try? engine.meterOnQueue(frame, wire: alone) }
        let small = frame.size.scaled(toLongEdge: side)
        guard let buffer = device.makeBuffer(length: small.width * small.height * 16, options: .storageModeShared) else { return nil }
        var from = vImage_Buffer(data: frame.buffer.contents(), height: vImagePixelCount(frame.size.height),
                                 width: vImagePixelCount(frame.size.width), rowBytes: frame.size.width * 16)
        var to = vImage_Buffer(data: buffer.contents(), height: vImagePixelCount(small.height), width: vImagePixelCount(small.width),
                               rowBytes: small.width * 16)
        guard vImageScale_ARGBFFFF(&from, &to, nil, vImage_Flags(kvImageHighQualityResampling)) == kvImageNoError else { return nil }
        return try? engine.meterOnQueue(DecodedFrame(buffer: buffer, size: small, channels: 4), wire: alone)
    }

    /// A decode's word as a job's record carries it. The RAW decoder names its
    /// version like a file ("9.dng"), and the log takes a file's name out of
    /// every string (`LogScrub`): "RAW 9.dng" is written "RAW 9 dng".
    static func recorded(_ how: String) -> String { how.replacingOccurrences(of: ".", with: " ") }

    #if DEBUG
    /// One RAW decode a job made (`MacExportPreviewRawCheck`): the file, whether the request's keys name LibRaw (they are
    /// made with the request, `Request.decoder`: its stamp, its proxy's name, its source key), the decoder's own words
    /// (`DecodeReport.how`, a proxy's header), the job's purpose and the size made.
    struct RAWDecode: Sendable {
        var file: String, keyIsLibRaw: Bool, how: String, purpose: String, size: PixelSize
        /// The whole path the decode read (`MacRelinkCheck`: a relinked RAW is read at its new place).
        var path = ""
        /// The decode says LibRaw: a proxy's or the helper's own words.
        var madeByLibRaw: Bool { how.lowercased().contains("libraw") }
    }
    static let rawDecodes = Locked<[RAWDecode]>([])
    /// A check's switch (`MacExportPreviewRawCheck`): on, a decode reads Settings' decoder when it runs, as 2.4.2's did.
    nonisolated(unsafe) static var readsDecoderLate = false
    private static func noteRAWDecode(_ r: Request, how: String, size: PixelSize) {
        let purpose: String = switch r.purpose {
        case .canvas: "canvas"
        case .keep: "keep"
        case .export: "export"
        case .card: "card"
        case .fullView: "fullView"
        case .alone: "alone"
        case .region: "region"
        }
        rawDecodes.withLock { $0.append(RAWDecode(file: r.source.lastPathComponent, keyIsLibRaw: r.decoder == .libraw, how: how,
                                                  purpose: purpose, size: size, path: r.source.path)) }
    }
    #endif

    func deliverEncoded(_ job: RenderJob) -> PixelSize? {
        guard let r = request(job.id), let written = reuse.begin(job, r) else { return nil }
        exported(job.id, .written(written))
        return written.size
    }

    func openedExport(_ job: RenderJob, _ frame: DecodedFrame) { reuse.opened(job, frame: frame) }
    func endExport() { reuse.end() }
    func trimExports(keepingFiles: Bool) { reuse.trim(keepingFiles: keepingFiles) }

    /// An export whose render the page's zoom kept (`FullRender`): read back,
    /// the engine not asked. Only where the file is whole and of this request's stamp.
    func cached(_ job: RenderJob, device: MTLDevice) throws -> RenderedPixels? {
        // Not for a slide's HDR export: its second rendition needs a session, which a kept render has not. Nor for
        // any export with a map: its curve is its session's (`Request.hdrCurve`), and a kept render has none.
        guard let r = request(job.id), case .export(let order) = r.purpose, r.slideHDR == nil, !order.gainMap,
              let ask = r.fullRender,
              let reader = FullRender.Reader(ask.url, stamp: ask.stamp),
              let original = ExportRevision(r.source), original.stamp == ask.sourceStamp else { return nil }
        let started = DispatchTime.now().uptimeNanoseconds
        let pixels = try reader.pixels(device: device)
        guard original.current else { return nil }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
        log.info("an export from the kept full render: \(pixels.size.width) x \(pixels.size.height) read in \(ms, format: .fixed(precision: 0)) ms")
        onDelivery?(.proxy(frame: r.frameID, event: RawProxy.Event(url: ask.url, bytes: Int64(reader.header.fileBytes), made: false)))
        return pixels
    }

    func digital(_ job: RenderJob, device: MTLDevice) throws -> RenderedPixels? {
        guard let r = request(job.id), let geometry = r.digital, r.piece == nil, r.strip == nil else { return nil }
        let started = DispatchTime.now().uptimeNanoseconds
        // Its 场景 layers on the linear decode, by the engine node's expression (`SceneLayerHost`, RFC-052 §6.5).
        var layers: DigitalDecode.Layers?
        if let ask = r.sceneLayers {
            let planes = try SceneLayerWire.planes(for: ask, device: device)
            let host = try Self.sceneLayerHost(device)
            let toSource = MaskFrame.finished(picture: geometry, source: CGSize(width: ask.source.width, height: ask.source.height))
            layers = { buffer, w, h in try host.apply(ask, planes: planes, frameToSource: toSource, to: buffer, width: w, height: h) }
        }
        // 修复's repairs first, on the same linear frame, by the same pass as through the engine: the cut frame mapped to S
        // by the frame's whole geometry, as the 场景 layers' is.
        if var repair = r.repair {
            repair.frameToSource = MaskFrame.finished(picture: geometry, source: CGSize(width: repair.source.width, height: repair.source.height))
            let then = layers
            layers = { [log] buffer, w, h in
                let stats = RepairPass.heal(repair, into: buffer.contents().assumingMemoryBound(to: Float.self), width: w, height: h, channels: 4)
                log.info("修复 on Apple's decode: \(stats.healed) of \(repair.repairs.count) repair(s) healed into \(w) x \(h)")
                try then?(buffer, w, h)
            }
        }
        // What prints on the film, before the decode: at full size the engine's session and pool are gone by then.
        let frame = r.plate?.hasEdge == true ? r.plate!.frame : r.digitalFrame ?? job.canvas
        let plates = try r.plate.map { try self.plates(job, r, $0, frame: frame) }
        if r.plate == nil, case .canvas = r.purpose { keepPlates(r, nil) }
        let platesMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
        var pixels = try DigitalDecode.render(r.source, isRAW: r.isRAW, decode: r.decode, geometry: geometry,
                                              canvas: frame, device: device,
                                              layers: layers, lens: r.lens)
        // 水印's 底片 marks, on the picture before it goes into its gate: under the leak's light and the gate's own edge.
        // (`WatermarkRules.base` is empty without a film edge: they are 成片's then.)
        if let base = r.base, r.plate?.hasEdge == true {
            let n = WatermarkComposite.baseOnDigital(base.marks, into: UnsafeMutableRawPointer(mutating: pixels.rgba16),
                                                     width: pixels.size.width, height: pixels.size.height, bytesPerRow: pixels.rowStridePixels * 8,
                                                     placing: WatermarkComposite.basePlacing(decoded: CGSize(width: pixels.size.width, height: pixels.size.height),
                                                                                             engineCut: .default, turnsAfter: r.turnsAfter))
            log.info("水印 底片: \(n) mark(s) on Apple's decode, in its film edge")
        }
        if let ask = r.plate, let plates {
            if plateComposer == nil { plateComposer = try FilmPlate.Composer(device: device) }
            pixels = try plateComposer!.lay(pixels, under: plates, ask: ask)
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
        log.info("Apple's decode of \(r.source.lastPathComponent, privacy: .public), no film\(r.plate == nil ? "" : ", in its film's print", privacy: .public): \(pixels.size.width) x \(pixels.size.height) in \(ms, format: .fixed(precision: 0)) ms (the print \(platesMs, format: .fixed(precision: 0)))")
        return pixels
    }

    // MARK: what prints on the film with the film off (`FilmPlate`)

    private var plateComposer: FilmPlate.Composer?
    /// The page's last plates, so a white balance or a repair on a digital picture in its film edge renders no film: one
    /// slot, its page's (as `baseSource`), at the page's size only.
    private var keptPlates: (owner: UUID, key: String, plates: FilmPlate.Plates)?

    private func plates(_ job: RenderJob, _ r: Request, _ ask: FilmPlate.Ask, frame: PixelSize) throws -> FilmPlate.Plates {
        let key = ask.word + "|\(job.tier.rawValue) \(frame.width)x\(frame.height)"
        lock.lock(); let kept = keptPlates; lock.unlock()
        if let kept, kept.key == key { return kept.plates }
        guard let engine else { throw EngineError.failed("the engine has gone") }
        let made = try engine.platesOnQueue(job, ask: ask, frame: frame)
        if case .canvas = r.purpose, job.tier != .full { keepPlates(r, (key, made)) }
        return made
    }

    private func keepPlates(_ r: Request, _ made: (key: String, plates: FilmPlate.Plates)?) {
        lock.lock(); defer { lock.unlock() }
        if let made, openPages[r.frameID] != nil { keptPlates = (r.frameID, made.key, made.plates) }
        else if made == nil, keptPlates?.owner == r.frameID { keptPlates = nil }
    }

    private static let hostLock = NSLock()
    nonisolated(unsafe) private static var hosts: [ObjectIdentifier: SceneLayerHost] = [:]

    /// The 场景 layers' host kernel on `device`: one, compiled the first time it is asked for.
    static func sceneLayerHost(_ device: MTLDevice) throws -> SceneLayerHost {
        hostLock.lock(); defer { hostLock.unlock() }
        if let h = hosts[ObjectIdentifier(device)] { return h }
        let h = try SceneLayerHost(device: device)
        hosts[ObjectIdentifier(device)] = h
        return h
    }

    func sourceKey(_ job: RenderJob) -> String {
        guard let r = request(job.id) else { return "" }
        // A trim gave the shared decode back. On the next foreground edit,
        // reopen once so that the canvas can refill it; background cards do
        // not perform an uninterruptible RAW decode on the user's behalf.
        if case .canvas = r.purpose, let f = feed(for: r.frameID) {
            return r.sourceKey + "|strip-generation=\(r.sourceGeneration ?? f.source.generation)"
        }
        return r.sourceKey
    }

    /// The job's wire — and for a develop whose 底片 marks are in its source with the meter on, the meter off at Film
    /// Exposure plus its reading of the frame before the marks (`WatermarkComposite.metered`), read by its open's decode
    /// (`SpkEngine.open` asks after it), so the engine's meter never reads the mark.
    func params(_ job: RenderJob) -> [String: ParamValue] {
        guard let r = request(job.id) else { return [:] }
        guard r.base != nil, WatermarkComposite.meters(r.wire) else { return r.wire }
        lock.lock(); let reading = baseReadings[Self.meterKey(r)]; lock.unlock()
        return WatermarkComposite.metered(r.wire, reading: reading)
    }

    func sceneLayers(_ job: RenderJob) -> SceneLayerWire.Ask? {
        guard let r = request(job.id), r.digital == nil, r.piece == nil else { return nil }
        return r.sceneLayers
    }

    func hdrCurveRequest(_ job: RenderJob) -> String? {
        guard let r = request(job.id), r.digital == nil else { return nil }
        return r.hdrCurve
    }

    // MARK: a slide's HDR rendition (`HDRGain`)

    func hdrRendition(_ job: RenderJob) -> (delta: [String: ParamValue], restore: [String: ParamValue])? {
        guard let r = request(job.id), case .export = r.purpose, let slide = r.slideHDR, r.piece == nil,
              r.layers.isEmpty, r.digital == nil else { return nil }
        // Put back what the job's own wire had for each field (the stretch and its defaults otherwise).
        var restore = slide.restore
        for name in slide.delta.keys { if let own = r.wire[name] { restore[name] = own } }
        return (slide.delta, restore)
    }

    func takeHDRRendition(_ job: RenderJob, sdr: RenderedPixels, hdr: RenderedPixels) throws {
        guard let r = request(job.id), let slide = r.slideHDR else { return }
        let started = DispatchTime.now().uptimeNanoseconds
        let a = HDRGain.Pixels(rgba16: sdr.rgba16, width: sdr.size.width, height: sdr.size.height, stride: sdr.rowStridePixels)
        let b = HDRGain.Pixels(rgba16: hdr.rgba16, width: hdr.size.width, height: hdr.size.height, stride: hdr.rowStridePixels)
        let made = try HDRGain.ratioMap(sdr: a, hdr: b, rendition: slide)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
        if let made {
            log.info("a slide's HDR rendition at H \(slide.headroom, format: .fixed(precision: 2)): its map \(made.map.width) x \(made.map.height), top \(made.headroom, format: .fixed(precision: 2)), made in \(ms, format: .fixed(precision: 0)) ms")
        } else {
            log.info("a slide's HDR rendition at H \(slide.headroom, format: .fixed(precision: 2)): no pixel past a knee, no map")
        }
        lock.lock(); slideMaps[job.id] = made.map { .made(slide, $0) } ?? .noGain; lock.unlock()
    }

    func hdrRenditionFailed(_ job: RenderJob, _ message: String) {
        log.error("a slide's HDR rendition was not made, its curve stands in: \(message, privacy: .public)")
        lock.lock(); slideMaps[job.id] = .failed(message); lock.unlock()
    }

    /// A slide's export's map, once (the export round's writer takes it; nil where none was asked).
    func takeSlideMap(_ jobID: UUID) -> SlideMap? {
        lock.lock(); defer { lock.unlock() }
        return slideMaps.removeValue(forKey: jobID)
    }

    func printLayers(_ job: RenderJob) -> [[String: ParamValue]] {
        request(job.id)?.layers.map(\.rows) ?? []
    }

    /// An exposure of a double shown alone is developed in a session of its own that goes with the job: the
    /// page's open session — the double composed, its negative cached — stays the engine's `editing`.
    func leavesEditingAlone(_ job: RenderJob) -> Bool {
        guard let r = request(job.id), case .alone = r.purpose else { return false }
        return true
    }

    /// A pair on its strip: for the page's canvas, which is told where the two
    /// frames are, and for any job with a frame's own print to cut in there.
    func wantsFilmGeometry(_ job: RenderJob) -> Bool {
        // A pair's only: a double exposure is one frame in one gate, and nothing is cut in along a hole.
        guard let r = request(job.id), let piece = r.piece, !piece.adds, r.wearsFilm else { return false }
        if case .canvas = r.purpose { return true }
        return !r.layers.isEmpty
    }

    func cut(_ job: RenderJob, layer index: Int, _ layer: RenderedPixels, into base: RenderedPixels) throws {
        guard let r = request(job.id), r.layers.indices.contains(index) else {
            throw EngineError.failed("a print was made that this job did not ask for")
        }
        // The canvas is not turned after a pair's render; a frame's rectangle is of the canvas as the engine made it.
        guard r.turnsAfter == 0, layer.size == base.size else {
            throw EngineError.failed("a frame's own print cannot be cut into a canvas the host turns, or of another size")
        }
        let asked = r.layers[index]
        var rect = asked.rect
        if r.wearsFilm {
            // On its strip the canvas is the film: the frame is where the engine put its gate.
            let gates = base.filmGeometry.map(FilmGates.rects) ?? []
            guard gates.count == 2, gates.indices.contains(asked.index) else {
                throw EngineError.failed("the engine did not say where the strip's two frames are")
            }
            rect = gates[asked.index]
        }
        let written = PrintCut.cut(layer.rgba16, stride: layer.rowStridePixels,
                                   into: UnsafeMutablePointer(mutating: base.rgba16), stride: base.rowStridePixels,
                                   width: base.size.width, height: base.size.height, rect: rect)
        if let written { try carry(written, into: base) }
    }

    /// What `cut` wrote into a result's memory, made true of its texture —
    /// which is what `deliver` makes the picture of (`OutputTransformer`).
    ///
    /// **On a device and a Mac there is nothing to do, and this looks rather
    /// than assumes**: the engine hands over a linear texture over the very
    /// buffer `rgba16` points into (`engine/src/gpu/metal_gpu.cpp`,
    /// `texture`), the texture names that buffer, and a write to the one is a
    /// write to the other.
    ///
    /// **The the operating system simulator's Metal makes no linear texture over a shared
    /// buffer** (it asserts), so there the engine's texture is one of its own,
    /// filled from the result buffer by a blit: a copy, which a write to
    /// `rgba16` never reaches. A frame's own print was cut in and did not
    /// show — the scheduler's log had the layer printed, and the page had
    /// both frames in the film's print (the simulator, 2026-10-10). So where
    /// the texture is not the memory that was written, the pixels written are
    /// carried into it the way the engine filled it: one more copy of that
    /// part of the picture, for as long as the blit takes.
    private func carry(_ written: PrintCut.Written, into base: RenderedPixels) throws {
        if let buffer = base.texture.buffer, buffer.contents() + base.texture.bufferOffset == UnsafeRawPointer(base.rgba16) { return }
        let width = written.columns.count, height = written.rows.count, rowBytes = width * 8
        if copyQueue == nil { copyQueue = device.makeCommandQueue() }
        guard let copyQueue, let part = device.makeBuffer(length: rowBytes * height, options: .storageModeShared) else {
            throw EngineError.resource("no \((rowBytes * height) >> 20) MB to carry a frame's own print into the picture")
        }
        let pitch = base.rowStridePixels * 8
        let from = UnsafeRawPointer(base.rgba16) + written.rows.lowerBound * pitch + written.columns.lowerBound * 8
        for row in 0..<height { memcpy(part.contents() + row * rowBytes, from + row * pitch, rowBytes) }
        guard let commands = copyQueue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else {
            throw EngineError.failed("a frame's own print could not be carried into the picture")
        }
        blit.copy(from: part, sourceOffset: 0, sourceBytesPerRow: rowBytes, sourceBytesPerImage: rowBytes * height,
                  sourceSize: MTLSize(width: width, height: height, depth: 1), to: base.texture, destinationSlice: 0,
                  destinationLevel: 0, destinationOrigin: MTLOrigin(x: written.columns.lowerBound, y: written.rows.lowerBound, z: 0))
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        guard commands.status == .completed else {
            throw EngineError.failed("a frame's own print could not be carried into the picture: \(commands.error.map { "\($0)" } ?? "the copy did not finish")")
        }
    }

    func deliver(_ job: RenderJob, _ pixels: RenderedPixels) {
        guard let r = request(job.id) else { return }
        do {
            // The page's zoom: the render as the engine made it, on disk, and nothing more.
            if case .fullView(let ask) = r.purpose {
                let started = DispatchTime.now().uptimeNanoseconds
                // An edit while it is written stops it (it was 6 s of the zoom before vImage made the half size).
                let jobID = job.id
                let bytes = try FullRender.write(pixels.rgba16, rowStride: pixels.rowStridePixels, width: pixels.size.width,
                                                 height: pixels.size.height, stamp: ask.stamp, turnsAfter: r.turnsAfter, to: ask.url,
                                                 cancelled: { [weak engine] in engine?.isCancelled(jobID) ?? false })
                let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
                log.info("kept the full render, \(pixels.size.width) x \(pixels.size.height), \(bytes >> 20) MB in \(ms, format: .fixed(precision: 0)) ms")
                onDelivery?(.fullView(job: job.id, frame: r.frameID, ask: ask, bytes: bytes))
                return
            }
            // The zoom's part, in the engine's working space: the detail's own pass takes it to the glass (`FullDetail`).
            if case .region = r.purpose {
                lock.lock(); regions[job.id] = pixels; lock.unlock()
                return
            }
            if transformer == nil { transformer = try OutputTransformer(device: device) }
            guard let transformer, let engine else { throw EngineError.failed("the engine has gone") }
            // A page's picture is Display P3 at 16 bits; a file is in its recipe's space, at its own depth.
            var target = OutputTransformer.Target.displayP3
            var depth = OutputTransformer.Depth.sixteen
            if case .export(let order) = r.purpose {
                target = OutputTransformer.Target(order.colour)
                depth = order.format.bitDepth == 8 ? .eight : .sixteen
            }
            // A card uses an 8-bit page preview; edited exports keep their Layer 2 transform.
            if case .card = r.purpose { depth = .eight }
            let fetch: (String, String, String?) throws -> SpkEngine.OutputTransformData = { source, target, compress in
                try engine.outputTransformOnQueue(from: source, to: target, gamutCompress: compress)
            }
            // An export of an edited frame bakes the edit (design/v5 §3.5); anything else is as before.
            let made: CGImage
            if case .export(let order) = r.purpose, let edit = order.adjustments, Layer2Local.acts(edit, order.layers) {
                if layer2 == nil { layer2 = try Layer2Export(device: device) }
                guard let layer2 else { throw EngineError.failed("Layer 2's export pass could not be made") }
                // Its 成片 layers: their planes made here, on the engine's queue (the store's where the page baked them
                // already), and read at the pixel's place on this render, before the host's turns. A plane that cannot
                // be made fails the file: never the file without its layer.
                let local = try order.layers.map { l in
                    Layer2LocalPass(l, planes: try l.planesBlocking(device: device), adjustments: edit, matrix: l.matrix(turnsAfter: r.turnsAfter))
                }
                made = try layer2.image(pixels, to: target, depth: depth, adjustments: edit, local: local, fetch: fetch)
            } else {
                var onGlass = false
                if case .canvas = r.purpose { onGlass = r.turnsAfter % 4 == 0 }
                made = try transformer.image(pixels, to: target, depth: depth, onGlass: onGlass, fetch: fetch)
            }
            var image = try Self.turned(made, quarterTurns: r.turnsAfter)
            // Edit's crop: a cut of the finished picture, made last (`FinishedCut`) — and over it the photograph's 成片
            // watermarks, the last pass on the pixels (RFC-067 §4.3): into the picture's own memory where its maker
            // owns it, the cut made after (`WatermarkComposite.finished`).
            if case .export(let order) = r.purpose {
                let cut = order.printCrop.map { $0.onFinished(CGSize(width: image.width, height: image.height)) }
                let marks = WatermarkComposite.Marks(r.watermarks)
                if marks != nil || cut != nil {
                    let laid = try WatermarkComposite.finishedSaying(image, crop: cut, marks: marks)
                    image = laid.image
                    if let m = marks {
                        log.info("\(order.url.lastPathComponent, privacy: .public): \(m.placements.count) watermark\(m.placements.count == 1 ? "" : "s", privacy: .public) laid \(laid.inPlace ? "in place" : "on a copy", privacy: .public)")
                    }
                }
                // Print Layout: the finished picture — everything above — laid on its sheet as the plan says
                // (`PrintSheetComposer`); the sheet is the file. Never with a gain map (`ExportService.run`).
                if let plan = order.sheet, !PrintSheetComposer.dropsSheet {
                    let picture = PixelSize(width: image.width, height: image.height)
                    image = try PrintSheetComposer.compose(image, plan: plan)
                    log.info("\(order.url.lastPathComponent, privacy: .public): the picture, \(picture.width) x \(picture.height), laid on a \(plan.sheet.width) x \(plan.sheet.height) sheet at \(plan.ppi) PPI, at \(plan.placed.width) x \(plan.placed.height)")
                }
            }
            switch r.purpose {
            case .canvas:
                // A pair's strip: where its two frames are on the picture that follows.
                if let piece = r.piece, !piece.adds, r.wearsFilm, let said = pixels.filmGeometry {
                    let gates = FilmGates.rects(said)
                    log.debug("a pair's strip, \(pixels.size.width) x \(pixels.size.height): the engine's gates \(said, privacy: .public)")
                    if gates.count == 2 { onDelivery?(.gates(frame: r.frameID, rects: gates)) }
                }
                // Enable HDR's curve of the session that made this picture, before the picture (`Request.hdrCurve`).
                if let answer = pixels.hdrCurve { onDelivery?(.hdrCurve(frame: r.frameID, stamp: r.stamp, answer: answer)) }
                onDelivery?(.canvas(job: job.id, frame: r.frameID, image: image, stamp: r.stamp))
            case .keep:
                let picture = try Self.write(image, frameID: r.frameID, stamp: r.stamp)
                onDelivery?(.kept(job: job.id, frame: r.frameID, picture: picture))
            case .export(let order):
                // The frame's Enable HDR (`order.gainMap`): a gain map beside the unchanged picture, JPEG and HEIF
                // only, of the curve this render's own session gave (`pixels.hdrCurve`). A slide's map is the ratio
                // of its two renditions (`HDRGain`, made on the engine's queue); its session's curve stands in
                // where that rendition was not made. The map is never the export's failure: one that cannot be
                // made or written leaves today's file, and the log says why.
                let gainMap = order.gainMap ? exportMap(job, order, pixels, image: image, turns: r.turnsAfter) : nil
                let written: ExportWriter.Written
                do {
                    written = try ExportWriter.write(image, format: order.format, quality: order.quality, to: order.url,
                                                     metadataFrom: order.metadataFrom, gainMap: gainMap, layout: order.hdrLayout,
                                                     ppi: order.ppi, jpegByteLimit: order.jpegByteLimit)
                } catch where gainMap != nil && order.jpegByteLimit == nil {
                    log.error("the file with its gain map was not written (\(String(describing: error), privacy: .public)); written again without it")
                    written = try ExportWriter.write(image, format: order.format, quality: order.quality, to: order.url,
                                                     metadataFrom: order.metadataFrom, ppi: order.ppi)
                }
                if gainMap != nil {
                    Log.note(.export, "written with a gain map", ["hdr": written.hdr ?? "dropped", "write_s": (written.seconds * 100).rounded() / 100,
                                                                  "phases": written.phases, "picture": "\(image.bitsPerComponent)/\(image.bitsPerPixel) bpc/bpp, info \(image.bitmapInfo.rawValue), \((image.colorSpace?.name as String?) ?? "?")"])
                }
                #if DEBUG
                if let gainMap, written.hdr != nil { HDRGainMap.exportWitness?(written.url, gainMap) }
                #endif
                let layered = order.layers.map { ", \($0.layers.count) finished-stage mask layer\($0.layers.count == 1 ? "" : "s")" } ?? ""
                let edited = (order.adjustments.map { $0.isActive ? ", edited after the print (" + $0.changedTools.map(\.rawValue).joined(separator: ", ") + ")" : "" } ?? "") + layered
                let hdr = written.hdr.map { ", HDR " + $0 } ?? ""
                log.info("exported \(order.url.lastPathComponent, privacy: .public): \(written.size.width) x \(written.size.height), \(order.format.rawValue, privacy: .public) \(order.format.bitDepth)-bit in \(order.colour.engineName, privacy: .public)\(edited, privacy: .public)\(hdr, privacy: .public), \(Double(written.bytes) / 1_048_576, format: .fixed(precision: 1)) MB, written in \(written.seconds, format: .fixed(precision: 2)) s")
                if !engine.isCancelled(job.id) { reuse.keep(job, written: written) }
                exported(job.id, .written(written))
            case .card:
                // Kept for the service to take when the job has ended (`takeCard`), as an export's file is.
                let made = try Self.card(image, size: StockPreviewSize.cover(PixelSize(width: image.width, height: image.height)))
                lock.lock(); cards[job.id] = made; lock.unlock()
            case .fullView, .region:
                break                                        // kept above, before any picture is made
            case .alone:
                // One exposure alone, at the page's size: kept for the page to take (`EngineRouter.takeAlone`).
                lock.lock(); cards[job.id] = image; lock.unlock()
            }
        } catch {
            // Stopped by an edit (the zoom's write): nothing to say, the job ends as cancelled.
            if let e = error as? EngineError, e == .cancelled { return }
            let message: String
            if let e = error as? EngineError, case .failed(let m) = e { message = m }
            else if let e = error as? EngineError, case .resource(let m) = e { message = m }
            else { message = "\(error)" }
            log.error("the picture of \(job.kind.rawValue, privacy: .public) could not be made: \(message, privacy: .public)")
            if case .export = r.purpose {
                // The page's own words; the engine's and the encoder's are in the log.
                exported(job.id, .failed((error as? ExportWriter.Failure)?.text ?? "The picture could not be made into a file"))
            }
            onDelivery?(.failed(job: job.id, frame: r.frameID, message: message))
        }
    }

    // MARK: an export's gain map

    /// The map an export of a frame with Enable HDR on carries (`ExportOrder.gainMap`): a slide's ratio of two
    /// renditions where it was made, else the curve of this render's session over the finished picture. Nil, and
    /// said, where there is none to make; never a throw (the file is written either way).
    private func exportMap(_ job: RenderJob, _ order: ExportOrder, _ pixels: RenderedPixels, image: CGImage, turns: Int) -> HDRGainMap.Attachment? {
        let started = DispatchTime.now().uptimeNanoseconds
        let name = order.url.lastPathComponent
        var made: HDRGainMap.Attachment?, whose = ""
        switch takeSlideMap(job.id) {
        case .made(let rendition, let ratio)?:
            do {
                made = try Self.follow(ratio, turns: turns, crop: order.printCrop, picture: image)
                whose = "the slide's own HDR rendition at H " + String(format: "%.2f", rendition.headroom)
            } catch {
                log.error("\(name, privacy: .public): a slide's map could not follow its picture (\(String(describing: error), privacy: .public)); its curve stands in")
            }
        case .noGain?:
            log.info("\(name, privacy: .public): HDR on, no gain map: the slide has no pixel past a knee")
            return nil
        default: break
        }
        if made == nil {
            switch pixels.hdrCurve {
            case .curve(let curve)?:
                do {
                    made = try HDRGainMap.exportAttachment(for: image, format: order.format, curve: curve)
                    whose = curve.curve.name
                } catch {
                    log.error("\(name, privacy: .public): export gain map not made, the file is written without it: \(String(describing: error), privacy: .public)")
                }
            case .refused(let why)?:
                log.info("\(name, privacy: .public): HDR on, no gain map: the engine gave no curve (\(why, privacy: .public))")
            case nil:
                log.error("\(name, privacy: .public): HDR on, no gain map: the render carried no curve")
            }
        }
        // 水印: the map held to no boost under the marks, in proportion to their cover (RFC-067 §4.3): a white mark is
        // SDR white in the file, as on the canvas. The marks are on `image` already, which the map is of.
        if var held = made, let marks = request(job.id).flatMap({ WatermarkComposite.Marks($0.watermarks) }) {
            WatermarkComposite.unboost(&held.map.codes, width: held.map.width, height: held.map.height, subsample: held.map.subsample,
                                       marks: marks, placing: .whole(CGSize(width: image.width, height: image.height)))
            made = held
        }
        if let made {
            let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
            log.info("\(name, privacy: .public): export gain map \(made.map.width) x \(made.map.height), headroom \(made.headroom, format: .fixed(precision: 2)), \(whose, privacy: .public), layout \(order.hdrLayout.rawValue, privacy: .public), made in \(ms, format: .fixed(precision: 0)) ms")
            Log.note(.export, "gain map", ["size": "\(made.map.width)x\(made.map.height)", "headroom": (made.headroom * 1000).rounded() / 1000,
                                          "of": whose, "layout": order.hdrLayout.rawValue, "ms": Int(ms),
                                          "strips": HDRRendition.lastTimes])
        }
        return made
    }

    /// A slide's ratio map, made at the render's size and orientation, turned and cut as its picture was.
    private static func follow(_ a: HDRGainMap.Attachment, turns: Int, crop: Geometry?, picture: CGImage) throws -> HDRGainMap.Attachment {
        var map = try HDRGain.turned(a.map, quarterTurns: turns)
        if let crop {
            guard let whole = HDRGain.image(of: map),
                  let cut = HDRGain.map(of: try FinishedCut.image(whole, by: crop.onFinished(CGSize(width: map.width, height: map.height)))) else {
                throw HDRGainMap.Failure.gpu("the map could not be cut as its picture was")
            }
            map = cut
        }
        guard map.width == picture.width, map.height == picture.height else {
            throw HDRGainMap.Failure.gpu("the map is \(map.width) x \(map.height), its picture \(picture.width) x \(picture.height)")
        }
        return HDRGainMap.Attachment(map: map, headroom: a.headroom)
    }

    // MARK: a card

    /// The live tier's 800 px made the card's size, in the same space and
    /// depth: a display's scaling of the render, as the page draws its own
    /// develop smaller than it is — the render itself is untouched. Any thread.
    static func card(_ image: CGImage, size: PixelSize) throws -> CGImage {
        guard size.width < image.width || size.height < image.height else { return image }
        let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.displayP3)!
        guard let context = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw EngineError.resource("no room to make a card")
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        guard let made = context.makeImage() else { throw EngineError.failed("the card could not be made") }
        return made
    }

    // MARK: the host's turn

    /// The picture turned by whole quarter turns, clockwise. Its pixels are
    /// moved as they are (four channels, 16 bits each or 8); nothing is
    /// resampled and nothing goes through a colour space. Any thread.
    static func turned(_ image: CGImage, quarterTurns: Int) throws -> CGImage {
        let k = ((quarterTurns % 4) + 4) % 4
        guard k != 0 else { return image }
        let bits = image.bitsPerComponent
        guard bits == 16 || bits == 8, image.bitsPerPixel == bits * 4, let space = image.colorSpace,
              let data = image.dataProvider?.data, let pixels = CFDataGetBytePtr(data) else {
            throw EngineError.failed("the film could not be turned: not the picture the output transform makes")
        }
        let w = image.width, h = image.height
        let ow = k % 2 == 0 ? w : h, oh = k % 2 == 0 ? h : w
        let rowBytes = ow * bits / 2
        guard let out = malloc(rowBytes * oh) else { throw EngineError.resource("no \((rowBytes * oh) >> 20) MB to turn the film in") }
        var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: pixels), height: vImagePixelCount(h),
                                   width: vImagePixelCount(w), rowBytes: image.bytesPerRow)
        var turned = vImage_Buffer(data: out, height: vImagePixelCount(oh), width: vImagePixelCount(ow), rowBytes: rowBytes)
        // vImage counts quarter turns anticlockwise.
        let rc = bits == 16
            ? vImageRotate90_ARGB16U(&source, &turned, UInt8((4 - k) % 4), [0, 0, 0, 0] as [UInt16], vImage_Flags(kvImageNoFlags))
            : vImageRotate90_ARGB8888(&source, &turned, UInt8((4 - k) % 4), [0, 0, 0, 0] as [UInt8], vImage_Flags(kvImageNoFlags))
        guard rc == kvImageNoError,
              let provider = CGDataProvider(dataInfo: nil, data: out, size: rowBytes * oh,
                                            releaseData: { _, data, _ in free(UnsafeMutableRawPointer(mutating: data)) }) else {
            free(out)
            throw EngineError.failed("the film could not be turned (\(rc))")
        }
        guard let made = CGImage(width: ow, height: oh, bitsPerComponent: bits, bitsPerPixel: bits * 4, bytesPerRow: rowBytes,
                                 space: space, bitmapInfo: image.bitmapInfo, provider: provider, decode: nil,
                                 shouldInterpolate: true, intent: .defaultIntent) else {
            throw EngineError.failed("the turned film could not be made a picture")
        }
        // 水印 may draw into it where it lies (`WatermarkComposite`): the turn's buffer is this picture's alone.
        PictureMemory.owns(made, bytes: out)
        return made
    }

    // MARK: keeping a develop

    /// A develop as a file beside the preview copies: HEIF where this system
    /// writes it, JPEG where it does not. The picture is Display P3 and its
    /// profile travels in the file. Any thread.
    ///
    /// Into the previews of the library the frame was carried from, while that
    /// library is there (`LibraryPreviews`, the Mac's catalogs and sessions,
    /// 2026-11-05); else, and wherever that write fails (a disk gone in the
    /// middle), the app's `Previews`, as before. The same pixels and the same
    /// stamp either way: where it lies is not part of the picture. Which
    /// folder, and making it, are `LibraryPreviews.write`'s (held to its rules
    /// by `tools/storage_selftest.swift`): a library's folder is never made
    /// where the library is not.
    static func write(_ image: CGImage, frameID: UUID, stamp: String) throws -> DevelopedPicture {
        let kept = LibraryPreviews.write(for: frameID, fallback: ImportService.previews) { folder -> DevelopedPicture? in
            for (type, ext) in [(UTType.heic, "heic"), (UTType.jpeg, "jpg")] {
                let url = ImportService.developedURL(frameID: frameID, stamp: stamp, fileExtension: ext, in: folder)
                guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else { continue }
                CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
                if CGImageDestinationFinalize(dest) {
                    return DevelopedPicture(picture: .file(url), size: PixelSize(width: image.width, height: image.height), stamp: stamp)
                }
                try? FileManager.default.removeItem(at: url)
            }
            return nil
        }
        guard let kept else { throw EngineError.failed("the developed picture could not be written") }
        return kept
    }
}
#endif
