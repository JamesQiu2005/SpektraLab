//  RepairDetect.swift — 修复's finder: dust spots and scratches found by classical image analysis on one canonical decode
//  (`RepairFinding`), returned as data — a list of spots and lines in S — that the edit keeps (自动查找 runs once; every
//  tier heals what it found). No model, no learning: morphology and statistics, deterministic.
//
//  **What a defect is here**: a small region of the photograph's luminance (natural log, so a speck is measured in ratios
//  whatever the exposure) that departs from a robust local background by more than its surroundings' own spread.
//
//  - **The background** is the greyscale closing (for dark defects) and opening (for bright ones) by a square of side
//    2·R_max + 1 (R_max: 0.6 % of the long edge, 25 px at 4,096), by the van Herk / Gil-Werman running min and max
//    (separable, three comparisons a pixel a pass). A structure that a square of that side cannot fit inside — a speck,
//    or a line of any length thinner than the square — is removed by it; the top-hats D = closing − L and
//    B = L − opening are what was removed. **Either polarity**: dust on a sensor is dark, dust and hairs on a film scan
//    are bright on a negative's print and dark on a slide's — both are looked for.
//  - **The threshold is the neighbourhood's**: in tiles of 64 px, the median and the MAD of each top-hat there; a pixel is
//    a seed where its top-hat is over median + k · 1.4826 · MAD and over a contrast floor c (ln units), and the region
//    grows from seeds over half of that. 灵敏度 (0…100) sets k from 14 to 4 and c from 0.22 to 0.06 (the default 50: k 9,
//    c 0.14 — 15 % of the light). Texture has a wide spread of top-hats, so it raises its own threshold: what is found
//    on a textured ground has to stand out of that texture.
//  - **Shape**: each region (8-connected, per polarity) by its second moments. Compact (elongation under 3, no larger
//    than R_max): a spot, its radius from its area. Elongated (over 4) and long (24 px and six times its width) and thin
//    (6 px at most): a line, its points the region's centroids along its main axis every 12 px. Anything else — a blob
//    of texture, a window, a leaf — is not a defect. Regions touching the picture's edge are left (their background is
//    not known).
//  - **The cap**: the strongest first (by how far over its threshold), at most `maxSpots` and `maxLines`; the count
//    that was cut is said (`Result.capped`).
//
//  **What it misses, plainly** (measured by `tools/repair_find_selftest.swift`): a spot larger than R_max (a big
//  blurred dust shadow at a small aperture's opposite), a defect whose contrast is under the floor (faint dust at wide
//  apertures), a curled hair (its centroids along one axis cut corners), defects on strong texture. It finds things that
//  are not defects: stars, small specular highlights, a distant bird, dots of a pattern — each found one is drawn on the
//  canvas and is deleted with a click.
//
//  Pure Swift (Foundation): `tools/repair_find_selftest.swift` compiles it.

import Foundation

enum RepairDetect {
    struct Spot: Equatable, Sendable { var x: Double; var y: Double; var radius: Double; var strength: Double; var dark: Bool }
    struct Line: Equatable, Sendable { var points: [(Double, Double)]; var radius: Double; var strength: Double; var dark: Bool
        static func == (a: Line, b: Line) -> Bool { a.radius == b.radius && a.strength == b.strength && a.points.count == b.points.count }
    }
    struct Result: Sendable {
        /// In the image's pixels.
        var spots: [Spot] = []
        var lines: [Line] = []
        /// How many of each kind the cap left out.
        var cappedSpots = 0
        var cappedLines = 0
    }

    static let maxSpots = 400
    static let maxLines = 60
    /// R_max as a share of the long edge.
    static let maxRadiusShare = 0.006
    static let tile = 64

    /// k and c for a sensitivity of 0…100.
    static func thresholds(_ sensitivity: Double) -> (k: Float, floor: Float) {
        let s = Float(min(max(sensitivity, 0), 100) / 100)
        return (9 - 6 * s, 0.22 - 0.16 * s)
    }
    /// The plain ground's bar for a sensitivity: the ring's spread a defect may stand on.
    static func groundBar(_ sensitivity: Double) -> Float {
        let s = Float(min(max(sensitivity, 0), 100) / 100)
        return 0.02 + 0.06 * s
    }

    // MARK: morphology

    /// Running min (`isMax` false) or max over a window of `k` (odd) along rows (`alongRows`) or columns, edge clamped.
    static func runFilter(_ src: [Float], _ w: Int, _ h: Int, k: Int, isMax: Bool, alongRows: Bool) -> [Float] {
        var out = [Float](repeating: 0, count: src.count)
        let r = k / 2
        let n = alongRows ? w : h, lines = alongRows ? h : w
        @inline(__always) func pick(_ a: Float, _ b: Float) -> Float { isMax ? max(a, b) : min(a, b) }
        src.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { o in
                var line = [Float](repeating: 0, count: n + 2 * r)
                var g = [Float](repeating: 0, count: n + 2 * r), hh = [Float](repeating: 0, count: n + 2 * r)
                for l in 0..<lines {
                    @inline(__always) func at(_ i: Int) -> Int { alongRows ? l * w + i : i * w + l }
                    let m = n + 2 * r
                    for i in 0..<m { line[i] = s[at(min(max(i - r, 0), n - 1))] }
                    // van Herk / Gil-Werman: prefix and suffix runs in blocks of k.
                    var i = 0
                    while i < m {
                        let end = min(i + k, m)
                        g[i] = line[i]
                        if i + 1 < end { for j in (i + 1)..<end { g[j] = pick(g[j - 1], line[j]) } }
                        hh[end - 1] = line[end - 1]
                        if end - 2 >= i { for j in stride(from: end - 2, through: i, by: -1) { hh[j] = pick(hh[j + 1], line[j]) } }
                        i = end
                    }
                    for x in 0..<n {
                        let a = x, b = x + 2 * r       // the window [a, b] in the padded line
                        o[at(x)] = pick(hh[a], g[b])
                    }
                }
            }
        }
        return out
    }

    static func erode(_ s: [Float], _ w: Int, _ h: Int, _ k: Int) -> [Float] {
        runFilter(runFilter(s, w, h, k: k, isMax: false, alongRows: true), w, h, k: k, isMax: false, alongRows: false)
    }
    static func dilate(_ s: [Float], _ w: Int, _ h: Int, _ k: Int) -> [Float] {
        runFilter(runFilter(s, w, h, k: k, isMax: true, alongRows: true), w, h, k: k, isMax: true, alongRows: false)
    }

    static func box3(_ s: [Float], _ w: Int, _ h: Int) -> [Float] {
        var out = s
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                var v: Float = 0
                for dy in -1...1 { for dx in -1...1 { v += s[(y + dy) * w + x + dx] } }
                out[y * w + x] = v / 9
            }
        }
        return out
    }

    /// Below this (ln of linear light, about 0.4 % of white) a ring is a shadow: nothing is looked for there.
    static let shadow: Float = log(0.004)

    // MARK: finding

    /// **The finder** on `lum` (ln luminance, `w` × `h`).
    static func find(lum raw: [Float], width w: Int, height h: Int, sensitivity: Double,
                     dust: Bool = true, scratches: Bool = true) -> Result {
        guard w > 32, h > 32, raw.count == w * h else { return Result() }
        // A 3 × 3 mean first: a sensor's noise, in the log's shadows, is single pixels; a speck is not.
        let lum = box3(raw, w, h)
        let rMax = max(3, Int((Double(max(w, h)) * maxRadiusShare).rounded()))
        let k = 2 * rMax + 1
        let closing = erode(dilate(lum, w, h, k), w, h, k)
        let opening = dilate(erode(lum, w, h, k), w, h, k)
        var dark = [Float](repeating: 0, count: w * h), bright = dark
        for i in 0..<(w * h) { dark[i] = max(closing[i] - lum[i], 0); bright[i] = max(lum[i] - opening[i], 0) }
        let (kk, floor) = thresholds(sensitivity)
        let ground = groundBar(sensitivity)
        var result = Result()
        var spots: [Spot] = [], lines: [Line] = []
        for (top, isDark) in [(dark, true), (bright, false)] {
            if dust { spots += blobs(top, lum: lum, w: w, h: h, rMax: rMax, dark: isDark, k: kk, floor: floor, ground: ground) }
        }
        if scratches {
            // Lines: the top-hats of a square of 9 px, which keep only what is thinner than it; regions grown from what
            // is over the floor, kept where long, thin and standing out of their band.
            let kl = 9
            let cl = erode(dilate(lum, w, h, kl), w, h, kl), op = dilate(erode(lum, w, h, kl), w, h, kl)
            var d9 = [Float](repeating: 0, count: w * h), b9 = d9
            for i in 0..<(w * h) { d9[i] = max(cl[i] - lum[i], 0); b9[i] = max(lum[i] - op[i], 0) }
            for (top, isDark) in [(d9, true), (b9, false)] {
                let t = tileThresholds(top, w, h, k: 3, floor: floor)
                for reg in components(top, w, h, threshold: t) {
                    classify(reg, lum: lum, w: w, h: h, rMax: rMax, dark: isDark, k: kk, floor: floor, ground: ground,
                             spots: &spots, lines: &lines, dust: false, scratches: true)
                }
            }
        }
        spots.sort { $0.strength > $1.strength }
        lines.sort { $0.strength > $1.strength }
        result.cappedSpots = max(0, spots.count - maxSpots)
        result.cappedLines = max(0, lines.count - maxLines)
        result.spots = Array(spots.prefix(maxSpots))
        result.lines = Array(lines.prefix(maxLines))
        return result
    }

    /// Per tile, median + k · 1.4826 · MAD of the top-hat, and the floor: a threshold per pixel (bilinear between tiles'
    /// centres would smooth it; the tiles' own value, the larger of a tile's and its four neighbours', keeps a tile edge
    /// from cutting a defect in two).
    static func tileThresholds(_ top: [Float], _ w: Int, _ h: Int, k: Float, floor: Float) -> [Float] {
        let tw = (w + tile - 1) / tile, th = (h + tile - 1) / tile
        var per = [Float](repeating: floor, count: tw * th)
        var sample: [Float] = []
        for ty in 0..<th {
            for tx in 0..<tw {
                sample.removeAll(keepingCapacity: true)
                for y in (ty * tile)..<min(h, (ty + 1) * tile) where y % 2 == 0 {
                    for x in (tx * tile)..<min(w, (tx + 1) * tile) where x % 2 == 0 { sample.append(top[y * w + x]) }
                }
                guard !sample.isEmpty else { continue }
                sample.sort()
                let med = sample[sample.count / 2]
                var dev = sample.map { abs($0 - med) }
                dev.sort()
                let mad = dev[dev.count / 2]
                per[ty * tw + tx] = max(floor, med + k * 1.4826 * mad)
            }
        }
        var smooth = per
        for ty in 0..<th {
            for tx in 0..<tw {
                var v = per[ty * tw + tx]
                if tx > 0 { v = max(v, per[ty * tw + tx - 1]) }
                if tx < tw - 1 { v = max(v, per[ty * tw + tx + 1]) }
                if ty > 0 { v = max(v, per[(ty - 1) * tw + tx]) }
                if ty < th - 1 { v = max(v, per[(ty + 1) * tw + tx]) }
                smooth[ty * tw + tx] = 0.5 * (v + per[ty * tw + tx])
            }
        }
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w { out[y * w + x] = smooth[(y / tile) * tw + x / tile] } }
        return out
    }

    /// A region: its pixels' indices, and its peak over its threshold.
    struct Region { var pixels: [Int]; var strength: Float; var weights: [Float] }

    /// 8-connected regions grown from seeds over `threshold` over pixels over half of it.
    static func components(_ top: [Float], _ w: Int, _ h: Int, threshold: [Float]) -> [Region] {
        var label = [Int32](repeating: 0, count: w * h)
        var out: [Region] = []
        var stack: [Int] = []
        for seed in 0..<(w * h) where label[seed] == 0 && top[seed] > threshold[seed] {
            var reg = Region(pixels: [], strength: 0, weights: [])
            label[seed] = 1
            stack.append(seed)
            while let p = stack.popLast() {
                reg.pixels.append(p)
                reg.weights.append(top[p])
                reg.strength = max(reg.strength, top[p] / threshold[p])
                let x = p % w, y = p / w
                for dy in -1...1 { for dx in -1...1 where dx != 0 || dy != 0 {
                    let nx = x + dx, ny = y + dy
                    guard nx >= 0, ny >= 0, nx < w, ny < h else { continue }
                    let q = ny * w + nx
                    if label[q] == 0 && top[q] > 0.5 * threshold[q] { label[q] = 1; stack.append(q) }
                } }
                if reg.pixels.count > 40_000 { break }
            }
            stack.removeAll(keepingCapacity: true)
            out.append(reg)
        }
        return out
    }

    /// **Spots**: the top-hat's local maxima (over the floor, the largest in 5 × 5) as centres; each one's radius where the
    /// mean of the top-hat on a circle round it falls under half its peak (none within R_max: part of something larger,
    /// not a speck); kept where it stands out of its ring (`standsOut`); a weaker one inside a stronger one's radius left.
    static func blobs(_ top: [Float], lum: [Float], w: Int, h: Int, rMax: Int, dark: Bool, k: Float, floor: Float, ground: Float) -> [Spot] {
        var found: [Spot] = []
        let m = rMax + 3
        guard w > 2 * m, h > 2 * m else { return [] }
        for y in m..<(h - m) {
            for x in m..<(w - m) {
                let v = top[y * w + x]
                guard v > floor else { continue }
                var isMax = true
                outer: for dy in -2...2 { for dx in -2...2 where dx != 0 || dy != 0 {
                    let u = top[(y + dy) * w + x + dx]
                    if u > v || (u == v && (dy < 0 || (dy == 0 && dx < 0))) { isMax = false; break outer }
                } }
                guard isMax else { continue }
                // A large speck's top-hat is a plateau: its highest pixel can be anywhere on it. Its centre is the
                // centroid of what is over half the peak round it.
                var sx = 0.0, sy = 0.0, sw = 0.0
                for dy in -rMax...rMax { for dx in -rMax...rMax {
                    let u = top[(y + dy) * w + x + dx]
                    if u > 0.5 * v { sx += Double(dx) * Double(u); sy += Double(dy) * Double(u); sw += Double(u) }
                } }
                let x = x + Int((sx / max(sw, 1e-9)).rounded()), y = y + Int((sy / max(sw, 1e-9)).rounded())
                guard x >= m, y >= m, x < w - m, y < h - m else { continue }
                // The radial profile.
                var radius = -1.0
                for r in 1...rMax {
                    let n = max(8, Int(2 * Double.pi * Double(r)))
                    var s: Float = 0
                    for a in 0..<n {
                        let t = Double(a) / Double(n) * 2 * Double.pi
                        let px = x + Int((Double(r) * cos(t)).rounded()), py = y + Int((Double(r) * sin(t)).rounded())
                        s += top[py * w + px]
                    }
                    if s / Float(n) < 0.5 * v { radius = Double(r) - 0.5; break }
                }
                guard radius > 0 else { continue }
                // Round: a defocused speck's top-hat is as strong all round it near its edge (two thirds of its radius); a
                // line's runs on along it and falls across it, and a corner's or an edge's end's falls on one side.
                let half = max(1.0, 0.65 * radius)
                var lo: Float = .infinity, hi: Float = 0
                for a in 0..<12 {
                    let t = Double(a) / 12 * 2 * Double.pi
                    let u = top[(y + Int((half * sin(t)).rounded())) * w + x + Int((half * cos(t)).rounded())]
                    lo = min(lo, u); hi = max(hi, u)
                }
                guard hi > 0, lo / hi > 0.45 else { continue }
                // And not a piece of a line: the top-hat over half the peak, within twice the radius, is not elongated.
                var mxx = 0.0, myy = 0.0, mxy = 0.0, mn = 0.0
                let reachR = Int((2 * radius).rounded(.up)) + 1
                for dy in -reachR...reachR { for dx in -reachR...reachR {
                    let px = x + dx, py = y + dy
                    guard px >= 0, py >= 0, px < w, py < h, top[py * w + px] > 0.5 * v else { continue }
                    mxx += Double(dx * dx); myy += Double(dy * dy); mxy += Double(dx * dy); mn += 1
                } }
                if mn > 3 {
                    mxx /= mn; myy /= mn; mxy /= mn
                    let tr = mxx + myy, disc = max(tr * tr / 4 - (mxx * myy - mxy * mxy), 0).squareRoot()
                    guard (tr / 2 + disc) <= 2.5 * max(tr / 2 - disc, 1e-6) else { continue }
                }
                let cx = Double(x) + 0.5, cy = Double(y) + 0.5
                let strength = standsOut(lum: lum, w: w, h: h, box: (x - Int(radius) - 1, y - Int(radius) - 1, x + Int(radius) + 1, y + Int(radius) + 1),
                                         dark: dark, k: k, floor: floor, ground: ground, distance: { hypot($0 - cx, $1 - cy) },
                                         core: max(0.8, 0.6 * radius), ring: (1.6 * radius + 2)...(2.6 * radius + 4))
                guard strength > 1 else { continue }
                found.append(Spot(x: cx, y: cy, radius: 1.5 * radius + 1.5, strength: strength, dark: dark))
            }
        }
        // The strongest first; one inside a stronger one's radius is the same defect.
        found.sort { $0.strength > $1.strength }
        var kept: [Spot] = []
        for s in found where !kept.contains(where: { hypot($0.x - s.x, $0.y - s.y) < max($0.radius, s.radius) }) { kept.append(s) }
        return kept
    }

    /// **A candidate judged against its own surroundings**: the median of its core against the median of the ring
    /// round it (from 2 px past its edge out to twice its size), over the ring's own spread (1.4826 · MAD) times `k`
    /// and over the floor; and the ring must be quieter than the defect is strong. Returns how far over it stands (≤ 1:
    /// not a defect). `inside` is the distance from the shape a pixel is in it, `ring` the band.
    static func standsOut(lum: [Float], w: Int, h: Int, box: (Int, Int, Int, Int), dark: Bool, k: Float, floor: Float, ground: Float,
                          distance: (Double, Double) -> Double, core: Double, ring: ClosedRange<Double>) -> Double {
        var inner: [Float] = [], outer: [Float] = []
        let pad = Int(ring.upperBound.rounded(.up)) + 1
        for y in max(0, box.1 - pad)...min(h - 1, box.3 + pad) {
            for x in max(0, box.0 - pad)...min(w - 1, box.2 + pad) {
                let d = distance(Double(x) + 0.5, Double(y) + 0.5)
                if d <= core { inner.append(lum[y * w + x]) } else if ring.contains(d) { outer.append(lum[y * w + x]) }
            }
        }
        guard inner.count >= 1, outer.count >= 8 else { return 0 }
        func median(_ v: [Float]) -> Float { let s = v.sorted(); return s[s.count / 2] }
        let mi = median(inner), mo = median(outer)
        guard mo > shadow else { return 0 }
        let mad = median(outer.map { abs($0 - mo) })
        let contrast = dark ? mo - mi : mi - mo
        let bar = max(floor, k * 1.4826 * mad)
        // The ring itself even: no more than a fifth of its pixels off its median by half the contrast (a speck by an
        // edge, in a pattern, on a face, is not one on a plain ground).
        let uneven = outer.filter { abs($0 - mo) > 0.5 * contrast }.count
        guard Float(uneven) <= 0.2 * Float(outer.count) else { return 0 }
        // And plain: dust is looked for where it shows — a sky, a wall, a scan's clear base. Its ring's spread under the
        // ground bar (0.08 ln at 灵敏度 100, 0.02 at 0; 0.05 at the default: a texture of ±5 % hides a speck anyway).
        guard 1.4826 * mad <= ground else { return 0 }
        return Double(contrast / bar)
    }

    static func classify(_ r: Region, lum: [Float], w: Int, h: Int, rMax: Int, dark: Bool, k: Float, floor: Float, ground: Float,
                         spots: inout [Spot], lines: inout [Line], dust: Bool, scratches: Bool) {
        let n = Double(r.pixels.count)
        guard n >= 2 else { return }
        var sx = 0.0, sy = 0.0, sw = 0.0
        var minX = w, minY = h, maxX = 0, maxY = 0
        for (p, wt) in zip(r.pixels, r.weights) {
            let x = p % w, y = p / w
            sx += Double(wt) * (Double(x) + 0.5); sy += Double(wt) * (Double(y) + 0.5); sw += Double(wt)
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
        }
        // A region on the picture's edge: its background is not known.
        guard minX > 2, minY > 2, maxX < w - 3, maxY < h - 3 else { return }
        let cx = sx / sw, cy = sy / sw
        var cxx = 0.0, cyy = 0.0, cxy = 0.0
        for p in r.pixels {
            let dx = Double(p % w) + 0.5 - cx, dy = Double(p / w) + 0.5 - cy
            cxx += dx * dx; cyy += dy * dy; cxy += dx * dy
        }
        cxx /= n; cyy /= n; cxy /= n
        let tr = cxx + cyy, det = cxx * cyy - cxy * cxy
        let disc = max(tr * tr / 4 - det, 0).squareRoot()
        let l1 = tr / 2 + disc, l2 = max(tr / 2 - disc, 1e-6)
        let elongation = (l1 / l2).squareRoot()
        let length = 4 * l1.squareRoot()      // a uniform bar of length ℓ has λ₁ = ℓ²/12; 4√λ₁ ≈ 1.15 ℓ
        let width = n / max(length / 1.15, 1)
        let box = (minX, minY, maxX, maxY)
        if elongation < 3, n <= Double.pi * Double(rMax * rMax) {
            guard dust, n >= 3 else { return }
            let radius = (n / Double.pi).squareRoot()
            // Round: the region fills most of the disc of its own size about its centre.
            let reach = r.pixels.map { hypot(Double($0 % w) + 0.5 - cx, Double($0 / w) + 0.5 - cy) }.max() ?? radius
            guard n >= 0.45 * Double.pi * reach * reach || n < 8 else { return }
            let strength = standsOut(lum: lum, w: w, h: h, box: box, dark: dark, k: k, floor: floor, ground: ground,
                                     distance: { hypot($0 - cx, $1 - cy) }, core: max(0.8, 0.6 * radius),
                                     ring: (reach + 2)...(2 * reach + 4))
            guard strength > 1 else { return }
            spots.append(Spot(x: cx, y: cy, radius: 1.5 * radius + 1.5, strength: strength, dark: dark))
            return
        }
        guard scratches, elongation > 4, length >= 24, length >= 6 * width, width <= 6 else { return }
        // Along the main axis: the centroids of the region's pixels in bins of 12 px.
        let ax = l1 - cyy, ay = cxy
        let norm = max((ax * ax + ay * ay).squareRoot(), 1e-9)
        var ux = ax / norm, uy = ay / norm
        if abs(cxy) < 1e-9 { (ux, uy) = cxx >= cyy ? (1, 0) : (0, 1) }
        var bins: [Int: (Double, Double, Double)] = [:]
        for p in r.pixels {
            let x = Double(p % w) + 0.5, y = Double(p / w) + 0.5
            let t = (x - cx) * ux + (y - cy) * uy
            let b = Int((t / 12).rounded(.down))
            let v = bins[b] ?? (0, 0, 0)
            bins[b] = (v.0 + x, v.1 + y, v.2 + 1)
        }
        let points = bins.keys.sorted().compactMap { k -> (Double, Double)? in
            guard let v = bins[k], v.2 > 0 else { return nil }
            return (v.0 / v.2, v.1 / v.2)
        }
        guard points.count >= 2 else { return }
        func toLine(_ x: Double, _ y: Double) -> Double {
            var best = Double.infinity
            for i in 0..<(points.count - 1) {
                let a = points[i], b = points[i + 1], abx = b.0 - a.0, aby = b.1 - a.1, l2 = abx * abx + aby * aby
                let t = l2 > 0 ? min(max(((x - a.0) * abx + (y - a.1) * aby) / l2, 0), 1) : 0
                best = min(best, hypot(x - (a.0 + t * abx), y - (a.1 + t * aby)))
            }
            return best
        }
        let half = max(width, 1) / 2
        // Judged piece by piece along it (each 12 px step its own core and band): a long hair crosses grounds that differ,
        // and on each it must stand out of the band beside it. Kept where at least half its pieces do.
        var passed: [Double] = []
        for i in 0..<(points.count - 1) {
            let a = points[i], b = points[i + 1]
            let seg: (Double, Double) -> Double = { x, y in
                let abx = b.0 - a.0, aby = b.1 - a.1, l2 = abx * abx + aby * aby
                let t = l2 > 0 ? min(max(((x - a.0) * abx + (y - a.1) * aby) / l2, 0), 1) : 0
                return hypot(x - (a.0 + t * abx), y - (a.1 + t * aby))
            }
            let segBox = (Int(min(a.0, b.0)) - 1, Int(min(a.1, b.1)) - 1, Int(max(a.0, b.0)) + 1, Int(max(a.1, b.1)) + 1)
            let s = standsOut(lum: lum, w: w, h: h, box: segBox, dark: dark, k: k, floor: floor, ground: ground, distance: seg,
                              core: max(0.7, half), ring: (half + 2)...(half + 6))
            if s > 1 { passed.append(s) }
        }
        _ = toLine
        guard passed.count * 2 >= points.count - 1, !passed.isEmpty else { return }
        let strength = passed.sorted()[passed.count / 2]
        lines.append(Line(points: points, radius: 1.5 * half + 1.5, strength: strength, dark: dark))
    }
}
