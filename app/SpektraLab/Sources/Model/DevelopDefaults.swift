//  DevelopDefaults.swift — Develop with Defaults' one rule: which pictures a batch may develop, and which it must leave.
//
//  DESIGN 2.5.0 §5; docs/rfc/2026-11-22-batch-develop.md; bedrock §2.10 ("the missing concept: what *edited* means").
//  **Protecting a person's edits from a batch is the one thing this feature must never get wrong**, so the rule is one
//  pure function of facts the app really has (`DevelopDefaultsRule.verdict`), and `tools/develop_defaults_selftest.swift`
//  holds it, red against a rule that calls an edited frame unedited.
//
//  **Edited** (the design's words): the person changed something — a frame whose history holds a step, or that has a
//  crop, a mask, a layer or a repair. The facts, and where each comes from:
//  - **its history** (`EditHistoryStore.listing`): any step at all, whatever its origin. A step the app records for
//    the person (Develop, Edit, a paste, a preset, a pair or a double) is theirs; an agent's acts for them, and a
//    step of an older build's or a sweep's is taken as theirs too — the rule errs on the side of leaving a picture
//    alone, never of developing over it.
//  - **the edit itself** (`FrameEdit`), for what a history cleared or never written cannot say: the frame's edit set
//    back to what it was born with (`asBorn`: the film and paper it holds, loaded as a new frame loads them, its seed,
//    a RAW's lens correction) and compared with the edit it has. Anything else that differs is a change: a crop or a
//    turn (a camera's DNG crop included: such a frame is left alone, the safe side), Edit's adjustments, layers and
//    masks, repairs, watermarks, the film edge, the date back, Film Simulation off, a white balance, an exposure, 镜头's
//    soft filter and aberrations, a lens profile, HDR Peak Brightness. Only what the engine writes back by itself (the
//    solved exposure, a RAW's exposure facts, the decoder's name, As Shot's numbers: `writeBacks`, each with its writer)
//    is not counted: it changes without anyone's hand.
//  - **its develop**: a frame never developed is developed with the defaults; one developed and untouched only where
//    its preview is missing (a batch run twice develops nothing the first one made).
//
//  Everything else is counted and skipped, never failed: a picture that is not connected, one that cannot be read, a
//  pair or a double exposure (a composite has two photographs' edits in it), one already under way.

import Foundation

enum DevelopDefaultsRule {
    /// What the app knows of one picture of a scope, just before it is touched.
    struct Facts: Equatable, Sendable {
        /// The picture has a frame (`LibraryFrame`); without one, the batch makes it as Develop would.
        var hasFrame = false
        /// A pair or a double exposure, by its row or its frame.
        var isComposite = false
        /// Its file is there to read (its disk connected, the file not moved).
        var isConnected = true
        /// A frame for it was asked of the library and none came, though its file is there: it cannot be read.
        var isUnreadable = false
        /// Steps in its edit history, of any origin.
        var historySteps = 0
        /// Its edit is not the one it was born with (`changedSinceBirth`).
        var editChanged = false
        /// Its film or paper is not the batch's (`stocksDiffer`). Where no history says who chose them, a frame's
        /// stocks cannot tell a person's choice from the defaults it was born under: either way it is left alone.
        var stocksDiffer = false
        /// It has been developed once (`LibraryFrame.developed`).
        var everDeveloped = false
        /// Its develop is not there to show (`shownDevelop` nil: never made, or its file gone).
        var previewMissing = true
        /// A develop of it is queued or under way.
        var isBusy = false
    }

    /// What a batch does with a picture.
    enum Verdict: String, Equatable, Sendable {
        /// Made a frame with the defaults (as Develop makes one), and developed.
        case makeAndDevelop
        /// A frame never touched and never developed: given the defaults again, and developed.
        case applyDefaults
        /// A frame never touched whose preview is missing: developed as it is.
        case developAgain
        /// Already under way: counted with the batch, not asked again (the queue would drop a second job anyway).
        case underWay
        /// Edited: left as it is.
        case edited
        /// Developed, untouched, its preview there: nothing to do (a batch run again on its own scope).
        case alreadyDeveloped
        /// Not connected: skipped.
        case notConnected
        /// Cannot be read: skipped.
        case unreadable
        /// A pair or a double exposure: skipped.
        case composite

        /// The batch develops it (or counts it as developing).
        var develops: Bool { self == .makeAndDevelop || self == .applyDefaults || self == .developAgain || self == .underWay }
    }

    /// The rule. Its order is the point: a composite and an edit are judged before anything about the develop, so no
    /// state of a develop can ever make an edited frame eligible.
    static func verdict(_ f: Facts) -> Verdict {
        if f.isComposite { return .composite }
        if f.hasFrame, f.historySteps > 0 || f.editChanged || f.stocksDiffer { return .edited }
        if !f.isConnected { return .notConnected }
        if f.isUnreadable { return .unreadable }
        guard f.hasFrame else { return .makeAndDevelop }
        if f.isBusy { return .underWay }
        if !f.everDeveloped { return .applyDefaults }
        if f.previewMissing { return .developAgain }
        return .alreadyDeveloped
    }

    /// The edit a frame was born with, given what it holds (`ImportService.frame`): the defaults, the film and paper it
    /// holds loaded as a new frame loads them, the film's long edge held to its photograph, its own seed, a RAW's lens
    /// correction on, no crop.
    static func asBorn(_ edit: FrameEdit, photo: PixelSize, isRAW: Bool) -> FrameEdit {
        var born = FrameEdit.default
        born.initialNegativeHueCorrection = edit.initialNegativeHueCorrection
        born.params.negativeHueCorrection = edit.initialNegativeHueCorrection
        born.params.printStock = edit.params.printStock
        born.params.load(film: edit.params.filmStock, recommendingPaper: false)
        born.params = born.params.heldToItsPhoto(photo)
        born.frameSeed = edit.frameSeed
        if isRAW { born.decode.lensCorrection = true }
        return born
    }

    /// Whether a frame's edit is not the one it was born with, leaving out only what the engine and the app write back
    /// by themselves (`writeBacks`).
    static func changedSinceBirth(_ edit: FrameEdit, photo: PixelSize, isRAW: Bool) -> Bool {
        let c = compared(edit, photo: photo, isRAW: isRAW)
        return c.edit != c.born
    }

    /// **What is set aside, and why each is**: a field is a write-back only where no control of a person's writes it — it
    /// is told apart by who writes it, never by its name. Each entry names its writer; a field that a person can set is
    /// compared, whatever else also writes it. Until 2026-11-25 the list also held 镜头's soft filter and aberrations
    /// (`FrameEdit.lens`), the lens correction's profile (`decode.lensProfile`) and HDR Peak Brightness (`hdrPeakStops`)
    /// as "the lens the resolver found" and "the HDR peak a develop measured": nothing but a person writes any of them
    /// (`LensEdgePanels`, `LensCorrectionPart` / `OpenFrameSession.setLensProfile`, the HDR section's slider, a paste of
    /// those groups — every writer in the tree is a person's act), so a frame where a person changed only one of them and
    /// whose history was cleared read untouched, and a batch would have developed over it.
    static let writeBacks: [(field: String, writer: String)] = [
        ("solvedEV", "the engine's meter (`OpenFrameSession`, a develop's solved exposure)"),
        ("placementNeedsFit", "the placement's own fit, asked again by the app when its window moves"),
        ("rawExposureFacts", "the RAW decode's report (`AppServices` / `OpenFrameSession.rawExposure`)"),
        ("decoder", "the stamp of the decoder that read the file"),
        ("schemaVersion", "the coder"),
        ("decode.temperature, decode.tint while As Shot", "the decode's camera white balance (`EngineHost` .asShot)"),
    ]

    /// The two edits `changedSinceBirth` holds side by side: the frame's, with the write-backs set aside, and the one it
    /// was born with. (A check lists where they differ.)
    static func compared(_ edit: FrameEdit, photo: PixelSize, isRAW: Bool) -> (edit: FrameEdit, born: FrameEdit) {
        var e = edit
        let born = asBorn(edit, photo: photo, isRAW: isRAW)
        e.solvedEV = born.solvedEV
        e.placementNeedsFit = born.placementNeedsFit
        e.rawExposureFacts = born.rawExposureFacts
        e.decoder = born.decoder
        e.schemaVersion = born.schemaVersion
        // As Shot: the decode writes the camera's own temperature and tint into the numbers (measured 2026-11-25: every
        // RAW the batch developed came back 4,471–6,759 K, not the 5,500 it was born with). A person's white balance
        // moves the choice off As Shot, which stays compared.
        if e.decode.temperatureAsShot { e.decode.temperature = born.decode.temperature }
        if e.decode.tintAsShot { e.decode.tint = born.decode.tint }
        return (e, born)
    }

    /// The film and paper a batch gives a frame: Settings › Develop's, resolved once when the sheet opens.
    struct Defaults: Equatable, Sendable {
        var film: String
        var paper: String
    }

    /// Whether a frame's film or paper is not the batch's: its stocks against the defaults loaded as a new frame loads
    /// them (a slide film keeps the paper it scans on).
    static func stocksDiffer(_ edit: FrameEdit, from d: Defaults, photo: PixelSize) -> Bool {
        let want = applying(d, to: edit, photo: photo).params
        return edit.params.filmStock != want.filmStock || edit.params.printStock != want.printStock
    }

    /// A frame never touched and never developed, given the defaults again: the film and paper loaded as a new frame
    /// loads them, the rest of its edit as it was born. (With `stocksDiffer` in the rule, a frame this reaches already
    /// holds them: it is kept so the batch writes the defaults the sheet showed, never trusting that.)
    static func applying(_ d: Defaults, to edit: FrameEdit, photo: PixelSize) -> FrameEdit {
        var e = edit
        e.params.printStock = d.paper
        e.params.load(film: d.film, recommendingPaper: false)
        e.params = e.params.heldToItsPhoto(photo)
        return e
    }
}
