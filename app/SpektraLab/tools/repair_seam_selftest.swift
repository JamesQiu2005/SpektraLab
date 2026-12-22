//  repair_seam_selftest.swift — 修复's seam (`EngineHost.decode`, `EngineHost.digital`, `EngineRouter`): where the repairs
//  reach every develop, and that the canvas and the export heal alike. Built and run by `tools/repair_seam_selftest.sh`
//  (`gate.py selftest --only repair_seam_selftest`), which also builds **2.4.2's own stamp** (`DevelopStamp` as release
//  6ad18046 wrote it, renamed `DevelopStamp242`) beside today's.
//
//  - **The stamp**: every edit without an acting repair — none, an empty layer, a layer off, a pair's or a double's piece —
//    is stamped exactly as 2.4.2 stamped it, over a spread of wires, decodes, cuts, turns, pieces and lenses: every kept
//    develop of a 2.4.2 library stays valid. A repair is in the stamp; a rename, a find's count are not.
//  - **Every path** (the sources read as text, as a person would read them): each request the router hands the host for a
//    single photograph — the page's and a frame's own develop (`prepare`), a strip's card, an export, the zoom's and the
//    Light Table's full render — carries the repairs where it carries the 底片 marks, and each of its stamps names them;
//    the router's source word and the request's name them in the same order; every decode of a single photograph
//    reaches `laySource` (the repairs, then the marks) before the engine; Apple's decode with the film off heals too.
//  - **The canvas and the export heal alike**: a real frame with defects, healed as the page develops it (the whole
//    photograph at a preview's size, the engine cutting: the map is the identity) and as an export does (the host's
//    whole cut at the full size: `MaskFrame.engineNode`), each then cut and brought to one size — the same picture in
//    the holes, for a crop, a crop with a quarter turn and a flip, and a straightened crop; a repair on the cut's edge
//    whose patch would read outside the cut is the membrane in both. Apple's decode's map (`MaskFrame.finished`) heals
//    the export's frame as the engine's does.

import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import simd

final class Checks {
    var passed = 0, failed = 0
    let quiet: Bool
    init(quiet: Bool) { self.quiet = quiet }
    func expect(_ ok: Bool, _ what: @autoclosure () -> String) {
        if ok { passed += 1 } else { failed += 1; if !quiet { print("  FAILED: \(what())") } }
    }
}

struct Rules {
    var name = "the app's"
    var word: (FrameEdit, Bool) -> String = { RepairRules.word($0, isComposite: $1) }
    var stamp: (_ wire: [String: ParamValue], _ cut: Geometry?, _ turns: Int, _ decode: DecodeSettings, _ raw: Bool, _ edge: Int,
                _ piece: String?, _ lens: String, _ repair: String) -> String = { w, c, t, d, r, e, p, l, rp in
        DevelopStamp.of(wire: w, cut: c, turns: t, decode: d, isRAW: r, longEdge: e, engine: "engine 1|abc", piece: p, lens: l, repair: rp)
    }
    /// The sources as read (a broken rule drops a line from them).
    var router: (String) -> String = { $0 }
    var host: (String) -> String = { $0 }
    /// The export's map: the host's cut (a broken rule takes the engine's identity).
    var exportMap: (Geometry, CGSize) -> MaskMatrix = { g, d in MaskFrame.engineNode(hostCut: g, decode: d) }
    /// The canvas's cut in S (a broken rule hands none).
    var canvasInside: ([MaskPoint]?) -> [MaskPoint]? = { $0 }

    static var broken: [Rules] {
        var a = Rules(name: "a repair layer switched off still in the stamp's word")
        a.word = { e, c in var e = e; for i in e.repairs.indices { e.repairs[i].on = true }; return RepairRules.word(e, isComposite: c) }
        var b = Rules(name: "the stamp names repairs where there are none")
        b.stamp = { w, c, t, d, r, e, p, l, rp in
            DevelopStamp.of(wire: w, cut: c, turns: t, decode: d, isRAW: r, longEdge: e, engine: "engine 1|abc", piece: p, lens: l,
                            repair: rp.isEmpty ? "-" : rp) }
        var c = Rules(name: "the card's request carries no repairs")
        c.router = { $0.replacingOccurrences(of: "        request.repair = repairAsk(frame, edit: edit, longEdge: plan.decodeLongEdge, cut: plan.cut)\n        guard hand(host, job, request) else { return false }\n        return true\n        #else\n        return false", with: "        guard hand(host, job, request) else { return false }\n        return true\n        #else\n        return false") }
        var d = Rules(name: "the full render's stamp leaves the repairs out")
        d.router = { $0.replacingOccurrences(of: "repair: RepairRules.word(frame.edit, isComposite: frame.isComposite))\n            + \"|", with: ")\n            + \"|") }
        var e = Rules(name: "a decode laid with the marks alone")
        e.host = { $0.replacingOccurrences(of: "        laySource(r, into: frame)\n", with: "        if let base = r.base { lay(base, into: frame, r) }\n") }
        var f = Rules(name: "Apple's decode heals nothing")
        f.host = { $0.replacingOccurrences(of: "if var repair = r.repair {", with: "if false, var repair = r.repair {") }
        var g = Rules(name: "the export healed as though the engine cut")
        g.exportMap = { _, _ in .identity }
        var h = Rules(name: "the canvas heals without the picture's cut")
        h.canvasInside = { _ in nil }
        return [a, b, c, d, e, f, g, h]
    }
}

/// 2.4.2's stamp over the wire 2.4.2 sent: today's carries `grain_softness_um` (2.5.0) at 0, which 2.4.2's had not, and
/// which today's stamp leaves out at 0 (`tools/grain_softness_selftest.swift`).
func stamp242(_ w: [String: ParamValue], _ c: Geometry?, _ t: Int, _ d: DecodeSettings, _ r: Bool, _ e: Int, _ p: String?, _ l: String) -> String {
    var then = w
    // The older engine had neither a hue switch nor independent flash filters.
    then["negative_hue"] = nil
    then["preflash_y_filter_shift"] = nil
    then["preflash_m_filter_shift"] = nil
    if then["grain_softness_um"] == .double(0) { then["grain_softness_um"] = nil }
    return DevelopStamp242.of(wire: then, cut: c, turns: t, decode: d, isRAW: r, longEdge: e, engine: "engine 1|abc", piece: p, lens: l)
}

func layer(_ spots: [RepairSpot], on: Bool = true) -> RepairLayer {
    var l = RepairLayer(name: "Repair 1"); l.on = on; l.spots = spots; return l
}

func stampChecks(_ c: Checks, _ rules: Rules) {
    var wires: [[String: ParamValue]] = [FilmParams.default.fullDelta]
    var w2 = FilmParams.default.fullDelta; w2["exposure_compensation_ev"] = .double(0.7); w2["scan_film"] = .bool(true); wires.append(w2)
    var cuts: [Geometry?] = [nil]
    var g = Geometry.default; g.crop = CropRect(x: 0.1, y: 0.1, width: 0.6, height: 0.7); g.quarterTurns = 1; cuts.append(g)
    var decodes = [DecodeSettings()]
    var d2 = DecodeSettings(); d2.lensCorrection = true; d2.setTemperature(4300); decodes.append(d2)
    let spot = RepairSpot(centre: MaskPoint(0.4, 0.4), radius: 0.002, shift: RepairShift(0.01, 0))
    let none = FrameEdit()
    var empty = FrameEdit(); empty.repairs = [layer([])]
    var off = FrameEdit(); off.repairs = [layer([spot], on: false)]
    var acting = FrameEdit(); acting.repairs = [layer([spot])]
    var same = 0, total = 0
    for e in [none, empty, off] {
        for wire in wires { for cut in cuts { for t in [0, 2] { for decode in decodes { for raw in [false, true] { for piece in [nil, "piece"] as [String?] {
            for lens in ["", "sony-embedded.1"] {
                total += 1
                if rules.stamp(wire, cut, t, decode, raw, 2400, piece, lens, rules.word(e, false))
                    == stamp242(wire, cut, t, decode, raw, 2400, piece, lens) { same += 1 }
            }
        } } } } } }
    }
    c.expect(same == total, "every edit without an acting repair is stamped as 2.4.2 stamped it: \(same) of \(total)")
    // A pair's or a double's piece heals none: stamped as 2.4.2.
    let w = wires[0]
    let neutral = stamp242(w, nil, 0, DecodeSettings(), false, 2400, nil, "")
    for (key, value) in [("negative_hue", ParamValue.bool(false)), ("preflash_y_filter_shift", .double(1)),
                         ("preflash_m_filter_shift", .double(-1))] {
        var changed = w
        changed[key] = value
        c.expect(rules.stamp(changed, nil, 0, DecodeSettings(), false, 2400, nil, "", "") != neutral,
                 "a non-default \(key) changes the picture stamp")
    }
    c.expect(rules.stamp(w, nil, 0, DecodeSettings(), false, 2400, "piece", "", rules.word(acting, true))
             == stamp242(w, nil, 0, DecodeSettings(), false, 2400, "piece", ""), "a piece's stamp is 2.4.2's whatever its look holds")
    let st: (FrameEdit) -> String = { rules.stamp(w, nil, 0, DecodeSettings(), false, 2400, nil, "", rules.word($0, false)) }
    let before = st(acting)
    c.expect(before != stamp242(w, nil, 0, DecodeSettings(), false, 2400, nil, ""), "a repair is in the stamp")
    var moved = acting; moved.repairs[0].spots[0].centre.y += 0.01
    var renamed = acting; renamed.repairs[0].name = "Sensor"
    var counted = acting; counted.repairs[0].dust = RepairFind(sensitivity: 30, found: 9)
    c.expect(st(moved) != before, "a repair moved is another stamp")
    c.expect(st(renamed) == before && st(counted) == before, "a rename, a find's count: the same stamp")
}

/// The function bodies of a Swift source, by the name after `func` (the text from the declaration to the next one).
func bodies(_ text: String) -> [(String, String)] {
    var out: [(String, String)] = []
    var marked = text
    for lead in ["private func ", "fileprivate func ", "static func ", "func "] {
        marked = marked.replacingOccurrences(of: "\n    " + lead, with: "\n    \u{1}" + lead)
    }
    for p in marked.components(separatedBy: "\u{1}").dropFirst() {
        guard let r = p.range(of: "func ") else { continue }
        let rest = p[r.upperBound...]
        out.append((String(rest.prefix { $0 != "(" && $0 != "<" }), p))
    }
    return out
}

func pathChecks(_ c: Checks, _ rules: Rules, here: String) {
    guard let routerText = try? String(contentsOfFile: here + "/Sources/Engine/EngineRouter.swift", encoding: .utf8),
          let hostText = try? String(contentsOfFile: here + "/Sources/Engine/EngineHost.swift", encoding: .utf8) else {
        c.expect(false, "the router's and the host's sources read"); return
    }
    let router = rules.router(routerText), host = rules.host(hostText)
    // Each body that hands the host a request with 底片 marks hands it the repairs.
    var carried: [String] = [], missing: [String] = []
    for (name, body) in bodies(router) where body.contains("request.base = ") {
        (body.contains("request.repair = repairAsk(") ? { carried.append(name) } : { missing.append(name) })()
    }
    c.expect(missing.isEmpty && Set(carried) == ["prepare", "prepareCard", "prepareExport", "prepareFullView"],
             "every path that lays 底片 marks heals the repairs: \(carried) carry them, \(missing) do not")
    // Each stamp that names the marks names the repairs.
    let stampsWithBase = router.components(separatedBy: "DevelopStamp.of(").dropFirst().filter { $0.prefix(700).contains("base:") }
    let stampsWithRepair = stampsWithBase.filter { $0.prefix(800).contains("repair: RepairRules.word(") }
    c.expect(stampsWithBase.count == 3 && stampsWithRepair.count == stampsWithBase.count,
             "every stamp that names the marks names the repairs: \(stampsWithRepair.count) of \(stampsWithBase.count)")
    // A card's key names them, and the router's source word names them before the marks, as the request's does.
    c.expect(router.contains("\" rp \" + repairWord"), "a strip's card is keyed by its repairs")
    let sk = bodies(router).first { $0.0 == "sourceKey" }?.1 ?? ""
    c.expect(sk.contains("repairAsk(") && sk.contains("+ repair + base"), "the router's source word names the repairs, then the marks")
    c.expect(host.contains("decodeKey + (repair?.sourceWord ?? \"\") + (base?.sourceWord(wire: wire) ?? \"\")"),
             "the request's source word: the decode, the repairs, the marks")
    // In the host: a decode of a single photograph reaches `laySource` (in place, or through `laidOnCopy`), never the
    // marks alone; and the repairs come first in it.
    let decodeBody = bodies(host).first { $0.0 == "decode" }?.1 ?? ""
    c.expect(!decodeBody.contains("lay(base") && decodeBody.contains("laySource(r, into: frame)")
             && decodeBody.components(separatedBy: "laidOnCopy(r,").count >= 4,
             "every decode of a single photograph is laid by laySource, in place or on a copy")
    let lay = bodies(host).first { $0.0 == "laySource" }?.1 ?? ""
    let rIdx = lay.range(of: "r.repair")?.lowerBound, bIdx = lay.range(of: "r.base")?.lowerBound
    c.expect(rIdx != nil && bIdx != nil && rIdx! < bIdx!, "the repairs are healed before the marks are laid")
    let copy = bodies(host).first { $0.0 == "laidOnCopy" }?.1 ?? ""
    c.expect(copy.contains("guard r.laysSource") && copy.contains("laySource(r, into: copy"), "a copy is healed as well as marked")
    let digital = bodies(host).first { $0.0 == "digital" }?.1 ?? ""
    c.expect(digital.contains("if var repair = r.repair {") && digital.contains("RepairPass.heal("), "Apple's decode with the film off heals")
}

// MARK: the canvas and the export

struct Picture { var w: Int, h: Int, px: [Float] }

let linear = CGColorSpace(name: CGColorSpace.linearSRGB)!
let ci = CIContext(options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false])

func load(_ path: String, scale: Int) -> Picture? {
    guard let s = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(s, 0, nil) else { return nil }
    let w = img.width * scale, h = img.height * scale
    var px = [Float](repeating: 0, count: w * h * 4)
    let ok = px.withUnsafeMutableBytes { raw -> Bool in
        guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 32, bytesPerRow: w * 16, space: linear,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
                                    | CGBitmapInfo.byteOrder32Little.rawValue) else { return false }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    return ok ? Picture(w: w, h: h, px: px) : nil
}

func image(_ p: Picture) -> CIImage {
    let data = p.px.withUnsafeBytes { Data($0) }
    return CIImage(bitmapData: data, bytesPerRow: p.w * 16, size: CGSize(width: p.w, height: p.h), format: .RGBAf, colorSpace: linear)
}

func render(_ i: CIImage, _ w: Int, _ h: Int) -> Picture {
    var px = [Float](repeating: 0, count: w * h * 4)
    px.withUnsafeMutableBytes { ci.render(i, toBitmap: $0.baseAddress!, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                                          format: .RGBAf, colorSpace: linear) }
    return Picture(w: w, h: h, px: px)
}

/// The picture cut by `g` (the host's cut, as `HostCut.image` makes it), then made `w` × `h` (Lanczos).
func cut(_ p: Picture, by g: Geometry, to size: (Int, Int)? = nil) -> Picture {
    var i = g.isIdentity ? image(p) : HostCut.image(image(p), by: g)
    let e = i.extent.integral
    i = i.transformed(by: .init(translationX: -e.origin.x, y: -e.origin.y))
    guard let size else { return render(i, Int(e.width), Int(e.height)) }
    let f = CIFilter(name: "CILanczosScaleTransform")!
    f.setValue(i.clampedToExtent(), forKey: kCIInputImageKey)
    f.setValue(CGFloat(size.1) / e.height, forKey: kCIInputScaleKey)
    f.setValue((CGFloat(size.0) / e.width) / (CGFloat(size.1) / e.height), forKey: kCIInputAspectRatioKey)
    return render(f.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: size.0, height: size.1)), size.0, size.1)
}

func smaller(_ p: Picture, by k: Int) -> Picture {
    let w = p.w / k, h = p.h / k
    var out = [Float](repeating: 0, count: w * h * 4)
    for y in 0..<h { for x in 0..<w { for ch in 0..<4 {
        var s: Float = 0
        for j in 0..<k { for i in 0..<k { s += p.px[((y * k + j) * p.w + x * k + i) * 4 + ch] } }
        out[(y * w + x) * 4 + ch] = s / Float(k * k)
    } } }
    return Picture(w: w, h: h, px: out)
}

func heal(_ p: Picture, _ ask: RepairPass.Ask) -> (Picture, RepairPass.Stats) {
    var out = p
    let s = out.px.withUnsafeMutableBufferPointer { RepairPass.heal(ask, into: $0.baseAddress!, width: p.w, height: p.h, channels: 4) }
    return (out, s)
}

func ln(_ v: Float) -> Float { log(max(v, 0) + RepairPass.floor) }

/// RMS (ln) of a − b over the pixels where `mask` is set.
func rms(_ a: Picture, _ b: Picture, _ mask: [Bool]) -> Double {
    var ss = 0.0, n = 0.0
    for k in 0..<(a.w * a.h) where mask[k] { for ch in 0..<3 { let e = Double(ln(a.px[k * 4 + ch]) - ln(b.px[k * 4 + ch])); ss += e * e; n += 1 } }
    return n == 0 ? 0 : (ss / n).squareRoot()
}

func agreementChecks(_ c: Checks, _ rules: Rules, here: String) {
    guard let clean = load(here + "/SampleSources/scene_raw_srgb.jpg", scale: 2) else { c.expect(false, "the sample loads"); return }
    let S = PixelSize(width: clean.w, height: clean.h)
    // Defects laid in S: dark dust, bright specks, a hair; one spot on the cut's left edge.
    var spots: [RepairSpot] = []
    var state: UInt64 = 11
    func rnd() -> Double { state = state &* 6364136223846793005 &+ 1442695040888963407; return Double(state >> 11) / Double(1 << 53) }
    for i in 0..<24 {
        spots.append(RepairSpot(centre: MaskPoint(0.28 + 0.44 * rnd(), 0.25 + 0.5 * rnd()), radius: (4 + 6 * rnd()) / Double(S.height) * 1.6))
        _ = i
    }
    var edgeSpot = RepairSpot(centre: MaskPoint(0.2 + 0.004, 0.5), radius: 8.0 / Double(S.height))
    var dirty = clean
    let mapS = RepairPass.Map(frameToSource: .identity, source: S, inside: nil, width: clean.w, height: clean.h)
    func lay(_ s: RepairSpot, gain: Float) {
        let pl = RepairPass.placed(RepairPass.Repair(s), mapS)
        for y in max(0, Int(pl.points[0].y - pl.radius))..<min(clean.h, Int(pl.points[0].y + pl.radius) + 1) {
            for x in max(0, Int(pl.points[0].x - pl.radius))..<min(clean.w, Int(pl.points[0].x + pl.radius) + 1) {
                let d = pl.distance(SIMD2(Double(x) + 0.5, Double(y) + 0.5))
                let t = Float(min(max(pl.radius / 1.6 + 0.5 - d, 0), 1))
                for ch in 0..<3 { dirty.px[(y * clean.w + x) * 4 + ch] *= 1 + (gain - 1) * t }
            }
        }
    }
    for (i, s) in spots.enumerated() { lay(s, gain: i % 3 == 1 ? 3 : 0.4) }
    lay(edgeSpot, gain: 0.35)
    // Patches chosen once, on S itself (the canonical decode), as the app chooses them; the edge spot's reads past the cut.
    let reps = (spots + [edgeSpot]).map(RepairPass.Repair.init)
    let occupied = RepairPass.occupancy(reps, map: mapS, width: clean.w, height: clean.h)
    dirty.px.withUnsafeBufferPointer { buf in
        for i in spots.indices {
            spots[i].shift = RepairPass.chooseShift(reps[i], map: mapS, image: buf.baseAddress!, width: clean.w, height: clean.h,
                                                    channels: 4, occupied: occupied)
        }
    }
    edgeSpot.shift = RepairShift(-0.02, 0)
    var edit = FrameEdit()
    var l = RepairLayer(name: "Repair 1"); l.spots = spots + [edgeSpot]
    edit.repairs = [l]

    var crop = Geometry.default; crop.crop = CropRect(x: 0.2, y: 0.15, width: 0.6, height: 0.7)
    var turned = crop; turned.quarterTurns = 1; turned.flipH = true
    var tilted = crop; tilted.angle = 3
    for (name, g) in [("a crop", crop), ("a crop turned and flipped", turned), ("a straightened crop", tilted)] {
        let inside = RepairPass.inside(picture: g, source: S)
        // The canvas: the whole photograph at half the size, the engine cutting (the map is the identity).
        let preview = smaller(dirty, by: 2)
        guard let canvasAsk = RepairPass.ask(edit, isComposite: false, source: S, frameToSource: .identity, inside: rules.canvasInside(inside)) else {
            c.expect(false, "an ask"); return
        }
        let (canvasHealed, _) = heal(preview, canvasAsk)
        let canvas = cut(canvasHealed, by: g)
        // The export: the host's whole cut at the full size.
        let exportFrame = cut(dirty, by: g)
        let f2s = rules.exportMap(g, CGSize(width: S.width, height: S.height))
        let exportAsk = RepairPass.ask(edit, isComposite: false, source: S, frameToSource: f2s, inside: inside)!
        let (exportHealed, exportStats) = heal(exportFrame, exportAsk)
        let exportSmall = cut(exportHealed, by: .default, to: (canvas.w, canvas.h))
        // The holes, on the canvas's picture: every repair placed through the canvas's cut.
        let toS = MaskFrame.finished(picture: g, source: CGSize(width: S.width, height: S.height))
        let onCanvas = RepairPass.Map(frameToSource: toS, source: S, inside: nil, width: canvas.w, height: canvas.h)
        var holes = [Bool](repeating: false, count: canvas.w * canvas.h)
        var edgeHole = holes
        for (i, r) in exportAsk.repairs.enumerated() {
            let pl = RepairPass.placed(r, onCanvas)
            for y in 0..<canvas.h { for x in 0..<canvas.w where pl.distance(SIMD2(Double(x) + 0.5, Double(y) + 0.5)) < pl.radius - 1 {
                if i == exportAsk.repairs.count - 1 { edgeHole[y * canvas.w + x] = true } else { holes[y * canvas.w + x] = true }
            } }
        }
        // The unhealed pictures through the same two paths: what resampling alone leaves between them.
        let canvasDirty = cut(preview, by: g)
        let cleanSmall = smaller(clean, by: 2)
        let floorDiff = rms(cut(cleanSmall, by: g), cut(cut(clean, by: g), by: .default, to: (canvas.w, canvas.h)), holes)
        let healedDiff = rms(canvas, exportSmall, holes)
        let defect = rms(canvasDirty, cut(cut(clean, by: g), by: .default, to: (canvas.w, canvas.h)), holes)
        let edgeDiff = rms(canvas, exportSmall, edgeHole)
        let edgeFloor = rms(cut(cleanSmall, by: g), cut(cut(clean, by: g), by: .default, to: (canvas.w, canvas.h)), edgeHole)
        if !c.quiet {
            print(String(format: "  %@: canvas %dx%d vs export %dx%d made its size, in the holes %.3f ln (resampling alone %.3f; the defects %.3f); the edge spot %.3f; the export healed %d (%d by the membrane)",
                         name, canvas.w, canvas.h, exportHealed.w, exportHealed.h, healedDiff, floorDiff, defect, edgeDiff, exportStats.healed, exportStats.membrane))
        }
        c.expect(healedDiff < floorDiff + 0.15 * defect, "\(name): the canvas and the export heal alike (\(healedDiff) against \(floorDiff) + 15 % of \(defect))")
        c.expect(edgeDiff < edgeFloor + 0.03, "\(name): the spot on the cut's edge heals alike in both (\(edgeDiff) against \(edgeFloor))")
        // Apple's decode's map heals the same frame as the engine's.
        let digitalAsk = RepairPass.ask(edit, isComposite: false, source: S, frameToSource: toS.after(.identity), inside: inside)!
        var digitalMap = digitalAsk
        digitalMap.frameToSource = MaskFrame.finished(picture: g, source: CGSize(width: S.width, height: S.height))
        let (digitalHealed, _) = heal(exportFrame, digitalMap)
        let dDiff = rms(cut(digitalHealed, by: .default, to: (canvas.w, canvas.h)), exportSmall, holes)
        c.expect(dDiff < 0.02 + 0.05 * defect, "\(name): Apple's decode's map heals as the engine's (\(dDiff))")
    }
}

@main
enum Main {
    static func main() {
        let here = CommandLine.arguments.count > 1 && !CommandLine.arguments[1].hasPrefix("--") ? CommandLine.arguments[1] : "."
        func run(_ r: Rules, quiet: Bool) -> Checks {
            let c = Checks(quiet: quiet)
            stampChecks(c, r)
            pathChecks(c, r, here: here)
            agreementChecks(c, r, here: here)
            return c
        }
        if CommandLine.arguments.contains("--self-test") {
            var caught = 0
            for rule in Rules.broken {
                if run(rule, quiet: true).failed == 0 { print("  NOT CAUGHT: \(rule.name)") } else { caught += 1 }
            }
            print("repair seam self-test: \(caught) of \(Rules.broken.count) broken rules caught")
            exit(caught == Rules.broken.count ? 0 : 1)
        }
        let c = run(Rules(), quiet: false)
        print("repair seam checks: \(c.passed) passed, \(c.failed) failed")
        exit(c.failed == 0 ? 0 : 1)
    }
}
