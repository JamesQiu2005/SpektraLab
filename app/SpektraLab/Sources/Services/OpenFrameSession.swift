//  OpenFrameSession.swift — one frame on the develop page: its edit, and when it renders.
//
//  The desktop's `RenderQueue` idea (what the engine *has* against what the
//  user *wants*, one render for the whole difference), under RFC-036's rules:
//
//  - **There is no live render.** A control's binding follows the finger, so
//    the number beside it is live; a render is a scheduled job.
//  - **Print-side edits** (paper, brightness, filtration, pre-flash) are a
//    reprint from the cached negative — 53-57 ms on the reference device at 2,560 px —
//    so they are asked for as the finger moves, coalesced: one in flight, the
//    latest wins (§3.5, R6).
//  - **Film-side edits** (stock, exposure, placement, effects, white balance,
//    crop) develop the negative again — 203-216 ms — so they are asked for when
//    the finger pauses for 150 ms, or lifts.
//
//  The picture on the page is always the last finished develop: never blank,
//  never half drawn. The status line says what is catching up.
//
//  The edit itself is saved the moment it changes — it is the user's intent,
//  whether or not a render has landed.
//
//  **The Latitude card's reading is this session's too** (`latitude`). It is
//  the engine's own measurement of the frame against its film and paper
//  (`spk_scene_latitude`), asked of the engine's session on this frame once a
//  develop of the page's has landed, and again — a quarter of a second after
//  the last one, so a drag is followed by one reading, not by one a step —
//  whenever a later develop or reprint has. The reading on the card stays
//  while a newer one is on its way, so the card does not blink at every edit.
//
//  **Scene Placement goes through the Fit, always** (RFC-023 §8.3). The two
//  pull-backs are what the user dragged and never reach the wire; the curve
//  the engine renders is what the Fit solved from them, on this frame, against
//  this film and paper. A paper change does not fit again: nothing is
//  re-derived behind the user's back.
//
//  **A ruler's step is solved here, at once** (`placeScene`, 2026-10-07; the
//  desktop's fix of 1.3.2). Each step used to ask the engine for its Fit, and
//  that call waits its turn behind whatever develop is running — the one the
//  step before it started — so the answer came a render late; and a ruler
//  offered every value, though the Fit takes a window of them, and on many
//  frames none at all on the shadow side. The solve is arithmetic on the
//  engine's last measurement of the frame (`ScenePlacement.swift`, held to the
//  engine's own fits by the self-test), so a step lands on a pull-back the Fit
//  takes, its curve is committed in the same call, and the Latitude card
//  follows the finger. **The picture still develops when the finger rests**:
//  a solve is not a render.
//
//  So the edit on the page is always a placement the Fit takes, and the
//  library keeps the edit as it is. The exception is a placement the engine
//  has not solved yet — pasted from another frame, or kept by a build with no
//  engine (`placementNeedsFit`): that one the engine itself solves once the
//  page's develop has landed, and a refusal turns it off with the reason on
//  the panel.
//
//  **Edit's Light, Curve and Colour are not a render** (design/v5 §2, 2026-10-15).
//  They are Layer 2 (`FrameEdit.adjustments`): a pass on the GPU over the
//  picture the page already has (`layer2`, `Layer2Live`), at the display's
//  rate, with no job and nothing asked of the scheduler — their changes owe
//  the picture no develop (`ChangeDescriber.layers` does not see them). They
//  are saved the moment they change, like any edit, and every export bakes
//  them. `beganEdit`, `changeEdit` and `endedEdit` are the rulers' contract
//  without the render; the page is on one of two surfaces (`surface`), and
//  the visit's line in the log says how long it spent on each.

import CoreGraphics
import Foundation
import Observation
import QuartzCore
import UIKit
import os

@MainActor
@Observable
final class OpenFrameSession {
    let frameID: LibraryFrame.ID
    @ObservationIgnored private let library: FrameCatalog
    @ObservationIgnored private let scheduler: RenderQueue
    @ObservationIgnored private let settings: AppSettings
    /// The app's side of the engine; nil in a test that has none.
    @ObservationIgnored private let darkroom: EngineRouter?
    /// The page left an edit its last picture is not of: the frame's kept
    /// develop is to be made again (`AppServices.develop`).
    @ObservationIgnored var onStale: (() -> Void)?
    @ObservationIgnored var onRestoreRevision: ((DevelopRevision) -> Void)?
    /// An edit's 成片 layers as Edit's pass takes them (`AppServices.finishedLayers`, PRD-E): handed to the page's
    /// pass with every edit it is handed. Set by the app's model; handing it hands the edit's layers at once.
    @ObservationIgnored var finishedLayers: (LibraryFrame, FrameEdit) -> FinishedLayers? = { _, _ in nil } {
        didSet { layer2.show(layers: shownLayers(edit)) }
    }
    /// The edit the page's picture was developed from (`landed`): its framing is the one the picture has, which an
    /// edit that moved the crop, the turns or the film edge is ahead of until its develop lands.
    @ObservationIgnored private var pictureOf: FrameEdit?
    #if DEBUG
    /// The edit the page's picture is of, for the performance check (`MacPerfCheck`: how old a shown value is).
    var pictureEdit: FrameEdit? { pictureOf }
    #endif
    /// The 底片 marks the page's picture was developed with (`pictureOf`'s), observed through the picture itself: the
    /// canvas's overlay draws a 底片 mark only while the picture is not of it (`WatermarkCanvasStage`).
    var developedBaseMarks: [WatermarkPlacement] {
        _ = developed
        return pictureOf.map { WatermarkRules.base($0, isComposite: false) } ?? []
    }

    /// `e`'s 成片 layers for the picture the page shows: its layers and Edit's switch, through the framing that picture
    /// was developed with — so a mask never lands on an older picture by a newer crop's matrix (RFC-052 §7).
    /// What Edit's pass lays on the page's picture for `e`: its 成片 layers, and its 成片 watermarks over them
    /// (`WatermarkComposite.Laid`; none while the canvas draws them live, `watermarkOverlayLive`).
    private func showFinished(_ e: FrameEdit) {
        layer2.show(layers: shownLayers(e))
        layer2.show(marks: shownMarks(e))
    }

    /// The photograph's 成片 watermarks as the page's pass lays them (`WatermarkRules.finished`): nil on a pair or a
    /// double, and while a watermark's row is picked — the canvas's overlay draws them then, at the pointer's rate.
    private func shownMarks(_ e: FrameEdit) -> WatermarkComposite.Laid? {
        guard let frame, !watermarkOverlayLive || canvasCovered else { return nil }
        return WatermarkComposite.Laid(e, isComposite: frame.isComposite)
    }

    /// Whether the canvas draws the watermarks itself (a watermark's row picked): the page's picture is then laid
    /// without them, so they are not drawn twice.
    var watermarkOverlayLive = false {
        didSet { if watermarkOverlayLive != oldValue { layer2.show(marks: shownMarks(edit)) } }
    }

    /// A page lies over the canvas and draws this page's picture itself: the Mac's Export page, whose preview is the
    /// page's pass (`MacShownFrame.live`, issue #148). The canvas's overlay is not on screen then, so the pass carries
    /// the 成片 marks even with a watermark's row picked — or the preview of an export would show none of them.
    var canvasCovered = false {
        didSet { if canvasCovered != oldValue { layer2.show(marks: shownMarks(edit)) } }
    }

    private func shownLayers(_ e: FrameEdit) -> FinishedLayers? {
        guard let frame else { return nil }
        var on = pictureOf ?? e
        on.layers = e.layers
        on.adjustments = e.adjustments
        return finishedLayers(frame, on)
    }
    /// The frame's history (PRD-F §3.1): 256 steps, the states around the cursor held, the rest in the store.
    private var history = EditHistory<DevelopRevision>()
    private var historyBefore: DevelopRevision?
    @ObservationIgnored private var replayingHistory = false
    /// The app's line to the history store (`attachHistory`); nil keeps this session's history in memory alone: a
    /// session no store was given (a test), or one the store refused (a newer build's file, PRD-F §3.5).
    @ObservationIgnored private var historyLine: EditHistoryLine?
    /// The frame's history is being read as the page opens (≤ 10 ms, off the main actor): Undo and Redo wait,
    /// greyed, until it lands. A step made meanwhile is kept and laid on what was read (`historyLanded`).
    private(set) var historyLoading = false
    @ObservationIgnored private var recordedWhileLoading: [(before: DevelopRevision, after: DevelopRevision)] = []
    /// An Undo or Redo pressed before the history landed, or past the states held: made once they are read.
    @ObservationIgnored private var historyWaiting: [Int] = []
    /// States past the window are being read for an Undo or Redo that reached them (greyed meanwhile).
    private(set) var historyReading = false
    /// Counts the history's changes of shape (a step, a Clear): a read that was out across one is of numbers the
    /// history has since given to other states, and is dropped.
    @ObservationIgnored private var historyTurn = 0
    /// The origin and label of the step the current transaction will make (`recording`); nil is a develop step,
    /// named by `HistoryLabels.develop`.
    @ObservationIgnored private var stepNote: (origin: HistoryOrigin, label: HistoryLabel)?
    /// A step of this pair or double changed member photographs' decodes: their decodes before it, by id. The app
    /// records a `composite` step on each member (`AppServices.recordMembers`, PRD-F §3.3).
    @ObservationIgnored var onMembersChanged: (([UUID: DecodeSettings]) -> Void)?
    /// How many states either side of the cursor a session holds and reads at a time (PRD-F §5).
    static let historyRadius = 8
    #if DEBUG
    /// Each `recordHistory` on the main actor, in milliseconds: the snapshot, the diff, the label and the hand-off
    /// (PRD-F §5's ≤ 1 ms), for `--history-check`.
    static var recordMillis: [Double] = []
    #endif

    /// What the controls bind to. Set it through `change`, so the session sees it.
    private(set) var edit: FrameEdit
    /// What the last finished render was made from.
    @ObservationIgnored private var rendered: FrameEdit
    /// A half-frame pair: the piece the last finished render was made from.
    /// The piece is the library's (`LibraryFrame.pair`), changed through
    /// `AppServices.changePair`; what a change of it owes the picture is told
    /// from this (`HalfFramePair.changes`).
    @ObservationIgnored private var renderedPair: HalfFramePair?
    /// A double exposure's piece the last develop that landed was of (`DoubleExposure.developed`: its
    /// readings left out), as `renderedPair` is a pair's.
    @ObservationIgnored private var renderedDouble: DoubleExposure?
    /// **A double exposure's layer picked** (PRD-D §3.6, the 图层 panel's rows: 胶片 on top, then 上层 · 下层):
    /// the whole, or one exposure. What Decode's white balance, an exposure's own stops and its place are
    /// about (`DoubleExposure.decodePosition(on:)`). `.film` for a photograph and a pair.
    private(set) var doubleLayer = DoubleExposure.Layer.film
    /// **The exposure shown alone** (the review's R9, the panel's eye per exposure row): nil shows the
    /// double. The page's state, not the piece's: nothing is kept or undone (`AppServices.showAlone`).
    var alone: DoubleExposure.Position?
    /// A half-frame pair: the layer the page's controls are about — the film,
    /// or one of its frames (`pick`). The desktop's `Session.pairLayer`.
    private(set) var layer = HalfFramePair.Layer.film
    /// A half-frame pair on its strip: where the engine put each frame's gate
    /// on the canvas of the develop that last landed (`frameRects`).
    private var gates: [HalfFramePair.Side: CGRect]?
    /// Process (the developed picture) or Original (the frame as decoded).
    var showsOriginal = false
    /// The page's own develop: the last one the engine finished for it, in
    /// memory. Nil until the first lands — the page shows the frame's kept
    /// develop until then — and with an engine that makes no picture.
    private(set) var developed: DevelopedPicture?
    @ObservationIgnored private var developedImage: UIImage?
    @ObservationIgnored private var opened = false
    /// The neutral-grey eyedropper that is waiting for a click on the picture, if one is (`NeutralPick`,
    /// `pickNeutral(at:)`, 2026-11-11). Nil when no eyedropper is out.
    var neutralPick: NeutralPick.Target?

    /// Only the accepted enlarger settings persist. A point belongs to this visit and this crop.
    struct GradeAnchor {
        let point: CGPoint
        let light: Double
        let manual: Double
    }
    private(set) var gradeAnchor: GradeAnchor?
    private(set) var proposedGrade: FilmParams?
    @ObservationIgnored private var gradeTask: Task<Void, Never>?

    func anchorGrade(at point: CGPoint, image: CGImage) {
        guard let frame, let darkroom, !frame.isComposite, edit.appliesFilm,
              StockCatalog.shared.isSilverPrint(edit.params), !edit.params.digitalIntermediate,
              let stamp = darkroom.stamp(frame, edit: edit, longEdge: frame.previewDevelopLongEdge(edit)),
              developed?.stamp == stamp, !showsOriginal else {
            neutralNote = L("The picture is still developing")
            return
        }
        guard let light = GradeExposure.lightness(image, at: point), (1...99).contains(light) else {
            neutralNote = L("Choose a midtone away from black or white")
            return
        }
        clearGrade()
        gradeAnchor = GradeAnchor(point: point, light: light, manual: edit.params.printBrightnessStops)
    }

    private func cancelGradeProposal() {
        gradeTask?.cancel()
        gradeTask = nil
        proposedGrade = nil
    }

    private func clearGrade() {
        cancelGradeProposal()
        gradeAnchor = nil
        if neutralPick == .grade { neutralPick = nil }
    }

    func unlockGrade() {
        guard let anchor = gradeAnchor else { return }
        clearGrade()
        change { $0.params.printBrightnessStops = anchor.manual }
    }

    func proposeGrade(_ path: WritableKeyPath<FrameEdit, Double>, value: Double) {
        guard let anchor = gradeAnchor, let frame, let darkroom, opened,
              let stamp = darkroom.stamp(frame, edit: edit, longEdge: frame.previewDevelopLongEdge(edit)) else { return }
        gradeTask?.cancel()
        let before = edit
        var next = before
        next.params = proposedGrade ?? before.params
        next[keyPath: path] = value
        proposedGrade = next.params
        neutralNote = nil
        let scheduler = self.scheduler
        gradeTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            let result = await darkroom.gradeExposure(frame: frame, edit: next, at: anchor.point,
                                                     target: anchor.light, start: anchor.manual, scheduler: scheduler)
            guard !Task.isCancelled, let self else { return }
            guard self.opened, self.edit == before, let current = self.frame, current.edit == frame.edit,
                  darkroom.stamp(current, edit: before, longEdge: current.previewDevelopLongEdge(before)) == stamp else {
                self.clearGrade()
                return
            }
            self.proposedGrade = nil
            self.gradeTask = nil
            guard case let .matched(stops) = result else {
                self.neutralNote = result == .limit ? L("Midtone outside the brightness range") : L("Could not match the midtone")
                return
            }
            next.params.printBrightnessStops = stops
            self.change { $0.params = next.params }
            self.gradeAnchor = anchor
        }
    }
    /// What the last pick came to, for the canvas's line: "Neutral at 5,240 K, tint +6", or why none was set.
    var neutralNote: String?
    /// The page's own develop as a picture, for the print's eyedropper: what Layer 2 is applied to.
    var developedCGImage: CGImage? { developedImage?.cgImage }

    /// What the Latitude card draws: the engine's measurement of this frame
    /// against its film and paper. In the drawings' own library — whose frames
    /// no engine develops — it is the drawing's reading.
    private(set) var latitude: LatitudeReading
    @ObservationIgnored private var measuring: Task<Void, Never>?
    /// How long after a develop the card is measured again: a drag lands a
    /// render a step, and the reading only has to follow the one that settles
    /// (the desktop's own quarter second).
    static let latitudePause = 0.25

    /// The engine's last measurement of this frame, and the edit it is of with
    /// its placement taken out: Scene Placement moves neither what the film and
    /// paper hold nor where the scene sits (the engine probes the one with the
    /// curve off and reads the other before it), so a ruler's step is solved on
    /// this for as long as nothing else of the picture has changed.
    private var measured: (reply: SceneLatitudeReply, of: FrameEdit, piece: HalfFramePair?)?
    /// The ruler last under a finger on this page: whose end the panel's line
    /// speaks of first (`ScenePlacement.panel`).
    private var placementMoved: PlacementSide?
    /// Why the engine refused a pasted placement; said until a ruler moves.
    private var pastedNote: PlacementNote?
    /// The engine's Fit of a pasted placement, on its way.
    @ObservationIgnored private var fitting: Task<Void, Never>?
    /// Counts the edits that changed the picture under the placement: a reply
    /// that was out across one is not of the picture it was asked of.
    @ObservationIgnored private var turns = 0
    @ObservationIgnored private let log = Logger(subsystem: "com.spektralab.mac", category: "placement")

    @ObservationIgnored private var pause: Task<Void, Never>?
    @ObservationIgnored private var dragging: ParamLayer?
    /// The job on its way, and the edit it is of. The same edit is not asked
    /// for twice: a finger that lifts while the develop its pause started is
    /// still running would otherwise submit that develop again, and the
    /// scheduler would cancel the one in flight for it — the same picture,
    /// twice the wait (seen in the simulator, 2026-10-05: a develop 0.37 s in,
    /// cancelled and run again from the start).
    @ObservationIgnored private var asked: (id: UUID, target: FrameEdit, piece: HalfFramePair?, double: DoubleExposure?)?
    /// What the pixels of the last job asked for start from, and of the last
    /// one that finished (`EngineRouter.sourceKey`). A job whose own differs —
    /// another cut for a film edge, another white balance of a RAW — opens
    /// the frame again in the engine, and is priced as a job that decodes.
    /// Both are held because neither says what the engine has: a job that
    /// gave way may or may not have opened its frame first. A job is priced
    /// as opening unless both agree with it.
    @ObservationIgnored private var askedSource: String?
    /// The last develops asked for, by the stamp their pictures come with (`landed`): which edit a picture is of, without
    /// making every candidate's stamp again on the main actor at each landing.
    @ObservationIgnored private var sentLately: [(stamp: String, target: FrameEdit)] = []
    @ObservationIgnored private var renderedSource: String?
    /// How long a finger must rest before a film-side edit develops (§3.5).
    static let filmSidePause = 0.15
    /// The pages working through this session: the develop page, and the Film
    /// Edge flow when it is presented over it. The last to leave closes it.
    @ObservationIgnored private var holders = 0
    /// The frame's original stays in Photos and is being brought here: the
    /// page's picture is asked for when it has come (`bring`).
    private var bringing: Task<Void, Never>?
    /// Layer 2 on this page: the picture with Edit's Light, Curve and Colour,
    /// and the histogram the Curve draws behind it.
    @ObservationIgnored let layer2 = Layer2Live()
    /// The histogram of this page's HDR picture, where its Enable HDR is on (`HDRZoneView.swift`): one set of
    /// counts for the histogram panel and Edit's curve, which on the Mac are on screen together.
    @ObservationIgnored let hdrZone = HDRZoneModel()
    #if SPK_ENGINE
    /// The page zoomed past its preview: the frame's render at full size (`FullDetail.swift`).
    @ObservationIgnored let fullView: FullView
    #endif
    /// Which surface the page shows: the top bar's Develop | Edit (design/v5 §1).
    var pageNavigation = DevelopPageNavigation()
    var surface: DevelopSurface { pageNavigation.surface }
    /// A finger is on one of Edit's Light, Curve or Colour controls.
    @ObservationIgnored private var editing = false
    /// Why the original could not be brought, for the line under the picture.
    private var notBrought: String?

    init(frameID: LibraryFrame.ID, library: FrameCatalog, scheduler: RenderQueue, settings: AppSettings,
         darkroom: EngineRouter? = nil) {
        self.frameID = frameID
        self.library = library
        self.scheduler = scheduler
        self.settings = settings
        self.darkroom = darkroom
        #if SPK_ENGINE
        fullView = FullView(frameID: frameID, library: library, scheduler: scheduler, darkroom: darkroom)
        #endif
        // The edit as the page takes it: a slide scanned, and the film's long
        // edge the one this photograph makes — a frame kept by a build before
        // 2026-10-09 carries 36 mm whatever its shape, and its page's size
        // cards would say otherwise. (The library's read leaves that length
        // alone: every host photograph is 4:3, and all of them would develop
        // again at launch.)
        let kept = library.frame(frameID)
        let current = kept.map(Self.pageEdit(of:)) ?? .default
        if let pair = kept?.pair {
            // A hole still empty is what the page is about first: it asks for its frame.
            if pair.isFilled || (pair.left == nil && pair.right == nil) { layer = .film }
            else { layer = pair.left == nil ? .left : .right }
        }
        edit = current
        rendered = current
        renderedPair = kept?.pair
        renderedDouble = kept?.double?.developed
        latitude = Self.unmeasured(darkroom)
        lensResolution = kept.flatMap { Self.lensNow($0, edit: current) }
        layer2.show(adjustments: current.drawnAdjustments)
        layer2.show(picture: Layer2Live.picture(for: kept, developed: nil, edit: current))
        layer2.show(marks: kept.flatMap { WatermarkComposite.Laid(current, isComposite: $0.isComposite) })
        // Its 成片 layers follow once the app hands the resolver (`finishedLayers`, set just after this).
        let placement = current.params.sceneLatitude
        // Pull-backs that were never solved — dragged in a build with no engine,
        // which kept them as numbers — wait for this frame's Fit, as pasted ones do.
        if darkroom?.makesPictures == true, !placement.active,
           placement.highlightPullBack > 0 || placement.shadowPullBack > 0 {
            edit.placementNeedsFit = true
        }
    }

    /// A frame's edit as its page takes it (the session's `edit` at its start, and every edit it commits): held
    /// to its photograph (`FrameEdit.held`); a half-frame pair's look with no cut and no film edge of a frame's own
    /// (`FrameEdit.asPairLook`), held to its piece — where the second frame begins, a placement shown that is of a
    /// frame that is there (`HalfFramePair.hold`); a double exposure's with no cut and no framing of its own
    /// (`FrameEdit.asDoubleLook`). What a history state of a frame with no page open is made of too, so the two
    /// compare (`revision(of:darkroom:)`).
    static func pageEdit(of frame: LibraryFrame) -> FrameEdit {
        var current = frame.edit.held(to: frame.originalSize)
        if let pair = frame.pair {
            current = current.asPairLook
            pair.hold(&current.params)
        }
        if frame.isDouble { current = current.asDoubleLook }
        return current
    }

    /// A frame's history state as a page would snapshot it (`historySnapshot`), for a frame with no page open:
    /// its page's edit, its piece, and its member photographs' decodes.
    static func revision(of frame: LibraryFrame, darkroom: EngineRouter?) -> DevelopRevision {
        DevelopRevision(edit: pageEdit(of: frame), pair: frame.pair,
                        sourceDecodes: memberDecodes(pair: frame.pair, double: frame.double, darkroom: darkroom), double: frame.double)
    }

    /// The decodes of a pair's or a double's photographs, as the library holds them, by id.
    private static func memberDecodes(pair: HalfFramePair?, double: DoubleExposure?, darkroom: EngineRouter?) -> [UUID: DecodeSettings] {
        var decodes: [UUID: DecodeSettings] = [:]
        if let pair, let darkroom {
            for source in darkroom.held(by: pair).values { decodes[source.id] = source.edit.decode }
        }
        if let double, let darkroom {
            for source in darkroom.held(by: double).values { decodes[source.id] = source.edit.decode }
        }
        return decodes
    }

    /// Whether the card's reading is the engine's measurement of this frame.
    /// False in the drawings' own library, where it is the drawing's.
    var measuresLatitude: Bool { darkroom?.makesPictures ?? false }

    /// The card before anything has been measured: waiting for the page's
    /// develop where the engine runs; the drawing's reading in the drawings'
    /// own library; and where the engine should be running and is not, nothing
    /// — a drawing is not passed off as this frame's measurement.
    private static func unmeasured(_ darkroom: EngineRouter?) -> LatitudeReading {
        guard let darkroom else { return .measured(.developDemo) }
        if darkroom.makesPictures { return .waiting }
        return darkroom.failure == nil ? .measured(.developDemo) : .unavailable(L("Not measured"))
    }

    var frame: LibraryFrame? { library.frame(frameID) }
    /// The page's edit as its frame develops it, and whether that is with the film (`LibraryFrame.filmed`): on a double or
    /// a pair always. What every control of the film's asks.
    var filmedEdit: FrameEdit { edit.appliesFilm ? edit : frame?.filmed(edit) ?? edit }
    var appliesFilm: Bool { edit.appliesFilm || frame?.isComposite == true }
    /// Whose lens correction this frame's decode is, with which distortion, as a word (`LensResolution.geometryWord`):
    /// "" but where the app corrects it itself. With `edit.decode.lensCorrection`, the decode geometry a mask is made on
    /// (`MaskMadeOn`). Read through `lensResolution`, so a view that shows it follows the resolution when it settles.
    var lensWord: String {
        _ = lensResolution
        guard let frame else { return "" }
        return LensCorrection.geometryWord(source: frame.developSource, fileName: frame.fileName, decode: edit.decode,
                                           isRAW: frame.developsFromRAW)
    }

    // MARK: 镜头校正 (lens correction)

    /// The open photograph's lens correction as resolved (`LensResolver`): who corrects it, with what, which of its
    /// controls are live (`adjustsDistortion`, `adjustsLightFalloff`, `adjustsHideDistortedAreas`) and why
    /// (`why.text`). Nil for a pair, a double, a picture that is not a RAW and a frame with nothing to develop from:
    /// their photographs' own are resolved as each is decoded. Provisional (`settled` false) until the page's first
    /// develop has landed and the frame has been resolved (`resolveLens`); then again after every lens change.
    private(set) var lensResolution: LensResolution?
    /// The lenses of the database the 配置文件 popup recommends for this frame, best first (`LensDatabase.recommended`:
    /// `.exif`, `.name`, `.similar`); none for a file already corrected (an Apple ProRAW), and none without a database.
    private(set) var recommendedLenses: [LensDatabase.Recommendation] = []
    @ObservationIgnored private var resolvingLens: Task<Void, Never>?

    /// 镜头校正 on or off (off is the popup's "none").
    func setLensCorrection(_ on: Bool) { change { $0.decode.lensCorrection = on } }
    /// 配置文件: nil is automatic, else a lens of the database (`LensDatabase.Lens`: its `key` and `name`).
    func setLensProfile(_ pick: DecodeSettings.LensPick?) { change { $0.decode.lensProfile = pick } }
    func setLensProfile(_ lens: LensDatabase.Lens?) { setLensProfile(lens.map { DecodeSettings.LensPick(key: $0.key, name: $0.name) }) }
    /// 畸变, 0–100. A drag is one history step: the panel brackets it with `began(.shoot)` … `ended()`, as every slider.
    func setLensDistortion(_ amount: Double) { change { $0.decode.lensDistortion = Self.lensAmount(amount) } }
    /// 光衰减, 0–100 (a drag as 畸变's).
    func setLensLightFalloff(_ amount: Double) { change { $0.decode.lensLightFalloff = Self.lensAmount(amount) } }
    /// 隐藏畸变区域.
    func setLensHideDistortedAreas(_ on: Bool) { change { $0.decode.lensHideDistortedAreas = on } }

    private static func lensAmount(_ v: Double) -> Double {
        min(max(v.isFinite ? v : 0, DecodeSettings.lensAmountRange.lowerBound), DecodeSettings.lensAmountRange.upperBound)
    }

    /// A RAW photograph whose file the black repair has not measured yet this session (`RawBlack.resolved`).
    private var blackUnresolved: Bool {
        guard let frame, frame.developsFromRAW, !frame.isComposite, let source = frame.developSource else { return false }
        return !RawBlack.resolved(source)
    }

    /// The frame's lens correction resolved as it stands (`EngineRouter.resolveLens`: every file a develop of it reads),
    /// off the main actor; `lensResolution` and `recommendedLenses` follow. Where the answer is another picture than the one the
    /// page asked for (Core Image's support that changes nothing, a database match), the frame is developed again.
    func resolveLens() {
        guard let frame else { return }
        lensResolution = Self.lensNow(frame, edit: edit)
        resolvingLens?.cancel()
        guard let darkroom, let source = frame.developSource, frame.developsFromRAW || frame.isComposite else { return }
        let fields = edit.decode.lensFields
        let single = !frame.isComposite && frame.developsFromRAW
        resolvingLens = Task { [weak self] in
            let moved = await darkroom.resolveLens(frame)
            let lenses = single ? await LensResolver.recommended(for: source) : []
            guard let self, !Task.isCancelled, self.edit.decode.lensFields == fields, let now = self.frame else { return }
            self.lensResolution = Self.lensNow(now, edit: self.edit)
            self.recommendedLenses = lenses
            if moved { self.sourceChanged() }
        }
    }

    private static func lensNow(_ frame: LibraryFrame, edit: FrameEdit) -> LensResolution? {
        guard !frame.isComposite, frame.developsFromRAW, let source = frame.developSource else { return nil }
        return LensResolver.current(source, fileName: frame.fileName, decode: edit.decode)
    }

    // MARK: who holds it

    /// A page holds this session: `AppServices.session(for:)` hands the same one
    /// to the next page that asks for this frame.
    var isHeld: Bool { holders > 0 }
    /// More than one page holds it: the one leaving is not the last.
    var isHeldElsewhere: Bool { holders > 1 }

    /// A page has taken the session up.
    func enter() {
        if holders == 0 {
            let now = Date()
            visit = Visit(began: now, edit: edit, settled: edit, pair: pair, settledPair: pair, clock: SurfaceClock(on: surface, at: now))
            // A page taken up again: the layer is drawn on what the page shows until its develop lands.
            layer2.show(adjustments: edit.drawnAdjustments)
            showFinished(edit)
            layer2.show(picture: Layer2Live.picture(for: frame, developed: developed, edit: edit))
        }
        holders += 1
    }

    /// A page has left. The last one out closes it: nothing of the frame's
    /// canvas work stays queued and the engine's session on it is given back.
    func leave() {
        guard holders > 0 else { return }
        holders -= 1
        guard holders == 0 else { return }
        visit?.settling?.cancel()
        landMovingParams()
        endHistoryTransaction()
        // What was read rather than set while the page was open (a placement solved, the frame picked on a pair)
        // is the cursor's state as the page leaves it: the next page's guard sees no change that is none.
        amendHistory()
        settle()
        if let visit {
            // The log's line for the visit: how long, what of the edit it touched, what it left changed,
            // and how long it spent on each surface.
            let now = Date()
            Log.developVisit(frame, from: visit.edit, to: edit, pairFrom: visit.pair, pairTo: pair, touched: visit.touched,
                             picked: visit.picked, seconds: now.timeIntervalSince(visit.began), pictures: visit.pictures,
                             surfaces: visit.clock.logged(at: now), endedOn: visit.clock.surface)
        }
        visit = nil
        close()
    }

    /// A visit to the page, for the log: when it began, the edit it began
    /// with, how many pictures the engine has made for it, and the settings
    /// it has touched so far — the edit as it stood at the last pause, and
    /// what has differed from one pause to the next. On a half-frame pair,
    /// the piece beside its look (what a frame has for itself is the piece's),
    /// and the layers the visit picked.
    private struct Visit {
        var began: Date
        var edit: FrameEdit
        var pictures = 0
        var settled: FrameEdit
        var touched: Set<String> = []
        var settling: Task<Void, Never>?
        var pair: HalfFramePair?
        var settledPair: HalfFramePair?
        var picked: Set<String> = []
        /// The surfaces it has been on, and for how long.
        var clock: SurfaceClock
    }
    @ObservationIgnored private var visit: Visit?

    /// The edit has changed: half a second after the last change of a run,
    /// what differs from the pause before is added to what the visit touched.
    /// A setting moved and put back is still one the visit touched; a ruler
    /// dragged is one note, not one a frame.
    private func touched() {
        guard visit != nil else { return }
        visit?.settling?.cancel()
        visit?.settling = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            self?.settle()
        }
    }

    private func settle() {
        guard var v = visit else { return }
        let piece = pair
        if v.settled != edit || v.settledPair != piece {
            v.touched.formUnion(Log.editChanges(from: v.settled, to: edit, ofPair: piece != nil))
            v.touched.formUnion(Log.pairChanges(from: v.settledPair, to: piece))
            v.settled = edit
            v.settledPair = piece
        }
        v.settling = nil
        visit = v
    }

    /// The line under the picture.
    var status: DevelopStatus {
        guard let frame else { return DevelopStatus(text: "", busy: false, progress: nil) }
        // An original that stays in Photos, on its way here or not come.
        if bringing != nil { return DevelopStatus(text: L("Reading the original from Photos"), busy: true, progress: nil) }
        if let notBrought { return DevelopStatus(text: L(shown: notBrought), busy: false, progress: nil) }
        // Among the jobs that are not cards: a strip's hundred cards do not draw the line again (`foregroundSnapshots`).
        let snapshot = scheduler.foregroundSnapshot(frameID: frameID) { $0.kind.isCanvas }
        let base = DevelopStatus.of(snapshot, frame: frame, thermal: scheduler.thermal,
                                    engineIsSimulated: !scheduler.engine.makesPictures,
                                    hasDevelop: developed != nil || frame.shownDevelop != nil,
                                    engineFailure: darkroom?.failure)
        if case .failed = snapshot?.state { return base }
        // 修复 owns the canvas with marks not developed yet: said in the line's place at rest (DESIGN 2.5.0 §1); a
        // develop running is the canvas's ordinary progress.
        if repairsPending > 0, !base.busy { return DevelopStatus(text: Self.repairsWaiting(repairsPending), busy: false, progress: nil) }
        return Self.edited(base, tools: editedTools, on: surface)
    }

    /// "3 repairs not developed yet" / "3 处修复尚未冲洗" (DESIGN 2.5.0 §1); "10,000 repairs…", its count grouped as every
    /// other count in the app is (`Fmt.thousands`).
    static func repairsWaiting(_ n: Int) -> String { RepairRules.waitingLine(n) }

    /// The line at rest, with Edit's tools in it (design/v5 §3.1): on Edit,
    /// "Edited · Light · Curve"; on Develop, the line as it was and "· edited".
    /// A line that says something is under way says that alone.
    static func edited(_ base: DevelopStatus, tools: [Adjustments.Tool], on surface: DevelopSurface) -> DevelopStatus {
        guard !tools.isEmpty, !base.busy else { return base }
        switch surface {
        case .edit:
            return DevelopStatus(text: ([L("Edited")] + tools.map(\.title)).joined(separator: Fmt.dot), busy: false, progress: nil)
        case .develop:
            return DevelopStatus(text: base.text + Fmt.dot + L("edited"), busy: false, progress: nil)
        }
    }

    // MARK: the picture

    /// The page appeared. With an engine that makes pictures its canvas
    /// develops once, now: the engine's session on this frame is then open,
    /// and the edits that follow are reprints from its negative (55 ms on the
    /// reference device) or develop it again (0.24 s) instead of each opening the
    /// frame (0.5 s). Priced as what it is: a develop that decodes first.
    func open() {
        guard !opened, let darkroom, darkroom.makesPictures, let frame else { return }
        opened = true
        // The host keeps a clean decode only for a frame whose page is open (`EngineHost.baseSource`'s owner).
        darkroom.openEditing(frameID)
        // Nothing to develop from (an original that is away): nothing to measure.
        latitude = frame.developSource == nil ? .unavailable(L("Not measured")) : .waiting
        // A develop the queue still owes this frame is the page's now: what
        // the page leaves behind is kept as the frame's (`close`), or asked
        // for again there. Left queued it was the same picture developed
        // twice, and its run stood between the page's first picture and the
        // card's reading of it (the simulator, 2026-10-07: a reading 1.35 s
        // after its develop, behind the queue's 0.9 s).
        if frame.developSource != nil {
            scheduler.cancelAll(frameID: frameID) { !$0.kind.isCanvas && $0.tier != .full }
        }
        submit(frame, target: edit, layers: [], opening: true)
        syncRepairHold()
    }

    /// A memory/camera trim gave the visible stock strip's decode back. Its
    /// refill is foreground work with the same admission and cancellation as
    /// opening this page. No look/history changes and no parallel RAW decode.
    @discardableResult
    func refillStripSource() -> Bool {
        guard opened, isHeld, let frame else { return false }
        if scheduler.snapshot(frameID: frameID, where: { $0.kind.isCanvas }) != nil { return true }
        submit(frame, target: edit, layers: [], opening: true)
        return true
    }

    /// The camera's own white balance was read at the decode: the page's edit
    /// takes it too, without asking for a develop — the picture is already of it.
    /// Each axis the edit has As Shot (2.4.1: 色调 has its own), the other left as it is.
    func readAsShot(_ temperature: Double, _ tint: Double) {
        guard edit.decode.readsCamera else { return }
        let (warm, shift) = (edit.decode.temperatureAsShot, edit.decode.tintAsShot)
        func read(_ d: inout DecodeSettings) {
            if warm { d.temperature = temperature }
            if shift { d.tint = tint }
        }
        read(&edit.decode)
        read(&rendered.decode)
        // Read, not set by a hand: no change of the visit's.
        if visit != nil { read(&visit!.edit.decode); read(&visit!.settled.decode) }
    }

    /// Decode provenance is readback, not a hand edit or a new render.
    func readRawExposure(_ facts: RawExposureFacts) {
        guard edit.decode.rawExposureTreatment == facts.treatment else { return }
        edit.rawExposureFacts = facts
        rendered.rawExposureFacts = facts
        visit?.edit.rawExposureFacts = facts
        visit?.settled.rawExposureFacts = facts
    }

    /// Enable HDR's curve of this frame's session as the engine last said it (`spk_session_hdr_curve`:
    /// `HDRSessionCurve`), or its refusal; nil until the page has asked. Asked with each develop where the page
    /// draws its HDR (`EngineRouter.curveWithDevelop`), else alone once an edit settles and when the switch is turned
    /// on (`askCurve`). What the canvas and the histogram draw this page's HDR with (`HDRLook.of`) and what greys
    /// the switch (`FrameEdit.hdrAvailable`) — never a live engine.
    private(set) var hdr: HDRSessionCurve.Answer?
    /// The develop `hdr` came with (its stamp), for the log; nil for one asked alone.
    @ObservationIgnored private(set) var hdrStamp: String?
    /// A develop's curve, held until its picture lands (`landed`).
    @ObservationIgnored private var hdrComing: (answer: HDRSessionCurve.Answer, stamp: String)?
    /// One more each time a develop's curve is taken: an answer asked alone before it is then of an older session.
    @ObservationIgnored private var hdrTaken = 0

    /// The engine said the curve of the develop about to land (`EngineRouter.onHDRCurve`, just before `landed`). It is
    /// taken with that picture, in the same turn (the 2026-11-06 review): taken first, a curve that moved with the
    /// edit — a Couplers step moves it 0.01–0.03 stop, a film format 0.001 — was a new look under the old picture,
    /// so the canvas made the old picture's rendition of it, threw it away when the picture came, and made it
    /// again: twice the GPU's work for every step, and the full-size tile empty meanwhile.
    func hdrLanded(_ answer: HDRSessionCurve.Answer, stamp: String) {
        hdrComing = (answer, stamp)
    }

    private func takeCurve(_ answer: HDRSessionCurve.Answer, stamp: String?) {
        if answer != hdr { hdr = answer }
        hdrStamp = stamp
    }

    /// Ask the engine for the curve alone (`EngineRouter.hdrCurve`: no render), where the develops do not carry it:
    /// once an edit has settled (after the page's `spk_scene_latitude`, whose probe it shares: a cache hit), so
    /// the switch knows whether it can do anything; and when the switch is turned on, so a print — whose switch
    /// develops nothing (D3) — draws the curve of the edit as it stands.
    /// One ask out at a time; asks made meanwhile become one more, of the edit as it then stands (2026-11-10: a
    /// Peak Brightness drag asked once a step, 6–9 in the same millisecond, each a new look that restarted the
    /// canvas's rendition and the histogram's pass).
    @ObservationIgnored private var curveAsking = false
    @ObservationIgnored private var curveAgain = false

    private func askCurve() {
        guard let darkroom, opened, appliesFilm else { return }
        guard !curveAsking else { curveAgain = true; return }
        curveAsking = true
        let taken = hdrTaken, frame = frameID, headroom = edit.hdrHeadroom
        Task { [weak self] in
            let answer = await darkroom.hdrCurve(frame, headroom: headroom)
            #if DEBUG
            Log.note(.develop, "hdr curve asked", ["headroom": headroom, "answered": answer != nil, "taken": self?.hdrTaken == taken])
            #endif
            guard let self else { return }
            self.curveAsking = false
            if self.curveAgain { self.curveAgain = false; self.askCurve(); return }
            guard let answer, self.opened, self.hdrTaken == taken else { return }
            self.takeCurve(answer, stamp: nil)
        }
    }

    /// The engine finished a develop of this page's.
    func landed(_ image: UIImage, stamp: String) {
        // A late picture for a page that has closed (its frame left: `close`) is not this page's any more; laid on a
        // session that is taken up again later it would stand in for a newer develop.
        guard opened else { return }
        if present(image, stamp: stamp) { return }
        publish(image, stamp: stamp)
    }

    /// A held slider's picture goes to the canvas's layer and nowhere else, but to the histogram ten times a second.
    /// HDR and a gamut proof are passes over the develop: with one of them the picture is published as ever. **With Edit's layer
    /// on it** the canvas shows Edit's pass, not this: the pass is given the picture and the page is not told.
    private func present(_ image: UIImage, stamp: String) -> Bool {
        #if DEBUG
        if Self.publishesAll { return false }
        #endif
        guard dragging != nil, movingParams != nil, developed != nil, hdrComing == nil, image.imageOrientation == .up,
              let cg = image.cgImage else { return false }
        if layer2.isActive {
            guard layer2.shown != nil, layer2.wantsPicture, developedImage?.size == image.size else { return false }
        } else {
            guard canvasPictures?.present(cg) == true else { return false }
        }
        presented = (image, stamp)
        #if DEBUG && SPK_ENGINE
        TransitionMarks.mark("drag.on")
        #endif
        visit?.pictures += 1
        if let sent = sentLately.last(where: { $0.stamp == stamp }) { pictureOf = sent.target }
        let now = CACurrentMediaTime()
        if layer2.isActive || (layer2.wantsHistogram && now - countedAt >= 0.1) {
            countedAt = now
            let next = RenderedPictures.shared.put(image)
            counted.append(next)
            layer2.show(picture: next)
            // The one before stays: a pass under way reads it.
            if counted.count > 2 { RenderedPictures.shared.remove(counted.removeFirst()) }
        }
        return true
    }
    #if DEBUG
    /// `--perf-check-break published-drag`: every picture of a held slider published, as before 2026-12-23.
    static var publishesAll = false
    #endif

    /// The slider is let go: what the canvas shows is the page's picture.
    private func publishPresented() {
        if let p = presented { publish(p.image, stamp: p.stamp) }
    }

    private func publish(_ image: UIImage, stamp: String) {
        presented = nil
        defer { dropCounted() }
        let old = developed
        developed = DevelopedPicture(picture: RenderedPictures.shared.put(image),
                                     size: PixelSize(width: Int(image.size.width * image.scale), height: Int(image.size.height * image.scale)),
                                     stamp: stamp)
        developedImage = image
        // Its curve, in the same turn as the picture (`hdrLanded`).
        if let coming = hdrComing {
            hdrComing = nil
            if coming.stamp == stamp { takeCurve(coming.answer, stamp: stamp); hdrTaken &+= 1 }
        }
        RenderedPictures.shared.remove(old?.picture)
        visit?.pictures += 1
        // The picture is of the edit whose develop has its stamp: the job in flight, the last one finished, or the edit
        // as it stands (a frame's kept develop); none of them known, the edit as it stands.
        if let sent = sentLately.last(where: { $0.stamp == stamp }) {
            pictureOf = sent.target
        } else if let frame, let darkroom {
            pictureOf = [asked?.target, rendered, edit].compactMap { $0 }
                .first { darkroom.stamp(frame, edit: $0, longEdge: frame.previewDevelopLongEdge($0)) == stamp } ?? edit
        } else {
            pictureOf = nil
        }
        showFinished(moving.map { var e = edit; e.adjustments = $0; return e } ?? edit)
        layer2.show(picture: Layer2Live.picture(for: frame, developed: developed, edit: edit))
    }

    /// True while the edit on the page is ahead of the picture on it: something
    /// a render would show has changed since the last one landed.
    var isCatchingUp: Bool { !owed(to: shownEdit).isEmpty }

    /// What the picture on the page owes `target`: the layers its settings
    /// have moved on, and — for a half-frame pair — what its piece has
    /// (`HalfFramePair.changes`: other pixels and what the film is told of a
    /// frame develop again; a frame's own print alone prints again).
    private func owed(to target: FrameEdit) -> Set<ParamLayer> {
        var layers = ChangeDescriber.layers(from: rendered, to: target)
        if let now = frame?.pair, let moved = renderedPair.map(now.changes(from:)) {
            if moved.contains(.pixels) || moved.contains(.film) { layers.insert(.shoot) }
            if moved.contains(.print) { layers.insert(.print) }
        }
        // A double exposure's piece moved on: its frame is other pixels, developed again.
        if !isCurrent(double: renderedDouble) { layers.insert(.shoot) }
        return layers
    }

    /// Whether `piece` is the double exposure as it stands, readings left out (`DoubleExposure.developed`).
    private func isCurrent(double piece: DoubleExposure?) -> Bool {
        guard let now = frame?.double else { return true }
        return piece == now.developed
    }

    /// A finger is on a control of this page (`began` … `ended`): a double exposure's guide is owed, not
    /// drawn, until it lifts (`AppServices.changeDouble`), and a Balance drag is one Undo step (R2).
    var isDragging: Bool { dragging != nil }

    /// Whether `piece` is the piece as it stands, for a develop: nothing of
    /// its pixels, its dates or its frames' prints has moved since.
    private func isCurrent(_ piece: HalfFramePair?) -> Bool {
        guard let now = frame?.pair else { return true }
        return piece.map { now.changes(from: $0).isEmpty } ?? false
    }

    // MARK: the controls

    /// A finger landed on a control of this layer.
    func began(_ layer: ParamLayer) {
        beginHistoryTransaction()
        adjusting = true
        dragging = layer
        scheduler.frontend.interaction = .dragging(layer)
        // What reads the edit follows a tenth of a second after the slider, from its first write on (`sayMoving`).
        movingSaid = CACurrentMediaTime()
        // The GPU after a rest makes its first picture in 30-65 ms, and the next in 2-10: it is woken while the hand has
        // pressed and not moved yet.
        if follows, scheduler.isIdle, asked == nil, scheduler.thermal < .serious { darkroom?.wake(frameID, film: layer == .shoot) }
    }

    // A held slider (2.5.0 perf). Film-side edits used to be developed when the finger rested (`filmSidePause`): a phone's
    // rule, whose negative takes a quarter of a second. On the Mac it is ~60 ms at the page's size, and the edit, published
    // at every pointer event, redrew every view that reads it — the column, the page, the browser over the library's copy —
    // so a held drag of Film Exposure showed no picture until the lift: 1.7 s, for a drag of 1.6 (45 MP, an M3 Max, Release,
    // `tools/perf_check.sh`, 2026-12-22; now the first comes in 0.11-0.27 s and 14-17 while held). So a slider's value goes where Edit's goes (`moveEdit`): to the picture, not to
    // the edit, until the lift — and the develop follows the hand, one at a time, the newest value next.

    /// The develop settings under a held slider, not yet the edit's (`move`). Observed on its own: what reads `shownEdit` —
    /// the sliders — is drawn again, and nothing that reads the edit is.
    @ObservationIgnored private var movingParams: FilmParams?
    /// One more each time what reads `shownEdit` is to be drawn again. A slider draws its own knob and number, so its
    /// values are told at `movingSaidEvery` at most, the last one always; any other control's (a curve's point) at once.
    /// Told at each write, the column was made again at each: 8 ms of every picture's time.
    private var movingTurn = 0
    @ObservationIgnored private var movingSaid = -1e9
    @ObservationIgnored private var movingOwed: Task<Void, Never>?
    static let movingSaidEvery = 0.1

    private func sayMoving() {
        let left = SliderWrites.writing ? Self.movingSaidEvery - (CACurrentMediaTime() - movingSaid) : 0
        guard left > 0 else {
            movingOwed?.cancel(); movingOwed = nil
            movingSaid = CACurrentMediaTime()
            movingTurn &+= 1
            return
        }
        guard movingOwed == nil else { return }
        movingOwed = Task { [weak self] in
            try? await Task.sleep(for: .seconds(left))
            guard !Task.isCancelled, let self else { return }
            self.movingOwed = nil
            self.movingSaid = CACurrentMediaTime()
            self.movingTurn &+= 1
        }
    }

    /// The page's canvas (`DevelopCanvas`), whose layer takes a held slider's pictures.
    @ObservationIgnored weak var canvasPictures: CanvasPictures?
    /// The last picture the canvas's layer was handed under a held slider: on screen, and not published (`developed`) until
    /// the lift.
    @ObservationIgnored private var presented: (image: UIImage, stamp: String)?
    /// That picture for the histogram, which follows ten times a second, or for Edit's pass; and the one before it.
    @ObservationIgnored private var counted: [PictureRef] = []
    private func dropCounted() { for p in counted { RenderedPictures.shared.remove(p) }; counted = [] }
    @ObservationIgnored private var countedAt = -1e9
    /// The stamp of the picture on the canvas.
    var shownStamp: String? { presented?.stamp ?? developed?.stamp }

    /// The edit as the page's controls show it: with the settings under a held slider, else the edit.
    var shownEdit: FrameEdit {
        _ = movingTurn
        guard let p = movingParams else { return edit }
        return edit.moved(p)
    }

    /// A control's value (`binding`): under a held slider, the develop follows it and the edit takes it at the lift
    /// (`landMovingParams`: one change, inside the drag's Undo step); anything else is `change`.
    func move(_ mutate: (inout FrameEdit) -> Void) {
        guard follows else { change(mutate); return }
        let now = shownEdit
        var next = now
        mutate(&next)
        next = next.held(to: frame?.originalSize ?? PixelSize(width: 0, height: 0))
        guard next != now else { return }
        // The film's and the print's own settings alone: a crop, a film edge, a decode opens the frame again, and a Scene
        // Placement is solved before it is developed.
        var rest = edit
        rest.params = next.params
        guard rest == next, next.params.sceneLatitude == edit.params.sceneLatitude else { change(mutate); return }
        #if SPK_ENGINE
        // The zoom's detail is of the edit as it was: off, and not made again under the hand.
        if movingParams == nil { fullView.editMoving() }
        #endif
        #if DEBUG && SPK_ENGINE
        if movingParams == nil { TransitionMarks.mark("drag.move") }
        #endif
        movingParams = next.params
        sayMoving()
        if scheduler.frontend.thermal >= .serious, owed(to: developTarget).contains(.shoot) {
            restThenRequest()               // a hot host keeps the pause: fewer develops, the same picture
        } else if asked == nil {
            request()                       // one at a time: the one that lands asks for the newest (`ask`)
        }
    }

    /// Whether a held slider's develops follow it: a photograph's own page, with an engine. A pair's and a double's pieces
    /// have their settings kept in the piece (`commit`), and Repair owning the canvas develops nothing meanwhile.
    private var follows: Bool {
        #if DEBUG
        if Self.restOnly { return false }
        #endif
        return dragging != nil && opened && !replayingHistory && heldRepairs == nil && movingMarks == nil
            && frame?.isComposite == false && darkroom?.makesPictures == true
    }
    #if DEBUG
    /// `--perf-check-break rest-only`: a held slider as before 2.5.0's performance round, developed when it rests.
    static var restOnly = false
    /// `--perf-check-break stale-placement`: a held slider lands the placement it was begun with.
    nonisolated(unsafe) static var landsPlacement = false
    #endif

    /// What a held slider left becomes the edit: one change, inside the drag's Undo step.
    private func landMovingParams() {
        guard let p = movingParams else { return }
        movingParams = nil
        movingOwed?.cancel(); movingOwed = nil
        movingTurn &+= 1
        let next = edit.moved(p)
        if next == edit {
            #if SPK_ENGINE
            fullView.editChanged()          // back where it began: the zoom's detail is asked for again
            #endif
            return
        }
        commit(next, pieceMoved: false)
    }

    private func restThenRequest() {
        pause?.cancel()
        pause = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.filmSidePause * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.request()
        }
    }

    /// A control moved, or was tapped.
    func change(_ mutate: (inout FrameEdit) -> Void) {
        landMovingParams()
        let before = historySnapshot()
        var next = edit
        mutate(&next)
        commit(next, pieceMoved: false)
        recordHistory(from: before)
    }

    /// **Enable HDR switched** on this photograph (`HighDynamicRangeGroup`'s row, the driver's `hdr.on`/`hdr.off`): its
    /// own choice, an undo step as every row's — **and Settings' Enable HDR by Default** (2.4.0; the owner, 2026-11-13:
    /// "remember the state of whether EDR / HDR is opened in a persistent way, not the current behavior of always
    /// default to off"). Until then a photograph that never chose followed a default only Settings moved, off unless
    /// turned on there, so every new or untouched photograph came up off however often the person switched it on
    /// (`tools/hdr_choice_check.sh`, red on 2.4.0's tree before this). One stored value (`settings.hdrByDefault`), so
    /// the switch and Settings never disagree, and it is kept across a relaunch; a photograph that chose keeps its
    /// own (`hdrChoice`). An undo takes the photograph's choice back, not the default: the default is what was last
    /// switched.
    func switchHDR(_ on: Bool) {
        change { $0.hdr = on }
        // On, it is what is remembered, and EDR's default goes off (`AppSettings.hdrByDefault`: never both).
        if settings.hdrByDefault != on { settings.hdrByDefault = on }
    }

    /// **Extended Dynamic Range switched** on this photograph (the print's, `HighDynamicRangeGroup`'s row, the driver's
    /// `edr.on`/`edr.off`): as `switchHDR` — the photograph's own choice, one undo step, **and Settings' Enable EDR by
    /// Default** (the owner, 2026-11-16: "EDR on / off status is also remembered for all pictures"). HDR and EDR are never
    /// both remembered: switched on, EDR's is the default and HDR's goes off (`AppSettings.edrByDefault`); switched off,
    /// only EDR's own default goes off.
    func switchEDR(_ on: Bool) {
        change { $0.params.extendedDynamicRange = on }
        if settings.edrByDefault != on { settings.edrByDefault = on }
    }

    private func changeWithoutHistory(_ mutate: (inout FrameEdit) -> Void) {
        var next = edit
        mutate(&next)
        commit(next, pieceMoved: false)
        amendHistory()
    }

    /// A kept edit may be a user's Crop Done, or only decoder/meter
    /// readback. The latter updates controls without consuming an undo step.
    func acceptKeptEdit(_ wanted: FrameEdit) {
        var comparable = edit
        comparable.solvedEV = wanted.solvedEV
        comparable.decode.keepCamera(of: wanted.decode)
        if comparable == wanted { commit(wanted, pieceMoved: false) }
        else { change { $0 = wanted } }
    }

    /// Undo and Redo stand down inside a gesture, while the history is read as the page opens, and while states
    /// past the window are read (PRD-F §5: ⌘Z before it lands waits, greyed for that moment).
    var canUndo: Bool { historyBefore == nil && !historyLoading && !historyReading && history.canUndo }
    var canRedo: Bool { historyBefore == nil && !historyLoading && !historyReading && history.canRedo }

    func historySnapshot() -> DevelopRevision {
        let double = frame?.double
        return DevelopRevision(edit: edit, pair: pair, sourceDecodes: Self.memberDecodes(pair: pair, double: double, darkroom: darkroom),
                               double: double)
    }

    /// A transaction held open over many gestures (`holdHistory`).
    @ObservationIgnored private var historyHeld = false

    /// Returns whether this caller owns the group, so nested transactions
    /// cannot finish a gesture's history entry early.
    @discardableResult func beginHistoryTransaction() -> Bool {
        guard !replayingHistory, historyBefore == nil else { return false }
        historyBefore = historySnapshot()
        return true
    }
    func endHistoryTransaction() {
        guard !historyHeld, let before = historyBefore else { return }
        historyBefore = nil
        recordHistory(from: before)
    }
    /// **One step of Undo over many gestures** (摆放, `ArrangeStage`; LAYERS-SPEC gap G7): the transaction is
    /// opened now and no gesture's lift closes it (`ended` → `endHistoryTransaction`) until `releaseHistory`.
    /// ⌘Z stands down meanwhile, as inside any transaction (`canUndo`).
    /// `origin` and `label`: what the one step is (the Film Edge flow's: `flow`, *Film Edge*); none, a develop step
    /// named by what moved (`HistoryLabels.develop`).
    func holdHistory(as origin: HistoryOrigin? = nil, _ label: HistoryLabel? = nil) {
        guard !historyHeld else { return }
        beginHistoryTransaction()
        historyHeld = true
        if let origin, let label { stepNote = (origin, label) }
    }
    /// The held transaction closes: one step for all that moved, none where nothing did (`EditHistory.record`).
    func releaseHistory() {
        guard historyHeld else { return }
        historyHeld = false
        endHistoryTransaction()
    }
    /// A step, from `before` to the edit as it stands: recorded here, and written through to the store as it is
    /// recorded (PRD-F §3.2) — the encode and the write are the store's, off the main actor.
    func recordHistory(from before: DevelopRevision) {
        guard !replayingHistory, historyBefore == nil else { return }
        #if DEBUG
        let began = ContinuousClock.now
        defer {
            let d = ContinuousClock.now - began
            if Self.recordMillis.count < 10_000 {
                Self.recordMillis.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
            }
        }
        #endif
        let note = stepNote
        stepNote = nil
        let after = historySnapshot()
        let from = before.keepingReports(from: after)
        guard history.record(from: from, to: after) else { return }
        historyTurn &+= 1
        if historyLoading { recordedWhileLoading.append((from, after)) }
        let step = HistoryAppend(before: from, after: after, origin: note?.origin ?? .develop,
                                 label: note?.label ?? HistoryLabels.develop(from: from, to: after), at: Date(), mode: .amends)
        let id = frameID
        historyLine?.send("append") { try await $0.append(id, step) }
        // A pair's or a double's step that moved a photograph's own decode is a step of that photograph too.
        let moved = from.sourceDecodes.filter { id, was in after.sourceDecodes[id].map { $0 != was } ?? false }
        if !moved.isEmpty { onMembersChanged?(moved) }
    }

    /// The step the transaction `body` makes is named, and its origin said (PRD-F §3.3): Paste Settings, a preset,
    /// Crop's or the Film Edge flow's Done. Inside a transaction already open, the note is that one's.
    func recording(_ origin: HistoryOrigin, _ label: HistoryLabel, _ body: () -> Void) {
        let owns = beginHistoryTransaction()
        if owns || stepNote == nil { stepNote = (origin, label) }
        body()
        if owns {
            endHistoryTransaction()
            stepNote = nil
        }
    }

    @discardableResult func undo() -> Bool { move(by: -1) }
    @discardableResult func redo() -> Bool { move(by: 1) }

    /// Undo (−1) or Redo (+1). Pressed while the history is still being read, it is made once it lands; one that
    /// reaches a state past the window reads it first (one read, ≤ 5 ms), greyed meanwhile.
    private func move(by step: Int) -> Bool {
        if historyLoading || historyReading {
            if historyBefore == nil { historyWaiting.append(step) }
            return true
        }
        guard historyBefore == nil else { return false }
        guard let target = step < 0 ? history.undoSeq : history.redoSeq else { return false }
        guard let revision = step < 0 ? history.undo() : history.redo() else {
            read(around: target, then: step)
            return true
        }
        restore(revision)
        historyMoved()
        return true
    }

    /// The cursor moved by an Undo or Redo: the store's moves too, and the states next in that direction are read
    /// ahead when they are not held, so the next ⌘Z does not wait.
    private func historyMoved() {
        let id = frameID, seq = history.cursorSeq
        historyLine?.send("move") { try await $0.move(id, to: seq) }
        let ahead = history.missing(around: seq, radius: 2)
        if !ahead.isEmpty { read(around: seq, then: nil) }
    }

    /// The states within `historyRadius` of `seq`, read from the store; then the Undo or Redo that wanted one.
    private func read(around seq: Int, then step: Int?) {
        guard let line = historyLine else { return }
        if step != nil { historyReading = true }
        let id = frameID, turn = historyTurn
        let range = (seq - Self.historyRadius)...(seq + Self.historyRadius)
        Task { [weak self] in
            let got = try? await line.ask("read") { try await $0.states(id, seqs: range) }
            guard let self else { return }
            if step != nil { self.historyReading = false }
            if let got, turn == self.historyTurn { self.history.take(got) }
            // The one that waited, if what it needs is here now; a refused read leaves the cursor where it was.
            if let step, self.history.state(seq) != nil { _ = self.move(by: step) }
            self.runWaiting()
        }
    }

    /// The Undos and Redos pressed while the history was read, in order.
    private func runWaiting() {
        while !historyLoading, !historyReading, !historyWaiting.isEmpty {
            let step = historyWaiting.removeFirst()
            _ = move(by: step)
        }
    }

    /// **Go to This Step** (PRD-F §4, the history page): the cursor onto `seq`, the state restored, no step — the
    /// same as that many ⌘Z or ⇧⌘Z, and the redo tail survives until the next edit. Reads the state first if it
    /// is not held. False where the history holds no such step.
    @discardableResult func goTo(_ seq: Int) -> Bool {
        guard historyBefore == nil, !historyLoading, !historyReading, seq >= history.baseSeq, seq <= history.lastSeq else { return false }
        guard seq != history.cursorSeq else { return true }
        if history.state(seq) == nil {
            guard let line = historyLine else { return false }
            historyReading = true
            let id = frameID, turn = historyTurn
            Task { [weak self] in
                let got = try? await line.ask("read") { try await $0.states(id, seqs: (seq - Self.historyRadius)...(seq + Self.historyRadius)) }
                guard let self else { return }
                self.historyReading = false
                if let got, turn == self.historyTurn { self.history.take(got) }
                if self.history.state(seq) != nil { self.goTo(seq) }
                self.runWaiting()
            }
            return true
        }
        guard let revision = history.move(to: seq) else { return false }
        restore(revision)
        historyMoved()
        return true
    }

    /// **Clear History** (PRD-F §4): the edit as it stands is kept and becomes the base, *Original*.
    func clearHistory() {
        guard historyBefore == nil, !historyLoading else { return }
        let now = historySnapshot()
        history.amend(now)
        history.clear()
        historyTurn &+= 1
        let id = frameID
        historyLine?.send("clear") { try await $0.clear(id, keeping: now) }
    }

    /// The history as this page holds it, for the checks: its shape and cursor.
    var historyShape: (baseSeq: Int, cursorSeq: Int, lastSeq: Int, baseIsEarlier: Bool, empty: Bool) {
        (history.baseSeq, history.cursorSeq, history.lastSeq, history.baseIsEarlier, history.isEmpty)
    }

    /// The cursor's state, where what was read rather than set since moved it (`changeWithoutHistory`, `leave`).
    private func amendHistory() {
        guard historyBefore == nil, !replayingHistory, !historyLoading, !history.isEmpty else { return }
        let now = historySnapshot()
        guard history.current != now else { return }
        history.amend(now)
        let id = frameID
        historyLine?.send("amend") { try await $0.amend(id, current: now) }
    }

    /// The frame's history is kept in the store behind `line` (`AppServices.session(for:)`): the session reads its
    /// cursor and the states around it, reconciled to the library's edit first (PRD-F §3.2), off the main actor.
    func attachHistory(_ line: EditHistoryLine) {
        guard historyLine == nil, history.isEmpty else { return }
        historyLine = line
        historyLoading = true
        let id = frameID, current = historySnapshot()
        Task { [weak self] in
            let result: Result<HistoryWindow, Error>
            do { result = .success(try await line.ask("open", writes: true) { try await $0.open(id, current: current, radius: Self.historyRadius, at: Date()) }) }
            catch { result = .failure(error) }
            self?.historyLanded(result)
        }
    }

    /// What the store had, and the guard's verdict on it, for the checks.
    @ObservationIgnored private(set) var historyReconciled: HistoryWindow.Reconciled?

    /// The frame's history has been read: it is the page's, with any step made meanwhile laid on it, as the store
    /// lays the same steps (they were sent after the open). A store that refused — a newer build's file — leaves
    /// the page its history in memory alone, from here on (PRD-F §3.5).
    private func historyLanded(_ result: Result<HistoryWindow, Error>) {
        historyLoading = false
        switch result {
        case .success(let window):
            var landed = window.history(limit: history.limit)
            for step in recordedWhileLoading { landed.record(from: step.before, to: step.after) }
            history = landed
            historyTurn &+= 1
            historyReconciled = window.reconciled
        case .failure:
            historyLine = nil
        }
        recordedWhileLoading = []
        runWaiting()
    }
    private func restore(_ saved: DevelopRevision) {
        var revision = saved.keepingReports(from: historySnapshot())
        if let pair = revision.pair, let side = pair.pickedSide(layer) {
            HalfFramePair.show(placementOf: side, in: &revision.edit.params)
        }
        replayingHistory = true
        defer { replayingHistory = false }
        if let onRestoreRevision { onRestoreRevision(revision) }
        else { commit(revision.edit, pieceMoved: false) }
    }

    /// The one place an edit lands. `pieceMoved`: a half-frame pair's piece
    /// was changed with it (`pieceChanged`), so there is something to ask for
    /// even where the look is as it was.
    private func commit(_ wanted: FrameEdit, pieceMoved: Bool) {
        // Whatever wrote it — a card, a paste, another page, ↺ — a slide film
        // is scanned, not printed (`Stock.swift`, "the film decides"), and the
        // film's long edge is this photograph's (`FilmParams.heldToItsPhoto`).
        var next = wanted.held(to: frame?.originalSize ?? PixelSize(width: 0, height: 0))
        if let pair = frame?.pair {
            next = next.asPairLook
            pair.hold(&next.params)
        }
        if frame?.isDouble == true { next = next.asDoubleLook }
        guard next != edit || pieceMoved else { return }
        if gradeAnchor != nil || neutralPick == .grade {
            // Edit adjustments are downstream of the print. Keep the manual return point
            // through those changes, but never apply a pending proposal across edits.
            var printEdit = edit
            printEdit.adjustments = next.adjustments
            if pieceMoved || printEdit != next {
                clearGrade()
            } else {
                cancelGradeProposal()
            }
        }
        // The picture under the placement moves on: a measurement that is out
        // is of another (`measure`).
        if pieceMoved || !ChangeDescriber.layers(from: edit.withoutPlacement, to: next.withoutPlacement).isEmpty { turns &+= 1 }
        let placementMoves = next.params.sceneLatitude != edit.params.sceneLatitude
        // 修复 owns the canvas (DESIGN 2.5.0 §1): a change of the repairs alone — a mark, its Undo, the eye — is saved
        // and outlined, and developed when the page is left or Develop Now is pressed. Any other change the film owes a
        // develop for takes the marks with it: that develop is made anyway, and healing them in it costs no decode.
        if let held = heldRepairs {
            var was = edit, now = next
            was.repairs = held
            now.repairs = held
            if pieceMoved || !ChangeDescriber.layers(from: was, to: now).isEmpty { heldRepairs = next.repairs }
        }
        #if SPK_ENGINE
        // The full render is of everything but Edit's layer and Edit's crop, which are made after it.
        var same = edit
        same.adjustments = next.adjustments
        same.printCrop = next.printCrop
        // A mask layer that changes nothing the 场景 stage's wire sees (a 成片 layer, a name, a part switched off and on
        // again) is made after it, as Edit's layer is; a 场景 layer's change is the film's (`ChangeDescriber.layers`).
        if ChangeDescriber.sceneLayers(edit) == ChangeDescriber.sceneLayers(next) { same.layers = next.layers }
        // A 成片 watermark is laid over the full render's detail when it is shown (`FullDetail`); a 底片 one is in it.
        if ChangeDescriber.baseMarks(edit) == ChangeDescriber.baseMarks(next) { same.watermarks = next.watermarks }
        // A repair layer that heals nothing other (a name, a layer with no repair): the full render is the same.
        if ChangeDescriber.repairWord(edit) == ChangeDescriber.repairWord(next) { same.repairs = next.repairs }
        // 修复 owning the canvas: the zoom's render is of the held repairs (`FullView.holdRepairs`, below), not the edit's.
        if heldRepairs != nil { same.repairs = next.repairs }
        // Enable HDR: a print's is the same full render (D3) — but a slide's develop is its stretched scan.
        // The stored choice, not `hdr`.
        if HDRGain.sdrWire(for: next) == HDRGain.sdrWire(for: edit) { same.hdrChoice = next.hdrChoice }
        // HDR Peak Brightness is the curve's H, never the SDR picture (PRD-B).
        same.hdrPeakStops = next.hdrPeakStops
        if same != next || pieceMoved { fullView.editChanged() }
        #endif
        // Enable HDR turned on, or its peak moved (the curve's H, PRD-B): the curve asked again, alone — no develop.
        let hdrTurnedOn = next.hdr && (!edit.hdr || next.hdrPeakStops != edit.hdrPeakStops)
        // The stage switch's line goes with the next change (drawing 11); the act that sets it sets it after this.
        stageNotice = nil
        let lensMoved = next.decode.lensFields != edit.decode.lensFields
        edit = next
        touched()
        // 镜头校正 moved: its answer now (a chosen lens is read at once), and the whole one off the main actor.
        if lensMoved { resolveLens() }
        library.update(frameID) { $0.edit = next }
        #if SPK_ENGINE
        fullView.holdRepairs(heldRepairs)
        #endif
        // Enable HDR on: the curve of the edit as it stands (a print develops nothing for it).
        if hdrTurnedOn { askCurve() }
        // Layer 2 follows the edit at once: it is the GPU's pass, not a render.
        layer2.show(adjustments: next.drawnAdjustments)
        showFinished(next)
        layer2.show(picture: Layer2Live.picture(for: frame, developed: developed, edit: next))
        // The Latitude card follows the placement, not the develop: a solve is
        // not a render.
        if placementMoves { draw() }
        // A placement the engine has not solved (pasted onto this frame) and no
        // develop to wait for: its Fit is asked for now.
        if next.placementNeedsFit { fitPasted() }
        // The repair layer whose page Repair is may have gone with the change (an Undo past it, its deletion).
        syncRepairHold()
        noteRepairsPending()
        let layers = owed(to: heldRepairs == nil ? next : developTarget)
        guard !layers.isEmpty else { return }
        if dragging == nil {
            request()                                   // a tap: a card, a chip, a switch
        } else if !layers.contains(.shoot) {
            request()                                   // print-side: follows the finger
        } else {
            restThenRequest()                           // film-side: when the finger rests (a slider's follows it: `move`)
        }
    }

    // MARK: a half-frame pair

    // A pair's page is about one layer at a time — the film, or one of its
    // frames — as the desktop's is (`Session.pairLayer`): a touch on a frame
    // of the piece picks it, and every tab is then about that frame. What is
    // a frame's own: its exposure on the film and its meter, its picture
    // under the hole, whether the back printed on it, its print, and its
    // Scene Placement, which is fitted on that frame alone (`region`) and
    // sent as that frame's curve (`FilmParams.pairPlacementWire`).

    /// The pair this page is of, as the library has it; nil for a photograph.
    var pair: HalfFramePair? { frame?.pair }

    /// Where each frame of the pair is on the picture the page shows,
    /// normalised with a top-left origin: the piece's two holes — or, on its
    /// strip, the engine's own gates of the develop that last landed
    /// (`located`), and nil until one has. What a touch on the picture is held
    /// against, and never a second copy of the film's arithmetic: on a strip
    /// only the engine knows where it put the gates.
    var frameRects: [HalfFramePair.Side: CGRect]? {
        guard let pair else { return nil }
        return pair.wearsFilmEdge ? gates : pair.holeRects
    }

    /// The engine has said where the gates of the strip it has just developed
    /// for this page are (`spk_overscan_geometry`): the first frame's first.
    func located(_ rects: [CGRect]) {
        guard pair != nil, rects.count == 2 else { return }
        gates = [.left: rects[0], .right: rects[1]]
    }

    /// The frame Scene Placement and the Latitude card are about: the picked
    /// one, or with the film picked the one picked last (the desktop's
    /// `Session.focusSide`). Nil for a photograph, and for a piece with no frame.
    var placementSide: HalfFramePair.Side? { pair?.placementSide(edit.params) }

    /// That frame as the engine's `region` of the piece; nil reads the whole frame.
    private var region: [Double]? {
        guard let pair, let side = pair.placementSide(edit.params) else { return nil }
        return pair.fitRegion(side)
    }

    /// Pick a layer. A frame that is there becomes the one Scene Placement is
    /// about: the two placements trade places, which moves nothing on the wire
    /// and asks for no develop (`HalfFramePair.show`); the card is measured
    /// again, on that frame.
    func pick(_ picked: HalfFramePair.Layer) {
        guard let pair, picked != layer else { return }
        layer = picked
        visit?.picked.insert(picked == .film ? "film" : picked == .left ? "left" : "right")
        guard let side = pair.pickedSide(picked), side != placementSide else { return }
        changeWithoutHistory { HalfFramePair.show(placementOf: side, in: &$0.params) }
        refocus()
    }

    // MARK: a double exposure (RFC-050; the 图层 panel's rows, PRD-D §3.6)

    /// The double exposure this page is of, as the library has it; nil for a photograph or a pair.
    var double: DoubleExposure? { frame?.double }

    /// The exposure the picked layer is, when it holds a photograph.
    var pickedPosition: DoubleExposure.Position? { double?.pickedPosition(doubleLayer) }

    /// Pick a double exposure's layer: the whole (胶片) or one exposure (上层 · 下层). Nothing is asked for: a
    /// pick changes what the controls are about, never the picture.
    func pickLayer(_ picked: DoubleExposure.Layer) {
        guard double != nil, picked != doubleLayer else { return }
        doubleLayer = picked
        visit?.picked.insert(Log.layerName(picked))
        Log.doubleLayer(frameID, picked)
    }

    /// The reading on the page is of another frame, or of a piece that has
    /// moved on: the rulers wait, and the card is measured again.
    private func refocus() {
        turns &+= 1
        measured = nil
        placementMoved = nil
        pastedNote = nil
        measureSoon(after: 0)
    }

    /// The frame's pixels are others, with no edit of its settings to say so:
    /// one of a pair's own frames was edited by itself — its white balance,
    /// its crop — or the pair's strip went on or off. The picture is asked
    /// for again, as a develop that opens its frame.
    func sourceChanged() {
        guard opened, let frame, darkroom?.makesPictures == true else { return }
        turns &+= 1
        measured = nil
        #if SPK_ENGINE
        fullView.sourceChanged()
        #endif
        submit(frame, target: edit, layers: [.shoot], opening: true)
    }

    /// What the film's size is made of changed with no edit to say so: Settings' *Crop re-maps the
    /// frame* (`AppServices.cropRemapsFrameChanged`). The picture is asked for again as a develop of the
    /// film, where the crop makes the wire's `film_format_mm` another number; a frame with no crop,
    /// under a film edge or a pair sends the same wire, and develops nothing.
    func filmSizeRuleChanged() {
        guard opened, let frame, !frame.isPair, appliesFilm, darkroom?.makesPictures == true else { return }
        guard edit.wireFilmFormatMM(photo: frame.originalSize, cropIsFrame: true) != edit.params.filmFormatMM else { return }
        #if SPK_ENGINE
        fullView.sourceChanged()
        #endif
        submit(frame, target: edit, layers: [.shoot], opening: false)
    }

    /// A half-frame pair's piece was changed (`AppServices.changePair`: the
    /// library has it already), with its look as that change left it — a
    /// frame's exposure applied to the film as well moves the film's print.
    /// What is asked for is what moved: the piece composed again for other
    /// pixels, the film developed again for a frame's date, a reprint for a
    /// frame's own print — under a finger, on the same rule as any control
    /// (`commit`).
    func pieceChanged(look: FrameEdit) {
        // The picked layer stays on something that is there to pick.
        if let pair, let side = layer.side, pair[side] == nil, pair[side.other] == nil { layer = .film }
        let moved = renderedPair.flatMap { was in pair.map { $0.changes(from: was) } } ?? [.pixels]
        // Another picture under the placement, or another exposure of it: the reading is of the
        // last — and a strip laid out again has its gates where the next develop says.
        if moved.contains(.pixels) {
            measured = nil
            gates = nil
        }
        commit(look, pieceMoved: true)
    }

    /// The finger lifted: whatever is outstanding is asked for now.
    func ended() {
        adjusting = false
        dragging = nil
        if scheduler.frontend.interaction != .idle { scheduler.frontend.interaction = .idle }
        pause?.cancel(); pause = nil
        landMovingParams()
        publishPresented()
        request()
        endHistoryTransaction()
    }

    /// Back to what a new frame starts with — the stocks kept, the picture's
    /// own decode and seed kept.
    func reset() {
        change { $0.resetDevelop() }
    }

    // MARK: Edit — Layer 2

    /// Show `next`: the top bar's Develop | Edit. The visit's clock follows it.
    func show(_ next: DevelopSurface) {
        guard next != surface else { return }
        // Another mode is a way out of Repair's page (DESIGN 2.5.0 §1): the marks waiting are developed, once. The repair
        // page is the same in 冲洗 and 编辑, so Repair goes on owning the canvas there.
        developRepairsNow()
        pageNavigation.show(next)
        visit?.clock.show(next, at: Date())
    }

    /// Edit's Light, Curve and Colour as they stand.
    var adjustments: Adjustments { edit.adjustments }

    /// The tools of Layer 2 that apply something, in the tool row's order: what
    /// the status line names. None while the layer is switched off.
    var editedTools: [Adjustments.Tool] { edit.adjustments.isActive ? edit.adjustments.changedTools : [] }

    /// Whether the frame carries an edit after the print.
    var isEdited: Bool { !editedTools.isEmpty }

    /// A finger landed on a Light, Curve or Colour control. Nothing is asked
    /// of the scheduler: what moves is the GPU's pass on the picture the page
    /// has. The library's edited copy waits until the finger lifts.
    func beganEdit() {
        guard !editing else { return }
        beginHistoryTransaction()
        adjusting = true
        editing = true
        Layer2Copies.shared.hold(frameID)
    }

    /// A Light, Curve or Colour control moved, or was tapped (a double-tap back
    /// to zero). Saved at once, drawn at once; never a develop.
    func changeEdit(_ mutate: (inout Adjustments) -> Void) {
        change { mutate(&$0.adjustments) }
    }

    /// A control of Edit's on the move (between `beganEdit` and `endedEdit`: a slider, the curve, a colour wheel):
    /// the GPU's pass is given the value at once, and the edit takes it when the finger lifts. Outside a drag,
    /// `changeEdit`.
    ///
    /// Measured 2026-11-11 (the slider-feel round, "滑块……卡卡的"): the edit set at every pointer event redraws
    /// every view that reads it — the whole column, the page, the bar, the browser over the library's copy — and
    /// at 120 events a second the main thread never caught up: Brightness's knob drawn 10 times a second
    /// (median 125 ms between frames), the picture with it. Given to the pass alone, the edit unpublished until
    /// the lift, 70 frames a second (median 8.3 ms) with the picture following. The control reads
    /// `shownAdjustments` meanwhile (a slider draws its own knob and number, `SliderTrack`).
    func moveEdit(_ mutate: (inout Adjustments) -> Void) {
        guard editing else { changeEdit(mutate); return }
        var next = moving ?? edit.adjustments
        mutate(&next)
        guard next != (moving ?? edit.adjustments) else { return }
        moving = next
        layer2.show(adjustments: edit.drawn(next))
        // Edit switched off under a finger takes its layers with it (`FinishedLayers.of`).
        if next.enabled != edit.adjustments.enabled {
            var e = edit; e.adjustments = next
            showFinished(e)
        }
    }

    /// Edit's layer as the page shows it: the one under a moving slider (`moveEdit`), else the edit's.
    var shownAdjustments: Adjustments { moving ?? edit.adjustments }

    /// A control's values since `beganEdit`, not yet the edit's (`moveEdit`). Observed on its own: what reads
    /// `shownAdjustments` — the control being moved — is drawn again, and nothing that reads the edit is.
    private var moving: Adjustments?

    /// What a moving slider left becomes the edit: one change, inside the drag's Undo step.
    private func landMoving() {
        guard let a = moving else { return }
        moving = nil
        change { $0.adjustments = a }
    }

    /// The finger lifted: the library's edited copy is made, a moment later.
    func endedEdit() {
        guard editing else { return }
        landMoving()
        adjusting = false
        editing = false
        Layer2Copies.shared.release(frameID)
        endHistoryTransaction()
    }

    /// One tool back to zero (a double-tap on its name in the band); the others as they are.
    func resetEdit(_ tool: Adjustments.Tool) {
        changeEdit { $0.reset(tool) }
    }

    /// All of Edit's three tools back to zero: the frame as the darkroom made it.
    func resetEdit() {
        changeEdit { a in for tool in Adjustments.Tool.allCases { a.reset(tool) } }
    }

    /// The selected pair frame's transferable values, with piece-owned fields
    /// kept on the piece. The source file/crop/placement never travel.
    var transferableSettings: FrameEdit {
        var value = edit
        guard let pair else { return value }
        value.params = pair.trim(on: layer, look: edit.params).applied(to: value.params)
        if let side = pair.pickedSide(layer), let hole = pair[side] {
            value.params.exposureCompensationEV = hole.exposureEV
            value.params.autoExposure = hole.autoExposure
            value.params.autoExposureMethod = hole.meterMethod ?? edit.params.autoExposureMethod
        }
        if let side = pair.pickedSide(layer) ?? placementSide, let hole = pair[side], let source = library.frame(hole.frame) {
            value.decode = source.edit.decode
        }
        return value
    }

    /// Copy Settings (C7): this frame's settings, with the groups ticked.
    func copy(groups: Set<ClipboardGroup>) {
        library.clipboard = clip(groups: groups, sourceName: frame?.fileName ?? "")
    }

    /// This frame's settings as a clip: the copy's and a preset's, with the picture's shape as turned,
    /// which its film edge's turn is a choice against (`SettingsClip.sourceAspect`).
    func clip(groups: Set<ClipboardGroup>, sourceName: String) -> SettingsClip {
        SettingsClip(groups: groups, settings: transferableSettings, sourceName: sourceName,
                     sourceAspect: frame.map { SettingsClip.shownAspect($0.originalSize, quarterTurns: edit.geometry.quarterTurns) })
    }

    /// Leaving the page: nothing of this frame's canvas work is left queued,
    /// the engine's session on the frame is given back, and what the page
    /// leaves behind is the frame's kept develop — its last picture when that
    /// is of the edit as it stands, a develop in the queue when it is not.
    private func close() {
        clearGrade()
        // Repair's held marks: the page's own develop is not asked for them — the frame's is, below (`onStale`), as for
        // any edit the page leaves ahead of its picture. One develop, never a canvas one cancelled on its way out.
        leaveRepairHold(develop: false)
        landMoving()
        landMovingLayers()
        if layerMoving { layerMoving = false; Layer2Copies.shared.release(frameID) }
        pause?.cancel()
        dragging = nil
        // Written only when it changes (the queue's own `didSet` ignores a write of the same state): an observed write
        // notifies every reader, and this one runs in the page's `onDisappear`, inside SwiftUI's update, where it made
        // the graph flush again — ~190 ms of a switch to another variant from the browser on 45 MP (2.4.0 A2, `sample`).
        if scheduler.frontend.interaction != .idle { scheduler.frontend.interaction = .idle }
        scheduler.cancelAll(frameID: frameID) { $0.kind.isCanvas }
        bringing?.cancel(); bringing = nil
        notBrought = nil
        asked = nil
        askedSource = nil
        renderedSource = nil
        measuring?.cancel(); measuring = nil
        fitting?.cancel(); fitting = nil
        measured = nil
        placementMoved = nil
        pastedNote = nil
        layer2.close()
        #if SPK_ENGINE
        fullView.close()
        #endif
        if editing { editing = false; Layer2Copies.shared.release(frameID) }
        guard let darkroom, darkroom.makesPictures else { return }
        latitude = .waiting
        darkroom.closeEditing(frameID)
        if let frame, let want = darkroom.stamp(frame, edit: frame.edit, longEdge: frame.previewDevelopLongEdge(frame.edit)),
           frame.developed?.stamp != want {
            if let developed, developed.stamp == want, let developedImage {
                darkroom.keep(developedImage, frameID: frameID, stamp: want)
            } else {
                onStale?()
            }
        }
        RenderedPictures.shared.remove(developed?.picture)
        developed = nil
        presented = nil
        dropCounted()
        developedImage = nil
        opened = false
    }

    // MARK: mask layers (PRD-E, MASKS-SPEC §4, §5; RFC-052 §8)
    //
    // A layer act is one step of Undo with a label a person can read (`recording`): made, removed, duplicated by the
    // act's own words, a field of a layer by `HistoryFields.layerTable`'s ("主体 1 · 不透明度 60"). A slider of a
    // layer's page does not commit per tick (`moveLayer`, as `moveEdit` for Edit's): a 成片 layer's value goes to
    // Edit's pass at once and nothing develops; a 场景 layer's is committed when the pointer rests, which asks the
    // live tier's develop (`ChangeDescriber.layers` sees a 场景 layer as film-side), as every film-side control.

    /// A single photograph's picked mask layer (gap G2): the page's state, kept across 冲洗 and 编辑 as a pair's
    /// pick is; nil is 胶片. A pick whose layer has gone (removed, undone away) reads as 胶片 (`LayerRules.held`), and
    /// comes back with it.
    var maskPick: UUID? {
        // One row is picked: a mask layer picked is no watermark picked, no repair layer.
        didSet {
            if maskPick != nil, watermarkPick != nil { watermarkPick = nil }
            if maskPick != nil, repairPick != nil { repairPick = nil }
        }
    }
    /// A single photograph's picked repair layer (修复, `RepairActs`): the page's state, as `maskPick` is; nil is no
    /// repair row. While one is picked the canvas draws its repairs' outlines and takes clicks for them (`RepairStage`).
    var repairPick: UUID? {
        didSet {
            guard repairPick != oldValue else { return }
            if repairPick != nil { if maskPick != nil { maskPick = nil }; if watermarkPick != nil { watermarkPick = nil } }
            repairSelection = nil
            // Its page opened or left: 修复 owns the canvas, or gives it back with one develop of what waits.
            syncRepairHold()
        }
    }
    /// The repair picked on the canvas (a ring or a line clicked): ⌫ deletes it. Nil: none.
    var repairSelection: UUID?

    // MARK: 修复 owns the canvas (DESIGN 2.5.0 §1; bedrock §2.3 part 3a)
    //
    // Each mark used to go `change` → `commit` → `request` and be priced as a full canvas develop with the source
    // opened again, so a burst of ten dust spots was ten film renders. While a repair layer's page is open the page's
    // picture is developed with the repairs it held when the page opened (`developTarget`): a mark, its Undo and Redo,
    // the layer's eye are saved at once (`library.update`, the history) and drawn as outlines (`RepairStage`), and the
    // film is not developed for them. Develop Now develops the latest marks and stays; leaving the page by any way —
    // 胶片's row, another layer's, another mode, the Export page — asks for one develop of them; leaving the frame (another
    // frame, Library, the window closed) leaves them to the frame's own develop (`close`, `onStale`). An export takes its
    // own snapshot of the edit and never reads the deferred picture. Measured on the 45 MP NEF: `tools/repair_check.sh`.

    /// The repairs the page's picture is developed with while 修复 owns the canvas; nil when it does not.
    @ObservationIgnored private var heldRepairs: [RepairLayer]?
    /// How many repairs the page's picture is behind the edit by while 修复 owns the canvas (the page's line, Develop Now):
    /// 0 when it does not.
    private(set) var repairsPending = 0
    /// One more each time Repair is entered or left: work begun for one visit (the decode kept ahead) knows it is stale.
    @ObservationIgnored private var repairHoldTurn = 0

    /// Whether 修复 owns the page's canvas: a repair layer's page is open on a single photograph the engine develops.
    var repairOwnsCanvas: Bool { heldRepairs != nil }

    #if DEBUG
    /// The check's broken rules (`tools/repair_check.sh --self-test`, `--repair-burst-break hold|ahead`): Repair never
    /// owns the canvas, as before 2.5.0; or owns it without keeping the clean decode on entry.
    nonisolated(unsafe) static var repairHoldsMarks = true
    nonisolated(unsafe) static var repairKeepsSourceAhead = true
    #endif

    /// Repair's page opened, or left by whatever moved the pick or the layer: the hold taken or given back.
    private func syncRepairHold() {
        var owns = holders > 0 && opened && layerPiece.isSingle && layerPick.repairID != nil && darkroom?.makesPictures == true
        #if DEBUG
        if !Self.repairHoldsMarks { owns = false }
        #endif
        if owns, heldRepairs == nil { enterRepairHold() }
        else if !owns, heldRepairs != nil { leaveRepairHold(develop: true) }
    }

    private func enterRepairHold() {
        heldRepairs = edit.repairs
        repairHoldTurn &+= 1
        #if SPK_ENGINE
        fullView.holdRepairs(heldRepairs)
        #endif
        noteRepairsPending()
        keepSourceAhead()
    }

    /// Repair gives the canvas back: one develop of what waits (`develop`; none where the page itself is closing, whose
    /// frame's own develop takes the edit), and the clean decode let go where nothing on the frame heals.
    private func leaveRepairHold(develop: Bool) {
        guard heldRepairs != nil else { return }
        heldRepairs = nil
        repairHoldTurn &+= 1
        #if SPK_ENGINE
        fullView.holdRepairs(nil)
        #endif
        noteRepairsPending()
        if develop { request() }
        // A develop on its way may open from the kept decode: let go once it has (`ask`'s end).
        if asked != nil { releaseOwed = true } else { releaseSourceIfIdle() }
    }

    /// Repair was left while a develop was on its way: the clean decode is let go when it ends (`releaseSourceIfIdle`).
    @ObservationIgnored private var releaseOwed = false

    /// **Develop Now** (the page's line, `repair.develop-now`), and every way out of Repair's page that leaves the page
    /// open (another mode, the Export page): one develop of the latest marks. Repair goes on owning the canvas.
    func developRepairsNow() {
        guard let held = heldRepairs, held != edit.repairs else { return }
        heldRepairs = edit.repairs
        #if SPK_ENGINE
        fullView.holdRepairs(heldRepairs)
        #endif
        request()
        noteRepairsPending()
    }

    /// The pending count, against the picture on the page (`rendered`): Develop Now's develop running keeps it until it
    /// lands, so the line shows the canvas's progress with the button greyed (DESIGN 2.5.0 §1).
    private func noteRepairsPending() {
        let n = heldRepairs == nil ? 0 : Self.repairsApart(rendered, edit)
        if n != repairsPending { repairsPending = n }
    }

    /// How many repairs `a`'s develop heals differently from `b`'s: made, deleted or moved, by id, over the layers that
    /// act (`RepairRules.acting`); 1 where only their order differs.
    static func repairsApart(_ a: FrameEdit, _ b: FrameEdit) -> Int {
        let la = RepairRules.acting(a, isComposite: false), lb = RepairRules.acting(b, isComposite: false)
        func spots(_ ls: [RepairLayer]) -> [UUID: RepairSpot] { Dictionary(ls.flatMap(\.spots).map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x }) }
        func lines(_ ls: [RepairLayer]) -> [UUID: RepairLine] { Dictionary(ls.flatMap(\.lines).map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x }) }
        let sa = spots(la), sb = spots(lb), ra = lines(la), rb = lines(lb)
        var n = sa.filter { sb[$0.key] != $0.value }.count + sb.keys.filter { sa[$0] == nil }.count
        n += ra.filter { rb[$0.key] != $0.value }.count + rb.keys.filter { ra[$0] == nil }.count
        if n == 0, RepairRules.word(a, isComposite: false) != RepairRules.word(b, isComposite: false) { n = 1 }
        return n
    }

    /// The page's clean decode, made and kept on entry (bedrock §2.3: a frame with no repair kept none, so its first mark
    /// decoded the file again): after the canonical decode the patches are chosen on, one decode at a time.
    private func keepSourceAhead() {
        #if DEBUG
        guard Self.repairKeepsSourceAhead else { return }
        #endif
        guard let darkroom, let frame, !frame.isComposite else { return }
        let turn = repairHoldTurn, target = developTarget, source = findSource
        Task { [weak self] in
            if let source { _ = try? await RepairFinding.shared.canonical(source, size: frame.originalSize) }
            guard let self, self.repairHoldTurn == turn, self.opened else { return }
            _ = await darkroom.keepPageSource(frame, edit: target)
            // Left meanwhile with nothing on the frame to heal: not kept for nobody. (A page closed meanwhile: the host
            // kept nothing for it, `EngineHost.keepPageSource`.) Only this frame's slot is let go, never another page's.
            if self.repairHoldTurn != turn { self.releaseSourceIfIdle() }
        }
    }

    /// The clean decode let go where the frame keeps it for nothing: no repair heals and no 底片 mark is laid in it — the
    /// memory a person who never retouches never holds.
    private func releaseSourceIfIdle() {
        releaseOwed = false
        guard heldRepairs == nil, let darkroom else { return }
        guard RepairRules.word(edit, isComposite: false).isEmpty, WatermarkComposite.Base(edit, isComposite: false) == nil else { return }
        darkroom.dropPageSource(frameID)
    }
    /// A single photograph's picked watermark (PRD-8 on the Mac: a layer of 图层): the page's state, as `maskPick` is;
    /// nil is no watermark row. While one is picked the canvas draws the marks itself (`watermarkOverlayLive`).
    var watermarkPick: UUID? {
        didSet {
            guard watermarkPick != oldValue else { return }
            // A gesture the canvas never saw end (its view went with the row, or the pointer was taken from it) ends here:
            // its marks are the edit's, its one Undo step closed, the picture developed of them.
            if movingMarks != nil { endedWatermark() }
            if watermarkPick != nil, maskPick != nil { maskPick = nil }
            if watermarkPick != nil, repairPick != nil { repairPick = nil }
            watermarkSelected = watermarkPick != nil
            watermarkOverlayLive = watermarkPick != nil
        }
    }
    /// Whether the picked watermark wears its handles on the canvas: a click off it puts them away, the row stays
    /// picked (and ↑ ↓ ← → walk the rows and the photographs again); a click on it, or its row, brings them back.
    var watermarkSelected = false
    /// The marks under a gesture on the canvas, not yet the edit's (`WatermarkActs`). Observed: the overlay reads it.
    var movingMarks: [WatermarkPlacement]?
    /// The finished canvas as the page last laid it out (its points): the shape a new mark is centred on.
    @ObservationIgnored var watermarkCanvas: CGSize = .zero
    /// Where the 底片 canvas lies on the 成片 one, as the canvas last showed them (`WatermarkCanvases`); nil until shown.
    @ObservationIgnored var watermarkCanvases: WatermarkCanvases?
    /// The layer whose stage was switched with adjustments that were not zero (drawing 11): the line under the switch
    /// with 撤销. Gone with the next change of the edit or the next pick.
    var stageNotice: UUID?
    /// Why the last layer act was refused (8 a stage, an export holding the frame), at the panel's foot until the next.
    var maskNote: String?
    /// Whether an export batch is reading this frame (AGENTS.md trap 34: a layer act must not move the edit under the
    /// file being written). Set by the app's model; false where nothing set it (a check without an exporter).
    @ObservationIgnored var exportHolds: () -> Bool = { false }

    /// Whether an adjustment is being dragged (a film-side control, Edit's, a layer's slider): the mask overlay steps
    /// aside meanwhile (MASKS-SPEC §6.1). Observed: the overlay reads it.
    private(set) var adjusting = false
    /// Whether a layer's one-step drag is open (`beganLayer` … `endedLayer`).
    var isMovingLayer: Bool { layerMoving }
    /// A control is held: a film-side one (`began`), Edit's (`beganEdit`) or a layer's or a tool's on the picture
    /// (`beganLayer`). The page is made again for another frame while one is (`DevelopWorkspace.pageHolds`): the
    /// control's own drag lives in its view, which must not carry it to the next frame's session (2.4.0 A2b).
    var controlHeld: Bool { dragging != nil || editing || layerMoving }

    /// The edit's mask layers.
    var maskLayers: LocalLayers? { edit.layers }
    /// The layers as the page shows them: the one under a moving slider (`moveLayer`), else the edit's.
    var shownMaskLayers: LocalLayers? { movingLayers ?? edit.layers }
    /// The layer picked, as it stands on the page.
    var pickedMaskLayer: LocalLayer? { maskPick.flatMap { shownMaskLayers?[$0] } }

    /// A layer's values since `beganLayer`, not yet the edit's. Observed on its own, as `moving` is.
    private var movingLayers: LocalLayers?
    @ObservationIgnored private var layerMoving = false
    /// A 场景 layer's value waiting for the pointer to rest (`filmSidePause`).
    @ObservationIgnored private var layerRest: Task<Void, Never>?

    /// Refused while an export reads the frame: said at the panel's foot.
    private func layerActRefused() -> Bool {
        guard exportHolds() else { return false }
        maskNote = L("This picture is being exported. Its layers wait until the export is done.")
        return true
    }

    /// One layer act: one step, named `label` (nil: by the field it moved, `HistoryFields.layerTable`).
    @discardableResult
    private func layerAct(_ label: HistoryLabel?, _ mutate: (inout LocalLayers) -> Void) -> Bool {
        guard LayerRules.takesMasks(layerPiece), !layerActRefused() else { return false }
        maskNote = nil
        func apply() { change { e in var l = e.layers ?? LocalLayers(); mutate(&l); e.layers = l.kept } }
        if let label { recording(.develop, label) { apply() } } else { apply() }
        return true
    }

    /// **+**, and the first stroke of a tool with 胶片 picked: a new layer, picked, in `stage` (nil: the mode in front's,
    /// 冲洗 → 场景, 编辑 → 成片), named for how it was made (`MaskRules.name`) with `parts` as its mask. Refused past 8 a
    /// stage, with the reason at the panel's foot. The layer's id, or nil where it was refused.
    @discardableResult
    func makeLayer(_ made: MaskRules.Made = .empty, parts: [MaskPart] = [], stage: LayerStage? = nil, name: String? = nil) -> UUID? {
        let stage = stage ?? MaskRules.stage(for: surface == .edit ? .edit : .develop)
        guard LayerRules.takesMasks(layerPiece) else { return nil }
        if let refusal = MaskRules.refusal(adding: stage, to: edit.layers) { maskNote = refusal; return nil }
        var layer = LocalLayer(name: name ?? MaskRules.name(made, among: edit.layers), stage: stage, parts: parts)
        // The decode's geometry it is made on (RFC-052 §8.1): the row's mark when lens correction changes after.
        layer.madeOn = MaskMadeOn(lensCorrection: edit.decode.lensCorrection, lensWord: lensWord)
        guard layerAct(HistoryLabel("New Layer"), { $0.items.append(layer) }) else { return nil }
        maskPick = layer.id
        return layer.id
    }

    /// What 主体 · 背景 · 人 find on (`SubjectFinder`, RFC-052 §5): the frame's own file and the decode the edit asks of
    /// it, and a RAW's kept decode at the page's size where there is one (`RawProxy`; the finder reads it only where it
    /// is at least its rendition's size). Nil where the frame has nothing to read (an original that is away).
    var findSource: FindSource? {
        guard let frame, let url = frame.developSource else { return nil }
        let raw = frame.developsFromRAW
        return FindSource(frame: frame.id, url: url, isRAW: raw, decode: edit.decode,
                          proxy: raw ? darkroom?.proxy(frame, decode: edit.decode)?.url : nil,
                          // The file's own decoder: a file LibRaw refused is found on Apple's decode (2.5.0).
                          decoder: RawDecoderChoice.forFile(url))
    }

    /// The found masks' files the page's history names in memory — what the store may not have been sent yet: the
    /// close's sweep keeps them (`FoundMaskKeeping.pageClosed`'s `extra`).
    var historyFoundAssets: Set<String> {
        history.states.reduce(into: Set<String>()) { $0.formUnion($1.map { FoundMaskKeeping.assets($0.edit) } ?? []) }
    }

    /// A part joined to the picked layer's mask (a tool's stroke or drag with a mask layer picked; 组合蒙版's join): one
    /// step, "主体 1 · 蒙版". False with no mask layer picked: the tool makes a layer instead (`makeLayer`).
    @discardableResult
    func addPart(_ part: MaskPart, to id: UUID? = nil) -> Bool {
        guard let id = id ?? maskPick, edit.layers?[id] != nil else { return false }
        return layerAct(nil) { $0[id]?.parts.append(part) }
    }

    /// One part of a layer's mask changed (its join, its eye, a gradient's handle let go): one step.
    func changePart(_ id: UUID, part: UUID, _ mutate: (inout MaskPart) -> Void) {
        layerAct(nil) { l in
            guard var layer = l[id], let i = layer.parts.firstIndex(where: { $0.id == part }) else { return }
            mutate(&layer.parts[i])
            l[id] = layer
        }
    }

    /// A part's × : removed, one step; Undo brings it back.
    func removePart(_ id: UUID, part: UUID) {
        layerAct(nil) { $0[id]?.parts.removeAll { $0.id == part } }
    }

    /// **−** and 删除图层: the layer goes, asking nothing (Undo restores it). The pick moves to the row that took its
    /// place — the next older layer — or the one above it, or 胶片.
    func removeLayer(_ id: UUID) {
        guard let items = edit.layers?.items, let i = items.firstIndex(where: { $0.id == id }) else { return }
        guard layerAct(HistoryLabel("Delete Layer"), { $0[id] = nil }) else { return }
        if maskPick == id { maskPick = i > 0 ? items[i - 1].id : items.count > 1 ? items[i + 1].id : nil }
    }

    /// 复制图层: a copy beside it, newer, picked, its parts with ids of their own; refused past 8 a stage.
    @discardableResult
    func duplicateLayer(_ id: UUID) -> UUID? {
        guard let layer = edit.layers?[id] else { return nil }
        if let refusal = MaskRules.refusal(adding: layer.stage, to: edit.layers) { maskNote = refusal; return nil }
        var copy = layer
        copy.id = UUID()
        copy.name = MaskRules.duplicateName(of: layer.name, among: edit.layers)
        for i in copy.parts.indices { copy.parts[i].id = UUID() }
        let made = copy
        guard layerAct(HistoryLabel("Duplicate Layer"), { l in
            let at = (l.items.firstIndex { $0.id == id } ?? l.items.count - 1) + 1
            l.items.insert(made, at: at)
        }) else { return nil }
        maskPick = copy.id
        return copy.id
    }

    /// The eye: the layer in the picture or not, written with the edit (one step).
    func setLayerOn(_ id: UUID, _ on: Bool) { changeLayer(id) { $0.on = on } }

    /// Renamed in place: an empty name keeps the old one.
    func renameLayer(_ id: UUID, _ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, edit.layers?[id]?.name != trimmed else { return }
        changeLayer(id) { $0.name = trimmed }
    }

    /// 反相.
    func setLayerInverted(_ id: UUID, _ invert: Bool) { changeLayer(id) { $0.invert = invert } }

    /// **The stage switch** (drawing 11, PRD-E §9 decision 2): the mask, the name, the opacity and the eye stay; the
    /// other stage's adjustments from zero. One step: one Undo brings the old stage and its values back. Where the old
    /// adjustments were not zero, the line under the switch says they start again (`stageNotice`). Refused where the
    /// other stage holds 8 already.
    func switchStage(_ id: UUID, to stage: LayerStage) {
        guard let layer = edit.layers?[id], layer.stage != stage else { return }
        var others = edit.layers
        others?[id] = nil
        if let refusal = MaskRules.refusal(adding: stage, to: others) { maskNote = refusal; return }
        let restarts = MaskRules.restarts(layer)
        guard layerAct(nil, { $0[id] = layer.moved(to: stage) }) else { return }
        if restarts { stageNotice = id }
    }

    /// A layer's field changed by a tap, a typed number, a switch: one step, named by the field.
    func changeLayer(_ id: UUID, _ mutate: (inout LocalLayer) -> Void) {
        guard var layer = edit.layers?[id] else { return }
        let was = layer
        mutate(&layer)
        guard layer != was else { return }
        let made = layer
        layerAct(nil) { $0[id] = made }
    }

    /// The pointer landed on a layer's slider (不透明度, a 场景 or 成片 control): one step until it lifts. A tool on the
    /// picture (a stroke, a gradient's drag: `MaskStage`) is the same one step, with `adjusting` false: it changes the
    /// mask, and the overlay shows itself for it rather than stepping aside.
    func beganLayer(adjusting: Bool = true) {
        guard !layerMoving, LayerRules.takesMasks(layerPiece), !layerActRefused() else { return }
        beginHistoryTransaction()
        // Written only when it changes (an observed write re-makes its readers, `moveLayer`'s note).
        if self.adjusting != adjusting { self.adjusting = adjusting }
        layerMoving = true
        Layer2Copies.shared.hold(frameID)
    }

    /// A layer's slider on the move (between `beganLayer` and `endedLayer`). A 成片 layer's value is Edit's pass's at
    /// once, nothing developed; a 场景 layer's is committed when the pointer rests for `filmSidePause` — a develop at
    /// the live tier, as a film-side control's — and again at the lift. Outside a drag, `changeLayer`.
    func moveLayer(_ id: UUID, _ mutate: (inout LocalLayer) -> Void) {
        guard layerMoving else { changeLayer(id, mutate); return }
        var next = movingLayers ?? edit.layers ?? LocalLayers()
        guard var layer = next[id] else { return }
        let was = layer
        mutate(&layer)
        guard layer != was else { return }
        next[id] = layer
        movingLayers = next
        // Only what changes the 场景 stage's wire waits for a develop; a 成片 layer, its opacity included, is the pass's.
        var shown = edit
        shown.layers = next.kept
        showFinished(shown)
        guard layer.stage == .scene else { return }
        // Written only when it changes: an observed property notifies on every write, and the page's status line
        // reads the scheduler — a write per pointer move re-made the whole Develop page each move (2.4.0 A1: the main
        // actor busy ~30 ms a move in SwiftUI's update under a stroke, by `sample`).
        if scheduler.frontend.interaction != .dragging(.shoot) { scheduler.frontend.interaction = .dragging(.shoot) }
        layerRest?.cancel()
        layerRest = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.filmSidePause * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.landMovingLayers()
        }
    }

    /// What a moving slider left becomes the edit: inside the drag's one step.
    private func landMovingLayers() {
        layerRest?.cancel(); layerRest = nil
        guard let next = movingLayers else { return }
        movingLayers = nil
        change { $0.layers = next.kept }
    }

    /// The pointer lifted: the value is the edit's, and the drag one step.
    func endedLayer() {
        guard layerMoving else { return }
        landMovingLayers()
        adjusting = false
        layerMoving = false
        if dragging == nil, scheduler.frontend.interaction != .idle { scheduler.frontend.interaction = .idle }
        Layer2Copies.shared.release(frameID)
        endHistoryTransaction()
    }

    /// ↺ on 调整: the layer's adjustments back to zero, the mask as it is (one step).
    func resetLayerAdjustments(_ id: UUID) {
        changeLayer(id) { l in
            if l.scene != nil { l.scene = SceneDeltas() }
            if l.finished != nil { l.finished = FinishedDeltas() }
        }
    }

    // MARK: asking for the render

    /// What the page's picture is developed of: the edit — and **under a gesture on the marks, the edit without its 底片
    /// marks** (the owner's hand test of 2.4.1, 2026-11-16: "when dragging it, the old location of watermark is still
    /// shown on canvas"). A 底片 mark is in the developed picture, so a picture of the edit carries it at its old place
    /// while the overlay draws it at the pointer's; under the gesture the page develops the frame without them (from its
    /// kept clean decode: no decode) and the overlay draws every 底片 mark live (`WatermarkCanvasStage.drawsLive`), until
    /// the lift develops them where they went. One develop at the gesture's first move; a click that moves nothing asks
    /// for none.
    ///
    /// **And while 修复 owns the canvas, the edit with the repairs it held** (`heldRepairs`, DESIGN 2.5.0 §1): a mark is
    /// saved and outlined, and the film is not developed again for it until the page is left or Develop Now is pressed.
    var developTarget: FrameEdit {
        var target = gestureTarget
        if let heldRepairs { target.repairs = heldRepairs }
        return target
    }

    /// The edit as a gesture on the 底片 marks develops it: without them under the gesture.
    private var gestureTarget: FrameEdit {
        guard movingMarks != nil, let frame, !frame.isComposite else { return shownEdit }
        return WatermarkRules.underGesture(edit, isComposite: false)
    }

    /// Whether the page's picture is being developed without the 底片 marks the edit has (`developTarget`): the zoom's
    /// full render, which carries them, is not laid over it meanwhile. Repair's held marks are not that: the zoom's render
    /// is of the held repairs too (`FullView.holdRepairs`), so it stays over the canvas while marks are placed.
    var cleanUnderGesture: Bool { movingMarks != nil && gestureTarget != edit }

    /// A gesture on the marks moved them: under it, the picture without the 底片 marks is asked for (`developTarget`).
    func requestUnderGesture() { request() }

    private func request() {
        guard let frame else { return }
        let target = developTarget
        let layers = owed(to: target)
        guard !layers.isEmpty else { return }
        // Already on its way.
        if let asked, ChangeDescriber.layers(from: asked.target, to: target).isEmpty, isCurrent(asked.piece),
           isCurrent(double: asked.double) { return }
        submit(frame, target: target, layers: layers, opening: false)
    }

    /// A develop of the page's is asked for. Where it would read an original
    /// that stays in Photos and is not here — the frame's own, or one of a
    /// pair's frames' — that is brought first, and the page's picture asked
    /// for when it has come.
    private func submit(_ frame: LibraryFrame, target: FrameEdit, layers: Set<ParamLayer>, opening: Bool) {
        // A RAW's proxy stands for an original that is away: only an export needs the file itself.
        if let darkroom, darkroom.needsBringing(frame, edit: target) { return bring(frame) }
        ask(frame, target: target, layers: layers, opening: opening)
    }

    /// The original is fetched into the working copies (`Originals`), once
    /// however many edits are made meanwhile; then one develop that opens the
    /// frame, of the edit as it stands by then. One that cannot be brought
    /// leaves the page with the picture it has, and the line says why.
    private func bring(_ frame: LibraryFrame, again: Int = 0) {
        guard bringing == nil, let darkroom else { return }
        notBrought = nil
        bringing = Task { [weak self] in
            let brought = await darkroom.bring(frame, asked: true)
            guard let self, !Task.isCancelled else { return }
            self.bringing = nil
            guard self.opened, let frame = self.frame else { return }
            if brought != .here {
                self.notBrought = brought.words
                self.latitude = .unavailable(L("Not measured"))
            } else if darkroom.isAway(frame), again < 2 {
                // What the frame reads changed meanwhile — a pair given another frame: that is brought too.
                self.bring(frame, again: again + 1)
            } else {
                self.ask(frame, target: self.edit, layers: [], opening: true)
            }
        }
    }

    private func ask(_ frame: LibraryFrame, target: FrameEdit, layers: Set<ParamLayer>, opening: Bool) {
        // With a film edge the canvas is the film, not the picture, and is
        // priced as that (`FrameEdit.canvas`; a pair's piece, `LibraryFrame.canvas`).
        let canvas = frame.canvas(target)
        // The page's first develop opens the frame: its decode is part of the
        // job, priced by the original's size (`RenderJob.original`). So does
        // a develop from other pixels than the one before it.
        let source = darkroom?.sourceKey(frame, edit: target, longEdge: frame.previewDevelopLongEdge(target))
        let opens = opening || (source != nil && (source != askedSource || source != renderedSource))
        let job = RenderJob(frameID: frameID,
                            kind: opens || layers.contains(.shoot) ? .canvasDevelop : .canvasReprint,
                            tier: .live, canvas: canvas, layers: layers,
                            what: opening ? StockCatalog.shared.pairText(frame.filmed(target))
                                          : ChangeDescriber.what(from: rendered, to: target),
                            decodesOriginal: opens, original: opens ? (darkroom?.openSize(frame, edit: target) ?? frame.originalSize) : nil,
                            // A half-frame pair's frames that print as their own: each a reprint
                            // of the same negative, cut in along its hole (`PrintLayers.swift`).
                            printLayers: darkroom?.printLayers(frame, edit: target) ?? 0,
                            // A cropped frame's decode is larger than its canvas (`previewDevelopLongEdge`).
                            opens: frame.previewDevelopOpens(target),
                            // A RAW with no proxy here: a first open, priced as its decode (`CostModel`).
                            rawDecode: opens && (darkroom?.decodesRAW(frame, edit: target) ?? false),
                            // Its 场景 layers' planes (RFC-052 §8.5); none for a piece of frames.
                            scenePlanes: frame.isComposite ? 0 : SceneLayerWire.priced(target.layers, source: frame.originalSize).planes,
                            scenePlaneBytes: frame.isComposite ? 0 : SceneLayerWire.priced(target.layers, source: frame.originalSize).bytes)
        // The frame's file, its decode and its whole wire, as they are now: the
        // engine asks for them on its own queue. A frame with nothing to develop
        // from (a demo picture, an original that is away) is not submitted.
        if let darkroom, !darkroom.prepare(job, frame: frame, edit: target, purpose: .canvas,
                                           longEdge: frame.previewDevelopLongEdge(target),
                                           keepsBaseSource: cleanUnderGesture || heldRepairs != nil) { return }
        #if DEBUG && SPK_ENGINE
        TransitionMarks.mark("drag.ask")
        #endif
        let id = scheduler.submit(job)
        let piece = frame.pair, double = frame.double?.developed
        asked = (id, target, piece, double)
        if let stamp = darkroom?.stamp(of: job.id) {
            sentLately.append((stamp, target))
            if sentLately.count > 4 { sentLately.removeFirst() }
        }
        askedSource = source
        if !opening {
            // Written when they change: each write is a save of the settings and an update of what reads them.
            if settings.lastFilm != target.params.filmStock { settings.lastFilm = target.params.filmStock }
            if settings.lastPaper != target.params.printStock { settings.lastPaper = target.params.printStock }
        }
        Task { [weak self] in
            guard let self else { return }
            var finished = false
            if case .finished = await self.scheduler.outcome(of: id) {
                #if DEBUG && SPK_ENGINE
                TransitionMarks.mark("job.ended")
                #endif
                finished = true
                self.rendered = target
                self.noteRepairsPending()
                self.renderedPair = piece
                self.renderedDouble = double
                self.renderedSource = source
                // The page's first picture is measured at once; an edit's when it settles.
                self.measureSoon(after: opening ? 0 : Self.latitudePause)
                // Its lens correction is resolved once the first picture is on the page: Core Image's verdict (two draft
                // decodes, the first time a camera and lens are seen) stays off the open's critical time.
                // So is the black repair's measurement of a RAW (`RawBlack`, once a file), whatever its lens.
                if opening, self.lensResolution?.settled != true || self.blackUnresolved { self.resolveLens() }
                // A placement the engine has not solved — pasted from another frame, or
                // kept by a build with no engine — is solved now that the engine has
                // the frame as it stands (RFC-027 §4.1).
                self.fitPasted()
            }
            self.darkroom?.forget(id)
            if self.asked?.id == id { self.asked = nil }
            if self.releaseOwed, self.asked == nil { self.releaseSourceIfIdle() }
            // What has landed may not be the edit as it stands, with no later job
            // asked for it: a ruler taken out and brought back within one develop
            // asks for nothing at the time, the edit being the last picture's
            // again. The page then showed the develop that was out, under
            // controls that said otherwise, until the next edit (the Scene
            // Placement work found it in the simulator, 2026-10-07: Film Exposure
            // out to +0.5 and back, the dial at 0.0 and the picture at +0.5). So
            // whatever is still owed is asked for now.
            if finished { self.request() }
        }
    }

    // MARK: the latitude reading

    private func measureSoon(after seconds: Double) {
        guard measuresLatitude, opened else { return }
        measuring?.cancel()
        measuring = Task { [weak self] in
            if seconds > 0 { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
            guard !Task.isCancelled else { return }
            await self?.measure()
        }
    }

    /// The edit the engine's session on this frame is of, with its placement
    /// taken out — where that is certain: the last render that landed is of
    /// the picture as the page has it, and none of another picture is on its
    /// way. Nil while the page is catching up with anything but a placement.
    private var settled: FrameEdit? {
        let base = rendered.withoutPlacement
        guard ChangeDescriber.layers(from: base, to: shownEdit.withoutPlacement).isEmpty, isCurrent(renderedPair),
              isCurrent(double: renderedDouble) else { return nil }
        if let asked, !ChangeDescriber.layers(from: base, to: asked.target.withoutPlacement).isEmpty { return nil }
        return base
    }

    /// Ask the engine's session on this frame for its reading: what this film
    /// and paper hold, where the scene sits, and the engine's own Fit of the
    /// frame's placement as it stands. The reading is what the rulers' steps
    /// are solved on until the next one (`ground`).
    private func measure() async {
        // GPU work is refused in the background; the next develop asks again.
        guard let darkroom, opened, scheduler.frontend.scene == .active else { return }
        // A placement the engine has not solved is not the frame's yet: as metered.
        let settings = edit.placementNeedsFit ? edit.params.sceneLatitude.withoutPlacement : edit.params.sceneLatitude
        // What the reply will be of, where that is certain, and whether the
        // picture moves on while it is out.
        let of = settled, turn = turns, piece = frame?.pair
        // A half-frame pair: the frame the placement is of, measured by itself.
        var request = settings.request
        request.region = region
        let answer = await darkroom.sceneLatitude(frameID, request: request)
        // Enable HDR's curve where the develops do not carry it: the medium was just probed, so a cache hit.
        if opened, !Task.isCancelled, !EngineRouter.curveWithDevelop(filmedEdit) { askCurve() }
        guard let answer, opened, !Task.isCancelled else { return }
        switch answer {
        case .success(let reply):
            if let of, turn == turns, settled != nil {
                measured = (reply, of, piece)
                draw()
            } else {
                // Of a picture the page has moved on from: a reading for the card
                // until the next, and nothing a ruler is solved on.
                latitude = .measured(LatitudeReadout(reply))
            }
            // The engine stays the judge: its Fit of these pull-backs against the
            // solve made here, on the measurement it has just made.
            if let apart = reply.disagreement(with: settings) {
                log.error("scene placement: the app's solve is not the engine's on this frame: \(apart, privacy: .public)")
            }
        case .failure(.failed(let message)), .failure(.resource(let message)): latitude = .refusal(message)
        case .failure(.cancelled): break
        }
    }

    /// The card, from the engine's last measurement and the frame's placement
    /// as it stands: the engine's own Fit where its reply is of exactly these
    /// pull-backs, and the same solve made here where a ruler has moved since.
    /// So the card follows the finger, and the engine's own drawing replaces
    /// it when the picture has developed and been measured again.
    private func draw() {
        guard let ground else { return }
        let settings = edit.placementNeedsFit ? edit.params.sceneLatitude.withoutPlacement : edit.params.sceneLatitude
        let same = ground.fit.highlight.pullBack == settings.highlightPullBack
            && ground.fit.shadow.pullBack == settings.shadowPullBack
        var readout = LatitudeReadout(same ? ground : ground.placed(settings))
        // RFC-051: the curve and exposure the engine measured this reading on, so the Decode curve
        // shows its after-curve rows as exact for that curve and no other. `ground` is of the edit
        // as it stands, so `measured.of` is the edit the reply was made of.
        if let of = measured?.of {
            readout.measuredOn = DecodeStamp(curve: of.params.sceneCurve, exposureEV: of.params.exposureCompensationEV)
        }
        let reading = LatitudeReading.measured(readout)
        if latitude != reading { latitude = reading }
    }

    // MARK: Scene Placement

    /// The measurement a ruler's step is solved on: the engine's last, for as
    /// long as it is of the picture on the page — nothing but the placement has
    /// changed since. Nil until the page's first develop has been measured, and
    /// from any other edit until its develop has been: the rulers wait.
    private var ground: SceneLatitudeReply? {
        guard let measured, ChangeDescriber.layers(from: measured.of, to: edit.withoutPlacement).isEmpty else { return nil }
        // A half-frame pair: and the piece is the one that was measured — the same pictures, exposed the same.
        if let now = frame?.pair {
            guard let was = measured.piece, !now.changes(from: was).contains(.pixels) else { return nil }
        }
        return measured.reply
    }

    /// Scene Placement as the Scene tab shows it: what each ruler offers on
    /// this frame, and the line under the two.
    var placement: PlacementPanel {
        let settings = edit.params.sceneLatitude
        // The drawings' own library, and a build whose engine is not running:
        // nothing measures the frame, and the rulers are numbers.
        guard measuresLatitude else { return .numbers(settings) }
        // A pasted placement waits for the engine's Fit, and a page for its
        // first measurement: the rulers wait with them.
        guard !edit.placementNeedsFit, let measured else { return .waiting(settings, note: pastedNote) }
        var panel = ScenePlacement.panel(settings, on: measured.reply, moved: placementMoved)
        if let pastedNote { panel.note = pastedNote }
        if ground == nil {
            // Another edit's develop has not been measured yet. The rulers wait
            // on the scales they had, rather than slide to plain ones and back.
            panel.highlight.enabled = false
            panel.shadow.enabled = false
            panel.note = pastedNote
        }
        return panel
    }

    /// A ruler's `onEditingChanged`: a finger landing on Scene Placement's
    /// `side`, and lifting. The line under the rulers speaks of that ruler's
    /// end from here on.
    func placing(_ side: PlacementSide) -> (Bool) -> Void {
        { [weak self] down in
            guard let self else { return }
            if down {
                if self.placementMoved != side { self.placementMoved = side }
                if self.pastedNote != nil { self.pastedNote = nil }
                self.began(.shoot)
            } else {
                self.ended()
            }
        }
    }

    /// A step of one of the two rulers: `side` asked for `asked` stops. Solved
    /// here and now, on the engine's last measurement of the frame, and
    /// committed with its curve in the same call — the pull-back the Fit takes
    /// nearest to what was asked (`ScenePlacement.place`). Nothing is asked of
    /// the engine, so nothing waits behind a develop; the change itself is an
    /// edit like any other, and develops when the finger rests.
    func placeScene(_ asked: Double, moving side: PlacementSide) {
        guard measuresLatitude else {
            change { $0.params.sceneLatitude[side] = max(0, asked) }
            return
        }
        // Not measured as it stands: the rulers wait, and the page does not offer them.
        guard !edit.placementNeedsFit, let ground else { return }
        let settings = edit.params.sceneLatitude
        // A ruler under a finger publishes its stop again and again: only a
        // change of pull-back is a step.
        guard max(0, asked) != settings[side] else { return }
        let started = DispatchTime.now().uptimeNanoseconds
        // Nil: the Fit takes nothing on this side as things stand. The panel says why.
        guard let placed = ScenePlacement.place(asked, moving: side, in: settings, on: ground), placed != settings else { return }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
        change { $0.params.sceneLatitude = placed }
        log.info("scene placement: \(side.name, privacy: .public) asked \(asked, format: .fixed(precision: 2)), placed \(placed[side], format: .fixed(precision: 2)) beside \(placed[side.other], format: .fixed(precision: 2)); highlight knee \(placed.highlightKnee, format: .fixed(precision: 3)) room \(placed.highlightRoom, format: .fixed(precision: 3)), shadow knee \(placed.shadowKnee, format: .fixed(precision: 3)) room \(placed.shadowRoom, format: .fixed(precision: 3)); solved here in \(ms, format: .fixed(precision: 3)) ms")
    }

    /// A placement the engine has not solved — pasted from another frame, or
    /// kept as numbers by a build with no engine — is the engine's own to
    /// solve, on this frame as it last developed it (RFC-027 §4.1). Taken: it
    /// is committed, a change like any other. Refused: it is turned off, and
    /// the panel says why. The rulers wait meanwhile.
    private func fitPasted() {
        guard edit.placementNeedsFit, opened, fitting == nil, let darkroom, darkroom.makesPictures else { return }
        // The engine solves on the picture it last developed, which has to be
        // this one: a develop still on its way asks again when it lands.
        guard let of = settled else { return }
        let want = edit.params.sceneLatitude, turn = turns, frameID = frameID
        var request = want.request
        request.region = region
        fitting = Task { [weak self] in
            let answer = await darkroom.sceneLatitude(frameID, request: request)
            guard let self, !Task.isCancelled else { return }
            self.fitting = nil
            guard self.opened else { return }
            // The frame moved on while the Fit was out: asked again, now or
            // when its develop lands.
            guard self.edit.placementNeedsFit, self.edit.params.sceneLatitude == want, turn == self.turns,
                  self.settled != nil else { self.fitPasted(); return }
            self.take(answer, of: of)
        }
    }

    /// The engine's answer to a pasted placement: the one place one lands.
    private func take(_ answer: Result<SceneLatitudeReply, EngineError>?, of base: FrameEdit) {
        switch answer {
        case .success(let reply):
            // The reply measures the frame as well: the rulers have their ground at once.
            measured = (reply, base, frame?.pair)
            pastedNote = reply.fit.valid ? nil : reply.fit.note
            changeWithoutHistory { e in
                if !e.params.sceneLatitude.apply(reply.fit) {
                    // This frame cannot take it: off, with the reason on the panel.
                    e.params.sceneLatitude.highlightPullBack = 0
                    e.params.sceneLatitude.shadowPullBack = 0
                }
                e.placementNeedsFit = false
            }
        case .failure(let error):
            // The frame could not be measured at all; the card says why, and the
            // placement waits for a develop the engine can measure.
            pastedNote = PlacementNote(text: L("That placement cannot be solved on this frame."), refused: true)
            if case .failed(let message) = error { latitude = .refusal(message) }
        case nil:
            break       // No session on this frame yet: asked again when a develop lands.
        }
    }
}

private extension FrameEdit {
    /// This edit with a held slider's settings. **The Scene Placement stays this edit's**: the engine solves a pasted one
    /// when a develop lands, which under a held slider is while it is held (`take`), and the settings moving were copied
    /// before it. Put back at the lift, the placement was the unsolved one for good, `placementNeedsFit` being answered.
    /// It is the one setting of the film's and the print's that anything but a control writes.
    func moved(_ params: FilmParams) -> FrameEdit {
        var e = self
        e.params = params
        #if DEBUG
        if OpenFrameSession.landsPlacement { return e }
        #endif
        e.params.sceneLatitude = self.params.sceneLatitude
        return e
    }

    /// This edit as a measurement sees it: the placement taken out — Scene
    /// Placement moves neither what the film and paper hold nor where the
    /// scene sits — and, under As Shot, the camera's own white balance left
    /// unsaid: the decode reads it, and the page's edit only learns of it
    /// afterwards (`OpenFrameSession.readAsShot`).
    var withoutPlacement: FrameEdit {
        var e = self
        e.params.sceneLatitude = params.sceneLatitude.withoutPlacement
        e.placementNeedsFit = false
        e.decode = e.decode.withoutCameraNumbers()
        return e
    }
}
