//  BrowserViewerSplit.swift — the viewer beside the browser (Capture One's, 2026-10-24).
//
//  The owner: "an optional split of large preview and the library view". With the viewer shown
//  (the header's switch, ⌥⌘V) the chosen picture is drawn large at the left of the grid, and the grid
//  is a browser of `MacLibraryBrowser.browserWidth` beside it; under the picture, Capture One's line:
//  the exposure, the file's name, the rating and the colour label. A picture opened in Develop is drawn
//  as its frame (its develop), any other by its file's embedded preview — as the grid's cells are.
//  A double click opens it in Develop, as a cell's does.

import SwiftUI

struct BrowserViewerSplit: View {
    /// The picture the keys move from (`MacLibraryBrowser.primary`); nil when nothing is chosen.
    let image: MacImage?
    let open: (MacImage) -> Void
    /// How many pictures are chosen: the strip under the picture says so above one (`MacInfoStrip`).
    var chosen = 1
    /// The Export page's viewer (2.5.0, docs/rfc/2026-11-22-libraw-export-preview.md): a frame whose develop failed says so
    /// over its picture with this Try Again, and a frame Develop is developing again wears the develop ring, so the
    /// picture under either is never taken for the one the export writes. Nil: the library's viewer, as it was.
    var retry: ((LibraryFrame.ID) -> Void)? = nil
    var proofTarget: CanvasGamut? = nil
    @State private var showsDifference = false
    @State private var showsGamut = false
    #if SPK_ENGINE
    @Environment(\.locale) private var locale
    @State private var gamutArea: ExportGamutWarning.Area?
    #endif

    private var comparison: CanvasGamut? {
        guard let target = proofTarget, target != .proPhoto, let image, !image.isOffline,
              let id = image.develop?.frameID, let frame = library.frame(id),
              !MacShownFrame.of(frame, model: model, pending: true).edit.hdr else { return nil }
        return target
    }

    @Environment(FrameCatalog.self) private var library
    @Environment(AppServices.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                let pad = MacMetric.pt(12)
                let box = CGSize(width: max(geo.size.width - pad * 2, 1), height: max(geo.size.height - pad * 2, 1))
                ZStack {
                    if let image {
                        picture(image, in: box)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { open(image) }
                    } else {
                        Text(L("No image selected")).font(MacMetric.font(13)).foregroundStyle(Theme.dim)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .overlay(alignment: .top) {
                    if image?.isOffline == true {
                        Label(L("Not connected"), systemImage: "externaldrive.badge.xmark")
                            .font(MacMetric.font(12, .medium)).foregroundStyle(Theme.text)
                            .padding(.horizontal, MacMetric.pt(8)).frame(height: MacMetric.pt(22))
                            .background(Theme.card, in: RoundedRectangle(cornerRadius: MacMetric.pt(5), style: .continuous))
                            .padding(.top, pad)
                    }
                }
            }
            #if SPK_ENGINE
            .onPreferenceChange(ExportGamutWarning.AreaPreference.self) { gamutArea = $0 }
            #endif
            HStack(spacing: 0) {
                MacInfoStrip(image: image.map(MacInfoStrip.Item.init), chosen: chosen, status: image.flatMap(statusLine))
                if comparison != nil {
                    #if SPK_ENGINE
                    if let id = image?.develop?.frameID, let kept = library.frame(id) {
                        let shown = MacShownFrame.of(kept, model: model, pending: true)
                        // Keep the readout outside the photograph, including when the bottom edge clips.
                        if showsGamut, let gamutArea, gamutArea.key.frame == shown, gamutArea.key.target == comparison {
                            Text(verbatim: GamutWarningMap.areaLabel(gamutArea.fraction, locale: locale))
                                .font(MacMetric.font(12, .semibold)).monospacedDigit().fixedSize()
                                .foregroundStyle(Theme.text)
                                .accessibilityIdentifier("mac.export.gamutArea")
                                .padding(.trailing, MacMetric.pt(6))
                        }
                        ExportGamutButton(frame: shown,
                                          showsGamut: $showsGamut, showsDifference: $showsDifference)
                    }
                    #endif
                    Button { showsGamut = false; showsDifference.toggle() } label: {
                        Text(verbatim: "ΔE00")
                            .font(MacMetric.font(12, .semibold)).monospacedDigit()
                            .foregroundStyle(showsDifference ? Theme.onSelection : Theme.secondaryText)
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(showsDifference ? Theme.selection : Theme.card, in: Capsule())
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, MacMetric.pt(6))
                    .help(L("Preview colour differences"))
                    .accessibilityLabel(L("Preview colour differences"))
                    .accessibilityAddTraits(showsDifference ? .isSelected : [])
                    .accessibilityIdentifier("mac.export.proofDifference")
                }
            }
        }
        .background(Theme.background)
    }

    @ViewBuilder private func picture(_ image: MacImage, in box: CGSize) -> some View {
        if let id = image.develop?.frameID, let kept = library.frame(id) {
            let frame = MacShownFrame.of(kept, model: model, pending: retry != nil)
            let a = MacShownFrame.aspect(frame)
            let fit = box.width / box.height > a ? CGSize(width: box.height * a, height: box.height)
                                                 : CGSize(width: box.width, height: box.width / a)
            FrameView(frame: frame, pointSize: max(fit.width, fit.height), contentMode: .fit, live: MacShownFrame.live(kept, model: model))
                .frame(width: fit.width, height: fit.height)
                #if DEBUG
                .background { GeometryReader { g in Color.clear.onChange(of: g.frame(in: .global), initial: true) { _, r in MacShownFrame.viewerRect = r } } }
                #endif
                .overlay {
                    #if SPK_ENGINE
                    if showsGamut, let target = comparison {
                        ExportGamutWarning(frame: frame, target: target)
                    }
                    #endif
                    if showsDifference, let proofTarget = comparison {
                        ExportProofMap(frame: frame, live: MacShownFrame.live(kept, model: model), fit: fit, target: proofTarget)
                    }
                }
                .overlay { MacDevelopVeil(frame: frame, ring: MacMetric.pt(30), words: true) }
                .overlay {
                    if let retry, case .failed(let message) = frame.develop {
                        MacDevelopFailure(message: message) { retry(id) }
                    }
                }
        } else {
            MacFileThumb(url: image.url, box: box)
        }
    }

    /// The develop's line for a picture the library has made a frame of — the open page's own while one
    /// is open on it (`MacShownFrame`), else as the library keeps it; none for a file not yet a frame.
    private func statusLine(_ image: MacImage) -> (text: String, busy: Bool)? {
        let line = statusWords(image)
        #if DEBUG
        MacShownFrame.viewerStatus = line
        #endif
        return line
    }

    private func statusWords(_ image: MacImage) -> (text: String, busy: Bool)? {
        guard let id = image.develop?.frameID, let kept = library.frame(id) else { return nil }
        if let session = model.openSession(id) { return (session.status.text, session.status.busy) }
        switch kept.develop {
        case .developing: return (L("Developing"), true)
        case .queued, .waiting: return (L("Waiting to develop"), true)
        // A develop that failed, over the picture it could not replace (LibRaw's own words where it was LibRaw's).
        case .failed(let message) where retry != nil:
            return (LibRawFailure.of(message)?.title ?? L("Could not develop"), false)
        case .developed, .failed: break
        }
        // A develop of an edit it no longer has (a paste whose develop was stopped, or the app quit first):
        // not "Developed · <the pasted film>" over the old picture.
        if MacPreviewStaleness.outOfDate(kept, model: model) { return (L("Preview out of date"), false) }
        let s = DevelopStatus.of(nil, frame: kept, hasDevelop: kept.shownDevelop != nil)
        return (s.text, s.busy)
    }
}

/// A frame as the develop page's canvas has it (trap 33: every surface that shows the frame shows the
/// canvas's frame). The owner, 2026-10-25, of the export page opened from Develop: "why in export, the
/// preview is the original image, not the already edited one on the canvas?" While a develop page is open
/// on a frame, its develop lives in the page's session (`OpenFrameSession.developed`) and reaches the
/// library only when the page is left (`OpenFrameSession.leave`'s `keep`); a surface drawn over the page
/// read the library's frame, which for a frame never developed before is its camera's preview. So a
/// frame with a page open on it is drawn with that page's develop and edit; any other as the library keeps it.
///
/// **And with that page's pass** (`live`, issue #148, 2026-11-20: "the image in the export preview appears darker
/// and less saturated than the preview in the Develop/Edit module"). Edit's layer reaches every other surface as an
/// edited copy (`Layer2Copies`), which is of the library's kept develop and is made after the page has closed; the
/// page's own develop has none, so `FrameView` drew it bare. Measured on the report's two captures: a near-white
/// wall 0.43 stop darker in the Export page than in Edit, whose Exposure stood at +0.41 EV, and every patch less
/// saturated (Vibrance +15, Saturation +4) — the layer missing, not the recipe's colour space. The exported file had
/// the layer (an export applies it itself), so the preview disagreed with both.
@MainActor
enum MacShownFrame {
    /// The pass of the develop page open on `frame`, for `FrameView` to draw its develop through; nil with no page
    /// open on it (the frame's edited copy is then the picture), and on a pair or a double.
    static func live(_ frame: LibraryFrame, model: AppServices) -> Layer2Live? {
        #if DEBUG
        guard drawsPagePass else { return nil }
        #endif
        guard !frame.isComposite, let session = model.openSession(frame.id), session.developed != nil else { return nil }
        return session.layer2
    }

    #if DEBUG
    /// A check's switch (`MacExportPreviewCheck`): off, a surface over an open page draws as 2.4.2 did — red before green.
    static var drawsPagePass = true
    /// Where the viewer's picture was last laid out, in the window (`MacExportPreviewCheck` cuts its capture by it).
    static var viewerRect: CGRect = .zero
    /// The viewer's status line as it was last drawn (`MacExportPreviewRawCheck`).
    static var viewerStatus: (text: String, busy: Bool)?
    #endif

    /// `pending` (the Export page's viewer): the page's develop under way is the frame's, so the develop ring is worn over
    /// the picture it is to replace — after Settings' RAW decoder moved, the other decoder's — and the page's develop that
    /// failed is the frame's failure (`MacDevelopFailure`).
    static func of(_ frame: LibraryFrame, model: AppServices, pending: Bool = false) -> LibraryFrame {
        guard !frame.isComposite, let session = model.openSession(frame.id), let developed = session.developed else { return frame }
        var f = frame
        f.developed = developed
        f.edit = session.edit
        if pending, let snapshot = model.scheduler.snapshot(frameID: frame.id, where: { $0.kind.isCanvas }) {
            switch snapshot.state {
            case .queued: f.develop = .queued
            case .waiting(let why): f.develop = .waiting(why)
            case .running(let p): f.develop = .developing(progress: p.fraction)
            case .failed(let message): f.develop = .failed(message)
            case .done, .cancelled: break
            }
        }
        return f
    }

    /// The shape the frame is drawn in: its develop's, which carries what the frame's own size does not —
    /// a film edge's canvas (`LibraryFrame.displaySize` is the cut picture's) — through Edit's crop; with no
    /// develop, the picture's.
    static func aspect(_ frame: LibraryFrame) -> CGFloat {
        guard !frame.isComposite, let d = frame.developed, d.size.width > 0, d.size.height > 0 else {
            return CGFloat(max(frame.displayAspect, 0.05))
        }
        let base = CGSize(width: d.size.width, height: d.size.height)
        let out = frame.edit.printCrop.isIdentity ? base : frame.edit.printCrop.onFinished(base).outputSize(for: base)
        return max(out.width / max(out.height, 1), 0.05)
    }
}

/// Over a frame that is waiting for its develop, or developing: the develop ring, and on a large picture
/// the word — so the picture under it is never taken for the developed one. Dimmed only while it develops
/// (2026-11-05): a paste onto 300 pictures queues 300, and a grid of dimmed tiles read as broken; waiting,
/// the empty ring alone says it.
struct MacDevelopVeil: View {
    let frame: LibraryFrame
    let ring: CGFloat
    var words = false
    var body: some View {
        if frame.develop.isBusy {
            let progress: Double? = { if case .developing(let p) = frame.develop { p } else { nil } }()
            let running = { if case .developing = frame.develop { true } else { false } }()
            ZStack {
                Color.black.opacity(running ? 0.5 : 0)
                VStack(spacing: MacMetric.pt(8)) {
                    // Undimmed, the ring has its own dark ground, so it shows on a sky or a white wall too.
                    ProgressRing(progress: progress, diameter: ring, lineWidth: ring < 24 ? 2 : 2.5)
                        .background { if !running { Circle().fill(Color.black.opacity(0.45)).frame(width: ring + MacMetric.pt(6), height: ring + MacMetric.pt(6)) } }
                    if words {
                        Text(running ? L("Developing") : L("Waiting to develop")).font(MacMetric.font(12, .medium)).foregroundStyle(Theme.text)
                            .padding(.horizontal, running ? 0 : MacMetric.pt(6)).padding(.vertical, running ? 0 : MacMetric.pt(2))
                            .background { if !running { Capsule().fill(Color.black.opacity(0.45)) } }
                    }
                }
            }
            .allowsHitTesting(false)
        }
    }
}

/// Over a frame whose develop failed, on the Export page's viewer: what went wrong — a LibRaw decode that did not happen
/// in LibRaw's words (`LibRawFailure`): never Apple's picture in its place — and Try Again. The picture under it is the one
/// the failed develop was to replace, dimmed, so it is not taken for the one the export writes (docs/rfc/2026-11-22-libraw-
/// export-preview.md).
struct MacDevelopFailure: View {
    let message: String
    let retry: () -> Void
    var body: some View {
        let libRaw = LibRawFailure.of(message)
        ZStack {
            Color.black.opacity(0.6)
            VStack(spacing: MacMetric.pt(6)) {
                Image(systemName: "exclamationmark.triangle.fill").font(MacMetric.font(18)).foregroundStyle(Theme.danger)
                Text(libRaw?.title ?? L("Could not develop")).font(MacMetric.font(13, .semibold)).foregroundStyle(Theme.text)
                if let libRaw {
                    Text(libRaw.detail).font(MacMetric.font(12, .medium)).foregroundStyle(Theme.text)
                    Text(libRaw.action).font(MacMetric.font(11.5, .medium)).foregroundStyle(Theme.dim)
                }
                TextButton(title: L("Try Again"), color: Theme.accent, font: MacMetric.font(12.5, .semibold), action: retry)
                    .accessibilityIdentifier("mac.export.retry")
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, MacMetric.pt(14))
            .padding(.vertical, MacMetric.pt(10))
            .background(Theme.card, in: RoundedRectangle(cornerRadius: MacMetric.pt(8), style: .continuous))
            .padding(MacMetric.pt(12))
        }
        .accessibilityElement(children: .contain)
    }
}

/// A frame showing a develop of an edit it no longer has: a paste whose develop was stopped, or the app
/// quit before it ran (a develop's state is not kept across a launch). Its tile is marked and its line
/// says so, and Develop Previews makes it again (`MacLibraryActions.developPreviews`). The stamp is a
/// hash of the whole wire, so it is worked out once per frame and kept while what it is made of holds.
@MainActor
enum MacPreviewStaleness {
    private struct Key: Equatable {
        var edit: FrameEdit
        var kept: String
        var longEdge: Int
        var cropIsFrame: Bool
        var engine: String
        var source: URL?
        var size: PixelSize
        /// Settings › Develop's body, which a film edge with no seed of its own is drawn with (`bodySeed`).
        var bodySeed: Int
        /// Settings › Develop's RAW decoder, which every RAW's stamp names (`RawDecoderChoice.keyWord`): without it a frame
        /// kept "Developed" after the switch, its other decoder's picture shown as current (2026-11-24).
        var decoder: RawDecoderChoice
    }
    private static var memo: [LibraryFrame.ID: (key: Key, stale: Bool)] = [:]

    static func outOfDate(_ f: LibraryFrame, model: AppServices) -> Bool {
        let d = model.darkroom
        let body = d.bodySeed()     // read every time: the view then follows a change of it
        guard !f.develop.isBusy, let kept = f.shownDevelop, d.makesPictures, model.openSession(f.id) == nil else { return false }
        // A pair's stamp is of its two frames as well: not kept (there are few, and its key would need both).
        if f.isComposite { return d.needsDevelop(f) }
        let key = Key(edit: f.edit, kept: kept.stamp, longEdge: f.previewDevelopLongEdge(f.edit), cropIsFrame: d.cropIsFrame(),
                      engine: d.identity, source: f.picture.fileURL, size: f.originalSize, bodySeed: body,
                      decoder: RawDecoderChoice.forFile(f.developSource ?? f.picture.fileURL))
        if let m = memo[f.id], m.key == key { return m.stale }
        let stale = d.needsDevelop(f)
        memo[f.id] = (key, stale)
        return stale
    }
}

/// Five places, the rating's filled: Capture One's way of saying a rating, and of saying there is none.
struct MacRatingDots: View {
    let rating: Int
    var body: some View {
        HStack(spacing: MacMetric.pt(3)) {
            ForEach(1...5, id: \.self) { i in
                Image(systemName: i <= rating ? "star.fill" : "circle.fill")
                    .font(MacMetric.font(i <= rating ? 9 : 3))
                    .frame(width: MacMetric.pt(9))
                    .foregroundStyle(i <= rating ? Theme.secondaryText : Theme.faint)
            }
        }
        .accessibilityLabel(MacWords.rating(rating))
    }
}

/// A colour label: a small rounded square, so it is never read as a film's round dot (`StockDot`).
struct MacColorTag: View {
    let label: MacColorLabel?
    var body: some View {
        if let label, let colour = MacWords.color(label.rawValue) {
            RoundedRectangle(cornerRadius: MacMetric.pt(1.5), style: .continuous).fill(colour)
                .frame(width: MacMetric.pt(8), height: MacMetric.pt(8))
                .accessibilityLabel(MacWords.colorName(label.rawValue))
        }
    }
}

/// Optional, local to Export's single picture. Neither the library nor the written file carries the overlay.
private struct ExportProofMap: View {
    @Environment(AppServices.self) private var model
    let frame: LibraryFrame
    let live: Layer2Live?
    let fit: CGSize
    let target: CanvasGamut
    @Environment(\.displayScale) private var scale
    @State private var result: (request: Request, image: CGImage, summary: ProofDifference)?
    @State private var failed: Request?

    private struct Request: Equatable {
        let picture: PictureRef
        let pixels: Int
        let liveImage: CGImage?
        let referenceSize: CGSize
        let crop: Geometry
        let target: CanvasGamut
        let ready: Bool

        static func == (a: Self, b: Self) -> Bool {
            a.picture == b.picture && a.pixels == b.pixels && a.liveImage === b.liveImage
                && a.referenceSize == b.referenceSize && a.crop == b.crop && a.target == b.target && a.ready == b.ready
        }
    }

    // Match FrameView's visible pass and its decoding size. An older edited copy may still
    // be displayed while the next one is being made, but is never a measurement input.
    private var request: Request? {
        guard case .developed = frame.develop, let develop = frame.shownDevelop else { return nil }
        let size = CGSize(width: develop.size.width, height: develop.size.height)
        let crop = frame.isPair ? Geometry() : frame.edit.printCrop.onFinished(size)
        guard !crop.hasPerspective, size.width > 0, size.height > 0 else { return nil }
        let out = crop.outputSize(for: size)
        let factor = min(fit.width / out.width, fit.height / out.height)
        let points = max(fit.width, fit.height, max(size.width, size.height) * factor)
        guard let pixels = PictureLoading.maxPixel(points: points, scale: scale) else { return nil }
        var picture = develop.picture
        var rendered: CGImage?
        if let live, live.picture == picture {
            if live.isActive {
                guard let current = live.shown, live.shownAdjustments == live.adjustments else { return nil }
                rendered = current
            }
        } else if frame.edit.finishedActs(isComposite: frame.isComposite) {
            guard let current = Layer2Copies.shared.currentPicture(frame) else { return nil }
            picture = current
        }
        var referenceSize = size
        #if SPK_ENGINE
        if let plan = FullRenderJobs.made(frame, darkroom: model.darkroom)?.plan {
            let canvas = plan.engineCanvas
            referenceSize = plan.turnsAfter.isMultiple(of: 2)
                ? CGSize(width: canvas.width, height: canvas.height)
                : CGSize(width: canvas.height, height: canvas.width)
        }
        #endif
        return Request(picture: picture, pixels: pixels, liveImage: rendered, referenceSize: referenceSize,
                       crop: crop, target: target,
                       ready: !target.proofs || GamutProof.shared.ready.contains(target))
    }

    var body: some View {
        let key = request
        ZStack(alignment: .topLeading) {
            if let result, result.request == key {
                Image(decorative: result.image, scale: 1).resizable().interpolation(.none)
                    .allowsHitTesting(false)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: "ΔE00   P3 → " + target.title)
                if let result, result.request == key {
                    let map = result.summary
                    Text(verbatim: "\(map.width) × \(map.height) px")
                    HStack(spacing: 9) {
                        ForEach(ProofDifference.bands.indices, id: \.self) { i in
                            let band = ProofDifference.bands[i]
                            let rgb = band.colour
                            HStack(spacing: 3) {
                                Circle().fill(Color(red: Double(rgb.x) / 255, green: Double(rgb.y) / 255,
                                                    blue: Double(rgb.z) / 255)).frame(width: 7, height: 7)
                                Text(verbatim: ">\(Int(band.limit))  \(map.areaLabel(above: band.limit))")
                            }
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("mac.export.proofArea")
                } else {
                    Text(key == nil || failed == key ? L("Preview unavailable") : L("Preparing preview…"))
                }
            }
            .font(MacMetric.font(12, .medium)).monospacedDigit().foregroundStyle(.white)
            .padding(8).background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 8))
            .padding(6)
        }
        .frame(width: fit.width, height: fit.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .task(id: key) {
            result = nil
            failed = nil
            guard let key else { return }
            let source: CGImage
            if let image = key.liveImage {
                source = image
            } else {
                guard let loaded = await PictureLoading.picture(key.picture, maxPixel: key.pixels),
                      loaded.imageOrientation == .up, let image = loaded.cgImage else { failed = key; return }
                source = image
            }
            guard !Task.isCancelled else { return }
            let proof = GamutProof.shared.proofed(source, key.target)
            guard !key.target.proofs || proof !== source else {
                #if SPK_ENGINE
                if !key.ready {
                    await GamutProof.shared.waitForSetup(key.target)
                    // The ready change starts a fresh measurement with the new key.
                    if Task.isCancelled || GamutProof.shared.ready.contains(key.target) { return }
                }
                #endif
                failed = key
                return
            }
            let job = Task.detached(priority: .userInitiated) {
                ProofDifference.measure(source, proof: proof, crop: key.crop, referenceSize: key.referenceSize)
            }
            let map = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            guard !Task.isCancelled else { return }
            guard let map, let image = map.overlay() else { failed = key; return }
            result = (key, image, map)
        }
    }
}
