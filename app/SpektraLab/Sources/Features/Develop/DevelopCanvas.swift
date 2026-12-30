//  DevelopCanvas.swift — the develop page's picture: fitted, zoomed, dragged, compared.
//
//  The owner, 2026-10-04: "snap and zoom should be enabled, unlike the
//  current fixed canvas and scale", and a Compare "working the same way as
//  the desktop version". So this is the desktop's canvas, on a finger
//  (`Canvas/ViewportState.swift`, `Canvas/CompareOverlay.swift` in the
//  desktop app):
//
//  - **Fit** is home: the picture fitted in the area, centred. A pinch zooms
//    about the fingers, up to 100 % of the preview copy's pixels or 3×,
//    whichever is more; a drag pans once there is more picture than area.
//  - **One clamp** (the desktop's): along an axis where the picture is
//    smaller than the area it is centred; where it is larger, its edges stay
//    outside. A gesture may overshoot; when it lifts the picture settles back.
//  - **A double tap** goes between fit and 100 %, about the tap.
//  - **Compare** is the desktop's split: the original to the left of a line,
//    the develop to the right, the line anchored to the picture — drag the
//    picture and it goes with it, so the comparison stays on the same eye.
//    The grip, or the line itself, takes the drag; the rest of the picture
//    still pans.
//
//  The picture is decoded for the size it is shown at, in steps of two, and
//  never past the preview copy's own pixels (`ThumbnailStore` decodes at the
//  size asked, no larger).
//
//  **Past the preview, the original's own pixels** (2026-10-20: the owner, "the
//  RAW preview, when zoomed in can really show the original resolution"). 100 %
//  is now one of the original's pixels to one of the screen's, and the zoom
//  goes that far; past the preview's own pixels the frame's render at full size
//  is asked for (`FullView`, an export's at Full, through the scheduler) and the
//  part on screen is laid over the preview at the screen's pixels — read and
//  made only when the picture rests (`detailKey`), never during a gesture.
//
//  **With Edit's Light, Curve or Colour on the frame** (Layer 2, design/v5 §2)
//  the develop is drawn through the page's own pass (`Layer2Picture`, over the
//  session's `layer2`), at the same size, in the same place: zoom, pan, the
//  compare split and the original are this page's as before, and the
//  original is the frame before the film, unedited. A frame with no edit
//  draws exactly as it did.

import SwiftUI

struct DevelopCanvas: View {
    let frame: LibraryFrame
    let edit: FrameEdit
    /// The frame as decoded, before the film, over the whole picture.
    var showsOriginal = false
    /// The split: original left, develop right, with the line at `split`.
    var comparing = false
    @Binding var split: Double
    /// Where the canvas opens, as a multiple of fit (the snapshot harness).
    var initialZoom: CGFloat = 1
    /// The page's own develop, just landed: shown in place of the frame's kept one.
    var developed: DevelopedPicture? = nil
    /// The develop under way, 0…1: the bar on the picture's bottom edge. Nil hides it.
    var progress: Double? = nil
    /// A half-frame pair: its frames on the picture, the picked layer's white
    /// frame, and what a touch picks. Nil for a photograph.
    var piece: PieceMarks? = nil

    /// V5 momentary source preview. Legacy split fixtures remain unchanged.
    var allowsOriginalHold = false
    /// A library photo in the pager: told whether a swipe may turn the page
    /// now — fitted, and no pinch under way. The pager owns that swipe; this
    /// canvas then leaves a fitted drag alone and pans only once zoomed.
    var onPageable: ((Bool) -> Void)? = nil
    /// The zoom stops at one of the preview copy's pixels to one of the screen's, and goes no
    /// further: a canvas with no page's full render to show past it (the window's Export proof,
    /// `ExportProof`), which would only draw the preview larger than it was made. The double
    /// tap goes between fit and that; where the preview has no more pixels than the fit, the
    /// picture stays fitted.
    var stopsAtPreviewPixels = false
    @GestureState private var holdingOriginal = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var sourceReady = false
    @State private var sourceLoading = true
    @State private var pairOriginal: UIImage?
    @State private var holdCancelled = false
    private var requestsOriginal: Bool {
        showsOriginal || (allowsOriginalHold && holdingOriginal && !holdCancelled && pinchBase == nil && dragBase == nil && scenePhase == .active)
    }
    private var displaysOriginal: Bool { requestsOriginal && (!allowsOriginalHold || sourceReady) }

    @Environment(AppServices.self) private var model
    @Environment(\.gamutProof) private var gamutProof
    @Environment(\.displayScale) private var displayScale
    /// The screen's pixels to one of this page's points. The window's: `displayScale`. **The Mac's
    /// (Catalyst, "scaled Catalyst mode") is 77 % of it**: UIKit draws a 1,330-point window at 2x
    /// (2,660 px) and the Mac shows it in 1,024 points at 2x (2,048 px) — measured 2026-10-23,
    /// `displayScale` 2.00, the window 1,024 Mac points wide. Read as 2, the canvas took itself
    /// for 1.3x the pixels it has: the full-size render was asked for at any zoom past fit even
    /// where the preview still had pixels to spare, its part on screen was made at 1.69x the
    /// pixels shown, and 100 % was 130 %. PAGES.md, render-parity.
    private var pixelsPerPoint: CGFloat {
        return UIDevice.current.userInterfaceIdiom == .pad ? displayScale * 0.77 : displayScale
    }

    /// Where the picture is, moved a display frame at a time (`CanvasClock`): its zoom and offset are one value there, and
    /// the picture and everything over it are laid by the one rect it gives.
    @State private var clock: CanvasClock
    /// The zoom the picture is decoded for: steps of two, raised when a zoom is asked for, lowered once it has landed.
    @Environment(\.seamScale) private var seamScale
    @State private var decodeZoom: CGFloat
    /// The fit the picture is decoded for: the canvas's own once its size rests (a rail on its way asks for no decodes).
    @State private var decodeFit: CGSize?
    /// How this canvas's pictures take each other's place (`CanvasPictures`).
    @State private var pictures = CanvasPictures()
    /// The last frame's picture, until this frame's has pixels (`CanvasHandover`).
    @State private var handed: CanvasHandover.Last?
    /// The canvas's view in its window: where the pointer is over it, for a zoom asked by a key.
    @State private var place = MacScrollZoom.Place()
    @Environment(\.accessibilityReduceMotion) private var calm
    @State private var pinchBase: CanvasViewport?
    /// UIKit's pinch's magnification as it took the picture.
    @State private var pinchFrom: CGFloat = 1
    /// The Mac scroll has the picture; its travel dropped past the zoom band's stops (`CanvasZoom.heldTravel`), and taken so far.
    @State private var scrollHas = false
    @State private var scrollOrigin: CGFloat = 0
    @State private var scrollTaken = CGSize.zero
    /// A picture from the library's browser dragged over a half-frame pair's half (`MacPairDrop.swift`).
    @State private var pairDrop: MacPairDropHover?
    @GestureState private var pinchIsActive = false
    /// The offset when the drag took over, and the finger's travel at that
    /// moment: a finger left down after a pinch has travelled already.
    @State private var dragBase: (offset: CGSize, translation: CGSize)?
    private enum DragOwner { case page, picture }
    @State private var dragOwner: DragOwner?
    @GestureState private var dragIsActive = false

    init(frame: LibraryFrame, edit: FrameEdit, showsOriginal: Bool = false, comparing: Bool = false,
         split: Binding<Double>, initialZoom: CGFloat = 1, developed: DevelopedPicture? = nil, progress: Double? = nil,
         piece: PieceMarks? = nil, allowsOriginalHold: Bool = false, onPageable: ((Bool) -> Void)? = nil,
         stopsAtPreviewPixels: Bool = false) {
        self.onPageable = onPageable
        self.stopsAtPreviewPixels = stopsAtPreviewPixels
        self.allowsOriginalHold = allowsOriginalHold
        self.piece = piece
        self.frame = frame
        self.edit = edit
        self.showsOriginal = showsOriginal
        self.comparing = comparing
        _split = split
        self.initialZoom = initialZoom
        self.developed = developed
        self.progress = progress
        _clock = State(initialValue: CanvasClock(CanvasViewport(zoom: initialZoom)))
        _handed = State(initialValue: allowsOriginalHold ? CanvasHandover.shared.last(before: frame.id) : nil)
        _decodeZoom = State(initialValue: Self.decodeStep(initialZoom))
    }

    /// Something to compare the develop with: the demo frame's undeveloped
    /// scene, or — once the engine has developed a frame — the frame's own
    /// picture before the film.
    private var hasOriginal: Bool { frame.originalPicture != nil || developed != nil || frame.developed != nil }
    private var showsSplit: Bool { comparing && hasOriginal && (!allowsOriginalHold || sourceReady) }

    var body: some View {
        // The canvas in the space the person chose to judge it in (`CanvasGamut`, the "···" menu).
        canvas.environment(\.gamutProof, model.settings.canvasGamut)
    }

    private var canvas: some View {
        GeometryReader { geo in
          CanvasRoomed(size: geo.size) { area in
            let fit = fitSize(in: area)
            let room = CanvasRoom(area: area, fit: fit)
            let hundred = hundredZoom(fit: fit)
            let session = model.openSession(frame.id)
            let size = decodeFit ?? fit
            let _ = pictures.follow(session, still: showsSplit || displaysOriginal || clock.held, calm: calm, page: allowsOriginalHold)
            let _ = allowsOriginalHold ? CanvasHandover.shared.keep(frame.id, clock: clock, room: room, pictures: pictures) { picture in AnyView(cut(pointSize: 0) { _ in picture }) } : ()
            #if DEBUG
            // The page's canvas as drawn, for the transitions case's state-leak rows (`MacTransitionsCheck.leaks`).
            let _ = allowsOriginalHold ? (Self.seen = Seen(frame: frame.id, stamp: developed?.stamp, clock: clock, room: room, own: ownZoom(fit: fit))) : ()
            #endif
            ZStack {
                Theme.background
                CanvasPlaced(clock: clock, room: room,
                             content: printCropped(pointSize: max(size.width, size.height) * min(decodeZoom * seamScale, decodeCap(fit: size))))
                if let handed {
                    HandedPicture(last: handed, pictures: pictures, seconds: CanvasMotion.fade(CanvasMotion.frame, reduce: calm)) { self.handed = nil }
                }
            }
            .frame(width: area.width, height: area.height)
            .clipped()
            .contentShape(Rectangle())
            // Mac: two fingers drag the picture, a mouse's wheel zooms about the pointer (Sources/Mac/MacScrollZoom.swift).
            .macScrollZoom(at: place) { phase, scroll, at in scrolled(phase, scroll, at: at, room: room, hundred: hundred) }
            .background {
                if MacShellPath.develop(model.router.path) != nil {
                    let free = MacShellPath.split(model.router.path).stacked.isEmpty && model.router.cover == nil
                        && model.router.sheets.isEmpty && model.router.inlineCrop == nil && !MacLibraryBrowser.shared.modal
                    let own = ownZoom(fit: fit), top = maxZoom(room.fit, hundred: hundred)
                    MacShortcutButton(.fit, enabled: free) { changeZoom(to: 1, about: pointer(in: room), room: room, hundred: hundred) }
                    MacShortcutButton(.actualSize, enabled: free) { changeZoom(to: hundred, about: pointer(in: room), room: room, hundred: hundred) }
                    MacShortcutButton(.zoomIn, enabled: free) {
                        changeZoom(to: CanvasZoom.next(from: clock.rest.zoom, up: true, own: own, top: top), about: pointer(in: room), room: room, hundred: hundred)
                    }
                    MacShortcutButton(.zoomOut, enabled: free) {
                        changeZoom(to: CanvasZoom.next(from: clock.rest.zoom, up: false, own: own, top: top), about: pointer(in: room), room: room, hundred: hundred)
                    }
                }
            }
            .gesture(doubleTap(room: room, hundred: hundred))
            #if DEBUG
            .onReceive(NotificationCenter.default.publisher(for: MacDriver.zoomHundred)) { note in
                // A share of the original's pixels (`CanvasZoom`'s stops), or 100 % and the fit.
                let share = note.object is Bool ? nil : note.object as? Double
                changeZoom(to: share.map { $0 * ownZoom(fit: fit) } ?? ((note.object as? Bool) == true ? hundred : 1), room: room, hundred: hundred)
            }
            // The transitions case's pan (`MacTransitionsCheck.leaks`): the picture moved by this much, as a drag leaves it.
            .onReceive(NotificationCenter.default.publisher(for: Self.checkPan)) { note in
                if let by = note.object as? CGSize {
                    let v = clock.rest
                    clock.go(to: room.clamped(CanvasViewport(zoom: v.zoom, offset: CGSize(width: v.offset.width + by.width, height: v.offset.height + by.height))),
                             nil, about: .zero, in: room)
                }
            }
            #endif
            .simultaneousGesture(drag(room: room, hundred: hundred))
            .simultaneousGesture(pinch(room: room, hundred: hundred))
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.25, maximumDistance: 8)
                    .sequenced(before: DragGesture(minimumDistance: 0))
                    .updating($holdingOriginal) { value, holding, _ in
                        guard allowsOriginalHold, hasOriginal, !showsSplit else { return }
                        if case .second(true, let drag) = value {
                            holding = drag.map { abs($0.translation.width) < 8 && abs($0.translation.height) < 8 } ?? true
                        }
                    }
            )
            // The hand over the picture while Space gives it back from a tool (`spacePans`): set again at every move, since
            // UIKit sets its own.
            .onContinuousHover { phase in
                if case .active = phase, spacePans { MacCursor.hand(closed: dragBase != nil) }
            }
            .overlay(alignment: .topLeading) {
                if displaysOriginal || (requestsOriginal && allowsOriginalHold) {
                    Text(displaysOriginal ? L("Original", as: "the picture") : (sourceLoading ? L("Loading original") : L("Original unavailable")))
                        .font(Theme.Font.ui(12, .medium)).padding(8)
                        // White on the dark capsule whatever the appearance (Light Mode, the Mac's and window's).
                        .foregroundStyle(Color.white)
                        .background(.black.opacity(0.7), in: Capsule()).padding(8)
                        .allowsHitTesting(false)
                }
            }
            // A half-frame pair: a touch on a frame of the piece picks it, a touch on
            // the film picks the film (the desktop's click on its canvas). At once, and
            // beside the double tap: a frame tapped twice is picked, then looked at closer.
            .simultaneousGesture(SpatialTapGesture().onEnded { tap in
                let shown = clock.shown(in: room)
                // A click off the picked watermark puts its handles away; its row stays picked. (A click on a mark is
                // the stage's, which takes the pointer there.)
                if let session = model.openSession(frame.id), session.watermarkPick != nil, session.watermarkSelected,
                   WatermarkStageHit.hit(tap.location, session: session, shown: shown, store: model.watermarks) == nil {
                    session.watermarkSelected = false
                }
                guard let piece, !showsSplit, shown.width > 1, shown.height > 1 else { return }
                let n = CGPoint(x: (tap.location.x - shown.minX) / shown.width, y: (tap.location.y - shown.minY) / shown.height)
                piece.pick(piece.layer(at: n))
            })
            // A picture dragged from the library's browser onto the pair's empty half (2.5.0 DESIGN §4): the half under
            // the pointer, as a click picks it; the page's canvas only (`allowsOriginalHold`), never Compare's split.
            .onDrop(of: [MacPictureDragging.type],
                    delegate: MacPairDropDelegate(pairID: frame.id, model: model, enabled: piece != nil && allowsOriginalHold && frame.isPair,
                                                  side: { p in
                                                      let shown = clock.shown(in: room)
                                                      guard let piece, !showsSplit, shown.width > 1, shown.height > 1 else { return nil }
                                                      return piece.layer(at: CGPoint(x: (p.x - shown.minX) / shown.width,
                                                                                     y: (p.y - shown.minY) / shown.height)).side
                                                  }, hover: $pairDrop))
            // Everything laid by the picture's rect, made from it every frame of a move (`CanvasLaid`). What does not hang on
            // the rect is made here, once: the matrix to S and the marks' canvases cost more than a frame has.
            .overlay {
                let stage = stages(session)
                let toS = stage.mask || stage.repair || session?.colourSampler.visible == true ? maskViewMatrix : nil
                let canvases = stage.watermark ? model.watermarkCanvases(frame, edit: edit, finished:
                    DevelopedFrameView.finishedSize(frame: frame, edit: edit, model: model, developed: developed)) : nil
                CanvasLaid(clock: clock, room: room) { shown in
                    ZStack(alignment: .topLeading) {
                        laid(over: shown, area: area, stage: stage, session: session, toS: toS, canvases: canvases)
                    }
                    .frame(width: area.width, height: area.height, alignment: .topLeading)
                }
                .environment(\.canvasStir, CanvasStir(stirs: !clock.atRest, rest: clock.moving && !clock.held ? clock.restShown(in: room) : nil))
                // A pinch over a stage zooms too: what lies over the picture is beside it, not in it.
                .simultaneousGesture(pinch(room: room, hundred: hundred), including: stage.any ? .all : .subviews)
            }
            .overlay(alignment: .bottom) {
                if let session, session.neutralPick != nil || session.neutralNote != nil {
                    Text(session.neutralPick != nil ? L("Click a neutral grey in the picture") : (session.neutralNote ?? ""))
                        .font(Theme.Font.ui(12, .medium)).padding(.horizontal, 10).padding(.vertical, 6)
                        .foregroundStyle(Color.white)
                        .background(.black.opacity(0.7), in: Capsule())
                        .padding(.bottom, 14)
                        .allowsHitTesting(false)
                        .task(id: session.neutralNote) {
                            // A result stays a few seconds; the instruction stays while the eyedropper is out.
                            guard session.neutralPick == nil, let note = session.neutralNote, note != L("Measuring the grey…") else { return }
                            try? await Task.sleep(for: .seconds(4))
                            if session.neutralNote == note { session.neutralNote = nil }
                        }
                } else {
                    ZoomReadout(clock: clock, own: ownZoom(fit: fit), top: maxZoom(fit, hundred: hundred))
                }
            }
            // The room changed under the picture (a rail folded, the window resized), or the picture's shape did (Original,
            // a crop, a film edge on or off): what was fitted stays fitted, what was zoomed stays inside. A rail's own motion
            // hands the canvas its size frame by frame (`railMotion`), so there is nothing more to animate here.
            .onChange(of: room) { _, now in clock.refit(in: now) }
            .follows(room) { clock.refit(in: $0) }
            .followsTask(fit) {
                if decodeFit != nil { try? await Task.sleep(for: .seconds(CanvasMotion.sizeRests)) }
                if !Task.isCancelled, decodeFit != fit { decodeFit = fit }
            }
            #if DEBUG
            .onAppear {
                let long = CGFloat(frame.previewDevelopLongEdge(edit)), fitLong = max(fit.width, fit.height)
                NSLog("[canvas] fit %.0fx%.0f pt, %.2f px/pt (UIKit says %.2f): preview %.0f px, decoded at %.0f, the full render past %.2fx (read at UIKit's scale: %.2fx)",
                      fit.width, fit.height, pixelsPerPoint, displayScale, CGFloat(frame.previewSize.longEdge), long,
                      max(previewOverFit(fit: fit), 1) * 1.02, max(long / max(fitLong * displayScale * cropZoom, 1), 1) * 1.02)
            }
            #endif
            .onChange(of: pinchIsActive) { _, active in
                // GestureState resets on cancellation too; onEnded does not.
                guard !active, pinchBase != nil else { return }
                letGo(room: room, hundred: hundred)
            }
            .onChange(of: clock.rest.zoom <= 1.001 && !clock.held, initial: true) { _, fitted in
                onPageable?(fitted)
            }
            .onChange(of: dragIsActive) { _, active in
                guard !active, dragOwner != nil else { return }
                dragOwner = nil
                guard dragBase != nil else { return }
                letGo(room: room, hundred: hundred)
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase != .active else { return }
                dragOwner = nil
                guard clock.held else { return }
                letGo(room: room, hundred: hundred)
            }
            // Landed: the decode comes down to the size it landed at. (Up, it was asked for as the zoom was.)
            .follows(clock.atRest) { _ in
                let step = min(Self.decodeStep(clock.rest.zoom), maxZoom(room.fit, hundred: hundred))
                if clock.atRest, decodeZoom > step { decodeZoom = step }
            }
            .onDisappear { CanvasHandover.shared.leave(frame.id, clock: clock) }
            #if SPK_ENGINE
            // Past the preview's pixels: the render at full size, the part on screen of it. Asked for where the picture is
            // going, so it is on its way before the picture is there; the part shown stays on the picture until then, and
            // is let go once a zoom back to the preview has landed.
            .followsTask(DetailKey(at: clock.rest, area: area, adjustments: edit.adjustments, layers: edit.layers, marks: detailMarks,
                                ready: fullView?.state == .ready, held: clock.held, moving: clock.moving,
                                showsOriginal: displaysOriginal)) {
                guard let fullView, !clock.held else { return }
                guard !displaysOriginal, clock.rest.zoom > max(previewOverFit(fit: fit), 1) * 1.02 else {
                    if !clock.moving { fullView.unwant() }
                    return
                }
                let ask = detailAsk(room: room)
                // From pixels already here (a pan within the part, Edit's layer moved) it is a pass of a few milliseconds, asked
                // now. A render is asked once the canvas's size has held for two frames: a rail's motion hands it one a frame.
                if ask.map(fullView.holds) != true {
                    try? await Task.sleep(nanoseconds: 17_000_000)
                    guard !Task.isCancelled else { return }
                }
                if let ask { fullView.look(at: ask) } else { fullView.want() }
            }
            // In a hand, past the preview: the part goes with the picture, as far as its pixels are here.
            .followsTask(clock.held) {
                while clock.held, !Task.isCancelled {
                    if let fullView, fullView.detail != nil, let ask = detailAsk(room: room, at: clock.shown(in: room)) { fullView.follow(ask) }
                    try? await Task.sleep(nanoseconds: 8_000_000)
                }
            }
            .overlay(alignment: .topLeading) {
                if let words = fullSizeWords { FullSizeNote(words: words, leaves: fullView?.state == .ready) }
            }
            #endif
            .accessibilityAction(named: L("Zoom in")) {
                changeZoom(to: CanvasZoom.next(from: clock.rest.zoom, up: true, own: ownZoom(fit: fit), top: maxZoom(room.fit, hundred: hundred)), room: room, hundred: hundred)
            }
            .accessibilityAction(named: L("Fit picture")) {
                changeZoom(to: 1, room: room, hundred: hundred)
            }
          }
        }
        // The canvas's place is its parent's to move, and its size `CanvasRoomed`'s: the picture is laid in the room as it
        // is this frame.
        .geometryGroup()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(displaysOriginal ? L("The original, as decoded")
                            : (showsSplit ? L("Original and developed, split") : L("The developed picture")))
        .accessibilityValue(zoomText)
        .followsTask(originalKey) {
            guard allowsOriginalHold else { return }
            sourceReady = false; sourceLoading = true
            guard wantsOriginal else { return }
            if let pair = frame.pair {
                pairOriginal = nil
                let made = await PairOriginalPreview.make(pair: pair, frames: model.darkroom.held(by: pair),
                                     rects: piece?.rects, aspect: aspect)
                guard !Task.isCancelled else { return }
                pairOriginal = made; sourceReady = made != nil; sourceLoading = false
                #if DEBUG
                PairOriginalPreview.onCanvasReady?(frame.id, made)
                #endif
                return
            }
            let image = await PictureLoading.picture(frame.undeveloped, maxPixel: 1600)
            guard !Task.isCancelled else { return }
            sourceReady = image != nil; sourceLoading = false
        }
        .onChange(of: holdingOriginal) { _, active in if !active { holdCancelled = false } }
        .onChange(of: pinchBase != nil) { _, active in if active { holdCancelled = true } }
        .onChange(of: scenePhase) { _, phase in if phase != .active { holdCancelled = true } }
    }

    // MARK: what lies over it

    /// Which stage has the canvas: the page's canvas only, a single photograph's, while the picture is the develop (not
    /// the original, not Compare's split).
    private struct Stages { var mask = false, repair = false, watermark = false; var any: Bool { mask || repair || watermark } }
    private func stages(_ session: OpenFrameSession?) -> Stages {
        guard allowsOriginalHold, !showsSplit, !displaysOriginal, let session, session.neutralPick == nil else { return Stages() }
        let takes = LayerRules.takesMasks(session.layerPiece)
        return Stages(mask: FeatureFlags.maskLayers && takes, repair: session.repairPick != nil && takes, watermark: session.watermarkPick != nil)
    }

    /// Everything over the picture, laid by `shown`: the picture's rect this frame of a move, the same the picture has.
    @ViewBuilder private func laid(over shown: CGRect, area: CGSize, stage: Stages, session: OpenFrameSession?, toS: MaskMatrix?,
                                   canvases: WatermarkCanvases?) -> some View {
        if let piece, !showsSplit { PieceFrame(marks: piece, picture: shown).allowsHitTesting(false) }
        if let hover = pairDrop, let n = piece?.rects?[hover.side] {
            let r = CGRect(x: shown.minX + n.minX * shown.width, y: shown.minY + n.minY * shown.height,
                           width: n.width * shown.width, height: n.height * shown.height)
            MacPairDropMark(hover: hover, turned: frame.pair?.turned ?? false)
                .frame(width: max(r.width, 0), height: max(r.height, 0))
                .position(x: r.midX, y: r.midY)
        }
        // The neutral-grey eyedropper (`NeutralPick`): while one is out a click on the picture is its, and the
        // line under the picture says what to do, then what it found.
        if let session, session.neutralPick != nil, !showsSplit, !displaysOriginal {
            NeutralPickCanvas(session: session, shown: shown)
                .id(ObjectIdentifier(session))
        }
        let sampling = allowsOriginalHold && !showsSplit && !displaysOriginal && !edit.hdr && !frame.isComposite &&
            session?.colourSampler.visible == true && session?.colourSampler.frameID == frame.id &&
            session?.neutralPick == nil && !stage.repair && !stage.watermark && MaskTools.shared.lit == nil
        if sampling, let session, !MaskTools.shared.aloneShown(session),
           let toS, let finished = model.finishedToSource(frame, edit: edit) {
            ColourPinOverlay(session: session, shown: shown, viewToSource: toS, finishedToSource: finished)
                .id(ObjectIdentifier(session))
        }
        // The mask tools over the picture (MASKS-SPEC §6; `MaskStage`): the overlay, the mask alone, a gradient's
        // handles, the brush's cursor and the pointer, through the view's one matrix to S.
        if stage.mask, let session, let toS,
           !sampling || session.colourSampler.placing == nil || MaskTools.shared.aloneShown(session) {
            MaskStage(session: session, frameID: frame.id, source: frame.originalSize, shown: shown, area: area, toS: toS)
        }
        // A picked repair layer's stage (修复, `RepairStage`): its repairs' outlines over the picture, a click to add, to
        // pick, a drag along a scratch; through the same view → S matrix as the mask tools.
        if stage.repair, let session, let toS {
            RepairStage(session: session, source: frame.originalSize, shown: shown, area: area, toS: toS)
        }
        // A picked watermark's stage (PRD-8 on the Mac; `WatermarkCanvasStage`): its marks drawn live over the cut picture,
        // taking the pointer only over a mark and the picked mark's handles — the canvas keeps every other drag.
        if stage.watermark, let session {
            WatermarkCanvasStage(session: session, shown: shown, canvases: canvases)
        }
        if showsSplit {
            CompareLine(picture: shown, area: area, split: $split)
        }
        // `picture()`: the develop bar is on the picture's bottom edge and
        // as wide as the picture — a 3:2 frame's, or an upright one's, not
        // the room's. Zoomed past the room, that is the room's own edge.
        let x0 = max(shown.minX, 0), x1 = min(shown.maxX, area.width)
        DevelopProgressBar(progress: progress)
            .frame(width: max(x1 - x0, 0))
            .offset(x: x0, y: min(shown.maxY, area.height) - 2)
            .allowsHitTesting(false)
    }

    // MARK: the picture

    /// The cut picture's normalised coordinates → S (RFC-052 §3's third row, `MaskFrame.view`): Edit's crop of the
    /// finished canvas as `cut` draws it, then the finished canvas → S (`AppServices.finishedToSource`). The zoom is the
    /// picture's rect itself (`shown`), so it is the identity here. Nil where the finished canvas has no map to S.
    private var maskViewMatrix: MaskMatrix? {
        var mapped = edit, printCrop = edit.printCrop
        #if DEBUG
        (mapped, printCrop) = MaskStageProbe.breaking(edit)      // `--masks-check-break`'s; nothing outside a check
        #endif
        guard let finished = model.finishedToSource(frame, edit: mapped) else { return nil }
        let base = DevelopedFrameView.finishedSize(frame: frame, edit: edit, model: model, developed: developed)
        return MaskFrame.view(finished: finished, printCrop: printCrop, finishedSize: base)
    }

    /// A RAW's original is decoded only once it is asked for — held, switched on or compared — and not for
    /// every photo opened, beside its develop. *Loading original* shows meanwhile; the next asking is served
    /// from the cache. Any other original is a small read, made ready as the page opens.
    private var wantsOriginal: Bool {
        if requestsOriginal || comparing { return true }
        func decodes(_ f: LibraryFrame?) -> Bool { if case .decoded? = f?.undeveloped { true } else { false } }
        guard let pair = frame.pair else { return !decodes(frame) }
        let held = model.darkroom.held(by: pair)
        return !HalfFramePair.Side.allCases.contains { decodes(held[$0]) }
    }

    private var originalKey: String { (wantsOriginal ? "" : "idle-") + originalPictureKey }

    private var originalPictureKey: String {
        if let pair = frame.pair {
            return frame.id.uuidString + PairOriginalPreview.key(pair: pair, frames: model.darkroom.held(by: pair),
                                                                 rects: piece?.rects, aspect: aspect)
        }
        return "\(frame.id)-\(frame.undeveloped)"
    }

    @ViewBuilder private func originalPicture(pointSize: CGFloat) -> some View {
        if frame.isPair, allowsOriginalHold, let pairOriginal {
            Image(uiImage: pairOriginal).resizable().scaledToFit()
        } else {
            DevelopedFrameView(frame: frame, edit: edit, pointSize: pointSize, showsOriginal: true,
                               developed: developed, originalInGate: allowsOriginalHold || showsSplit, cropsPrint: false)
        }
    }

    /// Edit's crop of the finished picture (2026-10-20), laid over everything
    /// the canvas draws — the develop, Edit's live layer on it, the original
    /// in its gate and Compare's split — so they are cut alike. Nothing is
    /// rendered for it: the whole picture is drawn larger, through the cut.
    ///
    /// It is made without the picture's size: it fills whatever rect it is laid in, so a zoom moves it and never makes it again.
    @ViewBuilder private func printCropped(pointSize: CGFloat) -> some View {
        if showsSplit {
            // Each half cut alike, then split on the cut picture's own width.
            ZStack {
                cut(pointSize: pointSize) { developedPicture(pointSize: $0) }
                cut(pointSize: pointSize) { originalPicture(pointSize: $0) }
                    .mask(alignment: .leading) {
                        GeometryReader { g in Rectangle().frame(width: max(0, g.size.width * CGFloat(split))) }
                    }
            }
        } else if displaysOriginal {
            cut(pointSize: pointSize) { originalPicture(pointSize: $0) }
        } else {
            cut(pointSize: pointSize) { developedPicture(pointSize: $0) }
        }
    }

    /// One of the canvas's pictures through Edit's crop, where it has one.
    @ViewBuilder private func cut<V: View>(pointSize: CGFloat, @ViewBuilder _ content: @escaping (CGFloat) -> V) -> some View {
        if frame.isPair || edit.printCrop.isIdentity || (!allowsOriginalHold && showsOriginal && !showsSplit) {
            content(pointSize)
        } else {
            let base = DevelopedFrameView.finishedSize(frame: frame, edit: edit, model: model, developed: developed)
            let g = edit.printCrop.onFinished(base), out = g.outputSize(for: base)
            // The decode keeps the canvas's own ratio of pixels to points: the whole picture's long edge to the cut's.
            let whole = pointSize * max(base.width, base.height) / max(out.width, out.height, 1)
            GeometryPicture(geometry: g, imageSize: base) { _ in content(whole) }
        }
    }

    /// The develop, and over it, where the frame carries Edit's layer, the
    /// develop with the layer on it — the page's pass, at the size drawn.
    @ViewBuilder private func developedPicture(pointSize: CGFloat) -> some View {
        let base = DevelopedFrameView(frame: frame, edit: edit, pointSize: pointSize, developed: developed, cropsPrint: false)
        let preview = allowsOriginalHold ? model.openSession(frame.id)?.toolPreview.active : nil
        Group {
            if edit.finishedActs(isComposite: frame.isComposite), let live = model.openSession(frame.id)?.layer2, live.picture != nil {
                Layer2Picture(live: live, pointSize: pointSize) { base }
            } else {
                base
            }
        }
        .overlay {
            // Leave the true pass mounted and ready on release. Keep it
            // visible until the separate comparison pass has its first image.
            if let preview {
                if preview.pass.isActive {
                    Layer2Picture(live: preview.pass, pointSize: pointSize) { Color.clear }
                        .id(preview.token).allowsHitTesting(false)
                } else { base.allowsHitTesting(false) }
            }
        }
        #if SPK_ENGINE
        .overlay {
            // The part on screen of the render at full size, where it is of the edit as it stands — in HDR where
            // the frame's look is, and then never shown before its HDR is made (`HDRPlacedImage`).
            // It lies on the picture and moves with it; a zoom back to the fit keeps it until it has landed.
            if preview == nil, let d = fullView?.detail, d.adjustments == edit.adjustments, d.layers?.key == detailLayers?.key, d.marks == detailMarks,
               !(clock.atRest && clock.rest.zoom <= 1.01), model.openSession(frame.id)?.cleanUnderGesture != true {
                // (Not under a gesture on a 底片 mark: the full render carries the mark at its old place.)
                HDRPlacedImage(image: GamutProof.shared.proofed(d.image, gamutProof), rect: d.rect)
                    .allowsHitTesting(false)
            }
        }
        #endif
        .overlay {
            if allowsOriginalHold, let page = model.openSession(frame.id) {
                #if SPK_ENGINE
                let detail = fullView?.detail != nil && clock.rest.zoom > 1.01
                #else
                let detail = false
                #endif
                LUTAuditionCanvas(session: page, pointSize: pointSize, zoom: clock.rest.zoom,
                                  available: !showsSplit && !requestsOriginal && !detail && clock.atRest && scenePhase == .active)
                    .id(ObjectIdentifier(page))
            }
        }
        // The frame's Enable HDR, on every picture of the develop drawn here (`HDRImage`): its
        // session's curve, as the engine said it with the develop (`OpenFrameSession.hdr`). The original is never HDR.
        .environment(\.hdrLook, HDRLook.of(frame.filmed(edit), model.openSession(frame.id)?.hdr))
        .environment(\.canvasPictures, pictures)
        #if DEBUG && SPK_ENGINE
        .environment(\.pageCanvas, allowsOriginalHold)
        #endif
    }

    #if SPK_ENGINE
    /// The page's full render, where a page holds this frame (`OpenFrameSession.fullView`).
    private var fullView: FullView? { allowsOriginalHold || onPageable != nil ? model.openSession(frame.id)?.fullView : nil }

    /// What the full render's detail is made again for, once the picture rests.
    private struct DetailKey: Equatable {
        var at: CanvasViewport
        var area: CGSize
        var adjustments: Adjustments
        var layers: LocalLayers?
        var marks: WatermarkComposite.Laid?
        var ready: Bool
        var held: Bool
        var moving: Bool
        var showsOriginal: Bool
    }

    /// The label over the picture while the zoom waits on the full render.
    private var fullSizeWords: String? {
        guard let fullView, !displaysOriginal, clock.rest.zoom > 1.01 else { return nil }
        switch fullView.state {
        case .rendering(let f):
            let done = "\(Int((f * 100).rounded()))%"
            return L("Developing full size · \(done)")
        case .waiting(let why): return L(shown: why)
        case .failed: return L("Full size unavailable")
        case .ready: return fullView.detail == nil ? nil : L("Full size")
        case .off: return nil
        }
    }

    /// The part of the finished picture on screen, and the screen's pixels it
    /// covers: normalised, top-left origin, through Edit's crop where there is one.
    private func detailAsk(room: CanvasRoom, at rect: CGRect? = nil) -> FullView.Ask? {
        let area = room.area, shown = rect ?? clock.restShown(in: room)
        let visible = shown.intersection(CGRect(origin: .zero, size: area))
        guard !visible.isNull, visible.width >= 1, visible.height >= 1, shown.width > 0, shown.height > 0 else { return nil }
        // On the picture as shown: Edit's crop's cut, or the finished picture itself.
        let n = CGRect(x: (visible.minX - shown.minX) / shown.width, y: (visible.minY - shown.minY) / shown.height,
                       width: visible.width / shown.width, height: visible.height / shown.height)
        var rect = n
        var perUnit = CGSize(width: shown.width * pixelsPerPoint, height: shown.height * pixelsPerPoint)
        if !frame.isPair, !edit.printCrop.isIdentity {
            let base = DevelopedFrameView.finishedSize(frame: frame, edit: edit, model: model, developed: developed)
            let g = edit.printCrop.onFinished(base)
            let out = g.outputSize(for: base), t = g.outputToSourceTransform(imageSize: base)
            let corners = [CGPoint(x: n.minX, y: n.minY), CGPoint(x: n.maxX, y: n.minY), CGPoint(x: n.minX, y: n.maxY), CGPoint(x: n.maxX, y: n.maxY)]
                .map { CGPoint(x: $0.x * out.width, y: $0.y * out.height).applying(t) }
            let xs = corners.map(\.x), ys = corners.map(\.y)
            rect = CGRect(x: xs.min()! / base.width, y: ys.min()! / base.height,
                          width: (xs.max()! - xs.min()!) / base.width, height: (ys.max()! - ys.min()!) / base.height)
            perUnit = CGSize(width: perUnit.width * base.width / max(out.width, 1), height: perUnit.height * base.height / max(out.height, 1))
        }
        rect = rect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !rect.isNull, rect.width > 0, rect.height > 0 else { return nil }
        let pixels = PixelSize(width: max(1, Int((rect.width * perUnit.width).rounded(.up))),
                               height: max(1, Int((rect.height * perUnit.height).rounded(.up))))
        return FullView.Ask(rect: rect, pixels: pixels, adjustments: edit.adjustments, layers: detailLayers, marks: detailMarks)
    }

    /// The edit's 成片 layers as the zoom's pass takes them (`AppServices.finishedLayers`, memoised there).
    private var detailLayers: FinishedLayers? { edit.editPassActs ? model.finishedLayers(frame, edit: edit) : nil }

    /// The photograph's 成片 watermarks as the zoom's part draws them: none while the canvas draws them itself (a
    /// watermark's row picked, `OpenFrameSession.watermarkOverlayLive`).
    private var detailMarks: WatermarkComposite.Laid? {
        model.openSession(frame.id)?.watermarkOverlayLive == true ? nil : WatermarkComposite.Laid(edit, isComposite: frame.isComposite)
    }
    #endif

    /// The picture's shape: the film's canvas when it wears a film, else the
    /// picture's cut. Comparing shows the develop's shape.
    private var aspect: CGFloat {
        CGFloat(DevelopedFrameView.shownAspect(frame: frame, edit: edit, model: model,
                                               showsOriginal: !allowsOriginalHold && showsOriginal && !showsSplit, developed: developed))
    }

    static var fitInset: CGFloat {
        // Mac (the owner, 2026-10-27): an even small inset round the picture at the fit — the library
        // viewer's 12 Mac points (its `pt(12)` on a Mac-point page), in this page's scene points.
        (12 * 10 / 9 / InterfaceScale.padTarget).rounded()
    }

    private func fitSize(in whole: CGSize) -> CGSize {
        let inset = Self.fitInset
        let area = CGSize(width: max(whole.width - inset * 2, 1), height: max(whole.height - inset * 2, 1))
        // The picture's own shape, not whole points of it: a side rounded to a point put what is laid by the picture's
        // rect a fraction of a point off at the fit, and as many times that as the zoom.
        let a = max(aspect, 0.0001)
        return area.width / max(area.height, 1) > a
            ? CGSize(width: area.height * a, height: area.height)
            : CGSize(width: area.width, height: area.width / a)
    }

    /// How much more of the source a cut needs decoded than a whole frame:
    /// a quarter of the frame shown at the fit needs the source at twice the
    /// size (`CroppedPicture.maxPixel` multiplies by the same).
    private var cropZoom: CGFloat {
        let g = edit.geometry
        return min(1 / max(min(g.crop.width, g.crop.height), 0.1), 4)
    }

    /// The preview copy's pixels over the fit's, for the cut shown: the zoom
    /// at which one of its pixels is one of the screen's.
    private func previewOverFit(fit: CGSize) -> CGFloat {
        // The develop's decode: a cropped frame's is larger than its preview (`previewDevelopLongEdge`).
        let px = CGFloat(frame.previewDevelopLongEdge(edit))
        let fitPx = max(fit.width, fit.height) * max(pixelsPerPoint, 1)
        return px / max(fitPx * cropZoom, 1)
    }

    /// 100 %: one of the original's pixels per pixel of the screen, where the
    /// page can show them (`FullView`: an export's size at Full, so never past
    /// this device's cap); else one of the preview copy's. Where the canvas is already
    /// there at the fit, 1.5×, so the double tap always goes somewhere.
    private func hundredZoom(fit: CGSize) -> CGFloat {
        if stopsAtPreviewPixels { return max(1, previewOverFit(fit: fit)) }
        return CanvasZoom.actual(own: previewOverFit(fit: fit) * fullOverPreview)
    }

    /// The zoom at which one of the original's own pixels is one of the screen's: what the readout and the stops count by,
    /// whether or not this canvas can show those pixels. An Export proof's original is the file it proves.
    private func ownZoom(fit: CGSize) -> CGFloat {
        let own = CGFloat(frame.originalSize.longEdge) / CGFloat(max(frame.previewDevelopLongEdge(edit), 1))
        return max(previewOverFit(fit: fit) * (stopsAtPreviewPixels ? 1 : own), 0.0001)
    }

    /// How many of the original's pixels — as an export at Full has them —
    /// there are to one of the preview copy's: 1 where the page shows the preview only.
    private var fullOverPreview: CGFloat {
        #if SPK_ENGINE
        guard fullView != nil, FullView.hasMore(frame), frame.previewSize.longEdge > 0 else { return 1 }
        let own = CGFloat(frame.originalSize.longEdge) / CGFloat(max(frame.previewDevelopLongEdge(edit), 1))
        let cap = min(1, (DevicePolicy.current.developCapMegapixels / max(frame.originalSize.megapixels, 0.01)).squareRoot())
        return max(1, own * CGFloat(cap))
        #else
        return 1
        #endif
    }

    /// The decode never goes past the preview copy's own pixels, whatever
    /// the zoom (RAM first: a 48 MP original is not decoded whole to zoom
    /// into it). Past that the picture is drawn larger than it was decoded.
    private func decodeCap(fit: CGSize) -> CGFloat { max(0.5, previewOverFit(fit: fit)) }

    /// The largest zoom: 200 % of the original's pixels (`CanvasZoom.top`), or the preview's own where it stops there.
    private func maxZoom(_ fit: CGSize, hundred: CGFloat) -> CGFloat { stopsAtPreviewPixels ? hundred : CanvasZoom.top(own: ownZoom(fit: fit)) }

    /// Decoded in steps of two, so a pinch does not ask for a decode at every size.
    private static func decodeStep(_ z: CGFloat) -> CGFloat {
        z <= 1 ? 1 : pow(2, ceil(log2(z)))
    }

    private var zoomText: String {
        let zoom = clock.rest.zoom
        return abs(zoom - 1) < 0.01 ? L("Fitted") : L("Zoomed \(Int((zoom * 100).rounded())) percent of fit")
    }

    // MARK: the gestures

    /// The canvas's way home, or none under Reduce Motion: a cut.
    private var curve: CanvasCurve? { calm ? nil : CanvasMotion.settle }

    /// Where the pointer is, for a zoom asked by a key: over the picture, there; else nil, the canvas's middle.
    private func pointer(in room: CanvasRoom) -> CGPoint? {
        guard let p = place.pointer, clock.shown(in: room).contains(p) else { return nil }
        return p
    }

    /// The decode for a zoom asked for: up at once, so the sharper picture is on its way before the zoom lands; down only
    /// once it has (`onChange(of: atRest)`), so nothing goes soft while it is still large.
    private func decode(for z: CGFloat, top: CGFloat) {
        let step = min(Self.decodeStep(z), top)
        if step > decodeZoom { decodeZoom = step }
    }

    /// A gesture lifted: back inside the bounds with the speed it had, and the decode for this size. A pinch and a drag
    /// stay where they are put: their speed counts only past an edge, where it is on its way back already. (A pinch ran on by up
    /// to ×1.13 until 2026-12-24: AppKit gives a scroll a momentum and a magnification none.)
    private func letGo(room: CanvasRoom, hundred: CGFloat, about anchor: CGPoint? = nil) {
        pinchBase = nil
        dragBase = nil
        let top = maxZoom(room.fit, hundred: hundred)
        let lifted = clock.release()
        let at = clock.now, middle = CGPoint(x: room.area.width / 2, y: room.area.height / 2), point = anchor ?? middle
        var to = at
        // A pinch let go a hair past fit looks fitted, and would keep the
        // pager's swipe from turning the page: it is fit.
        if to.zoom < 1.05 { to = .fit }
        to.zoom = min(to.zoom, top)
        if to.zoom != at.zoom, to.zoom > 1 { to.offset = room.keeping(point, from: at, to: to.zoom) }
        to = room.clamped(to)
        // What of the speed goes home; none of it goes further out.
        clock.go(to: to, curve, about: point, in: room, speed: CanvasLift.homing(lifted, from: at, to: to))
        decode(for: to.zoom, top: top)
    }

    /// The picture in a hand that zooms it: about `anchor`, from where it is, and never off its bounds on the way. (Until
    /// 2026-12-24 only the end was held inside: a pinch out from a corner took the picture off to a side, and it jumped home
    /// as the fingers lifted.)
    private func zoomed(to z: CGFloat, about anchor: CGPoint, room: CanvasRoom) {
        clock.put(room.clamped(CanvasViewport(zoom: z, offset: room.keeping(anchor, from: clock.now, to: z))))
    }

    /// UIKit's pinch, for a Mac whose AppKit monitor could not be made.
    private func pinch(room: CanvasRoom, hundred: CGFloat) -> some Gesture {
        MagnifyGesture()
            .updating($pinchIsActive) { _, active, _ in active = !MacScrollMonitor.shared.hearsPinch }
            .onChanged { v in
                let area = room.area
                if pinchBase == nil {
                    // Over the picture itself; and only where AppKit's own events of it cannot be had (`scrolled` has those).
                    guard !MacScrollMonitor.shared.hearsPinch, place.open(at: v.startLocation) else { return }
                    pinchFrom = v.magnification
                    if dragOwner != nil { dragOwner = .picture }
                    clock.hold()
                    pinchBase = clock.now
                    dragBase = nil
                }
                guard let base = pinchBase else { return }
                let z = CanvasZoom.scale(base: base.zoom, magnification: v.magnification / max(pinchFrom, 0.01), limit: maxZoom(room.fit, hundred: hundred))
                let anchor = CGPoint(x: v.startAnchor.x * area.width, y: v.startAnchor.y * area.height)
                zoomed(to: z, about: anchor, room: room)
            }
            .onEnded { v in
                // UIKit tells of an end late: by then `pinchBase` may be the next pinch's, AppKit's.
                guard !MacScrollMonitor.shared.hearsPinch, pinchBase != nil else { return }
                let anchor = CGPoint(x: v.startAnchor.x * room.area.width, y: v.startAnchor.y * room.area.height)
                letGo(room: room, hundred: hundred, about: anchor)
            }
    }

    /// A drag pans once there is more picture than area; fitted, it is left
    /// to the pager (or, with no pager, simply ignored: nothing else lives on
    /// the picture).
    private func drag(room: CanvasRoom, hundred: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 3)
            .updating($dragIsActive) { _, active, _ in active = true }
            .onChanged { v in
                if dragOwner == nil {
                    dragOwner = pinchBase != nil ? .picture
                        : (clock.now.zoom <= 1.001 && onPageable != nil ? .page : .picture)
                }
                guard pinchBase == nil else {
                    dragOwner = .picture
                    return
                }
                guard dragOwner == .picture, clock.now.zoom > 1.001 else { return }
                if dragBase == nil {
                    clock.hold()
                    dragBase = (clock.now.offset, v.translation)
                    if spacePans { MacCursor.hand(closed: true); MacSpaceKey.pans() }
                }
                guard let base = dragBase else { return }
                let free = CGSize(width: base.offset.width + v.translation.width - base.translation.width,
                                  height: base.offset.height + v.translation.height - base.translation.height)
                let held = room.clamped(free, zoom: clock.now.zoom)
                // Past an edge the picture follows at a third: the rubber band.
                clock.put(CanvasViewport(zoom: clock.now.zoom, offset: CGSize(width: held.width + (free.width - held.width) * 0.3,
                                                                              height: held.height + (free.height - held.height) * 0.3)))
            }
            .onEnded { _ in
                dragOwner = nil
                guard dragBase != nil else { return }
                letGo(room: room, hundred: hundred)
            }
    }

    /// Space held over a picture whose plain drag is a tool's (a brush, 修复, a watermark's handles): Space shows the
    /// original, and with it the tool stands aside, so the drag is the canvas's — it pans, and once it does the develop is
    /// back under the hand (`MacSpaceKey.pans`).
    private var spacePans: Bool {
        guard allowsOriginalHold, MacSpaceKey.held, model.settings.spaceOriginal == .hold, clock.now.zoom > 1.001,
              let session = model.openSession(frame.id) else { return false }
        return MaskTools.shared.lit != nil || session.repairPick != nil || session.watermarkPick != nil
    }

    /// Fit ↔ 100 %, about the tap (the desktop's double click, `Z`).
    private func doubleTap(room: CanvasRoom, hundred: CGFloat) -> some Gesture {
        SpatialTapGesture(count: 2)
            .onEnded { v in
                changeZoom(to: clock.rest.zoom > 1.01 ? 1 : hundred, about: v.location, room: room, hundred: hundred)
            }
    }

    /// Mac: two fingers moving side by side drag the picture; a pinch, and a mouse's wheel, zoom it about the pointer
    /// (`MacScrollZoom` says which; the owner, 2026-12-23).
    private func scrolled(_ phase: MacScrollZoom.Phase, _ scroll: MacScrollZoom.Scroll, at anchor: CGPoint, room: CanvasRoom, hundred: CGFloat) {
        // A drag has the picture: a scroll that begins under it is not taken up in the middle either, nor a pinch (a finger
        // that drags beside a thumb that rests is one, to the trackpad).
        if phase == .began { scrollHas = pinchBase == nil && dragOwner == nil }
        guard scrollHas else { return }
        if phase == .ended { scrollHas = false }
        switch scroll.kind {
        case .pan: scrollPan(phase, travel: scroll.travel, room: room)
        case .zoom, .pinch: scrollZoom(phase, travel: scroll.travel.height, clicks: scroll.clicks, at: anchor, room: room, hundred: hundred)
        }
        #if DEBUG
        if MacScrollZoom.logs { NSLog("macscroll canvas zoom %.3f at %.1f,%.1f", clock.now.zoom, clock.now.offset.width, clock.now.offset.height) }
        #endif
    }

    /// The picture goes with the fingers, point for point, and stops at its edges: no band past them, and travel against an
    /// edge is dropped as it comes, so a turn back answers at once. Fitted, it has nowhere to go and is not touched.
    private func scrollPan(_ phase: MacScrollZoom.Phase, travel: CGSize, room: CanvasRoom) {
        switch phase {
        case .began:
            scrollTaken = .zero
        case .changed:
            let step = CGSize(width: travel.width - scrollTaken.width, height: travel.height - scrollTaken.height)
            scrollTaken = travel
            // A zoom on its way is not stopped half way: it lands, and the fingers have the picture on the way there.
            guard clock.now.zoom == clock.rest.zoom else { clock.carry(step, in: room); return }
            guard clock.now.zoom > 1.001 else { return }
            if !clock.held { clock.hold() }
            let at = clock.now
            clock.put(room.clamped(CanvasViewport(zoom: at.zoom, offset: CGSize(width: at.offset.width + step.width, height: at.offset.height + step.height))))
        case .ended:
            guard clock.held else { return }
            let speed = clock.release(), lift = CanvasLift.pan(clock.now, speed: calm ? .zero : speed.offset, in: room)
            clock.go(to: lift.to, calm ? nil : CanvasMotion.lift, about: CGPoint(x: room.area.width / 2, y: room.area.height / 2), in: room, speed: lift.speed)
        }
    }

    /// 100 pt of travel is ×1.8. **A wheel's clicks** move where the picture is going, and the picture follows on its own
    /// short curve, taken up again at every click with the speed it has, so a spun wheel is one zoom. It has no band past the
    /// ends: a click there goes nowhere. **A smooth roll** (a mouse's driver that sends precise deltas) has the picture on it,
    /// event by event, and it settles when they end. **A pinch** is the same.
    private func scrollZoom(_ phase: MacScrollZoom.Phase, travel: CGFloat, clicks: Bool, at anchor: CGPoint, room: CanvasRoom, hundred: CGFloat) {
        let top = maxZoom(room.fit, hundred: hundred)
        if clicks {
            if phase == .began { scrollTaken = .zero; clock.holdForWheel() }
            guard phase != .ended else {
                _ = clock.release()
                if clock.rest.zoom < 1.05, clock.rest != .fit { clock.go(to: .fit, curve, about: anchor, in: room) }
                decode(for: clock.rest.zoom, top: top)
                return
            }
            let step = travel - scrollTaken.height
            scrollTaken.height = travel
            guard step != 0 else { return }
            let z = min(max(clock.rest.zoom * exp(step * ScrollSorter.perPoint), 1), top)
            clock.go(to: room.zoomed(clock.now, to: z, about: anchor), calm ? nil : CanvasMotion.chase, about: anchor, in: room)
            return
        }
        switch phase {
        case .began, .changed:
            // From here, whatever it has travelled before (nothing, as it begins).
            if pinchBase == nil { clock.hold(); pinchBase = clock.now; dragBase = nil; scrollOrigin = travel }
            guard let base = pinchBase else { return }
            // The travel spun past the band's stops is not kept: a turn back answers at once.
            let held = CanvasZoom.heldTravel(travel, origin: scrollOrigin, base: base.zoom, limit: top)
            scrollOrigin = held.origin
            let z = CanvasZoom.scale(base: base.zoom, magnification: exp(held.travel * ScrollSorter.perPoint), limit: top)
            zoomed(to: z, about: anchor, room: room)
        case .ended:
            guard pinchBase != nil else { return }
            letGo(room: room, hundred: hundred, about: anchor)
        }
    }

    /// Double tap, the keys and accessibility actions share the same bounded viewport.
    private func changeZoom(to requested: CGFloat, about anchor: CGPoint? = nil, room: CanvasRoom, hundred: CGFloat) {
        if dragOwner != nil { dragOwner = .picture }
        let top = maxZoom(room.fit, hundred: hundred), z = min(max(requested, 1), top)
        let point = anchor ?? CGPoint(x: room.area.width / 2, y: room.area.height / 2)
        clock.go(to: room.zoomed(clock.now, to: z, about: point), curve, about: point, in: room)
        decode(for: z, top: top)
    }
}

#if DEBUG
extension DevelopCanvas {
    /// The page's canvas as it is on the screen now: its frame, zoom and pan **as presented**, whether they are at rest, and
    /// the develop it was handed (`MacTransitionsCheck.leaks`). A check that asks where a zoom went waits for `atRest`.
    struct Probe { var frame: UUID; var zoom: CGFloat; var offset: CGSize; var atRest: Bool; var stamp: String? }
    @MainActor static var probe: Probe? {
        guard let s = seen, let clock = s.clock else { return nil }
        let v = clock.atRest ? s.room.clamped(clock.now) : clock.now
        return Probe(frame: s.frame, zoom: v.zoom, offset: v.offset, atRest: clock.atRest, stamp: s.stamp)
    }
    /// The page's canvas as its body was last made.
    struct Seen { var frame: UUID; var stamp: String?; weak var clock: CanvasClock?; var room: CanvasRoom; var own: CGFloat }
    @MainActor static var seen: Seen?
    /// The zoom at which one of the original's pixels is one of the screen's.
    @MainActor static var own: CGFloat? { seen?.own }
    /// The canvas on the screen has landed, for a check that then reads it.
    @MainActor static func landed(_ seconds: Double = 5) async {
        let end = Date().addingTimeInterval(seconds)
        try? await Task.sleep(for: .milliseconds(20))
        while probe?.atRest == false, Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
    }
    static let checkPan = Notification.Name("spk.check.pan")
}
#endif

/// A half-frame pair on the develop page's picture: where each of its frames
/// is, which layer is picked, and what a touch picks (design/pair v2).
struct PieceMarks {
    /// Each frame's rectangle on the picture shown, normalised with a top-left
    /// origin: the piece's holes, or on its strip the engine's gates
    /// (`OpenFrameSession.frameRects`). Nil while a strip's gates are not known.
    var rects: [HalfFramePair.Side: CGRect]?
    var picked: HalfFramePair.Layer
    var pick: (HalfFramePair.Layer) -> Void

    /// What is under a point of the picture, normalised: a frame's hole, or
    /// the film — between the frames, round them, and everywhere off the picture.
    func layer(at n: CGPoint) -> HalfFramePair.Layer {
        rects?.first { $0.value.contains(n) }.map { HalfFramePair.Layer($0.key) } ?? .film
    }
}

/// The picked layer's white frame: on the frame's own edge, or — for the film
/// — round the whole piece, inside its edge, since the piece runs to the
/// page's own edges. Selection is the white frame, never the accent.
private struct PieceFrame: View {
    let marks: PieceMarks
    /// Where the picture is, in the area.
    let picture: CGRect

    var body: some View {
        let r: CGRect? = {
            guard let side = marks.picked.side else { return picture.insetBy(dx: 1, dy: 1) }
            guard let n = marks.rects?[side] else { return nil }
            return CGRect(x: picture.minX + n.minX * picture.width, y: picture.minY + n.minY * picture.height,
                          width: n.width * picture.width, height: n.height * picture.height)
        }()
        if let r {
            Rectangle().stroke(Theme.selectionFrame, lineWidth: 2)
                .frame(width: max(r.width, 0), height: max(r.height, 0))
                .position(x: r.midX, y: r.midY)
        }
    }
}

/// The split's line, grip and labels, drawn in the area's own points so they
/// stay one point and 30 pt at any zoom (the desktop's `CompareOverlay`).
/// The line and the grip take the drag; the rest of the picture still pans.
struct CompareLine: View {
    /// Where the picture is, in the area.
    let picture: CGRect
    let area: CGSize
    @Binding var split: Double

    static let grip: CGFloat = 15

    var body: some View {
        let x = picture.minX + CGFloat(split) * picture.width
        let y0 = max(0, min(picture.minY, area.height))
        let y1 = max(0, min(picture.maxY, area.height))
        let midY = (y0 + y1) / 2
        ZStack(alignment: .topLeading) {
            Path { p in
                p.move(to: CGPoint(x: x, y: y0))
                p.addLine(to: CGPoint(x: x, y: y1))
            }
            .stroke(Theme.selectionFrame, lineWidth: 1)
            .shadow(color: .black.opacity(0.6), radius: 1)
            grip.position(x: x, y: midY)
            let left = max(picture.minX, 0) + 34
            let right = min(picture.maxX, area.width) - 34
            let labelY = y0 + 16
            if x - left > 24 { label(L("Before")).position(x: left, y: labelY) }
            if right - x > 24 { label(L("After")).position(x: right, y: labelY) }
        }
        .frame(width: area.width, height: area.height)
        // Only a band about the line takes the finger: 48 pt wide, the
        // picture's height on screen.
        .contentShape(Path(CGRect(x: x - 24, y: y0, width: 48, height: max(y1 - y0, 1))))
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { g in
                    guard picture.width > 1 else { return }
                    split = Double((g.location.x - picture.minX) / picture.width).clamped(to: 0...1)
                }
        )
        .accessibilityElement()
        .accessibilityLabel(L("Compare split"))
        .accessibilityValue(L("\(Int((split * 100).rounded())) percent"))
        .accessibilityAdjustableAction { d in
            split = (split + (d == .increment ? 0.05 : -0.05)).clamped(to: 0...1)
        }
    }

    private var grip: some View {
        ZStack {
            Circle().fill(Theme.card.opacity(0.55))
            Circle().strokeBorder(Theme.selectionFrame, lineWidth: 1)
            HStack(spacing: 3) {
                Triangle(left: true).fill(Theme.selectionFrame).frame(width: 5, height: 7)
                Triangle(left: false).fill(Theme.selectionFrame).frame(width: 5, height: 7)
            }
        }
        .frame(width: Self.grip * 2, height: Self.grip * 2)
        .shadow(color: .black.opacity(0.5), radius: 2)
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(Theme.Font.ui(11, .medium))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Theme.card.opacity(0.8), in: Capsule())
            .fixedSize()
    }

    /// The grip's two small pointers, the desktop's `arrowtriangle` glyphs.
    private struct Triangle: Shape {
        let left: Bool
        func path(in r: CGRect) -> Path {
            var p = Path()
            if left {
                p.move(to: CGPoint(x: r.maxX, y: r.minY)); p.addLine(to: CGPoint(x: r.minX, y: r.midY))
                p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
            } else {
                p.move(to: CGPoint(x: r.minX, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX, y: r.midY))
                p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
            }
            p.closeSubpath()
            return p
        }
    }
}

/// The small pill with a chevron that folds the panel under the picture away
/// and brings it back (the desktop's `CollapseTab`, on the status band).
struct CollapseHandle: View {
    let collapsed: Bool
    /// How tall the handle's own ground is: the band it sits on, so that a
    /// finger on the picture above or on the Latitude card below is theirs.
    var height: CGFloat = 34
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            // `fold_pill`: the chevron at the glyph's own size, 8 wide and 1.5 pt.
            Icon(.chevronDown, size: 22, color: Theme.text)
                .rotationEffect(.degrees(collapsed ? 180 : 0))
                .frame(width: 36, height: 18)
                .background(Capsule().fill(Theme.card))
                .frame(width: 44, height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(collapsed ? L("Show the controls") : L("Fold the controls away"))
    }
}
