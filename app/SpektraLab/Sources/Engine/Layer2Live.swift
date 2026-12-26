//  Layer2Live.swift — the develop page's Layer 2: its picture with the edit, as a finger moves.
//
//  design/v5 §3.1: Light, Curve and Colour move live on the last render, at the
//  display's rate, with no job. One of these per page (`OpenFrameSession.layer2`):
//  the session hands it the page's picture and the edit as each lands, the
//  canvas says how large it draws (`display(maxPixel:)`) and draws `shown`.
//
//  - **One pass at a time, the latest wins.** A change while a pass is out
//    marks it again; when the pass lands the newest edit is run. Nothing
//    queues behind a finger, and nothing is asked of the scheduler: this is
//    not the engine.
//  - **The pass runs at the size the canvas draws**, the size `FramePicture`
//    decodes for the same place (the screen's pixels, in steps of 64, never
//    past the picture's own): about 1.1 MP at fit on a 6.1" host, and the
//    preview's own pixels zoomed in. The picture is drawn into the pass's
//    buffer once per picture and size (`Layer2Renderer.source`).
//  - **The histogram is of the picture as shown**, after the pass, taken from
//    a small copy of the picture (640 px) whenever the Curve tool asks
//    (`wantsHistogram`): about 0.3 MP, a few hundred samples a bin.
//  - **A neutral layer runs nothing**: the canvas shows the develop as before,
//    and `shown` is let go.
//  - **成片 layers** (PRD-E, RFC-052 §7): the session hands them beside the edit (`show(layers:)`, from
//    `AppServices.finishedLayers`); the pass then runs the local variant (`Layer2Local`) on the page's picture and on
//    the histogram's copy, both the finished canvas, so both read the layers' one matrix. Their planes are baked on the
//    pass's own queue before the pass (`FinishedLayers.planesBlocking`, kept by key in `MaskBaker`'s store): a pass
//    never runs with a plane missing, and until it lands the page keeps the picture it last showed, as it does while
//    any pass is out. A layer that cannot be baked is logged and draws nothing new.
//
//  - **水印's 成片 marks** (PRD-8, RFC-067 §4.3): the session hands them beside the layers (`show(marks:)`, the
//    photograph's `WatermarkComposite.Laid`); each pass's picture then carries them, drawn into the pass's own buffer
//    after Layer 2, through Edit's crop's map (`WatermarkComposite.onPage`), so the view's cut puts them where the
//    export does. A frame whose layer is neutral but which carries marks runs the pass for them (a neutral pass is
//    the develop, held to 16 bits). The histogram is the picture's **without** the 成片 marks: it
//    counts the photograph, not the signature over it. **A 底片 mark is counted**: it is in the developed picture
//    the pass reads (laid into the source before the film, `WatermarkBase.swift`), as a 场景 layer's light is, and
//    nothing here could take it out — the histogram is of the photograph the film made, mark and all
//    (`WatermarkRules.developsMarks`). While a watermark's row is picked the canvas draws them itself, and they come
//    here as nil.
//
//  The snapshot harness draws a page still: `renderedNow` makes the picture on
//  the spot, on the calling thread, for a page that must be complete when it
//  is captured.

import CoreGraphics
import Foundation
import Observation
import UIKit
import os

@MainActor
@Observable
final class Layer2Live {
    /// The page's picture with the edit, at the size the canvas asked for. Nil
    /// until the first pass lands, and while the layer is neutral.
    private(set) var shown: CGImage?
    // A drag can still show its previous pass. A pinned reference must never keep
    // that pass (or a failed refresh) as the finished edit.
    @ObservationIgnored private var finished = false
    var finishedImage: CGImage? { finished && preview.held == nil ? shown : nil }
    /// The edit `shown` was made with (what `--edit-refresh-check` holds the canvas to).
    @ObservationIgnored private(set) var shownAdjustments: Adjustments?
    /// The histogram of the picture as shown (`wantsHistogram`).
    private(set) var histogram: Layer2Histogram?
    /// The last pass, measured (the GPU's time, and from the ask to the picture).
    private(set) var lastPass: Layer2Timing?
    /// The last histogram's GPU time, in milliseconds.
    private(set) var lastHistogramMilliseconds: Double?
    /// Set by the Curve tool while it is shown: the histogram is kept up with the edit.
    var wantsHistogram = false {
        didSet { if wantsHistogram != oldValue { if wantsHistogram { schedule() } else { histogram = nil } } }
    }
    /// Who asks for the histogram : the Curve tool,
    /// and a wide window's histogram panel (`HistogramPanel`), which can both be on the page at once —
    /// a tool closing must not take the histogram from the panel. `wantsHistogram` is their union.
    @ObservationIgnored private var histogramHolders: Set<String> = []
    func holdHistogram(_ holder: String) {
        histogramHolders.insert(holder)
        wantsHistogram = true
    }
    func releaseHistogram(_ holder: String) {
        histogramHolders.remove(holder)
        wantsHistogram = !histogramHolders.isEmpty
    }

    /// The picture the pass reads: the page's develop. Nil where there is none
    /// it can adjust as the page shows it (`picture(for:)`).
    private(set) var picture: PictureRef?
    @ObservationIgnored private(set) var adjustments = Adjustments()
    /// The edit's 成片 layers, with the finished canvas's matrix: nil, today's pass.
    @ObservationIgnored private(set) var layers: FinishedLayers?
    /// The photograph's 成片 watermarks, drawn over each pass (`show(marks:)`): nil, none.
    @ObservationIgnored private(set) var marks: WatermarkComposite.Laid?
    /// A canvas draws the pass's picture now.
    var wantsPicture: Bool { displayPixel != nil }
    /// Whether the pass draws anything: the edit's controls, a layer of it (`Layer2Local.acts`), or its watermarks.
    var isActive: Bool { Layer2Local.acts(adjustments, layers) || marks != nil }
    @ObservationIgnored private var displayPixel: Int?
    @ObservationIgnored private var displaySizes = Layer2DisplaySizes()
    @ObservationIgnored private var inFlight = false
    @ObservationIgnored private var again = false
    @ObservationIgnored private let work = Layer2Work()
    @ObservationIgnored private var still: (key: String, image: CGImage)?
    @ObservationIgnored nonisolated(unsafe) private var warning: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var reclaiming: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var short: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var luts: NSObjectProtocol?
    @ObservationIgnored private let log = Logger(subsystem: "com.spektralab.mac", category: "layer2")

    init() {
        // A memory warning: the pass's copies of the picture go, and are drawn again at the next pass.
        warning = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                                         object: nil, queue: .main) { [weak work] _ in work?.drop() }
        // And when a job someone waits on cannot fit (`RenderQueue.reclaim`).
        reclaiming = NotificationCenter.default.addObserver(forName: .spkReclaim, object: nil, queue: .main) { [weak work] _ in work?.drop() }
        // And on the scheduler's word for memory pressure (`MemoryRelease`): the operating system's dispatch source
        // reaches it on any Mac, where UIKit's warning may never come (DIAG-2026-11-13).
        short = NotificationCenter.default.addObserver(forName: .spkMemoryWarning, object: nil, queue: .main) { [weak work] _ in
            work?.drop()
            LUTTableCache.shared.drop()
            MainActor.assumeIsolated { MemoryRelease.tally("layer2") }
        }
        // The managed LUTs changed (one imported again, removed, given another encoding): the same edit is another
        // picture, so the pass runs again (`LUTLibrary.changed`).
        luts = NotificationCenter.default.addObserver(forName: LUTLibrary.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.redraw() }
        }
    }

    /// The same edit drawn again: what it draws may have changed outside it (a LUT's asset).
    func redraw() {
        guard adjustments.lut != nil else { return }
        still = nil
        schedule()
    }

    deinit {
        if let luts { NotificationCenter.default.removeObserver(luts) }
        if let warning { NotificationCenter.default.removeObserver(warning) }
        if let reclaiming { NotificationCenter.default.removeObserver(reclaiming) }
        if let short { NotificationCenter.default.removeObserver(short) }
    }

    /// The picture Layer 2 adjusts on the page: the page's own develop, or the
    /// frame's kept one; a frame with none — its camera's preview, a drawing —
    /// only where the page shows that picture as it is (no crop, no film, no
    /// date drawn over it). Nil where the page draws something else.
    static func picture(for frame: LibraryFrame?, developed: DevelopedPicture?, edit: FrameEdit) -> PictureRef? {
        guard let frame else { return nil }
        if let made = developed ?? frame.shownDevelop { return made.picture }   // never a develop whose file is gone
        // A pair's or a double exposure's own picture is its guide, not a develop: nothing to adjust.
        guard !frame.isComposite, edit.geometry.isIdentity, !edit.filmEdge.effective, !edit.dateBack.active else { return nil }
        return frame.picture
    }

    // MARK: what the page tells it

    func show(picture next: PictureRef?) {
        guard next != picture else { return }
        picture = next
        schedule()
    }

    @ObservationIgnored private var current = Adjustments()
    @ObservationIgnored private var preview = AdjustmentPreview()
    @ObservationIgnored private var previewGeneration = 0

    func hold(_ tool: AdjustTool, down: Bool) {
        let previous = preview.held
        if down { preview.begin(tool) } else { preview.end(tool) }
        // An unchanged pass has no replacement scheduled. Keep its in-flight result.
        guard previous != preview.held, preview.draw(current) != adjustments else { return }
        previewGeneration &+= 1
        show(adjustments: current)
    }

    func show(adjustments value: Adjustments) {
        current = value
        let next = preview.draw(value)
        guard next != adjustments else { return }
        let was = isActive
        adjustments = next
        if !isActive {
            // Nothing to draw: the picture and the pass's copy of the page's picture go.
            shown = nil; shownAdjustments = nil
            if was { work.dropDisplay() }
        }
        schedule()
    }

    /// The edit's 成片 layers (`AppServices.finishedLayers`): a delta, an opacity or an eye re-runs the pass only; a new
    /// mask is a new plane key, baked before the pass that reads it.
    func show(layers next: FinishedLayers?) {
        guard next != layers else { return }
        let was = isActive
        layers = next
        if !isActive {
            shown = nil; shownAdjustments = nil
            if was { work.dropDisplay() }
        }
        schedule()
    }

    /// The photograph's 成片 watermarks (`OpenFrameSession.shownMarks`): a move, a size or an opacity is another pass —
    /// the mark's box drawn again over the layer, no develop.
    func show(marks next: WatermarkComposite.Laid?) {
        guard next != marks else { return }
        let was = isActive
        marks = next
        if !isActive {
            shown = nil; shownAdjustments = nil
            if was { work.dropDisplay() }
        }
        schedule()
    }

    /// `holder` draws the live picture at this long edge (nil: it no longer draws it). Each picture that draws it holds
    /// its own size, and the pass is made at the largest held (`Layer2DisplaySizes`, issue #123): one picture going
    /// never stops the pass for another still on screen.
    func display(_ holder: String, maxPixel: Int?) {
        displaySizes.set(holder, maxPixel: maxPixel)
        let now = displaySizes.maxPixel
        guard now != displayPixel else { return }
        displayPixel = now
        schedule()
    }

    /// An in-app check's size, pinned: it wins over the pictures' until the check lets it go (nil), so a check that
    /// waits for a pass at exactly this width gets one (`MacMasksCheck`, `MacFinishedLayersCheck`).
    func display(maxPixel: Int?) {
        displaySizes.pin(maxPixel)
        let now = displaySizes.maxPixel
        guard now != displayPixel else { return }
        displayPixel = now
        schedule()
    }

    /// The page has closed: everything the pass held goes.
    func close() {
        previewGeneration &+= 1
        preview = AdjustmentPreview()
        adjustments = current
        shown = nil; shownAdjustments = nil
        histogram = nil
        picture = nil
        displayPixel = nil
        displaySizes.removeAll()
        histogramHolders = []
        wantsHistogram = false
        still = nil
        work.drop()
    }

    // MARK: the pass

    private func schedule() {
        finished = false
        guard picture != nil else { return }
        let wantsImage = isActive && displayPixel != nil
        guard wantsImage || wantsHistogram else { return }
        if inFlight { again = true; return }
        inFlight = true
        let ask = Layer2Work.Ask(picture: picture!, displayPixel: displayPixel, adjustments: adjustments, layers: layers,
                                 wantsImage: wantsImage, wantsHistogram: wantsHistogram, marks: marks)
        let generation = previewGeneration
        work.run(ask) { [weak self] answer in
            Task { @MainActor in self?.landed(ask, answer, generation: generation) }
        }
    }

    private func landed(_ ask: Layer2Work.Ask, _ answer: Layer2Work.Answer, generation: Int) {
        #if DEBUG && SPK_ENGINE
        TransitionMarks.mark("layer2.landed")
        #endif
        inFlight = false
        // Only what is still of the page's picture and its layer: a pass for an
        // edit since put back to zero is not drawn.
        if ask.picture == picture, generation == previewGeneration {
            if let image = answer.image, isActive {
                shown = image
                shownAdjustments = ask.adjustments
                finished = !again && displayPixel != nil && ask.adjustments == adjustments
                    && ask.layers == layers && ask.marks == marks
            }
            if let h = answer.histogram, wantsHistogram { histogram = h }
        }
        if let t = answer.timing {
            lastPass = t
            log.debug("layer 2: a pass at \(t.width) x \(t.height), \(t.gpuMilliseconds, format: .fixed(precision: 2)) ms on the GPU, \(t.wallMilliseconds, format: .fixed(precision: 2)) ms in all")
        }
        if let ms = answer.histogramMilliseconds { lastHistogramMilliseconds = ms }
        if let failure = answer.failure { log.error("layer 2: \(failure, privacy: .public)") }
        if again { again = false; schedule() }
    }

    /// The picture as the canvas would show it, made now on this thread: for a
    /// page drawn still (the snapshot harness). Kept for the same picture, size
    /// and layer, so a page drawn twice is not made twice.
    func renderedNow(maxPixel: Int) -> CGImage? {
        guard let picture, isActive, let renderer = Layer2Renderer.shared else { return nil }
        let key = "\(picture)|\(maxPixel)|\(adjustments.key)|\(layers?.key ?? "")|\(marks?.key() ?? "")|\(LUTRegistry.shared.word(adjustments.lut) ?? "")"
        if let still, still.key == key { return still.image }
        // No layer's plane, no picture: never the picture without its layer.
        guard let image = Layer2Work.image(of: picture, maxPixel: maxPixel),
              let source = try? renderer.source(image, maxPixel: maxPixel),
              let local = Result(catching: { try Layer2Work.local(layers, adjustments, renderer) }).succeeded,
              let (pass, _) = try? renderer.image(source, adjustments, local: local) else { return nil }
        let made = WatermarkComposite.onPage(pass, laid: marks)
        still = (key, made)
        return made
    }
}

/// The pass's side: its copies of the picture, on a queue of its own. Only
/// ever touched there.
final class Layer2Work: @unchecked Sendable {
    struct Ask: Sendable {
        var picture: PictureRef
        var displayPixel: Int?
        var adjustments: Adjustments
        var layers: FinishedLayers?
        var wantsImage: Bool
        var wantsHistogram: Bool
        /// The 成片 watermarks over the pass's picture (not the histogram's).
        var marks: WatermarkComposite.Laid? = nil
    }
    struct Answer: @unchecked Sendable {
        var image: CGImage?
        var timing: Layer2Timing?
        var histogram: Layer2Histogram?
        var histogramMilliseconds: Double?
        var failure: String?
    }

    /// The histogram's copy of the picture: small, so a histogram costs nothing.
    static let histogramPixel = 640

    private let queue = DispatchQueue(label: "com.spektralab.layer2", qos: .userInteractive)
    private let pool = Layer2Pool()
    private var display: (key: String, source: Layer2Source)?
    private var small: (key: String, source: Layer2Source)?

    func run(_ ask: Ask, done: @escaping @Sendable (Answer) -> Void) {
        queue.async { [self] in
            var answer = Answer()
            autoreleasepool {
                guard let renderer = Layer2Renderer.shared else { answer.failure = "no Metal device"; return }
                do {
                    // The 成片 layers' planes, here on the pass's queue: one set for the picture and the histogram.
                    let local = try Self.local(ask.layers, ask.adjustments, renderer)
                    if ask.wantsImage, let px = ask.displayPixel {
                        let source = try self.source(ask.picture, px, &display, renderer)
                        let (image, timing) = try renderer.image(source, ask.adjustments, local: local, pool: pool)
                        // 水印 over the pass, in its own buffer (RFC-067 §4.3: after Layer 2), noted for its HDR.
                        answer.image = WatermarkComposite.onPage(image, laid: ask.marks)
                        answer.timing = timing
                    }
                    if ask.wantsHistogram {
                        let source = try self.source(ask.picture, Self.histogramPixel, &small, renderer)
                        let (h, ms) = try renderer.histogram(source, ask.adjustments, local: local)
                        answer.histogram = h
                        answer.histogramMilliseconds = ms
                    }
                } catch {
                    answer.failure = "\(error)"
                }
            }
            done(answer)
        }
    }

    /// The layers as the page's surfaces read them (the finished canvas: their own matrix), their planes baked on the
    /// calling thread — the pass's queue, or a still page's (`renderedNow`). Nil without layers: today's kernels.
    static func local(_ layers: FinishedLayers?, _ a: Adjustments, _ renderer: Layer2Renderer) throws -> Layer2LocalPass? {
        guard let layers else { return nil }
        return Layer2LocalPass(layers, planes: try layers.planesBlocking(device: renderer.device), adjustments: a, matrix: layers.toSource)
    }

    /// The display's copy of the picture and its buffers go; the histogram's small copy stays.
    func dropDisplay() {
        queue.async { [self] in
            display = nil
            pool.drain()
        }
    }

    /// Everything held goes (on the pass's queue, after any pass under way).
    func drop() {
        queue.async { [self] in
            display = nil
            small = nil
            pool.drain()
        }
    }

    private func source(_ picture: PictureRef, _ maxPixel: Int, _ slot: inout (key: String, source: Layer2Source)?,
                        _ renderer: Layer2Renderer) throws -> Layer2Source {
        let key = "\(picture)@\(maxPixel)"
        if let slot, slot.key == key { return slot.source }
        slot = nil
        guard let image = Self.image(of: picture, maxPixel: maxPixel) else {
            throw Layer2Renderer.Failure.picture("the page's picture could not be read for Layer 2")
        }
        let made = try renderer.source(image, maxPixel: maxPixel)
        slot = (key, made)
        return made
    }

    /// A picture as an upright `CGImage`: a develop held in memory as it is,
    /// a file decoded at the size asked (`ThumbnailStore`, whose decode the
    /// page's own picture shares). Any thread.
    static func image(of picture: PictureRef, maxPixel: Int) -> CGImage? {
        switch picture {
        case .rendered(let id): RenderedPictures.shared.image(id)?.cgImage
        case .file, .sample: ThumbnailStore.shared.load(picture, maxPixel: maxPixel)?.cgImage
        }
    }
}

extension Result {
    /// The success, or nil: a `try?` that keeps an optional success (no layers) apart from a failure (no plane).
    var succeeded: Success? { if case .success(let v) = self { return v } else { return nil } }
}
