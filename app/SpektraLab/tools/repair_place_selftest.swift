// repair_place_selftest.swift -- where a repair is on the canvas (`Features/Layers/RepairPlacement.swift`): the mapping of
// the pointer to the photograph's own space S and back, and what a drag makes, under every geometry and viewport.
//
//     python3 tools/gate.py selftest --only repair_place_selftest     # the checks, then their own check
//
//   - **the truth is not the matrix under test**: where a view point lies in S is walked point by point through the
//     model's own maps — Edit's crop (`Geometry.sourcePoint(forOutput:)`), the film's gate, the cut, the perspective
//     (`Keystone`) — as the canvas draws them, and the stage's mapping is held to it within a hundredth of a view point;
//   - **round trips**, view → S → view and S → view → S, at the fit, at 9×, and panned to each edge;
//   - **a drag under a moving viewport**: a press at one zoom, the picture zoomed and panned under it, the next move: the
//     repair is where the pointer is, and between the two it has not moved in S. A stroke's first points stay on what they
//     were drawn on;
//   - **a donor over the cut is refused where the pointer has it**, never put somewhere else; so is a repair dragged off
//     the photograph; a repair with its donor moves as one;
//   - **the picked half of the pair** under the pointer: the donor's handle, the repair's, either's body.
import CoreGraphics
import Foundation
import simd

struct Checker {
    var passed = 0, failed = 0, quiet = false
    mutating func expect(_ ok: Bool, _ what: @autoclosure () -> String) {
        if ok { passed += 1 } else { failed += 1; if !quiet { print("  FAILED: \(what())") } }
    }
}

struct Case {
    var name: String
    var source: PixelSize
    var picture = Geometry()
    var printCrop = Geometry()
    var film: MaskFrame.FilmBox? = nil

    var size: CGSize { CGSize(width: source.width, height: source.height) }
    /// The finished canvas's size: the cut's, or the film's.
    var finishedSize: CGSize { film.map { CGSize(width: $0.canvasMM.width * 40, height: $0.canvasMM.height * 40) } ?? picture.outputSize(for: size) }
    var shownSize: CGSize { printCrop.onFinished(finishedSize).outputSize(for: finishedSize) }

    /// The matrix as the canvas makes it (`DevelopCanvas.maskViewMatrix`).
    var matrix: MaskMatrix {
        MaskFrame.view(finished: MaskFrame.finished(picture: picture, source: size, film: film), printCrop: printCrop, finishedSize: finishedSize)
    }

    /// The same, a point at a time, through the model's own maps.
    func truth(_ n: CGPoint) -> CGPoint {
        let crop = printCrop.onFinished(finishedSize)
        var p = crop.isIdentity ? n : crop.sourcePoint(forOutput: n, imageSize: finishedSize)
        if let f = film {
            // As `FilmPainter.drawPicture` lays the picture, undone: out of the tilt about the centre, then the box's share.
            var q = CGPoint(x: p.x * f.canvasMM.width, y: p.y * f.canvasMM.height)
            q = q.applying(CGAffineTransform(translationX: f.centre.x, y: f.centre.y).rotated(by: f.tilt * .pi / 180)
                .translatedBy(x: -f.centre.x, y: -f.centre.y).inverted())
            p = CGPoint(x: (q.x - f.box.minX) / f.box.width, y: (q.y - f.box.minY) / f.box.height)
        }
        let s = picture.sourcePoint(forOutput: p, imageSize: size)
        guard picture.hasPerspective else { return s }
        let k = picture.keystone(in: size).inverse
        let x = Double(s.x) * Double(size.width), y = Double(s.y) * Double(size.height)
        let v = k * SIMD3(x, y, 1)
        return CGPoint(x: v.x / v.z / Double(size.width), y: v.y / v.z / Double(size.height))
    }
}

func geometry(_ crop: CropRect = .full, angle: Double = 0, turns: Int = 0, flipH: Bool = false, flipV: Bool = false, vertical: Double = 0) -> Geometry {
    var g = Geometry(); g.crop = crop; g.angle = angle; g.quarterTurns = turns; g.flipH = flipH; g.flipV = flipV; g.vertical = vertical; return g
}

let landscape = PixelSize(width: 8256, height: 5504), upright = PixelSize(width: 4000, height: 6000)
let someCrop = CropRect(x: 0.2, y: 0.1, width: 0.6, height: 0.7)
let filmBox = MaskFrame.FilmBox(canvasMM: CGSize(width: 38, height: 35), box: CGRect(x: 1, y: 5.5, width: 36, height: 24), tilt: 0.6, centre: CGPoint(x: 19, y: 17.5))
let cases: [Case] = [
    Case(name: "as it is", source: landscape),
    Case(name: "an upright photograph", source: upright),
    Case(name: "a crop", source: landscape, picture: geometry(someCrop)),
    Case(name: "Edit's crop", source: landscape, printCrop: geometry(someCrop)),
    Case(name: "a quarter turn", source: landscape, picture: geometry(someCrop, turns: 1)),
    Case(name: "three turns, upright", source: upright, picture: geometry(turns: 3)),
    Case(name: "a flip", source: landscape, picture: geometry(flipH: true)),
    Case(name: "a flip v and a turn", source: landscape, picture: geometry(someCrop, turns: 1, flipV: true)),
    Case(name: "a straighten", source: landscape, picture: geometry(someCrop, angle: 8)),
    Case(name: "a perspective", source: landscape, picture: geometry(someCrop, vertical: 7)),
    Case(name: "a film edge", source: landscape, film: filmBox),
    Case(name: "a film edge, a turned cut, Edit's crop", source: landscape, picture: geometry(someCrop, angle: -3, flipH: true), printCrop: geometry(CropRect(x: 0.1, y: 0.2, width: 0.7, height: 0.6), angle: 2), film: filmBox),
]

/// The picture's rect at a zoom, panned to a corner (−1…1 each way), in a canvas of 1180 × 760.
let area = CGSize(width: 1180, height: 760)
func rect(_ c: Case, zoom: CGFloat, pan: CGPoint = .zero) -> CGRect {
    let s = c.shownSize, k = min(area.width / s.width, area.height / s.height) * zoom
    let w = s.width * k, h = s.height * k
    return CGRect(x: (area.width - w) / 2 + pan.x * max(w - area.width, 0) / 2, y: (area.height - h) / 2 + pan.y * max(h - area.height, 0) / 2, width: w, height: h)
}

struct Rules {
    var name = "the app's"
    var place: (Case, CGRect) -> RepairPlacement = { RepairPlacement(shown: $1, toS: $0.matrix, source: $0.source) }
    /// The pointer in S at the press, as a later move has it: the app keeps it in S.
    var pressed: (_ atPress: MaskPoint, _ press: CGPoint, _ now: RepairPlacement) -> MaskPoint = { s, _, _ in s }
    var result: (RepairMove, PixelSize, [MaskPoint]?) -> (mark: any RepairMark, allowed: Bool) = { $0.result(source: $1, inside: $2) }

    static var broken: [Rules] {
        func drop(_ name: String, _ f: @escaping (inout Case) -> Void) -> Rules {
            var r = Rules(name: name)
            r.place = { c, shown in var d = c; f(&d); return RepairPlacement(shown: shown, toS: d.matrix, source: c.source) }
            return r
        }
        var out = [drop("the crop left out") { $0.picture.crop = .full }, drop("Edit's crop left out") { $0.printCrop = .default },
                   drop("the turn left out") { $0.picture.quarterTurns = 0 }, drop("the flip left out") { $0.picture.flipH = false },
                   drop("the straighten left out") { $0.picture.angle = 0 }, drop("the perspective left out") { $0.picture.vertical = 0 },
                   drop("the film edge left out") { $0.film = nil }]
        var a = Rules(name: "the picture's rect at the fit, whatever the zoom")
        a.place = { c, _ in RepairPlacement(shown: rect(c, zoom: 1), toS: c.matrix, source: c.source) }
        var b = Rules(name: "the press kept in view points")
        b.pressed = { _, press, now in now.toSource(press) }
        var d = Rules(name: "a donor held inside the cut instead of refused")
        d.result = { m, s, q in
            var r = m.result(source: s, inside: q)
            if !r.allowed { r.mark.shift = m.base.shift; r.allowed = true }
            return r
        }
        var e = Rules(name: "half a view point off")
        e.place = { c, shown in RepairPlacement(shown: shown.offsetBy(dx: 0.5, dy: 0), toS: c.matrix, source: c.source) }
        out += [a, b, d, e]
        return out
    }
}

func apart(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

func checks(_ c: inout Checker, _ r: Rules) {
    var worst: (CGFloat, CGFloat) = (0, 0)
    for k in cases {
        for (zoom, pan) in [(1, CGPoint.zero), (2.7, CGPoint(x: 0.3, y: -0.4)), (9, CGPoint(x: -1, y: -1)), (9, CGPoint(x: 1, y: 1)), (9, CGPoint(x: 1, y: -1))] as [(CGFloat, CGPoint)] {
            let shown = rect(k, zoom: zoom, pan: pan), place = r.place(k, shown)
            var off: CGFloat = 0, trip: CGFloat = 0
            for i in 0...6 { for j in 0...6 {
                let v = CGPoint(x: area.width * CGFloat(i) / 6, y: area.height * CGFloat(j) / 6)
                let n = CGPoint(x: (v.x - shown.minX) / shown.width, y: (v.y - shown.minY) / shown.height)
                let t = k.truth(n), s = MaskPoint(Double(t.x), Double(t.y))
                off = max(off, apart(place.toView(s), v))
                trip = max(trip, apart(place.toView(place.toSource(v)), v))
                let back = place.toSource(place.toView(s))
                trip = max(trip, CGFloat(hypot((back.x - s.x) * Double(shown.width), (back.y - s.y) * Double(shown.height))))
            } }
            worst = (max(worst.0, off), max(worst.1, trip))
            c.expect(off < 0.01, "\(k.name) at \(zoom)x: a point of the photograph is drawn where the canvas shows it (\(off) points off)")
            c.expect(trip < 0.001, "\(k.name) at \(zoom)x: view → S → view (\(trip) points)")
        }
        // A drag, with the picture zoomed and panned under it: the repair is under the pointer again at the next move.
        let before = r.place(k, rect(k, zoom: 1)), after = r.place(k, rect(k, zoom: 3, pan: CGPoint(x: 0.2, y: 0.1)))
        let truthAfter = RepairPlacement(shown: rect(k, zoom: 3, pan: CGPoint(x: 0.2, y: 0.1)), toS: k.matrix, source: k.source)
        let n = CGPoint(x: 0.42, y: 0.55), press = CGPoint(x: rect(k, zoom: 1).minX + n.x * rect(k, zoom: 1).width, y: rect(k, zoom: 1).minY + n.y * rect(k, zoom: 1).height)
        let at = k.truth(n), spot = RepairSpot(centre: MaskPoint(Double(at.x), Double(at.y)), radius: 0.004, shift: RepairShift(0.03, 0.01), mode: .clone)
        let inside = RepairPass.inside(picture: k.picture, source: k.source)
        let from = r.pressed(before.toSource(press), press, after)
        let still = r.result(RepairMove(base: spot, grip: .destination, from: before.toSource(press), now: before.toSource(press)), k.source, inside)
        c.expect((still.mark as? RepairSpot)?.centre == spot.centre, "\(k.name): a zoom under a pressed pointer does not move the repair in S")
        let to = CGPoint(x: area.width * 0.55, y: area.height * 0.47)
        let moved = r.result(RepairMove(base: spot, grip: .destination, from: from, now: after.toSource(to)), k.source, inside)
        if let m = moved.mark as? RepairSpot {
            c.expect(apart(truthAfter.toView(m.centre), to) < 0.05, "\(k.name): after a zoom mid-drag the repair is under the pointer (\(apart(truthAfter.toView(m.centre), to)) points off)")
            c.expect(m.shift == spot.shift && moved.allowed, "\(k.name): its donor moves with it")
        }
        // Its donor, dragged by its handle.
        let hold = before.shape(.init(spot), by: spot.shift!).anchor
        c.expect(before.grip(hold, of: .init(spot), body: false) == .donor && before.grip(press, of: .init(spot), body: false) == .destination,
                 "\(k.name): the pointer on each handle has that half")
        let donor = r.result(RepairMove(base: spot, grip: .donor, from: r.pressed(before.toSource(hold), hold, after), now: after.toSource(to)), k.source, inside)
        let drawn = truthAfter.shape(.init(donor.mark), by: donor.mark.shift!).anchor
        // Kept to whole pixels of the photograph: half of one, as drawn here.
        let pixel = truthAfter.viewPerMetric(at: spot.centre) / CGFloat(max(k.source.width, k.source.height))
        c.expect(apart(drawn, to) < 0.75 * pixel + 0.05 && (donor.mark as? RepairSpot)?.centre == spot.centre, "\(k.name): the donor is under the pointer (\(apart(drawn, to)) points off), the repair where it was")
    }
    if !c.quiet { print(String(format: "  %d geometries at 5 viewports: worst %.6f points from the picture, round trip %.6f", cases.count, worst.0, worst.1)) }

    // Refused where the pointer has it.
    let k = cases[2], place = r.place(k, rect(k, zoom: 1)), inside = RepairPass.inside(picture: k.picture, source: k.source)
    let spot = RepairSpot(centre: MaskPoint(0.5, 0.45), radius: 0.01, shift: RepairShift(0.05, 0), mode: .clone)
    let over = MaskPoint(0.81, 0.45)   // past the cut's right edge, x 0.8
    let refused = r.result(RepairMove(base: spot, grip: .donor, from: place.moved(spot.centre, by: spot.shift!), now: over), k.source, inside)
    c.expect(!refused.allowed && apart(place.shape(.init(refused.mark), by: refused.mark.shift!).anchor, place.toView(over)) < 0.1,
             "a donor over the cut is refused, and drawn where the pointer has it")
    let line = RepairLine(points: [MaskPoint(0.5, 0.4), MaskPoint(0.6, 0.45)], radius: 0.002)
    let off = r.result(RepairMove(base: line, grip: .destination, from: MaskPoint(0.5, 0.4), now: MaskPoint(0.95, 0.4)), k.source, inside)
    c.expect(!off.allowed, "a line dragged off the photograph is refused, not folded at its edge")
    var held = spot; held.shift = RepairShift(0.4, 0)
    let away = r.result(RepairMove(base: held, grip: .destination, from: held.centre, now: MaskPoint(0.45, 0.45)), k.source, inside)
    c.expect(away.allowed, "a repair whose donor a crop has since cut off may still be moved")
    // A line's handle is the middle of its length; a hit is the last made on top.
    let bent = RepairShape(points: [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0), CGPoint(x: 10, y: 30)], radius: 2)
    c.expect(apart(bent.anchor, CGPoint(x: 10, y: 10)) < 1e-9, "a line's handle is the middle of its length")
    var layer = RepairLayer()
    layer.spots = [RepairSpot(centre: MaskPoint(0.5, 0.45), radius: 0.01, made: 2), RepairSpot(centre: MaskPoint(0.503, 0.45), radius: 0.01, made: 1)]
    c.expect(place.hit(place.toView(MaskPoint(0.501, 0.45)), in: layer) == layer.spots[0].id && place.hit(place.toView(MaskPoint(0.6, 0.6)), in: layer) == nil,
             "a click picks the last made of two under it, and nothing on bare picture")
}

@main
enum Main {
    static func main() {
        if CommandLine.arguments.contains("--self-test") {
            var caught = 0
            for rule in Rules.broken {
                var c = Checker(quiet: true)
                checks(&c, rule)
                if c.failed == 0 { print("  NOT CAUGHT: \(rule.name)") } else { caught += 1 }
            }
            print("repair place self-test: \(caught) of \(Rules.broken.count) broken rules caught")
            exit(caught == Rules.broken.count ? 0 : 1)
        }
        var c = Checker()
        checks(&c, Rules())
        print("repair place checks: \(c.passed) passed, \(c.failed) failed")
        exit(c.failed == 0 ? 0 : 1)
    }
}
