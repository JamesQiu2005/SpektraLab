// repair_find_selftest.swift -- 修复's finder (`Engine/RepairDetect.swift`) measured: defects of known place laid on the
// repository's real frames, found at the default sensitivity, matched; precision and recall for dust and for scratches,
// and what it finds on the clean frames (its false finds), said plainly.
//
//     python3 tools/gate.py selftest --only repair_find_selftest   # the checks, then their own check
//
//   - frames: `SampleSources/scene_raw_srgb.jpg` at 3× (2199 × 3300) and `SampleSources/thumbs/t1-t8.jpg` at 6×, decoded
//     to linear light, their luminance in natural log, as `RepairFinding` hands the finder its canonical decode;
//   - dust: soft discs of 0.1-0.45 % of the long edge (4-18 px at 4,096), 25-70 % of the light (dark) or +0.8 to +1.6 stops (bright, as dust on a scan's print);
//     scratches: thin lines (1-2.5 px wide, 60-300 px long, gently curved), dark or bright;
//   - a found spot matches a laid one within max(3 px, its radius); a found line matches a laid one when its points lie
//     within 4 px of it on average; precision = matched found / found, recall = matched laid / laid.
import CoreGraphics
import CoreImage
import Foundation
import ImageIO

struct Checker {
    var passed = 0, failed = 0, quiet = false
    mutating func expect(_ ok: Bool, _ what: @autoclosure () -> String) {
        if ok { passed += 1 } else { failed += 1; if !quiet { print("  FAILED: \(what())") } }
    }
}

struct Frame { var w: Int, h: Int, lin: [Float] }   // linear luminance

func load(_ path: String, scale: Int) -> Frame? {
    guard let s = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(s, 0, nil) else { return nil }
    let w = img.width * scale, h = img.height * scale
    var px = [Float](repeating: 0, count: w * h * 4)
    let space = CGColorSpace(name: CGColorSpace.linearSRGB)!
    px.withUnsafeMutableBytes { raw in
        let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 32, bytesPerRow: w * 16, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
                              | CGBitmapInfo.byteOrder32Little.rawValue)!
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    var lin = [Float](repeating: 0, count: w * h)
    var st: UInt64 = 99
    for i in 0..<(w * h) {
        // A sensor's or a scan's noise, a little: 1.5 % of the light, so a smooth sky is not a perfect plane.
        st = st &* 6364136223846793005 &+ 1442695040888963407
        let n = Float(Int64(bitPattern: st) >> 40) / Float(1 << 23) * 0.015
        lin[i] = max(0, (0.2126 * px[i * 4] + 0.7152 * px[i * 4 + 1] + 0.0722 * px[i * 4 + 2]) * (1 + n))
    }
    return Frame(w: w, h: h, lin: lin)
}

struct Laid { var points: [(Double, Double)]; var radius: Double; var isLine: Bool }

func lay(on f: inout Frame, seed: UInt64, spots: Int, lines: Int) -> [Laid] {
    var st = seed
    func rnd() -> Double { st = st &* 6364136223846793005 &+ 1442695040888963407; return Double(st >> 11) / Double(1 << 53) }
    var out: [Laid] = []
    for i in 0..<(spots + lines) {
        let isLine = i >= spots
        let dark = i % 3 != 1
        let gain = Float(dark ? 0.3 + 0.45 * rnd() : pow(2, 0.8 + 0.8 * rnd()))
        let cx = 40 + rnd() * Double(f.w - 80), cy = 40 + rnd() * Double(f.h - 80)
        var pts: [(Double, Double)] = [(cx, cy)]
        let long = Double(max(f.w, f.h))
        var r = long * (0.001 + 0.0035 * rnd())
        if isLine {
            r = 0.5 + 0.75 * rnd()
            let a = rnd() * Double.pi, len = 60 + 240 * rnd(), bend = (rnd() - 0.5) * 0.4
            pts = (0...10).map { k in
                let t = Double(k) / 10
                let ang = a + bend * t
                return (min(max(cx + cos(ang) * len * (t - 0.5), 5), Double(f.w - 5)), min(max(cy + sin(ang) * len * (t - 0.5), 5), Double(f.h - 5)))
            }
        }
        // Keep laid defects apart.
        if out.contains(where: { o in o.points.contains { p in pts.contains { q in hypot(p.0 - q.0, p.1 - q.1) < 30 } } }) { continue }
        out.append(Laid(points: pts, radius: r, isLine: isLine))
        let lo = (pts.map(\.0).min()! - r - 2, pts.map(\.1).min()! - r - 2), hi = (pts.map(\.0).max()! + r + 2, pts.map(\.1).max()! + r + 2)
        for y in max(0, Int(lo.1))..<min(f.h, Int(hi.1) + 1) {
            for x in max(0, Int(lo.0))..<min(f.w, Int(hi.0) + 1) {
                let d = dist((Double(x) + 0.5, Double(y) + 0.5), pts)
                // Dust is a defocused shadow: full in its middle, falling off over its outer half. A line is sharp.
                let t: Float
                if isLine { t = Float(min(max(r + 0.5 - d, 0), 1)) } else {
                    let u = min(max((d - 0.5 * r) / (0.6 * r), 0), 1)
                    t = Float(1 - u * u * (3 - 2 * u))
                }
                if t > 0 { f.lin[y * f.w + x] *= 1 + (gain - 1) * t }
            }
        }
    }
    return out
}

func dist(_ p: (Double, Double), _ pts: [(Double, Double)]) -> Double {
    if pts.count == 1 { return hypot(p.0 - pts[0].0, p.1 - pts[0].1) }
    var best = Double.infinity
    for i in 0..<(pts.count - 1) {
        let a = pts[i], b = pts[i + 1], abx = b.0 - a.0, aby = b.1 - a.1
        let l2 = abx * abx + aby * aby
        let t = l2 > 0 ? min(max(((p.0 - a.0) * abx + (p.1 - a.1) * aby) / l2, 0), 1) : 0
        best = min(best, hypot(p.0 - (a.0 + t * abx), p.1 - (a.1 + t * aby)))
    }
    return best
}

struct Score { var smoothLaid = 0, smoothRecalled = 0, smoothLines = 0, smoothLinesRecalled = 0
               var foundSpots = 0, matchedSpots = 0, laidSpots = 0, recalledSpots = 0
               var foundLines = 0, matchedLines = 0, laidLines = 0, recalledLines = 0 }

/// Whether a laid spot is on smooth ground: the clean frame's ln luminance round it (r to 3r) spread under 0.05.
func smooth(_ l: Laid, _ clean: Frame) -> Bool {
    let r = max(l.radius, 1.5)
    let xs = l.points.map(\.0), ys = l.points.map(\.1)
    var v: [Double] = []
    for y in max(0, Int(ys.min()! - 3 * r))..<min(clean.h, Int(ys.max()! + 3 * r) + 1) {
        for x in max(0, Int(xs.min()! - 3 * r))..<min(clean.w, Int(xs.max()! + 3 * r) + 1) {
            let d = dist((Double(x) + 0.5, Double(y) + 0.5), l.points)
            if d > r, d <= 3 * r { v.append(Double(log(max(clean.lin[y * clean.w + x], 0) + 1e-4))) }
        }
    }
    guard v.count > 4 else { return false }
    let m = v.reduce(0, +) / Double(v.count)
    return (v.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(v.count)).squareRoot() < 0.05
}

func score(_ r: RepairDetect.Result, _ laid: [Laid], clean: Frame) -> Score {
    var s = Score()
    let spots = laid.filter { !$0.isLine }, lines = laid.filter(\.isLine)
    s.foundSpots = r.spots.count; s.laidSpots = spots.count
    s.foundLines = r.lines.count; s.laidLines = lines.count
    var hit = Set<Int>()
    for f in r.spots {
        // A found spot on a laid line counts as that line's, not a false find of dust: it is a real defect.
        if let i = spots.indices.first(where: { hypot(spots[$0].points[0].0 - f.x, spots[$0].points[0].1 - f.y) <= max(3, spots[$0].radius) }) {
            s.matchedSpots += 1; hit.insert(i)
        } else if lines.contains(where: { dist((f.x, f.y), $0.points) <= 4 }) { s.matchedSpots += 1 }
    }
    s.recalledSpots = hit.count
    for (i, l) in spots.enumerated() where smooth(l, clean) { s.smoothLaid += 1; if hit.contains(i) { s.smoothRecalled += 1 } }
    var hitL = Set<Int>()
    for f in r.lines {
        if let i = lines.indices.first(where: { li in f.points.map { dist($0, lines[li].points) }.reduce(0, +) / Double(f.points.count) <= 4 }) {
            s.matchedLines += 1; hitL.insert(i)
        }
    }
    s.recalledLines = hitL.count
    for (i, l) in lines.enumerated() where smooth(l, clean) { s.smoothLines += 1; if hitL.contains(i) { s.smoothLinesRecalled += 1 } }
    return s
}

/// A RAW decoded by Core Image at 4,096 px on its long edge (the canonical decode's size), its linear luminance.
func loadRAW(_ path: String) -> Frame? {
    guard let f = CIRAWFilter(imageURL: URL(fileURLWithPath: path)), var img = f.outputImage else { return nil }
    let e = img.extent.integral
    let k = 4096 / max(e.width, e.height)
    if k < 1 { img = img.transformed(by: .init(scaleX: k, y: k)) }
    let x = img.extent.integral
    img = img.transformed(by: .init(translationX: -x.origin.x, y: -x.origin.y))
    let w = Int(x.width), h = Int(x.height)
    let space = CGColorSpace(name: CGColorSpace.linearSRGB)!
    let ctx = CIContext(options: [.workingColorSpace: space, .workingFormat: CIFormat.RGBAf])
    var px = [Float](repeating: 0, count: w * h * 4)
    px.withUnsafeMutableBytes { ctx.render(img, toBitmap: $0.baseAddress!, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: space) }
    var lin = [Float](repeating: 0, count: w * h)
    for i in 0..<(w * h) { lin[i] = max(0, 0.2126 * px[i * 4] + 0.7152 * px[i * 4 + 1] + 0.0722 * px[i * 4 + 2]) }
    return Frame(w: w, h: h, lin: lin)
}

func ln(_ f: Frame) -> [Float] { f.lin.map { log(max($0, 0) + 1e-4) } }

struct Rules {
    var name = "the app's"
    var sensitivity = 50.0
    var find: ([Float], Int, Int, Double) -> RepairDetect.Result = { RepairDetect.find(lum: $0, width: $1, height: $2, sensitivity: $3) }
    static var broken: [Rules] {
        var a = Rules(name: "the finder looks for dark defects only")
        a.find = { l, w, h, s in
            var r = RepairDetect.find(lum: l, width: w, height: h, sensitivity: s)
            // Only those darker than their surroundings: a bright one's centre is brighter than its edge.
            r.spots = r.spots.filter(\.dark); r.lines = r.lines.filter(\.dark); return r
        }
        var b = Rules(name: "no lines are found")
        b.find = { l, w, h, s in var r = RepairDetect.find(lum: l, width: w, height: h, sensitivity: s); r.lines = []; return r }
        var c = Rules(name: "the threshold ignores the neighbourhood (the floor alone)")
        c.find = { l, w, h, s in RepairDetect.find(lum: l, width: w, height: h, sensitivity: 100) }
        return [a, b, c]
    }
}

func run(_ c: inout Checker, _ r: Rules, here: String) {
    var total = Score(), cleanFinds = 0, cleanPixels = 0.0
    var frames: [(String, Frame)] = []
    if let f = load(here + "/SampleSources/scene_raw_srgb.jpg", scale: 2) { frames.append(("scene", f)) }
    for t in 1...8 { if let f = load(here + "/SampleSources/thumbs/t\(t).jpg", scale: 3) { frames.append(("t\(t)", f)) } }
    c.expect(frames.count == 9, "the nine frames load")
    // Real RAWs at the canonical size where the main checkout's dataset is on this Mac (not in the repository): said, and held.
    if let raws = ProcessInfo.processInfo.environment["REPAIR_RAWS"] {
        for p in raws.split(separator: ":") { if let f = loadRAW(String(p)) { frames.append(((p as NSString).lastPathComponent, f)) } }
    }
    var times: [Double] = []
    for (i, (name, clean)) in frames.enumerated() {
        let t0 = Date()
        let none = r.find(ln(clean), clean.w, clean.h, r.sensitivity)
        times.append(Date().timeIntervalSince(t0) / (Double(clean.w * clean.h) / 1e6))
        cleanFinds += none.spots.count + none.lines.count
        cleanPixels += Double(clean.w * clean.h)
        var dirty = clean
        let laid = lay(on: &dirty, seed: UInt64(1000 + i), spots: name == "scene" ? 60 : 12, lines: name == "scene" ? 24 : 4)
        let found = r.find(ln(dirty), dirty.w, dirty.h, r.sensitivity)
        let s = score(found, laid, clean: clean)
        if !c.quiet {
            print("  \(name) \(dirty.w)x\(dirty.h): dust \(s.recalledSpots)/\(s.laidSpots) found (on smooth ground \(s.smoothRecalled)/\(s.smoothLaid)), \(s.foundSpots - s.matchedSpots) false; scratches \(s.recalledLines)/\(s.laidLines) found, \(s.foundLines - s.matchedLines) false; on the clean frame \(none.spots.count + none.lines.count) finds")
        }
        total.smoothLaid += s.smoothLaid; total.smoothRecalled += s.smoothRecalled
        total.smoothLines += s.smoothLines; total.smoothLinesRecalled += s.smoothLinesRecalled
        total.foundSpots += s.foundSpots; total.matchedSpots += s.matchedSpots; total.laidSpots += s.laidSpots; total.recalledSpots += s.recalledSpots
        total.foundLines += s.foundLines; total.matchedLines += s.matchedLines; total.laidLines += s.laidLines; total.recalledLines += s.recalledLines
    }
    func pct(_ a: Int, _ b: Int) -> Double { b == 0 ? 1 : Double(a) / Double(b) }
    let pS = pct(total.matchedSpots, total.foundSpots), rS = pct(total.recalledSpots, total.laidSpots)
    let rSmooth = pct(total.smoothRecalled, total.smoothLaid)
    let rLSmooth = pct(total.smoothLinesRecalled, total.smoothLines)
    if !c.quiet {
        print(String(format: "  on smooth ground: dust recall %.0f %% (%d laid), scratch recall %.0f %% (%d laid)",
                     100 * rSmooth, total.smoothLaid, 100 * rLSmooth, total.smoothLines))
    }
    let pL = pct(total.matchedLines, total.foundLines), rL = pct(total.recalledLines, total.laidLines)
    if !c.quiet {
        print(String(format: "  dust: precision %.0f %%, recall %.0f %% (%d laid); scratches: precision %.0f %%, recall %.0f %% (%d laid); "
                     + "clean frames: %d finds over %.0f MP; %.2f s a megapixel at the median",
                     100 * pS, 100 * rS, total.laidSpots, 100 * pL, 100 * rL, total.laidLines, cleanFinds, cleanPixels / 1e6,
                     times.sorted()[times.count / 2]))
    }
    // The finder looks on plain ground by design (`RepairDetect`, "plain"): its recall is held there, and said everywhere.
    c.expect(rSmooth >= 0.75, "dust recall on smooth ground at the default is at least 75 %: \(rSmooth)")
    c.expect(rLSmooth >= 0.5, "scratch recall on smooth ground at the default is at least 50 %: \(rLSmooth)")
    c.expect(pS >= 0.7, "dust precision at the default is at least 70 %: \(pS)")
    c.expect(pL >= 0.6, "scratch precision at the default is at least 60 %: \(pL)")
    c.expect(Double(cleanFinds) <= 2 * cleanPixels / 1e6, "on the clean frames at most 2 finds a megapixel: \(cleanFinds) over \(cleanPixels / 1e6) MP")
    _ = (rS, rL)
    // Sensitivity moves the count: 0 finds no more than 50, 100 no fewer.
    if let (_, f) = frames.first {
        var d = f; _ = lay(on: &d, seed: 5, spots: 60, lines: 10)
        let lo = RepairDetect.find(lum: ln(d), width: d.w, height: d.h, sensitivity: 0)
        let hi = RepairDetect.find(lum: ln(d), width: d.w, height: d.h, sensitivity: 100)
        let mid = r.find(ln(d), d.w, d.h, 50)
        c.expect(lo.spots.count <= mid.spots.count && mid.spots.count <= hi.spots.count,
                 "灵敏度 moves the count: \(lo.spots.count) at 0, \(mid.spots.count) at 50, \(hi.spots.count) at 100")
    }
    // The cap and its count.
    var noisy = Frame(w: 1200, h: 900, lin: [Float](repeating: 0.2, count: 1200 * 900))
    var st: UInt64 = 3
    for _ in 0..<3000 {
        st = st &* 6364136223846793005 &+ 1442695040888963407
        let x = Int(st >> 33) % 1180 + 10, y = Int(st >> 13) % 880 + 10
        for dy in -1...1 { for dx in -1...1 { noisy.lin[(y + dy) * 1200 + x + dx] = 0.05 } }
    }
    let capped = RepairDetect.find(lum: ln(noisy), width: 1200, height: 900, sensitivity: 50)
    c.expect(capped.spots.count == RepairDetect.maxSpots && capped.cappedSpots > 0,
             "the cap holds at \(RepairDetect.maxSpots) and says how many it left out: \(capped.spots.count), \(capped.cappedSpots) left")
}

@main
enum Main {
    static func main() {
        let here = CommandLine.arguments.count > 1 && !CommandLine.arguments[1].hasPrefix("--") ? CommandLine.arguments[1] : "."
        if CommandLine.arguments.contains("--self-test") {
            var caught = 0
            for rule in Rules.broken {
                var c = Checker(quiet: true)
                run(&c, rule, here: here)
                if c.failed == 0 { print("  NOT CAUGHT: \(rule.name)") } else { caught += 1 }
            }
            print("repair find self-test: \(caught) of \(Rules.broken.count) broken rules caught")
            exit(caught == Rules.broken.count ? 0 : 1)
        }
        var c = Checker()
        run(&c, Rules(), here: here)
        print("repair find checks: \(c.passed) passed, \(c.failed) failed")
        exit(c.failed == 0 ? 0 : 1)
    }
}
