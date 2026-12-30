//  AppSettings.swift — the app's own preferences (B6), kept in UserDefaults.
//
//  Preferences, not a frame's settings: nothing here changes a picture that
//  has been made. What new frames start with, how large the preview copy is,
//  the export recipe Develop's ↑ shares with.

import Foundation
import Observation

@MainActor
@Observable
final class AppSettings {
    @ObservationIgnored private let defaults: UserDefaults?
    /// True while `init` reads what was kept. Every property below saves when
    /// it is set, and a save writes them all: without this, the first value
    /// read back would write the others' defaults over what was kept.
    @ObservationIgnored private var isLoading = true

    /// Move to the next library cell after rating one picture on Mac.
    var advanceAfterRating = false { didSet { save() } }

    /// What a new frame develops with. Nil is *Last used*.
    var newFrameFilm: String? { didSet { save() } }
    var newFramePaper: String? { didSet { save() } }
    /// The last pair a frame was developed with: what *Last used* means.
    var lastFilm = "kodak_portra_400" { didSet { save() } }
    var lastPaper = "kodak_portra_endura" { didSet { save() } }
    /// The preview copy's long edge. A placeholder until it is measured.
    var previewLongEdge = DevicePolicy.current.previewLongEdge { didSet { save() } }
    /// Keep an export going when the app is left (the operating system 26's continued-processing
    /// task; whether it keeps the GPU on this host is unverified: RFC-036 §9.5).
    var finishInBackground = true { didSet { save() } }
    /// The recipe Export opens with, and Develop's ↑ shares with.
    var recipe = ExportRecipe() { didSet { save() } }
    /// **The body**: the camera a new film edge is shot through — its gate,
    /// its margins, where the frame sits on the perforations (RFC-032 §26.1:
    /// one host is one camera). Drawn once at random the first time the app
    /// runs and moved by Settings' *Another*; a frame keeps the body it was
    /// given. 19 where nothing is kept (the drawings' own body).
    var bodySeed = 19 { didSet { save() } }
    /// Each slot contains just an encoded LeakSettings. A broken slot cannot
    /// invalidate its neighbours. Tests inject their own defaults as usual.
    var leakMemories: [String: Data] = [:] { didSet { save() } }

    /// **Pro-control**: the develop page's second level (the owner,
    /// 2026-10-07: "the basic version would have roughly the same information
    /// density as the current version with pro-control exposing more"). The
    /// switch at the end of the page's tabs; kept, so the page opens as it
    /// was left. It changes which controls a page shows and no picture.
    var proControl = false { didSet { save() } }
    /// F5's limits for what the app keeps on the device, in bytes: the working
    /// copies of originals, and the preview copies. design/flow's
    /// placeholders until they are measured. (They lived only in the library's
    /// report until 2026-10-10, and were the placeholders again at every launch.)
    var workingCopiesLimit: Int64 = 5 << 30 { didSet { save() } }
    var previewCopiesLimit: Int64 = 10 << 30 { didSet { save() } }
    /// The full-size renders' own budget, in bytes (the owner, 2026-10-24: "a LRU should also be
    /// maintained that cache the full-size render on the recently viewed certain amount of image depends
    /// on the cache size set by user"): the `.spkfull` files of the pictures looked at most recently,
    /// counted by their size on disk (a 100 MP RAW's is ~1 GB, a 12 MP JPEG's ~120 MB), apart from the
    /// thumbnails and previews (`previewCopiesLimit`) and the working copies (`workingCopiesLimit`).
    var fullRenderCacheLimit: Int64 = 8 << 30 { didSet { save() } }
    // Settings › Develop's *Lens Correction* (2.3: `settings.lensCorrection`, the whole library's) is gone with 2.4.0's
    // panel: 镜头校正 is each frame's own (`DecodeSettings.lensCorrection` and its fields), a new RAW starts with it on
    // (`ImportService`), and nothing reads the kept key; it is left in a person's defaults, unread.
    /// **Crop re-maps the frame** (Settings › Develop; v1.3.3's, restored 2026-10-26): whether
    /// Develop's crop changes the physical scale of grain, halation and the coupler diffusion. Off --
    /// the default, as in v1.3.3, and the physically true answer -- a crop shows less of the same
    /// negative. On, the cropped rectangle *is* the frame the Film Format describes
    /// (`FrameEdit.wireFilmFormatMM`). A statement about what a crop means in this app, not an edit:
    /// it is read where the wire is made (`EngineRouter.cropIsFrame`, `ExportService.cropIsFrame`), so a
    /// develop's stamp and a kept full render follow it, and switching it re-develops the open page.
    var cropRemapsFrame = false { didSet { save() } }
    /// **Canvas Colour Space** (2.2.1, Develop's "···" menu): the space Develop's canvas shows its picture in
    /// (`CanvasGamut`); ProPhoto RGB, the picture as it is made, unless another was chosen.
    var canvasGamut = CanvasGamut.proPhoto { didSet { save() } }
    /// **Check for updates at launch** (Settings › General, 2.2.1): once, a few seconds after a plain launch
    /// (`UpdateCheck`). On unless turned off.
    var checksForUpdates = true { didSet { save() } }
    var negativeHueByDefault = true { didSet { save() } }
    /// **Enable HDR by Default** (Settings › Develop on the Mac; the owner, 2026-11-03): every frame
    /// whose own Enable HDR was never set follows it (`FrameEdit.hdrByDefault`). Off until turned on — here, or by
    /// switching Enable HDR on a photograph, which sets it too (2.4.0, `OpenFrameSession.switchHDR`: the last state the
    /// person chose). A frame that chose keeps its choice; a slide that follows it is developed again when it moves
    /// (its stretch, `HDRGain`).
    ///
    /// **Exclusive with Enable EDR by Default** (the owner, 2026-11-16: HDR and EDR cannot both be on, so whichever was
    /// switched on last is what is remembered): turning one on turns the other off, here and by the page's switches;
    /// turning one off leaves the other as it was.
    var hdrByDefault = false {
        didSet {
            FrameEdit.hdrByDefault = hdrByDefault
            if hdrByDefault, edrByDefault { edrByDefault = false }
            save()
        }
    }
    /// **Enable EDR by Default** (Settings › Develop; the owner, 2026-11-16): every frame whose own Extended Dynamic Range
    /// (the print's, `FilmParams.extendedDynamicRange`) was never set follows it (`FilmParams.edrByDefault`). Off until
    /// turned on — here, or by switching EDR on a photograph (`OpenFrameSession.switchEDR`). Exclusive with
    /// `hdrByDefault`, as that says. A frame that follows it is developed with it: moving it is another picture of every
    /// such frame.
    var edrByDefault = false {
        didSet {
            FilmParams.edrByDefault = edrByDefault
            if edrByDefault, hdrByDefault { hdrByDefault = false }
            save()
        }
    }
    /// Which of the gallery's three views the Library shows (`GalleryView`): 全部 unless another was
    /// chosen (the owner, 2026-10-21: the reference device opens on 全部, the pill switches, and is remembered).
    var galleryView = GalleryView.all { didSet { save() } }
    /// **Allow agents to use SpektraLab** (Settings › General › Agents; ARCHITECTURE.md §7.16): whether a
    /// program on this Mac may call the app through its command line and MCP server (`AgentExecutor`).
    /// Off by default, and read at every call: it is the person's consent to another program changing
    /// their library, so turning it off refuses an agent's very next call.
    var agentAccess = false { didSet { save() } }
    /// **Space shows the original** (Settings › General › Keyboard; the owner, 2026-11-11): held — the
    /// original while the bar is down, as a finger held on the picture (PAGES.md W-X2), the default and what
    /// the page always did — or pressed, each press switching between the original and the develop.
    var spaceOriginal = SpaceOriginal.hold { didSet { save() } }
    /// **RAW decoder** (Settings › Develop; 2.4.2): Apple's — the default, every release's before 2.4.2 — or LibRaw, in its
    /// own helper (`LibRawDecode`). Handed to the decode as `RawDecoderChoice.current`, at launch and on a change; moving it
    /// is another picture of every RAW (its keys say which decoder made it), and the open ones are developed again
    /// (`AppServices.rawDecoderChanged`).
    var rawDecoder = RawDecoderChoice.system {
        didSet {
            RawDecoderChoice.current = rawDecoder
            save()
        }
    }

    enum SpaceOriginal: String, CaseIterable, Sendable {
        case hold, toggle
        /// Settings' words for it.
        var title: String {
            switch self {
            case .hold: L("Hold to show the original")
            case .toggle: L("Press to switch")
            }
        }
    }

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        defer { isLoading = false }
        guard let d = defaults else { return }
        leakMemories = (d.dictionary(forKey: "settings.leakMemories") ?? [:]).compactMapValues { $0 as? Data }
        newFrameFilm = d.string(forKey: "settings.newFrameFilm")
        newFramePaper = d.string(forKey: "settings.newFramePaper")
        lastFilm = d.string(forKey: "settings.lastFilm") ?? lastFilm
        lastPaper = d.string(forKey: "settings.lastPaper") ?? lastPaper
        if d.object(forKey: "settings.previewLongEdge") != nil { previewLongEdge = d.integer(forKey: "settings.previewLongEdge") }
        if d.object(forKey: "settings.finishInBackground") != nil { finishInBackground = d.bool(forKey: "settings.finishInBackground") }
        if let data = d.data(forKey: "settings.recipe"), let r = try? JSONDecoder().decode(ExportRecipe.self, from: data) {
            recipe = r
            // The 12 MP every recipe began at, once, to Full (`ExportRecipe.movedToFullKey`).
            if !d.bool(forKey: ExportRecipe.movedToFullKey + ".settings") {
                if recipe.size == ExportRecipe.formerDefaultSize {
                    recipe.size = .full
                    if let data = try? JSONEncoder().encode(recipe) { d.set(data, forKey: "settings.recipe") }
                }
                d.set(true, forKey: ExportRecipe.movedToFullKey + ".settings")
            }
        }
        let body = d.integer(forKey: "settings.bodySeed")
        bodySeed = FilmEdgeSettings.bodyRange.contains(body) ? body : Int.random(in: FilmEdgeSettings.bodyRange)
        if body != bodySeed { d.set(bodySeed, forKey: "settings.bodySeed") }
        advanceAfterRating = d.bool(forKey: "settings.advanceAfterRating")
        proControl = d.bool(forKey: "settings.proControl")
        if let kept = d.object(forKey: "settings.workingCopiesLimit") as? NSNumber, kept.int64Value > 0 { workingCopiesLimit = kept.int64Value }
        if let kept = d.object(forKey: "settings.previewCopiesLimit") as? NSNumber, kept.int64Value > 0 { previewCopiesLimit = kept.int64Value }
        if let kept = d.object(forKey: "settings.fullRenderCacheLimit") as? NSNumber, kept.int64Value > 0 { fullRenderCacheLimit = kept.int64Value }
        cropRemapsFrame = d.bool(forKey: "settings.cropRemapsFrame")
        canvasGamut = d.string(forKey: "settings.canvasGamut").flatMap(CanvasGamut.init(rawValue:)) ?? canvasGamut
        if d.object(forKey: "settings.checksForUpdates") != nil { checksForUpdates = d.bool(forKey: "settings.checksForUpdates") }
        negativeHueByDefault = d.object(forKey: "settings.negativeHueByDefault") as? Bool ?? true
        hdrByDefault = d.bool(forKey: "settings.hdrByDefault")
        // An initialiser's own assignment runs no `didSet`: what was kept is handed to the frames here, or a
        // relaunch would follow "off" until the box was touched again.
        FrameEdit.hdrByDefault = hdrByDefault
        // Never both: a store that says so (written by hand) keeps HDR's, the older of the two.
        edrByDefault = d.bool(forKey: "settings.edrByDefault") && !hdrByDefault
        FilmParams.edrByDefault = edrByDefault
        galleryView = d.string(forKey: "settings.galleryView").flatMap(GalleryView.init(rawValue:)) ?? galleryView
        agentAccess = d.bool(forKey: "agent.access")
        spaceOriginal = d.string(forKey: "settings.spaceOriginal").flatMap(SpaceOriginal.init(rawValue:)) ?? spaceOriginal
        rawDecoder = d.string(forKey: "settings.rawDecoder").flatMap(RawDecoderChoice.init(rawValue:)) ?? rawDecoder
        // As `hdrByDefault`: an initialiser's assignment runs no `didSet`.
        RawDecoderChoice.current = rawDecoder
    }

    /// Another camera body: a new gate, new margins, new holes.
    func anotherBody() {
        var next = bodySeed
        while next == bodySeed { next = Int.random(in: FilmEdgeSettings.bodyRange) }
        bodySeed = next
    }

    /// The pair a new frame develops with: the chosen default, or the last
    /// used — as a frame can have it (`StockCatalog.newFramePair`): on a paper
    /// that prints the film.
    var newFrameStocks: (film: String, paper: String) {
        StockCatalog.shared.newFramePair(film: newFrameFilm ?? lastFilm, paper: newFramePaper ?? lastPaper)
    }
    var newFramesText: String { newFrameFilm == nil ? L("Last used") : StockCatalog.shared.pairText(film: newFrameStocks.film, paper: newFrameStocks.paper) }

    private func save() {
        guard let d = defaults, !isLoading else { return }
        d.set(newFrameFilm, forKey: "settings.newFrameFilm")
        d.set(newFramePaper, forKey: "settings.newFramePaper")
        d.set(lastFilm, forKey: "settings.lastFilm")
        d.set(lastPaper, forKey: "settings.lastPaper")
        d.set(previewLongEdge, forKey: "settings.previewLongEdge")
        d.set(finishInBackground, forKey: "settings.finishInBackground")
        if let data = try? JSONEncoder().encode(recipe) { d.set(data, forKey: "settings.recipe") }
        d.set(bodySeed, forKey: "settings.bodySeed")
        d.set(leakMemories, forKey: "settings.leakMemories")
        d.set(advanceAfterRating, forKey: "settings.advanceAfterRating")
        d.set(proControl, forKey: "settings.proControl")
        d.set(NSNumber(value: workingCopiesLimit), forKey: "settings.workingCopiesLimit")
        d.set(NSNumber(value: previewCopiesLimit), forKey: "settings.previewCopiesLimit")
        d.set(NSNumber(value: fullRenderCacheLimit), forKey: "settings.fullRenderCacheLimit")
        d.set(cropRemapsFrame, forKey: "settings.cropRemapsFrame")
        d.set(canvasGamut.rawValue, forKey: "settings.canvasGamut")
        d.set(checksForUpdates, forKey: "settings.checksForUpdates")
        d.set(negativeHueByDefault, forKey: "settings.negativeHueByDefault")
        d.set(hdrByDefault, forKey: "settings.hdrByDefault")
        d.set(edrByDefault, forKey: "settings.edrByDefault")
        d.set(galleryView.rawValue, forKey: "settings.galleryView")
        d.set(agentAccess, forKey: "agent.access")
        d.set(spaceOriginal.rawValue, forKey: "settings.spaceOriginal")
        d.set(rawDecoder.rawValue, forKey: "settings.rawDecoder")
    }
}
