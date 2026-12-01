//  print_layout_selftest.swift — Print Layout's plan, its sheet and its recipes, checked on this Mac with no app
//  (DESIGN 2.5.0 §8.2; docs/rfc/2026-11-22-print-layout.md, Verification).
//
//      print_layout_selftest              # every check
//      print_layout_selftest --self-test  # each broken rule below must be caught
//      print_layout_selftest --measure    # the largest sheets' peak footprint, each in a process of its own
//
//  - **The plan** (`Model/PrintLayout.swift`, `PrintSheetPlan.make`): inch and centimetre conversions; the RFC's
//    8 × 10 in at 300 PPI (2,400 × 3,000 px) with a 0.25 in border (75 px), and the same at 600; exact margins at two
//    PPIs, unequal margins; portrait, landscape and Auto; Fit and Fill; every place of the 3 × 3; a picture of every
//    shape; margins and border that add to more than the sheet (refused, every value kept); zero and absurd values; a
//    sheet larger than this Mac makes. Over a grid of layouts, **every edge is its millimetres rounded once** and every
//    width the difference of two edges — what a plan that rounds widths instead breaks.
//  - **The sheet** (`Engine/PrintSheetComposer.swift` through `Engine/ExportWriter.swift`): a picture laid on its sheet
//    and written as a 16-bit TIFF and an 8-bit JPEG at two PPIs, read back by ImageIO: its pixels, its resolution tag,
//    its profile; every pixel outside the picture's rectangle paper white (the TIFF to the pixel, at the plan's very
//    edges), the picture's region the picture scaled to its place (to the bit where no scaling is needed), Fill's cut
//    where the position says.
//  - **The recipes** (`Services/PrintRecipeStore.swift`): the three the app comes with; saved, renamed, updated,
//    deleted and reopened; a refused layout kept as it was typed; an entry of a newer layout and a damaged one held and
//    written back as read; a field this build does not know kept; a newer file left alone; a file that is not JSON
//    copied aside; a write that fails leaving the file as it was; nothing written into export-recipes.json.

import CoreGraphics
import Foundation
import ImageIO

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

let inch = PrintMeasure.mmPerInch
let limit = 120.0

// MARK: - the plan

/// The plan under test, so a broken one can be put in its place.
struct PlanRules {
    var name = "the app's"
    var plan: (PrintLayout, PixelSize, Double) -> PrintSheetPlan = { PrintSheetPlan.make($0, picture: $1, limitMegapixels: $2) }

    /// Each box of a plan, rebuilt by rounding its width (and its left edge) on their own.
    static func roundingWidths(_ p: PrintSheetPlan) -> PrintSheetPlan {
        var q = p
        func px(_ mm: Double) -> Int { PrintMeasure.pixels(mm, ppi: p.ppi) }
        func box(_ a: PrintSheetPlan.Area) -> PrintSheetPlan.Box {
            let x = px(a.x), y = px(a.y)
            return .init(minX: x, minY: y, maxX: x + px(a.width), maxY: y + px(a.height))
        }
        q.cell = box(p.cellMM); q.area = box(p.areaMM)
        if !p.placed.isEmpty { q.placed = box(p.placedMM) }
        q.picture = .init(minX: max(q.placed.minX, q.area.minX), minY: max(q.placed.minY, q.area.minY),
                          maxX: min(q.placed.maxX, q.area.maxX), maxY: min(q.placed.maxY, q.area.maxY))
        if p.placed.isEmpty { q.picture = p.picture }
        return q
    }

    static let broken: [PlanRules] = [
        PlanRules(name: "widths rounded instead of edges", plan: { roundingWidths(PrintSheetPlan.make($0, picture: $1, limitMegapixels: $2)) }),
        PlanRules(name: "Auto never turns the sheet", plan: { l, p, m in
            var l = l; if l.orientation == .auto { l.orientation = .portrait }
            return PrintSheetPlan.make(l, picture: p, limitMegapixels: m)
        }),
        PlanRules(name: "Fill laid as Fit", plan: { l, p, m in var l = l; l.placement = .fit; return PrintSheetPlan.make(l, picture: p, limitMegapixels: m) }),
        PlanRules(name: "the 3 × 3 ignored (always the centre)", plan: { l, p, m in var l = l; l.position = .centre; return PrintSheetPlan.make(l, picture: p, limitMegapixels: m) }),
        PlanRules(name: "the PPI ignored (always 300)", plan: { l, p, m in var l = l; l.ppi = 300; return PrintSheetPlan.make(l, picture: p, limitMegapixels: m) }),
        PlanRules(name: "the border ignored", plan: { l, p, m in var l = l; l.borderMM = 0; return PrintSheetPlan.make(l, picture: p, limitMegapixels: m) }),
        PlanRules(name: "left and right margins swapped", plan: { l, p, m in
            var l = l; (l.margins.left, l.margins.right) = (l.margins.right, l.margins.left)
            return PrintSheetPlan.make(l, picture: p, limitMegapixels: m)
        }),
        PlanRules(name: "top and bottom margins swapped (y up)", plan: { l, p, m in
            var l = l; (l.margins.top, l.margins.bottom) = (l.margins.bottom, l.margins.top)
            return PrintSheetPlan.make(l, picture: p, limitMegapixels: m)
        }),
        PlanRules(name: "no room not refused", plan: { l, p, m in
            var q = PrintSheetPlan.make(l, picture: p, limitMegapixels: m)
            if q.refusal == .noRoom { q.refusal = nil }
            return q
        }),
        PlanRules(name: "a sheet past this Mac's limit not refused", plan: { l, p, _ in PrintSheetPlan.make(l, picture: p, limitMegapixels: .infinity) }),
        PlanRules(name: "a refused layout reset to the default", plan: { l, p, m in
            let q = PrintSheetPlan.make(l, picture: p, limitMegapixels: m)
            guard q.refusal != nil else { return q }
            var r = PrintSheetPlan.make(PrintLayout(), picture: p, limitMegapixels: m)
            r.refusal = q.refusal
            return r
        }),
        PlanRules(name: "the picture enlarged as if it had the pixels (no effective PPI)", plan: { l, p, m in
            PrintSheetPlan.make(l, picture: PixelSize(width: max(p.width, 1) * 100, height: max(p.height, 1) * 100), limitMegapixels: m)
        }),
    ]
}

/// Every edge of every box the plan's millimetres rounded once; every width the difference of two edges.
func edgesChecks(_ c: inout Checker, _ p: PrintSheetPlan, _ what: String) {
    func px(_ mm: Double) -> Int { PrintMeasure.pixels(mm, ppi: p.ppi) }
    func same(_ b: PrintSheetPlan.Box, _ a: PrintSheetPlan.Area) -> Bool {
        b.minX == px(a.x) && b.minY == px(a.y) && b.maxX == px(a.maxX) && b.maxY == px(a.maxY)
    }
    c.expect(p.sheet.width == px(p.sheetMM.width) && p.sheet.height == px(p.sheetMM.height), "\(what): the sheet is its millimetres rounded")
    c.expect(same(p.cell, p.cellMM), "\(what): the cell's four edges are its millimetres rounded once (\(p.cell))")
    c.expect(same(p.area, p.areaMM), "\(what): the area's four edges are its millimetres rounded once (\(p.area))")
    guard p.refusal == nil else { return }
    c.expect(same(p.placed, p.placedMM), "\(what): the picture's four edges are its millimetres rounded once (\(p.placed))")
    // Margins, border and picture add up to the sheet: each piece runs from one edge to the next.
    let left = p.cell.minX, border = p.area.minX - p.cell.minX, right = p.sheet.width - p.cell.maxX
    c.expect(left + border + p.area.width + (p.cell.maxX - p.area.maxX) + right == p.sheet.width, "\(what): margins, border and area add up to the sheet")
    c.expect(left == px(p.layout.margins.left) && p.sheet.height - p.cell.maxY == p.sheet.height - px(p.sheetMM.height - p.layout.margins.bottom),
             "\(what): the left margin is its millimetres in pixels, the bottom the sheet's edge less it")
    c.expect(p.picture.minX >= p.area.minX && p.picture.maxX <= p.area.maxX && p.picture.minY >= p.area.minY && p.picture.maxY <= p.area.maxY,
             "\(what): the picture is inside the area (\(p.picture) in \(p.area))")
    c.expect(p.picture.minX >= 0 && p.picture.maxX <= p.sheet.width && p.picture.minY >= 0 && p.picture.maxY <= p.sheet.height, "\(what): on the sheet")
    let r = Double(p.source.width) / Double(p.source.height), got = Double(p.placed.width) / Double(p.placed.height)
    c.expect(abs(got - r) <= r * (2.0 / Double(min(p.placed.width, p.placed.height))) + 1e-9,
             "\(what): the picture keeps its shape (\(p.placed.width) × \(p.placed.height) for \(p.source.text))")
}

func planChecks(_ c: inout Checker, _ rules: PlanRules) {
    let plan = rules.plan
    // Conversions: inches and centimetres, the one rounding.
    c.expect(PrintMeasure.pixels(8 * inch, ppi: 300) == 2400 && PrintMeasure.pixels(10 * inch, ppi: 300) == 3000, "8 × 10 in at 300 PPI is 2,400 × 3,000")
    c.expect(PrintMeasure.pixels(0.25 * inch, ppi: 300) == 75 && PrintMeasure.pixels(0.25 * inch, ppi: 600) == 150, "0.25 in is 75 px at 300 PPI, 150 at 600")
    c.expect(PrintMeasure.pixels(25.4, ppi: 300) == 300 && PrintMeasure.pixels(10, ppi: 254) == 100, "1 in at 300 is 300 px; 1 cm at 254 PPI is 100")
    c.expect(PrintMeasure.text(12.7, .inch) == "0.5" && PrintMeasure.text(12.7, .cm) == "1.27", "12.7 mm is written 0.5 in and 1.27 cm")

    let landscape = PixelSize(width: 6000, height: 4000), portrait = PixelSize(width: 4000, height: 6000)

    // The RFC's example: 8 × 10 in at 300 PPI, a 0.25 in border, no margin; and at 600.
    for ppi in [300, 600] {
        var l = PrintLayout(paper: .in8x10, margins: .init(all: 0), unit: .inch)
        l.borderMM = 0.25 * inch; l.ppi = ppi; l.placement = .fill; l.orientation = .portrait
        let p = plan(l, portrait, limit)
        let k = ppi / 300
        c.expect(p.sheet == PixelSize(width: 2400 * k, height: 3000 * k), "8 × 10 in at \(ppi) PPI is \(2400 * k) × \(3000 * k) (got \(p.sheet.text))")
        c.expect(p.area.minX == 75 * k && p.area.minY == 75 * k && p.sheet.width - p.area.maxX == 75 * k && p.sheet.height - p.area.maxY == 75 * k,
                 "a 0.25 in border is \(75 * k) px on each side at \(ppi) PPI (area \(p.area))")
        c.expect(p.picture == p.area, "Fill: the picture covers what the border leaves (\(p.picture))")
        edgesChecks(&c, p, "8 × 10 in at \(ppi)")
    }
    // Exact margins at two PPIs: 0.5 in all round.
    for ppi in [300, 600] {
        var l = PrintLayout(paper: .letter, margins: .init(all: 0.5 * inch), unit: .inch); l.ppi = ppi; l.orientation = .portrait
        let p = plan(l, portrait, limit)
        let m = 150 * ppi / 300
        c.expect(p.sheet == PixelSize(width: 2550 * ppi / 300, height: 3300 * ppi / 300), "Letter at \(ppi) PPI is 8.5 × 11 in in pixels (\(p.sheet.text))")
        c.expect(p.cell.minX == m && p.cell.minY == m && p.sheet.width - p.cell.maxX == m && p.sheet.height - p.cell.maxY == m,
                 "0.5 in margins are \(m) px each at \(ppi) PPI (cell \(p.cell))")
    }
    // Unequal margins: top 10, left 15, bottom 25, right 5 mm on A4 at 300.
    do {
        var l = PrintLayout(paper: .a4, margins: .init(top: 10, left: 15, bottom: 25, right: 5)); l.orientation = .portrait
        let p = plan(l, landscape, limit)
        c.expect(p.sheet == PixelSize(width: 2480, height: 3508), "A4 at 300 PPI is 2,480 × 3,508 (\(p.sheet.text))")
        c.expect(p.cell == .init(minX: 177, minY: 118, maxX: 2421, maxY: 3213), "unequal margins: the cell is 177, 118 to 2,421, 3,213 (\(p.cell))")
        c.expect(p.paperLine == "A4 · 210 × 297 mm · 2,480 × 3,508 px", "the paper's line (\(p.paperLine))")
        edgesChecks(&c, p, "A4 unequal margins")
    }
    // Portrait, landscape and Auto.
    do {
        var l = PrintLayout(paper: .a4)
        c.expect(plan(l, landscape, limit).landscape && plan(l, landscape, limit).sheet == PixelSize(width: 3508, height: 2480), "Auto turns the sheet to a landscape picture")
        c.expect(!plan(l, portrait, limit).landscape, "Auto keeps the sheet upright for a portrait picture")
        c.expect(!plan(l, PixelSize(width: 3000, height: 3000), limit).landscape, "Auto keeps a square picture's sheet upright")
        l.orientation = .portrait
        c.expect(!plan(l, landscape, limit).landscape, "Portrait holds the sheet upright under a landscape picture")
        l.orientation = .landscape
        c.expect(plan(l, portrait, limit).landscape, "Landscape lays the sheet down under a portrait picture")
        var custom = PrintLayout(paper: .custom); custom.customWidthMM = 300; custom.customHeightMM = 100; custom.orientation = .portrait
        let cp = plan(custom, landscape, limit)
        c.expect(cp.sheetMM.width == 100 && cp.sheetMM.height == 300, "a custom 300 × 100 mm is turned upright under Portrait")
    }
    // Fit and Fill, and every place of the 3 × 3.
    do {
        var l = PrintLayout(paper: .in8x10, margins: .init(all: 10), unit: .inch); l.orientation = .portrait; l.borderMM = 5
        // A landscape picture on an upright sheet: Fit leaves room above and below.
        for pos in PrintLayout.Position.all {
            l.position = pos; l.placement = .fit
            let p = plan(l, landscape, limit)
            edgesChecks(&c, p, "Fit at \(pos.column),\(pos.row)")
            c.expect(p.picture == p.placed, "Fit: the whole picture is on the sheet")
            c.expect(p.picture.minX == p.area.minX && p.picture.maxX == p.area.maxX, "Fit at \(pos.column),\(pos.row): the picture spans the area's width")
            let above = p.picture.minY - p.area.minY, below = p.area.maxY - p.picture.maxY
            switch pos.row {
            case 0: c.expect(above == 0 && below > 0, "Fit, top row: the picture at the area's top (\(above), \(below))")
            case 2: c.expect(below == 0 && above > 0, "Fit, bottom row: the picture at the area's bottom (\(above), \(below))")
            default: c.expect(abs(above - below) <= 1 && above > 0, "Fit, middle row: the picture centred (\(above), \(below))")
            }
            l.placement = .fill
            let f = plan(l, landscape, limit)
            edgesChecks(&c, f, "Fill at \(pos.column),\(pos.row)")
            c.expect(f.picture == f.area, "Fill at \(pos.column),\(pos.row): the area covered")
            c.expect(f.placed.minY == f.area.minY && f.placed.maxY == f.area.maxY && f.placed.width > f.area.width, "Fill: the picture's height is the area's, its width cut")
            let leftCut = f.area.minX - f.placed.minX, rightCut = f.placed.maxX - f.area.maxX
            switch pos.column {
            case 0: c.expect(leftCut == 0 && rightCut > 0, "Fill, left column: the picture's left kept (\(leftCut), \(rightCut))")
            case 2: c.expect(rightCut == 0 && leftCut > 0, "Fill, right column: the picture's right kept (\(leftCut), \(rightCut))")
            default: c.expect(abs(leftCut - rightCut) <= 1, "Fill, middle column: cut evenly (\(leftCut), \(rightCut))")
            }
            let expected = 1 - f.areaMM.width / (f.areaMM.height * 1.5)
            c.expect(abs(f.cutWidth - expected) < 1e-9 && f.cutHeight == 0 && f.cutLine?.contains("width") == true,
                     "Fill says the share of the width it cuts (\(f.cutWidth), \(f.cutLine ?? "none"))")
        }
        l.placement = .fit; l.position = .centre
        c.expect(plan(l, landscape, limit).cutLine == nil, "Fit cuts nothing and says nothing of it")
    }
    // A picture of every shape, on two sheets, at two PPIs.
    let shapes = [PixelSize(width: 3000, height: 3000), PixelSize(width: 6000, height: 4000), PixelSize(width: 4000, height: 6000),
                  PixelSize(width: 1920, height: 1080), PixelSize(width: 6500, height: 2400), PixelSize(width: 1000, height: 3000),
                  PixelSize(width: 4, height: 3), PixelSize(width: 8256, height: 5504)]
    for shape in shapes {
        for paper in [PrintLayout.Paper.a4, .in4x6, .in13x19] {
            for ppi in [240, 300, 360] {
                for placement in PrintLayout.Placement.allCases {
                    var l = PrintLayout(paper: paper, margins: .init(top: 7.3, left: 12.1, bottom: 9.9, right: 4.45)); l.borderMM = 3.33
                    l.ppi = ppi; l.placement = placement
                    let p = plan(l, shape, limit)
                    c.expect(p.refusal == nil, "\(shape.text) on \(paper.rawValue) at \(ppi) \(placement.rawValue) can be made")
                    edgesChecks(&c, p, "\(shape.text) on \(paper.rawValue) at \(ppi) \(placement.rawValue)")
                }
            }
        }
    }
    // An absurd shape: a line of a picture. Either placed inside the area, or refused; never outside.
    for shape in [PixelSize(width: 40000, height: 1), PixelSize(width: 1, height: 40000)] {
        let p = plan(PrintLayout(paper: .a4), shape, limit)
        c.expect(p.refusal == .noRoom || (p.picture.minX >= p.area.minX && p.picture.maxY <= p.area.maxY), "a \(shape.text) picture is placed inside the area or refused")
    }
    // Fill on an extreme panorama (2026-11-25): the composer scales the whole picture to its place before it cuts it
    // (`PrintSheetComposer`), so a 10:1 picture on 13 × 19 in at 600 PPI asked for a 72,340 × 7,234 px buffer, about
    // 4 GB at 16 bits. Past this Mac's limit it is refused and said; where the picture lands is the plan's as before.
    do {
        var l = PrintLayout(paper: .in13x19); l.ppi = 600; l.placement = .fill
        let wide = PixelSize(width: 10000, height: 1000)
        let p = plan(l, wide, limit)
        c.expect(p.placed.size.megapixels > limit, "the 10:1 picture's whole place is past the limit (\(p.placed.size.text))")
        c.expect(p.refusal != nil && p.refusal?.text.contains("Fit") == true && p.refusal?.text.contains("\(Int(limit)) MP") == true,
                 "Fill that would scale the picture past this Mac's limit is refused, and says to choose Fit (\(p.refusal?.text ?? "none"))")
        var fit = l; fit.placement = .fit
        c.expect(plan(fit, wide, limit).refusal == nil, "the same picture and sheet with Fit can be made")
        var lower = l; lower.ppi = 150
        let low = plan(lower, wide, limit)
        c.expect(low.refusal == nil && low.placed.size.megapixels <= limit, "and Fill at 150 PPI, inside the limit, can be made (\(low.placed.size.text))")
        // Where it lands is not changed by the refusal: the same boxes as the plan at a limit it is inside.
        let unbounded = plan(l, wide, 10_000)
        c.expect(unbounded.refusal == nil && unbounded.placed == p.placed && unbounded.picture == p.picture && unbounded.area == p.area,
                 "the refused plan's boxes are where the picture would land (\(p.placed) against \(unbounded.placed))")
        // Fill on ordinary pictures at 600 PPI on the largest paper is untouched: 3:2, 4:3, 1:1, 16:9 and 2:1.
        for shape in [PixelSize(width: 6000, height: 4000), PixelSize(width: 4000, height: 3000), PixelSize(width: 3000, height: 3000),
                      PixelSize(width: 1920, height: 1080), PixelSize(width: 8000, height: 4000)] {
            c.expect(plan(l, shape, limit).refusal == nil, "Fill of a \(shape.text) picture on 13 × 19 in at 600 PPI can be made")
        }
    }
    // The picture with fewer pixels than its place asks: drawn at its own, and said.
    do {
        var l = PrintLayout(paper: .a4); l.orientation = .portrait
        let p = plan(l, PixelSize(width: 1200, height: 800), limit)
        c.expect(p.needed == p.placed.size && p.placed.width == 2244, "the place asks 2,244 px of the picture's width (\(p.placed.size.text))")
        c.expect(p.effectivePPI == 160, "1,200 px over 2,244 at 300 PPI prints at 160 PPI (got \(p.effectivePPI.map(String.init) ?? "none"))")
        c.expect(p.isShort && p.pictureLine.contains("160 PPI") && p.pictureLine.contains("fewer pixels than 300 PPI"), "the line says so (\(p.pictureLine))")
        c.expect(plan(l, PixelSize(width: 6000, height: 4000), limit).effectivePPI == nil, "a picture with the pixels prints at the PPI asked")
    }
    // Refused: margins and border that add to more than the sheet; every value kept.
    do {
        var l = PrintLayout(paper: .a4, margins: .init(top: 10, left: 120, bottom: 10, right: 95)); l.orientation = .portrait
        var p = plan(l, landscape, limit)
        c.expect(p.refusal == .noRoom, "margins of 120 and 95 mm on a 210 mm sheet are refused (\(String(describing: p.refusal)))")
        c.expect(p.layout.margins == l.margins && p.layout.paper == .a4, "a refused layout keeps every value (\(p.layout.margins))")
        l.margins = .init(all: 10); l.borderMM = 50
        p = plan(l, landscape, limit)
        c.expect(p.refusal == nil, "a 50 mm border inside 10 mm margins on A4 leaves room")
        l.margins = .init(top: 10, left: 55, bottom: 10, right: 55); l.borderMM = 50
        p = plan(l, landscape, limit)
        c.expect(p.refusal == .noRoom && p.layout.borderMM == 50 && p.layout.margins.left == 55, "margins and border adding to exactly the sheet are refused, values kept")
        c.expect(p.refusal?.text == "The margins and the border leave no room for the picture.", "the refusal in the design's words")
    }
    // Zero and absurd values.
    do {
        var l = PrintLayout(paper: .a4, margins: .init(all: 0)); l.orientation = .portrait
        let p = plan(l, portrait, limit)
        c.expect(p.cell == .init(minX: 0, minY: 0, maxX: p.sheet.width, maxY: p.sheet.height), "no margins: the cell is the sheet")
        l.margins = .init(top: .nan, left: -5, bottom: 1e12, right: .infinity)
        let h = l.held
        c.expect(h.margins.top == 10 && h.margins.left == 0 && h.margins.bottom == 1000 && h.margins.right == 10, "margins held: NaN and ∞ to 10, −5 to 0, 10¹² to 1 m (\(h.margins))")
        c.expect(plan(l, portrait, limit).refusal == .noRoom, "a metre of margin is refused")
        var z = PrintLayout(paper: .custom); z.customWidthMM = 0; z.customHeightMM = -3; z.ppi = 0; z.borderMM = 999
        c.expect(z.held.customWidthMM == 1 && z.held.customHeightMM == 1 && z.held.ppi == 72 && z.held.borderMM == 50, "custom 0 × −3 mm held to 1 mm, PPI 0 to 72, border 999 to 50")
        var big = PrintLayout(paper: .custom); big.customWidthMM = 1e9; big.customHeightMM = 1e9; big.ppi = 99_999
        let bp = plan(big, portrait, limit)
        c.expect(bp.layout.ppi == 1200 && bp.layout.customWidthMM == 10_000, "absurd custom paper and PPI held to 10 m and 1,200")
        if case .tooLarge? = bp.refusal { c.expect(true, "") } else { c.expect(false, "a 10 m sheet at 1,200 PPI is refused as too large (\(String(describing: bp.refusal)))") }
        c.expect(plan(PrintLayout(), PixelSize(width: 0, height: 0), limit).refusal == .noPicture, "no picture: refused, said")
    }
    // The largest sheets: 13 × 19 in at 600 PPI is made, at 1,200 it is past this Mac's 120 MP.
    do {
        var l = PrintLayout(paper: .in13x19, unit: .inch); l.ppi = 600
        let p = plan(l, landscape, limit)
        c.expect(p.refusal == nil && p.sheet == PixelSize(width: 11400, height: 7800), "13 × 19 in at 600 PPI is 11,400 × 7,800, under the limit (\(p.sheet.text))")
        l.ppi = 1200
        let q = plan(l, landscape, limit)
        if case .tooLarge(let mp, let lim)? = q.refusal {
            c.expect(Int(mp.rounded()) == 356 && lim == 120 && q.refusal!.text.contains("356 MP"), "13 × 19 in at 1,200 PPI: refused, 356 MP over 120 (\(q.refusal!.text))")
        } else { c.expect(false, "13 × 19 in at 1,200 PPI is refused as too large") }
        var a3 = PrintLayout(paper: .a3Plus); a3.ppi = 300
        c.expect(plan(a3, portrait, limit).sheet == PixelSize(width: 3886, height: 5705), "A3+ at 300 PPI is 3,886 × 5,705 (\(plan(a3, portrait, limit).sheet.text))")
    }
    // Every paper is its named size.
    let named: [(PrintLayout.Paper, Double, Double)] = [(.a5, 148, 210), (.a4, 210, 297), (.a3, 297, 420), (.a3Plus, 329, 483),
        (.letter, 8.5 * inch, 11 * inch), (.legal, 8.5 * inch, 14 * inch), (.tabloid, 11 * inch, 17 * inch), (.in4x6, 4 * inch, 6 * inch),
        (.in5x7, 5 * inch, 7 * inch), (.in8x10, 8 * inch, 10 * inch), (.in11x14, 11 * inch, 14 * inch), (.in13x19, 13 * inch, 19 * inch)]
    for (paper, w, h) in named {
        var l = PrintLayout(paper: paper); l.orientation = .portrait
        let p = plan(l, portrait, limit)
        c.expect(abs(p.sheetMM.width - w) < 1e-9 && abs(p.sheetMM.height - h) < 1e-9, "\(paper.rawValue) is \(w) × \(h) mm")
    }
    c.expect(PrintLayout.Paper.allCases.count == 13, "twelve papers and Custom, as drawn")
}

// MARK: - the sheet

/// A picture of `size` in `space`, at `bits`: a pattern with no white in it, so the sheet's white is the paper's.
func picture(_ size: PixelSize, bits: Int, space: CGColorSpace) -> CGImage {
    let bpp = bits / 2, rb = size.width * bpp
    let data = NSMutableData(length: rb * size.height)!
    let p = data.mutableBytes
    for y in 0..<size.height {
        for x in 0..<size.width {
            let r = 0.05 + 0.85 * Double(x) / Double(max(size.width - 1, 1))
            let g = 0.05 + 0.85 * Double(y) / Double(max(size.height - 1, 1))
            let b = 0.1 + 0.6 * Double((x * 7 + y * 13) % 97) / 96
            let o = y * rb + x * bpp
            if bits == 16 {
                let q = p.advanced(by: o).assumingMemoryBound(to: UInt16.self)
                q[0] = UInt16(r * 65535); q[1] = UInt16(g * 65535); q[2] = UInt16(b * 65535); q[3] = 65535
            } else {
                let q = p.advanced(by: o).assumingMemoryBound(to: UInt8.self)
                q[0] = UInt8(r * 255); q[1] = UInt8(g * 255); q[2] = UInt8(b * 255); q[3] = 255
            }
        }
    }
    let order = bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0
    return CGImage(width: size.width, height: size.height, bitsPerComponent: bits, bitsPerPixel: bits * 4, bytesPerRow: rb, space: space,
                   bitmapInfo: CGBitmapInfo(rawValue: order | CGImageAlphaInfo.noneSkipLast.rawValue),
                   provider: CGDataProvider(data: data)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
}

/// `image` as RGBX of 16 bits a channel in its own space (an 8-bit image's codes × 257): what the file holds.
func rgba16(_ image: CGImage) -> [UInt16] {
    let w = image.width, h = image.height
    var out = [UInt16](repeating: 0, count: w * h * 4)
    out.withUnsafeMutableBytes { raw in
        let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 16, bytesPerRow: w * 8, space: image.colorSpace!,
                            bitmapInfo: CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    return out
}

/// The composer and the tag under test, so a broken one can be put in its place.
struct SheetRules {
    var name = "the app's"
    var compose: (CGImage, PrintSheetPlan) throws -> CGImage = { try PrintSheetComposer.compose($0, plan: $1) }
    var ppi: (PrintSheetPlan) -> Int? = { $0.ppi }

    static func shifted(_ p: PrintSheetPlan, dx: Int) -> PrintSheetPlan {
        var q = p
        q.picture.minX += dx; q.picture.maxX += dx; q.placed.minX += dx; q.placed.maxX += dx
        return q
    }

    static let broken: [SheetRules] = [
        SheetRules(name: "the picture laid a pixel off its rectangle", compose: { try PrintSheetComposer.compose($0, plan: shifted($1, dx: 1)) }),
        SheetRules(name: "the picture not scaled to its place (its own pixels, from the corner)", compose: { image, p in
            var q = p
            q.placed.maxX = q.placed.minX + image.width; q.placed.maxY = q.placed.minY + image.height
            q.picture = .init(minX: max(q.placed.minX, p.area.minX), minY: max(q.placed.minY, p.area.minY),
                              maxX: min(q.placed.maxX, p.area.maxX, p.sheet.width), maxY: min(q.placed.maxY, p.area.maxY, p.sheet.height))
            return try PrintSheetComposer.compose(image, plan: q)
        }),
        SheetRules(name: "Fill's cut always from the centre", compose: { image, p in
            var q = p
            let w = p.placed.width, h = p.placed.height
            q.placed.minX = p.area.minX - (w - p.area.width) / 2; q.placed.maxX = q.placed.minX + w
            q.placed.minY = p.area.minY - (h - p.area.height) / 2; q.placed.maxY = q.placed.minY + h
            return try PrintSheetComposer.compose(image, plan: q)
        }),
        SheetRules(name: "no resolution written", ppi: { _ in nil }),
        SheetRules(name: "the PPI asked written where the plan's is another", ppi: { $0.ppi == 300 ? 600 : 300 }),
        SheetRules(name: "the picture's profile not carried (generic RGB)", compose: { image, p in
            let sheet = try PrintSheetComposer.compose(image, plan: p)
            return sheet.copy(colorSpace: CGColorSpaceCreateDeviceRGB()) ?? sheet
        }),
        SheetRules(name: "the paper a code short of white", compose: { image, p in
            let sheet = try PrintSheetComposer.compose(image, plan: p)
            let w = sheet.width, h = sheet.height, bits = sheet.bitsPerComponent
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: bits, bytesPerRow: 0, space: sheet.colorSpace!,
                                bitmapInfo: sheet.bitmapInfo.rawValue)!
            ctx.setFillColor(CGColor(colorSpace: sheet.colorSpace!, components: [0.985, 0.985, 0.985, 1])!)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            let r = p.picture
            ctx.draw(sheet.cropping(to: CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height))!,
                     in: CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height))
            return ctx.makeImage()!
        }),
    ]
}

func sheetChecks(_ c: inout Checker, _ rules: SheetRules, scratch: URL) {
    let p3 = CGColorSpace(name: CGColorSpace.displayP3)!, proPhoto = CGColorSpace(name: CGColorSpace.rommrgb)!, srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    struct Case { var name: String; var layout: PrintLayout; var picture: PixelSize; var format: ExportRecipe.Format; var space: CGColorSpace; var exact: Bool }
    func layout(_ ppi: Int, _ placement: PrintLayout.Placement, _ pos: PrintLayout.Position = .centre) -> PrintLayout {
        var l = PrintLayout(paper: .custom, margins: .init(top: 10, left: 12.3, bottom: 21, right: 6.6))
        l.customWidthMM = 100; l.customHeightMM = 150; l.borderMM = 4.4; l.ppi = ppi; l.placement = placement; l.position = pos; l.orientation = .portrait
        return l
    }
    // The first case's picture is made exactly the size of its place: no scaling, so its region is the picture to the bit.
    let exactPlan = PrintSheetPlan.make(layout(300, .fit), picture: PixelSize(width: 900, height: 600), limitMegapixels: limit)
    let cases = [
        Case(name: "TIFF, Fit at 300 PPI, the picture its place's size", layout: layout(300, .fit), picture: exactPlan.placed.size, format: .tiff, space: proPhoto, exact: true),
        Case(name: "TIFF, Fit at 600 PPI, scaled up", layout: layout(600, .fit), picture: PixelSize(width: 900, height: 600), format: .tiff, space: p3, exact: false),
        Case(name: "TIFF, Fill at 300 PPI, left column kept", layout: layout(300, .fill, .init(column: 0, row: 1)), picture: PixelSize(width: 1500, height: 1000), format: .tiff, space: p3, exact: false),
        Case(name: "TIFF, Fill at 300 PPI, right column kept", layout: layout(300, .fill, .init(column: 2, row: 1)), picture: PixelSize(width: 1500, height: 1000), format: .tiff, space: p3, exact: false),
        Case(name: "JPEG, Fit at 300 PPI", layout: layout(300, .fit, .init(column: 1, row: 0)), picture: PixelSize(width: 2000, height: 1333), format: .jpeg, space: srgb, exact: false),
        Case(name: "JPEG, Fill at 600 PPI", layout: layout(600, .fill), picture: PixelSize(width: 3000, height: 2000), format: .jpeg, space: p3, exact: false),
    ]
    for k in cases {
        let plan = PrintSheetPlan.make(k.layout, picture: k.picture, limitMegapixels: limit)
        let image = picture(k.picture, bits: k.format.bitDepth, space: k.space)
        let url = scratch.appendingPathComponent("sheet-\(abs(k.name.hashValue)).\(k.format.fileExtension)")
        do {
            let sheet = try rules.compose(image, plan)
            try ExportWriter.write(sheet, format: k.format, quality: 100, to: url, ppi: rules.ppi(plan))
        } catch {
            c.expect(false, "\(k.name): written (\(error))"); continue
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let read = CGImageSourceCreateImageAtIndex(src, 0, nil) else { c.expect(false, "\(k.name): read back"); continue }
        c.expect(read.width == plan.sheet.width && read.height == plan.sheet.height, "\(k.name): the file is the sheet's pixels (\(read.width) × \(read.height), plan \(plan.sheet.text))")
        c.expect(ExportWriter.resolution(props) == plan.ppi, "\(k.name): tagged at \(plan.ppi) PPI (read \(ExportWriter.resolution(props).map(String.init) ?? "none"))")
        let profile = props[kCGImagePropertyProfileName] as? String
        let want = k.space.name as String?
        c.expect(read.colorSpace?.copyICCData() as Data? == k.space.copyICCData() as Data? && k.space.copyICCData() != nil,
                 "\(k.name): the profile is the picture's (\(profile ?? "none"), \(want ?? "?"))")
        guard read.width == plan.sheet.width, read.height == plan.sheet.height else { continue }
        let px = rgba16(read)
        let w = read.width
        func at(_ x: Int, _ y: Int) -> (UInt16, UInt16, UInt16) { let i = (y * w + x) * 4; return (px[i], px[i + 1], px[i + 2]) }
        func white(_ v: (UInt16, UInt16, UInt16), slack: UInt16) -> Bool { v.0 >= 65535 - slack && v.1 >= 65535 - slack && v.2 >= 65535 - slack }
        let r = plan.picture
        if k.format == .tiff {
            // Every pixel outside the picture's rectangle is paper white, to the code; every one inside is not.
            var outsideWhite = true, insideNotWhite = true
            for y in 0..<read.height {
                for x in 0..<w {
                    let inside = r.contains(x: x, y: y)
                    let v = at(x, y)
                    if !inside, !white(v, slack: 0) { outsideWhite = false }
                    if inside, white(v, slack: 600) { insideNotWhite = false }
                }
                if !outsideWhite && !insideNotWhite { break }
            }
            c.expect(outsideWhite, "\(k.name): margins and border are paper white to the pixel")
            c.expect(insideNotWhite, "\(k.name): the picture fills its rectangle to its edges (\(r))")
        } else {
            // JPEG: paper white but where the codec's blocks ring beside the picture (within one 16 px block of it).
            var farthest = 0
            for y in 0..<read.height {
                for x in 0..<w where !r.contains(x: x, y: y) {
                    let d = max(r.minX - x, x - (r.maxX - 1), r.minY - y, y - (r.maxY - 1))
                    if !white(at(x, y), slack: 257 * 2) { farthest = max(farthest, d) }
                }
            }
            c.expect(farthest <= 16, "\(k.name): margins and border are paper white (JPEG: none off white past \(farthest) px from the picture)")
            c.expect(!white(at(r.minX + 2, r.minY + 2), slack: 600) && !white(at(r.maxX - 3, r.maxY - 3), slack: 600), "\(k.name): the picture reaches its corners")
        }
        // The picture's region against the picture scaled to its place (CoreGraphics' own drawing: an independent scale).
        let placed = plan.placed
        let refCtx = CGContext(data: nil, width: placed.width, height: placed.height, bitsPerComponent: 16, bytesPerRow: placed.width * 8,
                               space: read.colorSpace!, bitmapInfo: CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue)!
        refCtx.interpolationQuality = k.exact ? .none : .high
        refCtx.draw(image, in: CGRect(x: 0, y: 0, width: placed.width, height: placed.height))
        let ref = refCtx.data!.assumingMemoryBound(to: UInt16.self)
        var diff = 0.0, n = 0, worst = 0
        for y in stride(from: r.minY, to: r.maxY, by: k.exact ? 1 : 3) {
            for x in stride(from: r.minX, to: r.maxX, by: k.exact ? 1 : 3) {
                let s = at(x, y)
                let ri = ((y - placed.minY) * placed.width + (x - placed.minX)) * 4
                // Blue's pattern is a fine one, which two good resamplers make differently: held only where no scale is made.
                let pairs = [(Int(s.0), Int(ref[ri])), (Int(s.1), Int(ref[ri + 1]))] + (k.exact ? [(Int(s.2), Int(ref[ri + 2]))] : [])
                for (a, b) in pairs {
                    let d = abs(a - b); diff += Double(d); worst = max(worst, d); n += 1
                }
            }
        }
        let mean = diff / Double(max(n, 1)) / 257
        if k.exact {
            c.expect(worst == 0, "\(k.name): the picture's region is the picture, to the bit (worst \(worst))")
        } else {
            c.expect(mean < (k.format == .jpeg ? 2.5 : 1.0), "\(k.name): the picture's region is the picture scaled to its place (mean \(String(format: "%.2f", mean)) codes)")
        }
    }
    // Nothing half-written beside the files.
    let left = ((try? FileManager.default.contentsOfDirectory(atPath: scratch.path)) ?? []).filter { $0.hasPrefix(".") }
    c.expect(left.isEmpty, "nothing half-written is left beside the sheets (\(left))")
    // A refused plan is never composed.
    var bad = PrintLayout(paper: .a4, margins: .init(all: 200))
    bad.ppi = 300
    let refused = PrintSheetPlan.make(bad, picture: PixelSize(width: 600, height: 400), limitMegapixels: limit)
    c.expect((try? PrintSheetComposer.compose(picture(PixelSize(width: 60, height: 40), bits: 8, space: srgb), plan: refused)) == nil, "a refused plan is not composed")
}

// MARK: - the recipes

@MainActor
func storeChecks(_ c: inout Checker, scratch: URL) {
    let fm = FileManager.default
    func fresh(_ name: String) -> URL {
        let d = scratch.appendingPathComponent(name, isDirectory: true)
        try? fm.removeItem(at: d)
        try! fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent(PrintRecipeStore.fileName)
    }
    func object(_ url: URL) -> [String: Any]? { (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }

    // The three the app comes with, and nothing written until something changes.
    var url = fresh("built-in")
    var s = PrintRecipeStore(url: url)
    c.expect(s.recipes.map(\.name) == ["A4", "Letter", "8 × 10 in"], "the app comes with A4, Letter and 8 × 10 in (\(s.recipes.map(\.name)))")
    c.expect(s.recipes.allSatisfy { $0.layout.margins == .init(all: 10) && $0.layout.borderMM == 0 }, "each with 10 mm margins and no border")
    c.expect(s.recipes.map(\.layout.paper) == [.a4, .letter, .in8x10], "on A4, Letter and 8 × 10 in")
    c.expect(!fm.fileExists(atPath: url.path), "no file until something changes")

    // Saved, reopened, renamed, updated, deleted; the last layout remembered; a refused layout kept as typed.
    var mine = PrintLayout(paper: .a3Plus, margins: .init(top: 5, left: 7, bottom: 30, right: 7), unit: .cm)
    mine.borderMM = 3; mine.placement = .fill; mine.position = .init(column: 2, row: 0); mine.ppi = 360; mine.orientation = .landscape
    let added = s.add(mine, named: "  Gallery  ")
    c.expect(added?.name == "Gallery" && fm.fileExists(atPath: url.path), "a recipe saved under its name, trimmed, and the file written")
    var refused = PrintLayout(paper: .a4, margins: .init(top: 10, left: 150, bottom: 10, right: 150))
    refused.borderMM = 20
    _ = s.add(refused, named: "Too wide")
    _ = s.add(mine, named: "Gallery")
    s.remember(mine)
    var again = PrintRecipeStore(url: url)
    c.expect(again.recipes.map(\.name) == ["A4", "Letter", "8 × 10 in", "Gallery", "Too wide", "Gallery 2"], "reopened as saved; a taken name numbered (\(again.recipes.map(\.name)))")
    c.expect(again.recipe(added!.id)?.layout == mine, "a recipe reopens with every value of its layout")
    c.expect(again.recipes[4].layout.margins.left == 150 && again.recipes[4].layout.borderMM == 20, "a layout that cannot be made is kept as it was typed")
    c.expect(again.last == mine, "the layout last exported with reopens")
    c.expect(again.saved(as: mine)?.id == added!.id && again.saved(as: mine, id: again.recipes[5].id)?.id == again.recipes[5].id, "the chip lit for a layout is its recipe's")
    c.expect((object(url)?["version"] as? Int) == 1, "the file says its version")
    again.rename(added!.id, to: "Wall")
    var moved = mine; moved.ppi = 300
    again.update(added!.id, with: moved)
    c.expect(again.remove(again.recipes[0].id), "a built-in can be deleted")
    again = PrintRecipeStore(url: url)
    c.expect(again.recipe(added!.id)?.name == "Wall" && again.recipe(added!.id)?.layout.ppi == 300 && again.recipes.count == 5, "renamed, updated and deleted, reopened")
    while again.canRemove { again.remove(again.recipes[0].id) }
    c.expect(again.recipes.count == 1 && !again.remove(again.recipes[0].id), "the last recipe stays")
    c.expect(!fm.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent("export-recipes.json").path), "nothing is written into the export recipes' file")

    // Entries: one of a newer layout and a damaged one held and written back as read; an unknown field kept.
    url = fresh("entries")
    let good: [String: Any] = ["id": "6F1D0001-0000-4000-8000-000000000001", "name": "Kept", "layout_version": 1, "from_the_future": ["x": 1],
                               "layout": ["paper": "A4", "margins_mm": ["top": 3, "left": 3, "bottom": 3, "right": 3], "ppi": 240, "sheen": "lustre"]]
    let newer: [String: Any] = ["id": "6F1D0001-0000-4000-8000-000000000002", "name": "Tomorrow", "layout_version": 2, "layout": ["cells": 4]]
    let damaged: [String: Any] = ["name": "No id", "layout": ["paper": "A4"]]
    let duplicate: [String: Any] = ["id": "6F1D0001-0000-4000-8000-000000000001", "name": "Twin", "layout": ["paper": "A5"]]
    let file: [String: Any] = ["version": 1, "recipes": [newer, good, "not an entry", damaged, duplicate], "kept_by_another": true]
    try! JSONSerialization.data(withJSONObject: file, options: [.sortedKeys]).write(to: url)
    s = PrintRecipeStore(url: url)
    c.expect(s.recipes.map(\.name) == ["Kept"] && s.recipes.first?.layout.ppi == 240, "the readable entry is offered (\(s.recipes.map(\.name)))")
    c.expect(s.held.count == 4 && s.held.first?.why == .newer(version: 2) && s.held.filter { $0.why == .unreadable }.count == 3,
             "a newer layout, a string, an entry with no id and a second of one id are held (\(s.held))")
    _ = s.add(PrintLayout(paper: .in5x7), named: "New")
    s.update(s.recipes[0].id, with: PrintLayout(paper: .a5))
    let back = object(url)
    let list = back?["recipes"] as? [Any] ?? []
    c.expect(list.count == 6, "every entry is written back, and the new one (\(list.count))")
    c.expect((list.first as? NSDictionary) == (newer as NSDictionary), "the newer entry is written back exactly as read, in its place")
    c.expect((list[2] as? String) == "not an entry" && (list[3] as? NSDictionary) == (damaged as NSDictionary) && (list[4] as? NSDictionary) == (duplicate as NSDictionary),
             "the damaged entries are written back as read, in their places")
    let kept = list[1] as? [String: Any]
    c.expect((kept?["from_the_future"] as? [String: Any])?["x"] as? Int == 1 && ((kept?["layout"] as? [String: Any])?["sheen"] as? String) == "lustre",
             "a field this build does not know survives an edit")
    c.expect(((kept?["layout"] as? [String: Any])?["paper"] as? String) == "A5", "the edit itself is written")
    c.expect((back?["kept_by_another"] as? Bool) == true, "a top-level field this build does not know survives")

    // A newer file: left exactly as it is, the app's own offered, nothing written over it.
    url = fresh("newer")
    let future = try! JSONSerialization.data(withJSONObject: ["version": 2, "recipes": [good], "sheets": []], options: [.sortedKeys])
    try! future.write(to: url)
    s = PrintRecipeStore(url: url)
    c.expect(s.recipes.map(\.name) == ["A4", "Letter", "8 × 10 in"] && s.problem != nil && !s.canWrite, "a newer file: the app's own offered, and said")
    c.expect(s.add(PrintLayout(), named: "Mine") == nil, "and nothing saved")
    s.remember(PrintLayout(paper: .legal))
    c.expect((try? Data(contentsOf: url)) == future, "a newer file is never written over")
    // A newer file whose list is under another key (a format this build has never seen): still a newer build's, left
    // exactly as it is, never set aside as damaged and written over (2026-11-25 review: the shape was asked first).
    url = fresh("newer-shape")
    let reshaped = try! JSONSerialization.data(withJSONObject: ["version": 2, "sheets": [["id": "x", "cells": 4]]], options: [.sortedKeys])
    try! reshaped.write(to: url)
    s = PrintRecipeStore(url: url)
    c.expect(s.recipes.count == 3 && s.problem != nil && !s.canWrite, "a newer file of another shape: the app's own offered, read-only, said")
    _ = s.add(PrintLayout(), named: "Mine")
    s.remember(PrintLayout(paper: .legal))
    let reshapedAsides = ((try? fm.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []).filter { $0.contains(".unreadable-") }
    c.expect((try? Data(contentsOf: url)) == reshaped && reshapedAsides.isEmpty,
             "a newer file of another shape is never written over, nor set aside as damaged (\(reshapedAsides))")
    c.expect(s.problem?.contains("newer") == true, "and a change says it is a newer build's, not that it could not be read (\(s.problem ?? "-"))")

    // Not JSON, in a folder where no copy can be kept aside (a full disk, a locked folder): nothing is written over it.
    url = fresh("garbage-unkept")
    let junk = Data("{ not json, and the only copy".utf8)
    try! junk.write(to: url)
    let lockedDir = url.deletingLastPathComponent()
    try? fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: lockedDir.path)
    s = PrintRecipeStore(url: url)
    try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockedDir.path)
    c.expect(s.problem != nil && !s.canWrite, "a damaged file that could not be kept aside makes the store read-only")
    _ = s.add(PrintLayout(), named: "Mine")
    s.remember(PrintLayout(paper: .legal))
    c.expect((try? Data(contentsOf: url)) == junk, "and the only copy of it is never written over")

    // Not JSON: copied aside, the app's own offered, the next change writes the list.
    url = fresh("garbage")
    try! Data("{ not json".utf8).write(to: url)
    s = PrintRecipeStore(url: url)
    let asides = ((try? fm.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []).filter { $0.contains(".unreadable-") }
    c.expect(s.recipes.count == 3 && s.problem != nil && asides.count == 1, "a file that is not JSON is copied aside and said (\(asides))")
    _ = s.add(PrintLayout(), named: "Mine")
    c.expect(PrintRecipeStore(url: url).recipes.map(\.name).last == "Mine", "the next change writes the list over it")

    // A write that fails leaves the file and the store as they were.
    url = fresh("readonly")
    s = PrintRecipeStore(url: url)
    _ = s.add(PrintLayout(), named: "Before")
    let before = try? Data(contentsOf: url)
    let dir = url.deletingLastPathComponent()
    try? fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
    let failed = s.add(PrintLayout(paper: .a3), named: "After")
    try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    c.expect(failed == nil && s.problem != nil && s.recipes.map(\.name).last == "Before", "a write that fails is said, and the store is as it was")
    c.expect((try? Data(contentsOf: url)) == before, "and so is the file")
    let parts = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0 != PrintRecipeStore.fileName }
    c.expect(parts.isEmpty, "no half-written file beside it (\(parts))")
}

// MARK: - the fields (2026-11-25 review)

/// What Print Layout's fields make of what is typed: a measure (a margin, Custom's paper) with a comma as its decimal
/// point, as the Size page reads one (`PrintMeasure.typed`), and a whole number (the PPI, Quality) held to its range
/// before it is made whole, so that twenty 9s typed do not stop the app.
func fieldChecks(_ c: inout Checker) {
    c.expect(PrintMeasure.decimal("25,4") == 25.4, "a measure typed with a comma is 25.4, not 254 (\(PrintMeasure.decimal("25,4") ?? -1))")
    c.expect(PrintMeasure.decimal("25.4") == 25.4 && PrintMeasure.decimal(" 2,5 cm") == 2.5 && PrintMeasure.decimal("−3") == -3,
             "a measure typed with a point, a unit after it, a true minus")
    c.expect(PrintMeasure.typed("25,4", unit: .cm, kept: nil) == PrintMeasure.decimal("25,4").map { $0 * 10 },
             "the Size page and Print Layout read \"25,4\" as the same measure")
    c.expect(PrintMeasure.decimal("") == nil && PrintMeasure.decimal("cm") == nil && PrintMeasure.decimal("1,2,3") == nil,
             "nothing, no digit, or two decimal marks: not a measure (the field keeps its value)")
    c.expect(PrintMeasure.decimal(String(repeating: "9", count: 400)) == nil, "four hundred 9s (+∞) are not a measure")
    let huge = SliderFieldNumber.number(from: String(repeating: "9", count: 20))!
    c.expect(PrintMeasure.whole(huge, in: PrintMeasure.ppiRange) == 1200, "twenty 9s typed as the PPI are 1200, and the app goes on")
    c.expect(PrintMeasure.whole(.infinity, in: PrintMeasure.ppiRange) == 1200 && PrintMeasure.whole(-.infinity, in: 1...100) == 1
             && PrintMeasure.whole(.nan, in: 1...100) == 1, "±∞ and NaN are held to the range")
    c.expect(PrintMeasure.whole(299.5, in: PrintMeasure.ppiRange) == 300 && PrintMeasure.whole(-5, in: PrintMeasure.ppiRange) == 72
             && PrintMeasure.whole(95.4, in: 1...100) == 95, "an ordinary number is rounded and held")
}

/// `SliderField.number(from:)` as the app has it (DesignSystem/ValueSlider.swift, which this test cannot compile: it is a
/// view), copied so the fields' checks start from what the field hands over.
enum SliderFieldNumber {
    static func number(from s: String) -> Double? {
        let t = s.replacingOccurrences(of: "−", with: "-").replacingOccurrences(of: ",", with: "")
        let keep = t.filter { "0123456789+-.".contains($0) }
        guard keep.contains(where: \.isNumber) else { return nil }
        return Double(keep)
    }
}

// MARK: - footprint

func footprint() -> (now: Int64, peak: Int64) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
    return kr == KERN_SUCCESS ? (Int64(info.phys_footprint), Int64(info.ledger_phys_footprint_peak)) : (0, 0)
}

/// One sheet, made and written in this process: a 45 MP picture (8,256 × 5,504, as a Z7 II's) on 13 × 19 in.
func measureOne(_ format: ExportRecipe.Format, ppi: Int, scratch: URL) {
    var l = PrintLayout(paper: .in13x19, margins: .init(all: 10), unit: .inch); l.ppi = ppi
    let plan = PrintSheetPlan.make(l, picture: PixelSize(width: 8256, height: 5504), limitMegapixels: limit)
    let before = footprint().now
    let image = picture(PixelSize(width: 8256, height: 5504), bits: format.bitDepth, space: CGColorSpace(name: CGColorSpace.displayP3)!)
    let withPicture = footprint().now
    let start = Date()
    let url = scratch.appendingPathComponent("measure.\(format.fileExtension)")
    do {
        let sheet = try PrintSheetComposer.compose(image, plan: plan)
        let w = try ExportWriter.write(sheet, format: format, quality: 95, to: url, ppi: ppi)
        let f = footprint()
        print("measure: \(format.rawValue) \(format.bitDepth)-bit, 13 × 19 in at \(ppi) PPI: sheet \(plan.sheet.text) (\(Fmt.megapixels(plan.sheet.megapixels))), picture placed \(plan.placed.size.text); "
              + "footprint before \(before >> 20) MB, with the 45 MP picture \(withPicture >> 20) MB, peak \(f.peak >> 20) MB "
              + "(\((f.peak - withPicture) >> 20) MB over the picture); file \(w.bytes >> 20) MB in \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
    } catch { print("measure: FAIL \(error)") }
    try? FileManager.default.removeItem(at: url)
}

@main
struct PrintLayoutSelfTest {
    @MainActor
    static func main() {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("print-layout-selftest-\(getpid())", isDirectory: true)
        try? FileManager.default.removeItem(at: scratch)
        try! FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--measure-one"), i + 2 < args.count {
            measureOne(args[i + 1] == "TIFF" ? .tiff : .jpeg, ppi: Int(args[i + 2]) ?? 300, scratch: scratch)
            exit(0)
        }
        if args.contains("--measure") {
            for (f, ppi) in [("TIFF", 300), ("TIFF", 600), ("JPEG", 300), ("JPEG", 600)] {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: args[0])
                p.arguments = ["--measure-one", f, String(ppi)]
                try? p.run(); p.waitUntilExit()
            }
            exit(0)
        }
        if args.contains("--self-test") {
            var caught = 0, total = 0
            for rule in PlanRules.broken {
                total += 1
                var c = Checker(quiet: true); planChecks(&c, rule)
                if c.failed == 0 { print("  NOT CAUGHT: \(rule.name)") } else { caught += 1; print("  caught: \(rule.name) (\(c.failed) checks)") }
            }
            for rule in SheetRules.broken {
                total += 1
                let dir = scratch.appendingPathComponent("broken-\(total)", isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                var c = Checker(quiet: true); sheetChecks(&c, rule, scratch: dir)
                if c.failed == 0 { print("  NOT CAUGHT: \(rule.name)") } else { caught += 1; print("  caught: \(rule.name) (\(c.failed) checks)") }
            }
            for rule in ["drops-held", "drops-unknown", "writes-newer", "reads-newer", "overwrites-unkept"] {
                total += 1
                PrintRecipeStore.brokenRule = rule
                var c = Checker(quiet: true); storeChecks(&c, scratch: scratch.appendingPathComponent("store-\(rule)", isDirectory: true))
                PrintRecipeStore.brokenRule = nil
                if c.failed == 0 { print("  NOT CAUGHT: the store \(rule)") } else { caught += 1; print("  caught: the store \(rule) (\(c.failed) checks)") }
            }
            print("print layout self-test: \(caught) of \(total) broken rules caught")
            exit(caught == total ? 0 : 1)
        }
        var c = Checker()
        planChecks(&c, PlanRules())
        sheetChecks(&c, SheetRules(), scratch: scratch.appendingPathComponent("sheets", isDirectory: true))
        storeChecks(&c, scratch: scratch.appendingPathComponent("store", isDirectory: true))
        fieldChecks(&c)
        print("print layout checks: \(c.passed) passed, \(c.failed) failed")
        exit(c.failed == 0 ? 0 : 1)
    }
}
