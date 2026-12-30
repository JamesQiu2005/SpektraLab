//  FrameEdit.swift — one frame's settings, in the app's own store.
//
//  The host's sidecar. Like the desktop's, it never writes the source: the
//  app never writes into the user's folders or their Photos library
//  (design/flow, "Never written to"). `DecodeSettings` and `CropRect` (the
//  latter in `Geometry.swift`, beside what uses it) are the desktop's own
//  (`Model/Sidecar.swift`, SpektraLab `unpublished-revision`, the maintainer's) so an edit
//  can move between the two.
//
//  `filmEdge` and `dateBack` (`Model/FilmEdge.swift`) are carried in every edit.
//
//  `adjustments` is Layer 2 (`Model/Adjustments.swift`): Edit's Light, Curve
//  and Colour, the desktop's field of the same name. Schema 4 (2026-10-15).
//  It is not part of a develop: no wire field, no stamp, no layer of
//  `ChangeDescriber.layers` — so moving one of its controls never develops.
//  An edit written before it reads with it neutral.

import CoreGraphics
import Foundation

struct DecodeSettings: Codable, Equatable, Hashable, Sendable {
    /// The keys as they are written: renaming a property must not move its key.
    enum CodingKeys: String, CodingKey {
        case whiteBalance = "whiteBalance", temperature = "temperature", tint = "tint",
            lensCorrection = "lensCorrection", rawExposureTreatment = "rawExposureTreatment"
        case lensProfile = "lensProfile", lensDistortion = "lensDistortion", lensLightFalloff = "lensLightFalloff",
            lensHideDistortedAreas = "lensHideDistortedAreas", lensChromaticAberration = "lensChromaticAberration"
        case tintAsShotOverride = "tintAsShot"
    }
    /// 镜头校正's 配置文件 when it is not automatic: a lens of the app's lens database (`LensDatabase.Lens.key`, and its
    /// name as it was shown, for a frame opened where the database no longer has it).
    struct LensPick: Codable, Equatable, Hashable, Sendable {
        enum CodingKeys: String, CodingKey { case key = "key", name = "name" }
        var key: String
        var name: String
    }
    enum RawExposureTreatment: String, Codable, Sendable {
        case legacy = "legacy.1"
        case sourceReference = "source-reference.1"
        /// `source-reference.1` one stop brighter: the owner, 2026-10-23 — "the default auto
        /// exposure has a systematic -1 EV underexposure; the default 0 EV becomes what today's
        /// calculation gives at +1 EV". Measured on the Mac and the window alike (the same NEF
        /// with the same edit develops to the same picture on both, mean linear Y 0.188 against
        /// 0.193), so it is the source reference's, not the Mac's: a RAW's linear decode puts a
        /// camera's mid-grey about a stop under the film's 18.4 %. The stop is the decoder's
        /// own exposure (`CIRAWFilter.exposure` = +1, a linear x2 before the film), so Film
        /// Exposure still reads 0 and the print brightens as Film Exposure +1 did (the product's
        /// defaults leave the enlarger un-retimed). **New sources only**: an edit that carries
        /// `.1` keeps its picture — nothing stored is rewritten.
        case sourceReferencePlusOne = "source-reference.2"

        /// The decoder's exposure, in stops, above the file's own reference.
        var sourceOffsetEV: Double { self == .sourceReferencePlusOne ? 1 : 0 }
        /// The decoder keeps the file's reference (no shadow bias, no EXIF gain).
        var keepsSourceReference: Bool { self != .legacy }
    }
    enum WhiteBalance: String, Codable, CaseIterable, Sendable {
        case asShot = "As Shot", daylight = "Daylight", cloudy = "Cloudy", shade = "Shade",
             tungsten = "Tungsten", fluorescent = "Fluorescent", custom = "Custom"
        var kelvin: Double? {
            switch self {
            case .daylight: 5500
            case .cloudy: 6500
            case .shade: 7500
            case .tungsten: 3200
            case .fluorescent: 4000
            case .asShot, .custom: nil
            }
        }
    }
    var whiteBalance: WhiteBalance = .asShot
    /// Kelvin and tint actually applied at decode. For `.asShot` these are the
    /// camera's, filled in after the first decode; for presets the preset's.
    var temperature: Double = 5500
    var tint: Double = 0

    // **色调's own 原照设置** (2.4.1; a user's ask relayed by the owner, 2026-11-16: "色温和色调都选择'原照设置'", and
    // a sync that carries As Shot itself). `whiteBalance` is 色温's mode, as it always was, and 色调's too unless this
    // says otherwise: nil (every edit before 2.4.1, and any whose two axes agree) is the one mode of both; `true` is a
    // tint As Shot under a temperature that is not, `false` a custom tint under an As Shot temperature. Each axis
    // under As Shot is the camera's own, read from the file at the decode (`takeCamera`) — never a number another
    // photograph's camera gave. Written only when it is set, so an edit whose axes agree is the JSON it was, and its
    // pixels key the key it was (`whiteBalanceKey`).

    /// 色调's mode where it is not `whiteBalance`'s; nil where it is. Set through `tintAsShot`, which keeps it nil
    /// wherever nil already says it.
    var tintAsShotOverride: Bool? = nil
    /// 色温 is the camera's own.
    var temperatureAsShot: Bool { whiteBalance == .asShot }
    /// 色调 is the camera's own: what the Tint row says, and what the decode's report fills.
    var tintAsShot: Bool {
        get { tintAsShotOverride ?? (whiteBalance == .asShot) }
        set {
            // nil wherever it says the same: As Shot is As Shot, Custom custom. A preset's kelvin (no control sets one
            // since the rulers) never applied a tint, so under one either mode is said out loud.
            let implied: Bool? = whiteBalance == .asShot ? true : whiteBalance == .custom ? false : nil
            tintAsShotOverride = newValue == implied ? nil : newValue
        }
    }
    /// Whether the decode sets the tint (`RawExposure.whiteBalance`): a custom tint. As Shot leaves the camera's; so
    /// did a preset's kelvin, as before 2.4.1.
    var appliesTint: Bool { !(tintAsShotOverride ?? (whiteBalance != .custom)) }
    /// Both axes the camera's: what the white balance's ↺ returns to.
    var isAsShot: Bool { temperatureAsShot && tintAsShot }
    /// Either axis the camera's: the decode's report is read back into this decode (`takeCamera`).
    var readsCamera: Bool { temperatureAsShot || tintAsShot }

    /// 色温's mode moved, 色调's kept as it was.
    mutating func setTemperatureMode(_ mode: WhiteBalance) {
        let tintWas = tintAsShot
        whiteBalance = mode
        tintAsShot = tintWas
    }
    /// The Temperature ruler moved: a custom temperature, the tint left as it was (As Shot stays As Shot).
    mutating func setTemperature(_ kelvin: Double) {
        temperature = kelvin
        setTemperatureMode(.custom)
    }
    /// The Tint ruler moved: a custom tint, the temperature left as it was.
    mutating func setTint(_ value: Double) {
        tint = value
        tintAsShot = false
    }
    /// Both axes back to the camera's (the ↺), with its numbers where they are known.
    mutating func setAsShot(camera: (temperature: Double, tint: Double)? = nil) {
        whiteBalance = .asShot
        tintAsShotOverride = nil
        if let camera { (temperature, tint) = camera }
    }
    /// Both axes custom, at these numbers (the neutral-grey eyedropper).
    mutating func setCustom(temperature: Double, tint: Double) {
        whiteBalance = .custom
        tintAsShotOverride = nil
        (self.temperature, self.tint) = (temperature, tint)
    }
    /// The camera's own numbers, read at a decode, written into the axes that are As Shot: whether anything changed.
    @discardableResult
    mutating func takeCamera(temperature t: Double, tint n: Double) -> Bool {
        let was = (temperature, tint)
        if temperatureAsShot { temperature = t }
        if tintAsShot { tint = n }
        return was != (temperature, tint)
    }
    /// The camera's numbers of `now` kept where both this and `now` are As Shot on that axis: what a readback is,
    /// against a state that has not seen it (a kept edit, a revision of the history).
    mutating func keepCamera(of now: DecodeSettings) {
        if temperatureAsShot, now.temperatureAsShot { temperature = now.temperature }
        if tintAsShot, now.tintAsShot { tint = now.tint }
    }
    /// The As Shot axes' numbers taken out (as `value`): what a measurement and a log line compare.
    func withoutCameraNumbers(_ value: Double = 0, tint tintValue: Double? = nil) -> DecodeSettings {
        var d = self
        if temperatureAsShot { d.temperature = value }
        if tintAsShot { d.tint = tintValue ?? value }
        return d
    }

    /// A paste's 色温 (`SettingsClip`): its mode, and its number unless it is As Shot — the target's own camera's then.
    mutating func takeTemperature(from s: DecodeSettings) {
        setTemperatureMode(s.whiteBalance)
        if !s.temperatureAsShot { temperature = s.temperature }
    }
    /// A paste's 色调: As Shot as a mode, a custom tint as its number.
    mutating func takeTint(from s: DecodeSettings) {
        tintAsShot = s.tintAsShot
        if !s.tintAsShot { tint = s.tint }
    }
    /// A paste of both: the source's modes exactly (so a 2.4.0 clip pastes the decode 2.4.0 pasted), the numbers of
    /// the axes that are not As Shot.
    mutating func takeWhiteBalance(from s: DecodeSettings) {
        whiteBalance = s.whiteBalance
        tintAsShotOverride = s.tintAsShotOverride
        if !s.temperatureAsShot { temperature = s.temperature }
        if !s.tintAsShot { tint = s.tint }
    }
    /// 镜头校正 on or off: the lens's distortion corrected at decode — by Core
    /// Image, by the app from the file's own parameters or a database profile,
    /// as resolved (`LensResolver`). A RAW-only decode setting, and deliberately
    /// not an engine parameter. Off for a new `DecodeSettings` (it changes the
    /// frame's geometry); a newly imported RAW starts with it on (`ImportService`).
    var lensCorrection: Bool = false
    /// New sources keep the decoder's exposure reference without shadow subtraction.
    /// Absent in an old sidecar means the exact old decode, not today's default.
    var rawExposureTreatment: RawExposureTreatment = .sourceReferencePlusOne

    // **镜头校正, the rest of the control** (2.4.0, Capture One's: 配置文件, 隐藏畸变区域, 畸变, 光衰减). Each is
    // written only when it is not at its default, so an edit that never moved them is the same JSON as before they
    // existed, and every key made from it is what it was (`LensCorrection.word` adds to a key only what is not at
    // rest). Who corrects the frame with them is resolved once per open (`LensResolver`): where Core Image corrects
    // the amounts change nothing (it is all or nothing), and the word says so.

    /// The profile: nil is automatic (Core Image's, the file's own, or the database's exact EXIF match, in that
    /// order); a database lens otherwise. `lensCorrection` off is "none".
    var lensProfile: LensPick? = nil
    /// 畸变, 0–100 (100: the profile's whole correction). Live where the app corrects.
    var lensDistortion: Double = DecodeSettings.defaultLensDistortion
    /// 光衰减, 0–100, 0 by default as Capture One's. Live only for a database lens whose profile has a vignette model.
    var lensLightFalloff: Double = DecodeSettings.defaultLensLightFalloff
    /// 隐藏畸变区域: the corrected picture enlarged just enough that no empty corner shows (the app's step's, on).
    var lensHideDistortedAreas: Bool = true
    /// 色差 (2.4.3): the profile's lateral chromatic aberration corrected, on by default. Live only where the app
    /// corrects with a profile that carries one the app applies under the decoder (`LensResolution.adjustsChromaticAberration`).
    var lensChromaticAberration: Bool = true

    static let defaultLensDistortion = 100.0
    static let defaultLensLightFalloff = 0.0
    static let lensAmountRange: ClosedRange<Double> = 0...100

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        whiteBalance = try c.decode(WhiteBalance.self, forKey: .whiteBalance)
        temperature = try c.decode(Double.self, forKey: .temperature)
        tint = try c.decode(Double.self, forKey: .tint)
        lensCorrection = try c.decode(Bool.self, forKey: .lensCorrection)
        rawExposureTreatment = try c.decodeIfPresent(RawExposureTreatment.self, forKey: .rawExposureTreatment) ?? .legacy
        // Absent in every edit before 2.4.0: the defaults. A later build's pick this one cannot read is automatic.
        lensProfile = (try? c.decodeIfPresent(LensPick.self, forKey: .lensProfile)) ?? nil
        lensDistortion = (try? c.decodeIfPresent(Double.self, forKey: .lensDistortion)).flatMap { $0 }
            .map { min(max($0, Self.lensAmountRange.lowerBound), Self.lensAmountRange.upperBound) } ?? Self.defaultLensDistortion
        lensLightFalloff = (try? c.decodeIfPresent(Double.self, forKey: .lensLightFalloff)).flatMap { $0 }
            .map { min(max($0, Self.lensAmountRange.lowerBound), Self.lensAmountRange.upperBound) } ?? Self.defaultLensLightFalloff
        lensHideDistortedAreas = (try? c.decodeIfPresent(Bool.self, forKey: .lensHideDistortedAreas)).flatMap { $0 } ?? true
        lensChromaticAberration = (try? c.decodeIfPresent(Bool.self, forKey: .lensChromaticAberration)).flatMap { $0 } ?? true
        // Absent before 2.4.1: the tint's mode is the white balance's.
        tintAsShotOverride = (try? c.decodeIfPresent(Bool.self, forKey: .tintAsShotOverride)).flatMap { $0 }
    }

    /// As the synthesised encoding wrote the five fields 2.3 had, in its order, and the lens's others only when they
    /// are not at rest: a decode that never moved them is the same JSON as before they existed.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(whiteBalance, forKey: .whiteBalance)
        try c.encode(temperature, forKey: .temperature)
        try c.encode(tint, forKey: .tint)
        try c.encode(lensCorrection, forKey: .lensCorrection)
        try c.encode(rawExposureTreatment, forKey: .rawExposureTreatment)
        try c.encodeIfPresent(lensProfile, forKey: .lensProfile)
        if lensDistortion != Self.defaultLensDistortion { try c.encode(lensDistortion, forKey: .lensDistortion) }
        if lensLightFalloff != Self.defaultLensLightFalloff { try c.encode(lensLightFalloff, forKey: .lensLightFalloff) }
        if !lensHideDistortedAreas { try c.encode(lensHideDistortedAreas, forKey: .lensHideDistortedAreas) }
        if !lensChromaticAberration { try c.encode(lensChromaticAberration, forKey: .lensChromaticAberration) }
        try c.encodeIfPresent(tintAsShotOverride, forKey: .tintAsShotOverride)
    }

    /// The lens correction's own fields (the profile, the amounts, hide distorted areas), as one value: what a copy
    /// that keeps a frame's lens correction keeps, and what a reset of the white balance leaves alone.
    struct LensFields: Equatable, Hashable, Sendable {
        var on: Bool
        var profile: LensPick?
        var distortion: Double
        var lightFalloff: Double
        var hideDistortedAreas: Bool
        var chromaticAberration = true
    }
    var lensFields: LensFields {
        get { LensFields(on: lensCorrection, profile: lensProfile, distortion: lensDistortion, lightFalloff: lensLightFalloff,
                         hideDistortedAreas: lensHideDistortedAreas, chromaticAberration: lensChromaticAberration) }
        set {
            lensCorrection = newValue.on; lensProfile = newValue.profile; lensDistortion = newValue.distortion
            lensLightFalloff = newValue.lightFalloff; lensHideDistortedAreas = newValue.hideDistortedAreas
            lensChromaticAberration = newValue.chromaticAberration
        }
    }

    /// The lens fields that are not at rest, as a word ("" when none is): what a meter's key adds, where no file is
    /// known to resolve a corrector by (`HalfFramePair.meterKey`, `DoubleExposure.meterKey`).
    var lensRestWord: String {
        var w = ""
        if let p = lensProfile { w += "|lp=" + p.key }
        if lensDistortion != Self.defaultLensDistortion { w += "|ld=" + Self.amountWord(lensDistortion) }
        if lensLightFalloff != Self.defaultLensLightFalloff { w += "|lv=" + Self.amountWord(lensLightFalloff) }
        if !lensHideDistortedAreas { w += "|lh=0" }
        if !lensChromaticAberration { w += "|lc=0" }
        return w
    }

    /// The extensions of Sony's RAW files, whose lens the app corrects from the file's own parameters (no Sony ARW is
    /// supported by Core Image's lens correction: measured, macOS 15–27; `LensCorrection`).
    static let sonyRAWExtensions: Set<String> = ["arw", "sr2", "srf"]

    /// What a meter's key of a picture of a piece adds for its lens (`HalfFramePair.meterKey`, `DoubleExposure.meterKey`):
    /// the fields not at rest (`lensRestWord`), and, with it on, the app's word for a Sony's file by its name — a reading
    /// taken before 2.4.0 corrected it is of another picture. "" for every other picture, whose key is what it was.
    ///
    /// Under LibRaw's decode an Olympus ORF is the app's too (`LensProfileReader.olympus`), named the same way by its
    /// name alone; one that carries no parameters is metered again once, for nothing.
    func meterLensWord(fileName: String?) -> String {
        guard lensCorrection else { return lensRestWord }
        let ext = ((fileName ?? "") as NSString).pathExtension.lowercased()
        if RawDecoderChoice.keying == .libraw, ext == "orf" { return lensRestWord + "|lens=olympus-embedded.1" }
        return lensRestWord + (Self.sonyRAWExtensions.contains(ext) ? "|lens=sony-embedded.1" : "")
    }

    /// An amount as a key spells it: "50", "37.5".
    static func amountWord(_ v: Double) -> String { String(format: "%g", v) }

    /// Shared by canvas, export, stock cards and pair source identity. Legacy
    /// keys stay byte-for-byte unchanged so existing developed copies survive.
    var pixelsKey: String {
        whiteBalanceKey + (lensCorrection ? "|lens" : "") + exposureKey
    }

    /// The white balance as a key: 2.4.0's, byte for byte, while the two axes share a mode; with 色调's own (2.4.1)
    /// each axis's number where it is decoded, and an As Shot axis by its word (the camera's number is the file's).
    /// 色调's own mode as a meter's key says it: "" while it is the white balance's (the key is what it was).
    var tintModeWord: String { tintAsShotOverride.map { $0 ? "|tint=as-shot" : "|tint=custom" } ?? "" }

    var whiteBalanceKey: String {
        guard let tintOwn = tintAsShotOverride else {
            return whiteBalance.rawValue + (whiteBalance != .asShot ? "|\(temperature)|\(tint)" : "")
        }
        return whiteBalance.rawValue + (whiteBalance != .asShot ? "|\(temperature)" : "") + (tintOwn ? "|tint=as-shot" : "|tint=\(tint)")
    }

    var exposureKey: String {
        (rawExposureTreatment == .legacy ? "" : "|raw=\(rawExposureTreatment.rawValue)") + RawDecoderChoice.keying.keyWord
    }
}

/// Which decoder turns a RAW into the engine's linear picture (Settings › Develop › RAW decoder, 2.4.2): Apple's
/// (Core Image's `CIRAWFilter`, the default and what every release before 2.4.2 used) or LibRaw, in its own process
/// (`LibRawDecode`, `engine/raw-helper`). An app setting, not a frame's: no sidecar carries it. It is part of every key
/// a RAW's pixels are kept under (`DecodeSettings.exposureKey`, and through it `pixelsKey`, the develop stamp and the
/// proxy's name), as a word only LibRaw adds — so every key of Apple's decode is what it was, byte for byte, and a
/// picture made by one decoder is never shown as the other's. The two decoders' colour differs (another camera matrix,
/// another demosaic): that is the choice.
enum RawDecoderChoice: String, CaseIterable, Sendable {
    case system, libraw

    /// The setting as the decode reads it: `AppSettings.rawDecoder` sets it at launch and on a change.
    nonisolated(unsafe) static var current = RawDecoderChoice.system

    /// What it adds to a key: "" for Apple's, so those keys are 2.4.1's.
    /// `libraw.2` (2026-12-24, public #215): a file whose frame has no stated place is cut to Core Image's
    /// (`LibRawDecode.middle`), and a proxy kept under `libraw.1` holds it uncut, which no develop accepts.
    var keyWord: String { self == .libraw ? "|decoder=libraw.2" : "" }

    // MARK: a file's own decoder (2.5.0)

    /// Whether LibRaw has refused `url` as it is now (`LibRawVerdicts.refuses`, set at launch; a self-test has none).
    nonisolated(unsafe) static var refuses: (URL) -> Bool = { _ in false }

    /// **The decoder of this file**: Settings', except that a file LibRaw refused (it ran and said it cannot read it) is
    /// Apple's while LibRaw is chosen — so its request, its keys, its stamp, its proxy and its export all say Apple, and a
    /// switch of Settings to Apple finds those pixels already made. A file LibRaw has not been asked about is Settings'.
    /// Never for a helper that is missing or failed: that is a broken installation and stays a failure (`LibRawFailure`).
    static func forFile(_ url: URL?) -> RawDecoderChoice {
        guard current == .libraw, let url, refuses(url) else { return current }
        return .system
    }

    /// The decoder a key made now names: the file's, inside `resolving` (where the router makes a frame's keys), else
    /// Settings'. Every key that carries a decoder reads this (`DecodeSettings.exposureKey`, the lens words).
    static var keying: RawDecoderChoice { override ?? current }
    /// The decoder of `url` as a key made now names it: an enclosing `resolving` or `keyed(as:)`'s, else the file's own.
    static func of(_ url: URL?) -> RawDecoderChoice { override ?? forFile(url) }
    @TaskLocal static var override: RawDecoderChoice?

    /// `body`, its keys made with `url`'s own decoder (`forFile`).
    static func resolving<T>(_ url: URL?, _ body: () throws -> T) rethrows -> T {
        try $override.withValue(override ?? forFile(url)) { try body() }
    }

    /// `body`, its keys made with `decoder` whatever Settings says: a request's Apple twin (`EngineHost.Request.ifRefused`).
    static func keyed<T>(as decoder: RawDecoderChoice, _ body: () throws -> T) rethrows -> T {
        try $override.withValue(decoder) { try body() }
    }
}

/// **A LibRaw decode that did not happen** (2.5.0, docs/rfc/2026-11-22-libraw-export-preview.md). Until 2.5.0 a file LibRaw
/// could not read, or a helper that was missing or failed, fell back to Apple's decode under LibRaw's keys: an Apple picture
/// kept, shown and exported as LibRaw's. Now it is a failure of the develop, the export or the find that asked, said in
/// these words where it is shown and never kept: the engine's failure carries `record` (English, for the log), and a page
/// shows `words(of:)`.
enum LibRawFailure: String, Sendable {
    /// No helper in the app (`Contents/Helpers/spkraw-host`, or `SPEKTRALAB_RAW_HOST`).
    case missing
    /// The helper could not be started, stopped on a signal, or answered nothing a decode can use.
    case helper
    /// The helper ran and refused the file: LibRaw cannot read it.
    case refused

    static let prefix = "LibRaw could not decode this picture ("

    /// What an engine failure says, for the log and the records: "LibRaw could not decode this picture (refused: …)".
    func record(_ why: String) -> String { Self.prefix + rawValue + ": " + why + ")" }

    /// The failure an engine message records, where it is LibRaw's.
    static func of(_ message: String) -> LibRawFailure? {
        guard let start = message.range(of: prefix) else { return nil }
        let rest = message[start.upperBound...]
        return LibRawFailure(rawValue: String(rest.prefix { $0 != ":" }))
    }

    /// A page's words for it: the title, and what to do.
    var title: String { L("LibRaw could not decode this picture") }
    var detail: String {
        switch self {
        case .missing: L("The LibRaw helper is missing from this copy of SpektraLab.")
        case .helper: L("The LibRaw helper stopped before it finished.")
        case .refused: L("LibRaw cannot read this file.")
        }
    }
    var action: String {
        switch self {
        // LibRaw's answer for this file will not change (an iPhone's ProRAW DNG is one: RAW_decode_tests' IMG_9826.DNG).
        case .refused: L("Choose Apple's decoder in Settings › Develop to develop it.")
        case .missing, .helper: L("Try again, or choose Apple's decoder in Settings › Develop.")
        }
    }
    /// One line: the title and the detail.
    var line: String { title + Fmt.dot + detail }
}

/// Read from the same RAW filter that supplies pixels. A report, never an
/// additional exposure adjustment or an input to another frame's decode.
struct RawExposureFacts: Codable, Equatable, Sendable {
    /// The keys as they are written: renaming a property must not move its key.
    enum CodingKeys: String, CodingKey {
        case sourcePath = "sourcePath", treatment = "treatment", decoderVersion = "decoderVersion",
            baselineExposureEV = "baselineExposureEV", initialExposureEV = "initialExposureEV",
            initialShadowBias = "initialShadowBias", appliedExposureEV = "appliedExposureEV",
            appliedShadowBias = "appliedShadowBias", captureBiasEV = "captureBiasEV", captureISO = "captureISO",
            captureSeconds = "captureSeconds", captureFNumber = "captureFNumber"
    }
    var sourcePath: String
    var treatment: DecodeSettings.RawExposureTreatment
    var decoderVersion: String
    var baselineExposureEV: Double
    var initialExposureEV: Double
    var initialShadowBias: Double
    var appliedExposureEV: Double
    var appliedShadowBias: Double
    var captureBiasEV: Double?
    var captureISO: Double?
    var captureSeconds: Double?
    var captureFNumber: Double?
}

struct FrameEdit: Codable, Equatable, Sendable {
    /// 5 versions the RAW source-exposure treatment; old decodes remain legacy.
    static let currentSchema = 5
    var schemaVersion = FrameEdit.currentSchema
    var decoder = "coreimage"
    var decode = DecodeSettings()
    var params = FilmParams.default {
        // The frame's own Enable HDR, which a never-chosen EDR yields to (`FilmParams.yieldsToHDR`), on any params handed
        // in whole (a paste, a preset, an undo). A struct's observer does not run again for its own write.
        didSet { params.yieldsToHDR = hdrChoice == true }
    }
    var geometry = Geometry.default
    var filmEdge = FilmEdgeSettings()
    var dateBack = DateBackSettings()
    /// The exposure the engine's meter solved, for the page to show. A report,
    /// refilled by the frame's own develop; never copied.
    var solvedEV: Double? = nil
    /// A pasted Scene Placement waits for this frame's own Fit (RFC-027 §4.1).
    var placementNeedsFit = false
    /// The advance and the scan: one per photograph (RFC-032 §26.1).
    var frameSeed = 1
    /// Captured at first import. This is the reset and batch comparison baseline,
    /// never a second switch or a value copied from another photograph.
    var initialNegativeHueCorrection = true
    /// Layer 2: the scan of the print, adjusted afterwards (Edit's Light, Curve, Colour).
    var adjustments = Adjustments()
    var rawExposureFacts: RawExposureFacts? = nil
    /// **Edit's crop** (2026-10-20): a cut of the **finished** picture — the
    /// develop as it prints, in its film edge if it has one, with Edit's layer
    /// on it — where `geometry` is Develop's cut of the source before the film.
    /// The same arithmetic (`Geometry`), normalised to the finished picture,
    /// never with a perspective (`vertical`/`horizontal` stay 0). Nothing is
    /// developed for it: the pages draw the picture through it and an export
    /// cuts the file by it (`ExportPlan`, `FinishedCut`). Not part of any wire,
    /// stamp or develop.
    ///
    /// Absent from an edit written before it, which opens with none; written
    /// only when there is one, so an edit without it is the same JSON as before.
    var printCrop = Geometry.default
    /// **Apply Film Emulation** off (the owner, 2026-10-21: "just a on / off switch under film exposure
    /// called 'apply film emulation', and if that's toggled off, we simply grey out any film-related
    /// features in both develop and edit and the photos goes back to apple stock decode"): the frame
    /// is Apple's own decode of its file, cut by its crop, with Edit on top — no film, no paper, no
    /// engine develop of the picture (`EngineHost.digital`).
    ///
    /// **What prints on the film stays** (the owner, 2026-12-23: "应用胶片模拟 on / off 不影响边框打印，只影响胶片颜色，
    /// 模糊和颗粒添加是否加入"): the film edge, the date back and the light leak are as they are set whichever way the
    /// switch is, printed round and over the digital picture (`FilmPlate`). Until then the switch put the film edge's
    /// and the date back's own switches away here and never drew a leak: such an edit (`FilmOff.stays` not true) opens
    /// as it looked, and turning the film on gives back what was put away. Every other film setting stays where it was,
    /// unused. Nil — the film applies — for every edit before the switch existed.
    var filmOff: FilmOff? = nil

    struct FilmOff: Codable, Equatable, Sendable {
        /// The keys as they are written: renaming a property must not move its key.
        enum CodingKeys: String, CodingKey {
            case filmEdgeActive = "filmEdgeActive", dateBackActive = "dateBackActive", stays = "stays", leak = "leak"
        }
        /// The film edge's and the date back's switches as the film was switched off. Written still: a 2.4.2 build reads
        /// them, and both are what it gives back.
        var filmEdgeActive: Bool
        var dateBackActive: Bool
        /// True: switched off by a build whose switch leaves the prints alone (2.5.0), so there is nothing to give back.
        /// Absent in every edit switched off before.
        var stays: Bool? = nil
        /// The leak of an edit switched off before, which was set and not drawn: put away as it is read
        /// (`FrameEdit.init(from:)`), so the frame opens as it looked. Boxed: the edit does not grow inline.
        var leak: Boxed<LeakSettings>? = nil
    }

    /// **Enable HDR** (the owner, 2026-11-03: a per-image toggle, chosen over an app-wide switch;
    /// 2026-11-06 for the Mac: "an 'Enable HDR' switch directly under Apply Film Emulation",
    /// `PRD/HDR-PORT-PLAN-2026-11-06.md` D5): this frame's picture on an HDR screen is lifted
    /// by its session's gain curve (`HDRLook`, `HDRSessionCurve`), and its JPEG and HEIF exports carry the same
    /// gain as a map (the export round, D8). Off for a new frame and for every edit written before it. **For a
    /// print, not part of any develop** (D3): no wire field, no stamp, no layer of `ChangeDescriber.layers` —
    /// the SDR picture is the same to the bit, the screen and the file gain the map. **A slide's is**
    /// (`HDRGain.sdrWire`): with it on the slide is developed stretched, with one grain for its two renditions.
    /// Written only once chosen, so an edit that never chose is the same JSON as before the field existed.
    /// Travels with Copy Settings' HDR group (`ClipboardGroup.hdr`).
    ///
    /// **By default** (the owner, 2026-11-03: "one toggle in the settings as 'enable HDR by default'"): a frame
    /// whose toggle was never touched follows Settings' Enable HDR by Default (`hdrByDefault`); once the
    /// toggle is set — here, by Copy Settings or a preset — the frame keeps its own choice (`hdrChoice`). The page's
    /// switch also moves that default (2.4.0, `OpenFrameSession.switchHDR`), so a frame that never chose shows the
    /// state the person last chose.
    /// **Compare by `hdrChoice`, never by `hdr`**: the setter writes the choice, so `x.hdr =
    /// y.hdr` turns a frame that never chose into one that chose off, and every comparison after it differs.
    var hdr: Bool {
        get { hdrChoice ?? FrameEdit.hdrByDefault }
        set { hdrChoice = newValue }
    }
    /// The frame's own choice; nil follows the default.
    var hdrChoice: Bool? { didSet { params.yieldsToHDR = hdrChoice == true } }

    /// **漏光** (PRD-D §3.3, `Model/LensEdge.swift`): light on the film, with or without a film edge. Shoot layer.
    /// Written only once it is not at rest, so an edit without one is the same JSON as before the field existed.
    var leak = LeakSettings()
    /// **镜头**'s 柔光镜 and 像差 (PRD-D §3.4), in front of the lens: shoot layer, they re-develop. Boxed (`Boxed`):
    /// kept on the heap. Written only once it is not at rest.
    var lens: LensSettings {
        get { lensBox.value }
        set { lensBox.value = newValue }
    }
    private var lensBox = Boxed(LensSettings())

    /// **蒙版图层, the photograph's mask layers** (PRD-E, RFC-052 §8.1, `Model/LocalLayers.swift`). One value in
    /// memory — Undo, Copy Settings and the history's snapshot see one edit — nil when there is no layer, and then
    /// absent from the JSON, so an edit without layers is today's byte for byte. **Not written into `library.json`**:
    /// the library keeps it in a record of its own beside the edit (`LayerShelf`), which a 2.3.x build neither reads
    /// nor rewrites; that build's coder would drop the key at its next write. A 场景 layer reaches the develop as the
    /// `scene_layers` stamp and the planes handed beside it (`SceneLayerWire`); a 成片 layer is Edit's, no develop.
    /// Read with `try?`: a later build's layers this build cannot read are not a reason to refuse the edit.
    var layers: LocalLayers? = nil

    /// **水印, the photograph's watermarks** (PRD-8, RFC-067 §3; a persisted field, its key and its units fixed,
    /// `Model/Watermark.swift`): placements in z-order, first = bottom — read as layers of 图层. Empty when there is
    /// none, and then absent from the JSON, so an edit without marks is today's byte for byte. An array: one pointer in
    /// the edit's inline storage, never an inline value (the thin-stack rule, held by `lens_edge_selftest`).
    /// **Not written into `library.json`** (`WatermarkShelf`): like the mask layers, a 2.4.0 build's coder writes back
    /// only the keys it knows and would drop this one at its next write, so the library keeps it in `watermarks.json`
    /// beside the edit. Read with `try?`: a later build's marks this build cannot read are not a reason to refuse the
    /// edit. No part of a develop: a 成片 mark is drawn over the finished picture (`WatermarkComposite`).
    var watermarks: [WatermarkPlacement] = []

    /// **修复, the photograph's repair layers** (`Model/LocalLayers.swift`, "repair layers"): dust spots and scratches
    /// healed on the scene before the film, in S, newest last. Empty when there is none, and then absent from the JSON,
    /// so an edit without one is today's byte for byte. An array: one pointer in the edit's inline storage. **Not written
    /// into `library.json`** (`RepairShelf`): a 2.4.2 build's coder writes back only the keys it knows and would drop
    /// this one at its next write, so the library keeps it in `repairs.json` beside the edit, as it keeps the layers and
    /// the marks. Read with `try?`: a later build's repairs this build cannot read are not a reason to refuse the edit.
    /// Part of a develop: the source the engine is handed is healed (`RepairPass`, `EngineHost.decode`).
    var repairs: [RepairLayer] = []

    /// Whether Edit's pass draws anything on this edit: switched on, and its own controls or a 成片 layer move
    /// something (`Layer2Local.acts`, PRD-E). What a surface asks before it lays the pass on; `adjustments.isActive` alone
    /// misses a layer over a neutral whole.
    var editPassActs: Bool {
        adjustments.isActive || (adjustments.enabled && !(layers?.active(.finished).isEmpty ?? true))
    }

    /// **HDR 峰值亮度, HDR Peak Brightness** (PRD-B, 2026-11-09): how far past SDR white this frame's HDR goes, in
    /// stops — the curve's H (`HDRSessionCurve.request(headroom:)`, H = 2^stops), so the canvas and the file's map
    /// change together (the file is what the screen shows). Nil is the default, `defaultPeakStops` (2 stops, H 4:
    /// `A_H4`, today's picture), and is written only once moved, so an edit that never moved it is the
    /// same JSON as before. Not a display cap: a screen with less headroom than H shows the gain at its share
    /// (ISO 21496-1's weight, `HDRLook.weight`), never a clip and never a second roll-off. No part of a print's
    /// develop (D3); a slide's second rendition takes it as its `scan_hdr_headroom`.
    var hdrPeakStops: Double?
    /// The slider's range and rest, stops over SDR white. 4 is the engine's ceiling (H 16, `kHdrMaxHeadroom`) and
    /// this Mac's XDR panel's potential; under half a stop the gain is too small to see.
    static let peakStopsRange: ClosedRange<Double> = 0.5...4.0
    static let defaultPeakStops = 2.0
    /// The peak in use, clamped to the range.
    var hdrPeak: Double {
        get { min(max(hdrPeakStops ?? Self.defaultPeakStops, Self.peakStopsRange.lowerBound), Self.peakStopsRange.upperBound) }
        set { hdrPeakStops = abs(newValue - Self.defaultPeakStops) < 1e-9 ? nil : min(max(newValue, Self.peakStopsRange.lowerBound), Self.peakStopsRange.upperBound) }
    }
    /// H, the curve's headroom over SDR white (2^peak).
    var hdrHeadroom: Double { exp2(hdrPeak) }

    /// Settings' Enable HDR by Default (`AppSettings.hdrByDefault` sets it at launch and on a change). Off
    /// until the owner turns it on: the per-image toggle's own default.
    nonisolated(unsafe) static var hdrByDefault = false

    /// Whether the film is applied: the switch's state.
    var appliesFilm: Bool { filmOff == nil }

    /// The edit with the switch read as on, whatever it says: what a double or a pair, which are always the film's, develops
    /// by (`LibraryFrame.filmed`). The switch alone: nothing an earlier build put away is given back (`setAppliesFilm`),
    /// so the picture is the one that was saved.
    var onFilm: FrameEdit {
        guard filmOff != nil else { return self }
        var on = self
        on.filmOff = nil
        return on
    }

    /// The switch moved: the picture's colour, blur and grain, and nothing else — the film edge, the date back and the
    /// leak stay as they are set. An edit an earlier build switched off (`FilmOff.stays`) is given back what that build
    /// put away; what was switched on meanwhile stays on.
    mutating func setAppliesFilm(_ on: Bool) {
        if on, let off = filmOff {
            if off.stays != true {
                #if !FILM_OFF_BROKEN_forget      // `tools/film_off_selftest.swift`'s mutant: nothing given back
                filmEdge.active = filmEdge.active || off.filmEdgeActive
                dateBack.active = dateBack.active || off.dateBackActive
                if let kept = off.leak?.value, !leak.isOn { leak = kept }
                #endif
            }
            filmOff = nil
        } else if !on, filmOff == nil {
            filmOff = FilmOff(filmEdgeActive: filmEdge.active, dateBackActive: dateBack.active, stays: true)
            #if FILM_OFF_BROKEN_edge             // its other mutant: the film edge put away, as before 2.5.0
            filmEdge.active = false
            #endif
        }
    }

    /// Whether the chosen film shows in the picture: applied, or printed round or over a digital one (its edge, a date,
    /// a leak) — then the stock still decides what is seen, and its cards answer.
    var filmShows: Bool {
        appliesFilm || filmEdge.effective || dateBack.effective(filmEdge: filmEdge) || leakIsDrawn
    }

    static let `default` = FrameEdit()

    init() {}

    /// Every field's key, as the synthesised encoding named them.
    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schemaVersion", decoder = "decoder", decode = "decode", params = "params",
            geometry = "geometry", filmEdge = "filmEdge", dateBack = "dateBack", solvedEV = "solvedEV",
            initialNegativeHueCorrection = "initialNegativeHueCorrection",
            placementNeedsFit = "placementNeedsFit", frameSeed = "frameSeed", adjustments = "adjustments",
            rawExposureFacts = "rawExposureFacts", printCrop = "printCrop", filmOff = "filmOff"
        case hdr = "hdr"
        case hdrPeak = "hdrPeak"
        case leak = "leak", lens = "lens"
        case layers = "layers"
        case watermarks = "watermarks"
        case repairs = "repairs"
    }

    /// Every field as schema 3 read it — those it required, still required —
    /// and `adjustments`, which an edit before schema 4 does not have: neutral.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        self.decoder = try c.decode(String.self, forKey: .decoder)
        decode = try c.decode(DecodeSettings.self, forKey: .decode)
        params = try c.decode(FilmParams.self, forKey: .params)
        geometry = try c.decode(Geometry.self, forKey: .geometry)
        filmEdge = try c.decode(FilmEdgeSettings.self, forKey: .filmEdge)
        dateBack = try c.decode(DateBackSettings.self, forKey: .dateBack)
        solvedEV = try c.decodeIfPresent(Double.self, forKey: .solvedEV)
        placementNeedsFit = try c.decode(Bool.self, forKey: .placementNeedsFit)
        initialNegativeHueCorrection = try c.decodeIfPresent(Bool.self, forKey: .initialNegativeHueCorrection) ?? true
        frameSeed = try c.decode(Int.self, forKey: .frameSeed)
        adjustments = try c.decodeIfPresent(Adjustments.self, forKey: .adjustments) ?? Adjustments()
        rawExposureFacts = try c.decodeIfPresent(RawExposureFacts.self, forKey: .rawExposureFacts)
        printCrop = try c.decodeIfPresent(Geometry.self, forKey: .printCrop) ?? .default
        filmOff = try c.decodeIfPresent(FilmOff.self, forKey: .filmOff)
        hdrChoice = try c.decodeIfPresent(Bool.self, forKey: .hdr)
        params.yieldsToHDR = hdrChoice == true      // an initialiser's own assignment runs no observer
        hdrPeakStops = try c.decodeIfPresent(Double.self, forKey: .hdrPeak)
        leak = (try? c.decodeIfPresent(LeakSettings.self, forKey: .leak)) ?? LeakSettings()
        lensBox = Boxed((try? c.decodeIfPresent(LensSettings.self, forKey: .lens)) ?? LensSettings())
        // Switched off before the leak was drawn with the film off: put away, so the frame opens as it looked.
        if let off = filmOff, off.stays != true, off.leak == nil, leak.isOn {
            filmOff?.leak = Boxed(leak)
            leak = LeakSettings()
        }
        layers = ((try? c.decodeIfPresent(LocalLayers.self, forKey: .layers)) ?? nil)?.kept
        watermarks = ((try? c.decodeIfPresent([WatermarkPlacement].self, forKey: .watermarks)) ?? nil) ?? []
        repairs = ((try? c.decodeIfPresent([RepairLayer].self, forKey: .repairs)) ?? nil) ?? []
        schemaVersion = max(schemaVersion, Self.currentSchema)
    }

    /// As the synthesised encoding wrote it, field for field, and `printCrop`
    /// only when Edit has cut the picture: an edit with no Edit crop is
    /// byte-identical to one written before the field existed (the schema
    /// stays 5 — a preset of schema 5 still loads, `PresetStore`).
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(decoder, forKey: .decoder)
        try c.encode(decode, forKey: .decode)
        try c.encode(params, forKey: .params)
        try c.encode(geometry, forKey: .geometry)
        try c.encode(filmEdge, forKey: .filmEdge)
        try c.encode(dateBack, forKey: .dateBack)
        try c.encodeIfPresent(solvedEV, forKey: .solvedEV)
        try c.encode(placementNeedsFit, forKey: .placementNeedsFit)
        // Keep the historic default implicit, independent of the current choice.
        if !initialNegativeHueCorrection { try c.encode(false, forKey: .initialNegativeHueCorrection) }
        try c.encode(frameSeed, forKey: .frameSeed)
        try c.encode(adjustments, forKey: .adjustments)
        try c.encodeIfPresent(rawExposureFacts, forKey: .rawExposureFacts)
        if !printCrop.isIdentity { try c.encode(printCrop, forKey: .printCrop) }
        // Only while the film is off: an edit with the film applied is the same JSON as before.
        try c.encodeIfPresent(filmOff, forKey: .filmOff)
        // Only once the frame chose (on or off): an edit that never did is the same JSON as before, and follows
        // the default.
        try c.encodeIfPresent(hdrChoice, forKey: .hdr)
        // Only once moved off 2 stops (PRD-B): an edit that never moved it is the same JSON as before.
        try c.encodeIfPresent(hdrPeakStops, forKey: .hdrPeak)
        // Only once set (PRD-D): an edit without a leak or a lens is the same JSON as before.
        if !leak.isAtRest { try c.encode(leak, forKey: .leak) }
        if !lens.isAtRest { try c.encode(lens, forKey: .lens) }
        // Only with a layer (PRD-E): an edit without one is the same JSON as before the field existed.
        try c.encodeIfPresent(layers?.kept, forKey: .layers)
        // Only with a mark (PRD-8): an edit without one is the same JSON as before the field existed.
        if !watermarks.isEmpty { try c.encode(watermarks, forKey: .watermarks) }
        // Only with a repair layer: an edit without one is the same JSON as before the field existed.
        if !repairs.isEmpty { try c.encode(repairs, forKey: .repairs) }
    }

    /// What changed against the defaults a new frame starts with, as the Info
    /// sheet's *Changed* row says it: "Film Exp. +0.3 · Yellow +0.10".
    var changedText: String {
        let d = FilmParams.default
        var parts: [String] = []
        if params.exposureCompensationEV != d.exposureCompensationEV {
            parts.append(L("Film Exp. ") + Fmt.signed(params.exposureCompensationEV))
        }
        if params.printBrightnessStops != d.printBrightnessStops {
            parts.append(L("Brightness ") + Fmt.signed(params.printBrightnessStops))
        }
        if params.yFilterShift != d.yFilterShift { parts.append(L("Yellow ") + Fmt.signed(params.yFilterShift, decimals: 2)) }
        if params.mFilterShift != d.mFilterShift { parts.append(L("Magenta ") + Fmt.signed(params.mFilterShift, decimals: 2)) }
        if params.negativeHueCorrection != initialNegativeHueCorrection {
            parts.append(L("Negative Hue Correction") + " " + (params.negativeHueCorrection ? L("On") : L("Off")))
        }
        if params.preflashExposure != d.preflashExposure { parts.append(String(format: L("Pre-flash %.3f"), params.preflashExposure)) }
        if params.sceneLatitude.highlightPullBack > 0 {
            parts.append(String(format: L("Highlight %.2f"), params.sceneLatitude.highlightPullBack))
        }
        if params.sceneLatitude.shadowPullBack > 0 {
            parts.append(String(format: L("Shadow %.2f"), params.sceneLatitude.shadowPullBack))
        }
        if !params.sceneCurve.isIdentity { parts.append(L("Decode Curve")) }
        if params.effects.grain != d.effects.grain { parts.append(L("Grain ") + Fmt.times(params.effects.grain)) }
        if params.effects.grainSoftnessUM != d.effects.grainSoftnessUM { parts.append(L("Grain Softness") + Fmt.dot + Fmt.micrometres(params.effects.grainSoftnessUM)) }
        if params.effects.halation != d.effects.halation { parts.append(L("Halation ") + Fmt.times(params.effects.halation)) }
        if !geometry.isIdentity || !printCrop.isIdentity { parts.append(L("Crop")) }
        if let l = leak.summary { parts.append(l) }
        if let f = lens.filter { parts.append(f.label + " " + SoftFilter.strengthText(lens.strength)) }
        if FeatureFlags.lensCharacter, let ch = lens.character { parts.append(ch.label) }
        // The LUT's word only while LUTs are offered (`FeatureFlags.luts`, off in 2.5.0: DESIGN §18).
        if adjustments.isActive { parts.append(contentsOf: adjustments.changedTools.filter { $0 != .lut || FeatureFlags.luts }.map(\.title)) }
        return parts.isEmpty ? L("Nothing yet") : parts.joined(separator: " · ")
    }
}

/// RFC-039: a page owns explicit leaves, never an entire surface or effects struct.
enum PageResetScope: String, CaseIterable, Sendable, Identifiable {
    case filmExposure, format, light, curve, colour, enlarger, placement, decode, sceneCurve, couplers, effects, preflash, crop, filmEdge, dateBack
    /// 冲洗 › 格式 › 效果's 漏光 (PRD-D §3.3), reset with the format's effects.
    case leak
    /// 编辑 › 镜头 (PRD-D §3.4): the vignette (Layer 2's) and the 柔光镜 and 像差.
    case lens
    var id: String { rawValue }
    var title: String {
        switch self {
        case .filmExposure: L("Film Exposure")
        case .format: L("Format", as: "the develop tab")
        case .light: L("Light")
        case .curve: L("Curve")
        case .colour: L("Colour")
        case .enlarger: L("Enlarger")
        case .placement: L("Scene Placement")
        case .decode: L("White Balance")
        case .sceneCurve: L("Decode Curve")
        case .couplers: L("Couplers")
        case .effects: L("Effects")
        case .preflash: L("Pre-flash")
        case .crop: L("Crop")
        case .filmEdge: L("Film Edge")
        case .dateBack: L("Date Back")
        case .leak: L("Light Leak")
        case .lens: L("Lens", as: "the edit section")
        }
    }
}

extension FrameEdit {
    func resetting(_ scope: PageResetScope, asShot: DecodeSettings? = nil) -> FrameEdit {
        var e = self
        let d = FilmParams.default
        switch scope {
        case .filmExposure: e.params.exposureCompensationEV = 0
        case .format:
            // An active edge owns the physical format; reset cannot remove it.
            if !e.filmEdge.active {
                e.params.filmFrame = d.filmFrame; e.params.filmSide = d.filmSide
                e.params.sideLengthMM = d.sideLengthMM; e.params.filmFormatMM = d.filmFormatMM
            }
            e.params.effects.grain = d.effects.grain
            e.params.effects.grainSoftnessUM = d.effects.grainSoftnessUM
            e.params.effects.halation = d.effects.halation
            e.params.antihalationRemoved = d.antihalationRemoved
        case .light: e.adjustments.reset(.light)
        case .curve: e.adjustments.reset(.curve)
        case .colour: e.adjustments.reset(.colour)
        case .enlarger:
            e.params.negativeHueCorrection = initialNegativeHueCorrection
            e.params.printBrightnessStops = d.printBrightnessStops
            e.params.yFilterShift = d.yFilterShift; e.params.mFilterShift = d.mFilterShift
        case .placement:
            e.params.sceneLatitude = SceneLatitudeSettings(); e.placementNeedsFit = false
        case .decode:
            // Lens correction is the frame's own control (镜头校正), not the white balance's to reset.
            let lens = e.decode.lensFields
            e.decode = asShot ?? e.decode
            e.decode.setAsShot()
            e.decode.lensFields = lens
        case .sceneCurve: e.params.sceneCurve = CurveSet()
        case .couplers:
            e.params.effects.couplers = d.effects.couplers
            e.params.effects.couplersActive = d.effects.couplersActive
        // Edit › EngineRouter's Effects tile (2026-10-22): the leaves its four pills
        // show — Grain and its sub-layers, Halation and its scatter, Glare, the
        // couplers — which are every leaf of the effects, named one by one.
        case .effects:
            e.params.effects.grain = d.effects.grain
            e.params.effects.grainSoftnessUM = d.effects.grainSoftnessUM
            e.params.effects.grainLayered = d.effects.grainLayered
            e.params.effects.halation = d.effects.halation
            e.params.effects.scatter = d.effects.scatter
            e.params.effects.glare = d.effects.glare
            e.params.effects.couplers = d.effects.couplers
            e.params.effects.couplersActive = d.effects.couplersActive
        case .preflash: e.params.preflashExposure = d.preflashExposure
        // The page's ↺ on Edit's Crop tool: Edit's own cut of the finished
        // picture (2026-10-20). Develop's cut of the source is reset on the
        // crop page (Reset), and with the whole develop (`resetDevelop`).
        case .crop: e.printCrop = .default
        case .filmEdge:
            let body = e.filmEdge.cameraSeed
            e.filmEdge = FilmEdgeSettings()
            e.filmEdge.cameraSeed = body
        case .dateBack: e.dateBack = DateBackSettings()
        case .leak: e.leak = LeakSettings()
        case .lens:
            e.adjustments.vignette = Vignette()
            e.lens = LensSettings()
        }
        return e
    }
}

extension FrameEdit {
    /// Back to what a new frame starts with — the stocks kept, the picture's
    /// own decode, its film edge, its date and its seed kept (`OpenFrameSession.reset`,
    /// and a pair's ↺).
    mutating func resetDevelop() {
        let stocks = (params.filmStock, params.printStock)
        // A pair: the frame its placement is shown of stays the picked one.
        let right = params.placementIsRight
        params = .default
        params.negativeHueCorrection = initialNegativeHueCorrection
        (params.filmStock, params.printStock) = stocks
        params.placementIsRight = right
        geometry = .default
        placementNeedsFit = false
    }
}

extension FrameEdit {
    /// `film_format_mm` as the engine is sent it for a photograph of `photo`'s
    /// size: the edit's own number, or — with Settings' **Crop re-maps the
    /// frame** on (`AppSettings.cropRemapsFrame`, v1.3.3's "Crop re-maps the
    /// frame", unpublished-revision in the 1.x repository) — the frame the Film Format
    /// describes laid on the **crop**: however tight the crop, it has the grain
    /// and halation of a whole frame of that size, as though the whole negative
    /// had been the crop. (Off, a crop is a piece of the bigger negative, and
    /// filling the picture enlarges its grain with it. v1.3.3's caption said a
    /// smaller crop got *coarser* grain when on; its formula, kept here, does the
    /// opposite, and a live capture at 100 % agrees with the formula.)
    ///
    /// The engine never sees the crop as a frame: it develops the whole source
    /// and lays the film's millimetres across the source's long edge
    /// (`film_prefix`: "the pitch is the pre-crop long edge's"). So "the crop is
    /// a 36 mm frame" is said as "the source is 36 mm × source ÷ crop": the
    /// crop's own pixels at the crop's own pitch. The Side Length is measured
    /// on the crop's shape (Side Short on a 1:1 is the square's side), so a
    /// full-height 1:1 out of a 3:2 135 frame — a 24 × 24 mm square of the same
    /// negative — keeps the grain it had, and a crop to half the frame at the
    /// same 3:2 is sent twice the millimetres. Capped by the engine's 300 mm
    /// (`FilmParams.filmFormatRange`), which a crop to about an eighth of a 135
    /// frame's long edge reaches.
    ///
    /// Off (the default, as in v1.3.3), and under a film edge — where the crop
    /// is the picture's placement in the gate and the gate's own millimetres
    /// size the film (`overscan_gate_long_mm`) — the edit's number goes as it
    /// is. A quarter turn or a straighten does not change the crop's size.
    func wireFilmFormatMM(photo: PixelSize, cropIsFrame: Bool) -> Double {
        guard cropIsFrame, !filmEdge.effective, !geometry.crop.isFull,
              photo.width > 0, photo.height > 0 else { return params.filmFormatMM }
        let w = geometry.crop.width.clamped(to: 1e-4...1) * Double(photo.width)
        let h = geometry.crop.height.clamped(to: 1e-4...1) * Double(photo.height)
        let cropLong = max(w, h), cropShort = min(w, h)
        // A sheet's crop is the largest cut of its shape inside the sheet (`FilmParams.frameLongMM`).
        let cropLongMM = params.frameLongMM(long: cropLong, short: cropShort)
        return (cropLongMM * Double(photo.longEdge) / cropLong).clamped(to: FilmParams.filmFormatRange)
    }
}

/// Which repairs an edit's develop heals, and their word.
enum RepairRules {
    /// 修复's line while marks wait (DESIGN 2.5.0 §1, `OpenFrameSession.repairsWaiting`): "3 repairs not developed yet",
    /// its count grouped as every other count in the app is (`Fmt.thousands`: "10,000", never "10000").
    static func waitingLine(_ n: Int) -> String {
        n == 1 ? L("1 repair not developed yet") : L("\(Fmt.thousands(n)) repairs not developed yet")
    }

    /// The layers that heal a single photograph's source: on, with a repair. A pair's and a double's piece takes none —
    /// as mask layers stand down there (`LayerRules.takesMasks`), so do repair layers, and their foot says so.
    static func acting(_ edit: FrameEdit, isComposite: Bool) -> [RepairLayer] {
        isComposite ? [] : edit.repairs.filter(\.acts)
    }

    /// **The order a layer's repairs are made in**: by their number (`RepairMark.made`), those without one first, spots
    /// then lines among equals. A repair reads the frame as the ones before it left it, at every tier alike.
    static func inOrder(_ l: RepairLayer) -> [any RepairMark] {
        let all: [any RepairMark] = l.spots + l.lines
        guard all.contains(where: { $0.made != nil }) else { return all }
        return all.enumerated().sorted { a, b in (a.element.made ?? 0, a.offset) < (b.element.made ?? 0, b.offset) }.map(\.element)
    }

    /// What the acting repairs heal, as a word for a develop's stamp and its source word: "" where none acts, so
    /// every other edit's stamp is what it was. Every repair's geometry and shift, to the stored precision; a clone's
    /// soft edge and opacity, and a repair's number, only where it has them, so a word made before they existed holds.
    static func word(_ edit: FrameEdit, isComposite: Bool) -> String {
        let layers = acting(edit, isComposite: isComposite)
        guard !layers.isEmpty else { return "" }
        func g(_ v: Double) -> String { String(format: "%.7g", v) }
        func s(_ v: RepairShift?) -> String { v.map { g($0.dx) + "," + g($0.dy) } ?? "-" }
        func more(_ m: any RepairMark) -> String {
            (m.mode == .clone ? ",c" + g(m.feather) + "," + g(m.opacity) : "") + (m.made.map { ",n\($0)" } ?? "")
        }
        var w = "rp1"
        for l in layers {
            w += "|L"
            for p in l.spots { w += ";s" + g(p.centre.x) + "," + g(p.centre.y) + "," + g(p.radius) + "," + s(p.shift) + more(p) }
            for p in l.lines { w += ";l" + p.points.base64EncodedString() + "," + g(p.radius) + "," + s(p.shift) + more(p) }
        }
        return w
    }
}
