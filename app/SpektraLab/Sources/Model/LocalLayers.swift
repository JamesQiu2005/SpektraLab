//  LocalLayers.swift — a photograph's mask layers (PRD-E, RFC-052 §2, §4.1, §8.1): the model, Foundation only.
//
//  **A layer is a field of offsets to a control** (RFC-052 §2.1): a mask in the photograph's own source space S
//  (after EXIF orientation and the decoder's lens correction, before any cut; origin top-left, x right, y down,
//  (0, 0)–(1, 1) the picture's corners), a stage that says *when* (场景, before the film; 成片, on the finished
//  picture), and the amounts by which it moves that stage's controls. k(x) = on · opacity · m(x); the stage's
//  arithmetic runs once with c₀ + Σ kᵢ Δcᵢ. So a mask that covers everything is the whole picture's control moved
//  by Δc, and k = 0 is c₀ + 0, which is c₀ in float: nothing outside every mask is computed differently.
//
//  What this file is not: the bake (`MaskBaker`, which reads `foldOrder`), the wire (`SceneLayerWire`), Edit's local
//  kernels (part B), the panel (M1). It is the value the edit, Undo, Copy Settings and the history see as one edit.
//
//  **Where it is kept.** One optional value of `FrameEdit` (`layers`), absent when there is no layer, so an edit
//  without layers is today's JSON byte for byte; but in the library it is written to a record of its own beside
//  `library.json`, which a 2.3.x build neither reads nor rewrites (`LayerShelf`, RFC-052 §8.1): its `FrameEdit` coder
//  reads the keys it knows and writes only those, and would drop this value at its next write.
//
//  **Units.** Points are in S, normalised. Distances (a brush's radius, a feather, a radial's semi-axes) are metric:
//  units of the source's long edge, `p = (x · W/L, y · H/L)` — a circle is a circle on any aspect, and a radius
//  means the same at every size and on every tier (RFC-052 §3).
//
//  **Strokes are kept packed** (RFC-052 §8.2): a stroke's points are 16-bit coordinates in S, two `UInt16` a point,
//  little-endian, written as one base64 string. 1/65,535 of the picture is 0.06 px of a 4096 px plane, under any
//  sampling the plane can show; a stroke of 200 points is 800 bytes and about 1.1 kB of JSON.
//
//  Every key is spelt out as a literal (`CodingKeys`), as every type that reaches a file is (`persisted_check`).

import Foundation

/// A photograph's mask layers: at most `perStage` of each stage, in the panel's order (newest last). Layers of one
/// stage commute (a sum has no order, RFC-052 §2.1); the order is for reading.
struct LocalLayers: Codable, Equatable, Sendable {
    enum CodingKeys: String, CodingKey { case version = "version", items = "items" }
    /// The model's version, written with it. A record of a later version is read where it decodes, and kept as it
    /// was where it does not (`LayerShelf`).
    static let currentVersion = 1
    /// PRD-E §9 decision 8: 8 a stage on a photograph, 16 in all. The engine's node takes 8 (`spk_set_scene_layers`).
    static let perStage = 8

    var version = LocalLayers.currentVersion
    var items: [LocalLayer] = []

    init(items: [LocalLayer] = []) { self.items = items }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        items = try c.decodeIfPresent([LocalLayer].self, forKey: .items) ?? []
    }

    /// A stage's layers, in the panel's order.
    func of(_ stage: LayerStage) -> [LocalLayer] { items.filter { $0.stage == stage } }
    /// Whether another layer of `stage` may be made (`perStage`).
    func canAdd(_ stage: LayerStage) -> Bool { of(stage).count < Self.perStage }

    /// The layers whose arithmetic can move a pixel of `stage`: on, opacity above 0, a delta that is not zero, and
    /// at least one part on. What the wire and the kernels are handed; with none the stage is today's, to the bit
    /// (RFC-052 §10.2: no layers, all off, opacity 0, zero deltas). A mask that is zero everywhere still counts:
    /// that it is zero is the bake's to know, and the node takes k = 0 as no change (`scene_layers.metal`).
    func active(_ stage: LayerStage) -> [LocalLayer] { of(stage).filter { $0.acts } }

    /// Nil where nothing is kept: an edit with no layer is written without the key.
    var kept: LocalLayers? { items.isEmpty ? nil : self }

    subscript(id: UUID) -> LocalLayer? {
        get { items.first { $0.id == id } }
        set {
            guard let i = items.firstIndex(where: { $0.id == id }) else { if let newValue { items.append(newValue) }; return }
            if let newValue { items[i] = newValue } else { items.remove(at: i) }
        }
    }
}

/// When a layer acts (RFC-052 §2, PRD-E §2): before the film, or on the finished picture. 放大机, the enlarger, is
/// the third (RFC-052 §12, M3): its case is here so a record that names it reads, but nothing applies it yet.
enum LayerStage: String, Codable, CaseIterable, Sendable {
    case scene = "scene"
    case finished = "finished"
    /// Reserved (RFC-052 §12): read and kept, applied by nothing in M1.
    case enlarger = "enlarger"
}

/// The decode geometry a layer's mask was made on (RFC-052 §8.1): whether 镜头校正 was on, and — where the app
/// corrects the lens itself (a Sony ARW, 2.4.0) — whose correction it was (`lens`, `LensCorrection.word`; nil where
/// Core Image's or nobody's, and in every record written before the field). When the edit's differs the interface
/// marks the layer (MASKS-SPEC drawing 14); nothing is moved for it. A Sony mask made with 镜头校正 on before 2.4.0
/// was made on a picture nobody corrected: its nil `lens` against today's word marks it.
struct MaskMadeOn: Codable, Equatable, Hashable, Sendable {
    enum CodingKeys: String, CodingKey { case lensCorrection = "lensCorrection", lens = "lens" }
    var lensCorrection = false
    var lens: String? = nil

    init(lensCorrection: Bool = false, lensWord: String = "") {
        self.lensCorrection = lensCorrection
        lens = lensCorrection && !lensWord.isEmpty ? lensWord : nil
    }

    /// Whether a mask made on this geometry sits on the decode `lensCorrection` and `lensWord` make today.
    func matches(lensCorrection on: Bool, lensWord: String) -> Bool {
        lensCorrection == on && (!on || (lens ?? "") == lensWord)
    }
}

/// One mask layer.
struct LocalLayer: Codable, Equatable, Sendable, Identifiable {
    enum CodingKeys: String, CodingKey {
        case id = "id", name = "name", stage = "stage", on = "on", opacity = "opacity", feather = "feather",
            invert = "invert", madeOn = "madeOn", parts = "parts", scene = "scene", finished = "finished"
    }
    var id = UUID()
    /// As a person named it, or as it was made (主体 1, 渐变 1, 画笔 1: PRD-E §9's smaller defaults).
    var name = ""
    var stage: LayerStage = .scene
    /// The eye.
    var on = true
    /// 不透明度, 0…1: multiplies once, at the end (RFC-052 §4.3).
    var opacity = 1.0
    /// 羽化: the folded mask's Gaussian σ, metric (RFC-052 §4.2). 0 is none.
    var feather = 0.0
    /// 反相, after the feather and before the zero outside S.
    var invert = false
    var madeOn = MaskMadeOn()
    /// Folded in list order from m = 0 (RFC-052 §4.2). A part switched off is left out of the fold.
    var parts: [MaskPart] = []
    /// The 场景 stage's deltas; nil on a layer of another stage. Switching the stage starts the other stage's at
    /// zero (PRD-E §4 flow 7): a stop of light on the film and a stop on the print are never converted silently.
    var scene: SceneDeltas? = nil
    /// The 成片 stage's deltas (RFC-052 §7); nil on a layer of another stage.
    var finished: FinishedDeltas? = nil

    init(id: UUID = UUID(), name: String = "", stage: LayerStage = .scene, parts: [MaskPart] = []) {
        self.id = id; self.name = name; self.stage = stage; self.parts = parts
        switch stage {
        case .scene: scene = SceneDeltas()
        case .finished: finished = FinishedDeltas()
        case .enlarger: break
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        stage = try c.decode(LayerStage.self, forKey: .stage)
        on = try c.decodeIfPresent(Bool.self, forKey: .on) ?? true
        opacity = try c.decodeIfPresent(Double.self, forKey: .opacity) ?? 1
        feather = try c.decodeIfPresent(Double.self, forKey: .feather) ?? 0
        invert = try c.decodeIfPresent(Bool.self, forKey: .invert) ?? false
        madeOn = try c.decodeIfPresent(MaskMadeOn.self, forKey: .madeOn) ?? MaskMadeOn()
        parts = try c.decodeIfPresent([MaskPart].self, forKey: .parts) ?? []
        scene = try c.decodeIfPresent(SceneDeltas.self, forKey: .scene)
        finished = try c.decodeIfPresent(FinishedDeltas.self, forKey: .finished)
    }

    /// on · opacity, clamped to [0, 1]: the engine's `coverage`.
    var coverage: Double { on ? min(max(opacity, 0), 1) : 0 }

    /// The parts the fold reads, in order.
    var foldOrder: [MaskPart] { parts.filter(\.on) }

    /// Whether this layer can move a pixel of its stage (`LocalLayers.active`).
    var acts: Bool {
        guard coverage > 0, !foldOrder.isEmpty || invert else { return false }
        switch stage {
        case .scene: return scene.map { !$0.isZero } ?? false
        case .finished: return finished.map { !$0.isZero } ?? false
        case .enlarger: return false
        }
    }

    /// The layer moved to another stage: the mask, the name and the opacity kept, the other stage's deltas at zero
    /// (PRD-E §9 decision 2).
    func moved(to stage: LayerStage) -> LocalLayer {
        var l = self
        guard stage != self.stage else { return l }
        l.stage = stage
        l.scene = stage == .scene ? SceneDeltas() : nil
        l.finished = stage == .finished ? FinishedDeltas() : nil
        return l
    }
}

/// A 场景 layer's controls (RFC-052 §6.1): 曝光 in stops, 色温 and 色调 on the slider's −100…100.
struct SceneDeltas: Codable, Equatable, Hashable, Sendable {
    enum CodingKeys: String, CodingKey { case exposure = "exposure", temperature = "temperature", tint = "tint" }
    var exposure = 0.0
    var temperature = 0.0
    var tint = 0.0
    var isZero: Bool { exposure == 0 && temperature == 0 && tint == 0 }
    /// Whether it needs the cone matrices: a colour delta (RFC-052 §6.1's flag).
    var isColour: Bool { temperature != 0 || tint != 0 }

    init(exposure: Double = 0, temperature: Double = 0, tint: Double = 0) {
        self.exposure = exposure; self.temperature = temperature; self.tint = tint
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        exposure = try c.decodeIfPresent(Double.self, forKey: .exposure) ?? 0
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature) ?? 0
        tint = try c.decodeIfPresent(Double.self, forKey: .tint) ?? 0
    }
}

/// A 成片 layer's controls: the scalar fields of `Adjustments` (RFC-052 §7), in the slider's own units, named as
/// `Adjustments` names them. Part B's local kernels add c₀ + Σ k Δc in these units and then make the kernel's
/// numbers as `Layer2Uniforms` does — never interpolating the kernel's numbers.
struct FinishedDeltas: Codable, Equatable, Hashable, Sendable {
    enum CodingKeys: String, CodingKey {
        case exposure = "exposure", contrast = "contrast", brightness = "brightness", highlights = "highlights",
            shadows = "shadows", blackPoint = "blackPoint", whitePoint = "whitePoint", saturation = "saturation",
            vibrance = "vibrance", temperature = "temperature", tint = "tint"
    }
    var exposure = 0.0
    var contrast = 0.0
    var brightness = 0.0
    var highlights = 0.0
    var shadows = 0.0
    var blackPoint = 0.0
    var whitePoint = 0.0
    var saturation = 0.0
    var vibrance = 0.0
    var temperature = 0.0
    var tint = 0.0

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v(_ k: CodingKeys) throws -> Double { try c.decodeIfPresent(Double.self, forKey: k) ?? 0 }
        exposure = try v(.exposure); contrast = try v(.contrast); brightness = try v(.brightness)
        highlights = try v(.highlights); shadows = try v(.shadows); blackPoint = try v(.blackPoint)
        whitePoint = try v(.whitePoint); saturation = try v(.saturation); vibrance = try v(.vibrance)
        temperature = try v(.temperature); tint = try v(.tint)
    }

    /// Every control in a fixed order: what part B's block carries per layer.
    var values: [Double] {
        [exposure, contrast, brightness, highlights, shadows, blackPoint, whitePoint, saturation, vibrance, temperature, tint]
    }
    var isZero: Bool { values.allSatisfy { $0 == 0 } }
}

// MARK: parts

/// One part of a mask (RFC-052 §4.1), joined to what comes before it (§4.2).
struct MaskPart: Codable, Equatable, Sendable, Identifiable {
    enum CodingKeys: String, CodingKey {
        case id = "id", join = "join", on = "on", kind = "kind", linear = "linear", radial = "radial", brush = "brush",
            found = "found", asset = "asset", faceBounds = "faceBounds"
    }
    /// 加 · 减去 · 相交.
    enum Join: String, Codable, CaseIterable, Sendable {
        case add = "add", subtract = "subtract", intersect = "intersect"
    }
    enum Kind: String, Codable, CaseIterable, Sendable {
        case linear = "linear", radial = "radial", brush = "brush", found = "found"
    }
    var id = UUID()
    var join: Join = .add
    var on = true
    var kind: Kind
    /// Each kind's own fields; the one `kind` names is set, the others nil.
    var linear: MaskLinear? = nil
    var radial: MaskRadial? = nil
    var brush: BrushStrokes? = nil
    var found: FoundMask? = nil
    /// A found mask's picture: the content hash of its immutable file (`Masks/<photograph>/<hash>`, RFC-052 §8.2).
    /// Nil for every other kind.
    var asset: String? = nil
    /// Stored beside the reference, not in the hashed SPKMASK1 header. Even
    /// when that file is missing, a re-find can use the original position.
    var faceBounds: MaskRect? = nil

    static func linear(_ g: MaskLinear, join: Join = .add) -> MaskPart { MaskPart(join: join, kind: .linear, linear: g) }
    static func radial(_ g: MaskRadial, join: Join = .add) -> MaskPart { MaskPart(join: join, kind: .radial, radial: g) }
    static func brush(_ b: BrushStrokes, join: Join = .add) -> MaskPart { MaskPart(join: join, kind: .brush, brush: b) }
    static func found(_ f: FoundMask, asset: String, join: Join = .add) -> MaskPart {
        MaskPart(join: join, kind: .found, found: f, asset: asset)
    }

    init(id: UUID = UUID(), join: Join = .add, on: Bool = true, kind: Kind, linear: MaskLinear? = nil,
         radial: MaskRadial? = nil, brush: BrushStrokes? = nil, found: FoundMask? = nil, asset: String? = nil) {
        self.id = id; self.join = join; self.on = on; self.kind = kind
        self.linear = linear; self.radial = radial; self.brush = brush; self.found = found; self.asset = asset
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        join = try c.decodeIfPresent(Join.self, forKey: .join) ?? .add
        on = try c.decodeIfPresent(Bool.self, forKey: .on) ?? true
        kind = try c.decode(Kind.self, forKey: .kind)
        linear = try c.decodeIfPresent(MaskLinear.self, forKey: .linear)
        radial = try c.decodeIfPresent(MaskRadial.self, forKey: .radial)
        brush = try c.decodeIfPresent(BrushStrokes.self, forKey: .brush)
        found = try c.decodeIfPresent(FoundMask.self, forKey: .found)
        asset = try c.decodeIfPresent(String.self, forKey: .asset)
        faceBounds = try c.decodeIfPresent(MaskRect.self, forKey: .faceBounds)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(join, forKey: .join)
        try c.encode(on, forKey: .on)
        try c.encode(kind, forKey: .kind)
        try c.encodeIfPresent(linear, forKey: .linear)
        try c.encodeIfPresent(radial, forKey: .radial)
        try c.encodeIfPresent(brush, forKey: .brush)
        try c.encodeIfPresent(found, forKey: .found)
        try c.encodeIfPresent(asset, forKey: .asset)
        try c.encodeIfPresent(faceBounds, forKey: .faceBounds)
    }
}

/// Stable names in the face detector's provenance. A whole-face selection
/// has no suffix. On loading, the mask file remains authoritative.
enum PortraitRegion: String, CaseIterable, Hashable, Sendable {
    // Menu-only. The saved selection is exactly the existing Vision person.
    case wholePerson = "wholePerson"
    case wholeFace = "wholeFace"
    case facialSkin = "facialSkin"
    case bodySkin = "bodySkin"
    case eyebrows = "eyebrows"
    case eyeWhites = "eyeWhites"
    case irisAndPupil = "irisAndPupil"
    case lips = "lips"
    case teeth = "teeth"
    case hair = "hair"

    /// The whole person supersedes all details. The whole face supersedes
    /// only its own features. Skin on the body and hair remain independent.
    static func toggling(_ region: Self, in selection: Set<Self>) -> Set<Self> {
        var next = selection
        if next.remove(region) != nil { return next }
        if region == .wholePerson { return [.wholePerson] }
        next.remove(.wholePerson)
        if region == .wholeFace { next.formIntersection([.bodySkin, .hair]) }
        else if region != .bodySkin && region != .hair { next.remove(.wholeFace) }
        next.insert(region)
        return next
    }
}

/// A rectangle in S, normalised (origin top-left).
struct MaskRect: Equatable, Sendable, Codable {
    enum CodingKeys: String, CodingKey { case x = "x", y = "y", width = "width", height = "height" }
    var x: Double, y: Double, width: Double, height: Double
}

/// A point in S, normalised.
struct MaskPoint: Codable, Equatable, Hashable, Sendable {
    enum CodingKeys: String, CodingKey { case x = "x", y = "y" }
    var x: Double
    var y: Double
    init(_ x: Double, _ y: Double) { self.x = x; self.y = y }
}

/// 线性渐变: full at `a`, none at `b`, both in S; t = (p − a)·(b − a)/‖b − a‖² in metric coordinates,
/// c = 1 − s(clamp(t, 0, 1)), s the smoothstep (RFC-052 §4.1). `a` = `b` is a step at the line through `a`
/// normal to nothing, so it is taken as no gradient: the baker writes 0 (said, not hidden).
struct MaskLinear: Codable, Equatable, Hashable, Sendable {
    enum CodingKeys: String, CodingKey { case a = "a", b = "b" }
    var a: MaskPoint
    var b: MaskPoint
}

/// 径向渐变: inside is the mask. Centre in S; semi-axes metric; `angle` in degrees, clockwise (y down); `feather`
/// f ∈ [0, 1]: d = ‖R(−θ)(p − centre)/(rx, ry)‖, c = 1 − smoothstep(1 − f, 1, d), and f = 0 is a step at d = 1,
/// taken by a branch (RFC-052 §4.1).
struct MaskRadial: Codable, Equatable, Hashable, Sendable {
    enum CodingKeys: String, CodingKey { case centre = "centre", rx = "rx", ry = "ry", angle = "angle", feather = "feather" }
    var centre: MaskPoint
    var rx: Double
    var ry: Double
    var angle = 0.0
    var feather = 0.5
}

/// 画笔: its strokes in the order they were drawn (RFC-052 §4.1). Drawn into one 16-bit plane at the canonical
/// size; that plane's value is the part's coverage.
struct BrushStrokes: Codable, Equatable, Hashable, Sendable {
    enum CodingKeys: String, CodingKey { case strokes = "strokes" }
    var strokes: [BrushStroke] = []
}

/// One stroke: one step of Undo. A run of dabs at 0.1 r along its points (the baker lays them).
struct BrushStroke: Codable, Equatable, Hashable, Sendable {
    enum CodingKeys: String, CodingKey {
        case radius = "radius", hardness = "hardness", flow = "flow", erase = "erase", points = "points"
    }
    /// Metric.
    var radius: Double
    /// h ∈ [0, 1]: α(ρ) = α₀ (1 − smoothstep(h, 1, ρ)); 1 is a hard edge, a step at ρ = 1 by a branch.
    var hardness: Double
    /// F ∈ (0, 1]: one pass of a hard brush leaves exactly F on its centre line (α₀ = 1 − (1 − F)^(1/20)).
    var flow: Double
    /// 橡皮: v ← v(1 − α) in place of v ← v + α(1 − v).
    var erase = false
    /// The points, packed (`pack`): 16-bit x then y, little-endian, base64 in JSON.
    var points: Data

    init(radius: Double, hardness: Double, flow: Double, erase: Bool = false, points: [MaskPoint]) {
        self.radius = radius; self.hardness = hardness; self.flow = flow; self.erase = erase
        self.points = Self.pack(points)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        radius = try c.decode(Double.self, forKey: .radius)
        hardness = try c.decodeIfPresent(Double.self, forKey: .hardness) ?? 1
        flow = try c.decodeIfPresent(Double.self, forKey: .flow) ?? 1
        erase = try c.decodeIfPresent(Bool.self, forKey: .erase) ?? false
        points = try c.decode(Data.self, forKey: .points)
    }

    /// Points in S → 16-bit each, clamped to the picture (a stroke that leaves it is cut at its edge: outside S a
    /// mask is 0 anyway, RFC-052 §3).
    static func pack(_ points: [MaskPoint]) -> Data {
        var out = Data(capacity: points.count * 4)
        func q(_ v: Double) -> UInt16 { UInt16((min(max(v, 0), 1) * 65535).rounded()) }
        for p in points {
            for v in [q(p.x), q(p.y)] { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        }
        return out
    }

    static func unpack(_ data: Data) -> [MaskPoint] {
        let bytes = [UInt8](data)
        var out: [MaskPoint] = []
        out.reserveCapacity(bytes.count / 4)
        var i = 0
        while i + 3 < bytes.count {
            let x = UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8
            let y = UInt16(bytes[i + 2]) | UInt16(bytes[i + 3]) << 8
            out.append(MaskPoint(Double(x) / 65535, Double(y) / 65535))
            i += 4
        }
        return out
    }

    var unpacked: [MaskPoint] { Self.unpack(points) }
}

/// 主体, 人 n, 全部人物 (RFC-052 §5, §9): an immutable 8-bit picture in S, named by `MaskPart.asset`, and how it was
/// made. 背景 is the same asset with `invert` set: c_bg = 1 − c_subject from one picture, so the two never overlap
/// and never leave a gap (RFC-052 §4.2). Found in M1 (`SubjectFinder`); the type's place is kept here so a record
/// that holds one reads, and the baker can bake one from a picture it is handed (`MaskBaker.FoundPicture`).
struct FoundMask: Codable, Equatable, Hashable, Sendable {
    enum CodingKeys: String, CodingKey {
        case what = "what", instance = "instance", invert = "invert", width = "width", height = "height",
            detector = "detector", revision = "revision", system = "system", fingerprint = "fingerprint",
            decodeGeometry = "decodeGeometry"
    }
    enum What: String, Codable, CaseIterable, Sendable {
        case subject = "subject", person = "person", people = "people"
    }
    var what: What = .subject
    /// Faces remain readable to a previous app as a person's stored pixels.
    /// The detector distinguishes a facial region when re-finding it.
    static let faceDetector = "VNDetectFaceLandmarksRequest.faceContour+personMatte"
    static let segmentedFaceDetector = "VNDetectFaceLandmarksRequest.faceContour+MediaPipe.SelfieMulticlass.v1"
    static let segmentedPersonDetector = "GeneratePersonInstanceMaskRequest+MediaPipe.SelfieMulticlass.v1"
    var isPersonArea: Bool { what == .person && detector.hasPrefix(Self.segmentedPersonDetector + "/") }
    var isFace: Bool {
        what == .person && (detector == Self.faceDetector || detector == Self.segmentedFaceDetector
                            || detector.hasPrefix(Self.segmentedFaceDetector + "/"))
    }
    /// Never reinterpret unknown or corrupt subdivisions as a whole face.
    var portraitRegions: Set<PortraitRegion>? {
        guard isFace || isPersonArea else { return nil }
        let prefix = (isPersonArea ? Self.segmentedPersonDetector : Self.segmentedFaceDetector) + "/"
        guard detector.hasPrefix(prefix) else { return [.wholeFace] }
        let fields = detector.dropFirst(prefix.count).split(separator: "+", omittingEmptySubsequences: false)
        let selected = Set(fields.compactMap { PortraitRegion(rawValue: String($0)) })
        guard !selected.isEmpty, selected.count == fields.count, !selected.contains(.wholePerson),
              !isPersonArea || selected.isSubset(of: [.bodySkin, .hair]) else { return nil }
        return selected
    }
    /// One-based within the detector's results. Zero for a non-instance mask.
    var instance = 0
    /// 背景: the asset inverted, before the join.
    var invert = false
    /// The picture's size as the detector returned it (capped at L_c).
    var width: Int
    var height: Int
    // Provenance (RFC-052 §5): an asset is never recomputed by an upgrade.
    var detector = ""
    var revision = 0
    var system = ""
    var fingerprint = ""
    var decodeGeometry = ""
}


// MARK: - repair layers (修复)

//  **A repair layer** (修复, the Layers panel's "+" › 新建修复图层; Capture One's heal layer, Lightroom's Remove panel):
//  its own kind of layer, not a mask with deltas. It holds repairs — 除尘's spots and 除划痕's lines — each drawn in S
//  exactly as a mask part is (normalised points, metric distances in units of the long edge), each healed from a
//  nearby patch of the same photograph (`shift`, chosen once when the repair was made, on one canonical decode, and
//  kept as data: every tier heals from the same place, so the canvas and the export agree) or, where no patch matched,
//  by membrane interpolation from its edge. It acts on the scene before the film (`RepairPass`, laid in at
//  `EngineHost.decode` before the 底片 marks and before any 场景 layer), so the film's grain develops over the healed
//  pixels. No stage; it does not count against `LocalLayers.perStage`.
//
//  **Two kinds** (`RepairMode`, 2026-12-22): 修复 Heal, the blend above, and 仿制 Clone, the donor's own pixels copied as
//  they are through a soft edge (`feather`, a share of the repair's own radius) at an `opacity`. A clone always has a
//  donor, and it is the person's. Everything is in S: a repair's place normalised, its radius and its `shift` metric.
//
//  **The order repairs are made in is data** (`made`, `RepairRules.inOrder`): a repair reads the frame as the repairs
//  before it left it, so a clone laid over dust already healed copies clean pixels, and a heal laid over a clone's edge
//  heals that edge. What 自动查找 finds carries no number and comes first; a repair made by hand is numbered one past the
//  layer's last. A layer written before the number existed keeps the order it had: its spots, then its lines.
//
//  **What was found automatically is part of the edit** (`RepairFinding`): the finder runs once, on one canonical
//  decode, and its spots and lines are stored here with `found` set; 自动查找 again replaces the found ones of its kind
//  and keeps those made by hand. Each kind remembers the sensitivity it was found with and whether the count was cut at
//  the cap (`RepairFind`).
//
//  Every key is a literal, as everywhere a type reaches a file (`persisted_check`). Kept in `repairs.json` beside the
//  library (`RepairShelf`), never in `library.json`.

/// One repair layer.
struct RepairLayer: Codable, Equatable, Sendable, Identifiable {
    enum CodingKeys: String, CodingKey {
        case version = "version", id = "id", name = "name", on = "on", madeOn = "madeOn", spots = "spots", lines = "lines",
            dust = "dust", scratches = "scratches"
    }
    /// The layer's format, written with it. A layer of a later version is read where it decodes (as `LocalLayers` is),
    /// and its entry kept as the JSON it was where it does not (`ShelfItem`).
    static let currentVersion = 1
    /// What one layer holds at most: the finder's caps (`RepairFinding.maxSpots`, `maxLines`) and room for hand work.
    static let maxRepairs = 1000

    var version = RepairLayer.currentVersion
    var id = UUID()
    /// As made (修复 1) or as a person renamed it.
    var name = ""
    /// The eye.
    var on = true
    /// The decode geometry the repairs were placed on (`MaskMadeOn`, the masks' rule): a change of 镜头校正 marks the
    /// layer; nothing is moved for it.
    var madeOn = MaskMadeOn()
    /// 除尘: dust spots, in the order they were made.
    var spots: [RepairSpot] = []
    /// 除划痕: scratches and hairs, in the order they were made.
    var lines: [RepairLine] = []
    /// The last automatic find of dust (its sensitivity, how many it found, whether the cap cut it); nil: never found.
    var dust: RepairFind? = nil
    /// The same for scratches.
    var scratches: RepairFind? = nil

    init(id: UUID = UUID(), name: String = "", madeOn: MaskMadeOn = MaskMadeOn()) {
        self.id = id; self.name = name; self.madeOn = madeOn
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        on = try c.decodeIfPresent(Bool.self, forKey: .on) ?? true
        madeOn = try c.decodeIfPresent(MaskMadeOn.self, forKey: .madeOn) ?? MaskMadeOn()
        spots = try c.decodeIfPresent([RepairSpot].self, forKey: .spots) ?? []
        lines = try c.decodeIfPresent([RepairLine].self, forKey: .lines) ?? []
        dust = try c.decodeIfPresent(RepairFind.self, forKey: .dust)
        scratches = try c.decodeIfPresent(RepairFind.self, forKey: .scratches)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(on, forKey: .on)
        try c.encode(madeOn, forKey: .madeOn)
        try c.encode(spots, forKey: .spots)
        try c.encode(lines, forKey: .lines)
        try c.encodeIfPresent(dust, forKey: .dust)
        try c.encodeIfPresent(scratches, forKey: .scratches)
    }

    /// Whether it heals a pixel: on, and at least one repair.
    var acts: Bool { on && (!spots.isEmpty || !lines.isEmpty) }
    var count: Int { spots.count + lines.count }
    /// Whether another repair may be added by hand.
    var canAdd: Bool { count < Self.maxRepairs }

    /// The number the next repair made by hand is given (`made`).
    var nextMade: Int { ((spots.compactMap(\.made) + lines.compactMap(\.made)).max() ?? 0) + 1 }

    /// The repair `id`, whichever shape it is.
    func mark(_ id: UUID) -> (any RepairMark)? { spots.first { $0.id == id } ?? lines.first { $0.id == id } }

    /// The repair `id` changed in place, whichever shape it is.
    mutating func changeMark(_ id: UUID, _ mutate: (inout any RepairMark) -> Void) {
        if let i = spots.firstIndex(where: { $0.id == id }) {
            var m: any RepairMark = spots[i]; mutate(&m); if let s = m as? RepairSpot { spots[i] = s }
        } else if let i = lines.firstIndex(where: { $0.id == id }) {
            var m: any RepairMark = lines[i]; mutate(&m); if let l = m as? RepairLine { lines[i] = l }
        }
    }

    /// The layer as a paste or a copy lays it on another photograph: the same repairs where they lie, every id new.
    static func pasted(_ l: RepairLayer) -> RepairLayer {
        var out = l
        out.id = UUID()
        for i in out.spots.indices { out.spots[i].id = UUID() }
        for i in out.lines.indices { out.lines[i].id = UUID() }
        return out
    }
}

/// How a repair fills its hole: 修复 or 仿制.
enum RepairMode: String, Codable, CaseIterable, Sendable {
    /// The donor blended into the hole's edge (`RepairPass`'s Poisson blend); with no donor, filled from the edge.
    case heal = "heal"
    /// The donor's pixels as they are, through a soft edge.
    case clone = "clone"
}

/// What a spot and a line have in common: everything about a repair but its shape.
protocol RepairMark: Identifiable, Equatable, Sendable where ID == UUID {
    var id: UUID { get }
    var radius: Double { get set }
    var shift: RepairShift? { get set }
    var found: Bool { get set }
    var mode: RepairMode { get set }
    var feather: Double { get set }
    var opacity: Double { get set }
    var made: Int? { get set }
    /// The repair moved by a metric offset, its donor with it.
    mutating func move(by d: RepairShift, metric: (x: Double, y: Double))
    /// The repair put where `other` (one of the same shape) is.
    mutating func place(as other: any RepairMark)
}

/// A clone's look when nothing says otherwise (what a repair that has no such key reads as).
enum RepairDefaults {
    static let feather = 0.5
    static let opacity = 1.0
}

/// A shift in S, metric (units of the long edge): where a repair's patch is taken from, relative to the repair.
struct RepairShift: Codable, Equatable, Hashable, Sendable {
    enum CodingKeys: String, CodingKey { case dx = "dx", dy = "dy" }
    var dx: Double
    var dy: Double
    init(_ dx: Double, _ dy: Double) { self.dx = dx; self.dy = dy }
}

/// 除尘: one spot, a disc in S.
struct RepairSpot: Codable, Equatable, Hashable, Sendable, Identifiable, RepairMark {
    enum CodingKeys: String, CodingKey {
        case id = "id", centre = "centre", radius = "radius", shift = "shift", found = "found", mode = "mode",
            feather = "feather", opacity = "opacity", made = "made"
    }
    var id = UUID()
    var centre: MaskPoint
    /// Metric: the healed disc's radius, its margin included.
    var radius: Double
    /// Where its patch comes from; nil: filled from its edge alone (no patch near it matched).
    var shift: RepairShift? = nil
    /// Found by 自动查找 (replaced by the next find of dust), or made by hand (kept).
    var found = false
    var mode: RepairMode = .heal
    /// A clone's soft edge: the share of the radius it falls over, inwards, 0…1. Nothing to a heal.
    var feather = RepairDefaults.feather
    /// A clone's opacity, 0…1. Nothing to a heal.
    var opacity = RepairDefaults.opacity
    /// Its place in the order repairs are made in (`RepairRules.inOrder`); nil: before every numbered one.
    var made: Int? = nil

    init(id: UUID = UUID(), centre: MaskPoint, radius: Double, shift: RepairShift? = nil, found: Bool = false,
         mode: RepairMode = .heal, feather: Double = RepairDefaults.feather, opacity: Double = RepairDefaults.opacity, made: Int? = nil) {
        self.id = id; self.centre = centre; self.radius = radius; self.shift = shift; self.found = found
        self.mode = mode; self.feather = feather; self.opacity = opacity; self.made = made
    }

    mutating func move(by d: RepairShift, metric: (x: Double, y: Double)) {
        centre = MaskPoint(centre.x + d.dx / metric.x, centre.y + d.dy / metric.y)
    }
    mutating func place(as other: any RepairMark) { if let o = other as? RepairSpot { centre = o.centre } }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        centre = try c.decode(MaskPoint.self, forKey: .centre)
        radius = try c.decode(Double.self, forKey: .radius)
        shift = try c.decodeIfPresent(RepairShift.self, forKey: .shift)
        found = try c.decodeIfPresent(Bool.self, forKey: .found) ?? false
        // A kind this build does not know refuses the layer, which the shelf then keeps as it was (`ShelfItem`).
        mode = try c.decodeIfPresent(RepairMode.self, forKey: .mode) ?? .heal
        feather = try c.decodeIfPresent(Double.self, forKey: .feather) ?? RepairDefaults.feather
        opacity = try c.decodeIfPresent(Double.self, forKey: .opacity) ?? RepairDefaults.opacity
        made = try c.decodeIfPresent(Int.self, forKey: .made)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(centre, forKey: .centre)
        try c.encode(radius, forKey: .radius)
        try c.encodeIfPresent(shift, forKey: .shift)
        if found { try c.encode(found, forKey: .found) }
        // Only where they say something: a heal written by the build before clones is the same JSON.
        if mode != .heal { try c.encode(mode, forKey: .mode) }
        if feather != RepairDefaults.feather { try c.encode(feather, forKey: .feather) }
        if opacity != RepairDefaults.opacity { try c.encode(opacity, forKey: .opacity) }
        try c.encodeIfPresent(made, forKey: .made)
    }
}

/// 除划痕: one scratch or hair, a polyline in S of a width. Its points are packed as a brush stroke's are
/// (`BrushStroke.pack`: 16-bit x then y, little-endian, base64 in JSON).
struct RepairLine: Codable, Equatable, Hashable, Sendable, Identifiable, RepairMark {
    enum CodingKeys: String, CodingKey {
        case id = "id", points = "points", radius = "radius", shift = "shift", found = "found", mode = "mode",
            feather = "feather", opacity = "opacity", made = "made"
    }
    var id = UUID()
    var points: Data
    /// Metric: half the healed band's width, its margin included.
    var radius: Double
    var shift: RepairShift? = nil
    var found = false
    // As a spot's.
    var mode: RepairMode = .heal
    var feather = RepairDefaults.feather
    var opacity = RepairDefaults.opacity
    var made: Int? = nil

    init(id: UUID = UUID(), points: [MaskPoint], radius: Double, shift: RepairShift? = nil, found: Bool = false,
         mode: RepairMode = .heal, feather: Double = RepairDefaults.feather, opacity: Double = RepairDefaults.opacity, made: Int? = nil) {
        self.id = id; self.points = BrushStroke.pack(points); self.radius = radius; self.shift = shift; self.found = found
        self.mode = mode; self.feather = feather; self.opacity = opacity; self.made = made
    }

    mutating func move(by d: RepairShift, metric: (x: Double, y: Double)) {
        points = BrushStroke.pack(unpacked.map { MaskPoint($0.x + d.dx / metric.x, $0.y + d.dy / metric.y) })
    }
    mutating func place(as other: any RepairMark) { if let o = other as? RepairLine { points = o.points } }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        points = try c.decode(Data.self, forKey: .points)
        radius = try c.decode(Double.self, forKey: .radius)
        shift = try c.decodeIfPresent(RepairShift.self, forKey: .shift)
        found = try c.decodeIfPresent(Bool.self, forKey: .found) ?? false
        // A kind this build does not know refuses the layer, which the shelf then keeps as it was (`ShelfItem`).
        mode = try c.decodeIfPresent(RepairMode.self, forKey: .mode) ?? .heal
        feather = try c.decodeIfPresent(Double.self, forKey: .feather) ?? RepairDefaults.feather
        opacity = try c.decodeIfPresent(Double.self, forKey: .opacity) ?? RepairDefaults.opacity
        made = try c.decodeIfPresent(Int.self, forKey: .made)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(points, forKey: .points)
        try c.encode(radius, forKey: .radius)
        try c.encodeIfPresent(shift, forKey: .shift)
        if found { try c.encode(found, forKey: .found) }
        // Only where they say something: a heal written by the build before clones is the same JSON.
        if mode != .heal { try c.encode(mode, forKey: .mode) }
        if feather != RepairDefaults.feather { try c.encode(feather, forKey: .feather) }
        if opacity != RepairDefaults.opacity { try c.encode(opacity, forKey: .opacity) }
        try c.encodeIfPresent(made, forKey: .made)
    }

    var unpacked: [MaskPoint] { BrushStroke.unpack(points) }
}

/// One kind's last automatic find.
struct RepairFind: Codable, Equatable, Hashable, Sendable {
    enum CodingKeys: String, CodingKey { case sensitivity = "sensitivity", found = "found", capped = "capped", finder = "finder" }
    /// 灵敏度, 0…100, as it was found with.
    var sensitivity: Double
    /// How many it found (before any was deleted by hand).
    var found: Int
    /// Whether the count was cut at the cap.
    var capped = false
    /// The finder's revision (`RepairFinding.revision`): a later finder is a new one, asked for by a new find.
    var finder = 1

    init(sensitivity: Double, found: Int, capped: Bool = false, finder: Int = 1) {
        self.sensitivity = sensitivity; self.found = found; self.capped = capped; self.finder = finder
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sensitivity = try c.decode(Double.self, forKey: .sensitivity)
        found = try c.decodeIfPresent(Int.self, forKey: .found) ?? 0
        capped = try c.decodeIfPresent(Bool.self, forKey: .capped) ?? false
        finder = try c.decodeIfPresent(Int.self, forKey: .finder) ?? 1
    }
}
