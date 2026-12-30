//  Layer2LUT.swift — the LUT's step of Layer 2 (DESIGN 2.5.0 §7, "What a LUT does to the picture"; the owner's D6).
//
//  **Where it is.** The last step of Layer 2's colour: after the global adjustments (the tone, the colour, the curves,
//  the vignette: `l2Apply`), and on a picture with 成片 layers after the local pass (`l2LocalApply`), which is the same
//  steps with the masked controls' per-pixel amounts — so a masked adjustment moves the colour that reaches the LUT,
//  and the LUT then acts on the whole frame alike, mask or no mask. Then the finished picture's layers (the 成片
//  watermarks, `WatermarkComposite`), then Edit's crop. One step, in one place, in every kernel that applies Layer 2:
//  the page (`spkLayer2`, `spkLayer2Local`), the histogram, the library's copies (`Layer2Copies`, the same kernels),
//  and an export (`spkLayer2Out*`, `Layer2Export`).
//
//  **What it does** (`l2LutApply` in `Layer2Kernel.functions`). Layer 2's values are Display P3 with the sRGB curve.
//  The step decodes them, takes them into the primaries the LUT declares (`LUTEncoding`, chosen at its import, never
//  inferred), encodes them with its curve (sRGB's; BT.1886's 2.4 power for Rec. 709), clamps that to the table's
//  domain, looks it up (trilinear, float, between the table's own entries), adds back what the clamp took, goes back
//  to Display P3, and mixes with the colour it was given by the intensity. A Display P3 LUT is looked up with no
//  conversion. Because the clamp's remainder comes back, **the identity table is the identity for every colour under
//  every encoding** — a saturated P3 green outside sRGB, a value over 1 — which `tools/layer2_lut_selftest.swift`
//  holds at several intensities.
//
//  **What it costs when it does nothing: nothing.** Off, None, 0 %, an asset that is missing, Layer 2 switched off, or
//  an HDR picture: `pass(for:)` is nil, the surface dispatches today's kernels from today's library (`Layer2Kernel`'s
//  header), and nothing more is bound (`Layer2LUT.counts`, which the self-test reads: no variant made, no table
//  bound, for every disabled case).
//
//  **The table on the GPU** (`LUTTableCache`): read from the asset's managed copy (`.spklut`, its hash checked against
//  its id) and uploaded once per asset, kept by its id — the hash of its content, so a buffer is never another
//  table's, and a pass made for one LUT can never draw with another's (the pass resolves its own reference's table
//  when it is encoded; a LUT switched while a pass is out is the next pass's). At most `keep` tables are kept (a 65³
//  table is 3.3 MB, a 33³ 0.4 MB); all of them go on memory pressure and are read again at the next pass that wants
//  them.
//
//  **HDR** (D6). The owner's order is: the gain is the ratio of the two renditions taken *before* the LUT, and the LUT
//  shapes the SDR base. This code cannot hold that order: every HDR gain here is made from the picture it lifts,
//  after Layer 2 — the canvas's from the shown picture (`HDRImage(image:)`, `HDRRendition.prepare`), an export's from
//  the finished file's own picture (`HDRGainMap.exportAttachment(for: image)`), and a slide edited in Layer 2 takes
//  that curve too (`HDRGain.export`). With a LUT in Layer 2 the gain would be of the LUT's output. So **a LUT is not
//  applied to an HDR picture** (`FrameEdit.drawn`): Enable HDR on with the film applied, on a system that makes maps
//  — on every surface, a TIFF's export included, so the file is what the canvas shows. The tool says so.
//
//  Platform-neutral (Metal, Foundation): `tools/layer2_lut_selftest.swift` runs it on this Mac's GPU.

import Foundation
import Metal
import simd

/// Must match `Layer2LutUniforms` in `Layer2Kernel.functions`, field for field: nine float4 then four words (160 bytes).
struct Layer2LUTUniforms: Equatable, Sendable {
    var inR = SIMD4<Float>(1, 0, 0, 0), inG = SIMD4<Float>(0, 1, 0, 0), inB = SIMD4<Float>(0, 0, 1, 0)
    var outR = SIMD4<Float>(1, 0, 0, 0), outG = SIMD4<Float>(0, 1, 0, 0), outB = SIMD4<Float>(0, 0, 1, 0)
    var dmin = SIMD4<Float>(0, 0, 0, 0), dmax = SIMD4<Float>(1, 1, 1, 0), scale = SIMD4<Float>(1, 1, 1, 0)
    var n: UInt32 = 2
    var convert: UInt32 = 0
    var curve: UInt32 = 0
    var intensity: Float = 1
}

enum Layer2LUT {
    // MARK: the conversion

    /// The RGB → XYZ matrix of primaries `r`, `g`, `b` and white `w` (chromaticities).
    static func toXYZ(_ r: SIMD2<Double>, _ g: SIMD2<Double>, _ b: SIMD2<Double>, white w: SIMD2<Double>) -> simd_double3x3 {
        func xyz(_ c: SIMD2<Double>) -> SIMD3<Double> { SIMD3(c.x / c.y, 1, (1 - c.x - c.y) / c.y) }
        let m = simd_double3x3(columns: (xyz(r), xyz(g), xyz(b)))
        let s = m.inverse * xyz(w)
        return simd_double3x3(columns: (m.columns.0 * s.x, m.columns.1 * s.y, m.columns.2 * s.z))
    }
    static let d65 = SIMD2<Double>(0.3127, 0.3290)
    /// Display P3 (DCI-P3 primaries, D65).
    static let p3 = toXYZ([0.680, 0.320], [0.265, 0.690], [0.150, 0.060], white: d65)
    /// sRGB's and Rec. 709's (the same primaries, D65).
    static let rec709 = toXYZ([0.640, 0.330], [0.300, 0.600], [0.150, 0.060], white: d65)

    // DNG SDK colour spaces are defined by rounded D50 matrices, with each row
    // normalized to the same PCS white. The common white cancels in the product.
    private static func pcs(_ x: SIMD3<Double>, _ y: SIMD3<Double>, _ z: SIMD3<Double>) -> simd_double3x3 {
        simd_double3x3(rows: [x / x.sum(), y / y.sum(), z / z.sum()])
    }
    private static let lookP3 = pcs([0.5151, 0.2920, 0.1571], [0.2412, 0.6922, 0.0666], [-0.0010, 0.0419, 0.7843])
    private static let lookAdobe = pcs([0.6097, 0.2053, 0.1492], [0.3111, 0.6257, 0.0632], [0.0195, 0.0609, 0.7446])
    private static let lookPro = pcs([0.7977, 0.1352, 0.0313], [0.2880, 0.7119, 0.0001], [0, 0, 0.8249])
    private static let lookSRGB = pcs([0.4361, 0.3851, 0.1431], [0.2225, 0.7169, 0.0606], [0.0139, 0.0971, 0.7141])

    /// Linear Display P3 → the encoding's linear primaries, and its curve (0 sRGB's, 1 BT.1886's); nil: no conversion.
    static func conversion(_ e: LUTEncoding) -> (into: simd_double3x3, back: simd_double3x3, curve: UInt32)? {
        switch e {
        case .lookAdobe, .lookAdobeExtended: return (lookAdobe.inverse * lookP3, lookP3.inverse * lookAdobe, 2)
        case .lookProPhoto: return (lookPro.inverse * lookP3, lookP3.inverse * lookPro, 3)
        case .lookSRGB, .lookSRGBExtended: return (lookSRGB.inverse * lookP3, lookP3.inverse * lookSRGB, 0)
        case .displayP3: return nil
        case .srgb: return (rec709.inverse * p3, p3.inverse * rec709, 0)
        case .rec709: return (rec709.inverse * p3, p3.inverse * rec709, 1)
        }
    }

    /// The block for `table` declared as `encoding`, at `intensity` (0…1).
    static func uniforms(size: Int, domainMin: SIMD3<Float>, domainMax: SIMD3<Float>, encoding: LUTEncoding,
                         intensity: Double, amount: Float = 1) -> Layer2LUTUniforms {
        var u = Layer2LUTUniforms()
        func rows(_ m: simd_double3x3) -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
            let t = m.transpose
            func row(_ c: SIMD3<Double>) -> SIMD4<Float> { SIMD4<Float>(Float(c.x), Float(c.y), Float(c.z), 0) }
            return (row(t.columns.0), row(t.columns.1), row(t.columns.2))
        }
        if let c = conversion(encoding) {
            u.convert = encoding.isLook ? (encoding == .lookAdobeExtended || encoding == .lookSRGBExtended ? 3 : 2) : 1; u.curve = c.curve
            (u.inR, u.inG, u.inB) = rows(c.into)
            (u.outR, u.outG, u.outB) = rows(c.back)
        }
        u.n = UInt32(size)
        u.dmin = SIMD4<Float>(domainMin, 0); u.dmax = SIMD4<Float>(domainMax, 0)
        let top = Float(size - 1)
        u.scale = SIMD4<Float>(top / (domainMax.x - domainMin.x), top / (domainMax.y - domainMin.y), top / (domainMax.z - domainMin.z), 0)
        u.intensity = Float(min(max(intensity, 0), 1)) * amount
        return u
    }

    // MARK: the step on the CPU (a check's reference)

    // The 2.2 curve in the DNG SDK has a smooth cubic toe, with slope 32 at zero.
    // A pure power curve is visibly different for very dark inputs.
    private static func toe(_ x: Float, _ curve: UInt32) -> Float {
        let width: Float = curve == 2 ? 0.0034800731 : 0.00082118790552
        let height: Float = curve == 2 ? 0.0763027458 : 0.019310851
        let exponent: Float = curve == 2 ? 2.2 : 1.8
        let t = x / width
        return t * ((1 - t) * (1 - t) * 32 * width + t * height * ((3 - 2 * t) + (t - 1) / exponent))
    }

    static func decode(_ v: Float, _ curve: UInt32) -> Float {
        if curve >= 2 {
            if v >= (curve == 2 ? 0.0763027458 : 0.019310851) { return pow(v, curve == 2 ? 2.2 : 1.8) }
            var lo: Float = 0, hi: Float = curve == 2 ? 0.0034800731 : 0.00082118790552
            for _ in 0..<20 {
                let mid = (lo + hi) / 2
                if toe(mid, curve) < v { lo = mid } else { hi = mid }
            }
            return (lo + hi) / 2
        }
        let a = abs(v), s: Float = v < 0 ? -1 : 1
        return s * (curve == 1 ? pow(a, 2.4) : (a <= 0.04045 ? a / 12.92 : pow((a + 0.055) / 1.055, 2.4)))
    }
    static func encode(_ l: Float, _ curve: UInt32) -> Float {
        if curve >= 2 { return l < (curve == 2 ? 0.0034800731 : 0.00082118790552) ? toe(l, curve) : pow(l, 1 / (curve == 2 ? 2.2 : 1.8)) }
        let a = abs(l), s: Float = l < 0 ? -1 : 1
        return s * (curve == 1 ? pow(a, 1 / 2.4) : (a <= 0.0031308 ? a * 12.92 : 1.055 * pow(a, 1 / 2.4) - 0.055))
    }

    /// `l2LutApply` in Swift, statement for statement: what a pixel of Layer 2's values becomes.
    static func apply(_ c0: SIMD3<Float>, table: CubeLUT, _ u: Layer2LUTUniforms) -> SIMD3<Float> {
        let c = SIMD3<Float>(c0.x.isNaN ? 0 : c0.x, c0.y.isNaN ? 0 : c0.y, c0.z.isNaN ? 0 : c0.z)
        func m(_ r: SIMD4<Float>, _ g: SIMD4<Float>, _ b: SIMD4<Float>, _ v: SIMD3<Float>) -> SIMD3<Float> {
            SIMD3(simd_dot(SIMD3(r.x, r.y, r.z), v), simd_dot(SIMD3(g.x, g.y, g.z), v), simd_dot(SIMD3(b.x, b.y, b.z), v))
        }
        if u.convert >= 2 {
            let lin = SIMD3(decode(c.x, 0), decode(c.y, 0), decode(c.z, 0))
            let raw = m(u.inR, u.inG, u.inB, lin)
            let input = simd_clamp(raw, .zero, .one)
            let x = SIMD3(encode(input.x, u.curve), encode(input.y, u.curve), encode(input.z, u.curve))
            let y = table.lookup(x, tetrahedral: true)
            let mixed = simd_clamp(x + (y - x) * u.intensity, .zero, .one)
            var back = SIMD3(decode(mixed.x, u.curve), decode(mixed.y, u.curve), decode(mixed.z, u.curve))
            if u.convert == 3 { back += raw - input }
            let output = simd_clamp(m(u.outR, u.outG, u.outB, back), .zero, .one)
            return SIMD3(encode(output.x, 0), encode(output.y, 0), encode(output.z, 0))
        }
        var e = c
        if u.convert != 0 {
            let lin = SIMD3(decode(c.x, 0), decode(c.y, 0), decode(c.z, 0))
            let t = m(u.inR, u.inG, u.inB, lin)
            e = SIMD3(encode(t.x, u.curve), encode(t.y, u.curve), encode(t.z, u.curve))
        }
        let k = simd_clamp(e, SIMD3(u.dmin.x, u.dmin.y, u.dmin.z), SIMD3(u.dmax.x, u.dmax.y, u.dmax.z))
        var o = table.lookup(k) + (e - k)
        if u.convert != 0 {
            let lin = SIMD3(decode(o.x, u.curve), decode(o.y, u.curve), decode(o.z, u.curve))
            let t = m(u.outR, u.outG, u.outB, lin)
            o = SIMD3(encode(t.x, 0), encode(t.y, 0), encode(t.z, 0))
        }
        return u.intensity >= 1 ? o : c + (o - c) * u.intensity
    }

    // MARK: counts (what the disabled path's cost is measured by)

    struct Counts: Equatable, Sendable {
        /// Passes encoded with a table bound (the LUT's variant dispatched).
        var bound = 0
        /// LUT variants compiled (libraries, per kind and device).
        var variants = 0
        /// Tables read from their managed copy (parsed) and uploaded.
        var reads = 0
        var uploads = 0
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var counted = Counts()
    #if DEBUG
    /// The in-app check's mutant (`--lut-check-break export`): the export draws no LUT, so its arithmetic step must be red.
    nonisolated(unsafe) static var brokenExport = false
    /// `--lut-check-break zoom`: the zoom's detail draws no LUT, as before 2026-11-25 (`FullDetail`).
    nonisolated(unsafe) static var brokenZoom = false
    /// `--lut-check-break import`: an import's LUT chosen for its frame whatever the page shows now, as before 2026-11-25.
    nonisolated(unsafe) static var brokenImportGuard = false
    #endif
    static var counts: Counts { lock.lock(); defer { lock.unlock() }; return counted }
    static func count(_ change: (inout Counts) -> Void) { lock.lock(); change(&counted); lock.unlock() }
}

/// A LUT ready to bind: its table on the GPU and its block.
struct Layer2LUTPass: @unchecked Sendable {
    let id: String
    let table: MTLBuffer
    let uniforms: Layer2LUTUniforms

    /// The LUT `a` draws, or nil where the pass does not run: Layer 2 off, no LUT, off, 0 %, or no such asset (missing,
    /// or its copy damaged) — then the surface dispatches today's kernels and binds nothing more.
    static func resolve(_ a: Adjustments, device: MTLDevice, registry: LUTRegistry = .shared,
                        cache: LUTTableCache = .shared) -> Layer2LUTPass? {
        guard a.enabled, let ref = a.lut, ref.acts, let entry = registry.entry(ref.id),
              let made = cache.table(ref.id, device: device, registry: registry) else { return nil }
        let u = Layer2LUT.uniforms(size: made.size, domainMin: made.domainMin, domainMax: made.domainMax,
                                   encoding: entry.encoding, intensity: ref.intensity / 100, amount: made.amount)
        return Layer2LUTPass(id: ref.id, table: made.buffer, uniforms: u)
    }

    /// The table at `index` and the block at `index + 1` (`L2_LUT_ARGS`).
    func bind(_ e: MTLComputeCommandEncoder, at index: Int) {
        var u = uniforms
        e.setBuffer(table, offset: 0, index: index)
        e.setBytes(&u, length: MemoryLayout<Layer2LUTUniforms>.stride, index: index + 1)
        Layer2LUT.count { $0.bound += 1 }
    }
}

/// The managed LUTs as the passes find them, by id: their declared encoding and their copy on disk. Filled by the
/// library (`LUTLibrary`) whenever its index changes; read from any thread.
final class LUTRegistry: @unchecked Sendable {
    /// The app's: **loading** until the library's first list is set (`set`, from `LUTLibrary.take`), and the one every
    /// reference asks whether its table is there (`LUTReference.availability`, installed here).
    static let shared: LUTRegistry = {
        let r = LUTRegistry(loading: true)
        LUTReference.availability = { [r] in r.availability($0) }
        return r
    }()

    /// `loading`: no list set yet, so a reference to a table it does not hold is not missing but not yet known.
    init(loading: Bool = false) { self.loading = loading }

    struct Entry: Equatable, Sendable {
        var encoding: LUTEncoding
        /// The managed copy (`.spklut`); nil for a table held in memory (a check's).
        var file: URL?
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var memory: [String: CubeLUT] = [:]
    /// Moves with every change: what a surface's key and a cache's misses are measured against.
    private(set) var revision = 0

    /// Until the library's list is first set (the app's at launch): nothing it does not hold is missing yet.
    private var loading: Bool

    /// The library's whole list, as it now is (its in-memory tables kept). The first one ends `loading`.
    func set(_ next: [String: Entry]) {
        lock.lock()
        let kept = entries.filter { memory[$0.key] != nil }
        entries = next.merging(kept) { a, _ in a }
        loading = false
        revision += 1
        lock.unlock()
        LUTTableCache.shared.forgetMisses()
    }

    var isLoading: Bool { lock.lock(); defer { lock.unlock() }; return loading }

    /// Whether `id`'s table is there: held, missing, or not known yet (the list not read).
    func availability(_ id: String) -> LUTAvailability {
        lock.lock(); defer { lock.unlock() }
        if entries[id] != nil { return .present }
        #if DEBUG
        if Self.brokenLoading { return .missing }
        #endif
        return loading ? .loading : .missing
    }

    #if DEBUG
    /// A check's: the registry as it is at a launch, before the library's list is read (`MacLUTCheck` L8).
    func beginLoading() {
        lock.lock(); loading = true; entries = entries.filter { memory[$0.key] != nil }; revision += 1; lock.unlock()
    }
    /// `tools/lut_check.sh --self-test`'s `loading`: no third state, every table not held is missing (before 2026-11-25).
    nonisolated(unsafe) static var brokenLoading = false
    #endif

    /// A table held in memory under its own id (a check's, a driver's): returns the id.
    @discardableResult
    func register(_ table: CubeLUT, encoding: LUTEncoding) -> String {
        let id = table.id
        lock.lock(); memory[id] = table; entries[id] = Entry(encoding: encoding, file: nil); revision += 1; lock.unlock()
        LUTTableCache.shared.forgetMisses()
        return id
    }

    func remove(_ id: String) {
        lock.lock(); entries[id] = nil; memory[id] = nil; revision += 1; lock.unlock()
    }

    func entry(_ id: String) -> Entry? { lock.lock(); defer { lock.unlock() }; return entries[id] }

    /// The table of `id`: from memory, or read from its copy with its hash checked (nil: missing or damaged).
    func table(_ id: String) -> CubeLUT? {
        lock.lock(); let m = memory[id], e = entries[id]; lock.unlock()
        if let m { return m }
        guard let url = e?.file, let data = CubeLUT.copyBytes(at: url) else { return nil }
        Layer2LUT.count { $0.reads += 1 }
        return CubeLUT.read(data, expecting: id)
    }

    /// The word a surface's key carries for `ref`: the asset's encoding, or that it is missing (a copy made while it
    /// was missing is made again when it comes back), or — before the list is read — that it is not known yet, which a
    /// surface that keeps things by their key must not act on (`Layer2Copies` waits: at a launch every copy with a LUT
    /// read as missing, was swept, and was made again).
    func word(_ ref: LUTReference?) -> String? {
        guard let ref, ref.acts else { return nil }
        guard let e = entry(ref.id) else { return availability(ref.id) == .loading ? "lut \(ref.id) loading" : "lut \(ref.id) missing" }
        return "lut \(ref.id) \(e.encoding.rawValue) \(Int((ref.intensity * 100).rounded()))"
    }

    /// Whether `ref`'s table is not known yet: a surface keeping things by their key waits.
    func pending(_ ref: LUTReference?) -> Bool {
        guard let ref, ref.acts else { return false }
        return availability(ref.id) == .loading
    }
}

/// The tables on the GPU, one upload an asset, kept by id (its content's hash).
final class LUTTableCache: @unchecked Sendable {
    static let shared = LUTTableCache()

    struct Table: @unchecked Sendable {
        let buffer: MTLBuffer
        let size: Int
        let domainMin: SIMD3<Float>
        let domainMax: SIMD3<Float>
        let amount: Float
    }

    /// Tables kept at once: a few in use and the ones just switched between (64 MB at most, of 65³ tables).
    static let keep = 16
    private let lock = NSLock()
    private var tables: [String: (table: Table, device: ObjectIdentifier, used: UInt64)] = [:]
    private var misses: Set<String> = []
    private var tick: UInt64 = 0
    private var pressure: DispatchSourceMemoryPressure?

    init() {
        // Memory pressure: every table goes, and is read again by the next pass that wants it.
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in self?.drop() }
        source.resume()
        pressure = source
    }

    /// `id`'s table on `device`: kept, or read and uploaded now (once). Nil when its asset is missing or damaged.
    func table(_ id: String, device: MTLDevice, registry: LUTRegistry = .shared) -> Table? {
        let dev = ObjectIdentifier(device)
        lock.lock()
        tick += 1
        if let kept = tables[id], kept.device == dev {
            tables[id]?.used = tick
            lock.unlock()
            return kept.table
        }
        if misses.contains(id) { lock.unlock(); return nil }
        lock.unlock()
        guard let lut = registry.table(id) else {
            lock.lock(); misses.insert(id); lock.unlock()
            return nil
        }
        guard let buffer = lut.values.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }) else {
            return nil
        }
        Layer2LUT.count { $0.uploads += 1 }
        let made = Table(buffer: buffer, size: lut.size, domainMin: lut.domainMin, domainMax: lut.domainMax, amount: lut.amount)
        lock.lock()
        tables[id] = (made, dev, tick)
        while tables.count > Self.keep, let oldest = tables.min(by: { $0.value.used < $1.value.used })?.key { tables[oldest] = nil }
        lock.unlock()
        return made
    }

    /// The bytes held on the GPU, and how many tables.
    var held: (tables: Int, bytes: Int) {
        lock.lock(); defer { lock.unlock() }
        return (tables.count, tables.values.reduce(0) { $0 + $1.table.buffer.length })
    }

    /// Everything goes (memory pressure, a check's fresh start).
    func drop() { lock.lock(); tables.removeAll(); misses.removeAll(); lock.unlock() }

    /// The library changed: an asset missing until now may be there.
    func forgetMisses() { lock.lock(); misses.removeAll(); lock.unlock() }
}
