//  SettingsClipboard.swift — what Copy Settings takes and what Paste writes.
//
//  The desktop's RFC-027 clipboard (`Model/SettingsClipboard.swift`, SpektraLab
//  `unpublished-revision`, the maintainer's), on the host: the same groups, ticked **at copy
//  time** on the Copy Settings sheet (C7), pasted from Select (B4).
//
//  A paste writes **settings, not solved numbers** (the owner's decision,
//  2026-09-28). The target meters its own exposure, keeps its own camera white
//  balance under As Shot, and fits its own Scene Placement curve. Crop, framing
//  and each frame's seed never travel.
//
//  The desktop's seventh group is masks, which the host does not have. The
//  host's seventh is **Film Edge & Date Back**, unticked by default (and not
//  offered at all were those features held back: `FeatureFlags`). The film,
//  its view, its gate and the date travel; the picture's place in the gate and
//  the frame's body stay the target's own, as a crop and a seed do.
//
//  Edit's three tools are three more groups (2026-10-15, design/v5): **Light**,
//  **Curve** and **Colour**, ticked by default. They are Layer 2
//  (`Adjustments`): a paste of them develops nothing.
//
//  **LUT** (2.5.0, DESIGN §7): the LUT reference (`Adjustments.lut`: which managed LUT, on, intensity) is a group of
//  its own, after Colour and ticked with Edit's three by default: a paste of it gives the target the same LUT, which
//  each Mac finds among its own managed LUTs (missing where it has none). **Never part of an Edit Combination**
//  (`transferable` takes it out, as it takes Lens Correction): a combination's groups are read by 2.4.2, whose
//  `ClipboardGroup` has no `lut` and would refuse the word; the LUT's portable home is Edit's own Presets, whose store
//  holds a group it does not know (`EditPresetStore`).
//
//  **High Dynamic Range** (2026-11-06, D5; PRD-B 2026-11-09): Decode's
//  高动态范围 group as it is drawn — the print's EDR (`FilmParams.extendedDynamicRange`, which Film & Paper carried
//  until then), Enable HDR (`FrameEdit.hdr`) and HDR Peak Brightness (`FrameEdit.hdrPeakStops`). A group of its
//  own, unticked when the sheet opens, offered on every Mac (its controls are greyed, not hidden, on one with no
//  HDR screen). Before the enlarger's, so Edit's three stay the list's last. EDR reprints; Enable HDR and the
//  peak develop nothing for a print; a slide's HDR is its stretched scan (`HDRGain.sdrWire`).
//
//  **解码's parts, each its own box** (2.4.1; a user's ask relayed by the owner, 2026-11-16: "把曲线、色调、色温、曝光
//  这几个都单独做成一个选项"). The sheet's Decode is a parent of four: Exposure (`filmExposure`, the box it always had,
//  now under Decode as the Decode section shows it), Temperature, Tint and Curve. `.decode` stays what 2.4.0 wrote
//  (all three of the white balance's two axes and the curve): a clip, a preset or a kept choice that says it reads
//  as its three parts (`expanded`), and all three are written back as `decode` (`stored`), so a copy of all of Decode
//  is the JSON 2.4.0 wrote and a 2.4.0 build reads it. A paste of Temperature or Tint carries As Shot as a mode
//  (`DecodeSettings.takeTemperature`, `takeTint`): each target's own camera, never the source's numbers.

import Foundation

enum ClipboardGroup: String, CaseIterable, Codable, Sendable, Identifiable {
    case filmAndPaper = "filmAndPaper", exposure = "exposure", whiteBalance = "whiteBalance",
        filmEffects = "filmEffects", printEffects = "printEffects", scenePlacement = "scenePlacement",
        filmEdgeAndDateBack = "filmEdgeAndDateBack"
    case light = "light", curve = "curve", colour = "colour"
    // V2 canonical leaves; legacy groups below retain their old meaning.
    case filmExposure = "filmExposure", format = "format", decode = "decode", enlarger = "enlarger",
        couplers = "couplers", preflash = "preflash"
    /// High Dynamic Range: EDR, Enable HDR and HDR Peak Brightness (the key is the 2026-11-06 group's).
    case hdr = "hdr"
    /// 编辑 › 镜头's settings on the negative (PRD-D §3.4): the 柔光镜 and the 像差. The vignette shown beside them
    /// is Layer 2's and travels with Light, as it always has. Offered while the engine has the filter.
    case lens = "lens"
    /// 水印 (PRD-8 §4.4, the group `watermark`): the photograph's watermarks, placed corner-anchored so a paste onto
    /// the other orientation keeps the corner; each pasted mark a new placement. Unticked by default (a frame's own,
    /// like the film edge); after HDR.
    case watermark = "watermark"
    /// 修复 (the repair layers): the photograph's repairs, spots and lines where they lie, and each kind's sensitivity —
    /// copied as they are (sensor dust sits at the same place of the sensor across a shoot: Lightroom Classic's spot
    /// sync and Capture One's copied heal layer do the same), each pasted layer a new one with new ids. Unticked by
    /// default: a scan's dust is its own frame's (自动查找 again on the target finds that frame's).
    case repair = "repair"
    /// 解码's parts (2.4.1): 色温, 色调 (each with its As Shot), and the decode's curve. What `.decode` was, one by one.
    case decodeTemperature = "decodeTemperature", decodeTint = "decodeTint", decodeCurve = "decodeCurve"
    /// 编辑 › 镜头's 镜头校正 (2.4.3, issue #144): on or off, the profile (automatic or a database lens) and its amounts
    /// (`DecodeSettings.lensFields`) — how a chosen lens reaches every selected photograph, by Paste Settings onto the
    /// selection; a RAW's own, so unticked by default as the film edge is, and never part of a preset (`transferable`).
    case lensCorrection = "lensCorrection"
    /// The LUT (DESIGN 2.5.0 §7): Layer 2's last step, its reference. A paste's and a preset's; never a combination's.
    case lut = "lut"

    var id: String { rawValue }

    /// The sheet's Decode, a box over these: the Decode section's parts, in its order (曝光 · 白平衡's two · 曲线).
    static let decodeParts: [ClipboardGroup] = [.filmExposure, .decodeTemperature, .decodeTint, .decodeCurve]
    /// What `.decode` meant until 2.4.1, and still means where it is read.
    static let decodeLeaves: Set<ClipboardGroup> = [.decodeTemperature, .decodeTint, .decodeCurve]

    /// Groups as this build holds them: `.decode` as its three parts.
    static func expanded(_ groups: Set<ClipboardGroup>) -> Set<ClipboardGroup> {
        guard groups.contains(.decode) else { return groups }
        return groups.subtracting([.decode]).union(decodeLeaves)
    }
    /// Groups as they are written: all three of Decode's parts as `.decode`, as 2.4.0 wrote it.
    static func stored(_ groups: Set<ClipboardGroup>) -> Set<ClipboardGroup> {
        guard groups.isSuperset(of: decodeLeaves) else { return groups }
        return groups.subtracting(decodeLeaves).union([.decode])
    }

    /// The boxes the sheet shows. A box for settings that cannot be seen or
    /// changed would be a box that lies.
    static var offered: [ClipboardGroup] {
        // Scene Placement has no control since the Decode curve replaced it (2026-10-24): a box
        // for it would be a box for something that cannot be seen. Decode is the white balance
        // and the curve.
        [.filmAndPaper, .filmExposure, .format, .filmEdgeAndDateBack, .hdr, .watermark, .repair,
         .enlarger, .decodeTemperature, .decodeTint, .decodeCurve, .couplers, .preflash, .lensCorrection, .light, .curve, .colour, .lut, .lens]
            .filter { $0 != .filmEdgeAndDateBack || FeatureFlags.filmEdge || FeatureFlags.dateBack }
            .filter { $0 != .lens || EngineFeatures.offers(.softFilter) || EngineFeatures.offers(.lensCharacter) }
            .filter { $0 != .lut || FeatureFlags.luts }
    }

    /// Ticked when the sheet opens: everything but the film edge, HDR, the watermarks, the repairs and the lens correction.
    static var defaultSelection: Set<ClipboardGroup> {
        Set(offered.filter { $0 != .filmEdgeAndDateBack && $0 != .hdr && $0 != .watermark && $0 != .repair && $0 != .lensCorrection })
    }


    /// The groups last ticked on the Copy Settings sheet, kept: what the Mac's ⌘C copies without
    /// asking, and what the Mac's sheet opens with. (Capture One's ⇧⌘C copies at once too; which groups
    /// it takes is set beforehand in its Adjustments Clipboard tool, where this app has the sheet.) Never copied yet, or nothing left that is still offered: `defaultSelection`.
    static let rememberedKey = "clipboard.groups"
    static func remembered(in defaults: UserDefaults = .standard) -> Set<ClipboardGroup> {
        // A 2.4.0 choice's Decode is its three parts, ticked as it was.
        let kept = expanded(Set((defaults.stringArray(forKey: rememberedKey) ?? []).compactMap(ClipboardGroup.init(rawValue:))))
            .intersection(offered)
        return kept.isEmpty ? defaultSelection : kept
    }
    static func remember(_ groups: Set<ClipboardGroup>, in defaults: UserDefaults = .standard) {
        guard !groups.isEmpty else { return }
        defaults.set(stored(groups).map(\.rawValue).sorted(), forKey: rememberedKey)
    }

    var title: String {
        switch self {
        case .filmExposure: L("Film Exposure")
        case .format: L("Format", as: "the develop tab")
        case .decode: L("Decode")
        case .enlarger: L("Enlarger")
        case .couplers: L("Couplers")
        case .preflash: L("Pre-flash")
        case .filmAndPaper: L("Film & Paper")
        case .exposure: L("Exposure")
        case .whiteBalance: L("White Balance")
        case .filmEffects: L("Film Effects")
        case .printEffects: L("Print Effects")
        case .scenePlacement: L("Scene Placement")
        case .filmEdgeAndDateBack: L("Film Edge & Date Back")
        case .hdr: L("High Dynamic Range")
        case .lens: L("Lens", as: "the edit section")
        case .watermark: L("Watermarks")
        case .lensCorrection: L("Lens Correction")
        case .repair: L("Repair", as: "the layer kind")
        case .decodeTemperature: L("Temperature")
        case .decodeTint: L("Tint")
        case .decodeCurve: L("Decode Curve")
        case .light, .curve, .colour, .lut: layer2Tool?.title ?? ""
        }
    }

    /// The name of a row under the sheet's Decode, as the Decode section names its part (曝光, 色温, 色调, 曲线);
    /// `title` elsewhere, where the row is not under Decode's name (the "what is held" line).
    var partTitle: String {
        switch self {
        case .filmExposure: L("Exposure")
        case .decodeCurve: L("Curve")
        default: title
        }
    }

    /// The Layer 2 tool a group carries; nil for the darkroom's groups.
    var layer2Tool: Adjustments.Tool? {
        switch self {
        case .light: .light
        case .curve: .curve
        case .colour: .colour
        case .lut: .lut
        default: nil
        }
    }

    /// The group's contents for one frame, as the sheet says them under the
    /// title: "Porta 400 · Supera Enduro", "Film +0.3 EV · Brightness 0".
    func summary(of edit: FrameEdit, catalog: StockCatalog = .shared) -> String {
        let p = edit.params
        switch self {
        case .filmExposure: return Fmt.signed(p.exposureCompensationEV) + " EV"
        case .format:
            let leak = edit.leak.summary.map { Fmt.dot + $0 } ?? ""
            return FilmFrame.named(p.filmFrame).title + Fmt.dot + L("Grain") + " " + Fmt.times(p.effects.grain) + Fmt.dot + L("Halation") + " " + Fmt.times(p.effects.halation) + leak
        case .lens:
            var parts: [String] = []
            if let f = edit.lens.filter { parts.append(f.label + " " + SoftFilter.strengthText(edit.lens.strength)) }
            if FeatureFlags.lensCharacter, let c = edit.lens.character { parts.append(c.label) }
            return parts.isEmpty ? L("Off") : parts.joined(separator: Fmt.dot)
        case .decode:
            let balance = L(shown: edit.decode.whiteBalance.rawValue)
            return p.sceneCurve.isIdentity ? balance : balance + Fmt.dot + L("Curve")
        case .decodeTemperature:
            return edit.decode.temperatureAsShot ? L("As Shot") : "\(Int(edit.decode.temperature.rounded())) K"
        case .decodeTint:
            return edit.decode.tintAsShot ? L("As Shot") : Fmt.signed(edit.decode.tint, decimals: 0)
        case .decodeCurve:
            return p.sceneCurve.isIdentity ? L("Off") : L("Curve")
        case .enlarger: return Fmt.signed(p.printBrightnessStops) + " EV" + Fmt.dot + Fmt.signed(p.yFilterShift) + Fmt.dot + Fmt.signed(p.mFilterShift)
        case .couplers: return Fmt.times(p.effects.couplers)
        case .preflash:
            let dose = String(format: "%.3f", p.preflashExposure)
            guard p.preflashYellowCC != 0 || p.preflashMagentaCC != 0 else { return dose }
            return [dose, L("Yellow ") + Fmt.signed(p.preflashYellowCC, decimals: 0) + " CC",
                    L("Magenta ") + Fmt.signed(p.preflashMagentaCC, decimals: 0) + " CC"].joined(separator: Fmt.dot)
        case .filmAndPaper:
            // With film simulation off: No Film Simulation, where the pair's name would stand (DESIGN 2.5.0 §9).
            return catalog.pairText(edit)
        case .exposure:
            return L("Film \(Fmt.signed(p.exposureCompensationEV)) EV · Brightness \(Fmt.signed(p.printBrightnessStops, decimals: 0))")
        case .whiteBalance:
            return [edit.decode.whiteBalance.rawValue,
                    L("Yellow ") + Fmt.signed(p.yFilterShift, decimals: 2),
                    L("Magenta ") + Fmt.signed(p.mFilterShift, decimals: 2)].joined(separator: " · ")
        case .filmEffects:
            return String(format: L("%@ · Grain %.1f · Halation %.1f · Glare %.1f"), p.filmFrame, p.effects.grain,
                          p.effects.halation, p.effects.glare)
        case .printEffects:
            return p.preflashExposure == 0 ? L("Pre-flash 0") : String(format: L("Pre-flash %.3f"), p.preflashExposure)
        case .scenePlacement:
            let h = p.sceneLatitude.highlightPullBack, s = p.sceneLatitude.shadowPullBack
            if h == 0 && s == 0 { return L("Off") }
            return [h > 0 ? String(format: L("Highlight %.2f"), h) : nil,
                    s > 0 ? String(format: L("Shadow %.2f"), s) : nil].compactMap { $0 }.joined(separator: " · ")
        case .filmEdgeAndDateBack:
            let e = edit.filmEdge.active ? "\(edit.filmEdge.format.label) · \(edit.filmEdge.mode.label)" : L("No film edge")
            let d = edit.dateBack.active ? L("\(edit.dateBack.style.label) date") : L("No date")
            return "\(e) · \(d)"
        case .hdr:
            let hdr = edit.hdr ? L("HDR") + " " + String(format: "%.1f EV", edit.hdrPeak) : L("HDR off")
            return edit.params.extendedDynamicRange ? "EDR" + Fmt.dot + hdr : hdr
        case .watermark:
            return edit.watermarks.summary(names: WatermarkNames.library())
        case .lensCorrection:
            guard edit.decode.lensCorrection else { return L("None", as: "a lens profile") }
            return edit.decode.lensProfile?.name ?? L("Manufacturer Profile")
        case .repair:
            let spots = edit.repairs.reduce(0) { $0 + $1.spots.count }, lines = edit.repairs.reduce(0) { $0 + $1.lines.count }
            guard !edit.repairs.isEmpty else { return L("No repairs") }
            return L("\(spots) dust spots") + Fmt.dot + L("\(lines) scratches")
        case .light, .curve, .colour, .lut:
            return layer2Tool.map { edit.adjustments.summary($0) } ?? ""
        }
    }
}

struct SettingsClip: Codable, Equatable, Sendable {
    /// The keys as they are written: renaming a property must not move its key.
    enum CodingKeys: String, CodingKey {
        case groups = "groups", settings = "settings", sourceName = "sourceName", sourceAspect = "sourceAspect"
    }
    var groups: Set<ClipboardGroup>
    /// The source frame's settings when it was copied.
    var settings: FrameEdit
    /// The source frame's file name, for the "what is held" line.
    var sourceName: String
    /// The source picture's shape as its person had it when it was copied — turned by its crop's
    /// quarter turns, not cut (`SettingsClip.shownAspect`): what its film edge's turn is a choice
    /// against. Nil for a clip made without a picture (a tour's, a preset saved before 2026-11-05), whose
    /// film keeps only its half turn. Display data, never a path: it may enter a preset.
    var sourceAspect: Double? = nil

    /// **A clip never carries mask layers in M1** (PRD-E §9 q10; 拷贝设置 with layers is M2): a mask is drawn on one
    /// photograph's subject. Stripped where a clip is made and where one is read (a clipboard or a preset kept by a
    /// build that wrote them), so no paste and no preset can bring a layer; the sheet says so in one line.
    init(groups: Set<ClipboardGroup>, settings: FrameEdit, sourceName: String, sourceAspect: Double? = nil) {
        self.groups = ClipboardGroup.expanded(groups)
        self.settings = Self.withoutLayers(settings)
        self.sourceName = sourceName
        self.sourceAspect = sourceAspect
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        groups = ClipboardGroup.expanded(try c.decode(Set<ClipboardGroup>.self, forKey: .groups))
        settings = Self.withoutLayers(try c.decode(FrameEdit.self, forKey: .settings))
        sourceName = try c.decode(String.self, forKey: .sourceName)
        sourceAspect = try c.decodeIfPresent(Double.self, forKey: .sourceAspect)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ClipboardGroup.stored(groups), forKey: .groups)
        try c.encode(Self.withoutLayers(settings), forKey: .settings)
        try c.encode(sourceName, forKey: .sourceName)
        try c.encodeIfPresent(sourceAspect, forKey: .sourceAspect)
    }

    static func withoutLayers(_ e: FrameEdit) -> FrameEdit { var e = e; e.layers = nil; return e }

    /// How many of the clip's watermarks a paste leaves out, their PNG gone from the library: the note after a paste.
    var droppedWatermarks: Int {
        guard groups.contains(.watermark) else { return 0 }
        return WatermarkGeometry.pasted(settings.watermarks, exists: WatermarkNames.library().exists).dropped
    }

    /// "Clipboard: Film & Paper, Exposure · 2 of 6": what Select says above Paste.
    var summary: String {
        let held = ClipboardGroup.offered.filter(groups.contains)
        // All of Decode's white balance and curve said as Decode, as 2.4.0 said it.
        var titles: [String] = []
        for g in held {
            if ClipboardGroup.decodeLeaves.contains(g), groups.isSuperset(of: ClipboardGroup.decodeLeaves) {
                if g == .decodeTemperature { titles.append(ClipboardGroup.decode.title) }
            } else { titles.append(g.title) }
        }
        return L("Clipboard: ") + titles.joined(separator: ", ")
            + L("  ·  \(held.count) of \(ClipboardGroup.offered.count)")
    }

    /// `target` with this clip's groups written into it, and nothing else. Pure:
    /// the whole meaning of a paste, testable without a page or an engine.
    /// `picture`: the target's photograph (`LibraryFrame.originalSize`), which a
    /// pasted film edge lies along. Required, so that no paste forgets it (the
    /// owner's upright-onto-wide film edge, 2026-11-05, was a paste that had none).
    func applied(to target: FrameEdit, picture: PixelSize) -> FrameEdit {
        // A picture of no size yet (a frame not probed) has no shape to place the film on: the turn travels
        // as it was copied, as it did before the turn was placed (PixelSize.aspect reads 1 at 0 x 0).
        guard picture.width > 0, picture.height > 0 else { return written(to: target, shown: nil) }
        return written(to: target, shown: Self.shownAspect(picture, quarterTurns: target.geometry.quarterTurns))
    }

    /// The picture's shape as the user has it: turned, not cropped (`FilmEdgeFlow.pictureAspect`).
    static func shownAspect(_ picture: PixelSize, quarterTurns: Int) -> Double {
        let a = picture.aspect
        return quarterTurns % 2 == 0 ? a : 1 / max(a, 0.0001)
    }

    /// The paste itself. `shown`: the target picture's shape as turned, which a pasted film edge's turn
    /// is placed on; nil for `transferable`, which is no paste onto a picture and keeps the source's
    /// turn as it is (placed when the preset is applied), and for a picture of no size.
    private func written(to target: FrameEdit, shown: Double?) -> FrameEdit {
        var out = target
        let s = settings
        if groups.contains(.filmAndPaper) {
            out.params.filmStock = s.params.filmStock
            out.params.printStock = s.params.printStock
            out.params.scanFilm = s.params.scanFilm
            out.params.digitalIntermediate = s.params.digitalIntermediate
        }
        if groups.contains(.exposure) {
            let meterChanged = out.params.autoExposure != s.params.autoExposure
                || out.params.autoExposureMethod != s.params.autoExposureMethod
            out.params.autoExposure = s.params.autoExposure
            out.params.autoExposureMethod = s.params.autoExposureMethod
            out.params.exposureCompensationEV = s.params.exposureCompensationEV
            out.params.printBrightnessStops = s.params.printBrightnessStops
            // The target's report is of the target's old meter.
            if meterChanged { out.solvedEV = nil }
        }
        if groups.contains(.whiteBalance) {
            // As Shot is the *target's* camera: its numbers are its own.
            out.decode.takeWhiteBalance(from: s.decode)
            out.params.yFilterShift = s.params.yFilterShift
            out.params.mFilterShift = s.params.mFilterShift
        }
        if groups.contains(.filmEffects) {
            out.params.filmFormatMM = s.params.filmFormatMM
            out.params.filmFrame = s.params.filmFrame
            out.params.filmSide = s.params.filmSide
            out.params.sideLengthMM = s.params.sideLengthMM
            out.params.grainActive = s.params.grainActive
            out.params.halationActive = s.params.halationActive
            out.params.antihalationRemoved = s.params.antihalationRemoved
            out.params.glareActive = s.params.glareActive
            out.params.effects = s.params.effects
        }
        if groups.contains(.printEffects) {
            out.params.printEffects = s.params.printEffects
            out.params.takeFlash(from: s.params)
        }
        if groups.contains(.scenePlacement) {
            // The intent and the Fit's inputs; the curve stays the identity
            // until the target's own Fit lands.
            let from = s.params.sceneLatitude
            var to = SceneLatitudeSettings()
            to.highlightPullBack = from.highlightPullBack
            to.shadowPullBack = from.shadowPullBack
            to.highlightPercentile = from.highlightPercentile
            to.shadowPercentile = from.shadowPercentile
            to.rolloff = from.rolloff
            to.maxLift = from.maxLift
            to.norm = from.norm
            out.params.sceneLatitude = to
            out.placementNeedsFit = to.highlightPullBack > 0 || to.shadowPullBack > 0
        }
        if groups.contains(.filmEdgeAndDateBack) {
            // The film and its date travel; the picture's place in the gate
            // is this frame's own, as a crop is, and a frame keeps its body.
            let (framing, body) = (out.filmEdge.framing, out.filmEdge.cameraSeed)
            out.filmEdge = s.filmEdge
            // And the film lies the way *this* picture does (the owner, 2026-11-05: an upright
            // picture's film edge pasted onto a wide one came out upright). What travels is the
            // source's turn against its own picture's lie (`turn(of:from:onto:)`).
            if let shown { out.filmEdge.turn = Self.turn(of: s.filmEdge, from: sourceAspect, onto: shown) }
            out.filmEdge.framing = out.filmEdge.format == target.filmEdge.format && out.filmEdge.turn == target.filmEdge.turn ? framing : nil
            if body > 0 { out.filmEdge.cameraSeed = body }
            out.dateBack = s.dateBack
        }
        if groups.contains(.filmExposure) {
            let meterChanged = out.params.autoExposure != s.params.autoExposure || out.params.autoExposureMethod != s.params.autoExposureMethod
            out.params.autoExposure = s.params.autoExposure
            out.params.autoExposureMethod = s.params.autoExposureMethod
            out.params.exposureCompensationEV = s.params.exposureCompensationEV
            if meterChanged { out.solvedEV = nil }
        }
        if groups.contains(.format) {
            out.params.filmFrame = s.params.filmFrame; out.params.filmSide = s.params.filmSide
            out.params.sideLengthMM = s.params.sideLengthMM; out.params.filmFormatMM = s.params.filmFormatMM
            out.params.effects.grain = s.params.effects.grain
            out.params.effects.grainSoftnessUM = s.params.effects.grainSoftnessUM
            out.params.effects.halation = s.params.effects.halation
            out.params.antihalationRemoved = s.params.antihalationRemoved
            // Format's effects carry its 漏光 (PRD-D §3.3): where it falls stays the target's, its body and frame seed —
            // unless 随机 gave the leak a seed of its own (API-SPEC §21.8), which travels with it, so the pasted leak
            // looks the same.
            out.leak = s.leak
        }
        if groups.contains(.lens) { out.lens = s.lens }
        if groups.contains(.lensCorrection) { out.decode.lensFields = s.decode.lensFields }
        // Decode's parts (`.decode` is all three; a clip holds it expanded, but a group set may still say it). As Shot
        // is a mode: the target's camera's own numbers, filled at its decode (`DecodeSettings.takeCamera`).
        let decodeAll = groups.contains(.decode)
        let temperature = decodeAll || groups.contains(.decodeTemperature), tint = decodeAll || groups.contains(.decodeTint)
        if temperature && tint { out.decode.takeWhiteBalance(from: s.decode) }
        else if temperature { out.decode.takeTemperature(from: s.decode) }
        else if tint { out.decode.takeTint(from: s.decode) }
        if decodeAll || groups.contains(.decodeCurve) { out.params.sceneCurve = s.params.sceneCurve }
        if groups.contains(.enlarger) {
            out.params.negativeHue = s.params.negativeHue
            out.params.printBrightnessStops = s.params.printBrightnessStops
            out.params.yFilterShift = s.params.yFilterShift; out.params.mFilterShift = s.params.mFilterShift
        }
        if groups.contains(.couplers) {
            out.params.effects.couplers = s.params.effects.couplers
            out.params.effects.couplersActive = s.params.effects.couplersActive
        }
        if groups.contains(.preflash) { out.params.takeFlash(from: s.params) }
        // Enable HDR: the source's as it shows it (its choice, or the default it follows), the target's own from here on.
        if groups.contains(.hdr) {
            out.hdr = s.hdr
            out.hdrPeakStops = s.hdrPeakStops
            out.params.extendedDynamicRange = s.params.extendedDynamicRange
        }
        // 水印 (PRD-8 §4.4): the target's marks replaced by the source's, each a new placement, those whose PNG the
        // library no longer has left out (`pastedWatermarks` says how many), at most 4. The numbers travel as they are:
        // corner-anchored, in short sides, so a corner mark lands in the same corner on the other orientation.
        if groups.contains(.watermark) {
            out.watermarks = WatermarkGeometry.pasted(s.watermarks, exists: WatermarkNames.library().exists).placements
        }
        // 修复: the target's repair layers replaced by the source's, as they lie (the group's note says why), new ids.
        if groups.contains(.repair) { out.repairs = s.repairs.map(RepairLayer.pasted) }
        // Edit's tools: each group its own fields of Layer 2, nothing else.
        for group in groups.sorted(by: { $0.rawValue < $1.rawValue }) {
            if let tool = group.layer2Tool { out.adjustments.take(tool, from: s.adjustments) }
        }
        return out
    }

    /// The turn a pasted film edge takes on a picture shown at aspect `shown`: the format's own lie for
    /// it, and on top of that the source's turn against the source picture's own lie —
    /// `defaultTurn(target) + (source.turn − defaultTurn(source)) mod 4`. A film the person left lying
    /// the format's way lies this picture's way; one turned a half (the name below or on the left) or a
    /// quarter against it (a film across an upright picture) is turned the same against this one
    /// (the review, 2026-11-05). With the source's shape unknown (`sourceAspect` nil), only the half
    /// turn is known to be a choice, as a format card keeps it (`FilmEdgeColumn.pick`).
    static func turn(of edge: FilmEdgeSettings, from source: Double?, onto shown: Double) -> Int {
        let lie = edge.format.defaultTurn(pictureAspect: shown)
        guard let source else { return lie + (edge.turn >= 2 ? 2 : 0) }
        let chosen = ((edge.turn - edge.format.defaultTurn(pictureAspect: source)) % 4 + 4) % 4
        return (lie + chosen) % 4
    }
}


extension SettingsClip {
    /// Names are display metadata, never paths. Source-bound and solved state cannot enter a preset.
    var transferable: SettingsClip {
        // A preset is no paste onto a picture: the film keeps the source's turn, and the source's shape
        // goes with it (`sourceAspect`), so the preset's own paste places it.
        var clean = written(to: .default, shown: nil)
        clean.solvedEV = nil; clean.placementNeedsFit = false
        clean.geometry = .default; clean.frameSeed = FrameEdit.default.frameSeed
        clean.decode.lensCorrection = false
        // An As Shot axis keeps no camera's number: the preset's own paste reads the target's.
        clean.decode = clean.decode.withoutCameraNumbers(DecodeSettings().temperature, tint: DecodeSettings().tint)
        clean.filmEdge.framing = nil; clean.filmEdge.cameraSeed = 0
        // No LUT in a combination (the header): its reference stays out of the settings too.
        clean.adjustments.lut = nil
        // Nor a photograph's repairs: its spots and lines lie where that photograph's dust was. And a group word 2.4.2
        // does not know ("repair", "lensCorrection") in `look-presets.json` fails 2.4.2's strict read of the whole file,
        // which then shows no combination at all and saves none (2026-11-25 review; `preset_store_selftest`).
        clean.repairs = []
        return SettingsClip(groups: groups.subtracting([.lensCorrection, .lut, .repair]), settings: clean, sourceName: "", sourceAspect: sourceAspect)
    }

    /// What a paste or a preset says when this build lacks a film or paper the clip carries:
    /// "Unavailable materials: <ids>" (the preset sheet's line, and the Mac paste's); nil with none.
    var missingMaterialsLine: String? {
        let missing = missingMaterials
        return missing.isEmpty ? nil : L("Unavailable materials") + ": " + missing.joined(separator: ", ")
    }

    var missingMaterials: [String] {
        guard groups.contains(.filmAndPaper) else { return [] }
        let c = StockCatalog.shared, p = settings.params
        let filmMissing = !c.films.contains { $0.id == p.filmStock }
        let prints = !c.isSlide(p.filmStock) && !p.scanFilm && !p.digitalIntermediate
        let paperMissing = prints && (!c.papers.contains { $0.id == p.printStock } || !c.canPrint(film: p.filmStock, on: p.printStock))
        return [filmMissing ? p.filmStock : nil, paperMissing ? p.printStock : nil].compactMap { $0 }

    }
}
