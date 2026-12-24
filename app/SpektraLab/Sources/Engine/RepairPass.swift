//  RepairPass.swift — 修复's healing and cloning: a photograph's dust spots and scratches healed in the source **before the film**,
//  on the scene-linear frame the engine is handed (`EngineHost.decode`, before the 底片 marks and every 场景 layer) and on
//  Apple's decode with the film off (`DigitalDecode`), by this same code. So the film's grain and halation develop over
//  the healed pixels and a repair never shows as a smooth patch on the print. No engine change: the engine is handed a
//  healed frame.
//
//  **The healing** (Pérez, Gangnet & Blake 2003, "Poisson Image Editing", SIGGRAPH; implemented from the paper):
//  each repair's hole Ω is filled from a nearby patch of the same photograph — the repair's `shift`, chosen once when it
//  was made (`chooseShift`) — blended by solving Laplace's equation for the difference along Ω's edge: f = g + h,
//  Δh = 0 in Ω, h = f* − g on ∂Ω (g the patch, f* the picture). Where no patch was found (`shift` nil, or the patch
//  falls outside the frame this decode is given) the hole is the membrane alone: Δf = 0, f = f* on ∂Ω. The solve is
//  successive over-relaxation from a first guess interpolated along the four axes, until no pixel moves by 5e-4 in the
//  encoding below (0.05 % of its light) in a sweep.
//
//  - **In a log encoding**, e = ln(max(v, 0) + 1e-4) per channel, back to linear after: a dark speck on a bright sky,
//    or a bright one in a shadow, is blended in ratios, so the edge does not ring and nothing goes negative.
//  - **The edge is soft by a pixel**: coverage α = clamp(R + ½ − d, 0, 1) at a pixel's distance d from the shape, the
//    output α·healed + (1 − α)·picture; Ω is where α > 0, and ∂Ω the pixels beside it.
//  - **Only pixels inside the picture's cut** take part (`Ask.inside`, the cut in S, a convex quad): a pixel outside it
//    is neither healed nor read, at every tier — a preview decode is the whole photograph and an export's is the cut,
//    so reading past the cut would heal a preview differently. A patch that would read outside is not used: the hole is
//    then the membrane alone, and so at every tier.
//  - **Whether a patch is used is decided in S** (`donorFits`), never by this decode's pixels: until 2026-12-22 it was
//    asked of each pixel, and a patch within a preview's pixel of the cut was refused there and used by the export. A
//    pixel's half that then falls past the edge reads the edge (`Map.held`). The canvas asks the same function
//    where a donor may be dragged, so what it accepts is what is developed.
//  - **Equivalent across tiers**: the geometry is S's (normalised points, metric radii, the stored shift), each mapped
//    to this decode's pixels (`frameToSource`), so a 2,048 px preview and a 45 MP export heal the same places from the
//    same patches; `tools/repair_heal_selftest.swift` heals at two sizes and compares after resampling. The shift is
//    laid in S at each pixel where the handed frame is a perspective of it (`Map.donor`), one offset where it is affine.
//
//  **Cloning** (仿制, `Repair.mode`, 2026-12-22): the donor's pixels as they are — no blend, no encoding, linear light
//  through the same bilinear sample — laid through `coverage`: full inside, falling over `feather` of the radius to
//  nothing at the shape's edge, times `opacity`. A clone whose donor does not fit the cut (the picture cropped
//  since) copies nothing, at every tier: a copy with no donor is nothing, and the canvas says so. A clone's shift is kept to whole
//  pixels of S (`snapped`), so at full size with no straighten the copy is the donor's own values, not a resampling.
//
//  **What a repair reads: the frame as repaired so far**, in the order the repairs were made (`RepairRules.inOrder`: what
//  was found first, then those by hand by their number, layer by layer). So a clone whose donor lies on dust already
//  healed copies the healed pixels, and one whose donor is healed *later* copies the dust. A repair's own writes are
//  never its reads: its donor is read whole before a pixel is written, so a donor may overlap its own hole.
//
//  **Choosing the patch** (`chooseShift`, once, on one canonical decode — `RepairFinding` — and kept in the edit): a
//  bounded exhaustive search, not PatchMatch. Shifts on a grid of half the repair's radius, out to eight radii, each
//  scored by the ring round the hole: the mean squared difference, in the encoding, between the ring and the same ring
//  moved by the shift, its mean difference taken out (Poisson's blend carries that), plus a small pull to the nearest.
//  A shift whose moved hole or ring would touch any repair's hole, or leave the image, is not a candidate. None left:
//  nil, the membrane.
//
//  Pure Swift (Foundation, CoreGraphics' points, simd): no Metal, so `tools/repair_heal_selftest.swift` compiles it.

import CoreGraphics
import Foundation
import simd

enum RepairPass {
    /// The encoding's floor: e = ln(max(v, 0) + floor).
    static let floor: Float = 1e-4
    /// Where the solve stops: no pixel moved by more than this in a sweep (ln units: 0.05 % of its light).
    static let tolerance: Float = 5e-4

    /// One repair as the pass heals it.
    struct Repair: Sendable, Equatable {
        enum Shape: Sendable, Equatable {
            case spot(MaskPoint)
            case line([MaskPoint])
        }
        var shape: Shape
        /// Metric (units of S's long edge).
        var radius: Double
        var shift: RepairShift?
        var mode: RepairMode = .heal
        /// A clone's: the share of the radius its edge falls over, and its opacity.
        var feather = RepairDefaults.feather
        var opacity = RepairDefaults.opacity

        init(_ s: RepairSpot) { self.init(shape: .spot(s.centre), of: s) }
        init(_ l: RepairLine) { self.init(shape: .line(l.unpacked), of: l) }
        init(_ m: any RepairMark) {
            if let s = m as? RepairSpot { self.init(s) } else if let l = m as? RepairLine { self.init(l) }
            else { self.init(shape: .line([]), of: m) }
        }
        private init(shape: Shape, of m: any RepairMark) {
            self.init(shape: shape, radius: m.radius, shift: m.shift)
            mode = m.mode; feather = m.feather; opacity = m.opacity
        }
        init(shape: Shape, radius: Double, shift: RepairShift? = nil) { self.shape = shape; self.radius = radius; self.shift = shift }

        /// The shape's points in S.
        var points: [MaskPoint] { switch shape { case .spot(let c): [c]; case .line(let p): p } }
    }

    /// What a job heals, captured at submit (`EngineHost.Request.repair`).
    struct Ask: Sendable, Equatable {
        var repairs: [Repair]
        /// `RepairRules.word`: what the stamp and the source word carry.
        var key: String
        /// S's size, pixels (the photograph's, upright).
        var source: PixelSize
        /// The handed frame (normalised) → S (normalised): `MaskFrame.engineNode` through the engine, `finished` with the
        /// film off.
        var frameToSource: MaskMatrix
        /// The picture's cut in S (normalised), a convex quad; nil: the whole of S.
        var inside: [MaskPoint]?

        static func == (a: Ask, b: Ask) -> Bool {
            a.key == b.key && a.frameToSource.key == b.frameToSource.key && a.inside == b.inside && a.source == b.source
        }

        /// What it adds to a job's source word: the repairs, and where the frame lies in S (a cut moved is other pixels
        /// healed only where the frame is the cut's).
        var sourceWord: String { "|rp " + key + ";" + frameToSource.key }
    }

    /// An edit's ask, or nil where nothing heals.
    static func ask(_ edit: FrameEdit, isComposite: Bool, source: PixelSize, frameToSource: MaskMatrix,
                    inside: [MaskPoint]?) -> Ask? {
        let layers = RepairRules.acting(edit, isComposite: isComposite)
        guard !layers.isEmpty, source.width > 0, source.height > 0 else { return nil }
        let repairs = layers.flatMap { RepairRules.inOrder($0).map { Repair($0) } }
        return Ask(repairs: repairs, key: RepairRules.word(edit, isComposite: isComposite), source: source,
                   frameToSource: frameToSource, inside: inside)
    }

    /// The picture's cut in S as a quad: the corners of the picture geometry's output taken back into S
    /// (`MaskFrame.finished`'s first part). Nil where the picture is the whole of S.
    static func inside(picture: Geometry, source: PixelSize) -> [MaskPoint]? {
        guard !picture.isIdentity else { return nil }
        let m = MaskFrame.finished(picture: picture, source: CGSize(width: source.width, height: source.height))
        let corners = [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0, y: 1)].map(m.apply)
        return corners.map { MaskPoint(Double($0.x), Double($0.y)) }
    }

    // MARK: a donor's place

    /// The cut's edges in metric S, each a point on it and its inward unit normal; the photograph's own edges where the
    /// picture is the whole of it.
    static func edges(source: PixelSize, inside: [MaskPoint]?) -> [(at: SIMD2<Double>, normal: SIMD2<Double>)] {
        let l = Double(max(source.width, source.height, 1)), ax = Double(source.width) / l, ay = Double(source.height) / l
        let q = (inside.flatMap { $0.count >= 3 ? $0 : nil } ?? [MaskPoint(0, 0), MaskPoint(1, 0), MaskPoint(1, 1), MaskPoint(0, 1)])
            .map { SIMD2($0.x * ax, $0.y * ay) }
        var area = 0.0
        for i in q.indices { let a = q[i], b = q[(i + 1) % q.count]; area += a.x * b.y - b.x * a.y }
        let sign = area >= 0 ? 1.0 : -1.0
        return q.indices.compactMap { i in
            let a = q[i], e = q[(i + 1) % q.count] - a, len = simd_length(e)
            return len > 0 ? (a, SIMD2(-e.y, e.x) * sign / len) : nil
        }
    }

    /// **Whether a repair's donor may be read**: the part of its shape that is inside the cut, moved by `shift`, is still
    /// inside the cut. In S (metric), edge by edge, so the answer is one for every tier and for the canvas. A repair
    /// across the cut's edge may take a donor along that edge, never over it.
    static func donorFits(_ r: Repair, shift: RepairShift, source: PixelSize, inside: [MaskPoint]?) -> Bool {
        let l = Double(max(source.width, source.height, 1)), ax = Double(source.width) / l, ay = Double(source.height) / l
        let d = SIMD2(shift.dx, shift.dy), points = r.points.map { SIMD2($0.x * ax, $0.y * ay) }
        guard !points.isEmpty, d.x.isFinite, d.y.isFinite else { return false }
        return edges(source: source, inside: inside).allSatisfy { e in
            let nearest = points.reduce(Double.infinity) { min($0, simd_dot($1 - e.at, e.normal)) } - r.radius
            return max(nearest, 0) + simd_dot(d, e.normal) >= -1e-9
        }
    }

    /// A shift at whole pixels of S: a clone's, so that at full size it copies pixels and resamples none.
    static func snapped(_ s: RepairShift, source: PixelSize) -> RepairShift {
        let l = Double(max(source.width, source.height, 1))
        return RepairShift((s.dx * l).rounded() / l, (s.dy * l).rounded() / l)
    }

    /// Where a donor is put when no patch matched: beside the repair, two and a half of its radii away, in the first of
    /// eight directions that fits the cut, else further off. Nil where none fits.
    static func besideShift(_ r: Repair, source: PixelSize, inside: [MaskPoint]?) -> RepairShift? {
        for reach in [2.5, 4, 6, 10, 16, 25, 40] {
            for k in [0, 4, 2, 6, 1, 3, 5, 7] {
                let a = Double(k) * .pi / 4
                let s = snapped(RepairShift(reach * r.radius * cos(a), reach * r.radius * sin(a)), source: source)
                if donorFits(r, shift: s, source: source, inside: inside) { return s }
            }
        }
        return nil
    }

    /// A clone's coverage at `d` pixels from its shape of radius `R` pixels: 1 inside, 0 past the edge, the fall between
    /// a smooth step `feather`·R wide, inwards, and never narrower than a pixel. The canvas's preview draws the same.
    @inline(__always) static func coverage(_ d: Double, radius R: Double, feather: Double) -> Double {
        let t = min(max((R + 0.5 - d) / (min(max(feather, 0), 1) * R + 1), 0), 1)
        return t * t * (3 - 2 * t)
    }

    // MARK: the mapping

    /// S (normalised) → a frame's pixels, and metric → pixels there.
    struct Map {
        let toFrame: MaskMatrix
        let toSource: MaskMatrix
        /// The handed frame is S by an affine map: a shift is then one offset in pixels everywhere.
        let affine: Bool
        let width: Double, height: Double
        /// S normalised per metric unit, on each axis: L/W and L/H.
        let mx: Double, my: Double
        /// The cut in the frame's pixels, a convex quad, and its orientation's sign; nil: the frame.
        let quad: [SIMD2<Double>]?
        let sign: Double

        init(_ ask: Ask, width: Int, height: Int) {
            self.init(frameToSource: ask.frameToSource, source: ask.source, inside: ask.inside, width: width, height: height)
        }

        init(frameToSource: MaskMatrix, source: PixelSize, inside: [MaskPoint]?, width: Int, height: Int) {
            toFrame = frameToSource.inverted
            toSource = frameToSource
            let m = frameToSource.m
            affine = abs(m[6]) < 1e-12 && abs(m[7]) < 1e-12
            self.width = Double(width); self.height = Double(height)
            let l = Double(max(source.width, source.height))
            mx = l / Double(max(source.width, 1)); my = l / Double(max(source.height, 1))
            var q: [SIMD2<Double>]?
            let inverse = frameToSource.inverted
            if let inside, inside.count >= 3 {
                q = inside.map { p in
                    let f = inverse.apply(CGPoint(x: p.x, y: p.y))
                    return SIMD2(Double(f.x) * Double(width), Double(f.y) * Double(height))
                }
            }
            quad = q
            var area = 0.0
            if let q { for i in q.indices { let a = q[i], b = q[(i + 1) % q.count]; area += a.x * b.y - b.x * a.y } }
            sign = area >= 0 ? 1 : -1
        }

        /// A point of S in the frame's pixels.
        func px(_ p: MaskPoint) -> SIMD2<Double> {
            let f = toFrame.apply(CGPoint(x: p.x, y: p.y))
            return SIMD2(Double(f.x) * width, Double(f.y) * height)
        }

        /// A metric radius at `p` in the frame's pixels: the mean of its two axes' lengths there.
        func radius(_ r: Double, at p: MaskPoint) -> Double {
            let o = px(p)
            let ax = px(MaskPoint(p.x + r * mx, p.y)) - o, ay = px(MaskPoint(p.x, p.y + r * my)) - o
            return (simd_length(ax) + simd_length(ay)) / 2
        }

        /// A metric shift at `p` in the frame's pixels.
        func shift(_ s: RepairShift, at p: MaskPoint) -> SIMD2<Double> {
            px(MaskPoint(p.x + s.dx * mx, p.y + s.dy * my)) - px(p)
        }

        /// Where the pixel position `p` reads its donor, `s` away in S: `p + constant` where the frame is affine to S
        /// (`constant`, `shift(_:at:)` once), through S itself where it is a perspective of it.
        @inline(__always) func donor(_ p: SIMD2<Double>, _ s: RepairShift, constant: SIMD2<Double>) -> SIMD2<Double> {
            if affine { return p + constant }
            let q = toSource.apply(CGPoint(x: p.x / width, y: p.y / height))
            return px(MaskPoint(Double(q.x) + s.dx * mx, Double(q.y) + s.dy * my))
        }

        /// `p` held half a pixel inside the cut and the frame: a donor that fits (`donorFits`) reads past the edge by a
        /// pixel's half at most (its shape's soft pixel, ∂Ω), and reads the edge there.
        @inline(__always) func held(_ p: SIMD2<Double>) -> SIMD2<Double> {
            var p = p
            if let q = quad {
                for i in q.indices {
                    let a = q[i], e = q[(i + 1) % q.count] - a, len = simd_length(e)
                    guard len > 0 else { continue }
                    let n = SIMD2(-e.y, e.x) * sign / len, s = simd_dot(p - a, n)
                    if s < 0.5 { p += n * (0.5 - s) }
                }
            }
            return SIMD2(min(max(p.x, 0.5), width - 0.5), min(max(p.y, 0.5), height - 0.5))
        }

        /// Pixels per metric unit at `p`, each axis (for a shift found in pixels, back into S).
        func toMetric(_ d: SIMD2<Double>, at p: MaskPoint) -> RepairShift {
            // Invert the local linear map of metric → pixels.
            let o = px(p)
            let ax = px(MaskPoint(p.x + mx * 1e-3, p.y)) - o, ay = px(MaskPoint(p.x, p.y + my * 1e-3)) - o
            let det = ax.x * ay.y - ay.x * ax.y
            guard abs(det) > 1e-18 else { return RepairShift(0, 0) }
            let a = (d.x * ay.y - ay.x * d.y) / det, b = (ax.x * d.y - d.x * ax.y) / det
            return RepairShift(a * 1e-3, b * 1e-3)
        }

        /// Whether a pixel position (its centre) is inside the cut and `margin` inside the frame.
        @inline(__always) func valid(_ x: Double, _ y: Double, margin: Double = 0) -> Bool {
            guard x >= margin, y >= margin, x <= width - margin, y <= height - margin else { return false }
            guard let q = quad else { return true }
            for i in q.indices {
                let a = q[i], b = q[(i + 1) % q.count]
                if sign * ((b.x - a.x) * (y - a.y) - (b.y - a.y) * (x - a.x)) < -1e-9 { return false }
            }
            return true
        }
    }

    // MARK: the shape in pixels

    /// A repair's shape in a frame's pixels.
    struct Placed {
        var points: [SIMD2<Double>]
        var radius: Double
        var isSpot: Bool

        /// The distance from `p` to the shape's centre line.
        @inline(__always) func distance(_ p: SIMD2<Double>) -> Double {
            if points.count == 1 { return simd_length(p - points[0]) }
            var best = Double.infinity
            for i in 0..<(points.count - 1) {
                let a = points[i], b = points[i + 1], ab = b - a
                let len2 = simd_length_squared(ab)
                let t = len2 > 0 ? min(max(simd_dot(p - a, ab) / len2, 0), 1) : 0
                best = min(best, simd_length(p - (a + t * ab)))
            }
            return best
        }

        var box: (min: SIMD2<Double>, max: SIMD2<Double>) {
            var lo = points[0], hi = points[0]
            for p in points { lo = simd_min(lo, p); hi = simd_max(hi, p) }
            return (lo - radius, hi + radius)
        }
    }

    static func placed(_ r: Repair, _ map: Map) -> Placed {
        switch r.shape {
        case .spot(let c):
            return Placed(points: [map.px(c)], radius: map.radius(r.radius, at: c), isSpot: true)
        case .line(let pts):
            let first = pts.first ?? MaskPoint(0, 0)
            var points = pts.map(map.px)
            if points.isEmpty { points = [map.px(first)] }
            return Placed(points: points, radius: map.radius(r.radius, at: first), isSpot: false)
        }
    }

    static func anchor(_ r: Repair) -> MaskPoint {
        switch r.shape {
        case .spot(let c): c
        case .line(let pts): pts.first ?? MaskPoint(0, 0)
        }
    }

    // MARK: the pass

    /// What a pass did, for the log and the self-test.
    struct Stats: Sendable, Equatable {
        var healed = 0
        /// Clones laid, and clones whose donor the cut refused (nothing copied).
        var cloned = 0
        var refused = 0
        var fromPatch = 0
        var membrane = 0
        var pixels = 0
        var iterations = 0
        /// How many waves the repairs were healed in (`heal`).
        var waves = 0
    }

    /// **The pass**: every repair of `ask` healed in `pixels` — float, `channels` (3 or 4) a pixel, `width` a row,
    /// scene-linear — in order, in place. A fourth channel is left as it is.
    ///
    /// **In waves, each wave's repairs at once**: a repair reads its box and its patch's and writes only its hole, so
    /// repairs whose boxes meet neither's writes are independent; a wave is the longest run, in order, of such repairs,
    /// and the next starts at the first that meets one. The result is the order's, to the bit — no repair reads what one
    /// before it in another wave has not yet written.
    @discardableResult
    static func heal(_ ask: Ask, into pixels: UnsafeMutablePointer<Float>, width: Int, height: Int, channels: Int) -> Stats {
        var stats = Stats()
        guard width > 0, height > 0, channels >= 3, !ask.repairs.isEmpty else { return stats }
        let map = Map(ask, width: width, height: height)
        // Each repair's write box (its hole) and read box (the hole and ∂Ω, and the patch's), in pixels.
        let boxes: [(write: CGRect, read: CGRect)] = ask.repairs.map { r in
            let s = placed(r, map)
            let (lo, hi) = s.box
            let w = CGRect(x: lo.x - 3, y: lo.y - 3, width: hi.x - lo.x + 6, height: hi.y - lo.y + 6)
            var read = w
            if let sh = r.shift {
                let d = map.shift(sh, at: anchor(r))
                // The donor's box: the write box's corners taken to their donors.
                let c = [SIMD2(Double(w.minX), Double(w.minY)), SIMD2(Double(w.maxX), Double(w.minY)),
                         SIMD2(Double(w.maxX), Double(w.maxY)), SIMD2(Double(w.minX), Double(w.maxY))]
                    .map { map.donor($0, sh, constant: d) }
                let lo = c.reduce(c[0], simd_min), hi = c.reduce(c[0], simd_max)
                read = read.union(CGRect(x: lo.x, y: lo.y, width: hi.x - lo.x, height: hi.y - lo.y).insetBy(dx: -1, dy: -1))
            }
            return (w, read)
        }
        var waves: [[Int]] = []
        var current: [Int] = []
        for i in ask.repairs.indices {
            let meets = current.contains { j in
                boxes[i].read.intersects(boxes[j].write) || boxes[j].read.intersects(boxes[i].write)
            }
            if meets { waves.append(current); current = [] }
            current.append(i)
        }
        if !current.isEmpty { waves.append(current) }
        let lock = NSLock()
        nonisolated(unsafe) let px = pixels
        for wave in waves {
            DispatchQueue.concurrentPerform(iterations: wave.count) { k in
                var own = Stats()
                let r = ask.repairs[wave[k]]
                if r.mode == .clone { clone(r, ask, map: map, pixels: px, width: width, height: height, channels: channels, stats: &own) }
                else { heal(r, ask, map: map, pixels: px, width: width, height: height, channels: channels, stats: &own) }
                lock.lock()
                stats.healed += own.healed; stats.cloned += own.cloned; stats.refused += own.refused; stats.fromPatch += own.fromPatch; stats.membrane += own.membrane
                stats.pixels += own.pixels; stats.iterations += own.iterations
                lock.unlock()
            }
        }
        stats.waves = waves.count
        return stats
    }

    @inline(__always) static func enc(_ v: Float) -> Float { log(max(v, 0) + floor) }
    @inline(__always) static func dec(_ e: Float) -> Float { max(exp(e) - floor, 0) }

    /// The picture at a pixel position (its centre at +0.5), bilinear, encoded; edge clamped.
    @inline(__always) static func sampleEncoded(_ px: UnsafePointer<Float>, _ w: Int, _ h: Int, _ ch: Int, _ x: Double, _ y: Double) -> SIMD3<Float> {
        let v = sample(px, w, h, ch, x, y)
        return SIMD3(enc(v.x), enc(v.y), enc(v.z))
    }

    /// The same as it is, in linear light.
    @inline(__always) static func sample(_ px: UnsafePointer<Float>, _ w: Int, _ h: Int, _ ch: Int, _ x: Double, _ y: Double) -> SIMD3<Float> {
        let fx = x - 0.5, fy = y - 0.5
        let x0 = Int(fx.rounded(.down)), y0 = Int(fy.rounded(.down))
        let tx = Float(fx - Double(x0)), ty = Float(fy - Double(y0))
        @inline(__always) func at(_ i: Int, _ j: Int) -> SIMD3<Float> {
            let ii = min(max(i, 0), w - 1), jj = min(max(j, 0), h - 1)
            let p = px + (jj * w + ii) * ch
            return SIMD3(p[0], p[1], p[2])
        }
        let top = at(x0, y0) * (1 - tx) + at(x0 + 1, y0) * tx
        let bottom = at(x0, y0 + 1) * (1 - tx) + at(x0 + 1, y0 + 1) * tx
        return top * (1 - ty) + bottom * ty
    }

    /// 仿制: the donor's pixels through `coverage`, read whole before any is written.
    private static func clone(_ r: Repair, _ ask: Ask, map: Map, pixels: UnsafeMutablePointer<Float>, width: Int, height: Int,
                              channels: Int, stats: inout Stats) {
        guard let s = r.shift, r.opacity > 0 else { return }
        guard donorFits(r, shift: s, source: ask.source, inside: ask.inside) else { stats.refused += 1; return }
        let shape = placed(r, map)
        guard shape.radius > 0.05 else { return }
        let (lo, hi) = shape.box
        let x0 = max(0, Int((lo.x - 1).rounded(.down))), y0 = max(0, Int((lo.y - 1).rounded(.down)))
        let x1 = min(width, Int((hi.x + 1).rounded(.up)) + 1), y1 = min(height, Int((hi.y + 1).rounded(.up)) + 1)
        guard x1 > x0, y1 > y0 else { return }
        let d = map.shift(s, at: anchor(r)), src = UnsafePointer(pixels)
        var out: [(at: Int, a: Float, v: SIMD3<Float>)] = []
        for y in y0..<y1 {
            for x in x0..<x1 {
                let p = SIMD2(Double(x) + 0.5, Double(y) + 0.5)
                let a = Float(coverage(shape.distance(p), radius: shape.radius, feather: r.feather) * min(max(r.opacity, 0), 1))
                guard a > 0, map.valid(p.x, p.y) else { continue }
                let q = map.held(map.donor(p, s, constant: d))
                out.append(((y * width + x) * channels, a, sample(src, width, height, channels, q.x, q.y)))
            }
        }
        for o in out {
            let p = pixels + o.at
            p[0] = o.a * o.v.x + (1 - o.a) * p[0]
            p[1] = o.a * o.v.y + (1 - o.a) * p[1]
            p[2] = o.a * o.v.z + (1 - o.a) * p[2]
        }
        stats.cloned += 1
        stats.pixels += out.count
    }

    private static func heal(_ r: Repair, _ ask: Ask, map: Map, pixels: UnsafeMutablePointer<Float>, width: Int, height: Int, channels: Int,
                             stats: inout Stats) {
        let shape = placed(r, map)
        guard shape.radius > 0.05 else { return }
        let R = shape.radius
        let (lo, hi) = shape.box
        let x0 = max(0, Int((lo.x - 2).rounded(.down))), y0 = max(0, Int((lo.y - 2).rounded(.down)))
        let x1 = min(width, Int((hi.x + 2).rounded(.up)) + 1), y1 = min(height, Int((hi.y + 2).rounded(.up)) + 1)
        guard x1 > x0, y1 > y0 else { return }
        let bw = x1 - x0, bh = y1 - y0
        // 0 outside the problem, 1 in Ω, 2 on ∂Ω.
        var state = [UInt8](repeating: 0, count: bw * bh)
        var alpha = [Float](repeating: 0, count: bw * bh)
        var validCell = [Bool](repeating: false, count: bw * bh)
        var any = false
        for j in 0..<bh {
            for i in 0..<bw {
                let cx = Double(x0 + i) + 0.5, cy = Double(y0 + j) + 0.5
                guard map.valid(cx, cy) else { continue }
                validCell[j * bw + i] = true
                let a = Float(min(max(R + 0.5 - shape.distance(SIMD2(cx, cy)), 0), 1))
                if a > 0 { state[j * bw + i] = 1; alpha[j * bw + i] = a; any = true }
            }
        }
        guard any else { return }
        var boundary: [Int] = []
        for j in 0..<bh {
            for i in 0..<bw where state[j * bw + i] == 0 && validCell[j * bw + i] {
                let n = (i > 0 && state[j * bw + i - 1] == 1) || (i < bw - 1 && state[j * bw + i + 1] == 1)
                    || (j > 0 && state[(j - 1) * bw + i] == 1) || (j < bh - 1 && state[(j + 1) * bw + i] == 1)
                if n { state[j * bw + i] = 2; boundary.append(j * bw + i) }
            }
        }
        guard !boundary.isEmpty else { return }
        let src = UnsafePointer(pixels)
        // The patch: used only where it is inside the cut, decided in S (`donorFits`).
        let patch = r.shift.flatMap { donorFits(r, shift: $0, source: ask.source, inside: ask.inside) ? $0 : nil }
        let shiftPx: SIMD2<Double>? = patch.map { map.shift($0, at: anchor(r)) }
        // g on Ω ∪ ∂Ω (zero without a patch), the boundary's h.
        var g = [SIMD3<Float>](repeating: .zero, count: bw * bh)
        var h = [SIMD3<Float>](repeating: .zero, count: bw * bh)
        for k in 0..<(bw * bh) where state[k] != 0 {
            let i = k % bw, j = k / bw
            let cx = Double(x0 + i) + 0.5, cy = Double(y0 + j) + 0.5
            if let d = shiftPx, let patch {
                let q = map.held(map.donor(SIMD2(cx, cy), patch, constant: d))
                g[k] = sampleEncoded(src, width, height, channels, q.x, q.y)
            }
            if state[k] == 2 {
                let p = src + ((y0 + j) * width + x0 + i) * channels
                h[k] = SIMD3(enc(p[0]), enc(p[1]), enc(p[2])) - g[k]
            }
        }
        // The first guess: along the four axes to ∂Ω, weighted by the inverse distance.
        var mean = SIMD3<Float>.zero
        for k in boundary { mean += h[k] }
        mean /= Float(boundary.count)
        var domain: [Int] = []
        for k in 0..<(bw * bh) where state[k] == 1 {
            domain.append(k)
            let i = k % bw, j = k / bw
            var sum = SIMD3<Float>.zero, wsum: Float = 0
            for (di, dj) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                var ii = i + di, jj = j + dj, steps: Float = 1
                while ii >= 0, jj >= 0, ii < bw, jj < bh {
                    let s = state[jj * bw + ii]
                    if s == 2 { sum += h[jj * bw + ii] / steps; wsum += 1 / steps; break }
                    if s == 0 { break }
                    ii += di; jj += dj; steps += 1
                }
            }
            h[k] = wsum > 0 ? sum / wsum : mean
        }
        // Successive over-relaxation; a neighbour outside the problem is left out (no flux through the cut's edge).
        let width2 = 2 * R + 2
        let omega = Float(2 / (1 + sin(Double.pi / (width2 + 1))))
        let maxIterations = min(4 * Int(width2.rounded(.up)) + 64, 4000)
        var iterations = 0
        while iterations < maxIterations {
            var change: Float = 0
            for k in domain {
                let i = k % bw, j = k / bw
                var sum = SIMD3<Float>.zero, n: Float = 0
                if i > 0, state[k - 1] != 0 { sum += h[k - 1]; n += 1 }
                if i < bw - 1, state[k + 1] != 0 { sum += h[k + 1]; n += 1 }
                if j > 0, state[k - bw] != 0 { sum += h[k - bw]; n += 1 }
                if j < bh - 1, state[k + bw] != 0 { sum += h[k + bw]; n += 1 }
                guard n > 0 else { continue }
                let next = h[k] + omega * (sum / n - h[k])
                change = max(change, simd_reduce_max(simd_abs(next - h[k])))
                h[k] = next
            }
            iterations += 1
            if change < tolerance { break }
        }
        // f = g + h, back to linear, mixed by the coverage.
        for k in domain {
            let i = k % bw, j = k / bw
            let p = pixels + ((y0 + j) * width + x0 + i) * channels
            let f = g[k] + h[k]
            let a = alpha[k]
            p[0] = a * dec(f.x) + (1 - a) * p[0]
            p[1] = a * dec(f.y) + (1 - a) * p[1]
            p[2] = a * dec(f.z) + (1 - a) * p[2]
        }
        stats.healed += 1
        if shiftPx != nil { stats.fromPatch += 1 } else { stats.membrane += 1 }
        stats.pixels += domain.count
        stats.iterations += iterations
    }

    // MARK: choosing the patch

    /// The ring's width beyond the hole, in pixels, for a hole of radius `r`.
    static func ringWidth(_ r: Double) -> Double { max(2, 0.6 * r) }

    /// **A repair's patch**, found in `image` (S itself at some size, or any frame with its map): the best shift by the
    /// ring's match, or nil where none is a candidate. `occupied` marks, per pixel of the image, any repair's hole
    /// (`occupancy`): a patch never reads one.
    static func chooseShift(_ r: Repair, map: Map, image: UnsafePointer<Float>, width: Int, height: Int, channels: Int,
                            occupied: [Bool]) -> RepairShift? {
        let shape = placed(r, map)
        let R = max(shape.radius, 0.5)
        let ring = ringWidth(R)
        // The ring's samples: round a spot at three radii; along a line, both sides, at two offsets.
        var samples: [SIMD2<Double>] = []
        if shape.isSpot {
            let c = shape.points[0]
            for radius in [R + 1, R + 1 + ring / 2, R + 1 + ring] {
                let n = max(12, min(48, Int((2 * Double.pi * radius / 2).rounded())))
                for a in 0..<n {
                    let t = Double(a) / Double(n) * 2 * Double.pi
                    samples.append(c + radius * SIMD2(cos(t), sin(t)))
                }
            }
        } else {
            let step = max(1.5, R)
            for s in 0..<(shape.points.count - 1) {
                let a = shape.points[s], b = shape.points[s + 1], ab = b - a
                let len = simd_length(ab)
                guard len > 0 else { continue }
                let n = SIMD2(-ab.y, ab.x) / len
                var t = 0.0
                while t <= len {
                    let p = a + ab * (t / len)
                    for off in [R + 1, R + 1 + ring] { samples.append(p + n * off); samples.append(p - n * off) }
                    t += step
                }
            }
            if samples.count > 600 {
                let k = Double(samples.count) / 600
                samples = (0..<600).map { samples[Int(Double($0) * k)] }
            }
        }
        // The hole's own samples, to keep a moved hole off any repair: its centre line and its edge.
        var hole: [SIMD2<Double>] = shape.points
        if shape.isSpot {
            let c = shape.points[0]
            for a in 0..<16 { let t = Double(a) / 16 * 2 * Double.pi; hole.append(c + R * SIMD2(cos(t), sin(t))) }
        } else if shape.points.count > 1 {
            for s in 0..<(shape.points.count - 1) {
                let a = shape.points[s], b = shape.points[s + 1], ab = b - a, len = simd_length(ab)
                guard len > 0 else { continue }
                let n = SIMD2(-ab.y, ab.x) / len
                var t = 0.0
                while t <= len { let p = a + ab * (t / len); hole += [p, p + n * R, p - n * R]; t += max(1, R / 2) }
            }
        }
        let inside = samples.filter { map.valid($0.x, $0.y, margin: 1) }
        guard inside.count >= max(6, samples.count / 2) else { return nil }
        let target = inside.map { sampleEncoded(image, width, height, channels, $0.x, $0.y) }
        func free(_ p: SIMD2<Double>) -> Bool {
            guard map.valid(p.x, p.y, margin: 1) else { return false }
            let i = Int(p.x), j = Int(p.y)
            guard i >= 0, j >= 0, i < width, j < height else { return false }
            return !occupied[j * width + i]
        }
        let step = max(1, (R / 2).rounded())
        let reach = max(8 * R, 12)
        let near = 2 * R + ring + 1
        var best: (score: Double, d: SIMD2<Double>)?
        var dy = -reach
        while dy <= reach {
            var dx = -reach
            while dx <= reach {
                let d = SIMD2(dx, dy)
                let len = simd_length(d)
                defer { dx += step }
                guard len <= reach, len >= (shape.isSpot ? near : R + ring + 1) else { continue }
                // The moved hole and ring on clean pixels only.
                guard hole.allSatisfy({ free($0 + d) }), inside.allSatisfy({ free($0 + d) }) else { continue }
                var diff = [SIMD3<Float>](); diff.reserveCapacity(inside.count)
                var m = SIMD3<Float>.zero
                for (q, t) in zip(inside, target) {
                    let e = sampleEncoded(image, width, height, channels, q.x + d.x, q.y + d.y) - t
                    diff.append(e); m += e
                }
                m /= Float(inside.count)
                var ss: Float = 0
                for e in diff { let x = e - m; ss += simd_dot(x, x) }
                let score = Double(ss) / Double(inside.count * 3) + 0.002 * (len / reach) * (len / reach)
                if best == nil || score < best!.score { best = (score, d) }
            }
            dy += step
        }
        guard let best else { return nil }
        return map.toMetric(best.d, at: anchor(r))
    }

    /// Every repair's hole (its ring's inner edge, a pixel beyond the hole) marked on an image of `width` × `height`.
    static func occupancy(_ repairs: [Repair], map: Map, width: Int, height: Int) -> [Bool] {
        var out = [Bool](repeating: false, count: width * height)
        for r in repairs {
            let s = placed(r, map)
            let (lo, hi) = s.box
            let x0 = max(0, Int(lo.x - 2)), y0 = max(0, Int(lo.y - 2))
            let x1 = min(width, Int(hi.x + 3)), y1 = min(height, Int(hi.y + 3))
            guard x1 > x0, y1 > y0 else { continue }
            for j in y0..<y1 {
                for i in x0..<x1 where s.distance(SIMD2(Double(i) + 0.5, Double(j) + 0.5)) <= s.radius + 1 { out[j * width + i] = true }
            }
        }
        return out
    }
}
