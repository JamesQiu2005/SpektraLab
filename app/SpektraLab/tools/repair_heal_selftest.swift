// repair_heal_selftest.swift -- 修复's healing (`Engine/RepairPass.swift`) on real frames with defects laid on them:
// what is left of each defect against the clean frame, the same repairs at two sizes, the cut's edge, and the cost.
//
//     python3 tools/gate.py selftest --only repair_heal_selftest     # the checks, then their own check
//     <built binary> --cost                                          # 200 spots on a 45 MP frame, timed (run it alone)
//
//   - the frames are the repository's own (`SampleSources/scene_raw_srgb.jpg`, `SampleSources/thumbs/t1-t8.jpg`),
//     decoded to linear sRGB in float, enlarged twice where a test wants a larger "full" decode;
//   - **defects of either polarity**: dark dust (a soft disc, 20-70 % of the light), bright specks (+1 to +2 stops), thin
//     dark and bright lines (hairs, scratches), laid in S on the full frame; the preview is the defective full frame made
//     smaller, as a preview decode is the same file decoded smaller;
//   - **residual**: in each hole, the RMS (in ln units) of healed − clean against defective − clean; the mean bias;
//   - **texture kept**: a spot healed from a patch keeps the local spread of the clean picture (a membrane would not);
//   - **two tiers**: the full frame healed and made smaller against the preview healed, inside the holes;
//   - **the cut**: no pixel outside the picture's cut is changed, nor read (a patch that would read outside is refused);
//   - **outside the holes nothing moves**, to the bit.
import CoreGraphics
import Foundation
import ImageIO
import simd

struct Checker {
    var passed = 0
    var failed = 0
    var quiet = false
    mutating func expect(_ ok: Bool, _ what: @autoclosure () -> String) {
        if ok { passed += 1 } else {
            failed += 1
            if !quiet { print("  FAILED: \(what())") }
        }
    }
}

struct Picture {
    var w: Int, h: Int
    var px: [Float]   // RGBA, linear sRGB
}

func load(_ path: String, scale: Int = 1) -> Picture? {
    guard let s = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(s, 0, nil) else { return nil }
    let w = img.width * scale, h = img.height * scale
    var px = [Float](repeating: 0, count: w * h * 4)
    let space = CGColorSpace(name: CGColorSpace.linearSRGB)!
    let ok = px.withUnsafeMutableBytes { raw -> Bool in
        guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 32, bytesPerRow: w * 16, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
                                    | CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    return ok ? Picture(w: w, h: h, px: px) : nil
}

/// Box-averaged down by a whole factor.
func smaller(_ p: Picture, by k: Int) -> Picture {
    let w = p.w / k, h = p.h / k
    var out = [Float](repeating: 0, count: w * h * 4)
    for y in 0..<h { for x in 0..<w { for c in 0..<4 {
        var s: Float = 0
        for j in 0..<k { for i in 0..<k { s += p.px[((y * k + j) * p.w + x * k + i) * 4 + c] } }
        out[(y * w + x) * 4 + c] = s / Float(k * k)
    } } }
    return Picture(w: w, h: h, px: out)
}

/// A defect laid in S on a picture of S: a soft disc or a soft line, its light multiplied by `gain`.
struct Defect {
    var repair: RepairPass.Repair
    var gain: Float
    /// The repair's radius is the defect's own times this (the margin a finder or a hand gives it).
    static let margin = 1.6
}

func lay(_ d: Defect, on p: inout Picture, source: PixelSize) {
    let map = RepairPass.Map(frameToSource: .identity, source: source, inside: nil, width: p.w, height: p.h)
    let s = RepairPass.placed(d.repair, map)
    let core = s.radius / Defect.margin
    let (lo, hi) = s.box
    for y in max(0, Int(lo.y))..<min(p.h, Int(hi.y) + 2) {
        for x in max(0, Int(lo.x))..<min(p.w, Int(hi.x) + 2) {
            let dist = s.distance(SIMD2(Double(x) + 0.5, Double(y) + 0.5))
            let t = Float(min(max((core + 0.5 - dist), 0), 1))
            guard t > 0 else { continue }
            let g = 1 + (d.gain - 1) * t
            for c in 0..<3 { p.px[(y * p.w + x) * 4 + c] *= g }
        }
    }
}

func ln(_ v: Float) -> Float { log(max(v, 0) + RepairPass.floor) }

/// The RMS (ln) of a − b over the pixels within each defect's own radius, and the mean of a − b there.
func residual(_ a: Picture, _ b: Picture, _ defects: [Defect], source: PixelSize) -> (rms: Double, bias: Double) {
    let map = RepairPass.Map(frameToSource: .identity, source: source, inside: nil, width: a.w, height: a.h)
    var ss = 0.0, sum = 0.0, n = 0.0
    for d in defects {
        let s = RepairPass.placed(d.repair, map)
        let (lo, hi) = s.box
        for y in max(0, Int(lo.y))..<min(a.h, Int(hi.y) + 1) {
            for x in max(0, Int(lo.x))..<min(a.w, Int(hi.x) + 1) where s.distance(SIMD2(Double(x) + 0.5, Double(y) + 0.5)) <= s.radius / Defect.margin {
                for c in 0..<3 {
                    let e = Double(ln(a.px[(y * a.w + x) * 4 + c]) - ln(b.px[(y * b.w + x) * 4 + c]))
                    ss += e * e; sum += e; n += 1
                }
            }
        }
    }
    return n == 0 ? (0, 0) : ((ss / n).squareRoot(), sum / n)
}

/// What a defect leaves that one sees: per defect, the mean of a − b over its own radius (ln), as an RMS over the defects.
func visible(_ a: Picture, _ b: Picture, _ defects: [Defect], source: PixelSize) -> Double {
    let map = RepairPass.Map(frameToSource: .identity, source: source, inside: nil, width: a.w, height: a.h)
    var ss = 0.0, k = 0.0
    for d in defects {
        let s = RepairPass.placed(d.repair, map)
        let (lo, hi) = s.box
        var sum = SIMD3<Double>.zero, n = 0.0
        for y in max(0, Int(lo.y))..<min(a.h, Int(hi.y) + 1) {
            for x in max(0, Int(lo.x))..<min(a.w, Int(hi.x) + 1) where s.distance(SIMD2(Double(x) + 0.5, Double(y) + 0.5)) <= s.radius / Defect.margin {
                let i = (y * a.w + x) * 4
                sum += SIMD3((0..<3).map { Double(ln(a.px[i + $0]) - ln(b.px[i + $0])) })
                n += 1
            }
        }
        guard n > 0 else { continue }
        let m = sum / n
        ss += simd_dot(m, m) / 3; k += 1
    }
    return k == 0 ? 0 : (ss / k).squareRoot()
}

/// Each defect judged against its own surroundings: what its mean is left at (|ln| of luminance), and the spread of the clean
/// picture's ring round it (std of ln luminance, R to 2R). Smooth surroundings (spread < 0.05): the largest left; textured:
/// the mean of left / spread — a heal of texture is a plausible texture, so it is held to the texture's own variation.
func judged(_ healed: Picture, _ clean: Picture, _ defects: [Defect], source: PixelSize) -> (smooth: Double, smoothCount: Int, textured: Double, texturedCount: Int) {
    let map = RepairPass.Map(frameToSource: .identity, source: source, inside: nil, width: clean.w, height: clean.h)
    func lum(_ p: Picture, _ i: Int) -> Double { Double(ln(0.2126 * p.px[i] + 0.7152 * p.px[i + 1] + 0.0722 * p.px[i + 2])) }
    var smoothWorst = 0.0, smoothN = 0, ratio = 0.0, texN = 0
    for d in defects {
        let s = RepairPass.placed(d.repair, map)
        let (lo, hi) = s.box
        var ring: [Double] = [], diff = 0.0, n = 0.0
        for y in max(0, Int(lo.y - s.radius))..<min(clean.h, Int(hi.y + s.radius) + 1) {
            for x in max(0, Int(lo.x - s.radius))..<min(clean.w, Int(hi.x + s.radius) + 1) {
                let dist = s.distance(SIMD2(Double(x) + 0.5, Double(y) + 0.5)), i = (y * clean.w + x) * 4
                if dist <= s.radius / Defect.margin { diff += lum(healed, i) - lum(clean, i); n += 1 }
                else if dist > s.radius + 1, dist <= 2 * s.radius + 1 { ring.append(lum(clean, i)) }
            }
        }
        guard n > 0, ring.count > 4 else { continue }
        let m = ring.reduce(0, +) / Double(ring.count)
        let sd = (ring.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(ring.count)).squareRoot()
        let left = abs(diff / n)
        if sd < 0.05 { smoothWorst = max(smoothWorst, left); smoothN += 1 } else { ratio += left / sd; texN += 1 }
    }
    return (smoothWorst, smoothN, texN == 0 ? 0 : ratio / Double(texN), texN)
}

/// The spread (std of ln luminance) within each spot's core, averaged over the spots.
func spread(_ p: Picture, _ defects: [Defect], source: PixelSize) -> Double {
    let map = RepairPass.Map(frameToSource: .identity, source: source, inside: nil, width: p.w, height: p.h)
    var total = 0.0, k = 0.0
    for d in defects {
        guard case .spot = d.repair.shape else { continue }
        let s = RepairPass.placed(d.repair, map)
        var v: [Double] = []
        let (lo, hi) = s.box
        for y in max(0, Int(lo.y))..<min(p.h, Int(hi.y) + 1) {
            for x in max(0, Int(lo.x))..<min(p.w, Int(hi.x) + 1) where s.distance(SIMD2(Double(x) + 0.5, Double(y) + 0.5)) <= s.radius / Defect.margin {
                let i = (y * p.w + x) * 4
                v.append(Double(ln(0.2126 * p.px[i] + 0.7152 * p.px[i + 1] + 0.0722 * p.px[i + 2])))
            }
        }
        guard v.count > 4 else { continue }
        let m = v.reduce(0, +) / Double(v.count)
        total += (v.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(v.count)).squareRoot(); k += 1
    }
    return k == 0 ? 0 : total / k
}

/// A spread of defects over S, seeded: dark dust, bright specks, dark and bright lines.
func defects(count: Int, seed: UInt64, radius: ClosedRange<Double>) -> [Defect] {
    var state = seed
    func rnd() -> Double { state = state &* 6364136223846793005 &+ 1442695040888963407; return Double(state >> 11) / Double(1 << 53) }
    var out: [Defect] = []
    for i in 0..<count {
        let r = (radius.lowerBound + rnd() * (radius.upperBound - radius.lowerBound)) * Defect.margin
        let c = MaskPoint(0.08 + 0.84 * rnd(), 0.08 + 0.84 * rnd())
        let bright = i % 4 == 1
        let gain = Float(bright ? 2 + 2 * rnd() : 0.3 + 0.4 * rnd())
        if i % 5 == 4 {
            let a = rnd() * Double.pi, len = 0.04 + 0.06 * rnd()
            let pts = (0...4).map { k -> MaskPoint in
                let t = Double(k) / 4
                return MaskPoint(c.x + cos(a) * len * t + 0.004 * sin(t * 6), c.y + sin(a) * len * t)
            }
            out.append(Defect(repair: .init(shape: .line(pts), radius: r * 0.4), gain: gain))
        } else {
            out.append(Defect(repair: .init(shape: .spot(c), radius: r), gain: gain))
        }
    }
    return out
}

/// The repairs with their patches chosen on `canonical` (S at its size), as the app chooses them once.
func chosen(_ ds: [Defect], canonical: Picture, source: PixelSize) -> [RepairPass.Repair] {
    let map = RepairPass.Map(frameToSource: .identity, source: source, inside: nil, width: canonical.w, height: canonical.h)
    let occupied = RepairPass.occupancy(ds.map(\.repair), map: map, width: canonical.w, height: canonical.h)
    return canonical.px.withUnsafeBufferPointer { buf in
        ds.map { d in
            var r = d.repair
            r.shift = RepairPass.chooseShift(r, map: map, image: buf.baseAddress!, width: canonical.w, height: canonical.h, channels: 4,
                                             occupied: occupied)
            return r
        }
    }
}

func healed(_ p: Picture, _ repairs: [RepairPass.Repair], source: PixelSize, inside: [MaskPoint]? = nil,
            frameToSource: MaskMatrix = .identity) -> (Picture, RepairPass.Stats) {
    var out = p
    let ask = RepairPass.Ask(repairs: repairs, key: "test", source: source, frameToSource: frameToSource, inside: inside)
    let stats = out.px.withUnsafeMutableBufferPointer { RepairPass.heal(ask, into: $0.baseAddress!, width: p.w, height: p.h, channels: 4) }
    return (out, stats)
}

/// The broken rules: each a way the pass could be called wrongly that some check must catch.
struct Rules {
    var name = "the app's"
    /// What the full-size heal is given as the cut.
    var cut: ([MaskPoint]?) -> [MaskPoint]? = { $0 }
    /// The repairs a heal is given (a broken rule drops their patches).
    var repairs: ([RepairPass.Repair]) -> [RepairPass.Repair] = { $0 }
    /// The radius the preview is healed with against the full frame's (a broken rule keeps a radius in pixels, so it
    /// halves at half the size).
    var previewRadius = 1.0
    /// The radius the heal is given against the defect's (a broken rule heals without the margin).
    var radiusScale = 1.0

    static var broken: [Rules] {
        var a = Rules(name: "the cut is not handed to the pass")
        a.cut = { _ in nil }
        var b = Rules(name: "every repair healed by the membrane (no patch)")
        b.repairs = { $0.map { var r = $0; r.shift = nil; return r } }
        var c = Rules(name: "the preview heals a radius kept in pixels, not in S")
        c.previewRadius = 0.5
        var d = Rules(name: "repairs healed without their margin")
        d.radiusScale = 1 / Defect.margin * 0.8
        return [a, b, c, d]
    }
}

func checks(_ c: inout Checker, _ r: Rules, quiet: Bool) {
    let here = CommandLine.arguments.count > 1 && !CommandLine.arguments[1].hasPrefix("--") ? CommandLine.arguments[1] : "."
    guard let scene = load(here + "/SampleSources/scene_raw_srgb.jpg", scale: 2) else { c.expect(false, "the sample frame loads"); return }
    let source = PixelSize(width: scene.w, height: scene.h)
    // 1. Residual and texture on the scene, 40 defects of 3-9 px at the full size.
    let ds = defects(count: 40, seed: 7, radius: (3.0 / Double(scene.h))...(9.0 / Double(scene.h)))
    var dirty = scene
    for d in ds { lay(d, on: &dirty, source: source) }
    var repairs = r.repairs(chosen(ds, canonical: dirty, source: source))
    repairs = repairs.map { var x = $0; x.radius *= r.radiusScale; return x }
    let (fixed, stats) = healed(dirty, repairs, source: source)
    let before = residual(dirty, scene, ds, source: source), after = residual(fixed, scene, ds, source: source)
    let seenBefore = visible(dirty, scene, ds, source: source), seenAfter = visible(fixed, scene, ds, source: source)
    // The membrane alone, for comparison: what a fill from the edge leaves.
    let (flat, _) = healed(dirty, repairs.map { var x = $0; x.shift = nil; return x }, source: source)
    let flatAfter = residual(flat, scene, ds, source: source)
    if !quiet {
        print(String(format: "  scene %dx%d, 40 defects (either polarity, 3-9 px): per-pixel residual %.3f -> %.3f ln (the membrane alone %.3f); "
                     + "each defect's mean %.3f -> %.3f ln; bias %+.3f; %d from a patch, %d membrane",
                     scene.w, scene.h, before.rms, after.rms, flatAfter.rms, seenBefore, seenAfter, after.bias, stats.fromPatch, stats.membrane))
    }
    c.expect(stats.healed == ds.count, "every repair heals (\(stats.healed) of \(ds.count))")
    // A heal is a plausible picture, not the lost pixels: per pixel what is left is the texture's own difference, so the
    // bar is on what one sees — each defect's mean — and the per pixel residual is held to half the defect's.
    c.expect(seenAfter < 0.3 * seenBefore, "each defect's mean is mostly gone: \(seenAfter) of \(seenBefore)")
    c.expect(after.rms < 0.55 * before.rms, "per pixel, what is left is under 55 % of the defects: \(after.rms) of \(before.rms)")
    let j = judged(fixed, scene, ds, source: source), jDirty = judged(dirty, scene, ds, source: source)
    if !quiet {
        print(String(format: "  against their surroundings: %d on smooth ground, the worst left %.3f ln (was %.3f); %d on texture, left %.2f of the texture's spread (was %.2f)",
                     j.smoothCount, j.smooth, jDirty.smooth, j.texturedCount, j.textured, jDirty.textured))
    }
    c.expect(j.smooth < 0.04, "on smooth ground nothing is left to see (under 0.04 ln): \(j.smooth)")
    c.expect(j.textured < 1.0, "on texture what is left is within the texture's own spread: \(j.textured)")
    c.expect(abs(after.bias) < 0.06, "no bias left in the holes: \(after.bias)")
    c.expect(stats.fromPatch >= ds.count * 3 / 4, "most repairs heal from a patch: \(stats.fromPatch) of \(ds.count)")
    let sClean = spread(scene, ds, source: source), sFixed = spread(fixed, ds, source: source)
    if !quiet { print(String(format: "  the spots' spread: clean %.3f, healed %.3f", sClean, sFixed)) }
    c.expect(sFixed > 0.5 * sClean, "a spot healed from a patch keeps the picture's spread: \(sFixed) of \(sClean)")
    // Nothing outside the holes moves.
    let map = RepairPass.Map(frameToSource: .identity, source: source, inside: nil, width: scene.w, height: scene.h)
    let placed = repairs.map { RepairPass.placed($0, map) }
    var moved = 0
    for y in stride(from: 0, to: scene.h, by: 1) {
        for x in 0..<scene.w {
            let p = SIMD2(Double(x) + 0.5, Double(y) + 0.5)
            guard !placed.contains(where: { $0.distance(p) < $0.radius + 0.5 }) else { continue }
            if fixed.px[(y * scene.w + x) * 4] != dirty.px[(y * scene.w + x) * 4] { moved += 1 }
        }
    }
    c.expect(moved == 0, "outside the holes nothing moves: \(moved) pixels did")

    // 2. Two tiers: the full frame and the preview (it made smaller by 2), the same repairs; the full healed made smaller.
    let preview = smaller(dirty, by: 2)
    let (fixedPreview, _) = healed(preview, repairs.map { var x = $0; x.radius *= r.previewRadius; return x }, source: source)
    let fixedFullSmall = smaller(fixed, by: 2)
    let previewDs = ds   // in S: the same defects
    let tiers = residual(fixedFullSmall, fixedPreview, previewDs, source: PixelSize(width: preview.w, height: preview.h))
    let cleanSmall = smaller(scene, by: 2)
    let previewLeft = visible(fixedPreview, cleanSmall, previewDs, source: PixelSize(width: preview.w, height: preview.h))
    let previewBefore = residual(preview, cleanSmall, previewDs, source: PixelSize(width: preview.w, height: preview.h))
    let previewSeen = visible(preview, cleanSmall, previewDs, source: PixelSize(width: preview.w, height: preview.h))
    if !quiet {
        print(String(format: "  two tiers: full healed then halved vs preview healed: %.3f ln RMS in the holes (the defects were %.3f); the preview's defects' mean %.3f -> %.3f",
                     tiers.rms, previewBefore.rms, previewSeen, previewLeft))
    }
    c.expect(tiers.rms < 0.3 * previewBefore.rms, "the two tiers heal alike: \(tiers.rms) against defects of \(previewBefore.rms)")
    c.expect(previewLeft < 0.3 * previewSeen, "the preview heals too: \(previewLeft) of \(previewSeen)")

    // 3. The cut: a spot on the cut's edge heals inside it and changes nothing outside; a patch that would read outside is refused.
    let cut = [MaskPoint(0.2, 0.2), MaskPoint(0.8, 0.2), MaskPoint(0.8, 0.8), MaskPoint(0.2, 0.8)]
    var edge = RepairPass.Repair(shape: .spot(MaskPoint(0.2, 0.5)), radius: 8.0 / Double(scene.h))
    edge.shift = RepairShift(-0.02, 0)   // reads left, outside the cut: refused
    var inner = RepairPass.Repair(shape: .spot(MaskPoint(0.5, 0.5)), radius: 8.0 / Double(scene.h))
    inner.shift = RepairShift(0.01, 0)
    let (cutHealed, cutStats) = healed(dirty, [edge, inner], source: source, inside: r.cut(cut))
    let quad = RepairPass.Map(frameToSource: .identity, source: source, inside: cut, width: scene.w, height: scene.h)
    var outside = 0
    for y in 0..<scene.h { for x in 0..<scene.w where !quad.valid(Double(x) + 0.5, Double(y) + 0.5) {
        if cutHealed.px[(y * scene.w + x) * 4] != dirty.px[(y * scene.w + x) * 4] { outside += 1 }
    } }
    c.expect(outside == 0, "no pixel outside the cut is changed: \(outside) were")
    c.expect(cutStats.membrane == 1 && cutStats.fromPatch == 1, "a patch that reads outside the cut is refused, one inside is used (\(cutStats))")

    // 4. Either polarity on every thumbnail (t1-t8), 12 defects each.
    var worst = 0.0, worstSmooth = 0.0, smoothN = 0, texN = 0
    for t in 1...8 {
        guard let p = load(here + "/SampleSources/thumbs/t\(t).jpg", scale: 2) else { c.expect(false, "t\(t) loads"); continue }
        let src = PixelSize(width: p.w, height: p.h)
        let tds = defects(count: 12, seed: UInt64(100 + t), radius: (2.0 / Double(p.h))...(6.0 / Double(p.h)))
        var bad = p
        for d in tds { lay(d, on: &bad, source: src) }
        let reps = r.repairs(chosen(tds, canonical: bad, source: src)).map { var x = $0; x.radius *= r.radiusScale; return x }
        let (good, _) = healed(bad, reps, source: src)
        let jt = judged(good, p, tds, source: src)
        worst = max(worst, jt.textured)
        worstSmooth = max(worstSmooth, jt.smooth)
        smoothN += jt.smoothCount; texN += jt.texturedCount
    }
    if !quiet {
        print(String(format: "  eight thumbnails, 12 defects each: %d on smooth ground, the worst left %.3f ln; %d on texture, the worst thumbnail's left %.2f of the spread",
                     smoothN, worstSmooth, texN, worst))
    }
    c.expect(worstSmooth < 0.04, "on each thumbnail's smooth ground nothing is left to see: \(worstSmooth)")
    c.expect(worst < 1.0, "on each thumbnail's texture what is left is within its spread: \(worst)")
}

/// 200 spots on a 45 MP frame (8256 x 5504, the scene enlarged), their patches chosen on its 4096 px canonical decode.
func cost() {
    let here = CommandLine.arguments.count > 2 ? CommandLine.arguments[1] : "."
    guard let base = load(here + "/SampleSources/scene_raw_srgb.jpg") else { print("no sample"); return }
    func enlarged(_ w: Int, _ h: Int) -> Picture {
        var out = [Float](repeating: 0, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            // Upright scene laid on its side, nearest: the content is a stand-in, the size is what is timed.
            let sx = min(base.w - 1, y * base.w / h), sy = min(base.h - 1, x * base.h / w)
            for c in 0..<4 { out[(y * w + x) * 4 + c] = base.px[(sy * base.w + sx) * 4 + c] }
        } }
        return Picture(w: w, h: h, px: out)
    }
    let full = enlarged(8256, 5504)
    let source = PixelSize(width: full.w, height: full.h)
    let ds = defects(count: 200, seed: 45, radius: (8.0 / 8256)...(24.0 / 8256))
    var dirty = full
    for d in ds { lay(d, on: &dirty, source: source) }
    let canon = enlarged(4096, 2731)
    let t0 = Date()
    let repairs = chosen(ds, canonical: canon, source: source)
    let tChoose = Date().timeIntervalSince(t0)
    var runs: [Double] = []
    var stats = RepairPass.Stats()
    for _ in 0..<3 {
        var p = dirty
        let t1 = Date()
        let ask = RepairPass.Ask(repairs: repairs, key: "cost", source: source, frameToSource: .identity, inside: nil)
        stats = p.px.withUnsafeMutableBufferPointer { RepairPass.heal(ask, into: $0.baseAddress!, width: p.w, height: p.h, channels: 4) }
        runs.append(Date().timeIntervalSince(t1))
    }
    runs.sort()
    print(String(format: "repair cost: 200 spots (8-24 px core, 13-38 px healed radius) on 8256x5504: heal %.0f ms (median of 3; %d from a patch, %d membrane, %d px, %d SOR sweeps); their patches chosen on 4096 px: %.0f ms once",
                 runs[1] * 1000, stats.fromPatch, stats.membrane, stats.pixels, stats.iterations, tChoose * 1000))
}

@main
enum Main {
    static func main() {
        if CommandLine.arguments.contains("--cost") { cost(); exit(0) }
        if CommandLine.arguments.contains("--self-test") {
            var caught = 0
            for rule in Rules.broken {
                var c = Checker(quiet: true)
                checks(&c, rule, quiet: true)
                if c.failed == 0 { print("  NOT CAUGHT: \(rule.name)") } else { caught += 1 }
            }
            print("repair heal self-test: \(caught) of \(Rules.broken.count) broken rules caught")
            exit(caught == Rules.broken.count ? 0 : 1)
        }
        var c = Checker()
        checks(&c, Rules(), quiet: false)
        print("repair heal checks: \(c.passed) passed, \(c.failed) failed")
        exit(c.failed == 0 ? 0 : 1)
    }
}
